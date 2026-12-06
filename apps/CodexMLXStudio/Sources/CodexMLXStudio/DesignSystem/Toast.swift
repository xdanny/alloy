import SwiftUI

/// A transient message shown as a glass capsule at the bottom of the window, with an optional action.
struct ToastMessage: Identifiable, Equatable {
    enum Kind { case info, success, warning, error }
    let id = UUID()
    var kind: Kind
    var text: String
    var actionTitle: String?
    var action: (@MainActor () -> Void)?
    var duration: Duration

    static func == (lhs: ToastMessage, rhs: ToastMessage) -> Bool { lhs.id == rhs.id }
}

@Observable
final class ToastCenter {
    private(set) var current: ToastMessage?
    private var dismissTask: Task<Void, Never>?

    func show(_ text: String, kind: ToastMessage.Kind = .info, actionTitle: String? = nil,
              duration: Duration = .seconds(4), action: (@MainActor () -> Void)? = nil) {
        let message = ToastMessage(kind: kind, text: text, actionTitle: actionTitle, action: action, duration: duration)
        withAnimation(.snappy) { current = message }
        dismissTask?.cancel()
        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.dismiss(id: message.id)
        }
    }

    func dismiss(id: UUID? = nil) {
        guard id == nil || current?.id == id else { return }
        withAnimation(.snappy) { current = nil }
    }
}

struct ToastOverlay: View {
    @Bindable var center: ToastCenter
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack {
            Spacer()
            if let toast = center.current {
                HStack(spacing: Space.s) {
                    Image(systemName: symbol(toast.kind)).foregroundStyle(color(toast.kind))
                    Text(toast.text).font(.callout).lineLimit(2)
                    if let title = toast.actionTitle, let action = toast.action {
                        Button(title) {
                            action()
                            center.dismiss(id: toast.id)
                        }
                        .buttonStyle(.borderless)
                        .fontWeight(.semibold)
                    }
                    Button {
                        center.dismiss(id: toast.id)
                    } label: {
                        Image(systemName: "xmark").font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(Palette.text2)
                    .accessibilityLabel("Dismiss")
                }
                .padding(.horizontal, Space.l)
                .padding(.vertical, Space.s + 2)
                .chromeGlass(Capsule(), tint: toast.kind == .error ? Palette.Status.bad.opacity(0.25) : nil)
                .padding(.bottom, 84)
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                .id(toast.id)
            }
        }
        .frame(maxWidth: .infinity)
        .allowsHitTesting(center.current != nil)
    }

    private func symbol(_ kind: ToastMessage.Kind) -> String {
        switch kind {
        case .info: "info.circle.fill"
        case .success: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.octagon.fill"
        }
    }

    private func color(_ kind: ToastMessage.Kind) -> Color {
        switch kind {
        case .info: Palette.accent
        case .success: Palette.Status.ok
        case .warning: Palette.Status.warn
        case .error: Palette.Status.bad
        }
    }
}
