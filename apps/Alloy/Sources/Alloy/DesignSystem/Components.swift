import AppKit
import Charts
import SwiftUI

// MARK: - Badge

/// High-contrast mono capsule (≥4.5:1 text legibility in both Light and Dark mode).
struct Badge: View {
    let text: String
    var tint: Color = .secondary
    var help: String?
    @Environment(\.contrastAware) private var contrast
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let isNeutral = (tint == .secondary || tint == Palette.text2)
        HStack(spacing: 4) {
            if !isNeutral {
                Circle().fill(tint).frame(width: 5.5, height: 5.5)
            }
            Text(text)
                .font(Typo.badge)
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(isNeutral ? Palette.text2 : Palette.text)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(
            isNeutral
                ? Palette.fill
                : tint.opacity(scheme == .dark ? (contrast.increased ? 0.28 : 0.18) : (contrast.increased ? 0.20 : 0.12)),
            in: Capsule()
        )
        .overlay(
            Capsule().strokeBorder(
                isNeutral ? Palette.hairline.opacity(0.35) : tint.opacity(contrast.increased ? 0.55 : 0.28),
                lineWidth: 0.5
            )
        )
        .help(help ?? text)
        .accessibilityLabel(help ?? text)
    }
}

// MARK: - Hairline

struct Hairline: View {
    var vertical = false
    @Environment(\.contrastAware) private var contrast

    var body: some View {
        Rectangle()
            .fill(Palette.hairline.opacity(contrast.increased ? 1 : 0.9))
            .frame(width: vertical ? 0.5 : nil, height: vertical ? nil : 0.5)
            .accessibilityHidden(true)
    }
}

// MARK: - SectionHeader

struct SectionHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: Trailing

    init(_ title: String, @ViewBuilder trailing: () -> Trailing = { EmptyView() }) {
        self.title = title
        self.trailing = trailing()
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.s) {
            Text(title).sectionLabelStyle()
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: Space.s)
            trailing
        }
    }
}

// MARK: - KeyValueRow

struct KeyValueRow: View {
    let key: String
    let value: String
    var mono = false
    var copyable = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.m) {
            Text(key)
                .font(.callout)
                .foregroundStyle(Palette.text2)
                .frame(width: 128, alignment: .leading)
            Text(value)
                .font(mono ? Typo.monoSmall : .callout)
                .textSelection(.enabled)
                .lineLimit(3)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            if copyable { CopyButton(value: value) }
        }
        .padding(.vertical, Space.xxs)
    }
}

// MARK: - CopyButton

struct CopyButton: View {
    let value: String
    var label: String?
    var bordered: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var copied = false

    var body: some View {
        let button = Button {
            Clipboard.copy(value)
            if reduceMotion { copied = true } else { withAnimation(.smooth(duration: 0.2)) { copied = true } }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.5))
                if reduceMotion { copied = false } else { withAnimation(.smooth(duration: 0.2)) { copied = false } }
            }
        } label: {
            if let label {
                Label(copied ? "Copied" : label, systemImage: copied ? "checkmark" : "doc.on.doc")
                    .contentTransition(.symbolEffect(.replace))
            } else {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 14, height: 14)
            }
        }
        .help(copied ? "Copied" : "Copy \(value.count > 60 ? String(value.prefix(60)) + "…" : value)")
        .accessibilityLabel(label ?? "Copy")

        if bordered {
            button.buttonStyle(.bordered)
        } else {
            button.buttonStyle(.borderless)
                .foregroundStyle(copied ? Palette.Status.ok : Palette.text2)
        }
    }
}

enum Clipboard {
    static func copy(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }
}

// MARK: - EmptyState

struct EmptyState<Actions: View>: View {
    let symbol: String
    let title: String
    var message: String?
    @ViewBuilder var actions: Actions

    init(symbol: String, title: String, message: String? = nil, @ViewBuilder actions: () -> Actions = { EmptyView() }) {
        self.symbol = symbol
        self.title = title
        self.message = message
        self.actions = actions()
    }

    var body: some View {
        VStack(spacing: Space.m) {
            Image(systemName: symbol)
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(Palette.text3)
                .accessibilityHidden(true)
            Text(title).font(.title3.weight(.semibold))
            if let message {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(Palette.text2)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }
            HStack(spacing: Space.s) { actions }
                .padding(.top, Space.xs)
        }
        .padding(Space.xxl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Sparkline

nonisolated struct SparkPoint: Identifiable, Sendable, Equatable {
    let id: Int
    let date: Date
    let value: Double
}

/// Axis-free Swift Charts sparkline: LineMark + 12 % AreaMark, hover rule with value and time.
struct Sparkline: View {
    let points: [SparkPoint]
    var tint: Color = Palette.Series.decode
    var dimmed = false
    var unit = "tok/s"
    var height: CGFloat = 28
    @State private var hover: SparkPoint?

    var body: some View {
        let maxValue = max(points.map(\.value).max() ?? 1, 1)
        Chart {
            ForEach(points) { p in
                AreaMark(x: .value("t", p.date), y: .value("v", p.value))
                    .foregroundStyle(tint.opacity(0.12))
                    .interpolationMethod(.monotone)
                LineMark(x: .value("t", p.date), y: .value("v", p.value))
                    .foregroundStyle(tint)
                    .lineStyle(StrokeStyle(lineWidth: 1.4, lineCap: .round))
                    .interpolationMethod(.monotone)
            }
            if let hover {
                RuleMark(x: .value("t", hover.date))
                    .foregroundStyle(Palette.text3)
                    .lineStyle(StrokeStyle(lineWidth: 0.5))
                    .annotation(position: .top, alignment: .center, spacing: 2) {
                        Text("\(Fmt.tps(hover.value)) \(unit) · \(Fmt.shortTime(hover.date))")
                            .font(Typo.monoCaption)
                            .padding(.horizontal, 4)
                            .background(.background, in: RoundedRectangle(cornerRadius: 3))
                    }
            }
        }
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartYScale(domain: 0...(maxValue * 1.15))
        .chartLegend(.hidden)
        .chartOverlay { proxy in
            GeometryReader { _ in
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            if let date: Date = proxy.value(atX: location.x) {
                                hover = points.min(by: { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) })
                            }
                        case .ended:
                            hover = nil
                        }
                    }
            }
        }
        .opacity(dimmed ? 0.45 : 1)
        .frame(height: height)
        .accessibilityElement()
        .accessibilityLabel("Sparkline")
        .accessibilityValue(points.last.map { "\(Fmt.tps($0.value)) \(unit)" } ?? "no data")
    }
}

// MARK: - FlowLayout

/// Wrapping layout for token chips and preset chips.
struct FlowLayout: Layout {
    var spacing: CGFloat = 4
    var lineSpacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, lineHeight: CGFloat = 0, maxX: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                y += lineHeight + lineSpacing
                x = 0
                lineHeight = 0
            }
            x += size.width + spacing
            maxX = max(maxX, x - spacing)
            lineHeight = max(lineHeight, size.height)
        }
        return CGSize(width: proposal.width ?? maxX, height: y + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, lineHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                y += lineHeight + lineSpacing
                x = bounds.minX
                lineHeight = 0
            }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}

// MARK: - Inline status line

/// One line of status with a leading symbol, coloured by state but always paired with text.
struct StatusLine: View {
    enum Kind { case ok, warn, bad, info, busy }
    let kind: Kind
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
            Group {
                switch kind {
                case .ok: Image(systemName: "checkmark.circle.fill").foregroundStyle(Palette.Status.ok)
                case .warn: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Palette.Status.warn)
                case .bad: Image(systemName: "xmark.octagon.fill").foregroundStyle(Palette.Status.bad)
                case .info: Image(systemName: "info.circle").foregroundStyle(Palette.text2)
                case .busy: ProgressView().controlSize(.mini)
                }
            }
            .font(.caption)
            Text(text)
                .font(.callout)
                .foregroundStyle(kind == .bad ? Palette.Status.bad : Palette.text2)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Banner (tinted fill, never glass)

struct Banner<Content: View>: View {
    var tint: Color = Palette.Status.warn
    var symbol = "exclamationmark.triangle.fill"
    @ViewBuilder var content: Content

    var body: some View {
        HStack(alignment: .top, spacing: Space.s) {
            Image(systemName: symbol).foregroundStyle(tint)
            content
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(Space.m)
        .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: Radius.field, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Radius.field, style: .continuous).stroke(tint.opacity(0.25), lineWidth: 0.5))
    }
}

// MARK: - Toggle chip

struct ToggleChip: View {
    let title: String
    @Binding var isOn: Bool
    var disabled = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    var body: some View {
        Button {
            if reduceMotion { isOn.toggle() }
            else { withAnimation(.snappy(duration: 0.16)) { isOn.toggle() } }
        } label: {
            Text(title)
                .font(Typo.monoSmall)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .foregroundStyle(isOn ? Palette.onAccent : Palette.text)
                .background(isOn ? Palette.accent : (hovered ? Palette.hoverFill : Palette.fill), in: Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .disabled(disabled)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

// MARK: - Metric cell (used in result cards / compare)

struct MetricCell: View {
    let label: String
    let value: String
    var unit: String?
    var delta: String?
    var deltaPositiveIsGood = true

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            Text(label).sectionLabelStyle()
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value).font(Typo.hero).contentTransition(.numericText())
                if let unit { Text(unit).font(Typo.heroUnit).foregroundStyle(Palette.text2) }
            }
            if let delta {
                let positive = delta.hasPrefix("+")
                let good = positive == deltaPositiveIsGood
                Text("\(positive ? "▲" : "▼") \(delta)")
                    .font(Typo.monoCaption)
                    .foregroundStyle(good ? Palette.Status.ok : Palette.Status.bad)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
