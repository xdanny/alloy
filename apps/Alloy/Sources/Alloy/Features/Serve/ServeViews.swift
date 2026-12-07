import AppKit
import SwiftUI

// MARK: - Main Model Page (Ultra-Calm, Zero Conflict Buttons)

struct ServeView: View {
    @Environment(AppModel.self) private var app
    @State private var retryingLibraryScan = false

    var body: some View {
        let t = app.telemetry
        let model = app.selectedModel

        Group {
            if !app.phase.isRunning {
                ServerOfflineEmptyState()
            } else if !t.hasLoadedModels {
                if let error = t.modelsError {
                    let isAuth401 = error.contains("401") || error.localizedCaseInsensitiveContains("Admin authentication required")
                    let canEnableLocal = isAuth401 && app.canEnableLoopbackAdminAuth
                    let displayMessage: String = if canEnableLocal {
                        "oMLX is running on \(app.settings.host) with no API key configured and admin verification still on. Enable local loopback access in ~/.omlx/settings.json and restart oMLX, or enter an API key in Settings."
                    } else if isAuth401 {
                        "oMLX rejected admin access (HTTP 401). Add your oMLX API key in Settings → Connection (⌘,), then retry.\n\n\(error)"
                    } else {
                        error
                    }
                    EmptyState(symbol: isAuth401 ? "lock.shield" : "exclamationmark.triangle",
                               title: isAuth401 ? "oMLX requires admin authentication" : "Couldn't load model library",
                               message: displayMessage) {
                        HStack(spacing: Space.s) {
                            if canEnableLocal {
                                Button(retryingLibraryScan ? "Enabling & Restarting…" : "Enable Local Access & Restart") {
                                    retryingLibraryScan = true
                                    Task {
                                        defer { retryingLibraryScan = false }
                                        await app.enableLoopbackAdminAuthAndRestart()
                                    }
                                }
                                .buttonStyle(AlloyPrimaryButtonStyle())
                                .disabled(retryingLibraryScan)
                            }
                            if isAuth401 {
                                if canEnableLocal {
                                    SettingsLink { Text("Open Settings…") }
                                        .buttonStyle(AlloySecondaryButtonStyle())
                                } else {
                                    SettingsLink { Text("Open Settings…") }
                                        .buttonStyle(AlloyPrimaryButtonStyle())
                                }
                            }
                            if isAuth401 {
                                Button("Retry library scan") {
                                    retryingLibraryScan = true
                                    Task {
                                        defer { retryingLibraryScan = false }
                                        await t.refreshModels()
                                    }
                                }
                                .buttonStyle(AlloySecondaryButtonStyle())
                                .disabled(retryingLibraryScan)
                            } else {
                                Button("Retry library scan") {
                                    retryingLibraryScan = true
                                    Task {
                                        defer { retryingLibraryScan = false }
                                        await t.refreshModels()
                                    }
                                }
                                .buttonStyle(AlloyPrimaryButtonStyle())
                                .disabled(retryingLibraryScan)
                            }
                        }
                    }
                } else {
                    VStack(spacing: Space.m) {
                        ProgressView().controlSize(.regular)
                        Text("Loading model library…")
                            .font(.callout)
                            .foregroundStyle(Palette.text2)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else if let model {
                ScrollView {
                    VStack(alignment: .leading, spacing: Space.l) {
                        if case .failed(let message, _) = app.phase {
                            Banner(tint: Palette.Status.bad, symbol: "xmark.octagon.fill") {
                                Text(message).font(Typo.monoCaption)
                            }
                        }

                        ModelHeroCockpitCard(model: model)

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
                    message: "Search and download an Apple Silicon MLX model from Hugging Face."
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

    var body: some View {
        let busy = app.telemetry.busyModels.contains(model.id) || model.isLoading
        let guardBytes = app.telemetry.guardBytes > 0 ? app.telemetry.guardBytes : SystemSampler.metalCap
        let guardGB = Double(guardBytes) / Fmt.gib
        let otherLoaded = app.telemetry.loadedModels.first { $0.id != model.id }
        let otherLoadedBytes: Int64 = {
            let sum = app.telemetry.loadedModels
                .filter { $0.id != model.id }
                .reduce(Int64(0)) { $0 + $1.estimatedRamBytes }
            if !model.loaded && app.telemetry.modelMemory > 0 {
                // Include measured oMLX overhead so projection matches the sidebar oMLX RAM bar
                return max(sum, app.telemetry.modelMemory)
            }
            return sum
        }()

        VStack(alignment: .leading, spacing: Space.l) {
            // Top Split: Model Identity & Actions (left) + 108pt Unified Memory Ring (right)
            HStack(alignment: .center, spacing: Space.xl) {
                VStack(alignment: .leading, spacing: Space.m) {
                    // Title + Status + Copyable ID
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
                                Badge(text: "Default", tint: Palette.text2, help: "Active server default model")
                            }
                        }
                        HStack(spacing: Space.s) {
                            Text(model.id)
                                .font(Typo.monoSmall)
                                .foregroundStyle(Palette.text2)
                                .textSelection(.enabled)
                            CopyButton(value: model.id)
                        }
                    }

                    // Inline load error with targeted 1-click recovery (Trust Remote Code or HTTP 507 RAM swap)
                    if let loadErr = app.telemetry.loadErrors[model.id] {
                        let needsTrust = !model.trustRemoteCode && ModelEntry.loadErrorRequiresTrustRemoteCode(loadErr)
                        VStack(alignment: .leading, spacing: Space.s) {
                            StatusLine(kind: .bad, text: loadErr)
                            if needsTrust {
                                HStack(spacing: Space.s) {
                                    Button {
                                        let pyFiles = model.localPythonFiles
                                        let filesNote: String
                                        if pyFiles.isEmpty {
                                            filesNote = "This checkpoint executes custom Python tokenizer or architecture modules."
                                        } else if pyFiles.count > 6 {
                                            filesNote = "Python files in this model folder: \(pyFiles.prefix(6).joined(separator: ", ")) (+\(pyFiles.count - 6) more)."
                                        } else {
                                            filesNote = "Python files in this model folder: \(pyFiles.joined(separator: ", "))."
                                        }
                                        app.confirmation = PendingConfirmation(
                                            title: "Enable Trust Remote Code for \(model.alias)?",
                                            message: "\(filesNote) Only enable this if you trust the checkpoint source.",
                                            actionTitle: "Trust & Load",
                                            destructive: false
                                        ) {
                                            app.trustRemoteCodeAndLoad(model.id)
                                        }
                                    } label: {
                                        Label("Enable Trust Remote Code & Load", systemImage: "checkmark.shield")
                                    }
                                    .buttonStyle(AlloySecondaryButtonStyle(compact: true, tint: Palette.accent))
                                    .disabled(busy)

                                    if !model.modelPath.isEmpty {
                                        Button("Reveal in Finder") { app.revealInFinder(model.modelPath) }
                                            .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                                    }
                                }
                            } else if let otherLoaded {
                                Button {
                                    unloadAndLoad(unloadID: otherLoaded.id)
                                } label: {
                                    Label("Unload \(otherLoaded.alias) & Load \(model.alias)", systemImage: "arrow.triangle.2.circlepath")
                                }
                                .buttonStyle(AlloySecondaryButtonStyle(compact: true, tint: Palette.accent))
                                .disabled(busy || app.telemetry.busyModels.contains(otherLoaded.id))
                            }
                        }
                    }

                    // State-driven Action Row (Unloaded ALWAYS respects saved model_settings.json — never silently clobbers!)
                    HStack(spacing: Space.s) {
                        if !model.loaded {
                            Button {
                                app.load(model.id)
                            } label: {
                                if busy {
                                    HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("Loading…") }
                                } else {
                                    Label("Load Model", systemImage: "bolt.fill")
                                }
                            }
                            .buttonStyle(AlloyPrimaryButtonStyle())
                            .accessibilityIdentifier(AccessibilityID.modelsPrimaryCTA)
                            .disabled(busy)
                        } else {
                            Button {
                                app.open(.playground)
                            } label: {
                                if busy {
                                    HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("Reloading…") }
                                } else {
                                    Label("Open in Chat", systemImage: "text.bubble.fill")
                                }
                            }
                            .buttonStyle(AlloyPrimaryButtonStyle())
                            .accessibilityIdentifier(AccessibilityID.modelsChatButton)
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
                            if !model.isDefault {
                                Button("Set as Default") { app.setDefault(model.id) }
                                    .disabled(busy)
                            }
                            if model.loaded {
                                Button("Connect Client…") { app.open(.connect) }
                            }
                            Button("Inspect Prompt Template…") { app.showTemplateInspector = true }
                            if !model.modelPath.isEmpty {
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
                    if !model.loaded {
                        Text("After loading")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(Palette.text2)
                    }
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
                    if otherLoadedBytes > 0 {
                        Text("\(Fmt.gibString(model.estimatedRamBytes, decimals: 1)) + \(Fmt.gibString(otherLoadedBytes, decimals: 1)) \(otherLoaded == nil ? "server" : "loaded")")
                            .font(Typo.monoCaption.monospacedDigit())
                            .foregroundStyle(Palette.text3)
                            .help("This model plus models currently loaded in oMLX against the \(Fmt.gibString(guardBytes, decimals: 0)) GiB server cap")
                    }
                }
            }

            // Disk, PLE offload, and saved speculative decoding settings.
            let ssdOffload = model.pleSupported && model.pleSSD
                ? max(Int64(0), model.diskFootprintBytes - (model.pleMmapBytes > 0 ? model.pleMmapBytes : model.estimatedRamBytes))
                : Int64(0)
            let specRec = SpeculativeAdvisor.recommend(
                for: model,
                guardGB: guardGB,
                drafts: app.drafts,
                pleSSD: model.pleSSD
            )
            let specSummary = model.speculativeSummary
            let specOffButRecommended = specSummary == "Off" && specRec.mode != .off
            let diskSummary = Group {
                if model.diskFootprintBytes > 0 {
                    let offloadNote = ssdOffload > 0 ? " · \(Fmt.bytes(ssdOffload)) offloaded to SSD via PLE" : ""
                    Text("\(Fmt.bytes(model.diskFootprintBytes)) on disk\(offloadNote)")
                        .foregroundStyle(Palette.text2)
                }
            }
            let specNote = specOffButRecommended ? " · recommendation available" : ""
            let speculative = Text("Speculative: \(specSummary)\(specNote)")
                .foregroundStyle(Palette.text2)
                .help(specOffButRecommended ? specRec.summary : specSummary)

            Hairline()
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Space.s) {
                    diskSummary.fixedSize()
                    Spacer(minLength: Space.s)
                    speculative.fixedSize()
                }
                VStack(alignment: .leading, spacing: Space.xs) {
                    diskSummary
                    speculative.frame(maxWidth: .infinity, alignment: .trailing)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .font(Typo.monoCaption.monospacedDigit())
            .accessibilityIdentifier(AccessibilityID.modelsCheckpointBar)
        }
        .padding(Space.xl)
        .elevatedCard(radius: Radius.panel)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AccessibilityID.modelsHeroCard)
        .onChange(of: model.loaded) { oldVal, newVal in
            if !oldVal && newVal && !reduceMotion { loadCompletedPulse += 1 }
        }
    }

    private func unloadAndLoad(unloadID: String) {
        let t = app.telemetry
        let targetID = model.id
        let swapIDs = [targetID, unloadID]
        guard t.busyModels.isDisjoint(with: swapIDs) else { return }
        let startGen = app.endpointGeneration
        t.busyModels.formUnion(swapIDs)
        t.loadErrors[targetID] = nil
        Task {
            defer {
                if app.endpointGeneration == startGen { t.busyModels.subtract(swapIDs) }
            }
            guard app.endpointGeneration == startGen else { return }
            do {
                try await app.unloadAndWait(unloadID, generation: startGen)
                guard app.endpointGeneration == startGen else { return }
                _ = try await app.client.load(targetID)
                guard app.endpointGeneration == startGen else { return }
                await t.refreshModels()
                guard app.endpointGeneration == startGen else { return }
                app.toasts.show("Swapped to \(model.alias)", kind: .success)
            } catch {
                guard app.endpointGeneration == startGen else { return }
                t.loadErrors[targetID] = error.localizedDescription
                await t.refreshModels()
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
        let latest = app.experiments.latest(for: model.id)
        let runningThis = app.speedCheck.isRunning && app.speedCheck.model == model.id
        let m = latest?.metrics

        VStack(alignment: .leading, spacing: Space.m) {
            HStack(spacing: Space.s) {
                Text("Performance on This Mac").sectionLabelStyle()
                if runningThis {
                    HStack(spacing: 5) {
                        ProgressView().controlSize(.mini)
                        Text(activeSpeedCheckStep).font(.caption).foregroundStyle(Palette.compute)
                    }
                } else if let latest {
                    Text("· \(Fmt.dayTime(latest.ts))")
                        .font(Typo.monoCaption)
                        .foregroundStyle(Palette.text3)
                }
                Spacer()
                if runningThis {
                    Button("Cancel") { app.speedCheck.cancel() }
                        .buttonStyle(AlloySecondaryButtonStyle(compact: true, tint: Palette.Status.bad))
                }
                Button {
                    app.openDiagnostics()
                } label: {
                    HStack(spacing: 3) {
                        Text("Diagnostics")
                        Image(systemName: "chevron.right").font(.caption2)
                    }
                }
                .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                .accessibilityIdentifier(AccessibilityID.modelsDiagnosticsButton)
                .help("Open Speed Check, benchmarks, history, and logs")
            }

            if m == nil && !runningThis {
                Text("No speed check recorded yet. Open Diagnostics to measure decode, 8K prefill, warm TTFT, and tool calling.")
                    .font(.callout)
                    .foregroundStyle(Palette.text2)
                    .padding(.top, 2)
            } else {
                // 4 Open Typographic Metric Columns (no box-in-box nesting)
                HStack(spacing: Space.l) {
                    InstrumentTile(
                        label: "Decode",
                        value: m?.decodeTPSMedian.map { Fmt.tps($0) } ?? "—",
                        unit: "tok/s",
                        tint: Palette.text,
                        isPlaceholder: m?.decodeTPSMedian == nil
                    )
                    .accessibilityIdentifier(AccessibilityID.modelsMetricTile("decode"))

                    Hairline(vertical: true).frame(height: 34)

                    InstrumentTile(
                        label: "8K Prefill",
                        value: m?.prefillTPS8K.map { Fmt.tps($0) } ?? "—",
                        unit: "tok/s",
                        tint: Palette.text,
                        isPlaceholder: m?.prefillTPS8K == nil
                    )
                    .accessibilityIdentifier(AccessibilityID.modelsMetricTile("prefill"))

                    Hairline(vertical: true).frame(height: 34)

                    let ttft = Fmt.durationParts(m?.ttftWarmS)
                    InstrumentTile(
                        label: "Warm TTFT",
                        value: ttft.value,
                        unit: ttft.unit,
                        tint: Palette.text,
                        isPlaceholder: m?.ttftWarmS == nil
                    )
                    .accessibilityIdentifier(AccessibilityID.modelsMetricTile("ttft"))

                    Hairline(vertical: true).frame(height: 34)

                    InstrumentTile(
                        label: "Tool Call",
                        value: m?.toolCallOK == true ? "Pass" : (m?.toolCallOK == false ? "Fail" : "—"),
                        unit: nil,
                        tint: m?.toolCallOK == true ? Palette.live : (m?.toolCallOK == false ? Palette.Status.bad : Palette.text),
                        isPlaceholder: m?.toolCallOK == nil
                    )
                    .accessibilityIdentifier(AccessibilityID.modelsMetricTile("tools"))
                }
                .padding(.top, 2)
            }

            // Show live decode sparkline ONLY when THIS model is loaded & actively streaming (or sole loaded model)
            let thisModelActive = model.loaded && (
                app.telemetry.stats?.activeModels.models.contains(where: { $0.id == model.id && !$0.generating.isEmpty }) == true
                || app.telemetry.loadedModels.count == 1
            )
            if thisModelActive, !app.telemetry.decodeIsStale, let tps = app.telemetry.decodeTPS, tps > 0 {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Live decode (60s)")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(Palette.text3)
                        Spacer()
                        Text("\(Fmt.tps(tps)) tok/s")
                            .font(Typo.monoCaption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(Palette.compute)
                            .contentTransition(.numericText())
                    }
                    LiveTelemetrySparkline(
                        points: app.telemetry.decodeSeries.suffix(60).map(\.value),
                        tint: Palette.compute,
                        isStale: false,
                        height: 32
                    )
                }
                .padding(.horizontal, Space.m)
                .padding(.vertical, Space.s)
                .insetCodeWell(fallbackRadius: Radius.field)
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
    @State private var showUnsavedConfirmation = false

    var body: some View {
        let tm = app.tweaks
        let model = tm.activeModel(app: app)
        let guardBytes = app.telemetry.guardBytes > 0 ? app.telemetry.guardBytes : SystemSampler.metalCap
        let blocker = tm.isDirty ? model.flatMap { tm.blockingError(app: app, model: $0) } : nil
        let modelBusy = model.map { app.telemetry.busyModels.contains($0.id) || $0.isLoading } ?? true

        VStack(spacing: 0) {
            HStack(spacing: Space.m) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Model Settings").font(.headline)
                    if let m = model {
                        Text(m.alias == m.id ? m.id : "\(m.alias) · \(m.id)")
                            .font(Typo.monoCaption).foregroundStyle(Palette.text2)
                    } else {
                        Text("No model selected")
                            .font(Typo.monoCaption).foregroundStyle(Palette.text2)
                    }
                }
                Spacer()
                if let model, let suggestion = SuggestedSpec.forModel(
                    model, guardGB: Double(guardBytes) / Fmt.gib, draftsDir: app.draftsDir
                ), !(suggestion.matches(model: model, draftsDir: app.draftsDir) && !tm.isDirty) {
                    Button("Stage Recommended") {
                        tm.stageRecommended(suggestion, model: model, draftsDir: app.draftsDir)
                    }
                    .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                    .fixedSize()
                    .help(suggestion.summary)
                    .disabled(tm.isApplying)
                }
                Button("Done") {
                    guard !tm.isApplying else { return }
                    if tm.isDirty {
                        showUnsavedConfirmation = true
                    } else {
                        dismiss()
                    }
                }
                .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                .keyboardShortcut(.escape, modifiers: [])
                .disabled(tm.isApplying)
                .accessibilityIdentifier("alloy.tweaks.done")
            }
            .padding(.horizontal, Space.xl)
            .padding(.vertical, Space.m)
            .background(Palette.cardFill)
            Hairline()
            TweaksView()
                .background(Palette.surface)
        }
        .background(Palette.surface)
        .frame(minWidth: 680, idealWidth: 760, maxWidth: 880, minHeight: 580, idealHeight: 680, maxHeight: 820)
        .interactiveDismissDisabled(tm.isDirty || tm.isApplying)
        .alert("Unsaved settings for \(model?.alias ?? tm.boundModelID ?? "this model")", isPresented: $showUnsavedConfirmation) {
            Button(tm.applyTitle(for: model)) { tm.apply(app: app, closeAfter: true) }
                .disabled(blocker != nil || modelBusy || tm.isApplying)
            Button("Discard & Close", role: .destructive) {
                tm.discard()
                dismiss()
            }
            Button("Keep Editing", role: .cancel) {}
        } message: {
            Text(blocker ?? "Apply your changes before closing, or discard them.")
        }
    }
}

struct TemplateInspectorSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Space.m) {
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
    @State private var tab: String

    init(initialTab: String) {
        _tab = State(initialValue: initialTab)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Space.m) {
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
        .frame(minWidth: 720, idealWidth: 820, maxWidth: 940, minHeight: 460, idealHeight: 540, maxHeight: 740)
        .onAppear { tab = app.diagnosticsInitialTab }
        .onChange(of: app.diagnosticsInitialTab) { _, next in tab = next }
    }
}

private struct CacheAndLogsPane: View {
    @Environment(AppModel.self) private var app
    @State private var filter = ""
    @State private var followLogs = true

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
                Button("Refresh Logs") {
                    Task { if let txt = try? await app.client.logs(lines: 500) { app.log.replace(withRemote: txt) } }
                }
                .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                Button("Clear") { app.log.clear() }
                    .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                Toggle("Follow logs", isOn: $followLogs)
                    .controlSize(.small)
            }
            .padding(.horizontal, Space.xl)
            .padding(.vertical, Space.m)
            Hairline()
            LogListView(filter: filter, followLogs: followLogs)
        }
    }
}

// MARK: - Server Offline Empty State & Log Window

struct ServerOfflineEmptyState: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        VStack(spacing: Space.l) {
            if case .starting(let since) = app.phase {
                VStack(spacing: Space.m) {
                    ProgressView()
                        .controlSize(.regular)
                    Text("Starting oMLX…")
                        .font(.title3.weight(.semibold))
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        let elapsed = max(0, Int(ctx.date.timeIntervalSince(since)))
                        Text("\(app.currentProfileLabel) · :\(String(app.settings.port)) · \(elapsed)s")
                            .font(Typo.monoCaption.monospacedDigit())
                            .foregroundStyle(Palette.text2)
                    }
                    HStack(spacing: Space.s) {
                        Button("Cancel") { app.stopServer() }
                            .buttonStyle(AlloySecondaryButtonStyle(tint: Palette.Status.bad))
                        Button("View Logs") { app.openDiagnostics(tab: "logs") }
                            .buttonStyle(AlloySecondaryButtonStyle())
                    }
                    .padding(.top, Space.xs)
                }
            } else {
                if case .failed(let message, _) = app.phase {
                    Banner(tint: Palette.Status.bad, symbol: "xmark.octagon.fill") {
                        HStack(alignment: .top) {
                            Text(message).font(Typo.monoCaption).textSelection(.enabled)
                            Spacer()
                            OpenLogWindowButton()
                                .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                        }
                    }
                    .frame(maxWidth: 560)
                }

                EmptyState(
                    symbol: "bolt.horizontal.circle",
                    title: "oMLX isn't running",
                    message: "Ready to start local MLX serving on :\(String(app.settings.port)) · \(app.settings.memoryLimitDisplayLabel)."
                ) {
                    Button {
                        app.startServer()
                    } label: {
                        Label("Start Server", systemImage: "play.fill")
                    }
                    .buttonStyle(AlloyPrimaryButtonStyle())

                    Button("Check :\(String(app.settings.port))") {
                        Task { await app.telemetry.refreshNow() }
                    }
                    .buttonStyle(AlloySecondaryButtonStyle())
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct LogWindow: View {
    @Environment(AppModel.self) private var app
    @State private var filter = ""
    @State private var followLogs = true

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                TextField("Filter log lines…", text: $filter)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, Space.s)
                    .padding(.vertical, 5)
                    .insetCodeWell(fallbackRadius: Radius.control)
                Button("Refresh Logs") {
                    Task { if let txt = try? await app.client.logs(lines: 600) { app.log.replace(withRemote: txt) } }
                }
                .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                Button("Clear") { app.log.clear() }
                    .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                Toggle("Follow logs", isOn: $followLogs)
                    .controlSize(.small)
            }
            .padding(Space.m)
            Hairline()
            LogListView(filter: filter, followLogs: followLogs)
        }
        .background(Palette.surface)
    }
}

private struct LogListView: View {
    @Environment(AppModel.self) private var app
    let filter: String
    let followLogs: Bool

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
            .onChange(of: followLogs ? filtered.last?.id : nil, initial: true) { _, last in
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
