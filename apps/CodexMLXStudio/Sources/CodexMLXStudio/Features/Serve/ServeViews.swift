import AppKit
import SwiftUI

// MARK: - Main Model Page (Ultra-Calm, Zero Conflict Buttons)

struct ServeView: View {
    @Environment(AppModel.self) private var app
    @State private var applyingModelID: String?

    var body: some View {
        let t = app.telemetry
        let model = app.selectedModel

        Group {
            if !app.phase.isRunning && !app.phase.isStarting {
                ServerOfflineEmptyState()
            } else if let model {
                ScrollView {
                    VStack(alignment: .leading, spacing: Space.l) {
                        if case .failed(let message, _) = app.phase {
                            Banner(tint: Palette.Status.bad, symbol: "xmark.octagon.fill") {
                                Text(message).font(Typo.monoCaption)
                            }
                        }

                        ModelHeroCockpitCard(model: model, applyingModelID: $applyingModelID)

                        // Active request telemetry bar when THIS model is generating or prefilling
                        if let active = t.stats?.activeModels.models.first(where: { $0.id == model.id }),
                           (!active.generating.isEmpty || !active.prefilling.isEmpty) {
                            ModelActiveStrip(active: active)
                        }

                        ModelTelemetryPanel(model: model)
                    }
                    .frame(maxWidth: 820, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, Space.xxl)
                    .padding(.vertical, Space.xl)
                }
                .softTopScrollEdge()
                .accessibilityIdentifier(AccessibilityID.modelsScreen)
            } else {
                EmptyState(
                    symbol: "cube",
                    title: "No models in your library",
                    message: "Search and mount an Apple Silicon MLX model from Hugging Face."
                ) {
                    Button("Discover models…") { app.showModelBrowser = true }
                        .buttonStyle(AlloyPrimaryButtonStyle())
                }
            }
        }
    }
}

// MARK: - Hero Cockpit Card (Atmospheric Alloy Glow + 108pt Memory Ring + Checkpoint Split + Harness Quick-Jump)

private struct ModelHeroCockpitCard: View {
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var loadCompletedPulse = 0
    let model: ModelEntry
    @Binding var applyingModelID: String?

    var body: some View {
        let isApplyingThis = applyingModelID == model.id
        let busy = app.telemetry.busyModels.contains(model.id) || model.isLoading || isApplyingThis
        let guardBytes = app.telemetry.guardBytes > 0 ? app.telemetry.guardBytes : SystemSampler.metalCap
        let guardGB = Double(guardBytes) / Fmt.gib
        let suggestion = SuggestedSpec.forModel(model, guardGB: guardGB, draftsDir: app.draftsDir)
        let matchesSuggested = suggestion?.matches(model: model, draftsDir: app.draftsDir) ?? false
        let otherLoaded = app.telemetry.loadedModels.first { $0.id != model.id }
        let otherLoadedBytes = app.telemetry.loadedModels
            .filter { $0.id != model.id }
            .reduce(Int64(0)) { $0 + $1.estimatedRamBytes }
        let physicalGB = Int((Double(ProcessInfo.processInfo.physicalMemory) / Fmt.gib).rounded())
        let quant = ModelMetadataBadge.quant(for: model.id)

        VStack(alignment: .leading, spacing: Space.l) {
            // Top Split: Model Identity & Actions (left) + 108pt Unified Memory Ring (right)
            HStack(alignment: .center, spacing: Space.xl) {
                VStack(alignment: .leading, spacing: Space.m) {
                    // Emblem + Title + Copyable ID
                    HStack(alignment: .center, spacing: Space.m) {
                        EmblemBadge(
                            monogram: quant,
                            tint: model.loaded ? Palette.live : Palette.accent,
                            size: 42
                        )
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: Space.s) {
                                Text(model.alias)
                                    .font(Typo.displayTitle)
                                    .foregroundStyle(Palette.text)
                                if model.loaded {
                                    Badge(text: "Loaded", tint: Palette.live)
                                        .symbolEffect(.bounce, value: loadCompletedPulse)
                                } else {
                                    Badge(text: "Not loaded", tint: Palette.text2)
                                }
                                if model.isDefault {
                                    Badge(text: "★ Default", tint: Palette.text2, help: "Active server default model")
                                }
                            }
                            HStack(spacing: Space.s) {
                                Text(model.id)
                                    .font(Typo.monoSmall)
                                    .foregroundStyle(Palette.text2)
                                    .textSelection(.enabled)
                                CopyButton(value: model.id)
                                Text("· Apple Silicon \(physicalGB) GB")
                                    .font(Typo.monoCaption)
                                    .foregroundStyle(Palette.text3)
                            }
                        }
                    }

                    // Hardware-aware optimal recommendation strip
                    if let suggestion {
                        HStack(spacing: 6) {
                            Image(systemName: matchesSuggested ? "checkmark.seal.fill" : "wand.and.stars")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(matchesSuggested ? Palette.live : Palette.accent)
                            Text(matchesSuggested
                                 ? "Optimal for this Mac (\(Int(guardGB.rounded())) GiB limit): \(suggestion.summary)"
                                 : "Suggested for \(Int(guardGB.rounded())) GiB limit: \(suggestion.summary)")
                                .font(.callout)
                                .foregroundStyle(Palette.text2)
                        }
                    } else {
                        Text("Custom checkpoint — loads with the checkpoint's built-in defaults.")
                            .font(.callout)
                            .foregroundStyle(Palette.text2)
                    }

                    // Inline load error with 1-click swap if another model occupies RAM (HTTP 507)
                    if let loadErr = app.telemetry.loadErrors[model.id] {
                        VStack(alignment: .leading, spacing: Space.s) {
                            StatusLine(kind: .bad, text: loadErr)
                            if let otherLoaded {
                                Button {
                                    unloadAndLoad(unloadID: otherLoaded.id, suggestion: suggestion)
                                } label: {
                                    Label("Unload \(otherLoaded.alias) & Load \(model.alias)", systemImage: "arrow.triangle.2.circlepath")
                                }
                                .buttonStyle(AlloySecondaryButtonStyle(compact: true, tint: Palette.accent))
                                .disabled(busy)
                            }
                        }
                    }

                    // State-driven Action Row (Alloy Copper Primary CTA)
                    HStack(spacing: Space.s) {
                        if !model.loaded {
                            Button {
                                if let suggestion, !matchesSuggested {
                                    applyAndLoad(suggestion, shouldLoad: true)
                                } else {
                                    loadDirectly()
                                }
                            } label: {
                                if busy {
                                    HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("Loading…") }
                                } else if suggestion != nil {
                                    Label(matchesSuggested ? "Load Model" : "Load with Suggested Settings", systemImage: "bolt.fill")
                                } else {
                                    Label("Load with Model Defaults", systemImage: "bolt.fill")
                                }
                            }
                            .buttonStyle(AlloyPrimaryButtonStyle())
                            .accessibilityIdentifier(AccessibilityID.modelsPrimaryCTA)
                            .disabled(busy)
                        } else if let suggestion, !matchesSuggested {
                            Button {
                                applyAndLoad(suggestion, shouldLoad: true)
                            } label: {
                                if busy {
                                    HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("Reloading…") }
                                } else {
                                    Label("Apply Suggested Settings & Reload", systemImage: "wand.and.stars")
                                }
                            }
                            .buttonStyle(AlloyPrimaryButtonStyle())
                            .accessibilityIdentifier(AccessibilityID.modelsPrimaryCTA)
                            .disabled(busy)
                        } else {
                            Button {
                                app.open(.playground)
                            } label: {
                                Label("Open in Chat", systemImage: "text.bubble.fill")
                            }
                            .buttonStyle(AlloyPrimaryButtonStyle())
                            .accessibilityIdentifier(AccessibilityID.modelsChatButton)
                        }

                        if !model.isDefault {
                            Button("Set as Default") {
                                app.setDefault(model.id)
                            }
                            .buttonStyle(AlloySecondaryButtonStyle())
                            .disabled(busy)
                        }

                        Button {
                            app.showModelSettings = true
                        } label: {
                            Label("Settings", systemImage: "slider.horizontal.3")
                        }
                        .buttonStyle(AlloySecondaryButtonStyle())
                        .accessibilityIdentifier(AccessibilityID.modelsSettingsButton)

                        Menu {
                            Button("Model Settings…") { app.showModelSettings = true }
                            Button("Inspect Prompt Template…") { app.showTemplateInspector = true }
                            Button("Diagnostics & Benchmarks…") { app.showDiagnostics = true }
                            if !model.modelPath.isEmpty {
                                Divider()
                                Button("Reveal in Finder") { app.revealInFinder(model.modelPath) }
                            }
                            if model.loaded {
                                Divider()
                                Button("Unload \(model.alias)", role: .destructive) { app.unload(model.id) }
                            }
                            Divider()
                            Button("Move \(model.alias) to Trash…", role: .destructive) { app.requestDeleteModel(model) }
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(Palette.text2)
                                .frame(width: 30, height: 29)
                                .background(Palette.fill, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).strokeBorder(Palette.hairline.opacity(0.85), lineWidth: 0.75))
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .accessibilityIdentifier(AccessibilityID.modelsOverflowMenu)
                        .accessibilityLabel("More model actions")
                        .help("More actions for \(model.alias)")
                    }
                    .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: model.loaded)
                    .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: busy)
                }

                Spacer(minLength: Space.m)

                // Signature Apple Silicon Unified Memory Ring (108pt)
                VStack(spacing: 6) {
                    MemoryRingGauge(
                        primaryBytes: model.estimatedRamBytes,
                        otherBytes: otherLoadedBytes,
                        totalBudgetUsedBytes: model.loaded && app.telemetry.modelMemory > 0 ? app.telemetry.modelMemory : nil,
                        isLoaded: model.loaded,
                        limitBytes: guardBytes,
                        size: 108,
                        lineWidth: 9.5,
                        primaryTint: model.loaded ? Palette.compute : Palette.text3,
                        showCenterText: true
                    )
                    .accessibilityIdentifier(AccessibilityID.modelsMemoryRing)

                    Text(model.loaded ? "Current model RAM" : (otherLoadedBytes > 0 ? "Projected total RAM" : "Estimated RAM"))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Palette.text2)
                }
            }

            // Separate Checkpoint Split Scale (keeps PLE SSD bytes completely distinct from Unified RAM!)
            if model.pleSupported {
                Hairline()
                let ramEst = model.pleSSD && model.pleMmapBytes > 0 ? model.pleMmapBytes : model.estimatedRamBytes
                let ssdOffload = model.pleSSD ? max(0, model.diskFootprintBytes - ramEst) : 0
                CheckpointSplitBar(ramBytes: ramEst, ssdBytes: ssdOffload, isPLEOffload: model.pleSSD)
                    .accessibilityIdentifier(AccessibilityID.modelsCheckpointBar)
            }

            // State-driven Quick-Jump Harness Strip (opens Connect directly on that harness & model)
            if model.loaded {
                Hairline()
                HStack(spacing: Space.s) {
                    Text("Connect to")
                        .sectionLabelStyle()
                        .padding(.trailing, 4)

                    ForEach(ConnectClientTab.allCases) { tab in
                        let meta = HarnessIdentity.info(for: tab)
                        Button {
                            app.connect.selectedTab = tab
                            app.open(.connect)
                        } label: {
                            HStack(spacing: 5) {
                                Text(meta.monogram)
                                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(Palette.text2)
                                    .frame(width: 18, height: 18)
                                    .background(Palette.fill, in: RoundedRectangle(cornerRadius: 4.5, style: .continuous))
                                Text(tab.label)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(Palette.text)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Palette.codeSurface, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 0.6))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier(AccessibilityID.modelsHarnessJump(tab.rawValue))
                    }
                    Spacer()
                }
            }
        }
        .padding(Space.xl)
        .elevatedCard(radius: Radius.panel)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AccessibilityID.modelsHeroCard)
        .onChange(of: model.loaded) { oldVal, newVal in
            if !oldVal && newVal && !reduceMotion { loadCompletedPulse += 1 }
        }
    }

    private func loadDirectly() {
        let targetID = model.id
        applyingModelID = targetID
        app.telemetry.loadErrors[targetID] = nil
        Task {
            defer { if applyingModelID == targetID { applyingModelID = nil } }
            do {
                _ = try await app.client.load(targetID)
                await app.telemetry.refreshModels()
                app.toasts.show("Loaded \(model.alias)", kind: .success)
            } catch let err as OMLXError {
                app.telemetry.loadErrors[targetID] = err.localizedDescription
            } catch {
                app.telemetry.loadErrors[targetID] = error.localizedDescription
            }
        }
    }

    private func applyAndLoad(_ spec: SuggestedSpec, shouldLoad: Bool) {
        let targetID = model.id
        applyingModelID = targetID
        app.telemetry.loadErrors[targetID] = nil
        let wasLoaded = model.loaded
        Task {
            defer { if applyingModelID == targetID { applyingModelID = nil } }
            do {
                let putResp = try await app.client.putSettings(targetID, patch: ModelSettingsPatch(spec.settings))
                let autoUnloaded = putResp["auto_unloaded"]?.bool ?? false
                let autoReloaded = putResp["auto_reloaded"]?.bool ?? false
                if wasLoaded && !autoUnloaded && !autoReloaded {
                    _ = try? await app.client.unload(targetID)
                    try? await Task.sleep(for: .milliseconds(600))
                }
                if shouldLoad && !autoReloaded {
                    _ = try await app.client.load(targetID)
                }
                await app.telemetry.refreshModels()
                app.toasts.show("Loaded \(model.alias) with suggested settings", kind: .success)
            } catch let err as OMLXError {
                app.telemetry.loadErrors[targetID] = err.localizedDescription
            } catch {
                app.telemetry.loadErrors[targetID] = error.localizedDescription
            }
        }
    }

    private func unloadAndLoad(unloadID: String, suggestion: SuggestedSpec?) {
        let targetID = model.id
        applyingModelID = targetID
        app.telemetry.loadErrors[targetID] = nil
        Task {
            defer { if applyingModelID == targetID { applyingModelID = nil } }
            do {
                _ = try await app.client.unload(unloadID)
                try? await Task.sleep(for: .milliseconds(700))
                if let suggestion, !suggestion.matches(model: model, draftsDir: app.draftsDir) {
                    _ = try await app.client.putSettings(targetID, patch: ModelSettingsPatch(suggestion.settings))
                }
                _ = try await app.client.load(targetID)
                await app.telemetry.refreshModels()
                app.toasts.show("Swapped to \(model.alias)", kind: .success)
            } catch let err as OMLXError {
                app.telemetry.loadErrors[targetID] = err.localizedDescription
            } catch {
                app.telemetry.loadErrors[targetID] = error.localizedDescription
            }
        }
    }
}

private struct ModelActiveStrip: View {
    @Environment(AppModel.self) private var app
    let active: ActiveModel

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            ForEach(active.generating) { gen in
                HStack(spacing: Space.s) {
                    Circle().fill(Palette.live).frame(width: 7, height: 7)
                    Text("Generating · \(Fmt.grouped(gen.generatedTokens)) tokens" + (gen.tokensPerSecond.map { " · \(Fmt.tps($0)) tok/s" } ?? ""))
                        .font(Typo.monoSmall.monospacedDigit())
                        .contentTransition(.numericText())
                    Spacer()
                    Button("Stop generating") {
                        app.abort(model: active.id, request: gen.id)
                    }
                    .buttonStyle(AlloySecondaryButtonStyle(compact: true, tint: Palette.Status.bad))
                }
            }
            ForEach(active.prefilling) { pre in
                HStack(spacing: Space.s) {
                    ProgressView().controlSize(.mini)
                    Text("Prefilling · \(Fmt.grouped(pre.processed)) / \(Fmt.grouped(pre.total)) tokens")
                        .font(Typo.monoSmall.monospacedDigit())
                        .contentTransition(.numericText())
                    Spacer()
                    Button("Stop generating") {
                        app.abort(model: active.id, request: pre.id)
                    }
                    .buttonStyle(AlloySecondaryButtonStyle(compact: true, tint: Palette.Status.bad))
                }
            }
        }
        .padding(Space.m)
        .background(Palette.live.opacity(0.09), in: RoundedRectangle(cornerRadius: Radius.field, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Radius.field, style: .continuous).strokeBorder(Palette.live.opacity(0.32), lineWidth: 0.75))
    }
}

// MARK: - Telemetry & Capabilities Instrument Panel (Replaces Dull Prose Card!)

private struct ModelTelemetryPanel: View {
    @Environment(AppModel.self) private var app
    let model: ModelEntry

    var body: some View {
        let guardBytes = app.telemetry.guardBytes > 0 ? app.telemetry.guardBytes : SystemSampler.metalCap
        let latest = app.experiments.latest(for: model.id)
        let runningThis = app.speedCheck.isRunning && app.speedCheck.model == model.id
        let m = latest?.metrics

        VStack(alignment: .leading, spacing: Space.l) {
            // 1. Capabilities Strip (3 crisp semantic chips + sampling summary)
            HStack {
                Text("Capabilities & Runtime").sectionLabelStyle()
                Spacer()
                if let temp = model.setting("temperature")?.double {
                    Text(String(format: "temp %.1f · top_p %.2f · top_k %d",
                                temp, model.setting("top_p")?.double ?? 0.95, model.setting("top_k")?.int ?? 20))
                        .font(Typo.monoCaption)
                        .foregroundStyle(Palette.text2)
                }
            }

            FlowLayout(spacing: Space.s, lineSpacing: Space.s) {
                if let ctx = model.contextWindow {
                    Badge(text: "\(Fmt.context(ctx)) Context", tint: Palette.text2)
                }
                if let spec = model.speculativeBadge {
                    Badge(text: spec, tint: Palette.text2, help: "Speculative decoding active")
                } else if model.dflashCompatible {
                    Badge(text: "DFlash2 available", tint: Palette.text2)
                }
                if model.pleSupported {
                    Badge(text: model.pleSSD ? "PLE · SSD Offload" : "PLE · Resident RAM", tint: Palette.text2)
                }
                if model.setting("preserve_thinking")?.bool == true {
                    Badge(text: "Preserve thinking", tint: Palette.text2)
                }
                if !model.reasoningEffortOptions.isEmpty {
                    Badge(
                        text: "Thinking · \(model.reasoningEffortOptions.count) levels",
                        tint: Palette.text2,
                        help: "Supported reasoning efforts: \(model.reasoningEffortOptions.joined(separator: ", "))"
                    )
                }
            }

            Hairline()

            // 2. Live Telemetry Trace + 4-Tile Performance Strip
            VStack(alignment: .leading, spacing: Space.m) {
                HStack {
                    Text("Performance on This Mac").sectionLabelStyle()
                    Spacer()
                    if runningThis {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text(activeSpeedCheckStep).font(.caption).foregroundStyle(Palette.compute)
                        }
                    } else if let latest {
                        Text("Measured \(Fmt.dayTime(latest.ts))")
                            .font(Typo.monoCaption)
                            .foregroundStyle(Palette.text2)
                    } else {
                        Text("Unmeasured · ~20s non-destructive check")
                            .font(Typo.monoCaption)
                            .foregroundStyle(Palette.text3)
                    }
                }

                // 4 Equal Recessed Instrument Tiles
                HStack(spacing: Space.s) {
                    InstrumentTile(
                        label: "Decode",
                        value: m?.decodeTPSMedian.map { Fmt.tps($0) } ?? "—",
                        unit: "tok/s",
                        tint: Palette.text,
                        isPlaceholder: m?.decodeTPSMedian == nil
                    )
                    .accessibilityIdentifier(AccessibilityID.modelsMetricTile("decode"))

                    InstrumentTile(
                        label: "8K Prefill",
                        value: m?.prefillTPS8K.map { Fmt.tps($0) } ?? "—",
                        unit: "tok/s",
                        tint: Palette.text,
                        isPlaceholder: m?.prefillTPS8K == nil
                    )
                    .accessibilityIdentifier(AccessibilityID.modelsMetricTile("prefill"))

                    InstrumentTile(
                        label: "Warm TTFT",
                        value: m?.ttftWarmS.map { Fmt.duration($0) } ?? "—",
                        unit: nil,
                        tint: Palette.text,
                        isPlaceholder: m?.ttftWarmS == nil
                    )
                    .accessibilityIdentifier(AccessibilityID.modelsMetricTile("ttft"))

                    InstrumentTile(
                        label: "Tool Call",
                        value: m?.toolCallOK == true ? "Pass" : (m?.toolCallOK == false ? "Fail" : "—"),
                        unit: nil,
                        tint: m?.toolCallOK == true ? Palette.live : (m?.toolCallOK == false ? Palette.Status.bad : Palette.text),
                        isPlaceholder: m?.toolCallOK == nil
                    )
                    .accessibilityIdentifier(AccessibilityID.modelsMetricTile("tools"))
                }

                // Live Server Decode Sparkline (or calm ghost baseline when idle)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Server decode trace (60s)")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(Palette.text3)
                        Spacer()
                        if !app.telemetry.decodeIsStale, let tps = app.telemetry.decodeTPS, tps > 0 {
                            Text("\(Fmt.tps(tps)) tok/s live")
                                .font(Typo.monoCaption.weight(.semibold).monospacedDigit())
                                .foregroundStyle(Palette.compute)
                                .contentTransition(.numericText())
                        }
                    }
                    LiveTelemetrySparkline(
                        points: app.telemetry.decodeSeries.suffix(60).map(\.value),
                        tint: Palette.compute,
                        isStale: app.telemetry.decodeIsStale,
                        height: 36
                    )
                }
                .padding(.horizontal, Space.m)
                .padding(.vertical, Space.s)
                .insetCodeWell(fallbackRadius: Radius.field)

                HStack(spacing: Space.s) {
                    if runningThis {
                        Button("Cancel") { app.speedCheck.cancel() }
                            .buttonStyle(AlloySecondaryButtonStyle(compact: true, tint: Palette.Status.bad))
                    } else {
                        Button {
                            Task {
                                if let r = await app.speedCheck.run(client: app.client, telemetry: app.telemetry, model: model.id) {
                                    let exp = Experiment(
                                        kind: "speed-check",
                                        model: model.id,
                                        serverProfile: app.currentProfileLabel,
                                        memoryGuardGB: Double(guardBytes) / Fmt.gib,
                                        preset: nil,
                                        settings: model.settings,
                                        sampling: r.sampling.rawValue,
                                        metrics: r.metrics,
                                        env: ExperimentEnv()
                                    )
                                    app.experiments.add(exp)
                                    app.toasts.show("Saved Speed Check for \(model.alias)", kind: .success)
                                }
                            }
                        } label: {
                            Label(latest == nil ? "Run Speed Check" : "Re-run Speed Check", systemImage: "gauge.with.dots.needle.67percent")
                        }
                        .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                        .accessibilityIdentifier(AccessibilityID.modelsSpeedCheckButton)
                        .disabled(!model.loaded || app.speedCheck.isRunning)
                        .help(model.loaded ? "Measure live decode, 8K prefill, cache TTFT, and tool calling" : "Load this model first to run a Speed Check")
                    }

                    Spacer()

                    Button {
                        app.showDiagnostics = true
                    } label: {
                        HStack(spacing: 4) {
                            Text("Diagnostics & Logs")
                            Image(systemName: "chevron.right").font(.caption2)
                        }
                    }
                    .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                    .accessibilityIdentifier(AccessibilityID.modelsDiagnosticsButton)
                }
            }
        }
        .padding(Space.xl)
        .elevatedCard(radius: Radius.panel)
    }

    private var activeSpeedCheckStep: String {
        if let running = app.speedCheck.steps.first(where: { if case .running = $0.state { return true }; return false }) {
            return running.title
        }
        return "Running…"
    }
}

// MARK: - Hardware-Aware SuggestedSpec (Single Source of Truth, Never Blindly Guesses Unknown Models)

struct SuggestedSpec {
    let summary: String
    let settings: [String: JSONValue]

    func matches(model: ModelEntry, draftsDir: String) -> Bool {
        for (k, v) in settings {
            let norm = TweakSchema.normalize(key: k, value: v, draftsDir: draftsDir)
            if !TweakSchema.same(norm, model.setting(k)) { return false }
        }
        return true
    }

    static func forModel(_ model: ModelEntry, guardGB: Double, draftsDir: String) -> SuggestedSpec? {
        let low = model.id.lowercased()
        let draftInfo: (String) -> (path: String, estimatedGiB: Double)? = { slug in
            let path = "\(draftsDir)/\(slug)"
            guard FileManager.default.fileExists(atPath: "\(path)/config.json") else { return nil }
            // Q4 quantized DFlash2 draft footprint is ~1.6 GiB in unified RAM
            return (path, 1.6)
        }

        if low.contains("inkling") {
            let baseGiB = Double(model.estimatedSize) / Fmt.gib
            var s: [String: JSONValue] = [
                "max_context_window": .number(1_048_576),
                "mtp_enabled": .bool(false),
                "turboquant_kv_enabled": .bool(false),
                "temperature": .number(1.0),
                "thinking_budget_enabled": .bool(true),
                "thinking_budget_tokens": .number(2048),
            ]
            var parts = ["1M ctx", "temp 1.0", "budget 2,048"]
            if let draft = draftInfo("inkling-2-mini-dflash2"), model.dflashCompatible,
               baseGiB + draft.estimatedGiB + 4.0 <= guardGB {
                s["dflash_enabled"] = .bool(true)
                s["dflash_draft_model"] = .string(draft.path)
                s["dflash_draft_quant_enabled"] = .bool(true)
                s["dflash_draft_quant_weight_bits"] = .number(4)
                s["dflash_block_size"] = .number(8)
                s["dflash_verify_mode"] = .string("adaptive")
                parts.insert("DFlash2 Q4 adaptive b8", at: 0)
            }
            return SuggestedSpec(summary: parts.joined(separator: " · "), settings: s)
        }

        if low.contains("qwen3.5") || low.contains("qwen3_5") {
            return SuggestedSpec(
                summary: "Native MTP · A8 prefill ≥4K · 256K ctx · temp 0.7",
                settings: [
                    "max_context_window": .number(262_144),
                    "mtp_enabled": .bool(model.mtpCompatible),
                    "dflash_enabled": .bool(false),
                    "a8_prefill_enabled": .bool(model.a8PrefillSupported),
                    "a8_prefill_min_tokens": .number(4096),
                    "turboquant_kv_enabled": .bool(false),
                    "temperature": .number(0.7),
                    "top_p": .number(0.8),
                    "top_k": .number(20),
                    "min_p": .number(0.0),
                    "presence_penalty": .number(1.5),
                    "repetition_penalty": .number(1.0),
                ]
            )
        }

        if low.contains("qwen4") || model.configModelType == "qwen4_moe" {
            let isOQ = low.contains("oq")
            let draft = model.dflashCompatible ? draftInfo("qwen4-35b-dflash2") : nil
            let draftGiB = draft?.estimatedGiB ?? 0
            let residentGiB = Double(model.pleResidentBytes > 0 ? model.pleResidentBytes : model.estimatedSize) / Fmt.gib
            let mmapGiB = Double(model.pleMmapBytes > 0 ? model.pleMmapBytes : model.estimatedSize) / Fmt.gib
            // Let actual memory math decide PLE residency (128 GB+ Macs keep PLE in RAM for peak speed;
            // 64 GB / 36 GB Macs automatically offload PLE to SSD when resident + draft + KV headroom exceeds guard).
            let ssdPLE = model.pleSupported && (residentGiB + draftGiB + 10.0 > guardGB)
            let activeRAMGiB = ssdPLE ? mmapGiB : residentGiB
            let block = (low.contains("oq6e") || low.contains("oq5e")) ? 6 : 4
            let verify = ssdPLE ? "adaptive" : "dflash"
            var s: [String: JSONValue] = [
                "max_context_window": .number(1_048_576),
                "qwen4_ple_ssd_offload": .bool(ssdPLE),
                "mtp_enabled": .bool(false),
                "a8_prefill_enabled": .bool(model.a8PrefillSupported),
                "a8_prefill_min_tokens": .number(4096),
                "turboquant_kv_enabled": .bool(false),
                "temperature": .number(1.0),
                "top_p": .number(0.95),
                "top_k": .number(20),
                "min_p": .number(0.0),
                "presence_penalty": .number(0.0),
                "repetition_penalty": .number(1.0),
                "preserve_thinking": .bool(true),
            ]
            // Preserve user's explicit trust_remote_code setting instead of silently enabling custom code
            if model.trustRemoteCode && isOQ {
                s["trust_remote_code"] = .bool(true)
            }
            var parts = [ssdPLE ? "PLE SSD" : "PLE RAM", "1M ctx", "temp 1.0"]
            if let draft, activeRAMGiB + draft.estimatedGiB + 4.0 <= guardGB {
                s["dflash_enabled"] = .bool(true)
                s["dflash_draft_model"] = .string(draft.path)
                s["dflash_draft_quant_enabled"] = .bool(true)
                s["dflash_draft_quant_weight_bits"] = .number(4)
                s["dflash_block_size"] = .number(Double(block))
                s["dflash_verify_mode"] = .string(verify)
                parts.insert("DFlash2 Q4 \(verify) b\(block)", at: 0)
            }
            return SuggestedSpec(summary: parts.joined(separator: " · "), settings: s)
        }

        return nil
    }
}

// MARK: - Canonical Secondary Sheets (Unified Machined Copper & Silicon Chrome + Responsive Scaling)

struct ModelSettingsSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Space.m) {
                EmblemBadge(symbol: "slider.horizontal.3", tint: Palette.accent, size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Model Settings").font(.headline)
                    Text(app.selectedModel?.alias ?? "No model selected")
                        .font(Typo.monoCaption).foregroundStyle(Palette.text2)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                    .keyboardShortcut(.escape, modifiers: [])
            }
            .padding(.horizontal, Space.xl)
            .padding(.vertical, Space.m)
            .background(Palette.cardFill)
            Hairline()
            TweaksView()
                .background(Palette.surface)
            Hairline()
            HStack(spacing: Space.s) {
                Image(systemName: "info.circle")
                    .font(.caption)
                    .foregroundStyle(Palette.text3)
                Text(app.tweaks.isDirty
                     ? "Unapplied changes staged — apply or discard in the bar above."
                     : "Changes are staged safely before saving to oMLX.")
                    .font(.caption)
                    .foregroundStyle(Palette.text2)
                Spacer()
                if let m = app.selectedModel {
                    Text(m.id)
                        .font(Typo.monoCaption)
                        .foregroundStyle(Palette.text3)
                }
            }
            .padding(.horizontal, Space.xl)
            .padding(.vertical, 10)
            .background(Palette.cardFill)
        }
        .background(Palette.surface)
        .frame(minWidth: 660, idealWidth: 740, maxWidth: 860, minHeight: 540, idealHeight: 620, maxHeight: 780)
    }
}

struct TemplateInspectorSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Space.m) {
                EmblemBadge(symbol: "doc.text.magnifyingglass", tint: Palette.thinking, size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Inspect Rendered Prompt").font(.headline)
                    Text(app.selectedModel?.alias ?? "No model selected")
                        .font(Typo.monoCaption).foregroundStyle(Palette.text2)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                    .keyboardShortcut(.escape, modifiers: [])
            }
            .padding(.horizontal, Space.xl)
            .padding(.vertical, Space.m)
            .background(Palette.cardFill)
            Hairline()
            TemplatesView()
                .background(Palette.surface)
        }
        .background(Palette.surface)
        .frame(minWidth: 740, idealWidth: 860, maxWidth: 980, minHeight: 520, idealHeight: 600, maxHeight: 760)
    }
}

struct DiagnosticsSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var tab = "speed"

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Space.m) {
                EmblemBadge(symbol: "gauge.with.dots.needle.67percent", tint: Palette.compute, size: 28)
                Text("Diagnostics").font(.headline)
                Spacer(minLength: Space.s)
                TactileSegmentedControl(
                    selection: $tab,
                    options: [
                        ("speed", "Speed Check"),
                        ("bench", "oMLX Bench"),
                        ("history", "History"),
                        ("logs", "Cache & Logs"),
                    ],
                    tint: Palette.compute
                )
                Spacer(minLength: Space.s)
                Button("Done") { dismiss() }
                    .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                    .keyboardShortcut(.escape, modifiers: [])
            }
            .padding(.horizontal, Space.xl)
            .padding(.vertical, Space.m)
            .background(Palette.cardFill)
            Hairline()

            Group {
                switch tab {
                case "speed": SpeedCheckView()
                case "bench": BenchmarkView()
                case "history": ExperimentsTableOnlyView()
                default: CacheAndLogsPane()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Palette.surface)
        }
        .background(Palette.surface)
        .frame(minWidth: 720, idealWidth: 820, maxWidth: 940, minHeight: 520, idealHeight: 600, maxHeight: 760)
    }
}

private struct CacheAndLogsPane: View {
    @Environment(AppModel.self) private var app
    @State private var filter = ""

    var body: some View {
        VStack(spacing: 0) {
            if let cache = app.telemetry.stats?.runtimeCache {
                HStack(spacing: Space.m) {
                    Text("Hot KV: \(Fmt.bytes(cache.hotSizeBytes)) / \(Fmt.bytes(cache.hotMaxBytes))").font(Typo.monoSmall)
                    Button("Clear Hot") { app.clearHotCache() }
                        .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                    Hairline(vertical: true).frame(height: 16)
                    Text("SSD KV: \(Fmt.bytes(cache.totalSizeBytes)) / \(Fmt.bytes(cache.diskMaxBytes)) (\(Fmt.grouped(cache.totalFiles)) files)")
                        .font(Typo.monoSmall)
                    Button("Clear SSD…") { app.confirmClearSSD() }
                        .buttonStyle(AlloySecondaryButtonStyle(compact: true, tint: Palette.offload))
                    Spacer()
                }
                .padding(.horizontal, Space.xl)
                .padding(.vertical, Space.m)
                Hairline()
            }
            HStack(spacing: Space.s) {
                TextField("Filter logs…", text: $filter)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, Space.s)
                    .padding(.vertical, 5)
                    .insetCodeWell(fallbackRadius: Radius.control)
                Button("Fetch /admin/api/logs") {
                    Task { if let txt = try? await app.client.logs(lines: 500) { app.log.replace(withRemote: txt) } }
                }
                .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                Button("Clear") { app.log.clear() }
                    .buttonStyle(AlloySecondaryButtonStyle(compact: true))
            }
            .padding(.horizontal, Space.xl)
            .padding(.vertical, Space.m)
            Hairline()
            LogListView(filter: filter)
        }
    }
}

// MARK: - Server Offline Empty State & Log Window

struct ServerOfflineEmptyState: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        VStack(spacing: Space.l) {
            if case .failed(let message, _) = app.phase {
                Banner(tint: Palette.Status.bad, symbol: "xmark.octagon.fill") {
                    HStack(alignment: .top) {
                        Text(message).font(Typo.monoCaption).textSelection(.enabled)
                        Spacer()
                        OpenLogWindowButton()
                            .buttonStyle(.bordered).controlSize(.small)
                    }
                }
                .frame(maxWidth: 560)
            }

            EmptyState(
                symbol: "bolt.horizontal.circle",
                title: "oMLX isn't running",
                message: "Ready to start local MLX serving on :\(app.settings.port) with \(app.settings.serverProfile.menuTitle)."
            ) {
                Menu {
                    ForEach(ServerProfile.allCases) { p in
                        Button(p.menuTitle) { app.startServer(profile: p) }
                    }
                } label: {
                    Label("Start Server", systemImage: "play.fill")
                } primaryAction: {
                    app.startServer()
                }
                .buttonStyle(AlloyPrimaryButtonStyle())

                Button("Check :\(app.settings.port)") {
                    Task { await app.telemetry.refreshNow() }
                }
                .buttonStyle(AlloySecondaryButtonStyle())
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct LogWindow: View {
    @Environment(AppModel.self) private var app
    @State private var filter = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                TextField("Filter log lines…", text: $filter).textFieldStyle(.roundedBorder)
                Button("Fetch /admin/api/logs") {
                    Task { if let txt = try? await app.client.logs(lines: 600) { app.log.replace(withRemote: txt) } }
                }
                .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                Button("Clear") { app.log.clear() }
                    .buttonStyle(AlloySecondaryButtonStyle(compact: true))
            }
            .padding(Space.m)
            Hairline()
            LogListView(filter: filter)
        }
        .background(Palette.surface)
    }
}

private struct LogListView: View {
    @Environment(AppModel.self) private var app
    let filter: String

    var body: some View {
        let filtered = filter.isEmpty ? app.log.lines : app.log.lines.filter { $0.text.localizedCaseInsensitiveContains(filter) }
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(filtered) { line in
                        Text(line.text)
                            .font(Typo.monoCaption)
                            .foregroundStyle(color(for: line.level))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(line.id)
                    }
                }
                .padding(Space.m)
            }
            .background(Palette.textBackground)
            .onChange(of: filtered.last?.id) { _, last in
                if let last { proxy.scrollTo(last, anchor: .bottom) }
            }
        }
    }

    private func color(for level: LogLine.Level) -> Color {
        switch level {
        case .error: Palette.Status.bad
        case .warning: Palette.Status.warn
        case .debug: Palette.text3
        case .info: Palette.text
        }
    }
}
