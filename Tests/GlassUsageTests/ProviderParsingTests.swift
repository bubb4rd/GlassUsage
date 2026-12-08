import Foundation
import SQLite3
import Testing
@testable import GlassUsage

/// Parsing of the provider payloads GlassUsage reads through CLIs and logs. The Antigravity payload is
/// a capture of `agy -p /usage --output-format json` (1.5.7).
@Suite struct ProviderParsingTests {
    private func json(_ text: String) throws -> JSON { try JSON(data: Data(text.utf8)) }

    @Test func antigravityGroupsBecomeGroupedWindows() throws {
        let data = try json("""
        {"groups": [
          {"name": "Gemini Models", "buckets": [
            {"id": "gemini-weekly", "window": "weekly", "remaining_fraction": 0.75, "reset_time": "2026-11-22T22:36:04Z"},
            {"id": "gemini-5h", "window": "5h", "remaining_fraction": 0.1, "reset_time": "2026-11-16T03:36:04Z"}]},
          {"name": "Claude and GPT models", "buckets": [
            {"id": "3p-weekly", "window": "weekly", "remaining_fraction": 1, "reset_time": "2026-11-22T22:36:04Z"},
            {"id": "3p-5h", "window": "5h", "remaining_fraction": 1, "reset_time": "2026-11-16T03:36:04Z"}]},
          {"name": "Gemini 4 Argon", "buckets": [
            {"id": "gemini-argon-wtu-weekly", "window": "weekly", "remaining_fraction": 0.5, "reset_time": "2026-11-22T22:36:04Z"}]}
        ]}
        """)
        let snapshot = try AntigravityProvider.parseUsage(data, fetchedAt: .now)

        #expect(snapshot.groups == ["Gemini", "Claude and GPT", "Gemini 4 Argon"])
        #expect(snapshot.windows.count == 5)
        #expect(Set(snapshot.windows.map(\.id)).count == 5, "window ids must stay unique across groups")

        let gemini = snapshot.windows.filter { $0.group == "Gemini" }
        #expect(gemini.map(\.key) == ["session", "weekly"], "shortest window first within a group")
        #expect(gemini.map(\.percent) == [90, 25])
        #expect(gemini.first?.duration == 18_000)
        #expect(gemini.first?.resetsAt == Date(timeIntervalSince1970: 1_794_800_164))

        // The menu bar ring follows the group closest to its limit.
        #expect(snapshot.mostConstrained?.id == "Gemini/session")
        #expect(snapshot.menuBarReading(preferring: nil).windows.map(\.id) == ["Gemini/session", "Gemini/weekly"])
    }

    @Test func antigravityWithoutBucketsHasNoQuota() throws {
        #expect(throws: ProviderError.self) {
            try AntigravityProvider.parseUsage(try json(#"{"groups": []}"#), fetchedAt: .now)
        }
    }

    @Test func antigravityTierFormattingCoversGoogleSubscriptions() throws {
        let ultra = try json("""
        {"jsonrpc":"2.0","id":2,"result":{"_meta":{"antigravity":{"tier":{"name":"Google AI Ultra","id":"g1-ultra-lite-tier"}}}}}
        """)
        #expect(AntigravityProvider.parseACPTier(ultra) == "AI Ultra")

        let pro = try json("""
        {"jsonrpc":"2.0","id":2,"result":{"_meta":{"antigravity":{"tier":{"name":"Google AI Pro","id":"g1-pro-tier"}}}}}
        """)
        #expect(AntigravityProvider.parseACPTier(pro) == "AI Pro")

        let plus = try json("""
        {"jsonrpc":"2.0","id":2,"result":{"_meta":{"antigravity":{"tier":{"name":"Google AI Plus","id":"g1-plus-tier"}}}}}
        """)
        #expect(AntigravityProvider.parseACPTier(plus) == "AI Plus")

        #expect(AntigravityProvider.planName(name: "Google One AI Pro", id: "g1-pro-tier") == "AI Pro")
        #expect(AntigravityProvider.planName(name: "Google AI Free", id: "free-tier") == "Free")
        #expect(AntigravityProvider.planName(name: "Gemini Code Assist for individuals", id: "free-tier") == "Free")
        #expect(AntigravityProvider.planName(name: "Gemini Code Assist Standard", id: "standard-tier") == "Standard")
        #expect(AntigravityProvider.planName(name: "Gemini Code Assist Enterprise", id: "enterprise-tier") == "Enterprise")
        #expect(AntigravityProvider.planName(name: "Gemini Enterprise", id: nil) == "Enterprise")
        #expect(AntigravityProvider.planName(name: nil, id: "g1-ultra-lite-tier") == "AI Ultra")
        #expect(AntigravityProvider.planName(name: nil, id: "g1-pro-tier") == "AI Pro")
        #expect(AntigravityProvider.planName(name: nil, id: "free-tier") == "Free")
        #expect(AntigravityProvider.planName(name: nil, id: nil) == nil)

        let usageWithPlan = try json("""
        {"tier": {"name": "Google AI Pro", "id": "g1-pro-tier"},
         "groups": [{"name": "Gemini Models", "buckets": [
           {"id": "gemini-5h", "window": "5h", "remaining_fraction": 0.9, "reset_time": "2026-11-16T03:36:04Z"}]}]}
        """)
        #expect(try AntigravityProvider.parseUsage(usageWithPlan, fetchedAt: .now).plan == "AI Pro")
        #expect(try AntigravityProvider.parseUsage(usageWithPlan, plan: "AI Ultra", fetchedAt: .now).plan == "AI Ultra")
    }

    private func bytes(_ hex: String) -> ArraySlice<UInt8> {
        ArraySlice(stride(from: 0, to: hex.count, by: 2).map {
            let start = hex.index(hex.startIndex, offsetBy: $0)
            return UInt8(hex[start..<hex.index(start, offsetBy: 2)], radix: 16)!
        })
    }

    /// A `gen_metadata.data` row from Antigravity CLI 1.5.9, trimmed to the fields GlassUsage reads.
    @Test func antigravityGenerationSeparatesCacheReadsFromInput() throws {
        let row = bytes("0ac601225708f50b10f05618d21128946c30183a28626f742d62366566383335392d303634632d343435352d383633622d37363364333264323364386348f10650e10a5a1731597a37616f4b32475a5849694c4d50796347733641499a011167656d696e692d342d687964726f67656ea201240a0a6d6f64656c5f656e756d12164d4f44454c5f504c414345484f4c4445525f4d353235a201140a0f6c6173745f737465705f696e646578120132aa011847656d696e69203420487964726f67656e20284869676829")
        let generation = try #require(AntigravityLogs.generation(row))
        let record = try #require(generation.records.first)
        #expect(generation.records.count == 1)
        #expect(record.model == "gemini-4-hydrogen")
        #expect(record.tokens == TokenCounts(input: 11120, output: 2258, cacheRead: 13844, cacheWrite: 0),
                "output already includes the 881 thinking tokens")
        #expect(record.id == "1Yz7aoK2GZXIiLMPycGs6AI")
        #expect(generation.lastStepIndex == 2)
        #expect(generation.at == nil, "the CLI dates calls by their step")
    }

    @Test func antigravityCancelledGenerationHasNoUsage() throws {
        #expect(try #require(AntigravityLogs.generation(bytes("0a05220308a70a"))).records.isEmpty)
    }

    /// T3 Code's Antigravity runtime can keep usage only in `steps.metadata`, naming the model by display
    /// name: time 8 {1700000000}, usage 9 {model 1402, input 100, response 40, thinking 60, id "r1"},
    /// model 24 {1402, "Claude 5.5 Opus (Thinking)"}, and a billed retry 28 {2 {input 7, output 3, id "r2"}}.
    @Test func antigravityStepOnlyUsageCountsRetriesAndNamesModel() throws {
        let step = try #require(AntigravityLogs.step(bytes("42060880e2cfaa064a0d08fa0a1064483c50285a027231c2011f08fa0a421a436c6175646520352e35204f70757320285468696e6b696e6729e2010a1208100718035a027232")))
        #expect(step.at == Date(timeIntervalSince1970: 1_700_000_000))
        #expect(step.records.map(\.id) == ["r1", "r2"])
        #expect(step.records.map(\.model) == ["claude-opus-5-5-thinking", "claude-opus-5-5-thinking"])
        #expect(step.records.first?.tokens == TokenCounts(input: 100, output: 100, cacheRead: 0, cacheWrite: 0),
                "no total output field: thinking plus response")
        #expect(step.records.last?.tokens == TokenCounts(input: 7, output: 3, cacheRead: 0, cacheWrite: 0))
    }

    @Test func antigravityDisplayNamesBecomeCatalogIDs() {
        #expect(AntigravityLogs.modelName(id: nil, name: "Claude 5.5 Opus (Thinking)") == "claude-opus-5-5-thinking")
        #expect(AntigravityLogs.modelName(id: nil, name: "Claude 5.2 Fable (Thinking)") == "claude-fable-5-2-thinking")
        #expect(AntigravityLogs.modelName(id: "MODEL_PLACEHOLDER_M525", name: "Gemini 3.8 Flash (Low)") == "gemini-3.8-flash-low")
        #expect(AntigravityLogs.modelName(id: "gemini-3.8-flash-n", name: "Gemini 3.8 Flash (Low)") == "gemini-3.8-flash-n")
    }

    /// The desktop app's rows carry only a config id and a placeholder; a named model still wins.
    @Test func antigravityDesktopPlaceholdersNameTheirModel() throws {
        let row = bytes("0a48220b08f807106418325a0272319a011267656d696e692d70726f2d64656661756c74a201230a0a6d6f64656c5f656e756d12154d4f44454c5f504c414345484f4c4445525f4d3136")
        let generation = try #require(AntigravityLogs.generation(row))
        #expect(generation.records.first?.model == "gemini-3.1-pro-high", "not the config id gemini-pro-default")
        #expect(AntigravityLogs.modelName(id: "gemini-3.8-flash-n", name: nil, placeholder: "MODEL_PLACEHOLDER_M16") == "gemini-3.8-flash-n")
        #expect(AntigravityLogs.modelName(id: "gemini-pro-default", name: nil, placeholder: "MODEL_PLACEHOLDER_M999") == "gemini-pro-default")
    }

    @Test func antigravityFlashPricesWithoutTheCatalog() throws {
        let flash = try #require(PricingTable.builtIn.price(for: "gemini-3.8-flash-n"))
        #expect(flash.output == 3.75 / 1e6)
        let neon = try #require(PricingTable.builtIn.price(for: "gemini-4-neon"))
        #expect(neon.input == 3 / 1e6)
        #expect(neon.output == 15 / 1e6)
    }

    @Test func geminiFourPricesFromItsProviderPrefixedCatalogEntry() throws {
        let table = try PricingTable.parseCatalog(Data("""
        {"gemini/gemini-4-hydrogen": {"input_cost_per_token": 1.5e-6, "output_cost_per_token": 7.5e-6},
         "gemini-3.8-flash": {"input_cost_per_token": 7.5e-7, "output_cost_per_token": 3.75e-6},
         "gemini/gemini-3.8-flash": {"input_cost_per_token": 9e-7, "output_cost_per_token": 9e-6},
         "github_copilot/gemini-4-carbon": {"input_cost_per_token": 2e-6, "output_cost_per_token": 1e-5}}
        """.utf8))
        #expect(table.price(for: "gemini-4-hydrogen")?.output == 7.5e-6)
        #expect(table.price(for: "gemini-3.8-flash")?.output == 3.75e-6, "the bare entry wins over the prefixed one")
        #expect(table.prices["gemini-4-carbon"] == nil, "resellers' copies are skipped")
    }

    @Test func antigravityWorkspaceIsAFolderPath() {
        #expect(AntigravityLogs.workspace(ProtoMessage(bytes("3a1566696c653a2f2f2f776f726b2f6d79253230617070"))) == "/work/my app",
                "field 7, percent-decoded")
        #expect(AntigravityLogs.workspace(ProtoMessage(bytes("0a120a1066696c653a2f2f2f776f726b2f617069"))) == "/work/api",
                "falls back to 1.1")
        #expect(AntigravityLogs.workspace(ProtoMessage(bytes("3a1568747470733a2f2f6578616d706c652e636f6d2f78"))) == nil,
                "only file URIs are folders")

        func field7(_ uri: String) -> [UInt8] {
            let utf8 = Array(uri.utf8)
            return [0x3a, UInt8(utf8.count)] + utf8
        }
        let attachments = "/Users/me/.t3/userdata/attachments"
        let projectFirst = field7("file:///work/app") + field7("file://\(attachments)")
        #expect(AntigravityLogs.workspace(ProtoMessage(ArraySlice(projectFirst)), attachmentsPath: attachments) == "/work/app",
                "skips T3 Code's trailing attachments workspace")
        let attachmentsFirst = field7("file://\(attachments)") + field7("file:///work/app")
        #expect(AntigravityLogs.workspace(ProtoMessage(ArraySlice(attachmentsFirst)), attachmentsPath: attachments) == "/work/app",
                "skips T3 Code's attachments workspace regardless of order")
        let attachmentsOnly = field7("file://\(attachments)")
        #expect(AntigravityLogs.workspace(ProtoMessage(ArraySlice(attachmentsOnly)), attachmentsPath: attachments) == nil)
    }

    @Test func antigravityConversationDirectoriesIncludeACP() throws {
        let root = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appending(path: "glassusage-agy-dirs-\(UUID().uuidString)", directoryHint: .isDirectory)
        let t3Profiles = root.appending(path: ".t3/userdata/providers/antigravity", directoryHint: .isDirectory)
        let t3Account = t3Profiles.appending(path: "acct1", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: t3Account, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        func normalize(_ url: URL) -> String {
            let path = url.standardizedFileURL.path
            return path.hasPrefix("/private/var/") ? String(path.dropFirst("/private".count)) : path
        }
        let paths = AntigravityLogs.conversationDirectories(home: root, t3Profiles: t3Profiles).map(normalize)
        let base = normalize(root)
        #expect(paths == [
            "\(base)/.gemini/antigravity-cli/conversations",
            "\(base)/.gemini/antigravity-acp/conversations",
            "\(base)/.gemini/antigravity/conversations",
            "\(base)/.gemini/antigravity-ide/conversations",
            "\(base)/.t3/userdata/providers/antigravity/acct1/antigravity-acp/conversations",
        ])
    }

    @Test func claudeUsageReadsFiveHourAndWeek() throws {
        let snapshot = try ClaudeProvider.parseUsage(try json("""
        {"five_hour": {"utilization": 37.0, "resets_at": "2026-11-16T22:00:00.123456+00:00"},
         "seven_day": {"utilization": 81.5, "resets_at": "2026-11-20T08:00:00+00:00"},
         "seven_day_opus": null}
        """), plan: ClaudeProvider.planName(subscription: "max", tier: "default_claude_max_20x"), fetchedAt: .now)

        #expect(snapshot.plan == "Max 20x")
        #expect(snapshot.windows.map(\.key) == ["session", "weekly"])
        #expect(snapshot.windows.map(\.percent) == [37, 81.5])
        #expect(snapshot.windows.first?.resetsAt == Date(timeIntervalSince1970: 1_794_866_400),
                "microsecond timestamps with an offset must parse")
    }

    @Test func claudeIdleSessionLeavesWeekOnly() throws {
        let snapshot = try ClaudeProvider.parseUsage(try json("""
        {"five_hour": null, "seven_day": {"utilization": 3, "resets_at": "2026-11-20T08:00:00Z"}}
        """), plan: nil, fetchedAt: .now)
        #expect(snapshot.windows.map(\.key) == ["weekly"])
    }

    @Test func claudeCredentialsChecksEveryConfigDir() {
        let home = URL(fileURLWithPath: "/Users/me")
        #expect(ClaudeProvider.credentialsFileURLs(configDir: nil, home: home).map(\.path)
            == ["/Users/me/.claude/.credentials.json"])
        #expect(ClaudeProvider.credentialsFileURLs(configDir: "/work/a, /work/b ,", home: home).map(\.path)
            == ["/work/a/.credentials.json", "/work/b/.credentials.json"])
    }

    @Test func claudeProfileParsesCurrentSubscriptionAndTier() throws {
        let pro = try #require(ClaudeProvider.parseProfile(try json("""
        {"account": {"uuid": "acct-1", "email": "me@example.com", "has_claude_max": false, "has_claude_pro": true},
         "organization": {"organization_type": "claude_pro", "rate_limit_tier": "default_claude_ai"}}
        """)))
        #expect(pro == ClaudeProvider.AccountMetadata(plan: "Pro", email: "me@example.com", accountUUID: "acct-1"))

        let max5 = try #require(ClaudeProvider.parseProfile(try json("""
        {"account": {"has_claude_max": true, "has_claude_pro": false},
         "organization": {"organization_type": "claude_max", "rate_limit_tier": "default_claude_max_5x"}}
        """)))
        #expect(max5.plan == "Max 5x")

        let max20 = try #require(ClaudeProvider.parseProfile(try json("""
        {"account": {"has_claude_max": true},
         "organization": {"organization_type": "claude_max", "rate_limit_tier": "default_claude_max_20x"}}
        """)))
        #expect(max20.plan == "Max 20x")

        let team = try #require(ClaudeProvider.parseProfile(try json("""
        {"organization": {"organization_type": "claude_team", "rate_limit_tier": "default_claude_ai"}}
        """)))
        #expect(team.plan == "Team")

        let fallbackFlags = try #require(ClaudeProvider.parseProfile(try json("""
        {"account": {"has_claude_max": false, "has_claude_pro": true}, "organization": {}}
        """)))
        #expect(fallbackFlags.plan == "Pro")
    }

    @Test func claudeLocalConfigOverridesStaleKeychainPlanOnlyForMatchingAccount() throws {
        let staleKeychain = try #require(ClaudeProvider.parseCredentials(Data("""
        {"claudeAiOauth": {
          "accessToken": "tok",
          "subscriptionType": "max",
          "subscriptionTypeSource": "sign_in",
          "rateLimitTier": "default_claude_max_5x",
          "accountUuid": "acct-1",
          "scopes": ["user:inference", "user:profile"]
        }}
        """.utf8)))
        #expect(staleKeychain.plan == "Max 5x")
        #expect(staleKeychain.supportsProfile)

        let matchingConfig = try #require(ClaudeProvider.parseLocalConfig(try json("""
        {"oauthAccount": {
          "accountUuid": "acct-1",
          "emailAddress": "me@example.com",
          "organizationType": "claude_pro",
          "organizationRateLimitTier": "default_claude_ai",
          "userRateLimitTier": null
        }}
        """)))
        let updated = ClaudeProvider.applying(matchingConfig, to: staleKeychain)
        #expect(updated.plan == "Pro")
        #expect(updated.email == "me@example.com")

        let otherAccountConfig = try #require(ClaudeProvider.parseLocalConfig(try json("""
        {"oauthAccount": {
          "accountUuid": "acct-2",
          "emailAddress": "other@example.com",
          "organizationType": "claude_pro",
          "organizationRateLimitTier": "default_claude_ai"
        }}
        """)))
        let unchanged = ClaudeProvider.applying(otherAccountConfig, to: staleKeychain)
        #expect(unchanged.plan == "Max 5x", "must not apply another account's .claude.json")
        #expect(unchanged.email == nil)

        let restricted = try #require(ClaudeProvider.parseCredentials(Data("""
        {"claudeAiOauth": {"accessToken": "tok", "scopes": ["user:inference"]}}
        """.utf8)))
        #expect(!restricted.supportsProfile)
        #expect(ClaudeProvider.planName(subscription: "pro", tier: "default_claude_max_5x") == "Pro")
    }

    @Test func codexWindowsSortShortestFirst() throws {
        let fetchedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let snapshot = try CodexProvider.parseUsage(try json("""
        {"plan_type": "plus", "rate_limit": {
          "primary_window": {"used_percent": 40, "limit_window_seconds": 604800, "reset_at": 1800300000},
          "secondary_window": {"used_percent": 12, "limit_window_seconds": 18000, "reset_after_seconds": 600}}}
        """), fetchedAt: fetchedAt)

        #expect(snapshot.plan == "Plus")
        #expect(snapshot.windows.map(\.key) == ["session", "weekly"])
        #expect(snapshot.windows.map(\.percent) == [12, 40])
        #expect(snapshot.windows.first?.resetsAt == fetchedAt.addingTimeInterval(600))
        #expect(snapshot.windows.last?.resetsAt == Date(timeIntervalSince1970: 1_800_300_000))
    }

    @Test func retryAfterReadsSecondsAndHTTPDates() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(HTTP.retryDate("120", now: now) == now.addingTimeInterval(120))
        #expect(HTTP.retryDate("Wed, 21 Oct 2026 07:28:00 GMT", now: now) == Date(timeIntervalSince1970: 1_792_567_680))
        #expect(HTTP.retryDate(nil, now: now) == nil)
    }

    @Test func isoDateParsesOffsetsFractionalSecondsAndLeapDays() throws {
        let valid = [
            "2026-11-16T22:00:00Z",
            "2026-11-16T22:00:00z",
            "2026-11-16T22:00:00.123Z",
            "2026-11-16T22:00:00.123456+00:00",
            "2026-11-16T22:00:00.987654321-06:00",
            "2026-07-04T05:30:15+05:30",
            "2024-02-29T23:59:59Z",
            "2000-02-29T00:00:00Z",
            "2026-01-01T00:00:00+0200",
            "2026-12-31T23:59:59-08",
        ]
        for raw in valid {
            let fast = JSON.parseFastISO8601(raw)
            let parsed = try json(#"{"t":"\#(raw)"}"#)["t"].isoDate
            let stripped = raw.replacing(/\.\d+/, with: "")
            let expected = try Date(stripped, strategy: .iso8601)
            #expect(fast == expected, "fast parser mismatch for \(raw)")
            #expect(parsed == expected, "isoDate mismatch for \(raw)")
        }

        let invalidFast = [
            "2026-02-29T00:00:00Z", // non-leap year
            "2026-02-30T00:00:00Z",
            "2026-13-01T00:00:00Z",
            "2026-11-16T24:00:00Z",
            "2026-11-16T12:60:00Z",
            "not-a-date",
            "",
        ]
        for raw in invalidFast {
            #expect(JSON.parseFastISO8601(raw) == nil, "fast parser should reject \(raw)")
        }
        #expect(try json(#"{"t":"not-a-date"}"#)["t"].isoDate == nil)
        #expect(try json(#"{"t":""}"#)["t"].isoDate == nil)
    }

    @Test func codexUsageURLEnforcesHTTPSAndSectionBoundaries() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "CodexConfigTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = dir.appending(path: "config.toml")

        // Single-quoted HTTPS base URL at root level is accepted.
        try "chatgpt_base_url = 'https://custom.chatgpt.example/backend-api/'\n".write(to: config, atomically: true, encoding: .utf8)
        #expect(CodexProvider.usageURL(in: dir).absoluteString == "https://custom.chatgpt.example/backend-api/wham/usage")

        // Plain HTTP remote host is rejected in favor of default HTTPS.
        try "chatgpt_base_url = \"http://evil.example/backend-api\"\n".write(to: config, atomically: true, encoding: .utf8)
        #expect(CodexProvider.usageURL(in: dir).absoluteString == "https://chatgpt.com/backend-api/wham/usage")

        // Key inside a TOML [section] does not override the root-level base URL.
        try "[profiles.other]\nchatgpt_base_url = \"https://other.example/backend-api\"\n".write(to: config, atomically: true, encoding: .utf8)
        #expect(CodexProvider.usageURL(in: dir).absoluteString == "https://chatgpt.com/backend-api/wham/usage")
    }

    @Test func antigravityDeduplicatesNoResponseIDAttemptsAndResolvesCompactionSteps() throws {
        func varint(_ value: UInt64) -> [UInt8] {
            var v = value
            var out: [UInt8] = []
            repeat {
                var byte = UInt8(v & 0x7F)
                v >>= 7
                if v != 0 { byte |= 0x80 }
                out.append(byte)
            } while v != 0
            return out
        }
        func fieldVarint(_ field: Int, _ value: Int) -> [UInt8] {
            varint(UInt64((field << 3) | 0)) + varint(UInt64(bitPattern: Int64(value)))
        }
        func fieldBytes(_ field: Int, _ payload: [UInt8]) -> [UInt8] {
            varint(UInt64((field << 3) | 2)) + varint(UInt64(payload.count)) + payload
        }
        func fieldString(_ field: Int, _ text: String) -> [UInt8] {
            fieldBytes(field, Array(text.utf8))
        }
        func usage(input: Int, output: Int, cacheRead: Int = 0) -> [UInt8] {
            var out = fieldVarint(2, input) + fieldVarint(3, output)
            if cacheRead > 0 { out += fieldVarint(5, cacheRead) }
            return out
        }
        func stamp(_ seconds: Int) -> [UInt8] { fieldVarint(1, seconds) }

        // gen 0: single attempt (f4 == f17[0]), NO response ID, model 326 ("gemini-4-neon" / "gemini-4-neon-high")
        let u0 = usage(input: 1000, output: 200, cacheRead: 5000)
        let gen0 = fieldBytes(1,
            fieldVarint(3, 326)
            + fieldBytes(4, u0)
            + fieldBytes(9, fieldBytes(4, stamp(1_796_054_025)))
            + fieldBytes(17, fieldBytes(2, u0))
            + fieldString(19, "gemini-4-neon")
            + fieldString(21, "gemini-4-neon-high"))

        // gen 1: two attempts where f4 == attempt1 + attempt2, NO response ID
        let a1 = usage(input: 300, output: 100, cacheRead: 2000)
        let a2 = usage(input: 700, output: 150, cacheRead: 3000)
        let sum12 = usage(input: 1000, output: 250, cacheRead: 5000)
        let gen1 = fieldBytes(1,
            fieldVarint(3, 326)
            + fieldBytes(4, sum12)
            + fieldBytes(9, fieldBytes(4, stamp(1_796_054_100)))
            + fieldBytes(17, fieldBytes(2, a1))
            + fieldBytes(17, fieldBytes(2, a2))
            + fieldString(19, "gemini-4-neon")
            + fieldString(21, "gemini-4-neon-high"))

        // step 1: mirrors gen 0 (f20 present with f3 omitted -> proto3 default 0!), named "gemini-4-neon-high"
        let step1 = fieldBytes(8, stamp(1_796_054_030))
            + fieldBytes(9, u0)
            + fieldVarint(11, 326)
            + fieldBytes(20, fieldString(1, "conv-1") + fieldVarint(2, 1))
            + fieldBytes(24, fieldString(8, "gemini-4-neon-high"))

        // step 2 & 3: mirror the two attempts of gen 1 (f20.f3 = 1)
        let step2 = fieldBytes(8, stamp(1_796_054_105))
            + fieldBytes(9, a1)
            + fieldVarint(11, 326)
            + fieldBytes(20, fieldString(1, "conv-1") + fieldVarint(2, 2) + fieldVarint(3, 1))
            + fieldBytes(24, fieldString(8, "gemini-4-neon-high"))
        let step3 = fieldBytes(8, stamp(1_796_054_110))
            + fieldBytes(9, a2)
            + fieldVarint(11, 326)
            + fieldBytes(20, fieldString(1, "conv-1") + fieldVarint(2, 3) + fieldVarint(3, 1))
            + fieldBytes(24, fieldString(8, "gemini-4-neon-high"))

        // step 4: compaction step (step_type 23) — no f24, no f11, f9 == f28[0], distinct tokens, f20.f3 = 1
        let compact = usage(input: 4000, output: 500, cacheRead: 240_000)
        let step4 = fieldBytes(8, stamp(1_796_054_200))
            + fieldBytes(9, compact)
            + fieldBytes(20, fieldString(1, "conv-1") + fieldVarint(2, 4) + fieldVarint(3, 1))
            + fieldBytes(28, fieldBytes(2, compact))

        let dbURL = FileManager.default.temporaryDirectory.appending(path: "agy-dedupe-\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: dbURL) }

        var db: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }

        let schema = """
        CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB);
        CREATE TABLE steps (idx INTEGER PRIMARY KEY, metadata BLOB);
        """
        #expect(sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK)

        func insert(_ sql: String, idx: Int64, bytes: [UInt8]) {
            var stmt: OpaquePointer?
            #expect(sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK)
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, idx)
            let bindStatus = bytes.withUnsafeBytes { raw in
                sqlite3_bind_blob(stmt, 2, raw.baseAddress, Int32(raw.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            #expect(bindStatus == SQLITE_OK)
            #expect(sqlite3_step(stmt) == SQLITE_DONE)
        }
        insert("INSERT INTO gen_metadata (idx, data) VALUES (?, ?)", idx: 0, bytes: gen0)
        insert("INSERT INTO gen_metadata (idx, data) VALUES (?, ?)", idx: 1, bytes: gen1)
        insert("INSERT INTO steps (idx, metadata) VALUES (?, ?)", idx: 1, bytes: step1)
        insert("INSERT INTO steps (idx, metadata) VALUES (?, ?)", idx: 2, bytes: step2)
        insert("INSERT INTO steps (idx, metadata) VALUES (?, ?)", idx: 3, bytes: step3)
        insert("INSERT INTO steps (idx, metadata) VALUES (?, ?)", idx: 4, bytes: step4)

        let entries = try #require(AntigravityLogs.entriesResult(in: dbURL))
        // Expected: gen 0 (1 entry), gen 1 attempts a1 & a2 (2 entries), compaction step 4 (1 entry) = 4 total.
        #expect(entries.count == 4, "no double-counting f4/f17, no triple-counting steps, no double-counting compaction f9/f28")
        #expect(entries.allSatisfy { $0.model == "gemini-4-neon" }, "compaction step resolves to gemini-4-neon, never 'antigravity'")
        let total = entries.reduce(into: TokenCounts()) { $0 += $1.tokens }
        #expect(total == TokenCounts(input: 6000, output: 950, cacheRead: 250_000, cacheWrite: 0))
    }
}

