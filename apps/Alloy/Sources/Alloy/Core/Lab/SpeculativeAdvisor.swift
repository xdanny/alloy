import Foundation

/// Known DFlash2 draft model metadata for first-class families in Alloy.
nonisolated struct KnownDraftSpec: Sendable, Equatable {
    let family: String
    let slug: String
    let repo: String
    let diskGiB: Double
    let ramQ4GiB: Double

    /// Shell command to download this draft directly into `~/.omlx/drafts/<slug>`.
    func downloadCommand(draftsDir: String) -> String {
        let target = "\(draftsDir)/\(slug)"
        return "huggingface-cli download \(repo) --local-dir \"\(target)\""
    }
}

/// Actionable inline validation note for staged or active speculative decoding settings.
nonisolated struct SpeculativeDiagnostic: Identifiable, Sendable, Equatable {
    enum Severity: Sendable, Equatable { case error, warn, info }
    let id: String
    let severity: Severity
    let message: String
}

/// Hardware- and capability-aware speculative decoding starting point for a model.
nonisolated struct SpeculativeRecommendation: Sendable, Equatable {
    enum Mode: String, Sendable, Equatable { case off, mtp, dflash }

    let mode: Mode
    let summary: String
    let rationale: String
    let settings: [String: JSONValue]
    let missingDraft: KnownDraftSpec?

    func matches(effective: (String) -> JSONValue?, draftsDir: String) -> Bool {
        for (key, value) in settings {
            let norm = TweakSchema.normalize(key: key, value: value, draftsDir: draftsDir)
            if !TweakSchema.same(norm, effective(key)) { return false }
        }
        return true
    }
}

/// Pure, unit-tested domain logic for speculative decoding compatibility, draft matching,
/// smart defaults, and live validation.
nonisolated enum SpeculativeAdvisor {
    static let qwen4Draft = KnownDraftSpec(
        family: "Qwen4",
        slug: "qwen4-35b-dflash2",
        repo: "RadixArk/Qwen4-35B-A3B-Dflash2",
        diskGiB: 0.74,
        ramQ4GiB: 1.6
    )

    static let inklingDraft = KnownDraftSpec(
        family: "Inkling 2 Mini",
        slug: "inkling-2-mini-dflash2",
        repo: "incoai/Inkling-2-Mini-DFlash2",
        diskGiB: 0.92,
        ramQ4GiB: 1.6
    )

    enum ModelFamily: String, Sendable, Equatable {
        case qwen4
        case qwen35
        case inkling
        case other
    }

    static func family(of model: ModelEntry) -> ModelFamily {
        let low = model.id.lowercased()
        if low.contains("qwen4") || model.configModelType == "qwen4_moe" { return .qwen4 }
        if low.contains("inkling") { return .inkling }
        if low.contains("qwen3.5") || low.contains("qwen3_5") { return .qwen35 }
        return .other
    }

    static func knownDraft(for model: ModelEntry) -> KnownDraftSpec? {
        switch family(of: model) {
        case .qwen4: qwen4Draft
        case .inkling: inklingDraft
        case .qwen35, .other: nil
        }
    }

    /// Classifies how well a draft folder slug/path fits `model`.
    enum DraftFit: Sendable, Equatable {
        case recommended
        case compatible
        case mismatch(expectedFamily: String)
        case unknown
    }

    static func draftFit(for model: ModelEntry, draftPathOrSlug: String) -> DraftFit {
        let slug = (draftPathOrSlug as NSString).lastPathComponent.lowercased()
        guard !slug.isEmpty else { return .unknown }
        let fam = family(of: model)
        switch fam {
        case .qwen4:
            if slug == qwen4Draft.slug || slug.contains("qwen4") { return .recommended }
            if slug.contains("inkling") || slug.contains("qwen3") { return .mismatch(expectedFamily: "Qwen4") }
            return .unknown
        case .inkling:
            if slug == inklingDraft.slug || slug.contains("inkling") { return .recommended }
            if slug.contains("qwen") { return .mismatch(expectedFamily: "Inkling 2 Mini") }
            return .unknown
        case .qwen35:
            if slug.contains("qwen3.5") || slug.contains("qwen3_5") { return .compatible }
            if slug.contains("qwen4") || slug.contains("inkling") { return .mismatch(expectedFamily: "Qwen3.5") }
            return .unknown
        case .other:
            return .unknown
        }
    }

    /// Splits available local drafts into matching family drafts first, then other drafts.
    static func partitionDrafts(_ drafts: [DraftModel], for model: ModelEntry) -> (matching: [DraftModel], other: [DraftModel]) {
        var matching: [DraftModel] = []
        var other: [DraftModel] = []
        for draft in drafts {
            switch draftFit(for: model, draftPathOrSlug: draft.slug) {
            case .recommended, .compatible: matching.append(draft)
            case .mismatch, .unknown: other.append(draft)
            }
        }
        return (matching, other)
    }

    static func preferredLocalDraft(for model: ModelEntry, drafts: [DraftModel]) -> DraftModel? {
        let (matching, _) = partitionDrafts(drafts, for: model)
        if let exactSlug = knownDraft(for: model)?.slug,
           let exact = matching.first(where: { $0.slug.lowercased() == exactSlug }) {
            return exact
        }
        return matching.first
    }

    static func recommendedBlockSize(for model: ModelEntry) -> Int {
        let low = model.id.lowercased()
        switch family(of: model) {
        case .inkling: return 8
        case .qwen4: return (low.contains("oq6e") || low.contains("oq5e")) ? 6 : 4
        case .qwen35, .other: return 4
        }
    }

    static func recommendedVerifyMode(for model: ModelEntry, pleSSD: Bool) -> String {
        switch family(of: model) {
        case .inkling: return "adaptive"
        case .qwen4: return pleSSD ? "adaptive" : "dflash"
        case .qwen35, .other: return "adaptive"
        }
    }

    static func blockSizeHint(for model: ModelEntry) -> String? {
        let low = model.id.lowercased()
        switch family(of: model) {
        case .qwen4:
            let rec = recommendedBlockSize(for: model)
            return low.contains("oq6e") || low.contains("oq5e")
                ? "Recommended: \(rec) for 5/6-bit Qwen4 (block 8 slows Qwen4 by 10–20%)"
                : "Recommended: \(rec) for 4-bit Qwen4 (block 8 slows Qwen4 by 10–20%)"
        case .inkling:
            return "Recommended: 8 for Inkling 2 Mini"
        case .qwen35, .other:
            return "Start at 4, then test 6 and 8 with Speed Check"
        }
    }

    static func verifyModeHint(_ mode: String) -> String {
        switch mode {
        case "adaptive": "Stops early on draft rejections — best for SSD PLE offload and sampled chat."
        case "dflash": "Verifies the full draft block — fastest when weights stay resident in RAM."
        case "greedy": "Exact argmax check — pair with temperature 0 for deterministic code."
        default: "Choose how oMLX verifies draft tokens."
        }
    }

    static func draftQuantHint(bits: Int) -> String {
        switch bits {
        case 4: "~0.8–1.6 GiB RAM · fastest draft step, negligible acceptance drop."
        case 8: "~1.5–2.2 GiB RAM · higher draft precision when RAM headroom is ample."
        default: "~3 GiB RAM · full precision draft; rarely faster than 4-bit."
        }
    }

    static func mtpDepthHint(fixedDepth: Int?) -> String {
        if let fixedDepth, fixedDepth > 0 {
            return "Always speculates \(fixedDepth) token\(fixedDepth == 1 ? "" : "s") ahead each step."
        }
        return "Adjusts lookahead depth on the fly from live acceptance rate."
    }

    /// Computes the best starting speculative recipe for a model from the get-go.
    static func recommend(
        for model: ModelEntry,
        guardGB: Double,
        drafts: [DraftModel],
        pleSSD: Bool
    ) -> SpeculativeRecommendation {
        let known = knownDraft(for: model)
        let localDraft = preferredLocalDraft(for: model, drafts: drafts)
        let missingDraft: KnownDraftSpec? = (model.dflashCompatible && localDraft == nil) ? known : nil

        let activeRAMGiB: Double = {
            if model.pleSupported {
                let bytes = pleSSD ? model.pleMmapBytes : model.pleResidentBytes
                if bytes > 0 { return Double(bytes) / Fmt.gib }
            }
            return Double(model.estimatedRamBytes) / Fmt.gib
        }()

        // 1. DFlash2 when compatible + matching local draft + RAM headroom fits
        if model.dflashCompatible, let draft = localDraft {
            let draftRAM = known?.ramQ4GiB ?? 1.6
            if guardGB <= 0 || activeRAMGiB + draftRAM + 4.0 <= guardGB {
                let block = recommendedBlockSize(for: model)
                let verify = recommendedVerifyMode(for: model, pleSSD: pleSSD)
                let verifyLabel = verify == "dflash" ? "Full" : verify.capitalized
                let settings: [String: JSONValue] = [
                    "dflash_enabled": .bool(true),
                    "mtp_enabled": .bool(false),
                    "dflash_draft_model": .string(draft.path),
                    "dflash_draft_quant_enabled": .bool(true),
                    "dflash_draft_quant_weight_bits": .number(4),
                    "dflash_block_size": .number(Double(block)),
                    "dflash_verify_mode": .string(verify),
                ]
                let rationale: String
                switch family(of: model) {
                case .qwen4:
                    rationale = pleSSD
                        ? "Fastest starting point for Qwen4 with PLE SSD offload (+~1.6 GiB RAM)."
                        : "Fastest starting point for resident-RAM Qwen4 (+~1.6 GiB RAM)."
                case .inkling:
                    rationale = "Matches Inkling 2 Mini's high acceptance rate with 8-token draft blocks."
                default:
                    rationale = "Uses local draft \(draft.slug) at 4-bit (+~1.6 GiB RAM)."
                }
                return SpeculativeRecommendation(
                    mode: .dflash,
                    summary: "DFlash2 Q4 \(verifyLabel) b\(block)",
                    rationale: rationale,
                    settings: settings,
                    missingDraft: nil
                )
            }
        }

        // 2. Native MTP fallback (zero extra RAM, works without downloading a draft)
        if model.mtpCompatible {
            let settings: [String: JSONValue] = [
                "dflash_enabled": .bool(false),
                "mtp_enabled": .bool(true),
                "mtp_fixed_depth": .null,
            ]
            let rationale: String
            if let missingDraft {
                rationale = "Zero extra RAM using built-in MTP heads. Download \(missingDraft.slug) (\(String(format: "%.2f", missingDraft.diskGiB)) GiB) to unlock faster DFlash2."
            } else if model.dflashCompatible && localDraft != nil {
                rationale = "RAM headroom is tight for a DFlash2 draft; built-in MTP adds zero extra RAM."
            } else {
                rationale = "Uses this checkpoint's built-in MTP heads with zero extra RAM."
            }
            return SpeculativeRecommendation(
                mode: .mtp,
                summary: "MTP auto",
                rationale: rationale,
                settings: settings,
                missingDraft: missingDraft
            )
        }

        // 3. Off
        let reason: String
        if !model.dflashReason.isEmpty && !model.mtpReason.isEmpty {
            reason = "Neither DFlash2 nor MTP is supported by this checkpoint."
        } else if !model.mtpReason.isEmpty {
            reason = model.mtpReason
        } else if !model.dflashReason.isEmpty {
            reason = model.dflashReason
        } else {
            reason = "Standard autoregressive decoding."
        }
        return SpeculativeRecommendation(
            mode: .off,
            summary: "Off",
            rationale: reason,
            settings: [
                "dflash_enabled": .bool(false),
                "mtp_enabled": .bool(false),
            ],
            missingDraft: missingDraft
        )
    }

    /// Evaluates effective (staged + saved) settings for blocking errors and actionable tuning hints.
    static func diagnostics(
        for model: ModelEntry,
        effective: (String) -> JSONValue?,
        drafts: [DraftModel],
        guardGB: Double
    ) -> [SpeculativeDiagnostic] {
        var out: [SpeculativeDiagnostic] = []
        let dflashOn = effective("dflash_enabled")?.bool ?? false
        let mtpOn = effective("mtp_enabled")?.bool ?? false

        if dflashOn {
            if !model.dflashCompatible {
                let reason = model.dflashReason.isEmpty ? "This model does not support DFlash2 speculative decoding." : model.dflashReason
                out.append(SpeculativeDiagnostic(id: "dflash-incompatible", severity: .error, message: reason))
            }
            let draftPath = effective("dflash_draft_model")?.string ?? ""
            if draftPath.isEmpty {
                out.append(SpeculativeDiagnostic(
                    id: "dflash-no-draft",
                    severity: .error,
                    message: "Pick a draft model before applying — oMLX cannot enable DFlash2 without one."
                ))
            } else if case .mismatch(let expectedFamily) = draftFit(for: model, draftPathOrSlug: draftPath) {
                let chosen = (draftPath as NSString).lastPathComponent
                let suggestion = preferredLocalDraft(for: model, drafts: drafts)?.slug ?? knownDraft(for: model)?.slug
                let fix = suggestion.map { " Switch to \($0)." } ?? ""
                out.append(SpeculativeDiagnostic(
                    id: "dflash-draft-mismatch",
                    severity: .warn,
                    message: "Draft '\(chosen)' does not match \(expectedFamily).\(fix)"
                ))
            }

            let block = effective("dflash_block_size")?.int ?? 4
            if family(of: model) == .qwen4 && block >= 8 {
                let rec = recommendedBlockSize(for: model)
                out.append(SpeculativeDiagnostic(
                    id: "qwen4-block8",
                    severity: .warn,
                    message: "Block size \(block) usually slows Qwen4 decode by 10–20%. Try \(rec) instead."
                ))
            }

            let verify = effective("dflash_verify_mode")?.string ?? "adaptive"
            let temp = effective("temperature")?.double ?? 1.0
            if verify == "greedy" && temp > 0.05 {
                out.append(SpeculativeDiagnostic(
                    id: "greedy-with-temp",
                    severity: .warn,
                    message: "Greedy verify pairs best with temperature 0 (currently \(String(format: "%.2g", temp))). Use Adaptive or Full for sampled output."
                ))
            }

            let quantOn = effective("dflash_draft_quant_enabled")?.bool ?? true
            if !quantOn && guardGB > 0 {
                let pleSSD = effective("qwen4_ple_ssd_offload")?.bool ?? model.pleSSD
                let baseRAM = Double(model.pleSupported ? (pleSSD ? model.pleMmapBytes : model.pleResidentBytes) : model.estimatedRamBytes) / Fmt.gib
                if baseRAM + 3.2 + 4.0 > guardGB {
                    out.append(SpeculativeDiagnostic(
                        id: "fp16-tight-ram",
                        severity: .warn,
                        message: "FP16 draft adds ~3 GiB RAM near your \(Int(guardGB)) GiB guard. 4-bit gives nearly identical speed at half the memory."
                    ))
                }
            }
        } else if mtpOn {
            if !model.mtpCompatible {
                let reason = model.mtpReason.isEmpty ? "This checkpoint has no MTP heads." : model.mtpReason
                out.append(SpeculativeDiagnostic(id: "mtp-incompatible", severity: .error, message: reason))
            }
        }

        return out
    }
}
