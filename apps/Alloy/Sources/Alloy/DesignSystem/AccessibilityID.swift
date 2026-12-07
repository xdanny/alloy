import Foundation

/// Deterministic Accessibility Identifiers for automated macOS UI testing (AXUIElement / XCUITest).
nonisolated enum AccessibilityID {
    // Toolbar & Global Chrome
    static let toolbarStatusPill        = "alloy.toolbar.statusPill"
    static let toolbarOpenOMLX          = "alloy.toolbar.openOMLX"
    static let commandPaletteOverlay    = "alloy.palette.overlay"
    static let commandPaletteSearch     = "alloy.palette.searchField"
    static let settingsRoot             = "alloy.settings.root"

    // Sidebar
    static let sidebarRoot              = "alloy.sidebar.root"
    static let sidebarMemoryFooter      = "alloy.sidebar.memoryFooter"
    static func sidebarModelRow(_ id: String) -> String { "alloy.sidebar.model.\(id)" }
    static func sidebarModelAction(_ id: String) -> String { "alloy.sidebar.modelAction.\(id)" }
    static func sidebarNav(_ dest: String) -> String    { "alloy.sidebar.nav.\(dest)" }

    // Chat Screen (PlaygroundView)
    static let chatScreen               = "alloy.chat.screen"
    static let chatModelPill            = "alloy.chat.header.modelPill"
    static let chatRunSampleMenu        = "alloy.chat.header.runSample"
    static let chatInspectPromptButton  = "alloy.chat.header.inspectPrompt"
    static let chatNewChatButton        = "alloy.chat.header.newChat"
    static let chatComposerInput        = "alloy.chat.composer.input"
    static let chatComposerOptions      = "alloy.chat.composer.options"
    static let chatWorkspaceMenu         = "alloy.chat.workspace.menu"
    static let chatComposerSendButton   = "alloy.chat.composer.send"
    static let chatComposerStopButton   = "alloy.chat.composer.stop"
    static func chatStarterCard(_ idx: Int) -> String { "alloy.chat.starter.\(idx)" }

    // Connect Screen + MCP Tool Explorer (ConnectView)
    static let connectScreen            = "alloy.connect.screen"
    static let connectRefreshButton     = "alloy.connect.refresh"
    static let connectOnboardSelectedButton = "alloy.connect.cta.onboardSelected"
    static func connectSelectToggle(_ client: String) -> String { "alloy.connect.select.\(client)" }
    static let connectThinkingPicker    = "alloy.connect.thinkingPicker"
    static let connectConfigureButton   = "alloy.connect.cta.configure"
    static let connectTestEndpointBtn   = "alloy.connect.cta.testEndpoint"
    static let connectMcpCard           = "alloy.connect.mcp.card"
    static let connectMcpVerifyBtn      = "alloy.connect.mcp.verify"
    static let connectMcpInspectToggle  = "alloy.connect.mcp.inspectToggle"
    static let connectMcpRunStatusBtn   = "alloy.connect.mcp.runStatus"
    static func connectClientTab(_ client: String) -> String { "alloy.connect.client.\(client)" }
    static func connectMcpToolChip(_ name: String) -> String { "alloy.connect.mcp.tool.\(name)" }

    // Compare Harnesses
    static let chatCompareHarnesses = "chat.compare.harnesses"
    static let compareSheet = "compare.sheet"
    static let compareRunButton = "compare.run"
    static let comparePromptField = "compare.prompt"
}
