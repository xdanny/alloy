import Foundation

/// Deterministic Accessibility Identifiers for automated macOS UI testing (AXUIElement / XCUITest).
nonisolated enum AccessibilityID {
    // Toolbar & Global Chrome
    static let toolbarStatusPill        = "alloy.toolbar.statusPill"
    static let toolbarServerControl     = "alloy.toolbar.serverControl"
    static let commandPaletteOverlay    = "alloy.palette.overlay"
    static let commandPaletteSearch     = "alloy.palette.searchField"

    // Sidebar
    static let sidebarRoot              = "alloy.sidebar.root"
    static let sidebarAddModel          = "alloy.sidebar.addModel"
    static let sidebarMemoryFooter      = "alloy.sidebar.memoryFooter"
    static func sidebarModelRow(_ id: String) -> String { "alloy.sidebar.model.\(id)" }
    static func sidebarNav(_ dest: String) -> String    { "alloy.sidebar.nav.\(dest)" }

    // Models Screen (ServeView)
    static let modelsScreen             = "alloy.models.screen"
    static let modelsHeroCard           = "alloy.models.heroCard"
    static let modelsPrimaryCTA         = "alloy.models.cta.primary"
    static let modelsChatButton         = "alloy.models.cta.chat"
    static let modelsOverflowMenu       = "alloy.models.cta.more"
    static let modelsMemoryRing         = "alloy.models.memoryRing"
    static let modelsCheckpointBar      = "alloy.models.checkpointBar"
    static let modelsSpeedCheckButton   = "alloy.models.cta.speedCheck"
    static let modelsSettingsButton     = "alloy.models.cta.settings"
    static let modelsDiagnosticsButton  = "alloy.models.cta.diagnostics"
    static func modelsHarnessJump(_ id: String) -> String { "alloy.models.harness.\(id)" }
    static func modelsMetricTile(_ key: String) -> String { "alloy.models.metric.\(key)" }

    // Chat Screen (PlaygroundView)
    static let chatScreen               = "alloy.chat.screen"
    static let chatModelPill            = "alloy.chat.header.modelPill"
    static let chatRunSampleMenu        = "alloy.chat.header.runSample"
    static let chatInspectPromptButton  = "alloy.chat.header.inspectPrompt"
    static let chatNewChatButton        = "alloy.chat.header.newChat"
    static let chatComposerInput        = "alloy.chat.composer.input"
    static let chatComposerOptions      = "alloy.chat.composer.options"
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

    // HF Discover Sheet (HFModelBrowserSheet)
    static let hfSheet                  = "alloy.hf.sheet"
    static let hfSearchField            = "alloy.hf.searchField"
    static let hfDoneButton             = "alloy.hf.done"
    static let hfFilterFitsMac          = "alloy.hf.filter.fitsMac"
    static let hfFilterMlx              = "alloy.hf.filter.mlx"
    static let hfFilterInstalled        = "alloy.hf.filter.installed"
    static func hfModelRow(_ repoID: String) -> String { "alloy.hf.row.\(repoID)" }
    static func hfRowAction(_ repoID: String) -> String { "alloy.hf.rowAction.\(repoID)" }

    // Compare Harnesses
    static let chatCompareHarnesses = "chat.compare.harnesses"
    static let compareSheet = "compare.sheet"
    static let compareRunButton = "compare.run"
    static let comparePromptField = "compare.prompt"
}
