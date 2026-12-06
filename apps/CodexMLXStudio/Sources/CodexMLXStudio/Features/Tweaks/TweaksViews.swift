import SwiftUI

@Observable
final class TweaksModel {
    private(set) var boundModelID: String?
    var staged: [String: JSONValue] = [:]
    var isApplying = false
    var applyStatus: String?
    var selectedExperimentIDs: Set<String> = []
    var objective: ExperimentObjective = .fastestDecode

    /// Strictly binds draft staging to one model ID — switching models discards unsaved changes for another model!
    func selectModel(_ id: String?) {
        if boundModelID != id {
            boundModelID = id
            staged.removeAll()
        }
    }

    func activeModel(app: AppModel) -> ModelEntry? {
        if let boundModelID { return app.telemetry.model(boundModelID) }
        return app.selectedModel
    }

    func effective(_ key: String, model: ModelEntry?) -> JSONValue? {
        guard let model, boundModelID == nil || boundModelID == model.id else { return model?.setting(key) }
        if let v = staged[key] { return v == .null ? nil : v }
        return model.setting(key)
    }

    func stage(_ key: String, value: JSONValue?, model: ModelEntry?, draftsDir: String) {
        guard let model else { return }
        if boundModelID != model.id {
            boundModelID = model.id
            staged.removeAll()
        }
        let normalized = value.map { TweakSchema.normalize(key: key, value: $0, draftsDir: draftsDir) } ?? .null
        let current = model.setting(key)
        if TweakSchema.same(normalized == .null ? nil : normalized, current) {
            staged.removeValue(forKey: key)
        } else {
            staged[key] = normalized
        }
    }

    func discard() { staged.removeAll() }

    func diffEntries(model: ModelEntry?) -> [String: (JSONValue?, JSONValue?)] {
        var out: [String: (JSONValue?, JSONValue?)] = [:]
        for (k, v) in staged { out[k] = (model?.setting(k), v == .null ? nil : v) }
        return out
    }

    var isDirty: Bool { !staged.isEmpty }
    var needsReload: Bool { staged.keys.contains { TweakSchema.requiresReload($0) } }

    func stageRecommended(_ spec: SuggestedSpec, model: ModelEntry?, draftsDir: String) {
        for (k, v) in spec.settings {
            stage(k, value: v, model: model, draftsDir: draftsDir)
        }
    }

    func apply(app: AppModel) {
        guard let targetID = boundModelID,
              let model = app.telemetry.model(targetID),
              isDirty, !isApplying else { return }
        let patchDict = staged
        let diffSummary = TweakSchema.summarize(diffEntries(model: model))
        let shouldReload = model.loaded && needsReload
        let affectsHarnessCatalog = patchDict.keys.contains {
            $0 == "max_context_window" || $0 == "max_tokens" || $0 == "preserve_thinking"
        }

        isApplying = true
        applyStatus = "Saving \(patchDict.count) setting(s)…"
        Task {
            defer { isApplying = false; applyStatus = nil }
            do {
                _ = try await app.client.putSettings(targetID, patch: ModelSettingsPatch(patchDict))
                // Clear ONLY the submitted keys that were not edited again while saving!
                for (k, submittedVal) in patchDict where staged[k] == submittedVal {
                    staged.removeValue(forKey: k)
                }
            } catch {
                app.toasts.show("Failed to save settings for \(model.alias): \(error.localizedDescription)", kind: .error, duration: .seconds(6))
                return
            }

            if shouldReload {
                applyStatus = "Reloading \(model.alias)…"
                do {
                    _ = try await app.client.unload(targetID)
                    try? await Task.sleep(for: .milliseconds(600))
                    _ = try await app.client.load(targetID)
                } catch {
                    await app.telemetry.refreshModels()
                    app.toasts.show("Saved settings, but reload failed: \(error.localizedDescription)", kind: .warning, duration: .seconds(6))
                    return
                }
            }

            await app.telemetry.refreshModels()
            app.toasts.show("Applied to \(model.alias): \(diffSummary)", kind: .success)
            if affectsHarnessCatalog {
                app.scheduleHarnessSyncIfNeeded(reason: "updated \(model.alias) metadata")
            }
        }
    }
}

// MARK: - Single Canonical Model Settings View (hosted inside ModelSettingsSheet)

private enum SpeculativeModeChoice: String, CaseIterable, Identifiable {
    case off, mtp, dflash
    var id: String { rawValue }
    var label: String {
        switch self {
        case .off: "Off"
        case .mtp: "MTP"
        case .dflash: "DFlash2"
        }
    }
}

private enum MTPDepthChoice: Int, CaseIterable, Identifiable {
    case adaptive = 0, d1 = 1, d2 = 2, d3 = 3
    var id: Int { rawValue }
    var label: String { rawValue == 0 ? "Adaptive" : "\(rawValue)" }
}

private enum DraftQuantChoice: Int, CaseIterable, Identifiable {
    case q4 = 4, q8 = 8, fp16 = 0
    var id: Int { rawValue }
    var label: String {
        switch self {
        case .q4: "4-bit"
        case .q8: "8-bit"
        case .fp16: "FP16"
        }
    }
}

private enum PLEResidencyChoice: String, CaseIterable, Identifiable {
    case resident, offload
    var id: String { rawValue }
}

struct TweaksView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let tm = app.tweaks
        let model = tm.activeModel(app: app)

        ZStack(alignment: .bottom) {
            if let model {
                ScrollView {
                    VStack(alignment: .leading, spacing: Space.l) {
                        SpeculativeSection(model: model)
                        ContextMemorySection(model: model)
                        ThinkingSamplingSection(model: model)
                    }
                    .padding(Space.l)
                    .padding(.bottom, tm.isDirty ? 78 : Space.m)
                    .disabled(tm.isApplying)
                }
                .softBottomScrollEdge()
                .background(Palette.surface)
            } else {
                EmptyState(symbol: "slider.horizontal.3", title: "No model selected")
                    .background(Palette.surface)
            }

            if tm.isDirty, let model {
                ChangeBar(model: model)
                    .padding(.horizontal, Space.l)
                    .padding(.bottom, Space.m)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: tm.isDirty)
        .onAppear { tm.selectModel(app.effectiveSelectedModelID) }
    }
}

private struct TweakCard<Content: View>: View {
    let title: String
    let subtitle: String?
    @ViewBuilder let content: () -> Content

    init(_ title: String, subtitle: String? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.subtitle = subtitle
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).sectionLabelStyle()
                if let subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(Palette.text2)
                }
            }
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .elevatedCard(radius: Radius.card)
    }
}

private struct TweakRow<Control: View>: View {
    let label: String
    let hint: String?
    var dimmed: Bool = false
    @ViewBuilder let control: () -> Control

    init(_ label: String, hint: String? = nil, dimmed: Bool = false, @ViewBuilder control: @escaping () -> Control) {
        self.label = label
        self.hint = hint
        self.dimmed = dimmed
        self.control = control
    }

    var body: some View {
        HStack(alignment: .center, spacing: Space.m) {
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(dimmed ? Palette.text2 : Palette.text)
                if let hint {
                    Text(hint).font(.caption).foregroundStyle(Palette.text3)
                }
            }
            Spacer(minLength: Space.m)
            control()
        }
    }
}

private struct SpeculativeSection: View {
    @Environment(AppModel.self) private var app
    let model: ModelEntry

    var body: some View {
        let tm = app.tweaks
        let dflashOn = tm.effective("dflash_enabled", model: model)?.bool ?? false
        let mtpOn = tm.effective("mtp_enabled", model: model)?.bool ?? false
        let mode: SpeculativeModeChoice = dflashOn ? .dflash : (mtpOn ? .mtp : .off)

        TweakCard("Speculative Decoding") {
            TweakRow("Mode") {
                TactileSegmentedControl(
                    options: SpeculativeModeChoice.allCases,
                    selection: Binding(
                        get: { mode },
                        set: { next in
                            tm.stage("dflash_enabled", value: .bool(next == .dflash), model: model, draftsDir: app.draftsDir)
                            tm.stage("mtp_enabled", value: .bool(next == .mtp), model: model, draftsDir: app.draftsDir)
                        }
                    ),
                    tint: Palette.compute,
                    label: \.label
                )
            }

            if mode == .mtp {
                Hairline()
                let depth = MTPDepthChoice(rawValue: tm.effective("mtp_fixed_depth", model: model)?.int ?? 0) ?? .adaptive
                TweakRow("MTP Depth") {
                    TactileSegmentedControl(
                        options: MTPDepthChoice.allCases,
                        selection: Binding(
                            get: { depth },
                            set: { tm.stage("mtp_fixed_depth", value: $0 == .adaptive ? nil : .number(Double($0.rawValue)), model: model, draftsDir: app.draftsDir) }
                        ),
                        tint: Palette.compute,
                        label: \.label
                    )
                }
            }

            if mode == .dflash {
                Hairline()
                let draft = tm.effective("dflash_draft_model", model: model)?.string ?? ""
                TweakRow("Draft Model") {
                    Picker("Draft Model", selection: Binding(
                        get: { draft },
                        set: { tm.stage("dflash_draft_model", value: $0.isEmpty ? nil : .string($0), model: model, draftsDir: app.draftsDir) }
                    )) {
                        Text("None").tag("")
                        ForEach(app.drafts) { d in
                            Text(d.slug).tag(d.path)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 280, alignment: .trailing)
                }

                Hairline()
                let block = tm.effective("dflash_block_size", model: model)?.int ?? 4
                TweakRow("Block Size", hint: model.id.lowercased().contains("qwen4") ? "Recommended: 6" : nil) {
                    Stepper("\(block)", value: Binding(
                        get: { block },
                        set: { tm.stage("dflash_block_size", value: .number(Double($0)), model: model, draftsDir: app.draftsDir) }
                    ), in: 2...8)
                    .font(Typo.monoSmall.monospacedDigit())
                }

                Hairline()
                let verify = tm.effective("dflash_verify_mode", model: model)?.string ?? "adaptive"
                TweakRow("Verify Mode") {
                    TactileSegmentedControl(
                        options: ["adaptive", "dflash"],
                        selection: Binding(
                            get: { verify },
                            set: { tm.stage("dflash_verify_mode", value: .string($0), model: model, draftsDir: app.draftsDir) }
                        ),
                        tint: Palette.compute,
                        label: { $0 == "adaptive" ? "Adaptive" : "Full" }
                    )
                }

                Hairline()
                let qOn = tm.effective("dflash_draft_quant_enabled", model: model)?.bool ?? true
                let bits = DraftQuantChoice(rawValue: qOn ? (tm.effective("dflash_draft_quant_weight_bits", model: model)?.int ?? 4) : 0) ?? .q4
                TweakRow("Draft Quantization") {
                    TactileSegmentedControl(
                        options: DraftQuantChoice.allCases,
                        selection: Binding(
                            get: { bits },
                            set: { v in
                                tm.stage("dflash_draft_quant_enabled", value: .bool(v.rawValue > 0), model: model, draftsDir: app.draftsDir)
                                if v.rawValue > 0 { tm.stage("dflash_draft_quant_weight_bits", value: .number(Double(v.rawValue)), model: model, draftsDir: app.draftsDir) }
                            }
                        ),
                        tint: Palette.compute,
                        label: \.label
                    )
                }
            }
        }
    }
}

private struct ContextMemorySection: View {
    @Environment(AppModel.self) private var app
    let model: ModelEntry

    var body: some View {
        let tm = app.tweaks
        let ctx = tm.effective("max_context_window", model: model)?.int ?? (model.contextWindow ?? 1_048_576)
        let detents = TweakSchema.contextDetents
        let idx = detents.enumerated().min(by: { abs($0.element - ctx) < abs($1.element - ctx) })?.offset ?? (detents.count - 1)

        TweakCard("Context & Memory") {
            HStack(spacing: Space.m) {
                Text("Context Window").font(.callout.weight(.medium))
                Slider(value: Binding(
                    get: { Double(idx) },
                    set: { i in
                        let clamped = min(max(Int(i.rounded()), 0), detents.count - 1)
                        tm.stage("max_context_window", value: .number(Double(detents[clamped])), model: model, draftsDir: app.draftsDir)
                    }
                ), in: 0...Double(detents.count - 1), step: 1)
                .tint(Palette.compute)
                Text(Fmt.context(ctx))
                    .font(Typo.monoSmall.weight(.semibold).monospacedDigit())
                    .foregroundStyle(Palette.text)
                    .frame(width: 48, alignment: .trailing)
            }

            if model.pleSupported {
                Hairline()
                let ssd = tm.effective("qwen4_ple_ssd_offload", model: model)?.bool ?? false
                let ssdDelta = max(0, model.pleResidentBytes - model.pleMmapBytes)
                let summary = ssd
                    ? "\(Fmt.gibString(model.pleMmapBytes, decimals: 1)) GiB RAM est. · \(Fmt.gibString(ssdDelta, decimals: 1)) GiB on SSD"
                    : "\(Fmt.gibString(model.pleResidentBytes, decimals: 1)) GiB RAM est. · 0 GiB on SSD"
                TweakRow("PLE Residency", hint: summary) {
                    TactileSegmentedControl(
                        options: PLEResidencyChoice.allCases,
                        selection: Binding(
                            get: { ssd ? .offload : .resident },
                            set: { tm.stage("qwen4_ple_ssd_offload", value: .bool($0 == .offload), model: model, draftsDir: app.draftsDir) }
                        ),
                        tint: Palette.thinking,
                        label: { choice in
                            choice == .resident ? "Resident RAM" : "SSD Offload"
                        }
                    )
                }
                if !ssd && app.telemetry.guardBytes > 0 && model.pleResidentBytes > app.telemetry.guardBytes {
                    StatusLine(kind: .warn, text: "Resident size exceeds current \(Fmt.gibString(app.telemetry.guardBytes, decimals: 0)) GiB memory guard (HTTP 507). Use SSD Offload.")
                }
            }

            if model.a8PrefillSupported {
                Hairline()
                let a8 = tm.effective("a8_prefill_enabled", model: model)?.bool ?? false
                TweakRow("A8 Prefill Acceleration") {
                    Toggle("A8 Prefill Acceleration", isOn: Binding(
                        get: { a8 },
                        set: { tm.stage("a8_prefill_enabled", value: .bool($0), model: model, draftsDir: app.draftsDir) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .tint(Palette.compute)
                    .controlSize(.small)
                }
                if a8 {
                    let minTok = tm.effective("a8_prefill_min_tokens", model: model)?.int ?? 4096
                    TweakRow("A8 Min Prompt Tokens") {
                        TactileSegmentedControl(
                            options: TweakSchema.a8Thresholds,
                            selection: Binding(
                                get: { minTok },
                                set: { tm.stage("a8_prefill_min_tokens", value: .number(Double($0)), model: model, draftsDir: app.draftsDir) }
                            ),
                            tint: Palette.compute,
                            label: { "\($0 / 1024)K" }
                        )
                    }
                }
            }

            Hairline()
            let isQwen4 = model.configModelType == "qwen4_moe"
            let kvOn = tm.effective("turboquant_kv_enabled", model: model)?.bool ?? false
            TweakRow(
                "KV Cache Quantization (affine8)",
                hint: isQwen4 ? "Unsupported on Qwen4: 30 recurrent + 10 QSA layers use hybrid state caches." : nil,
                dimmed: isQwen4
            ) {
                if isQwen4 {
                    Text("Unsupported")
                        .font(Typo.monoCaption)
                        .foregroundStyle(Palette.text3)
                } else {
                    Toggle("KV Cache Quantization", isOn: Binding(
                        get: { kvOn },
                        set: { tm.stage("turboquant_kv_enabled", value: .bool($0), model: model, draftsDir: app.draftsDir) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .tint(Palette.compute)
                    .controlSize(.small)
                }
            }
        }
    }
}

private struct ThinkingSamplingSection: View {
    @Environment(AppModel.self) private var app
    let model: ModelEntry

    var body: some View {
        let tm = app.tweaks
        let guardBytes = app.telemetry.guardBytes > 0 ? app.telemetry.guardBytes : SystemSampler.metalCap
        let guardGB = Double(guardBytes) / Fmt.gib
        let suggestion = SuggestedSpec.forModel(model, guardGB: guardGB, draftsDir: app.draftsDir)
        let matchesSuggested = suggestion?.matches(model: model, draftsDir: app.draftsDir) ?? false

        TweakCard("Thinking & Sampling") {
            if let suggestion {
                TweakRow("Recommended for This Mac", hint: suggestion.summary) {
                    if matchesSuggested && !tm.isDirty {
                        Badge(text: "Matches", tint: Palette.live)
                    } else {
                        Button("Stage Recommended") {
                            tm.stageRecommended(suggestion, model: model, draftsDir: app.draftsDir)
                        }
                        .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                    }
                }
                Hairline()
            }
            let budgetOn = tm.effective("thinking_budget_enabled", model: model)?.bool ?? false
            TweakRow(
                "Thinking Budget",
                hint: budgetOn ? "Caps reasoning tokens per turn." : nil
            ) {
                HStack(spacing: Space.s) {
                    if !budgetOn {
                        Badge(text: "Unlimited", tint: Palette.text2)
                    }
                    Toggle("Cap Thinking Budget", isOn: Binding(
                        get: { budgetOn },
                        set: { tm.stage("thinking_budget_enabled", value: .bool($0), model: model, draftsDir: app.draftsDir) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .tint(Palette.compute)
                    .controlSize(.small)
                }
            }
            if budgetOn {
                let tokens = tm.effective("thinking_budget_tokens", model: model)?.int ?? 2048
                TweakRow("Token Budget") {
                    Stepper("\(Fmt.grouped(tokens)) tokens", value: Binding(
                        get: { tokens },
                        set: { tm.stage("thinking_budget_tokens", value: .number(Double($0)), model: model, draftsDir: app.draftsDir) }
                    ), in: 512...32768, step: 512)
                    .font(Typo.monoSmall.monospacedDigit())
                }
            }

            Hairline()
            Grid(alignment: .leading, horizontalSpacing: Space.l, verticalSpacing: Space.s) {
                GridRow {
                    numField("Temperature", key: "temperature", placeholder: "1.0", model: model)
                    numField("Top P", key: "top_p", placeholder: "0.95", model: model)
                }
                GridRow {
                    intField("Top K", key: "top_k", placeholder: "20", model: model)
                    numField("Min P", key: "min_p", placeholder: "0.0", model: model)
                }
                GridRow {
                    numField("Presence Penalty", key: "presence_penalty", placeholder: "0.0", model: model)
                    Color.clear.frame(height: 1)
                }
            }

            Hairline()
            let preserveOn = tm.effective("preserve_thinking", model: model)?.bool ?? false
            TweakRow("Preserve thinking across turns") {
                Toggle("Preserve thinking", isOn: Binding(
                    get: { preserveOn },
                    set: { tm.stage("preserve_thinking", value: .bool($0), model: model, draftsDir: app.draftsDir) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .tint(Palette.compute)
                .controlSize(.small)
            }

            let trustOn = tm.effective("trust_remote_code", model: model)?.bool ?? false
            TweakRow("Trust remote tokenizer code", hint: "Required for Qwen4 oQ reference segment encoder") {
                Toggle("Trust remote tokenizer code", isOn: Binding(
                    get: { trustOn },
                    set: { tm.stage("trust_remote_code", value: .bool($0), model: model, draftsDir: app.draftsDir) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .tint(Palette.compute)
                .controlSize(.small)
            }
        }
    }

    private func numField(_ title: String, key: String, placeholder: String, model: ModelEntry) -> some View {
        let tm = app.tweaks
        let cur = tm.effective(key, model: model)?.double
        return HStack(spacing: Space.s) {
            Text(title).font(.callout).foregroundStyle(Palette.text2)
            Spacer()
            TextField(placeholder, value: Binding(
                get: { cur },
                set: { tm.stage(key, value: $0.map(JSONValue.number), model: model, draftsDir: app.draftsDir) }
            ), format: .number)
            .font(Typo.monoSmall.monospacedDigit())
            .textFieldStyle(.plain)
            .multilineTextAlignment(.trailing)
            .padding(.horizontal, Space.s)
            .padding(.vertical, 5)
            .frame(width: 96)
            .insetCodeWell(fallbackRadius: Radius.control)
        }
    }

    private func intField(_ title: String, key: String, placeholder: String, model: ModelEntry) -> some View {
        let tm = app.tweaks
        let cur = tm.effective(key, model: model)?.int
        return HStack(spacing: Space.s) {
            Text(title).font(.callout).foregroundStyle(Palette.text2)
            Spacer()
            TextField(placeholder, value: Binding(
                get: { cur },
                set: { tm.stage(key, value: $0.map { .number(Double($0)) }, model: model, draftsDir: app.draftsDir) }
            ), format: .number)
            .font(Typo.monoSmall.monospacedDigit())
            .textFieldStyle(.plain)
            .multilineTextAlignment(.trailing)
            .padding(.horizontal, Space.s)
            .padding(.vertical, 5)
            .frame(width: 96)
            .insetCodeWell(fallbackRadius: Radius.control)
        }
    }
}

private struct ChangeBar: View {
    @Environment(AppModel.self) private var app
    let model: ModelEntry

    var body: some View {
        let tm = app.tweaks
        let keys = tm.staged.keys.sorted().map(TweakSchema.label).joined(separator: ", ")
        HStack(spacing: Space.m) {
            if tm.isApplying {
                ProgressView().controlSize(.small)
                Text(tm.applyStatus ?? "Applying…").font(.callout)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(tm.staged.count) change(s)" + (tm.needsReload && model.loaded ? " · reloads model" : " · applies live"))
                        .font(.callout.weight(.semibold))
                    if !keys.isEmpty {
                        Text(keys).font(Typo.monoCaption).foregroundStyle(Palette.text2).lineLimit(1)
                    }
                }
            }
            Spacer()
            Button("Discard") { tm.discard() }
                .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                .disabled(tm.isApplying)
            Button(tm.needsReload && model.loaded ? "Apply & Reload" : "Apply") { tm.apply(app: app) }
                .buttonStyle(AlloyPrimaryButtonStyle(compact: true))
                .disabled(tm.isApplying)
        }
        .padding(.horizontal, Space.l)
        .padding(.vertical, Space.m)
        .frame(maxWidth: 720)
        .chromeGlass(RoundedRectangle(cornerRadius: Radius.bar, style: .continuous))
    }
}

// MARK: - Experiments History View (hosted inside DiagnosticsSheet)

struct ExperimentsTableOnlyView: View {
    @Environment(AppModel.self) private var app
    @State private var sortOrder = [KeyPathComparator(\Experiment.ts, order: .reverse)]

    var body: some View {
        @Bindable var tm = app.tweaks
        let all = app.experiments.experiments

        VStack(spacing: 0) {
            HStack {
                Text("\(all.count) recorded measurement(s)").font(.callout).foregroundStyle(Palette.text2)
                Spacer()
                Button("Export JSONL") {
                    do {
                        let url = try app.experiments.export(all, repoPath: app.settings.repoPath)
                        app.toasts.show("Exported to \(url.lastPathComponent)", kind: .success)
                    } catch { app.toasts.show(error.localizedDescription, kind: .error) }
                }
                .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                .disabled(all.isEmpty)
            }
            .padding(.horizontal, Space.l)
            .padding(.vertical, Space.s)
            Hairline()

            if all.isEmpty {
                EmptyState(symbol: "chart.bar.xaxis", title: "No measurements yet",
                           message: "Run a Speed Check in Diagnostics to record throughput and memory snapshots.")
            } else {
                Table(all.sorted(using: sortOrder), selection: $tm.selectedExperimentIDs, sortOrder: $sortOrder) {
                    TableColumn("Time", value: \.ts) { e in Text(Fmt.dayTime(e.ts)).font(Typo.monoCaption) }.width(min: 95, ideal: 110)
                    TableColumn("Model", value: \.model) { e in Text(ModelAliases.alias(for: e.model)).font(Typo.monoSmall) }.width(min: 100, ideal: 120)
                    TableColumn("Decode", value: \.decodeSort) { e in Text(Fmt.tps(e.metrics.decodeTPSMedian)).font(Typo.monoSmall.weight(.medium)) }.width(min: 65, ideal: 75)
                    TableColumn("Prefill 8K", value: \.prefillSort) { e in Text(Fmt.tps(e.metrics.prefillTPS8K)).font(Typo.monoSmall) }.width(min: 70, ideal: 80)
                    TableColumn("Warm TTFT", value: \.ttftSort) { e in Text(Fmt.duration(e.metrics.ttftWarmS)).font(Typo.monoSmall) }.width(min: 70, ideal: 78)
                    TableColumn("RAM", value: \.ramSort) { e in Text(e.metrics.ramGiBPeak.map { String(format: "%.1f GiB", $0) } ?? "—").font(Typo.monoSmall) }.width(min: 65, ideal: 72)
                    TableColumn("Tool", value: \.toolSort) { e in
                        Text(e.metrics.toolCallOK == true ? "✓" : (e.metrics.toolCallOK == false ? "✗" : "—"))
                            .foregroundStyle(e.metrics.toolCallOK == true ? Palette.Status.ok : Palette.Status.bad)
                    }.width(36)
                }
            }
        }
        .background(Palette.surface)
    }
}
