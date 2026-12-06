import SwiftUI

struct AppCommands: Commands {
    let app: AppModel

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Chat") {
                app.open(.playground)
                app.playground.newChat()
            }
            .keyboardShortcut("n", modifiers: .command)
            Button("Add Model…") { app.showModelBrowser = true }
                .keyboardShortcut("a", modifiers: [.command, .shift])
                .disabled(!app.phase.isRunning)
            Divider()
            Button("Send Message") { app.primaryAction() }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(app.destination != .playground || !app.phase.isRunning || app.showPalette)
        }

        CommandGroup(after: .sidebar) {
            Divider()
            ForEach(Destination.allCases) { d in
                Button(d.title) { app.open(d) }
                    .keyboardShortcut(d.shortcut, modifiers: .command)
            }
            Divider()
            Button("Command Palette…") { app.openPalette() }
                .keyboardShortcut("k", modifiers: .command)
            Button("Switch Model…") { app.openPalette(scope: .models) }
                .keyboardShortcut("m", modifiers: [.command, .shift])
        }

        CommandMenu("Server") {
            Button(app.phase.isRunning || app.phase.isStarting ? "Stop Server…" : "Start Server") {
                app.toggleServer()
            }
            .keyboardShortcut("s", modifiers: [.command, .option])
            Button("Restart Server") { app.requestRestart() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(!app.phase.isRunning)
            Divider()
            Button("Copy OpenAI Base URL") { app.copyOpenAIBase() }
                .keyboardShortcut("c", modifiers: [.command, .shift])
            Button("Open oMLX Admin in Browser") { app.openAdminInBrowser() }
        }

        CommandMenu("Diagnostics") {
            Button("Performance & Benchmarks…") { app.showDiagnostics = true }
                .keyboardShortcut("d", modifiers: [.command, .shift])
            Button("Model Settings…") { app.showModelSettings = true }
                .disabled(app.selectedModel == nil || !app.phase.isRunning)
            Button("Inspect Rendered Prompt…") { app.showTemplateInspector = true }
                .disabled(app.selectedModel == nil)
            Divider()
            OpenLogWindowButton()
            Divider()
            Button("Refresh") { app.runAgain() }
                .keyboardShortcut("r", modifiers: .command)
            Button("Stop Active Request") { app.stopAction() }
                .keyboardShortcut(".", modifiers: .command)
        }

        CommandGroup(before: .windowList) {
            ShowMainWindowButton()
            Divider()
        }
    }
}

struct ShowMainWindowButton: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("Show Alloy") {
            openWindow(id: "main")
            NSApp.activate()
        }
        .keyboardShortcut("0", modifiers: .command)
    }
}

struct OpenLogWindowButton: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("Server Log Window") { openWindow(id: "log") }
            .keyboardShortcut("l", modifiers: [.command, .shift])
    }
}
