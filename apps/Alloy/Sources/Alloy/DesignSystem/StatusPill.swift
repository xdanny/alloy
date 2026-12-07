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

/// Shared status header for the toolbar popover and menu bar.
struct ServerStatusHeader: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: Space.s) {
                StatusDot(phase: app.phase)
                Text(app.phase.label).font(.callout.weight(.semibold))
                Spacer()
                Text(app.settings.hostPort)
                    .font(Typo.monoCaption)
                    .foregroundStyle(Palette.text2)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if case .failed(let message, _) = app.phase {
                Text(message).font(.caption).foregroundStyle(Palette.text2)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

struct StatusPillButton: View {
    @Environment(AppModel.self) private var app
    @State private var showPopover = false

    var body: some View {
        Button {
            showPopover.toggle()
        } label: {
            HStack(spacing: 6) {
                StatusDot(phase: app.phase)
                Text(app.phase.label)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Palette.text2)
            }
            .padding(.horizontal, 6)
        }
        .accessibilityLabel("Server status: \(app.phase.label)")
        .help("oMLX status and controls")
        .popover(isPresented: $showPopover, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: Space.m) {
                ServerStatusHeader()

                if app.isLocalEndpoint {
                    HStack(spacing: Space.s) {
                        if app.phase.isRunning {
                            Button("Restart") { perform { app.requestRestart() } }
                                .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                        }
                        Button(app.serverToggleTitle) { perform { app.toggleServer() } }
                            .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                    }
                }

                Hairline()

                Button("Open oMLX") { perform { app.openOMLX() } }
                Button("Copy OpenAI Base URL") { perform { app.copyOpenAIBase() } }
                SettingsLink { Text("Settings (⌘,)") }
                    .simultaneousGesture(TapGesture().onEnded { showPopover = false })
            }
            .buttonStyle(.borderless)
            .frame(width: 248, alignment: .leading)
            .padding(Space.l)
            .background(Palette.cardFill)
        }
    }

    private func perform(_ action: () -> Void) {
        showPopover = false
        action()
    }
}
