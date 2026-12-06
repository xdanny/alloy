import SwiftUI

/// Liquid Glass rules (docs/DESIGN.md): glass strictly on floating chrome (status pill, server control,
/// floating chat composer, ⌘K palette, toasts). Content panels use machined elevated surfaces.
extension View {
    @ViewBuilder
    func chromeGlass<S: Shape>(_ shape: S, interactive: Bool = false, tint: Color? = nil) -> some View {
        if #available(macOS 26, *) {
            let base: Glass = tint.map { Glass.regular.tint($0) } ?? .regular
            self.glassEffect(interactive ? base.interactive() : base, in: shape)
        } else {
            self
                .background(.regularMaterial, in: shape)
                .overlay(shape.stroke(Palette.hairline, lineWidth: 0.5))
                .shadow(color: .black.opacity(0.08), radius: 8, y: 2)
        }
    }

    @ViewBuilder
    func primaryChromeButton() -> some View {
        self.buttonStyle(AlloyPrimaryButtonStyle())
    }

    @ViewBuilder
    func chromeButton() -> some View {
        if #available(macOS 26, *) {
            self.buttonStyle(.glass)
        } else {
            self.buttonStyle(.bordered)
        }
    }

    /// Soft scroll-edge under the toolbar for transcript and source views (macOS 26+ only).
    @ViewBuilder
    func softTopScrollEdge() -> some View {
        if #available(macOS 26, *) {
            self.scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            self
        }
    }

    /// Soft scroll-edge behind a bottom floating composer or bar (macOS 26+ only).
    @ViewBuilder
    func softBottomScrollEdge() -> some View {
        if #available(macOS 26, *) {
            self.scrollEdgeEffectStyle(.soft, for: .bottom)
        } else {
            self
        }
    }

    /// Machined elevated macOS content card with adaptive Light/Dark surface, 1-physical-pixel specular rim,
    /// optional subtle atmospheric radial glow, and container shape.
    @ViewBuilder
    func elevatedCard(radius: CGFloat = Radius.panel, glowTint: Color? = nil, glowCenter: UnitPoint = .topTrailing) -> some View {
        self.modifier(ElevatedCardModifier(radius: radius, glowTint: glowTint, glowCenter: glowCenter))
    }

    /// Concentric recessed surface for code blocks, metric tiles, and JSON wells inside elevated cards.
    @ViewBuilder
    func insetCodeWell(fallbackRadius: CGFloat = Radius.field) -> some View {
        self.modifier(InsetCodeWellModifier(fallbackRadius: fallbackRadius))
    }

    /// Stable identity for morphing glass shapes inside a `ChromeGlassContainer` (macOS 26+).
    @ViewBuilder
    func chromeGlassID(_ id: String, in namespace: Namespace.ID) -> some View {
        if #available(macOS 26, *) {
            self.glassEffectID(id, in: namespace)
        } else {
            self
        }
    }
}

private struct ElevatedCardModifier: ViewModifier {
    let radius: CGFloat
    let glowTint: Color?
    let glowCenter: UnitPoint
    @Environment(\.contrastAware) private var contrast
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var scale

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let strokeWidth = max(0.5, 1.0 / max(1, scale))
        content
            .background {
                ZStack {
                    shape.fill(Palette.cardFill)
                    if let glowTint {
                        RadialGradient(
                            colors: [
                                glowTint.opacity(scheme == .dark ? 0.13 : 0.065),
                                glowTint.opacity(0.0)
                            ],
                            center: glowCenter,
                            startRadius: 8,
                            endRadius: 230
                        )
                        .clipShape(shape)
                    }
                }
            }
            .overlay {
                if scheme == .dark {
                    shape.strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(contrast.increased ? 0.26 : 0.14),
                                Color.white.opacity(contrast.increased ? 0.12 : 0.045)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: strokeWidth
                    )
                } else {
                    shape.strokeBorder(
                        Color.black.opacity(contrast.increased ? 0.22 : 0.085),
                        lineWidth: strokeWidth
                    )
                }
            }
            .shadow(color: scheme == .dark ? Color.black.opacity(0.22) : Color.black.opacity(0.055),
                    radius: scheme == .dark ? 12 : 10, y: scheme == .dark ? 4 : 3)
            .containerShape(shape)
    }
}

private struct InsetCodeWellModifier: ViewModifier {
    let fallbackRadius: CGFloat
    @Environment(\.contrastAware) private var contrast
    @Environment(\.displayScale) private var scale

    func body(content: Content) -> some View {
        let strokeWidth = max(0.5, 1.0 / max(1, scale))
        if #available(macOS 26, *) {
            let shape = ConcentricRectangle(corners: .concentric(minimum: .fixed(fallbackRadius)), isUniform: true)
            content
                .background(Palette.codeSurface, in: shape)
                .overlay(shape.stroke(Palette.hairline.opacity(contrast.hairlineOpacity), lineWidth: strokeWidth))
        } else {
            let shape = RoundedRectangle(cornerRadius: fallbackRadius, style: .continuous)
            content
                .background(Palette.codeSurface, in: shape)
                .overlay(shape.strokeBorder(Palette.hairline.opacity(contrast.hairlineOpacity), lineWidth: strokeWidth))
        }
    }
}

/// `GlassEffectContainer` on macOS 26 so adjacent glass pieces morph together; a plain stack otherwise.
struct ChromeGlassContainer<Content: View>: View {
    var spacing: CGFloat = 8
    @ViewBuilder var content: Content

    var body: some View {
        if #available(macOS 26, *) {
            GlassEffectContainer(spacing: spacing) {
                HStack(spacing: spacing) { content }
            }
        } else {
            HStack(spacing: spacing) { content }
        }
    }
}
