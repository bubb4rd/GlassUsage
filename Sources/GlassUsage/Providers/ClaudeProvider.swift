import CryptoKit
import Foundation

/// Plan limits from Anthropic's OAuth usage endpoint, using Claude Code's existing sign-in.
///
/// Claude Code owns its credentials (and rotates the refresh token), so GlassUsage never
/// refreshes or writes them. When the access token has expired it asks Claude Code to renew
/// it by running the local `/usage` command, which needs no model request.
nonisolated enum ClaudeProvider {
    private static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    static let defaultKeychainService = "Claude Code-credentials"

    struct Credentials: Sendable {
        let accessToken: String
        let expiresAt: Date?
        let plan: String?
        var email: String? = nil

        var isExpired: Bool { expiresAt.map { $0 < .now.addingTimeInterval(60) } ?? false }
    }

    static func fetch(account: ProviderAccount = .default(for: .claude)) async throws -> ProviderSnapshot {
        let configDir = account.profileDirectoryURL
        var credentials = try await CredentialCache.shared.credentials(for: account.id, configDir: configDir)
        if credentials.isExpired {
            await CredentialCache.shared.invalidate(accountID: account.id)
            if await TokenRenewal.shared.renew(accountID: account.id, configDir: configDir) {
                credentials = try await CredentialCache.shared.credentials(for: account.id, configDir: configDir, forceReload: true)
            }
        }
        do {
            return try await fetchUsage(credentials, accountID: account.id)
        } catch ProviderError.unauthorized(.claude) {
            await CredentialCache.shared.invalidate(accountID: account.id)
            // First try reloading directly in case Claude Code already rotated the token externally.
            let reloaded = try? await CredentialCache.shared.credentials(for: account.id, configDir: configDir, forceReload: true)
            if let reloaded, reloaded.accessToken != credentials.accessToken {
                return try await fetchUsage(reloaded, accountID: account.id)
            }
            guard await TokenRenewal.shared.renew(accountID: account.id, configDir: configDir) else {
                throw ProviderError.unauthorized(.claude)
            }
            let renewed = try await CredentialCache.shared.credentials(for: account.id, configDir: configDir, forceReload: true)
            return try await fetchUsage(renewed, accountID: account.id)
        } catch let error as URLError {
            // Offline: a renewal that just failed most likely failed for the same reason, so it shouldn't hold off
            // the next one, which would then show a working sign-in as expired.
            await TokenRenewal.shared.forgetAttempt(accountID: account.id)
            throw error
        }
    }

    /// Launches Claude Code's browser OAuth flow scoped to `profileDirectory` via `CLAUDE_CONFIG_DIR`.
    static func signIn(profileDirectory: URL) async throws {
        try FileManager.default.createDirectory(at: profileDirectory, withIntermediateDirectories: true)
        guard let claude = await Shell.which("claude") else {
            throw ProviderError.commandNotFound(.claude, command: "claude")
        }
        let env = Shell.environment(forExecutable: claude, extra: [
            "CLAUDE_CONFIG_DIR": profileDirectory.standardizedFileURL.path,
        ])
        let output = try await Shell.run(claude, ["auth", "login", "--claudeai"],
                                         cwd: profileDirectory, environment: env, timeout: 300)
        guard output.status == 0 else {
            throw ProviderCLI.failure(.claude, command: "claude auth login", output: output)
        }
        await CredentialCache.shared.invalidateAll()
    }

    // MARK: Credentials

    /// Claude Code derives a per-profile macOS Keychain service name by appending `-<sha256(nfcPath)[:8]>`
    /// whenever `CLAUDE_CONFIG_DIR` is set.
    static func keychainService(for configDir: URL?) -> String {
        guard let configDir else { return defaultKeychainService }
        let normalized = configDir.standardizedFileURL.path.precomposedStringWithCanonicalMapping
        let digest = SHA256.hash(data: Data(normalized.utf8))
        let suffix = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
        return "\(defaultKeychainService)-\(suffix)"
    }

    static func loadCredentials(configDir: URL? = nil) async throws -> Credentials {
        // `/usr/bin/security` is on the item's access list (Claude Code writes it with that tool),
        // so reading through it avoids a Keychain prompt on every refresh.
        let service = keychainService(for: configDir)
        let email = readAccountEmail(configDir: configDir)
        if let output = try? await Shell.run("/usr/bin/security", ["find-generic-password", "-s", service, "-w"]),
           output.status == 0,
           var credentials = parseCredentials(Data(output.stdout.utf8)) {
            credentials.email = email
            return credentials
        }
        let urls = configDir.map { [$0.appending(path: ".credentials.json")] } ?? credentialsFileURLs()
        for url in urls {
            if let data = try? Data(contentsOf: url), var credentials = parseCredentials(data) {
                credentials.email = email
                return credentials
            }
        }
        throw ProviderError.notSignedIn(.claude)
    }

    static func credentialsFileURLs(configDir: String? = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"],
                                    home: URL = URL.homeDirectory) -> [URL] {
        let dirs = configDir?
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map { URL(fileURLWithPath: $0) }
        if let dirs, !dirs.isEmpty {
            return dirs.map { $0.appending(path: ".credentials.json") }
        }
        return [home.appending(path: ".claude/.credentials.json")]
    }

    /// Reads the locally stored `oauthAccount.emailAddress` from `.claude.json` when available.
    private static func readAccountEmail(configDir: URL?) -> String? {
        let url = configDir?.appending(path: ".claude.json") ?? URL.homeDirectory.appending(path: ".claude.json")
        guard let data = try? Data(contentsOf: url), let json = try? JSON(data: data),
              let email = json["oauthAccount"]["emailAddress"].string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !email.isEmpty else { return nil }
        return email
    }

    private static func parseCredentials(_ data: Data) -> Credentials? {
        guard let json = try? JSON(data: data) else { return nil }
        let oauth = json["claudeAiOauth"]
        guard let token = oauth["accessToken"].string, !token.isEmpty else { return nil }
        let expiresAt = oauth["expiresAt"].double.map { Date(timeIntervalSince1970: $0 / 1000) }
        return Credentials(accessToken: token, expiresAt: expiresAt,
                           plan: planName(subscription: oauth["subscriptionType"].string, tier: oauth["rateLimitTier"].string))
    }

    static func planName(subscription: String?, tier: String?) -> String? {
        let tier = tier?.lowercased() ?? ""
        if tier.contains("max_20x") { return "Max 20x" }
        if tier.contains("max_5x") { return "Max 5x" }
        guard let subscription, !subscription.isEmpty else { return nil }
        return subscription.prefix(1).uppercased() + subscription.dropFirst()
    }

    // MARK: Usage

    private static func fetchUsage(_ credentials: Credentials, accountID: String) async throws -> ProviderSnapshot {
        let json = try await HTTP.get(usageURL, headers: [
            "Authorization": "Bearer \(credentials.accessToken)",
            "anthropic-beta": "oauth-2025-04-20",
            "User-Agent": "GlassUsage/1.0",
        ], provider: .claude)
        var snapshot = try parseUsage(json, plan: credentials.plan, fetchedAt: .now)
        snapshot.accountID = accountID
        snapshot.accountEmail = credentials.email
        return snapshot
    }

    static func parseUsage(_ json: JSON, plan: String?, fetchedAt: Date) throws -> ProviderSnapshot {
        func window(_ node: JSON, key: String, title: String, duration: TimeInterval) -> UsageWindow? {
            guard let percent = node["utilization"].double else { return nil }
            return UsageWindow(key: key, title: title, percent: percent, resetsAt: node["resets_at"].isoDate, duration: duration)
        }

        let week: TimeInterval = 7 * 86_400
        var windows: [UsageWindow] = []
        if let session = window(json["five_hour"], key: "session", title: "Session", duration: 5 * 3600) {
            windows.append(session)
        }
        if let weekly = window(json["seven_day"], key: "weekly", title: "Weekly", duration: week)
            ?? window(json["seven_day_oauth_apps"], key: "weekly", title: "Weekly", duration: week) {
            windows.append(weekly)
        }
        guard !windows.isEmpty else { throw ProviderError.noQuota(.claude) }
        return ProviderSnapshot(provider: .claude, plan: plan, windows: windows, fetchedAt: fetchedAt)
    }
}

/// Serializes and rate-limits delegated token renewal through the Claude Code CLI, per account.
actor TokenRenewal {
    static let shared = TokenRenewal()
    private var lastAttempt: [String: Date] = [:]
    private var inFlight: [String: Task<Bool, Never>] = [:]

    func renew(accountID: String = ProviderAccount.defaultID(for: .claude), configDir: URL? = nil) async -> Bool {
        if let existing = inFlight[accountID] { return await existing.value }
        if let last = lastAttempt[accountID], Date.now.timeIntervalSince(last) < 5 * 60 { return false }
        lastAttempt[accountID] = .now
        let task = Task { await Self.runClaudeUsageCommand(configDir: configDir) }
        inFlight[accountID] = task
        let result = await task.value
        inFlight[accountID] = nil
        return result
    }

    func forgetAttempt(accountID: String = ProviderAccount.defaultID(for: .claude)) {
        if inFlight[accountID] == nil { lastAttempt[accountID] = nil }
    }

    private static func runClaudeUsageCommand(configDir: URL?) async -> Bool {
        guard let claude = await Shell.which("claude") else { return false }
        let probeDir = AppPaths.supportDirectory.appending(path: "claude-probe", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: probeDir, withIntermediateDirectories: true)

        var extra: [String: String] = [:]
        if let configDir { extra["CLAUDE_CONFIG_DIR"] = configDir.standardizedFileURL.path }
        let environment = Shell.environment(forExecutable: claude, extra: extra)

        let output = try? await Shell.run(claude, ["-p", "/usage"], cwd: probeDir, environment: environment, timeout: 45)
        return output?.status == 0
    }
}

/// Caches Claude OAuth credentials in memory so routine usage polls do not spawn `/usr/bin/security`
/// on every refresh. Entries expire automatically before the access token expires or after 15 minutes,
/// and are invalidated immediately on HTTP 401 or sign-in.
private actor CredentialCache {
    static let shared = CredentialCache()
    private static let maxTTL: TimeInterval = 15 * 60

    private struct Entry {
        let credentials: ClaudeProvider.Credentials
        let configDirPath: String?
        let cachedAt: Date
    }

    private var entries: [String: Entry] = [:]

    func credentials(for accountID: String, configDir: URL?, forceReload: Bool = false) async throws -> ClaudeProvider.Credentials {
        let dirPath = configDir?.standardizedFileURL.path
        if !forceReload,
           let entry = entries[accountID],
           entry.configDirPath == dirPath,
           !entry.credentials.isExpired,
           Date.now.timeIntervalSince(entry.cachedAt) < Self.maxTTL {
            return entry.credentials
        }
        let loaded = try await ClaudeProvider.loadCredentials(configDir: configDir)
        entries[accountID] = Entry(credentials: loaded, configDirPath: dirPath, cachedAt: .now)
        return loaded
    }

    func invalidate(accountID: String) {
        entries.removeValue(forKey: accountID)
    }

    func invalidateAll() {
        entries.removeAll()
    }
}

