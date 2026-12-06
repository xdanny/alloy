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
                .navigationSubtitle("\(app.settings.hostPort) · \(app.currentProfileLabel)")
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
        .sheet(isPresented: $app.showDiagnostics) {
            DiagnosticsSheet().environment(app)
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
        case .serve: app.selectedModel?.alias ?? "Models"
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
        let selectedID = app.effectiveSelectedModelID
        let guardBytes = app.telemetry.guardBytes > 0 ? app.telemetry.guardBytes : SystemSampler.metalCap
        let physicalGB = Int((Double(ProcessInfo.processInfo.physicalMemory) / Fmt.gib).rounded())

        VStack(spacing: 0) {
            // 1. Alloy Brand Header
            HStack(spacing: 9) {
                EmblemBadge(symbol: "gauge.with.dots.needle.67percent", tint: Palette.accent, size: 24)
                VStack(alignment: .leading, spacing: 0) {
                    Text("Alloy")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(Palette.text)
                    Text("Apple Silicon · \(physicalGB) GB")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(Palette.text2)
                }
                Spacer()
            }
            .padding(.horizontal, Space.m + 4)
            .padding(.top, Space.m)
            .padding(.bottom, Space.m)

            // 2. Top 3 Canonical Destinations (⌘1–⌘3) — Single Alloy Copper active focus
            VStack(spacing: 2) {
                navRow(.serve, title: "Models", symbol: "cube", shortcut: "⌘1")
                navRow(.playground, title: "Chat", symbol: "text.bubble", shortcut: "⌘2")
                navRow(.connect, title: "Connect", symbol: "point.3.connected.trianglepath.dotted", shortcut: "⌘3")
            }
            .padding(.horizontal, Space.s)
            .padding(.bottom, Space.m)

            Hairline().padding(.horizontal, Space.m)

            // 3. Model Library Header
            HStack {
                Text("Library").sectionLabelStyle()
                Spacer()
                HStack(spacing: 4) {
                    if !app.telemetry.loadedModels.isEmpty {
                        Circle().fill(Palette.live).frame(width: 5.5, height: 5.5)
                    }
                    Text("\(app.telemetry.loadedModels.count)/\(app.telemetry.models.count)")
                        .font(Typo.monoCaption.monospacedDigit())
                        .foregroundStyle(Palette.text2)
                }
            }
            .padding(.horizontal, Space.s + 10)
            .padding(.top, Space.m)
            .padding(.bottom, Space.xs)

            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(app.telemetry.models) { m in
                        sidebarModelRow(m, isSelected: selectedID == m.id)
                    }

                    // ONE canonical Add Model action (⌘⇧A)
                    Button {
                        app.showModelBrowser = true
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "plus.circle")
                                .font(.callout)
                                .foregroundStyle(Palette.accent)
                                .frame(width: 16, alignment: .center)
                            Text("Discover models…")
                                .font(.callout.weight(.medium))
                                .foregroundStyle(Palette.text2)
                            Spacer()
                            Text("⇧⌘A")
                                .font(Typo.kbdCap)
                                .foregroundStyle(Palette.text3)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(
                            hoveredID == "__add__" ? Palette.hoverFill : Color.clear,
                            in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier(AccessibilityID.sidebarAddModel)
                    .onHover { hoveredID = $0 ? "__add__" : (hoveredID == "__add__" ? nil : hoveredID) }
                    .disabled(!app.phase.isRunning)
                }
                .padding(.horizontal, Space.s)
            }

            Spacer(minLength: Space.s)
            Hairline()

            // 4. OrbStack-inspired Pinned Unified Memory Footer Gauge
            HStack(spacing: Space.m) {
                MemoryRingGauge(
                    primaryBytes: app.telemetry.modelMemory,
                    limitBytes: guardBytes,
                    size: 28,
                    lineWidth: 3.5,
                    primaryTint: app.telemetry.modelMemory > 0 ? Palette.compute : Palette.text3,
                    showCenterText: false
                )
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(Fmt.gibString(app.telemetry.modelMemory, decimals: 1)) / \(Fmt.gibString(guardBytes, decimals: 0)) GiB")
                        .font(Typo.monoCaption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(Palette.text)
                        .contentTransition(.numericText())
                    Text("Model memory budget")
                        .font(.system(size: 10))
                        .foregroundStyle(Palette.text2)
                }
                Spacer()
            }
            .padding(.horizontal, Space.m + 2)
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
            if isSelected && app.destination != .serve {
                app.open(.serve)
            } else {
                app.selectModel(m.id, navigateToModels: app.destination == .serve)
            }
        } label: {
            HStack(spacing: 8) {
                // Linear-style left active rail when selected
                Capsule()
                    .fill(isSelected ? Palette.accent : Color.clear)
                    .frame(width: 2.5, height: 22)

                ZStack {
                    if busy {
                        ProgressView().controlSize(.mini).scaleEffect(0.72)
                    } else if m.loaded {
                        Circle()
                            .fill(Palette.live.opacity(0.24))
                            .frame(width: 13, height: 13)
                        Circle()
                            .fill(Palette.live)
                            .frame(width: 7, height: 7)
                    } else {
                        Circle()
                            .stroke(Palette.text3, lineWidth: 1.25)
                            .frame(width: 7, height: 7)
                    }
                }
                .frame(width: 14, height: 14, alignment: .center)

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
                            .foregroundStyle(m.loaded ? Palette.compute : Palette.text2)
                            .fixedSize()
                    }
                    HStack(spacing: 5) {
                        if let family {
                            Text(family)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(Palette.text2)
                        }
                        Text(quant)
                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(Palette.text2)
                        if m.isDefault {
                            HStack(spacing: 2) {
                                Image(systemName: "star.fill").font(.system(size: 7.5))
                                Text("Default").font(.system(size: 9.5, weight: .semibold))
                            }
                            .foregroundStyle(Palette.accent)
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
            .padding(.leading, 5)
            .padding(.trailing, 10)
            .padding(.vertical, 7)
            .background(
                isSelected
                    ? Color.primary.opacity(0.085)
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
                    .foregroundStyle(active ? Palette.accent : Palette.text2)
                    .frame(width: 16, alignment: .center)
                Text(title)
                    .font(.callout.weight(active ? .semibold : .medium))
                    .foregroundStyle(active ? Palette.text : Palette.text2)
                Spacer()
                if hovered || active {
                    Text(shortcut)
                        .font(Typo.kbdCap)
                        .foregroundStyle(active ? Palette.accent.opacity(0.85) : Palette.text3)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                active ? Palette.accent.opacity(0.14) : (hovered ? Palette.hoverFill : Color.clear),
                in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
            )
            .overlay {
                if active {
                    RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                        .strokeBorder(Palette.accent.opacity(0.28), lineWidth: 0.5)
                }
            }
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
            StatusPillButton()
                .accessibilityIdentifier(AccessibilityID.toolbarStatusPill)
            ServerControlButton()
                .accessibilityIdentifier(AccessibilityID.toolbarServerControl)
        }
    }
}
