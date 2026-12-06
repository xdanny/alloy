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

private struct PaletteItem: Identifiable {
    enum Section: String, CaseIterable {
        case models = "Models"
        case commands = "Commands"
    }

    let id: String
    let section: Section
    let title: String
    var subtitle: String? = nil
    let symbol: String
    let keywords: String
    let action: @MainActor () -> Void
}

struct CommandPalette: View {
    @Environment(AppModel.self) private var app
    @State private var query = ""
    @State private var selectedID: String?
    @State private var hoveredID: String?
    @State private var keyMonitor: Any?
    @FocusState private var focused: Bool

    var body: some View {
        let items = filteredItems
        ZStack {
            Color.black.opacity(0.45)
                .ignoresSafeArea()
                .onTapGesture { app.showPalette = false }

            VStack(spacing: 0) {
                HStack(spacing: Space.s) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Palette.text2)
                    TextField(app.paletteScope == .all ? "Search commands and models…" : "Choose a model…", text: $query)
                        .textFieldStyle(.plain)
                        .font(.body)
                        .focused($focused)
                        .accessibilityIdentifier(AccessibilityID.commandPaletteSearch)
                        .onSubmit { runSelected() }
                        .onExitCommand { app.showPalette = false }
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
                                ForEach(PaletteItem.Section.allCases, id: \.self) { section in
                                    let matches = items.filter { $0.section == section }
                                    if !matches.isEmpty {
                                        Text(section.rawValue)
                                            .sectionLabelStyle()
                                            .accessibilityAddTraits(.isHeader)
                                            .padding(.horizontal, Space.m)
                                            .padding(.vertical, Space.xs)
                                        ForEach(matches) { item in
                                            resultRow(item)
                                        }
                                    }
                                }
                            }
                        }
                        .padding(Space.s)
                    }
                    .frame(maxHeight: 340)
                    .onChange(of: selectedID) { _, id in
                        if let id { proxy.scrollTo(id, anchor: .center) }
                    }
                }
            }
            .frame(width: 560)
            .chromeGlass(RoundedRectangle(cornerRadius: Radius.panel, style: .continuous), interactive: true)
            .padding(.top, 90)
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .onKeyPress(.downArrow) {
            moveSelection(by: 1, items: items)
            return .handled
        }
        .onKeyPress(.upArrow) {
            moveSelection(by: -1, items: items)
            return .handled
        }
        .onKeyPress(.escape) {
            app.showPalette = false
            return .handled
        }
        .onAppear {
            selectedID = items.first?.id
            DispatchQueue.main.async { focused = true }
            if let existing = keyMonitor {
                NSEvent.removeMonitor(existing)
                keyMonitor = nil
            }
            let targetWindow = NSApp.mainWindow ?? NSApp.keyWindow
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard app.showPalette,
                      (targetWindow == nil || event.window == targetWindow || event.window == NSApp.mainWindow) else {
                    return event
                }
                switch event.keyCode {
                case 53: // Escape
                    app.showPalette = false
                    return nil
                case 125: // Down arrow
                    moveSelection(by: 1, items: filteredItems)
                    return nil
                case 126: // Up arrow
                    moveSelection(by: -1, items: filteredItems)
                    return nil
                default:
                    return event
                }
            }
        }
        .onDisappear {
            if let monitor = keyMonitor {
                NSEvent.removeMonitor(monitor)
                keyMonitor = nil
            }
        }
        .onChange(of: query) { _, _ in selectedID = items.first?.id }
        .onChange(of: app.paletteScope) { _, _ in selectedID = items.first?.id }
    }

    private func resultRow(_ item: PaletteItem) -> some View {
        let isSelected = selectedID == item.id
        return Button { execute(item) } label: {
            HStack(spacing: Space.s) {
                Image(systemName: item.symbol)
                    .foregroundStyle(isSelected ? Palette.accent : Palette.text2)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.title).font(.callout.weight(.medium))
                    if let subtitle = item.subtitle {
                        Text(subtitle).font(Typo.monoCaption).foregroundStyle(Palette.text2)
                    }
                }
                Spacer()
            }
            .padding(.horizontal, Space.m)
            .padding(.vertical, Space.s)
            .background(
                isSelected ? Palette.fill : (hoveredID == item.id ? Palette.hoverFill : Color.clear),
                in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .id(item.id)
        .onHover { hoveredID = $0 ? item.id : (hoveredID == item.id ? nil : hoveredID) }
    }

    private func moveSelection(by offset: Int, items: [PaletteItem]) {
        guard !items.isEmpty else { return }
        if let index = items.firstIndex(where: { $0.id == selectedID }) {
            selectedID = items[min(max(index + offset, 0), items.count - 1)].id
        } else {
            selectedID = (offset > 0 ? items.first : items.last)?.id
        }
    }

    private var allItems: [PaletteItem] {
        var list: [PaletteItem] = []

        // Picking a model selects it in place when in Chat/Connect (zero surprise navigation or auto-load!)
        for m in app.telemetry.models {
            list.append(PaletteItem(
                id: "model:\(m.id)", section: .models,
                title: m.alias,
                subtitle: m.alias == m.id ? nil : m.id,
                symbol: m.loaded ? "circle.fill" : "circle",
                keywords: "model \(m.loaded ? "loaded" : "not loaded") \(m.displaySize) \(m.isDefault ? "default" : "")",
                action: { app.selectModel(m.id, navigateToModels: app.destination == .serve) }
            ))
        }

        if app.paletteScope == .all {
            if app.phase.isRunning {
                list.append(
                    PaletteItem(id: "act:add", section: .commands, title: "Add model from Hugging Face…",
                                symbol: "plus.circle", keywords: "add hf huggingface download mount hardware-fit filtered MLX browser",
                                action: { app.showModelBrowser = true })
                )
            }
            list.append(contentsOf: [
                PaletteItem(id: "act:chat", section: .commands, title: "Open Chat",
                            symbol: "text.bubble", keywords: "chat prompt test selected model", action: { app.open(.playground) }),
                PaletteItem(id: "act:settings", section: .commands, title: "Model Settings…",
                            symbol: "slider.horizontal.3", keywords: "tweaks settings speculative PLE context sampling",
                            action: { app.showModelSettings = true }),
                PaletteItem(id: "act:tpl", section: .commands, title: "Inspect Rendered Prompt…",
                            symbol: "curlybraces.square", keywords: "template token inspect tokenizer source parity",
                            action: { app.showTemplateInspector = true }),
                PaletteItem(id: "act:diag", section: .commands, title: "Performance & Benchmarks…",
                            symbol: "speedometer", keywords: "speed check oMLX bench history diagnostics logs cache",
                            action: { app.openDiagnostics() }),
            ])

            for tab in ConnectClientTab.allCases {
                list.append(PaletteItem(
                    id: "client:\(tab.rawValue)", section: .commands, title: "Connect \(tab.label) & MCP",
                    symbol: "point.3.connected.trianglepath.dotted",
                    keywords: "\(tab.rawValue) \(tab.label) connect mcp harness selected model Alloy tools",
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
            return allItems.sorted {
                if $0.section != $1.section { return $0.section == .models }
                return (recents.firstIndex(of: $0.id) ?? Int.max) < (recents.firstIndex(of: $1.id) ?? Int.max)
            }
        }
        return allItems.filter { item in
            let hay = "\(item.title) \(item.subtitle ?? "") \(item.keywords)".lowercased()
            return q.split(separator: " ").allSatisfy { hay.contains($0) }
        }
    }

    private func runSelected() {
        guard let selectedID, let item = filteredItems.first(where: { $0.id == selectedID }) else { return }
        execute(item)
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
