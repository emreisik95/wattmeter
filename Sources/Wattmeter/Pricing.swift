import Foundation
import os

struct ModelPricing: Codable, Hashable {
    let inputPerMTok: Double
    let outputPerMTok: Double

    struct LongContext: Codable, Hashable {
        let above: Int
        let input, output, cached: Double
    }

    var cachedInput: Double? = nil
    var longContext: LongContext? = nil

    func rates(promptTokens: Int) -> ModelPricing {
        guard let tier = longContext, promptTokens > tier.above else { return self }
        return ModelPricing(inputPerMTok: tier.input, outputPerMTok: tier.output, cachedInput: tier.cached)
    }

    var cacheWrite5mPerMTok: Double { inputPerMTok * 1.25 }
    var cacheWrite1hPerMTok: Double { inputPerMTok * 2.0 }
    var cacheReadPerMTok: Double { cachedInput ?? inputPerMTok * 0.1 }
}

/// Thread-safe singleton holding the live pricing table.
///
/// Parser.swift runs on a detached `.utility` Task and calls `Pricing.cost(usage:model:)`
/// per JSONL line; reads must be lock-protected. Writes (from PricingMonitor) are
/// atomic-replace via `setTable(_:)`.
final class PricingTable: @unchecked Sendable {
    static let shared = PricingTable()

    private let lock = OSAllocatedUnfairLock<[String: ModelPricing]>(initialState: [:])

    private init() {}

    /// Atomic replacement of the entire table.
    func setTable(_ rows: [String: ModelPricing]) {
        var dict: [String: ModelPricing] = [:]
        for (name, price) in rows { dict[canonical(name)] = price }
        let final = dict
        lock.withLock { state in state = final }
    }

    /// Snapshot of the current table.
    func snapshot() -> [String: ModelPricing] {
        lock.withLock { $0 }
    }

    func lookup(_ model: String) -> ModelPricing? {
        let key = canonical(model)
        let table = lock.withLock { $0 }
        if let exact = table[key] { return exact }
        // Keep dated variants, but never match a different minor version.
        guard let date = key.range(of: #"-([0-9]{8}|[0-9]{4}-[0-9]{2}-[0-9]{2})$"#, options: .regularExpression)
        else { return nil }
        return table[String(key[..<date.lowerBound])]
    }

    private func canonical(_ s: String) -> String {
        String(s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().prefix { $0 != "[" })
    }
}

enum Pricing {
    // Static fallbacks retained for backward-compat and as boot defaults when
    // bundled Resources/pricing.json fails to load.
    static let fable   = ModelPricing(inputPerMTok: 10.0, outputPerMTok: 50.0)
    static let opus    = ModelPricing(inputPerMTok: 5.0, outputPerMTok: 25.0)
    static let sonnet  = ModelPricing(inputPerMTok: 3.0,  outputPerMTok: 15.0)
    static let haiku   = ModelPricing(inputPerMTok: 1.0, outputPerMTok: 5.0)
    static let unknown = ModelPricing(inputPerMTok: 0,    outputPerMTok: 0)

    /// Family-aware pricing lookup. Consults the singleton first; falls back to
    /// hard-coded family constants so callers always get a usable price.
    static func price(for model: String) -> ModelPricing {
        if let live = PricingTable.shared.lookup(model) { return live }
        let m = model.lowercased()
        if m.contains("fable")  { return fable }
        if m.contains("opus")   { return opus }
        if m.contains("haiku")  { return haiku }
        if m.contains("sonnet") { return sonnet }
        return unknown
    }

    /// Recompute cost from an entry's stored token counts using the live table.
    /// Entries persist their parse-time cost; this derives the current one.
    static func cost(entry e: UsageEntry) -> Double {
        cost(entry: e, pricing: price(for: e.model))
    }

    static func cost(entry e: UsageEntry, pricing: ModelPricing) -> Double {
        let p = pricing.rates(promptTokens: e.inputTokens + e.cacheWrite5m + e.cacheWrite1h + e.cacheRead)
        let s = 1.0 / 1_000_000.0
        return Double(e.inputTokens) * p.inputPerMTok * s
             + Double(e.outputTokens) * p.outputPerMTok * s
             + Double(e.cacheWrite5m) * p.cacheWrite5mPerMTok * s
             + Double(e.cacheWrite1h) * p.cacheWrite1hPerMTok * s
             + Double(e.cacheRead) * p.cacheReadPerMTok * s
    }

    /// Refresh cached estimates while preserving provider costs for unknown models.
    static func repriced(_ entries: [UsageEntry]) -> [UsageEntry] {
        var prices: [String: ModelPricing] = [:]
        return entries.map { e in
            var copy = e
            let price = prices[e.model] ?? price(for: e.model)
            prices[e.model] = price
            guard price != unknown else { return e }
            copy.cost = cost(entry: e, pricing: price)
            return copy
        }
    }

    /// PRESERVED signature — Parser.swift:98 calls this unchanged.
    static func cost(usage: TranscriptUsage, model: String) -> Double {
        let s = 1.0 / 1_000_000.0
        let cache5m = usage.cacheWrite5m
        let cache1h = usage.cacheWrite1h
        let cacheR  = usage.cache_read_input_tokens ?? 0
        let inp     = usage.input_tokens ?? 0
        let out     = usage.output_tokens ?? 0
        let p = price(for: model).rates(promptTokens: inp + cacheR + cache5m + cache1h)
        return Double(inp) * p.inputPerMTok * s
             + Double(out) * p.outputPerMTok * s
             + Double(cache5m) * p.cacheWrite5mPerMTok * s
             + Double(cache1h) * p.cacheWrite1hPerMTok * s
             + Double(cacheR) * p.cacheReadPerMTok * s
    }
}
