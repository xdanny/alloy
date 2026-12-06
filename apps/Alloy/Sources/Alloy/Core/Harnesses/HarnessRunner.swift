import Darwin
import Foundation
import Synchronization

nonisolated enum ChatHarness: String, CaseIterable, Identifiable, Sendable, Codable {
    case direct, pi, codex, opencode, claude

    var id: String { rawValue }
    var isCLI: Bool { self != .direct }
    var executableName: String? { isCLI ? rawValue : nil }
    var connectTabID: String? { executableName }

    var label: String {
        switch self {
        case .direct: "Direct"
        case .pi: "Pi"
        case .codex: "Codex"
        case .opencode: "OpenCode"
        case .claude: "Claude"
        }
    }

    var protocolLabel: String {
        switch self {
        case .direct, .pi, .opencode: ChatEndpoint.chat.path
        case .codex: ChatEndpoint.responses.path
        case .claude: ChatEndpoint.messages.path
        }
    }

    var candidatePaths: [String] {
        switch self {
        case .direct: []
        case .pi, .codex: ["/opt/homebrew/bin/\(rawValue)", "/usr/local/bin/\(rawValue)", "~/.local/bin/\(rawValue)"]
        case .opencode: ["~/.opencode/bin/opencode", "/opt/homebrew/bin/opencode", "~/.local/bin/opencode"]
        case .claude: ["~/.local/bin/claude", "~/.claude/local/claude", "/opt/homebrew/bin/claude"]
        }
    }

    var installHint: String? {
        switch self {
        case .direct: nil
        case .pi: "npm install -g @earendil-works/pi-coding-agent"
        case .codex: "npm install -g @openai/codex"
        case .opencode: "curl -fsSL https://opencode.ai/install | bash"
        case .claude: "npm install -g @anthropic-ai/claude-code"
        }
    }
}

nonisolated struct HarnessToolEvent: Sendable, Equatable, Identifiable {
    enum Status: Sendable, Equatable { case running, completed, error }

    var id: String
    var name: String
    var arguments: String
    var output: String?
    var status: Status
    var durationMs: Int?

    var toolCall: ChatToolCall { ChatToolCall(id: id, name: name, arguments: arguments) }
}

nonisolated struct HarnessRunSnapshot: Sendable, Equatable {
    var content = ""
    var reasoning = ""
    var toolCalls: [HarnessToolEvent] = []
    var usage: ChatUsage?
    var elapsed: TimeInterval = 0
    var firstOutput: TimeInterval?
    var stderrTail = ""
    var diagnostics: [String] = []
    var exitCode: Int32?
    var terminalError: String?
    var finished = false
    var sessionID: String? = nil
}

nonisolated struct HarnessSessionConfig: Sendable, Equatable {
    let sessionDirectory: String
    let sessionID: String?
    let isResume: Bool
}

nonisolated final class HarnessSessionHandle: @unchecked Sendable {
    let harness: ChatHarness
    let modelID: String
    let workingDirectory: String?
    let endpointGeneration: Int
    let sessionDirectory: String

    private struct State {
        var sessionID: String
        var cleanedUp: Bool
        var turnCount = 0
    }

    private let state: Mutex<State>

    var sessionID: String { state.withLock { $0.sessionID } }
    var turnCount: Int { state.withLock { $0.turnCount } }

    init(harness: ChatHarness, modelID: String, workingDirectory: String?, endpointGeneration: Int) {
        self.harness = harness
        self.modelID = modelID
        self.workingDirectory = workingDirectory
        self.endpointGeneration = endpointGeneration
        let id = UUID().uuidString.lowercased()
        sessionDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("alloy-harness-session-\(id)", isDirectory: true).path
        let created = mkdir(sessionDirectory, 0o700) == 0
        // Pi and Claude can accept a caller-assigned ID. Codex and OpenCode assign their own.
        state = Mutex(State(sessionID: harness == .pi || harness == .claude ? id : "", cleanedUp: !created))
    }

    func nextConfig() -> HarnessSessionConfig {
        state.withLock {
            HarnessSessionConfig(
                sessionDirectory: sessionDirectory, sessionID: $0.sessionID.isEmpty ? nil : $0.sessionID,
                isResume: $0.turnCount > 0
            )
        }
    }

    func recordCompletedTurn(snapshotSessionID: String?) {
        state.withLock {
            guard !$0.cleanedUp else { return }
            if let snapshotSessionID, !snapshotSessionID.isEmpty { $0.sessionID = snapshotSessionID }
            $0.turnCount += 1
        }
    }

    func matches(harness: ChatHarness, modelID: String, workingDirectory: String?, endpointGeneration: Int) -> Bool {
        self.harness == harness && self.modelID == modelID && self.workingDirectory == workingDirectory
            && self.endpointGeneration == endpointGeneration && state.withLock { !$0.cleanedUp }
    }

    func cleanup() {
        state.withLock {
            guard !$0.cleanedUp else { return }
            try? FileManager.default.removeItem(atPath: sessionDirectory)
            $0.cleanedUp = true
        }
    }

    deinit { cleanup() }
}

nonisolated struct HarnessLaunchPlan: Sendable, Equatable {
    let harness: ChatHarness
    let executable: String
    let arguments: [String]
    let environment: [String: String]
    let workingDirectory: String
    let runDirectory: String
    let filesToWrite: [String: Data]
    let promptStdin: Data
    var sessionDirectory: String? = nil

    /// The caller supplies a unique, uncreated run directory. A missing working directory selects its private work folder.
    static func build(
        harness: ChatHarness, executable: String, model: ModelEntry, baseURL: URL, apiKey: String?,
        prompt: String, workingDirectory: String? = nil, runDirectory: String, thinkingLevel: String? = nil,
        opencodeCacheDirectory: String? = nil, session: HarnessSessionConfig? = nil,
        baseEnvironment: [String: String]
    ) throws -> HarnessLaunchPlan {
        guard executable.hasPrefix("/"), runDirectory.hasPrefix("/"),
              workingDirectory?.hasPrefix("/") ?? true,
              opencodeCacheDirectory?.hasPrefix("/") ?? true,
              session.map({ $0.sessionDirectory.hasPrefix("/") && !$0.sessionDirectory.utf8.contains(0) }) ?? true else {
            throw HarnessRunError.invalid("The executable and harness directories must use absolute paths.")
        }
        let sessionID = session?.sessionID.flatMap { $0.isEmpty ? nil : $0 }
        if let sessionID, sessionID.hasPrefix("-") || sessionID.contains("/") || sessionID.utf8.contains(0) {
            throw HarnessRunError.invalid("Invalid harness session ID.")
        }

        guard var url = URLComponents(url: baseURL, resolvingAgainstBaseURL: true),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else {
            throw HarnessRunError.invalid("The oMLX base URL must be an HTTP(S) URL without credentials, query, or fragment.")
        }
        var path = url.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        if path.hasSuffix("/v1") { path.removeLast(3) }
        url.percentEncodedPath = path
        guard let rootURL = url.string else { throw HarnessRunError.invalid("Invalid oMLX base URL.") }
        let apiURL = rootURL + "/v1"

        let run = URL(fileURLWithPath: runDirectory, isDirectory: true).standardizedFileURL
        let sessionRoot = session.map { URL(fileURLWithPath: $0.sessionDirectory, isDirectory: true).standardizedFileURL }
        let resume = session?.isResume == true
        let work = run.appendingPathComponent("work").path
        let cwd = workingDirectory ?? sessionRoot?.appendingPathComponent("work").path ?? work
        let key = apiKey.flatMap { $0.isEmpty ? nil : $0 } ?? "omlx-local"
        var environment = baseEnvironment.filter { name, _ in
            name == "PATH" || name == "LANG" || name == "USER" || name.hasPrefix("LC_")
        }
        environment["PATH"] = environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        for (name, relative) in [
            "HOME": "home", "TMPDIR": "tmp", "XDG_CONFIG_HOME": "xdg/config", "XDG_DATA_HOME": "xdg/data",
            "XDG_CACHE_HOME": "xdg/cache", "XDG_STATE_HOME": "xdg/state",
        ] {
            environment[name] = run.appendingPathComponent(relative).path
        }
        environment["NO_PROXY"] = "127.0.0.1,localhost"
        environment["OMLX_API_KEY"] = key
        var arguments: [String]
        var files: [String: Data] = [:]
        let capabilities = HarnessModelCapabilities(model)

        switch harness {
        case .direct:
            throw HarnessRunError.invalid("Direct chat does not launch a CLI.")
        case .pi:
            let agent = run.appendingPathComponent("pi").path
            arguments = ["--agent-dir", agent, "--print", "--mode", "json"]
            if let sessionRoot {
                arguments += ["--session-dir", sessionRoot.appendingPathComponent("pi-sessions").path]
                if let sessionID { arguments += ["--session-id", sessionID] }
            } else {
                arguments.append("--no-session")
            }
            arguments += [
                "--offline",
                "--no-approve", "--no-extensions", "--no-mcp", "--no-skills", "--no-prompt-templates",
                "--no-themes", "--no-context-files", "--tools", "read,grep,find,ls",
                "--provider", "omlx", "--model", model.id,
            ]
            if let level = thinkingLevel?.lowercased(), let mapping = capabilities.piThinkingMap[level],
               !mapping.isNull {
                arguments += ["--thinking", level]
            }
            let config: JSONValue = .object(["providers": .object(["omlx": .object([
                "baseUrl": .string(apiURL), "api": "openai-completions",
                "apiKey": "$OMLX_API_KEY", "authHeader": true, "models": .array([capabilities.piModel]),
            ])])])
            files[agent + "/models.json"] = try JSONEncoder().encode(config)
        case .codex:
            environment["CODEX_HOME"] = (sessionRoot ?? run).appendingPathComponent("codex").path
            arguments = resume ? ["exec", "resume", "--json"] : ["exec", "--json"]
            if sessionRoot == nil { arguments.append("--ephemeral") }
            arguments += ["--ignore-user-config", "--ignore-rules", "--skip-git-repo-check"]
            if !resume { arguments += ["--color", "never", "--sandbox", "read-only", "-C", cwd] }
            arguments += ["-m", model.id, "-c", #"approval_policy="never""#]
            if resume { arguments += ["-c", #"sandbox_mode="read-only""#] }
            arguments += [
                "-c", #"web_search="disabled""#,
                "-c", #"shell_environment_policy.inherit="none""#, "-c", #"model_provider="omlx""#,
                "-c", #"model_providers.omlx.name="oMLX""#,
                "-c", "model_providers.omlx.base_url=\(JSONValue(apiURL).compactString)",
                "-c", #"model_providers.omlx.env_key="OMLX_API_KEY""#,
                "-c", #"model_providers.omlx.wire_api="responses""#,
                "-c", "model_providers.omlx.requires_openai_auth=false",
            ]
            if let context = model.contextWindow, context > 0 {
                arguments += ["-c", "model_context_window=\(context)"]
            }
            if resume { arguments.append(sessionID ?? "--last") }
            arguments.append("-")
        case .opencode:
            if let sessionRoot {
                environment["XDG_DATA_HOME"] = sessionRoot.appendingPathComponent("xdg/data").path
                environment["XDG_STATE_HOME"] = sessionRoot.appendingPathComponent("xdg/state").path
            }
            if let cacheDir = opencodeCacheDirectory {
                environment["XDG_CACHE_HOME"] = cacheDir
            }
            arguments = [
                "run", "--pure", "--format", "json", "--thinking", "--title", "Alloy harness test",
                "--dir", cwd, "--model", "omlx/" + model.id,
            ]
            if resume { arguments += sessionID.map { ["--session", $0] } ?? ["--continue"] }
            let config: JSONValue = .object([
                "enabled_providers": .array(["omlx"]), "share": "disabled", "autoupdate": false,
                "mcp": .object([:]), "lsp": false, "formatter": false,
                "permission": .object(["*": "deny", "read": "allow", "glob": "allow", "grep": "allow", "list": "allow"]),
                "provider": .object(["omlx": .object([
                    "npm": "@ai-sdk/openai-compatible", "name": "oMLX",
                    "options": .object(["baseURL": .string(apiURL), "apiKey": "{env:OMLX_API_KEY}"]),
                    "models": .object([model.id: capabilities.openCodeModel]),
                ])]),
            ])
            let encoder = JSONEncoder()
            // OpenCode matches permission rules in reverse order. Keep the catch-all rule first.
            encoder.outputFormatting = .sortedKeys
            environment["OPENCODE_CONFIG_CONTENT"] = String(decoding: try encoder.encode(config), as: UTF8.self)
            for flag in [
                "PROJECT_CONFIG", "DEFAULT_PLUGINS", "MODELS_FETCH", "AUTOUPDATE", "SHARE",
                "LSP_DOWNLOAD", "CLAUDE_CODE",
            ] {
                environment["OPENCODE_DISABLE_" + flag] = "1"
            }
        case .claude:
            arguments = [
                "--bare", "--print", "--verbose", "--input-format", "text", "--output-format", "stream-json",
                "--include-partial-messages",
            ]
            if sessionRoot == nil { arguments.append("--no-session-persistence") }
            arguments += [
                "--strict-mcp-config", "--no-chrome",
                "--model", model.id, "--permission-mode", "dontAsk",
                "--tools", "Read,Glob,Grep", "--allowedTools", "Read,Glob,Grep",
            ]
            environment["CLAUDE_CONFIG_DIR"] = (sessionRoot ?? run).appendingPathComponent("claude").path
            if let sessionRoot {
                environment["HOME"] = sessionRoot.appendingPathComponent("home").path
                if resume {
                    arguments += sessionID.map { ["--resume", $0] } ?? ["--continue"]
                } else if let sessionID, UUID(uuidString: sessionID) != nil {
                    arguments += ["--session-id", sessionID]
                }
            }
            environment["ANTHROPIC_BASE_URL"] = rootURL
            environment["ANTHROPIC_API_KEY"] = key
            for name in [
                "ANTHROPIC_MODEL", "ANTHROPIC_DEFAULT_OPUS_MODEL", "ANTHROPIC_DEFAULT_SONNET_MODEL",
                "ANTHROPIC_DEFAULT_HAIKU_MODEL", "CLAUDE_CODE_SUBAGENT_MODEL",
            ] {
                environment[name] = model.id
            }
            environment["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] = "1"
            environment["CLAUDE_CODE_ATTRIBUTION_HEADER"] = "0"
        }
        return HarnessLaunchPlan(
            harness: harness, executable: executable, arguments: arguments, environment: environment,
            workingDirectory: harness == .opencode ? work : cwd, runDirectory: run.path,
            filesToWrite: files, promptStdin: Data(prompt.utf8), sessionDirectory: sessionRoot?.path
        )
    }
}

nonisolated private struct HarnessModelCapabilities {
    let id: String
    let context: Int
    let maxTokens: Int
    let reasoning: Bool
    let piThinkingMap: [String: JSONValue]
    let piCompat: JSONValue?

    init(_ model: ModelEntry) {
        id = model.id
        let knownContext = model.contextWindow ?? 0
        let context = knownContext > 0 ? knownContext : 262_144
        self.context = context
        let knownOutput = model.setting("max_tokens")?.int ?? 0
        let output = knownOutput > 0 ? knownOutput : (context >= 131_072 ? 65_536 : max(4096, context / 4))
        maxTokens = min(output, context)

        let levels = Set(model.reasoningEffortOptions.map { $0.lowercased() })
        let qwen4 = id.lowercased().contains("qwen4")
        reasoning = qwen4 || model.thinkingDefault != nil || !levels.isEmpty || !model.thinkingModes.isEmpty
        guard reasoning else {
            piThinkingMap = [:]
            piCompat = nil
            return
        }

        let supported = qwen4 ? Set(["low", "medium", "high", "xhigh"])
            : (levels.isEmpty ? Set(["low", "medium", "high"]) : levels)
        var thinkingMap: [String: JSONValue] = ["off": "off"]
        for level in ["minimal", "low", "medium", "high", "xhigh", "max"] {
            thinkingMap[level] = supported.contains(level) ? .string(level) : .null
        }
        piThinkingMap = thinkingMap

        let supportsEffort = qwen4 || !levels.isEmpty
        var kwargs: [String: JSONValue] = ["enable_thinking": .object(["$var": "thinking.enabled"])]
        if supportsEffort {
            kwargs["reasoning_effort"] = .object(["$var": "thinking.effort", "omitWhenOff": true])
        }
        if model.setting("preserve_thinking")?.bool ?? model.preserveThinkingDefault ?? qwen4 {
            kwargs["preserve_thinking"] = true
        }
        piCompat = .object([
            "supportsReasoningEffort": .bool(supportsEffort), "thinkingFormat": "chat-template",
            "chatTemplateKwargs": .object(kwargs),
        ])
    }

    var piModel: JSONValue {
        let contextLabel = context < 1_048_576 ? "\(context / 1024)K" : "\(context / 1_048_576)M"
        var entry: [String: JSONValue] = [
            "id": .string(id), "name": .string("\(id) (\(contextLabel))"),
            "input": .array(["text"]), "contextWindow": JSONValue(context), "maxTokens": JSONValue(maxTokens),
            "reasoning": .bool(reasoning), "cost": .object(["input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0]),
        ]
        if let piCompat {
            entry["compat"] = piCompat
            entry["thinkingLevelMap"] = .object(piThinkingMap)
        }
        return .object(entry)
    }

    var openCodeModel: JSONValue {
        .object([
            "name": .string(id), "tool_call": true, "reasoning": .bool(reasoning),
            "modalities": .object(["input": .array(["text"]), "output": .array(["text"])]),
            "limit": .object(["context": JSONValue(context), "output": JSONValue(maxTokens)]),
        ])
    }
}

nonisolated private enum HarnessRunError: LocalizedError {
    case invalid(String)
    case system(String, Int32)

    var errorDescription: String? {
        switch self {
        case .invalid(let message): message
        case .system(let operation, let code): "\(operation): \(String(cString: strerror(code)))"
        }
    }
}

// MARK: - JSONL events

nonisolated struct HarnessEventReducer: Sendable {
    private enum Block: Sendable {
        case text(String), reasoning(String), tool(String)
    }

    private let harness: ChatHarness
    private var lineBuffer = Data()
    private var messageOrder: [String] = []
    private var messages: [String: [Int: Block]] = [:]
    private var toolOrder: [String] = []
    private var tools: [String: HarnessToolEvent] = [:]
    private var usageByMessage: [String: ChatUsage] = [:]
    private var finalUsage: ChatUsage?
    private var diagnostics: [String] = []
    private var terminalError: String?
    private var sessionID: String?
    private var fallbackText = ""
    private var piMessage = 0
    private var piMessageEnded = false
    private var piPendingError: String?
    private var codexPendingError: String?
    private var openCodeStepCompleted = false
    private var claudeMessage = "claude-initial"
    private var claudeMessageAliases: [String: String] = [:]
    private var claudePendingBlock: [String: Int] = [:]
    private var claudeAssistantEvents: Set<String> = []

    init(harness: ChatHarness) { self.harness = harness }

    /// Keep bytes intact until a whole line is available, including UTF-8 split across reads.
    mutating func feed(_ chunk: Data) -> [Data] {
        var lines: [Data] = []
        var remaining = chunk[...]
        while let newline = remaining.firstIndex(of: 0x0A) {
            lineBuffer.append(contentsOf: remaining[..<newline])
            if let line = finish() { lines.append(line) }
            remaining = remaining[remaining.index(after: newline)...]
        }
        lineBuffer.append(contentsOf: remaining)
        return lines
    }

    mutating func finish() -> Data? {
        if lineBuffer.last == 0x0D { lineBuffer.removeLast() }
        defer { lineBuffer = Data() }
        return lineBuffer.isEmpty ? nil : lineBuffer
    }

    mutating func consume(_ line: Data) {
        guard let event = try? JSONValue.parse(line), let type = event["type"]?.string else {
            let text = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { note("Unrecognized \(harness.label) output: \(text)") }
            return
        }
        switch harness {
        case .direct: break
        case .pi:
            recordSessionID(event["session_id"], event["sessionId"], sessionID == nil ? event["id"] : nil)
            reducePi(type, event)
        case .codex:
            recordSessionID(type == "thread.started" ? event["thread_id"] : nil, event["session_id"])
            reduceCodex(type, event)
        case .opencode:
            recordSessionID(event["sessionID"], event["part"]?["sessionID"])
            reduceOpenCode(type, event)
        case .claude:
            recordSessionID(event["session_id"])
            reduceClaude(type, event)
        }
    }

    private mutating func recordSessionID(_ values: JSONValue?...) {
        if let id = values.lazy.compactMap({ $0?.string }).first(where: { !$0.isEmpty }) { sessionID = id }
    }

    func snapshot(
        elapsed: TimeInterval = 0, firstOutput: TimeInterval? = nil, stderrTail: String = "",
        exitCode: Int32? = nil, failure: String? = nil, finished: Bool = false
    ) -> HarnessRunSnapshot {
        var content = ""
        var reasoning = ""
        for id in messageOrder {
            guard let blocks = messages[id] else { continue }
            for index in blocks.keys.sorted() {
                switch blocks[index] {
                case .text(let text): content += text
                case .reasoning(let text): reasoning += text
                case .tool, nil: break
                }
            }
        }
        var error = failure ?? terminalError
        if finished, error == nil {
            switch harness {
            case .pi: error = piPendingError
            case .codex: error = codexPendingError
            default: break
            }
            if error == nil, let exitCode, exitCode != 0 {
                error = "\(harness.label) exited with status \(exitCode)."
            }
            if error == nil, harness == .opencode, !openCodeStepCompleted {
                error = "OpenCode exited before completing a step."
            }
        }
        return HarnessRunSnapshot(
            content: content.isEmpty ? fallbackText : content, reasoning: reasoning,
            toolCalls: toolOrder.compactMap { tools[$0] }, usage: finalUsage ?? totalUsage,
            elapsed: elapsed, firstOutput: firstOutput, stderrTail: stderrTail, diagnostics: diagnostics,
            exitCode: exitCode, terminalError: error, finished: finished, sessionID: sessionID
        )
    }

    private mutating func setMessage(_ id: String, _ blocks: [Int: Block]) {
        if messages[id] == nil { messageOrder.append(id) }
        messages[id] = blocks
    }

    private mutating func setBlock(_ id: String, _ index: Int, _ block: Block) {
        if messages[id] == nil { messageOrder.append(id) }
        messages[id, default: [:]][index] = block
    }

    private mutating func setText(_ id: String, _ index: Int, _ text: String, reasoning: Bool, append: Bool = false) {
        var value = text
        if append {
            switch messages[id]?[index] {
            case .text(let old) where !reasoning: value = old + text
            case .reasoning(let old) where reasoning: value = old + text
            default: break
            }
        }
        setBlock(id, index, reasoning ? .reasoning(value) : .text(value))
    }

    private mutating func mergeTool(
        _ id: String, name: String? = nil, arguments: String? = nil, output: String? = nil,
        status: HarnessToolEvent.Status? = nil, duration: Int? = nil
    ) {
        guard !id.isEmpty else { return }
        if tools[id] == nil {
            toolOrder.append(id)
            tools[id] = HarnessToolEvent(id: id, name: "Tool", arguments: "", status: .running)
        }
        if let name { tools[id]?.name = name }
        if let arguments { tools[id]?.arguments = arguments }
        if let output { tools[id]?.output = output }
        // Final assistant snapshots can repeat a tool call after the result has already arrived.
        if let status, status != .running || tools[id]?.status == .running { tools[id]?.status = status }
        if let duration { tools[id]?.durationMs = duration }
    }

    private mutating func appendToolArguments(_ message: String, _ index: Int, _ delta: String) {
        guard case .tool(let id) = messages[message]?[index] else { return }
        let current = tools[id]?.arguments ?? ""
        tools[id]?.arguments = (current == "{}" ? "" : current) + delta
    }

    private mutating func setAssistantBlocks(_ id: String, _ content: [JSONValue]) {
        var blocks: [Int: Block] = [:]
        for (index, block) in content.enumerated() { blocks[index] = assistantBlock(block) }
        setMessage(id, blocks)
    }

    private mutating func assistantBlock(_ block: JSONValue) -> Block? {
        switch block["type"]?.string {
        case "text": return block["text"]?.string.map(Block.text)
        case "thinking": return block["thinking"]?.string.map(Block.reasoning)
        case "toolCall", "tool_use":
            guard let callID = block["id"]?.string else { return nil }
            mergeTool(callID, name: block["name"]?.string, arguments: Self.text(block["arguments"] ?? block["input"]))
            return .tool(callID)
        default: return nil
        }
    }

    private mutating func note(_ message: String) {
        guard diagnostics.last != message else { return }
        if diagnostics.count == 32 { diagnostics.removeFirst() }
        diagnostics.append(message)
    }

    private mutating func fail(_ message: String) {
        if terminalError == nil { terminalError = message }
        note(message)
    }

    private static func text(_ value: JSONValue?) -> String? {
        guard let value, !value.isNull else { return nil }
        return value.string ?? value.compactString
    }

    private static func output(_ value: JSONValue?) -> String? {
        if let blocks = value?.array {
            let text = blocks.compactMap { $0["text"]?.string ?? $0.string }
            if !text.isEmpty { return text.joined(separator: "\n") }
        }
        return text(value)
    }

    private static func errorMessage(_ value: JSONValue?) -> String? {
        guard let value, !value.isNull else { return nil }
        if let text = value.string { return text.isEmpty ? nil : text }
        if let list = value.array {
            let messages = list.compactMap { errorMessage($0) }
            return messages.isEmpty ? nil : messages.joined(separator: "\n")
        }
        return errorMessage(value["message"]) ?? errorMessage(value["data"])
            ?? errorMessage(value["error"]) ?? errorMessage(value["errorMessage"]) ?? value["name"]?.string
    }

    private static func integer(_ value: JSONValue?) -> Int? {
        guard let number = value?.double, number >= 0 else { return nil }
        return Int(exactly: number)
    }

    private static func add(_ left: Int, _ right: Int) -> Int {
        let sum = left.addingReportingOverflow(right)
        return sum.overflow ? Int.max : sum.partialValue
    }

    private var totalUsage: ChatUsage? {
        guard !usageByMessage.isEmpty else { return nil }
        return usageByMessage.values.reduce(into: ChatUsage()) { total, next in
            total.promptTokens = Self.add(total.promptTokens, next.promptTokens)
            total.completionTokens = Self.add(total.completionTokens, next.completionTokens)
            total.cachedTokens = Self.add(total.cachedTokens, next.cachedTokens)
            if let reasoning = next.reasoningTokens {
                total.reasoningTokens = Self.add(total.reasoningTokens ?? 0, reasoning)
            }
        }
    }

    // MARK: Pi

    private mutating func reducePi(_ type: String, _ event: JSONValue) {
        switch type {
        case "message_start" where event["message"]?["role"]?.string == "assistant":
            beginPiMessage()
        case "message_update":
            if piMessageEnded { beginPiMessage() }
            let messageID = String(piMessage)
            if let usage = event["usage"] { recordPiUsage(messageID, usage) }
            if let update = event["assistantMessageEvent"] { reducePiDelta(messageID, update) }
        case "message_end" where event["message"]?["role"]?.string == "assistant":
            if let message = event["message"] { finishPiMessage(String(piMessage), message) }
        case "tool_execution_start", "tool_execution_update", "tool_execution_end":
            guard let id = event["toolCallId"]?.string else { return }
            let result = event["result"] ?? event["partialResult"]
            let output = Self.output(result?["content"] ?? result)
            let status: HarnessToolEvent.Status = type == "tool_execution_end"
                ? (event["isError"]?.bool == true ? .error : .completed) : .running
            mergeTool(id, name: event["toolName"]?.string, arguments: Self.text(event["args"]),
                      output: output, status: status, duration: Self.integer(event["durationMs"]))
        case "agent_end":
            let assistant = event["messages"]?.array?.filter { $0["role"]?.string == "assistant" } ?? []
            // Older reporters can supply assistant text only in the agent snapshot.
            if messages.isEmpty {
                for (index, message) in assistant.enumerated() { finishPiMessage(String(index), message) }
            }
            if event["willRetry"]?.bool == true { piPendingError = nil }
        case "agent_settled":
            if let piPendingError { fail(piPendingError) }
            else if event["aborted"]?.bool == true { fail("Pi aborted the run.") }
        case "error":
            fail(Self.errorMessage(event) ?? "Pi reported an error.")
        default: break
        }
    }

    private mutating func beginPiMessage() {
        piMessage += 1
        piMessageEnded = false
        piPendingError = nil
    }

    private mutating func finishPiMessage(_ id: String, _ message: JSONValue) {
        if let content = message["content"]?.array { setAssistantBlocks(id, content) }
        if let usage = message["usage"] { recordPiUsage(id, usage) }
        switch message["stopReason"]?.string {
        case "error", "aborted":
            let error = Self.errorMessage(message["errorMessage"]) ?? "Pi ended with \(message["stopReason"]?.string ?? "an error")."
            piPendingError = error
            note(error)
        default:
            piPendingError = nil
        }
        piMessageEnded = true
    }

    private mutating func reducePiDelta(_ message: String, _ event: JSONValue) {
        let index = Self.integer(event["contentIndex"]) ?? 0
        switch event["type"]?.string {
        case "text_delta", "thinking_delta":
            let reasoning = event["type"]?.string == "thinking_delta"
            if let delta = event["delta"]?.string { setText(message, index, delta, reasoning: reasoning, append: true) }
        case "text_end", "thinking_end":
            let reasoning = event["type"]?.string == "thinking_end"
            if let text = event["content"]?.string { setText(message, index, text, reasoning: reasoning) }
        case "toolcall_start":
            let partial = event["partial"]?["content"]?[index]
            if let id = event["id"]?.string ?? partial?["id"]?.string {
                mergeTool(id, name: event["toolName"]?.string ?? partial?["name"]?.string)
                setBlock(message, index, .tool(id))
            }
        case "toolcall_delta":
            if let delta = event["delta"]?.string { appendToolArguments(message, index, delta) }
        case "toolcall_end":
            if let tool = event["toolCall"], let id = tool["id"]?.string {
                mergeTool(id, name: tool["name"]?.string, arguments: Self.text(tool["arguments"]))
                setBlock(message, index, .tool(id))
            }
        case "error":
            let error = Self.errorMessage(event["error"]) ?? Self.errorMessage(event["reason"]) ?? "Pi reported a provider error."
            piPendingError = error
            note(error)
        default: break
        }
    }

    private mutating func recordPiUsage(_ id: String, _ usage: JSONValue) {
        let cached = Self.integer(usage["cacheRead"]) ?? 0
        let written = Self.integer(usage["cacheWrite"]) ?? 0
        let input = Self.integer(usage["input"]) ?? 0
        usageByMessage[id] = ChatUsage(
            promptTokens: Self.add(input, Self.add(cached, written)),
            completionTokens: Self.integer(usage["output"]) ?? 0, cachedTokens: cached,
            reasoningTokens: Self.integer(usage["reasoning"])
        )
    }

    // MARK: Codex

    private mutating func reduceCodex(_ type: String, _ event: JSONValue) {
        switch type {
        case "item.started", "item.updated", "item.completed":
            if let item = event["item"] { reduceCodexItem(item, completed: type == "item.completed") }
        case "turn.completed":
            codexPendingError = nil
            if let usage = event["usage"] {
                finalUsage = ChatUsage(
                    promptTokens: Self.integer(usage["input_tokens"]) ?? 0,
                    completionTokens: Self.integer(usage["output_tokens"]) ?? 0,
                    cachedTokens: Self.integer(usage["cached_input_tokens"]) ?? 0,
                    reasoningTokens: Self.integer(usage["reasoning_output_tokens"])
                        ?? Self.integer(usage["output_tokens_details"]?["reasoning_tokens"])
                )
            }
        case "turn.failed":
            fail(Self.errorMessage(event["error"]) ?? Self.errorMessage(event) ?? "Codex could not complete the turn.")
        case "error":
            let error = Self.errorMessage(event) ?? "Codex reported an error."
            note(error)
            codexPendingError = error
        default: break
        }
    }

    private mutating func reduceCodexItem(_ item: JSONValue, completed: Bool) {
        guard let id = item["id"]?.string, let kind = item["type"]?.string else { return }
        switch kind {
        case "agent_message", "reasoning":
            if let text = item["text"]?.string { setText(id, 0, text, reasoning: kind == "reasoning") }
        case "error":
            if let message = Self.errorMessage(item) { note(message) }
        case "command_execution", "file_change", "mcp_tool_call", "dynamic_tool_call", "web_search", "collab_tool_call", "image_view":
            let name: String
            let arguments: String?
            switch kind {
            case "command_execution": (name, arguments) = ("Command", item["command"]?.string)
            case "file_change": (name, arguments) = ("File changes", Self.text(item["changes"]))
            case "web_search": (name, arguments) = ("Web search", item["query"]?.string)
            default: (name, arguments) = (item["tool"]?.string ?? kind, Self.text(item["arguments"]))
            }
            let exitCode = item["exit_code"]?.double
            let status: HarnessToolEvent.Status
            switch item["status"]?.string {
            case "failed", "error", "declined", "interrupted": status = .error
            case "completed": status = exitCode.map { $0 != 0 } == true ? .error : .completed
            default: status = completed ? .completed : .running
            }
            let output = item["aggregated_output"]?.string ?? Self.errorMessage(item["error"])
                ?? Self.output(item["result"]?["content"] ?? item["result"] ?? item["output"])
            mergeTool(id, name: name, arguments: arguments, output: output, status: status,
                      duration: Self.integer(item["duration_ms"]))
        default: break
        }
    }

    // MARK: OpenCode

    private mutating func reduceOpenCode(_ type: String, _ event: JSONValue) {
        let part = event["part"]
        switch type {
        case "text", "reasoning":
            if let id = part?["id"]?.string, let text = part?["text"]?.string {
                setText(id, 0, text, reasoning: type == "reasoning")
            }
        case "tool_use":
            guard let id = part?["callID"]?.string ?? part?["id"]?.string else { return }
            let state = part?["state"]
            let status: HarnessToolEvent.Status
            switch state?["status"]?.string {
            case "error": status = .error
            case "completed": status = .completed
            default: status = .running
            }
            let duration: Int?
            if let start = Self.integer(state?["time"]?["start"]), let end = Self.integer(state?["time"]?["end"]), end >= start {
                duration = end - start
            } else {
                duration = nil
            }
            mergeTool(id, name: part?["tool"]?.string, arguments: Self.text(state?["input"] ?? state?["raw"]),
                      output: Self.errorMessage(state?["error"]) ?? Self.output(state?["output"]),
                      status: status, duration: duration)
        case "step_finish":
            openCodeStepCompleted = true
            if let id = part?["id"]?.string, let tokens = part?["tokens"] {
                let read = Self.integer(tokens["cache"]?["read"]) ?? 0
                let write = Self.integer(tokens["cache"]?["write"]) ?? 0
                let input = Self.integer(tokens["input"]) ?? 0
                usageByMessage[id] = ChatUsage(
                    promptTokens: Self.add(input, Self.add(read, write)),
                    completionTokens: Self.integer(tokens["output"]) ?? 0, cachedTokens: read,
                    reasoningTokens: Self.integer(tokens["reasoning"])
                )
            }
        case "error":
            fail(Self.errorMessage(event["error"]) ?? Self.errorMessage(event) ?? "OpenCode reported an error.")
        default: break
        }
    }

    // MARK: Claude Code

    private mutating func reduceClaude(_ type: String, _ event: JSONValue) {
        switch type {
        case "stream_event":
            if let nested = event["event"] { reduceClaudeStream(nested, wrapperID: event["api_message_id"]?.string) }
        case "assistant":
            guard let message = event["message"] else { return }
            if let uuid = event["uuid"]?.string, !claudeAssistantEvents.insert(uuid).inserted { return }
            let rawID = message["id"]?.string ?? claudeMessage
            let id = claudeMessageAliases[rawID] ?? rawID
            if let content = message["content"]?.array {
                if content.count == 1, let json = content.first, let block = assistantBlock(json) {
                    // Claude emits the complete block between its deltas and content_block_stop.
                    let index = claudePendingBlock.removeValue(forKey: id) ?? ((messages[id]?.keys.max() ?? -1) + 1)
                    setBlock(id, index, block)
                } else if !content.isEmpty {
                    claudePendingBlock.removeValue(forKey: id)
                    setAssistantBlocks(id, content)
                }
            }
            if let usage = message["usage"] { recordClaudeUsage(id, usage) }
            if let error = Self.errorMessage(event["error"]) { note(error) }
        case "user":
            for block in event["message"]?["content"]?.array ?? [] where block["type"]?.string == "tool_result" {
                if let id = block["tool_use_id"]?.string {
                    mergeTool(id, output: Self.output(block["content"]),
                              status: block["is_error"]?.bool == true ? .error : .completed)
                }
            }
        case "result":
            if let usage = event["usage"], usage.object != nil { finalUsage = Self.claudeUsage(usage) }
            let subtype = event["subtype"]?.string
            if event["is_error"]?.bool == true || subtype?.hasPrefix("error") == true {
                fail(Self.errorMessage(event["errors"]) ?? Self.errorMessage(event["result"])
                      ?? Self.errorMessage(event["error"]) ?? subtype ?? "Claude reported an error.")
            } else {
                fallbackText = event["result"]?.string ?? ""
            }
        case "error":
            fail(Self.errorMessage(event) ?? "Claude reported an error.")
        default: break
        }
    }

    private mutating func reduceClaudeStream(_ event: JSONValue, wrapperID: String?) {
        let wrappedMessage = wrapperID.map { claudeMessageAliases[$0] ?? $0 }
        let message = wrappedMessage ?? claudeMessage
        let index = Self.integer(event["index"]) ?? 0
        switch event["type"]?.string {
        case "message_start":
            claudeMessage = event["message"]?["id"]?.string ?? message
            if let wrapperID { claudeMessageAliases[wrapperID] = claudeMessage }
            if let usage = event["message"]?["usage"] { recordClaudeUsage(claudeMessage, usage) }
        case "content_block_start":
            claudePendingBlock[message] = index
            let block = event["content_block"]
            switch block?["type"]?.string {
            case "text": setText(message, index, block?["text"]?.string ?? "", reasoning: false)
            case "thinking": setText(message, index, block?["thinking"]?.string ?? "", reasoning: true)
            case "tool_use":
                if let id = block?["id"]?.string {
                    mergeTool(id, name: block?["name"]?.string, arguments: Self.text(block?["input"]))
                    setBlock(message, index, .tool(id))
                }
            default: break
            }
        case "content_block_delta":
            claudePendingBlock[message] = index
            let delta = event["delta"]
            switch delta?["type"]?.string {
            case "text_delta": setText(message, index, delta?["text"]?.string ?? "", reasoning: false, append: true)
            case "thinking_delta": setText(message, index, delta?["thinking"]?.string ?? "", reasoning: true, append: true)
            case "input_json_delta":
                if let partial = delta?["partial_json"]?.string { appendToolArguments(message, index, partial) }
            default: break
            }
        case "message_delta":
            if let usage = event["usage"] { recordClaudeUsage(message, usage) }
        case "error":
            fail(Self.errorMessage(event) ?? "Claude reported a streaming error.")
        default: break
        }
    }

    private mutating func recordClaudeUsage(_ id: String, _ usage: JSONValue) {
        let previous = usageByMessage[id] ?? ChatUsage()
        var next = Self.claudeUsage(usage)
        if usage["input_tokens"] == nil {
            next.promptTokens = previous.promptTokens
            next.cachedTokens = previous.cachedTokens
        }
        if usage["output_tokens"] == nil { next.completionTokens = previous.completionTokens }
        usageByMessage[id] = next
    }

    private static func claudeUsage(_ usage: JSONValue) -> ChatUsage {
        let cached = integer(usage["cache_read_input_tokens"]) ?? 0
        let written = integer(usage["cache_creation_input_tokens"]) ?? 0
        return ChatUsage(
            promptTokens: add(integer(usage["input_tokens"]) ?? 0, add(cached, written)),
            completionTokens: integer(usage["output_tokens"]) ?? 0, cachedTokens: cached
        )
    }
}

// MARK: - Subprocess

nonisolated enum HarnessRunner {
    static func resolveExecutable(for harness: ChatHarness) async -> String? {
        guard let name = harness.executableName else { return nil }
        return await ShellEnvironment.shared.resolve(name, candidates: harness.candidatePaths)
    }

    /// The callback is serialized. Slow consumers can skip intermediate snapshots while the pipes keep draining.
    static func run(
        plan: HarnessLaunchPlan, onUpdate: @escaping @Sendable (HarnessRunSnapshot) async -> Void = { _ in }
    ) async -> HarnessRunSnapshot {
        let controller = HarnessProcessController()
        return await withTaskCancellationHandler {
            // Keep consuming through process cleanup even when the caller's task is cancelled.
            await Task.detached {
                let (updates, continuation) = AsyncStream.makeStream(
                    of: HarnessRunSnapshot.self, bufferingPolicy: .bufferingNewest(1)
                )
                DispatchQueue.global(qos: .userInitiated).async {
                    let result = controller.execute(plan) { continuation.yield($0) }
                    continuation.yield(result)
                    continuation.finish()
                }
                var last = HarnessRunSnapshot()
                for await snapshot in updates {
                    last = snapshot
                    await onUpdate(snapshot)
                }
                return last
            }.value
        } onCancel: {
            controller.cancel()
        }
    }
}

nonisolated private final class HarnessProcessController: Sendable {
    private let cancellation = Mutex(false)

    func cancel() { cancellation.withLock { $0 = true } }
    private var isCancelled: Bool { cancellation.withLock { $0 } }

    func execute(
        _ plan: HarnessLaunchPlan, publish: (HarnessRunSnapshot) -> Void
    ) -> HarnessRunSnapshot {
        let secrets = Set([plan.environment["OMLX_API_KEY"], plan.environment["ANTHROPIC_API_KEY"]]
            .compactMap { $0 }.filter { !$0.isEmpty }).sorted { $0.utf8.count > $1.utf8.count }
        let redactor = HarnessRedactor(secrets: secrets)
        do {
            try checkCancellation()
            guard plan.harness.isCLI, plan.runDirectory.hasPrefix("/"), !plan.runDirectory.utf8.contains(0) else {
                throw HarnessRunError.invalid("A CLI plan requires a private run directory.")
            }
            if let sessionDirectory = plan.sessionDirectory {
                try prepareSession(sessionDirectory, runDirectory: plan.runDirectory)
            }
            // Exclusive creation prevents reuse of an existing directory or following a symlink.
            try checked(mkdir(plan.runDirectory, 0o700) == 0 ? 0 : errno, "Create harness run directory")
            defer { try? FileManager.default.removeItem(atPath: plan.runDirectory) }
            try prepare(plan)
            try checkCancellation()
            return try stream(plan, redactor: redactor, publish: publish)
        } catch {
            return HarnessRunSnapshot(terminalError: redactor.scrub(error.localizedDescription), finished: true)
        }
    }

    private func checkCancellation() throws {
        if isCancelled { throw HarnessRunError.invalid("Harness run cancelled.") }
    }

    private func prepareSession(_ path: String, runDirectory: String) throws {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else {
            throw HarnessRunError.invalid("A harness session requires an absolute directory path.")
        }
        let session = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        let parent = session.deletingLastPathComponent().resolvingSymlinksInPath()
        let temp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let root = parent.appendingPathComponent(session.lastPathComponent, isDirectory: true)
        let runURL = URL(fileURLWithPath: runDirectory, isDirectory: true).standardizedFileURL
        let run = runURL.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(runURL.lastPathComponent, isDirectory: true)
        guard parent.path == temp.path, root.path != run.path, !run.path.hasPrefix(root.path + "/"),
              !root.path.hasPrefix(run.path + "/") else {
            throw HarnessRunError.invalid("A harness session requires its own temporary directory.")
        }

        try checkPrivateDirectory(root.path)
        for directory in ["pi-sessions", "codex", "xdg", "xdg/data", "xdg/state", "claude", "home", "work"] {
            let child = root.appendingPathComponent(directory).path
            if mkdir(child, 0o700) != 0, errno != EEXIST {
                throw HarnessRunError.system("Create harness session directory", errno)
            }
            try checkPrivateDirectory(child)
        }
    }

    private func checkPrivateDirectory(_ path: String) throws {
        var attributes = stat()
        try checked(lstat(path, &attributes) == 0 ? 0 : errno, "Inspect harness session directory")
        guard attributes.st_mode & S_IFMT == S_IFDIR,
              attributes.st_mode & 0o777 == 0o700, attributes.st_uid == geteuid() else {
            throw HarnessRunError.invalid("A harness session directory must be private and owned by the current user.")
        }
    }

    private func prepare(_ plan: HarnessLaunchPlan) throws {
        let root = URL(fileURLWithPath: plan.runDirectory, isDirectory: true).standardizedFileURL
        var directories = ["home", "tmp", "xdg/config", "xdg/data", "xdg/cache", "xdg/state", "work"]
        if plan.harness == .codex || plan.harness == .claude { directories.append(plan.harness.rawValue) }
        for directory in directories {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(directory),
                                                     withIntermediateDirectories: true)
        }
        for (path, data) in plan.filesToWrite {
            let file = URL(fileURLWithPath: path).standardizedFileURL
            guard path.hasPrefix("/"), file.path.hasPrefix(root.path + "/") else {
                throw HarnessRunError.invalid("A harness configuration file is outside the run directory.")
            }
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
        }
    }

    private func stream(
        _ plan: HarnessLaunchPlan, redactor: HarnessRedactor, publish: (HarnessRunSnapshot) -> Void
    ) throws -> HarnessRunSnapshot {
        var input = [Int32](repeating: -1, count: 2)
        var output = input
        var error = input
        defer {
            for fd in input + output + error where fd >= 0 { Darwin.close(fd) }
        }
        try checked(socketpair(AF_UNIX, SOCK_STREAM, 0, &input) == 0 ? 0 : errno, "Open harness stdin")
        try checked(pipe(&output) == 0 ? 0 : errno, "Open harness stdout")
        try checked(pipe(&error) == 0 ? 0 : errno, "Open harness stderr")
        var enabled: Int32 = 1
        try checked(setsockopt(input[0], SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0
                    ? 0 : errno, "Configure harness stdin")
        try checked(fcntl(input[0], F_SETFL, O_NONBLOCK) == 0 ? 0 : errno, "Configure nonblocking harness stdin")

        try checkCancellation()
        let pid = try spawn(plan, stdin: input[1], stdout: output[1], stderr: error[1])
        Self.close(&input[1])
        Self.close(&output[1])
        Self.close(&error[1])
        let clock = ContinuousClock()
        let start = clock.now
        var reducer = HarnessEventReducer(harness: plan.harness)
        var firstOutput: TimeInterval?
        var stderr = Data()
        var bytes = [UInt8](repeating: 0, count: 16_384)
        var inputOffset = 0
        var shutdownStarted: ContinuousClock.Instant?
        var escalation: ContinuousClock.Instant?
        var detached: Set<HarnessProcessIdentity> = []
        var failure: String?
        var exitedAt: ContinuousClock.Instant?

        while true {
            let now = clock.now
            if isCancelled, failure == nil { failure = "Harness run cancelled." }
            if failure != nil, shutdownStarted == nil {
                Self.close(&input[0])
                detached = HarnessProcessIdentity.detachedDescendants(of: pid)
                Self.signal(pid, SIGTERM, detached: detached)
                shutdownStarted = now
            }
            if let shutdownStarted, escalation == nil, now - shutdownStarted >= .seconds(2) {
                detached.formUnion(HarnessProcessIdentity.detachedDescendants(of: pid))
                Self.signal(pid, SIGKILL, detached: detached)
                escalation = now
            }

            // Inspect the exit without reaping so the group ID cannot be reused during signalling.
            var status = siginfo_t()
            let inspection = waitid(P_PID, id_t(pid), &status, WEXITED | WNOHANG | WNOWAIT)
            if inspection != 0, errno != EINTR {
                failure = HarnessRunError.system("Inspect harness exit", errno).localizedDescription
                break
            }
            let observedExit = inspection == 0 && status.si_pid == pid
            if observedExit, exitedAt == nil { exitedAt = now }
            if let exitedAt, shutdownStarted == nil, now - exitedAt >= .seconds(2),
               output[0] >= 0 || error[0] >= 0 {
                failure = "A subprocess kept the harness output pipes open after exit."
                continue
            }
            if observedExit {
                Self.close(&input[0])
                let drained = output[0] < 0 && error[0] < 0
                if shutdownStarted == nil, drained { break }
                if let escalation, drained || now - escalation >= .milliseconds(250) { break }
            }

            if inputOffset == plan.promptStdin.count { Self.close(&input[0]) }
            var descriptors = [
                pollfd(fd: output[0], events: Int16(POLLIN), revents: 0),
                pollfd(fd: error[0], events: Int16(POLLIN), revents: 0),
                pollfd(fd: input[0], events: Int16(POLLOUT), revents: 0),
            ]
            if poll(&descriptors, nfds_t(descriptors.count), 25) < 0 {
                if errno != EINTR { failure = HarnessRunError.system("Poll harness pipes", errno).localizedDescription }
                continue
            }

            var changed = false
            if descriptors[0].revents != 0 {
                let count = read(output[0], &bytes, bytes.count)
                if count > 0 {
                    let lines = reducer.feed(Data(bytes.prefix(count)))
                    for line in lines { reducer.consume(line) }
                    changed = !lines.isEmpty
                } else if count == 0 || errno != EINTR {
                    Self.close(&output[0])
                }
            }
            if descriptors[1].revents != 0 {
                let count = read(error[0], &bytes, bytes.count)
                if count > 0 {
                    stderr.append(contentsOf: bytes.prefix(count))
                    let retained = HarnessRedactor.stderrLimit + redactor.overlap
                    if stderr.count > retained { stderr = Data(stderr.suffix(retained)) }
                    changed = true
                } else if count == 0 || errno != EINTR {
                    Self.close(&error[0])
                }
            }
            if descriptors[2].revents != 0 {
                let count = plan.promptStdin.withUnsafeBytes { buffer in
                    write(input[0], buffer.baseAddress?.advanced(by: inputOffset), buffer.count - inputOffset)
                }
                if count > 0 { inputOffset += count }
                else if count < 0, errno != EAGAIN, errno != EINTR { Self.close(&input[0]) }
            }
            if changed {
                var current = reducer.snapshot(
                    elapsed: Self.seconds(clock.now - start), firstOutput: firstOutput, stderrTail: redactor.stderr(stderr)
                )
                if firstOutput == nil, current.hasVisibleOutput {
                    firstOutput = current.elapsed
                    current.firstOutput = firstOutput
                }
                publish(redactor.snapshot(current))
            }
        }

        if let line = reducer.finish() { reducer.consume(line) }
        var status: Int32 = 0
        var waited: pid_t
        repeat { waited = waitpid(pid, &status, 0) } while waited < 0 && errno == EINTR
        let signal = status & 0x7f
        let exitCode = waited == pid ? (signal == 0 ? (status >> 8) & 0xff : 128 + signal) : nil
        let elapsed = Self.seconds(clock.now - start)
        var final = reducer.snapshot(
            elapsed: elapsed, firstOutput: firstOutput, stderrTail: redactor.stderr(stderr),
            exitCode: exitCode, failure: failure, finished: true
        )
        if final.firstOutput == nil, final.hasVisibleOutput { final.firstOutput = elapsed }
        return redactor.snapshot(final)
    }

    private func spawn(_ plan: HarnessLaunchPlan, stdin: Int32, stdout: Int32, stderr: Int32) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        try checked(posix_spawn_file_actions_init(&actions), "Initialize harness file actions")
        defer { posix_spawn_file_actions_destroy(&actions) }
        for (fd, target) in [(stdin, STDIN_FILENO), (stdout, STDOUT_FILENO), (stderr, STDERR_FILENO)] {
            try checked(posix_spawn_file_actions_adddup2(&actions, fd, target), "Connect harness standard streams")
        }
        let changeDirectory = plan.workingDirectory.withCString { path in
            if #available(macOS 26, *) { posix_spawn_file_actions_addchdir(&actions, path) }
            else { posix_spawn_file_actions_addchdir_np(&actions, path) }
        }
        try checked(changeDirectory, "Set harness working directory")

        var attributes: posix_spawnattr_t?
        try checked(posix_spawnattr_init(&attributes), "Initialize harness process attributes")
        defer { posix_spawnattr_destroy(&attributes) }
        var mask = sigset_t()
        sigemptyset(&mask)
        try checked(posix_spawnattr_setsigmask(&attributes, &mask), "Unblock harness signals")
        for signal in [SIGTERM, SIGINT, SIGPIPE] { sigaddset(&mask, signal) }
        try checked(posix_spawnattr_setsigdefault(&attributes, &mask), "Reset harness signal handlers")
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        try checked(posix_spawnattr_setflags(&attributes, Int16(flags)), "Set harness process flags")
        try checked(posix_spawnattr_setpgroup(&attributes, 0), "Create harness process group")

        let arguments = [plan.executable] + plan.arguments
        let environment = plan.environment.map { "\($0.key)=\($0.value)" }
        guard (arguments + environment + [plan.workingDirectory]).allSatisfy({ !$0.utf8.contains(0) }) else {
            throw HarnessRunError.invalid("Harness launch parameters contain a null byte.")
        }
        var argv = arguments.map { strdup($0) }
        var envp = environment.map { strdup($0) }
        defer {
            for pointer in argv + envp { free(pointer) }
        }
        guard !argv.contains(nil), !envp.contains(nil) else { throw HarnessRunError.system("Allocate harness arguments", ENOMEM) }
        argv.append(nil)
        envp.append(nil)

        var pid: pid_t = 0
        try checked(posix_spawn(&pid, plan.executable, &actions, &attributes, &argv, &envp), "Launch \(plan.harness.label)")
        return pid
    }

    private func checked(_ result: Int32, _ operation: String) throws {
        if result != 0 { throw HarnessRunError.system(operation, result) }
    }

    private static func close(_ fd: inout Int32) {
        if fd >= 0 { Darwin.close(fd) }
        fd = -1
    }

    private static func signal(_ group: pid_t, _ signal: Int32, detached: Set<HarnessProcessIdentity>) {
        kill(-group, signal)
        for process in detached where process.isCurrent {
            kill(process.pid, signal)
        }
    }

    private static func seconds(_ duration: Duration) -> TimeInterval {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}

nonisolated private struct HarnessProcessIdentity: Hashable {
    let pid: pid_t
    let seconds: UInt64
    let microseconds: UInt64

    init?(_ pid: pid_t) {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        self.pid = pid
        seconds = info.pbi_start_tvsec
        microseconds = info.pbi_start_tvusec
    }

    var isCurrent: Bool { Self(pid) == self }

    static func detachedDescendants(of group: pid_t) -> Set<Self> {
        var pending = [group]
        var visited = Set<pid_t>(pending)
        var detached: Set<Self> = []
        while let parent = pending.popLast() {
            let count = proc_listchildpids(parent, nil, 0)
            guard count > 0 else { continue }
            var children = [pid_t](repeating: 0, count: Int(count) + 16)
            let size = Int32(children.count * MemoryLayout<pid_t>.stride)
            let found = proc_listchildpids(parent, &children, size)
            for child in children.prefix(max(0, Int(found))) where child > 0 && visited.insert(child).inserted {
                pending.append(child)
                if getpgid(child) != group, let identity = Self(child) { detached.insert(identity) }
            }
        }
        return detached
    }
}

nonisolated private struct HarnessRedactor {
    static let stderrLimit = 16_384
    let secrets: [String]
    var overlap: Int { secrets.first?.utf8.count ?? 0 }

    func scrub(_ value: String, streaming: Bool = false) -> String {
        var text = value
        for secret in secrets {
            text = text.replacingOccurrences(of: secret, with: "[redacted]")
            if streaming {
                // A progress snapshot can end halfway through an API key.
                var candidate = secret.dropLast()
                while candidate.count >= 4 {
                    if text.hasSuffix(candidate) {
                        text = String(text.dropLast(candidate.count)) + "[redacted]"
                        break
                    }
                    candidate = candidate.dropLast()
                }
            }
        }
        return text
    }

    func stderr(_ bytes: Data) -> String {
        let redacted = scrub(String(decoding: bytes, as: UTF8.self), streaming: true)
        let tail = redacted.utf8.suffix(Self.stderrLimit).drop(while: { $0 & 0xC0 == 0x80 })
        return String(decoding: tail, as: UTF8.self)
    }

    func snapshot(_ snapshot: HarnessRunSnapshot) -> HarnessRunSnapshot {
        var safe = snapshot
        safe.content = scrub(safe.content, streaming: !safe.finished)
        safe.reasoning = scrub(safe.reasoning, streaming: !safe.finished)
        safe.toolCalls = safe.toolCalls.map { tool in
            var safeTool = tool
            safeTool.name = scrub(tool.name)
            safeTool.arguments = scrub(tool.arguments, streaming: tool.status == .running)
            safeTool.output = tool.output.map { scrub($0, streaming: tool.status == .running) }
            return safeTool
        }
        safe.terminalError = safe.terminalError.map { scrub($0) }
        safe.diagnostics = safe.diagnostics.map { String(scrub($0).prefix(4096)) }
        if let id = safe.sessionID, scrub(id) != id { safe.sessionID = nil }
        return safe
    }
}

nonisolated private extension HarnessRunSnapshot {
    var hasVisibleOutput: Bool { !content.isEmpty || !reasoning.isEmpty || !toolCalls.isEmpty }
}
