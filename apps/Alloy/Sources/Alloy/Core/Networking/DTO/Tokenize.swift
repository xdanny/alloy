import Foundation

// MARK: - /v1/tokenize (F10)

nonisolated struct TokenizeChatRequest: Sendable, Equatable {
    var model: String
    var messages: [JSONValue]
    var tools: [JSONValue]?
    var addGenerationPrompt = true
    var chatTemplateKwargs: [String: JSONValue]?

    var json: JSONValue {
        var o: [String: JSONValue] = [
            "model": .string(model),
            "messages": .array(messages),
            "add_generation_prompt": .bool(addGenerationPrompt),
            "return_token_strs": .bool(true),
        ]
        if let tools, !tools.isEmpty { o["tools"] = .array(tools) }
        if let chatTemplateKwargs, !chatTemplateKwargs.isEmpty { o["chat_template_kwargs"] = .object(chatTemplateKwargs) }
        return .object(o)
    }
}

nonisolated struct TokenizeResponse: Sendable, Equatable {
    var count: Int
    var maxModelLen: Int?
    var tokens: [Int]
    var tokenStrs: [String]

    init(json: JSONValue) {
        tokens = json["tokens"]?.array?.compactMap(\.int) ?? []
        count = json["count"]?.int ?? tokens.count
        maxModelLen = json["max_model_len"]?.int
        tokenStrs = json["token_strs"]?.stringArray ?? []
    }
}
