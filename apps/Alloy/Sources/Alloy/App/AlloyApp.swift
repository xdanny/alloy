import AppKit
import SwiftUI

@main
struct AlloyApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var app = AppModel()

    init() {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--render-icon"), args.indices.contains(i + 1) {
            do {
                try AppIconRenderer.writeIconset(to: URL(fileURLWithPath: args[i + 1]))
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("render-icon failed: \(error)\n".utf8))
                exit(1)
            }
        }
    }

    var body: some Scene {
        Window("Alloy", id: "main") {
            RootView()
                .environment(app)
                .modifier(ContrastAwareRoot())
                .onAppear {
                    delegate.app = app
                    app.startIfNeeded()
                }
        }
        .defaultSize(width: 1280, height: 820)
        .windowResizability(.contentMinSize)
        .windowToolbarStyle(.unified(showsTitle: true))
        .commands { AppCommands(app: app) }

        MenuBarExtra {
            MenuBarContent()
                .environment(app)
                .modifier(ContrastAwareRoot())
                .onAppear { app.startIfNeeded() }
        } label: {
            MenuBarIcon(phase: app.phase)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView()
                .environment(app)
                .modifier(ContrastAwareRoot())
        }

        Window("Server Log", id: "log") {
            LogWindow()
                .environment(app)
                .modifier(ContrastAwareRoot())
        }
        .defaultSize(width: 900, height: 560)
        .keyboardShortcut("l", modifiers: [.command, .shift])
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var app: AppModel?
    private var terminationPending = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // `swift run` launches a bare executable; make it a regular foreground app with a Dock icon.
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        // Always apply the freshly rendered app icon so macOS Dock never displays a stale cached icon.
        NSApp.applicationIconImage = AppIconRenderer.image(size: 512)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminationPending { return .terminateLater }
        guard let app, app.needsAsyncShutdown else { return .terminateNow }
        terminationPending = true
        Task { @MainActor in
            defer { sender.reply(toApplicationShouldTerminate: true) }
            await app.shutdownAsync(timeout: .seconds(3.5))
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        app?.shutdown()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { true }
}
