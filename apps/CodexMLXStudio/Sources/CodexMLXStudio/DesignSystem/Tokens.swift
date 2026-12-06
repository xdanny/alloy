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

/// Clean neutral macOS Pro palette with muted semantic accents (see docs/DESIGN.md).
/// No neon hues, no radial glows, no rainbow badge soup.
enum Palette {
    /// Primary interactive ink — crisp near-black in Light Mode, crisp off-white in Dark Mode (T3 Code / Linear).
    static let accent = adaptiveColor(light: 0x18181B, dark: 0xF4F4F5)
    /// Ink drawn on top of filled `Palette.accent` buttons and active filter chips.
    static let onAccent = adaptiveColor(light: 0xFFFFFF, dark: 0x111113)

    /// Restrained, non-neon semantic accents (used sparingly with clear meaning).
    static let compute = adaptiveColor(light: 0x3B5B8A, dark: 0x7C9AC4)   // Muted steel blue: RAM arc, switches, sliders
    static let thinking = adaptiveColor(light: 0x6B7280, dark: 0x8E95A2)  // Cool neutral slate: PLE SSD split, reasoning
    static let live = adaptiveColor(light: 0x1F883D, dark: 0x3FB950)      // Muted Apple green: loaded dot, pass, healthy
    static let offload = adaptiveColor(light: 0x9A6700, dark: 0xD29922)   // Muted amber: tight fit, warnings

    /// Adaptive neutral ink hierarchy (all tiers >= 4.5:1 WCAG AA in Light and Dark).
    static let text = adaptiveColor(light: 0x18181B, dark: 0xF4F4F5)
    static let text2 = adaptiveColor(light: 0x52525B, dark: 0xA1A1AA)
    static let text3 = adaptiveColor(light: 0x63636B, dark: 0x868690)

    /// Clean neutral surface elevation stack (Crisp Light / True Neutral Graphite Dark).
    static let hairline = adaptiveColor(light: 0x18181B, dark: 0xFFFFFF, lightAlpha: 0.10, darkAlpha: 0.09)
    static let surface = adaptiveColor(light: 0xF7F7F8, dark: 0x111214)
    static let sidebarTint = adaptiveColor(light: 0xF1F1F3, dark: 0x0D0E10)
    static let raised = adaptiveColor(light: 0xFFFFFF, dark: 0x18191C)
    static let cardFill = adaptiveColor(light: 0xFFFFFF, dark: 0x18191C)
    static let cardElevated = adaptiveColor(light: 0xF4F4F6, dark: 0x23252A)
    static let segmentThumb = adaptiveColor(light: 0xFFFFFF, dark: 0x23252A)
    static let codeSurface = adaptiveColor(light: 0xF2F3F5, dark: 0x121316)
    static let hoverFill = adaptiveColor(light: 0x18181B, dark: 0xFFFFFF, lightAlpha: 0.045, darkAlpha: 0.055)
    static let fill = adaptiveColor(light: 0x18181B, dark: 0xFFFFFF, lightAlpha: 0.055, darkAlpha: 0.07)
    static let textBackground = adaptiveColor(light: 0xFFFFFF, dark: 0x121316)

    /// Restrained editorial syntax highlighting (GitHub / Xcode muted palette — zero neon).
    enum Syntax {
        static let keyword = adaptiveColor(light: 0x5B4B8A, dark: 0xB4A7D6)
        static let string = adaptiveColor(light: 0x1F6F5B, dark: 0x84B9A8)
        static let number = adaptiveColor(light: 0x8F4F28, dark: 0xD4A373)
        static let type = adaptiveColor(light: 0x2B5B84, dark: 0x8BB3D9)
        static let comment = adaptiveColor(light: 0x71717A, dark: 0x71717A)
    }

    enum Status {
        static let ok = Palette.live
        static let warn = Palette.offload
        static let bad = adaptiveColor(light: 0xCF222E, dark: 0xF85149)
        static let busy = Palette.compute
        static let bench = Palette.thinking
        static let idle = Palette.text2
    }

    enum Series {
        static let decode = Palette.compute
        static let prefill = Palette.text2
        static let cache = Palette.live
    }

    enum Tok {
        static let role = Palette.compute
        static let think = Palette.thinking
        static let tool = Palette.offload
        static let media = Palette.text2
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
    var badgeFill: Double { increased ? 0.20 : 0.11 }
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
