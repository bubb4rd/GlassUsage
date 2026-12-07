import CryptoKit
import Foundation

/// One tracked account for a provider: the CLI's default login, an existing local CLI profile folder
/// (e.g. `CLAUDE_CONFIG_DIR`, `CODEX_HOME`, T3 Code's `GEMINI_HOME`), or a GlassUsage-managed profile
/// signed in through the provider's CLI.
nonisolated struct ProviderAccount: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let provider: ProviderID
    /// Short user-facing label ("Work", "Personal"). May be empty; `displayLabel` supplies a fallback.
    var label: String
    var source: AccountSource

    /// Stable ID for a provider's default (system CLI) account, matching `provider.rawValue` so existing
    /// snapshots, alerts, and menu bar layouts carry over without migration.
    static func defaultID(for provider: ProviderID) -> String { provider.rawValue }

    static func `default`(for provider: ProviderID, label: String = "") -> ProviderAccount {
        ProviderAccount(id: defaultID(for: provider), provider: provider, label: label, source: .defaultCLI)
    }

    var isDefault: Bool { source == .defaultCLI }

    var isManaged: Bool {
        if case .managed = source { return true }
        return false
    }

    /// Short display name for the panel and pickers: user's label, else folder name, else "Default".
    var displayLabel: String {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        switch source {
        case .defaultCLI:
            return "Default"
        case .profileDirectory(let path):
            return Self.folderLabel(for: path)
        case .managed:
            return "Account"
        }
    }

    /// Secondary description for Settings tooltips and rows.
    var sourceSummary: String {
        switch source {
        case .defaultCLI: "Default CLI"
        case .profileDirectory(let path): Self.abbreviatingHome(path)
        case .managed: "Signed in"
        }
    }

    /// Resolved config/home directory for non-default profiles; nil for `.defaultCLI`.
    var profileDirectoryURL: URL? {
        switch source {
        case .defaultCLI:
            nil
        case .profileDirectory(let path):
            URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        case .managed(let dirName):
            Self.managedProfilesRoot(for: provider).appending(path: dirName, directoryHint: .isDirectory)
        }
    }

    /// Canonical path string used to deduplicate linked/discovered profiles.
    var normalizedDirectoryPath: String? {
        profileDirectoryURL?.standardizedFileURL.path
    }

    static func managedProfilesRoot(for provider: ProviderID) -> URL {
        AppPaths.supportDirectory.appending(path: "profiles/\(provider.rawValue)", directoryHint: .isDirectory)
    }

    /// Turns `~/.claude-work` or `~/.codex_personal` into `work` / `personal`, else the folder name.
    static func folderLabel(for path: String) -> String {
        let name = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).lastPathComponent
        guard !name.isEmpty else { return "Profile" }
        let prefixes = [".claude-", ".claude_", "claude-", "claude_",
                        ".codex-", ".codex_", "codex-", "codex_",
                        ".muse-", ".muse_", ".gemini-"]
        let lower = name.lowercased()
        for prefix in prefixes where lower.hasPrefix(prefix) {
            let rest = String(name.dropFirst(prefix.count))
            if !rest.isEmpty {
                return rest.prefix(1).uppercased() + rest.dropFirst()
            }
        }
        return name
    }

    static func abbreviatingHome(_ path: String, home: URL = URL.homeDirectory) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        let homePath = home.standardizedFileURL.path
        if expanded == homePath { return "~" }
        if expanded.hasPrefix(homePath + "/") {
            return "~/" + expanded.dropFirst(homePath.count + 1)
        }
        return path
    }
}

nonisolated enum AccountSource: Codable, Hashable, Sendable {
    /// The CLI's standard location (`~/.claude` / default Keychain item, `~/.codex`, default `agy`, default `muse`).
    case defaultCLI
    /// An existing local CLI profile directory (`CLAUDE_CONFIG_DIR`, `CODEX_HOME`, `GEMINI_HOME`, or Muse config dir).
    case profileDirectory(String)
    /// A GlassUsage-managed isolated profile directory under Application Support, signed in via the CLI.
    case managed(String)
}

/// Discovers existing local CLI and ADE (T3 Code) profile directories on this Mac so users can link
/// secondary accounts in one click instead of hunting for dotfiles.
nonisolated enum ProfileDiscovery {
    struct Candidate: Hashable, Identifiable, Sendable {
        let provider: ProviderID
        let label: String
        let path: String
        /// Where this profile was found ("T3 Code", "CLAUDE_CONFIG_DIR", "Local profile").
        let origin: String

        var id: String { "\(provider.rawValue):\(path)" }
    }

    /// Scans T3 Code's `providerInstances`, `$CLAUDE_CONFIG_DIR`, and sibling dot-folders in `home`,
    /// skipping any path already linked in `existing` or matching a provider's default home.
    static func discover(
        existing: [ProviderAccount],
        home: URL = URL.homeDirectory,
        t3Home: URL = AntigravityLogs.t3HomeDirectory,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [Candidate] {
        let fm = FileManager.default
        let existingKeys = Set(existing.compactMap { account in
            account.normalizedDirectoryPath.map { "\(account.provider.rawValue):\($0)" }
        })
        var defaultPaths: [ProviderID: Set<String>] = [
            .claude: [
                home.appending(path: ".claude").standardizedFileURL.path,
                home.appending(path: ".config/claude").standardizedFileURL.path,
            ],
            .codex: [
                home.appending(path: ".codex").standardizedFileURL.path,
            ],
            .antigravity: [
                home.appending(path: ".gemini").standardizedFileURL.path,
                home.appending(path: ".gemini/antigravity-cli").standardizedFileURL.path,
                home.appending(path: ".gemini/antigravity-acp").standardizedFileURL.path,
            ],
            .muse: [
                home.appending(path: ".config/muse").standardizedFileURL.path,
            ],
        ]
        func addEnvDefault(_ key: String, provider: ProviderID, suffix: String? = nil) {
            guard let raw = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return }
            let base = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true)
            let url = suffix.map { base.appending(path: $0, directoryHint: .isDirectory) } ?? base
            defaultPaths[provider, default: []].insert(url.standardizedFileURL.path)
        }
        addEnvDefault("CODEX_HOME", provider: .codex)
        addEnvDefault("GEMINI_HOME", provider: .antigravity)
        addEnvDefault("GEMINI_HOME", provider: .antigravity, suffix: "antigravity-cli")
        addEnvDefault("GEMINI_HOME", provider: .antigravity, suffix: "antigravity-acp")
        addEnvDefault("XDG_CONFIG_HOME", provider: .muse, suffix: "muse")

        var seen = Set<String>()
        var results: [Candidate] = []

        func appendIfNew(provider: ProviderID, label: String, path: String, origin: String) {
            let expanded = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue else { return }
            let key = "\(provider.rawValue):\(expanded)"
            guard !existingKeys.contains(key) else { return }
            guard !(defaultPaths[provider]?.contains(expanded) ?? false) else { return }
            guard seen.insert(key).inserted else { return }
            let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
            results.append(Candidate(
                provider: provider,
                label: cleanLabel.isEmpty ? ProviderAccount.folderLabel(for: expanded) : cleanLabel,
                path: expanded,
                origin: origin
            ))
        }

        // 1. T3 Code providerInstances (`<t3Home>/userdata/settings.json`)
        for item in discoverT3CodeProfiles(t3Home: t3Home) {
            appendIfNew(provider: item.provider, label: item.label, path: item.path, origin: item.origin)
        }

        // 2. Multi-directory `$CLAUDE_CONFIG_DIR`
        if let rawDirs = environment["CLAUDE_CONFIG_DIR"] {
            for piece in rawDirs.split(separator: ",") {
                let dir = piece.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !dir.isEmpty else { continue }
                appendIfNew(provider: .claude, label: ProviderAccount.folderLabel(for: dir),
                            path: dir, origin: "CLAUDE_CONFIG_DIR")
            }
        }

        // 3. Sibling CLI profile folders in `~` (`~/.claude-*`, `~/.claude_*`, `~/.codex-*`, `~/.codex_*`)
        if let entries = try? fm.contentsOfDirectory(at: home, includingPropertiesForKeys: [.isDirectoryKey],
                                                     options: [.skipsPackageDescendants]) {
            for url in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { continue }
                let name = url.lastPathComponent
                let lower = name.lowercased()
                if lower.hasPrefix(".claude-") || lower.hasPrefix(".claude_") {
                    let hasMarker = [".credentials.json", ".claude.json", "projects", "settings.json"]
                        .contains { fm.fileExists(atPath: url.appending(path: $0).path) }
                    if hasMarker {
                        appendIfNew(provider: .claude, label: ProviderAccount.folderLabel(for: url.path),
                                    path: url.path, origin: "Local profile")
                    }
                } else if lower.hasPrefix(".codex-") || lower.hasPrefix(".codex_") {
                    if fm.fileExists(atPath: url.appending(path: "auth.json").path) {
                        appendIfNew(provider: .codex, label: ProviderAccount.folderLabel(for: url.path),
                                    path: url.path, origin: "Local profile")
                    }
                }
            }
        }

        return results
    }

    /// Reads T3 Code's `userdata/settings.json` `providerInstances` for custom Claude, Codex, and Antigravity profiles.
    static func discoverT3CodeProfiles(t3Home: URL) -> [Candidate] {
        let settingsURL = t3Home.appending(path: "userdata/settings.json")
        guard let data = try? Data(contentsOf: settingsURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let instances = root["providerInstances"] as? [String: Any] else { return [] }

        var results: [Candidate] = []
        let fm = FileManager.default
        let agyProfilesRoot = t3Home.appending(path: "userdata/providers/antigravity", directoryHint: .isDirectory)

        for (instanceID, value) in instances.sorted(by: { $0.key < $1.key }) {
            guard let dict = value as? [String: Any] else { continue }
            if let enabled = dict["enabled"] as? Bool, !enabled { continue }
            let driver = (dict["driver"] as? String) ?? ""
            let displayName = (dict["displayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let config = dict["config"] as? [String: Any] ?? [:]

            func firstNonEmpty(_ keys: String...) -> String? {
                for key in keys {
                    if let raw = config[key] as? String {
                        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty { return trimmed }
                    }
                }
                return nil
            }

            func firstExistingDirectory(_ keys: String...) -> String? {
                var fallback: String?
                for key in keys {
                    guard let raw = config[key] as? String else { continue }
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    if fallback == nil { fallback = trimmed }
                    let expanded = (trimmed as NSString).expandingTildeInPath
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue {
                        return trimmed
                    }
                }
                return fallback
            }

            switch driver {
            case "claudeAgent", "claude":
                if let path = firstNonEmpty("claudeConfigDir", "configDir") {
                    let label = displayName.isEmpty ? ProviderAccount.folderLabel(for: path) : displayName
                    results.append(Candidate(provider: .claude, label: label, path: path, origin: "T3 Code"))
                }
            case "codex":
                // Shadow home holds the secondary account's auth.json when sharing a main CODEX_HOME;
                // fall back to codexHome if shadowHomePath doesn't exist on disk.
                if let path = firstExistingDirectory("shadowHomePath", "codexHome") {
                    let label = displayName.isEmpty ? ProviderAccount.folderLabel(for: path) : displayName
                    results.append(Candidate(provider: .codex, label: label, path: path, origin: "T3 Code"))
                }
            case "antigravity":
                let hash = sha256Hex(instanceID)
                let profileDir = agyProfilesRoot.appending(path: hash, directoryHint: .isDirectory)
                if fm.fileExists(atPath: profileDir.path) {
                    let label = displayName.isEmpty ? instanceID : displayName
                    results.append(Candidate(provider: .antigravity, label: label, path: profileDir.path, origin: "T3 Code"))
                }
            default:
                continue
            }
        }
        return results
    }

    static func sha256Hex(_ string: String) -> String {
        SHA256.hash(data: Data(string.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
