import AppKit
import SwiftUI

/// Spacing scale. Screen padding: horizontal `xl`, top `l`; section gap `xl`; row padding `s`.
nonisolated enum Space {
    static let xxs: CGFloat = 2
    static let xs: CGFloat = 4
    static let s: CGFloat = 8
    static let m: CGFloat = 12
    static let l: CGFloat = 16
    static let xl: CGFloat = 24
    static let xxl: CGFloat = 32
}

/// Corner radii. Pills, badges and status use `Capsule()`.
nonisolated enum Radius {
    static let token: CGFloat = 4
    static let control: CGFloat = 8
    static let field: CGFloat = 10
    static let card: CGFloat = 12
    static let panel: CGFloat = 14
    static let bar: CGFloat = 18
}

/// Helper for adaptive Light / Dark hex colors (verified >=4.5:1 contrast).
private func adaptiveColor(light: UInt32, dark: UInt32, lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1) -> Color {
    Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let hex = isDark ? dark : light
        let alpha = isDark ? darkAlpha : lightAlpha
        let r = CGFloat((hex >> 16) & 0xFF) / 255.0
        let g = CGFloat((hex >> 8) & 0xFF) / 255.0
        let b = CGFloat(hex & 0xFF) / 255.0
        return NSColor(srgbRed: r, green: g, blue: b, alpha: alpha)
    })
}

/// Machined Copper & Silicon semantic palette (see docs/DESIGN.md).
enum Palette {
    /// Signature Alloy Copper — brand mark, primary CTA, active rail, hero halo.
    static let accent = adaptiveColor(light: 0xB8522A, dark: 0xF3A47C)
    /// Ink drawn on top of filled `Palette.accent` buttons (high-contrast white in Light, deep espresso in Dark).
    static let onAccent = adaptiveColor(light: 0xFFFFFF, dark: 0x1F120B)

    /// Dedicated hardware & inference telemetry accents.
    static let compute = adaptiveColor(light: 0x007A74, dark: 0x5EEAD4)   // Unified RAM weights, decode/prefill
    static let thinking = adaptiveColor(light: 0x6849A0, dark: 0xB6A3F4)  // PLE SSD offload, DFlash2, reasoning
    static let live = adaptiveColor(light: 0x13794B, dark: 0x5EE39A)      // Loaded/ready, verified checks, KV cache
    static let offload = adaptiveColor(light: 0xB45309, dark: 0xF5B952)   // Tight fit, warnings

    /// Adaptive ink hierarchy.
    static let text = adaptiveColor(light: 0x1C1F24, dark: 0xF1F1F0)
    static let text2 = adaptiveColor(light: 0x525C64, dark: 0xA9B4C0)
    static let text3 = adaptiveColor(light: 0x717C86, dark: 0x7D8793)

    /// Adaptive surface elevation stack (Warm Aluminum Light / Deep Graphite Dark).
    static let hairline = adaptiveColor(light: 0x1C1F24, dark: 0xFFFFFF, lightAlpha: 0.12, darkAlpha: 0.11)
    static let surface = adaptiveColor(light: 0xF6F5F2, dark: 0x14161A)
    static let sidebarTint = adaptiveColor(light: 0xEFEEEA, dark: 0x101216)
    static let raised = adaptiveColor(light: 0xFFFFFF, dark: 0x1D2027)
    static let cardFill = adaptiveColor(light: 0xFFFFFF, dark: 0x1D2027)
    static let cardElevated = adaptiveColor(light: 0xF9FAFB, dark: 0x242831)
    static let codeSurface = adaptiveColor(light: 0xEEF1F5, dark: 0x0D0F13)
    static let hoverFill = adaptiveColor(light: 0x1C1F24, dark: 0xFFFFFF, lightAlpha: 0.055, darkAlpha: 0.065)
    static let fill = adaptiveColor(light: 0x1C1F24, dark: 0xFFFFFF, lightAlpha: 0.065, darkAlpha: 0.08)
    static let textBackground = adaptiveColor(light: 0xFFFFFF, dark: 0x111318)

    enum Syntax {
        static let keyword = adaptiveColor(light: 0x6D28D9, dark: 0xC4B5FD)
        static let string = adaptiveColor(light: 0x0F766E, dark: 0x5EEAD4)
        static let number = adaptiveColor(light: 0xB8522A, dark: 0xF3A47C)
        static let type = adaptiveColor(light: 0x0369A1, dark: 0x7DD3FC)
        static let comment = adaptiveColor(light: 0x64748B, dark: 0x7C8798)
    }

    enum Status {
        static let ok = Palette.live
        static let warn = Palette.offload
        static let bad = adaptiveColor(light: 0xB42318, dark: 0xFF8A95)
        static let busy = Palette.compute
        static let bench = Palette.thinking
        static let idle = Palette.text2
    }

    enum Series {
        static let decode = Palette.compute
        static let prefill = Palette.accent
        static let cache = Palette.live
    }

    enum Tok {
        static let role = Palette.accent
        static let think = Palette.thinking
        static let tool = Palette.offload
        static let media = Palette.compute
        static let eos = Status.bad
        static let other = Palette.text2

        static func color(for category: String?) -> Color {
            switch category {
            case "role": role
            case "think": think
            case "tool": tool
            case "media": media
            case "eos": eos
            default: other
            }
        }
    }
}

/// Typography roles. Every metric style uses `.monospacedDigit()` for rock-steady telemetry.
enum Typo {
    static let sectionLabel = Font.system(size: 10.5, weight: .semibold)
    static let displayTitle = Font.system(size: 26, weight: .semibold)
    static let hero = Font.system(size: 32, weight: .semibold, design: .rounded).monospacedDigit()
    static let heroUnit = Font.callout
    static let inlineMetric = Font.body.monospacedDigit()
    static let mono = Font.system(.callout, design: .monospaced)
    static let monoSmall = Font.system(.footnote, design: .monospaced)
    static let monoCaption = Font.system(.caption, design: .monospaced)
    static let tokenChip = Font.system(size: 11, design: .monospaced)
    static let badge = Font.system(size: 10.5, weight: .medium, design: .monospaced)
    static let kbdCap = Font.system(size: 10, weight: .semibold, design: .monospaced)
}

extension View {
    /// Uppercase, tracked, muted label used above sections.
    func sectionLabelStyle() -> some View {
        font(Typo.sectionLabel)
            .textCase(.uppercase)
            .tracking(0.8)
            .foregroundStyle(Palette.text2)
    }

    /// Standard screen content insets.
    func screenPadding() -> some View {
        padding(.horizontal, Space.xl).padding(.top, Space.l).padding(.bottom, Space.xl)
    }
}

/// Reads accessibility contrast so hairlines and badge fills strengthen when "Increase contrast" is on.
struct ContrastAware {
    let increased: Bool
    var hairlineOpacity: Double { increased ? 1.0 : 0.7 }
    var badgeFill: Double { increased ? 0.24 : 0.14 }
}

private struct ContrastKey: EnvironmentKey {
    static let defaultValue = ContrastAware(increased: false)
}

extension EnvironmentValues {
    var contrastAware: ContrastAware {
        get { self[ContrastKey.self] }
        set { self[ContrastKey.self] = newValue }
    }
}

/// Injects `contrastAware` derived from `colorSchemeContrast` once at the root.
struct ContrastAwareRoot: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast
    func body(content: Content) -> some View {
        content.environment(\.contrastAware, ContrastAware(increased: contrast == .increased))
    }
}
