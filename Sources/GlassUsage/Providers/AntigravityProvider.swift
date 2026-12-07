import Foundation

/// Plan limits from Google's Antigravity CLI. `agy -p /usage --output-format json` answers from the
/// CLI's own sign-in without starting an agent turn or spending quota, so GlassUsage never reads
/// or refreshes Google credentials.
///
/// Antigravity meters model groups separately ("Gemini", "Claude and GPT", "Gemini 4 Argon"), each
/// with its own 5-hour and/or weekly window; every window carries its group.
nonisolated enum AntigravityProvider {
    /// Where the CLI keeps its state; its presence means Antigravity has been set up on this Mac.
    static var stateDirectory: URL {
        let geminiHome: URL = {
            if let raw = ProcessInfo.processInfo.environment["GEMINI_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !raw.isEmpty {
                return URL(fileURLWithPath: (raw as NSString).expandingTildeInPath)
            }
            return URL.homeDirectory.appending(path: ".gemini")
        }()
        return geminiHome.appending(path: "antigravity-cli")
    }

    private static let command = "agy -p /usage"

    static func fetch(account: ProviderAccount = .default(for: .antigravity), forceRefresh: Bool = false) async throws -> ProviderSnapshot {
        guard let agy = await Shell.which("agy") else { throw ProviderError.commandNotFound(.antigravity, command: "agy") }
        // Print mode never leaves a conversation behind, but run it outside any project anyway.
        let workDir = AppPaths.supportDirectory.appending(path: "agy-probe", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        var extraEnv: [String: String] = [:]
        if let profileDir = account.profileDirectoryURL {
            extraEnv["GEMINI_HOME"] = profileDir.standardizedFileURL.path
        }
        let environment = Shell.environment(forExecutable: agy, extra: extraEnv)
        let output = try await Shell.run(agy, ["-p", "/usage", "--output-format", "json"],
                                         cwd: workDir, environment: environment, timeout: 30)
        guard output.status == 0, let json = parseJSONPayload(output.stdout),
              json["status"].string == "SUCCESS" else {
            throw ProviderCLI.failure(.antigravity, command: command, output: output)
        }
        let usageData = json["command"]["data"]
        let inlinePlan = parseInlinePlan(usageData)
        let plan: String?
        if let inlinePlan {
            plan = inlinePlan
        } else {
            plan = await AntigravityTierCache.shared.plan(
                for: account.id,
                agy: agy,
                workDir: workDir,
                profileDirectory: account.profileDirectoryURL,
                forceReload: forceRefresh
            )
        }
        var snapshot = try parseUsage(usageData, plan: plan, fetchedAt: .now)
        snapshot.accountID = account.id
        return snapshot
    }

    /// Parses stdout as JSON, tolerating leading non-JSON CLI warning lines before the JSON object.
    private static func parseJSONPayload(_ stdout: String) -> JSON? {
        if let json = try? JSON(data: Data(stdout.utf8)) { return json }
        guard let start = stdout.firstIndex(of: "{"), let end = stdout.lastIndex(of: "}"), start < end else { return nil }
        return try? JSON(data: Data(stdout[start...end].utf8))
    }

    static func forgetAccount(accountID: String) async {
        await AntigravityTierCache.shared.invalidate(accountID: accountID)
    }

    /// `agy` signs in interactively; opens Terminal with `GEMINI_HOME` pointed at `profileDirectory`
    /// and polls `/usage` until the sign-in completes (or is cancelled).
    static func signIn(profileDirectory: URL, account: ProviderAccount) async throws {
        try FileManager.default.createDirectory(at: profileDirectory, withIntermediateDirectories: true)
        await Shell.clearCommandMisses()
        guard let agy = await Shell.which("agy") else {
            throw ProviderError.commandNotFound(.antigravity, command: "agy")
        }
        func shellQuote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let command = "/usr/bin/env GEMINI_HOME=\(shellQuote(profileDirectory.standardizedFileURL.path)) \(shellQuote(agy))"
        let escaped = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        let script = """
        tell application "Terminal"
            activate
            do script "\(escaped)"
        end tell
        """
        let open = try await Shell.run("/usr/bin/osascript", ["-e", script], timeout: 15)
        guard open.status == 0 else {
            throw ProviderCLI.failure(.antigravity, command: "osascript", output: open)
        }
        // Poll until `/usage` succeeds or 3 minutes elapse.
        let deadline = Date.now.addingTimeInterval(180)
        while Date.now < deadline {
            try Task.checkCancellation()
            try await Task.sleep(for: .seconds(3))
            if (try? await fetch(account: account, forceRefresh: true)) != nil {
                await AntigravityTierCache.shared.invalidate(accountID: account.id)
                return
            }
        }
        throw ProviderError.notSignedIn(.antigravity)
    }

    /// `data` is the `/usage` payload: `groups[].buckets[]` with `window` ("5h", "weekly"),
    /// `remaining_fraction` (0–1) and `reset_time` (ISO-8601).
    static func parseUsage(_ data: JSON, plan: String? = nil, fetchedAt: Date) throws -> ProviderSnapshot {
        var windows: [UsageWindow] = []
        for group in data["groups"].array {
            guard let rawName = group["name"].string else { continue }
            let name = groupName(rawName)
            let buckets = group["buckets"].array.compactMap { bucket -> UsageWindow? in
                guard let remaining = bucket["remaining_fraction"].double,
                      let duration = duration(of: bucket["window"].string) else { return nil }
                let (key, title) = UsageWindow.titleAndKey(forSeconds: duration)
                return UsageWindow(key: key, title: title, percent: min(max((1 - remaining) * 100, 0), 100),
                                   resetsAt: bucket["reset_time"].isoDate, duration: duration, group: name)
            }
            windows += buckets.sorted { $0.duration < $1.duration }
        }
        guard !windows.isEmpty else { throw ProviderError.noQuota(.antigravity) }
        return ProviderSnapshot(provider: .antigravity, plan: plan ?? parseInlinePlan(data), windows: windows, fetchedAt: fetchedAt)
    }

    /// Reads an inline tier/plan field if a future `agy /usage` payload includes one directly.
    static func parseInlinePlan(_ data: JSON) -> String? {
        planName(
            name: data["tier"]["name"].string ?? data["tier"].string ?? data["plan"].string,
            id: data["tier"]["id"].string ?? data["tier_id"].string
        )
    }

    /// Parses `_meta.antigravity.tier` from an `agy acp` `authenticate` response.
    static func parseACPTier(_ response: JSON) -> String? {
        let tier = response["result"]["_meta"]["antigravity"]["tier"]
        guard tier.exists else { return nil }
        return planName(name: tier["name"].string, id: tier["id"].string)
    }

    /// Turns Google's tier metadata ("Google AI Ultra" / "g1-ultra-lite-tier", "Google AI Pro" / "g1-pro-tier",
    /// "Gemini Code Assist Enterprise" / "enterprise-tier", etc.) into a concise label that fits beside the group picker.
    static func planName(name: String?, id: String?) -> String? {
        let rawName = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawID = id?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""

        if !rawName.isEmpty {
            let lower = rawName.lowercased()
            if lower == "free" || lower.hasSuffix(" free") || lower.contains("for individuals") {
                return "Free"
            }
            let cleaned = rawName
                .replacing(/(?i)^google\s+one\s+/, with: "")
                .replacing(/(?i)^google\s+/, with: "")
                .replacing(/(?i)^gemini\s+code\s+assist\s+/, with: "")
                .replacing(/(?i)^gemini\s+/, with: "")
                .replacing(/(?i)^antigravity\s+/, with: "")
                .replacing(/(?i)\s+tier$/, with: "")
                .replacing(/(?i)\s+plan$/, with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty { return cleaned }
        }

        guard !rawID.isEmpty else { return nil }
        if rawID.contains("ultra") { return "AI Ultra" }
        if rawID.contains("g1-pro") { return "AI Pro" }
        if rawID.contains("g1-plus") { return "AI Plus" }
        if rawID.contains("enterprise") { return "Enterprise" }
        if rawID.contains("standard") { return "Standard" }
        if rawID.contains("free") || rawID.contains("legacy") { return "Free" }
        return nil
    }

    /// "5h", "24h", "7d", "weekly", "daily", "monthly" → seconds.
    static func duration(of window: String?) -> TimeInterval? {
        guard let window = window?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !window.isEmpty else { return nil }
        switch window {
        case "daily": return 86_400
        case "weekly": return 7 * 86_400
        case "monthly": return 30 * 86_400
        default:
            guard let match = window.wholeMatch(of: /(\d+)\s*([hdm])/),
                  let count = Double(match.1), count > 0 else { return nil }
            switch match.2 {
            case "h": return count * 3600
            case "d": return count * 86_400
            default: return count * 60
            }
        }
    }

    /// "Gemini Models" → "Gemini", "Claude and GPT models" → "Claude and GPT".
    static func groupName(_ name: String) -> String {
        name.replacing(/(?i)\s+models$/, with: "")
    }

    // MARK: Live Subscription Tier (ACP)

    fileprivate enum TierLookup: Sendable {
        case resolved(String?)
        case unavailable
    }

    /// Queries `agy acp` over stdio JSON-RPC for the live Google subscription tier (`loadCodeAssist`).
    /// Setting `SSH_CONNECTION` ensures `agy` uses silent keyring auth only and never opens a browser.
    @concurrent
    fileprivate static func fetchTier(agy: String, workDir: URL, profileDirectory: URL?) async -> TierLookup {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: agy)
        var arguments = ["acp", "--disable-telemetry", "--log-file", "/dev/null"]
        var extraEnv = ["SSH_CONNECTION": "127.0.0.1 1 127.0.0.1 22"]
        if let profileDir = profileDirectory?.standardizedFileURL.path {
            arguments += ["--gemini-dir", profileDir]
            extraEnv["GEMINI_HOME"] = profileDir
        }
        process.arguments = arguments
        process.currentDirectoryURL = workDir
        process.environment = Shell.environment(forExecutable: agy, extra: extraEnv)

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice

        let (lines, continuation) = AsyncStream.makeStream(of: String.self)
        let buffer = ACPLineBuffer(continuation: continuation)
        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                buffer.finish()
            } else {
                buffer.append(chunk)
            }
        }

        let watchdog = Task {
            try await Task.sleep(for: .seconds(12))
            guard process.isRunning else { return }
            process.terminate()
            try await Task.sleep(for: .seconds(1))
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }

        defer {
            watchdog.cancel()
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            buffer.finish()
            try? stdinPipe.fileHandleForWriting.close()
            if process.isRunning {
                process.terminate()
                let pid = process.processIdentifier
                Task.detached(priority: .utility) {
                    try? await Task.sleep(for: .seconds(1))
                    if process.isRunning { kill(pid, SIGKILL) }
                }
            }
        }

        return await withTaskCancellationHandler {
            do {
                try process.run()
            } catch {
                return .unavailable
            }

            var iterator = lines.makeAsyncIterator()

            func send(_ payload: [String: Any]) -> Bool {
                guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return false }
                var line = data
                line.append(0x0A)
                do {
                    try stdinPipe.fileHandleForWriting.write(contentsOf: line)
                    return true
                } catch {
                    return false
                }
            }

            func nextResponse(id: Int) async -> JSON? {
                while let line = await iterator.next() {
                    guard let json = try? JSON(data: Data(line.utf8)),
                          let responseID = json["id"].double,
                          Int(responseID) == id else { continue }
                    return json
                }
                return nil
            }

            guard send([
                "jsonrpc": "2.0",
                "id": 1,
                "method": "initialize",
                "params": [
                    "protocolVersion": 1,
                    "clientCapabilities": ["_meta": ["antigravity": ["tier": true]]],
                ],
            ]), let initResponse = await nextResponse(id: 1),
                  !initResponse["error"].exists else {
                return .unavailable
            }

            if initResponse["result"]["agentCapabilities"]["_meta"]["antigravity"]["tier"].bool == false {
                return .unavailable
            }

            for (index, methodID) in ["oauth-personal", "oauth-business"].enumerated() {
                let requestID = index + 2
                guard send([
                    "jsonrpc": "2.0",
                    "id": requestID,
                    "method": "authenticate",
                    "params": ["methodId": methodID],
                ]), let authResponse = await nextResponse(id: requestID) else {
                    return .unavailable
                }
                if !authResponse["error"].exists {
                    return .resolved(parseACPTier(authResponse))
                }
            }
            return .unavailable
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }
}

/// Thread-safe newline splitter feeding `agy acp` stdout lines into an `AsyncStream`.
private nonisolated final class ACPLineBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private var finished = false
    private let continuation: AsyncStream<String>.Continuation

    init(continuation: AsyncStream<String>.Continuation) {
        self.continuation = continuation
    }

    func append(_ chunk: Data) {
        let emitted: [String] = lock.withLock {
            guard !finished else { return [] }
            buffer.append(chunk)
            var lines: [String] = []
            while let newline = buffer.firstIndex(of: 0x0A) {
                let slice = buffer[..<newline]
                lines.append(String(decoding: slice, as: UTF8.self))
                buffer.removeSubrange(...newline)
            }
            return lines
        }
        for line in emitted {
            continuation.yield(line)
        }
    }

    func finish() {
        let shouldFinish: Bool = lock.withLock {
            guard !finished else { return false }
            finished = true
            buffer.removeAll(keepingCapacity: false)
            return true
        }
        if shouldFinish {
            continuation.finish()
        }
    }
}

/// Caches live Google subscription tier per Antigravity account so routine usage polls don't spawn
/// `agy acp` on every refresh. Refreshes on manual refresh, sign-in, restart, or after 15 minutes.
private actor AntigravityTierCache {
    static let shared = AntigravityTierCache()
    private static let maxTTL: TimeInterval = 15 * 60

    private struct Entry {
        let plan: String?
        let profileDirPath: String?
        let fetchedAt: Date
    }

    private var entries: [String: Entry] = [:]

    func plan(
        for accountID: String,
        agy: String,
        workDir: URL,
        profileDirectory: URL?,
        forceReload: Bool = false
    ) async -> String? {
        let dirPath = profileDirectory?.standardizedFileURL.path
        let existing = entries[accountID]
        if !forceReload,
           let existing,
           existing.profileDirPath == dirPath,
           Date.now.timeIntervalSince(existing.fetchedAt) < Self.maxTTL {
            return existing.plan
        }
        switch await AntigravityProvider.fetchTier(agy: agy, workDir: workDir, profileDirectory: profileDirectory) {
        case .resolved(let plan):
            entries[accountID] = Entry(plan: plan, profileDirPath: dirPath, fetchedAt: .now)
            return plan
        case .unavailable:
            let fallback = existing?.profileDirPath == dirPath ? existing?.plan : nil
            // Retry sooner (60s) when lookup failed transiently rather than pinning nil for 15 minutes.
            entries[accountID] = Entry(
                plan: fallback,
                profileDirPath: dirPath,
                fetchedAt: Date.now.addingTimeInterval(-(Self.maxTTL - 60))
            )
            return fallback
        }
    }

    func invalidate(accountID: String) {
        entries.removeValue(forKey: accountID)
    }
}
