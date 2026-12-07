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
    var diagnosticsInitialTab = "speed"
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

    func openDiagnostics(tab: String = "speed") {
        diagnosticsInitialTab = tab
        showDiagnostics = true
    }

    // Bridge data
    private(set) var bridgeInfo: BridgeInfo?
    private(set) var bridgeError: String?
    private(set) var presets: [StudioPreset] = []
    private(set) var draftScanTick: Int = 0
    private(set) var spawnedGuard: Double?
    private(set) var spawnedAt: Date?
    private(set) var endpointGeneration: Int = 0
    private var startAttemptID: Int = 0
    private var supervisedStartAttemptID: Int?
    private var startTask: Task<Void, Never>?
    private var stopTask: Task<Void, Never>?
    private var startWatchdog: Task<Void, Never>?
    private var autoSyncTask: Task<Void, Never>?
    private var localServerBasePath: String?
    private var started = false
    private var shutdownStarted = false

    init(settings: StudioSettings = StudioSettings()) {
        self.settings = settings
        let client = OMLXClient(baseURL: settings.rootURL, apiKey: settings.connectionAPIKey)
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
            onSpawn: { [weak self] pid, key in
                Task { @MainActor in await self?.handleSupervisorSpawn(pid, managedKey: key) }
            })
    }

    // MARK: Startup

    func startIfNeeded() {
        guard !started else { return }
        started = true
        updatePollMode()
        Task { await reloadBridgeInfo() }
        Task {
            let generation = endpointGeneration
            let env = await ShellEnvironment.shared.environment()
            if generation == endpointGeneration {
                adoptExistingLoopbackKey(basePath: localBasePath(environment: env))
                await client.configure(baseURL: settings.rootURL, apiKey: settings.connectionAPIKey)
            }
            telemetry.start()
        }
        if let f = telemetry.lastError, !f.isEmpty { log.appendSystem(f) }
    }

    func applyConnectionSettings() {
        endpointGeneration &+= 1
        let generation = endpointGeneration
        localServerBasePath = nil
        settings.port = StudioSettings.clampPort(settings.port)
        adoptExistingLoopbackKey(basePath: defaultLocalBasePath)
        let url = settings.rootURL
        let key = settings.connectionAPIKey
        startWatchdog?.cancel()
        speedCheck.cancel()
        playground.handleEndpointChange()
        telemetry.resetConnection()
        Task {
            guard generation == endpointGeneration else { return }
            await client.configure(baseURL: url, apiKey: key)
            guard generation == endpointGeneration else { return }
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

    func startServer(guardGB: Double? = nil, basePathOverride: String? = nil, modelDirOverride: String? = nil) {
        guard !phase.isStarting else { return }
        if telemetry.reachable {
            toasts.show("oMLX is already running on :\(String(settings.port)) — attached.", kind: .info)
            return
        }
        startAttemptID &+= 1
        let attemptID = startAttemptID
        let generation = endpointGeneration
        let guardValue = guardGB ?? settings.effectiveGuardGB
        telemetry.failure = nil
        telemetry.startingSince = Date()
        let caches = settings.ramScaledCacheSizes
        log.appendSystem("starting omlx serve (guard \(Int(guardValue)) GB · hot \(caches.hot) / ssd \(caches.ssd))")
        startTask?.cancel()
        let pendingStop = stopTask
        startTask = Task {
            await pendingStop?.value
            guard attemptID == startAttemptID, !Task.isCancelled else { return }
            if await !client.isLocalHost {
                let ep = await client.endpointHostPort
                guard attemptID == startAttemptID, !Task.isCancelled else { return }
                telemetry.startingSince = nil
                toasts.show("Cannot spawn a local server while connected to remote host \(ep).", kind: .warning)
                return
            }
            let targetPort = await client.endpointPort
            let env = await ShellEnvironment.shared.environment()
            guard attemptID == startAttemptID, generation == endpointGeneration, !Task.isCancelled else { return }
            guard let omlxBin = ServerSupervisor.resolveOMLXBinary(preferred: bridgeInfo?.omlxBin, environment: env) else {
                telemetry.startingSince = nil
                let msg = "oMLX binary not found. Run `alloy setup --no-download` to install it."
                telemetry.failure = (msg, nil)
                toasts.show(msg, kind: .error)
                return
            }
            let basePath = basePathOverride ?? localBasePath(environment: env)
            let cacheDir = (env["OMLX_CACHE_DIR"] ?? "\(basePath)/cache")
            let config = LaunchConfig(
                omlxBin: omlxBin,
                basePath: basePath,
                modelDir: modelDirOverride ?? modelsLibraryDir,
                cacheDir: cacheDir,
                host: "127.0.0.1",
                port: targetPort,
                guardGB: guardValue,
                hotCacheMaxSize: caches.hot,
                ssdCacheMaxSize: caches.ssd,
                environment: env
            )
            let managedKey = config.ensureLoopbackAdminAuthIfUnconfigured()
            if let managedKey {
                await useManagedLoopbackKey(managedKey)
            }
            guard attemptID == startAttemptID, generation == endpointGeneration, !Task.isCancelled else { return }
            localServerBasePath = config.basePath
            do {
                supervisedStartAttemptID = attemptID
                try await supervisor.start(config)
                guard attemptID == startAttemptID, !Task.isCancelled else { return }
                spawnedGuard = guardValue
                spawnedAt = Date()
                armStartWatchdog()
            } catch {
                guard attemptID == startAttemptID, !Task.isCancelled else { return }
                telemetry.startingSince = nil
                telemetry.failure = (error.localizedDescription, nil)
                toasts.show(error.localizedDescription, kind: .error)
            }
        }
    }

    private func armStartWatchdog() {
        startWatchdog?.cancel()
        let attemptID = startAttemptID
        let launchEndpointGen = endpointGeneration
        startWatchdog = Task { [weak self] in
            let deadline = Date().addingTimeInterval(120)
            while Date() < deadline {
                try? await Task.sleep(for: .seconds(1))
                guard let self, attemptID == self.startAttemptID, launchEndpointGen == self.endpointGeneration, !Task.isCancelled else { return }
                if self.telemetry.health?.isHealthy == true {
                    self.telemetry.startingSince = nil
                    // Prevent oMLX from silently routing an unknown model ID to another checkpoint
                    _ = try? await self.client.putGlobalSettings(["model_fallback": .bool(false)])
                    guard attemptID == self.startAttemptID, launchEndpointGen == self.endpointGeneration, !Task.isCancelled else { return }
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
            guard let self, attemptID == self.startAttemptID, launchEndpointGen == self.endpointGeneration, !Task.isCancelled else { return }
            if self.telemetry.health?.status.lowercased() == "loading" { return }
            self.telemetry.startingSince = nil
            self.telemetry.failure = ("No /health response after 120 s.\n" + self.log.tail(8), nil)
            if self.settings.showLogOnFailure { self.openDiagnostics(tab: "logs") }
        }
    }

    func stopServer() {
        startAttemptID &+= 1
        let attemptID = startAttemptID
        startTask?.cancel()
        startWatchdog?.cancel()
        telemetry.startingSince = nil
        // Let any in-flight spawn finish, then stop it before the next start can spawn.
        let pendingStart = startTask
        let pendingStop = stopTask
        stopTask = Task { [weak self] in
            await pendingStop?.value
            await pendingStart?.value
            guard let self else { return }
            let stoppingChild = await supervisor.childPID != nil
            if stoppingChild {
                log.appendSystem("stopping (SIGTERM)")
                await supervisor.stop()
            }
            telemetry.childPID = nil
            spawnedAt = nil
            guard attemptID == startAttemptID else { return }
            if stoppingChild {
                telemetry.failure = nil
            } else if let pid = telemetry.health?.pid {
                guard await client.isLocalHost else {
                    let ep = await client.endpointHostPort
                    guard attemptID == startAttemptID else { return }
                    toasts.show("Cannot signal remote host \(ep) — stop it on that machine.", kind: .warning)
                    return
                }
                let ep = await client.endpointHostPort
                guard attemptID == startAttemptID else { return }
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
        let attemptID = startAttemptID
        Task {
            let hasChild = await supervisor.childPID != nil
            guard attemptID == startAttemptID else { return }
            if hasChild {
                var newConfig: LaunchConfig?
                if let guardGB, var cfg = await supervisor.config {
                    cfg.guardGB = guardGB
                    newConfig = cfg
                }
                guard attemptID == startAttemptID else { return }
                if let newConfig { spawnedGuard = newConfig.guardGB }
                log.appendSystem("restarting omlx serve")
                telemetry.startingSince = Date()
                do {
                    try await supervisor.restart(with: newConfig)
                    guard attemptID == startAttemptID else { return }
                    armStartWatchdog()
                } catch {
                    guard attemptID == startAttemptID else { return }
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

    private func handleSupervisorSpawn(_ pid: Int32, managedKey: String?) async {
        let attemptID = startAttemptID
        let generation = endpointGeneration
        guard supervisedStartAttemptID == attemptID,
              await supervisor.childPID == pid,
              startAttemptID == attemptID, generation == endpointGeneration else { return }
        if let managedKey { await useManagedLoopbackKey(managedKey) }
        guard startAttemptID == attemptID, generation == endpointGeneration else { return }
        telemetry.childPID = pid
    }

    private func handleSupervisorExit(_ exit: SupervisorExit) {
        switch exit {
        case .stopped:
            if shutdownStarted { telemetry.childPID = nil }
            log.appendSystem("oMLX stopped")
        case .restarting:
            guard supervisedStartAttemptID == startAttemptID else { return }
            telemetry.childPID = nil
            log.appendSystem("oMLX exited for restart — respawning")
        case .unexpected(let code):
            guard supervisedStartAttemptID == startAttemptID else { return }
            telemetry.childPID = nil
            telemetry.startingSince = nil
            startWatchdog?.cancel()
            spawnedAt = nil
            let tail = log.tail(6)
            telemetry.failure = ("oMLX exited with status \(code).\n\(tail)", code)
            toasts.show("oMLX exited (status \(code))", kind: .error, actionTitle: "Open Diagnostics", duration: .seconds(8)) { [weak self] in
                self?.openDiagnostics(tab: "logs")
            }
            if settings.showLogOnFailure { openDiagnostics(tab: "logs") }
        }
    }

    var needsAsyncShutdown: Bool { playground.hasActiveCLIRun || telemetry.childPID != nil || startTask != nil }

    private func beginShutdown() -> Bool {
        guard !shutdownStarted else { return false }
        shutdownStarted = true
        startTask?.cancel()
        startWatchdog?.cancel()
        return true
    }

    func shutdownAsync(timeout: Duration) async {
        guard beginShutdown() else { return }
        let (completion, signal) = AsyncStream<Bool>.makeStream()
        Task {
            async let harness: Void = playground.stopAndWait()
            async let templateWorker: Void = worker.shutdown()
            await startTask?.value
            await supervisor.stop(timeout: 2.5)
            _ = await (harness, templateWorker)
            signal.yield(true)
        }
        let timer = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            signal.yield(false)
        }
        for await finished in completion {
            if !finished, let pid = telemetry.childPID {
                // Escalate to SIGKILL if the 2.5s SIGTERM window timed out before AppKit exits.
                kill(pid, SIGKILL)
            }
            break
        }
        timer.cancel()
        signal.finish()
    }

    /// Called from `applicationWillTerminate`.
    func shutdown() {
        guard beginShutdown() else { return }
        playground.stop()
        let pid = telemetry.childPID
        if let pid { ServerSupervisor.terminateSync(pid: pid) }
        Task {
            await supervisor.stop()
            await worker.shutdown()
        }
    }

    // MARK: Model actions

    func unloadAndWait(_ id: String, generation: Int) async throws {
        try await waitForModelUnloaded(id, generation: generation, issueUnload: true)
    }

    func waitForModelUnloaded(_ id: String, generation: Int, issueUnload: Bool = false) async throws {
        guard generation == endpointGeneration else { throw CancellationError() }
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(15)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { @Sendable [self, client] in
                if issueUnload {
                    try await client.unload(id)
                }
                while await endpointGeneration == generation {
                    let models = try await client.models()
                    guard await endpointGeneration == generation else { throw CancellationError() }
                    let model = models.first(where: { $0.id == id })
                    if model == nil || (model?.loaded == false && model?.isLoading == false) { return }
                    try await Task.sleep(for: .milliseconds(350))
                }
                throw CancellationError()
            }
            group.addTask { @Sendable [self] in
                // Cancel an in-flight unload/models request if the deadline or connection changes.
                while await endpointGeneration == generation {
                    guard clock.now < deadline else {
                        throw OMLXError.invalidResponse("\(ModelAliases.alias(for: id)) did not finish unloading within 15 seconds.")
                    }
                    try await clock.sleep(until: min(deadline, clock.now + .milliseconds(350)))
                }
                throw CancellationError()
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
    }

    private var defaultLocalBasePath: String {
        localBasePath(environment: ProcessInfo.processInfo.environment)
    }

    private func localBasePath(environment: [String: String]) -> String {
        if let raw = environment["OMLX_BASE_PATH"],
           !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (raw as NSString).expandingTildeInPath
        }
        return "\(NSHomeDirectory())/.omlx"
    }

    private var canUseManagedLoopbackKey: Bool {
        let key = settings.apiKey ?? ""
        return LaunchConfig.isLoopbackHost(settings.host)
            && (key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || key.hasPrefix(LaunchConfig.alloyKeyPrefix))
    }

    private func adoptExistingLoopbackKey(basePath: String) {
        guard (settings.apiKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let key = LaunchConfig.readAlloyManagedAPIKey(basePath: basePath, host: settings.host) else { return }
        settings.apiKey = key
    }

    private func useManagedLoopbackKey(_ key: String) async {
        guard canUseManagedLoopbackKey, settings.apiKey != key else { return }
        settings.apiKey = key
        telemetry.resetConnection()
        await client.configure(baseURL: settings.rootURL, apiKey: key)
    }

    var canEnableLoopbackAdminAuth: Bool {
        canUseManagedLoopbackKey && LaunchConfig.canEnableLoopbackAdminAuth(
            basePath: localServerBasePath ?? defaultLocalBasePath,
            host: settings.host,
            environment: ProcessInfo.processInfo.environment
        )
    }

    func enableLoopbackAdminAuthAndRestart() async {
        guard canUseManagedLoopbackKey else { return }
        let generation = endpointGeneration
        let host = settings.host
        let env = await ShellEnvironment.shared.environment()
        guard generation == endpointGeneration else { return }

        let connectedPID: Int32?
        let resolvedBasePath: String
        let resolvedModelDir: String?
        if let childPID = telemetry.childPID {
            connectedPID = childPID
            let cfg = await supervisor.config
            guard generation == endpointGeneration else { return }
            resolvedBasePath = cfg?.basePath ?? localBasePath(environment: env)
            resolvedModelDir = cfg?.modelDir
        } else {
            connectedPID = (try? await client.health())?.pid
            guard generation == endpointGeneration else { return }
            guard let pid = connectedPID,
                  let argv = await Task.detached(operation: { ServerSupervisor.processArguments(pid: pid) }).value else {
                guard generation == endpointGeneration else { return }
                toasts.show("Couldn't inspect the running oMLX process. Enter an API key in Settings (⌘,) or restart oMLX manually.", kind: .warning, duration: .seconds(5))
                return
            }
            guard generation == endpointGeneration else { return }
            resolvedBasePath = ServerSupervisor.parseFlagPath("--base-path", from: argv) ?? localBasePath(environment: env)
            resolvedModelDir = ServerSupervisor.parseFlagPath("--model-dir", from: argv)
        }

        guard let key = LaunchConfig.ensureLoopbackAdminAuthIfUnconfigured(
            basePath: resolvedBasePath, host: host, environment: env
        ) else {
            toasts.show("Couldn't configure a local API key. Check oMLX settings or enter your API key in Settings (⌘,).",
                        kind: .warning, duration: .seconds(5))
            return
        }
        localServerBasePath = resolvedBasePath
        await useManagedLoopbackKey(key)
        guard generation == endpointGeneration else { return }
        await telemetry.refreshNow()
        guard generation == endpointGeneration else { return }
        // A server still running with the legacy bypass accepts any bearer token.
        if telemetry.hasLoadedModels && telemetry.modelsError == nil,
           await localAdminRequiresKey(baseURL: settings.rootURL) {
            guard generation == endpointGeneration else { return }
            toasts.show("Authenticated with the local oMLX API key", kind: .success)
            return
        }
        guard generation == endpointGeneration else { return }

        if telemetry.childPID != nil {
            restartServer()
        } else {
            let brewPID = await Task.detached { ServerSupervisor.homebrewOMLXServicePID() }.value
            guard generation == endpointGeneration else { return }
            if let connectedPID, let brewPID, connectedPID == brewPID {
                _ = await Task.detached { ServerSupervisor.restartHomebrewOMLXService() }.value
                guard generation == endpointGeneration else { return }
            } else if let connectedPID {
                let stopped = await supervisor.stopExternal(pid: connectedPID)
                guard generation == endpointGeneration, stopped else { return }
                await telemetry.refreshNow()
                guard generation == endpointGeneration, !telemetry.reachable else { return }
                startServer(basePathOverride: resolvedBasePath, modelDirOverride: resolvedModelDir)
            }
        }

        // Wait up to 12 seconds for restarted oMLX to answer /admin/api/models cleanly
        for _ in 0..<24 {
            try? await Task.sleep(for: .milliseconds(500))
            guard generation == endpointGeneration else { return }
            await telemetry.refreshNow()
            guard generation == endpointGeneration else { return }
            if telemetry.hasLoadedModels && telemetry.modelsError == nil {
                toasts.show("Authenticated with the local oMLX API key", kind: .success)
                return
            }
        }
    }

    private func localAdminRequiresKey(baseURL: URL) async -> Bool {
        let unauthenticated = OMLXClient(baseURL: baseURL)
        do {
            _ = try await unauthenticated.models()
            return false
        } catch {
            return (error as? OMLXError)?.status == 401
        }
    }

    func load(_ id: String) {
        loadModel(id)
    }

    func trustRemoteCodeAndLoad(_ id: String) {
        guard !telemetry.busyModels.contains(id) else { return }
        let generation = endpointGeneration
        telemetry.busyModels.insert(id)
        telemetry.loadErrors[id] = nil
        Task {
            defer {
                if generation == endpointGeneration { telemetry.busyModels.remove(id) }
            }
            guard generation == endpointGeneration else { return }
            do {
                _ = try await client.putSettings(id, patch: ModelSettingsPatch(["trust_remote_code": .bool(true)]))
                guard generation == endpointGeneration else { return }
                try await client.load(id)
                guard generation == endpointGeneration else { return }
                toasts.show("Enabled Trust Remote Code & loaded \(ModelAliases.alias(for: id))", kind: .success, duration: .seconds(3))
            } catch {
                guard generation == endpointGeneration else { return }
                var message = error.localizedDescription
                if (error as? OMLXError)?.status == 507 {
                    message = "Refused: \(message). Enable PLE SSD Offload in Model Settings or raise the Memory Limit."
                }
                telemetry.loadErrors[id] = message
            }
            await telemetry.refreshNow()
        }
    }

    private func loadModel(_ id: String, onLoaded: (@MainActor () -> Void)? = nil) {
        guard !telemetry.busyModels.contains(id) else { return }
        let generation = endpointGeneration
        telemetry.busyModels.insert(id)
        telemetry.loadErrors[id] = nil
        Task {
            defer {
                if generation == endpointGeneration { telemetry.busyModels.remove(id) }
            }
            guard generation == endpointGeneration else { return }
            let loaded: Bool
            do {
                try await client.load(id)
                guard generation == endpointGeneration else { return }
                loaded = true
                toasts.show("Loaded \(ModelAliases.alias(for: id))", kind: .success, duration: .seconds(2.5))
            } catch {
                guard generation == endpointGeneration else { return }
                loaded = false
                var message = error.localizedDescription
                if (error as? OMLXError)?.status == 507 {
                    message = "Refused: \(message). Enable PLE SSD Offload in Model Settings or raise the Memory Limit."
                }
                telemetry.loadErrors[id] = message
            }
            if let onLoaded {
                await telemetry.refreshModels()
                if loaded, generation == endpointGeneration { onLoaded() }
            } else {
                await telemetry.refreshNow()
            }
        }
    }

    func unload(_ id: String) {
        guard !telemetry.busyModels.contains(id) else { return }
        let generation = endpointGeneration
        telemetry.busyModels.insert(id)
        Task {
            defer {
                if generation == endpointGeneration { telemetry.busyModels.remove(id) }
            }
            guard generation == endpointGeneration else { return }
            do {
                let resp = try await client.unload(id)
                guard generation == endpointGeneration else { return }
                if resp["status"]?.string == "unloading" {
                    toasts.show(resp["message"]?.string ?? "Unloading after active requests abort", kind: .info)
                }
            } catch {
                guard generation == endpointGeneration else { return }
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

    func loadAndRunSpeedCheck(model: String? = nil) {
        guard let id = model ?? effectiveSelectedModelID else {
            toasts.show("No model selected", kind: .warning)
            return
        }
        guard !speedCheck.isRunning, !telemetry.busyModels.contains(id) else { return }
        if telemetry.model(id)?.loaded == true {
            runSpeedCheck(model: id)
        } else {
            loadModel(id) { self.runSpeedCheck(model: id) }
        }
    }

    func runSpeedCheck(model: String? = nil, preset: String? = nil, diff: [String: [JSONValue]] = [:], summary: String? = nil) {
        guard let id = model ?? effectiveSelectedModelID else {
            toasts.show("No model selected", kind: .warning)
            return
        }
        guard telemetry.model(id)?.loaded == true else {
            toasts.show("Load \(ModelAliases.alias(for: id)) first before running a Speed Check.", kind: .warning)
            return
        }
        openDiagnostics()
        let generation = endpointGeneration
        Task {
            guard generation == endpointGeneration,
                  let result = await speedCheck.run(client: client, telemetry: telemetry, model: id),
                  generation == endpointGeneration else { return }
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
