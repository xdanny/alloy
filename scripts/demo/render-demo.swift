#!/usr/bin/env swift
// Deterministic 60fps 2D HTML/JS video renderer using macOS native WKWebView + ffmpeg.
// Usage:
//   swift scripts/demo/render-demo.swift --keyframes /tmp/alloy-kf
//   swift scripts/demo/render-demo.swift --mp4 assets/alloy-setup-demo.mp4 --gif assets/alloy-setup-demo.gif --fps 60

import AppKit
import Foundation
import WebKit

let args = CommandLine.arguments
func argValue(_ flag: String) -> String? {
    guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
    return args[idx + 1]
}

let scriptURL = URL(fileURLWithPath: #filePath).standardizedFileURL
let scriptDir = scriptURL.deletingLastPathComponent()
let htmlURL = scriptDir.appendingPathComponent("demo.html")
let keyframeDir = argValue("--keyframes")
let mp4Out = argValue("--mp4")
let gifOut = argValue("--gif")
let fps = Double(argValue("--fps") ?? "60") ?? 60.0
let duration = 22.0
let width: CGFloat = 1600
let height: CGFloat = 900

final class DemoRenderer: NSObject, WKNavigationDelegate {
    let app = NSApplication.shared
    let window: NSWindow
    let webView: WKWebView
    var ffmpegProc: Process?
    var ffmpegPipe: Pipe?
    var times: [Double] = []
    var currentIndex = 0

    override init() {
        app.setActivationPolicy(.prohibited)
        let config = WKWebViewConfiguration()
        config.preferences.setValue(true, forKey: "allowFileAccessFromFileURLs")
        let renderScript = WKUserScript(
            source: "window.__RENDER_MODE__ = true;",
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
        config.userContentController.addUserScript(renderScript)
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: width, height: height), configuration: config)
        window = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: width, height: height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = webView
        super.init()
        webView.navigationDelegate = self
    }

    func run() {
        if keyframeDir != nil {
            times = [1.4, 4.6, 7.6, 10.8, 14.0, 17.2, 20.4]
        } else {
            let totalFrames = Int(duration * fps)
            times = (0..<totalFrames).map { Double($0) / fps }
        }
        webView.loadFileURL(htmlURL, allowingReadAccessTo: scriptDir)
        window.orderBack(nil)
        app.run()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if let dir = keyframeDir {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        } else if let mp4Out {
            let outURL = URL(fileURLWithPath: mp4Out)
            try? FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
            p.arguments = [
                "-y",
                "-f", "image2pipe",
                "-vcodec", "png",
                "-r", String(Int(fps)),
                "-i", "-",
                "-c:v", "libx264",
                "-preset", "medium",
                "-crf", "17",
                "-pix_fmt", "yuv420p",
                "-movflags", "+faststart",
                mp4Out,
            ]
            let pipe = Pipe()
            p.standardInput = pipe
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.standardError
            do {
                try p.run()
                ffmpegProc = p
                ffmpegPipe = pipe
            } catch {
                fputs("Failed to launch ffmpeg: \(error)\n", stderr)
                exit(1)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            self.stepNext()
        }
    }

    func stepNext() {
        if currentIndex >= times.count {
            finish()
            return
        }
        let t = times[currentIndex]
        webView.evaluateJavaScript("window.renderFrame(\(t)); true;") { _, err in
            if let err {
                fputs("JS error at t=\(t): \(err)\n", stderr)
            }
            let snapCfg = WKSnapshotConfiguration()
            snapCfg.rect = CGRect(x: 0, y: 0, width: width, height: height)
            snapCfg.snapshotWidth = NSNumber(value: Int(width))
            self.webView.takeSnapshot(with: snapCfg) { image, snapErr in
                guard let image,
                      let tiff = image.tiffRepresentation,
                      let rep = NSBitmapImageRep(data: tiff),
                      let png = rep.representation(using: .png, properties: [:]) else {
                    fputs("Snapshot failed at frame \(self.currentIndex): \(String(describing: snapErr))\n", stderr)
                    exit(1)
                }
                if let dir = keyframeDir {
                    let path = "\(dir)/kf_\(String(format: "%02d", self.currentIndex))_t\(String(format: "%.1f", t)).png"
                    try? png.write(to: URL(fileURLWithPath: path))
                    print("Wrote \(path)")
                } else if let fh = self.ffmpegPipe?.fileHandleForWriting {
                    fh.write(png)
                    if self.currentIndex % 120 == 0 || self.currentIndex == self.times.count - 1 {
                        print("Rendered frame \(self.currentIndex + 1)/\(self.times.count) (t=\(String(format: "%.2f", t))s)")
                        fflush(stdout)
                    }
                }
                self.currentIndex += 1
                self.stepNext()
            }
        }
    }

    func finish() {
        if let fh = ffmpegPipe?.fileHandleForWriting {
            try? fh.close()
        }
        if let p = ffmpegProc {
            p.waitUntilExit()
            if p.terminationStatus != 0 {
                fputs("ffmpeg exited with \(p.terminationStatus)\n", stderr)
                exit(p.terminationStatus)
            }
        }
        if let mp4Out, let gifOut {
            print("Generating optimized GitHub README GIF at \(gifOut)…")
            let g = Process()
            g.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
            g.standardInput = FileHandle.nullDevice
            g.arguments = [
                "-nostdin", "-y", "-i", mp4Out,
                "-vf", "fps=18,scale=1080:-1:flags=lanczos,split[s0][s1];[s0]palettegen=max_colors=128:stats_mode=diff[p];[s1][p]paletteuse=dither=bayer:bayer_scale=3",
                gifOut,
            ]
            try? g.run()
            g.waitUntilExit()
            if g.terminationStatus != 0 {
                fputs("GIF conversion failed with \(g.terminationStatus)\n", stderr)
                exit(g.terminationStatus)
            }
            print("Done: \(mp4Out) + \(gifOut)")
        }
        exit(0)
    }
}

let renderer = DemoRenderer()
renderer.run()
