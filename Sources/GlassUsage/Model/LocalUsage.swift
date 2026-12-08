import Foundation

/// Agent tools whose local session logs GlassUsage reads for token counts.
nonisolated enum LocalSource: String, Codable, CaseIterable, Sendable {
    case claudeCode, codexCLI, antigravity, omp

    var displayName: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .codexCLI: "Codex CLI"
        case .antigravity: "Antigravity"
        case .omp: "omp"
        }
    }
}

nonisolated struct TokenCounts: Codable, Hashable, Sendable {
    var input = 0
    var output = 0
    var cacheRead = 0
    var cacheWrite = 0

    var total: Int { input + output + cacheRead + cacheWrite }

    static func += (lhs: inout TokenCounts, rhs: TokenCounts) {
        lhs.input += rhs.input
        lhs.output += rhs.output
        lhs.cacheRead += rhs.cacheRead
        lhs.cacheWrite += rhs.cacheWrite
    }
}

/// One model response read from a local log.
nonisolated struct UsageEntry: Codable, Hashable, Sendable {
    /// Cross-file dedupe key (forked sessions and streamed chunks repeat entries).
    let key: String
    let at: Date
    let provider: ProviderID
    let source: LocalSource
    let model: String
    let tokens: TokenCounts
    /// Portion of `cacheWrite` billed at the 1-hour cache rate (Anthropic).
    let cacheWrite1h: Int
    /// Cost the tool itself recorded, when it records one.
    let recordedCost: Double?
    /// Folder the session ran in, for tools whose logs record it (Claude Code, Codex CLI, omp).
    var project: String? = nil
}

nonisolated struct ModelUsage: Hashable, Sendable {
    let model: String
    var tokens = TokenCounts()
    var cost: Double = 0
    var unpricedTokens = 0
}

/// Tokens and their API-equivalent cost, for one project or source.
nonisolated struct TokenSpend: Hashable, Sendable {
    var tokens = TokenCounts()
    var cost: Double = 0
}

nonisolated struct DayUsage: Identifiable, Hashable, Sendable {
    let day: Date
    var byModel: [String: ModelUsage] = [:]
    /// Keyed by project folder; "" collects usage from logs that don't record one.
    var byProject: [String: TokenSpend] = [:]
    var bySource: [LocalSource: TokenSpend] = [:]
    var cost: Double = 0
    var tokens: Int = 0
    var id: Date { day }
}

/// Token and API-equivalent spend for one provider, per calendar day.
nonisolated struct LocalUsageReport: Equatable, Sendable {
    let provider: ProviderID
    /// Oldest first, one per calendar day including empty days; the last one is today.
    let days: [DayUsage]
    let sources: [LocalSource]
    let hasUnpriced: Bool

    static func build(provider: ProviderID, entries: [UsageEntry], pricing: PricingTable,
                      days dayCount: Int, now: Date, calendar: Calendar = .current) -> LocalUsageReport {
        buildAll(providers: [provider], entries: entries, pricing: pricing, days: dayCount, now: now, calendar: calendar)[provider]!
    }

    /// Builds reports for all requested providers in a single pass over `entries`, sharing pricing lookups,
    /// hoisted temporary-folder prefixes, and precomputed local day boundaries.
    static func buildAll(providers: [ProviderID] = ProviderID.allCases, entries: [UsageEntry], pricing: PricingTable,
                         days dayCount: Int, now: Date, calendar: Calendar = .current) -> [ProviderID: LocalUsageReport] {
        guard dayCount > 0 else {
            return Dictionary(uniqueKeysWithValues: providers.map {
                ($0, LocalUsageReport(provider: $0, days: [], sources: [], hasUnpriced: false))
            })
        }
        let today = calendar.startOfDay(for: now)
        let firstDay = calendar.date(byAdding: .day, value: -(dayCount - 1), to: today)!
        let dayDates = (0..<dayCount).map { calendar.date(byAdding: .day, value: $0, to: firstDay)! }
        let dayStarts = dayDates.map(\.timeIntervalSinceReferenceDate)
        let endTime = calendar.date(byAdding: .day, value: 1, to: today)!.timeIntervalSinceReferenceDate
        let firstTime = dayStarts[0]

        // Hoist environment-derived prefixes once instead of reading ProcessInfo per entry.
        let t3Scratch = AntigravityLogs.t3ScratchPath
        let t3Attachments = AntigravityLogs.t3AttachmentsPath

        struct Builder {
            var days: [DayUsage]
            var sources = Set<LocalSource>()
            var hasUnpriced = false
        }

        let emptyDays = dayDates.map { DayUsage(day: $0) }
        var builders: [ProviderID: Builder] = Dictionary(uniqueKeysWithValues: providers.map { ($0, Builder(days: emptyDays)) })
        // Matching a model id against the catalog scans every key, so do it once per model, not per entry.
        var prices: [String: ModelPrice?] = [:]
        var tempCache: [String: Bool] = [:]

        for entry in entries {
            let t = entry.at.timeIntervalSinceReferenceDate
            guard t >= firstTime, t < endTime, builders[entry.provider] != nil else { continue }

            let price: ModelPrice?
            if let known = prices[entry.model] {
                price = known
            } else {
                price = pricing.price(for: entry.model)
                prices[entry.model] = .some(price)
            }
            let cost = entry.recordedCost ?? price?.cost(tokens: entry.tokens, cacheWrite1h: entry.cacheWrite1h)

            builders[entry.provider]!.sources.insert(entry.source)
            if cost == nil { builders[entry.provider]!.hasUnpriced = true }

            // Binary search for the local day index containing `t` (handles DST transitions accurately).
            var lo = 0
            var hi = dayCount - 1
            while lo < hi {
                let mid = (lo + hi + 1) >> 1
                if dayStarts[mid] <= t { lo = mid } else { hi = mid - 1 }
            }

            let project: String
            if let raw = entry.project {
                let isTemp: Bool
                if let cached = tempCache[raw] {
                    isTemp = cached
                } else {
                    isTemp = ProjectNames.isTemporary(raw, t3Scratch: t3Scratch, t3Attachments: t3Attachments)
                    tempCache[raw] = isTemp
                }
                project = isTemp ? "" : raw
            } else {
                project = ""
            }

            let tokenTotal = entry.tokens.total
            let resolvedCost = cost ?? 0

            func add(to day: inout DayUsage) {
                day.tokens += tokenTotal
                day.cost += resolvedCost
                day.byModel[entry.model, default: ModelUsage(model: entry.model)].tokens += entry.tokens
                if let cost {
                    day.byModel[entry.model, default: ModelUsage(model: entry.model)].cost += cost
                } else {
                    day.byModel[entry.model, default: ModelUsage(model: entry.model)].unpricedTokens += tokenTotal
                }
                day.byProject[project, default: TokenSpend()].tokens += entry.tokens
                day.byProject[project, default: TokenSpend()].cost += resolvedCost
                day.bySource[entry.source, default: TokenSpend()].tokens += entry.tokens
                day.bySource[entry.source, default: TokenSpend()].cost += resolvedCost
            }
            add(to: &builders[entry.provider]!.days[lo])
        }

        var reports: [ProviderID: LocalUsageReport] = [:]
        reports.reserveCapacity(providers.count)
        for provider in providers {
            let builder = builders[provider]!
            reports[provider] = LocalUsageReport(
                provider: provider,
                days: builder.days,
                sources: LocalSource.allCases.filter(builder.sources.contains),
                hasUnpriced: builder.hasUnpriced)
        }
        return reports
    }
}

nonisolated enum SpendRange: String, CaseIterable, Identifiable, Sendable {
    case today, week, month

    var id: String { rawValue }
    var dayCount: Int { switch self { case .today: 1; case .week: 7; case .month: 30 } }
    var label: String { switch self { case .today: "Today"; case .week: "7d"; case .month: "30d" } }
    var phrase: String { switch self { case .today: "today"; case .week: "last 7 days"; case .month: "last 30 days" } }
}

/// What the list under the spend chart ranks.
nonisolated enum SpendBreakdown: String, CaseIterable, Sendable {
    case models, projects, sources

    var label: String { switch self { case .models: "Models"; case .projects: "Projects"; case .sources: "Sources" } }
}

/// What the spend block leads with and ranks by: dollars at API list prices, or tokens.
nonisolated enum SpendUnit: String, CaseIterable, Sendable {
    case value, tokens

    var label: String { switch self { case .value: "Value"; case .tokens: "Tokens" } }
    var symbol: String { switch self { case .value: "dollarsign"; case .tokens: "number" } }
}

nonisolated struct ModelSpend: Identifiable, Equatable, Sendable {
    let model: String
    let provider: ProviderID
    let displayName: String
    var tokens = TokenCounts()
    var cost: Double = 0
    /// Distinct raw model ids combined into this canonical row, sorted for deterministic tooltips.
    var variants: [String] = []
    var id: String { "\(provider.rawValue):\(model)" }

    var helpText: String {
        variants.isEmpty ? model : variants.joined(separator: ", ")
    }

    init(model: String, provider: ProviderID, tokens: TokenCounts = TokenCounts(), cost: Double = 0, variants: [String] = []) {
        self.model = model
        self.provider = provider
        self.displayName = ModelNames.display(model)
        self.tokens = tokens
        self.cost = cost
        self.variants = variants
    }
}

nonisolated struct ProjectSpend: Identifiable, Equatable, Sendable {
    /// Project folder; "" for Other: logs without a folder, temporary folders, and projects too small for a row.
    let path: String
    var tokens = TokenCounts()
    var cost: Double = 0
    /// Folder name, with its parent when another project has the same name.
    var name = ""
    var id: String { path }
}

nonisolated struct SourceSpend: Identifiable, Equatable, Sendable {
    let source: LocalSource
    var tokens = TokenCounts()
    var cost: Double = 0
    var id: LocalSource { source }
}

nonisolated struct DaySpend: Identifiable, Equatable, Sendable {
    let day: Date
    var tokensByProvider: [ProviderID: Int] = [:]
    var costByProvider: [ProviderID: Double] = [:]
    var tokens: Int = 0
    var cost: Double = 0
    /// Inside the selected range (the chart shows a week of context for "Today").
    let inRange: Bool
    /// Precomputed calendar/formatted labels so hover and chart redraws avoid Date formatting.
    let isToday: Bool
    let dayLabel: String
    let shortDate: String
    let weekdayNarrow: String
    var id: Date { day }

    init(day: Date, inRange: Bool, today: Date = .now, calendar: Calendar = .current) {
        self.day = day
        self.inRange = inRange
        let isToday = calendar.isDate(day, inSameDayAs: today)
        self.isToday = isToday
        self.dayLabel = isToday ? "Today" : day.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
        self.shortDate = day.formatted(.dateTime.month(.abbreviated).day())
        self.weekdayNarrow = day.formatted(.dateTime.weekday(.narrow))
    }
}

/// Everything the spend sections show for one range, combined across providers.
nonisolated struct SpendSummary: Equatable, Sendable {
    let unit: SpendUnit
    var tokens = TokenCounts()
    var cost: Double = 0
    /// Oldest first; at least a week so "Today" still has context.
    var days: [DaySpend] = []
    /// By the unit, the other figure breaking ties (unpriced models cost nothing).
    var models: [ModelSpend] = []
    /// At most `projectRows`, ranked like `models`, adding up to the range: projects with at least
    /// `minProjectShare` of the range in the lead figure, then Other for the rest.
    var projects: [ProjectSpend] = []
    /// Tools the range's usage was read from, ranked like `models`.
    var sources: [SourceSpend] = []
    /// Providers with any usage in the chart, in fixed order.
    var providers: [ProviderID] = []
    var hasUnpriced = false
    /// Precomputed so views don't scan `days` repeatedly.
    var hasChartUsage = false
    var hasChartCost = false

    static let projectRows = 5
    /// Smaller projects fold into Other, so one-off folders don't take a row.
    static let minProjectShare = 0.01

    /// Dollars lead the lists: the unit is value and something in the range has a price.
    var leadsWithCost: Bool { unit == .value && cost > 0 }
    /// Dollars size the charts: the unit is value and some charted day has a price, even outside the range.
    var chartsByCost: Bool { unit == .value && hasChartCost }

    init(reports: [LocalUsageReport], range: SpendRange, unit: SpendUnit) {
        self.unit = unit
        let calendar = Calendar.current
        let today = Date.now
        let chartCount = max(range.dayCount, 7)
        var byDay: [Date: DaySpend] = [:]
        var models: [String: ModelSpend] = [:]
        var modelVariants: [String: Set<String>] = [:]
        var projects: [String: ProjectSpend] = [:]
        var sources: [LocalSource: SourceSpend] = [:]
        var providers = Set<ProviderID>()

        for report in reports {
            let chartDays = report.days.suffix(chartCount)
            for (index, day) in chartDays.enumerated() {
                let inRange = index >= chartDays.count - range.dayCount
                var spend = byDay[day.day] ?? DaySpend(day: day.day, inRange: inRange, today: today, calendar: calendar)
                if day.tokens > 0 {
                    spend.tokensByProvider[report.provider, default: 0] += day.tokens
                    spend.costByProvider[report.provider, default: 0] += day.cost
                    spend.tokens += day.tokens
                    spend.cost += day.cost
                    providers.insert(report.provider)
                }
                byDay[day.day] = spend
                guard inRange else { continue }
                cost += day.cost
                for usage in day.byModel.values {
                    tokens += usage.tokens
                    if usage.unpricedTokens > 0 { hasUnpriced = true }
                    let canonical = ModelNames.canonical(usage.model)
                    let key = "\(report.provider.rawValue):\(canonical)"
                    var model = models[key] ?? ModelSpend(model: canonical, provider: report.provider)
                    model.tokens += usage.tokens
                    model.cost += usage.cost
                    models[key] = model
                    modelVariants[key, default: []].insert(usage.model)
                }
                for (path, usage) in day.byProject {
                    var project = projects[path] ?? ProjectSpend(path: path)
                    project.tokens += usage.tokens
                    project.cost += usage.cost
                    projects[path] = project
                }
                for (source, usage) in day.bySource {
                    var src = sources[source] ?? SourceSpend(source: source)
                    src.tokens += usage.tokens
                    src.cost += usage.cost
                    sources[source] = src
                }
            }
        }
        days = byDay.values.sorted { $0.day < $1.day }
        hasChartUsage = days.contains { $0.tokens > 0 }
        hasChartCost = days.contains { $0.cost > 0 }
        self.models = models.map { key, value in
            var model = value
            model.variants = (modelVariants[key] ?? []).sorted()
            return model
        }.sorted { Self.ranks($0.cost, $0.tokens, above: $1.cost, $1.tokens, by: unit) }
        self.sources = sources.values.sorted { Self.ranks($0.cost, $0.tokens, above: $1.cost, $1.tokens, by: unit) }
        let ranked = projects.values.sorted { Self.ranks($0.cost, $0.tokens, above: $1.cost, $1.tokens, by: unit) }
        let priced = leadsWithCost
        let total = tokens.total
        let large = ranked.filter { project in
            !project.path.isEmpty && (priced ? project.cost >= cost * Self.minProjectShare
                                             : Double(project.tokens.total) >= Double(total) * Self.minProjectShare)
        }
        let fitsAll = large.count == ranked.count && large.count <= Self.projectRows
        var shown = Array(large.prefix(fitsAll ? Self.projectRows : Self.projectRows - 1))
        if shown.count < ranked.count {
            let shownPaths = Set(shown.map(\.path))
            var other = ProjectSpend(path: "")
            for project in ranked where !shownPaths.contains(project.path) {
                other.tokens += project.tokens
                other.cost += project.cost
            }
            shown.append(other)
        }
        let names = ProjectNames.display(shown.map(\.path))
        self.projects = shown.map { project in var project = project; project.name = names[project.path] ?? project.path; return project }
        self.providers = ProviderID.allCases.filter(providers.contains)
    }

    /// The unit's figure first, the other breaking ties.
    private static func ranks(_ cost: Double, _ tokens: TokenCounts, above otherCost: Double, _ otherTokens: TokenCounts,
                              by unit: SpendUnit) -> Bool {
        switch unit {
        case .value: cost != otherCost ? cost > otherCost : tokens.total > otherTokens.total
        case .tokens: tokens.total != otherTokens.total ? tokens.total > otherTokens.total : cost > otherCost
        }
    }
}

nonisolated enum ProjectNames {
    /// "/Users/me/SWE/app" → "app"; "work/app" and "personal/app" when two folders share a name;
    /// "~" for the home folder and "Other" for usage without a folder.
    static func display(_ paths: [String], home: String = URL.homeDirectory.path) -> [String: String] {
        func components(_ path: String) -> [Substring] { path.split(separator: "/") }
        let lastCounts = Dictionary(paths.map { (components($0).last.map(String.init) ?? "", 1) }, uniquingKeysWith: +)
        return Dictionary(uniqueKeysWithValues: paths.map { path -> (String, String) in
            if path.isEmpty { return (path, "Other") }
            if path == home { return (path, "~") }
            let parts = components(path)
            guard let last = parts.last else { return (path, path) }
            if lastCounts[String(last), default: 0] > 1, parts.count > 1 { return (path, "\(parts[parts.count - 2])/\(last)") }
            return (path, String(last))
        })
    }

    /// Scratch folders scripts and hosts run agents in (`$TMPDIR`, `/tmp`, T3 Code's `scratch/` for "No project"
    /// threads) aren't projects anyone would recognise.
    static func isTemporary(_ path: String, t3Scratch: String = AntigravityLogs.t3ScratchPath,
                            t3Attachments: String = AntigravityLogs.t3AttachmentsPath) -> Bool {
        path == "/tmp" || path == "/private/tmp"
            || path == t3Scratch || path.hasPrefix(t3Scratch + "/")
            || path == t3Attachments || path.hasPrefix(t3Attachments + "/")
            || ["/tmp/", "/private/tmp/", "/var/folders/", "/private/var/folders/"].contains { path.hasPrefix($0) }
    }
}

nonisolated enum ModelNames {
    /// Effort, reasoning, mode, and rollout suffixes that describe how a model was run rather than a
    /// distinct model family or pricing tier. Kept distinct: `mini`, `nano`, `flash`, `lite`, `pro`,
    /// `ultra`, `codex`, `contributor`, and codenames (`neon`, `hydrogen`, `argon`, `carbon`, `luna`, etc.).
    private static let variantQualifiers: Set<String> = [
        "minimal", "none", "low", "medium", "med", "high", "xhigh", "auto", "default",
        "thinking", "nothinking", "reasoning", "fast", "slow",
        "tiered", "trial", "preview", "latest", "exp", "experimental", "beta", "alpha", "rc",
        "1m", "200k", "long",
    ]

    /// Normalizes a raw model id to its canonical base model so effort, mode, date, and context variants
    /// (such as `gemini-4-neon-high`, `claude-opus-4-6-thinking`, `claude-opus-4-6[1m]`,
    /// `claude-3-5-sonnet-20241022`) combine into one row.
    static func canonical(_ model: String) -> String {
        var id = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !id.isEmpty else { return model }
        if let slash = id.lastIndex(of: "/") { id = String(id[id.index(after: slash)...]) }

        // Strip trailing context annotations `[1m]` and parenthesized qualifiers `(high)` / `(thinking)`.
        while true {
            let stripped = id
                .replacing(/\s*\[[^\]]*\]$/, with: "")
                .replacing(/\s*\([^)]*\)$/, with: "")
            if stripped == id { break }
            id = stripped
        }
        id = id.replacing(/\s+/, with: "-")

        // Strip trailing release dates and effort/mode/rollout suffixes iteratively.
        while true {
            let before = id
            id = id.replacing(/-\d{4}-\d{2}-\d{2}$/, with: "")
            id = id.replacing(/-\d{8}$/, with: "")
            if let match = id.firstMatch(of: /-(\d{2})-(\d{2})$/),
               let month = Int(match.1), (1...12).contains(month),
               let day = Int(match.2), (1...31).contains(day) {
                id = String(id[..<match.range.lowerBound])
            }
            if id.hasSuffix("-extra-high") {
                id = String(id.dropLast("-extra-high".count))
            }
            if id != before { continue }

            guard let dash = id.lastIndex(of: "-") else { break }
            let base = String(id[..<dash])
            let suffix = String(id[id.index(after: dash)...])
            guard !base.isEmpty else { break }
            let isVariant = variantQualifiers.contains(suffix)
                || (suffix == "max" && !base.hasSuffix("-codex"))
                || (suffix == "n" && base.hasPrefix("gemini-") && base.contains("-"))
            if isVariant {
                let barePrefixes: Set<String> = ["claude", "gemini", "gpt"]
                guard !barePrefixes.contains(base) else { break }
                id = base
                continue
            }
            break
        }

        // Normalize legacy Claude order (`claude-3-5-sonnet` → `claude-sonnet-3-5`) and dotted versions
        // (`claude-opus-4.6` → `claude-opus-4-6`) so every variant of the same release shares one id.
        if id.hasPrefix("claude-") {
            let parts = id.dropFirst("claude-".count).replacing(".", with: "-").split(separator: "-")
            let claudeFamilies: Set<Substring> = ["fable", "opus", "sonnet", "haiku"]
            if let familyIndex = parts.firstIndex(where: { claudeFamilies.contains($0) }) {
                let family = parts[familyIndex]
                let rest = parts.enumerated().compactMap { $0.offset == familyIndex ? nil : $0.element }
                id = (["claude", String(family)] + rest.map(String.init)).joined(separator: "-")
            }
        }

        return id
    }

    /// "claude-opus-5-5-20260101" → "Opus 5.5", "claude-3-5-sonnet" → "Sonnet 3.5",
    /// "gemini-4-neon-high" → "Gemini 4 Neon", "gpt-5.1-codex-max" → "GPT-5.1 Codex Max".
    static func display(_ model: String) -> String {
        let id = canonical(model)

        if id.hasPrefix("claude-") {
            let parts = id.dropFirst("claude-".count).split(separator: "-")
            guard let family = parts.first else { return model }
            let rest = Array(parts.dropFirst())
            let version = rest.filter { $0.allSatisfy(\.isNumber) }.joined(separator: ".")
            let qualifiers = rest.filter { !$0.allSatisfy(\.isNumber) }.map { $0.capitalized }
            var out = [family.capitalized]
            if !version.isEmpty { out.append(version) }
            out.append(contentsOf: qualifiers)
            return out.joined(separator: " ")
        }
        if id.hasPrefix("gpt-") {
            let parts = id.dropFirst("gpt-".count).split(separator: "-")
            guard let version = parts.first else { return model }
            return (["GPT-\(version)"] + parts.dropFirst().map { $0.capitalized }).joined(separator: " ")
        }
        if id.hasPrefix("gemini-") {
            return id.split(separator: "-").map { $0.first?.isNumber == true ? String($0) : $0.capitalized }.joined(separator: " ")
        }
        return id == model.lowercased() ? model : id
    }
}
