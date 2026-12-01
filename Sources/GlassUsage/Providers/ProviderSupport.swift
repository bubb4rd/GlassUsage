import Foundation

/// Lenient accessors over `JSONSerialization` output; provider payloads add keys often.
nonisolated struct JSON: @unchecked Sendable {
    let raw: Any?

    init(_ raw: Any?) { self.raw = raw is NSNull ? nil : raw }

    init(data: Data) throws {
        self.init(try JSONSerialization.jsonObject(with: data))
    }

    subscript(key: String) -> JSON { JSON((raw as? [String: Any])?[key]) }

    var array: [JSON] { (raw as? [Any])?.map(JSON.init) ?? [] }
    var string: String? { raw as? String }
    var double: Double? { (raw as? NSNumber).flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? nil : $0.doubleValue } }
    var bool: Bool? { raw as? Bool }
    var exists: Bool { raw != nil }

    /// ISO-8601 with any number of fractional digits (Anthropic sends microseconds).
    var isoDate: Date? {
        guard let string else { return nil }
        if let parsed = Self.parseFastISO8601(string) { return parsed }
        let trimmed = string.replacing(/\.\d+/, with: "")
        return try? Date(trimmed, strategy: .iso8601)
    }

    /// Zero-allocation ASCII parser for standard ISO-8601 timestamps (`YYYY-MM-DD[T ]HH:MM:SS(.frac)?(Z|[+-]HH:?MM)`).
    static func parseFastISO8601(_ string: String) -> Date? {
        let bytes = string.utf8
        let count = bytes.count
        guard count >= 20 else { return nil }

        var idx = bytes.startIndex
        @inline(__always) func readByte() -> UInt8? {
            guard idx < bytes.endIndex else { return nil }
            let b = bytes[idx]
            bytes.formIndex(after: &idx)
            return b
        }
        @inline(__always) func readDigits(_ n: Int) -> Int? {
            var value = 0
            for _ in 0..<n {
                guard let b = readByte(), b >= 0x30, b <= 0x39 else { return nil }
                value = value * 10 + Int(b - 0x30)
            }
            return value
        }

        guard let year = readDigits(4),
              readByte() == 0x2D, // '-'
              let month = readDigits(2), month >= 1, month <= 12,
              readByte() == 0x2D, // '-'
              let day = readDigits(2), day >= 1,
              let sep = readByte(), sep == 0x54 || sep == 0x74 || sep == 0x20, // 'T', 't', ' '
              let hour = readDigits(2), hour <= 23,
              readByte() == 0x3A, // ':'
              let minute = readDigits(2), minute <= 59,
              readByte() == 0x3A, // ':'
              let second = readDigits(2), second <= 59
        else { return nil }

        // Validate day-of-month (including leap years).
        let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
        let maxDay: Int = switch month {
        case 2: isLeap ? 29 : 28
        case 4, 6, 9, 11: 30
        default: 31
        }
        guard day <= maxDay else { return nil }

        guard var next = readByte() else { return nil }
        // Skip optional fractional seconds (matching `replacing(/\.\d+/, with: "")`).
        if next == 0x2E { // '.'
            var sawDigit = false
            while true {
                guard let b = readByte() else { return nil }
                if b >= 0x30 && b <= 0x39 {
                    sawDigit = true
                } else {
                    next = b
                    break
                }
            }
            guard sawDigit else { return nil }
        }

        let tzOffsetSeconds: Int
        if next == 0x5A || next == 0x7A { // 'Z' or 'z'
            guard idx == bytes.endIndex else { return nil }
            tzOffsetSeconds = 0
        } else if next == 0x2B || next == 0x2D { // '+' or '-'
            let sign = next == 0x2B ? 1 : -1
            guard let tzHour = readDigits(2), tzHour <= 23 else { return nil }
            let tzMinute: Int
            if idx == bytes.endIndex {
                tzMinute = 0
            } else {
                if bytes[idx] == 0x3A { bytes.formIndex(after: &idx) } // optional ':'
                guard let m = readDigits(2), m <= 59, idx == bytes.endIndex else { return nil }
                tzMinute = m
            }
            tzOffsetSeconds = sign * (tzHour * 3600 + tzMinute * 60)
        } else {
            return nil
        }

        // Howard Hinnant's civil-from-days formula (exact days since 1970-01-01).
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let mp = month + (month > 2 ? -3 : 9)
        let doy = (153 * mp + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = era * 146_097 + doe - 719_468
        let timestamp = Double(days * 86_400 + hour * 3600 + minute * 60 + second - tzOffsetSeconds)
        return Date(timeIntervalSince1970: timestamp)
    }
}

nonisolated enum HTTP {
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.httpAdditionalHeaders = ["Accept": "application/json"]
        return URLSession(configuration: config)
    }()

    static func get(_ url: URL, headers: [String: String], provider: ProviderID) async throws -> JSON {
        var request = URLRequest(url: url)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 200..<300: break
        case 401, 403: throw ProviderError.unauthorized(provider)
        case 429: throw ProviderError.rateLimited(until: retryDate((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After")))
        default: throw ProviderError.http(status)
        }
        do { return try JSON(data: data) } catch { throw ProviderError.malformed("not JSON") }
    }

    /// A `Retry-After` header, given either as seconds or as an HTTP date.
    static func retryDate(_ header: String?, now: Date = .now) -> Date? {
        guard let value = header?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        if let seconds = TimeInterval(value) { return now.addingTimeInterval(max(seconds, 0)) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value)
    }
}

nonisolated enum Shell {
    struct Output: Sendable {
        let status: Int32
        let stdout: String
        let stderr: String
    }

    /// Runs a process off the main actor. After `timeout` it's asked to quit, then killed. Output is collected as
    /// it arrives rather than read to the end: a helper the CLI started (a language server, a Node worker) can
    /// keep the pipes open long after the CLI is gone, and reading to their end would then never return.
    @concurrent
    static func run(_ executable: String, _ arguments: [String], cwd: URL? = nil,
                    environment: [String: String]? = nil, timeout: TimeInterval = 15) async throws -> Output {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let cwd { process.currentDirectoryURL = cwd }
        if let environment { process.environment = environment }
        let stdout = PipeReader()
        let stderr = PipeReader()
        process.standardOutput = stdout.pipe
        process.standardError = stderr.pipe
        process.standardInput = FileHandle.nullDevice

        let watchdog = Task {
            try await Task.sleep(for: .seconds(timeout))
            guard process.isRunning else { return }
            process.terminate()
            try await Task.sleep(for: .seconds(2))
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        defer { watchdog.cancel() }
        try Task.checkCancellation()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (exited: CheckedContinuation<Void, Error>) in
                guard !Task.isCancelled else {
                    exited.resume(throwing: CancellationError())
                    return
                }
                process.terminationHandler = { _ in exited.resume() }
                do {
                    try process.run()
                    if Task.isCancelled, process.isRunning { process.terminate() }
                } catch {
                    exited.resume(throwing: error)
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
        // The pipes close as the process exits, unless something it started still holds them: wake immediately
        // on EOF and cap waiting at 1 second.
        if !(stdout.isAtEnd && stderr.isAtEnd) {
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    await stdout.waitForEOF()
                    await stderr.waitForEOF()
                }
                group.addTask {
                    try? await Task.sleep(for: .seconds(1))
                }
                await group.next()
                group.cancelAll()
            }
        }
        return Output(status: process.terminationStatus, stdout: String(decoding: stdout.finish(), as: UTF8.self),
                      stderr: String(decoding: stderr.finish(), as: UTF8.self))
    }

    /// Process environment with `executable`'s bin directory prepended to `PATH` so Node/runtime helpers resolve.
    static func environment(forExecutable executable: String, extra: [String: String] = [:]) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let binDir = URL(fileURLWithPath: executable).deletingLastPathComponent().path
        env["PATH"] = [binDir, "/opt/homebrew/bin", "/usr/local/bin", env["PATH"] ?? "/usr/bin:/bin"]
            .joined(separator: ":")
        for (key, value) in extra { env[key] = value }
        return env
    }

    /// Collects a pipe's output as it arrives, until its end or until `finish`.
    private final class PipeReader: @unchecked Sendable {
        let pipe = Pipe()
        private let lock = NSLock()
        private var data = Data()
        private var ended = false
        private var waitCancelled = false
        private var waiter: CheckedContinuation<Void, Never>?

        init() {
            pipe.fileHandleForReading.readabilityHandler = { [self] handle in
                let chunk = handle.availableData
                let toResume: CheckedContinuation<Void, Never>? = lock.withLock {
                    if chunk.isEmpty {
                        ended = true
                        let w = waiter
                        waiter = nil
                        return w
                    } else {
                        data.append(chunk)
                        return nil
                    }
                }
                if chunk.isEmpty { handle.readabilityHandler = nil }
                toResume?.resume()
            }
        }

        var isAtEnd: Bool { lock.withLock { ended } }

        func waitForEOF() async {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let resumeNow: Bool = lock.withLock {
                        if ended || waitCancelled { return true }
                        waiter = continuation
                        return false
                    }
                    if resumeNow { continuation.resume() }
                }
            } onCancel: {
                let toResume: CheckedContinuation<Void, Never>? = lock.withLock {
                    waitCancelled = true
                    let w = waiter
                    waiter = nil
                    return w
                }
                toResume?.resume()
            }
        }

        func finish() -> Data {
            pipe.fileHandleForReading.readabilityHandler = nil
            let (result, toResume): (Data, CheckedContinuation<Void, Never>?) = lock.withLock {
                let w = waiter
                waiter = nil
                return (data, w)
            }
            toResume?.resume()
            return result
        }
    }

    /// Resolves a CLI the way the user's terminal would (nvm, Homebrew, ~/.local/bin…). Remembered, so the
    /// login-shell lookup doesn't run on every refresh.
    static func which(_ command: String) async -> String? {
        await CommandPaths.shared.resolve(command)
    }

    fileprivate static func lookUp(_ command: String) async -> String? {
        let home = URL.homeDirectory.path
        let candidates = [
            "\(home)/.local/bin/\(command)",
            "\(home)/.\(command)/local/\(command)",
            "/opt/homebrew/bin/\(command)",
            "/usr/local/bin/\(command)",
        ]
        if let hit = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) { return hit }
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        guard let output = try? await run(shell, ["-lic", "command -v \(command)"], timeout: 10) else { return nil }
        let path = output.stdout.split(separator: "\n").last.map(String.init)?.trimmingCharacters(in: .whitespaces)
        guard let path, path.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return path
    }
}

/// Where each CLI was last found. A found path is reused while it stays executable; a miss is retried
/// after a few minutes, so installing a CLI is picked up without restarting GlassUsage.
private actor CommandPaths {
    static let shared = CommandPaths()
    private static let missRetry: TimeInterval = 10 * 60

    private var found: [String: String] = [:]
    private var missedAt: [String: Date] = [:]

    func resolve(_ command: String) async -> String? {
        if let path = found[command], FileManager.default.isExecutableFile(atPath: path) { return path }
        if let missed = missedAt[command], Date.now.timeIntervalSince(missed) < Self.missRetry { return nil }
        let path = await Shell.lookUp(command)
        found[command] = path
        missedAt[command] = path == nil ? .now : nil
        return path
    }
}

/// Limits read through a provider's own CLI (`agy -p /usage`, `muse usage`): the CLI owns the
/// sign-in and its refresh, so GlassUsage never touches the credentials.
nonisolated enum ProviderCLI {
    /// Maps a failed run to "not signed in" when the CLI says so, otherwise to its first error line.
    static func failure(_ provider: ProviderID, command: String, output: Shell.Output) -> ProviderError {
        let text = output.stderr + "\n" + output.stdout
        let lowered = text.lowercased()
        let signInPhrases = ["not logged in", "not signed in", "log in", "sign in", "login", "unauthenticated", "authentication required"]
        if signInPhrases.contains(where: lowered.contains) { return .notSignedIn(provider) }
        let line = text.split(whereSeparator: \.isNewline).lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && !$0.hasPrefix("{") }
        guard let line else { return .commandFailed("`\(command)` failed (exit \(output.status)).") }
        return .commandFailed("`\(command)` failed: \(line.prefix(120))")
    }
}
