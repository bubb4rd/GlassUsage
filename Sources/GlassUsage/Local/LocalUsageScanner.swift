import CryptoKit
import Foundation

/// Reads token usage from local agent session logs, ccusage-style.
///
/// Logs are append-only, so each file is parsed once and then only from its last offset;
/// parsed entries are cached on disk, one file per log, so a scan rewrites only the logs that grew.
/// Only files touched within the report range are read.
actor LocalUsageScanner {
    static let shared = LocalUsageScanner()
    static let reportDays = 30

    private struct FileState: Codable, Sendable {
        /// Bytes consumed so far (through the last complete line); for SQLite, database plus WAL size.
        var size: Int
        /// Latest write to a SQLite database or its WAL, which can change without changing size.
        var modified: Date?
        var codex: LogParsers.CodexState?
        /// The session folder from an omp header or Muse Code metadata record.
        var project: String? = nil
        var entries: [UsageEntry]
    }

    /// One log's parse state as stored in `local-usage-cache/<SHA-1 of the log path>.plist`.
    private struct StoredFile: Codable, Sendable {
        /// 2: entries carry their project folder. 3: Antigravity and Muse Code entries do too.
        /// 4: the Antigravity desktop app's placeholder models are named; its source is `antigravity`.
        /// 5: Antigravity conversations ignore T3 Code's attachments workspace so they credit their real project.
        static let currentVersion = 5
        var version = currentVersion
        let path: String
        let state: FileState
    }

    /// Parse state by log path; loaded from disk on the first scan.
    private var files: [String: FileState]?
    private var loadCacheTask: Task<[String: FileState], Never>?
    /// Last observed file byte size for files whose tail lacked a trailing newline, preventing rewrite loops.
    private var lastObservedSize: [String: Int] = [:]
    private var pricing: PricingTable?
    private var pricingRefreshTask: Task<Void, Never>?
    private var lastPricingAttempt: Date?
    private static let pricingRetryCooldown: TimeInterval = 15 * 60

    private struct BuildSignature: Equatable {
        let todayStart: Date
        let readProtectedFolders: Bool
        let pricingFetchedAt: Date?
        let accountsKey: [String]
    }
    private var lastBuild: (signature: BuildSignature, rootsCheckedAt: Date, reports: [ProviderID: LocalUsageReport])?
    private var projectRootsCache: [String: String] = [:]
    private var projectRootsCheckedAt: Date = .distantPast
    private var projectRootsReadProtected: Bool?
    private static let rootsRefreshInterval: TimeInterval = 10 * 60

    private var cacheDirectory: URL { AppPaths.supportDirectory.appending(path: "local-usage-cache", directoryHint: .isDirectory) }

    /// `readProtectedFolders`: whether project folders macOS guards may be read to find their repository.
    /// `onPricingRefresh`: optional callback fired when an asynchronous background pricing download succeeds.
    func scan(now: Date = .now, readProtectedFolders: Bool, accounts: [ProviderAccount] = [],
              onPricingRefresh: (@Sendable () -> Void)? = nil) async -> [ProviderID: LocalUsageReport] {
        // Never block cold start or panel open on GitHub raw download; use cached/built-in pricing immediately
        // and refresh stale catalogs asynchronously in the background with failure backoff.
        let needsPricingRefresh: Bool
        if let existing = pricing {
            needsPricingRefresh = existing.fetchedAt.map { now.timeIntervalSince($0) > 24 * 3600 } ?? true
        } else {
            let loaded = PricingTable.loadCached(now: now)
            pricing = loaded.table
            needsPricingRefresh = loaded.needsRefresh
        }
        let canRetryPricing = lastPricingAttempt.map { now.timeIntervalSince($0) >= Self.pricingRetryCooldown } ?? true
        if needsPricingRefresh, pricingRefreshTask == nil, canRetryPricing {
            lastPricingAttempt = now
            let existingCatalog = pricing?.fetchedAt != nil ? pricing : nil
            pricingRefreshTask = Task.detached(priority: .utility) { [weak self] in
                let fresh = await PricingTable.fetchAndCache(existing: existingCatalog)
                await self?.finishPricingRefresh(fresh, notify: onPricingRefresh)
            }
        }

        var files: [String: FileState]
        if let cached = self.files {
            files = cached
        } else {
            if let existingLoad = loadCacheTask {
                files = await existingLoad.value
            } else {
                let task = Task { await self.loadCache() }
                loadCacheTask = task
                files = await task.value
                loadCacheTask = nil
                self.files = files
            }
        }
        let cutoff = now.addingTimeInterval(-Double(Self.reportDays + 1) * 86_400)
        var seen = Set<String>()
        var toParse: [(file: LogFile, source: LocalSource, resume: FileState?)] = []

        for (source, roots) in Self.roots(accounts: accounts) {
            for file in Self.logFiles(in: roots, source: source, modifiedAfter: cutoff) {
                seen.insert(file.path)
                let previous = files[file.path]
                // Same length means no new lines (in-place header rewrites such as session titles).
                if let previous,
                   (previous.size == file.size || lastObservedSize[file.path] == file.size),
                   previous.modified == file.modified {
                    continue
                }
                // Grown files continue from the last parsed line; shrunk ones start over.
                let resume = previous.flatMap { $0.size < file.size ? $0 : nil }
                toParse.append((file, source, resume))
            }
        }

        var changed: [String] = []
        changed.reserveCapacity(toParse.count)
        func recordParseResult(path: String, fileSize: Int, previous: FileState?, parsed: FileState?) {
            lastObservedSize[path] = fileSize
            guard let parsed else { return }
            let didChange = previous == nil
                || previous!.size != parsed.size
                || previous!.modified != parsed.modified
                || previous!.entries.count != parsed.entries.count
                || previous!.project != parsed.project
            files[path] = parsed
            if didChange { changed.append(path) }
        }

        if toParse.count <= 2 {
            for item in toParse {
                let parsed = Self.parse(item.file, source: item.source, resume: item.resume)
                recordParseResult(path: item.file.path, fileSize: item.file.size, previous: files[item.file.path], parsed: parsed)
            }
        } else {
            let maxConcurrency = min(6, max(2, ProcessInfo.processInfo.activeProcessorCount))
            await withTaskGroup(of: (String, Int, FileState?).self) { group in
                var iterator = toParse.makeIterator()
                for _ in 0..<min(maxConcurrency, toParse.count) {
                    if let item = iterator.next() {
                        group.addTask { (item.file.path, item.file.size, Self.parse(item.file, source: item.source, resume: item.resume)) }
                    }
                }
                while let (path, fileSize, state) = await group.next() {
                    recordParseResult(path: path, fileSize: fileSize, previous: files[path], parsed: state)
                    if let item = iterator.next() {
                        group.addTask { (item.file.path, item.file.size, Self.parse(item.file, source: item.source, resume: item.resume)) }
                    }
                }
            }
        }

        let removed = files.keys.filter { !seen.contains($0) }
        for path in removed {
            files[path] = nil
            lastObservedSize[path] = nil
        }
        self.files = files

        let activePricing = self.pricing ?? .builtIn
        let signature = BuildSignature(
            todayStart: Calendar.current.startOfDay(for: now),
            readProtectedFolders: readProtectedFolders,
            pricingFetchedAt: activePricing.fetchedAt,
            accountsKey: accounts.map { "\($0.id):\($0.normalizedDirectoryPath ?? "")" }
        )
        if changed.isEmpty && removed.isEmpty,
           let lastBuild,
           lastBuild.signature == signature,
           now.timeIntervalSince(lastBuild.rootsCheckedAt) < Self.rootsRefreshInterval {
            return lastBuild.reports
        }

        // Reuse resolved git roots across scans until the TTL expires or protected-folder setting changes.
        if projectRootsReadProtected != readProtectedFolders
            || now.timeIntervalSince(projectRootsCheckedAt) >= Self.rootsRefreshInterval {
            projectRootsCache.removeAll(keepingCapacity: true)
            projectRootsCheckedAt = now
            projectRootsReadProtected = readProtectedFolders
        }

        // Deduplicate by key; when Claude Code streams multiple content blocks for one response,
        // keep the entry with the highest total tokens (typically the final block with final output_tokens).
        var entryIndexByKey: [String: Int] = [:]
        var entries: [UsageEntry] = []
        for state in files.values {
            for var entry in state.entries where entry.at >= cutoff {
                if let existingIdx = entryIndexByKey[entry.key] {
                    if entry.tokens.total > entries[existingIdx].tokens.total {
                        if let project = entry.project {
                            let root = projectRootsCache[project] ?? ProjectRoots.root(of: project, readProtected: readProtectedFolders)
                            projectRootsCache[project] = root
                            entry.project = root
                        }
                        entries[existingIdx] = entry
                    }
                    continue
                }
                if let project = entry.project {
                    let root = projectRootsCache[project] ?? ProjectRoots.root(of: project, readProtected: readProtectedFolders)
                    projectRootsCache[project] = root
                    entry.project = root
                }
                entryIndexByKey[entry.key] = entries.count
                entries.append(entry)
            }
        }
        let reports = LocalUsageReport.buildAll(entries: entries, pricing: activePricing, days: Self.reportDays, now: now)
        lastBuild = (signature, now, reports)

        // Persist changed cache files off the critical path so cold starts deliver Spend data immediately.
        if !changed.isEmpty || !removed.isEmpty {
            let changedStates = changed.compactMap { path in files[path].map { (path, $0) } }
            let directory = cacheDirectory
            Task.detached(priority: .utility) {
                Self.writeCache(changed: changedStates, removed: removed, in: directory)
            }
        }
        return reports
    }

    private func finishPricingRefresh(_ fresh: PricingTable?, notify: (@Sendable () -> Void)?) {
        pricingRefreshTask = nil
        guard let fresh else { return }
        pricing = fresh
        notify?()
    }

    // MARK: Discovery

    private struct LogFile: Sendable {
        let url: URL
        let size: Int
        /// Set for SQLite databases only.
        var modified: Date?
        var path: String { url.path }
    }

    private static func roots(accounts: [ProviderAccount] = []) -> [(LocalSource, [URL])] {
        let home = URL.homeDirectory
        let env = ProcessInfo.processInfo.environment
        var claudeRoots = env["CLAUDE_CONFIG_DIR"].map {
            $0.split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).appending(path: "projects") }
        } ?? [home.appending(path: ".claude/projects"), home.appending(path: ".config/claude/projects")]
        let codexHome = CodexProvider.codexHome
        var codexRoots = [codexHome.appending(path: "sessions"), codexHome.appending(path: "archived_sessions")]
        var antigravityRoots = AntigravityLogs.conversationDirectories()
        var museRoots = [MuseProvider.sessionsDirectory]

        for account in accounts {
            guard let dir = account.profileDirectoryURL else { continue }
            switch account.provider {
            case .claude:
                claudeRoots.append(dir.appending(path: "projects", directoryHint: .isDirectory))
            case .codex:
                codexRoots.append(dir.appending(path: "sessions", directoryHint: .isDirectory))
                codexRoots.append(dir.appending(path: "archived_sessions", directoryHint: .isDirectory))
            case .antigravity:
                for subdir in ["antigravity-cli", "antigravity-acp", "antigravity", "antigravity-ide"] {
                    antigravityRoots.append(dir.appending(path: "\(subdir)/conversations", directoryHint: .isDirectory))
                }
            case .muse:
                museRoots.append(dir.appending(path: "sessions", directoryHint: .isDirectory))
            }
        }

        func unique(_ urls: [URL]) -> [URL] {
            var seen = Set<String>()
            return urls.filter { seen.insert($0.standardizedFileURL.path).inserted }
        }

        return [
            (.claudeCode, unique(claudeRoots)),
            (.codexCLI, unique(codexRoots)),
            (.antigravity, unique(antigravityRoots)),
            (.museCode, unique(museRoots)),
            (.omp, [home.appending(path: ".omp/agent/sessions")]),
        ]
    }

    private static func logFiles(in roots: [URL], source: LocalSource, modifiedAfter cutoff: Date) -> [LogFile] {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        let keySet = Set(keys)
        var files: [LogFile] = []
        let isDatabase = source == .antigravity
        let expectedExt = isDatabase ? "db" : "jsonl"
        for root in roots {
            guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys,
                                                                  options: [.skipsHiddenFiles]) else { continue }
            for case let url as URL in enumerator where url.pathExtension == expectedExt {
                if source == .codexCLI && !url.lastPathComponent.hasPrefix("rollout-") { continue }
                if source == .museCode && url.lastPathComponent != "session.jsonl" { continue }
                guard let values = try? url.resourceValues(forKeys: keySet), values.isRegularFile == true,
                      var mtime = values.contentModificationDate, var size = values.fileSize else { continue }
                if isDatabase {
                    // Recent writes sit in the WAL until SQLite checkpoints them into the database.
                    let wal = URL(fileURLWithPath: url.path + "-wal")
                    if let walValues = try? wal.resourceValues(forKeys: keySet), let walSize = walValues.fileSize {
                        size += walSize
                        mtime = max(mtime, walValues.contentModificationDate ?? mtime)
                    }
                }
                guard mtime >= cutoff else { continue }
                files.append(LogFile(url: url, size: size, modified: isDatabase ? mtime : nil))
            }
        }
        return files
    }

    // MARK: Parsing

    private static func parse(_ file: LogFile, source: LocalSource, resume: FileState?) -> FileState? {
        if source == .antigravity {
            // A database, not an append-only log: reread it whole whenever it changes.
            // Preserve previous state on transient SQLite errors rather than caching an empty list.
            guard let entries = AntigravityLogs.entriesResult(in: file.url) else { return nil }
            return FileState(size: file.size, modified: file.modified, entries: entries)
        }
        var state = resume ?? FileState(size: 0, codex: nil, entries: [])
        // Read incrementally via FileHandle instead of `.alwaysMapped` (`mmap` can SIGBUS if a writer truncates the log).
        guard let chunk = readNewBytes(from: file.url, offset: state.size) else { return nil }
        guard !chunk.isEmpty else { return state }
        var codex = state.codex ?? LogParsers.CodexState()
        var project = state.project
        let stem = file.url.deletingPathExtension().lastPathComponent
        // Muse Code names the session's directory, not the file.
        let sessionDir = file.url.deletingLastPathComponent().lastPathComponent
        let needles = LogParsers.needles(for: source)

        // Recording only what was consumed means a half-written last line is read next time.
        let consumed = forEachLine(in: chunk, from: 0, containingAny: needles) { line in
            guard let json = try? JSON(data: line) else { return }
            let entry: UsageEntry? = switch source {
            case .claudeCode: LogParsers.claudeCode(json)
            case .omp: LogParsers.omp(json, project: &project)
            case .codexCLI: LogParsers.codex(json, state: &codex, fileStem: stem)
            case .museCode: LogParsers.muse(json, sessionID: sessionDir, project: &project)
            case .antigravity: nil
            }
            if let entry { state.entries.append(entry) }
        }
        state.size += consumed
        if source == .codexCLI { state.codex = codex }
        state.project = project
        // Muse Code can log its folder after the first completions; fill those in once, when it appears.
        if source == .museCode, let project, resume?.project == nil {
            for index in state.entries.indices where state.entries[index].project == nil {
                state.entries[index].project = project
            }
        }
        return state
    }

    private static func readNewBytes(from url: URL, offset: Int) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        do {
            if offset > 0 { try handle.seek(toOffset: UInt64(offset)) }
            return try handle.readToEnd() ?? Data()
        } catch {
            return nil
        }
    }

    /// Calls `body` for each complete line after `offset` that contains one of `needles`.
    /// Returns the offset just past the last complete line.
    /// `body` receives a zero-copy slice backed by `data` and must not let the `Data` escape the call.
    static func forEachLine(in data: Data, from offset: Int, containingAny needles: [[UInt8]],
                            body: (Data) -> Void) -> Int {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Int in
            guard let base = raw.baseAddress, offset < raw.count else { return offset }
            var start = offset
            while start < raw.count {
                guard let newline = memchr(base + start, 0x0A, raw.count - start) else { break }
                let end = base.distance(to: UnsafeRawPointer(newline))
                let length = end - start
                if length > 0 {
                    let line = base + start
                    let relevant = needles.contains { needle in
                        needle.withUnsafeBytes { memmem(line, length, $0.baseAddress, needle.count) != nil }
                    }
                    if relevant {
                        let slice = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: line),
                                         count: length, deallocator: .none)
                        body(slice)
                    }
                }
                start = end + 1
            }
            return start
        }
    }

    // MARK: Cache persistence

    private static func cacheFileURL(for path: String, in directory: URL) -> URL {
        let digest = Insecure.SHA1.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appending(path: "\(digest).plist")
    }

    private func loadCache() async -> [String: FileState] {
        let fm = FileManager.default
        // Before 1.2.6 the whole cache was one plist, rewritten on every scan.
        try? fm.removeItem(at: AppPaths.supportDirectory.appending(path: "local-usage-cache.plist"))
        let urls = (try? fm.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: nil)) ?? []
        guard !urls.isEmpty else { return [:] }

        @Sendable func decodeFile(_ url: URL) -> (String, FileState)? {
            guard let data = try? Data(contentsOf: url),
                  let stored = try? PropertyListDecoder().decode(StoredFile.self, from: data),
                  stored.version == StoredFile.currentVersion else {
                // Unreadable or from another version: its log is parsed afresh.
                try? FileManager.default.removeItem(at: url)
                return nil
            }
            return (stored.path, stored.state)
        }

        var files: [String: FileState] = [:]
        files.reserveCapacity(urls.count)
        if urls.count <= 8 {
            for url in urls {
                if let (path, state) = decodeFile(url) { files[path] = state }
            }
            return files
        }

        let maxConcurrency = min(8, max(2, ProcessInfo.processInfo.activeProcessorCount))
        await withTaskGroup(of: (String, FileState)?.self) { group in
            var iterator = urls.makeIterator()
            for _ in 0..<min(maxConcurrency, urls.count) {
                if let url = iterator.next() {
                    group.addTask { decodeFile(url) }
                }
            }
            while let result = await group.next() {
                if let (path, state) = result { files[path] = state }
                if let url = iterator.next() {
                    group.addTask { decodeFile(url) }
                }
            }
        }
        return files
    }

    private static func writeCache(changed: [(String, FileState)], removed: [String], in directory: URL) {
        guard !changed.isEmpty || !removed.isEmpty else { return }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            for path in removed { try? fm.removeItem(at: cacheFileURL(for: path, in: directory)) }
            for (path, state) in changed {
                try encoder.encode(StoredFile(path: path, state: state))
                    .write(to: cacheFileURL(for: path, in: directory), options: .atomic)
            }
        } catch {
            NSLog("GlassUsage: failed to save local usage cache: \(error)")
        }
    }
}
