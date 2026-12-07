import Foundation

/// One entry of `/admin/api/models` (F6). Typed accessors for what the UI needs, plus the raw
/// settings dictionary so Tweaks can snapshot/diff every field oMLX exposes.
nonisolated struct ModelEntry: Sendable, Equatable, Identifiable, Hashable {
    var id: String
    var modelPath: String
    var displayName: String
    var loaded: Bool
    var isLoading: Bool
    var estimatedSize: Int64
    var actualSize: Int64
    var pinned: Bool
    var isDefault: Bool
    var isHidden: Bool
    var isHelper: Bool
    var isVirtual: Bool
    var isFavorite: Bool
    var distributed: Bool
    var engineType: String?
    var modelType: String?
    var configModelType: String?
    var modelContextLength: Int?
    var modelFormat: String?
    var mtpCompatible: Bool
    var mtpReason: String
    var dflashCompatible: Bool
    var dflashReason: String
    var pleSupported: Bool
    var pleForced: Bool
    var pleResidentBytes: Int64
    var pleMmapBytes: Int64
    var engramSupported: Bool
    var engramForced: Bool
    var engramResidentBytes: Int64
    var engramMmapBytes: Int64
    var a8PrefillSupported: Bool
    var thinkingModes: [String]
    var reasoningEffortOptions: [String]
    var reasoningEffortDefault: String?
    var preserveThinkingDefault: Bool?
    var thinkingDefault: Bool?
    var settings: [String: JSONValue]

    init(json: JSONValue) {
        id = json["id"]?.string ?? "?"
        modelPath = json["model_path"]?.string ?? ""
        displayName = json["display_name"]?.string ?? id
        loaded = json["loaded"]?.bool ?? false
        isLoading = json["is_loading"]?.bool ?? false
        estimatedSize = json["estimated_size"]?.int64 ?? 0
        actualSize = json["actual_size"]?.int64 ?? 0
        pinned = json["pinned"]?.bool ?? false
        isDefault = json["is_default"]?.bool ?? false
        isHidden = json["is_hidden"]?.bool ?? false
        isHelper = json["is_helper"]?.bool ?? false
        isVirtual = json["virtual"]?.bool ?? false
        isFavorite = json["is_favorite"]?.bool ?? false
        distributed = json["distributed"]?.bool ?? false
        engineType = json["engine_type"]?.string
        modelType = json["model_type"]?.string
        configModelType = json["config_model_type"]?.string
        modelContextLength = json["model_context_length"]?.int
        modelFormat = json["model_format"]?.string
        mtpCompatible = json["mtp_compatible"]?.bool ?? false
        mtpReason = json["mtp_compatibility_reason"]?.string ?? ""
        dflashCompatible = json["dflash_compatible"]?.bool ?? false
        dflashReason = json["dflash_compatibility_reason"]?.string ?? ""
        pleSupported = json["qwen4_ple_ssd_offload_supported"]?.bool ?? false
        pleForced = json["qwen4_ple_ssd_offload_forced"]?.bool ?? false
        pleResidentBytes = json["qwen4_ple_resident_bytes"]?.int64 ?? 0
        pleMmapBytes = json["qwen4_ple_mmap_bytes"]?.int64 ?? 0
        engramSupported = json["deepseek_v41_engram_ssd_offload_supported"]?.bool ?? false
        engramForced = json["deepseek_v41_engram_ssd_offload_forced"]?.bool ?? false
        engramResidentBytes = json["deepseek_v41_engram_resident_bytes"]?.int64 ?? 0
        engramMmapBytes = json["deepseek_v41_engram_mmap_bytes"]?.int64 ?? 0
        a8PrefillSupported = json["a8_prefill_supported"]?.bool ?? false
        thinkingModes = json["thinking_modes"]?.stringArray ?? []
        let efforts = json["reasoning_effort_options"]?.stringArray ?? []
        reasoningEffortOptions = efforts.isEmpty ? (json["reasoning_efforts"]?.stringArray ?? []) : efforts
        reasoningEffortDefault = json["reasoning_effort_default"]?.string
        preserveThinkingDefault = json["preserve_thinking_default"]?.bool
        thinkingDefault = json["thinking_default"]?.bool
        settings = json["settings"]?.object ?? [:]
    }

    // MARK: Settings accessors

    func setting(_ key: String) -> JSONValue? {
        guard let v = settings[key], !v.isNull else { return nil }
        return v
    }

    var contextWindow: Int? { setting("max_context_window")?.int ?? modelContextLength }
    var dflashEnabled: Bool { setting("dflash_enabled")?.bool ?? false }
    var mtpEnabled: Bool { setting("mtp_enabled")?.bool ?? false }
    var dflashQuantBits: Int? {
        (setting("dflash_draft_quant_enabled")?.bool ?? false) ? setting("dflash_draft_quant_weight_bits")?.int : nil
    }
    var dflashBlockSize: Int? { setting("dflash_block_size")?.int }
    var dflashVerifyMode: String? { setting("dflash_verify_mode")?.string }
    var dflashDraftWindowSize: Int? { setting("dflash_draft_window_size")?.int }
    var mtpDepth: Int? { setting("mtp_fixed_depth")?.int }
    var mtpAdaptiveMaxDepth: Int? { setting("mtp_adaptive_max_depth")?.int }
    var pleSSD: Bool { pleForced || (setting("qwen4_ple_ssd_offload")?.bool ?? false) }
    var engramSSD: Bool { engramForced || (setting("deepseek_v41_engram_ssd_offload")?.bool ?? false) }
    var kvCompressed: Bool { setting("turboquant_kv_enabled")?.bool ?? false }

    /// Matches alloy/studio.py non-chat filter so helper drafters, virtual tools, and embedding/audio models stay out of chat/harness lists.
    static let nonChatModelTypes: Set<String> = [
        "embedding", "embeddings", "rerank", "reranker", "audio", "tts", "asr", "whisper", "speech",
    ]

    var isChatSelectable: Bool {
        guard !isHidden, !isHelper, !isVirtual else { return false }
        if modelPath.hasPrefix("builtin://") { return false }
        let mtype = (modelType ?? engineType ?? "").lowercased()
        if Self.nonChatModelTypes.contains(mtype) { return false }
        return true
    }
    var kvScheme: String? { setting("turboquant_kv_scheme")?.string }
    var trustRemoteCode: Bool { setting("trust_remote_code")?.bool ?? false }
    var draftModel: String? { setting("dflash_draft_model")?.string }

    /// Concise human-readable summary of saved speculative settings for strips and tables.
    var speculativeSummary: String {
        Self.speculativeSummary(from: settings)
    }

    static func speculativeSummary(from settings: [String: JSONValue]) -> String {
        let dflashOn = settings["dflash_enabled"]?.bool ?? false
        if dflashOn {
            var parts = ["DFlash2"]
            if settings["dflash_draft_quant_enabled"]?.bool ?? false,
               let bits = settings["dflash_draft_quant_weight_bits"]?.int {
                parts.append("Q\(bits)")
            } else if settings["dflash_draft_quant_enabled"]?.bool == false {
                parts.append("FP16")
            }
            if let verify = settings["dflash_verify_mode"]?.string {
                parts.append(verify == "dflash" ? "Full" : verify.capitalized)
            }
            if let block = settings["dflash_block_size"]?.int {
                parts.append("b\(block)")
            }
            return parts.joined(separator: " ")
        }
        let mtpOn = settings["mtp_enabled"]?.bool ?? false
        if mtpOn {
            if let depth = settings["mtp_fixed_depth"]?.int {
                return "MTP d\(depth)"
            }
            if let maxD = settings["mtp_adaptive_max_depth"]?.int {
                return "MTP auto≤\(maxD)"
            }
            return "MTP auto"
        }
        return "Off"
    }

    /// Estimated unified RAM footprint for the active PLE/Engram mode (uses actualSize when loaded,
    /// mmapBytes when SSD offload is active or server-forced, otherwise residentBytes/estimatedSize).
    var estimatedRamBytes: Int64 {
        if loaded && actualSize > 0 { return actualSize }
        if pleSupported && pleSSD && pleMmapBytes > 0 { return pleMmapBytes }
        if pleSupported && !pleSSD && pleResidentBytes > 0 { return pleResidentBytes }
        if engramSupported && engramSSD && engramMmapBytes > 0 { return engramMmapBytes }
        if engramSupported && !engramSSD && engramResidentBytes > 0 { return engramResidentBytes }
        return estimatedSize
    }

    /// Disk/checkpoint size on SSD (useful when PLE/Engram SSD offload splits RAM vs disk).
    var diskFootprintBytes: Int64 {
        max(estimatedSize, pleResidentBytes, engramResidentBytes)
    }

    /// Size shown in the sidebar & header: live RAM when loaded, PLE/Engram-aware RAM estimate otherwise.
    var displaySize: String {
        if loaded && actualSize > 0 {
            return "\(Fmt.gibString(actualSize, decimals: 1)) GiB"
        }
        let ram = estimatedRamBytes
        guard ram > 0 else { return "—" }
        let decimals = ((pleSupported && pleSSD) || (engramSupported && engramSSD)) ? 1 : 0
        return "~\(Fmt.gibString(ram, decimals: decimals)) GiB"
    }

    /// Short alias (e.g. `qwen4-6bit`) when known; otherwise oMLX's display_name or raw id.
    var alias: String {
        if let short = ModelAliases.reverse[id] { return short }
        return displayName.isEmpty ? id : displayName
    }

    /// Speculative decoding badge text: `DFlash2·Q4`, `DFlash2`, `MTP·d2`, `MTP·auto`, or nil.
    var speculativeBadge: String? {
        if dflashEnabled {
            if let bits = dflashQuantBits { return "DFlash2·Q\(bits)" }
            return "DFlash2"
        }
        if mtpEnabled { return "MTP·" + (mtpDepth.map { "d\($0)" } ?? "auto") }
        return nil
    }

    /// True when an oMLX or Hugging Face load error indicates `trust_remote_code` must be enabled.
    static func loadErrorRequiresTrustRemoteCode(_ message: String) -> Bool {
        let low = message.lowercased()
        return low.contains("trust_remote_code") || low.contains("trust remote code")
    }

    /// Sorted top-level `.py` files inside a local model directory (safe, non-recursive inspection).
    static func pythonFiles(in modelPath: String) -> [String] {
        guard !modelPath.isEmpty else { return [] }
        let url = URL(fileURLWithPath: modelPath, isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]
        ) else { return [] }
        return entries
            .filter {
                $0.pathExtension.lowercased() == "py"
                && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            }
            .map(\.lastPathComponent)
            .sorted()
    }

    var localPythonFiles: [String] { Self.pythonFiles(in: modelPath) }
}

nonisolated enum ModelAliases {
    static let table: [String: String] = [
        "qwen4-6bit": "qwen4-35b-oq6e-mtp",
        "qwen4-5bit": "qwen4-35b-oq5e-mtp",
        "qwen4": "qwen4-35b-oq4e-mtp",
        "qwen4-unsloth": "qwen4-35b-unsloth-4bit",
        "qwen3.5": "qwen3.5-35b-optiq-4bit",
        "inkling": "inkling-2-mini-oq4e-mtp",
    ]
    static let reverse: [String: String] = Dictionary(uniqueKeysWithValues: table.map { ($1, $0) })

    static func alias(for slug: String) -> String { reverse[slug] ?? slug }
    static func slug(for aliasOrSlug: String) -> String { table[aliasOrSlug] ?? aliasOrSlug }
}

// MARK: - Settings patch (F7: PUT /admin/api/models/{id}/settings, extra="forbid")

/// Only touched keys are encoded. An explicit `.null` means "reset to server default"; absent means untouched.
nonisolated struct ModelSettingsPatch: Sendable, Equatable, Encodable {
    private(set) var values: [String: JSONValue] = [:]

    init(_ values: [String: JSONValue] = [:]) { self.values = values }

    subscript(key: String) -> JSONValue? {
        get { values[key] }
        set { values[key] = newValue }
    }

    mutating func set(_ key: String, _ value: JSONValue) { values[key] = value }
    mutating func reset(_ key: String) { values[key] = .null }
    mutating func untouch(_ key: String) { values.removeValue(forKey: key) }

    var isEmpty: Bool { values.isEmpty }
    var keys: [String] { values.keys.sorted() }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(values)
    }

    func jsonData() throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return try e.encode(self)
    }
}
