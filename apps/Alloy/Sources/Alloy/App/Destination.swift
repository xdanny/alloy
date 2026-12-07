import SwiftUI

enum Destination: String, CaseIterable, Identifiable, Hashable {
    case connect, playground
    var id: String { rawValue }

    var title: String {
        switch self {
        case .playground: "Chat"
        case .connect: "Connect"
        }
    }

    var symbol: String {
        switch self {
        case .playground: "text.bubble"
        case .connect: "point.3.connected.trianglepath.dotted"
        }
    }

    var purpose: String {
        switch self {
        case .playground: "Test the selected model with chat, prompts, and rendered-prompt inspection"
        case .connect: "Connect Pi, Codex, OpenCode, Claude Code, and Alloy MCP tools"
        }
    }

    var shortcut: KeyEquivalent {
        switch self {
        case .playground: "2"
        case .connect: "1"
        }
    }
}
