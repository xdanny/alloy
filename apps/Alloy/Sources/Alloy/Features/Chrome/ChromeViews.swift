import AppKit
import ServiceManagement
import SwiftUI

// MARK: - Minimal MenuBarExtra (Status + Start/Stop + Open Alloy + Quit — zero duplicate launchers!)

struct MenuBarIcon: View {
    let phase: ServerPhase
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "cpu")
            Circle().fill(phase.color).frame(width: 6, height: 6)
        }
        .accessibilityLabel("Alloy · \(phase.label)")
    }
}

struct MenuBarContent: View {
    @Environment(AppModel.self) private var app
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            MiniTelemetry()

            Hairline()

            HStack(spacing: Space.s) {
                if app.phase.isRunning || app.phase.isStarting {
                    Button("Stop Server…") {
                        openWindow(id: "main")
                        NSApp.activate()
                        app.stopServer()
                    }
                    .buttonStyle(AlloySecondaryButtonStyle(compact: true, tint: Palette.Status.bad))
                } else {
                    Button("Start Server") { app.startServer() }
                        .buttonStyle(AlloyPrimaryButtonStyle(compact: true))
                }
                Spacer()
                Button("Open Alloy") {
                    openWindow(id: "main")
                    NSApp.activate()
                }
                .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                Button("Quit") { NSApp.terminate(nil) }
                    .buttonStyle(.plain)
                    .foregroundStyle(Palette.text2)
                    .font(.callout)
            }
        }
        .padding(Space.l)
        .frame(width: 300)
    }
}

// MARK: - Command Palette (⌘K) — Selects models without side effects; routes actions to canonical views!

enum PaletteScope: Equatable {
    case all, models
}

struct PaletteItem: Identifiable {
    let id: String
    let section: String
    let title: String
    let subtitle: String
    let symbol: String
    let keywords: String
    let action: @MainActor () -> Void
}

struct CommandPalette: View {
    @Environment(AppModel.self) private var app
    @State private var query = ""
    @State private var selectedIndex = 0
    @State private var hoveredIndex: Int?
    @FocusState private var focused: Bool

    var body: some View {
        let items = filteredItems
        ZStack {
            Color.black.opacity(0.26)
                .ignoresSafeArea()
                .onTapGesture { app.showPalette = false }

            VStack(spacing: 0) {
                HStack(spacing: Space.s) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Palette.text2)
                    TextField("Select model, open Chat, Connect, or Add model…", text: $query)
                        .textFieldStyle(.plain)
                        .font(.body)
                        .focused($focused)
                        .accessibilityIdentifier(AccessibilityID.commandPaletteSearch)
                        .onSubmit { runSelected() }
                    Button("Esc") { app.showPalette = false }
                        .buttonStyle(.plain)
                        .font(Typo.monoCaption)
                        .foregroundStyle(Palette.text2)
                        .keyboardShortcut(.escape, modifiers: [])
                }
                .padding(.horizontal, Space.l)
                .padding(.vertical, Space.m)

                Hairline()

                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            if items.isEmpty {
                                Text("No matches").font(.callout).foregroundStyle(Palette.text2).padding(Space.l)
                            } else {
                                ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                                    Button { execute(item) } label: {
                                        HStack(spacing: Space.s) {
                                            Image(systemName: item.symbol)
                                                .foregroundStyle(idx == selectedIndex ? Palette.accent : Palette.text2)
                                                .frame(width: 18)
                                            VStack(alignment: .leading, spacing: 1) {
                                                Text(item.title).font(.callout.weight(.medium))
                                                if !item.subtitle.isEmpty {
                                                    Text(item.subtitle).font(Typo.monoCaption).foregroundStyle(Palette.text2)
                                                }
                                            }
                                            Spacer()
                                            Text(item.section).font(Typo.monoCaption).foregroundStyle(Palette.text2)
                                        }
                                        .padding(.horizontal, Space.m)
                                        .padding(.vertical, Space.s)
                                        .background(
                                            idx == selectedIndex
                                                ? Palette.fill
                                                : (hoveredIndex == idx ? Palette.hoverFill : Color.clear),
                                            in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                                        )
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .id(item.id)
                                    .onHover { hoveredIndex = $0 ? idx : (hoveredIndex == idx ? nil : hoveredIndex) }
                                }
                            }
                        }
                        .padding(Space.s)
                    }
                    .frame(maxHeight: 340)
                    .onChange(of: selectedIndex) { _, newIdx in
                        if items.indices.contains(newIdx) {
                            proxy.scrollTo(items[newIdx].id, anchor: .center)
                        }
                    }
                }
            }
            .frame(width: 560)
            .chromeGlass(RoundedRectangle(cornerRadius: Radius.panel, style: .continuous), interactive: true)
            .padding(.top, 90)
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .onKeyPress(.downArrow) {
            if !items.isEmpty { selectedIndex = min(selectedIndex + 1, items.count - 1) }
            return .handled
        }
        .onKeyPress(.upArrow) {
            if !items.isEmpty { selectedIndex = max(selectedIndex - 1, 0) }
            return .handled
        }
        .onKeyPress(.escape) {
            app.showPalette = false
            return .handled
        }
        .onAppear { selectedIndex = 0; focused = true }
        .onChange(of: query) { _, _ in selectedIndex = 0 }
    }

    private var allItems: [PaletteItem] {
        var list: [PaletteItem] = []

        // Picking a model selects it in place when in Chat/Connect (zero surprise navigation or auto-load!)
        for m in app.telemetry.models {
            list.append(PaletteItem(
                id: "model:\(m.id)", section: "Model",
                title: "\(m.alias) · \(m.id)",
                subtitle: "\(m.loaded ? "Loaded" : "Not loaded") · \(m.displaySize)" + (m.isDefault ? " · Default" : ""),
                symbol: m.loaded ? "circle.fill" : "circle",
                keywords: "\(m.alias) \(m.id) model",
                action: { app.selectModel(m.id, navigateToModels: app.destination == .serve) }
            ))
        }

        if app.paletteScope == .all {
            if app.phase.isRunning {
                list.append(
                    PaletteItem(id: "act:add", section: "Library", title: "Add model from Hugging Face…", subtitle: "Hardware-fit filtered MLX browser",
                                symbol: "plus.circle", keywords: "add hf huggingface download mount", action: { app.showModelBrowser = true })
                )
            }
            list.append(contentsOf: [
                PaletteItem(id: "act:chat", section: "Go", title: "Open Chat", subtitle: "Test the selected model",
                            symbol: "text.bubble", keywords: "chat prompt test", action: { app.open(.playground) }),
                PaletteItem(id: "act:settings", section: "Model", title: "Model Settings…", subtitle: "Edit speculative, PLE, context, and sampling",
                            symbol: "slider.horizontal.3", keywords: "tweaks settings", action: { app.showModelSettings = true }),
                PaletteItem(id: "act:tpl", section: "Model", title: "Inspect Rendered Prompt…", subtitle: "View tokenizer source & token ID parity",
                            symbol: "curlybraces.square", keywords: "template token inspect", action: { app.showTemplateInspector = true }),
                PaletteItem(id: "act:diag", section: "Diagnostics", title: "Performance & Benchmarks…", subtitle: "Speed Check, oMLX Bench, History, Logs",
                            symbol: "speedometer", keywords: "speed bench diagnostics logs cache", action: { app.showDiagnostics = true }),
            ])

            for tab in ConnectClientTab.allCases {
                list.append(PaletteItem(
                    id: "client:\(tab.rawValue)", section: "Connect", title: "Connect \(tab.label) & MCP",
                    subtitle: "Use selected model or set up Alloy MCP tools",
                    symbol: "point.3.connected.trianglepath.dotted",
                    keywords: "\(tab.rawValue) \(tab.label) connect mcp harness",
                    action: {
                        app.connect.selectedTab = tab
                        app.open(.connect)
                    }
                ))
            }
        }
        return list
    }

    private var filteredItems: [PaletteItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty {
            let recents = app.recentPaletteItems
            return allItems.sorted { (recents.firstIndex(of: $0.id) ?? Int.max) < (recents.firstIndex(of: $1.id) ?? Int.max) }
        }
        return allItems.filter { item in
            let hay = "\(item.title) \(item.subtitle) \(item.keywords)".lowercased()
            return q.split(separator: " ").allSatisfy { hay.contains($0) }
        }
    }

    private func runSelected() {
        let items = filteredItems
        guard items.indices.contains(selectedIndex) else { return }
        execute(items[selectedIndex])
    }

    private func execute(_ item: PaletteItem) {
        var recents = app.recentPaletteItems.filter { $0 != item.id }
        recents.insert(item.id, at: 0)
        app.recentPaletteItems = Array(recents.prefix(5))
        app.showPalette = false
        item.action()
    }
}

// MARK: - SettingsView (⌘,)

struct SettingsView: View {
    @Environment(AppModel.self) private var app
    @State private var hostDraft = "127.0.0.1"
    @State private var portDraft = 8000
    @State private var apiKeyDraft = ""
    @State private var initialApiKey = ""
    @State private var customGuardDraft = ""
    @FocusState private var focusedField: Field?

    private enum Field { case host, port, apiKey, guardGB, repo, project }
    private let labelWidth: CGFloat = 148

    private var connectionDirty: Bool {
        hostDraft.trimmingCharacters(in: .whitespacesAndNewlines) != app.settings.host
            || StudioSettings.clampPort(portDraft) != app.settings.port
            || apiKeyDraft != initialApiKey
    }

    var body: some View {
        @Bindable var s = app.settings
        ScrollView {
            VStack(alignment: .leading, spacing: Space.m) {
                // Server Connection (staged Host/Port commit cleanly on Reconnect)
                VStack(alignment: .leading, spacing: 8) {
                    Text("Server Connection & Memory Limit").sectionLabelStyle()

                    HStack(spacing: Space.s) {
                        Text("Host & Port")
                            .font(.callout.weight(.medium))
                            .frame(width: labelWidth, alignment: .leading)
                        TextField("127.0.0.1", text: $hostDraft)
                            .focused($focusedField, equals: .host)
                            .font(Typo.monoSmall)
                            .textFieldStyle(.plain)
                            .padding(.horizontal, Space.s).padding(.vertical, 5)
                            .insetCodeWell(fallbackRadius: Radius.control)
                        TextField("8000", value: $portDraft, format: .number.grouping(.never))
                            .focused($focusedField, equals: .port)
                            .font(Typo.monoSmall.monospacedDigit())
                            .textFieldStyle(.plain)
                            .padding(.horizontal, Space.s).padding(.vertical, 5)
                            .frame(width: 76)
                            .insetCodeWell(fallbackRadius: Radius.control)
                    }

                    Hairline()

                    HStack(spacing: Space.s) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Memory Limit")
                                .font(.callout.weight(.medium))
                            Text("Passed to omlx serve · preserves model settings")
                                .font(.caption)
                                .foregroundStyle(Palette.text3)
                        }
                        Spacer(minLength: Space.m)
                        TactileSegmentedControl(
                            selection: Binding(
                                get: { s.customGuardGB == nil ? "auto" : "custom" },
                                set: { mode in
                                    if mode == "auto" {
                                        s.customGuardGB = nil
                                        customGuardDraft = ""
                                    } else if s.customGuardGB == nil {
                                        let autoVal = s.autoMemoryGuardGB
                                        s.customGuardGB = autoVal
                                        customGuardDraft = String(Int(autoVal))
                                    }
                                }
                            ),
                            options: [
                                ("auto", "Auto (\(Int(s.autoMemoryGuardGB)) GB)"),
                                ("custom", "Custom"),
                            ],
                            tint: Palette.compute
                        )
                        if s.customGuardGB != nil {
                            TextField("GB", text: $customGuardDraft)
                                .focused($focusedField, equals: .guardGB)
                                .font(Typo.monoSmall.monospacedDigit())
                                .textFieldStyle(.plain)
                                .multilineTextAlignment(.trailing)
                                .padding(.horizontal, Space.s).padding(.vertical, 5)
                                .frame(width: 64)
                                .insetCodeWell(fallbackRadius: Radius.control)
                                .onChange(of: customGuardDraft) { _, next in
                                    if let val = Double(next.trimmingCharacters(in: .whitespaces)), val >= 8 {
                                        s.customGuardGB = val
                                    }
                                }
                            Text("GB").font(Typo.monoCaption).foregroundStyle(Palette.text2)
                        }
                    }

                    Hairline()

                    HStack(spacing: Space.s) {
                        Text("API Key")
                            .font(.callout.weight(.medium))
                            .frame(width: labelWidth, alignment: .leading)
                        SecureField("Optional · Keychain", text: $apiKeyDraft)
                            .focused($focusedField, equals: .apiKey)
                            .font(Typo.monoSmall)
                            .textFieldStyle(.plain)
                            .padding(.horizontal, Space.s).padding(.vertical, 5)
                            .insetCodeWell(fallbackRadius: Radius.control)
                        Button(connectionDirty ? "Apply & Reconnect" : "Reconnect") {
                            commitConnection()
                        }
                        .buttonStyle(AlloyPrimaryButtonStyle(compact: true))
                    }
                }
                .padding(12)
                .elevatedCard(radius: Radius.card)

                // Shared Model Library (single clean row)
                HStack(spacing: Space.m) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Shared Model Library").sectionLabelStyle()
                        HStack(spacing: 6) {
                            Text(app.modelsLibraryDir.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                                .font(Typo.monoSmall)
                                .foregroundStyle(Palette.text)
                                .textSelection(.enabled)
                            if let free = app.modelsVolumeFreeBytes {
                                Text("· \(Fmt.bytes(free)) free")
                                    .font(Typo.monoCaption.monospacedDigit())
                                    .foregroundStyle(Palette.text2)
                            }
                        }
                    }
                    Spacer()
                    Button("Open in Finder") { app.revealInFinder(app.modelsLibraryDir) }
                        .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                }
                .padding(12)
                .elevatedCard(radius: Radius.card)

                // Workspace & Terminal
                VStack(alignment: .leading, spacing: 8) {
                    Text("Workspace & Terminal").sectionLabelStyle()

                    HStack(spacing: Space.s) {
                        Text("Runtime Path")
                            .font(.callout.weight(.medium))
                            .frame(width: labelWidth, alignment: .leading)
                        TextField("Runtime path", text: $s.repoPath)
                            .focused($focusedField, equals: .repo)
                            .font(Typo.monoSmall)
                            .textFieldStyle(.plain)
                            .padding(.horizontal, Space.s).padding(.vertical, 5)
                            .insetCodeWell(fallbackRadius: Radius.control)
                    }

                    Hairline()

                    HStack(spacing: Space.s) {
                        Text("Project Directory")
                            .font(.callout.weight(.medium))
                            .frame(width: labelWidth, alignment: .leading)
                        TextField("Default project directory", text: $s.projectDirectory)
                            .focused($focusedField, equals: .project)
                            .font(Typo.monoSmall)
                            .textFieldStyle(.plain)
                            .padding(.horizontal, Space.s).padding(.vertical, 5)
                            .insetCodeWell(fallbackRadius: Radius.control)
                    }

                    Hairline()

                    HStack(spacing: Space.s) {
                        Text("Terminal App")
                            .font(.callout.weight(.medium))
                            .frame(width: labelWidth, alignment: .leading)
                        Spacer()
                        Picker("Terminal App", selection: $s.terminal) {
                            ForEach(TerminalApp.allCases) { t in Text(t.label).tag(t) }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 200, alignment: .trailing)
                    }
                }
                .padding(12)
                .elevatedCard(radius: Radius.card)

                // Behavior
                VStack(alignment: .leading, spacing: 6) {
                    Text("Behavior").sectionLabelStyle()
                    settingsToggle("Auto-sync local models to connected harnesses", isOn: $s.autoSyncHarnesses)
                        .help("Updates only local omlx model catalogs in already-connected harnesses (Pi, OpenCode, Codex profile). Never alters defaults or cloud providers.")
                    Hairline()
                    settingsToggle("Auto-save Speed Check results", isOn: $s.autoSaveSpeedChecks)
                    Hairline()
                    settingsToggle("Confirm before restarting with active requests", isOn: $s.confirmBeforeRestart)
                    Hairline()
                    settingsToggle("Open Diagnostics if server exits unexpectedly", isOn: $s.showLogOnFailure)
                    if s.canLaunchAtLogin {
                        Hairline()
                        settingsToggle("Launch Alloy at login", isOn: $s.launchAtLogin)
                    }
                }
                .padding(12)
                .elevatedCard(radius: Radius.card)
            }
            .padding(Space.l)
        }
        .background(Palette.surface)
        .frame(minWidth: 580, idealWidth: 640, minHeight: 610, idealHeight: 640)
        .onAppear {
            hostDraft = app.settings.host
            portDraft = app.settings.port
            let stored = app.settings.apiKey ?? ""
            apiKeyDraft = stored
            initialApiKey = stored
            customGuardDraft = app.settings.customGuardGB.map { String(format: "%g", $0) } ?? ""
            DispatchQueue.main.async { focusedField = nil }
        }
    }

    private func commitConnection() {
        let trimmedHost = hostDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        app.settings.host = trimmedHost.isEmpty ? "127.0.0.1" : trimmedHost
        let clampedPort = StudioSettings.clampPort(portDraft)
        app.settings.port = clampedPort
        portDraft = clampedPort
        if apiKeyDraft != initialApiKey {
            app.settings.apiKey = apiKeyDraft.isEmpty ? nil : apiKeyDraft
            initialApiKey = apiKeyDraft
        }
        app.applyConnectionSettings()
    }

    private func settingsToggle(_ title: String, isOn: Binding<Bool>) -> some View {
        HStack {
            Text(title).font(.callout).foregroundStyle(Palette.text)
            Spacer()
            Toggle(title, isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .tint(Palette.compute)
                .controlSize(.small)
        }
        .padding(.vertical, 2)
    }
}
