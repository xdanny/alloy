#!/usr/bin/env swift
// Nine live macOS Accessibility checks for the Alloy coding harness companion.
// Requires a running oMLX instance with at least one model in the catalog.

import AppKit
import ApplicationServices
import Foundation

struct TestFailure: Error, CustomStringConvertible {
    let description: String
}

func assertTrue(_ cond: Bool, _ msg: String) throws {
    if !cond { throw TestFailure(description: msg) }
}

func axString(_ el: AXUIElement, _ attr: String) -> String? {
    var val: AnyObject?
    guard AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success else { return nil }
    return val as? String
}

func axChildren(_ el: AXUIElement) -> [AXUIElement] {
    var val: AnyObject?
    guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &val) == .success,
          let arr = val as? [AXUIElement] else { return [] }
    return arr
}

func axFrame(_ el: AXUIElement) -> CGRect? {
    var posVal: AnyObject?
    var sizeVal: AnyObject?
    guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posVal) == .success,
          AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeVal) == .success else { return nil }
    var pt = CGPoint.zero
    var sz = CGSize.zero
    AXValueGetValue(posVal as! AXValue, .cgPoint, &pt)
    AXValueGetValue(sizeVal as! AXValue, .cgSize, &sz)
    return CGRect(origin: pt, size: sz)
}

typealias AXNode = (el: AXUIElement, role: String, id: String, title: String, frame: CGRect?)

func walkAX(_ root: AXUIElement, maxDepth: Int = 32) -> [AXNode] {
    var result: [AXNode] = []
    func visit(_ node: AXUIElement, depth: Int) {
        if depth > maxDepth { return }
        let role = axString(node, kAXRoleAttribute) ?? ""
        let id = axString(node, kAXIdentifierAttribute) ?? ""
        let title = [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute]
            .compactMap { axString(node, $0) }.first { !$0.isEmpty } ?? ""
        result.append((node, role, id, title, axFrame(node)))
        for child in axChildren(node) { visit(child, depth: depth + 1) }
    }
    visit(root, depth: 0)
    return result
}

func sendKey(_ key: String) throws {
    try sendKeyboardEvent("keystroke \"\(key)\" using command down")
}

func sendKeyCode(_ code: Int) throws {
    try sendKeyboardEvent("key code \(code)")
}

func sendKeyboardEvent(_ statement: String) throws {
    let script = """
    tell application "System Events"
        set frontmost of (first process whose unix id is \(running.processIdentifier)) to true
        delay 0.15
        \(statement)
    end tell
    """
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    process.arguments = ["-e", script]
    try process.run()
    process.waitUntilExit()
    try assertTrue(process.terminationStatus == 0, "System Events could not send \(statement)")
}

func fetchServerDefault() async throws -> String? {
    let basePath = ProcessInfo.processInfo.environment["OMLX_BASE_PATH"] ?? "~/.omlx"
    let path = URL(fileURLWithPath: (basePath as NSString).expandingTildeInPath)
        .appendingPathComponent("settings.json")
    let root = ProcessInfo.processInfo.environment["ALLOY_UI_TEST_OMLX_URL"] ?? "http://127.0.0.1:8000"
    guard let url = URL(string: root) else {
        throw TestFailure(description: "Invalid ALLOY_UI_TEST_OMLX_URL")
    }
    var request = URLRequest(url: url.appendingPathComponent("admin/api/models"), timeoutInterval: 5)
    if let data = try? Data(contentsOf: path),
       let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       let auth = settings["auth"] as? [String: Any],
       let key = auth["api_key"] as? String, !key.isEmpty {
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
    }
    let (data, response) = try await URLSession.shared.data(for: request)
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    try assertTrue(status == 200, "oMLX model catalog returned HTTP \(status)")
    guard let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          let models = payload["models"] as? [[String: Any]], !models.isEmpty else {
        throw TestFailure(description: "The live oMLX catalog needs at least one model")
    }
    return models.first { $0["is_default"] as? Bool == true }?["id"] as? String
}

// MARK: - Run E2E Suite

var passed = 0
func step(_ name: String, _ body: () throws -> Void) {
    do {
        try body()
        passed += 1
        print("  ✔ \(name)")
    } catch {
        print("  ✘ \(name): \(error)")
        exit(1)
    }
}

func step(_ name: String, _ body: () async throws -> Void) async {
    do {
        try await body()
        step(name) {}
    } catch {
        step(name) { throw error }
    }
}

print("Running Alloy.app Live macOS Accessibility E2E UI Test Suite…")

let scriptURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
let repoRoot = scriptURL.deletingLastPathComponent().deletingLastPathComponent()
let installedApp = "/Applications/Alloy.app"
let builtApp = repoRoot.appendingPathComponent("apps/Alloy/.build/Alloy.app").path
let testApp = ProcessInfo.processInfo.environment["ALLOY_UI_TEST_APP"]
let appBundle = testApp ?? (FileManager.default.fileExists(atPath: installedApp) ? installedApp : builtApp)
guard FileManager.default.fileExists(atPath: appBundle) else {
    print("✘ Missing Alloy.app at \(appBundle)")
    exit(1)
}

guard AXIsProcessTrusted() else {
    print("Skipped: grant macOS Accessibility access to the runner for all nine AX checks.")
    exit(77)
}

let initialDefault = try await fetchServerDefault()
let preexistingPIDs = Set(NSWorkspace.shared.runningApplications.map(\.processIdentifier))
let launch = Process()
launch.executableURL = URL(fileURLWithPath: "/usr/bin/open")
launch.arguments = ["-n", "-a", appBundle]
try launch.run()
launch.waitUntilExit()
try await Task.sleep(for: .milliseconds(2800))

let running: NSRunningApplication = {
    let path = URL(fileURLWithPath: appBundle).resolvingSymlinksInPath().path
    guard let app = NSWorkspace.shared.runningApplications.first(where: {
        $0.bundleURL?.resolvingSymlinksInPath().path == path && !preexistingPIDs.contains($0.processIdentifier)
    }) else {
        print("✘ Alloy.app failed to launch")
        exit(1)
    }
    return app
}()
atexit {
    running.terminate()
    let deadline = Date().addingTimeInterval(4)
    while !running.isTerminated && Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    }
}

let appAX = AXUIElementCreateApplication(running.processIdentifier)

func appWindows() -> [AXUIElement] {
    var value: AnyObject?
    guard AXUIElementCopyAttributeValue(appAX, kAXWindowsAttribute as CFString, &value) == .success else { return [] }
    return value as? [AXUIElement] ?? []
}

func mainWindow() throws -> AXUIElement {
    var window: AXUIElement?
    try waitForAX("Alloy main window did not appear") {
        window = appWindows().first { window in
            let title = axString(window, kAXTitleAttribute) ?? ""
            return title == "Alloy" || title.hasPrefix("Connect") || title.hasPrefix("Chat")
        }
        return window != nil
    }
    guard let window else { throw TestFailure(description: "Missing Alloy main window") }
    return window
}

func waitForAX(_ description: String, until condition: () -> Bool) throws {
    let deadline = Date().addingTimeInterval(6)
    repeat {
        if condition() { return }
        Thread.sleep(forTimeInterval: 0.1)
    } while Date() < deadline
    throw TestFailure(description: description)
}

func findAX(_ description: String, in root: AXUIElement, matching: (AXNode) -> Bool) throws -> AXNode {
    var match: AXNode?
    try waitForAX("Missing \(description)") {
        match = walkAX(root).first(where: matching)
        return match != nil
    }
    guard let match else { throw TestFailure(description: "Missing \(description)") }
    return match
}

func pressAX(_ node: AXNode) throws {
    let error = AXUIElementPerformAction(node.el, kAXPressAction as CFString)
    try assertTrue(error == .success, "Could not press '\(node.title)' (\(node.id)): AX error \(error.rawValue)")
}

@discardableResult
func setAXSize(_ window: AXUIElement, _ size: CGSize) -> AXError {
    var size = size
    guard let value = AXValueCreate(.cgSize, &size) else { return .illegalArgument }
    return AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value)
}

func findID(_ id: String, in root: AXUIElement) throws -> AXNode {
    try findAX(id, in: root) { $0.id == id }
}

func bounds(of element: AXUIElement) throws -> CGRect {
    guard let frame = axFrame(element), !frame.isEmpty else {
        throw TestFailure(description: "Missing AX frame")
    }
    return frame
}

func assertFits(_ node: AXNode, in bounds: CGRect, vertically: Bool = false) throws {
    guard let frame = node.frame, !frame.isEmpty else {
        throw TestFailure(description: "Missing frame for '\(node.title)' (\(node.id))")
    }
    try assertTrue(frame.minX >= bounds.minX - 2 && frame.maxX <= bounds.maxX + 2,
                   "'\(node.title)' (\(node.id)) overflows horizontally: \(frame) outside \(bounds)")
    if vertically {
        try assertTrue(frame.minY >= bounds.minY - 2 && frame.maxY <= bounds.maxY + 2,
                       "'\(node.title)' (\(node.id)) overflows vertically: \(frame) outside \(bounds)")
    }
}

func requireScreen(_ title: String, id: String, in window: AXUIElement) throws {
    try waitForAX("Expected \(title) window title") {
        axString(window, kAXTitleAttribute)?.hasPrefix(title) == true
    }
    _ = try findID(id, in: window)
}

let connectID = "alloy.connect.screen"
let chatID = "alloy.chat.screen"
let sidebarID = "alloy.sidebar.root"
let modelRowPrefix = "alloy.sidebar.model."
let modelActionPrefix = "alloy.sidebar.modelAction."
let memoryFooterID = "alloy.sidebar.memoryFooter"
let openOMLXID = "alloy.toolbar.openOMLX"
let refreshID = "alloy.connect.refresh"
let reviewID = "alloy.connect.cta.onboardSelected"
let executorID = "alloy.chat.composer.options"
let composerID = "alloy.chat.composer.input"

step("1. Main window launches at or above 940×640") {
    let frame = try bounds(of: mainWindow())
    try assertTrue(frame.width >= 940 && frame.height >= 640, "Window too small: \(frame)")
}

step("2. Connect opens first with four harnesses, Refresh, Open oMLX, and expandable MCP tools") {
    let window = try mainWindow()
    try requireScreen("Connect", id: connectID, in: window)
    let frame = try bounds(of: window)
    for id in ["alloy.sidebar.nav.connect", "alloy.sidebar.nav.playground", refreshID, reviewID, openOMLXID] {
        try assertFits(findID(id, in: window), in: frame, vertically: true)
    }
    for harness in ["pi", "codex", "opencode", "claude"] {
        try assertFits(findID("alloy.connect.client.\(harness)", in: window), in: frame, vertically: true)
    }
    for harness in ["pi", "codex", "opencode"] {
        _ = try findID("alloy.connect.select.\(harness)", in: window)
    }
    let verifyID = "alloy.connect.mcp.verify"
    if !walkAX(window).contains(where: { $0.id == verifyID }) {
        try pressAX(findID("alloy.connect.mcp.inspectToggle", in: window))
    }
    try assertFits(findID(verifyID, in: window), in: frame)
}

step("3. Sidebar shows model selection, quick Load or Unload, and oMLX RAM without overflow") {
    let window = try mainWindow()
    let sidebar = try findID(sidebarID, in: window)
    let frame = try bounds(of: sidebar.el)
    let firstRow = try findAX("sidebar model row", in: sidebar.el) { $0.id.hasPrefix(modelRowPrefix) }
    let row = walkAX(sidebar.el).first {
        $0.id.hasPrefix(modelRowPrefix) && $0.id.dropFirst(modelRowPrefix.count) != (initialDefault ?? "")
    } ?? firstRow
    let modelID = row.id.dropFirst(modelRowPrefix.count)
    let action = try findID(modelActionPrefix + modelID, in: sidebar.el)
    try assertTrue(action.title.hasPrefix("Load") || action.title.hasPrefix("Unload"),
                   "Expected a Load or Unload action, saw '\(action.title)'")
    try assertTrue(!walkAX(row.el).contains { $0.id == action.id }, "Model action is nested inside selection")
    try assertFits(row, in: frame)
    try assertFits(action, in: frame)
    let footer = try findID(memoryFooterID, in: sidebar.el)
    try assertFits(footer, in: frame)
    try assertTrue(walkAX(footer.el).contains { $0.title.contains("oMLX RAM") }, "Missing oMLX RAM label")
    try pressAX(row)
}

step("4. Chat (⌘2) shows starter cards, executor menu, composer, and Template Inspector") {
    try sendKey("2")
    let window = try mainWindow()
    try requireScreen("Chat", id: chatID, in: window)
    let frame = try bounds(of: window)
    for id in [composerID, executorID, "alloy.chat.composer.send", "alloy.chat.header.inspectPrompt"] {
        try assertFits(findID(id, in: window), in: frame, vertically: true)
    }
    for index in 0..<3 {
        try assertFits(findID("alloy.chat.starter.\(index)", in: window), in: frame, vertically: true)
    }
}

step("5. Pi reveals Workspace and Direct hides it") {
    let window = try mainWindow()
    let workspaceID = "alloy.chat.workspace.menu"
    func executor(_ label: String) throws -> AXNode {
        try findAX("\(label) executor option", in: appAX) {
            $0.role == kAXMenuItemRole as String && ($0.title == label || $0.title.hasPrefix("\(label) ("))
        }
    }

    try pressAX(findID(executorID, in: window))
    for label in ["Direct", "Pi", "Codex", "OpenCode", "Claude"] { _ = try executor(label) }
    try pressAX(executor("Pi"))
    _ = try findID(workspaceID, in: window)
    try pressAX(findID(executorID, in: window))
    try pressAX(executor("Direct"))
    try waitForAX("Workspace remained visible after selecting Direct") {
        !walkAX(window).contains { $0.id == workspaceID }
    }
}

step("6. Command Palette (⌘K) moves selection on ↓, closes on Escape, and preserves an unsent draft") {
    let window = try mainWindow()
    let composer = try findID(composerID, in: window)
    let original = axString(composer.el, kAXValueAttribute) ?? ""
    func setDraft(_ value: String) throws {
        let field = try findID(composerID, in: window)
        let result = AXUIElementSetAttributeValue(field.el, kAXValueAttribute as CFString, value as CFString)
        try assertTrue(result == .success, "Could not edit Chat draft: AX error \(result.rawValue)")
    }
    let draft = "AX palette draft"
    try setDraft(draft)
    defer { try? setDraft(original) }
    try waitForAX("Chat draft did not appear") { axString(composer.el, kAXValueAttribute) == draft }

    try sendKey("k")
    let palette = try findID("alloy.palette.overlay", in: window)
    _ = try findID("alloy.palette.searchField", in: palette.el)
    func highlightedTitle() -> String? {
        walkAX(palette.el).first { axString($0.el, kAXValueAttribute) == "Highlighted" }?.title
    }
    try waitForAX("The palette did not expose a highlighted command") { highlightedTitle() != nil }
    let before = highlightedTitle()
    try sendKeyCode(125)
    try waitForAX("Down arrow did not move Command Palette selection") {
        highlightedTitle().map { $0 != before } ?? false
    }
    try sendKeyCode(53)
    try waitForAX("Command Palette stayed open after Escape") {
        !walkAX(window).contains { $0.id == palette.id }
    }
    let currentComposer = try findID(composerID, in: window)
    try assertTrue(axString(currentComposer.el, kAXValueAttribute) == draft, "Palette keys changed or sent the Chat draft")
    try assertTrue(!walkAX(window).contains { $0.id == "alloy.chat.composer.stop" }, "Palette keys started a Chat send")
}

step("7. Settings (⌘,) shows both cards without overflow and closes on ⌘W") {
    func settingsWindow() -> AXUIElement? {
        appWindows().first { window in
            walkAX(window).contains { $0.id == "alloy.settings.root" }
        }
    }
    try sendKey(",")
    try waitForAX("Settings window did not appear in Accessibility") { settingsWindow() != nil }
    guard let window = settingsWindow() else { throw TestFailure(description: "Missing Settings window") }
    let frame = try bounds(of: window)
    for title in ["oMLX Connection", "Harnesses & Workspace", "Apply & Reconnect", "Open oMLX"] {
        let node = try findAX("Settings control or heading '\(title)'", in: window) {
            $0.title.caseInsensitiveCompare(title) == .orderedSame
        }
        try assertFits(node, in: frame, vertically: true)
    }
    let nodes = walkAX(window)
    let controls = [kAXButtonRole, kAXTextFieldRole, kAXPopUpButtonRole, kAXCheckBoxRole]
    for node in nodes where controls.contains(node.role) && node.frame?.isEmpty == false {
        try assertFits(node, in: frame, vertically: true)
    }
    try sendKey("w")
    try waitForAX("Settings stayed open after ⌘W") { settingsWindow() == nil }
}

await step("8. Connect (⌘1) returns, and the live oMLX server default is unchanged") {
    try sendKey("1")
    try requireScreen("Connect", id: connectID, in: mainWindow())
    let finalDefault = try await fetchServerDefault()
    try assertTrue(finalDefault == initialDefault, "Server default changed from \(initialDefault ?? "none") to \(finalDefault ?? "none")")
    try assertTrue(!running.isTerminated, "Alloy quit during the walkthrough")
}

step("9. Connect and Chat controls fit at the 940×640 minimum") {
    let window = try mainWindow()
    let original = try bounds(of: window)
    let minimum = CGSize(width: 940, height: 640)
    let result = setAXSize(window, minimum)
    try assertTrue(result == .success, "Could not resize Alloy: AX error \(result.rawValue)")
    defer { setAXSize(window, original.size) }
    try waitForAX("Window did not reach its 940-point minimum width") {
        axFrame(window).map { abs($0.width - minimum.width) <= 2 } ?? false
    }
    let windowFrame = try bounds(of: window)
    // AppKit window bounds may include the title bar on top of the 640-point content area.
    try assertTrue(windowFrame.height >= minimum.height, "Window is below the minimum height")
    let visibleArea = CGRect(origin: windowFrame.origin, size: minimum)
    let screens = [
        ("1", "Connect", connectID, [openOMLXID, refreshID, reviewID, "alloy.connect.client.claude"]),
        ("2", "Chat", chatID, [openOMLXID, composerID, executorID, "alloy.chat.composer.send"]),
    ]
    for (shortcut, title, screenID, ids) in screens {
        try sendKey(shortcut)
        try requireScreen(title, id: screenID, in: window)
        for id in ids {
            let frame = title == "Connect" ? visibleArea : windowFrame
            try assertFits(findID(id, in: window), in: frame, vertically: true)
        }
        let sidebar = try findID(sidebarID, in: window)
        let sidebarFrame = try bounds(of: sidebar.el)
        for node in walkAX(sidebar.el) where node.id.hasPrefix(modelActionPrefix) {
            try assertFits(node, in: sidebarFrame)
        }
    }
}

print("All \(passed)/9 live macOS Accessibility checks passed.")
