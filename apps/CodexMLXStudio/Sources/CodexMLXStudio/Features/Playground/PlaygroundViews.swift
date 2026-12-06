import SwiftUI

// MARK: - Canonical Chat Model (always uses app.selectedModel & records modelID per reply!)

struct ChatEntry: Identifiable, Equatable {
    let id = UUID()
    var role: String
    var modelID: String?
    var content: String
    var reasoning: String = ""
    var toolCalls: [ChatToolCall] = []
    var ttft: Double?
    var decodeTPS: Double?
    var completionTokens: Int = 0
    var promptTokens: Int = 0
    var cachedTokens: Int = 0
    var endpoint: ChatEndpoint = .chat
    var validation: Validation?
    var reasoningSeconds: Double?
    var isStreaming = false
    var error: String?
}

@Observable
final class PlaygroundModel {
    var entries: [ChatEntry] = []
    var draftText = ""
    var endpoint: ChatEndpoint = .chat
    var thinking: ThinkingChoice = .effort("high")
    var useSampleTools = false
    var overrides = SamplingOverrides()
    var rawKwargsText = ""
    var lastRawRequest = ""
    private(set) var isStreaming = false
    private(set) var isLoadingModel = false
    private(set) var composerError: String?
    private(set) var liveTTFT: Double?
    private(set) var liveTPS: Double?
    private var activeTask: Task<Void, Never>?
    private var lastPrompt: String?
    private var lastPreset: TestPreset?

    func newChat() {
        stop()
        entries.removeAll()
        lastRawRequest = ""
        lastPreset = nil
        composerError = nil
    }

    func stop() {
        activeTask?.cancel()
        activeTask = nil
        isStreaming = false
        isLoadingModel = false
        if var last = entries.last, last.isStreaming {
            last.isStreaming = false
            entries[entries.count - 1] = last
        }
    }

    func send(app: AppModel) {
        let prompt = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, !isStreaming, !isLoadingModel else { return }
        guard let targetModel = app.selectedModel else {
            composerError = "Select a model in the sidebar first."
            return
        }
        composerError = nil

        // If selected model is cold, load it first while preserving the user's draft in case of error!
        if !targetModel.loaded {
            isLoadingModel = true
            let pinnedID = targetModel.id
            activeTask = Task {
                defer { isLoadingModel = false }
                do {
                    _ = try await app.client.load(pinnedID)
                    await app.telemetry.refreshModels()
                    guard !Task.isCancelled else { return }
                    let textToSend = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !textToSend.isEmpty else { return }
                    draftText = ""
                    lastPrompt = textToSend
                    lastPreset = nil
                    entries.append(ChatEntry(role: "user", content: textToSend, endpoint: endpoint))
                    streamResponse(app: app, pinnedModel: pinnedID, endpoint: endpoint, thinking: thinking,
                                   tools: useSampleTools ? TestPresets.sampleTools : [], preset: nil)
                } catch {
                    if !Task.isCancelled {
                        composerError = "Could not load \(targetModel.alias): \(error.localizedDescription)"
                    }
                }
            }
            return
        }

        draftText = ""
        lastPrompt = prompt
        lastPreset = nil
        entries.append(ChatEntry(role: "user", content: prompt, endpoint: endpoint))
        streamResponse(app: app, pinnedModel: targetModel.id, endpoint: endpoint, thinking: thinking,
                       tools: useSampleTools ? TestPresets.sampleTools : [], preset: nil)
    }

    func rerunLast(app: AppModel) {
        guard !isStreaming, !isLoadingModel else { return }
        if let preset = lastPreset {
            runPreset(preset, app: app)
            return
        }
        guard let prompt = lastPrompt, let pinnedID = app.effectiveSelectedModelID else { return }
        if entries.last?.role == "assistant" { entries.removeLast() }
        if entries.last?.role != "user" { entries.append(ChatEntry(role: "user", content: prompt, endpoint: endpoint)) }
        streamResponse(app: app, pinnedModel: pinnedID, endpoint: endpoint, thinking: thinking,
                       tools: useSampleTools ? TestPresets.sampleTools : [], preset: nil)
    }

    /// Runs a built-in preset WITHOUT mutating the user's manual composer thinking/endpoint/tools settings.
    func runPreset(_ preset: TestPreset, app: AppModel) {
        guard !isStreaming, !isLoadingModel else { return }
        guard let targetModel = app.selectedModel else {
            app.toasts.show("Select a model in the sidebar first.", kind: .warning)
            return
        }
        stop()
        entries.removeAll()
        lastPreset = preset
        composerError = nil

        let turns = preset.initialTurns()
        for t in turns where t.role == "user" {
            entries.append(ChatEntry(role: "user", content: t.content, endpoint: preset.endpoint))
        }
        streamResponse(app: app, pinnedModel: targetModel.id, endpoint: preset.endpoint, thinking: preset.thinking,
                       tools: preset.tools, preset: preset, initialTurns: turns)
    }

    private func streamResponse(app: AppModel, pinnedModel model: String, endpoint: ChatEndpoint, thinking: ThinkingChoice,
                                tools: [ToolSpec], preset: TestPreset?, initialTurns: [ChatTurn]? = nil) {
        isStreaming = true
        liveTTFT = nil
        liveTPS = nil

        let turns: [ChatTurn] = initialTurns ?? entries.map { e in
            ChatTurn(role: e.role, content: e.content, reasoning: e.reasoning.isEmpty ? nil : e.reasoning, toolCalls: e.toolCalls)
        }

        var extraKwargs: [String: JSONValue]?
        if !rawKwargsText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let parsed = try? JSONValue.parse(rawKwargsText), let obj = parsed.object {
            extraKwargs = obj
        }

        var reqSampling = overrides
        if let presetMax = preset?.maxTokens, reqSampling.maxTokens == nil {
            reqSampling.maxTokens = presetMax
        }

        let spec = ChatSpec(endpoint: endpoint, model: model, turns: turns, tools: tools,
                            thinking: thinking, sampling: reqSampling, chatTemplateKwargs: extraKwargs)
        lastRawRequest = spec.body.prettyString

        entries.append(ChatEntry(role: "assistant", modelID: model, content: "", endpoint: endpoint, isStreaming: true))
        let idx = entries.count - 1

        activeTask = Task {
            var reasoningStart: Date?
            var reasoningEnd: Date?
            do {
                let res1 = try await ChatRunner.run(client: app.client, spec: spec) { delta, timing in
                    liveTTFT = timing.ttft
                    liveTPS = timing.rollingTPS
                    switch delta {
                    case .reasoning(let s):
                        if reasoningStart == nil { reasoningStart = Date() }
                        entries[idx].reasoning += s
                    case .content(let s):
                        if reasoningStart != nil && reasoningEnd == nil { reasoningEnd = Date() }
                        entries[idx].content += s
                    default: break
                    }
                }
                let out1 = res1.outcome
                entries[idx].isStreaming = false
                entries[idx].ttft = res1.ttft
                entries[idx].decodeTPS = res1.decodeTPS
                entries[idx].completionTokens = out1.usage?.completionTokens ?? 0
                entries[idx].promptTokens = out1.usage?.promptTokens ?? 0
                entries[idx].cachedTokens = out1.usage?.cachedTokens ?? 0
                entries[idx].toolCalls = out1.toolCalls
                if let rs = reasoningStart {
                    entries[idx].reasoningSeconds = (reasoningEnd ?? Date()).timeIntervalSince(rs)
                }
                app.telemetry.lastRequest = RequestMetrics(ttft: res1.ttft, decodeTPS: res1.decodeTPS, model: model, endpoint: endpoint, date: Date())

                if let preset {
                    var runs = [res1]
                    if let followUp = preset.followUp {
                        entries.append(ChatEntry(role: "user", content: followUp, endpoint: endpoint))
                        var followTurns = turns
                        followTurns.append(ChatTurn(role: "assistant", content: entries[idx].content,
                                                    reasoning: entries[idx].reasoning.isEmpty ? nil : entries[idx].reasoning))
                        followTurns.append(ChatTurn(role: "user", content: followUp))
                        let spec2 = ChatSpec(endpoint: endpoint, model: model, turns: followTurns, tools: tools,
                                             thinking: thinking, sampling: reqSampling, chatTemplateKwargs: extraKwargs)
                        entries.append(ChatEntry(role: "assistant", modelID: model, content: "", endpoint: endpoint, isStreaming: true))
                        let idx2 = entries.count - 1
                        let res2 = try await ChatRunner.run(client: app.client, spec: spec2) { delta, timing in
                            liveTTFT = timing.ttft
                            liveTPS = timing.rollingTPS
                            switch delta {
                            case .reasoning(let s): entries[idx2].reasoning += s
                            case .content(let s): entries[idx2].content += s
                            default: break
                            }
                        }
                        entries[idx2].isStreaming = false
                        entries[idx2].ttft = res2.ttft
                        entries[idx2].decodeTPS = res2.decodeTPS
                        entries[idx2].completionTokens = res2.outcome.usage?.completionTokens ?? 0
                        entries[idx2].promptTokens = res2.outcome.usage?.promptTokens ?? 0
                        entries[idx2].cachedTokens = res2.outcome.usage?.cachedTokens ?? 0
                        entries[idx2].toolCalls = res2.outcome.toolCalls
                        runs.append(res2)
                        entries[idx2].validation = preset.validate(runs)
                    } else {
                        entries[idx].validation = preset.validate(runs)
                    }
                }
            } catch {
                entries[idx].isStreaming = false
                if !Task.isCancelled { entries[idx].error = error.localizedDescription }
            }
            isStreaming = false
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
        previouslyLoaded = app.telemetry.loadedModels.map(\.id)
        results.removeAll()
        error = nil
        isRunning = true
        let req = BenchmarkRequest(modelID: model, promptLengths: promptLengths.sorted(),
                                   generationLength: generationLength, batchSizes: batchSizes.sorted(),
                                   contextProfile: contextProfile, warmupMode: warmupMode)
        task = Task {
            do {
                let started = try await app.client.benchStart(req)
                guard let id = started["bench_id"]?.string ?? started["id"]?.string else {
                    throw OMLXError.invalidResponse("No bench_id returned")
                }
                benchID = id
                for try await ev in await app.client.benchStream(id) {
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
                if !previouslyLoaded.isEmpty {
                    let toReload = previouslyLoaded
                    app.toasts.show("Benchmark finished.", kind: .success, actionTitle: "Reload prior models", duration: .seconds(10)) {
                        for mid in toReload { app.load(mid) }
                    }
                }
            } catch {
                self.error = error.localizedDescription
            }
            isRunning = false
            progress = nil
        }
    }

    func cancel(app: AppModel) {
        task?.cancel()
        if let id = benchID { Task { try? await app.client.benchCancel(id) } }
        isRunning = false
    }
}

// MARK: - Canonical Chat View (Single Calm Composer, Try a Prompt menu, Request Options popover, Inspect Prompt sheet)

struct PlaygroundView: View {
    @Environment(AppModel.self) private var app
    @State private var showOptions = false
    @State private var autoFollow = true
    @State private var lastScrollAt = Date.distantPast

    var body: some View {
        let pm = app.playground
        let model = app.selectedModel

        VStack(spacing: 0) {
            // Sleek Chat top ribbon
            HStack(spacing: Space.s) {
                if let model {
                    HStack(spacing: 7) {
                        Circle()
                            .fill(model.loaded ? Palette.live : Color.clear)
                            .overlay(Circle().stroke(model.loaded ? Palette.live : Palette.text3, lineWidth: 1.25))
                            .frame(width: 7.5, height: 7.5)
                        Text(model.alias).font(.callout.weight(.semibold))
                        Text(ModelMetadataBadge.quant(for: model.id))
                            .font(Typo.monoCaption)
                            .foregroundStyle(Palette.text2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Palette.fill, in: Capsule())
                        if let ctx = model.contextWindow {
                            Text(Fmt.context(ctx))
                                .font(Typo.monoCaption)
                                .foregroundStyle(Palette.text2)
                        }
                    }
                    .accessibilityIdentifier(AccessibilityID.chatModelPill)
                }
                Spacer(minLength: Space.m)

                Menu {
                    ForEach(TestPresets.all) { preset in
                        Button(preset.title) { pm.runPreset(preset, app: app) }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "sparkles").font(.caption).foregroundStyle(Palette.accent)
                        Text("Run Sample").font(.caption.weight(.medium)).foregroundStyle(Palette.text)
                        Image(systemName: "chevron.down").font(.system(size: 8.5, weight: .semibold)).foregroundStyle(Palette.text2)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4.5)
                    .background(Palette.fill, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 0.75))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityIdentifier(AccessibilityID.chatRunSampleMenu)
                .disabled(!app.phase.isRunning || pm.isStreaming || pm.isLoadingModel)

                Button {
                    if !pm.entries.isEmpty {
                        app.templates.importFromPlayground(pm.entries)
                    }
                    app.showTemplateInspector = true
                } label: {
                    Label("Inspect Prompt…", systemImage: "doc.text.magnifyingglass")
                }
                .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                .fixedSize()
                .accessibilityIdentifier(AccessibilityID.chatInspectPromptButton)
                .disabled(model == nil)

                if !pm.entries.isEmpty {
                    Button {
                        pm.newChat()
                    } label: {
                        Label("New Chat", systemImage: "square.and.pencil")
                    }
                    .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                    .fixedSize()
                    .accessibilityIdentifier(AccessibilityID.chatNewChatButton)
                }
            }
            .padding(.horizontal, Space.xl)
            .padding(.vertical, Space.m)
            Hairline()

            if !app.phase.isRunning {
                ServerOfflineEmptyState()
            } else {
                Group {
                    if pm.entries.isEmpty {
                        ChatStarterDeck(model: model, pm: pm)
                    } else {
                        ScrollViewReader { proxy in
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: Space.xl) {
                                    ForEach(pm.entries) { entry in
                                        ChatMessageRow(entry: entry).id(entry.id)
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
                            .onScrollGeometryChange(for: Bool.self) { geo in
                                let maxOffset = max(0, geo.contentSize.height - geo.containerSize.height)
                                return maxOffset - geo.contentOffset.y < 80
                            } action: { _, nearBottom in
                                autoFollow = nearBottom
                            }
                            .onChange(of: pm.entries.count) { _, _ in
                                autoFollow = true
                                lastScrollAt = Date()
                                proxy.scrollTo("__bottom__", anchor: .bottom)
                            }
                            .onChange(of: pm.entries.last?.content.count) { _, _ in
                                throttledScroll(proxy: proxy)
                            }
                            .onChange(of: pm.entries.last?.reasoning.count) { _, _ in
                                throttledScroll(proxy: proxy)
                            }
                        }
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
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AccessibilityID.chatScreen)
    }

    private func throttledScroll(proxy: ScrollViewProxy) {
        guard autoFollow else { return }
        let now = Date()
        if now.timeIntervalSince(lastScrollAt) >= 0.065 {
            lastScrollAt = now
            proxy.scrollTo("__bottom__", anchor: .bottom)
        }
    }
}

// MARK: - T3-Inspired Inviting 2×2 Chat Starter Deck

private struct ChatStarterDeck: View {
    @Environment(AppModel.self) private var app
    @Environment(\.colorScheme) private var scheme
    let model: ModelEntry?
    let pm: PlaygroundModel
    @State private var hoveredIdx: Int?

    private struct StarterItem: Identifiable {
        let id: Int
        let title: String
        let subtitle: String
        let symbol: String
        let tint: Color
        let action: @MainActor (AppModel, PlaygroundModel) -> Void
    }

    var body: some View {
        let starters = makeStarters()
        let cols = [GridItem(.flexible(), spacing: Space.m), GridItem(.flexible(), spacing: Space.m)]

        VStack(spacing: Space.xl) {
            Spacer(minLength: Space.m)

            // Model Crest with soft ambient copper/teal crown halo
            ZStack {
                RadialGradient(
                    colors: [
                        Palette.accent.opacity(scheme == .dark ? 0.16 : 0.08),
                        Palette.compute.opacity(scheme == .dark ? 0.06 : 0.03),
                        .clear
                    ],
                    center: .center,
                    startRadius: 6,
                    endRadius: 95
                )
                .frame(width: 260, height: 200)

                VStack(spacing: Space.s) {
                    EmblemBadge(
                        monogram: model.map { ModelMetadataBadge.quant(for: $0.id) } ?? "MLX",
                        tint: model?.loaded == true ? Palette.live : Palette.accent,
                        size: 46
                    )
                    Text(model?.alias ?? "Chat with your model")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(Palette.text)
                    HStack(spacing: Space.s) {
                        if let spec = model?.speculativeBadge {
                            Text(spec).font(Typo.monoCaption).foregroundStyle(Palette.thinking)
                            Text("·").foregroundStyle(Palette.text3)
                        }
                        if let ctx = model?.contextWindow {
                            Text("\(Fmt.context(ctx)) context").font(Typo.monoCaption).foregroundStyle(Palette.text2)
                            Text("·").foregroundStyle(Palette.text3)
                        }
                        Text("Thinking: \(pm.thinking.label)").font(Typo.monoCaption).foregroundStyle(Palette.text2)
                    }
                }
            }

            // 2×2 Tactile Prompt Cards
            LazyVGrid(columns: cols, spacing: Space.m) {
                ForEach(starters) { item in
                    let hovered = hoveredIdx == item.id
                    Button {
                        item.action(app, pm)
                    } label: {
                        HStack(alignment: .center, spacing: Space.m) {
                            EmblemBadge(symbol: item.symbol, tint: item.tint, size: 32)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title)
                                    .font(.callout.weight(.semibold))
                                    .foregroundStyle(Palette.text)
                                    .lineLimit(1)
                                Text(item.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(Palette.text2)
                                    .lineLimit(2)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(Space.m)
                        .frame(minHeight: 68, alignment: .leading)
                        .background(
                            hovered ? Palette.cardElevated : Palette.cardFill,
                            in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                                .strokeBorder(hovered ? item.tint.opacity(0.45) : Palette.hairline, lineWidth: 0.75)
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier(AccessibilityID.chatStarterCard(item.id))
                    .onHover { hoveredIdx = $0 ? item.id : (hoveredIdx == item.id ? nil : hoveredIdx) }
                    .disabled(pm.isStreaming || pm.isLoadingModel)
                }
            }
            .frame(maxWidth: 660)

            Spacer(minLength: Space.m)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, Space.xl)
    }

    private func makeStarters() -> [StarterItem] {
        let presets = TestPresets.all
        return [
            StarterItem(
                id: 0,
                title: "Write a Python LRU cache",
                subtitle: "Implement O(1) get/put with clean type hints & tests",
                symbol: "chevron.left.forwardslash.chevron.right",
                tint: Palette.accent
            ) { _, pm in
                pm.draftText = "Write a concise Python LRU cache class with O(1) get and put using OrderedDict, plus a short pytest test."
            },
            StarterItem(
                id: 1,
                title: "Check tool-call JSON",
                subtitle: "Verify strict function-calling schema & argument parsing",
                symbol: "curlybraces",
                tint: Palette.offload
            ) { app, pm in
                if let p = presets.first(where: { $0.id == "tool-sanity" }) ?? presets.first {
                    pm.runPreset(p, app: app)
                }
            },
            StarterItem(
                id: 2,
                title: "Compare cold & warm cache",
                subtitle: "Multi-turn prompt verifying oMLX KV prefix cache hit",
                symbol: "bolt.fill",
                tint: Palette.live
            ) { app, pm in
                if let p = presets.first(where: { $0.id == "cache-hit" }) ?? presets.last {
                    pm.runPreset(p, app: app)
                }
            },
            StarterItem(
                id: 3,
                title: "Try Codex Responses API",
                subtitle: "Test /v1/responses reasoning + coding round-trip",
                symbol: "brain.head.profile",
                tint: Palette.thinking
            ) { app, pm in
                if let p = presets.first(where: { $0.endpoint == .responses }) ?? presets.dropFirst().first {
                    pm.runPreset(p, app: app)
                }
            },
        ]
    }
}

private struct ChatMessageRow: View {
    let entry: ChatEntry
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expandedThinking = false
    @State private var expandedLongPrompt = false

    var body: some View {
        if entry.role == "user" {
            // T3 Code style: compact trailing Copper-tinted user bubble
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
                .background(Palette.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: Radius.panel, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Radius.panel, style: .continuous).strokeBorder(Palette.accent.opacity(0.28), lineWidth: 0.75))
            }
        } else {
            // Editorial open assistant prose directly on the canvas
            VStack(alignment: .leading, spacing: Space.s) {
                HStack(spacing: Space.s) {
                    EmblemBadge(
                        monogram: entry.modelID.map { ModelMetadataBadge.quant(for: $0) } ?? "AI",
                        tint: Palette.compute,
                        size: 20
                    )
                    Text(entry.modelID.map { ModelAliases.alias(for: $0) } ?? "Assistant")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Palette.text)
                    if let mid = entry.modelID, ModelAliases.alias(for: mid) != mid {
                        Text(mid).font(Typo.monoCaption).foregroundStyle(Palette.text3)
                    }
                    Hairline()
                }

                if entry.isStreaming && entry.content.isEmpty && entry.reasoning.isEmpty {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("Prefilling prompt…")
                            .font(.callout)
                            .foregroundStyle(Palette.text2)
                    }
                    .padding(.vertical, 2)
                }

                if !entry.reasoning.isEmpty {
                    DisclosureGroup(isExpanded: Binding(
                        get: { entry.isStreaming && entry.content.isEmpty ? true : expandedThinking },
                        set: { expandedThinking = $0 }
                    )) {
                        Text(entry.reasoning)
                            .font(.callout).foregroundStyle(Palette.text2)
                            .textSelection(.enabled)
                            .padding(.leading, Space.m)
                            .overlay(alignment: .leading) {
                                Rectangle().fill(Palette.thinking.opacity(0.65)).frame(width: 2)
                            }
                            .padding(.top, Space.xs)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "brain.head.profile")
                                .font(.caption)
                                .foregroundStyle(Palette.thinking)
                            if entry.isStreaming && entry.content.isEmpty {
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
                    .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: entry.content.isEmpty)
                }

                if !entry.content.isEmpty {
                    MarkdownMessageView(text: entry.content)
                }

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

                if let err = entry.error { StatusLine(kind: .bad, text: err) }

                if !entry.isStreaming {
                    HStack(spacing: Space.s) {
                        if let v = entry.validation {
                            Badge(text: v.passed ? "✓ PASS" : "✗ FAIL", tint: v.passed ? Palette.live : Palette.Status.bad, help: v.detail)
                            Text(v.detail).font(Typo.monoCaption).foregroundStyle(Palette.text2).lineLimit(1)
                        }
                        if let ttft = entry.ttft {
                            Text("First output \(Fmt.duration(ttft))").font(Typo.monoCaption.monospacedDigit()).foregroundStyle(Palette.text2)
                        }
                        if let tps = entry.decodeTPS {
                            Text("· \(Fmt.tps(tps)) tok/s").font(Typo.monoCaption.weight(.semibold).monospacedDigit()).foregroundStyle(Palette.compute)
                        }
                        if entry.completionTokens > 0 {
                            Text("· \(Fmt.grouped(entry.completionTokens)) tok").font(Typo.monoCaption.monospacedDigit()).foregroundStyle(Palette.text2)
                        }
                        if entry.cachedTokens > 0 {
                            let pct = entry.promptTokens > 0 ? Int((Double(entry.cachedTokens) / Double(entry.promptTokens) * 100).rounded()) : 100
                            Badge(text: "\(pct)% KV cached (\(Fmt.grouped(entry.cachedTokens)))", tint: Palette.live)
                        }
                        Spacer()
                        CopyButton(value: entry.content)
                    }
                }
            }
        }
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

private struct FloatingComposer: View {
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var fieldFocused: Bool
    @Binding var showOptions: Bool

    var body: some View {
        @Bindable var pm = app.playground
        let model = app.selectedModel
        let canSend = !pm.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && model != nil && !pm.isLoadingModel
        let coldStart = (model != nil && model?.loaded == false)

        VStack(alignment: .leading, spacing: Space.xs) {
            if let err = pm.composerError {
                StatusLine(kind: .bad, text: err)
                    .padding(.horizontal, Space.m)
            }

            // ONE unified Liquid Glass floating composer capsule with focus ring & Alloy Copper send orb
            VStack(spacing: Space.s) {
                TextField(
                    "",
                    text: $pm.draftText,
                    prompt: Text("Message \(model?.alias ?? "model")…").foregroundStyle(Palette.text2),
                    axis: .vertical
                )
                .textFieldStyle(.plain)
                .font(.body)
                .lineLimit(1...6)
                .focused($fieldFocused)
                .accessibilityIdentifier(AccessibilityID.chatComposerInput)
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: Space.s) {
                    Button {
                        showOptions.toggle()
                    } label: {
                        HStack(spacing: 5) {
                            Circle().fill(Palette.thinking).frame(width: 6, height: 6)
                            Text("Thinking · \(pm.thinking.label)")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(Palette.text)
                            Image(systemName: "slider.horizontal.3")
                                .font(.caption2)
                                .foregroundStyle(Palette.text2)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(Palette.fill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier(AccessibilityID.chatComposerOptions)
                    .popover(isPresented: $showOptions, arrowEdge: .top) {
                        RequestOptionsPopover().environment(app)
                    }

                    Spacer()

                    if pm.isLoadingModel {
                        HStack(spacing: 5) {
                            ProgressView().controlSize(.mini)
                            Text("Loading \(model?.alias ?? "model")…")
                                .font(Typo.monoCaption)
                                .foregroundStyle(Palette.text2)
                        }
                    } else if pm.isStreaming {
                        HStack(spacing: 5) {
                            Circle().fill(Palette.live).frame(width: 6, height: 6)
                            if let ttft = pm.liveTTFT {
                                Text("First output \(Fmt.duration(ttft)) · generating")
                                    .font(Typo.monoCaption.monospacedDigit())
                                    .foregroundStyle(Palette.compute)
                                    .contentTransition(.numericText())
                            } else {
                                Text("Prefilling…")
                                    .font(Typo.monoCaption)
                                    .foregroundStyle(Palette.text2)
                            }
                        }
                    } else {
                        Text("⌘↩")
                            .font(Typo.kbdCap)
                            .foregroundStyle(Palette.text.opacity(canSend ? 0.72 : 0.45))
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
                        .disabled(!canSend)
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
                        .disabled(!canSend)
                        .help("Send (⌘↩)")
                    }
                }
            }
            .padding(.horizontal, Space.l)
            .padding(.vertical, Space.m)
            .chromeGlass(RoundedRectangle(cornerRadius: 20, style: .continuous), interactive: true)
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(fieldFocused ? Palette.accent.opacity(0.45) : Palette.hairline.opacity(0.6), lineWidth: fieldFocused ? 1 : 0.6)
            )
            .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: pm.isStreaming)
            .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: coldStart)
            .animation(reduceMotion ? nil : .smooth(duration: 0.16), value: canSend)
        }
        .frame(maxWidth: 740)
        .onAppear { fieldFocused = true }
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
                EmblemBadge(symbol: "slider.horizontal.3", tint: Palette.thinking, size: 24)
                Text("Request Options").font(.headline)
                Spacer()
                if !pm.overrides.isEmpty {
                    Button("Reset") { pm.overrides = SamplingOverrides() }
                        .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                }
            }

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
            .toggleStyle(.switch).tint(Palette.accent)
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
        let baseline = app.experiments.baseline(for: selected)

        ScrollView {
            VStack(alignment: .leading, spacing: Space.l) {
                Text("Runs real API requests against **\(ModelAliases.alias(for: selected))** with your active serving settings. Never unloads models.")
                    .font(.callout).foregroundStyle(Palette.text2)

                HStack(spacing: Space.m) {
                    TactileSegmentedControl(
                        selection: $sc.sampling,
                        options: SamplingMode.allCases.map { ($0, $0.label) },
                        tint: Palette.compute
                    )

                    Stepper("Runs: \(sc.runs)", value: $sc.runs, in: 1...5)
                    Spacer()

                    if sc.isRunning {
                        Button("Cancel") { sc.cancel() }
                            .buttonStyle(AlloySecondaryButtonStyle(tint: Palette.Status.bad))
                    } else {
                        Button("Run Speed Check") { app.runSpeedCheck(model: selected) }
                            .buttonStyle(AlloyPrimaryButtonStyle())
                    }
                }

                Hairline()

                VStack(alignment: .leading, spacing: Space.s) {
                    ForEach(sc.steps) { step in
                        HStack(spacing: Space.s) {
                            stepIcon(step.state)
                            Text(step.title).font(.callout)
                            Spacer()
                            if let detail = stepDetail(step.state) {
                                Text(detail).font(Typo.monoSmall).foregroundStyle(Palette.text2)
                            }
                        }
                        .padding(.vertical, 3)
                    }
                }

                if let res = sc.result {
                    Hairline()
                    HStack(spacing: Space.xl) {
                        MetricCell(label: "Decode", value: Fmt.tps(res.metrics.decodeTPSMedian), unit: "tok/s",
                                   delta: Fmt.delta(res.metrics.decodeTPSMedian, vs: baseline?.metrics.decodeTPSMedian))
                        MetricCell(label: "Prefill 8K", value: Fmt.tps(res.metrics.prefillTPS8K), unit: "tok/s",
                                   delta: Fmt.delta(res.metrics.prefillTPS8K, vs: baseline?.metrics.prefillTPS8K))
                        MetricCell(label: "TTFT Warm", value: Fmt.duration(res.metrics.ttftWarmS),
                                   delta: Fmt.delta(res.metrics.ttftWarmS, vs: baseline?.metrics.ttftWarmS), deltaPositiveIsGood: false)
                        MetricCell(label: "Peak RAM", value: res.metrics.ramGiBPeak.map { String(format: "%.1f", $0) } ?? "—", unit: "GiB",
                                   delta: Fmt.delta(res.metrics.ramGiBPeak, vs: baseline?.metrics.ramGiBPeak), deltaPositiveIsGood: false)
                    }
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
                        Button("Cancel") { bm.cancel(app: app) }.chromeButton()
                    } else {
                        Button("Start Benchmark…") { bm.requestStart(app: app) }
                            .primaryChromeButton()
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
