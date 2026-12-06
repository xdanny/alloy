import Foundation

nonisolated enum ExperimentObjective: Hashable, Sendable, Identifiable {
    case fastestDecode
    case fastestDecodeWithinBudget(gib: Double)
    case bestWarmTTFT

    var id: String {
        switch self {
        case .fastestDecode: "decode"
        case .fastestDecodeWithinBudget(let g): "decode-budget-\(g)"
        case .bestWarmTTFT: "ttft"
        }
    }

    var label: String {
        switch self {
        case .fastestDecode: "Fastest decode"
        case .fastestDecodeWithinBudget(let g): "Fastest decode within \(Int(g)) GiB"
        case .bestWarmTTFT: "Best warm TTFT"
        }
    }
}

/// Pure objective + gates for "Apply Best" (§2.3). Gates are always on: tool-call ✓, swap Δ = 0, no errors.
nonisolated enum ExperimentRanking {
    static func passesGates(_ e: Experiment) -> Bool {
        if e.kind == "omlx-bench" { return e.metrics.errors.isEmpty }
        return e.metrics.toolCallOK == true && (e.metrics.swapDeltaBytes ?? 0) <= 0 && e.metrics.errors.isEmpty
    }

    static func gateFailures(_ e: Experiment) -> [String] {
        var out: [String] = []
        if e.kind != "omlx-bench", e.metrics.toolCallOK != true { out.append("tool-call ✗") }
        if let s = e.metrics.swapDeltaBytes, s > 0 { out.append("swap +\(Fmt.bytes(s))") }
        if !e.metrics.errors.isEmpty { out.append("\(e.metrics.errors.count) error(s)") }
        return out
    }

    /// Best-first list of experiments that pass the gates and have the objective's metric.
    static func rank(_ experiments: [Experiment], objective: ExperimentObjective, model: String? = nil) -> [Experiment] {
        let pool = experiments.filter { (model == nil || $0.model == model) && passesGates($0) }
        switch objective {
        case .fastestDecode:
            return pool.filter { $0.metrics.decodeTPSMedian != nil }
                .sorted { ($0.metrics.decodeTPSMedian ?? 0) > ($1.metrics.decodeTPSMedian ?? 0) }
        case .fastestDecodeWithinBudget(let gib):
            return pool.filter { $0.metrics.decodeTPSMedian != nil && ($0.metrics.ramGiBPeak ?? .infinity) <= gib }
                .sorted { ($0.metrics.decodeTPSMedian ?? 0) > ($1.metrics.decodeTPSMedian ?? 0) }
        case .bestWarmTTFT:
            return pool.filter { $0.metrics.ttftWarmS != nil }
                .sorted { ($0.metrics.ttftWarmS ?? .infinity) < ($1.metrics.ttftWarmS ?? .infinity) }
        }
    }

    static func best(_ experiments: [Experiment], objective: ExperimentObjective, model: String? = nil) -> Experiment? {
        rank(experiments, objective: objective, model: model).first
    }
}
