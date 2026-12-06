import Foundation

// MARK: - Benchmark (F9)

nonisolated enum BenchConstants {
    static let promptLengths = [1024, 4096, 8192, 16384, 32768, 65536, 131_072, 204_800]
    static let batchSizes = [2, 4, 8]
    static let contextProfiles = ["code_python", "code_mixed", "novel_en", "novel_ko", "novel_ja"]

    static func label(_ pp: Int) -> String {
        pp == 204_800 ? "200K" : Fmt.context(pp)
    }
}

nonisolated struct BenchmarkRequest: Sendable, Equatable {
    var modelID: String
    var promptLengths: [Int]
    var generationLength: Int = 128
    var batchSizes: [Int] = []
    var contextProfile: String = "code_python"
    var warmupMode: String = "quick"

    var json: JSONValue {
        .object([
            "model_id": .string(modelID),
            "prompt_lengths": .array(promptLengths.sorted().map { JSONValue($0) }),
            "generation_length": JSONValue(generationLength),
            "batch_sizes": .array(batchSizes.sorted().map { JSONValue($0) }),
            "context_profile": .string(contextProfile),
            "warmup_mode": .string(warmupMode),
        ])
    }

    var totalTests: Int { promptLengths.count + batchSizes.count * 2 }
}

nonisolated struct BenchResult: Sendable, Equatable, Identifiable {
    var id: String { "\(testType)-\(pp)-\(batchSize ?? 1)" }
    var testType: String
    var pp: Int
    var tg: Int
    var ttftMs: Double?
    var genTPS: Double?
    var processingTPS: Double?
    var peakMemoryBytes: Int64?
    var e2eSeconds: Double?
    var cachedTokens: Int?
    var batchSize: Int?
    var raw: JSONValue

    init(json: JSONValue) {
        raw = json
        testType = json["test_type"]?.string ?? "single"
        pp = json["pp"]?.int ?? 0
        tg = json["tg"]?.int ?? 0
        ttftMs = json["ttft_ms"]?.double ?? json["avg_ttft_ms"]?.double
        genTPS = json["gen_tps"]?.double ?? json["tg_tps"]?.double
        processingTPS = json["processing_tps"]?.double ?? json["pp_tps"]?.double
        peakMemoryBytes = json["peak_memory_bytes"]?.int64
        e2eSeconds = json["e2e_latency_s"]?.double
        cachedTokens = json["cached_tokens"]?.int
        batchSize = json["batch_size"]?.int
    }
}

nonisolated enum BenchEvent: Sendable, Equatable {
    case progress(phase: String, message: String, current: Int, total: Int)
    case result(BenchResult)
    case done(totalTime: Double?)
    case uploadDone
    case uploadSkipped(reason: String)
    case error(String)
    case other(String)

    init(json: JSONValue) {
        switch json["type"]?.string ?? "" {
        case "progress":
            self = .progress(phase: json["phase"]?.string ?? "",
                             message: json["message"]?.string ?? "",
                             current: json["current"]?.int ?? 0,
                             total: json["total"]?.int ?? 0)
        case "result": self = .result(BenchResult(json: json["data"] ?? .null))
        case "done": self = .done(totalTime: json["summary"]?["total_time"]?.double)
        case "upload_done": self = .uploadDone
        case "upload_skipped": self = .uploadSkipped(reason: json["reason"]?.string ?? "")
        case "error": self = .error(json["message"]?.string ?? "Benchmark failed")
        case let other: self = .other(other)
        }
    }

    /// oMLX's stream ends after upload_done / upload_skipped / error (not at `done`).
    var isTerminal: Bool {
        switch self {
        case .uploadDone, .uploadSkipped, .error: true
        default: false
        }
    }
}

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
