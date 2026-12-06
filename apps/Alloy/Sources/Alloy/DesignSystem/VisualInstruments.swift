import AppKit
import Charts
import SwiftUI

// MARK: - Alloy Signature Copper Primary Button Style

/// Signature Alloy Copper filled CTA (white text in Light Mode, deep `#1F120B` ink in Dark Mode).
struct AlloyPrimaryButtonStyle: ButtonStyle {
    var compact: Bool = false
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let cornerRadius: CGFloat = compact ? 6 : Radius.control
        configuration.label
            .font(compact ? .caption.weight(.semibold) : .callout.weight(.semibold))
            .foregroundStyle(isEnabled ? Palette.onAccent : Palette.text2)
            .padding(.horizontal, compact ? 10 : 14)
            .padding(.vertical, compact ? 5 : 6.5)
            .background(
                isEnabled
                    ? Palette.accent.opacity(configuration.isPressed ? 0.84 : (hovered ? 0.92 : 1.0))
                    : Palette.fill,
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Color.white.opacity(isEnabled ? 0.16 : 0.0), lineWidth: 0.5)
            )
            .scaleEffect(configuration.isPressed ? 0.985 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
            .onHover { hovered = $0 }
    }
}

/// Secondary machined button matching `AlloyPrimaryButtonStyle` height & crispness.
struct AlloySecondaryButtonStyle: ButtonStyle {
    var compact: Bool = false
    var tint: Color? = nil
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let cornerRadius: CGFloat = compact ? 6 : Radius.control
        configuration.label
            .font(compact ? .caption.weight(.medium) : .callout.weight(.medium))
            .foregroundStyle(isEnabled ? (tint ?? Palette.text) : Palette.text3)
            .padding(.horizontal, compact ? 9 : 12)
            .padding(.vertical, compact ? 5 : 6.5)
            .background(
                hovered && isEnabled ? Palette.cardElevated : Palette.fill,
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder((tint ?? Palette.hairline).opacity(tint != nil ? 0.38 : 0.85), lineWidth: 0.75)
            )
            .scaleEffect(configuration.isPressed ? 0.985 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
            .onHover { hovered = $0 }
    }
}

// MARK: - EmblemBadge (Clean Monochrome Squircle)

struct EmblemBadge: View {
    var symbol: String? = nil
    var monogram: String? = nil
    var tint: Color = Palette.text2
    var size: CGFloat = 34
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let corner = size * 0.26
        let shape = RoundedRectangle(cornerRadius: corner, style: .continuous)
        ZStack {
            shape.fill(Palette.fill)
            shape.strokeBorder(Palette.hairline, lineWidth: 0.75)

            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: size * 0.43, weight: .medium))
                    .foregroundStyle(Palette.text2)
            } else if let monogram {
                Text(monogram)
                    .font(.system(size: size * 0.30, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Palette.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

// MARK: - Apple Silicon Unified Memory Ring Gauge (Hero 104pt + Sidebar Footer 26pt)

nonisolated struct MemoryRingMath: Equatable, Sendable {
    let totalUsedBytes: Int64
    let otherArcBytes: Int64
    let primaryFraction: Double
    let otherFraction: Double
    let signedRemainingBytes: Int64

    var isOverLimit: Bool { signedRemainingBytes < 0 }

    static func compute(
        primaryBytes: Int64,
        otherBytes: Int64,
        serverUsedBytes: Int64?,
        limitBytes: Int64,
        isLoaded: Bool
    ) -> MemoryRingMath {
        let cap = max(Double(limitBytes), 1)
        let primary = max(Int64(0), primaryBytes)
        let other = max(Int64(0), otherBytes)
        let totalUsed: Int64
        let effectiveOther: Int64
        if isLoaded {
            totalUsed = max(serverUsedBytes ?? (primary + other), primary + other)
            effectiveOther = max(other, totalUsed - primary)
        } else {
            // Projected total if this unloaded model is loaded alongside currently loaded models.
            totalUsed = primary + other
            effectiveOther = other
        }
        let primaryFrac = min(1.0, Double(primary) / cap)
        let otherFrac = min(max(0.0, 1.0 - primaryFrac), Double(effectiveOther) / cap)
        return MemoryRingMath(
            totalUsedBytes: totalUsed,
            otherArcBytes: effectiveOther,
            primaryFraction: primaryFrac,
            otherFraction: otherFrac,
            signedRemainingBytes: limitBytes - totalUsed
        )
    }
}

struct MemoryRingGauge: View {
    let primaryBytes: Int64
    var otherBytes: Int64 = 0
    var totalBudgetUsedBytes: Int64? = nil
    var isLoaded: Bool = true
    let limitBytes: Int64
    var size: CGFloat = 104
    var lineWidth: CGFloat = 9
    var primaryTint: Color = Palette.compute
    var showCenterText: Bool = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let calc = MemoryRingMath.compute(
            primaryBytes: primaryBytes,
            otherBytes: otherBytes,
            serverUsedBytes: totalBudgetUsedBytes,
            limitBytes: limitBytes,
            isLoaded: isLoaded
        )
        let ringTint = (calc.isOverLimit || (calc.primaryFraction + calc.otherFraction) > 0.90) ? Palette.offload : primaryTint
        let statusLine: String = {
            if calc.signedRemainingBytes < 0 {
                return "Over \(Fmt.gibString(-calc.signedRemainingBytes, decimals: 1))"
            }
            return isLoaded
                ? "\(Fmt.gibString(calc.signedRemainingBytes, decimals: 1)) free"
                : "\(Fmt.gibString(calc.signedRemainingBytes, decimals: 1)) left"
        }()

        ZStack {
            Circle()
                .stroke(Palette.fill, lineWidth: lineWidth)

            if calc.otherFraction > 0.005 {
                Circle()
                    .trim(from: calc.primaryFraction, to: min(1.0, calc.primaryFraction + calc.otherFraction))
                    .stroke(Palette.text2.opacity(0.45), style: StrokeStyle(lineWidth: lineWidth, lineCap: .butt))
                    .rotationEffect(.degrees(-90))
            }

            Circle()
                .trim(from: 0, to: max(primaryBytes > 0 ? 0.02 : 0, calc.primaryFraction))
                .stroke(
                    ringTint,
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))
                .animation(reduceMotion ? nil : .snappy(duration: 0.4), value: primaryBytes)

            if showCenterText {
                VStack(spacing: 1) {
                    Text(Fmt.gibString(calc.totalUsedBytes, decimals: 1))
                        .font(.system(size: size * 0.24, weight: .semibold, design: .rounded).monospacedDigit())
                        .foregroundStyle(Palette.text)
                        .contentTransition(.numericText())
                    Text("of \(Fmt.gibString(limitBytes, decimals: 0)) GiB cap")
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced).monospacedDigit())
                        .foregroundStyle(Palette.text2)
                    Text(statusLine)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(calc.isOverLimit ? Palette.offload : Palette.text2)
                        .contentTransition(.numericText())
                }
            }
        }
        .frame(width: size, height: size)
        .accessibilityElement()
        .accessibilityLabel(isLoaded ? "Loaded models memory budget" : "Estimated memory budget after loading")
        .accessibilityValue("\(Fmt.gibString(calc.totalUsedBytes)) of \(Fmt.gibString(limitBytes, decimals: 0)) gibibytes, \(statusLine)")
    }
}

// MARK: - Checkpoint Split Bar (Separates RAM Estimate vs PLE SSD Offload Clearly)

struct CheckpointSplitBar: View {
    let ramBytes: Int64
    let ssdBytes: Int64
    let isPLEOffload: Bool

    var body: some View {
        let total = max(Double(ramBytes + ssdBytes), 1)
        let ramFrac = min(1.0, max(0.0, Double(ramBytes) / total))

        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Checkpoint footprint")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Palette.text2)
                Spacer()
                Text("\(Fmt.bytes(ramBytes + ssdBytes)) total")
                    .font(Typo.monoCaption.monospacedDigit())
                    .foregroundStyle(Palette.text)
            }

            GeometryReader { geo in
                HStack(spacing: 2) {
                    Capsule()
                        .fill(Palette.compute)
                        .frame(width: max(4, geo.size.width * ramFrac - (ssdBytes > 0 ? 1 : 0)))
                    if ssdBytes > 0 {
                        Capsule()
                            .fill(Palette.text3.opacity(0.45))
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            .frame(height: 5)
            .padding(2)
            .background(Palette.codeSurface, in: Capsule())

            HStack(spacing: Space.m) {
                legendDot(color: Palette.compute, text: "\(Fmt.bytes(ramBytes)) RAM est.")
                if ssdBytes > 0 && isPLEOffload {
                    legendDot(color: Palette.text3.opacity(0.65), text: "\(Fmt.bytes(ssdBytes)) SSD via PLE")
                }
                Spacer()
            }
        }
    }

    private func legendDot(color: Color, text: String) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text)
                .font(Typo.monoCaption.monospacedDigit())
                .foregroundStyle(Palette.text2)
        }
    }
}

// MARK: - Recessed Instrument Metric Tile

struct InstrumentTile: View {
    let label: String
    let value: String
    var unit: String? = nil
    var tint: Color = Palette.text
    var isPlaceholder: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(Palette.text2)
                .lineLimit(1)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value)
                    .font(.system(size: 21, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(isPlaceholder ? Palette.text3 : tint)
                    .contentTransition(.numericText())
                    .lineLimit(1)
                if let unit, !isPlaceholder {
                    Text(unit)
                        .font(Typo.monoCaption)
                        .foregroundStyle(Palette.text2)
                        .lineLimit(1)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Live Telemetry Sparkline with Ghost Baseline

struct LiveTelemetrySparkline: View {
    let points: [Double]
    var tint: Color = Palette.compute
    var isStale: Bool = false
    var height: CGFloat = 34

    var body: some View {
        let valid = points.filter { $0.isFinite && $0 > 0 }
        ZStack {
            if valid.count >= 2 {
                Chart {
                    ForEach(Array(valid.enumerated()), id: \.offset) { idx, val in
                        AreaMark(
                            x: .value("t", idx),
                            y: .value("tok/s", val)
                        )
                        .interpolationMethod(.catmullRom)
                        .foregroundStyle(
                            LinearGradient(
                                colors: [tint.opacity(isStale ? 0.12 : 0.28), tint.opacity(0.0)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        LineMark(
                            x: .value("t", idx),
                            y: .value("tok/s", val)
                        )
                        .interpolationMethod(.catmullRom)
                        .lineStyle(StrokeStyle(lineWidth: 1.8, lineCap: .round))
                        .foregroundStyle(tint.opacity(isStale ? 0.45 : 1.0))
                    }
                    if let lastVal = valid.last, !isStale {
                        PointMark(
                            x: .value("t", valid.count - 1),
                            y: .value("tok/s", lastVal)
                        )
                        .symbolSize(26)
                        .foregroundStyle(tint)
                    }
                }
                .chartXAxis(.hidden)
                .chartYAxis(.hidden)
                .chartLegend(.hidden)
            } else {
                // Sleek ghost instrument trace when awaiting tokens
                HStack(spacing: Space.s) {
                    GeometryReader { geo in
                        Path { p in
                            let mid = geo.size.height * 0.55
                            p.move(to: CGPoint(x: 0, y: mid))
                            p.addLine(to: CGPoint(x: geo.size.width, y: mid))
                        }
                        .stroke(Palette.hairline, style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                    }
                    Text("Idle trace")
                        .font(Typo.monoCaption)
                        .foregroundStyle(Palette.text3)
                        .fixedSize()
                }
            }
        }
        .frame(height: height)
    }
}

// MARK: - Tactile Sliding Segmented Control (Replaces Stock 2016 AppKit Blue Pickers)

struct TactileSegmentedControl<T: Hashable>: View {
    @Binding var selection: T
    let options: [(value: T, label: String)]
    var tint: Color = Palette.text
    var isDisabled: (T) -> Bool = { _ in false }
    var helpText: (T) -> String? = { _ in nil }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @Namespace private var slideNS

    init(
        selection: Binding<T>,
        options: [(value: T, label: String)],
        tint: Color = Palette.text,
        isDisabled: @escaping (T) -> Bool = { _ in false },
        helpText: @escaping (T) -> String? = { _ in nil }
    ) {
        self._selection = selection
        self.options = options
        self.tint = tint
        self.isDisabled = isDisabled
        self.helpText = helpText
    }

    init(
        options: [T],
        selection: Binding<T>,
        tint: Color = Palette.text,
        isDisabled: @escaping (T) -> Bool = { _ in false },
        helpText: @escaping (T) -> String? = { _ in nil },
        label: (T) -> String
    ) {
        self._selection = selection
        self.options = options.map { (value: $0, label: label($0)) }
        self.tint = tint
        self.isDisabled = isDisabled
        self.helpText = helpText
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.value) { opt in
                let active = selection == opt.value
                let disabled = isDisabled(opt.value)
                Button {
                    guard !disabled else { return }
                    if reduceMotion { selection = opt.value }
                    else { withAnimation(.snappy(duration: 0.18)) { selection = opt.value } }
                } label: {
                    Text(opt.label)
                        .font(.caption.weight(active ? .semibold : .medium))
                        .foregroundStyle(active ? Palette.text : (disabled ? Palette.text3.opacity(0.55) : Palette.text2))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background {
                            if active {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(Palette.segmentThumb)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .strokeBorder(Palette.hairline, lineWidth: 0.75)
                                    )
                                    .shadow(color: Color.black.opacity(scheme == .dark ? 0.20 : 0.06), radius: 2, y: 1)
                                    .matchedGeometryEffect(id: "active-seg", in: slideNS)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(disabled)
                .help(helpText(opt.value) ?? "")
            }
        }
        .padding(3)
        .insetCodeWell(fallbackRadius: Radius.control)
        .fixedSize()
    }
}

// MARK: - Pure-Swift Multi-Language Syntax Highlighter (Python, Swift, Rust, TS, JSON, TOML, Bash)

nonisolated enum SyntaxHighlighter {
    struct Span: Equatable, Sendable {
        enum Kind: Equatable, Sendable { case plain, keyword, string, number, type, comment }
        let range: Range<String.Index>
        let kind: Kind
    }

    private static let keywords: Set<String> = [
        "def", "class", "return", "if", "elif", "else", "for", "while", "in", "not", "and", "or",
        "import", "from", "as", "with", "try", "except", "finally", "raise", "yield", "async", "await",
        "None", "True", "False", "lambda", "pass", "break", "continue",
        "func", "struct", "enum", "protocol", "extension", "let", "var", "guard", "switch", "case",
        "default", "public", "private", "internal", "static", "final", "nonisolated", "actor", "some",
        "fn", "pub", "mut", "impl", "trait", "use", "mod", "match", "where", "const", "function",
        "export", "interface", "type", "new", "true", "false", "null", "self", "Self"
    ]

    static func tokenize(_ code: String, language: String) -> [Span] {
        let lang = language.lowercased()
        let isHashComment = ["python", "py", "bash", "sh", "zsh", "shell", "toml", "yaml", "yml"].contains(lang)
        var spans: [Span] = []
        var idx = code.startIndex

        while idx < code.endIndex {
            let ch = code[idx]

            // Line comments (# or //)
            if (isHashComment && ch == "#") || (ch == "/" && code.index(after: idx) < code.endIndex && code[code.index(after: idx)] == "/") {
                let start = idx
                while idx < code.endIndex && code[idx] != "\n" { idx = code.index(after: idx) }
                spans.append(Span(range: start..<idx, kind: .comment))
                continue
            }

            // Strings ("..." or '...')
            if ch == "\"" || ch == "'" {
                let quote = ch
                let start = idx
                idx = code.index(after: idx)
                while idx < code.endIndex {
                    if code[idx] == "\\" {
                        idx = code.index(after: idx)
                        if idx < code.endIndex { idx = code.index(after: idx) }
                        continue
                    }
                    if code[idx] == quote || code[idx] == "\n" {
                        if code[idx] == quote { idx = code.index(after: idx) }
                        break
                    }
                    idx = code.index(after: idx)
                }
                // JSON keys ("key":) highlighted as type/key cyan
                var kind: Span.Kind = .string
                if lang == "json" {
                    var look = idx
                    while look < code.endIndex && code[look] == " " { look = code.index(after: look) }
                    if look < code.endIndex && code[look] == ":" { kind = .type }
                }
                spans.append(Span(range: start..<idx, kind: kind))
                continue
            }

            // Numbers
            if ch.isNumber {
                let start = idx
                while idx < code.endIndex && (code[idx].isNumber || code[idx] == "." || code[idx] == "_") {
                    idx = code.index(after: idx)
                }
                spans.append(Span(range: start..<idx, kind: .number))
                continue
            }

            // Identifiers / Keywords / Capitalized Types
            if ch.isLetter || ch == "_" {
                let start = idx
                while idx < code.endIndex && (code[idx].isLetter || code[idx].isNumber || code[idx] == "_") {
                    idx = code.index(after: idx)
                }
                let word = String(code[start..<idx])
                if keywords.contains(word) {
                    spans.append(Span(range: start..<idx, kind: .keyword))
                } else if let first = word.first, first.isUppercase, word.count > 1 {
                    spans.append(Span(range: start..<idx, kind: .type))
                } else {
                    spans.append(Span(range: start..<idx, kind: .plain))
                }
                continue
            }

            let start = idx
            idx = code.index(after: idx)
            spans.append(Span(range: start..<idx, kind: .plain))
        }
        return spans
    }

    @MainActor
    static func highlight(_ code: String, language: String) -> AttributedString {
        var out = AttributedString(code)
        for span in tokenize(code, language: language) where span.kind != .plain {
            guard let lower = AttributedString.Index(span.range.lowerBound, within: out),
                  let upper = AttributedString.Index(span.range.upperBound, within: out) else { continue }
            let color: Color = switch span.kind {
            case .keyword: Palette.Syntax.keyword
            case .string: Palette.Syntax.string
            case .number: Palette.Syntax.number
            case .type: Palette.Syntax.type
            case .comment: Palette.Syntax.comment
            case .plain: Palette.text
            }
            out[lower..<upper].foregroundColor = color
        }
        return out
    }
}

struct SyntaxCodeBlock: View {
    let code: String
    let language: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.isEmpty ? "code" : language)
                    .font(Typo.monoCaption.weight(.semibold))
                    .foregroundStyle(Palette.text2)
                Spacer()
                CopyButton(value: code)
            }
            .padding(.horizontal, Space.m)
            .padding(.vertical, 6)
            Hairline()
            ScrollView(.horizontal, showsIndicators: true) {
                Text(SyntaxHighlighter.highlight(code, language: language))
                    .font(Typo.monoSmall)
                    .textSelection(.enabled)
                    .padding(Space.m)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .insetCodeWell(fallbackRadius: Radius.field)
    }
}

// MARK: - Model Family & Quant Helpers

nonisolated enum ModelMetadataBadge {
    static func family(for id: String) -> String? {
        let low = id.lowercased()
        if low.contains("qwen4") || low.contains("qwen-4") { return "Qwen4" }
        if low.contains("qwen3.5") || low.contains("qwen3_5") { return "Qwen3.5" }
        if low.contains("qwen3") { return "Qwen3" }
        if low.contains("inkling") { return "Inkling" }
        if low.contains("llama") { return "Llama" }
        if low.contains("deepseek") { return "DeepSeek" }
        return nil
    }

    static func quant(for id: String) -> String {
        let low = id.lowercased()
        if low.contains("oq8") { return "oQ8" }
        if low.contains("oq6e") { return "oQ6e" }
        if low.contains("oq5e") { return "oQ5e" }
        if low.contains("oq4e") { return "oQ4e" }
        if low.contains("oq3e") { return "oQ3e" }
        if low.contains("8bit") || low.contains("8-bit") { return "8-bit" }
        if low.contains("6bit") || low.contains("6-bit") { return "6-bit" }
        if low.contains("5bit") || low.contains("5-bit") { return "5-bit" }
        if low.contains("4bit") || low.contains("4-bit") { return "4-bit" }
        return "MLX"
    }
}

// MARK: - Harness Visual Identity

enum HarnessIdentity {
    static func info(for tab: ConnectClientTab) -> (monogram: String, symbol: String, subtitle: String, tint: Color) {
        switch tab {
        case .t3: ("T3", "square.stack.3d.up.fill", "via Pi", Palette.thinking)
        case .pi: ("π", "terminal.fill", "CLI harness", Palette.compute)
        case .codex: ("CX", "chevron.left.forwardslash.chevron.right", "Responses API", Palette.live)
        case .opencode: ("OC", "curlybraces", "OpenAI API", Palette.accent)
        case .claude: ("CC", "sparkles", "Messages API", Palette.offload)
        }
    }
}
