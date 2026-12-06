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
            } else {
                showPopover.toggle()
            }
        } label: {
            HStack(spacing: 6) {
                StatusDot(phase: phase)
                ZStack(alignment: .leading) {
                    Text("Starting")
                        .font(.callout.weight(.medium))
                        .hidden()
                    Text(compactLabel(phase))
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Palette.text2)
            }
            .padding(.horizontal, 6)
        }
        .help(help(phase))
        .accessibilityLabel("Server status: \(phase.label)")
        .popover(isPresented: $showPopover, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: Space.m) {
                MiniTelemetry().environment(app)

                Hairline()

                // Hardware-proportional Memory Limit row (no profile clobbering!)
                HStack(spacing: Space.s) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Memory Limit")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Palette.text2)
                        Text(app.settings.memoryLimitDisplayLabel)
                            .font(Typo.monoCaption.monospacedDigit())
                            .foregroundStyle(Palette.text)
                    }
                    Spacer()
                    Button("Change…") {
                        showPopover = false
                        customGuard = app.settings.customGuardGB.map { String(format: "%g", $0) } ?? ""
                        showCustomGuard = true
                    }
                    .buttonStyle(AlloySecondaryButtonStyle(compact: true))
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
        .alert("Memory Limit", isPresented: $showCustomGuard) {
            TextField("GB, e.g. \(Int(app.settings.autoMemoryGuardGB))", text: $customGuard)
            Button("Apply") {
                if let value = Double(customGuard.trimmingCharacters(in: .whitespaces)), value >= 8 {
                    app.settings.customGuardGB = value
                    if phase.isRunning { app.requestRestart(guardGB: value) } else { app.startServer(guardGB: value) }
                }
            }
            Button("Use Auto (\(Int(app.settings.autoMemoryGuardGB)) GB)") {
                app.settings.customGuardGB = nil
                let autoVal = app.settings.autoMemoryGuardGB
                if phase.isRunning { app.requestRestart(guardGB: autoVal) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Passed directly to omlx serve as --memory-guard-gb. Your per-model settings are preserved.")
        }
    }

    /// Fixed-length single-word labels so the toolbar pill never shifts width across state changes.
    private func compactLabel(_ phase: ServerPhase) -> String {
        switch phase {
        case .stopped: "Offline"
        case .starting: "Starting"
        case .ready(idle: true), .external: "Ready"
        case .ready(idle: false): "Active"
        case .loadingModel: "Loading"
        case .benchmarking: "Bench"
        case .degraded: "Warning"
        case .failed: "Failed"
        }
    }

    private func help(_ phase: ServerPhase) -> String {
        switch phase {
        case .failed(let m, _): "Failed — click to open Diagnostics.\n\(m)"
        case .external(let pid): "Healthy server not started by Alloy (pid \(pid)) — click for controls"
        case .stopped: "oMLX offline — click to start or set memory limit"
        case .starting: "Starting oMLX — click to inspect or cancel"
        default: "Server status: \(phase.label) — click for live telemetry and controls"
        }
    }
}

/// One contextual server button (Start / Stop / Restart while starting) with memory limit menu.
struct ServerControlButton: View {
    @Environment(AppModel.self) private var app
    @Environment(\.openWindow) private var openWindow
    @State private var showCustomGuard = false
    @State private var customGuard = ""

    var body: some View {
        let phase = app.phase
        Menu {
            Section("Memory Limit") {
                Button {
                    app.settings.customGuardGB = nil
                    let autoVal = app.settings.autoMemoryGuardGB
                    if phase.isRunning { app.requestRestart(guardGB: autoVal) } else { app.startServer(guardGB: autoVal) }
                } label: {
                    if app.settings.customGuardGB == nil {
                        Label("Auto (\(Int(app.settings.autoMemoryGuardGB)) GB)", systemImage: "checkmark")
                    } else {
                        Text("Auto (\(Int(app.settings.autoMemoryGuardGB)) GB)")
                    }
                }
                Button("Custom limit…") {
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
                    .accessibilityLabel("Server power and memory limit")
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
        .alert("Memory Limit", isPresented: $showCustomGuard) {
            TextField("GB, e.g. \(Int(app.settings.autoMemoryGuardGB))", text: $customGuard)
            Button("Apply") {
                if let value = Double(customGuard.trimmingCharacters(in: .whitespaces)), value >= 8 {
                    app.settings.customGuardGB = value
                    if phase.isRunning { app.requestRestart(guardGB: value) } else { app.startServer(guardGB: value) }
                }
            }
            Button("Use Auto (\(Int(app.settings.autoMemoryGuardGB)) GB)") {
                app.settings.customGuardGB = nil
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Passed directly to omlx serve as --memory-guard-gb. Your per-model settings are preserved.")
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
        case .stopped, .failed: "Start oMLX directly (\(app.settings.memoryLimitDisplayLabel)) (⌥⌘S)"
        case .starting: "Cancel starting oMLX server (⌥⌘S)"
        default: "Stop oMLX (⌥⌘S) · menu for memory limit and restart (⇧⌘R)"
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
