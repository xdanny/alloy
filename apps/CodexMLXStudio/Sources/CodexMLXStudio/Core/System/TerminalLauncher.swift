import AppKit
import Foundation

nonisolated enum TerminalApp: String, CaseIterable, Identifiable, Sendable, Codable {
    case terminal, iterm, ghostty, warp
    var id: String { rawValue }

    var label: String {
        switch self {
        case .terminal: "Terminal"
        case .iterm: "iTerm2"
        case .ghostty: "Ghostty"
        case .warp: "Warp"
        }
    }

    var bundleIdentifier: String {
        switch self {
        case .terminal: "com.apple.Terminal"
        case .iterm: "com.googlecode.iterm2"
        case .ghostty: "com.mitchellh.ghostty"
        case .warp: "dev.warp.Warp-Stable"
        }
    }

    var isInstalled: Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) != nil
    }
}

/// Opens a shell command in the user's terminal (§2.5). Default strategy: a temporary 0700 `.command`
/// script (cwd = chosen project dir or ~) opened with the terminal app. Ghostty uses `open -na Ghostty --args -e`.
enum TerminalLauncher {
    static func open(command: String, cwd: String?, title: String, app: TerminalApp) throws {
        let dir = (cwd?.isEmpty == false ? cwd! : NSHomeDirectory())
        let script = """
        #!/bin/zsh -l
        # CodexMLX Studio · \(title)
        cd \(shellQuote(dir)) || exit 1
        printf '\\033]0;%s\\007' \(shellQuote(title))
        echo "→ \(command.replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "$", with: "\\$").replacingOccurrences(of: "`", with: "\\`"))"
        \(command)
        status=$?
        echo
        echo "[process exited with status $status — press return to close]"
        read -r _
        """
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("codexmlx-\(UUID().uuidString.prefix(8)).command")
        try script.write(to: tmp, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tmp.path)

        switch app {
        case .ghostty:
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            p.arguments = ["-na", "Ghostty", "--args", "-e", "/bin/zsh", "-l", tmp.path]
            try p.run()
        default:
            guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.bundleIdentifier)
                ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: TerminalApp.terminal.bundleIdentifier) else {
                throw OMLXError.invalidResponse("No terminal application found")
            }
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.open([tmp], withApplicationAt: appURL, configuration: config)
        }
    }

    nonisolated static func shellQuote(_ s: String) -> String {
        if s.range(of: "^[A-Za-z0-9_@%+=:,./-]+$", options: .regularExpression) != nil { return s }
        return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
