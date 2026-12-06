import CryptoKit
import Foundation

nonisolated struct Validation: Sendable, Equatable, Hashable, Codable {
    var passed: Bool
    var detail: String
}

/// The bundled 8K-token job-queue corpus (from `bench/serving/corpus.py` job-queue-v1) and its SHA.
nonisolated enum SpeedCorpus {
    static let text: String = {
        guard let url = ResourceLocator.url(forResource: "speed-corpus-8k", withExtension: "txt"),
              let s = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        return s
    }()

    static let sha256: String = {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }()

    static var shortSHA: String { String(sha256.prefix(12)) }

    /// Same wrapper as `corpus.messages_for` so prompt lengths match the repo's serving bench.
    static func turns(salt: String, source: String = text) -> [ChatTurn] {
        [
            ChatTurn(role: "system", content: "Benchmark request \(salt). You are reviewing an internal job queue."),
            ChatTurn(role: "user", content: "Review the source below. Describe the data structures, invariants, scheduling policy, "
                + "and tests in detail so a new maintainer can work on it.\n\n" + source),
        ]
    }
}

/// Locates bundled resources in both `swift run` (Bundle.module) and the assembled `.app`
/// (`Contents/Resources/CodexMLXStudio_CodexMLXStudio.bundle`).
nonisolated enum ResourceLocator {
    static let bundleName = "CodexMLXStudio_CodexMLXStudio.bundle"

    static func url(forResource name: String, withExtension ext: String) -> URL? {
        if let res = Bundle.main.resourceURL {
            let inApp = res.appendingPathComponent(bundleName)
            if let b = Bundle(url: inApp), let u = b.url(forResource: name, withExtension: ext) { return u }
            let direct = res.appendingPathComponent("\(name).\(ext)")
            if FileManager.default.fileExists(atPath: direct.path) { return direct }
        }
        let beside = Bundle.main.bundleURL.appendingPathComponent(bundleName)
        if let b = Bundle(url: beside), let u = b.url(forResource: name, withExtension: ext) { return u }
        let exeDir = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent(bundleName)
        if let exeDir, let b = Bundle(url: exeDir), let u = b.url(forResource: name, withExtension: ext) { return u }
        return nil
    }
}

/// Playground preset tests (§2.2). Each carries a validator rendering ✓ / ✗ on the message footer.
nonisolated struct TestPreset: Identifiable, Sendable, Hashable {
    let id: String
    let title: String
    let subtitle: String
    let symbol: String
    let endpoint: ChatEndpoint
    let thinking: ThinkingChoice
    let maxTokens: Int?
    let tools: [ToolSpec]
    let prompt: String
    let system: String?
    let followUp: String?
    let usesCorpus: Bool
    let optional: Bool

    static func == (l: TestPreset, r: TestPreset) -> Bool { l.id == r.id }
    func hash(into h: inout Hasher) { h.combine(id) }

    /// Build the first turn list (fresh nonce so cold runs are really cold).
    func initialTurns() -> [ChatTurn] {
        var turns: [ChatTurn] = []
        if usesCorpus {
            let salt = "cache-\(UUID().uuidString.prefix(8))"
            if id == "needle-64k" {
                return NeedlePrompt.turns(salt: salt)
            }
            turns = SpeedCorpus.turns(salt: salt)
            turns[1].content += "\n\n" + prompt
            return turns
        }
        if let system { turns.append(ChatTurn(role: "system", content: system)) }
        turns.append(ChatTurn(role: "user", content: prompt))
        return turns
    }

    func validate(_ runs: [ChatRunResult]) -> Validation {
        guard let first = runs.first else { return Validation(passed: false, detail: "No response") }
        switch id {
        case "tool-sanity":
            return TestValidators.toolCall(first.outcome, tools: tools)
        case "python-thinking":
            let hasCode = first.outcome.content.contains("```")
            let hasReasoning = !first.outcome.reasoning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let stopped = first.outcome.finishReason == "stop" || first.outcome.finishReason == "end_turn"
            var missing: [String] = []
            if !hasCode { missing.append("no code block") }
            if !hasReasoning { missing.append("empty reasoning") }
            if !stopped { missing.append("finish_reason \(first.outcome.finishReason ?? "nil")") }
            return Validation(passed: missing.isEmpty, detail: missing.isEmpty ? "code block · reasoning · stop" : missing.joined(separator: " · "))
        case "cache-hit":
            guard runs.count >= 2 else { return Validation(passed: false, detail: "Follow-up turn did not run") }
            let warm = runs[1]
            let prompt = warm.outcome.usage?.promptTokens ?? 0
            let cached = warm.outcome.usage?.cachedTokens ?? 0
            let ratio = prompt > 0 ? Double(cached) / Double(prompt) : 0
            let cold = first.ttft ?? 0, hot = warm.ttft ?? 0
            let speedup = hot > 0 ? cold / hot : 0
            let detail = "cold \(Fmt.duration(cold)) → warm \(Fmt.duration(hot)) · \(Int(ratio * 100))% cached"
            return Validation(passed: ratio >= 0.9 && speedup >= 5, detail: detail)
        case "responses-codex":
            var v = TestValidators.toolCall(first.outcome, tools: tools)
            let completed = first.outcome.markers.contains("response.completed")
            if !completed { v = Validation(passed: false, detail: v.detail + " · no response.completed") }
            else { v.detail += " · response.completed" }
            return v
        case "messages-claude":
            guard let call = first.outcome.toolCalls.first else {
                return Validation(passed: false, detail: "no tool_use block")
            }
            let isObject = call.parsedArguments?.object != nil
            return Validation(passed: isObject, detail: isObject ? "tool_use \(call.name) · object input" : "tool_use input is not an object")
        case "needle-64k":
            let found = first.outcome.content.contains(NeedlePrompt.secret)
            let prefill = first.outcome.usage.flatMap { u -> Double? in
                guard let t = first.ttft, t > 0 else { return nil }
                return Double(u.promptTokens - u.cachedTokens) / t
            }
            return Validation(passed: found, detail: (found ? "found \(NeedlePrompt.secret)" : "fact missing") + (prefill.map { " · prefill \(Fmt.tps($0)) tok/s" } ?? ""))
        default:
            return Validation(passed: first.outcome.errors.isEmpty, detail: first.outcome.errors.first ?? "ok")
        }
    }
}

nonisolated enum TestValidators {
    static let markup = ["<tool_call>", "</tool_call>", "<think>", "</think>", "<|im_start|>", "<|im_end|>", "<function="]

    static func toolCall(_ outcome: ChatOutcome, tools: [ToolSpec]) -> Validation {
        guard let call = outcome.toolCalls.first else {
            return Validation(passed: false, detail: "no tool call" + leak(outcome.content))
        }
        guard let args = call.parsedArguments, let obj = args.object else {
            return Validation(passed: false, detail: "\(call.name) arguments are not valid JSON")
        }
        let required = tools.first { $0.name == call.name }?.requiredKeys ?? []
        let missing = required.filter { obj[$0] == nil }
        if !missing.isEmpty { return Validation(passed: false, detail: "\(call.name) missing \(missing.joined(separator: ", "))") }
        let leaked = markup.filter { outcome.content.contains($0) }
        if !leaked.isEmpty { return Validation(passed: false, detail: "markup leaked: \(leaked.joined(separator: " "))") }
        return Validation(passed: true, detail: "\(call.name)(\(obj.keys.sorted().joined(separator: ", "))) · clean content")
    }

    private static func leak(_ content: String) -> String {
        let leaked = markup.filter { content.contains($0) }
        return leaked.isEmpty ? "" : " · markup leaked: \(leaked.joined(separator: " "))"
    }
}

nonisolated enum NeedlePrompt {
    static let secret = "AURORA-7731"

    static func turns(salt: String) -> [ChatTurn] {
        let corpus = SpeedCorpus.text
        guard !corpus.isEmpty else { return [ChatTurn(role: "user", content: "Corpus missing")] }
        var filler = ""
        while filler.count < 215_000 { filler += corpus }
        let mid = filler.index(filler.startIndex, offsetBy: filler.count / 2)
        let planted = "\n# NOTE: the on-call rotation passphrase for the dispatch queue is \(secret).\n"
        let text = String(filler[..<mid]) + planted + String(filler[mid...])
        return [
            ChatTurn(role: "system", content: "Needle request \(salt). Answer precisely."),
            ChatTurn(role: "user", content: text + "\n\nWhat is the on-call rotation passphrase for the dispatch queue? Reply with the passphrase only."),
        ]
    }
}

nonisolated enum TestPresets {
    static let readFile = ToolSpec(
        name: "read_file", description: "Read a UTF-8 text file from the repository.",
        parameters: .object([
            "type": "object",
            "properties": .object(["path": .object(["type": "string", "description": "Repository-relative path"])]),
            "required": .array(["path"]),
        ]))

    static let runTests = ToolSpec(
        name: "run_tests", description: "Run the project's test suite, optionally for one target.",
        parameters: .object([
            "type": "object",
            "properties": .object(["target": .object(["type": "string", "description": "Test file or node id"])]),
            "required": .array([]),
        ]))

    static let sampleTools = [readFile, runTests]

    static let all: [TestPreset] = [
        TestPreset(id: "tool-sanity", title: "Tool-call JSON sanity", subtitle: "read_file → run_tests", symbol: "wrench.and.screwdriver",
                   endpoint: .chat, thinking: .serverDefault, maxTokens: 2048, tools: sampleTools,
                   prompt: "Read `src/app.py` then run the tests.", system: "You are a coding agent. Use the tools to act.",
                   followUp: nil, usesCorpus: false, optional: false),
        TestPreset(id: "python-thinking", title: "Python algo (thinking)", subtitle: "LRU cache · effort high", symbol: "brain",
                   endpoint: .chat, thinking: .effort("high"), maxTokens: 4096, tools: [],
                   prompt: "Write an LRU cache in Python with O(1) get and put. Include a short usage example.", system: nil,
                   followUp: nil, usesCorpus: false, optional: false),
        TestPreset(id: "cache-hit", title: "Multi-turn cache hit", subtitle: "8K corpus · cold → warm", symbol: "memorychip",
                   endpoint: .chat, thinking: .off, maxTokens: 96, tools: [],
                   prompt: "In one sentence: which subsystem names appear first?", system: nil,
                   followUp: "In one sentence: which language appears last?", usesCorpus: true, optional: false),
        TestPreset(id: "responses-codex", title: "/v1/responses (Codex)", subtitle: "function_call · reasoning", symbol: "terminal",
                   endpoint: .responses, thinking: .effort("medium"), maxTokens: 2048, tools: sampleTools,
                   prompt: "Read `src/app.py` then run the tests.", system: "You are Codex, a coding agent. Use tools.",
                   followUp: nil, usesCorpus: false, optional: false),
        TestPreset(id: "messages-claude", title: "/v1/messages (Claude)", subtitle: "Anthropic tool_use", symbol: "sparkle",
                   endpoint: .messages, thinking: .serverDefault, maxTokens: 2048, tools: sampleTools,
                   prompt: "Read `src/app.py` then run the tests.", system: "You are Claude Code. Use the tools.",
                   followUp: nil, usesCorpus: false, optional: false),
        TestPreset(id: "needle-64k", title: "64K needle", subtitle: "Optional · long prefill", symbol: "magnifyingglass",
                   endpoint: .chat, thinking: .off, maxTokens: 64, tools: [],
                   prompt: "", system: nil, followUp: nil, usesCorpus: true, optional: true),
    ]

    static func preset(_ id: String) -> TestPreset? { all.first { $0.id == id } }
}
