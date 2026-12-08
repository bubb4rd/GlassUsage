import Foundation
import Testing
@testable import GlassUsage

/// Multi-account profiles, Keychain hashing, local/T3 Code discovery, menu bar resolution, and per-account alerts.
@MainActor @Suite struct MultiAccountTests {
    @Test func claudeKeychainServiceHashesConfigDirPath() {
        #expect(ClaudeProvider.keychainService(for: nil) == "Claude Code-credentials")

        // Matches `printf '%s' '/Users/me/.claude-work' | shasum -a 256 | cut -c1-8`
        let url = URL(fileURLWithPath: "/Users/me/.claude-work/", isDirectory: true)
        let expectedHash = String(ProfileDiscovery.sha256Hex("/Users/me/.claude-work").prefix(8))
        #expect(ClaudeProvider.keychainService(for: url) == "Claude Code-credentials-\(expectedHash)")
        #expect(ClaudeProvider.keychainService(for: URL(fileURLWithPath: "/Users/me/.claude-work"))
                == ClaudeProvider.keychainService(for: url), "trailing slashes normalize to the same hash")
    }

    @Test func folderLabelStripsProviderPrefixes() {
        #expect(ProviderAccount.folderLabel(for: "/Users/me/.claude-work") == "Work")
        #expect(ProviderAccount.folderLabel(for: "/Users/me/.codex_personal") == "Personal")
        #expect(ProviderAccount.folderLabel(for: "/Users/me/profiles/agency") == "agency")
    }

    @Test func codexJwtEmailReadsPayloadClaim() {
        func base64URL(_ string: String) -> String {
            Data(string.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let jwt = [base64URL(#"{"alg":"RS256"}"#), base64URL(#"{"email":"work@example.com","sub":"123"}"#), "sig"]
            .joined(separator: ".")
        #expect(CodexProvider.jwtEmail(jwt) == "work@example.com")
        #expect(CodexProvider.jwtEmail("not-a-jwt") == nil)
    }

    @Test func profileDiscoveryFindsSiblingFoldersEnvAndT3CodeWithoutDuplicates() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "glassusage-discovery-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: root) }

        // Home layout: default dirs (must be ignored) + secondary profiles
        let home = root.appending(path: "home", directoryHint: .isDirectory)
        try fm.createDirectory(at: home.appending(path: ".claude"), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: home.appending(path: ".claude/.credentials.json"))

        let claudeWork = home.appending(path: ".claude-work", directoryHint: .isDirectory)
        try fm.createDirectory(at: claudeWork, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: claudeWork.appending(path: ".credentials.json"))

        let codexPersonal = home.appending(path: ".codex_personal", directoryHint: .isDirectory)
        try fm.createDirectory(at: codexPersonal, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: codexPersonal.appending(path: "auth.json"))

        let envClaude = root.appending(path: "extra-claude", directoryHint: .isDirectory)
        try fm.createDirectory(at: envClaude, withIntermediateDirectories: true)

        // T3 Code layout with a Claude instance (same path as claudeWork to test dedupe) and an Antigravity instance
        let t3Home = root.appending(path: "t3", directoryHint: .isDirectory)
        let agyInstanceID = "antigravity-work"
        let agyProfileDir = t3Home.appending(path: "userdata/providers/antigravity/\(ProfileDiscovery.sha256Hex(agyInstanceID))",
                                             directoryHint: .isDirectory)
        try fm.createDirectory(at: agyProfileDir, withIntermediateDirectories: true)
        let t3Settings = """
        {
          "providerInstances": {
            "claude-work": {
              "driver": "claudeAgent",
              "displayName": "Work Claude",
              "enabled": true,
              "config": { "claudeConfigDir": "\(claudeWork.path)" }
            },
            "\(agyInstanceID)": {
              "driver": "antigravity",
              "displayName": "Work Google",
              "enabled": true
            }
          }
        }
        """
        try Data(t3Settings.utf8).write(to: t3Home.appending(path: "userdata/settings.json"))

        let found = ProfileDiscovery.discover(
            existing: [.default(for: .claude), .default(for: .codex)],
            home: home,
            t3Home: t3Home,
            environment: ["CLAUDE_CONFIG_DIR": "\(home.appending(path: ".claude").path), \(envClaude.path)"]
        )

        #expect(found.count == 4)
        let byPath = Dictionary(uniqueKeysWithValues: found.map { ($0.path, $0) })
        // T3 Code wins first for claudeWork and provides its displayName
        #expect(byPath[claudeWork.standardizedFileURL.path]?.label == "Work Claude")
        #expect(byPath[claudeWork.standardizedFileURL.path]?.origin == "T3 Code")
        #expect(byPath[codexPersonal.standardizedFileURL.path]?.provider == .codex)
        #expect(byPath[codexPersonal.standardizedFileURL.path]?.label == "Personal")
        #expect(byPath[envClaude.standardizedFileURL.path]?.origin == "CLAUDE_CONFIG_DIR")
        #expect(byPath[agyProfileDir.standardizedFileURL.path]?.provider == .antigravity)
        #expect(byPath[agyProfileDir.standardizedFileURL.path]?.label == "Work Google")

        // Already-linked paths are skipped
        let linked = ProviderAccount(id: "claude-1", provider: .claude, label: "Work", source: .profileDirectory(claudeWork.path))
        let afterLinking = ProfileDiscovery.discover(existing: [.default(for: .claude), linked], home: home, t3Home: t3Home,
                                                     environment: [:])
        #expect(!afterLinking.contains { $0.path == claudeWork.standardizedFileURL.path })
    }

    @Test func multiAccountMenuBarPresetsAndDescriptionsDistinguishAccounts() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let work = ProviderAccount(id: "claude", provider: .claude, label: "Work", source: .defaultCLI)
        let personal = ProviderAccount(id: "claude-p", provider: .claude, label: "Personal", source: .managed("p"))

        let base = MenuBarLayout.classic(.claude)
        let presets = base.presets(tracked: [.claude], accounts: [.claude: [work, personal]])
        #expect(presets.map(\.preset) == [.classic, .duo, .sideBySide])

        let duo = presets[1].layout
        #expect(duo.icons[0].outer.accountID == work.id)
        #expect(duo.icons[0].inner?.accountID == personal.id)

        let states: [String: ProviderState] = [
            work.id: ProviderState(snapshot: ProviderSnapshot(provider: .claude, plan: "Max 20x", windows: [
                UsageWindow(key: "session", title: "Session", percent: 20, resetsAt: nil, duration: 18_000),
                UsageWindow(key: "weekly", title: "Weekly", percent: 82, resetsAt: nil, duration: 604_800),
            ], fetchedAt: now, accountID: work.id)),
            personal.id: ProviderState(snapshot: ProviderSnapshot(provider: .claude, plan: "Pro", windows: [
                UsageWindow(key: "session", title: "Session", percent: 10, resetsAt: nil, duration: 18_000),
                UsageWindow(key: "weekly", title: "Weekly", percent: 25, resetsAt: nil, duration: 604_800),
            ], fetchedAt: now, accountID: personal.id)),
        ]
        let names = [work.id: work.displayLabel, personal.id: personal.displayLabel]

        let resolved = duo.resolve(now: now) { ring in
            let id = ring.accountID ?? work.id
            return (states[id], names[id])
        }
        #expect(resolved[0].percentText == "82% · 25%")
        #expect(StatusIcon.description(resolved) == ["Claude (Work): Weekly 82% · Claude (Personal): Weekly 25%"])
    }

    @Test func addingMenuBarIconPicksNextAccountWhenSingleProviderHasMultiple() {
        let work = ProviderAccount(id: "claude", provider: .claude, label: "Work", source: .defaultCLI)
        let personal = ProviderAccount(id: "claude-p", provider: .claude, label: "Personal", source: .managed("p"))

        var layout = MenuBarLayout.classic(.claude, accountID: work.id)
        let added = layout.add(tracked: [.claude], accounts: [.claude: [work, personal]])
        #expect(added == 1)
        #expect(layout.icons[1].outer.provider == .claude)
        #expect(layout.icons[1].outer.accountID == personal.id)
    }

    @Test func alertsTrackPendingResetsSeparatelyPerAccount() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var pending: [String: LimitAlertRules.Pending] = [:]

        let workSnap = ProviderSnapshot(provider: .claude, plan: "Max 5x", windows: [
            UsageWindow(key: "session", title: "Session", percent: 94, resetsAt: now.addingTimeInterval(3600), duration: 18_000),
        ], fetchedAt: now, accountID: "claude")
        let personalSnap = ProviderSnapshot(provider: .claude, plan: "Pro", windows: [
            UsageWindow(key: "session", title: "Session", percent: 91, resetsAt: now.addingTimeInterval(3600), duration: 18_000),
        ], fetchedAt: now, accountID: "claude-personal")

        let a1 = LimitAlertRules.evaluate(workSnap, accountLabel: "Work", threshold: 90, now: now, pending: &pending)
        let a2 = LimitAlertRules.evaluate(personalSnap, accountLabel: "Personal", threshold: 90, now: now, pending: &pending)

        #expect(a1.map(\.title) == ["Claude (Work) session at 94%"])
        #expect(a2.map(\.title) == ["Claude (Personal) session at 91%"])
        #expect(pending.keys.sorted() == ["claude-personal/session", "claude/session"])

        // Resetting Work does not resolve Personal's pending alert
        let workReset = ProviderSnapshot(provider: .claude, plan: "Max 5x", windows: [], fetchedAt: now.addingTimeInterval(3605),
                                         accountID: "claude")
        let resets = LimitAlertRules.evaluate(workReset, accountLabel: "Work", threshold: 90,
                                              now: now.addingTimeInterval(3605), pending: &pending)
        #expect(resets.map(\.title) == ["Claude (Work) session limit reset"])
        #expect(pending.keys.sorted() == ["claude-personal/session"])
    }

    @Test func removingLastSecondaryAccountClearsAllExplicitPinsForProvider() {
        let suiteName = "glassusage.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(defaults: defaults)
        let defaultClaude = settings.accounts(for: .claude)[0]
        let personal = ProviderAccount(id: "claude-personal", provider: .claude, label: "Personal", source: .managed("p"))
        settings.addAccount(personal)

        settings.menuBarLayout = MenuBarLayout(icons: [MenuBarIcon(
            outer: RingSource(provider: .claude, window: .long, accountID: defaultClaude.id),
            inner: RingSource(provider: .claude, window: .session, accountID: defaultClaude.id),
            percent: .highest
        )])
        settings.customMenuBarLayout = settings.menuBarLayout

        #expect(settings.removeAccount(personal.id))
        #expect(settings.accounts(for: .claude).count == 1)
        #expect(settings.menuBarLayout == MenuBarLayout.classic(.claude))
        #expect(settings.customMenuBarLayout == MenuBarLayout.classic(.claude))
        // Cannot remove the sole remaining account.
        #expect(!settings.removeAccount(defaultClaude.id))
    }

    @Test func legacyV165SnapshotsAndRingSourcesDecodeCleanly() throws {
        // Pre-multi-account JSON lacks `accountID` and `accountEmail`.
        let snapshotJSON = """
        {"provider":"claude","plan":"Max","windows":[],"fetchedAt":0}
        """
        let snapshot = try JSONDecoder().decode(ProviderSnapshot.self, from: Data(snapshotJSON.utf8))
        #expect(snapshot.accountID == nil)
        #expect(snapshot.accountEmail == nil)
        #expect(snapshot.resolvedAccountID == "claude")

        let ringJSON = """
        {"provider":"claude","window":"long"}
        """
        let ring = try JSONDecoder().decode(RingSource.self, from: Data(ringJSON.utf8))
        #expect(ring.accountID == nil)
        #expect(ring.group == nil)
    }

    @Test func t3CodeDiscoveryFallsBackWhenShadowHomePathIsEmpty() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "glassusage-t3-fallback-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: root) }

        let codexWork = root.appending(path: "codex-work", directoryHint: .isDirectory)
        try fm.createDirectory(at: codexWork, withIntermediateDirectories: true)
        let t3Home = root.appending(path: "t3", directoryHint: .isDirectory)
        try fm.createDirectory(at: t3Home.appending(path: "userdata"), withIntermediateDirectories: true)
        let settings = """
        {
          "providerInstances": {
            "codex-work": {
              "driver": "codex",
              "displayName": "Work Codex",
              "enabled": true,
              "config": { "shadowHomePath": "", "codexHome": "\(codexWork.path)" }
            }
          }
        }
        """
        try Data(settings.utf8).write(to: t3Home.appending(path: "userdata/settings.json"))

        let found = ProfileDiscovery.discover(existing: [.default(for: .codex)], home: root, t3Home: t3Home, environment: [:])
        #expect(found.count == 1)
        #expect(found[0].provider == .codex)
        #expect(found[0].label == "Work Codex")
        #expect(found[0].path == codexWork.standardizedFileURL.path)
    }

    @Test func legacyRemovedProviderAccountsDoNotDropActiveAccounts() throws {
        let suite = "glassusage.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let legacyJSON = """
        [
          {"id":"claude","provider":"claude","label":"Default","source":{"defaultCLI":{}}},
          {"id":"claude-work","provider":"claude","label":"Work","source":{"profileDirectory":{"_0":"/tmp/claude-work"}}},
          {"id":"muse","provider":"muse","label":"Default","source":{"defaultCLI":{}}}
        ]
        """
        defaults.set(Data(legacyJSON.utf8), forKey: "providerAccounts")

        let settings = AppSettings(defaults: defaults)
        #expect(settings.accounts(for: .claude).map(\.id) == ["claude", "claude-work"])
        #expect(settings.accounts(for: .codex).count == 1)
        #expect(settings.accounts(for: .antigravity).count == 1)
    }
}
