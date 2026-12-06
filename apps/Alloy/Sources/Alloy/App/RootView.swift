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
                .navigationTitle(navigationTitle)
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
        .sheet(isPresented: $app.showModelBrowser) {
            HFModelBrowserSheet().environment(app)
        }
        .sheet(isPresented: $app.showModelSettings) {
            ModelSettingsSheet().environment(app)
        }
        .sheet(isPresented: $app.showTemplateInspector) {
            TemplateInspectorSheet().environment(app)
        }
        .sheet(isPresented: $app.showDiagnostics, onDismiss: { app.diagnosticsInitialTab = "speed" }) {
            DiagnosticsSheet(initialTab: app.diagnosticsInitialTab).environment(app)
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

    private var navigationTitle: String {
        switch app.destination {
        case .serve: "Models"
        case .playground: "Chat"
        case .connect: "Connect"
        }
    }
}

// MARK: - Branded Machined Sidebar (Alloy Mark + Top Destination Rail + Structured Model Library + Footer Ring)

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
            // 1. Top 3 Canonical Destinations (⌘1–⌘3) — starts immediately like native macOS / Linear / OrbStack
            VStack(spacing: 2) {
                navRow(.serve, title: "Models", symbol: "cube", shortcut: "⌘1")
                navRow(.playground, title: "Chat", symbol: "text.bubble", shortcut: "⌘2")
                navRow(.connect, title: "Connect", symbol: "point.3.connected.trianglepath.dotted", shortcut: "⌘3")
            }
            .padding(.horizontal, Space.s)
            .padding(.top, Space.s)
            .padding(.bottom, Space.m)

            Hairline().padding(.horizontal, Space.m)

            // 2. Model Library Header with pinned + Discover action (⇧⌘A)
            HStack(spacing: 6) {
                Text("Library").sectionLabelStyle()
                if !t.models.isEmpty {
                    Text("\(t.loadedModels.count) of \(t.models.count) loaded")
                        .font(Typo.monoCaption.monospacedDigit())
                        .foregroundStyle(Palette.text3)
                }
                Spacer()
                Button {
                    app.showModelBrowser = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(hoveredID == "__add__" ? Palette.text : Palette.text2)
                        .frame(width: 22, height: 22)
                        .background(
                            hoveredID == "__add__" ? Palette.hoverFill : Color.clear,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier(AccessibilityID.sidebarAddModel)
                .accessibilityLabel("Discover models")
                .onHover { hoveredID = $0 ? "__add__" : (hoveredID == "__add__" ? nil : hoveredID) }
                .disabled(!app.phase.isRunning)
                .help(app.phase.isRunning ? "Discover models on Hugging Face (⇧⌘A)" : "Start the server to discover models")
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

            // 3. Slim single-line memory bar footer (no competing circular ring)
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

    private func sidebarModelRow(_ m: ModelEntry, isSelected: Bool) -> some View {
        let busy = app.telemetry.busyModels.contains(m.id) || m.isLoading
        let hovered = hoveredID == m.id
        let family = ModelMetadataBadge.family(for: m.id)
        let quant = ModelMetadataBadge.quant(for: m.id)

        return Button {
            app.selectModel(m.id, navigateToModels: app.destination == .serve)
        } label: {
            HStack(spacing: 9) {
                ZStack {
                    if busy {
                        ProgressView().controlSize(.mini).scaleEffect(0.72)
                    } else if m.loaded {
                        Circle()
                            .fill(Palette.live)
                            .frame(width: 7, height: 7)
                    } else {
                        Circle()
                            .stroke(Palette.text3, lineWidth: 1.25)
                            .frame(width: 7, height: 7)
                    }
                }
                .frame(width: 16, height: 16, alignment: .center)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(m.alias)
                            .font(.callout.weight(isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? Palette.text : Palette.text.opacity(0.88))
                            .lineLimit(1)
                            .layoutPriority(1)
                        Spacer(minLength: 4)
                        Text(m.displaySize)
                            .font(Typo.monoCaption.monospacedDigit())
                            .foregroundStyle(m.loaded ? Palette.text : Palette.text2)
                            .fixedSize()
                    }
                    HStack(spacing: 5) {
                        if let family, !m.alias.localizedCaseInsensitiveContains(family) {
                            Text(family)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(Palette.text2)
                        }
                        Text(quant)
                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(Palette.text3)
                        if m.isDefault {
                            Text("· Default")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(Palette.text3)
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                isSelected
                    ? Palette.fill
                    : (hovered ? Palette.hoverFill : Color.clear),
                in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(AccessibilityID.sidebarModelRow(m.id))
        .onHover { hoveredID = $0 ? m.id : (hoveredID == m.id ? nil : hoveredID) }
        .contextMenu {
            Button("Show in Models") { app.selectModel(m.id, navigateToModels: true) }
            Button("Open in Chat") {
                app.selectModel(m.id, navigateToModels: false)
                app.open(.playground)
            }
            Button("Connect Client…") {
                app.selectModel(m.id, navigateToModels: false)
                app.open(.connect)
            }
            Divider()
            if m.loaded {
                Button("Unload Model", role: .destructive) { app.unload(m.id) }
            } else {
                Button("Load Model") { app.load(m.id) }
            }
            if !m.isDefault {
                Button("Set as Server Default") { app.setDefault(m.id) }
            }
            Button("Model Settings…") { app.openModelSettings(for: m.id) }
            if !m.modelPath.isEmpty {
                Divider()
                Button("Reveal in Finder") {
                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: m.modelPath)
                }
            }
            Divider()
            Button("Move to Trash…", role: .destructive) {
                app.requestDeleteModel(m)
            }
        }
    }

    private func navRow(_ dest: Destination, title: String, symbol: String, shortcut: String) -> some View {
        let active = app.destination == dest
        let hoverKey = "__nav_\(dest.rawValue)"
        let hovered = hoveredID == hoverKey
        return Button {
            app.open(dest)
        } label: {
            HStack(spacing: 9) {
                Image(systemName: symbol)
                    .font(.callout.weight(active ? .semibold : .regular))
                    .foregroundStyle(active ? Palette.text : Palette.text2)
                    .frame(width: 16, alignment: .center)
                Text(title)
                    .font(.callout.weight(active ? .semibold : .medium))
                    .foregroundStyle(active ? Palette.text : Palette.text2)
                Spacer()
                if hovered || active {
                    Text(shortcut)
                        .font(Typo.kbdCap)
                        .foregroundStyle(Palette.text3)
                }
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

struct MiniMemoryBar: View {
    let used: Int64
    let cap: Int64
    var label: String? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let label {
                HStack(alignment: .firstTextBaseline) {
                    Text(label)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Palette.text2)
                    Spacer()
                    Text("\(Fmt.gibString(used)) of \(Fmt.gibString(cap, decimals: 0)) GiB")
                        .font(Typo.monoCaption.monospacedDigit())
                        .foregroundStyle(Palette.text)
                        .contentTransition(.numericText())
                }
            }
            GeometryReader { geo in
                let frac = cap > 0 ? min(1, Double(used) / Double(cap)) : 0
                ZStack(alignment: .leading) {
                    Capsule().fill(Palette.fill)
                    Capsule().fill(frac > 0.9 ? Palette.offload : Palette.compute)
                        .frame(width: max(3, geo.size.width * frac))
                        .animation(reduceMotion ? nil : .snappy(duration: 0.35), value: used)
                }
            }
            .frame(height: 5)
            if label == nil {
                Text("\(Fmt.gibString(used)) / \(Fmt.gibString(cap, decimals: 0)) GiB")
                    .font(Typo.monoCaption.monospacedDigit())
                    .foregroundStyle(Palette.text2)
                    .contentTransition(.numericText())
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement()
        .accessibilityLabel(label ?? "Model memory")
        .accessibilityValue("\(Fmt.gibString(used)) of \(Fmt.gibString(cap, decimals: 0)) gibibytes")
    }
}

// MARK: - Detail Routing (3 Destinations with Smooth Crossfade & Synced Title)

private struct DetailView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            switch app.destination {
            case .serve: ServeView()
            case .playground: PlaygroundView()
            case .connect: ConnectView()
            }
        }
        .id(app.destination)
        .transition(.opacity)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.14), value: app.destination)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.surface)
    }
}

// MARK: - Native macOS 27.2 Toolbar (Grouped related controls for Liquid Glass merge)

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
            StatusPillButton()
                .accessibilityIdentifier(AccessibilityID.toolbarStatusPill)
        }
    }
}
