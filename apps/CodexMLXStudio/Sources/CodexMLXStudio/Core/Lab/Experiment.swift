import Foundation

nonisolated struct ExperimentMetrics: Codable, Sendable, Hashable {
    var decodeTPSMedian: Double?
    var decodeTPSSpread: [Double]?
    var prefillTPS8K: Double?
    var ttftColdS: Double?
    var ttftWarmS: Double?
    var cachedRatio: Double?
    var ramGiBPeak: Double?
    var swapDeltaBytes: Int64?
    var toolCallOK: Bool?
    var errors: [String] = []

    enum CodingKeys: String, CodingKey {
        case decodeTPSMedian = "decode_tps_median", decodeTPSSpread = "decode_tps_spread", prefillTPS8K = "prefill_tps_8k"
        case ttftColdS = "ttft_cold_s", ttftWarmS = "ttft_warm_s", cachedRatio = "cached_ratio", ramGiBPeak = "ram_gib_peak"
        case swapDeltaBytes = "swap_delta_bytes", toolCallOK = "tool_call_ok", errors
    }

    init() {}

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        decodeTPSMedian = try c.decodeIfPresent(Double.self, forKey: .decodeTPSMedian)
        decodeTPSSpread = try c.decodeIfPresent([Double].self, forKey: .decodeTPSSpread)
        prefillTPS8K = try c.decodeIfPresent(Double.self, forKey: .prefillTPS8K)
        ttftColdS = try c.decodeIfPresent(Double.self, forKey: .ttftColdS)
        ttftWarmS = try c.decodeIfPresent(Double.self, forKey: .ttftWarmS)
        cachedRatio = try c.decodeIfPresent(Double.self, forKey: .cachedRatio)
        ramGiBPeak = try c.decodeIfPresent(Double.self, forKey: .ramGiBPeak)
        swapDeltaBytes = try c.decodeIfPresent(Int64.self, forKey: .swapDeltaBytes)
        toolCallOK = try c.decodeIfPresent(Bool.self, forKey: .toolCallOK)
        errors = try c.decodeIfPresent([String].self, forKey: .errors) ?? []
    }
}

nonisolated struct ExperimentEnv: Codable, Sendable, Hashable {
    var omlxSHA: String?
    var mlx: String?
    var macos: String?
    var chip: String?
    var corpusSHA: String?

    enum CodingKeys: String, CodingKey {
        case omlxSHA = "omlx_sha", mlx, macos, chip, corpusSHA = "corpus_sha"
    }
}

/// One experiment record (§4.8), persisted as one JSONL line.
nonisolated struct Experiment: Codable, Sendable, Identifiable, Hashable {
    var id: String
    var ts: Date
    var kind: String
    var model: String
    var serverProfile: String?
    var memoryGuardGB: Double?
    var preset: String?
    var settings: [String: JSONValue]
    var diffFromBaseline: [String: [JSONValue]]
    var sampling: String
    var metrics: ExperimentMetrics
    var env: ExperimentEnv
    var notes: String
    var starred: Bool
    var baseline: Bool
    var changeSummary: String?
    var benchResults: [JSONValue]?

    enum CodingKeys: String, CodingKey {
        case id, ts, kind, model, serverProfile = "server_profile", memoryGuardGB = "memory_guard_gb", preset, settings
        case diffFromBaseline = "diff_from_baseline", sampling, metrics, env, notes, starred, baseline
        case changeSummary = "change_summary", benchResults = "bench_results"
    }

    init(id: String = Experiment.newID(), ts: Date = Date(), kind: String, model: String, serverProfile: String?,
         memoryGuardGB: Double?, preset: String?, settings: [String: JSONValue], diffFromBaseline: [String: [JSONValue]] = [:],
         sampling: String, metrics: ExperimentMetrics, env: ExperimentEnv, notes: String = "", starred: Bool = false,
         baseline: Bool = false, changeSummary: String? = nil, benchResults: [JSONValue]? = nil) {
        self.id = id
        self.ts = ts
        self.kind = kind
        self.model = model
        self.serverProfile = serverProfile
        self.memoryGuardGB = memoryGuardGB
        self.preset = preset
        self.settings = settings
        self.diffFromBaseline = diffFromBaseline
        self.sampling = sampling
        self.metrics = metrics
        self.env = env
        self.notes = notes
        self.starred = starred
        self.baseline = baseline
        self.changeSummary = changeSummary
        self.benchResults = benchResults
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        ts = try c.decode(Date.self, forKey: .ts)
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "speed-check"
        model = try c.decode(String.self, forKey: .model)
        serverProfile = try c.decodeIfPresent(String.self, forKey: .serverProfile)
        memoryGuardGB = try c.decodeIfPresent(Double.self, forKey: .memoryGuardGB)
        preset = try c.decodeIfPresent(String.self, forKey: .preset)
        settings = try c.decodeIfPresent([String: JSONValue].self, forKey: .settings) ?? [:]
        diffFromBaseline = try c.decodeIfPresent([String: [JSONValue]].self, forKey: .diffFromBaseline) ?? [:]
        sampling = try c.decodeIfPresent(String.self, forKey: .sampling) ?? "server"
        metrics = try c.decodeIfPresent(ExperimentMetrics.self, forKey: .metrics) ?? ExperimentMetrics()
        env = try c.decodeIfPresent(ExperimentEnv.self, forKey: .env) ?? ExperimentEnv()
        notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
        starred = try c.decodeIfPresent(Bool.self, forKey: .starred) ?? false
        baseline = try c.decodeIfPresent(Bool.self, forKey: .baseline) ?? false
        changeSummary = try c.decodeIfPresent(String.self, forKey: .changeSummary)
        benchResults = try c.decodeIfPresent([JSONValue].self, forKey: .benchResults)
    }

    /// Sortable, time-ordered id (ULID-like: ms timestamp + random suffix).
    static func newID() -> String {
        let ms = UInt64(Date().timeIntervalSince1970 * 1000)
        let rand = UInt32.random(in: 0...UInt32.max)
        return String(format: "%013llx%08x", ms, rand)
    }

    var summary: String {
        if let s = changeSummary, !s.isEmpty { return s }
        if diffFromBaseline.isEmpty { return baseline ? "Baseline" : (preset.map { "Preset \($0)" } ?? "Current settings") }
        return diffFromBaseline.keys.sorted().prefix(3).map { k in
            let pair = diffFromBaseline[k] ?? []
            return "\(TweakSchema.label(k)) \(pair.first?.display ?? "—")→\(pair.last?.display ?? "—")"
        }.joined(separator: ", ")
    }

    // Sort helpers for Table columns
    var decodeSort: Double { metrics.decodeTPSMedian ?? -1 }
    var prefillSort: Double { metrics.prefillTPS8K ?? -1 }
    var ttftSort: Double { metrics.ttftWarmS ?? .greatestFiniteMagnitude }
    var ramSort: Double { metrics.ramGiBPeak ?? .greatestFiniteMagnitude }
    var starSort: Int { starred ? 1 : 0 }
    var toolSort: Int { metrics.toolCallOK == true ? 1 : 0 }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }()

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}

/// Settings diff helper: keys whose values differ (treating int/float and slug/path as equal).
nonisolated enum SettingsDiff {
    static func diff(_ old: [String: JSONValue], _ new: [String: JSONValue], keys: [String]? = nil) -> [String: [JSONValue]] {
        let all = keys ?? Array(Set(old.keys).union(new.keys))
        var out: [String: [JSONValue]] = [:]
        for k in all where !TweakSchema.same(old[k], new[k]) {
            out[k] = [old[k] ?? .null, new[k] ?? .null]
        }
        return out
    }
}
