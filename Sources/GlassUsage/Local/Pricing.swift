import Foundation

/// Per-token list prices in USD.
nonisolated struct ModelPrice: Codable, Hashable, Sendable {
    let input: Double
    let output: Double
    let cacheRead: Double?
    let cacheWrite: Double?
    let cacheWrite1h: Double?

    /// API-equivalent cost of one response's tokens at these prices.
    func cost(tokens: TokenCounts, cacheWrite1h: Int) -> Double {
        let clamped1h = min(max(cacheWrite1h, 0), max(tokens.cacheWrite, 0))
        let write5m = max(tokens.cacheWrite - clamped1h, 0)
        let writeRate = cacheWrite ?? input * 1.25
        let write1hRate = self.cacheWrite1h ?? writeRate * 1.6
        return Double(tokens.input) * input
            + Double(tokens.output) * output
            + Double(tokens.cacheRead) * (cacheRead ?? input * 0.1)
            + Double(write5m) * writeRate
            + Double(clamped1h) * write1hRate
    }
}

/// Model prices from LiteLLM's public catalog (the table ccusage uses), cached for a day,
/// with a small built-in table for offline first launches.
nonisolated struct PricingTable: Codable, Sendable {
    let prices: [String: ModelPrice]
    let fetchedAt: Date?
    var etag: String? = nil

    /// Smaller/cheaper tier suffixes that must not fall back to a full-size parent model's price.
    private static let distinctTiers = ["mini", "nano", "flash", "lite", "contributor"]

    func price(for model: String) -> ModelPrice? {
        var id = model.lowercased()
        if let slash = id.lastIndex(of: "/") { id = String(id[id.index(after: slash)...]) }
        id = id.replacing(/\[[^\]]*\]$/, with: "")          // "claude-opus-4-6[1m]"
        if let price = prices[id] { return price }
        let undated = id.replacing(/-\d{8}$/, with: "")
        if let price = prices[undated] { return price }
        // Exact built-in hit beats a coarser prefix match from an older cached catalog.
        if fetchedAt != nil {
            if let exact = Self.builtIn.prices[id] ?? Self.builtIn.prices[undated] { return exact }
        }
        // Longest catalog id that prefixes `undated` on a delimiter boundary ("gpt-5.1-codex-max-high" → "gpt-5.1-codex-max")
        // without mispricing smaller tiers ("gpt-5-mini" must not inherit "gpt-5").
        let match = prices.keys
            .filter { Self.isSafePrefix($0, of: undated) }
            .max { $0.count < $1.count }
        if let match { return prices[match] }
        // A cached catalog from before a family was added still prices it from the built-in table.
        return fetchedAt == nil ? nil : Self.builtIn.price(for: model)
    }

    private static func isSafePrefix(_ prefix: String, of model: String) -> Bool {
        guard model.hasPrefix(prefix), model.count > prefix.count else { return false }
        let next = model[model.index(model.startIndex, offsetBy: prefix.count)]
        guard next == "-" || next == "." || next == "_" else { return false }
        let remainder = model[model.index(model.startIndex, offsetBy: prefix.count + 1)...]
        let remainderTokens = remainder.split { $0 == "-" || $0 == "_" }
        for tier in distinctTiers where remainderTokens.contains(Substring(tier)) {
            if !prefix.contains(tier) { return false }
        }
        return true
    }

    // MARK: Loading

    private static let catalogURL = URL(string: "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json")!
    private static var cacheURL: URL { AppPaths.supportDirectory.appending(path: "pricing.json") }
    private static let maxAge: TimeInterval = 24 * 3600

    /// Returns the cached catalog (or built-in fallback) immediately without network I/O, plus whether a
    /// background refresh is needed.
    static func loadCached(now: Date = .now) -> (table: PricingTable, needsRefresh: Bool) {
        let cached = (try? Data(contentsOf: cacheURL)).flatMap { try? JSONDecoder().decode(PricingTable.self, from: $0) }
        if let cached, let fetched = cached.fetchedAt, now.timeIntervalSince(fetched) < maxAge {
            return (cached, false)
        }
        return (cached ?? builtIn, true)
    }

    /// Fetches the latest LiteLLM catalog and writes it to disk, returning nil if unreachable.
    /// Sends `If-None-Match` when an existing `etag` is known so an unchanged catalog returns 304 without downloading MBs.
    static func fetchAndCache(existing: PricingTable? = nil) async -> PricingTable? {
        guard let fresh = try? await fetchCatalog(existing: existing) else { return nil }
        try? FileManager.default.createDirectory(at: AppPaths.supportDirectory, withIntermediateDirectories: true)
        try? JSONEncoder().encode(fresh).write(to: cacheURL, options: .atomic)
        return fresh
    }

    static func load() async -> PricingTable {
        let (table, needsRefresh) = loadCached()
        if !needsRefresh { return table }
        return await fetchAndCache(existing: table.fetchedAt != nil ? table : nil) ?? table
    }

    private static func fetchCatalog(existing: PricingTable?) async throws -> PricingTable {
        var request = URLRequest(url: catalogURL)
        if let etag = existing?.etag {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }
        let (data, response) = try await HTTP.session.data(for: request)
        let http = response as? HTTPURLResponse
        if http?.statusCode == 304, let existing {
            return PricingTable(prices: existing.prices, fetchedAt: .now, etag: http?.value(forHTTPHeaderField: "ETag") ?? existing.etag)
        }
        guard http?.statusCode == 200 else { throw URLError(.badServerResponse) }
        var table = try parseCatalog(data)
        table.etag = http?.value(forHTTPHeaderField: "ETag")
        return table
    }

    /// Providers whose newer models LiteLLM lists only under their prefix: Muse as "meta/muse-…",
    /// Gemini 4 as "gemini/gemini-4-…".
    private static let prefixedFamilies = ["meta/muse-", "gemini/gemini-"]

    static func parseCatalog(_ data: Data) throws -> PricingTable {
        guard let catalog = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw URLError(.badServerResponse)
        }
        var prices: [String: ModelPrice] = [:]
        var prefixed: [String: ModelPrice] = [:]
        for (key, value) in catalog {
            // Only the families local agent logs contain. Bare ids, plus the provider-prefixed families above;
            // other prefixes are resellers' copies ("bedrock/…", "github_copilot/…").
            var id = key.lowercased()
            let family = prefixedFamilies.first { id.hasPrefix($0) }
            if family != nil { id = String(id.drop { $0 != "/" }.dropFirst()) }
            guard !id.contains("/"),
                  ["claude-", "gpt-", "codex", "o3", "o4", "muse-", "gemini-"].contains(where: id.hasPrefix),
                  let entry = value as? [String: Any],
                  let input = entry["input_cost_per_token"] as? Double,
                  let output = entry["output_cost_per_token"] as? Double else { continue }
            let isClaude = id.hasPrefix("claude-")
            // Non-Anthropic providers (Google, Meta, OpenAI) bill cache writes as standard input when no surcharge is listed.
            let rawCacheWrite = entry["cache_creation_input_token_cost"] as? Double
            let rawCacheWrite1h = entry["cache_creation_input_token_cost_above_1hr"] as? Double
            let price = ModelPrice(input: input, output: output,
                                   cacheRead: entry["cache_read_input_token_cost"] as? Double,
                                   cacheWrite: rawCacheWrite ?? (isClaude ? nil : input),
                                   cacheWrite1h: rawCacheWrite1h ?? (isClaude ? nil : input))
            if family == nil { prices[id] = price } else { prefixed[id] = price }
        }
        prices.merge(prefixed) { bare, _ in bare }
        guard !prices.isEmpty else { throw URLError(.cannotParseResponse) }
        return PricingTable(prices: prices, fetchedAt: .now)
    }

    /// Snapshot of LiteLLM list prices (per token) for current families, used only when the catalog is unreachable.
    static let builtIn: PricingTable = {
        func p(_ input: Double, _ output: Double, _ read: Double, _ write: Double, _ write1h: Double) -> ModelPrice {
            ModelPrice(input: input / 1e6, output: output / 1e6, cacheRead: read / 1e6, cacheWrite: write / 1e6, cacheWrite1h: write1h / 1e6)
        }
        return PricingTable(prices: [
            "claude-fable-5-2": p(8, 40, 0.2, 10, 16),
            "claude-fable-5-1": p(10, 50, 0.25, 12.5, 20),
            "claude-fable-5": p(10, 50, 1, 12.5, 20),
            "claude-opus-5-5": p(4, 20, 0.2, 5, 8),
            "claude-opus-5": p(5, 25, 0.5, 6.25, 10),
            "claude-opus-4": p(5, 25, 0.5, 6.25, 10),
            "claude-sonnet-5-5": p(2, 10, 0.1, 2.5, 4),
            "claude-sonnet-5": p(2, 10, 0.2, 2.5, 4),
            "claude-sonnet-4": p(3, 15, 0.3, 3.75, 6),
            "claude-haiku-5-5": p(0.1, 0.5, 0.01, 0.125, 0.2),
            "claude-haiku-4-5": p(1, 5, 0.1, 1.25, 2),
            "gpt-5.2": p(1.75, 14, 0.175, 1.75, 1.75),
            "gpt-5.1-codex-mini": p(0.25, 2, 0.025, 0.25, 0.25),
            "gpt-5.1": p(1.25, 10, 0.125, 1.25, 1.25),
            "gpt-5": p(1.25, 10, 0.125, 1.25, 1.25),
            // Meta's list prices; Muse has no cache-write tariff, so writes bill as input.
            "muse-spark-1.3": p(1.25, 4.25, 0.15, 1.25, 1.25),
            "muse-spark-1.3-contributor": p(0.1, 0.2, 0.002, 0.1, 0.1),
            "muse-spark-1.2": p(1.25, 4.25, 0.15, 1.25, 1.25),
            "muse-spark-1.2-contributor": p(0.1, 0.2, 0.002, 0.1, 0.1),
            "muse-spark-1.1": p(1.25, 4.25, 0.15, 1.25, 1.25),
            "muse-wonder-1.0": p(4, 20, 0.2, 4, 4),
            "muse-ember-1.0": p(0.1, 0.5, 0.004, 0.1, 0.1),
            // Google bills context caching by storage time, not per written token, so writes bill as input.
            "gemini-4-neon": p(3, 15, 0.15, 3, 3),
            "gemini-4-hydrogen": p(1.5, 7.5, 0.075, 1.5, 1.5),
            "gemini-4-argon": p(2, 10, 0.1, 2, 2),
            "gemini-4-carbon": p(2, 10, 0.1, 2, 2),
            "gemini-3.8-flash": p(0.75, 3.75, 0.075, 0.75, 0.75),
        ], fetchedAt: nil)
    }()
}
