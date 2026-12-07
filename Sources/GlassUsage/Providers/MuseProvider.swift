import Foundation

/// Plan limits from Meta's Muse Code CLI. `muse usage --json` reports the subscription allowance
/// (5-hour window, weekly window, tier) from the CLI's own sign-in without running a model turn.
/// The token sits in a Keychain item Meta re-locks on every refresh, so the CLI is the only
/// read-only way in; GlassUsage never touches the credentials.
nonisolated enum MuseProvider {
    /// Sign-in metadata (`$MUSE_AUTH_PATH`, else `$XDG_CONFIG_HOME/muse/auth.json`); its presence means Muse Code has been set up.
    static var authFileURL: URL {
        let env = ProcessInfo.processInfo.environment
        if let raw = env["MUSE_AUTH_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            return URL(fileURLWithPath: (raw as NSString).expandingTildeInPath)
        }
        if let xdg = env["XDG_CONFIG_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines), !xdg.isEmpty {
            return URL(fileURLWithPath: (xdg as NSString).expandingTildeInPath).appending(path: "muse/auth.json")
        }
        return URL.homeDirectory.appending(path: ".config/muse/auth.json")
    }

    /// Session transcripts: `$MUSE_SESSIONS_DIR`, else `$XDG_DATA_HOME/muse/sessions` (default `~/.local/share`).
    static var sessionsDirectory: URL {
        let env = ProcessInfo.processInfo.environment
        if let raw = env["MUSE_SESSIONS_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            return URL(fileURLWithPath: (raw as NSString).expandingTildeInPath)
        }
        let data: URL
        if let xdg = env["XDG_DATA_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines), !xdg.isEmpty {
            data = URL(fileURLWithPath: (xdg as NSString).expandingTildeInPath)
        } else {
            data = URL.homeDirectory.appending(path: ".local/share")
        }
        return data.appending(path: "muse/sessions")
    }

    private static let command = "muse usage"

    static func fetch(account: ProviderAccount = .default(for: .muse)) async throws -> ProviderSnapshot {
        guard let muse = await Shell.which("muse") else { throw ProviderError.commandNotFound(.muse, command: "muse") }
        let workDir = AppPaths.supportDirectory.appending(path: "muse-probe", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        let environment = Self.environment(forExecutable: muse, profileDirectory: account.profileDirectoryURL)
        let output = try await Shell.run(muse, ["usage", "--json"], cwd: workDir, environment: environment, timeout: 20)
        guard output.status == 0, let json = parseJSONPayload(output.stdout) else {
            throw ProviderCLI.failure(.muse, command: command, output: output)
        }
        var snapshot = try parseUsage(json, fetchedAt: .now)
        snapshot.accountID = account.id
        return snapshot
    }

    private static func parseJSONPayload(_ stdout: String) -> JSON? {
        if let json = try? JSON(data: Data(stdout.utf8)) { return json }
        guard let start = stdout.firstIndex(of: "{"), let end = stdout.lastIndex(of: "}"), start < end else { return nil }
        return try? JSON(data: Data(stdout[start...end].utf8))
    }

    static func signIn(profileDirectory: URL) async throws {
        try FileManager.default.createDirectory(at: profileDirectory, withIntermediateDirectories: true)
        await Shell.clearCommandMisses()
        guard let muse = await Shell.which("muse") else {
            throw ProviderError.commandNotFound(.muse, command: "muse")
        }
        let environment = Self.environment(forExecutable: muse, profileDirectory: profileDirectory)
        let output = try await Shell.run(muse, ["login"], cwd: profileDirectory, environment: environment, timeout: 300)
        guard output.status == 0 else {
            throw ProviderCLI.failure(.muse, command: "muse login", output: output)
        }
    }

    private static func environment(forExecutable muse: String, profileDirectory: URL?) -> [String: String] {
        var extra = ["MUSE_NO_AUTO_UPDATE": "1"]
        if let profileDir = profileDirectory?.standardizedFileURL {
            extra["MUSE_AUTH_PATH"] = profileDir.appending(path: "auth.json").path
            extra["MUSE_SESSIONS_DIR"] = profileDir.appending(path: "sessions").path
            extra["XDG_CONFIG_HOME"] = profileDir.path
        }
        return Shell.environment(forExecutable: muse, extra: extra)
    }

    /// `{"allowance": {"tier", "window": {"usedPercent", "resetsAtMs", "windowDurationMins"?}, "weekly": {…}}}`.
    /// A null allowance (API-key login, no subscription) means there are no plan limits to show.
    static func parseUsage(_ json: JSON, fetchedAt: Date) throws -> ProviderSnapshot {
        let allowance = json["allowance"]
        func window(_ node: JSON, key: String, title: String, defaultMinutes: Double) -> UsageWindow? {
            guard let percent = node["usedPercent"].double else { return nil }
            let reportedMinutes = node["windowDurationMins"].double
            let minutes = (reportedMinutes ?? 0) > 0 ? reportedMinutes! : defaultMinutes
            return UsageWindow(key: key, title: title, percent: percent,
                               resetsAt: node["resetsAtMs"].double.map { Date(timeIntervalSince1970: $0 / 1000) },
                               duration: minutes * 60)
        }
        // An idle 5-hour window is omitted, so the weekly window can arrive alone.
        let windows = [
            window(allowance["window"], key: "session", title: "Session", defaultMinutes: 300),
            window(allowance["weekly"], key: "weekly", title: "Weekly", defaultMinutes: 7 * 24 * 60),
        ].compactMap { $0 }
        guard !windows.isEmpty else { throw ProviderError.noQuota(.muse) }
        return ProviderSnapshot(provider: .muse, plan: allowance["tier"].string.flatMap(planName),
                                windows: windows, fetchedAt: fetchedAt)
    }

    /// "Muse Code Power Usage" → "Power".
    static func planName(_ tier: String) -> String? {
        let name = tier.replacing(/(?i)^muse code\s+/, with: "").replacing(/(?i)\s+usage$/, with: "")
        return name.isEmpty ? nil : name
    }
}
