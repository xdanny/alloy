import SwiftUI

enum ConnectClientTab: String, CaseIterable, Identifiable {
    case pi = "pi"
    case codex = "codex"
    case opencode = "opencode"
    case claude = "claude"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .pi: "Pi"
        case .codex: "Codex"
        case .opencode: "OpenCode"
        case .claude: "Claude Code"
        }
    }

    func isOnboarded(_ client: ClientStatus?) -> Bool {
        self == .codex ? client?.profileConfigured == true : client?.configured == true
    }

    fileprivate func readiness(for client: ClientStatus?) -> (row: String, badge: String, tint: Color) {
        guard let client else { return ("—", "Unknown", Palette.text3) }
        guard client.installed else { return ("Not installed", "Not installed", Palette.text3) }
        if self == .claude { return ("Launch-scoped", "CLI installed", Palette.live) }
        if self == .codex {
            guard client.profileConfigured else { return ("Launch-scoped", "Launch-scoped", Palette.live) }
            if client.catalogDrift?.hasDrift == true { return ("Needs sync", "Needs sync", Palette.offload) }
            return ("Profile · \(client.omlxModels.count)", "Profile synced", Palette.live)
        }
        guard isOnboarded(client) else { return ("Not onboarded", "Needs setup", Palette.offload) }
        if client.catalogDrift?.hasDrift == true { return ("Needs sync", "Needs sync", Palette.offload) }
        return ("Synced · \(client.omlxModels.count)", "Synced", Palette.live)
    }
}

private struct ConnectEndpoint: Equatable {
    let generation: Int
    let baseURL: String

    init(_ app: AppModel) {
        generation = app.endpointGeneration
        baseURL = app.settings.rootURL.absoluteString
    }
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
    var selectedTab: ConnectClientTab = .pi
    var updates: [String: ClientUpdateInfo] = [:]
    var checkingUpdates = false
    var selectedForOnboarding: Set<ConnectClientTab> = []
    var hasCustomizedSelection = false
    @ObservationIgnored private var lastUpdateCheckAt: Date?
    @ObservationIgnored private var updateCheckID = 0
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
    var inspectionError: String?
    // All cached results and in-flight flags belong to this endpoint.
    fileprivate private(set) var endpoint: ConnectEndpoint?
    @ObservationIgnored private var inspectionID = 0

    func refresh(app: AppModel, forceUpdateCheck: Bool = false) {
        let target = ConnectEndpoint(app)
        if endpoint != target {
            endpoint = target
            clients = []
            updates = [:]
            lastUpdateCheckAt = nil
            checkingUpdates = false
            hasCustomizedSelection = false
            probing.removeAll()
            mcpVerify = nil
            verifyingMCP = false
            pendingProposal = nil
        }
        inspectionID &+= 1
        let requestID = inspectionID
        isLoading = true
        inspectionError = nil
        probes.removeAll()
        let repo = app.settings.repoPath
        let defaultModel = app.telemetry.defaultModelID
        Task {
            do {
                let inspected = try await BridgeRunner.clients(repo: repo, defaultModel: defaultModel, baseURL: target.baseURL)
                guard requestID == inspectionID, target == ConnectEndpoint(app) else { return }
                clients = inspected.filter { ConnectClientTab(rawValue: $0.id) != nil }
                if !hasCustomizedSelection {
                    selectedForOnboarding = Self.defaultOnboardingSelection(from: inspected)
                }
            } catch {
                guard requestID == inspectionID, target == ConnectEndpoint(app) else { return }
                clients = []
                inspectionError = error.localizedDescription
            }
            isLoading = false
        }
        checkUpdatesIfNeeded(app: app, force: forceUpdateCheck)
    }

    fileprivate func checkUpdatesIfNeeded(app: AppModel, force: Bool = false) {
        if !force {
            if checkingUpdates { return }
            if let lastUpdateCheckAt, Date().timeIntervalSince(lastUpdateCheckAt) < 15 * 60 { return }
        }
        let repo = app.settings.repoPath
        updateCheckID &+= 1
        let requestID = updateCheckID
        checkingUpdates = true
        Task {
            let result = try? await BridgeRunner.checkUpdates(repo: repo)
            guard requestID == updateCheckID else { return }
            if let result {
                updates = result
                lastUpdateCheckAt = Date()
            }
            checkingUpdates = false
        }
    }

    func update(for tab: ConnectClientTab) -> ClientUpdateInfo? {
        guard let client = status(for: tab), client.installed,
              let version = client.cleanVersion, let update = updates[tab.rawValue],
              update.installedVersion == version else { return nil }
        return update
    }

    func copyUpdate(_ command: String, app: AppModel) {
        Clipboard.copy(command)
        app.toasts.show("Copied: \(command)", kind: .success)
    }

    func status(for tab: ConnectClientTab) -> ClientStatus? {
        clients.first { $0.id == tab.rawValue }
    }

    static func defaultOnboardingSelection(from clients: [ClientStatus]) -> Set<ConnectClientTab> {
        Set(clients.compactMap { client in
            guard client.installed, let tab = ConnectClientTab(rawValue: client.id) else { return nil }
            let drift = client.catalogDrift?.hasDrift == true
            switch tab {
            case .pi, .opencode: return !client.configured || drift ? tab : nil
            case .codex: return client.profileConfigured && drift ? tab : nil
            case .claude: return nil
            }
        })
    }

    static func bridgeTargets(for selection: Set<ConnectClientTab>) -> [String] {
        let catalogTabs: [ConnectClientTab] = [.pi, .opencode, .codex]
        return catalogTabs.filter(selection.contains).map { $0 == .codex ? "codex-profile" : $0.rawValue }
    }

    var selectedOnboardingTabs: [ConnectClientTab] {
        ConnectClientTab.allCases.filter { $0 != .claude && selectedForOnboarding.contains($0) }
    }

    func toggleOnboarding(_ tab: ConnectClientTab) {
        guard tab != .claude else { return }
        hasCustomizedSelection = true
        if !selectedForOnboarding.insert(tab).inserted { selectedForOnboarding.remove(tab) }
    }

    func previewOnboardSelected(app: AppModel) {
        let targets = Self.bridgeTargets(for: selectedForOnboarding)
        guard !targets.isEmpty else { return }
        let repo = app.settings.repoPath
        let endpoint = ConnectEndpoint(app)
        let model = app.effectiveSelectedModelID
        Task {
            do {
                let plan = try await BridgeRunner.syncClients(
                    repo: repo, clients: targets, model: model, baseURL: endpoint.baseURL, dryRun: true
                )
                guard endpoint == ConnectEndpoint(app) else { return }
                pendingProposal = ConfigureProposal(plan: plan) {
                    let applied = try await BridgeRunner.syncClients(
                        repo: repo, clients: targets, model: model, baseURL: endpoint.baseURL,
                        dryRun: false, expectedHash: plan.previewHash
                    )
                    let labels = applied.syncedClients.map {
                        $0 == "codex-profile" ? "Codex" : (ConnectClientTab(rawValue: $0)?.label ?? $0)
                    }
                    app.toasts.show("Synced \(labels.joined(separator: ", "))", kind: .success)
                    self.hasCustomizedSelection = false
                    self.refresh(app: app)
                }
            } catch {
                app.toasts.show(error.localizedDescription, kind: .error)
            }
        }
    }

    func previewConfigure(tab: ConnectClientTab, app: AppModel) {
        guard let model = app.effectiveSelectedModelID else { return }
        let ctx = app.selectedModel?.contextWindow
        let bridgeClient = tab == .codex ? "codex-profile" : tab.rawValue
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
                        t3: false, dryRun: false, expectedHash: plan.previewHash
                    )
                    app.toasts.show("Updated \(tab.label) configuration cleanly", kind: .success)
                    self?.hasCustomizedSelection = false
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
                        baseURL: capturedBaseURL, dryRun: false, expectedHash: plan.previewHash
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
        let target = ConnectEndpoint(app)
        guard endpoint == target, !verifyingMCP else { return }
        verifyingMCP = true
        let repo = app.settings.repoPath
        Task {
            let result: MCPVerifyResult
            do {
                result = try await BridgeRunner.verifyMCP(repo: repo, baseURL: target.baseURL)
            } catch {
                result = MCPVerifyResult(json: .object([
                    "ok": .bool(false), "base_url": .string(target.baseURL), "error": .string(error.localizedDescription),
                ]))
            }
            guard target == ConnectEndpoint(app) else { return }
            mcpVerify = result
            verifyingMCP = false
        }
    }

    func launch(tab: ConnectClientTab, app: AppModel) {
        guard let model = app.effectiveSelectedModelID else { return }
        let ctx = app.selectedModel?.contextWindow ?? 1_048_576
        Task {
            do {
                let built = try await BridgeRunner.command(
                    repo: app.settings.repoPath, client: tab.rawValue, model: model,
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
                    repo: app.settings.repoPath, client: tab.rawValue, model: model,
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
        let target = ConnectEndpoint(app)
        guard endpoint == target, let selected = app.selectedModel, let st = status(for: tab) else { return }
        let model = selected.id
        let key = "\(tab.rawValue):\(model)"
        guard !app.telemetry.busyModels.contains(model), probing.insert(key).inserted else { return }
        let needsLoad = !selected.loaded
        if needsLoad {
            app.telemetry.busyModels.insert(model)
            app.telemetry.loadErrors[model] = nil
        }
        let ep: ChatEndpoint = st.proto.contains("responses") ? .responses : (st.proto.contains("messages") ? .messages : .chat)
        Task {
            defer {
                if target == ConnectEndpoint(app) { probing.remove(key) }
            }
            if needsLoad {
                defer {
                    if target.generation == app.endpointGeneration { app.telemetry.busyModels.remove(model) }
                }
                guard target == ConnectEndpoint(app) else { return }
                do {
                    try await app.client.load(model)
                    guard target == ConnectEndpoint(app) else { return }
                    await app.telemetry.refreshModels()
                } catch {
                    guard target == ConnectEndpoint(app) else { return }
                    let message = error.localizedDescription
                    app.telemetry.loadErrors[model] = message
                    probes[key] = ProbeOutcome(modelID: model, ok: false, ttft: nil, detail: "Model load failed · \(message)")
                    return
                }
            }
            guard target == ConnectEndpoint(app) else { return }
            let spec = ChatSpec(
                endpoint: ep, model: model,
                turns: [ChatTurn(role: "user", content: "Read src/app.py using the read_file tool.")],
                tools: [TestPresets.readFile], thinking: .off,
                sampling: SamplingOverrides(temperature: 0, maxTokens: 128)
            )
            do {
                let res = try await ChatRunner.run(client: app.client, spec: spec)
                guard target == ConnectEndpoint(app) else { return }
                let v = TestValidators.toolCall(res.outcome, tools: [TestPresets.readFile])
                probes[key] = ProbeOutcome(modelID: model, ok: v.passed, ttft: res.ttft, detail: v.detail)
            } catch {
                guard target == ConnectEndpoint(app) else { return }
                probes[key] = ProbeOutcome(modelID: model, ok: false, ttft: nil, detail: error.localizedDescription)
            }
        }
    }
}

// MARK: - Canonical Connect View (One Client at a Time: Use This Model + Set Up Alloy MCP Tools)

struct ConnectView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        @Bindable var cm = app.connect
        let tab = cm.selectedTab
        let model = app.selectedModel
        let client = cm.status(for: tab)

        ScrollView {
            VStack(alignment: .leading, spacing: Space.l) {
                HarnessesCard()

                VStack(alignment: .leading, spacing: Space.l) {
                    if let error = cm.inspectionError {
                        HStack(spacing: Space.m) {
                            VStack(alignment: .leading, spacing: Space.xs) {
                                Text("Couldn't inspect clients").font(.headline)
                                Text(error).font(.callout).foregroundStyle(Palette.text2).textSelection(.enabled)
                            }
                            Spacer()
                            Button("Retry") { cm.refresh(app: app) }
                                .buttonStyle(AlloySecondaryButtonStyle())
                        }
                        .padding(Space.l)
                        .elevatedCard(radius: Radius.panel)
                    } else {
                        UseModelSection(tab: tab, client: client, model: model)
                    }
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
        .onChange(of: ConnectEndpoint(app), initial: true) { _, target in
            if cm.endpoint != target { cm.refresh(app: app) }
            else { cm.checkUpdatesIfNeeded(app: app) }
        }
        .sheet(item: $cm.pendingProposal) { proposal in
            ConfigureDiffSheet(proposal: proposal)
        }
    }
}

private struct HarnessesCard: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let cm = app.connect
        let selected = cm.selectedOnboardingTabs
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(spacing: Space.s) {
                Text("Harnesses").font(.headline)
                Text(caption)
                    .font(.caption)
                    .foregroundStyle(Palette.text2)
                    .lineLimit(1)
                Spacer(minLength: Space.s)
                Button {
                    cm.refresh(app: app, forceUpdateCheck: true)
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                .accessibilityLabel("Refresh harnesses")
                .accessibilityIdentifier(AccessibilityID.connectRefreshButton)
                .help("Refresh harnesses and check CLI versions")
                .disabled(cm.isLoading)
            }

            VStack(spacing: 0) {
                ForEach(ConnectClientTab.allCases) { tab in
                    HarnessRow(tab: tab)
                }
            }

            Hairline()
            HStack(spacing: Space.s) {
                Text(selected.isEmpty ? "Check harnesses above to onboard or sync"
                     : "\(selected.count) selected · \(selected.map(\.label).joined(separator: ", "))")
                    .font(.caption)
                    .foregroundStyle(Palette.text2)
                    .lineLimit(1)
                Spacer(minLength: Space.s)
                Group {
                    if selected.isEmpty {
                        Button("Select Harnesses") {}
                            .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                            .disabled(true)
                    } else {
                        let needsOnboarding = selected.contains { !$0.isOnboarded(cm.status(for: $0)) }
                        let verb = needsOnboarding ? "Onboard" : "Sync"
                        Button("Review & \(verb) Selected (\(selected.count))…") {
                            cm.previewOnboardSelected(app: app)
                        }
                        .buttonStyle(AlloyPrimaryButtonStyle(compact: true))
                        .disabled(cm.clients.isEmpty)
                    }
                }
                .accessibilityIdentifier(AccessibilityID.connectOnboardSelectedButton)
            }
        }
        .padding(Space.m)
        .elevatedCard(radius: Radius.panel)
    }

    private var caption: String {
        if app.connect.checkingUpdates { return "Checking CLI versions…" }
        let count = ConnectClientTab.allCases.filter { app.connect.update(for: $0)?.updateAvailable == true }.count
        if count == 0 { return "Select harnesses to onboard or sync" }
        return count == 1 ? "1 CLI update available" : "\(count) CLI updates available"
    }
}

private struct HarnessRow: View {
    @Environment(AppModel.self) private var app
    @Environment(\.colorScheme) private var scheme
    let tab: ConnectClientTab

    var body: some View {
        let cm = app.connect
        let client = cm.status(for: tab)
        let active = cm.selectedTab == tab
        let readiness = tab.readiness(for: client)
        HStack(spacing: Space.s) {
            if tab == .claude {
                Text("—")
                    .foregroundStyle(Palette.text3)
                    .frame(width: 22)
                    .help("Claude Code uses launch-scoped flags; no config file needed")
            } else {
                let checked = cm.selectedForOnboarding.contains(tab)
                Button { cm.toggleOnboarding(tab) } label: {
                    Image(systemName: checked ? "checkmark.square.fill" : "square")
                        .foregroundStyle(checked ? Palette.text : Palette.text3)
                        .frame(width: 22, height: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityRepresentation {
                    Toggle("Select \(tab.label) for onboarding or sync", isOn: Binding(
                        get: { cm.selectedForOnboarding.contains(tab) },
                        set: { if $0 != cm.selectedForOnboarding.contains(tab) { cm.toggleOnboarding(tab) } }
                    ))
                }
                .accessibilityIdentifier(AccessibilityID.connectSelectToggle(tab.rawValue))
            }

            Button { cm.selectedTab = tab } label: {
                HStack(spacing: Space.s) {
                    Circle().fill(readiness.tint).frame(width: 6, height: 6)
                    Text(tab.label)
                        .font(.callout.weight(active ? .semibold : .regular))
                        .foregroundStyle(active ? Palette.text : Palette.text2)
                    if client?.installed == true, let version = client?.cleanVersion {
                        Text("v\(version)").font(Typo.monoCaption).foregroundStyle(Palette.text3)
                    }
                    Spacer(minLength: Space.s)
                    Text(readiness.row).font(Typo.monoCaption).foregroundStyle(Palette.text2)
                }
                .lineLimit(1)
                .frame(height: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(active ? .isSelected : [])
            .accessibilityIdentifier(AccessibilityID.connectClientTab(tab.rawValue))

            if let update = cm.update(for: tab), update.updateAvailable, let latest = update.latestVersion,
               let command = update.updateCommand ?? client?.updateCommand {
                Button { cm.copyUpdate(command, app: app) } label: {
                    Text("↑ \(latest)")
                        .font(Typo.monoCaption)
                        .foregroundStyle(Palette.offload)
                        .padding(.horizontal, Space.s)
                        .padding(.vertical, 3)
                        .background(Palette.offload.opacity(0.10), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Copy \(tab.label) update command for \(latest)")
                .help("Update \(tab.label): \(command) — click to copy")
            }
        }
        .padding(.horizontal, Space.s)
        .background(active ? Palette.segmentThumb : .clear, in: RoundedRectangle(cornerRadius: 6))
        .overlay {
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(active ? Palette.hairline : .clear, lineWidth: 0.75)
                .allowsHitTesting(false)
        }
        .shadow(color: active ? .black.opacity(scheme == .dark ? 0.15 : 0.05) : .clear, radius: 1, y: 1)
        .padding(.vertical, 1)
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
        let probe = cm.endpoint == ConnectEndpoint(app) ? cm.probes[probeKey] : nil
        let isProbing = cm.probing.contains(probeKey)
        let isBusy = app.telemetry.busyModels.contains(modelID)
        let endpointURL = tab == .claude ? app.settings.anthropicBase : app.settings.openAIBase

        VStack(alignment: .leading, spacing: Space.m) {
            HStack(alignment: .top, spacing: Space.m) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(tab.label)
                        .font(.headline)
                    versionLine
                }
                Spacer(minLength: Space.m)
                if client != nil {
                    let readiness = tab.readiness(for: client)
                    Badge(text: readiness.badge, tint: readiness.tint)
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

            if tab == .pi {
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
                case .pi:
                    Button(isModelRegistered ? "Sync & Review Pi Config…" : "Configure Pi…") {
                        cm.previewConfigure(tab: .pi, app: app)
                    }
                    .connectActionStyle(primary: cm.selectedOnboardingTabs.isEmpty)
                    .accessibilityIdentifier(AccessibilityID.connectConfigureButton)
                    .disabled(model == nil)
                    Button("Launch Pi in Terminal") { cm.launch(tab: .pi, app: app) }
                        .buttonStyle(AlloySecondaryButtonStyle())
                        .disabled(!isInstalled || model == nil)
                case .codex:
                    Button("Launch Codex in Terminal") { cm.launch(tab: .codex, app: app) }
                        .connectActionStyle(primary: cm.selectedOnboardingTabs.isEmpty)
                        .accessibilityIdentifier(AccessibilityID.connectConfigureButton)
                        .disabled(!isInstalled || model == nil)
                    Button("Save Codex omlx Profile…") { cm.previewConfigure(tab: .codex, app: app) }
                        .buttonStyle(AlloySecondaryButtonStyle())
                        .disabled(model == nil)
                case .opencode:
                    Button(isModelRegistered ? "Sync & Review OpenCode Config…" : "Configure OpenCode…") {
                        cm.previewConfigure(tab: .opencode, app: app)
                    }
                    .connectActionStyle(primary: cm.selectedOnboardingTabs.isEmpty)
                    .accessibilityIdentifier(AccessibilityID.connectConfigureButton)
                    .disabled(model == nil)
                    Button("Launch OpenCode in Terminal") { cm.launch(tab: .opencode, app: app) }
                        .buttonStyle(AlloySecondaryButtonStyle())
                        .disabled(!isInstalled || model == nil)
                case .claude:
                    Button("Launch Claude Code in Terminal") { cm.launch(tab: .claude, app: app) }
                        .connectActionStyle(primary: cm.selectedOnboardingTabs.isEmpty)
                        .accessibilityIdentifier(AccessibilityID.connectConfigureButton)
                        .disabled(!isInstalled || model == nil)
                }

                Button("Copy Command") { cm.copyCommand(tab: tab, raw: false, app: app) }
                    .buttonStyle(AlloySecondaryButtonStyle())
                    .disabled(model == nil)
            }

            Hairline()
            HStack(spacing: Space.s) {
                Text(endpointURL)
                    .font(Typo.monoCaption)
                    .foregroundStyle(Palette.text2)
                CopyButton(value: endpointURL)
                Spacer()
                Button {
                    cm.testModelAPI(tab: tab, app: app)
                } label: {
                    HStack(spacing: 5) {
                        if isProbing { ProgressView().controlSize(.mini) }
                        Text(model?.loaded == false ? "Load & Test API" : "Test model API")
                    }
                }
                .buttonStyle(AlloySecondaryButtonStyle(tint: probe?.ok == true ? Palette.live : nil))
                .accessibilityIdentifier(AccessibilityID.connectTestEndpointBtn)
                .disabled(client == nil || model == nil || !app.phase.isRunning || isBusy || isProbing)
                .help("Send a direct tool-call probe to \(endpointURL)")
            }

            if isProbing {
                StatusLine(kind: .busy, text: isBusy ? "Loading \(model?.alias ?? modelID)…" : "Running direct API probe…")
            } else if let probe {
                StatusLine(kind: probe.ok ? .ok : .bad,
                           text: "Direct API probe · \(probe.ttft.map { Fmt.duration($0) + " first output · " } ?? "")\(probe.detail)")
            }
        }
        .padding(Space.l)
        .elevatedCard(radius: Radius.panel)
    }

    @ViewBuilder
    private var versionLine: some View {
        if isInstalled, let version = client?.cleanVersion {
            let update = app.connect.update(for: tab)
            HStack(spacing: Space.s) {
                if update?.updateAvailable == true, let latest = update?.latestVersion {
                    Text("v\(version) → \(latest) available")
                    if let command = update?.updateCommand ?? client?.updateCommand {
                        Button("Copy Update") { app.connect.copyUpdate(command, app: app) }
                            .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                    }
                } else {
                    Text(update?.status == "up_to_date" ? "v\(version) · Up to date" : "v\(version)")
                }
            }
            .font(Typo.monoCaption)
            .foregroundStyle(Palette.text3)
        }
    }

    private var isInstalled: Bool { client?.installed == true }
    private var isModelRegistered: Bool {
        guard let model else { return client?.configured == true }
        return client?.omlxModels.contains(model.id) == true
    }

    private var missingStep: (message: String, command: String?)? {
        guard let client else { return nil }
        if !client.installed {
            return ("Install \(tab.label): `\(client.installHint)`", client.installHint)
        }
        return nil
    }
}

private extension View {
    @ViewBuilder
    func connectActionStyle(primary: Bool) -> some View {
        if primary {
            buttonStyle(AlloyPrimaryButtonStyle())
        } else {
            buttonStyle(AlloySecondaryButtonStyle())
        }
    }
}

// MARK: - Alloy MCP Server

private struct MCPSetupSection: View {
    @Environment(AppModel.self) private var app
    @Environment(\.colorScheme) private var scheme
    let tab: ConnectClientTab
    let client: ClientStatus?
    @State private var showDetails = false
    @State private var detailTab: MCPDrawer = .tools
    @State private var selectedToolName: String? = "alloy_status"

    private enum MCPDrawer: Hashable { case tools, config }

    private static let fallbackTools: [MCPToolSpec] = {
        func tool(_ name: String, _ description: String, properties: [String: JSONValue] = [:],
                  required: [String] = []) -> MCPToolSpec {
            var schema: [String: JSONValue] = ["type": "object", "properties": .object(properties)]
            if properties.isEmpty { schema["additionalProperties"] = false }
            if !required.isEmpty { schema["required"] = .array(required.map(JSONValue.string)) }
            return MCPToolSpec(json: .object([
                "name": .string(name), "description": .string(description), "input_schema": .object(schema),
            ]))
        }
        let string: JSONValue = .object(["type": "string"])
        return [
            tool("alloy_status",
                 "Get live oMLX server health, memory usage vs guard, loaded models, and throughput stats."),
            tool("alloy_list_models",
                 "List all local MLX models in oMLX with load state, size, context window, and speculative settings."),
            tool("alloy_load_model",
                 "Load a local MLX model into unified memory.",
                 properties: [
                     "model_id": .object(["type": "string", "description": "Model ID, e.g. qwen4-35b-oq6e-mtp"]),
                 ], required: ["model_id"]),
            tool("alloy_unload_model",
                 "Unload a loaded MLX model from unified memory.",
                 properties: [
                     "model_id": string,
                 ], required: ["model_id"]),
            tool("alloy_set_default_model",
                 "Set the default local MLX model in oMLX.",
                 properties: [
                     "model_id": string,
                 ], required: ["model_id"]),
            tool("alloy_apply_suggested_specs",
                 "Apply Alloy's researched optimal speed + quality settings (DFlash2 Q4, PLE residency, 1M context, official temp=1.0) to a model.",
                 properties: [
                     "model_id": string,
                     "ram_profile": .object(["type": "string", "enum": .array(["64gb", "36gb"]), "default": "64gb"]),
                     "reload": .object(["type": "boolean", "default": true]),
                 ], required: ["model_id"]),
            tool("alloy_get_model_settings",
                 "Inspect a local model's full current oMLX settings, hardware capabilities, and suggested specs (if available).",
                 properties: [
                     "model_id": string,
                 ], required: ["model_id"]),
            tool("alloy_update_model_settings",
                 "Update any per-model oMLX settings (sampling, context window, DFlash2/MTP, PLE SSD offload, KV quant, thinking budget) and optionally reload.",
                 properties: [
                     "model_id": string,
                     "settings": .object(["type": "object", "description": "Key-value oMLX settings patch, e.g. {\"temperature\": 0.8, \"dflash_block_size\": 6}"]),
                     "reload": .object(["type": "boolean", "default": false]),
                 ], required: ["model_id", "settings"]),
            tool("alloy_speed_check",
                 "Run a prefill + decode speed check on a local model and return TTFT, prefill tok/s, and decode tok/s.",
                 properties: [
                     "model_id": string,
                     "prompt_tokens": .object(["type": "integer", "default": 1024]),
                     "max_tokens": .object(["type": "integer", "default": 128]),
                 ], required: ["model_id"]),
            tool("alloy_sync_clients",
                 "Sync the live local oMLX model catalog across connected coding harnesses (Pi, OpenCode, Codex profile) without modifying cloud providers or defaults.",
                 properties: [
                     "clients": .object(["type": "array", "items": .object(["type": "string", "enum": .array(["pi", "opencode", "codex-profile", "t3"])]), "description": "Optional subset of clients to sync; omit to sync all already-configured harnesses."]),
                     "dry_run": .object(["type": "boolean", "default": false]),
                 ]),
            tool("alloy_search_hf_models",
                 "Search Hugging Face for MLX models that can be downloaded and mounted directly into oMLX.",
                 properties: [
                     "query": string,
                     "limit": .object(["type": "integer", "default": 10]),
                     "mlx_only": .object(["type": "boolean", "default": true]),
                     "fit_my_mac": .object(["type": "boolean", "default": true]),
                 ], required: ["query"]),
            tool("alloy_download_hf_model",
                 "Start downloading and mounting a Hugging Face model repo directly into oMLX.",
                 properties: [
                     "repo_id": .object(["type": "string", "description": "Hugging Face repo, e.g. mlx-community/Qwen4-35B-A3B-oQ5e-mtp"]),
                 ], required: ["repo_id"]),
            tool("alloy_quick_test",
                 "Send a quick prompt to a local oMLX model and return response content, token usage, and total latency.",
                 properties: [
                     "model_id": string,
                     "prompt": string,
                     "max_tokens": .object(["type": "integer", "default": 256]),
                     "thinking": .object(["type": "boolean", "default": false]),
                 ], required: ["model_id", "prompt"]),
        ]
    }()

    var body: some View {
        let cm = app.connect
        let repo = app.settings.repoPath
        let baseURL = app.settings.rootURL.absoluteString
        let snippet = mcpSnippet(tab: tab, repo: repo, baseURL: baseURL)
        let supportsAuto = (tab == .opencode || tab == .claude || tab == .codex)
        let verification = cm.endpoint == ConnectEndpoint(app) ? cm.mcpVerify : nil
        let liveTools = verification?.toolSpecs ?? []
        let tools = liveTools.isEmpty ? Self.fallbackTools : liveTools
        let activeTool = tools.first { $0.name == selectedToolName } ?? tools.first
        let isLiveVerified = verification?.ok == true
        let summary = verification.map { $0.ok ? "Verified · \($0.toolCount) tools" : "Verification failed" }
            ?? "\(tools.count) stdio tools"

        VStack(alignment: .leading, spacing: Space.m) {
            Button {
                showDetails.toggle()
            } label: {
                HStack(spacing: Space.s) {
                    Image(systemName: showDetails ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Palette.text2)
                        .accessibilityHidden(true)
                    Text("Alloy MCP Server").font(.headline)
                    Spacer()
                    if supportsAuto, let client {
                        Text(client.mcpRegistered ? "Registered" : "Not registered")
                            .font(.caption).foregroundStyle(Palette.text2)
                    }
                    Text(summary)
                        .font(.callout)
                        .foregroundStyle(isLiveVerified ? Palette.live : Palette.text2)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(showDetails ? "Expanded" : "Collapsed")
            .accessibilityIdentifier(AccessibilityID.connectMcpInspectToggle)

            if showDetails {
                HStack(spacing: Space.s) {
                    Button(snippet.buttonLabel) {
                        Clipboard.copy(snippet.text)
                        app.toasts.show("Copied \(snippet.language == "json" ? "MCP JSON" : "CLI command")", kind: .success)
                    }
                    .buttonStyle(AlloySecondaryButtonStyle())
                    if supportsAuto {
                        Button(client?.mcpRegistered == true ? "Update MCP…" : "Add MCP…") {
                            cm.previewConfigureMCP(tab: tab, app: app)
                        }
                        .buttonStyle(AlloySecondaryButtonStyle())
                        .disabled(client == nil)
                    }
                    Spacer()
                    Button("Verify MCP") { cm.runVerifyMCP(app: app) }
                        .buttonStyle(AlloySecondaryButtonStyle())
                        .accessibilityIdentifier(AccessibilityID.connectMcpVerifyBtn)
                        .disabled(cm.verifyingMCP)
                }

                if cm.verifyingMCP {
                    StatusLine(kind: .busy, text: "Verifying MCP…")
                } else if let result = verification {
                    StatusLine(kind: result.ok ? .ok : .bad,
                               text: result.ok ? "Stdio handshake passed" : (result.error ?? "MCP verification failed"))
                }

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
                                if activeTool.name == "alloy_status" {
                                    Button("Run alloy_status") { cm.runVerifyMCP(app: app) }
                                        .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                                        .accessibilityIdentifier(AccessibilityID.connectMcpRunStatusBtn)
                                        .disabled(cm.verifyingMCP)
                                    if let output = verification?.statusOutput, !output.isEmpty {
                                        SyntaxCodeBlock(code: String(output.prefix(900)), language: "json")
                                            .padding(.top, Space.xs)
                                    }
                                }
                            }
                        }
                    } else {
                        Text(snippet.targetPath).font(Typo.monoCaption).foregroundStyle(Palette.text2)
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
            return ("Copy MCP JSON", "~/.config/opencode/opencode.json", "json", obj.prettyString)
        case .pi:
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
    @Environment(AppModel.self) private var app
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
                                    let lines = if w.changed && w.before == w.after && !showFullFile {
                                        [DiffLine(kind: .context, lineNumber: nil, content: "API key changed. Values are hidden.")]
                                    } else {
                                        Self.computeDiffLines(before: w.before, after: w.after, full: showFullFile)
                                    }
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
                    guard plan.previewHash != nil else {
                        writeError = "Update the Alloy bridge and open a new preview before writing changes."
                        return
                    }
                    isWriting = true
                    writeError = nil
                    Task {
                        do {
                            try await proposal.apply()
                            dismiss()
                        } catch let error as BridgeError where error.code == "ConfigurationPreviewChanged" {
                            dismiss()
                            app.connect.refresh(app: app)
                            app.toasts.show(error.localizedDescription, kind: .warning, duration: .seconds(6))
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
