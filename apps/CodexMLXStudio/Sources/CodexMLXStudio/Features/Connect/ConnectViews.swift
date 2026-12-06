import SwiftUI

enum ConnectClientTab: String, CaseIterable, Identifiable {
    case t3 = "t3"
    case pi = "pi"
    case codex = "codex"
    case opencode = "opencode"
    case claude = "claude"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .t3: "T3 Code"
        case .pi: "Pi"
        case .codex: "Codex"
        case .opencode: "OpenCode"
        case .claude: "Claude Code"
        }
    }

    var bridgeID: String { rawValue }
}

struct ProbeOutcome: Equatable {
    var modelID: String
    var ok: Bool
    var ttft: Double?
    var detail: String
}

struct ConfigureProposal: Identifiable {
    let id = UUID()
    let plan: ConfigurePlan
    let apply: @MainActor () async throws -> Void
}

@Observable
final class ConnectModel {
    var clients: [ClientStatus] = []
    var selectedTab: ConnectClientTab = .t3
    var piThinking = "high"
    var piMakeDefault = false
    var openCodeMakeDefault = false
    var claudeCrossSession = false
    var probes: [String: ProbeOutcome] = [:]
    var probing: Set<String> = []
    var mcpVerify: MCPVerifyResult?
    var verifyingMCP = false
    var pendingProposal: ConfigureProposal?
    var isLoading = false

    func refresh(app: AppModel) {
        isLoading = true
        probes.removeAll()
        if mcpVerify?.baseURL != app.settings.rootURL.absoluteString {
            mcpVerify = nil
        }
        let baseURL = app.settings.rootURL.absoluteString
        Task {
            defer { isLoading = false }
            do {
                clients = try await BridgeRunner.clients(
                    repo: app.settings.repoPath,
                    defaultModel: app.telemetry.defaultModelID,
                    baseURL: baseURL
                )
            } catch {
                app.toasts.show("Failed to inspect clients: \(error.localizedDescription)", kind: .error)
            }
        }
    }

    func status(for tab: ConnectClientTab) -> ClientStatus? {
        clients.first { $0.id == tab.bridgeID }
    }

    /// Connected catalog harnesses whose saved oMLX model list differs from live local models.
    var driftedClients: [ClientStatus] {
        clients.filter { $0.id != "t3" && $0.catalogDrift?.hasDrift == true }
    }

    func previewSyncAll(app: AppModel, targets: [String]? = nil) {
        let capturedRepo = app.settings.repoPath
        let capturedBaseURL = app.settings.rootURL.absoluteString
        Task { [weak self] in
            guard let self else { return }
            do {
                let plan = try await BridgeRunner.syncClients(
                    repo: capturedRepo,
                    clients: targets,
                    baseURL: capturedBaseURL,
                    dryRun: true
                )
                pendingProposal = ConfigureProposal(plan: plan) { [weak self] in
                    let applied = try await BridgeRunner.syncClients(
                        repo: capturedRepo,
                        clients: targets,
                        baseURL: capturedBaseURL,
                        dryRun: false
                    )
                    let names = applied.syncedClients.joined(separator: ", ")
                    app.toasts.show("Synced local models to \(names.isEmpty ? "harnesses" : names)", kind: .success)
                    self?.refresh(app: app)
                }
            } catch {
                app.toasts.show(error.localizedDescription, kind: .error)
            }
        }
    }

    func previewConfigureT3Bridge(enablePi: Bool, alsoSyncPi: Bool, app: AppModel) {
        let capturedRepo = app.settings.repoPath
        let capturedBaseURL = app.settings.rootURL.absoluteString
        let targets: [String] = alsoSyncPi ? ["pi", "t3"] : ["t3"]
        Task { [weak self] in
            guard let self else { return }
            do {
                let plan: ConfigurePlan
                if enablePi && alsoSyncPi {
                    plan = try await BridgeRunner.syncClients(
                        repo: capturedRepo,
                        clients: targets,
                        baseURL: capturedBaseURL,
                        dryRun: true
                    )
                } else {
                    plan = try await BridgeRunner.configureT3(
                        repo: capturedRepo,
                        driver: "pi",
                        enabled: enablePi,
                        dryRun: true
                    )
                }
                pendingProposal = ConfigureProposal(plan: plan) { [weak self] in
                    if enablePi && alsoSyncPi {
                        _ = try await BridgeRunner.syncClients(
                            repo: capturedRepo,
                            clients: targets,
                            baseURL: capturedBaseURL,
                            dryRun: false
                        )
                    } else {
                        _ = try await BridgeRunner.configureT3(
                            repo: capturedRepo,
                            driver: "pi",
                            enabled: enablePi,
                            dryRun: false
                        )
                    }
                    app.toasts.show(enablePi ? "Enabled Pi local bridge in T3 Code" : "Disabled Pi provider in T3 Code", kind: .success)
                    self?.refresh(app: app)
                }
            } catch {
                app.toasts.show(error.localizedDescription, kind: .error)
            }
        }
    }

    func previewConfigure(tab: ConnectClientTab, app: AppModel) {
        if tab == .t3 {
            previewConfigureT3Bridge(enablePi: true, alsoSyncPi: true, app: app)
            return
        }
        guard let model = app.effectiveSelectedModelID else { return }
        let ctx = app.selectedModel?.contextWindow
        let bridgeClient = tab == .codex ? "codex-profile" : tab.bridgeID
        guard ["pi", "opencode", "codex-profile"].contains(bridgeClient) else { return }
        let makeDef = tab == .opencode ? openCodeMakeDefault : (tab == .pi ? piMakeDefault : false)
        // Only send Pi's thinking picker to Pi (never leak Pi thinking level into Codex profile!)
        let capturedThinking: String? = tab == .pi ? piThinking : nil
        let capturedRepo = app.settings.repoPath
        let capturedBaseURL = app.settings.rootURL.absoluteString
        Task { [weak self] in
            guard let self else { return }
            do {
                let plan = try await BridgeRunner.configure(
                    repo: capturedRepo, client: bridgeClient, model: model,
                    thinking: capturedThinking,
                    context: ctx, baseURL: capturedBaseURL,
                    makeDefault: makeDef,
                    t3: false, dryRun: true
                )
                pendingProposal = ConfigureProposal(plan: plan) { [weak self] in
                    _ = try await BridgeRunner.configure(
                        repo: capturedRepo, client: bridgeClient, model: model,
                        thinking: capturedThinking, context: ctx,
                        baseURL: capturedBaseURL,
                        makeDefault: makeDef,
                        t3: false, dryRun: false
                    )
                    app.toasts.show("Updated \(tab.label) configuration cleanly", kind: .success)
                    self?.refresh(app: app)
                }
            } catch {
                app.toasts.show(error.localizedDescription, kind: .error)
            }
        }
    }

    func previewConfigureMCP(tab: ConnectClientTab, app: AppModel) {
        let clientID: String
        switch tab {
        case .opencode: clientID = "opencode"
        case .claude: clientID = "claude"
        case .codex: clientID = "codex"
        default: return
        }
        let capturedRepo = app.settings.repoPath
        let capturedBaseURL = app.settings.rootURL.absoluteString
        Task { [weak self] in
            guard let self else { return }
            do {
                let plan = try await BridgeRunner.configureMCP(
                    repo: capturedRepo, client: clientID,
                    baseURL: capturedBaseURL, dryRun: true
                )
                pendingProposal = ConfigureProposal(plan: plan) { [weak self] in
                    _ = try await BridgeRunner.configureMCP(
                        repo: capturedRepo, client: clientID,
                        baseURL: capturedBaseURL, dryRun: false
                    )
                    app.toasts.show("Registered Alloy MCP in \(clientID)", kind: .success)
                    self?.refresh(app: app)
                }
            } catch {
                app.toasts.show(error.localizedDescription, kind: .error)
            }
        }
    }

    func runVerifyMCP(app: AppModel) {
        verifyingMCP = true
        let baseURL = app.settings.rootURL.absoluteString
        Task {
            defer { verifyingMCP = false }
            do {
                mcpVerify = try await BridgeRunner.verifyMCP(repo: app.settings.repoPath, baseURL: baseURL)
            } catch {
                mcpVerify = MCPVerifyResult(json: .object(["ok": .bool(false), "base_url": .string(baseURL), "error": .string(error.localizedDescription)]))
            }
        }
    }

    func launch(tab: ConnectClientTab, app: AppModel) {
        guard let model = app.effectiveSelectedModelID else { return }
        let cliClient = tab == .t3 ? "pi" : tab.bridgeID
        let ctx = app.selectedModel?.contextWindow ?? 1_048_576
        Task {
            do {
                let built = try await BridgeRunner.command(
                    repo: app.settings.repoPath, client: cliClient, model: model,
                    thinking: piThinking, context: ctx,
                    baseURL: app.settings.rootURL.absoluteString,
                    tiers: (nil, nil, nil), crossSession: claudeCrossSession,
                    cwd: app.settings.projectDirectory
                )
                app.openInTerminal(built.shell, title: tab.label)
            } catch {
                app.toasts.show(error.localizedDescription, kind: .error)
            }
        }
    }

    func copyCommand(tab: ConnectClientTab, raw: Bool = false, app: AppModel) {
        guard let model = app.effectiveSelectedModelID else { return }
        let cliClient = tab == .t3 ? "pi" : tab.bridgeID
        let ctx = app.selectedModel?.contextWindow ?? 1_048_576
        Task {
            do {
                let built = try await BridgeRunner.command(
                    repo: app.settings.repoPath, client: cliClient, model: model,
                    thinking: piThinking, context: ctx,
                    baseURL: app.settings.rootURL.absoluteString,
                    tiers: (nil, nil, nil), crossSession: claudeCrossSession, cwd: nil
                )
                Clipboard.copy(raw ? built.rawShell : built.shell)
                app.toasts.show("Copied \(tab.label) command", kind: .success, duration: .seconds(1.8))
            } catch {
                app.toasts.show(error.localizedDescription, kind: .error)
            }
        }
    }

    func testModelAPI(tab: ConnectClientTab, app: AppModel) {
        guard let model = app.effectiveSelectedModelID, let st = status(for: tab) else { return }
        guard app.selectedModel?.loaded == true else {
            app.toasts.show("Load \(ModelAliases.alias(for: model)) first.", kind: .warning)
            return
        }
        let key = "\(tab.rawValue):\(model)"
        probing.insert(key)
        let ep: ChatEndpoint = st.proto.contains("responses") ? .responses : (st.proto.contains("messages") ? .messages : .chat)
        Task {
            defer { probing.remove(key) }
            let spec = ChatSpec(
                endpoint: ep, model: model,
                turns: [ChatTurn(role: "user", content: "Read src/app.py using the read_file tool.")],
                tools: [TestPresets.readFile], thinking: .off,
                sampling: SamplingOverrides(temperature: 0, maxTokens: 128)
            )
            do {
                let res = try await ChatRunner.run(client: app.client, spec: spec)
                let v = TestValidators.toolCall(res.outcome, tools: [TestPresets.readFile])
                probes[key] = ProbeOutcome(modelID: model, ok: v.passed, ttft: res.ttft, detail: v.detail)
            } catch {
                probes[key] = ProbeOutcome(modelID: model, ok: false, ttft: nil, detail: error.localizedDescription)
            }
        }
    }
}

// MARK: - Canonical Connect View (One Client at a Time: Use This Model + Set Up Alloy MCP Tools)

struct ConnectView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        @Bindable var cm = app.connect
        let tab = cm.selectedTab
        let model = app.selectedModel
        let client = cm.status(for: tab)

        ScrollView {
            VStack(alignment: .leading, spacing: Space.l) {
                // 1. Segmented Harness Strip: [ T3 Code ] | [ Pi  Codex  OpenCode  Claude Code ] + Refresh
                HStack(spacing: Space.s) {
                    HStack(spacing: 3) {
                        ForEach(ConnectClientTab.allCases) { item in
                            if item == .pi {
                                Hairline(vertical: true)
                                    .frame(height: 18)
                                    .padding(.horizontal, 4)
                            }
                            let active = cm.selectedTab == item
                            let st = cm.status(for: item)
                            let hasDrift = st?.catalogDrift?.hasDrift == true
                            let dotColor: Color = {
                                guard let st else { return Palette.text3 }
                                if hasDrift { return Palette.offload }
                                if item == .t3 {
                                    return (st.t3Installed && st.t3PiEnabled && !st.t3PiModels.isEmpty) ? Palette.live : (st.t3Installed ? Palette.offload : Palette.text3)
                                }
                                return st.configured ? Palette.live : (st.installed ? Palette.offload : Palette.text3)
                            }()

                            Button {
                                if reduceMotion { cm.selectedTab = item }
                                else { withAnimation(.snappy(duration: 0.16)) { cm.selectedTab = item } }
                            } label: {
                                HStack(spacing: 6) {
                                    Circle().fill(dotColor).frame(width: 6, height: 6)
                                    Text(item.label)
                                        .font(.callout.weight(active ? .semibold : .medium))
                                        .foregroundStyle(active ? Palette.text : Palette.text2)
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity)
                                .frame(height: 30)
                                .background(
                                    active ? Palette.segmentThumb : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(active ? Palette.hairline : Color.clear, lineWidth: 0.75)
                                )
                                .shadow(color: active ? Color.black.opacity(scheme == .dark ? 0.20 : 0.06) : .clear, radius: 2, y: 1)
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier(AccessibilityID.connectClientTab(item.rawValue))
                        }
                    }
                    .padding(3)
                    .insetCodeWell(fallbackRadius: Radius.control)

                    Button {
                        cm.refresh(app: app)
                    } label: {
                        Group {
                            if cm.isLoading {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                        }
                        .frame(width: 18, height: 26)
                    }
                    .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                    .accessibilityIdentifier(AccessibilityID.connectRefreshButton)
                    .help("Re-scan local harness configs")
                    .disabled(cm.isLoading)
                }

                // Compact Catalog Drift Banner whenever connected harnesses are out of sync with live local models
                if !cm.driftedClients.isEmpty {
                    let summary = cm.driftedClients
                        .compactMap { c -> String? in
                            guard let d = c.catalogDrift, d.hasDrift else { return nil }
                            return "\(c.displayName): \(d.shortSummary)"
                        }
                        .joined(separator: " · ")
                    Banner(tint: Palette.offload, symbol: "arrow.triangle.2.circlepath") {
                        HStack(spacing: Space.m) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Local model catalog changed")
                                    .font(.callout.weight(.semibold))
                                Text(summary)
                                    .font(Typo.monoCaption)
                                    .foregroundStyle(Palette.text2)
                            }
                            Spacer()
                            Button("Review & Sync All…") {
                                cm.previewSyncAll(app: app)
                            }
                            .buttonStyle(AlloyPrimaryButtonStyle(compact: true))
                        }
                    }
                }

                // 2. Job 1 (Client Model Setup) + Job 2 (Alloy MCP Server)
                VStack(alignment: .leading, spacing: Space.l) {
                    UseModelSection(tab: tab, client: client, model: model)
                    MCPSetupSection(tab: tab, client: client)
                }
                .id(tab)
                .transition(.opacity)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: tab)
            }
            .frame(maxWidth: 820, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, Space.xxl)
            .padding(.vertical, Space.xl)
        }
        .softTopScrollEdge()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AccessibilityID.connectScreen)
        .onAppear {
            if cm.clients.isEmpty && !cm.isLoading { cm.refresh(app: app) }
        }
        .sheet(item: $cm.pendingProposal) { proposal in
            ConfigureDiffSheet(proposal: proposal)
        }
    }
}

// MARK: - Job 1: Use This Model

private struct UseModelSection: View {
    @Environment(AppModel.self) private var app
    let tab: ConnectClientTab
    let client: ClientStatus?
    let model: ModelEntry?

    var body: some View {
        @Bindable var cm = app.connect
        let modelID = model?.id ?? ""
        let probeKey = "\(tab.rawValue):\(modelID)"
        let probe = cm.probes[probeKey]
        let endpointURL = tab == .claude ? app.settings.anthropicBase : app.settings.openAIBase

        VStack(alignment: .leading, spacing: Space.m) {
            HStack(alignment: .top, spacing: Space.m) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(tab.label)
                        .font(.headline)
                    Text(statusSummary)
                        .font(.callout)
                        .foregroundStyle(Palette.text2)
                }
                Spacer(minLength: Space.m)
                HStack(spacing: Space.s) {
                    HStack(spacing: 4) {
                        Text(endpointURL)
                            .font(Typo.monoCaption)
                            .foregroundStyle(Palette.text3)
                        CopyButton(value: endpointURL)
                    }
                    if client != nil {
                        Badge(text: readinessBadge.label, tint: readinessBadge.tint)
                    } else if cm.isLoading {
                        Badge(text: "Checking…", tint: Palette.text2)
                    }
                }
            }

            if let nextStep = missingStep {
                Banner(tint: Palette.offload) {
                    HStack {
                        Text(nextStep.message)
                        Spacer()
                        if let cmd = nextStep.command {
                            CopyButton(value: cmd, label: "Copy")
                        }
                    }
                }
            }

            // Client-specific minimal controls (T3 Code shows compositional driver bridges; Pi owns Pi thinking & defaults)
            if tab == .t3 {
                if let instances = client?.providerInstances, !instances.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Provider Bridges in ~/.t3/userdata/settings.json")
                            .sectionLabelStyle()
                        ForEach(instances) { inst in
                            HStack(spacing: Space.m) {
                                Circle()
                                    .fill(inst.localBridge ? (inst.enabled && inst.modelCount > 0 ? Palette.live : Palette.offload) : (inst.enabled ? Palette.text2 : Palette.text3))
                                    .frame(width: 6, height: 6)
                                VStack(alignment: .leading, spacing: 1) {
                                    HStack(spacing: 6) {
                                        Text(inst.displayName)
                                            .font(.callout.weight(.medium))
                                            .foregroundStyle(inst.localBridge ? Palette.text : Palette.text2)
                                        if inst.localBridge {
                                            Badge(
                                                text: inst.enabled ? "\(inst.modelCount) local models" : "Disabled",
                                                tint: inst.enabled && inst.modelCount > 0 ? Palette.live : Palette.offload
                                            )
                                        } else {
                                            Text(inst.enabled ? "Enabled" : "Disabled")
                                                .font(Typo.monoCaption)
                                                .foregroundStyle(Palette.text3)
                                        }
                                    }
                                    Text(inst.detail)
                                        .font(.caption)
                                        .foregroundStyle(Palette.text3)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: Space.s)
                                if inst.localBridge {
                                    Button("Pi Settings →") {
                                        cm.selectedTab = .pi
                                    }
                                    .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                                }
                            }
                            .padding(.horizontal, Space.m)
                            .padding(.vertical, 8)
                            .insetCodeWell(fallbackRadius: Radius.control)
                        }
                    }
                }
            } else if tab == .pi {
                VStack(alignment: .leading, spacing: Space.m) {
                    HStack(spacing: Space.m) {
                        Text("Thinking level").font(.callout).foregroundStyle(Palette.text2)
                        Spacer(minLength: Space.s)
                        TactileSegmentedControl(
                            selection: $cm.piThinking,
                            options: [
                                ("off", "Off"),
                                ("low", "Low"),
                                ("medium", "Med"),
                                ("high", "High"),
                                ("xhigh", "xHigh"),
                            ],
                            tint: Palette.thinking
                        )
                        .accessibilityIdentifier(AccessibilityID.connectThinkingPicker)
                    }
                    if client?.currentDefault != "omlx/\(modelID)" {
                        Toggle(isOn: $cm.piMakeDefault) {
                            let current = client?.currentDefault ?? "unset"
                            Text("Set as Pi default (currently \(current))")
                                .font(.callout)
                                .foregroundStyle(Palette.text2)
                        }
                        .toggleStyle(.switch).tint(Palette.compute)
                        .controlSize(.mini)
                    }
                }
            } else if tab == .opencode {
                if client?.currentDefault != "omlx/\(modelID)" && client?.currentDefault != modelID {
                    Toggle(isOn: $cm.openCodeMakeDefault) {
                        Text("Set as OpenCode default (currently \(client?.currentDefault ?? "unset"))")
                            .font(.callout)
                            .foregroundStyle(Palette.text2)
                    }
                    .toggleStyle(.switch).tint(Palette.compute)
                    .controlSize(.mini)
                }
            } else if tab == .claude {
                Toggle(isOn: $cm.claudeCrossSession) {
                    Text("Enable cross-session messaging")
                        .font(.callout)
                        .foregroundStyle(Palette.text2)
                }
                .toggleStyle(.switch).tint(Palette.compute)
                .controlSize(.mini)
            }

            // ONE clear primary action appropriate to this client
            HStack(spacing: Space.s) {
                switch tab {
                case .t3:
                    let piEnabled = client?.t3PiEnabled == true
                    let needsSync = client?.catalogDrift?.hasDrift == true || (client?.t3PiModels.isEmpty ?? true)
                    Button(!piEnabled ? "Enable Pi Bridge & Sync…" : (needsSync ? "Sync Local Catalog…" : "Review T3 Bridge Config…")) {
                        cm.previewConfigureT3Bridge(enablePi: true, alsoSyncPi: true, app: app)
                    }
                    .buttonStyle(AlloyPrimaryButtonStyle())
                    .accessibilityIdentifier(AccessibilityID.connectConfigureButton)
                case .pi:
                    Button(isModelRegistered ? "Sync & Review Pi Config…" : "Configure Pi…") {
                        cm.previewConfigure(tab: .pi, app: app)
                    }
                    .buttonStyle(AlloyPrimaryButtonStyle())
                    .accessibilityIdentifier(AccessibilityID.connectConfigureButton)
                    .disabled(model == nil)
                    Button("Launch Pi in Terminal") { cm.launch(tab: .pi, app: app) }
                        .buttonStyle(AlloySecondaryButtonStyle())
                        .disabled(!isInstalled || model == nil)
                case .codex:
                    Button("Launch Codex in Terminal") { cm.launch(tab: .codex, app: app) }
                        .buttonStyle(AlloyPrimaryButtonStyle())
                        .accessibilityIdentifier(AccessibilityID.connectConfigureButton)
                        .disabled(!isInstalled || model == nil)
                    Button("Save Codex omlx Profile…") { cm.previewConfigure(tab: .codex, app: app) }
                        .buttonStyle(AlloySecondaryButtonStyle())
                        .disabled(model == nil)
                case .opencode:
                    Button(isModelRegistered ? "Sync & Review OpenCode Config…" : "Configure OpenCode…") {
                        cm.previewConfigure(tab: .opencode, app: app)
                    }
                    .buttonStyle(AlloyPrimaryButtonStyle())
                    .accessibilityIdentifier(AccessibilityID.connectConfigureButton)
                    .disabled(model == nil)
                    Button("Launch OpenCode in Terminal") { cm.launch(tab: .opencode, app: app) }
                        .buttonStyle(AlloySecondaryButtonStyle())
                        .disabled(!isInstalled || model == nil)
                case .claude:
                    Button("Launch Claude Code in Terminal") { cm.launch(tab: .claude, app: app) }
                        .buttonStyle(AlloyPrimaryButtonStyle())
                        .accessibilityIdentifier(AccessibilityID.connectConfigureButton)
                        .disabled(!isInstalled || model == nil)
                }

                if tab != .t3 {
                    Button("Copy Command") { cm.copyCommand(tab: tab, raw: false, app: app) }
                        .buttonStyle(AlloySecondaryButtonStyle())
                        .disabled(model == nil)
                }

                Spacer()

                if let m = model, !m.loaded && app.phase.isRunning {
                    Button("Load \(m.alias)") { app.load(m.id) }
                        .buttonStyle(AlloySecondaryButtonStyle())
                }

                Button {
                    cm.testModelAPI(tab: tab, app: app)
                } label: {
                    HStack(spacing: 5) {
                        if cm.probing.contains(probeKey) { ProgressView().controlSize(.mini) }
                        Text("Test API")
                    }
                }
                .buttonStyle(AlloySecondaryButtonStyle(tint: probe?.ok == true ? Palette.live : nil))
                .accessibilityIdentifier(AccessibilityID.connectTestEndpointBtn)
                .disabled(client == nil || model?.loaded != true || !app.phase.isRunning || cm.probing.contains(probeKey))
                .help(model?.loaded == true ? "Send a direct \(client?.proto ?? "OpenAI") tool-call probe to \(endpointURL)" : "Load \(model?.alias ?? "model") first to test")
            }

            if cm.probing.contains(probeKey) {
                StatusLine(kind: .busy, text: "Probing \(client?.proto ?? "API") tool call on \(model?.alias ?? "")…")
            } else if let probe {
                let proto = client?.proto ?? "API"
                StatusLine(kind: probe.ok ? .ok : .bad,
                           text: "Direct \(proto) probe · \(probe.ttft.map { Fmt.duration($0) + " first output · " } ?? "")\(probe.detail)")
            }
        }
        .padding(Space.l)
        .elevatedCard(radius: Radius.panel)
    }

    private var isInstalled: Bool {
        guard let client else { return false }
        return tab == .t3 ? client.t3Installed : client.installed
    }

    private var isModelRegistered: Bool {
        guard let client else { return false }
        let mid = model?.id ?? ""
        switch tab {
        case .t3:
            let hasModel = client.t3PiModels.contains("omlx/\(mid)") || client.omlxModels.contains(mid)
            return client.t3PiEnabled && (mid.isEmpty ? !client.t3PiModels.isEmpty : hasModel)
        case .pi, .opencode:
            return mid.isEmpty ? client.configured : client.omlxModels.contains(mid)
        case .codex, .claude:
            return client.installed
        }
    }

    private var readinessBadge: (label: String, tint: Color) {
        if !isInstalled { return ("Not installed", Palette.text2) }
        if client?.catalogDrift?.hasDrift == true { return ("Needs sync", Palette.offload) }
        if tab == .t3 {
            if client?.t3PiEnabled == true && !(client?.t3PiModels.isEmpty ?? true) {
                return ("Pi bridge active", Palette.live)
            }
            return ("Needs bridge", Palette.offload)
        }
        if tab == .codex || tab == .claude { return ("CLI installed", Palette.live) }
        if isModelRegistered { return ("Synced", Palette.live) }
        return ("Needs setup", Palette.offload)
    }

    private var statusSummary: String {
        guard let client else { return "Checking local harness installation…" }
        let mid = model?.id ?? ""
        switch tab {
        case .t3:
            if client.t3PiEnabled && !client.t3PiModels.isEmpty {
                let pick = mid.isEmpty ? "Pi → omlx/…" : "Pick Pi → omlx/\(mid) in T3 Code"
                return "Metaharness with Pi local bridge (\(client.t3PiModels.count) models) · \(pick)."
            }
            if client.t3PiEnabled {
                return "T3 Code Pi provider is enabled, but ~/.pi/agent has no local oMLX models synced yet."
            }
            return "T3 Code orchestrates Pi, Codex, and Claude Code. Enable its Pi provider bridge to expose local MLX models."
        case .pi:
            if client.configured { return "\(client.omlxModels.count) local oMLX models synced · default: \(client.currentDefault ?? "unset")." }
            return "Syncs live local oMLX models into ~/.pi/agent/models.json (never overwrites custom entries)."
        case .codex:
            return "Launch-scoped via oMLX (never touches your cloud ~/.codex/config.toml default). Optional profile writes only omlx.config.toml."
        case .opencode:
            if client.configured { return "provider.omlx has \(client.omlxModels.count) models · OpenCode default: \(client.currentDefault ?? "unset")." }
            return "Adds provider.omlx to ~/.config/opencode/opencode.json without overwriting your default."
        case .claude:
            return "Uses Anthropic /v1/messages via omlx launch claude (disables LSP tool to protect KV prefix cache)."
        }
    }

    private var missingStep: (message: String, command: String?)? {
        guard let client else { return nil }
        if tab == .t3 {
            if !client.t3Installed {
                return ("Install T3 Code desktop app (or CLI `t3`) on macOS.", nil)
            }
            if let piClient = app.connect.status(for: .pi), !piClient.installed {
                return ("Install Pi for T3 Code's local bridge: `\(piClient.installHint)`", piClient.installHint)
            }
            return nil
        }
        if !client.installed {
            return ("Install \(tab.label): `\(client.installHint)`", client.installHint)
        }
        return nil
    }
}

// MARK: - Job 2: Interactive 13-Tool Alloy MCP Studio

private struct MCPSetupSection: View {
    @Environment(AppModel.self) private var app
    @Environment(\.colorScheme) private var scheme
    let tab: ConnectClientTab
    let client: ClientStatus?
    @State private var showDetails = false
    @State private var detailTab: MCPDrawer = .tools
    @State private var selectedToolName: String? = "alloy_status"

    private enum MCPDrawer: Hashable { case tools, config }

    private static let fallbackTools: [MCPToolSpec] = [
        MCPToolSpec(json: .object(["name": .string("alloy_status"), "description": .string("Check oMLX health, memory budget, and loaded models."), "input_schema": .object(["type": .string("object"), "properties": .object([:])])])),
        MCPToolSpec(json: .object(["name": .string("alloy_list_models"), "description": .string("List mounted local MLX checkpoints and current RAM usage."), "input_schema": .object(["type": .string("object"), "properties": .object([:])])])),
        MCPToolSpec(json: .object(["name": .string("alloy_load_model"), "description": .string("Load a local MLX model into Apple Silicon unified memory."), "input_schema": .object(["type": .string("object"), "properties": .object(["model_id": .object(["type": .string("string")])])])])),
        MCPToolSpec(json: .object(["name": .string("alloy_unload_model"), "description": .string("Unload a loaded model to free unified memory."), "input_schema": .object(["type": .string("object"), "properties": .object(["model_id": .object(["type": .string("string")])])])])),
        MCPToolSpec(json: .object(["name": .string("alloy_set_default_model"), "description": .string("Explicitly update the server default model."), "input_schema": .object(["type": .string("object"), "properties": .object(["model_id": .object(["type": .string("string")])])])])),
        MCPToolSpec(json: .object(["name": .string("alloy_apply_suggested_specs"), "description": .string("Apply suggested DFlash2, PLE SSD, and sampling specs for this Mac."), "input_schema": .object(["type": .string("object"), "properties": .object(["model_id": .object(["type": .string("string")])])])])),
        MCPToolSpec(json: .object(["name": .string("alloy_get_model_settings"), "description": .string("Inspect a model's full current oMLX settings, hardware capabilities, and recommended specs."), "input_schema": .object(["type": .string("object"), "properties": .object(["model_id": .object(["type": .string("string")])])])])),
        MCPToolSpec(json: .object(["name": .string("alloy_update_model_settings"), "description": .string("Patch any per-model oMLX settings (sampling, context, DFlash2/MTP, PLE SSD) and optionally reload."), "input_schema": .object(["type": .string("object"), "properties": .object(["model_id": .object(["type": .string("string")]), "settings": .object(["type": .string("object")]), "reload": .object(["type": .string("boolean")])])])])),
        MCPToolSpec(json: .object(["name": .string("alloy_speed_check"), "description": .string("Run a deterministic prefill + decode speed check and return TTFT and tok/s."), "input_schema": .object(["type": .string("object"), "properties": .object(["model_id": .object(["type": .string("string")]), "prompt_tokens": .object(["type": .string("integer")]), "max_tokens": .object(["type": .string("integer")])])])])),
        MCPToolSpec(json: .object(["name": .string("alloy_sync_clients"), "description": .string("Sync live local oMLX models across connected coding harnesses without altering defaults."), "input_schema": .object(["type": .string("object"), "properties": .object(["clients": .object(["type": .string("array")]), "dry_run": .object(["type": .string("boolean")])])])])),
        MCPToolSpec(json: .object(["name": .string("alloy_search_hf_models"), "description": .string("Search Hugging Face MLX models filtered by your Mac's memory limit."), "input_schema": .object(["type": .string("object"), "properties": .object(["query": .object(["type": .string("string")]), "fit_my_mac": .object(["type": .string("boolean")])])])])),
        MCPToolSpec(json: .object(["name": .string("alloy_download_hf_model"), "description": .string("Download and mount a Hugging Face MLX repo into ~/.omlx/models."), "input_schema": .object(["type": .string("object"), "properties": .object(["repo_id": .object(["type": .string("string")])])])])),
        MCPToolSpec(json: .object(["name": .string("alloy_quick_test"), "description": .string("Run a quick chat completion sanity check against a loaded model."), "input_schema": .object(["type": .string("object"), "properties": .object(["model_id": .object(["type": .string("string")]), "prompt": .object(["type": .string("string")])])])])),
    ]

    var body: some View {
        let cm = app.connect
        let repo = app.settings.repoPath
        let baseURL = app.settings.rootURL.absoluteString
        let snippet = mcpSnippet(tab: tab, repo: repo, baseURL: baseURL)
        let supportsAuto = (tab == .opencode || tab == .claude || tab == .codex)
        let tools = (cm.mcpVerify?.toolSpecs.isEmpty == false) ? (cm.mcpVerify?.toolSpecs ?? Self.fallbackTools) : Self.fallbackTools
        let activeTool = tools.first { $0.name == selectedToolName } ?? tools.first

        let isLiveVerified = cm.mcpVerify?.ok == true

        VStack(alignment: .leading, spacing: Space.m) {
            HStack(alignment: .center, spacing: Space.m) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Alloy MCP Server")
                        .font(.headline)
                    Text("\(tools.count) stdio tools · \(snippet.targetPath)")
                        .font(Typo.monoCaption)
                        .foregroundStyle(Palette.text3)
                }
                Spacer(minLength: Space.m)
                if cm.isLoading && client == nil {
                    Badge(text: "Checking…", tint: Palette.text2)
                } else if let client {
                    if let v = cm.mcpVerify, v.ok {
                        Badge(text: client.mcpRegistered ? "Config found · MCP verified" : "MCP verified · \(v.toolCount) tools", tint: Palette.live)
                    } else if client.mcpRegistered {
                        Badge(text: "Config found", tint: Palette.live)
                    } else if supportsAuto {
                        Badge(text: "Not registered", tint: Palette.text2)
                    }
                } else {
                    Badge(text: "Status unavailable", tint: Palette.text2)
                }
            }

            HStack(spacing: Space.s) {
                if supportsAuto {
                    Button((client?.mcpRegistered == true) ? "Update Alloy MCP…" : "Add Alloy MCP to \(tab.label)…") {
                        cm.previewConfigureMCP(tab: tab, app: app)
                    }
                    .buttonStyle(AlloyPrimaryButtonStyle())
                } else {
                    Button {
                        Clipboard.copy(snippet.text)
                        app.toasts.show("Copied MCP JSON", kind: .success)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "doc.on.doc")
                                .font(.caption.weight(.semibold))
                            Text(snippet.buttonLabel)
                        }
                    }
                    .buttonStyle(AlloyPrimaryButtonStyle())
                }

                Button {
                    showDetails.toggle()
                } label: {
                    Label("Details", systemImage: showDetails ? "chevron.down" : "chevron.right")
                }
                .buttonStyle(AlloySecondaryButtonStyle())
                .accessibilityIdentifier(AccessibilityID.connectMcpInspectToggle)

                Spacer()

                Button {
                    cm.runVerifyMCP(app: app)
                } label: {
                    HStack(spacing: 5) {
                        if cm.verifyingMCP { ProgressView().controlSize(.mini) }
                        Text("Verify MCP")
                    }
                }
                .buttonStyle(AlloySecondaryButtonStyle(tint: isLiveVerified ? Palette.live : nil))
                .accessibilityIdentifier(AccessibilityID.connectMcpVerifyBtn)
                .disabled(cm.verifyingMCP)
            }

            if let v = cm.mcpVerify {
                let timing = v.elapsedMs.map { " (\($0) ms)" } ?? ""
                StatusLine(
                    kind: v.ok ? .ok : .bad,
                    text: v.ok
                        ? "Stdio handshake passed\(timing) · \(v.toolCount) tools verified"
                        : (v.error ?? "MCP verification failed")
                )
            }

            // Unified Details Drawer: Tools (9) + Configuration Snippet
            if showDetails {
                VStack(alignment: .leading, spacing: Space.s) {
                    HStack {
                        TactileSegmentedControl(
                            selection: $detailTab,
                            options: [
                                (.tools, "Tools (\(tools.count))"),
                                (.config, supportsAuto ? "Manual Snippet" : "Configuration"),
                            ]
                        )
                        Spacer()
                        if detailTab == .tools {
                            Text(isLiveVerified ? "Live stdio schema" : "Static spec · click Verify MCP for live check")
                                .font(.caption)
                                .foregroundStyle(Palette.text3)
                        }
                    }

                    if detailTab == .tools {
                        FlowLayout(spacing: Space.xs, lineSpacing: Space.xs) {
                            ForEach(tools) { tool in
                                let selected = activeTool?.name == tool.name
                                let shortName = tool.name.hasPrefix("alloy_") ? String(tool.name.dropFirst(6)) : tool.name
                                Button {
                                    selectedToolName = tool.name
                                } label: {
                                    Text(shortName)
                                        .font(Typo.monoCaption.weight(selected ? .semibold : .regular))
                                        .foregroundStyle(selected ? Palette.text : Palette.text2)
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 4)
                                        .background(selected ? Palette.segmentThumb : Palette.codeSurface, in: Capsule())
                                        .overlay(Capsule().strokeBorder(selected ? Palette.hairline : Palette.hairline.opacity(0.6), lineWidth: 0.75))
                                        .shadow(color: selected ? Color.black.opacity(scheme == .dark ? 0.20 : 0.06) : .clear, radius: 2, y: 1)
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier(AccessibilityID.connectMcpToolChip(tool.name))
                            }
                        }

                        if let activeTool {
                            Hairline()
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: Space.s) {
                                    Text(activeTool.name).font(Typo.monoSmall.weight(.semibold))
                                    Text("— \(activeTool.description)")
                                        .font(.caption)
                                        .foregroundStyle(Palette.text2)
                                        .lineLimit(2)
                                }
                                let params = compactParams(from: activeTool.schemaJSON)
                                if params.isEmpty {
                                    Text("Parameters: none")
                                        .font(Typo.monoCaption)
                                        .foregroundStyle(Palette.text3)
                                } else {
                                    FlowLayout(spacing: Space.xs, lineSpacing: Space.xs) {
                                        ForEach(params, id: \.self) { p in
                                            Text(p)
                                                .font(Typo.monoCaption)
                                                .foregroundStyle(Palette.text2)
                                                .padding(.horizontal, 7)
                                                .padding(.vertical, 2)
                                                .background(Palette.fill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                                        }
                                    }
                                }
                                if activeTool.name == "alloy_status", let out = cm.mcpVerify?.statusOutput, !out.isEmpty {
                                    SyntaxCodeBlock(code: String(out.prefix(900)), language: "json")
                                        .padding(.top, Space.xs)
                                }
                            }
                        }
                    } else {
                        SyntaxCodeBlock(code: snippet.text, language: snippet.language)
                    }
                }
                .padding(Space.m)
                .insetCodeWell(fallbackRadius: Radius.field)
            }
        }
        .padding(Space.l)
        .elevatedCard(radius: Radius.panel)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AccessibilityID.connectMcpCard)
    }

    private func compactParams(from schemaJSON: String) -> [String] {
        guard let parsed = try? JSONValue.parse(schemaJSON),
              let props = parsed["properties"]?.object,
              !props.isEmpty else { return [] }
        let req = Set(parsed["required"]?.stringArray ?? [])
        return props.keys.sorted().map { key in
            let typeName = props[key]?["type"]?.string ?? "any"
            return req.contains(key) ? "\(key): \(typeName)*" : "\(key)?: \(typeName)"
        }
    }

    private func shellQuote(_ raw: String) -> String {
        let safe = raw.allSatisfy { $0.isLetter || $0.isNumber || "/._-:@=".contains($0) }
        if safe && !raw.isEmpty { return raw }
        return "'" + raw.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    private func mcpSnippet(tab: ConnectClientTab, repo: String, baseURL: String) -> (buttonLabel: String, targetPath: String, language: String, text: String) {
        switch tab {
        case .claude:
            return ("Copy CLI command", "~/.claude.json (user scope)", "bash",
                    "claude mcp add --scope user alloy -e \(shellQuote("OMLX_BASE_URL=\(baseURL)")) -- uv run --directory \(shellQuote(repo)) alloy mcp")
        case .codex:
            return ("Copy CLI command", "~/.codex/config.toml", "bash",
                    "codex mcp add alloy --env \(shellQuote("OMLX_BASE_URL=\(baseURL)")) -- uv run --directory \(shellQuote(repo)) alloy mcp")
        case .opencode:
            let obj: JSONValue = .object([
                "mcp": .object([
                    "alloy": .object([
                        "type": .string("local"),
                        "command": .array([.string("uv"), .string("run"), .string("--directory"), .string(repo), .string("alloy"), .string("mcp")]),
                        "environment": .object(["OMLX_BASE_URL": .string(baseURL)]),
                        "enabled": .bool(true),
                    ])
                ])
            ])
            return ("Copy OpenCode JSON", "~/.config/opencode/opencode.json", "json", obj.prettyString)
        case .t3, .pi:
            let obj: JSONValue = .object([
                "mcpServers": .object([
                    "alloy": .object([
                        "command": .string("uv"),
                        "args": .array([.string("run"), .string("--directory"), .string(repo), .string("alloy"), .string("mcp")]),
                        "env": .object(["OMLX_BASE_URL": .string(baseURL)]),
                    ])
                ])
            ])
            return ("Copy MCP JSON", "Generic MCP client config", "json", obj.prettyString)
        }
    }
}

private struct ConfigureDiffSheet: View {
    @Environment(\.dismiss) private var dismiss
    let proposal: ConfigureProposal
    @State private var showFullFile = false
    @State private var isWriting = false
    @State private var writeError: String?

    var body: some View {
        let plan = proposal.plan
        VStack(alignment: .leading, spacing: Space.m) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Review Configuration Changes (\(plan.client))").font(.title3.weight(.semibold))
                    Text("Existing files are backed up (.pre-alloy.bak + rolling .alloy.bak) before atomic replacement.")
                        .font(.callout).foregroundStyle(Palette.text2)
                }
                Spacer()
                Toggle("Show full file", isOn: $showFullFile)
                    .toggleStyle(.switch).tint(Palette.compute)
                    .controlSize(.mini)
                    .font(.callout)
            }

            if let writeError {
                StatusLine(kind: .bad, text: writeError)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: Space.m) {
                    ForEach(plan.writes) { w in
                        let lang = w.path.hasSuffix(".toml") ? "toml" : "json"
                        VStack(alignment: .leading, spacing: Space.xs) {
                            HStack {
                                Text(w.path).font(Typo.monoSmall.weight(.semibold))
                                Spacer()
                                Badge(text: w.changed ? "WILL UPDATE" : "UNCHANGED", tint: w.changed ? Palette.compute : Palette.text2)
                            }
                            ScrollView(.horizontal, showsIndicators: true) {
                                VStack(alignment: .leading, spacing: 1) {
                                    let lines = Self.computeDiffLines(before: w.before, after: w.after, full: showFullFile)
                                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                                        HStack(spacing: 8) {
                                            Text(line.lineNumber.map { String(format: "%3d", $0) } ?? "   ")
                                                .font(Typo.monoCaption.monospacedDigit())
                                                .foregroundStyle(Palette.text3)
                                            Text(line.gutter)
                                                .font(Typo.monoCaption.weight(.bold))
                                                .foregroundStyle(line.gutterColor)
                                                .frame(width: 10)
                                            Text(SyntaxHighlighter.highlight(line.content, language: lang))
                                                .font(Typo.monoCaption)
                                        }
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 1.5)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .background(line.bg)
                                    }
                                }
                                .textSelection(.enabled)
                                .padding(.vertical, Space.xs)
                            }
                            .insetCodeWell(fallbackRadius: Radius.control)
                        }
                    }
                }
            }
            .frame(minHeight: 260, maxHeight: 420)

            HStack {
                Text("⌘↩ to confirm").font(Typo.kbdCap).foregroundStyle(Palette.text2)
                Spacer()
                Button("Cancel") { dismiss() }
                    .buttonStyle(AlloySecondaryButtonStyle())
                    .keyboardShortcut(.escape, modifiers: [])
                    .disabled(isWriting)
                Button {
                    isWriting = true
                    writeError = nil
                    Task {
                        do {
                            try await proposal.apply()
                            dismiss()
                        } catch {
                            writeError = error.localizedDescription
                        }
                        isWriting = false
                    }
                } label: {
                    if isWriting {
                        HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("Writing…") }
                    } else {
                        Text("Write Changes")
                    }
                }
                .buttonStyle(AlloyPrimaryButtonStyle())
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(isWriting)
            }
        }
        .padding(Space.xl)
        .frame(width: 700)
    }

    enum DiffKind { case added, removed, context }
    struct DiffLine {
        let kind: DiffKind
        let lineNumber: Int?
        let content: String
        var gutter: String {
            switch kind {
            case .added: "+"
            case .removed: "−"
            case .context: " "
            }
        }
        var gutterColor: Color {
            switch kind {
            case .added: Palette.live
            case .removed: Palette.Status.bad
            case .context: Palette.text3
            }
        }
        var bg: Color {
            switch kind {
            case .added: Palette.live.opacity(0.13)
            case .removed: Palette.Status.bad.opacity(0.12)
            case .context: .clear
            }
        }
    }

    static func computeDiffLines(before: String?, after: String, full: Bool) -> [DiffLine] {
        let afterLines = after.components(separatedBy: "\n")
        guard let before, !full else {
            return afterLines.enumerated().map { idx, line in
                DiffLine(kind: before == nil ? .added : .context, lineNumber: idx + 1, content: line)
            }
        }
        let beforeLines = before.components(separatedBy: "\n")
        let diff = afterLines.difference(from: beforeLines)
        var removedIdx = Set<Int>()
        var addedIdx = Set<Int>()
        for change in diff {
            switch change {
            case .remove(let offset, _, _): removedIdx.insert(offset)
            case .insert(let offset, _, _): addedIdx.insert(offset)
            }
        }
        if removedIdx.isEmpty && addedIdx.isEmpty {
            return [DiffLine(kind: .context, lineNumber: nil, content: "(No changes — already matches this configuration)")]
        }
        var out: [DiffLine] = []
        for (i, line) in beforeLines.enumerated() where removedIdx.contains(i) {
            out.append(DiffLine(kind: .removed, lineNumber: i + 1, content: line))
        }
        for (i, line) in afterLines.enumerated() where addedIdx.contains(i) {
            out.append(DiffLine(kind: .added, lineNumber: i + 1, content: line))
        }
        return out
    }
}
