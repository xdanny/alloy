import Foundation

// MARK: - Request model

nonisolated enum ChatEndpoint: String, CaseIterable, Sendable, Codable, Identifiable {
    case chat, responses, messages
    var id: String { rawValue }

    var path: String {
        switch self {
        case .chat: "/v1/chat/completions"
        case .responses: "/v1/responses"
        case .messages: "/v1/messages"
        }
    }

    var label: String {
        switch self {
        case .chat: "chat/completions"
        case .responses: "responses"
        case .messages: "messages"
        }
    }

    var clientHint: String {
        switch self {
        case .chat: "Pi · OpenCode"
        case .responses: "Codex"
        case .messages: "Claude Code"
        }
    }
}

nonisolated struct ToolSpec: Sendable, Equatable, Codable, Hashable {
    var name: String
    var description: String
    var parameters: JSONValue

    var requiredKeys: [String] { parameters["required"]?.stringArray ?? [] }
}

nonisolated struct ChatToolCall: Sendable, Equatable, Codable, Hashable {
    var id: String
    var name: String
    var arguments: String

    var parsedArguments: JSONValue? { try? JSONValue.parse(arguments) }
}

nonisolated struct ChatTurn: Sendable, Equatable, Codable, Identifiable, Hashable {
    var id = UUID()
    var role: String
    var content: String
    var reasoning: String?
    var toolCalls: [ChatToolCall] = []
    var toolCallID: String?

    init(role: String, content: String, reasoning: String? = nil, toolCalls: [ChatToolCall] = [], toolCallID: String? = nil) {
        self.role = role
        self.content = content
        self.reasoning = reasoning
        self.toolCalls = toolCalls
        self.toolCallID = toolCallID
    }

    /// OpenAI chat-format message, also the shape `/v1/tokenize` and the template worker accept.
    var openAIMessage: JSONValue {
        var o: [String: JSONValue] = ["role": .string(role), "content": .string(content)]
        if let reasoning, !reasoning.isEmpty { o["reasoning_content"] = .string(reasoning) }
        if !toolCalls.isEmpty {
            o["tool_calls"] = .array(toolCalls.map {
                .object(["id": .string($0.id), "type": "function",
                         "function": .object(["name": .string($0.name), "arguments": .string($0.arguments)])])
            })
        }
        if let toolCallID { o["tool_call_id"] = .string(toolCallID) }
        return .object(o)
    }
}

extension JSONValue: ExpressibleByStringLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral {
    nonisolated init(stringLiteral value: String) { self = .string(value) }
    nonisolated init(booleanLiteral value: Bool) { self = .bool(value) }
    nonisolated init(integerLiteral value: Int) { self = .number(Double(value)) }
}

nonisolated enum ThinkingChoice: Sendable, Equatable, Hashable, Codable {
    case serverDefault
    case off
    case effort(String)

    var label: String {
        switch self {
        case .serverDefault: "Default"
        case .off: "Off"
        case .effort(let e): e.capitalized
        }
    }
}

nonisolated struct SamplingOverrides: Sendable, Equatable, Codable, Hashable {
    var temperature: Double?
    var topP: Double?
    var topK: Int?
    var minP: Double?
    var presencePenalty: Double?
    var maxTokens: Int?

    var isEmpty: Bool { self == SamplingOverrides() }
    static let greedy = SamplingOverrides(temperature: 0, topP: 1, topK: nil)
}

nonisolated struct ChatSpec: Sendable, Equatable {
    var endpoint: ChatEndpoint
    var model: String
    var turns: [ChatTurn]
    var tools: [ToolSpec] = []
    var thinking: ThinkingChoice = .serverDefault
    var sampling = SamplingOverrides()
    var chatTemplateKwargs: [String: JSONValue]?
    var toolChoice: String?

    /// Exact JSON body for `endpoint`.
    var body: JSONValue {
        switch endpoint {
        case .chat: chatBody
        case .responses: responsesBody
        case .messages: messagesBody
        }
    }

    private var kwargs: [String: JSONValue] {
        var k = chatTemplateKwargs ?? [:]
        if case .off = thinking { k["enable_thinking"] = false }
        return k
    }

    private var chatBody: JSONValue {
        var o: [String: JSONValue] = [
            "model": .string(model),
            "messages": .array(turns.map(\.openAIMessage)),
            "stream": true,
            "stream_options": .object(["include_usage": true]),
        ]
        if let max = sampling.maxTokens { o["max_tokens"] = JSONValue(max) }
        applySampling(&o, includeMinP: true)
        if !tools.isEmpty {
            o["tools"] = .array(tools.map {
                .object(["type": "function",
                         "function": .object(["name": .string($0.name), "description": .string($0.description), "parameters": $0.parameters])])
            })
            o["tool_choice"] = .string(toolChoice ?? "auto")
        }
        switch thinking {
        case .serverDefault: break
        case .off: o["enable_thinking"] = false
        case .effort(let e): o["enable_thinking"] = true; o["reasoning_effort"] = .string(e)
        }
        if let k = chatTemplateKwargs, !k.isEmpty { o["chat_template_kwargs"] = .object(k) }
        return .object(o)
    }

    private var responsesBody: JSONValue {
        var input: [JSONValue] = []
        for t in turns {
            switch t.role {
            case "tool":
                input.append(.object(["type": "function_call_output", "call_id": .string(t.toolCallID ?? ""), "output": .string(t.content)]))
            case "assistant":
                if !t.content.isEmpty { input.append(.object(["role": "assistant", "content": .string(t.content)])) }
                for call in t.toolCalls {
                    input.append(.object(["type": "function_call", "call_id": .string(call.id), "name": .string(call.name), "arguments": .string(call.arguments)]))
                }
            case "system", "developer":
                input.append(.object(["role": "developer", "content": .string(t.content)]))
            default:
                input.append(.object(["role": .string(t.role), "content": .string(t.content)]))
            }
        }
        var o: [String: JSONValue] = ["model": .string(model), "input": .array(input), "stream": true]
        if let max = sampling.maxTokens { o["max_output_tokens"] = JSONValue(max) }
        if let v = sampling.temperature { o["temperature"] = JSONValue(v) }
        if let v = sampling.topP { o["top_p"] = JSONValue(v) }
        if !tools.isEmpty {
            o["tools"] = .array(tools.map {
                .object(["type": "function", "name": .string($0.name), "description": .string($0.description), "parameters": $0.parameters])
            })
            o["tool_choice"] = .string(toolChoice ?? "auto")
        }
        if case .effort(let e) = thinking { o["reasoning"] = .object(["effort": .string(e), "summary": "auto"]) }
        let k = kwargs
        if !k.isEmpty { o["chat_template_kwargs"] = .object(k) }
        return .object(o)
    }

    private var messagesBody: JSONValue {
        let system = turns.filter { $0.role == "system" || $0.role == "developer" }.map(\.content).joined(separator: "\n\n")
        var messages: [JSONValue] = []
        var pendingToolResults: [JSONValue] = []
        func flushToolResults() {
            if !pendingToolResults.isEmpty {
                messages.append(.object(["role": "user", "content": .array(pendingToolResults)]))
                pendingToolResults.removeAll()
            }
        }
        for t in turns where t.role != "system" && t.role != "developer" {
            switch t.role {
            case "tool":
                pendingToolResults.append(.object(["type": "tool_result", "tool_use_id": .string(t.toolCallID ?? ""), "content": .string(t.content)]))
            case "assistant":
                flushToolResults()
                var blocks: [JSONValue] = []
                if let r = t.reasoning, !r.isEmpty { blocks.append(.object(["type": "thinking", "thinking": .string(r), "signature": ""])) }
                if !t.content.isEmpty { blocks.append(.object(["type": "text", "text": .string(t.content)])) }
                for call in t.toolCalls {
                    blocks.append(.object(["type": "tool_use", "id": .string(call.id), "name": .string(call.name),
                                           "input": call.parsedArguments ?? .object([:])]))
                }
                messages.append(.object(["role": "assistant", "content": .array(blocks)]))
            default:
                flushToolResults()
                messages.append(.object(["role": "user", "content": .string(t.content)]))
            }
        }
        flushToolResults()
        let maxTokens = sampling.maxTokens ?? 8192
        var o: [String: JSONValue] = [
            "model": .string(model), "messages": .array(messages), "stream": true, "max_tokens": JSONValue(maxTokens),
        ]
        if !system.isEmpty { o["system"] = .string(system) }
        if let v = sampling.temperature { o["temperature"] = JSONValue(v) }
        if let v = sampling.topP { o["top_p"] = JSONValue(v) }
        if let v = sampling.topK { o["top_k"] = JSONValue(v) }
        if !tools.isEmpty {
            o["tools"] = .array(tools.map {
                .object(["name": .string($0.name), "description": .string($0.description), "input_schema": $0.parameters])
            })
        }
        switch thinking {
        case .serverDefault: break
        case .off: o["thinking"] = .object(["type": "disabled"])
        case .effort(let e):
            o["thinking"] = .object(["type": "enabled", "budget_tokens": JSONValue(max(1024, maxTokens / 2))])
            o["output_config"] = .object(["effort": .string(e)])
        }
        if let k = chatTemplateKwargs, !k.isEmpty { o["chat_template_kwargs"] = .object(k) }
        return .object(o)
    }

    private func applySampling(_ o: inout [String: JSONValue], includeMinP: Bool) {
        if let v = sampling.temperature { o["temperature"] = JSONValue(v) }
        if let v = sampling.topP { o["top_p"] = JSONValue(v) }
        if let v = sampling.topK { o["top_k"] = JSONValue(v) }
        if includeMinP, let v = sampling.minP { o["min_p"] = JSONValue(v) }
        if let v = sampling.presencePenalty { o["presence_penalty"] = JSONValue(v) }
    }
}

// MARK: - Stream decoding

nonisolated struct ChatUsage: Sendable, Equatable, Codable, Hashable {
    var promptTokens: Int = 0
    var completionTokens: Int = 0
    var cachedTokens: Int = 0
    var reasoningTokens: Int?
    var serverTTFT: Double?
    var serverGenerationTPS: Double?
    var serverPromptTPS: Double?
    var generationDuration: Double?
}

nonisolated enum StreamDelta: Sendable, Equatable {
    case reasoning(String)
    case content(String)
    case toolStart(index: Int, id: String?, name: String?)
    case toolArgs(index: Int, delta: String)
    case toolArgsDone(index: Int, arguments: String)
    case usage(ChatUsage)
    case finish(String)
    case marker(String)
    case error(String)

    /// True for deltas that count as a visible "first token" for TTFT.
    var isVisibleToken: Bool {
        switch self {
        case .reasoning(let s), .content(let s): !s.isEmpty
        case .toolStart, .toolArgs: true
        default: false
        }
    }
}

/// Normalises SSE events of all three protocols into `StreamDelta`s.
nonisolated struct StreamDecoder: Sendable {
    let endpoint: ChatEndpoint
    private var blockTypes: [Int: String] = [:]
    private var blockToolIndex: [Int: Int] = [:]
    private var responsesToolIndex: [Int: Int] = [:]
    private var nextToolIndex = 0
    private var usage = ChatUsage()

    init(endpoint: ChatEndpoint) { self.endpoint = endpoint }

    mutating func decode(_ event: SSEEvent) -> [StreamDelta] {
        if event.isDone { return [.marker("[DONE]")] }
        guard let json = event.json else { return [] }
        switch endpoint {
        case .chat: return decodeChat(json)
        case .responses: return decodeResponses(json, type: json["type"]?.string ?? event.event ?? "")
        case .messages: return decodeMessages(json, type: json["type"]?.string ?? event.event ?? "")
        }
    }

    private mutating func decodeChat(_ json: JSONValue) -> [StreamDelta] {
        var out: [StreamDelta] = []
        if let err = json["error"] { out.append(.error(err["message"]?.string ?? err.display)); return out }
        if let choice = json["choices"]?[0] {
            let delta = choice["delta"] ?? choice["message"] ?? .null
            if let r = delta["reasoning_content"]?.string ?? delta["reasoning"]?.string, !r.isEmpty { out.append(.reasoning(r)) }
            if let c = delta["content"]?.string, !c.isEmpty { out.append(.content(c)) }
            for call in delta["tool_calls"]?.array ?? [] {
                let index = call["index"]?.int ?? 0
                let name = call["function"]?["name"]?.string
                let id = call["id"]?.string
                if name != nil || id != nil { out.append(.toolStart(index: index, id: id, name: name)) }
                if let a = call["function"]?["arguments"]?.string, !a.isEmpty { out.append(.toolArgs(index: index, delta: a)) }
            }
            if let f = choice["finish_reason"]?.string { out.append(.finish(f)) }
        }
        if let u = json["usage"], u.object != nil {
            var usage = ChatUsage()
            usage.promptTokens = u["prompt_tokens"]?.int ?? 0
            usage.completionTokens = u["completion_tokens"]?.int ?? 0
            usage.cachedTokens = u["prompt_tokens_details"]?["cached_tokens"]?.int ?? 0
            usage.reasoningTokens = u["completion_tokens_details"]?["reasoning_tokens"]?.int
            usage.serverTTFT = u["time_to_first_token"]?.double
            usage.serverGenerationTPS = u["generation_tokens_per_second"]?.double
            usage.serverPromptTPS = u["prompt_tokens_per_second"]?.double
            usage.generationDuration = u["generation_duration"]?.double
            out.append(.usage(usage))
        }
        return out
    }

    private mutating func decodeResponses(_ json: JSONValue, type: String) -> [StreamDelta] {
        switch type {
        case "response.output_text.delta":
            return [.content(json["delta"]?.string ?? "")]
        case "response.reasoning_summary_text.delta", "response.reasoning_text.delta", "response.reasoning.delta":
            return [.reasoning(json["delta"]?.string ?? "")]
        case "response.output_item.added":
            let item = json["item"] ?? .null
            guard item["type"]?.string == "function_call" else { return [] }
            let outIndex = json["output_index"]?.int ?? nextToolIndex
            let index = nextToolIndex
            nextToolIndex += 1
            responsesToolIndex[outIndex] = index
            return [.toolStart(index: index, id: item["call_id"]?.string ?? item["id"]?.string, name: item["name"]?.string)]
        case "response.function_call_arguments.delta":
            let index = responsesToolIndex[json["output_index"]?.int ?? -1] ?? max(0, nextToolIndex - 1)
            return [.toolArgs(index: index, delta: json["delta"]?.string ?? "")]
        case "response.function_call_arguments.done":
            let index = responsesToolIndex[json["output_index"]?.int ?? -1] ?? max(0, nextToolIndex - 1)
            return [.toolArgsDone(index: index, arguments: json["arguments"]?.string ?? "")]
        case "response.completed", "response.incomplete", "response.failed":
            var out: [StreamDelta] = [.marker(type)]
            let resp = json["response"] ?? .null
            if let u = resp["usage"], u.object != nil {
                var usage = ChatUsage()
                usage.promptTokens = u["input_tokens"]?.int ?? 0
                usage.completionTokens = u["output_tokens"]?.int ?? 0
                usage.cachedTokens = u["input_tokens_details"]?["cached_tokens"]?.int ?? 0
                usage.reasoningTokens = u["output_tokens_details"]?["reasoning_tokens"]?.int
                out.append(.usage(usage))
            }
            if type == "response.failed" {
                out.append(.error(resp["error"]?["message"]?.string ?? "response.failed"))
            }
            out.append(.finish(type == "response.completed" ? "stop" : (type == "response.incomplete" ? "length" : "error")))
            return out
        case "error":
            return [.error(json["message"]?.string ?? json["error"]?["message"]?.string ?? "error")]
        default:
            return type.hasPrefix("response.") ? [.marker(type)] : []
        }
    }

    private mutating func decodeMessages(_ json: JSONValue, type: String) -> [StreamDelta] {
        switch type {
        case "message_start":
            let u = json["message"]?["usage"] ?? .null
            let cacheRead = u["cache_read_input_tokens"]?.int ?? 0
            let cacheCreate = u["cache_creation_input_tokens"]?.int ?? 0
            usage.promptTokens = (u["input_tokens"]?.int ?? 0) + cacheRead + cacheCreate
            usage.cachedTokens = cacheRead
            return [.marker(type)]
        case "content_block_start":
            let index = json["index"]?.int ?? 0
            let block = json["content_block"] ?? .null
            let blockType = block["type"]?.string ?? "text"
            blockTypes[index] = blockType
            if blockType == "tool_use" {
                let toolIndex = nextToolIndex
                nextToolIndex += 1
                blockToolIndex[index] = toolIndex
                return [.toolStart(index: toolIndex, id: block["id"]?.string, name: block["name"]?.string)]
            }
            return []
        case "content_block_delta":
            let index = json["index"]?.int ?? 0
            let delta = json["delta"] ?? .null
            switch delta["type"]?.string {
            case "text_delta": return [.content(delta["text"]?.string ?? "")]
            case "thinking_delta": return [.reasoning(delta["thinking"]?.string ?? "")]
            case "input_json_delta": return [.toolArgs(index: blockToolIndex[index] ?? 0, delta: delta["partial_json"]?.string ?? "")]
            default: return []
            }
        case "message_delta":
            var out: [StreamDelta] = []
            if let out_ = json["usage"]?["output_tokens"]?.int { usage.completionTokens = out_ }
            out.append(.usage(usage))
            if let stop = json["delta"]?["stop_reason"]?.string { out.append(.finish(stop)) }
            return out
        case "message_stop":
            return [.marker(type)]
        case "error":
            return [.error(json["error"]?["message"]?.string ?? "error")]
        default:
            return []
        }
    }
}

// MARK: - Accumulator

nonisolated struct ChatOutcome: Sendable, Equatable, Codable, Hashable {
    var content = ""
    var reasoning = ""
    var toolCalls: [ChatToolCall] = []
    var usage: ChatUsage?
    var finishReason: String?
    var markers: [String] = []
    var errors: [String] = []
}

nonisolated struct ChatAccumulator: Sendable {
    private(set) var outcome = ChatOutcome()
    private var tools: [Int: ChatToolCall] = [:]
    private var doneArgs: Set<Int> = []

    init() {}

    mutating func apply(_ delta: StreamDelta) {
        switch delta {
        case .reasoning(let s): outcome.reasoning += s
        case .content(let s): outcome.content += s
        case .toolStart(let i, let id, let name):
            var call = tools[i] ?? ChatToolCall(id: id ?? "call_\(i)", name: name ?? "", arguments: "")
            if let id { call.id = id }
            if let name, !name.isEmpty { call.name = name }
            tools[i] = call
        case .toolArgs(let i, let d):
            guard !doneArgs.contains(i) else { break }
            var call = tools[i] ?? ChatToolCall(id: "call_\(i)", name: "", arguments: "")
            call.arguments += d
            tools[i] = call
        case .toolArgsDone(let i, let args):
            var call = tools[i] ?? ChatToolCall(id: "call_\(i)", name: "", arguments: "")
            if !args.isEmpty { call.arguments = args }
            tools[i] = call
            doneArgs.insert(i)
        case .usage(let u): outcome.usage = u
        case .finish(let f): outcome.finishReason = f
        case .marker(let m): outcome.markers.append(m)
        case .error(let e): outcome.errors.append(e)
        }
        outcome.toolCalls = tools.keys.sorted().compactMap { tools[$0] }
    }
}

// MARK: - Runner

/// Live timing for the streaming pill (TTFT, rolling 1 s tok/s).
struct LiveTiming: Equatable {
    var ttft: Double?
    var rollingTPS: Double?
    var elapsed: Double = 0
    var deltaCount = 0
}

struct ChatRunResult: Equatable {
    var outcome: ChatOutcome
    var ttft: Double?
    var decodeTPS: Double?
    var totalSeconds: Double
    var requestBody: JSONValue
}

enum ChatRunner {
    /// Stream one request. `onDelta` runs on the main actor for every normalised delta.
    static func run(client: OMLXClient, spec: ChatSpec,
                    onDelta: (StreamDelta, LiveTiming) -> Void = { _, _ in }) async throws -> ChatRunResult {
        let body = spec.body
        let clock = ContinuousClock()
        let start = clock.now
        var decoder = StreamDecoder(endpoint: spec.endpoint)
        var acc = ChatAccumulator()
        var timing = LiveTiming()
        var firstTokenAt: ContinuousClock.Instant?
        var window: [(ContinuousClock.Instant, Int)] = []
        let headers = spec.endpoint == .messages ? ["anthropic-version": "2023-06-01"] : [:]
        let stream = await client.stream(spec.endpoint.path, body: body, extraHeaders: headers)
        for try await event in stream {
            try Task.checkCancellation()
            for delta in decoder.decode(event) {
                let now = clock.now
                if delta.isVisibleToken {
                    if firstTokenAt == nil {
                        firstTokenAt = now
                        timing.ttft = (now - start).seconds
                    }
                    timing.deltaCount += 1
                    window.append((now, 1))
                    window.removeAll { (now - $0.0).seconds > 1.0 }
                    if let first = window.first, window.count > 1 {
                        let span = max((now - first.0).seconds, 0.05)
                        timing.rollingTPS = Double(window.count - 1) / span
                    }
                }
                timing.elapsed = (now - start).seconds
                acc.apply(delta)
                onDelta(delta, timing)
            }
        }
        let end = clock.now
        let outcome = acc.outcome
        var decodeTPS: Double?
        if let tps = outcome.usage?.serverGenerationTPS, tps > 0 {
            decodeTPS = tps
        } else if let first = firstTokenAt, let completion = outcome.usage?.completionTokens, completion > 1 {
            let span = (end - first).seconds
            if span > 0 { decodeTPS = Double(completion - 1) / span }
        }
        if let err = outcome.errors.first, outcome.content.isEmpty, outcome.toolCalls.isEmpty {
            throw OMLXError.invalidResponse(err)
        }
        return ChatRunResult(outcome: outcome, ttft: timing.ttft, decodeTPS: decodeTPS,
                             totalSeconds: (end - start).seconds, requestBody: body)
    }
}

extension Duration {
    nonisolated var seconds: Double {
        let c = components
        return Double(c.seconds) + Double(c.attoseconds) / 1e18
    }
}
