import Foundation
import Testing
@testable import GlassUsage

/// Token counting from local logs: dedupe keys, cumulative deltas, partial lines and day buckets.
@Suite struct LocalUsageTests {
    private func json(_ text: String) throws -> JSON { try JSON(data: Data(text.utf8)) }

    @Test func claudeCodeContentBlocksShareOneKey() throws {
        func line(_ block: String) throws -> JSON {
            try json("""
            {"type":"assistant","timestamp":"2026-11-16T10:00:00.123Z","requestId":"req_1","message":{"id":"msg_1",\
            "model":"claude-opus-5-5","content":[{"type":"\(block)"}],"usage":{"input_tokens":10,"output_tokens":20,\
            "cache_read_input_tokens":300,"cache_creation_input_tokens":40,"cache_creation":{"ephemeral_1h_input_tokens":40}}}}
            """)
        }
        let text = try #require(LogParsers.claudeCode(try line("text")))
        let tool = try #require(LogParsers.claudeCode(try line("tool_use")))

        #expect(text.key == tool.key, "one response is logged once per content block and must count once")
        #expect(text.tokens == TokenCounts(input: 10, output: 20, cacheRead: 300, cacheWrite: 40))
        #expect(text.cacheWrite1h == 40)
    }

    @Test func claudeCodeSyntheticMessagesDoNotCount() throws {
        let line = try json("""
        {"type":"assistant","timestamp":"2026-11-16T10:00:00Z","message":{"model":"<synthetic>","usage":{"input_tokens":5}}}
        """)
        #expect(LogParsers.claudeCode(line) == nil)
    }

    @Test func codexCountsDeltasOfCumulativeTotals() throws {
        var state = LogParsers.CodexState()
        func tokenCount(_ input: Int, _ cached: Int, _ output: Int, at second: Int) throws -> UsageEntry? {
            try LogParsers.codex(json("""
            {"type":"event_msg","timestamp":"2026-11-16T10:00:\(String(format: "%02d", second))Z","payload":{"type":"token_count",\
            "info":{"total_token_usage":{"input_tokens":\(input),"cached_input_tokens":\(cached),"output_tokens":\(output),"total_tokens":\(input + output)}}}}
            """), state: &state, fileStem: "rollout-a")
        }
        _ = LogParsers.codex(try json(#"{"type":"session_meta","timestamp":"2026-11-16T10:00:00Z","payload":{"id":"s1","cwd":"/work/api"}}"#),
                             state: &state, fileStem: "rollout-a")
        _ = LogParsers.codex(try json(#"{"type":"turn_context","payload":{"model":"gpt-5.1-codex-max"}}"#),
                             state: &state, fileStem: "rollout-a")

        let first = try #require(try tokenCount(1000, 600, 50, at: 1))
        #expect(first.tokens == TokenCounts(input: 400, output: 50, cacheRead: 600, cacheWrite: 0), "cached input is inside input")
        #expect(first.model == "gpt-5.1-codex-max")
        #expect(first.project == "/work/api")

        #expect(try tokenCount(1000, 600, 50, at: 2) == nil, "a repeated snapshot adds nothing")

        let second = try #require(try tokenCount(1500, 900, 80, at: 3))
        #expect(second.tokens == TokenCounts(input: 200, output: 30, cacheRead: 300, cacheWrite: 0))
    }

    @Test func ompMessagesTakeTheSessionHeadersFolder() throws {
        var project: String?
        #expect(LogParsers.omp(try json(#"{"type":"session","version":3,"id":"s","cwd":"/work/app"}"#), project: &project) == nil)
        let entry = try #require(LogParsers.omp(try json("""
        {"type":"message","id":"m1","timestamp":"2026-11-16T10:00:00Z","message":{"role":"assistant","provider":"anthropic",\
        "model":"claude-opus-5-5","usage":{"input":10,"output":5,"cacheRead":0,"cacheWrite":0}}}
        """), project: &project))
        #expect(entry.project == "/work/app")
    }

    @Test func ompCountsGeminiMessages() throws {
        var project: String?
        let gemini = try #require(LogParsers.omp(try json("""
        {"type":"message","id":"m1","timestamp":"2026-11-16T10:00:00Z","message":{"role":"assistant","provider":"google-antigravity",\
        "model":"gemini-4-neon","usage":{"input":100,"output":25,"cacheRead":0,"cacheWrite":0}}}
        """), project: &project))
        #expect(gemini.provider == .antigravity)
    }

    private func projectSummary(_ projects: [(String?, Int)]) -> [ProjectSpend] {
        let now = Date.now
        let entries = projects.enumerated().map { index, project in
            UsageEntry(key: "\(index)", at: now, provider: .claude, source: .omp, model: "unpriced-model",
                       tokens: TokenCounts(input: project.1, output: 0, cacheRead: 0, cacheWrite: 0),
                       cacheWrite1h: 0, recordedCost: nil, project: project.0)
        }
        return SpendSummary(reports: [LocalUsageReport.build(provider: .claude, entries: entries, pricing: .builtIn, days: 30, now: now)],
                            range: .today, unit: .value).projects
    }

    @Test func smallAndTemporaryProjectsFoldIntoOtherLast() {
        let scratch = AntigravityLogs.t3ScratchPath
        #expect(!scratch.hasSuffix("/"), "t3ScratchPath must not have a trailing slash")
        #expect(!AntigravityLogs.t3AttachmentsPath.hasSuffix("/"), "t3AttachmentsPath must not have a trailing slash")
        #expect(ProjectNames.isTemporary(scratch + "/2026-11-23-diagnose-wifi"))
        let projects = projectSummary([
            ("/w/a", 3000), ("/w/b", 2000), ("/w/c", 1000), ("/w/tiny", 10), (nil, 500),
            ("/private/var/folders/68/x/T/resume-llm", 400), ("/tmp/run", 100),
            ("\(scratch)/2026-11-23-diagnose-wifi", 250),
        ])
        #expect(projects.map(\.name) == ["a", "b", "c", "Other"], "below 1%, temporary and T3 scratch folders fold into Other")
        #expect(projects.last?.tokens.total == 1260, "Other keeps their tokens so the rows add up")
    }

    @Test func projectRowsCapAtFiveIncludingOther() {
        let five = projectSummary((1...5).map { ("/w/p\($0)", 1000) })
        #expect(five.count == 5 && !five.contains { $0.path.isEmpty }, "five projects fit without an Other row")

        let six = projectSummary((1...6).map { ("/w/p\($0)", 1000 * $0) })
        #expect(six.map(\.name) == ["p6", "p5", "p4", "p3", "Other"])
        #expect(six.last?.tokens.total == 3000)
    }

    @Test func projectsRankAcrossProvidersWithDistinctNames() {
        let home = URL.homeDirectory.path
        let now = Date.now
        func entry(_ key: String, _ provider: ProviderID, _ project: String?, _ tokens: Int) -> UsageEntry {
            UsageEntry(key: key, at: now, provider: provider, source: .omp, model: "unpriced-model",
                       tokens: TokenCounts(input: tokens, output: 0, cacheRead: 0, cacheWrite: 0),
                       cacheWrite1h: 0, recordedCost: nil, project: project)
        }
        let entries = [
            entry("a", .claude, "\(home)/work/app", 300), entry("b", .codex, "\(home)/work/app", 200),
            entry("c", .claude, "\(home)/personal/app", 400), entry("d", .antigravity, nil, 100), entry("e", .claude, home, 50),
        ]
        let reports = [ProviderID.claude, .codex, .antigravity].map {
            LocalUsageReport.build(provider: $0, entries: entries, pricing: .builtIn, days: 30, now: now)
        }
        let projects = SpendSummary(reports: reports, range: .today, unit: .value).projects

        #expect(projects.map(\.name) == ["work/app", "personal/app", "~", "Other"], "one project across providers, Other last")
        #expect(projects.map(\.tokens.total) == [500, 400, 50, 100])
    }

    @Test func listsRankByTheChosenUnitWithSourcesSplitOut() {
        let now = Date.now
        func entry(_ key: String, _ provider: ProviderID, _ source: LocalSource, _ model: String, _ project: String, _ tokens: Int) -> UsageEntry {
            UsageEntry(key: key, at: now, provider: provider, source: source, model: model,
                       tokens: TokenCounts(input: tokens, output: 0, cacheRead: 0, cacheWrite: 0),
                       cacheWrite1h: 0, recordedCost: nil, project: project)
        }
        // The cheap model burns the most tokens; Opus ($4/M input) costs more: $2 and $0.80 against $0.50.
        let entries = [
            entry("a", .codex, .codexCLI, "gpt-5.1-codex-mini", "/w/cheap", 2_000_000),
            entry("b", .claude, .claudeCode, "claude-opus-5-5", "/w/dear", 500_000),
            entry("c", .claude, .omp, "claude-opus-5-5", "/w/dear", 200_000),
        ]
        let reports = [ProviderID.claude, .codex].map {
            LocalUsageReport.build(provider: $0, entries: entries, pricing: .builtIn, days: 30, now: now)
        }
        let summary = SpendSummary(reports: reports, range: .today, unit: .value)

        #expect(summary.models.map(\.model) == ["claude-opus-5-5", "gpt-5.1-codex-mini"])
        #expect(summary.projects.map(\.name) == ["dear", "cheap"])
        #expect(summary.sources.map(\.source) == [.claudeCode, .omp, .codexCLI])
        #expect(summary.sources.map(\.tokens.total) == [500_000, 200_000, 2_000_000])
        #expect(abs(summary.sources.reduce(0) { $0 + $1.cost } - summary.cost) < 1e-9, "sources add up to the range")

        let byTokens = SpendSummary(reports: reports, range: .today, unit: .tokens)
        #expect(byTokens.models.map(\.model) == ["gpt-5.1-codex-mini", "claude-opus-5-5"])
        #expect(byTokens.projects.map(\.name) == ["cheap", "dear"])
        #expect(byTokens.sources.map(\.source) == [.codexCLI, .claudeCode, .omp])
    }

    @Test func codexForkSkipsReplayedHistory() throws {
        var state = LogParsers.CodexState()
        _ = LogParsers.codex(try json("""
        {"type":"session_meta","timestamp":"2026-11-16T10:00:00Z","payload":{"id":"child","forked_from_id":"parent"}}
        """), state: &state, fileStem: "rollout-b")
        let replay = try json("""
        {"type":"event_msg","timestamp":"2026-11-16T10:00:01Z","payload":{"type":"token_count",\
        "info":{"total_token_usage":{"input_tokens":5000,"output_tokens":100,"total_tokens":5100}}}}
        """)
        #expect(LogParsers.codex(replay, state: &state, fileStem: "rollout-b") == nil)

        let fresh = try json("""
        {"type":"event_msg","timestamp":"2026-11-16T10:02:00Z","payload":{"type":"token_count",\
        "info":{"total_token_usage":{"input_tokens":5200,"output_tokens":130,"total_tokens":5330}}}}
        """)
        #expect(LogParsers.codex(fresh, state: &state, fileStem: "rollout-b")?.tokens.input == 200,
                "the first turn after the fork counts only what it added")
    }

    @Test func halfWrittenLastLineIsReadOnceComplete() {
        let needles = [Array("usage".utf8)]
        var lines: [String] = []
        let partial = Data(#"{"usage":1}\#n{"usage":2"#.utf8)
        let consumed = LocalUsageScanner.forEachLine(in: partial, from: 0, containingAny: needles) {
            lines.append(String(decoding: $0, as: UTF8.self))
        }
        #expect(lines == [#"{"usage":1}"#])
        #expect(consumed == 12, "stops after the last newline")

        let complete = partial + Data("}\n{\"other\":3}\n".utf8)
        let end = LocalUsageScanner.forEachLine(in: complete, from: consumed, containingAny: needles) {
            lines.append(String(decoding: $0, as: UTF8.self))
        }
        #expect(lines == [#"{"usage":1}"#, #"{"usage":2}"#], "the finished line is read; lines without a needle are skipped")
        #expect(end == complete.count)
    }

    @Test func entriesLandOnTheirLocalDay() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Chicago"))
        func at(_ day: Int, _ hour: Int, _ minute: Int) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: 11, day: day, hour: hour, minute: minute))!
        }
        func entry(_ key: String, _ date: Date) -> UsageEntry {
            UsageEntry(key: key, at: date, provider: .claude, source: .claudeCode, model: "claude-opus-5-5",
                       tokens: TokenCounts(input: 1_000_000, output: 0, cacheRead: 0, cacheWrite: 0),
                       cacheWrite1h: 0, recordedCost: nil)
        }
        let report = LocalUsageReport.build(
            provider: .claude,
            entries: [entry("late", at(15, 23, 59)), entry("early", at(16, 0, 1)), entry("old", at(13, 12, 0))],
            pricing: .builtIn, days: 3, now: at(16, 9, 0), calendar: calendar)

        #expect(report.days.map(\.day) == [at(14, 0, 0), at(15, 0, 0), at(16, 0, 0)])
        #expect(report.days.map(\.tokens) == [0, 1_000_000, 1_000_000], "an entry before the first day is left out")
        #expect(abs((report.days.last?.cost ?? 0) - 4) < 1e-9, "priced from the built-in table at $4 per million input tokens")
        #expect(!report.hasUnpriced)
    }

    @Test func buildAllMatchesPerProviderBuildAcrossDSTBoundary() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Chicago"))
        // Nov 1, 2026 is the US fall-back DST transition (25-hour day in America/Chicago).
        func at(_ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour, minute: minute))!
        }
        let entries = [
            UsageEntry(key: "c1", at: at(10, 31, 23, 30), provider: .claude, source: .claudeCode,
                       model: "claude-opus-5-5", tokens: TokenCounts(input: 500_000, output: 0, cacheRead: 0, cacheWrite: 0),
                       cacheWrite1h: 0, recordedCost: nil, project: "/work/app"),
            UsageEntry(key: "c2", at: at(11, 1, 0, 30), provider: .claude, source: .claudeCode,
                       model: "claude-opus-5-5", tokens: TokenCounts(input: 250_000, output: 0, cacheRead: 0, cacheWrite: 0),
                       cacheWrite1h: 0, recordedCost: nil, project: "/work/app"),
            UsageEntry(key: "c3", at: at(11, 1, 23, 45), provider: .claude, source: .omp,
                       model: "claude-opus-5-5", tokens: TokenCounts(input: 250_000, output: 0, cacheRead: 0, cacheWrite: 0),
                       cacheWrite1h: 0, recordedCost: nil, project: "/work/app"),
            UsageEntry(key: "x1", at: at(11, 2, 1, 0), provider: .codex, source: .codexCLI,
                       model: "gpt-5.1-codex-mini", tokens: TokenCounts(input: 1_000_000, output: 0, cacheRead: 0, cacheWrite: 0),
                       cacheWrite1h: 0, recordedCost: nil, project: "/work/api"),
        ]
        let now = at(11, 2, 12, 0)
        let combined = LocalUsageReport.buildAll(
            entries: entries, pricing: .builtIn, days: 3, now: now, calendar: calendar)
        for provider in ProviderID.allCases {
            let single = LocalUsageReport.build(
                provider: provider, entries: entries, pricing: .builtIn, days: 3, now: now, calendar: calendar)
            #expect(combined[provider] == single, "single-pass buildAll must match per-provider build for \(provider)")
        }

        let claude = try #require(combined[.claude])
        #expect(claude.days.map(\.tokens) == [500_000, 500_000, 0], "both ends of the 25-hour DST day bucket into Nov 1")

        let today = Date.now
        let liveEntries = [
            UsageEntry(key: "l1", at: today, provider: .claude, source: .claudeCode,
                       model: "claude-opus-5-5", tokens: TokenCounts(input: 500_000, output: 0, cacheRead: 0, cacheWrite: 0),
                       cacheWrite1h: 0, recordedCost: nil, project: "/work/app"),
            UsageEntry(key: "l2", at: today, provider: .codex, source: .codexCLI,
                       model: "gpt-5.1-codex-mini", tokens: TokenCounts(input: 1_000_000, output: 0, cacheRead: 0, cacheWrite: 0),
                       cacheWrite1h: 0, recordedCost: nil, project: "/work/api"),
        ]
        let live = LocalUsageReport.buildAll(entries: liveEntries, pricing: .builtIn, days: 3, now: today)
        let reports = [try #require(live[.claude]), try #require(live[.codex])]
        let summaryA = SpendSummary(reports: reports, range: .week, unit: .value)
        let summaryB = SpendSummary(reports: reports, range: .week, unit: .value)
        #expect(summaryA == summaryB)
        #expect(summaryA.hasChartUsage)
        #expect(summaryA.hasChartCost)
        #expect(summaryA.days.last?.isToday == true)
        #expect(summaryA.models.first?.displayName == "Opus 5.5")
    }

    @Test func pricingGuardsAndModelDisplayFormatting() throws {
        // Negative write5m clamped when cacheWrite1h exceeds total cacheWrite.
        let tokens = TokenCounts(input: 0, output: 0, cacheRead: 0, cacheWrite: 100)
        let sonnet = try #require(PricingTable.builtIn.price(for: "claude-sonnet-4-5"))
        #expect(sonnet.cost(tokens: tokens, cacheWrite1h: 500) == sonnet.cost(tokens: tokens, cacheWrite1h: 100))

        // Prefix fallback never overprices cheaper tier suffixes (-mini / -nano / -flash / -lite).
        let remoteOnly = PricingTable(
            prices: ["gpt-5.4": ModelPrice(input: 10e-6, output: 30e-6, cacheRead: 1e-6, cacheWrite: 10e-6, cacheWrite1h: nil)],
            fetchedAt: nil)
        #expect(remoteOnly.price(for: "gpt-5.4-nano") == nil)
        #expect(remoteOnly.price(for: "gpt-5.4-2026-08-01")?.input == 10e-6)

        // Display names strip [1m], dates, and effort/thinking qualifiers, and normalize legacy Claude order.
        #expect(ModelNames.display("claude-opus-4-6[1m]") == "Opus 4.6")
        #expect(ModelNames.display("claude-3-5-sonnet-20241022") == "Sonnet 3.5")
        #expect(ModelNames.display("claude-opus-4-6-thinking") == "Opus 4.6")
        #expect(ModelNames.display("gemini-4-neon-high") == "Gemini 4 Neon")
        #expect(ModelNames.display("gemini-4-hydrogen-tiered-high") == "Gemini 4 Hydrogen")
        #expect(ModelNames.display("gemini-3.8-flash-n") == "Gemini 3.8 Flash")
        #expect(ModelNames.display("gemini-4-argon-trial") == "Gemini 4 Argon")
        #expect(ModelNames.display("gpt-5.1-codex-max-high") == "GPT-5.1 Codex Max")
        #expect(ModelNames.display("gpt-5.1-codex-mini") == "GPT-5.1 Codex Mini")
        #expect(ModelNames.display("o3-high") == "o3")
        #expect(ModelNames.display("o4-mini-high") == "o4-mini")

        // SpendSummary.hasUnpriced is scoped to in-range days only.
        let now = Date.now
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: now)!
        let entries = [
            UsageEntry(key: "u1", at: yesterday, provider: .claude, source: .claudeCode,
                       model: "completely-unknown-model", tokens: TokenCounts(input: 1000, output: 0, cacheRead: 0, cacheWrite: 0),
                       cacheWrite1h: 0, recordedCost: nil, project: nil),
            UsageEntry(key: "p1", at: now, provider: .claude, source: .claudeCode,
                       model: "claude-sonnet-4-5", tokens: TokenCounts(input: 1000, output: 0, cacheRead: 0, cacheWrite: 0),
                       cacheWrite1h: 0, recordedCost: nil, project: nil),
        ]
        let report = LocalUsageReport.build(provider: .claude, entries: entries, pricing: .builtIn, days: 7, now: now)
        let todaySummary = SpendSummary(reports: [report], range: .today, unit: .value)
        let weekSummary = SpendSummary(reports: [report], range: .week, unit: .value)
        #expect(!todaySummary.hasUnpriced, "unpriced model from yesterday shouldn't flag Today")
        #expect(weekSummary.hasUnpriced)
    }

    @Test func modelVariantsCombineTokensAndCostWhileKeepingDistinctTiersSeparate() throws {
        let now = Date.now
        func entry(_ key: String, _ provider: ProviderID, _ source: LocalSource, _ model: String, _ input: Int) -> UsageEntry {
            UsageEntry(key: key, at: now, provider: provider, source: source, model: model,
                       tokens: TokenCounts(input: input, output: 0, cacheRead: 0, cacheWrite: 0),
                       cacheWrite1h: 0, recordedCost: nil)
        }

        let entries = [
            // Antigravity: Gemini 4 Neon base + effort variants should combine into one row.
            entry("n1", .antigravity, .antigravity, "gemini-4-neon", 1_000_000),
            entry("n2", .antigravity, .antigravity, "gemini-4-neon-high", 500_000),
            entry("n3", .antigravity, .antigravity, "gemini-4-neon-low", 250_000),
            // Antigravity: Gemini 4 Hydrogen tiered/effort variants combine; stays separate from Neon.
            entry("h1", .antigravity, .antigravity, "gemini-4-hydrogen", 400_000),
            entry("h2", .antigravity, .antigravity, "gemini-4-hydrogen-tiered-high", 100_000),
            // Antigravity: Claude Opus effort variants combine under Antigravity, separate from Claude provider.
            entry("ao1", .antigravity, .antigravity, "claude-opus-5-5-high", 200_000),
            entry("ao2", .antigravity, .antigravity, "claude-opus-5-5-medium", 100_000),
            // Claude: Opus variants (thinking, [1m], dated, max) combine into one row.
            entry("co1", .claude, .claudeCode, "claude-opus-5-5", 300_000),
            entry("co2", .claude, .claudeCode, "claude-opus-5-5-thinking", 200_000),
            entry("co3", .claude, .claudeCode, "claude-opus-5-5[1m]", 100_000),
            // Codex: Codex Max + effort combine, while Codex Mini stays separate.
            entry("x1", .codex, .codexCLI, "gpt-5.1-codex-max", 100_000),
            entry("x2", .codex, .codexCLI, "gpt-5.1-codex-max-high", 100_000),
            entry("x3", .codex, .codexCLI, "gpt-5.1-codex-mini", 500_000),
        ]

        let reports = LocalUsageReport.buildAll(entries: entries, pricing: .builtIn, days: 7, now: now)
        let summary = SpendSummary(reports: Array(reports.values), range: .today, unit: .value)

        let byID = Dictionary(uniqueKeysWithValues: summary.models.map { ($0.id, $0) })
        let neon = try #require(byID["antigravity:gemini-4-neon"])
        #expect(neon.displayName == "Gemini 4 Neon")
        #expect(neon.tokens.total == 1_750_000)
        // Gemini 4 Neon input is $3/M -> 1.75M = $5.25
        #expect(abs(neon.cost - 5.25) < 1e-9)
        #expect(neon.variants == ["gemini-4-neon", "gemini-4-neon-high", "gemini-4-neon-low"])

        let hydrogen = try #require(byID["antigravity:gemini-4-hydrogen"])
        #expect(hydrogen.displayName == "Gemini 4 Hydrogen")
        #expect(hydrogen.tokens.total == 500_000)
        #expect(abs(hydrogen.cost - 0.75) < 1e-9)

        let agOpus = try #require(byID["antigravity:claude-opus-5-5"])
        #expect(agOpus.tokens.total == 300_000)
        let claudeOpus = try #require(byID["claude:claude-opus-5-5"])
        #expect(claudeOpus.tokens.total == 600_000)
        #expect(abs(claudeOpus.cost - 2.40) < 1e-9)

        #expect(byID["codex:gpt-5.1-codex-max"]?.tokens.total == 200_000)
        #expect(byID["codex:gpt-5.1-codex-mini"]?.tokens.total == 500_000)
        #expect(summary.models.count == 6)
    }
}

