import Foundation

/// Field metadata for Tweaks (§2.3). Reload-required fields need an unload/load to take effect;
/// sampling and thinking fields apply live.
nonisolated enum TweakSchema {
    static let reloadPrefixes = ["dflash_", "mtp_", "turboquant_", "moe_expert_offload_"]
    static let reloadExact: Set<String> = ["max_context_window", "qwen4_ple_ssd_offload", "trust_remote_code",
                                           "activation_fp16_enabled", "a8_prefill_enabled", "a8_prefill_min_tokens"]

    static func requiresReload(_ key: String) -> Bool {
        reloadExact.contains(key) || reloadPrefixes.contains { key.hasPrefix($0) }
    }

    /// Keys Tweaks edits directly.
    static let editableKeys: [String] = [
        "mtp_enabled", "mtp_fixed_depth", "mtp_adaptive_max_depth",
        "dflash_enabled", "dflash_draft_model", "dflash_block_size",
        "dflash_draft_window_size", "dflash_draft_quant_enabled", "dflash_draft_quant_weight_bits", "dflash_verify_mode",
        "max_context_window", "qwen4_ple_ssd_offload", "turboquant_kv_enabled", "turboquant_kv_scheme", "turboquant_kv_bits",
        "a8_prefill_enabled", "a8_prefill_min_tokens", "enable_thinking", "thinking_budget_enabled", "thinking_budget_tokens",
        "temperature", "top_p", "top_k", "min_p", "presence_penalty", "force_sampling", "max_tokens",
    ]

    /// Keys owned by Templates (read-only in Tweaks).
    static let templateKeys: [String] = ["preserve_thinking", "cache_reasoning_output", "chat_template_kwargs", "trust_remote_code", "enable_thinking"]

    static let labels: [String: String] = [
        "mtp_enabled": "MTP", "mtp_fixed_depth": "MTP depth", "mtp_adaptive_max_depth": "MTP max depth",
        "dflash_enabled": "DFlash2",
        "dflash_draft_model": "Draft model", "dflash_block_size": "Block size", "dflash_draft_window_size": "Draft window",
        "dflash_draft_quant_enabled": "Draft quant", "dflash_draft_quant_weight_bits": "Draft bits",
        "dflash_draft_quant_group_size": "Draft group size",
        "dflash_verify_mode": "Verify mode", "max_context_window": "Context", "qwen4_ple_ssd_offload": "PLE SSD offload",
        "turboquant_kv_enabled": "KV compression", "turboquant_kv_scheme": "KV scheme", "turboquant_kv_bits": "KV bits",
        "a8_prefill_enabled": "A8 prefill", "a8_prefill_min_tokens": "A8 threshold", "enable_thinking": "Thinking",
        "thinking_budget_enabled": "Thinking budget", "thinking_budget_tokens": "Budget tokens", "temperature": "Temperature",
        "top_p": "top_p", "top_k": "top_k", "min_p": "min_p", "presence_penalty": "Presence penalty",
        "force_sampling": "Force sampling", "max_tokens": "Max tokens", "trust_remote_code": "trust_remote_code",
        "preserve_thinking": "preserve_thinking", "cache_reasoning_output": "cache_reasoning_output",
        "chat_template_kwargs": "chat_template_kwargs",
    ]

    static func label(_ key: String) -> String { labels[key] ?? key }

    static let contextDetents: [Int] = [32_768, 65_536, 131_072, 262_144, 524_288, 1_048_576]
    static let a8Thresholds: [Int] = [2048, 4096, 8192]
    static let verifyModes = ["adaptive", "dflash", "greedy"]
    static let dflashBlockOptions: [Int] = [2, 4, 6, 8]
    static let mtpAdaptiveMaxOptions: [Int] = [0, 2, 3, 4, 6] // 0 = server Auto
    static let dflashWindowOptions: [Int] = [0, 1024, 2048, 4096, 8192] // 0 = server Auto

    static func affectsPerformance(_ key: String) -> Bool {
        key.hasPrefix("dflash_")
            || key.hasPrefix("mtp_")
            || key == "qwen4_ple_ssd_offload"
            || key == "a8_prefill_enabled"
            || key == "a8_prefill_min_tokens"
            || key.hasPrefix("turboquant_")
    }

    /// Compact human summary of a diff, e.g. `DFlash2 block 16→8, KV off`.
    static func summarize(_ diff: [String: (JSONValue?, JSONValue?)]) -> String {
        guard !diff.isEmpty else { return "No changes" }
        return diff.keys.sorted().prefix(4).map { key in
            let (old, new) = diff[key]!
            return "\(label(key)) \(old?.display ?? "default")→\(new?.display ?? "default")"
        }.joined(separator: ", ") + (diff.count > 4 ? " +\(diff.count - 4)" : "")
    }

    /// Normalise preset/setting values: draft slugs become `~/.omlx/drafts/<slug>` paths (what oMLX stores).
    static func normalize(key: String, value: JSONValue, draftsDir: String) -> JSONValue {
        if key == "dflash_draft_model", let s = value.string, !s.isEmpty, !s.hasPrefix("/") {
            return .string("\(draftsDir)/\(s)")
        }
        return value
    }

    /// Equality that treats `8` and `8.0`, and slug vs path drafts, as the same.
    static func same(_ a: JSONValue?, _ b: JSONValue?) -> Bool {
        let na = a.flatMap { $0.isNull ? nil : $0 }
        let nb = b.flatMap { $0.isNull ? nil : $0 }
        switch (na, nb) {
        case (nil, nil): return true
        case let (x?, y?):
            if let dx = x.double, let dy = y.double, x.string == nil, y.string == nil { return dx == dy }
            if let sx = x.string, let sy = y.string {
                return sx == sy || (sx as NSString).lastPathComponent == (sy as NSString).lastPathComponent
            }
            return x == y
        default: return false
        }
    }
}
