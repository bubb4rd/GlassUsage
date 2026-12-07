import CryptoKit
import Foundation

/// Plan limits from Anthropic's OAuth usage endpoint, using Claude Code's existing sign-in.
///
/// Claude Code owns its credentials (and rotates the refresh token), so GlassUsage never
/// refreshes or writes them. When the access token has expired it asks Claude Code to renew
/// it by running the local `/usage` command, which needs no model request.
nonisolated enum ClaudeProvider {
    private static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    private static let profileURL = URL(string: "https://api.anthropic.com/api/oauth/profile")!
    static let defaultKeychainService = "Claude Code-credentials"

    struct Credentials: Sendable {
        let accessToken: String
        let expiresAt: Date?
        let plan: String?
        var email: String? = nil
        var accountUUID: String? = nil
        var supportsProfile: Bool = true

        var isExpired: Bool { expiresAt.map { $0 < .now.addingTimeInterval(60) } ?? false }
    }

    struct AccountMetadata: Sendable, Equatable {
        let plan: String?
        let email: String?
        let accountUUID: String?
    }

    static func fetch(account: ProviderAccount = .default(for: .claude), forceRefresh: Bool = false) async throws -> ProviderSnapshot {
        let configDir = account.profileDirectoryURL
        var credentials = try await CredentialCache.shared.credentials(for: account.id, configDir: configDir, forceReload: forceRefresh)
        var attemptedRenewal = false
        if credentials.isExpired {
            await CredentialCache.shared.invalidate(accountID: account.id)
            await ProfileCache.shared.invalidate(accountID: account.id)
            attemptedRenewal = true
            if await TokenRenewal.shared.renew(accountID: account.id, configDir: configDir) {
                credentials = try await CredentialCache.shared.credentials(for: account.id, configDir: configDir, forceReload: true)
            }
        }
        do {
            return try await fetchUsage(credentials, accountID: account.id, forceProfileRefresh: forceRefresh)
        } catch ProviderError.unauthorized(.claude) {
            await CredentialCache.shared.invalidate(accountID: account.id)
            await ProfileCache.shared.invalidate(accountID: account.id)
            // First try reloading directly in case Claude Code already rotated the token externally.
            let reloaded = try? await CredentialCache.shared.credentials(for: account.id, configDir: configDir, forceReload: true)
            if let reloaded, reloaded.accessToken != credentials.accessToken {
                do {
                    return try await fetchUsage(reloaded, accountID: account.id, forceProfileRefresh: true)
                } catch ProviderError.unauthorized(.claude) {
                    // Rotated token was also rejected; fall through to delegated renewal if not already attempted.
                }
            }
            guard !attemptedRenewal, await TokenRenewal.shared.renew(accountID: account.id, configDir: configDir) else {
                throw ProviderError.unauthorized(.claude)
            }
            let renewed = try await CredentialCache.shared.credentials(for: account.id, configDir: configDir, forceReload: true)
            return try await fetchUsage(renewed, accountID: account.id, forceProfileRefresh: true)
        } catch let error as URLError {
            // Offline: a renewal that just failed most likely failed for the same reason, so it shouldn't hold off
            // the next one, which would then show a working sign-in as expired.
            await TokenRenewal.shared.forgetAttempt(accountID: account.id)
            throw error
        }
    }

    /// Clears in-memory credential/profile caches for a removed account and deletes its managed Keychain item.
    static func forgetAccount(_ account: ProviderAccount) async {
        await CredentialCache.shared.invalidate(accountID: account.id)
        await ProfileCache.shared.invalidate(accountID: account.id)
        await TokenRenewal.shared.forgetAttempt(accountID: account.id)
        // Only remove Keychain items belonging to GlassUsage-managed profiles, never user-linked or default ones.
        if account.isManaged, let configDir = account.profileDirectoryURL {
            let service = keychainService(for: configDir)
            _ = try? await Shell.run("/usr/bin/security", ["delete-generic-password", "-s", service], timeout: 10)
        }
    }

    /// Launches Claude Code's browser OAuth flow scoped to `profileDirectory` via `CLAUDE_CONFIG_DIR`.
    static func signIn(profileDirectory: URL) async throws {
        try FileManager.default.createDirectory(at: profileDirectory, withIntermediateDirectories: true)
        await Shell.clearCommandMisses()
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
        await ProfileCache.shared.invalidateAll()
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
        let metadata = readAccountMetadata(configDir: configDir)
        if let output = try? await Shell.run("/usr/bin/security", ["find-generic-password", "-s", service, "-w"]),
           output.status == 0,
           let credentials = parseCredentials(Data(output.stdout.utf8)) {
            return applying(metadata, to: credentials)
        }
        let urls = configDir.map { [$0.appending(path: ".credentials.json")] } ?? credentialsFileURLs()
        for url in urls {
            if let data = try? Data(contentsOf: url), let credentials = parseCredentials(data) {
                return applying(metadata, to: credentials)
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

    /// Reads `oauthAccount` metadata from `.claude.json` when available. Claude Code refreshes this file from
    /// Anthropic's profile endpoint, whereas Keychain's `subscriptionType` / `rateLimitTier` stay pinned to sign-in.
    private static func readAccountMetadata(configDir: URL?) -> AccountMetadata? {
        let url = configDir?.appending(path: ".claude.json") ?? URL.homeDirectory.appending(path: ".claude.json")
        guard let data = try? Data(contentsOf: url), let json = try? JSON(data: data) else { return nil }
        return parseLocalConfig(json)
    }

    static func parseLocalConfig(_ json: JSON) -> AccountMetadata? {
        let account = json["oauthAccount"]
        guard account.exists else { return nil }
        let email = nonEmpty(account["emailAddress"].string)
        let subscription = subscriptionType(organizationType: account["organizationType"].string)
        let tier = nonEmpty(account["userRateLimitTier"].string) ?? nonEmpty(account["organizationRateLimitTier"].string)
        let plan = planName(subscription: subscription, tier: tier)
        let uuid = nonEmpty(account["accountUuid"].string)
        guard plan != nil || email != nil || uuid != nil else { return nil }
        return AccountMetadata(plan: plan, email: email, accountUUID: uuid)
    }

    static func parseCredentials(_ data: Data) -> Credentials? {
        guard let json = try? JSON(data: data) else { return nil }
        let oauth = json["claudeAiOauth"]
        guard let token = oauth["accessToken"].string, !token.isEmpty else { return nil }
        let expiresAt = oauth["expiresAt"].double.map { Date(timeIntervalSince1970: $0 / 1000) }
        let scopes = oauth["scopes"].array.compactMap(\.string)
        return Credentials(
            accessToken: token,
            expiresAt: expiresAt,
            plan: planName(subscription: oauth["subscriptionType"].string, tier: oauth["rateLimitTier"].string),
            accountUUID: nonEmpty(oauth["accountUuid"].string),
            supportsProfile: scopes.isEmpty || scopes.contains("user:profile")
        )
    }

    static func applying(_ metadata: AccountMetadata?, to credentials: Credentials) -> Credentials {
        guard let metadata else { return credentials }
        if let credUUID = credentials.accountUUID, let metaUUID = metadata.accountUUID, credUUID != metaUUID {
            return credentials
        }
        return Credentials(
            accessToken: credentials.accessToken,
            expiresAt: credentials.expiresAt,
            plan: metadata.plan ?? credentials.plan,
            email: metadata.email ?? credentials.email,
            accountUUID: credentials.accountUUID ?? metadata.accountUUID,
            supportsProfile: credentials.supportsProfile
        )
    }

    static func parseProfile(_ json: JSON) -> AccountMetadata? {
        let account = json["account"]
        let organization = json["organization"]
        let email = nonEmpty(account["email"].string)
        let subscription = subscriptionType(
            organizationType: organization["organization_type"].string,
            hasMax: account["has_claude_max"].bool,
            hasPro: account["has_claude_pro"].bool
        )
        let tier = nonEmpty(organization["rate_limit_tier"].string)
        let plan = planName(subscription: subscription, tier: tier)
        let uuid = nonEmpty(account["uuid"].string)
        guard plan != nil || email != nil || uuid != nil else { return nil }
        return AccountMetadata(plan: plan, email: email, accountUUID: uuid)
    }

    static func subscriptionType(organizationType: String?, hasMax: Bool? = nil, hasPro: Bool? = nil) -> String? {
        switch organizationType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "claude_max": return "max"
        case "claude_pro": return "pro"
        case "claude_team": return "team"
        case "claude_enterprise": return "enterprise"
        case "claude_free": return "free"
        default: break
        }
        if hasMax == true { return "max" }
        if hasPro == true { return "pro" }
        return nil
    }

    static func planName(subscription: String?, tier: String?) -> String? {
        let sub = nonEmpty(subscription)?.lowercased()
        let tier = tier?.lowercased() ?? ""
        if sub == nil || sub == "max" {
            if tier.contains("max_20x") { return "Max 20x" }
            if tier.contains("max_5x") { return "Max 5x" }
        }
        guard let sub else { return nil }
        return sub.prefix(1).uppercased() + sub.dropFirst()
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func oauthHeaders(accessToken: String) -> [String: String] {
        [
            "Authorization": "Bearer \(accessToken)",
            "anthropic-beta": "oauth-2025-04-20",
            "User-Agent": "GlassUsage/1.0",
        ]
    }

    // MARK: Usage & Profile

    fileprivate static func fetchProfile(accessToken: String) async throws -> AccountMetadata? {
        let json = try await HTTP.get(profileURL, headers: oauthHeaders(accessToken: accessToken), provider: .claude)
        return parseProfile(json)
    }

    private static func fetchUsage(_ credentials: Credentials, accountID: String, forceProfileRefresh: Bool = false) async throws -> ProviderSnapshot {
        let json = try await HTTP.get(usageURL, headers: oauthHeaders(accessToken: credentials.accessToken), provider: .claude)
        let profile = await ProfileCache.shared.profile(for: accountID, credentials: credentials, forceReload: forceProfileRefresh)
        var snapshot = try parseUsage(json, plan: profile?.plan ?? credentials.plan, fetchedAt: .now)
        snapshot.accountID = accountID
        snapshot.accountEmail = profile?.email ?? credentials.email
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

/// Caches live plan/email metadata from `/api/oauth/profile` per account so routine usage polls don't
/// double API requests. Refreshes on manual refresh, token rotation, sign-in, or after 15 minutes.
private actor ProfileCache {
    static let shared = ProfileCache()
    private static let maxTTL: TimeInterval = 15 * 60

    private struct Entry {
        let profile: ClaudeProvider.AccountMetadata?
        let accessToken: String
        let fetchedAt: Date
    }

    private var entries: [String: Entry] = [:]

    func profile(for accountID: String, credentials: ClaudeProvider.Credentials, forceReload: Bool = false) async -> ClaudeProvider.AccountMetadata? {
        guard credentials.supportsProfile else { return nil }
        let existing = entries[accountID]
        if !forceReload,
           let existing,
           existing.accessToken == credentials.accessToken,
           Date.now.timeIntervalSince(existing.fetchedAt) < Self.maxTTL {
            return existing.profile
        }
        do {
            let fetched = try await ClaudeProvider.fetchProfile(accessToken: credentials.accessToken)
            entries[accountID] = Entry(profile: fetched, accessToken: credentials.accessToken, fetchedAt: .now)
            return fetched
        } catch {
            let sameAccount = existing?.profile?.accountUUID == nil
                || credentials.accountUUID == nil
                || existing?.profile?.accountUUID == credentials.accountUUID
            let fallback = sameAccount ? existing?.profile : nil
            // Retry sooner (60s) on transient profile failures rather than caching fallback/nil for 15 minutes.
            entries[accountID] = Entry(
                profile: fallback,
                accessToken: credentials.accessToken,
                fetchedAt: Date.now.addingTimeInterval(-(Self.maxTTL - 60))
            )
            return fallback
        }
    }

    func invalidate(accountID: String) {
        entries.removeValue(forKey: accountID)
    }

    func invalidateAll() {
        entries.removeAll()
    }
}

