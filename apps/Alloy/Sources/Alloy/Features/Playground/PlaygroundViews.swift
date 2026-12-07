import AppKit
import SwiftUI

// MARK: - Canonical Chat Model (Direct oMLX API + Isolated In-Chat CLI Harnesses)

struct ChatEntry: Identifiable, Equatable {
    let id = UUID()
    var role: String
    var modelID: String?
    var harness: ChatHarness = .direct
    var workingDirectoryLabel: String?
    var content: String
    var reasoning: String = ""
    var toolCalls: [ChatToolCall] = []
    var harnessTools: [HarnessToolEvent] = []
    var ttft: Double?
    var decodeTPS: Double?
    var elapsed: Double?
    var completionTokens: Int = 0
    var promptTokens: Int = 0
    var cachedTokens: Int = 0
    var endpoint: ChatEndpoint = .chat
    var validation: Validation?
    var reasoningSeconds: Double?
    var diagnostics: [String] = []
    var stderrTail: String = ""
    var exitCode: Int32?
    var isStreaming = false
    var error: String?
}

private struct SendSnapshot {
    let prompt: String
    let model: ModelEntry
    let harness: ChatHarness
    let workingDirectory: String?
    let endpoint: ChatEndpoint
    let thinking: ThinkingChoice
    let tools: [ToolSpec]
    let overrides: SamplingOverrides
    let rawKwargs: String
}

@Observable
final class PlaygroundModel {
    var entries: [ChatEntry] = []
    var draftText = ""
    var selectedHarness: ChatHarness = .direct
    var harnessWorkingDirectory: String?
    var endpoint: ChatEndpoint = .chat
    var thinking: ThinkingChoice = .effort("high")
    var useSampleTools = false
    var overrides = SamplingOverrides()
    var rawKwargsText = ""
    var lastRawRequest = ""

    private(set) var installedHarnesses: [ChatHarness: String] = [:]
    private(set) var hasProbedHarnesses = false
    private(set) var isStreaming = false
    private(set) var isPreflighting = false
    private(set) var isStopping = false
    private(set) var isLoadingModel = false
    private(set) var loadingModelAlias: String?
    private(set) var composerError: String?
    private(set) var liveTTFT: Double?
    private(set) var liveTPS: Double?

    private var activeTask: Task<Void, Never>?
    private var stopWaitTask: Task<Void, Never>?
    private var requestGeneration: UInt64 = 0
    private var pendingColdLoadPrompt: String?
    private var lastSnapshot: SendSnapshot?
    private var lastPreset: TestPreset?

    fileprivate let comparison = HarnessCompareModel()
    private var activeHarnessSession: HarnessSessionHandle?

    var activeSessionTurnCount: Int { activeHarnessSession?.turnCount ?? 0 }
    private var chatCLIRunning = false
    var hasActiveCLIRun: Bool { chatCLIRunning || isStopping || comparison.hasActiveCLIRun }
    fileprivate var chatBusy: Bool { isStreaming || isStopping || isLoadingModel || isPreflighting }

    fileprivate func visibleSessionTurns(app: AppModel) -> Int {
        guard let id = app.selectedModel?.id,
              activeHarnessSession?.matches(harness: selectedHarness, modelID: id, workingDirectory: harnessWorkingDirectory,
                                            endpointGeneration: app.endpointGeneration) == true else { return 0 }
        return activeSessionTurnCount
    }

    fileprivate func resetHarnessSession() {
        activeHarnessSession?.cleanup()
        activeHarnessSession = nil
    }

    func stopAndWait() async {
        let chat = activeTask
        let compare = comparison.task
        stop()
        await chat?.value
        await stopWaitTask?.value
        await compare?.value
        resetHarnessSession()
    }

    var harnessWorkspaceLabel: String {
        guard let dir = harnessWorkingDirectory, !dir.isEmpty else { return "Scratch" }
        return URL(fileURLWithPath: dir).lastPathComponent
    }

    func probeHarnessesIfNeeded() {
        guard !hasProbedHarnesses else { return }
        hasProbedHarnesses = true
        Task { await refreshInstalledHarnesses() }
    }

    func refreshInstalledHarnesses() async {
        var found: [ChatHarness: String] = [:]
        for h in ChatHarness.allCases where h.isCLI {
            if let path = await HarnessRunner.resolveExecutable(for: h) {
                found[h] = path
            }
        }
        installedHarnesses = found
    }

    func chooseWorkspaceFolder() {
        if let folder = Self.pickWorkspace(current: harnessWorkingDirectory) { harnessWorkingDirectory = folder }
    }

    fileprivate static func pickWorkspace(current: String?) -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Use Folder"
        panel.message = "Select a read-only workspace folder for in-chat harness tests."
        if let current, !current.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: current)
        }
        return panel.runModal() == .OK ? panel.url?.path : nil
    }

    func handleEndpointChange() {
        stop()
        entries.removeAll()
        lastRawRequest = ""
        lastSnapshot = nil
        lastPreset = nil
        composerError = nil
    }

    func newChat(app: AppModel? = nil) {
        let previous = entries
        let prevSnapshot = lastSnapshot
        let startGen = app?.endpointGeneration
        let preservedSession: HarnessSessionHandle? = (!chatCLIRunning && !isStopping) ? activeHarnessSession : nil
        if preservedSession != nil { activeHarnessSession = nil }
        stop()
        entries.removeAll()
        lastRawRequest = ""
        lastSnapshot = nil
        lastPreset = nil
        composerError = nil
        if !previous.isEmpty, let app {
            app.toasts.show("Started new chat", kind: .info, actionTitle: "Undo", duration: .seconds(6)) { [weak self, weak app] in
                guard let self, self.entries.isEmpty, !self.chatBusy,
                      startGen == nil || app?.endpointGeneration == startGen else { return }
                self.entries = previous.map { var e = $0; e.isStreaming = false; return e }
                self.lastSnapshot = prevSnapshot
                if let preservedSession { self.activeHarnessSession = preservedSession }
            }
        }
    }

    func stop() {
        comparison.stop()
        if isStopping && stopWaitTask != nil { return }
        let wasPendingPrompt = isLoadingModel || isPreflighting
        let pendingPrompt = pendingColdLoadPrompt
        pendingColdLoadPrompt = nil

        requestGeneration &+= 1
        let runningTask = activeTask
        activeTask = nil

        let streamingEntry = entries.last(where: \.isStreaming)
        let cancelledEntryID = streamingEntry?.id
        runningTask?.cancel()

        isPreflighting = false
        isLoadingModel = false
        loadingModelAlias = nil
        if wasPendingPrompt, let pendingPrompt, draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            draftText = pendingPrompt
        }

        if chatCLIRunning, let runningTask {
            isStopping = true
            let cancelledSession = activeHarnessSession
            activeHarnessSession = nil
            stopWaitTask = Task { [weak self] in
                await runningTask.value
                cancelledSession?.cleanup()
                guard let self else { return }
                self.isStopping = false
                self.isStreaming = false
                self.stopWaitTask = nil
                if let cancelledEntryID, let idx = self.entries.firstIndex(where: { $0.id == cancelledEntryID }) {
                    self.entries[idx].isStreaming = false
                }
            }
        } else {
            resetHarnessSession()
            isStreaming = false
            isStopping = false
            if let cancelledEntryID, let idx = entries.firstIndex(where: { $0.id == cancelledEntryID }) {
                entries[idx].isStreaming = false
            }
        }
    }

    func send(app: AppModel) {
        let prompt = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, !chatBusy, !comparison.isRunning else { return }
        guard let targetModel = app.selectedModel else {
            composerError = "Select a model in the sidebar first."
            return
        }
        composerError = nil

        let snapshot = SendSnapshot(
            prompt: prompt,
            model: targetModel,
            harness: selectedHarness,
            workingDirectory: selectedHarness.isCLI ? harnessWorkingDirectory : nil,
            endpoint: endpoint,
            thinking: thinking,
            tools: useSampleTools ? TestPresets.sampleTools : [],
            overrides: overrides,
            rawKwargs: rawKwargsText
        )

        draftText = ""
        lastPreset = nil
        dispatch(snapshot: snapshot, app: app, replacingEntryID: nil)
    }

    func rerunLast(app: AppModel) {
        guard !chatBusy, !comparison.isRunning else { return }
        if let preset = lastPreset {
            runPreset(preset, app: app)
            return
        }
        guard let snapshot = lastSnapshot else { return }
        // Refresh loaded status for the originally pinned model if still present in telemetry
        let currentModel = app.telemetry.model(snapshot.model.id) ?? snapshot.model
        let refreshed = SendSnapshot(
            prompt: snapshot.prompt,
            model: currentModel,
            harness: snapshot.harness,
            workingDirectory: snapshot.workingDirectory,
            endpoint: snapshot.endpoint,
            thinking: snapshot.thinking,
            tools: snapshot.tools,
            overrides: snapshot.overrides,
            rawKwargs: snapshot.rawKwargs
        )
        var replaceID = entries.last?.role == "assistant" ? entries.last?.id : nil
        var appendUser = replaceID == nil && entries.last?.role != "user"
        if refreshed.harness.isCLI {
            let turns = activeHarnessSession?.turnCount ?? 0
            if turns <= 1 {
                // Turn 0 (failed) or turn 1: reset isolated session so retry replays turn 1 cleanly from scratch.
                resetHarnessSession()
            } else {
                // Multi-turn CLI session: expose retry as a visible follow-up turn so transcript matches real session state.
                replaceID = nil
                appendUser = true
            }
        }
        dispatch(snapshot: refreshed, app: app, replacingEntryID: replaceID, appendUserTurn: appendUser)
    }

    /// Runs a built-in Direct API preset without mutating the user's manual composer settings.
    func runPreset(_ preset: TestPreset, app: AppModel) {
        guard !chatBusy, !comparison.isRunning else { return }
        guard let targetModel = app.selectedModel else {
            app.toasts.show("Select a model in the sidebar first.", kind: .warning)
            return
        }
        let previous = entries
        let prevSnapshot = lastSnapshot
        let startGen = app.endpointGeneration
        let preservedSession: HarnessSessionHandle? = (!chatCLIRunning && !isStopping) ? activeHarnessSession : nil
        if preservedSession != nil { activeHarnessSession = nil }
        stop()
        entries.removeAll()
        lastPreset = preset
        composerError = nil
        if !previous.isEmpty {
            app.toasts.show("Running sample check", kind: .info, actionTitle: "Restore chat", duration: .seconds(6)) { [weak self, weak app] in
                guard let self, app?.endpointGeneration == startGen else { return }
                self.stop()
                self.entries = previous.map { var e = $0; e.isStreaming = false; return e }
                self.lastSnapshot = prevSnapshot
                self.lastPreset = nil
                if let preservedSession { self.activeHarnessSession = preservedSession }
            }
        }

        let turns = preset.initialTurns()
        for t in turns where t.role == "user" {
            entries.append(ChatEntry(role: "user", content: t.content, endpoint: preset.endpoint))
        }
        streamDirectResponse(
            app: app,
            pinnedModel: targetModel.id,
            endpoint: preset.endpoint,
            thinking: preset.thinking,
            tools: preset.tools,
            preset: preset,
            initialTurns: turns
        )
    }

    // MARK: - Unified Preflight + Cold-Load Gate (Direct & CLI Harnesses)

    private func dispatch(snapshot: SendSnapshot, app: AppModel, replacingEntryID: UUID?, appendUserTurn: Bool = true) {
        let endpointGen = app.endpointGeneration
        let targetID = snapshot.model.id
        if let session = activeHarnessSession,
           !session.matches(harness: snapshot.harness, modelID: targetID, workingDirectory: snapshot.workingDirectory,
                            endpointGeneration: endpointGen) {
            resetHarnessSession()
        }
        let wsLabel = snapshot.workingDirectory.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "Scratch"

        func launchLoaded(resolvedExecutable: String?) {
            lastSnapshot = snapshot
            if appendUserTurn {
                entries.append(ChatEntry(
                    role: "user",
                    harness: snapshot.harness,
                    workingDirectoryLabel: snapshot.harness.isCLI ? wsLabel : nil,
                    content: snapshot.prompt,
                    endpoint: snapshot.endpoint
                ))
            }
            if snapshot.harness.isCLI, let exe = resolvedExecutable {
                runCLIHarness(
                    app: app,
                    snapshot: snapshot,
                    executable: exe,
                    workspaceLabel: wsLabel,
                    endpointGen: endpointGen,
                    replacingEntryID: replacingEntryID
                )
            } else {
                streamDirectResponse(
                    app: app,
                    pinnedModel: targetID,
                    endpoint: snapshot.endpoint,
                    thinking: snapshot.thinking,
                    tools: snapshot.tools,
                    preset: nil,
                    samplingOverrides: snapshot.overrides,
                    rawKwargs: snapshot.rawKwargs,
                    replacingEntryID: replacingEntryID
                )
            }
        }

        // Preflight CLI binary before cold-loading a 30+ GiB model!
        if snapshot.harness.isCLI {
            requestGeneration &+= 1
            let gen = requestGeneration
            isPreflighting = true
            pendingColdLoadPrompt = snapshot.prompt
            activeTask = Task {
                defer {
                    if requestGeneration == gen { isPreflighting = false }
                }
                let exe: String?
                if let cached = installedHarnesses[snapshot.harness] {
                    exe = cached
                } else {
                    exe = await HarnessRunner.resolveExecutable(for: snapshot.harness)
                    if let exe { installedHarnesses[snapshot.harness] = exe }
                }
                guard !Task.isCancelled, requestGeneration == gen, app.endpointGeneration == endpointGen else { return }
                isPreflighting = false
                guard let exe else {
                    pendingColdLoadPrompt = nil
                    if draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        draftText = snapshot.prompt
                    }
                    let hint = snapshot.harness.installHint.map { " Install: \($0)" } ?? ""
                    composerError = "\(snapshot.harness.label) CLI is not installed.\(hint)"
                    return
                }
                if let dir = snapshot.workingDirectory, !FileManager.default.fileExists(atPath: dir) {
                    pendingColdLoadPrompt = nil
                    if draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        draftText = snapshot.prompt
                    }
                    composerError = "Selected workspace folder no longer exists: \(dir)"
                    return
                }
                if !snapshot.model.loaded {
                    await performColdLoadAndLaunch(snapshot: snapshot, app: app, gen: gen, endpointGen: endpointGen) {
                        launchLoaded(resolvedExecutable: exe)
                    }
                } else {
                    pendingColdLoadPrompt = nil
                    launchLoaded(resolvedExecutable: exe)
                }
            }
            return
        }

        if !snapshot.model.loaded {
            requestGeneration &+= 1
            let gen = requestGeneration
            pendingColdLoadPrompt = snapshot.prompt
            activeTask = Task {
                await performColdLoadAndLaunch(snapshot: snapshot, app: app, gen: gen, endpointGen: endpointGen) {
                    launchLoaded(resolvedExecutable: nil)
                }
            }
            return
        }

        launchLoaded(resolvedExecutable: nil)
    }

    private func performColdLoadAndLaunch(
        snapshot: SendSnapshot,
        app: AppModel,
        gen: UInt64,
        endpointGen: Int,
        onReady: () -> Void
    ) async {
        isLoadingModel = true
        loadingModelAlias = snapshot.model.alias
        defer {
            if requestGeneration == gen {
                isLoadingModel = false
                loadingModelAlias = nil
                pendingColdLoadPrompt = nil
            }
        }
        do {
            _ = try await app.client.load(snapshot.model.id)
            await app.telemetry.refreshModels()
            guard !Task.isCancelled, requestGeneration == gen, app.endpointGeneration == endpointGen else { return }
            // P0 fix: clear loading state BEFORE handing off to streaming (which increments requestGeneration)!
            isLoadingModel = false
            loadingModelAlias = nil
            pendingColdLoadPrompt = nil
            onReady()
        } catch {
            guard !Task.isCancelled, requestGeneration == gen, app.endpointGeneration == endpointGen else { return }
            if draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                draftText = snapshot.prompt
            }
            composerError = "Could not load \(snapshot.model.alias): \(error.localizedDescription)"
        }
    }

    // MARK: - In-Chat CLI Harness Execution

    private func runCLIHarness(
        app: AppModel,
        snapshot: SendSnapshot,
        executable: String,
        workspaceLabel: String,
        endpointGen: Int,
        replacingEntryID: UUID?
    ) {
        requestGeneration &+= 1
        let gen = requestGeneration
        isStreaming = true
        chatCLIRunning = true
        liveTTFT = nil
        liveTPS = nil

        let session = activeHarnessSession ?? HarnessSessionHandle(
            harness: snapshot.harness, modelID: snapshot.model.id,
            workingDirectory: snapshot.workingDirectory, endpointGeneration: endpointGen
        )
        activeHarnessSession = session

        let replyEntry = ChatEntry(
            role: "assistant",
            modelID: snapshot.model.id,
            harness: snapshot.harness,
            workingDirectoryLabel: workspaceLabel,
            content: "",
            isStreaming: true
        )
        let entryID = replyEntry.id
        if let oldID = replacingEntryID, let oldIdx = entries.firstIndex(where: { $0.id == oldID }) {
            entries[oldIdx] = replyEntry
        } else {
            entries.append(replyEntry)
        }

        let baseURL = app.settings.rootURL
        let apiKey = app.settings.connectionAPIKey

        activeTask = Task { [weak self] in
            defer {
                self?.chatCLIRunning = false
                if let self, self.requestGeneration == gen {
                    self.isStreaming = false
                    self.isStopping = false
                }
            }
            let baseEnv = await ShellEnvironment.shared.environment()
            guard let self, !Task.isCancelled, self.requestGeneration == gen, app.endpointGeneration == endpointGen else { return }
            do {
                let plan = try HarnessLaunchPlan.playground(
                    harness: snapshot.harness, executable: executable, model: snapshot.model, baseURL: baseURL,
                    apiKey: apiKey, prompt: snapshot.prompt, workingDirectory: snapshot.workingDirectory,
                    thinking: snapshot.thinking, baseEnvironment: baseEnv, session: session.nextConfig()
                )
                self.lastRawRequest = ([plan.executable] + plan.arguments).joined(separator: " ")
                let finalSnap = await HarnessRunner.run(plan: plan) { [weak self] snap in
                    await MainActor.run {
                        self?.applyHarnessSnapshot(snap, entryID: entryID, generation: gen)
                    }
                }
                if !Task.isCancelled, self.requestGeneration == gen, app.endpointGeneration == endpointGen {
                    if finalSnap.terminalError == nil, (finalSnap.exitCode ?? 0) == 0 {
                        self.withMutation(keyPath: \.activeHarnessSession) {
                            session.recordCompletedTurn(snapshotSessionID: finalSnap.sessionID)
                        }
                    } else if session.turnCount == 0, self.activeHarnessSession === session {
                        // Discard failed first-turn session state so Claude never strands a reused --session-id.
                        self.resetHarnessSession()
                    }
                }
                self.applyHarnessSnapshot(finalSnap, entryID: entryID, generation: gen)
            } catch {
                guard self.requestGeneration == gen, let idx = self.entries.firstIndex(where: { $0.id == entryID }) else { return }
                self.entries[idx].isStreaming = false
                self.entries[idx].error = error.localizedDescription
            }
        }
    }

    private func applyHarnessSnapshot(_ snap: HarnessRunSnapshot, entryID: UUID, generation gen: UInt64) {
        guard requestGeneration == gen, let idx = entries.firstIndex(where: { $0.id == entryID }) else { return }
        var e = entries[idx]
        e.content = snap.content
        e.reasoning = snap.reasoning
        e.harnessTools = snap.toolCalls
        e.ttft = snap.firstOutput
        e.elapsed = snap.elapsed
        e.completionTokens = snap.usage?.completionTokens ?? e.completionTokens
        e.promptTokens = snap.usage?.promptTokens ?? e.promptTokens
        e.cachedTokens = snap.usage?.cachedTokens ?? e.cachedTokens
        e.diagnostics = snap.diagnostics
        e.stderrTail = snap.stderrTail
        e.exitCode = snap.exitCode
        e.error = snap.terminalError
        e.isStreaming = !snap.finished
        entries[idx] = e
    }

    // MARK: - Direct oMLX Streaming

    private func streamDirectResponse(
        app: AppModel,
        pinnedModel model: String,
        endpoint: ChatEndpoint,
        thinking: ThinkingChoice,
        tools: [ToolSpec],
        preset: TestPreset?,
        initialTurns: [ChatTurn]? = nil,
        samplingOverrides: SamplingOverrides? = nil,
        rawKwargs: String? = nil,
        replacingEntryID: UUID? = nil
    ) {
        requestGeneration &+= 1
        let gen = requestGeneration
        let endpointGen = app.endpointGeneration
        isStreaming = true
        liveTTFT = nil
        liveTPS = nil

        // Keep isolated CLI harness runs out of Direct multi-turn API history
        let sourceEntries = (replacingEntryID.map { id in entries.filter { $0.id != id } } ?? entries)
            .filter { $0.harness == .direct }
        let turns: [ChatTurn] = initialTurns ?? sourceEntries.map { e in
            ChatTurn(role: e.role, content: e.content, reasoning: e.reasoning.isEmpty ? nil : e.reasoning, toolCalls: e.toolCalls)
        }

        let kwargsSource = rawKwargs ?? rawKwargsText
        var extraKwargs: [String: JSONValue]?
        if !kwargsSource.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let parsed = try? JSONValue.parse(kwargsSource), let obj = parsed.object {
            extraKwargs = obj
        }

        var reqSampling = samplingOverrides ?? overrides
        if let presetMax = preset?.maxTokens, reqSampling.maxTokens == nil {
            reqSampling.maxTokens = presetMax
        }

        let spec = ChatSpec(endpoint: endpoint, model: model, turns: turns, tools: tools,
                            thinking: thinking, sampling: reqSampling, chatTemplateKwargs: extraKwargs)
        lastRawRequest = spec.body.prettyString

        let replyEntry = ChatEntry(role: "assistant", modelID: model, harness: .direct, content: "", endpoint: endpoint, isStreaming: true)
        var activeEntryID = replyEntry.id
        var replaced = false
        if replacingEntryID == nil {
            entries.append(replyEntry)
        }

        func updateEntry(_ id: UUID, _ mutate: (inout ChatEntry) -> Void) {
            guard requestGeneration == gen, let idx = entries.firstIndex(where: { $0.id == id }) else { return }
            mutate(&entries[idx])
        }

        func ensureReplyInserted() {
            guard requestGeneration == gen, !replaced, let oldID = replacingEntryID else { return }
            replaced = true
            if let oldIdx = entries.firstIndex(where: { $0.id == oldID }) {
                entries[oldIdx] = replyEntry
            } else {
                entries.append(replyEntry)
            }
        }

        activeTask = Task {
            defer {
                if requestGeneration == gen { isStreaming = false }
            }
            var reasoningStart: Date?
            var reasoningEnd: Date?
            do {
                let res1 = try await ChatRunner.run(client: app.client, spec: spec) { delta, timing in
                    guard requestGeneration == gen else { return }
                    ensureReplyInserted()
                    liveTTFT = timing.ttft
                    liveTPS = timing.rollingTPS
                    switch delta {
                    case .reasoning(let s):
                        if reasoningStart == nil { reasoningStart = Date() }
                        updateEntry(activeEntryID) { $0.reasoning += s }
                    case .content(let s):
                        if reasoningStart != nil && reasoningEnd == nil { reasoningEnd = Date() }
                        updateEntry(activeEntryID) { $0.content += s }
                    default: break
                    }
                }
                guard requestGeneration == gen, app.endpointGeneration == endpointGen else { return }
                ensureReplyInserted()
                let out1 = res1.outcome
                updateEntry(activeEntryID) { e in
                    e.isStreaming = false
                    e.ttft = res1.ttft
                    e.decodeTPS = res1.decodeTPS
                    e.completionTokens = out1.usage?.completionTokens ?? 0
                    e.promptTokens = out1.usage?.promptTokens ?? 0
                    e.cachedTokens = out1.usage?.cachedTokens ?? 0
                    e.toolCalls = out1.toolCalls
                    if let rs = reasoningStart {
                        e.reasoningSeconds = (reasoningEnd ?? Date()).timeIntervalSince(rs)
                    }
                }
                app.telemetry.lastRequest = RequestMetrics(ttft: res1.ttft, decodeTPS: res1.decodeTPS, model: model, endpoint: endpoint, date: Date())

                if let preset {
                    var runs = [res1]
                    if let followUp = preset.followUp, let firstReply = entries.first(where: { $0.id == activeEntryID }) {
                        entries.append(ChatEntry(role: "user", harness: .direct, content: followUp, endpoint: endpoint))
                        var followTurns = turns
                        followTurns.append(ChatTurn(role: "assistant", content: firstReply.content,
                                                    reasoning: firstReply.reasoning.isEmpty ? nil : firstReply.reasoning))
                        followTurns.append(ChatTurn(role: "user", content: followUp))
                        let spec2 = ChatSpec(endpoint: endpoint, model: model, turns: followTurns, tools: tools,
                                             thinking: thinking, sampling: reqSampling, chatTemplateKwargs: extraKwargs)
                        let reply2 = ChatEntry(role: "assistant", modelID: model, harness: .direct, content: "", endpoint: endpoint, isStreaming: true)
                        activeEntryID = reply2.id
                        entries.append(reply2)
                        let res2 = try await ChatRunner.run(client: app.client, spec: spec2) { delta, timing in
                            guard requestGeneration == gen else { return }
                            liveTTFT = timing.ttft
                            liveTPS = timing.rollingTPS
                            switch delta {
                            case .reasoning(let s): updateEntry(activeEntryID) { $0.reasoning += s }
                            case .content(let s): updateEntry(activeEntryID) { $0.content += s }
                            default: break
                            }
                        }
                        guard requestGeneration == gen, app.endpointGeneration == endpointGen else { return }
                        runs.append(res2)
                        let validation = preset.validate(runs)
                        updateEntry(activeEntryID) { e in
                            e.isStreaming = false
                            e.ttft = res2.ttft
                            e.decodeTPS = res2.decodeTPS
                            e.completionTokens = res2.outcome.usage?.completionTokens ?? 0
                            e.promptTokens = res2.outcome.usage?.promptTokens ?? 0
                            e.cachedTokens = res2.outcome.usage?.cachedTokens ?? 0
                            e.toolCalls = res2.outcome.toolCalls
                            e.validation = validation
                        }
                    } else {
                        let validation = preset.validate(runs)
                        updateEntry(activeEntryID) { $0.validation = validation }
                    }
                }
            } catch {
                guard requestGeneration == gen else { return }
                if replacingEntryID != nil && !replaced {
                    if !Task.isCancelled { composerError = "Regenerate failed: \(error.localizedDescription)" }
                } else {
                    updateEntry(activeEntryID) { e in
                        e.isStreaming = false
                        if !Task.isCancelled { e.error = error.localizedDescription }
                    }
                }
            }
        }
    }
}

private extension HarnessLaunchPlan {
    static func playground(
        harness: ChatHarness, executable: String, model: ModelEntry, baseURL: URL, apiKey: String?,
        prompt: String, workingDirectory: String?, thinking: ThinkingChoice,
        baseEnvironment: [String: String], session: HarnessSessionConfig? = nil
    ) throws -> HarnessLaunchPlan {
        let runDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("alloy-harness-\(UUID().uuidString)", isDirectory: true).path
        let thinkingLevel: String? = switch thinking {
        case .effort(let level): level
        case .off: "off"
        case .serverDefault: nil
        }

        var cache: String?
        if harness == .opencode,
           let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Alloy/opencode-cache", isDirectory: true),
           (try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)) != nil {
            cache = url.path
        }
        return try build(harness: harness, executable: executable, model: model, baseURL: baseURL, apiKey: apiKey,
                         prompt: prompt, workingDirectory: workingDirectory, runDirectory: runDir,
                         thinkingLevel: thinkingLevel, opencodeCacheDirectory: cache,
                         session: session, baseEnvironment: baseEnvironment)
    }
}

// MARK: - Single-turn harness comparison

@Observable
private final class HarnessCompareRow: Identifiable {
    enum Status: String { case queued = "Queued", running = "Running", done = "Done", failed = "Failed", stopped = "Stopped" }

    let harness: ChatHarness
    var status = Status.queued
    var snapshot = HarnessRunSnapshot()
    var directTools: [ChatToolCall] = []
    init(_ harness: ChatHarness) { self.harness = harness }
}

@Observable
private final class HarnessCompareModel {
    private(set) var rows: [HarnessCompareRow] = []
    private(set) var task: Task<Void, Never>?
    private(set) var isStopping = false
    var isRunning: Bool { task != nil }
    var hasActiveCLIRun: Bool { rows.contains { $0.harness.isCLI && $0.status == .running } }

    func stop() {
        guard let task else { return }
        isStopping = true
        task.cancel()
    }

    func clear() {
        guard !isRunning else { return }
        rows = []
    }

    func run(app: AppModel, prompt: String, selection: Set<ChatHarness>, workspace: String?) {
        guard !isRunning, !app.playground.chatBusy, let model = app.selectedModel, model.loaded,
              !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let installed = app.playground.installedHarnesses
        rows = ChatHarness.allCases.filter { selection.contains($0) && (!$0.isCLI || installed[$0] != nil) }
            .map(HarnessCompareRow.init)
        guard !rows.isEmpty else { return }
        let client = app.client
        let url = app.settings.rootURL
        let key = app.settings.connectionAPIKey
        task = Task {
            defer {
                for row in rows where row.status == .queued { row.status = .stopped }
                isStopping = false
                task = nil
            }
            for row in rows {
                guard !Task.isCancelled else { break }
                row.status = .running
                let start = ContinuousClock.now
                do {
                    if let executable = installed[row.harness] {
                        let env = await ShellEnvironment.shared.environment()
                        try Task.checkCancellation()
                        let plan = try HarnessLaunchPlan.playground(
                            harness: row.harness, executable: executable, model: model, baseURL: url, apiKey: key,
                            prompt: prompt, workingDirectory: workspace, thinking: .serverDefault, baseEnvironment: env
                        )
                        row.snapshot = await HarnessRunner.run(plan: plan) { snapshot in
                            await MainActor.run { row.snapshot = snapshot }
                        }
                    } else {
                        let spec = ChatSpec(endpoint: .chat, model: model.id, turns: [ChatTurn(role: "user", content: prompt)])
                        let result = try await ChatRunner.run(client: client, spec: spec) { delta, timing in
                            row.snapshot.firstOutput = timing.ttft
                            row.snapshot.elapsed = timing.elapsed
                            switch delta {
                            case .content(let text): row.snapshot.content += text
                            case .reasoning(let text): row.snapshot.reasoning += text
                            default: break
                            }
                        }
                        row.directTools = result.outcome.toolCalls
                        row.snapshot.elapsed = result.totalSeconds
                        row.snapshot.terminalError = result.outcome.errors.first
                    }
                    row.status = row.snapshot.terminalError == nil && (row.snapshot.exitCode ?? 0) == 0 ? .done : .failed
                } catch {
                    row.snapshot.terminalError = error.localizedDescription
                    row.status = .failed
                }
                if row.snapshot.elapsed == 0 { row.snapshot.elapsed = (ContinuousClock.now - start).seconds }
                if Task.isCancelled { row.status = .stopped }
            }
        }
    }
}

// MARK: - BenchmarkModel (Lives cleanly inside DiagnosticsSheet)

@Observable
final class BenchmarkModel {
    var promptLengths: Set<Int> = [1024, 8192, 32768]
    var generationLength = 128
    var batchSizes: Set<Int> = []
    var contextProfile = "code_python"
    var warmupMode = "quick"
    private(set) var isRunning = false
    private(set) var benchID: String?
    private(set) var progress: (phase: String, message: String, current: Int, total: Int)?
    private(set) var results: [BenchResult] = []
    private(set) var error: String?
    private var previouslyLoaded: [String] = []
    private var runGeneration: UInt64 = 0
    private var task: Task<Void, Never>?

    func requestStart(app: AppModel) {
        guard let model = app.effectiveSelectedModelID else {
            app.toasts.show("Select a model first", kind: .warning)
            return
        }
        let active = app.telemetry.activeRequestCount
        let clientNote = active > 0 ? "\(active) active request(s) will be aborted. " : "Connected clients will stall until it finishes. "
        app.confirmation = PendingConfirmation(
            title: "Run oMLX built-in benchmark on \(ModelAliases.alias(for: model))?",
            message: "\(clientNote)oMLX unloads all models and runs greedy (temperature 0).",
            actionTitle: "Start Benchmark",
            destructive: true
        ) { [weak self] in
            self?.start(app: app, model: model)
        }
    }

    private func start(app: AppModel, model: String) {
        runGeneration &+= 1
        let gen = runGeneration
        previouslyLoaded = app.telemetry.loadedModels.map(\.id)
        benchID = nil
        results.removeAll()
        error = nil
        isRunning = true
        let req = BenchmarkRequest(modelID: model, promptLengths: promptLengths.sorted(),
                                   generationLength: generationLength, batchSizes: batchSizes.sorted(),
                                   contextProfile: contextProfile, warmupMode: warmupMode)
        task = Task {
            defer {
                if runGeneration == gen {
                    isRunning = false
                    progress = nil
                }
            }
            do {
                let started = try await app.client.benchStart(req)
                guard let id = started["bench_id"]?.string ?? started["id"]?.string else {
                    throw OMLXError.invalidResponse("No bench_id returned")
                }
                if runGeneration != gen || Task.isCancelled {
                    try? await app.client.benchCancel(id)
                    return
                }
                benchID = id
                for try await ev in await app.client.benchStream(id) {
                    guard runGeneration == gen else { return }
                    guard let json = try? JSONValue.parse(ev.data) else { continue }
                    let parsed = BenchEvent(json: json)
                    switch parsed {
                    case .progress(let phase, let msg, let cur, let tot): progress = (phase, msg, cur, tot)
                    case .result(let r): results.append(r)
                    case .error(let msg): error = msg
                    default: break
                    }
                    if parsed.isTerminal { break }
                }
                if runGeneration == gen, self.error == nil, !previouslyLoaded.isEmpty {
                    let toReload = previouslyLoaded
                    app.toasts.show("Benchmark finished.", kind: .success, actionTitle: "Reload prior models", duration: .seconds(10)) {
                        for mid in toReload { app.load(mid) }
                    }
                }
            } catch {
                if runGeneration == gen && !Task.isCancelled {
                    self.error = error.localizedDescription
                }
            }
        }
    }

    func cancel(app: AppModel) {
        runGeneration &+= 1
        task?.cancel()
        task = nil
        if let id = benchID {
            benchID = nil
            Task { try? await app.client.benchCancel(id) }
        }
        isRunning = false
        progress = nil
    }
}

// MARK: - Canonical Chat View (Lean Ribbon, Smooth Auto-Scroll, In-Chat Harness Testing)

struct PlaygroundView: View {
    @Environment(AppModel.self) private var app
    @State private var showComparison = false
    @State private var showOptions = false
    @State private var autoFollow = true
    @State private var userInteractingScroll = false
    @State private var lastScrollAt = Date.distantPast
    @State private var trailingScrollTask: Task<Void, Never>?

    var body: some View {
        let pm = app.playground
        let model = app.selectedModel
        let emptyLibrary = app.telemetry.hasLoadedModels && app.telemetry.models.isEmpty

        VStack(spacing: 0) {
            // Minimal Chat top ribbon: Model switcher on left, New Chat + overflow on right
            HStack(spacing: Space.s) {
                if let model {
                    Button {
                        app.openPalette(scope: .models)
                    } label: {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(model.loaded ? Palette.live : Color.clear)
                                .overlay(Circle().stroke(model.loaded ? Palette.live : Palette.text3, lineWidth: 1.25))
                                .frame(width: 7, height: 7)
                            Text(model.alias).font(.callout.weight(.semibold)).foregroundStyle(Palette.text)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(Palette.text3)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier(AccessibilityID.chatModelPill)
                    .help("Switch model in place (⇧⌘M)")
                }
                Spacer(minLength: Space.m)

                if !pm.entries.isEmpty {
                    Button {
                        pm.newChat(app: app)
                    } label: {
                        Label("New Chat", systemImage: "square.and.pencil")
                    }
                    .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                    .fixedSize()
                    .accessibilityIdentifier(AccessibilityID.chatNewChatButton)
                }

                Menu {
                    Button("Compare Harnesses…") {
                        showComparison = true
                    }
                    .accessibilityIdentifier(AccessibilityID.chatCompareHarnesses)
                    .disabled(pm.chatBusy || pm.comparison.isRunning)

                    if pm.visibleSessionTurns(app: app) > 0 {
                        Button("Reset Session") { pm.resetHarnessSession() }
                            .disabled(pm.chatBusy)
                    }
                    Divider()
                    Menu("Run Sample (Direct API)") {
                        ForEach(TestPresets.all) { preset in
                            Button(preset.title) { pm.runPreset(preset, app: app) }
                        }
                    }
                    .disabled(!app.phase.isRunning || pm.isStreaming || pm.isLoadingModel || model == nil)

                    Menu("Use this model in…") {
                        ForEach(ConnectClientTab.allCases) { tab in
                            Button(tab.label) {
                                app.connect.selectedTab = tab
                                app.open(.connect)
                            }
                        }
                    }
                    .disabled(model == nil)

                    Divider()
                    Button("Inspect Prompt Template…") {
                        if !pm.entries.isEmpty {
                            app.templates.importFromPlayground(pm.entries)
                        }
                        app.showTemplateInspector = true
                    }
                    .disabled(model == nil)
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(Palette.text2)
                        .frame(width: 26, height: 24)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityIdentifier(AccessibilityID.chatRunSampleMenu)
                .help("Sample checks, Connect shortcuts, and prompt inspector")
            }
            .padding(.horizontal, Space.xl)
            .padding(.vertical, Space.s + 2)
            if !pm.entries.isEmpty {
                Hairline()
            }

            if !app.phase.isRunning {
                ServerOfflineEmptyState()
            } else if emptyLibrary {
                EmptyState(
                    symbol: "cube",
                    title: "Download a model to start chatting",
                    message: "Add an Apple Silicon MLX model from Hugging Face, then test it directly or through Pi, Codex, OpenCode, and Claude."
                ) {
                    Button("Discover models…") { app.showModelBrowser = true }
                        .buttonStyle(AlloyPrimaryButtonStyle())
                }
            } else {
                ScrollViewReader { proxy in
                    ZStack(alignment: .bottom) {
                        if pm.entries.isEmpty {
                            ChatStarterDeck(model: model, pm: pm)
                        } else {
                            ScrollView {
                                // Use VStack (not LazyVStack) so dynamic Markdown & expanding Thinking disclosures
                                // compute exact scroll height and never stall scrollTo("__bottom__").
                                VStack(alignment: .leading, spacing: Space.xl) {
                                    let lastAssistantID = pm.entries.last(where: { $0.role == "assistant" })?.id
                                    ForEach(Array(pm.entries.enumerated()), id: \.element.id) { idx, entry in
                                        let prevAssistant = pm.entries[..<idx].last(where: { $0.role == "assistant" })
                                        let showHeader = entry.role == "assistant" && (
                                            prevAssistant == nil
                                            || prevAssistant?.modelID != entry.modelID
                                            || prevAssistant?.harness != entry.harness
                                        )
                                        ChatMessageRow(
                                            entry: entry,
                                            showAttribution: showHeader,
                                            canRetry: entry.id == lastAssistantID && !pm.isStreaming && !pm.isLoadingModel && !pm.isStopping
                                        )
                                        .id(entry.id)
                                    }
                                    Color.clear.frame(height: 1).id("__bottom__")
                                }
                                .frame(maxWidth: 740, alignment: .leading)
                                .frame(maxWidth: .infinity)
                                .padding(.horizontal, Space.xl)
                                .padding(.top, Space.l)
                                .padding(.bottom, Space.l)
                            }
                            .softTopScrollEdge()
                            .softBottomScrollEdge()
                            .onScrollPhaseChange { _, newPhase in
                                userInteractingScroll = (newPhase == .interacting || newPhase == .decelerating)
                            }
                            .onScrollGeometryChange(for: Bool.self) { geo in
                                // visibleRect.maxY already accounts for safeAreaInset (composer height)
                                let remaining = geo.contentSize.height - geo.visibleRect.maxY
                                return remaining <= 84
                            } action: { _, nearBottom in
                                if nearBottom {
                                    autoFollow = true
                                } else if userInteractingScroll {
                                    autoFollow = false
                                }
                            }
                            .onChange(of: pm.entries.count) { _, _ in
                                if autoFollow || pm.entries.last?.role == "user" {
                                    autoFollow = true
                                    scheduleScroll(proxy: proxy, immediate: true)
                                }
                            }
                            .onChange(of: pm.entries.last?.content.count) { _, _ in
                                scheduleScroll(proxy: proxy)
                            }
                            .onChange(of: pm.entries.last?.reasoning.count) { _, _ in
                                scheduleScroll(proxy: proxy)
                            }
                            .onChange(of: pm.entries.last?.harnessTools.count) { _, _ in
                                scheduleScroll(proxy: proxy)
                            }
                            .onChange(of: pm.entries.last?.isStreaming) { _, _ in
                                scheduleScroll(proxy: proxy, immediate: true)
                            }
                        }

                        if !autoFollow && !pm.entries.isEmpty {
                            Button {
                                autoFollow = true
                                lastScrollAt = Date()
                                withAnimation(.snappy(duration: 0.2)) {
                                    proxy.scrollTo("__bottom__", anchor: .bottom)
                                }
                            } label: {
                                Label("Jump to latest", systemImage: "arrow.down")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(Palette.text)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .chromeGlass(Capsule())
                            }
                            .buttonStyle(.plain)
                            .padding(.bottom, Space.s)
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                        }
                    }
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        FloatingComposer(showOptions: $showOptions)
                            .padding(.horizontal, Space.xl)
                            .padding(.top, Space.s)
                            .padding(.bottom, Space.l)
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AccessibilityID.chatScreen)
        .onAppear { pm.probeHarnessesIfNeeded() }
        .sheet(isPresented: $showComparison, onDismiss: { pm.comparison.stop() }) {
            HarnessCompareSheet(pm: pm)
        }
    }

    private func scheduleScroll(proxy: ScrollViewProxy, immediate: Bool = false) {
        guard autoFollow else { return }
        let now = Date()
        if immediate || now.timeIntervalSince(lastScrollAt) >= 0.06 {
            trailingScrollTask?.cancel()
            trailingScrollTask = nil
            lastScrollAt = now
            proxy.scrollTo("__bottom__", anchor: .bottom)
        } else if trailingScrollTask == nil {
            // Coalesce trailing update so final streaming tokens are never dropped inside the throttle window.
            trailingScrollTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(65))
                trailingScrollTask = nil
                guard autoFollow else { return }
                lastScrollAt = Date()
                proxy.scrollTo("__bottom__", anchor: .bottom)
            }
        }
    }
}

// MARK: - Harness comparison sheet

private struct HarnessCompareSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let pm: PlaygroundModel
    @State private var prompt: String
    @State private var workspace: String?
    @State private var selection = Set(ChatHarness.allCases)
    @State private var expanded: ChatHarness?

    init(pm: PlaygroundModel) {
        self.pm = pm
        let draft = pm.draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        _prompt = State(initialValue: draft.isEmpty
            ? pm.entries.last(where: { $0.role == "user" })?.content ?? "Reply with a single short sentence explaining what you see."
            : draft)
        _workspace = State(initialValue: pm.harnessWorkingDirectory)
    }

    private var compare: HarnessCompareModel { pm.comparison }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            HStack(spacing: Space.s) {
                Text("Compare Harnesses").font(.title2.weight(.semibold))
                if let model = app.selectedModel {
                    Text(model.alias).font(Typo.monoCaption).foregroundStyle(Palette.text2)
                    if !model.loaded {
                        Text("Not loaded").font(.caption).foregroundStyle(Palette.text3)
                        Button(app.telemetry.busyModels.contains(model.id) ? "Loading…" : "Load") { app.load(model.id) }
                            .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                            .disabled(!app.phase.isRunning || app.telemetry.busyModels.contains(model.id))
                    }
                } else {
                    Text("No model selected").font(.caption).foregroundStyle(Palette.text2)
                }
                Spacer()
                Button(compare.isRunning ? "Stop and Close" : "Done") { dismiss() }
                    .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                    .keyboardShortcut(.cancelAction)
            }
            if let id = app.selectedModel?.id, let error = app.telemetry.loadErrors[id] {
                StatusLine(kind: .bad, text: error)
            }

            HStack {
                Text("Prompt").font(.callout.weight(.medium))
                Spacer()
                Button("Read-only tool probe") {
                    prompt = "List the files in this workspace and name the largest one in one sentence."
                    selection.remove(.direct)
                }
                .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                .disabled(compare.isRunning)
            }
            TextField("Comparison prompt", text: $prompt, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(2, reservesSpace: true)
                .padding(Space.m)
                .insetCodeWell(fallbackRadius: Radius.field)
                .disabled(compare.isRunning)
                .accessibilityIdentifier(AccessibilityID.comparePromptField)

            controls
            Hairline()
            if compare.rows.isEmpty {
                VStack(spacing: Space.xs) {
                    Spacer()
                    Text("Runs selected harnesses sequentially against \(app.selectedModel?.alias ?? "the active model") in an isolated read-only sandbox.")
                        .font(.callout)
                        .foregroundStyle(Palette.text2)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 460)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                resultColumns("Runner", "Protocol", "First output", "Total", "Tools", "Status")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Palette.text2)
                    .padding(.horizontal, Space.s)
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(compare.rows) { row in
                            resultRow(row)
                            Hairline()
                        }
                    }
                }
            }
        }
        .padding(Space.xl)
        .frame(width: 760, height: 560, alignment: .topLeading)
        .background(Palette.surface)
        .foregroundStyle(Palette.text)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AccessibilityID.compareSheet)
        .onChange(of: prompt) { if !compare.isRunning { compare.clear() } }
        .onChange(of: workspace) { if !compare.isRunning { compare.clear() } }
        .onChange(of: selection) { if !compare.isRunning { compare.clear() } }
        .onChange(of: app.selectedModel?.id) { compare.clear(); dismiss() }
        .onChange(of: app.endpointGeneration) { compare.clear(); dismiss() }
        .onDisappear { compare.stop() }
    }

    private var controls: some View {
        HStack(spacing: Space.xs) {
            ForEach(ChatHarness.allCases) { harness in
                let installed = !harness.isCLI || pm.installedHarnesses[harness] != nil
                let selected = installed && selection.contains(harness)
                Button {
                    if selected { selection.remove(harness) } else { selection.insert(harness) }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: selected ? "checkmark.square.fill" : "square")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(selected ? Palette.text : Palette.text3)
                        Text(harness.label)
                            .font(.caption.weight(selected ? .medium : .regular))
                            .foregroundStyle(selected ? Palette.text : installed ? Palette.text2 : Palette.text3)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(selected ? Palette.cardElevated : Palette.fill.opacity(0.6), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(selected ? Palette.text3.opacity(0.55) : Palette.hairline.opacity(0.75), lineWidth: 0.75))
                }
                .buttonStyle(.plain)
                .disabled(!installed || compare.isRunning)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .help(installed ? harness.protocolLabel : "Install: " + (harness.installHint ?? harness.label))
            }
            Spacer(minLength: Space.s)
            Menu {
                Button("Scratch") { workspace = nil }
                Button("Choose Read-Only Folder…") {
                    if let path = PlaygroundModel.pickWorkspace(current: workspace) { workspace = path }
                }
            } label: {
                let name = workspace.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "Scratch"
                (Text(Image(systemName: "folder")) + Text(" ") + Text(name) + Text(" ") + Text(Image(systemName: "chevron.down")))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Palette.text2)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Palette.fill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(maxWidth: 150)
            .help(workspace ?? "Isolated scratch folder")
            .disabled(compare.isRunning)

            Button(compare.isStopping ? "Stopping…" : compare.isRunning ? "Stop" : "Run Comparison") {
                if compare.isRunning {
                    compare.stop()
                } else {
                    expanded = nil
                    compare.run(app: app, prompt: prompt, selection: selection, workspace: workspace)
                }
            }
            .buttonStyle(AlloyPrimaryButtonStyle(compact: true))
            .disabled(compare.isRunning ? compare.isStopping : !canRun)
            .accessibilityIdentifier(AccessibilityID.compareRunButton)
        }
    }

    private var canRun: Bool {
        app.phase.isRunning && app.selectedModel?.loaded == true && !pm.chatBusy
            && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && selection.contains { !$0.isCLI || pm.installedHarnesses[$0] != nil }
    }

    private func resultColumns(_ runner: String, _ wire: String, _ first: String, _ total: String,
                               _ tools: String, _ status: String) -> some View {
        HStack(spacing: Space.s) {
            Text(runner).frame(width: 90, alignment: .leading)
            Text(wire).frame(maxWidth: .infinity, alignment: .leading)
            Text(first).frame(width: 66, alignment: .trailing)
            Text(total).frame(width: 66, alignment: .trailing)
            Text(tools).frame(width: 42, alignment: .trailing)
            Text(status).frame(width: 72, alignment: .trailing)
        }
    }

    @ViewBuilder
    private func resultRow(_ row: HarnessCompareRow) -> some View {
        let snap = row.snapshot
        let isExpanded = expanded == row.harness
        let statusTint: Color = switch row.status {
        case .done: Palette.live
        case .failed: Palette.Status.bad
        case .running: Palette.compute
        case .queued, .stopped: Palette.text3
        }
        Button {
            expanded = isExpanded ? nil : row.harness
        } label: {
            HStack(spacing: Space.s) {
                HStack(spacing: 5) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(row.status == .queued ? Palette.text3.opacity(0.4) : Palette.text3)
                        .frame(width: 10)
                    Text(row.harness.label)
                        .fontWeight(.medium)
                        .foregroundStyle(Palette.text)
                }
                .frame(width: 90, alignment: .leading)
                Text(row.harness.protocolLabel)
                    .foregroundStyle(Palette.text2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(seconds(snap.firstOutput))
                    .foregroundStyle(Palette.text2)
                    .frame(width: 66, alignment: .trailing)
                Text(seconds(snap.elapsed > 0 ? snap.elapsed : nil))
                    .foregroundStyle(Palette.text)
                    .frame(width: 66, alignment: .trailing)
                Text(String(snap.toolCalls.count + row.directTools.count))
                    .foregroundStyle(Palette.text2)
                    .frame(width: 42, alignment: .trailing)
                HStack(spacing: 4) {
                    if row.status == .running {
                        ProgressView().controlSize(.mini)
                    }
                    Text(row.status.rawValue)
                        .foregroundStyle(statusTint)
                }
                .frame(width: 72, alignment: .trailing)
            }
            .font(Typo.monoCaption.monospacedDigit())
            .padding(Space.s)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(row.status == .queued)
        .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")

        if isExpanded {
            VStack(alignment: .leading, spacing: Space.s) {
                Text(snap.content.isEmpty ? (row.status == .running ? "Waiting for reply…" : "No reply text.") : snap.content)
                    .font(.callout)
                    .textSelection(.enabled)
                if !snap.reasoning.isEmpty {
                    DisclosureGroup("Thinking") {
                        Text(snap.reasoning)
                            .font(Typo.monoCaption)
                            .foregroundStyle(Palette.text2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Palette.text2)
                }
                ForEach(snap.toolCalls) { tool in HarnessToolCard(tool: tool) }
                ForEach(row.directTools, id: \.id) { tool in
                    Text("\(tool.name) · Requested").font(Typo.monoCaption)
                }
                if row.status == .failed {
                    Text(snap.terminalError ?? "Process exited with code \(snap.exitCode ?? 0)")
                        .foregroundStyle(Palette.Status.bad)
                    let diagnostics = (snap.diagnostics + [snap.stderrTail]).filter { !$0.isEmpty }.joined(separator: "\n")
                    if !diagnostics.isEmpty {
                        Text(diagnostics).font(Typo.monoCaption).foregroundStyle(Palette.text2)
                    }
                }
            }
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Space.m)
            .background(Palette.cardFill)
        }
    }

    private func seconds(_ value: Double?) -> String {
        value.map { String(format: "%.2f s", $0) } ?? "—"
    }
}

// MARK: - Lean Empty State Anchored Directly Above Composer

private struct ChatStarterDeck: View {
    let model: ModelEntry?
    let pm: PlaygroundModel
    @State private var hoveredIdx: Int?

    private struct StarterChip: Identifiable {
        let id: Int
        let label: String
        let prompt: String
    }

    private var starters: [StarterChip] {
        if pm.selectedHarness.isCLI {
            return [
                StarterChip(
                    id: 0,
                    label: "Inspect workspace files",
                    prompt: "List the files in this directory and summarize what is here in 3 bullet points."
                ),
                StarterChip(
                    id: 1,
                    label: "Write a Python helper",
                    prompt: "Write a concise Python retry decorator with exponential backoff and explain its edge cases."
                ),
                StarterChip(
                    id: 2,
                    label: "Verify local tool call",
                    prompt: "Check whether any files exist in the current folder using your read-only tools, then reply with a one-sentence summary."
                ),
            ]
        }
        return [
            StarterChip(
                id: 0,
                label: "Python LRU cache",
                prompt: "Write a concise Python LRU cache class with O(1) get and put using OrderedDict, plus a short pytest test."
            ),
            StarterChip(
                id: 1,
                label: "Review a Swift concurrency bug",
                prompt: "Explain the most common Swift 6 MainActor isolation pitfalls when mixing SwiftUI @Observable models with async actors, with concise fixes."
            ),
            StarterChip(
                id: 2,
                label: "Design a SQLite migration",
                prompt: "Write an idempotent SQLite schema migration helper in Python that tracks schema_version inside a transaction."
            ),
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            Spacer(minLength: Space.m)

            if pm.selectedHarness.isCLI {
                Text("\(pm.selectedHarness.label) · fresh read-only session · \(pm.selectedHarness.protocolLabel)")
                    .font(Typo.monoCaption)
                    .foregroundStyle(Palette.text3)
            }

            FlowLayout(spacing: Space.s, lineSpacing: Space.s) {
                ForEach(starters) { item in
                    let hovered = hoveredIdx == item.id
                    Button {
                        pm.draftText = item.prompt
                    } label: {
                        Text(item.label)
                            .font(.callout.weight(.medium))
                            .foregroundStyle(hovered ? Palette.text : Palette.text2)
                            .padding(.horizontal, Space.m)
                            .padding(.vertical, 7)
                            .background(hovered ? Palette.cardElevated : Palette.cardFill, in: Capsule())
                            .overlay(Capsule().strokeBorder(Palette.hairline, lineWidth: 0.75))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier(AccessibilityID.chatStarterCard(item.id))
                    .onHover { hoveredIdx = $0 ? item.id : (hoveredIdx == item.id ? nil : hoveredIdx) }
                    .disabled(pm.isStreaming || pm.isLoadingModel || pm.isStopping)
                }
            }
        }
        .frame(maxWidth: 740, alignment: .leading)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .padding(.horizontal, Space.xl)
        .padding(.bottom, Space.s)
    }
}

// MARK: - Chat Message Row (Live Auto-Scrolling Thinking + Flowing Expanded Text + Harness Tool Cards)

private struct ChatMessageRow: View {
    @Environment(AppModel.self) private var app
    let entry: ChatEntry
    var showAttribution: Bool = false
    var canRetry: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expandedThinking = false
    @State private var thinkingCollapsedLive = false
    @State private var thinkingAutoFollow = true
    @State private var thinkingUserScrolling = false
    @State private var expandedLongPrompt = false
    @State private var showDiagnostics = false

    private var attributionLabel: String? {
        guard let mid = entry.modelID else { return nil }
        let alias = ModelAliases.alias(for: mid)
        if entry.harness.isCLI {
            return "\(entry.harness.label) · \(alias)"
        }
        return alias
    }

    var body: some View {
        if entry.role == "user" {
            HStack {
                Spacer(minLength: 72)
                VStack(alignment: .leading, spacing: Space.xs) {
                    let lines = entry.content.components(separatedBy: "\n")
                    if lines.count > 12 && !expandedLongPrompt {
                        MarkdownMessageView(text: lines.prefix(8).joined(separator: "\n"))
                        Button("Show full prompt (\(lines.count) lines)") { expandedLongPrompt = true }
                            .buttonStyle(.borderless)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Palette.accent)
                    } else {
                        MarkdownMessageView(text: entry.content)
                        if lines.count > 12 {
                            Button("Collapse prompt") { expandedLongPrompt = false }
                                .buttonStyle(.borderless)
                                .font(.caption)
                                .foregroundStyle(Palette.text2)
                        }
                    }
                }
                .padding(.horizontal, Space.l)
                .padding(.vertical, Space.m)
                .background(Palette.cardElevated, in: RoundedRectangle(cornerRadius: Radius.panel, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Radius.panel, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 0.75))
            }
        } else {
            VStack(alignment: .leading, spacing: Space.s) {
                if showAttribution, let label = attributionLabel {
                    HStack(spacing: 6) {
                        Text(label)
                            .font(Typo.monoCaption.weight(.medium))
                            .foregroundStyle(Palette.text3)
                        if entry.harness.isCLI, let ws = entry.workingDirectoryLabel {
                            Text("· \(ws) (read-only)")
                                .font(Typo.monoCaption)
                                .foregroundStyle(Palette.text3.opacity(0.8))
                        }
                    }
                }

                if entry.isStreaming && entry.content.isEmpty && entry.reasoning.isEmpty && entry.harnessTools.isEmpty {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text(entry.harness.isCLI ? "Running \(entry.harness.label)…" : "Prefilling prompt…")
                            .font(.callout)
                            .foregroundStyle(Palette.text2)
                    }
                    .padding(.vertical, 2)
                }

                // Thinking disclosure:
                // - While actively thinking: compact auto-scrolling live viewport so newest reasoning tokens stay visible
                // - Once done & expanded: plain flowing text with NO nested ScrollView (zero scroll-wheel trap!)
                if !entry.reasoning.isEmpty {
                    let liveThinking = entry.isStreaming && entry.content.isEmpty
                    DisclosureGroup(isExpanded: Binding(
                        get: { liveThinking ? !thinkingCollapsedLive : expandedThinking },
                        set: { next in
                            if liveThinking {
                                thinkingCollapsedLive = !next
                            } else {
                                expandedThinking = next
                            }
                        }
                    )) {
                        Group {
                            if liveThinking {
                                ScrollViewReader { thinkProxy in
                                    ScrollView {
                                        VStack(alignment: .leading, spacing: 0) {
                                            Text(entry.reasoning)
                                                .font(.callout)
                                                .foregroundStyle(Palette.text2)
                                                .textSelection(.enabled)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                                .padding(.leading, Space.m)
                                            Color.clear.frame(height: 1).id("__think_bottom__")
                                        }
                                    }
                                    .frame(maxHeight: 160)
                                    .onScrollPhaseChange { _, phase in
                                        thinkingUserScrolling = (phase == .interacting || phase == .decelerating)
                                    }
                                    .onScrollGeometryChange(for: Bool.self) { geo in
                                        geo.contentSize.height - geo.visibleRect.maxY <= 36
                                    } action: { _, nearBottom in
                                        if nearBottom {
                                            thinkingAutoFollow = true
                                        } else if thinkingUserScrolling {
                                            thinkingAutoFollow = false
                                        }
                                    }
                                    .onChange(of: entry.reasoning.count) { _, _ in
                                        if thinkingAutoFollow {
                                            thinkProxy.scrollTo("__think_bottom__", anchor: .bottom)
                                        }
                                    }
                                    .onAppear {
                                        thinkingAutoFollow = true
                                        thinkProxy.scrollTo("__think_bottom__", anchor: .bottom)
                                    }
                                }
                            } else {
                                Text(entry.reasoning)
                                    .font(.callout)
                                    .foregroundStyle(Palette.text2)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.leading, Space.m)
                            }
                        }
                        .overlay(alignment: .leading) {
                            Rectangle().fill(Palette.hairline).frame(width: 2)
                        }
                        .padding(.top, Space.xs)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "brain.head.profile")
                                .font(.caption)
                                .foregroundStyle(Palette.thinking)
                            if liveThinking {
                                ProgressView().controlSize(.mini)
                                Text("Thinking…").font(.caption.weight(.medium)).foregroundStyle(Palette.thinking)
                            } else {
                                let dur = entry.reasoningSeconds.map { "for \(Fmt.duration($0))" } ?? ""
                                Text("Thought \(dur)".trimmingCharacters(in: .whitespaces))
                                    .font(.caption.weight(.medium).monospacedDigit())
                                    .foregroundStyle(Palette.text2)
                            }
                        }
                    }
                    .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: liveThinking)
                }

                // CLI Harness tool call cards
                if !entry.harnessTools.isEmpty {
                    VStack(alignment: .leading, spacing: Space.xs) {
                        ForEach(entry.harnessTools) { tc in
                            HarnessToolCard(tool: tc)
                        }
                    }
                }

                if !entry.content.isEmpty {
                    MarkdownMessageView(text: entry.content)
                }

                // Direct API tool calls
                if !entry.toolCalls.isEmpty {
                    VStack(alignment: .leading, spacing: Space.xs) {
                        ForEach(entry.toolCalls, id: \.id) { tc in
                            HStack(alignment: .top, spacing: Space.s) {
                                Badge(text: "TOOL", tint: Palette.offload)
                                Text("\(tc.name)(\(tc.arguments))").font(Typo.monoSmall).textSelection(.enabled)
                            }
                        }
                    }
                    .padding(Space.m)
                    .insetCodeWell(fallbackRadius: Radius.field)
                }

                if let err = entry.error {
                    StatusLine(kind: .bad, text: err)
                }

                if !entry.isStreaming && (!entry.diagnostics.isEmpty || !entry.stderrTail.isEmpty) {
                    DisclosureGroup("Diagnostics", isExpanded: $showDiagnostics) {
                        VStack(alignment: .leading, spacing: Space.xs) {
                            ForEach(entry.diagnostics, id: \.self) { line in
                                Text(line).font(Typo.monoCaption).foregroundStyle(Palette.text2).textSelection(.enabled)
                            }
                            if !entry.stderrTail.isEmpty {
                                Text(entry.stderrTail)
                                    .font(Typo.monoCaption)
                                    .foregroundStyle(Palette.text3)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(Space.s)
                                    .insetCodeWell(fallbackRadius: Radius.control)
                            }
                        }
                        .padding(.top, Space.xs)
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Palette.text3)
                }

                if !entry.isStreaming {
                    HStack(spacing: Space.s) {
                        if let v = entry.validation {
                            Badge(text: v.passed ? "✓ PASS" : "✗ FAIL", tint: v.passed ? Palette.live : Palette.Status.bad, help: v.detail)
                            Text(v.detail).font(Typo.monoCaption).foregroundStyle(Palette.text2).lineLimit(1)
                        }
                        if let ttft = entry.ttft {
                            Text("First output \(Fmt.duration(ttft))").font(Typo.monoCaption.monospacedDigit()).foregroundStyle(Palette.text2)
                        }
                        if entry.harness.isCLI, let elapsed = entry.elapsed {
                            Text("· Elapsed \(Fmt.duration(elapsed))").font(Typo.monoCaption.monospacedDigit()).foregroundStyle(Palette.text2)
                        } else if let tps = entry.decodeTPS {
                            Text("· \(Fmt.tps(tps)) tok/s").font(Typo.monoCaption.weight(.semibold).monospacedDigit()).foregroundStyle(Palette.compute)
                        }
                        if entry.completionTokens > 0 {
                            Text("· \(Fmt.grouped(entry.completionTokens)) tok").font(Typo.monoCaption.monospacedDigit()).foregroundStyle(Palette.text2)
                        }
                        if entry.cachedTokens > 0 && !entry.harness.isCLI {
                            let pct = entry.promptTokens > 0 ? Int((Double(entry.cachedTokens) / Double(entry.promptTokens) * 100).rounded()) : 100
                            Badge(text: "\(pct)% KV cached (\(Fmt.grouped(entry.cachedTokens)))", tint: Palette.live)
                        }
                        Spacer()
                        if canRetry {
                            Button {
                                app.playground.rerunLast(app: app)
                            } label: {
                                Image(systemName: "arrow.clockwise")
                                    .font(.caption)
                                    .foregroundStyle(Palette.text2)
                            }
                            .buttonStyle(.plain)
                            .help("Retry this exact run")
                        }
                        if !entry.content.isEmpty {
                            CopyButton(value: entry.content)
                        }
                    }
                }
            }
        }
    }
}

private struct HarnessToolCard: View {
    let tool: HarnessToolEvent
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                if tool.output != nil || !tool.arguments.isEmpty { expanded.toggle() }
            } label: {
                HStack(spacing: Space.xs) {
                    switch tool.status {
                    case .running: ProgressView().controlSize(.mini)
                    case .completed: Image(systemName: "checkmark.circle.fill").font(.caption).foregroundStyle(Palette.live)
                    case .error: Image(systemName: "xmark.circle.fill").font(.caption).foregroundStyle(Palette.Status.bad)
                    }
                    Text(tool.name)
                        .font(Typo.monoCaption.weight(.semibold))
                        .foregroundStyle(Palette.text)
                    if !tool.arguments.isEmpty {
                        Text(tool.arguments.replacingOccurrences(of: "\n", with: " "))
                            .font(Typo.monoCaption)
                            .foregroundStyle(Palette.text2)
                            .lineLimit(1)
                    }
                    Spacer()
                    if let ms = tool.durationMs {
                        Text(ms < 1000 ? "\(ms) ms" : String(format: "%.1fs", Double(ms) / 1000))
                            .font(Typo.monoCaption.monospacedDigit())
                            .foregroundStyle(Palette.text3)
                    }
                    if tool.output != nil {
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Palette.text3)
                    }
                }
            }
            .buttonStyle(.plain)

            if expanded, let out = tool.output, !out.isEmpty {
                Text(out.prefix(2400))
                    .font(Typo.monoCaption)
                    .foregroundStyle(Palette.text2)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 2)
            }
        }
        .padding(.horizontal, Space.m)
        .padding(.vertical, 7)
        .insetCodeWell(fallbackRadius: Radius.field)
    }
}

// MARK: - Rich Markdown & Syntax-Highlighted Fenced Code Renderer

private enum MarkdownBlock: Identifiable {
    case heading(level: Int, text: String)
    case code(language: String, code: String)
    case paragraph(String)

    var id: String {
        switch self {
        case .heading(let l, let t): "h\(l):\(t.prefix(40)):\(t.count)"
        case .code(let lang, let c): "c:\(lang):\(c.prefix(40)):\(c.count)"
        case .paragraph(let p): "p:\(p.prefix(40)):\(p.count)"
        }
    }
}

struct MarkdownMessageView: View {
    let text: String

    var body: some View {
        let blocks = Self.parseBlocks(text)
        VStack(alignment: .leading, spacing: Space.s) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .heading(let level, let headingText):
                    inlineText(headingText)
                        .font(level == 1 ? .title3.weight(.semibold) : (level == 2 ? .headline : .callout.weight(.semibold)))
                        .padding(.top, level <= 2 ? Space.xs : 2)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)

                case .code(let lang, let code):
                    SyntaxCodeBlock(code: code, language: lang)

                case .paragraph(let para):
                    inlineText(para)
                        .font(.body)
                        .lineSpacing(3.5)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func inlineText(_ raw: String) -> Text {
        if let attr = try? AttributedString(
            markdown: raw,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return Text(attr)
        }
        return Text(raw)
    }

    fileprivate static func parseBlocks(_ raw: String) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        let lines = raw.components(separatedBy: "\n")
        var i = 0
        var paraLines: [String] = []

        func flushPara() {
            let joined = paraLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty { blocks.append(.paragraph(joined)) }
            paraLines.removeAll()
        }

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("```") {
                flushPara()
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var codeLines: [String] = []
                i += 1
                while i < lines.count && !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    codeLines.append(lines[i])
                    i += 1
                }
                if i < lines.count { i += 1 }
                blocks.append(.code(language: lang, code: codeLines.joined(separator: "\n")))
                continue
            }

            if trimmed.hasPrefix("### ") {
                flushPara()
                blocks.append(.heading(level: 3, text: String(trimmed.dropFirst(4))))
                i += 1
                continue
            }
            if trimmed.hasPrefix("## ") {
                flushPara()
                blocks.append(.heading(level: 2, text: String(trimmed.dropFirst(3))))
                i += 1
                continue
            }
            if trimmed.hasPrefix("# ") {
                flushPara()
                blocks.append(.heading(level: 1, text: String(trimmed.dropFirst(2))))
                i += 1
                continue
            }

            if trimmed.isEmpty {
                flushPara()
            } else {
                paraLines.append(line)
            }
            i += 1
        }
        flushPara()
        return blocks
    }
}

// MARK: - Lean Floating Composer with Unified Executor Menu (`Direct ⌄` | Pi | Codex | OpenCode | Claude)

private struct FloatingComposer: View {
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var fieldFocused: Bool
    @Binding var showOptions: Bool

    var body: some View {
        @Bindable var pm = app.playground
        let model = app.selectedModel
        let busy = pm.chatBusy || pm.comparison.isRunning
        let canSend = !pm.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && model != nil && !busy
        let coldStart = (model != nil && model?.loaded == false)

        VStack(alignment: .leading, spacing: Space.xs) {
            if let err = pm.composerError {
                HStack(spacing: Space.s) {
                    StatusLine(kind: .bad, text: err)
                    if pm.selectedHarness.isCLI, let tabID = pm.selectedHarness.connectTabID, let tab = ConnectClientTab(rawValue: tabID) {
                        Button("Open Connect") {
                            app.connect.selectedTab = tab
                            app.open(.connect)
                        }
                        .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                    }
                }
                .padding(.horizontal, Space.m)
            }

            VStack(spacing: Space.s) {
                TextField(
                    "",
                    text: $pm.draftText,
                    prompt: Text("Message…").foregroundStyle(Palette.text2),
                    axis: .vertical
                )
                .textFieldStyle(.plain)
                .font(.body)
                .lineLimit(1...6)
                .focused($fieldFocused)
                .onKeyPress(.return) {
                    if NSEvent.modifierFlags.contains(.shift) || app.showPalette {
                        return .ignored
                    }
                    if canSend {
                        pm.send(app: app)
                        return .handled
                    }
                    return .ignored
                }
                .accessibilityIdentifier(AccessibilityID.chatComposerInput)
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: Space.s) {
                    // Single quiet executor + options menu in lower-left slot (zero extra chrome)
                    Menu {
                        ForEach(ChatHarness.allCases) { h in
                            let installed = !h.isCLI || pm.installedHarnesses[h] != nil
                            Button {
                                pm.selectedHarness = h
                            } label: {
                                HStack {
                                    if pm.selectedHarness == h {
                                        Image(systemName: "checkmark")
                                    }
                                    Text(installed ? h.label : "\(h.label) (not installed)")
                                }
                            }
                        }

                        if pm.selectedHarness.isCLI && pm.installedHarnesses[pm.selectedHarness] == nil,
                           let tabID = pm.selectedHarness.connectTabID,
                           let tab = ConnectClientTab(rawValue: tabID) {
                            Divider()
                            Button("Set Up \(pm.selectedHarness.label) in Connect…") {
                                app.connect.selectedTab = tab
                                app.open(.connect)
                            }
                        }

                        Divider()
                        Button("Request Options…") {
                            showOptions = true
                        }
                    } label: {
                        (Text(executorLabel(pm)) + Text(" ") + Text(Image(systemName: "chevron.down")).font(.system(size: 8.5, weight: .semibold)))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Palette.text2)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Palette.fill, in: Capsule())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel("Run with")
                    .accessibilityIdentifier(AccessibilityID.chatComposerOptions)
                    .popover(isPresented: $showOptions, arrowEdge: .top) {
                        RequestOptionsPopover().environment(app)
                    }

                    // Quiet workspace picker shown ONLY when a CLI harness is selected
                    if pm.selectedHarness.isCLI {
                        Menu {
                            Button {
                                pm.harnessWorkingDirectory = nil
                            } label: {
                                HStack {
                                    if pm.harnessWorkingDirectory == nil { Image(systemName: "checkmark") }
                                    Text("Isolated Scratch Folder")
                                }
                            }
                            Button("Choose Project Folder (Read-Only)…") {
                                pm.chooseWorkspaceFolder()
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "folder")
                                    .font(.caption2)
                                    .foregroundStyle(Palette.text3)
                                Text(pm.harnessWorkspaceLabel)
                                    .font(.caption)
                                    .foregroundStyle(Palette.text2)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3.5)
                            .background(Palette.fill.opacity(0.65), in: Capsule())
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .help({
                            let turns = pm.visibleSessionTurns(app: app)
                            let label = "Working directory for \(pm.selectedHarness.label) (read-only tools)"
                            return turns > 0 ? "\(label) · \(turns) \(turns == 1 ? "turn" : "turns")" : label
                        }())
                    }

                    Spacer()

                    if pm.isStopping {
                        HStack(spacing: 5) {
                            ProgressView().controlSize(.mini)
                            Text("Stopping…")
                                .font(Typo.monoCaption)
                                .foregroundStyle(Palette.text2)
                        }
                    } else if pm.isLoadingModel {
                        HStack(spacing: 5) {
                            ProgressView().controlSize(.mini)
                            Text("Loading \(pm.loadingModelAlias ?? model?.alias ?? "model")…")
                                .font(Typo.monoCaption)
                                .foregroundStyle(Palette.text2)
                        }
                    } else if !pm.isStreaming && canSend {
                        Text("↩ Send · ⇧↩ New line")
                            .font(.system(size: 10))
                            .foregroundStyle(Palette.text3)
                    }

                    if pm.isStreaming || pm.isLoadingModel {
                        Button { pm.stop() } label: {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 28, height: 28)
                                .background(Palette.Status.bad, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .disabled(pm.isStopping)
                        .keyboardShortcut(".", modifiers: .command)
                        .accessibilityIdentifier(AccessibilityID.chatComposerStopButton)
                        .help("Stop response (⌘.)")
                    } else if coldStart {
                        Button { pm.send(app: app) } label: {
                            Label("Load & Send", systemImage: "arrow.up")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(canSend ? Palette.onAccent : Palette.text.opacity(0.62))
                                .padding(.horizontal, 11)
                                .padding(.vertical, 5)
                                .background(canSend ? Palette.accent : Color.primary.opacity(0.11), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .keyboardShortcut(.return, modifiers: .command)
                        .accessibilityIdentifier(AccessibilityID.chatComposerSendButton)
                        .disabled(!canSend || app.showPalette)
                        .help("Load \(model?.alias ?? "model") and send (⌘↩)")
                    } else {
                        Button { pm.send(app: app) } label: {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(canSend ? Palette.onAccent : Palette.text.opacity(0.55))
                                .frame(width: 28, height: 28)
                                .background(canSend ? Palette.accent : Color.primary.opacity(0.11), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .keyboardShortcut(.return, modifiers: .command)
                        .accessibilityIdentifier(AccessibilityID.chatComposerSendButton)
                        .disabled(!canSend || app.showPalette)
                        .help("Send (⌘↩)")
                    }
                }
            }
            .padding(.horizontal, Space.l)
            .padding(.vertical, Space.m)
            .background(Palette.cardFill, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(fieldFocused ? Palette.text.opacity(0.22) : Palette.hairline, lineWidth: fieldFocused ? 1 : 0.75)
            )
            .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: pm.isStreaming)
            .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: coldStart)
            .animation(reduceMotion ? nil : .smooth(duration: 0.16), value: canSend)
        }
        .frame(maxWidth: 740)
        .onAppear { fieldFocused = true }
        .onChange(of: app.showPalette) { wasOpen, isOpen in
            if wasOpen && !isOpen {
                DispatchQueue.main.async { fieldFocused = true }
            }
        }
    }

    private func executorLabel(_ pm: PlaygroundModel) -> String {
        if pm.selectedHarness.isCLI {
            return pm.selectedHarness.label
        }
        var parts = ["Direct"]
        if pm.thinking != .serverDefault { parts.append(pm.thinking.label) }
        if pm.endpoint == .responses { parts.append("Responses") }
        if pm.useSampleTools { parts.append("Tools") }
        return parts.joined(separator: " · ")
    }
}

private struct RequestOptionsPopover: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        @Bindable var pm = app.playground
        let efforts = app.selectedModel?.reasoningEffortOptions.isEmpty == false
            ? (app.selectedModel?.reasoningEffortOptions ?? ["low", "high", "xhigh"])
            : ["low", "medium", "high", "xhigh"]

        VStack(alignment: .leading, spacing: Space.m) {
            HStack {
                Text(pm.selectedHarness.isCLI ? "\(pm.selectedHarness.label) Options" : "Request Options").font(.headline)
                Spacer()
                if !pm.selectedHarness.isCLI && !pm.overrides.isEmpty {
                    Button("Reset") { pm.overrides = SamplingOverrides() }
                        .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                }
            }

            if !pm.selectedHarness.isCLI || pm.selectedHarness == .pi {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Thinking level").sectionLabelStyle()
                    FlowLayout(spacing: 5, lineSpacing: 5) {
                        thinkingPill("Default", active: pm.thinking == .serverDefault) { pm.thinking = .serverDefault }
                        thinkingPill("Off", active: pm.thinking == .off) { pm.thinking = .off }
                        ForEach(efforts, id: \.self) { e in
                            thinkingPill(e, active: pm.thinking == .effort(e)) { pm.thinking = .effort(e) }
                        }
                    }
                }
            }

            if pm.selectedHarness.isCLI {
                let turns = pm.visibleSessionTurns(app: app)
                HStack(spacing: Space.s) {
                    Text(turns > 0 ? "Continuing session · \(turns) \(turns == 1 ? "turn" : "turns")" : "New isolated session")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Palette.text)
                    Spacer()
                    if turns > 0 {
                        Button("Reset Session") { pm.resetHarnessSession() }
                            .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                            .disabled(pm.chatBusy)
                    }
                }
                Text("Runs \(pm.selectedHarness.label) in a private temp session against local oMLX (\(pm.selectedHarness.protocolLabel)) with read-only tools. Your cloud credentials and user configs are never modified.")
                    .font(.caption)
                    .foregroundStyle(Palette.text2)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Endpoint").sectionLabelStyle()
                    TactileSegmentedControl(
                        selection: $pm.endpoint,
                        options: ChatEndpoint.allCases.map { ($0, $0.label) },
                        tint: Palette.compute
                    )
                }

                Toggle(isOn: $pm.useSampleTools) {
                    Text("Attach sample tools (read_file, run_tests)")
                        .font(.callout)
                        .foregroundStyle(Palette.text2)
                }
                .toggleStyle(.switch).tint(Palette.compute)
                .controlSize(.mini)

                Hairline()

                Text("Sampling overrides").sectionLabelStyle()
                HStack {
                    Text("Temperature").font(.caption).foregroundStyle(Palette.text2)
                    Spacer()
                    TextField("server default", value: $pm.overrides.temperature, format: .number)
                        .font(Typo.monoSmall)
                        .textFieldStyle(.plain)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .frame(width: 120)
                        .insetCodeWell(fallbackRadius: Radius.control)
                }
                HStack {
                    Text("Max tokens").font(.caption).foregroundStyle(Palette.text2)
                    Spacer()
                    TextField("server default", value: $pm.overrides.maxTokens, format: .number)
                        .font(Typo.monoSmall)
                        .textFieldStyle(.plain)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .frame(width: 120)
                        .insetCodeWell(fallbackRadius: Radius.control)
                }
            }
        }
        .padding(Space.l)
        .frame(width: 340)
        .background(Palette.cardFill)
    }

    private func thinkingPill(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(active ? .semibold : .medium))
                .foregroundStyle(active ? Palette.text : Palette.text2)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(active ? Palette.thinking.opacity(0.22) : Palette.codeSurface, in: Capsule())
                .overlay(Capsule().strokeBorder(active ? Palette.thinking.opacity(0.55) : Palette.hairline, lineWidth: 0.75))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - SpeedCheckView & BenchmarkView (DiagnosticsSheet)

struct SpeedCheckView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        @Bindable var sc = app.speedCheck
        let selected = app.effectiveSelectedModelID ?? ""
        let alias = ModelAliases.alias(for: selected)
        let baseline = app.experiments.baseline(for: selected)
        let latest = app.experiments.latest(for: selected)
        let isLoaded = app.selectedModel?.loaded == true
        let isLoadingSelected = app.telemetry.busyModels.contains(selected)
        let matchingResult = sc.result?.model == selected ? sc.result : nil
        let runningOtherModel = sc.isRunning && sc.model != nil && sc.model != selected

        ScrollView {
            VStack(alignment: .leading, spacing: Space.l) {
                Text("Runs real API requests against **\(alias)** with your active serving settings. Never unloads models.")
                    .font(.callout).foregroundStyle(Palette.text2)

                HStack(spacing: Space.m) {
                    TactileSegmentedControl(
                        selection: $sc.sampling,
                        options: SamplingMode.allCases.map { ($0, $0.label) },
                        tint: Palette.compute
                    )
                    .disabled(sc.isRunning)

                    Stepper("Runs: \(sc.runs)", value: $sc.runs, in: 1...5)
                        .disabled(sc.isRunning)
                    Spacer()

                    if sc.isRunning {
                        Button("Cancel") { sc.cancel() }
                            .buttonStyle(AlloySecondaryButtonStyle(tint: Palette.Status.bad))
                    } else if isLoaded {
                        Button("Run Speed Check") { app.runSpeedCheck(model: selected) }
                            .buttonStyle(AlloyPrimaryButtonStyle())
                            .disabled(selected.isEmpty)
                    } else {
                        Button {
                            app.loadAndRunSpeedCheck(model: selected)
                        } label: {
                            if isLoadingSelected {
                                HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("Loading…") }
                            } else {
                                Text("Load & Run Speed Check")
                            }
                        }
                        .buttonStyle(AlloyPrimaryButtonStyle())
                        .disabled(selected.isEmpty || isLoadingSelected)
                    }
                }

                if runningOtherModel, let activeModel = sc.model {
                    StatusLine(kind: .busy, text: "Speed Check currently running on \(ModelAliases.alias(for: activeModel))…")
                }

                let showChecklist = (sc.isRunning && sc.model == selected) || (sc.model == selected && sc.steps.contains {
                    if case .pending = $0.state { return false }
                    return true
                })
                if showChecklist {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(sc.steps.enumerated()), id: \.element.id) { idx, step in
                            if idx > 0 { Hairline() }
                            HStack(spacing: Space.s) {
                                stepIcon(step.state)
                                Text(step.title).font(.callout)
                                Spacer()
                                if let detail = stepDetail(step.state) {
                                    Text(detail).font(Typo.monoSmall).foregroundStyle(Palette.text2)
                                }
                            }
                            .padding(.horizontal, Space.m)
                            .padding(.vertical, 9)
                        }
                    }
                    .elevatedCard(radius: Radius.card)
                }

                if let res = matchingResult {
                    VStack(alignment: .leading, spacing: Space.s) {
                        HStack(spacing: Space.xs) {
                            Text("Latest Run · \(alias)").sectionLabelStyle()
                            Text("· \(Fmt.dayTime(res.startedAt))")
                                .font(Typo.monoCaption)
                                .foregroundStyle(Palette.text3)
                        }
                        let ttft = Fmt.durationParts(res.metrics.ttftWarmS)
                        HStack(spacing: Space.l) {
                            MetricCell(label: "Decode", value: Fmt.tps(res.metrics.decodeTPSMedian), unit: "tok/s",
                                       delta: Fmt.delta(res.metrics.decodeTPSMedian, vs: baseline?.metrics.decodeTPSMedian))
                                .frame(maxWidth: .infinity, alignment: .leading)
                            MetricCell(label: "8K Prefill", value: Fmt.tps(res.metrics.prefillTPS8K), unit: "tok/s",
                                       delta: Fmt.delta(res.metrics.prefillTPS8K, vs: baseline?.metrics.prefillTPS8K))
                                .frame(maxWidth: .infinity, alignment: .leading)
                            MetricCell(label: "Warm TTFT", value: ttft.value, unit: ttft.unit,
                                       delta: Fmt.delta(res.metrics.ttftWarmS, vs: baseline?.metrics.ttftWarmS), deltaPositiveIsGood: false)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            MetricCell(label: "Peak oMLX RAM", value: res.metrics.ramGiBPeak.map { String(format: "%.1f", $0) } ?? "—", unit: "GiB",
                                       delta: Fmt.delta(res.metrics.ramGiBPeak, vs: baseline?.metrics.ramGiBPeak), deltaPositiveIsGood: false)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .elevatedCard(radius: Radius.card)
                } else if let latest {
                    VStack(alignment: .leading, spacing: Space.s) {
                        let provenance = [Fmt.dayTime(latest.ts), latest.serverProfile, ModelEntry.speculativeSummary(from: latest.settings)]
                            .compactMap { $0?.isEmpty == false ? $0 : nil }
                            .joined(separator: " · ")
                        HStack(spacing: Space.xs) {
                            Text("Last Recorded · \(alias)").sectionLabelStyle()
                            Text("· \(provenance)")
                                .font(Typo.monoCaption)
                                .foregroundStyle(Palette.text3)
                        }
                        let ttft = Fmt.durationParts(latest.metrics.ttftWarmS)
                        HStack(spacing: Space.l) {
                            MetricCell(label: "Decode", value: Fmt.tps(latest.metrics.decodeTPSMedian), unit: "tok/s")
                                .frame(maxWidth: .infinity, alignment: .leading)
                            MetricCell(label: "8K Prefill", value: Fmt.tps(latest.metrics.prefillTPS8K), unit: "tok/s")
                                .frame(maxWidth: .infinity, alignment: .leading)
                            MetricCell(label: "Warm TTFT", value: ttft.value, unit: ttft.unit)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            MetricCell(label: "Peak oMLX RAM", value: latest.metrics.ramGiBPeak.map { String(format: "%.1f", $0) } ?? "—", unit: "GiB")
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .elevatedCard(radius: Radius.card)
                }
            }
            .padding(Space.xl)
        }
    }

    @ViewBuilder
    private func stepIcon(_ state: SpeedCheckStep.State) -> some View {
        switch state {
        case .pending: Image(systemName: "circle").foregroundStyle(Palette.text3)
        case .running: ProgressView().controlSize(.mini)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(Palette.Status.ok)
        case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(Palette.Status.bad)
        case .skipped: Image(systemName: "minus.circle").foregroundStyle(Palette.text3)
        }
    }

    private func stepDetail(_ state: SpeedCheckStep.State) -> String? {
        switch state {
        case .done(let s), .failed(let s), .skipped(let s): s
        default: nil
        }
    }
}

struct BenchmarkView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        @Bindable var bm = app.benchmark
        ScrollView {
            VStack(alignment: .leading, spacing: Space.l) {
                Banner(tint: Palette.Status.warn) {
                    Text("oMLX's built-in benchmark **unloads all models**, runs **greedy (temperature 0)**, and stalls connected clients until it finishes.")
                }

                HStack {
                    Text("Target: **\(app.selectedModel?.alias ?? "none")**").font(.callout)
                    Spacer()
                    Stepper("Gen: \(bm.generationLength)", value: $bm.generationLength, in: 32...1024, step: 32)
                    if bm.isRunning {
                        Button("Cancel") { bm.cancel(app: app) }
                            .buttonStyle(AlloySecondaryButtonStyle(tint: Palette.Status.bad))
                    } else {
                        Button("Start Benchmark…") { bm.requestStart(app: app) }
                            .buttonStyle(AlloyPrimaryButtonStyle())
                            .disabled(bm.promptLengths.isEmpty || app.selectedModel == nil)
                    }
                }

                FlowLayout(spacing: Space.xs, lineSpacing: Space.xs) {
                    ForEach(BenchConstants.promptLengths, id: \.self) { pp in
                        ToggleChip(title: BenchConstants.label(pp), isOn: Binding(
                            get: { bm.promptLengths.contains(pp) },
                            set: { if $0 { bm.promptLengths.insert(pp) } else { bm.promptLengths.remove(pp) } }
                        ), disabled: bm.isRunning)
                    }
                }

                if let p = bm.progress { StatusLine(kind: .busy, text: "\(p.phase): \(p.message) (\(p.current)/\(p.total))") }
                if let err = bm.error { StatusLine(kind: .bad, text: err) }

                if !bm.results.isEmpty {
                    Hairline()
                    ForEach(bm.results) { r in
                        HStack {
                            Text("\(r.testType) · \(BenchConstants.label(r.pp))").font(Typo.monoSmall).frame(width: 120, alignment: .leading)
                            Text("Prefill \(Fmt.tps(r.processingTPS)) tok/s").font(Typo.monoSmall)
                            Spacer()
                            Text("Decode \(Fmt.tps(r.genTPS)) tok/s").font(Typo.monoSmall.weight(.medium))
                            Text("TTFT \(r.ttftMs.map { Fmt.duration($0 / 1000) } ?? "—")").font(Typo.monoCaption).foregroundStyle(Palette.text2)
                        }
                    }
                }
            }
            .padding(Space.xl)
        }
    }
}
