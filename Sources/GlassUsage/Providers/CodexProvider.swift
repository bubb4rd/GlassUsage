import Foundation

/// Plan limits from ChatGPT's Codex usage endpoint, using the Codex CLI's existing sign-in.
/// The CLI owns `auth.json` and refreshes it; GlassUsage only reads it.
nonisolated enum CodexProvider {
    private static let defaultBaseURL = "https://chatgpt.com/backend-api"

    static var codexHome: URL {
        if let raw = ProcessInfo.processInfo.environment["CODEX_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return URL(fileURLWithPath: (raw as NSString).expandingTildeInPath)
        }
        return URL.homeDirectory.appending(path: ".codex")
    }

    static var authFileURL: URL { codexHome.appending(path: "auth.json") }

    static func fetch(account: ProviderAccount = .default(for: .codex)) async throws -> ProviderSnapshot {
        let home = account.profileDirectoryURL ?? codexHome
        let authURL = home.appending(path: "auth.json")
        guard let data = try? Data(contentsOf: authURL), let auth = try? JSON(data: data) else {
            throw ProviderError.notSignedIn(.codex)
        }
        guard let token = auth["tokens"]["access_token"].string, !token.isEmpty else {
            // API-key mode has no plan limits to report.
            throw ProviderError.notSignedIn(.codex)
        }
        var headers = [
            "Authorization": "Bearer \(token)",
            "User-Agent": "codex_cli_rs",
        ]
        if let accountID = auth["tokens"]["account_id"].string?.trimmingCharacters(in: .whitespacesAndNewlines),
           !accountID.isEmpty {
            headers["ChatGPT-Account-Id"] = accountID
        }

        let json = try await HTTP.get(usageURL(in: home), headers: headers, provider: .codex)
        var snapshot = try parseUsage(json, fetchedAt: .now)
        snapshot.accountID = account.id
        snapshot.accountEmail = jwtEmail(auth["tokens"]["id_token"].string)
        return snapshot
    }

    /// Launches Codex CLI's browser OAuth flow scoped to `profileDirectory` via `CODEX_HOME`.
    static func signIn(profileDirectory: URL) async throws {
        try FileManager.default.createDirectory(at: profileDirectory, withIntermediateDirectories: true)
        await Shell.clearCommandMisses()
        guard let codex = await Shell.which("codex") else {
            throw ProviderError.commandNotFound(.codex, command: "codex")
        }
        let env = Shell.environment(forExecutable: codex, extra: [
            "CODEX_HOME": profileDirectory.standardizedFileURL.path,
        ])
        let output = try await Shell.run(codex, ["login"], cwd: profileDirectory, environment: env, timeout: 300)
        guard output.status == 0 else {
            throw ProviderCLI.failure(.codex, command: "codex login", output: output)
        }
    }

    /// Reads the `email` claim from a JWT payload locally, without verifying or sending anything.
    static func jwtEmail(_ jwt: String?) -> String? {
        guard let jwt else { return nil }
        let parts = jwt.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var base64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder != 0 { base64 += String(repeating: "=", count: 4 - remainder) }
        guard let data = Data(base64Encoded: base64), let json = try? JSON(data: data),
              let email = json["email"].string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !email.isEmpty else { return nil }
        return email
    }

    /// Honors top-level `chatgpt_base_url` in config.toml, like the CLI. Requires HTTPS so OAuth tokens never leak in cleartext.
    static func usageURL(in home: URL) -> URL {
        let fallback = URL(string: defaultBaseURL + "/wham/usage")!
        var base = defaultBaseURL
        if let config = try? String(contentsOf: home.appending(path: "config.toml"), encoding: .utf8) {
            for line in config.split(whereSeparator: \.isNewline) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
                // Top-level keys stop once any `[section]` header begins.
                if trimmed.hasPrefix("[") { break }
                if let match = trimmed.firstMatch(of: /^chatgpt_base_url\s*=\s*(?:"([^"]+)"|'([^']+)')/) {
                    base = String(match.1 ?? match.2 ?? "")
                }
            }
        }
        base = base.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !base.contains("/backend-api") { base += "/backend-api" }
        guard let url = URL(string: base + "/wham/usage"),
              url.scheme?.lowercased() == "https",
              url.host?.isEmpty == false else {
            return fallback
        }
        return url
    }

    static func parseUsage(_ json: JSON, fetchedAt: Date) throws -> ProviderSnapshot {
        let windows: [UsageWindow] = [json["rate_limit"]["primary_window"], json["rate_limit"]["secondary_window"]]
            .compactMap { node in
                guard let percent = node["used_percent"].double,
                      let seconds = node["limit_window_seconds"].double, seconds > 0 else { return nil }
                let resetsAt = node["reset_at"].double.map { Date(timeIntervalSince1970: $0) }
                    ?? node["reset_after_seconds"].double.map { fetchedAt.addingTimeInterval($0) }
                let (key, title) = UsageWindow.titleAndKey(forSeconds: seconds)
                return UsageWindow(key: key, title: title, percent: percent, resetsAt: resetsAt, duration: seconds)
            }
            .sorted { $0.duration < $1.duration }
        guard !windows.isEmpty else { throw ProviderError.noQuota(.codex) }

        let plan = json["plan_type"].string?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
        return ProviderSnapshot(provider: .codex, plan: plan, windows: windows, fetchedAt: fetchedAt)
    }
}

private nonisolated extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
