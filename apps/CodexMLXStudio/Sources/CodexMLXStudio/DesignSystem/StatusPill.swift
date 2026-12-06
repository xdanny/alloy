import SwiftUI

/// Coloured state dot; pulses only while starting, never with Reduce Motion. External servers get a ring.
struct StatusDot: View {
    let phase: ServerPhase
    var size: CGFloat = 8
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        ZStack {
            if phase.isExternal {
                Circle().stroke(phase.color, lineWidth: 1.2).frame(width: size + 5, height: size + 5)
            }
            Circle()
                .fill(phase.color)
                .frame(width: size, height: size)
                .opacity(pulse ? 0.35 : 1)
        }
        .frame(width: size + 6, height: size + 6)
        .onAppear(perform: updatePulse)
        .onChange(of: phase.isStarting) { _, _ in updatePulse() }
        .accessibilityHidden(true)
    }

    private func updatePulse() {
        guard phase.isStarting, !reduceMotion else {
            withAnimation(.smooth(duration: 0.2)) { pulse = false }
            return
        }
        withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) { pulse = true }
    }
}

/// Unified toolbar server status & lifecycle control (merges Ready pill + power + profile menu).
struct StatusPillButton: View {
    @Environment(AppModel.self) private var app
    @State private var showPopover = false
    @State private var showCustomGuard = false
    @State private var customGuard = ""

    var body: some View {
        let phase = app.phase
        Button {
            if phase.isFailed {
                app.showDiagnostics = true
            } else if case .stopped = phase {
                app.startServer()
            } else {
                showPopover.toggle()
            }
        } label: {
            HStack(spacing: 6) {
                StatusDot(phase: phase)
                Text(buttonLabel(phase)).font(.callout.weight(.medium)).lineLimit(1)
                extras(phase)
                if phase.isRunning || phase.isStarting {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Palette.text2)
                }
            }
            .padding(.horizontal, 6)
        }
        .help(help(phase))
        .accessibilityLabel("Server status: \(phase.label)")
        .popover(isPresented: $showPopover, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: Space.m) {
                MiniTelemetry().environment(app)

                Hairline()

                // Startup Profile selector
                HStack(spacing: Space.s) {
                    Text("Profile")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Palette.text2)
                    Spacer()
                    Picker("Profile", selection: Binding(
                        get: { app.settings.serverProfile },
                        set: { p in
                            showPopover = false
                            if phase.isRunning { app.requestRestart(profile: p) } else { app.startServer(profile: p) }
                        }
                    )) {
                        ForEach(ServerProfile.allCases) { p in Text(p.menuTitle).tag(p) }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(maxWidth: 190, alignment: .trailing)
                }

                // Explicit named lifecycle controls
                HStack(spacing: Space.s) {
                    if phase.isRunning {
                        Button("Restart") {
                            showPopover = false
                            app.requestRestart()
                        }
                        .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                        Button("Stop…") {
                            showPopover = false
                            app.stopServer()
                        }
                        .buttonStyle(AlloySecondaryButtonStyle(compact: true, tint: Palette.Status.bad))
                    } else if phase.isStarting {
                        Button("Cancel Start") {
                            showPopover = false
                            app.stopServer()
                        }
                        .buttonStyle(AlloySecondaryButtonStyle(compact: true, tint: Palette.Status.bad))
                    } else {
                        Button("Start Server") {
                            showPopover = false
                            app.startServer()
                        }
                        .buttonStyle(AlloyPrimaryButtonStyle(compact: true))
                    }
                    Spacer()
                    Button("Custom Guard…") {
                        showPopover = false
                        customGuard = app.settings.customGuardGB.map { String(format: "%g", $0) } ?? ""
                        showCustomGuard = true
                    }
                    .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                }

                Hairline()

                HStack(spacing: Space.s) {
                    Button("Diagnostics…") {
                        showPopover = false
                        app.showDiagnostics = true
                    }
                    .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                    OpenLogWindowButton()
                        .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                    Spacer()
                    Button("Admin") {
                        showPopover = false
                        app.openAdminInBrowser()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .foregroundStyle(Palette.text2)
                }
            }
            .frame(width: 336)
            .padding(Space.l)
            .background(Palette.cardFill)
        }
        .alert("Custom memory guard", isPresented: $showCustomGuard) {
            TextField("GB, e.g. 40", text: $customGuard)
            Button("Apply") {
                let value = Double(customGuard.trimmingCharacters(in: .whitespaces))
                app.settings.customGuardGB = value
                if phase.isRunning { app.requestRestart(guardGB: value) } else { app.startServer(guardGB: value) }
            }
            Button("Use profile default") {
                app.settings.customGuardGB = nil
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Passed to serve.sh as OMLX_MEMORY_GUARD_GB. Applies on the next start or restart.")
        }
    }

    private func buttonLabel(_ phase: ServerPhase) -> String {
        if case .stopped = phase { return "Start Server" }
        return phase.label
    }

    @ViewBuilder
    private func extras(_ phase: ServerPhase) -> some View {
        switch phase {
        case .ready(idle: false):
            if let tps = app.telemetry.liveDecodeForPill {
                Text("\(Fmt.tps(tps)) tok/s")
                    .font(Typo.monoSmall.monospacedDigit())
                    .foregroundStyle(Palette.text2)
                    .contentTransition(.numericText())
            }
        case .starting(let since):
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                Text("\(Int(ctx.date.timeIntervalSince(since)))s")
                    .font(Typo.monoSmall.monospacedDigit())
                    .foregroundStyle(Palette.text2)
                    .contentTransition(.numericText())
            }
        case .loadingModel:
            ProgressView().controlSize(.mini)
        case .benchmarking:
            if let p = app.benchmark.progress {
                Text("\(p.current)/\(p.total)")
                    .font(Typo.monoSmall.monospacedDigit())
                    .foregroundStyle(Palette.text2)
                    .contentTransition(.numericText())
            }
        case .degraded:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Palette.Status.warn).font(.caption)
        case .failed(_, let code):
            if let code { Text("exit \(code)").font(Typo.monoSmall).foregroundStyle(Palette.Status.bad) }
        case .external:
            EmptyView()
        default:
            EmptyView()
        }
    }

    private func help(_ phase: ServerPhase) -> String {
        switch phase {
        case .failed(let m, _): "Failed — click to open the log.\n\(m)"
        case .external(let pid): "Healthy server not started by Studio (pid \(pid))"
        default: "Server status — click for live telemetry"
        }
    }
}

/// One contextual server button (Start / Stop / Restart while starting) with the profile menu.
struct ServerControlButton: View {
    @Environment(AppModel.self) private var app
    @Environment(\.openWindow) private var openWindow
    @State private var showCustomGuard = false
    @State private var customGuard = ""

    var body: some View {
        let phase = app.phase
        Menu {
            Section("Profile") {
                ForEach(ServerProfile.allCases) { p in
                    Button {
                        if phase.isRunning { app.requestRestart(profile: p) } else { app.startServer(profile: p) }
                    } label: {
                        if p == app.settings.serverProfile { Label(p.menuTitle, systemImage: "checkmark") } else { Text(p.menuTitle) }
                    }
                }
                Button("Custom guard…") {
                    customGuard = app.settings.customGuardGB.map { String(format: "%g", $0) } ?? ""
                    showCustomGuard = true
                }
            }
            if phase.isRunning || phase.isStarting {
                if phase.isRunning { Button("Restart server") { app.requestRestart() } }
                Button("Stop server…", role: .destructive) { app.stopServer() }
            }
            Divider()
            Button("Diagnostics & logs…") { app.showDiagnostics = true }
            Button("Open oMLX Admin in browser") { app.openAdminInBrowser() }
        } label: {
            if phase.isRunning {
                Image(systemName: "power")
                    .accessibilityLabel("Server power and profile")
            } else {
                Label(title(phase), systemImage: symbol(phase))
                    .labelStyle(.titleAndIcon)
            }
        } primaryAction: {
            switch phase {
            case .stopped, .failed: app.startServer()
            default: app.stopServer()
            }
        }
        .menuIndicator(.visible)
        .fixedSize()
        .help(helpText(phase))
        .alert("Custom memory guard", isPresented: $showCustomGuard) {
            TextField("GB, e.g. 40", text: $customGuard)
            Button("Apply") {
                let value = Double(customGuard.trimmingCharacters(in: .whitespaces))
                app.settings.customGuardGB = value
                if phase.isRunning { app.requestRestart(guardGB: value) } else { app.startServer(guardGB: value) }
            }
            Button("Use profile default") {
                app.settings.customGuardGB = nil
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Passed to serve.sh as OMLX_MEMORY_GUARD_GB. Applies on the next start or restart.")
        }
    }

    private func title(_ phase: ServerPhase) -> String {
        switch phase {
        case .stopped, .failed: "Start"
        case .starting: "Cancel"
        default: "Stop"
        }
    }

    private func symbol(_ phase: ServerPhase) -> String {
        switch phase {
        case .stopped, .failed: "play.fill"
        case .starting: "xmark"
        default: "power"
        }
    }

    private func helpText(_ phase: ServerPhase) -> String {
        switch phase {
        case .stopped, .failed: "Start oMLX with scripts/serve.sh \(app.settings.serverProfile.rawValue) (⌥⌘S)"
        case .starting: "Cancel starting oMLX server (⌥⌘S)"
        default: "Stop oMLX (⌥⌘S) · menu for profiles and restart (⇧⌘R)"
        }
    }
}

/// Compact telemetry block shared by the status-pill popover and the menu bar.
struct MiniTelemetry: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let t = app.telemetry
        VStack(alignment: .leading, spacing: Space.s) {
            HStack {
                StatusDot(phase: t.phase)
                Text(t.phase.label).font(.callout.weight(.semibold))
                if case .external(let pid) = t.phase {
                    Text("pid \(String(pid))").font(Typo.monoCaption).foregroundStyle(Palette.text2)
                }
                Spacer()
                if let up = t.stats?.uptimeSeconds {
                    Text(Fmt.uptime(up)).font(Typo.monoCaption.monospacedDigit()).foregroundStyle(Palette.text2)
                }
            }
            if let m = t.defaultModel {
                HStack(spacing: 4) {
                    Text(m.id).font(Typo.monoSmall).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    if let s = m.speculativeBadge { Badge(text: s, tint: Palette.text2) }
                    if m.pleSupported { Badge(text: m.pleSSD ? "PLE·SSD" : "PLE·RAM") }
                }
            }
            HStack(alignment: .center, spacing: Space.s) {
                Sparkline(points: t.decodeSeries.suffix(60), dimmed: t.decodeIsStale, height: 22)
                    .frame(width: 96)
                Text(t.decodeIsStale ? "—" : "\(Fmt.tps(t.decodeTPS)) tok/s")
                    .font(Typo.inlineMetric)
                    .contentTransition(.numericText())
                Spacer()
                Text("TTFT \(Fmt.duration(t.lastRequest?.ttft))")
                    .font(Typo.monoCaption.monospacedDigit())
                    .foregroundStyle(Palette.text2)
                    .contentTransition(.numericText())
            }
            HStack {
                MiniMemoryBar(used: t.modelMemory, cap: t.guardBytes)
                Text("swap \(Fmt.bytes(t.system.swapUsedBytes))")
                    .font(Typo.monoCaption)
                    .foregroundStyle(t.swapGrowing ? Palette.Status.bad : Palette.text2)
            }
        }
    }
}
