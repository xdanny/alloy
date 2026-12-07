import AppKit
import SwiftUI

// MARK: - Menu bar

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
            ServerStatusHeader()
            if !app.telemetry.loadedModels.isEmpty {
                Hairline()
                Text("Loaded Models").sectionLabelStyle()
                ScrollView {
                    VStack(spacing: Space.s) {
                        ForEach(app.telemetry.loadedModels) { model in
                            HStack {
                                Text(model.alias)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(model.id)
                                Spacer(minLength: Space.s)
                                Button("Unload") { app.unload(model.id) }
                                    .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                                    .disabled(!app.phase.isRunning || model.isLoading || app.telemetry.busyModels.contains(model.id))
                            }
                        }
                    }
                }
                .frame(height: min(CGFloat(app.telemetry.loadedModels.count * 32), 160))
            }
            Hairline()
            ShowMainWindowButton()
            Button("Open oMLX") { app.openOMLX() }
            if app.isLocalEndpoint {
                Button(app.serverToggleTitle) {
                    if app.phase.isRunning {
                        openWindow(id: "main")
                        NSApp.activate()
                    }
                    app.toggleServer()
                }
            }
            Button("Quit") { NSApp.terminate(nil) }
        }
        .buttonStyle(.borderless)
        .padding(Space.l)
        .frame(width: 300)
    }
}

// MARK: - Command palette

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
    @Environment(\.openSettings) private var openSettings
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
        .onChange(of: app.paletteScope) { _, _ in
            query = ""
            selectedID = filteredItems.first?.id
        }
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
        .accessibilityValue(isSelected ? "Highlighted" : "")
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
        var list = app.telemetry.models.map { model in
            PaletteItem(
                id: "model:\(model.id)", section: .models,
                title: model.alias,
                subtitle: model.alias == model.id ? nil : model.id,
                symbol: model.loaded ? "circle.fill" : "circle",
                keywords: "model \(model.loaded ? "loaded" : "not loaded")",
                action: { app.selectModel(model.id) }
            )
        }
        guard app.paletteScope == .all else { return list }

        list.append(PaletteItem(id: "act:switchModel", section: .commands, title: "Switch Model…",
                                subtitle: "⇧⌘M", symbol: "cube", keywords: "select model",
                                action: { app.openPalette(scope: .models) }))
        for destination in Destination.allCases {
            list.append(PaletteItem(
                id: "act:\(destination.rawValue)", section: .commands, title: destination.title,
                subtitle: "⌘\(destination.shortcut.character)", symbol: destination.symbol,
                keywords: destination.purpose, action: { app.open(destination) }
            ))
        }

        if app.phase.isRunning, let model = app.selectedModel,
           !model.isLoading, !app.telemetry.busyModels.contains(model.id) {
            let action = model.loaded ? "Unload" : "Load"
            list.append(PaletteItem(
                id: "act:toggleLoad", section: .commands, title: "\(action) Selected Model",
                subtitle: model.alias, symbol: model.loaded ? "arrow.up.circle" : "arrow.down.circle",
                keywords: "model memory", action: {
                    if model.loaded { app.unload(model.id) } else { app.load(model.id) }
                }
            ))
        }

        for tab in ConnectClientTab.allCases {
            list.append(PaletteItem(
                id: "client:\(tab.rawValue)", section: .commands, title: "Open \(tab.label)",
                symbol: Destination.connect.symbol, keywords: "\(tab.rawValue) connect harness mcp",
                action: {
                    app.connect.selectedTab = tab
                    app.open(.connect)
                }
            ))
        }

        list.append(PaletteItem(id: "act:omlx", section: .commands, title: "Open oMLX", subtitle: "⇧⌘O",
                                symbol: "arrow.up.forward.app", keywords: "web admin",
                                action: { app.openOMLX() }))
        if app.isLocalEndpoint {
            list.append(PaletteItem(id: "act:server", section: .commands, title: app.serverToggleTitle,
                                    symbol: "power", keywords: "start stop local server",
                                    action: { app.toggleServer() }))
            if app.phase.isRunning {
                list.append(PaletteItem(id: "act:restart", section: .commands, title: "Restart Server",
                                        symbol: "arrow.clockwise", keywords: "restart local oMLX",
                                        action: { app.requestRestart() }))
            }
        }
        list.append(PaletteItem(id: "act:settings", section: .commands, title: "Settings", subtitle: "⌘,",
                                symbol: "gearshape", keywords: "preferences host port key workspace",
                                action: { openSettings() }))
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

// MARK: - Settings

struct SettingsView: View {
    @Environment(AppModel.self) private var app
    @State private var hostDraft = "127.0.0.1"
    @State private var portDraft = 8000
    @State private var apiKeyDraft = ""
    @State private var initialAPIKey = ""
    @FocusState private var focusedField: Field?

    private enum Field { case host, port, apiKey, project, repo }

    var body: some View {
        @Bindable var settings = app.settings
        VStack(alignment: .leading, spacing: Space.m) {
            VStack(alignment: .leading, spacing: Space.s) {
                Text("oMLX Connection").sectionLabelStyle()
                settingRow("Host") { pathField("Host", text: $hostDraft, field: .host) }
                settingRow("Port") {
                    TextField("Port", value: $portDraft, format: .number.grouping(.never))
                        .focused($focusedField, equals: .port)
                        .modifier(SettingsFieldStyle())
                }
                settingRow("API Key (Keychain)") {
                    SecureField("API Key", text: $apiKeyDraft)
                        .focused($focusedField, equals: .apiKey)
                        .modifier(SettingsFieldStyle())
                }
                Hairline()
                HStack(spacing: Space.s) {
                    Spacer()
                    Button("Open oMLX") { app.openOMLX() }
                        .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                    Button("Apply & Reconnect", action: commitConnection)
                        .buttonStyle(AlloyPrimaryButtonStyle(compact: true))
                }
            }
            .padding(Space.m)
            .elevatedCard(radius: Radius.card)

            VStack(alignment: .leading, spacing: Space.s) {
                Text("Harnesses & Workspace").sectionLabelStyle()
                settingRow("Default Terminal") {
                    Picker("Default Terminal", selection: $settings.terminal) {
                        ForEach(TerminalApp.allCases) { terminal in Text(terminal.label).tag(terminal) }
                    }
                    .labelsHidden()
                }
                settingRow("Default Project Directory") {
                    pathField("Default Project Directory", text: $settings.projectDirectory, field: .project)
                }
                settingRow("Alloy Bridge Path") {
                    pathField("Alloy Bridge Path", text: $settings.repoPath, field: .repo)
                }
                Hairline()
                HStack {
                    Text("Auto-sync local harnesses").font(.callout)
                    Spacer()
                    Toggle("Auto-sync local harnesses", isOn: $settings.autoSyncHarnesses)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                .help("Refresh the model catalog for connected local harnesses when it changes in oMLX.")
            }
            .padding(Space.m)
            .elevatedCard(radius: Radius.card)
        }
        .padding(Space.l)
        .frame(width: 560)
        .background(Palette.surface)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AccessibilityID.settingsRoot)
        .onAppear {
            hostDraft = app.settings.host
            portDraft = app.settings.port
            initialAPIKey = app.settings.apiKey ?? ""
            apiKeyDraft = initialAPIKey
            DispatchQueue.main.async { focusedField = nil }
        }
    }

    private func settingRow<Control: View>(_ title: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: Space.s) {
            Text(title)
                .font(.callout)
                .frame(width: 164, alignment: .leading)
                .accessibilityHidden(true)
            control()
                .accessibilityLabel(title)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func pathField(_ title: String, text: Binding<String>, field: Field) -> some View {
        TextField(title, text: text)
            .focused($focusedField, equals: field)
            .modifier(SettingsFieldStyle())
    }

    private func commitConnection() {
        let trimmedHost = hostDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        hostDraft = trimmedHost.isEmpty ? "127.0.0.1" : trimmedHost
        portDraft = StudioSettings.clampPort(portDraft)
        app.settings.host = hostDraft
        app.settings.port = portDraft
        if apiKeyDraft != initialAPIKey {
            app.settings.apiKey = apiKeyDraft.isEmpty ? nil : apiKeyDraft
            initialAPIKey = apiKeyDraft
        }
        app.applyConnectionSettings()
    }
}

private struct SettingsFieldStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(Typo.monoSmall)
            .textFieldStyle(.plain)
            .padding(.horizontal, Space.s)
            .padding(.vertical, 5)
            .insetCodeWell(fallbackRadius: Radius.control)
    }
}
