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
    var affectsPerformance: Bool { staged.keys.contains { TweakSchema.affectsPerformance($0) } }

    func stageRecommended(_ spec: SuggestedSpec, model: ModelEntry?, draftsDir: String) {
        for (k, v) in spec.settings {
            stage(k, value: v, model: model, draftsDir: draftsDir)
        }
    }

    func stageSpeculative(_ rec: SpeculativeRecommendation, model: ModelEntry?, draftsDir: String) {
        for (k, v) in rec.settings {
            stage(k, value: v == .null ? nil : v, model: model, draftsDir: draftsDir)
        }
    }

    func applyTitle(for model: ModelEntry?) -> String {
        needsReload && model?.loaded == true ? "Apply & Reload" : "Apply"
    }

    func blockingError(app: AppModel, model: ModelEntry) -> String? {
        let guardBytes = app.telemetry.guardBytes > 0 ? app.telemetry.guardBytes : SystemSampler.metalCap
        return SpeculativeAdvisor.diagnostics(
            for: model,
            effective: { self.effective($0, model: model) },
            drafts: app.drafts,
            guardGB: Double(guardBytes) / Fmt.gib
        ).first(where: { $0.severity == .error })?.message
    }

    func apply(app: AppModel, runSpeedCheckAfter: Bool = false, closeAfter: Bool = false) {
        let t = app.telemetry
        guard let targetID = boundModelID,
              let model = t.model(targetID),
              isDirty, !isApplying, !model.isLoading,
              !t.busyModels.contains(targetID),
              blockingError(app: app, model: model) == nil else { return }
        let startGen = app.endpointGeneration
        let patchDict = staged
        let diffSummary = TweakSchema.summarize(diffEntries(model: model))
        let wasLoaded = model.loaded
        let shouldReload = wasLoaded && needsReload
        let shouldColdLoad = !wasLoaded && runSpeedCheckAfter
        let affectsHarnessCatalog = patchDict.keys.contains {
            $0 == "max_context_window" || $0 == "max_tokens" || $0 == "preserve_thinking"
        }

        t.busyModels.insert(targetID)
        isApplying = true
        applyStatus = "Saving \(patchDict.count) setting(s)…"
        Task {
            defer {
                if app.endpointGeneration == startGen { t.busyModels.remove(targetID) }
                isApplying = false
                applyStatus = nil
            }
            guard app.endpointGeneration == startGen else { return }
            let response: JSONValue
            do {
                response = try await app.client.putSettings(targetID, patch: ModelSettingsPatch(patchDict))
                guard app.endpointGeneration == startGen else { return }
                // Clear ONLY the submitted keys that were not edited again while saving!
                if boundModelID == targetID {
                    for (k, submittedVal) in patchDict where staged[k] == submittedVal {
                        staged.removeValue(forKey: k)
                    }
                }
            } catch {
                guard app.endpointGeneration == startGen else { return }
                app.toasts.show("Failed to save settings for \(model.alias): \(error.localizedDescription)", kind: .error, duration: .seconds(6))
                return
            }

            let reloadDeferred = response["reload_deferred"]?.bool == true
            var stillDeferred = false
            if (shouldReload || shouldColdLoad) && response["auto_reloaded"]?.bool != true {
                applyStatus = reloadDeferred ? "Waiting for active requests to finish…" : (shouldReload ? "Reloading \(model.alias)…" : "Loading \(model.alias)…")
                do {
                    if reloadDeferred {
                        try await app.waitForModelUnloaded(targetID, generation: startGen, issueUnload: false)
                        guard app.endpointGeneration == startGen else { return }
                        applyStatus = "Reloading \(model.alias)…"
                    } else if shouldReload && response["auto_unloaded"]?.bool != true {
                        try await app.unloadAndWait(targetID, generation: startGen)
                        guard app.endpointGeneration == startGen else { return }
                    }
                    _ = try await app.client.load(targetID)
                } catch {
                    guard app.endpointGeneration == startGen else { return }
                    await t.refreshModels()
                    guard app.endpointGeneration == startGen else { return }
                    if reloadDeferred {
                        stillDeferred = true
                    } else {
                        let operation = shouldReload ? "reload" : "load"
                        app.toasts.show("Saved settings, but \(operation) failed: \(error.localizedDescription)", kind: .warning, duration: .seconds(6))
                        return
                    }
                }
            }

            guard app.endpointGeneration == startGen else { return }
            await t.refreshModels()
            guard app.endpointGeneration == startGen else { return }
            if stillDeferred {
                app.toasts.show("Saved settings for \(model.alias); reload deferred while active requests finish.", kind: .info)
            } else {
                app.toasts.show("Applied to \(model.alias): \(diffSummary)", kind: .success)
            }
            if affectsHarnessCatalog {
                app.scheduleHarnessSyncIfNeeded(reason: "updated \(model.alias) metadata")
            }
            if runSpeedCheckAfter && !stillDeferred {
                app.showModelSettings = false
                app.runSpeedCheck(model: targetID, summary: diffSummary)
            } else if closeAfter && boundModelID == targetID && !isDirty {
                app.showModelSettings = false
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

        Group {
            if let model {
                ScrollView {
                    VStack(alignment: .leading, spacing: Space.l) {
                        SpeculativeSection(model: model)
                        ContextMemorySection(model: model)
                        ThinkingSamplingSection(model: model)
                    }
                    .padding(Space.l)
                    .disabled(tm.isApplying)
                }
                .softBottomScrollEdge()
                .background(Palette.surface)
            } else {
                EmptyState(symbol: "slider.horizontal.3", title: "No model selected")
                    .background(Palette.surface)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if (tm.isDirty || tm.isApplying), let model {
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

private struct TweakCard<Trailing: View, Content: View>: View {
    let title: String
    let subtitle: String?
    @ViewBuilder let trailing: () -> Trailing
    @ViewBuilder let content: () -> Content

    init(
        _ title: String,
        subtitle: String? = nil,
        @ViewBuilder trailing: @escaping () -> Trailing,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing
        self.content = content
    }

    init(_ title: String, subtitle: String? = nil, @ViewBuilder content: @escaping () -> Content) where Trailing == EmptyView {
        self.title = title
        self.subtitle = subtitle
        self.trailing = { EmptyView() }
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .center, spacing: Space.s) {
                    Text(title).sectionLabelStyle()
                    Spacer(minLength: Space.s)
                    trailing()
                }
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(Palette.text2)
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
    @State private var showAdvanced = false
    let model: ModelEntry

    var body: some View {
        let tm = app.tweaks
        let guardBytes = app.telemetry.guardBytes > 0 ? app.telemetry.guardBytes : SystemSampler.metalCap
        let guardGB = Double(guardBytes) / Fmt.gib
        let drafts = app.drafts
        let pleSSD = tm.effective("qwen4_ple_ssd_offload", model: model)?.bool ?? model.pleSSD
        let rec = SpeculativeAdvisor.recommend(for: model, guardGB: guardGB, drafts: drafts, pleSSD: pleSSD)
        let matchesRec = rec.matches(effective: { tm.effective($0, model: model) }, draftsDir: app.draftsDir)
        let diagnostics = SpeculativeAdvisor.diagnostics(
            for: model,
            effective: { tm.effective($0, model: model) },
            drafts: drafts,
            guardGB: guardGB
        )
        let latest = app.experiments.latest(for: model.id)

        let dflashOn = tm.effective("dflash_enabled", model: model)?.bool ?? false
        let mtpOn = tm.effective("mtp_enabled", model: model)?.bool ?? false
        let mode: SpeculativeModeChoice = dflashOn ? .dflash : (mtpOn ? .mtp : .off)
        let partitioned = SpeculativeAdvisor.partitionDrafts(drafts, for: model)

        TweakCard("Speculative Decoding", subtitle: rec.rationale) {
            HStack(spacing: Space.s) {
                if let tps = latest?.metrics.decodeTPSMedian {
                    Text("\(Fmt.tps(tps)) tok/s last")
                        .font(Typo.monoCaption.monospacedDigit())
                        .foregroundStyle(Palette.text2)
                }
                if !matchesRec {
                    Button("Use Recommended Decoding") {
                        tm.stageSpeculative(rec, model: model, draftsDir: app.draftsDir)
                    }
                    .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                    .help(rec.summary)
                } else {
                    Badge(text: "Recommended", tint: Palette.live)
                }
            }
        } content: {
            TweakRow("Mode", hint: modeHint(mode: mode, model: model)) {
                TactileSegmentedControl(
                    options: SpeculativeModeChoice.allCases,
                    selection: Binding(
                        get: { mode },
                        set: { next in
                            selectMode(next, model: model, drafts: drafts, pleSSD: pleSSD)
                        }
                    ),
                    tint: Palette.compute,
                    isDisabled: { choice in
                        switch choice {
                        case .off: false
                        case .mtp: !model.mtpCompatible && mode != .mtp
                        case .dflash: !model.dflashCompatible && mode != .dflash
                        }
                    },
                    helpText: { choice in
                        switch choice {
                        case .off: "Standard autoregressive decoding"
                        case .mtp:
                            model.mtpCompatible
                                ? "Built-in multi-token prediction heads (zero extra RAM)"
                                : (model.mtpReason.isEmpty ? "MTP is not supported by this checkpoint" : model.mtpReason)
                        case .dflash:
                            model.dflashCompatible
                                ? "External DFlash2 block draft model (+~1.6 GiB RAM at 4-bit)"
                                : (model.dflashReason.isEmpty ? "DFlash2 is not supported by this checkpoint" : model.dflashReason)
                        }
                    },
                    label: \.label
                )
            }

            if mode == .mtp {
                Hairline()
                let fixedDepth = tm.effective("mtp_fixed_depth", model: model)?.int
                let depth = MTPDepthChoice(rawValue: fixedDepth ?? 0) ?? .adaptive
                TweakRow("MTP Depth", hint: SpeculativeAdvisor.mtpDepthHint(fixedDepth: fixedDepth)) {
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

                if depth == .adaptive {
                    Hairline()
                    let maxDepth = tm.effective("mtp_adaptive_max_depth", model: model)?.int ?? 0
                    let maxOptions = TweakSchema.mtpAdaptiveMaxOptions.contains(maxDepth)
                        ? TweakSchema.mtpAdaptiveMaxOptions
                        : (TweakSchema.mtpAdaptiveMaxOptions + [maxDepth]).sorted()
                    TweakRow("Adaptive Max Depth", hint: "Upper cap for adaptive MTP lookahead (Auto uses oMLX default).") {
                        TactileSegmentedControl(
                            options: maxOptions,
                            selection: Binding(
                                get: { maxDepth },
                                set: { tm.stage("mtp_adaptive_max_depth", value: $0 == 0 ? nil : .number(Double($0)), model: model, draftsDir: app.draftsDir) }
                            ),
                            tint: Palette.compute,
                            label: { $0 == 0 ? "Auto" : "\($0)" }
                        )
                    }
                }
            }

            if mode == .dflash {
                Hairline()
                let draft = tm.effective("dflash_draft_model", model: model)?.string ?? ""
                TweakRow("Draft Model", hint: draftRowHint(draftPath: draft, model: model)) {
                    HStack(spacing: Space.xs) {
                        Picker("Draft Model", selection: Binding(
                            get: { draft },
                            set: { tm.stage("dflash_draft_model", value: $0.isEmpty ? nil : .string($0), model: model, draftsDir: app.draftsDir) }
                        )) {
                            Text("None").tag("")
                            if !partitioned.matching.isEmpty {
                                ForEach(partitioned.matching) { d in
                                    Text("\(d.slug) (Recommended)").tag(d.path)
                                }
                            }
                            if !partitioned.matching.isEmpty && !partitioned.other.isEmpty {
                                Divider()
                            }
                            ForEach(partitioned.other) { d in
                                Text(d.slug).tag(d.path)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 260, alignment: .trailing)

                        Button {
                            app.refreshDrafts()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.caption)
                                .foregroundStyle(Palette.text2)
                                .frame(width: 24, height: 24)
                                .background(Palette.fill, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).strokeBorder(Palette.hairline.opacity(0.8), lineWidth: 0.75))
                        }
                        .buttonStyle(.plain)
                        .help("Rescan \(app.draftsDir) for downloaded draft models")
                    }
                }

                Hairline()
                let block = tm.effective("dflash_block_size", model: model)?.int ?? SpeculativeAdvisor.recommendedBlockSize(for: model)
                let blockOptions = TweakSchema.dflashBlockOptions.contains(block)
                    ? TweakSchema.dflashBlockOptions
                    : (TweakSchema.dflashBlockOptions + [block]).sorted()
                TweakRow("Block Size", hint: SpeculativeAdvisor.blockSizeHint(for: model)) {
                    TactileSegmentedControl(
                        options: blockOptions,
                        selection: Binding(
                            get: { block },
                            set: { tm.stage("dflash_block_size", value: .number(Double($0)), model: model, draftsDir: app.draftsDir) }
                        ),
                        tint: Palette.compute,
                        label: { "\($0)" }
                    )
                }

                Hairline()
                let verify = tm.effective("dflash_verify_mode", model: model)?.string ?? "adaptive"
                TweakRow("Verify Mode", hint: SpeculativeAdvisor.verifyModeHint(verify)) {
                    TactileSegmentedControl(
                        options: TweakSchema.verifyModes,
                        selection: Binding(
                            get: { verify },
                            set: { tm.stage("dflash_verify_mode", value: .string($0), model: model, draftsDir: app.draftsDir) }
                        ),
                        tint: Palette.compute,
                        label: { mode in
                            switch mode {
                            case "adaptive": "Adaptive"
                            case "dflash": "Full"
                            case "greedy": "Greedy"
                            default: mode.capitalized
                            }
                        }
                    )
                }

                Hairline()
                let qOn = tm.effective("dflash_draft_quant_enabled", model: model)?.bool ?? true
                let bits = DraftQuantChoice(rawValue: qOn ? (tm.effective("dflash_draft_quant_weight_bits", model: model)?.int ?? 4) : 0) ?? .q4
                TweakRow("Draft Quantization", hint: SpeculativeAdvisor.draftQuantHint(bits: bits.rawValue)) {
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

                Hairline()
                DisclosureGroup("Advanced DFlash2", isExpanded: $showAdvanced) {
                    VStack(alignment: .leading, spacing: Space.s) {
                        TweakRow("Custom Block Size", hint: "Fine-tune any block size from 2 to 16.") {
                            Stepper("\(block)", value: Binding(
                                get: { block },
                                set: { tm.stage("dflash_block_size", value: .number(Double($0)), model: model, draftsDir: app.draftsDir) }
                            ), in: 2...16)
                            .font(Typo.monoSmall.monospacedDigit())
                        }
                        Hairline()
                        let win = tm.effective("dflash_draft_window_size", model: model)?.int ?? 0
                        let winOptions = TweakSchema.dflashWindowOptions.contains(win)
                            ? TweakSchema.dflashWindowOptions
                            : (TweakSchema.dflashWindowOptions + [win]).sorted()
                        TweakRow("Draft Context Window", hint: "Limits draft KV window on very long prompts (Auto uses oMLX default).") {
                            TactileSegmentedControl(
                                options: winOptions,
                                selection: Binding(
                                    get: { win },
                                    set: { tm.stage("dflash_draft_window_size", value: $0 == 0 ? nil : .number(Double($0)), model: model, draftsDir: app.draftsDir) }
                                ),
                                tint: Palette.compute,
                                label: { $0 == 0 ? "Auto" : "\($0 / 1024)K" }
                            )
                        }
                    }
                    .padding(.top, Space.s)
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(Palette.text2)
            }

            if let missing = rec.missingDraft, mode != .off || model.dflashCompatible {
                Hairline()
                HStack(spacing: Space.s) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("DFlash2 draft not installed yet")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Palette.text)
                        Text("\(missing.repo) · \(String(format: "%.2f", missing.diskGiB)) GiB on disk")
                            .font(Typo.monoCaption)
                            .foregroundStyle(Palette.text2)
                    }
                    Spacer()
                    CopyButton(value: missing.downloadCommand(draftsDir: app.draftsDir))
                    Button("Download in Terminal…") {
                        app.openInTerminal(
                            missing.downloadCommand(draftsDir: app.draftsDir),
                            title: "Download \(missing.slug)"
                        )
                    }
                    .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                }
            }

            if !diagnostics.isEmpty {
                Hairline()
                VStack(alignment: .leading, spacing: Space.xs) {
                    ForEach(diagnostics) { d in
                        StatusLine(
                            kind: d.severity == .error ? .bad : (d.severity == .warn ? .warn : .info),
                            text: d.message
                        )
                    }
                }
            }
        }
    }

    private func selectMode(_ next: SpeculativeModeChoice, model: ModelEntry, drafts: [DraftModel], pleSSD: Bool) {
        let tm = app.tweaks
        tm.stage("dflash_enabled", value: .bool(next == .dflash), model: model, draftsDir: app.draftsDir)
        tm.stage("mtp_enabled", value: .bool(next == .mtp), model: model, draftsDir: app.draftsDir)
        if next == .dflash {
            let curDraft = tm.effective("dflash_draft_model", model: model)?.string ?? ""
            let needsDraft = curDraft.isEmpty || {
                if case .mismatch = SpeculativeAdvisor.draftFit(for: model, draftPathOrSlug: curDraft) { return true }
                return false
            }()
            if needsDraft, let preferred = SpeculativeAdvisor.preferredLocalDraft(for: model, drafts: drafts) {
                tm.stage("dflash_draft_model", value: .string(preferred.path), model: model, draftsDir: app.draftsDir)
            }
            if tm.effective("dflash_block_size", model: model) == nil {
                let recBlock = SpeculativeAdvisor.recommendedBlockSize(for: model)
                tm.stage("dflash_block_size", value: .number(Double(recBlock)), model: model, draftsDir: app.draftsDir)
            }
            if tm.effective("dflash_verify_mode", model: model) == nil {
                let recVerify = SpeculativeAdvisor.recommendedVerifyMode(for: model, pleSSD: pleSSD)
                tm.stage("dflash_verify_mode", value: .string(recVerify), model: model, draftsDir: app.draftsDir)
            }
            if tm.effective("dflash_draft_quant_enabled", model: model) == nil {
                tm.stage("dflash_draft_quant_enabled", value: .bool(true), model: model, draftsDir: app.draftsDir)
                tm.stage("dflash_draft_quant_weight_bits", value: .number(4), model: model, draftsDir: app.draftsDir)
            }
        }
    }

    private func modeHint(mode: SpeculativeModeChoice, model: ModelEntry) -> String? {
        switch mode {
        case .off:
            if !model.dflashCompatible && !model.mtpCompatible {
                return "Neither DFlash2 nor MTP is supported by this checkpoint."
            }
            return "Standard token-by-token decoding."
        case .mtp:
            return "Uses built-in MTP heads · zero extra RAM."
        case .dflash:
            return "External block draft · changes take effect on reload."
        }
    }

    private func draftRowHint(draftPath: String, model: ModelEntry) -> String? {
        guard !draftPath.isEmpty else { return "Stored under ~/.omlx/drafts" }
        switch SpeculativeAdvisor.draftFit(for: model, draftPathOrSlug: draftPath) {
        case .recommended: return "Matched to \(SpeculativeAdvisor.knownDraft(for: model)?.family ?? model.alias)."
        case .compatible: return "Compatible draft."
        case .mismatch(let fam): return "Mismatched family (expected \(fam))."
        case .unknown: return "Custom local draft."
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
                .accessibilityLabel("Context Window")
                .accessibilityIdentifier("alloy.tweaks.contextWindow")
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

        TweakCard("Thinking & Sampling") {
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
        let blocker = tm.blockingError(app: app, model: model)
        let applyDisabled = tm.isApplying || blocker != nil || model.isLoading || app.telemetry.busyModels.contains(model.id)
        let keys = tm.staged.keys.sorted().map(TweakSchema.label).joined(separator: ", ")

        VStack(alignment: .leading, spacing: Space.s) {
            if let blocker, !tm.isApplying {
                StatusLine(kind: .bad, text: blocker)
            }
            HStack(spacing: Space.m) {
                if tm.isApplying {
                    ProgressView().controlSize(.small)
                    Text(tm.applyStatus ?? "Applying…").font(.callout)
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(tm.staged.count) change(s)" + (tm.needsReload && model.loaded ? " · reloads model" : (tm.needsReload ? " · applies on next load" : " · applies live")))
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
                if tm.affectsPerformance {
                    Button("Apply & Test") { tm.apply(app: app, runSpeedCheckAfter: true) }
                        .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                        .disabled(applyDisabled)
                        .help(model.loaded
                              ? "Save settings and run a Speed Check"
                              : "Save settings, load the model, and run a Speed Check")
                }
                Button(tm.applyTitle(for: model)) { tm.apply(app: app) }
                    .buttonStyle(AlloyPrimaryButtonStyle(compact: true))
                    .disabled(applyDisabled)
            }
        }
        .padding(.horizontal, Space.l)
        .padding(.vertical, Space.m)
        .frame(maxWidth: 740)
        .chromeGlass(RoundedRectangle(cornerRadius: Radius.bar, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("alloy.tweaks.changeBar")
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
                    TableColumn("Time", value: \.ts) { e in Text(Fmt.dayTime(e.ts)).font(Typo.monoCaption) }.width(min: 90, ideal: 104)
                    TableColumn("Model", value: \.model) { e in Text(ModelAliases.alias(for: e.model)).font(Typo.monoSmall) }.width(min: 92, ideal: 110)
                    TableColumn("Speculative") { e in
                        Text(ModelEntry.speculativeSummary(from: e.settings))
                            .font(Typo.monoCaption)
                            .foregroundStyle(Palette.text2)
                    }.width(min: 110, ideal: 138)
                    TableColumn("Decode", value: \.decodeSort) { e in Text(Fmt.tps(e.metrics.decodeTPSMedian)).font(Typo.monoSmall.weight(.medium)) }.width(min: 60, ideal: 68)
                    TableColumn("Prefill 8K", value: \.prefillSort) { e in Text(Fmt.tps(e.metrics.prefillTPS8K)).font(Typo.monoSmall) }.width(min: 66, ideal: 74)
                    TableColumn("Warm TTFT", value: \.ttftSort) { e in Text(Fmt.duration(e.metrics.ttftWarmS)).font(Typo.monoSmall) }.width(min: 66, ideal: 74)
                    TableColumn("RAM", value: \.ramSort) { e in Text(e.metrics.ramGiBPeak.map { String(format: "%.1f GiB", $0) } ?? "—").font(Typo.monoSmall) }.width(min: 60, ideal: 68)
                    TableColumn("Tool", value: \.toolSort) { e in
                        Text(e.metrics.toolCallOK == true ? "✓" : (e.metrics.toolCallOK == false ? "✗" : "—"))
                            .foregroundStyle(e.metrics.toolCallOK == true ? Palette.Status.ok : Palette.Status.bad)
                    }.width(34)
                }
            }
        }
        .background(Palette.surface)
    }
}
