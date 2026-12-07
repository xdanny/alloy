import Foundation
import SwiftUI

/// Measured TTFT of the last Chat or probe request (server stats don't expose TTFT).
struct RequestMetrics: Equatable {
    var ttft: Double?
    var decodeTPS: Double?
    var model: String
    var endpoint: ChatEndpoint
    var date: Date
}

enum PollMode: Equatable {
    case visible, hidden

    var live: Duration { self == .visible ? .seconds(2) : .seconds(5) }
    var models: Duration { self == .visible ? .seconds(10) : .seconds(30) }
    var bench: Duration? { self == .visible ? .seconds(10) : nil }
}

/// Poll loops, derived live rates, ring buffers, and `ServerPhase` (§4.4).
@Observable
final class TelemetryStore {
    let client: OMLXClient

    // Raw state
    private(set) var health: Health?
    private(set) var stats: ServerStats?
    private(set) var models: [ModelEntry] = []
    private(set) var benchActive: BenchActive?
    private(set) var system: SystemSnapshot = .empty
    private(set) var reachable = false
    private(set) var preloading = false
    private(set) var hasLoadedModels = false
    private(set) var modelsError: String?
    private(set) var isAuth401 = false
    @ObservationIgnored var onCatalogChange: (() -> Void)?
    private(set) var lastError: String?
    private(set) var lastHealthyAt: Date?

    // Derived live metrics
    private(set) var decodeSeries: [SparkPoint] = []
    private(set) var prefillSeries: [SparkPoint] = []
    private(set) var decodeTPS: Double?
    private(set) var prefillTPS: Double?
    private(set) var decodeIsStale = true
    private(set) var prefillIsStale = true
    private(set) var cacheHit: Double?
    private(set) var swapGrowing = false
    var lastRequest: RequestMetrics?

    // Supervisor state (owned by AppModel)
    var childPID: Int32?
    var startingSince: Date?
    var failure: (message: String, code: Int32?)?

    // Per-model UI state
    var loadErrors: [String: String] = [:]
    var busyModels: Set<String> = []
    private var trashedModelPaths: [String: String] = [:]

    var mode: PollMode = .visible {
        didSet { if oldValue != mode { restartLoops() } }
    }

    private var prevSample: StatsSample?
    private var cacheWindow: [(date: Date, cached: Int64, prompt: Int64)] = []
    private var swapHistory = RingBuffer<Int64>(capacity: 30)
    private var seriesCounter = 0
    private var connectionGeneration: UInt64 = 0
    private var tasks: [Task<Void, Never>] = []
    private var lastNonZeroDecode: Double?
    private var lastNonZeroPrefill: Double?

    init(client: OMLXClient) { self.client = client }

    // MARK: Lifecycle

    func start() { restartLoops() }

    func stop() {
        tasks.forEach { $0.cancel() }
        tasks.removeAll()
    }

    private func restartLoops() {
        stop()
        tasks.append(Task { [weak self] in await self?.liveLoop() })
        tasks.append(Task { [weak self] in await self?.modelsLoop() })
        tasks.append(Task { [weak self] in await self?.benchLoop() })
        tasks.append(Task { [weak self] in await self?.systemLoop() })
    }

    /// Invalidate in-flight polls when switching host/port/API key so stale responses cannot overwrite new state.
    func resetConnection() {
        connectionGeneration &+= 1
        health = nil
        stats = nil
        models = []
        benchActive = nil
        reachable = false
        preloading = false
        hasLoadedModels = false
        modelsError = nil
        isAuth401 = false
        loadErrors.removeAll()
        busyModels.removeAll()
        lastError = nil
        prevSample = nil
        markIdle()
    }

    /// Force an immediate refresh of everything after user refreshes and model changes.
    func refreshNow() async {
        await pollLive()
        await refreshModels()
        await pollBench()
    }

    private func liveLoop() async {
        var backoff: Duration = .seconds(1)
        while !Task.isCancelled {
            let ok = await pollLive()
            let interval = ok ? mode.live : max(mode.live, backoff)
            backoff = ok ? .seconds(1) : (backoff == .seconds(1) ? .seconds(2) : .seconds(5))
            try? await Task.sleep(for: interval)
        }
    }

    private func modelsLoop() async {
        while !Task.isCancelled {
            if reachable { await refreshModels() }
            try? await Task.sleep(for: reachable ? mode.models : .seconds(2))
        }
    }

    private func benchLoop() async {
        while !Task.isCancelled {
            guard let interval = mode.bench else {
                try? await Task.sleep(for: .seconds(5))
                continue
            }
            if reachable { await pollBench() }
            try? await Task.sleep(for: interval)
        }
    }

    private func systemLoop() async {
        while !Task.isCancelled {
            let snap = await Task.detached(priority: .utility) { SystemSampler.sample() }.value
            system = snap
            swapHistory.append(snap.swapUsedBytes)
            if let first = swapHistory.elements.first {
                swapGrowing = snap.swapUsedBytes > first + 64 * 1_048_576
            }
            try? await Task.sleep(for: mode.live)
        }
    }

    // MARK: Polls

    @discardableResult
    private func pollLive() async -> Bool {
        let gen = connectionGeneration
        do {
            let h = try await client.health()
            guard gen == connectionGeneration, !Task.isCancelled else { return false }
            health = h
            let st = h.status.lowercased()
            let isPreloading = st == "loading" || st == "starting"
            preloading = isPreloading
            reachable = h.isHealthy
            if h.isHealthy {
                lastHealthyAt = Date()
                startingSince = nil
                failure = nil
            } else if isPreloading {
                failure = nil
                if startingSince == nil { startingSince = Date() }
                return false
            }
        } catch is CancellationError {
            return false
        } catch OMLXError.cancelled {
            return false
        } catch {
            guard gen == connectionGeneration, !Task.isCancelled else { return false }
            reachable = false
            preloading = false
            hasLoadedModels = false
            modelsError = nil
            isAuth401 = false
            health = nil
            stats = nil
            lastError = error.localizedDescription
            prevSample = nil
            markIdle()
            return false
        }
        do {
            let s = try await client.stats()
            guard gen == connectionGeneration, !Task.isCancelled else { return false }
            ingest(stats: s)
            lastError = nil
        } catch is CancellationError {
            return false
        } catch OMLXError.cancelled {
            return false
        } catch {
            guard gen == connectionGeneration, !Task.isCancelled else { return false }
            lastError = error.localizedDescription
        }
        return true
    }

    func markTrashed(id: String, path: String) {
        trashedModelPaths[id] = path
        models.removeAll { $0.id == id }
    }

    func refreshModels() async {
        let gen = connectionGeneration
        do {
            let list = try await client.models()
            let checkLocalDisk = await client.isLocalHost
            guard gen == connectionGeneration, !Task.isCancelled else { return }
            let previousCatalog = hasLoadedModels ? catalogMetadata : nil
            models = TelemetryStore.filterVisibleModels(
                list,
                checkLocalDisk: checkLocalDisk,
                trashedPaths: &trashedModelPaths
            )
            modelsError = nil
            isAuth401 = false
            hasLoadedModels = true
            if previousCatalog != nil, previousCatalog != catalogMetadata { onCatalogChange?() }
        } catch is CancellationError {
            return
        } catch OMLXError.cancelled {
            return
        } catch {
            guard gen == connectionGeneration, !Task.isCancelled else { return }
            let message: String
            isAuth401 = (error as? OMLXError)?.status == 401
            if isAuth401 {
                hasLoadedModels = false
                message = "HTTP 401: \(error.localizedDescription)"
            } else {
                message = error.localizedDescription
            }
            modelsError = message
            if reachable { lastError = message }
        }
    }

    private var catalogMetadata: [String: [JSONValue]] {
        models.reduce(into: [:]) { catalog, model in
            catalog[model.id] = [.string(model.displayName), .bool(model.isHidden),
                                 model.contextWindow.map { .number(Double($0)) } ?? .null]
        }
    }

    static func filterVisibleModels(
        _ list: [ModelEntry],
        checkLocalDisk: Bool,
        trashedPaths: inout [String: String],
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> [ModelEntry] {
        // If a trashed folder reappears on disk (e.g. user clicked "Put Back" in macOS Trash), un-hide it.
        for (id, path) in trashedPaths where fileExists(path) {
            trashedPaths.removeValue(forKey: id)
        }
        return list.filter { m in
            guard m.isChatSelectable else { return false }
            if let trashedPath = trashedPaths[m.id], !fileExists(trashedPath) {
                return false
            }
            if checkLocalDisk, !m.distributed, m.modelPath.hasPrefix("/"), !fileExists(m.modelPath) {
                return false
            }
            return true
        }
    }

    private func pollBench() async {
        benchActive = try? await client.benchActive()
    }

    private func ingest(stats s: ServerStats) {
        let now = Date()
        stats = s
        let sample = StatsSample(stats: s, date: now)
        let rates = RateCalculator.rates(prev: prevSample, cur: sample)
        prevSample = sample
        if rates.reset {
            cacheWindow.removeAll()
            decodeSeries.removeAll()
            prefillSeries.removeAll()
        }
        cacheWindow.append((now, rates.cachedDelta, rates.promptDelta))
        cacheWindow.removeAll { now.timeIntervalSince($0.date) > 60 }
        cacheHit = RateCalculator.cacheHit(cacheWindow.map { ($0.cached, $0.prompt) })

        // Prefer live per-request rates while generating; fall back to completion deltas.
        let liveDecode = s.activeModels.liveDecodeTPS
        let livePrefill = s.activeModels.livePrefillTPS
        let decode = liveDecode ?? rates.decodeTPS
        let prefill = livePrefill ?? rates.prefillTPS

        if let decode {
            decodeTPS = decode
            lastNonZeroDecode = decode
            decodeIsStale = false
        } else {
            decodeIsStale = true
        }
        if let prefill {
            prefillTPS = prefill
            lastNonZeroPrefill = prefill
            prefillIsStale = false
        } else {
            prefillIsStale = true
        }
        seriesCounter += 1
        append(&decodeSeries, SparkPoint(id: seriesCounter, date: now, value: decode ?? 0))
        append(&prefillSeries, SparkPoint(id: seriesCounter, date: now, value: prefill ?? 0))
    }

    private func append(_ series: inout [SparkPoint], _ p: SparkPoint) {
        series.append(p)
        if series.count > 120 { series.removeFirst(series.count - 120) }
    }

    private func markIdle() {
        decodeIsStale = true
        prefillIsStale = true
    }

    // MARK: Derived

    var defaultModel: ModelEntry? {
        models.first(where: \.isDefault) ?? health?.defaultModel.flatMap { id in models.first { $0.id == id } }
    }

    var defaultModelID: String? { defaultModel?.id ?? health?.defaultModel }

    var loadedModels: [ModelEntry] { models.filter(\.loaded) }

    func model(_ id: String?) -> ModelEntry? {
        guard let id else { return nil }
        return models.first { $0.id == id }
    }

    var activeRequestCount: Int { stats?.activeModels.totalActiveRequests ?? 0 }
    var waitingRequestCount: Int { stats?.activeModels.totalWaitingRequests ?? 0 }

    var degradedReason: String? {
        guard let s = stats else { return nil }
        if s.activeModels.pressure.level != "ok" { return "pressure \(s.activeModels.pressure.level)" }
        if swapGrowing { return "swap growing" }
        if s.runtimeCache.ssdUnavailable { return "SSD cache unavailable" }
        return nil
    }

    var phase: ServerPhase {
        if let since = startingSince, !reachable { return .starting(since: since) }
        if let f = failure, !reachable { return .failed(message: f.message, exitCode: f.code) }
        guard reachable else { return .stopped }
        if let b = benchActive, b.running { return .benchmarking(benchID: b.benchID ?? "") }
        if let loading = models.first(where: \.isLoading) ?? nil { return .loadingModel(loading.alias) }
        if let loadingActive = stats?.activeModels.models.first(where: \.isLoading) {
            return .loadingModel(ModelAliases.alias(for: loadingActive.id))
        }
        if let reason = degradedReason { return .degraded(reason: reason) }
        if activeRequestCount > 0 { return .ready(idle: false) }
        if let pid = health?.pid, let child = childPID, pid != child { return .external(pid: pid) }
        if childPID == nil, let pid = health?.pid { return .external(pid: pid) }
        return .ready(idle: true)
    }

    /// Live decode for pills: only while generating.
    var liveDecodeForPill: Double? {
        guard activeRequestCount > 0 else { return nil }
        return decodeIsStale ? nil : decodeTPS
    }

    /// Memory used by oMLX models (bytes).
    var modelMemory: Int64 { stats?.activeModels.modelMemoryUsed ?? health?.currentModelMemory ?? 0 }
    var guardBytes: Int64 { health?.finalCeiling ?? stats?.activeModels.modelMemoryMax ?? 0 }

    var memoryAccessibility: String {
        let used = Fmt.gibString(modelMemory, decimals: 0)
        let cap = Fmt.gibString(guardBytes, decimals: 0)
        let pressure = stats?.activeModels.pressure.level ?? "unknown"
        return "\(used) of \(cap) gibibytes, pressure \(pressure == "ok" ? "normal" : pressure)"
    }
}
