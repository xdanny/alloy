import Foundation

nonisolated enum SamplingMode: String, CaseIterable, Identifiable, Sendable, Codable {
    case server, greedy
    var id: String { rawValue }
    var label: String { self == .server ? "Server settings" : "Greedy" }
}

struct SpeedCheckStep: Identifiable, Equatable {
    enum State: Equatable { case pending, running, done(String), failed(String), skipped(String) }
    let id: Int
    let title: String
    var state: State = .pending
}

struct SpeedCheckResult: Equatable {
    var model: String
    var metrics: ExperimentMetrics
    var sampling: SamplingMode
    var startedAt: Date
    var duration: Double
}

/// Non-destructive Speed Check (§2.2): real API requests against the loaded model with current settings.
/// Never unloads anything. Steps: warm-up, decode ×N, cold prefill, warm prefill, tool-call sanity, memory.
@Observable
final class SpeedCheckRunner {
    var model: String?
    var sampling: SamplingMode = .server
    var runs = 3
    var decodeTokens = 512

    private(set) var steps: [SpeedCheckStep] = SpeedCheckRunner.freshSteps()
    private(set) var isRunning = false
    private(set) var result: SpeedCheckResult?
    private(set) var errorMessage: String?
    private var task: Task<SpeedCheckResult?, Never>?

    static func freshSteps() -> [SpeedCheckStep] {
        [
            SpeedCheckStep(id: 0, title: "Warm-up"),
            SpeedCheckStep(id: 1, title: "Decode"),
            SpeedCheckStep(id: 2, title: "Cold prefill · 8K"),
            SpeedCheckStep(id: 3, title: "Warm prefill · cache"),
            SpeedCheckStep(id: 4, title: "Tool-call sanity"),
            SpeedCheckStep(id: 5, title: "Memory snapshot"),
        ]
    }

    func cancel() {
        task?.cancel()
    }

    /// Run and return the result (nil when cancelled or failed). The caller decides whether to save it.
    @discardableResult
    func run(client: OMLXClient, telemetry: TelemetryStore, model: String) async -> SpeedCheckResult? {
        guard !isRunning else { return nil }
        let lockedSampling = sampling
        let lockedRuns = max(1, min(runs, 5))
        let lockedDecodeTokens = decodeTokens
        self.model = model
        isRunning = true
        errorMessage = nil
        result = nil
        steps = Self.freshSteps()
        let t = Task {
            await execute(client: client, telemetry: telemetry, model: model,
                          lockedSampling: lockedSampling, lockedRuns: lockedRuns, decodeTokens: lockedDecodeTokens)
        }
        task = t
        let r = await t.value
        isRunning = false
        task = nil
        result = r
        return r
    }

    private func set(_ i: Int, _ s: SpeedCheckStep.State) { steps[i].state = s }

    private func execute(client: OMLXClient, telemetry: TelemetryStore, model: String,
                         lockedSampling: SamplingMode, lockedRuns: Int, decodeTokens: Int) async -> SpeedCheckResult? {
        func overrides(maxTokens: Int) -> SamplingOverrides {
            var o = lockedSampling == .greedy ? SamplingOverrides.greedy : SamplingOverrides()
            o.maxTokens = maxTokens
            return o
        }

        let started = Date()
        let swapStart = telemetry.system.swapUsedBytes
        var peakMemory = telemetry.modelMemory
        var metrics = ExperimentMetrics()
        let sampleMemory = { peakMemory = max(peakMemory, telemetry.modelMemory) }
        var current = 0
        do {
            // 1. Warm-up
            try Task.checkCancellation()
            current = 0
            set(0, .running)
            let warm = try await ChatRunner.run(client: client, spec: ChatSpec(
                endpoint: .chat, model: model, turns: [ChatTurn(role: "user", content: "Reply with the single word: ready")],
                thinking: .off, sampling: overrides(maxTokens: 8)))
            try Task.checkCancellation()
            set(0, .done("TTFT \(Fmt.duration(warm.ttft))"))
            sampleMemory()

            // 2. Decode ×runs
            current = 1
            set(1, .running)
            var rates: [Double] = []
            for i in 0..<lockedRuns {
                steps[1] = SpeedCheckStep(id: 1, title: "Decode · run \(i + 1)/\(lockedRuns)", state: .running)
                let r = try await ChatRunner.run(client: client, spec: ChatSpec(
                    endpoint: .chat, model: model,
                    turns: [ChatTurn(role: "user", content: "Write a complete Python module implementing a thread-safe token-bucket rate limiter with docstrings and tests. Variant \(i + 1)-\(UUID().uuidString.prefix(6)).")],
                    thinking: .off, sampling: overrides(maxTokens: decodeTokens)))
                try Task.checkCancellation()
                if let tps = r.decodeTPS { rates.append(tps) }
                sampleMemory()
            }
            steps[1] = SpeedCheckStep(id: 1, title: "Decode · \(lockedRuns) × \(decodeTokens) tok", state: .running)
            guard !rates.isEmpty else { throw OMLXError.invalidResponse("Decode runs produced no tokens") }
            let sorted = rates.sorted()
            let median = sorted[sorted.count / 2]
            metrics.decodeTPSMedian = median
            metrics.decodeTPSSpread = [sorted.first!, sorted.last!]
            set(1, .done("\(Fmt.tps(median)) tok/s median · \(Fmt.tps(sorted.first)) – \(Fmt.tps(sorted.last))"))

            // 3. Cold prefill (unique nonce prefix → no cache hit)
            current = 2
            set(2, .running)
            let salt = "speed-\(UUID().uuidString.prefix(10))"
            let corpusTurns = SpeedCorpus.turns(salt: salt)
            let cold = try await ChatRunner.run(client: client, spec: ChatSpec(
                endpoint: .chat, model: model, turns: corpusTurns, thinking: .off, sampling: overrides(maxTokens: 16)))
            try Task.checkCancellation()
            metrics.ttftColdS = cold.ttft
            if let u = cold.outcome.usage, let ttft = cold.ttft, ttft > 0 {
                let processed = Double(u.promptTokens - u.cachedTokens)
                metrics.prefillTPS8K = u.serverPromptTPS ?? processed / ttft
                set(2, .done("TTFT \(Fmt.duration(ttft)) · \(Fmt.tps(metrics.prefillTPS8K)) tok/s · \(Fmt.grouped(u.promptTokens)) tok"))
            } else {
                set(2, .done("TTFT \(Fmt.duration(cold.ttft))"))
            }
            sampleMemory()

            // 4. Warm prefill (same prompt again)
            current = 3
            set(3, .running)
            let warmRun = try await ChatRunner.run(client: client, spec: ChatSpec(
                endpoint: .chat, model: model, turns: corpusTurns, thinking: .off, sampling: overrides(maxTokens: 16)))
            try Task.checkCancellation()
            metrics.ttftWarmS = warmRun.ttft
            if let u = warmRun.outcome.usage, u.promptTokens > 0 {
                metrics.cachedRatio = Double(u.cachedTokens) / Double(u.promptTokens)
            }
            set(3, .done("TTFT \(Fmt.duration(warmRun.ttft)) · \(Fmt.percent(metrics.cachedRatio)) cached"))

            // 5. Tool-call sanity
            current = 4
            set(4, .running)
            let preset = TestPresets.preset("tool-sanity")!
            let toolRun = try await ChatRunner.run(client: client, spec: ChatSpec(
                endpoint: .chat, model: model, turns: preset.initialTurns(), tools: preset.tools,
                thinking: .serverDefault, sampling: overrides(maxTokens: 2048)))
            try Task.checkCancellation()
            let v = preset.validate([toolRun])
            metrics.toolCallOK = v.passed
            set(4, v.passed ? .done(v.detail) : .failed(v.detail))
            sampleMemory()

            // 6. Memory snapshot
            current = 5
            set(5, .running)
            await telemetry.refreshNow()
            try Task.checkCancellation()
            sampleMemory()
            metrics.ramGiBPeak = Double(peakMemory) / Fmt.gib
            metrics.swapDeltaBytes = max(0, telemetry.system.swapUsedBytes - swapStart)
            set(5, .done("peak \(Fmt.gibString(peakMemory)) GiB · swap Δ \(Fmt.bytes(metrics.swapDeltaBytes ?? 0))"))

            let r = SpeedCheckResult(model: model, metrics: metrics, sampling: lockedSampling, startedAt: started,
                                     duration: Date().timeIntervalSince(started))
            telemetry.lastRequest = RequestMetrics(ttft: metrics.ttftWarmS, decodeTPS: metrics.decodeTPSMedian, model: model,
                                                   endpoint: .chat, date: Date())
            return r
        } catch {
            let message = (error as? OMLXError) == .cancelled || error is CancellationError ? "Cancelled" : error.localizedDescription
            set(current, .failed(message))
            for i in (current + 1)..<steps.count { set(i, .skipped("")) }
            errorMessage = message == "Cancelled" ? nil : message
            return nil
        }
    }
}
