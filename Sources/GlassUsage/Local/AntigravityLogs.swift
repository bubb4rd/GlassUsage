import Foundation
import SQLite3

/// Token usage from Antigravity conversation databases, one SQLite file per conversation.
///
/// Usage records (2 input without cache reads, 3 output, 4 cache writes, 5 cache reads, 9/10 thinking
/// and response output, 1 model id, 11/12/7 response ids) appear in two tables, often both:
/// - `gen_metadata.data`: field 1 is the call; 1.4 its usage, 1.17[].2 retries, 1.19/1.21 model id and
///   name, 1.9.4 its time, and the 1.20 label `last_step_index` the step it answered.
/// - `steps.metadata`: 9 usage, 28[].2 retries, 24.12/24.8 model id and name, 8 or 1 its time.
/// `trajectory_metadata_blob.data` holds the conversation's start time (2) and workspace URI (7, also 1.1).
/// Copies of one call share a response id, so each is counted once.
nonisolated enum AntigravityLogs {
    /// T3 Code's home directory (`$T3CODE_HOME`, defaulting to `~/.t3`).
    static var t3HomeDirectory: URL {
        if let raw = ProcessInfo.processInfo.environment["T3CODE_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return URL(fileURLWithPath: (raw as NSString).expandingTildeInPath)
        }
        return URL.homeDirectory.appending(path: ".t3")
    }

    /// T3 Code runs Antigravity with `GEMINI_HOME` at `<T3 home>/userdata/providers/antigravity/<sha256(instance id)>`,
    /// one profile per account, each keeping its history under `antigravity-acp/`.
    static var t3ProfilesDirectory: URL {
        t3HomeDirectory.appending(path: "userdata/providers/antigravity", directoryHint: .isDirectory)
    }

    /// Auxiliary folder T3 Code mounts alongside the project so Antigravity can read pasted attachments.
    static var t3AttachmentsPath: String {
        t3HomeDirectory.appending(path: "userdata/attachments").standardizedFileURL.path
    }

    /// Dated scratch folders T3 Code creates for "No project" threads.
    static var t3ScratchPath: String {
        t3HomeDirectory.appending(path: "scratch").standardizedFileURL.path
    }

    /// The Antigravity CLI, ACP runtime, desktop app and IDE share one conversation format, each in its own app
    /// data folder (`~/.gemini/antigravity-backup` only holds copies). Plus every T3 Code Antigravity account.
    static func conversationDirectories(home: URL = URL.homeDirectory, t3Profiles: URL = t3ProfilesDirectory) -> [URL] {
        let gemini = home.appending(path: ".gemini", directoryHint: .isDirectory)
        var directories = ["antigravity-cli", "antigravity-acp", "antigravity", "antigravity-ide"].map {
            gemini.appending(path: "\($0)/conversations", directoryHint: .isDirectory)
        }
        let profiles = (try? FileManager.default.contentsOfDirectory(at: t3Profiles, includingPropertiesForKeys: nil)) ?? []
        for profile in profiles {
            directories.append(profile.appending(path: "antigravity-acp/conversations", directoryHint: .isDirectory))
        }
        return directories
    }

    struct Record: Equatable {
        let id: String?
        let modelID: Int
        /// Nil when the row names no model, or a retry ran a different model than its row.
        let model: String?
        let tokens: TokenCounts
    }

    struct Metadata: Equatable {
        var records: [Record]
        var at: Date?
        var lastStepIndex: Int?
        /// The `gen_metadata.idx` a step belongs to (from `steps.metadata` field 20.3; 0 when omitted in proto3).
        var generationIndex: Int? = nil
        /// The row's own model, for naming model-less records elsewhere in the conversation.
        var modelID: Int
        var model: String?
    }

    private struct GenerationTokenKey: Hashable {
        let generationIndex: Int64
        let tokens: TokenCounts
    }

    static func entries(in url: URL) -> [UsageEntry] {
        entriesResult(in: url) ?? []
    }

    /// Returns `nil` when SQLite cannot open or finish reading the database (e.g. transient `SQLITE_BUSY`),
    /// so callers can preserve cached entries instead of poisoning the cache with `[]`.
    static func entriesResult(in url: URL) -> [UsageEntry]? {
        var db: OpaquePointer?
        // With a write-ahead log, open read-only so its recent calls are read too. Without one (the writer
        // closed cleanly), read-only would need to create `-shm`, so open immutable: nothing is pending.
        let hasLog = FileManager.default.fileExists(atPath: url.path + "-wal")
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.queryItems = [URLQueryItem(name: hasLog ? "mode" : "immutable", value: hasLog ? "ro" : "1")]
        guard let uri = components.string,
              sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1000)

        var tables = Set<String>()
        guard query(db, "SELECT name FROM sqlite_master WHERE type = 'table'", row: { row in
            if let name = sqlite3_column_text(row, 0) { tables.insert(String(cString: name)) }
        }) else { return nil }
        var nameCache: [ModelNameKey: String?] = [:]
        var generations: [(idx: Int64, metadata: Metadata)] = []
        if tables.contains("gen_metadata") {
            guard query(db, "SELECT idx, data FROM gen_metadata ORDER BY idx", row: { row in
                if let metadata = generation(blob(row, 1), nameCache: &nameCache) {
                    generations.append((sqlite3_column_int64(row, 0), metadata))
                }
            }) else { return nil }
        }
        var steps: [(idx: Int64, metadata: Metadata)] = []
        if tables.contains("steps") {
            guard query(db, "SELECT idx, metadata FROM steps WHERE metadata IS NOT NULL ORDER BY idx", row: { row in
                if let metadata = step(blob(row, 1), nameCache: &nameCache) {
                    steps.append((sqlite3_column_int64(row, 0), metadata))
                }
            }) else { return nil }
        }
        var conversationTime: Date?
        var project: String?
        if tables.contains("trajectory_metadata_blob") {
            let attachmentsPath = t3AttachmentsPath
            guard query(db, "SELECT data FROM trajectory_metadata_blob", row: { row in
                let metadata = ProtoMessage(blob(row, 0))
                if conversationTime == nil { conversationTime = metadata.message(2).flatMap(timestamp) }
                if project == nil { project = workspace(metadata, attachmentsPath: attachmentsPath) }
            }) else { return nil }
        }
        conversationTime = conversationTime
            ?? (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        guard let conversationTime else { return [] }

        let stepTimes = Dictionary(steps.map { ($0.idx, $0.metadata.at) }, uniquingKeysWith: { first, _ in first })
        var models: [Int: String] = [:]
        for (_, metadata) in generations + steps where metadata.modelID > 0 {
            if let model = metadata.model, models[metadata.modelID] == nil { models[metadata.modelID] = model }
        }

        // Map each generation index to its resolved model, and remember the conversation's sole model
        // (if any) so model-less checkpoint/compaction steps (`step_type = 23`) resolve cleanly.
        var genModels: [Int64: String] = [:]
        var distinctModels = Set<String>()
        for (idx, metadata) in generations {
            if let model = metadata.model ?? models[metadata.modelID] {
                genModels[idx] = model
                distinctModels.insert(model)
            }
        }
        for (_, metadata) in steps {
            if let model = metadata.model ?? models[metadata.modelID] {
                distinctModels.insert(model)
            }
        }
        let soleConversationModel = distinctModels.count == 1 ? distinctModels.first : nil

        let conversation = url.deletingPathExtension().lastPathComponent
        var seen = Set<String>()
        var genTokenCounts: [GenerationTokenKey: Int] = [:]
        var entries: [UsageEntry] = []
        // Generations first: they name the model where steps from the Antigravity CLI don't.
        for (idx, metadata) in generations {
            var at = metadata.at
            if at == nil, let last = metadata.lastStepIndex.map(Int64.init) {
                at = (stepTimes[last + 1] ?? nil) ?? (stepTimes[last] ?? nil)
            }
            for (attempt, record) in metadata.records.enumerated() {
                let key = "agy:" + (record.id ?? "\(conversation):gen:\(idx):\(attempt)")
                guard seen.insert(key).inserted else { continue }
                if record.id == nil {
                    genTokenCounts[GenerationTokenKey(generationIndex: idx, tokens: record.tokens), default: 0] += 1
                }
                let model = record.model ?? models[record.modelID]
                    ?? (record.modelID > 0 ? "antigravity-model-\(record.modelID)" : "antigravity")
                entries.append(UsageEntry(key: key, at: at ?? conversationTime, provider: .antigravity,
                                          source: .antigravity, model: model, tokens: record.tokens,
                                          cacheWrite1h: 0, recordedCost: nil, project: project))
            }
        }

        var lastStepModel: String?
        for (idx, metadata) in steps {
            if let stepModel = metadata.model ?? models[metadata.modelID] {
                lastStepModel = stepModel
            }
            for (attempt, record) in metadata.records.enumerated() {
                if record.id == nil, let genIdx = metadata.generationIndex.map(Int64.init) {
                    let tokenKey = GenerationTokenKey(generationIndex: genIdx, tokens: record.tokens)
                    if let remaining = genTokenCounts[tokenKey], remaining > 0 {
                        genTokenCounts[tokenKey] = remaining - 1
                        continue
                    }
                }
                let key = "agy:" + (record.id ?? "\(conversation):step:\(idx):\(attempt)")
                guard seen.insert(key).inserted else { continue }
                var model = record.model ?? models[record.modelID]
                if model == nil && record.modelID == 0 {
                    // Compaction/checkpoint steps omit model metadata but reuse the surrounding turn's KV cache.
                    if let genIdx = metadata.generationIndex.map(Int64.init) {
                        model = genModels[genIdx] ?? genModels[genIdx - 1]
                    }
                    model = model ?? lastStepModel ?? soleConversationModel
                }
                let resolvedModel = model ?? (record.modelID > 0 ? "antigravity-model-\(record.modelID)" : "antigravity")
                entries.append(UsageEntry(key: key, at: metadata.at ?? conversationTime, provider: .antigravity,
                                          source: .antigravity, model: resolvedModel, tokens: record.tokens,
                                          cacheWrite1h: 0, recordedCost: nil, project: project))
            }
        }
        return entries
    }

    private struct ModelNameKey: Hashable {
        let id: String?
        let name: String?
        let placeholder: String?
    }

    private static func cachedModelName(id: String?, name: String?, placeholder: String? = nil,
                                        cache: inout [ModelNameKey: String?]) -> String? {
        let key = ModelNameKey(id: id, name: name, placeholder: placeholder)
        if let existing = cache[key] { return existing }
        let resolved = modelName(id: id, name: name, placeholder: placeholder)
        cache[key] = .some(resolved)
        return resolved
    }

    /// The folder a conversation ran in, from its `trajectory_metadata_blob` row.
    /// Field 7 (and fallback 1[].1) can repeat when a host mounts an auxiliary folder such as T3 Code's
    /// `userdata/attachments` alongside the project; take the first real project folder.
    static func workspace(_ metadata: ProtoMessage, attachmentsPath: String = t3AttachmentsPath) -> String? {
        var directURIs: [String] = []
        var fallbackURIs: [String] = []
        metadata.forEach { field, value in
            guard case .bytes(let slice) = value else { return }
            if field == 7 {
                if !slice.isEmpty { directURIs.append(String(decoding: slice, as: UTF8.self)) }
            } else if field == 1 {
                if let uri = ProtoMessage(slice).string(1) { fallbackURIs.append(uri) }
            }
        }
        let prefix = attachmentsPath + "/"
        for uri in directURIs + fallbackURIs {
            guard let url = URL(string: uri), url.isFileURL else { continue }
            let path = url.standardizedFileURL.path
            if path != attachmentsPath && !path.hasPrefix(prefix) { return path }
        }
        return nil
    }

    /// One `gen_metadata.data` blob.
    static func generation(_ blob: ArraySlice<UInt8>) -> Metadata? {
        var cache: [ModelNameKey: String?] = [:]
        return generation(blob, nameCache: &cache)
    }

    private static func generation(_ blob: ArraySlice<UInt8>, nameCache: inout [ModelNameKey: String?]) -> Metadata? {
        guard let call = ProtoMessage(blob).message(1) else { return nil }
        var modelID3 = 0
        var lastField4: ArraySlice<UInt8>?
        var usageBlobs: [ArraySlice<UInt8>] = []
        var retryBlobs: [ArraySlice<UInt8>] = []
        var timeContainer: ArraySlice<UInt8>?
        var modelIDStr: ArraySlice<UInt8>?
        var modelNameStr: ArraySlice<UInt8>?
        var placeholder: String?
        var lastStep: Int?

        call.forEach { field, value in
            switch (field, value) {
            case (3, .varint(let v)):
                modelID3 = Int(truncatingIfNeeded: v)
            case (4, .bytes(let b)):
                lastField4 = b
                usageBlobs.append(b)
            case (9, .bytes(let b)):
                timeContainer = b
            case (17, .bytes(let b)):
                retryBlobs.append(b)
            case (19, .bytes(let b)):
                modelIDStr = b
            case (20, .bytes(let b)):
                if placeholder == nil || lastStep == nil {
                    var labelKey: ArraySlice<UInt8>?
                    var labelVal: ArraySlice<UInt8>?
                    ProtoMessage(b).forEach { lf, lv in
                        guard case .bytes(let lb) = lv else { return }
                        if lf == 1 { labelKey = lb } else if lf == 2 { labelVal = lb }
                    }
                    if let lk = labelKey, let lv = labelVal, !lv.isEmpty {
                        let keyStr = String(decoding: lk, as: UTF8.self)
                        if placeholder == nil, keyStr == "model_enum" {
                            placeholder = String(decoding: lv, as: UTF8.self)
                        } else if lastStep == nil, keyStr == "last_step_index" {
                            lastStep = Int(String(decoding: lv, as: UTF8.self))
                        }
                    }
                }
            case (21, .bytes(let b)):
                modelNameStr = b
            default:
                break
            }
        }

        let idStr = modelIDStr.flatMap { $0.isEmpty ? nil : String(decoding: $0, as: UTF8.self) }
        let nameStr = modelNameStr.flatMap { $0.isEmpty ? nil : String(decoding: $0, as: UTF8.self) }
        let model = cachedModelName(id: idStr, name: nameStr, placeholder: placeholder, cache: &nameCache)
        let modelID = modelID3 != 0 ? modelID3 : (lastField4.map { ProtoMessage($0).int(1) } ?? 0)
        let at = timeContainer.flatMap { ProtoMessage($0).message(4) }.flatMap(timestamp)
        return Metadata(records: decodeRecords(usageBlobs: usageBlobs, retryBlobs: retryBlobs, modelID: modelID, model: model),
                        at: at, lastStepIndex: lastStep, modelID: modelID, model: model)
    }

    /// One `steps.metadata` blob.
    static func step(_ blob: ArraySlice<UInt8>) -> Metadata? {
        var cache: [ModelNameKey: String?] = [:]
        return step(blob, nameCache: &cache)
    }

    private static func step(_ blob: ArraySlice<UInt8>, nameCache: inout [ModelNameKey: String?]) -> Metadata? {
        var time1: ArraySlice<UInt8>?
        var time8: ArraySlice<UInt8>?
        var usageBlobs: [ArraySlice<UInt8>] = []
        var retryBlobs: [ArraySlice<UInt8>] = []
        var infoBlob: ArraySlice<UInt8>?
        var linkBlob: ArraySlice<UInt8>?
        var stepModelID = 0
        var modelWrapperBlob: ArraySlice<UInt8>?

        ProtoMessage(blob).forEach { field, value in
            switch (field, value) {
            case (1, .bytes(let b)): time1 = b
            case (8, .bytes(let b)): time8 = b
            case (9, .bytes(let b)): usageBlobs.append(b)
            case (11, .varint(let v)): stepModelID = Int(truncatingIfNeeded: v)
            case (13, .bytes(let b)): modelWrapperBlob = b
            case (20, .bytes(let b)): linkBlob = b
            case (24, .bytes(let b)): infoBlob = b
            case (28, .bytes(let b)): retryBlobs.append(b)
            default: break
            }
        }

        var modelID = 0
        var idBytes: ArraySlice<UInt8>?
        var nameBytes: ArraySlice<UInt8>?
        if let infoBlob {
            ProtoMessage(infoBlob).forEach { field, value in
                switch (field, value) {
                case (1, .varint(let v)): modelID = Int(truncatingIfNeeded: v)
                case (8, .bytes(let b)): nameBytes = b
                case (12, .bytes(let b)): idBytes = b
                default: break
                }
            }
        }
        if modelID == 0 {
            modelID = stepModelID != 0 ? stepModelID : (modelWrapperBlob.map { ProtoMessage($0).int(1) } ?? 0)
        }
        let generationIndex = linkBlob.map { ProtoMessage($0).int(3) }
        let idStr = idBytes.flatMap { $0.isEmpty ? nil : String(decoding: $0, as: UTF8.self) }
        let nameStr = nameBytes.flatMap { $0.isEmpty ? nil : String(decoding: $0, as: UTF8.self) }
        let model = cachedModelName(id: idStr, name: nameStr, cache: &nameCache)
        let at = (time8 ?? time1).flatMap { timestamp(ProtoMessage($0)) }
        return Metadata(records: decodeRecords(usageBlobs: usageBlobs, retryBlobs: retryBlobs, modelID: modelID, model: model),
                        at: at, lastStepIndex: nil, generationIndex: generationIndex, modelID: modelID, model: model)
    }

    private static func decodeRecords(usageBlobs: [ArraySlice<UInt8>], retryBlobs: [ArraySlice<UInt8>],
                                      modelID: Int, model: String?) -> [Record] {
        func parseUsage(_ slice: ArraySlice<UInt8>) -> Record? {
            var usageModel = 0
            var input = 0
            var output3 = 0
            var cacheWrite = 0
            var cacheRead = 0
            var output9 = 0
            var output10 = 0
            var id7: ArraySlice<UInt8>?
            var id11: ArraySlice<UInt8>?
            var id12: ArraySlice<UInt8>?

            ProtoMessage(slice).forEach { field, value in
                switch (field, value) {
                case (1, .varint(let v)): usageModel = Int(clamping: v)
                case (2, .varint(let v)): input = Int(clamping: v)
                case (3, .varint(let v)): output3 = Int(clamping: v)
                case (4, .varint(let v)): cacheWrite = Int(clamping: v)
                case (5, .varint(let v)): cacheRead = Int(clamping: v)
                case (7, .bytes(let b)): id7 = b
                case (9, .varint(let v)): output9 = Int(clamping: v)
                case (10, .varint(let v)): output10 = Int(clamping: v)
                case (11, .bytes(let b)): id11 = b
                case (12, .bytes(let b)): id12 = b
                default: break
                }
            }
            // Output includes thinking; take the parts' sum when a runtime reports only those.
            let (partsSum, overflow) = output9.addingReportingOverflow(output10)
            let tokens = TokenCounts(input: input, output: max(output3, overflow ? Int.max : partsSum),
                                     cacheRead: cacheRead, cacheWrite: cacheWrite)
            guard tokens.total > 0 else { return nil }
            let idSlice = [id11, id12, id7].compactMap { $0 }.first { !$0.isEmpty }
            let id = idSlice.map { String(decoding: $0, as: UTF8.self) }
            return Record(id: id,
                          modelID: usageModel != 0 ? usageModel : modelID,
                          model: usageModel == 0 || usageModel == modelID ? model : nil,
                          tokens: tokens)
        }

        var primary: [Record] = []
        primary.reserveCapacity(usageBlobs.count)
        for blob in usageBlobs {
            if let record = parseUsage(blob) { primary.append(record) }
        }

        var retries: [Record] = []
        retries.reserveCapacity(retryBlobs.count)
        for retry in retryBlobs {
            var nested: ArraySlice<UInt8>?
            ProtoMessage(retry).forEach { field, value in
                if field == 2, case .bytes(let b) = value { nested = b }
            }
            if let nested, let record = parseUsage(nested) { retries.append(record) }
        }

        guard !retries.isEmpty else { return primary }
        guard let main = primary.last else { return retries }

        // Antigravity stores per-attempt usage in field 17 / 28 alongside the call's total usage in
        // field 4 / 9: a single attempt duplicates `main`, and multiple attempts sum to `main`.
        // Older runtimes happened to dedupe via response ID; newer BYOM calls omit response IDs.
        if retries.count == 1, retries[0].tokens == main.tokens,
           retries[0].id == nil || main.id == nil || retries[0].id == main.id {
            let merged = Record(
                id: main.id ?? retries[0].id,
                modelID: main.modelID != 0 ? main.modelID : retries[0].modelID,
                model: main.model ?? retries[0].model,
                tokens: main.tokens
            )
            primary[primary.count - 1] = merged
            return primary
        }

        var retrySum = TokenCounts()
        for record in retries { retrySum += record.tokens }
        if retries.count > 1, retrySum == main.tokens {
            return Array(primary.dropLast()) + retries
        }

        // Distinct billed retries (e.g. T3 Code step-only retries with separate response IDs).
        let distinctRetries = retries.filter { retry in
            !(retry.tokens == main.tokens && (retry.id == nil || main.id == nil || retry.id == main.id))
        }
        return primary + distinctRetries
    }

    /// Prefers a catalog-style id ("gemini-3.8-flash-n") and falls back to the display name
    /// ("Claude 5.5 Opus (Thinking)" → "claude-opus-5-5-thinking"), then to a known placeholder, skipping
    /// placeholders ("MODEL_…") and config ids ("gemini-pro-default") when that names the model.
    static func modelName(id: String?, name: String?, placeholder: String? = nil) -> String? {
        let candidates = [id, name].compactMap { raw -> String? in
            guard var model = raw?.trimmingCharacters(in: .whitespaces).lowercased(), !model.isEmpty else { return nil }
            model = model.replacing(/\s*\(([^)]*)\)$/) { "-\($0.1)" }.replacing(/\s+/, with: "-")
            if model.hasPrefix("claude-") {
                model = model.replacing(/^claude-(\d+(?:\.\d+)?)-(fable|sonnet|opus|haiku)/) { "claude-\($0.2)-\($0.1)" }
                    .replacing(".", with: "-")
            }
            return model
        }
        return candidates.first { $0.contains(/^(?:gemini-\d|claude-(?:fable|sonnet|opus|haiku)-\d|gpt-|o[134](?:-|$))/) }
            ?? placeholder.flatMap { placeholderModels[$0] }
            ?? candidates.first { !$0.hasPrefix("model_") && !$0.hasPrefix("model-") }
    }

    /// The desktop app names its models only by placeholder and config id ("gemini-pro-default"). These are
    /// its own catalog's models as of app 2.19.1 (per codeburn); a later build can repoint a placeholder.
    private static let placeholderModels: [String: String] = [
        "MODEL_PLACEHOLDER_M16": "gemini-3.1-pro-high",
        "MODEL_PLACEHOLDER_M37": "gemini-3.1-pro-high",
        "MODEL_PLACEHOLDER_M36": "gemini-3.1-pro-low",
        "MODEL_PLACEHOLDER_M84": "gemini-3.5-flash-high",
        "MODEL_PLACEHOLDER_M18": "gemini-3-flash",
        "MODEL_PLACEHOLDER_M35": "claude-sonnet-4-6",
        "MODEL_PLACEHOLDER_M26": "claude-opus-4-6-thinking",
    ]

    private static func timestamp(_ stamp: ProtoMessage) -> Date? {
        var seconds: UInt64?
        var nanos: UInt64 = 0
        stamp.forEach { field, value in
            guard case .varint(let v) = value else { return }
            if field == 1 { seconds = v } else if field == 2 { nanos = v }
        }
        guard let seconds, seconds > 0 else { return nil }
        return Date(timeIntervalSince1970: Double(seconds) + Double(nanos) / 1e9)
    }

    // MARK: SQLite

    @discardableResult
    private static func query(_ db: OpaquePointer?, _ sql: String, row: (OpaquePointer) -> Void) -> Bool {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return false }
        defer { sqlite3_finalize(statement) }
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_ROW {
                row(statement)
            } else {
                return status == SQLITE_DONE
            }
        }
    }

    private static func blob(_ row: OpaquePointer, _ column: Int32) -> ArraySlice<UInt8> {
        let count = Int(sqlite3_column_bytes(row, column))
        guard count > 0, let bytes = sqlite3_column_blob(row, column) else { return [] }
        return ArraySlice(UnsafeRawBufferPointer(start: bytes, count: count))
    }
}

/// Reads protobuf wire format without a schema. Malformed input ends the field list early.
nonisolated struct ProtoMessage {
    enum Value {
        case varint(UInt64)
        case bytes(ArraySlice<UInt8>)
    }

    private let bytes: ArraySlice<UInt8>

    init(_ bytes: ArraySlice<UInt8>) { self.bytes = bytes }

    func forEach(_ body: (Int, Value) -> Void) {
        var i = bytes.startIndex
        while i < bytes.endIndex {
            guard let key = readVarint(&i), key >> 3 > 0 else { return }
            let field = Int(key >> 3)
            switch key & 7 {
            case 0:
                guard let value = readVarint(&i) else { return }
                body(field, .varint(value))
            case 1, 5:
                let width = key & 7 == 1 ? 8 : 4
                guard bytes.endIndex - i >= width else { return }
                i += width
            case 2:
                guard let length = readVarint(&i), length <= UInt64(bytes.endIndex - i) else { return }
                let end = i + Int(length)
                body(field, .bytes(bytes[i..<end]))
                i = end
            default:
                return
            }
        }
    }

    /// Last occurrence, as protobuf merges repeated scalars.
    func varint(_ field: Int) -> UInt64? {
        var result: UInt64?
        forEach { if $0 == field, case .varint(let value) = $1 { result = value } }
        return result
    }

    func int(_ field: Int) -> Int { varint(field).map { Int(truncatingIfNeeded: $0) } ?? 0 }

    func message(_ field: Int) -> ProtoMessage? { messages(field).last }

    func messages(_ field: Int) -> [ProtoMessage] {
        var result: [ProtoMessage] = []
        forEach { if $0 == field, case .bytes(let value) = $1 { result.append(ProtoMessage(value)) } }
        return result
    }

    func string(_ field: Int) -> String? {
        message(field).map { String(decoding: $0.bytes, as: UTF8.self) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    func strings(_ field: Int) -> [String] {
        messages(field).compactMap {
            let text = String(decoding: $0.bytes, as: UTF8.self)
            return text.isEmpty ? nil : text
        }
    }

    private func readVarint(_ i: inout ArraySlice<UInt8>.Index) -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while i < bytes.endIndex, shift < 64 {
            let byte = bytes[i]
            i += 1
            result |= UInt64(byte & 0x7F) << shift
            if byte < 0x80 { return result }
            shift += 7
        }
        return nil
    }
}
