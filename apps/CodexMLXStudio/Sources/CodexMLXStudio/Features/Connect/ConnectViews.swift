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

    var bridgeID: String { self == .t3 ? "pi" : rawValue }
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
        Task {
            defer { isLoading = false }
            do {
                clients = try await BridgeRunner.clients(repo: app.settings.repoPath, defaultModel: app.telemetry.defaultModelID)
            } catch {
                app.toasts.show("Failed to inspect clients: \(error.localizedDescription)", kind: .error)
            }
        }
    }

    func status(for tab: ConnectClientTab) -> ClientStatus? {
        clients.first { $0.id == tab.bridgeID }
    }

    func previewConfigure(tab: ConnectClientTab, app: AppModel) {
        guard let model = app.effectiveSelectedModelID else { return }
        let ctx = app.selectedModel?.contextWindow
        let bridgeClient = tab == .codex ? "codex-profile" : tab.bridgeID
        guard ["pi", "opencode", "codex-profile"].contains(bridgeClient) else { return }
        let includeT3 = tab == .t3
        let makeDef = tab == .opencode ? openCodeMakeDefault : ((tab == .pi || tab == .t3) ? piMakeDefault : false)
        let capturedThinking = (tab == .pi || tab == .t3 || tab == .codex) ? piThinking : nil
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
                    t3: includeT3, dryRun: true
                )
                pendingProposal = ConfigureProposal(plan: plan) { [weak self] in
                    _ = try await BridgeRunner.configure(
                        repo: capturedRepo, client: bridgeClient, model: model,
                        thinking: capturedThinking, context: ctx,
                        baseURL: capturedBaseURL,
                        makeDefault: makeDef,
                        t3: includeT3, dryRun: false
                    )
                    app.toasts.show("Updated configuration cleanly", kind: .success)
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
        let ctx = app.selectedModel?.contextWindow ?? 1_048_576
        Task {
            do {
                let built = try await BridgeRunner.command(
                    repo: app.settings.repoPath, client: tab.bridgeID, model: model,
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
        let ctx = app.selectedModel?.contextWindow ?? 1_048_576
        Task {
            do {
                let built = try await BridgeRunner.command(
                    repo: app.settings.repoPath, client: tab.bridgeID, model: model,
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
    @State private var showDetails = false

    var body: some View {
        @Bindable var cm = app.connect
        let tab = cm.selectedTab
        let model = app.selectedModel
        let client = cm.status(for: tab)

        ScrollView {
            VStack(alignment: .leading, spacing: Space.l) {
                // 1. 5 Tactile Harness Identity Tiles (Replaces dull stock AppKit blue segmented bar!)
                HStack(spacing: Space.s) {
                    ForEach(ConnectClientTab.allCases) { item in
                        let active = cm.selectedTab == item
                        let meta = HarnessIdentity.info(for: item)
                        let st = cm.status(for: item)
                        let dotColor: Color = {
                            guard let st else { return Palette.text3 }
                            if item == .t3 {
                                return (st.t3Installed && st.t3PiEnabled && !st.t3PiModels.isEmpty) ? Palette.live : (st.t3Installed ? Palette.offload : Palette.text3)
                            }
                            return st.configured ? Palette.live : (st.installed ? Palette.offload : Palette.text3)
                        }()

                        Button {
                            if reduceMotion { cm.selectedTab = item }
                            else { withAnimation(.snappy(duration: 0.18)) { cm.selectedTab = item } }
                        } label: {
                            HStack(spacing: 8) {
                                EmblemBadge(monogram: meta.monogram, tint: active ? meta.tint : Palette.text2, size: 26)
                                VStack(alignment: .leading, spacing: 1) {
                                    HStack(spacing: 4) {
                                        Text(item.label)
                                            .font(.callout.weight(active ? .semibold : .medium))
                                            .foregroundStyle(active ? Palette.text : Palette.text2)
                                            .lineLimit(1)
                                        Circle().fill(dotColor).frame(width: 5.5, height: 5.5)
                                    }
                                    Text(meta.subtitle)
                                        .font(.system(size: 10))
                                        .foregroundStyle(Palette.text3)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                            .background(
                                active ? Palette.cardElevated : Palette.cardFill,
                                in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                                    .strokeBorder(active ? Palette.accent.opacity(0.65) : Palette.hairline, lineWidth: active ? 1.25 : 0.75)
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier(AccessibilityID.connectClientTab(item.rawValue))
                    }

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
                        .frame(width: 30, height: 48)
                    }
                    .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                    .accessibilityIdentifier(AccessibilityID.connectRefreshButton)
                    .help("Re-scan local harness configs")
                    .disabled(cm.isLoading)
                }

                // 2. Target Model Context Strip + Two-Part Readiness Bar
                HStack(spacing: Space.m) {
                    HStack(spacing: Space.s) {
                        Text("Target").sectionLabelStyle()
                        if let m = model {
                            Text(m.alias).font(.callout.weight(.semibold))
                            Text(m.id).font(Typo.monoCaption).foregroundStyle(Palette.text2)
                            Badge(text: m.loaded ? "Loaded" : "Not loaded", tint: m.loaded ? Palette.live : Palette.text2)
                            if !m.loaded && app.phase.isRunning {
                                Button("Load now") { app.load(m.id) }
                                    .buttonStyle(AlloySecondaryButtonStyle(compact: true, tint: Palette.accent))
                            }
                        } else {
                            Text("No model selected").font(Typo.monoSmall).foregroundStyle(Palette.text2)
                        }
                    }
                    Spacer()
                    HStack(spacing: 5) {
                        Text(tab == .claude ? app.settings.anthropicBase : app.settings.openAIBase)
                            .font(Typo.monoCaption)
                            .foregroundStyle(Palette.text2)
                        CopyButton(value: tab == .claude ? app.settings.anthropicBase : app.settings.openAIBase)
                    }
                }
                .padding(.horizontal, Space.m)
                .padding(.vertical, 9)
                .insetCodeWell(fallbackRadius: Radius.field)

                // 3. Job 1 (Client Model Setup) + Job 2 (Interactive 9-Tool Alloy MCP Studio)
                VStack(alignment: .leading, spacing: Space.l) {
                    UseModelSection(tab: tab, client: client, model: model, showDetails: $showDetails)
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
    @Binding var showDetails: Bool

    var body: some View {
        @Bindable var cm = app.connect
        let modelID = model?.id ?? ""
        let probeKey = "\(tab.rawValue):\(modelID)"
        let probe = cm.probes[probeKey]
        let meta = HarnessIdentity.info(for: tab)

        VStack(alignment: .leading, spacing: Space.m) {
            HStack(alignment: .top, spacing: Space.m) {
                EmblemBadge(symbol: meta.symbol, tint: meta.tint, size: 34)
                VStack(alignment: .leading, spacing: 3) {
                    Text(tab == .t3 ? "Use \(model?.alias ?? "this model") in T3 Code (via Pi)" : "Use \(model?.alias ?? "this model") in \(tab.label)")
                        .font(.headline)
                    Text(statusSummary)
                        .font(.callout)
                        .foregroundStyle(Palette.text2)
                }
                Spacer(minLength: Space.m)
                if client != nil {
                    Badge(text: readinessBadge.label, tint: readinessBadge.tint)
                } else if cm.isLoading {
                    Badge(text: "Checking…", tint: Palette.text2)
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

            // Client-specific minimal option with Tactile Sliding Violet Thinking Track (zero overflow!)
            if tab == .pi || tab == .t3 {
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
                    Toggle(isOn: $cm.piMakeDefault) {
                        Text("Also set \(model?.alias ?? "this model") as Pi default (currently \(client?.currentDefault ?? "unset"))")
                            .font(.callout)
                            .foregroundStyle(Palette.text2)
                    }
                    .toggleStyle(.switch).tint(Palette.accent)
                    .controlSize(.mini)
                }
            } else if tab == .opencode {
                Toggle(isOn: $cm.openCodeMakeDefault) {
                    Text("Set as OpenCode default model (currently \(client?.currentDefault ?? "unset"))")
                        .font(.callout)
                        .foregroundStyle(Palette.text2)
                }
                .toggleStyle(.switch).tint(Palette.accent)
                .controlSize(.mini)
            } else if tab == .claude {
                Toggle(isOn: $cm.claudeCrossSession) {
                    Text("Enable cross-session messaging")
                        .font(.callout)
                        .foregroundStyle(Palette.text2)
                }
                .toggleStyle(.switch).tint(Palette.accent)
                .controlSize(.mini)
            }

            // ONE clear Alloy Copper primary action appropriate to this client
            HStack(spacing: Space.s) {
                switch tab {
                case .t3:
                    Button(isModelRegistered ? "Review T3 Code + Pi Config…" : "Configure T3 Code + Pi…") {
                        cm.previewConfigure(tab: .t3, app: app)
                    }
                    .buttonStyle(AlloyPrimaryButtonStyle())
                    .accessibilityIdentifier(AccessibilityID.connectConfigureButton)
                    .disabled(model == nil)
                case .pi:
                    Button(isModelRegistered ? "Review Pi Config…" : "Configure Pi…") {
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
                    Button(isModelRegistered ? "Review OpenCode Config…" : "Configure OpenCode…") {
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

                Spacer()

                Button {
                    cm.testModelAPI(tab: tab, app: app)
                } label: {
                    HStack(spacing: 5) {
                        if cm.probing.contains(probeKey) { ProgressView().controlSize(.mini) }
                        Text("Test Endpoint")
                    }
                }
                .buttonStyle(AlloySecondaryButtonStyle(compact: true, tint: probe?.ok == true ? Palette.live : nil))
                .accessibilityIdentifier(AccessibilityID.connectTestEndpointBtn)
                .disabled(client == nil || model?.loaded != true || !app.phase.isRunning || cm.probing.contains(probeKey))
                .help(model?.loaded == true ? "Run a live tool-call probe on \(client?.proto ?? "oMLX")" : "Load \(model?.alias ?? "model") first to test")
            }

            if cm.probing.contains(probeKey) {
                StatusLine(kind: .busy, text: "Probing \(client?.proto ?? "API") tool call on \(model?.alias ?? "")…")
            } else if let probe {
                StatusLine(kind: probe.ok ? .ok : .bad,
                           text: "Endpoint tested · \(probe.ttft.map { Fmt.duration($0) + " first output · " } ?? "")\(probe.detail)")
            }

            DisclosureGroup("Command, endpoint & install steps", isExpanded: $showDetails) {
                VStack(alignment: .leading, spacing: Space.s) {
                    HStack(spacing: Space.s) {
                        Button("Copy launch command") { cm.copyCommand(tab: tab, raw: false, app: app) }
                            .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                        if tab == .claude {
                            Button("Copy raw env command") { cm.copyCommand(tab: .claude, raw: true, app: app) }
                                .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                        }
                    }
                    if tab == .t3 {
                        Text("T3 Code setup: 1) Install T3 Code + Pi (`npm install -g @earendil-works/pi-coding-agent`). 2) Click Configure above. 3) Reload T3 Code and pick `Pi → omlx/\(modelID)`.")
                            .font(.caption).foregroundStyle(Palette.text2)
                    }
                }
                .padding(.top, Space.xs)
            }
            .font(.caption)
            .foregroundStyle(Palette.text2)
        }
        .padding(Space.xl)
        .elevatedCard(radius: Radius.panel)
    }

    private var isInstalled: Bool {
        guard let client else { return false }
        return tab == .t3 ? (client.t3Installed && client.installed) : client.installed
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
        if isModelRegistered { return ("Configured", Palette.live) }
        return ("Needs setup", Palette.offload)
    }

    private var statusSummary: String {
        guard let client else { return "Checking local harness installation…" }
        let mid = model?.id ?? ""
        switch tab {
        case .t3:
            if client.t3PiEnabled && !client.t3PiModels.isEmpty {
                let pick = mid.isEmpty ? "Pi → omlx/…" : "Pick Pi → omlx/\(mid) in T3 Code"
                return "\(client.t3PiModels.count) oMLX models available via Pi · \(pick)."
            }
            if client.t3PiEnabled {
                return "T3 Code Pi provider enabled, but no oMLX models are registered in ~/.pi/agent yet."
            }
            return "Registers local oMLX models in ~/.pi/agent and enables T3 Code's Pi provider (preserving existing settings)."
        case .pi:
            if client.configured { return "\(client.omlxModels.count) oMLX models registered · default: \(client.currentDefault ?? "unset")." }
            return "Upserts local oMLX models into ~/.pi/agent/models.json."
        case .codex:
            return "Launch-scoped via oMLX (never touches your ~/.codex/config.toml default). Optional profile writes only omlx.config.toml."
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
                return ("Step 1: Install T3 Code desktop app (or CLI `t3`) on macOS.", nil)
            }
            if !client.installed {
                return ("Step 2: Install Pi for T3 Code: `npm install -g @earendil-works/pi-coding-agent`", client.installHint)
            }
            return nil
        }
        if !client.installed {
            return ("Install \(tab.label): `\(client.installHint)`", client.installHint)
        }
        return nil
    }
}

// MARK: - Job 2: Interactive 9-Tool Alloy MCP Studio

private struct MCPSetupSection: View {
    @Environment(AppModel.self) private var app
    let tab: ConnectClientTab
    let client: ClientStatus?
    @State private var showManual = false
    @State private var showInspector = false
    @State private var selectedToolName: String? = "alloy_status"

    private static let fallbackTools: [MCPToolSpec] = [
        MCPToolSpec(json: .object(["name": .string("alloy_status"), "description": .string("Check oMLX health, memory budget, and loaded models."), "input_schema": .object(["type": .string("object"), "properties": .object([:])])])),
        MCPToolSpec(json: .object(["name": .string("alloy_list_models"), "description": .string("List mounted local MLX checkpoints and current RAM usage."), "input_schema": .object(["type": .string("object"), "properties": .object([:])])])),
        MCPToolSpec(json: .object(["name": .string("alloy_load_model"), "description": .string("Load a local MLX model into Apple Silicon unified memory."), "input_schema": .object(["type": .string("object"), "properties": .object(["model_id": .object(["type": .string("string")])])])])),
        MCPToolSpec(json: .object(["name": .string("alloy_unload_model"), "description": .string("Unload a loaded model to free unified memory."), "input_schema": .object(["type": .string("object"), "properties": .object(["model_id": .object(["type": .string("string")])])])])),
        MCPToolSpec(json: .object(["name": .string("alloy_set_default_model"), "description": .string("Explicitly update the server default model."), "input_schema": .object(["type": .string("object"), "properties": .object(["model_id": .object(["type": .string("string")])])])])),
        MCPToolSpec(json: .object(["name": .string("alloy_apply_suggested_specs"), "description": .string("Apply hardware-verified DFlash2, PLE SSD, and sampling specs."), "input_schema": .object(["type": .string("object"), "properties": .object(["model_id": .object(["type": .string("string")])])])])),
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

        VStack(alignment: .leading, spacing: Space.m) {
            HStack(alignment: .top, spacing: Space.m) {
                EmblemBadge(symbol: "wrench.and.screwdriver.fill", tint: Palette.thinking, size: 34)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Alloy MCP Server in \(tab.label)")
                        .font(.headline)
                    Text("Expose \(tools.count) stdio tools so \(tab.label) can inspect memory, load models, apply specs, and search Hugging Face.")
                        .font(.callout)
                        .foregroundStyle(Palette.text2)
                }
                Spacer(minLength: Space.m)
                if cm.isLoading && client == nil {
                    Badge(text: "Checking…", tint: Palette.text2)
                } else if let client {
                    if let v = cm.mcpVerify, v.ok {
                        Badge(text: client.mcpRegistered ? "Registered · \(v.toolCount) tools" : "Stdio verified · \(v.toolCount) tools", tint: Palette.live)
                    } else if client.mcpRegistered {
                        Badge(text: "Registered", tint: Palette.live)
                    } else if supportsAuto {
                        Badge(text: "Not registered", tint: Palette.text2)
                    } else {
                        Badge(text: "Manual setup", tint: Palette.text2)
                    }
                } else {
                    Badge(text: "Status unavailable", tint: Palette.text2)
                }
            }

            HStack(spacing: Space.s) {
                if supportsAuto {
                    Button((client?.mcpRegistered == true) ? "Update Alloy MCP in \(tab.label)…" : "Add Alloy MCP to \(tab.label)…") {
                        cm.previewConfigureMCP(tab: tab, app: app)
                    }
                    .buttonStyle(AlloyPrimaryButtonStyle())
                }

                CopyButton(value: snippet.text, label: snippet.buttonLabel, bordered: true)

                Button {
                    showInspector.toggle()
                } label: {
                    Label("Inspect tools (\(tools.count))", systemImage: showInspector ? "chevron.down" : "chevron.right")
                }
                .buttonStyle(AlloySecondaryButtonStyle(compact: true, tint: showInspector ? Palette.thinking : nil))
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
                .buttonStyle(AlloySecondaryButtonStyle(compact: true, tint: cm.mcpVerify?.ok == true ? Palette.live : nil))
                .accessibilityIdentifier(AccessibilityID.connectMcpVerifyBtn)
                .disabled(cm.verifyingMCP)
            }

            if let v = cm.mcpVerify {
                let timing = v.elapsedMs.map { " (\($0) ms)" } ?? ""
                StatusLine(
                    kind: v.ok ? .ok : .bad,
                    text: v.ok
                        ? "Alloy stdio handshake passed\(timing) · \(v.toolCount) tools verified against \(v.baseURL)"
                        : (v.error ?? "MCP verification failed")
                )
            }

            // Interactive 9-Tool Explorer Drawer (docs/DESIGN.md §4.4)
            if showInspector {
                VStack(alignment: .leading, spacing: Space.m) {
                    FlowLayout(spacing: Space.xs, lineSpacing: Space.xs) {
                        ForEach(tools) { tool in
                            let selected = activeTool?.name == tool.name
                            let catTint: Color = tool.name.contains("status") || tool.name.contains("list") || tool.name.contains("search")
                                ? Palette.compute
                                : (tool.name.contains("test") ? Palette.live : Palette.accent)
                            Button {
                                selectedToolName = tool.name
                            } label: {
                                HStack(spacing: 5) {
                                    Circle().fill(catTint).frame(width: 5.5, height: 5.5)
                                    Text(tool.name).font(Typo.monoCaption)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(selected ? catTint.opacity(0.18) : Palette.codeSurface, in: Capsule())
                                .overlay(Capsule().strokeBorder(selected ? catTint.opacity(0.55) : Palette.hairline, lineWidth: 0.75))
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier(AccessibilityID.connectMcpToolChip(tool.name))
                        }
                    }

                    if let activeTool {
                        VStack(alignment: .leading, spacing: Space.s) {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(activeTool.name).font(Typo.monoSmall.weight(.semibold))
                                    Text(activeTool.description).font(.caption).foregroundStyle(Palette.text2)
                                }
                                Spacer()
                                if activeTool.name == "alloy_status" {
                                    Button {
                                        cm.runVerifyMCP(app: app)
                                    } label: {
                                        Label("Run alloy_status", systemImage: "play.fill")
                                    }
                                    .buttonStyle(AlloySecondaryButtonStyle(compact: true, tint: Palette.live))
                                    .accessibilityIdentifier(AccessibilityID.connectMcpRunStatusBtn)
                                    .disabled(cm.verifyingMCP)
                                }
                            }
                            SyntaxCodeBlock(code: activeTool.schemaJSON, language: "json")
                            if activeTool.name == "alloy_status", let out = cm.mcpVerify?.statusOutput, !out.isEmpty {
                                SyntaxCodeBlock(code: String(out.prefix(1200)), language: "json")
                            }
                        }
                    }
                }
                .padding(Space.m)
                .insetCodeWell(fallbackRadius: Radius.field)
            }

            DisclosureGroup("Show manual configuration (\(snippet.targetPath))", isExpanded: $showManual) {
                SyntaxCodeBlock(code: snippet.text, language: snippet.language)
                    .padding(.top, Space.xs)
            }
            .font(.caption)
            .foregroundStyle(Palette.text2)
        }
        .padding(Space.xl)
        .elevatedCard(radius: Radius.panel)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AccessibilityID.connectMcpCard)
    }

    private func mcpSnippet(tab: ConnectClientTab, repo: String, baseURL: String) -> (buttonLabel: String, targetPath: String, language: String, text: String) {
        switch tab {
        case .claude:
            return ("Copy CLI command", "~/.claude.json", "bash",
                    "claude mcp add alloy -e OMLX_BASE_URL=\(baseURL) -- uv run --directory \(repo) alloy mcp")
        case .codex:
            return ("Copy CLI command", "~/.codex/config.toml", "bash",
                    "codex mcp add alloy --env OMLX_BASE_URL=\(baseURL) -- uv run --directory \(repo) alloy mcp")
        case .opencode:
            let json = """
            {
              "mcp": {
                "alloy": {
                  "type": "local",
                  "command": ["uv", "run", "--directory", "\(repo)", "alloy", "mcp"],
                  "environment": {
                    "OMLX_BASE_URL": "\(baseURL)"
                  },
                  "enabled": true
                }
              }
            }
            """
            return ("Copy OpenCode JSON", "~/.config/opencode/opencode.json", "json", json)
        case .t3, .pi:
            let json = """
            {
              "mcpServers": {
                "alloy": {
                  "command": "uv",
                  "args": ["run", "--directory", "\(repo)", "alloy", "mcp"],
                  "env": {
                    "OMLX_BASE_URL": "\(baseURL)"
                  }
                }
              }
            }
            """
            return ("Copy MCP JSON", "MCP client config", "json", json)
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
                    Text("Existing files are backed up with a timestamped .bak before atomic replacement.")
                        .font(.callout).foregroundStyle(Palette.text2)
                }
                Spacer()
                Toggle("Show full file", isOn: $showFullFile)
                    .toggleStyle(.switch).tint(Palette.accent)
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
                                Badge(text: w.changed ? "WILL UPDATE" : "UNCHANGED", tint: w.changed ? Palette.accent : Palette.text2)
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
