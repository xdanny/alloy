import Foundation

/// Fixed-capacity FIFO buffer.
nonisolated struct RingBuffer<Element: Sendable>: Sendable {
    let capacity: Int
    private(set) var elements: [Element] = []

    init(capacity: Int) { self.capacity = max(1, capacity) }

    mutating func append(_ e: Element) {
        elements.append(e)
        if elements.count > capacity { elements.removeFirst(elements.count - capacity) }
    }

    mutating func removeAll() { elements.removeAll() }
    var last: Element? { elements.last }
    var count: Int { elements.count }
    var isEmpty: Bool { elements.isEmpty }
}

/// Cumulative counters from one `/admin/api/stats` poll.
nonisolated struct StatsSample: Sendable, Equatable {
    var date: Date
    var promptTokens: Int64
    var completionTokens: Int64
    var cachedTokens: Int64
    var prefillDuration: Double
    var generationDuration: Double

    init(date: Date, promptTokens: Int64, completionTokens: Int64, cachedTokens: Int64,
         prefillDuration: Double, generationDuration: Double) {
        self.date = date
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.cachedTokens = cachedTokens
        self.prefillDuration = prefillDuration
        self.generationDuration = generationDuration
    }

    init(stats: ServerStats, date: Date) {
        self.init(date: date, promptTokens: stats.totalPromptTokens, completionTokens: stats.totalCompletionTokens,
                  cachedTokens: stats.totalCachedTokens, prefillDuration: stats.derivedPrefillDuration,
                  generationDuration: stats.derivedGenerationDuration)
    }
}

nonisolated struct Rates: Sendable, Equatable {
    var decodeTPS: Double?
    var prefillTPS: Double?
    var cachedDelta: Int64 = 0
    var promptDelta: Int64 = 0
    var reset = false
}

/// Pure delta math (§4.4): decode = Δcompletion / Δgeneration_duration; prefill = (Δprompt − Δcached) /
/// Δprefill_duration; cache hit = Δcached / Δprompt. A decreasing counter (restart / stats cleared) resets.
nonisolated enum RateCalculator {
    static let maxPlausibleTPS = 50_000.0

    static func rates(prev: StatsSample?, cur: StatsSample) -> Rates {
        guard let prev else { return Rates() }
        let dPrompt = cur.promptTokens - prev.promptTokens
        let dCompletion = cur.completionTokens - prev.completionTokens
        let dCached = cur.cachedTokens - prev.cachedTokens
        let dPrefill = cur.prefillDuration - prev.prefillDuration
        let dGen = cur.generationDuration - prev.generationDuration
        if dPrompt < 0 || dCompletion < 0 || dCached < 0 {
            return Rates(reset: true)
        }
        var r = Rates(cachedDelta: dCached, promptDelta: dPrompt)
        if dCompletion > 0, dGen > 0 {
            let v = Double(dCompletion) / dGen
            if v.isFinite, v > 0, v < maxPlausibleTPS { r.decodeTPS = v }
        }
        let processed = dPrompt - dCached
        if processed > 0, dPrefill > 0 {
            let v = Double(processed) / dPrefill
            if v.isFinite, v > 0, v < maxPlausibleTPS * 10 { r.prefillTPS = v }
        }
        return r
    }

    /// Rolling cache-hit ratio over a window of (cached, prompt) deltas.
    static func cacheHit(_ window: [(cached: Int64, prompt: Int64)]) -> Double? {
        let prompt = window.reduce(Int64(0)) { $0 + $1.prompt }
        guard prompt > 0 else { return nil }
        let cached = window.reduce(Int64(0)) { $0 + $1.cached }
        return min(1, max(0, Double(cached) / Double(prompt)))
    }
}
