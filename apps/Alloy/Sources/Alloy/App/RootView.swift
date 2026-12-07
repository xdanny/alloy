import AppKit
import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    var body: some View {
        @Bindable var app = app
        NavigationSplitView(columnVisibility: $columnVisibility) {
            Sidebar()
                .navigationSplitViewColumnWidth(min: 236, ideal: 248, max: 280)
        } detail: {
            DetailView()
                .navigationTitle(app.destination.title)
                .navigationSubtitle((app.settings.host == "127.0.0.1" && app.settings.port == 8000) ? "" : app.settings.hostPort)
                .toolbar { MainToolbar() }
        }
        .frame(minWidth: 940, minHeight: 640)
        .overlay { ToastOverlay(center: app.toasts) }
        .overlay {
            if app.showPalette {
                CommandPalette()
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier(AccessibilityID.commandPaletteOverlay)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.98)))
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.18), value: app.showPalette)
        .alert(item: $app.confirmation) { c in
            Alert(title: Text(c.title), message: Text(c.message),
                  primaryButton: c.destructive ? .destructive(Text(c.actionTitle), action: c.action) : .default(Text(c.actionTitle), action: c.action),
                  secondaryButton: .cancel())
        }
        .sheet(isPresented: $app.showTemplateInspector) {
            TemplateInspectorSheet().environment(app)
        }
        .onAppear {
            app.windowVisible = true
            if app.selectedModelID == nil {
                app.selectedModelID = app.telemetry.loadedModels.first?.id ?? app.telemetry.defaultModelID ?? app.telemetry.models.first?.id
            }
        }
        .onChange(of: app.telemetry.models) { _, models in
            if app.selectedModelID == nil, let first = models.first(where: \.loaded) ?? models.first(where: \.isDefault) ?? models.first {
                app.selectedModelID = first.id
            }
        }
        .onDisappear { app.windowVisible = false }
        .onChange(of: scenePhase) { _, phase in app.windowVisible = phase != .background }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didHideNotification)) { _ in app.windowVisible = false }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didUnhideNotification)) { _ in app.windowVisible = true }
    }
}

private struct Sidebar: View {
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoveredID: String?

    var body: some View {
        let t = app.telemetry
        let selectedID = app.effectiveSelectedModelID
        let guardBytes = t.guardBytes > 0 ? t.guardBytes : SystemSampler.metalCap
        let loadedSum = t.loadedModels.reduce(Int64(0)) { $0 + $1.estimatedRamBytes }
        let footerMemory = max(t.modelMemory, loadedSum)

        VStack(spacing: 0) {
            VStack(spacing: 2) {
                ForEach(Destination.allCases) { navRow($0) }
            }
            .padding(.horizontal, Space.s)
            .padding(.top, Space.s)
            .padding(.bottom, Space.m)

            Hairline().padding(.horizontal, Space.m)

            HStack(spacing: Space.s) {
                Text("Models").sectionLabelStyle()
                Spacer()
                Text("\(t.loadedModels.count) of \(t.models.count) loaded")
                    .font(Typo.monoCaption.monospacedDigit())
                    .foregroundStyle(Palette.text2)
            }
            .padding(.leading, Space.s + 10)
            .padding(.trailing, Space.s + 4)
            .padding(.top, Space.m)
            .padding(.bottom, Space.xs)

            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(t.models) { m in
                        sidebarModelRow(m, isSelected: selectedID == m.id)
                    }
                }
                .padding(.horizontal, Space.s)
            }

            Spacer(minLength: Space.s)
            Hairline()

            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("oMLX RAM")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Palette.text2)
                    Spacer()
                    Text("\(Fmt.gibString(footerMemory, decimals: 1)) / \(Fmt.gibString(guardBytes, decimals: 0)) GiB")
                        .font(Typo.monoCaption.monospacedDigit())
                        .foregroundStyle(Palette.text)
                        .contentTransition(.numericText())
                }
                .help("oMLX model memory vs \(Fmt.gibString(guardBytes, decimals: 0)) GiB server cap (excludes macOS & other apps)")
                GeometryReader { geo in
                    let frac = min(1.0, max(0.0, Double(footerMemory) / max(Double(guardBytes), 1)))
                    ZStack(alignment: .leading) {
                        Capsule().fill(Palette.fill)
                        Capsule()
                            .fill(frac > 0.90 ? Palette.offload : Palette.compute)
                            .frame(width: footerMemory > 0 ? max(4, geo.size.width * frac) : 0)
                    }
                }
                .frame(height: 4)
            }
            .padding(.horizontal, Space.m + 4)
            .padding(.vertical, 10)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(AccessibilityID.sidebarMemoryFooter)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AccessibilityID.sidebarRoot)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hoveredID)
        .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: app.destination)
    }

    private func sidebarModelRow(_ model: ModelEntry, isSelected: Bool) -> some View {
        let busy = app.telemetry.busyModels.contains(model.id) || model.isLoading
        let unavailable = busy || !app.phase.isRunning
        let action = model.loaded ? "Unload" : "Load"
        let toggleLoad = {
            if model.loaded {
                app.unload(model.id)
            } else {
                app.selectModel(model.id)
                app.load(model.id)
            }
        }

        return HStack(spacing: 6) {
            Button {
                app.selectModel(model.id)
            } label: {
                HStack(spacing: 8) {
                    Circle()
                        .fill(model.loaded ? Palette.live : Palette.text3)
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.alias)
                            .font(.callout.weight(isSelected ? .semibold : .medium))
                            .foregroundStyle(Palette.text)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(model.isDefault ? "\(model.displaySize) · Default" : model.displaySize)
                            .font(Typo.monoCaption.monospacedDigit())
                            .foregroundStyle(Palette.text2)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(AccessibilityID.sidebarModelRow(model.id))
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .help(model.id)

            Button(action: toggleLoad) {
                Group {
                    if busy {
                        ProgressView().controlSize(.mini)
                    } else {
                        Text(action).font(.caption.weight(.medium))
                    }
                }
                .frame(width: 52, height: 22)
                .background(Palette.fill, in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(busy ? "Changing load state for \(model.alias)" : "\(action) \(model.alias)")
            .accessibilityIdentifier(AccessibilityID.sidebarModelAction(model.id))
            .disabled(unavailable)
        }
        .padding(.horizontal, 8)
        .background(
            isSelected ? Palette.fill : (hoveredID == model.id ? Palette.hoverFill : Color.clear),
            in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
        )
        .onHover { hoveredID = $0 ? model.id : (hoveredID == model.id ? nil : hoveredID) }
        .contextMenu {
            Button("\(action) Model", action: toggleLoad)
                .disabled(unavailable)
            Button("Open in Chat") {
                app.selectModel(model.id)
                app.open(.playground)
            }
            Button("Open in Connect") {
                app.selectModel(model.id)
                app.open(.connect)
            }
            if !model.isDefault {
                Button("Set as Server Default") { app.setDefault(model.id) }
                    .disabled(!app.phase.isRunning)
            }
            if !model.modelPath.isEmpty {
                Button("Reveal in Finder") { app.revealInFinder(model.modelPath) }
            }
        }
    }

    private func navRow(_ dest: Destination) -> some View {
        let active = app.destination == dest
        let hoverKey = "__nav_\(dest.rawValue)"
        let hovered = hoveredID == hoverKey
        return Button {
            app.open(dest)
        } label: {
            HStack(spacing: 9) {
                Image(systemName: dest.symbol)
                    .font(.callout.weight(active ? .semibold : .regular))
                    .foregroundStyle(active ? Palette.text : Palette.text2)
                    .frame(width: 16, alignment: .center)
                Text(dest.title)
                    .font(.callout.weight(active ? .semibold : .medium))
                    .foregroundStyle(active ? Palette.text : Palette.text2)
                Spacer()
                Text("⌘" + String(dest.shortcut.character))
                    .font(Typo.kbdCap)
                    .foregroundStyle(Palette.text3)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                active ? Palette.fill : (hovered ? Palette.hoverFill : Color.clear),
                in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(AccessibilityID.sidebarNav(dest.rawValue))
        .onHover { hoveredID = $0 ? hoverKey : (hoveredID == hoverKey ? nil : hoveredID) }
    }
}

private struct DetailView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            CompanionBanner()
            Group {
                switch app.destination {
                case .connect: ConnectView()
                case .playground: PlaygroundView()
                }
            }
            .id(app.destination)
            .transition(.opacity)
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.14), value: app.destination)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.surface)
    }
}

private struct CompanionBanner: View {
    @Environment(AppModel.self) private var app
    @State private var configuringKey = false

    var body: some View {
        if app.telemetry.isAuth401 {
            panel("oMLX requires an API key", symbol: "lock.shield") {
                if app.canEnableLoopbackAdminAuth {
                    Button(configuringKey ? "Configuring Local Key…" : "Configure Local Key & Restart") {
                        configuringKey = true
                        Task {
                            defer { configuringKey = false }
                            await app.enableLoopbackAdminAuthAndRestart()
                        }
                    }
                    .buttonStyle(AlloyPrimaryButtonStyle(compact: true))
                    .disabled(configuringKey)
                } else {
                    SettingsLink { Text("Open Settings (⌘,)") }
                        .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                }
            }
        } else if !app.phase.isRunning && !app.phase.isStarting {
            panel("oMLX server is not running", symbol: "power") {
                Button("Start Local oMLX") { app.startServer() }
                    .buttonStyle(AlloyPrimaryButtonStyle(compact: true))
                    .disabled(!app.isLocalEndpoint)
                Button("Open oMLX") { app.openOMLX() }
                    .buttonStyle(AlloySecondaryButtonStyle(compact: true))
            }
        } else if let failed = activeLoadError {
            let model = failed.model
            let error = failed.error
            if ModelEntry.loadErrorRequiresTrustRemoteCode(error) {
                let files = ModelEntry.pythonFiles(in: model.modelPath).prefix(6).joined(separator: ", ")
                panel("Loading \(model.alias) requires trust_remote_code", symbol: "exclamationmark.shield",
                      detail: files.isEmpty ? nil : files) {
                    if !model.modelPath.isEmpty {
                        Button("Reveal in Finder") { app.revealInFinder(model.modelPath) }
                            .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                    }
                    Button("Enable Trust Remote Code & Load") {
                        app.confirmation = PendingConfirmation(
                            title: "Enable Trust Remote Code for \(model.alias)?",
                            message: "oMLX can execute Python from this model. Continue only if you trust its source.",
                            actionTitle: "Trust & Load",
                            destructive: false
                        ) {
                            app.trustRemoteCodeAndLoad(model.id)
                        }
                    }
                    .buttonStyle(AlloyPrimaryButtonStyle(compact: true))
                    .disabled(app.telemetry.busyModels.contains(model.id) || !app.phase.isRunning)
                }
            } else {
                panel("Couldn’t load \(model.alias)", symbol: "exclamationmark.triangle", detail: error) {
                    Button {
                        app.telemetry.loadErrors[model.id] = nil
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss load error")
                }
            }
        }
    }

    private var activeLoadError: (model: ModelEntry, error: String)? {
        if let selected = app.selectedModel, let error = app.telemetry.loadErrors[selected.id] {
            return (selected, error)
        }
        for model in app.telemetry.models {
            if let error = app.telemetry.loadErrors[model.id] {
                return (model, error)
            }
        }
        return nil
    }

    private func panel<Actions: View>(
        _ title: String, symbol: String, detail: String? = nil, @ViewBuilder actions: () -> Actions
    ) -> some View {
        HStack(spacing: Space.s) {
            Image(systemName: symbol).foregroundStyle(Palette.text2)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.callout.weight(.semibold))
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(Palette.text2)
                        .lineLimit(2)
                        .help(detail)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: Space.s, content: actions)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(Space.m)
        .elevatedCard(radius: Radius.card)
        .padding(.horizontal, Space.l)
        .padding(.top, Space.s)
    }
}

private struct MainToolbar: ToolbarContent {
    @Environment(AppModel.self) private var app

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                app.openPalette()
            } label: {
                Image(systemName: "magnifyingglass")
            }
            .accessibilityLabel("Command Palette")
            .help("Command Palette (⌘K)")
            Button {
                app.openOMLX()
            } label: {
                Label("Open oMLX", systemImage: "arrow.up.forward.app")
            }
            .labelStyle(.titleAndIcon)
            .help("Open oMLX app or web admin")
            .accessibilityIdentifier(AccessibilityID.toolbarOpenOMLX)
            StatusPillButton()
                .accessibilityIdentifier(AccessibilityID.toolbarStatusPill)
        }
    }
}
