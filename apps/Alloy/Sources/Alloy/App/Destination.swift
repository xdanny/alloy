import SwiftUI

/// Three canonical destinations (Codex v4 UX audit): Models, Chat, Connect.
enum Destination: String, CaseIterable, Identifiable, Hashable {
    case serve, playground, connect
    var id: String { rawValue }

    var title: String {
        switch self {
        case .serve: "Models"
        case .playground: "Chat"
        case .connect: "Connect"
        }
    }

    var symbol: String {
        switch self {
        case .serve: "cube"
        case .playground: "text.bubble"
        case .connect: "point.3.connected.trianglepath.dotted"
        }
    }

    var purpose: String {
        switch self {
        case .serve: "Choose a model, load with suggested settings, or set the server default"
        case .playground: "Test the selected model with chat, prompts, and rendered-prompt inspection"
        case .connect: "Connect T3 Code, Pi, Codex, OpenCode, Claude Code, and Alloy MCP tools"
        }
    }

    var shortcut: KeyEquivalent {
        switch self {
        case .serve: "1"
        case .playground: "2"
        case .connect: "3"
        }
    }
}
