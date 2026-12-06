import Foundation

// MARK: - /health

nonisolated struct Health: Sendable, Equatable {
    var status: String
    var defaultModel: String?
    var pid: Int32?
    var modelCount: Int
    var loadedCount: Int
    var finalCeiling: Int64
    var currentModelMemory: Int64

    init(json: JSONValue) {
        status = json["status"]?.string ?? "unknown"
        defaultModel = json["default_model"]?.string
        pid = json["pid"]?.int.map { Int32($0) }
        let pool = json["engine_pool"]
        modelCount = pool?["model_count"]?.int ?? 0
        loadedCount = pool?["loaded_count"]?.int ?? 0
        finalCeiling = pool?["final_ceiling"]?.int64 ?? 0
        currentModelMemory = pool?["current_model_memory"]?.int64 ?? 0
    }

    var isHealthy: Bool { status == "healthy" || status == "ok" }
}

// MARK: - /admin/api/stats

nonisolated struct ServerStats: Sendable, Equatable {
    var totalPromptTokens: Int64
    var totalCompletionTokens: Int64
    var totalCachedTokens: Int64
    var totalRequests: Int64
    var cacheEfficiency: Double
    var avgPrefillTPS: Double
    var avgGenerationTPS: Double
    var uptimeSeconds: Double
    var host: String
    var port: Int
    var apiKeySet: Bool
    var mlxVersion: String?
    var mlxLMCommit: String?
    var activeModels: ActiveModels
    var runtimeCache: RuntimeCache

    init(json: JSONValue) {
        totalPromptTokens = json["total_prompt_tokens"]?.int64 ?? 0
        totalCompletionTokens = json["total_completion_tokens"]?.int64 ?? 0
        totalCachedTokens = json["total_cached_tokens"]?.int64 ?? 0
        totalRequests = json["total_requests"]?.int64 ?? 0
        cacheEfficiency = json["cache_efficiency"]?.double ?? 0
        avgPrefillTPS = json["avg_prefill_tps"]?.double ?? 0
        avgGenerationTPS = json["avg_generation_tps"]?.double ?? 0
        uptimeSeconds = json["uptime_seconds"]?.double ?? 0
        host = json["host"]?.string ?? "127.0.0.1"
        port = json["port"]?.int ?? 8000
        apiKeySet = json["api_key_set"]?.bool ?? false
        mlxVersion = json["engines"]?["mlx"]?["version"]?.string
        mlxLMCommit = json["engines"]?["mlx-lm"]?["commit"]?.string
        activeModels = ActiveModels(json: json["active_models"] ?? .null)
        runtimeCache = RuntimeCache(json: json["runtime_cache"] ?? .null)
    }

    /// Cumulative prefill seconds reconstructed from oMLX's `avg_prefill_tps = (prompt − cached) / prefill_dur`.
    var derivedPrefillDuration: Double {
        let processed = Double(totalPromptTokens - totalCachedTokens)
        return avgPrefillTPS > 0 ? processed / avgPrefillTPS : 0
    }

    /// Cumulative decode seconds reconstructed from `avg_generation_tps = completion / gen_dur`.
    var derivedGenerationDuration: Double {
        avgGenerationTPS > 0 ? Double(totalCompletionTokens) / avgGenerationTPS : 0
    }
}

nonisolated struct ActiveModels: Sendable, Equatable {
    var models: [ActiveModel]
    var modelMemoryUsed: Int64
    var modelMemoryMax: Int64
    var pressure: MemoryPressure
    var totalActiveRequests: Int
    var totalWaitingRequests: Int

    init(json: JSONValue) {
        models = json["models"]?.array?.map(ActiveModel.init(json:)) ?? []
        modelMemoryUsed = json["model_memory_used"]?.int64 ?? 0
        modelMemoryMax = json["model_memory_max"]?.int64 ?? 0
        pressure = MemoryPressure(json: json["memory_pressure"] ?? .null)
        totalActiveRequests = json["total_active_requests"]?.int ?? 0
        totalWaitingRequests = json["total_waiting_requests"]?.int ?? 0
    }

    /// Sum of live per-request decode rates across all generating requests (nil when idle).
    var liveDecodeTPS: Double? {
        let rates = models.flatMap(\.generating).compactMap(\.tokensPerSecond).filter { $0 > 0 }
        return rates.isEmpty ? nil : rates.reduce(0, +)
    }

    var livePrefillTPS: Double? {
        let rates = models.flatMap(\.prefilling).compactMap(\.speed).filter { $0 > 0 }
        return rates.isEmpty ? nil : rates.reduce(0, +)
    }
}

nonisolated struct MemoryPressure: Sendable, Equatable {
    var enabled: Bool
    var currentBytes: Int64
    var softBytes: Int64
    var hardBytes: Int64
    var level: String

    init(json: JSONValue) {
        enabled = json["enabled"]?.bool ?? false
        currentBytes = json["current_bytes"]?.int64 ?? 0
        softBytes = json["soft_bytes"]?.int64 ?? 0
        hardBytes = json["hard_bytes"]?.int64 ?? 0
        level = json["pressure_level"]?.string ?? "ok"
    }
}

nonisolated struct ActiveModel: Sendable, Equatable, Identifiable {
    var id: String
    var actualSize: Int64
    var estimatedSize: Int64
    var pinned: Bool
    var isLoading: Bool
    var loadingElapsed: Double?
    var loadingRemaining: Double?
    var activeRequests: Int
    var waitingRequests: Int
    var waiting: [WaitingRequest]
    var prefilling: [PrefillingRequest]
    var generating: [GeneratingRequest]
    var requestAbort: Bool
    var idleSeconds: Double?

    init(json: JSONValue) {
        id = json["id"]?.string ?? "?"
        actualSize = json["actual_size"]?.int64 ?? 0
        estimatedSize = json["estimated_size"]?.int64 ?? 0
        pinned = json["pinned"]?.bool ?? false
        isLoading = json["is_loading"]?.bool ?? false
        loadingElapsed = json["loading_elapsed_seconds"]?.double
        loadingRemaining = json["loading_remaining_seconds_estimate"]?.double
        activeRequests = json["active_requests"]?.int ?? 0
        waitingRequests = json["waiting_requests"]?.int ?? 0
        waiting = json["waiting"]?.array?.map(WaitingRequest.init(json:)) ?? []
        prefilling = json["prefilling"]?.array?.map(PrefillingRequest.init(json:)) ?? []
        generating = json["generating"]?.array?.map(GeneratingRequest.init(json:)) ?? []
        requestAbort = json["request_abort"]?.bool ?? (json["request_abort"].map { !$0.isNull } ?? false)
        idleSeconds = json["idle_seconds"]?.double
    }
}

nonisolated struct WaitingRequest: Sendable, Equatable, Identifiable {
    var id: String
    var queuePosition: Int
    var elapsed: Double
    var promptTokens: Int
    init(json: JSONValue) {
        id = json["request_id"]?.string ?? UUID().uuidString
        queuePosition = json["queue_position"]?.int ?? 0
        elapsed = json["elapsed_seconds"]?.double ?? 0
        promptTokens = json["prompt_tokens"]?.int ?? 0
    }
}

nonisolated struct PrefillingRequest: Sendable, Equatable, Identifiable {
    var id: String
    var processed: Int
    var total: Int
    var speed: Double?
    var eta: Double?
    var elapsed: Double?
    init(json: JSONValue) {
        id = json["request_id"]?.string ?? UUID().uuidString
        processed = json["processed"]?.int ?? 0
        total = json["total"]?.int ?? 0
        speed = json["speed"]?.double
        eta = json["eta"]?.double
        elapsed = json["elapsed"]?.double
    }
}

nonisolated struct GeneratingRequest: Sendable, Equatable, Identifiable {
    var id: String
    var elapsed: Double?
    var generatedTokens: Int
    var tokensPerSecond: Double?
    var promptTokens: Int
    var maxTokens: Int?
    init(json: JSONValue) {
        id = json["request_id"]?.string ?? UUID().uuidString
        elapsed = json["elapsed_seconds"]?.double
        generatedTokens = json["generated_tokens"]?.int ?? 0
        tokensPerSecond = json["tokens_per_second"]?.double
        promptTokens = json["prompt_tokens"]?.int ?? 0
        maxTokens = json["max_tokens"]?.int
    }
}

nonisolated struct RuntimeCache: Sendable, Equatable {
    var ssdCacheDir: String?
    var ssdUnavailable: Bool
    var totalFiles: Int
    var totalSizeBytes: Int64
    var diskMaxBytes: Int64
    var hotMaxBytes: Int64
    var hotSizeBytes: Int64
    var hotEntries: Int

    init(json: JSONValue) {
        ssdCacheDir = json["ssd_cache_dir"]?.string
        ssdUnavailable = json["ssd_cache_unavailable"]?.bool ?? false
        totalFiles = json["total_num_files"]?.int ?? 0
        totalSizeBytes = json["total_size_bytes"]?.int64 ?? 0
        diskMaxBytes = json["disk_max_bytes"]?.int64 ?? 0
        hotMaxBytes = json["hot_cache_max_bytes"]?.int64 ?? 0
        hotSizeBytes = json["hot_cache_size_bytes"]?.int64 ?? 0
        hotEntries = json["hot_cache_entries"]?.int ?? 0
    }

    var ssdFill: Double { diskMaxBytes > 0 ? Double(totalSizeBytes) / Double(diskMaxBytes) : 0 }
    var hotFill: Double { hotMaxBytes > 0 ? Double(hotSizeBytes) / Double(hotMaxBytes) : 0 }
}

// MARK: - /admin/api/bench/active

nonisolated struct BenchActive: Sendable, Equatable {
    var running: Bool
    var benchID: String?
    var modelID: String?
    var queueCount: Int

    init(json: JSONValue) {
        running = json["running"]?.bool ?? false
        benchID = json["bench_id"]?.string
        modelID = json["model_id"]?.string
        queueCount = json["queue"]?.array?.count ?? 0
    }
}
