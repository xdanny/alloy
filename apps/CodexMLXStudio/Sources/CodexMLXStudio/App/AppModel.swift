import AppKit
import SwiftUI

/// A confirmation the root view presents (destructive or side-effecting actions say so first).
struct PendingConfirmation: Identifiable {
    let id = UUID()
    var title: String
    var message: String
    var actionTitle: String
    var destructive: Bool
    var action: @MainActor () -> Void
}

/// Root observable: owns stores, actors and feature models; orchestrates server lifecycle and model actions.
@Observable
final class AppModel {
    let settings: StudioSettings
    let client: OMLXClient
    let telemetry: TelemetryStore
    let log = LogBuffer()
    let toasts = ToastCenter()
    let experiments = ExperimentStore()
    let worker: TemplateWorker
    @ObservationIgnored private(set) var supervisor: ServerSupervisor!

    let playground: PlaygroundModel
    let tweaks: TweaksModel
    let templates: TemplatesModel
    let connect: ConnectModel
    let speedCheck = SpeedCheckRunner()
    let benchmark: BenchmarkModel

    // Navigation & single workspace model selection
    var destination: Destination = .serve { didSet { updatePollMode() } }
    var selectedModelID: String? {
        didSet {
            if oldValue != selectedModelID {
                tweaks.selectModel(selectedModelID)
                templates.selectedModelID = selectedModelID
            }
        }
    }
    var showPalette = false
    var showModelBrowser = false
    var showModelSettings = false
    var showTemplateInspector = false
    var showDiagnostics = false
    var paletteScope: PaletteScope = .all
    var confirmation: PendingConfirmation?
    var windowVisible = true { didSet { updatePollMode() } }
    var recentPaletteItems: [String] = UserDefaults.standard.stringArray(forKey: "recentPalette") ?? [] {
        didSet { UserDefaults.standard.set(recentPaletteItems, forKey: "recentPalette") }
    }

    /// Canonical active model for every screen (Models, Chat, Connect, Diagnostics).
    var selectedModel: ModelEntry? {
        if let id = selectedModelID, let m = telemetry.model(id) { return m }
        return telemetry.loadedModels.first ?? telemetry.defaultModel ?? telemetry.models.first
    }

    var effectiveSelectedModelID: String? { selectedModel?.id }

    func selectModel(_ id: String, navigateToModels: Bool = false) {
        selectedModelID = id
        if navigateToModels { open(.serve) }
    }

    func openModelSettings(for id: String) {
        selectedModelID = id
        showModelSettings = true
    }

    // Bridge data
    private(set) var bridgeInfo: BridgeInfo?
    private(set) var bridgeError: String?
    private(set) var presets: [StudioPreset] = []
    private(set) var draftScanTick: Int = 0
    private(set) var spawnedGuard: Double?
    private(set) var spawnedAt: Date?
    private var startTask: Task<Void, Never>?
    private var startWatchdog: Task<Void, Never>?
    private var autoSyncTask: Task<Void, Never>?
    private var started = false

    init() {
        let settings = StudioSettings()
        self.settings = settings
        let client = OMLXClient(baseURL: settings.rootURL, apiKey: settings.apiKey)
        self.client = client
        telemetry = TelemetryStore(client: client)
        worker = TemplateWorker(repoPath: settings.repoPath)
        playground = PlaygroundModel()
        tweaks = TweaksModel()
        templates = TemplatesModel()
        connect = ConnectModel()
        benchmark = BenchmarkModel()

        let log = self.log
        supervisor = ServerSupervisor(
            onOutput: { text, isErr in Task { @MainActor in log.append(chunk: text, stderr: isErr) } },
            onExit: { [weak self] exit in Task { @MainActor in self?.handleSupervisorExit(exit) } },
            onSpawn: { [weak self] pid in Task { @MainActor in self?.telemetry.childPID = pid } })
    }

    // MARK: Startup

    func startIfNeeded() {
        guard !started else { return }
        started = true
        telemetry.start()
        updatePollMode()
        Task { await reloadBridgeInfo() }
        Task { _ = await ShellEnvironment.shared.environment() }
        if let f = telemetry.lastError, !f.isEmpty { log.appendSystem(f) }
    }

    func applyConnectionSettings() {
        settings.port = StudioSettings.clampPort(settings.port)
        let url = settings.rootURL
        let key = settings.apiKey
        telemetry.resetConnection()
        Task {
            await client.configure(baseURL: url, apiKey: key)
            await telemetry.refreshNow()
        }
    }

    func reloadBridgeInfo(probeRuntime: Bool = false) async {
        do {
            let info = try await BridgeRunner.info(repo: settings.repoPath, probeRuntime: probeRuntime)
            bridgeInfo = info
            bridgeError = nil
            presets = info.presets.isEmpty ? PresetCatalog.load(repo: settings.repoPath) : info.presets
        } catch {
            bridgeError = error.localizedDescription
            presets = PresetCatalog.load(repo: settings.repoPath)
        }
        await worker.setRepo(settings.repoPath)
    }

    var draftsDir: String { bridgeInfo?.draftsDir ?? "\(NSHomeDirectory())/.omlx/drafts" }

    var drafts: [DraftModel] {
        _ = draftScanTick
        let dir = draftsDir
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: dir)) ?? []
        let diskDrafts = names.sorted().compactMap { name -> DraftModel? in
            guard !name.hasPrefix(".") else { return nil }
            let path = "\(dir)/\(name)"
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { return nil }
            return DraftModel(slug: name, path: path)
        }
        if !diskDrafts.isEmpty { return diskDrafts }
        return bridgeInfo?.drafts ?? []
    }

    func refreshDrafts() {
        draftScanTick &+= 1
    }

    private func updatePollMode() {
        telemetry.mode = !windowVisible ? .hidden : (destination == .serve ? .serve : .other)
    }

    // MARK: Server lifecycle

    var phase: ServerPhase { telemetry.phase }

    var currentProfileLabel: String {
        if let g = spawnedGuard {
            let formatted = g.rounded() == g ? "\(Int(g))" : String(format: "%.1f", g)
            return "limit \(formatted) GB"
        }
        if telemetry.guardBytes > 0 { return "limit \(Fmt.gibString(telemetry.guardBytes, decimals: 0)) GiB" }
        return settings.memoryLimitDisplayLabel
    }

    func startServer(guardGB: Double? = nil) {
        guard !phase.isStarting else { return }
        if telemetry.reachable {
            toasts.show("oMLX is already running on :\(String(settings.port)) — attached.", kind: .info)
            return
        }
        let guardValue = guardGB ?? settings.effectiveGuardGB
        telemetry.failure = nil
        telemetry.startingSince = Date()
        let caches = settings.ramScaledCacheSizes
        log.appendSystem("starting omlx serve (guard \(Int(guardValue)) GB · hot \(caches.hot) / ssd \(caches.ssd))")
        startTask?.cancel()
        startTask = Task {
            guard await client.isLocalHost else {
                telemetry.startingSince = nil
                let ep = await client.endpointHostPort
                toasts.show("Cannot spawn a local server while connected to remote host \(ep).", kind: .warning)
                return
            }
            let targetPort = await client.endpointPort
            let env = await ShellEnvironment.shared.environment()
            guard !Task.isCancelled else {
                telemetry.startingSince = nil
                return
            }
            guard let omlxBin = ServerSupervisor.resolveOMLXBinary(preferred: bridgeInfo?.omlxBin, environment: env) else {
                telemetry.startingSince = nil
                let msg = "oMLX binary not found. Run `alloy setup --no-download` to install it."
                telemetry.failure = (msg, nil)
                toasts.show(msg, kind: .error)
                return
            }
            let home = NSHomeDirectory()
            let basePath = (env["OMLX_BASE_PATH"] ?? "\(home)/.omlx")
            let cacheDir = (env["OMLX_CACHE_DIR"] ?? "\(basePath)/cache")
            let config = LaunchConfig(
                omlxBin: omlxBin,
                basePath: basePath,
                modelDir: modelsLibraryDir,
                cacheDir: cacheDir,
                host: "127.0.0.1",
                port: targetPort,
                guardGB: guardValue,
                hotCacheMaxSize: caches.hot,
                ssdCacheMaxSize: caches.ssd,
                environment: env
            )
            do {
                try await supervisor.start(config)
                guard !Task.isCancelled else {
                    await supervisor.stop()
                    telemetry.startingSince = nil
                    return
                }
                spawnedGuard = guardValue
                spawnedAt = Date()
                armStartWatchdog()
            } catch {
                telemetry.startingSince = nil
                telemetry.failure = (error.localizedDescription, nil)
                toasts.show(error.localizedDescription, kind: .error)
            }
        }
    }

    private func armStartWatchdog() {
        startWatchdog?.cancel()
        startWatchdog = Task { [weak self] in
            let deadline = Date().addingTimeInterval(120)
            while Date() < deadline {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                if self.telemetry.health?.isHealthy == true {
                    self.telemetry.startingSince = nil
                    // Prevent oMLX from silently routing an unknown model ID to another checkpoint
                    _ = try? await self.client.putGlobalSettings(["model_fallback": .bool(false)])
                    self.toasts.show("oMLX ready · \(self.currentProfileLabel)", kind: .success, duration: .seconds(2.5))
                    await self.telemetry.refreshModels()
                    return
                }
                if self.telemetry.health?.status.lowercased() == "loading" {
                    // Server is alive and preloading pinned model weights — keep watchdog patient without false failure.
                    continue
                }
                if self.telemetry.startingSince == nil { return }
            }
            guard let self else { return }
            if self.telemetry.health?.status.lowercased() == "loading" { return }
            self.telemetry.startingSince = nil
            self.telemetry.failure = ("No /health response after 120 s.\n" + self.log.tail(8), nil)
            if self.settings.showLogOnFailure { self.showDiagnostics = true }
        }
    }

    func stopServer() {
        startTask?.cancel()
        startWatchdog?.cancel()
        if telemetry.startingSince != nil {
            telemetry.startingSince = nil
        }
        Task { [weak self] in
            guard let self else { return }
            if await supervisor.childPID != nil {
                log.appendSystem("stopping (SIGTERM)")
                await supervisor.stop()
            } else if let pid = telemetry.health?.pid {
                guard await client.isLocalHost else {
                    let ep = await client.endpointHostPort
                    toasts.show("Cannot signal remote host \(ep) — stop it on that machine.", kind: .warning)
                    return
                }
                let ep = await client.endpointHostPort
                confirmation = PendingConfirmation(
                    title: "Stop external local oMLX server?",
                    message: "pid \(pid) on \(ep) was not started by Alloy. It will receive SIGTERM (then SIGKILL after 10 s). Connected clients will disconnect.",
                    actionTitle: "Stop pid \(pid)", destructive: true) { [weak self] in
                        guard let self else { return }
                        Task {
                            guard await self.client.isLocalHost,
                                  let liveHealth = try? await self.client.health(),
                                  liveHealth.pid == pid else {
                                self.toasts.show("Server PID changed or is no longer local — aborted stop.", kind: .warning)
                                await self.telemetry.refreshNow()
                                return
                            }
                            let ok = await self.supervisor.stopExternal(pid: pid)
                            self.toasts.show(ok ? "Stopped pid \(pid)" : "pid \(pid) did not exit", kind: ok ? .success : .error)
                            await self.telemetry.refreshNow()
                        }
                    }
            }
        }
    }

    func requestRestart(guardGB: Double? = nil) {
        let active = telemetry.activeRequestCount + telemetry.waitingRequestCount
        let changingGuard = guardGB != nil && guardGB != (spawnedGuard ?? settings.effectiveGuardGB)
        if active > 0 || (changingGuard && settings.confirmBeforeRestart) {
            let title = changingGuard
                ? "Restart with \(Int(guardGB ?? settings.effectiveGuardGB)) GB memory limit?"
                : "Restart oMLX?"
            var message = active > 0 ? "\(active) request(s) are in flight and will be aborted. " : ""
            message += "Loaded models will be unloaded; your per-model settings are preserved."
            confirmation = PendingConfirmation(title: title, message: message, actionTitle: "Restart", destructive: true) { [weak self] in
                self?.restartServer(guardGB: guardGB)
            }
        } else {
            restartServer(guardGB: guardGB)
        }
    }

    func restartServer(guardGB: Double? = nil) {
        Task {
            if await supervisor.childPID != nil {
                var newConfig: LaunchConfig?
                if let guardGB, var cfg = await supervisor.config {
                    cfg.guardGB = guardGB
                    newConfig = cfg
                    spawnedGuard = guardGB
                }
                log.appendSystem("restarting omlx serve")
                telemetry.startingSince = Date()
                do {
                    try await supervisor.restart(with: newConfig)
                    armStartWatchdog()
                } catch {
                    telemetry.startingSince = nil
                    toasts.show(error.localizedDescription, kind: .error)
                }
            } else if telemetry.reachable {
                if guardGB != nil {
                    toasts.show("This server was not started by Alloy, so its memory limit can't be changed live. Stop it, then Start Server.", kind: .warning, duration: .seconds(6))
                    return
                }
                do {
                    try await client.restartServer()
                    toasts.show("Restart requested via /admin/api/server/restart", kind: .info)
                } catch {
                    toasts.show(error.localizedDescription, kind: .error, duration: .seconds(8))
                }
            } else {
                startServer(guardGB: guardGB)
            }
        }
    }

    func toggleServer() {
        if phase.isRunning || phase.isStarting { stopServer() } else { startServer() }
    }

    private func handleSupervisorExit(_ exit: SupervisorExit) {
        switch exit {
        case .stopped:
            telemetry.childPID = nil
            telemetry.startingSince = nil
            telemetry.failure = nil
            spawnedAt = nil
            log.appendSystem("oMLX stopped")
        case .restarting:
            telemetry.childPID = nil
            log.appendSystem("oMLX exited for restart — respawning")
        case .unexpected(let code):
            telemetry.childPID = nil
            telemetry.startingSince = nil
            startWatchdog?.cancel()
            spawnedAt = nil
            let tail = log.tail(6)
            telemetry.failure = ("oMLX exited with status \(code).\n\(tail)", code)
            toasts.show("oMLX exited (status \(code))", kind: .error, actionTitle: "Open Diagnostics", duration: .seconds(8)) { [weak self] in
                self?.showDiagnostics = true
            }
            if settings.showLogOnFailure { showDiagnostics = true }
        }
    }

    /// Called from `applicationWillTerminate`.
    func shutdown() {
        startTask?.cancel()
        startWatchdog?.cancel()
        let pid = telemetry.childPID
        if let pid { ServerSupervisor.terminateSync(pid: pid) }
        Task {
            await supervisor.stop()
            await worker.shutdown()
        }
    }

    // MARK: Model actions

    func load(_ id: String) {
        guard !telemetry.busyModels.contains(id) else { return }
        telemetry.busyModels.insert(id)
        telemetry.loadErrors[id] = nil
        Task {
            defer { telemetry.busyModels.remove(id) }
            do {
                try await client.load(id)
                toasts.show("Loaded \(ModelAliases.alias(for: id))", kind: .success, duration: .seconds(2.5))
            } catch let error as OMLXError {
                var message = error.localizedDescription
                if error.status == 507 {
                    message = "Refused: \(message). Enable PLE SSD Offload in Model Settings or raise the Memory Limit."
                }
                telemetry.loadErrors[id] = message
            } catch {
                telemetry.loadErrors[id] = error.localizedDescription
            }
            await telemetry.refreshNow()
        }
    }

    func unload(_ id: String) {
        guard !telemetry.busyModels.contains(id) else { return }
        telemetry.busyModels.insert(id)
        Task {
            defer { telemetry.busyModels.remove(id) }
            do {
                let resp = try await client.unload(id)
                if resp["status"]?.string == "unloading" {
                    toasts.show(resp["message"]?.string ?? "Unloading after active requests abort", kind: .info)
                }
            } catch {
                toasts.show(error.localizedDescription, kind: .error)
            }
            await telemetry.refreshNow()
        }
    }

    func setDefault(_ id: String, andLoad: Bool = false) {
        Task {
            do {
                try await client.putSettings(id, patch: ModelSettingsPatch(["is_default": true]))
                toasts.show("Default model → \(ModelAliases.alias(for: id))", kind: .success, duration: .seconds(2.5))
                await telemetry.refreshModels()
                if andLoad, telemetry.model(id)?.loaded == false { load(id) }
            } catch {
                toasts.show(error.localizedDescription, kind: .error)
            }
        }
    }

    func setPinned(_ id: String, _ pinned: Bool) {
        Task {
            do {
                try await client.putSettings(id, patch: ModelSettingsPatch(["is_pinned": .bool(pinned)]))
                await telemetry.refreshModels()
            } catch {
                toasts.show(error.localizedDescription, kind: .error)
            }
        }
    }

    func abort(model: String, request: String) {
        Task {
            do {
                try await client.abort(model: model, request: request)
                toasts.show("Stopped request \(request.prefix(10))…", kind: .info, duration: .seconds(2))
            } catch {
                toasts.show(error.localizedDescription, kind: .error)
            }
            await telemetry.refreshNow()
        }
    }

    func abortAll(model: String) {
        guard let active = telemetry.stats?.activeModels.models.first(where: { $0.id == model }) else { return }
        let ids = active.generating.map(\.id) + active.prefilling.map(\.id) + active.waiting.map(\.id)
        for id in ids { abort(model: model, request: id) }
    }

    func clearHotCache() {
        Task {
            do {
                try await client.clearHotCache()
                toasts.show("Hot cache cleared", kind: .success, duration: .seconds(2))
            } catch { toasts.show(error.localizedDescription, kind: .error) }
            await telemetry.refreshNow()
        }
    }

    func confirmClearSSD() {
        let stats = telemetry.stats?.runtimeCache
        let size = stats.map { Fmt.bytes($0.totalSizeBytes) } ?? "all"
        confirmation = PendingConfirmation(
            title: "Clear SSD prompt cache?",
            message: "Deletes \(size) (\(Fmt.grouped(stats?.totalFiles)) files) of cached KV blocks. The next long prompts re-prefill from scratch.",
            actionTitle: "Clear SSD cache", destructive: true) { [weak self] in
                guard let self else { return }
                Task {
                    do {
                        let r = try await self.client.clearSSDCache()
                        let n = r["total_deleted"]?.int ?? r["deleted"]?.int
                        self.toasts.show("SSD cache cleared" + (n.map { " · \($0) files" } ?? ""), kind: .success)
                    } catch { self.toasts.show(error.localizedDescription, kind: .error) }
                    await self.telemetry.refreshNow()
                }
            }
    }

    func revealInFinder(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    func openAdminInBrowser() {
        if let url = URL(string: "http://\(settings.hostPort)/admin") { NSWorkspace.shared.open(url) }
    }

    func copyOpenAIBase() {
        Clipboard.copy(settings.openAIBase)
        toasts.show("Copied \(settings.openAIBase)", kind: .success, duration: .seconds(1.6))
    }

    func open(_ destination: Destination) {
        showPalette = false
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            self.destination = destination
        } else {
            withAnimation(.smooth(duration: 0.2)) { self.destination = destination }
        }
    }

    func openPalette(scope: PaletteScope = .all) {
        paletteScope = scope
        showPalette = true
    }

    /// ⌘R — context refresh / rerun.
    func runAgain() {
        switch destination {
        case .serve: Task { await telemetry.refreshNow() }
        case .playground: playground.rerunLast(app: self)
        case .connect: connect.refresh(app: self)
        }
    }

    /// ⌘↩ — context send.
    func primaryAction() {
        if destination == .playground { playground.send(app: self) }
    }

    /// ⌘. — stop generation / pending cold load / cancel Speed Check or Benchmark.
    func stopAction() {
        if playground.isStreaming || playground.isLoadingModel { playground.stop() }
        if speedCheck.isRunning { speedCheck.cancel() }
        if benchmark.isRunning { benchmark.cancel(app: self) }
    }

    // MARK: Speed Check + experiments

    func runSpeedCheck(model: String? = nil, preset: String? = nil, diff: [String: [JSONValue]] = [:], summary: String? = nil) {
        guard let id = model ?? effectiveSelectedModelID else {
            toasts.show("No model selected", kind: .warning)
            return
        }
        guard telemetry.model(id)?.loaded == true else {
            toasts.show("Load \(ModelAliases.alias(for: id)) first before running a Speed Check.", kind: .warning)
            return
        }
        showDiagnostics = true
        Task {
            guard let result = await speedCheck.run(client: client, telemetry: telemetry, model: id) else { return }
            if settings.autoSaveSpeedChecks {
                saveExperiment(result, preset: preset, diff: diff, summary: summary)
            }
        }
    }

    @discardableResult
    func saveExperiment(_ result: SpeedCheckResult, preset: String? = nil, diff: [String: [JSONValue]] = [:], summary: String? = nil) -> Experiment {
        let model = telemetry.model(result.model)
        let settingsSnapshot = model?.settings ?? [:]
        var diffFromBaseline = diff
        if diffFromBaseline.isEmpty, let base = experiments.baseline(for: result.model) {
            diffFromBaseline = SettingsDiff.diff(base.settings, settingsSnapshot, keys: TweakSchema.editableKeys)
        }
        let e = Experiment(
            kind: "speed-check", model: result.model, serverProfile: currentProfileLabel,
            memoryGuardGB: telemetry.guardBytes > 0 ? (Double(telemetry.guardBytes) / Fmt.gib).rounded() : spawnedGuard,
            preset: preset, settings: settingsSnapshot, diffFromBaseline: diffFromBaseline, sampling: result.sampling.rawValue,
            metrics: result.metrics, env: environmentInfo(), baseline: experiments.baseline(for: result.model) == nil,
            changeSummary: summary)
        experiments.add(e)
        toasts.show("Saved Speed Check · \(Fmt.tps(result.metrics.decodeTPSMedian)) tok/s", kind: .success)
        return e
    }

    func environmentInfo() -> ExperimentEnv {
        ExperimentEnv(omlxSHA: bridgeInfo?.omlxSHA ?? telemetry.stats?.mlxLMCommit.map { String($0.prefix(7)) },
                      mlx: telemetry.stats?.mlxVersion, macos: SystemSampler.macOSVersion, chip: SystemSampler.chipName,
                      corpusSHA: SpeedCorpus.shortSHA)
    }

    // MARK: Terminal

    func openInTerminal(_ command: String, title: String, cwd: String? = nil) {
        do {
            try TerminalLauncher.open(command: command, cwd: cwd ?? settings.projectDirectory, title: title, app: settings.terminal)
        } catch {
            toasts.show("Couldn't open \(settings.terminal.label): \(error.localizedDescription)", kind: .error)
        }
    }

    // MARK: Shared Local Model Library & Safe Deletion

    /// Canonical shared local model library directory (`~/.omlx/models` by default).
    var modelsLibraryDir: String {
        if let dir = bridgeInfo?.modelsDir, !dir.isEmpty { return dir }
        return "\(NSHomeDirectory())/.omlx/models"
    }

    /// Free disk space on the volume hosting the shared model library.
    var modelsVolumeFreeBytes: Int64? {
        let url = URL(fileURLWithPath: modelsLibraryDir)
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage { return important }
        if let avail = values?.volumeAvailableCapacity { return Int64(avail) }
        return nil
    }

    /// Safely unloads (if loaded) and moves a model directory inside `modelsLibraryDir` to macOS Trash.
    func requestDeleteModel(_ model: ModelEntry) {
        let sizeText = model.diskFootprintBytes > 0 ? " (\(Fmt.bytes(model.diskFootprintBytes)))" : ""
        let loadedNote = model.loaded ? "It will be unloaded first. " : ""
        confirmation = PendingConfirmation(
            title: "Move \(model.alias) to Trash?",
            message: "\(loadedNote)\(model.id)\(sizeText) will be moved to Trash from \(modelsLibraryDir). You can restore it from Trash or re-download from Hugging Face anytime.",
            actionTitle: "Move to Trash",
            destructive: true
        ) { [weak self] in
            self?.performDeleteModel(model)
        }
    }

    private func performDeleteModel(_ model: ModelEntry) {
        let rawPath = model.modelPath.isEmpty ? "\(modelsLibraryDir)/\(model.id)" : model.modelPath
        let targetURL = URL(fileURLWithPath: rawPath).standardizedFileURL
        let rootURL = URL(fileURLWithPath: modelsLibraryDir).standardizedFileURL
        guard targetURL.path.hasPrefix(rootURL.path + "/") else {
            toasts.show("Refused to delete path outside \(modelsLibraryDir)", kind: .error)
            return
        }
        Task {
            guard await client.isLocalHost else {
                let ep = await client.endpointHostPort
                toasts.show("Cannot move files to Trash on remote host \(ep).", kind: .warning)
                return
            }
            do {
                if model.loaded {
                    _ = try await client.unload(model.id)
                    try? await Task.sleep(for: .milliseconds(500))
                }
                guard FileManager.default.fileExists(atPath: targetURL.path) else {
                    telemetry.markTrashed(id: model.id, path: targetURL.path)
                    await telemetry.refreshModels()
                    toasts.show("\(model.alias) is already absent from disk", kind: .info)
                    return
                }
                try FileManager.default.trashItem(at: targetURL, resultingItemURL: nil)
                // Remove immediately from Alloy's catalog (oMLX caches models in memory until reloaded).
                telemetry.markTrashed(id: model.id, path: targetURL.path)
                if selectedModelID == model.id {
                    selectedModelID = telemetry.loadedModels.first?.id ?? telemetry.defaultModelID ?? telemetry.models.first?.id
                }
                // If no other model is loaded in RAM, ask oMLX to rescan immediately so /v1/models updates too.
                let otherLoaded = telemetry.loadedModels.contains { $0.id != model.id }
                if !otherLoaded {
                    _ = try? await client.reloadModels()
                }
                await telemetry.refreshModels()
                if selectedModelID == nil || telemetry.model(selectedModelID) == nil {
                    selectedModelID = telemetry.loadedModels.first?.id ?? telemetry.defaultModelID ?? telemetry.models.first?.id
                }
                toasts.show("Moved \(model.alias) to Trash", kind: .success)
                scheduleHarnessSyncIfNeeded(reason: "removed \(model.alias)")
            } catch {
                toasts.show("Could not delete \(model.alias): \(error.localizedDescription)", kind: .error)
            }
        }
    }

    /// Debounced, local-only catalog sync across already-connected harnesses (never alters defaults or cloud providers).
    func scheduleHarnessSyncIfNeeded(reason: String) {
        guard settings.autoSyncHarnesses, settings.repoIsValid else { return }
        autoSyncTask?.cancel()
        let capturedRepo = settings.repoPath
        let capturedBaseURL = settings.rootURL.absoluteString
        autoSyncTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(900))
            guard let self, !Task.isCancelled else { return }
            guard await self.client.isLocalHost else { return }
            do {
                let res = try await BridgeRunner.syncClients(
                    repo: capturedRepo,
                    clients: nil,
                    baseURL: capturedBaseURL,
                    dryRun: false
                )
                if res.changedCount > 0 {
                    let targets = res.syncedClients.joined(separator: ", ")
                    self.log.appendSystem("auto-synced local catalog (\(reason)) -> \(targets)")
                }
                if !self.connect.clients.isEmpty {
                    self.connect.refresh(app: self)
                }
            } catch {
                self.log.appendSystem("auto-sync skipped (\(reason)): \(error.localizedDescription)")
            }
        }
    }
}
