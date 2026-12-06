import AppKit
import SwiftUI

/// Renders the app icon (graphite squircle, accent gauge glyph) so the bundle needs no asset catalog.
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
                RoundedRectangle(cornerRadius: 230, style: .continuous)
                    .fill(LinearGradient(colors: [Color(red: 0.16, green: 0.17, blue: 0.20), Color(red: 0.07, green: 0.07, blue: 0.09)],
                                         startPoint: .top, endPoint: .bottom))
                    .padding(100)
                RoundedRectangle(cornerRadius: 230, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.10), lineWidth: 6)
                    .padding(100)
                Image(systemName: "gauge.with.dots.needle.67percent")
                    .font(.system(size: 430, weight: .regular))
                    .foregroundStyle(LinearGradient(colors: [Color(red: 0.45, green: 0.78, blue: 1.0), Color(red: 0.36, green: 0.52, blue: 1.0)],
                                                    startPoint: .topLeading, endPoint: .bottomTrailing))
                    .offset(y: -18)
                Text("MLX")
                    .font(.system(size: 104, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.82))
                    .offset(y: 262)
            }
            .frame(width: 1024, height: 1024)
        }
    }
}
