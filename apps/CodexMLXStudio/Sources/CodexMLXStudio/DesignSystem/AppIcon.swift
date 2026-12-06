import AppKit
import SwiftUI

/// Renders Alloy's native macOS app icon — a CNC-machined titanium interlocking prism mark
/// recessed into an anodized obsidian squircle. Zero text, zero generic SF Symbols; scales cleanly 16pt–1024pt.
/// `CodexMLXStudio --render-icon <dir>` writes an `.iconset` used by `scripts/build-app.sh`.
enum AppIconRenderer {
    static func image(size: CGFloat) -> NSImage {
        let renderer = ImageRenderer(content: IconView().frame(width: 1024, height: 1024))
        renderer.scale = size / 1024
        return renderer.nsImage ?? NSImage(size: NSSize(width: size, height: size))
    }

    static func writeIconset(to directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let sizes: [(Int, Int)] = [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)]
        for (pt, scale) in sizes {
            let px = CGFloat(pt * scale)
            let renderer = ImageRenderer(content: IconView().frame(width: 1024, height: 1024))
            renderer.scale = px / 1024
            guard let cg = renderer.cgImage else { continue }
            let rep = NSBitmapImageRep(cgImage: cg)
            guard let png = rep.representation(using: .png, properties: [:]) else { continue }
            let name = scale == 1 ? "icon_\(pt)x\(pt).png" : "icon_\(pt)x\(pt)@2x.png"
            try png.write(to: directory.appendingPathComponent(name))
        }
    }

    private struct IconView: View {
        var body: some View {
            ZStack {
                // 1. Anodized obsidian-graphite macOS squircle chassis (HIG 824x824 safe area)
                RoundedRectangle(cornerRadius: 192, style: .continuous)
                    .fill(
                        LinearGradient(
                            stops: [
                                .init(color: Color(red: 0.165, green: 0.172, blue: 0.196), location: 0.0),
                                .init(color: Color(red: 0.095, green: 0.098, blue: 0.114), location: 0.52),
                                .init(color: Color(red: 0.055, green: 0.057, blue: 0.068), location: 1.0),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .padding(100)
                    .shadow(color: .black.opacity(0.45), radius: 26, y: 18)

                // 2. Subtle overhead studio reflection across top half of chassis
                RoundedRectangle(cornerRadius: 192, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color.white.opacity(0.085), Color.white.opacity(0.0)],
                            startPoint: .top,
                            endPoint: .center
                        )
                    )
                    .padding(100)

                // 3. Machined chamfered outer rim highlight (top-lit, dark-grounded)
                RoundedRectangle(cornerRadius: 192, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(0.24),
                                Color.white.opacity(0.07),
                                Color.white.opacity(0.03),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 5
                    )
                    .padding(100)

                // 4. Subtle recessed inner frame line (Apple hardware bezel detail)
                RoundedRectangle(cornerRadius: 162, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.045), lineWidth: 2)
                    .padding(134)

                // 5. Sculpted Machined Alloy Monogram (Two Fused Interlocking Facets + Keystone Bar)
                AlloyEmblem()
                    .frame(width: 540, height: 540)
                    .shadow(color: .black.opacity(0.65), radius: 24, y: 18)
            }
            .frame(width: 1024, height: 1024)
        }
    }

    private struct AlloyEmblem: View {
        var body: some View {
            Canvas { ctx, size in
                let w = size.width
                let h = size.height
                func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                    CGPoint(x: x * w, y: y * h)
                }

                // 1. Center forged alloy keystone bridge (cleanly recessed between both blades)
                var bridge = Path()
                bridge.move(to: pt(0.30, 0.615))
                bridge.addLine(to: pt(0.68, 0.615))
                bridge.addLine(to: pt(0.73, 0.745))
                bridge.addLine(to: pt(0.25, 0.745))
                bridge.closeSubpath()

                ctx.fill(
                    bridge,
                    with: .linearGradient(
                        Gradient(colors: [
                            Color(red: 0.52, green: 0.65, blue: 0.82),
                            Color(red: 0.36, green: 0.47, blue: 0.64),
                        ]),
                        startPoint: pt(0.28, 0.61),
                        endPoint: pt(0.72, 0.75)
                    )
                )
                // Crisp specular top bevel on the forged bridge
                var bridgeTopEdge = Path()
                bridgeTopEdge.move(to: pt(0.30, 0.618))
                bridgeTopEdge.addLine(to: pt(0.68, 0.618))
                ctx.stroke(bridgeTopEdge, with: .color(Color.white.opacity(0.45)), lineWidth: 3)

                // 2. Right gunmetal-steel blade (cleanly overlaps right end of keystone bridge)
                var rightBlade = Path()
                rightBlade.move(to: pt(0.50, 0.11))
                rightBlade.addLine(to: pt(0.625, 0.11))
                rightBlade.addLine(to: pt(0.90, 0.86))
                rightBlade.addLine(to: pt(0.715, 0.86))
                rightBlade.addLine(to: pt(0.50, 0.27))
                rightBlade.closeSubpath()

                ctx.fill(
                    rightBlade,
                    with: .linearGradient(
                        Gradient(colors: [
                            Color(red: 0.64, green: 0.68, blue: 0.76),
                            Color(red: 0.44, green: 0.48, blue: 0.56),
                            Color(red: 0.30, green: 0.33, blue: 0.40),
                        ]),
                        startPoint: pt(0.50, 0.11),
                        endPoint: pt(0.90, 0.86)
                    )
                )
                ctx.stroke(
                    rightBlade,
                    with: .color(Color.white.opacity(0.18)),
                    lineWidth: 2.5
                )

                // 3. Front-left brushed silver-titanium primary blade (overlapping apex cleanly)
                var leftBlade = Path()
                leftBlade.move(to: pt(0.50, 0.11))
                leftBlade.addLine(to: pt(0.615, 0.11))
                leftBlade.addLine(to: pt(0.285, 0.86))
                leftBlade.addLine(to: pt(0.10, 0.86))
                leftBlade.closeSubpath()

                ctx.fill(
                    leftBlade,
                    with: .linearGradient(
                        Gradient(stops: [
                            .init(color: Color(red: 0.97, green: 0.975, blue: 0.99), location: 0.0),
                            .init(color: Color(red: 0.87, green: 0.885, blue: 0.92), location: 0.52),
                            .init(color: Color(red: 0.70, green: 0.725, blue: 0.78), location: 1.0),
                        ]),
                        startPoint: pt(0.55, 0.11),
                        endPoint: pt(0.14, 0.86)
                    )
                )

                // Precision specular edge along outer left bevel
                var leftRim = Path()
                leftRim.move(to: pt(0.50, 0.11))
                leftRim.addLine(to: pt(0.10, 0.86))
                ctx.stroke(leftRim, with: .color(Color.white.opacity(0.55)), lineWidth: 3)
            }
        }
    }
}
