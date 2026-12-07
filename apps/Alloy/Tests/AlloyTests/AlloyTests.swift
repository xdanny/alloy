import Foundation
import Testing
@testable import Alloy

@MainActor
@Suite("Alloy Core & UI Logic Tests")
struct AlloyTests {
    @Test("OMLXClient encodes model IDs once and preserves the encoded base path")
    func modelRequestPathEncoding() async throws {
        let baseURL = try #require(URL(string: "http://127.0.0.1:8000/proxy%2Fapi/"))
        let client = OMLXClient(baseURL: baseURL)
        for (model, encodedID) in [("org/model", "org%2Fmodel"), ("50%", "50%25"), ("mødel", "m%C3%B8del")] {
            let request = await client.makeRequest("POST", OMLXPaths.model(model, "load"))
            let url = try #require(request.url)
            let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
            #expect(components.percentEncodedPath == "/proxy%2Fapi/admin/api/models/\(encodedID)/load")
        }
    }

    @Test("Managed keys are available to IPv6 loopback but stay local when switching hosts")
    func managedConnectionKeyStaysLocal() async throws {
        let settings = StudioSettings(defaults: nil, usesKeychain: false)
        settings.host = "::1"
        settings.apiKey = "alloy_test"
        let client = OMLXClient(baseURL: settings.rootURL, apiKey: settings.connectionAPIKey)
        #expect(await client.isLocalHost)
        let request = await client.makeRequest("GET", "/admin/api/models")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer alloy_test")
        settings.host = "192.0.2.1"
        #expect(settings.connectionAPIKey == nil)
        settings.apiKey = "user-supplied"
        #expect(settings.connectionAPIKey == "user-supplied")
    }

    @Test("Applying connection settings increments the endpoint generation")
    func endpointGenerationIncrements() {
        let app = AppModel(settings: StudioSettings(defaults: nil, usesKeychain: false))
        #expect(app.endpointGeneration == 0)
        app.applyConnectionSettings()
        #expect(app.endpointGeneration == 1)
        app.applyConnectionSettings()
        #expect(app.endpointGeneration == 2)
    }

    @Test("Opening Diagnostics for a startup failure selects Cache & Logs")
    func openDiagnosticsOnLogs() {
        let app = AppModel(settings: StudioSettings(defaults: nil, usesKeychain: false))
        app.openDiagnostics(tab: "logs")
        #expect(app.diagnosticsInitialTab == "logs")
        #expect(app.showDiagnostics)
    }

    @Test("RateCalculator computes delta decode and prefill rates cleanly")
    func rateCalculatorDeltas() {
        let t0 = Date(timeIntervalSince1970: 1000)
        let t1 = Date(timeIntervalSince1970: 1002)
        let s0 = StatsSample(date: t0, promptTokens: 1000, completionTokens: 100, cachedTokens: 200,
                             prefillDuration: 0.5, generationDuration: 1.0)
        let s1 = StatsSample(date: t1, promptTokens: 3000, completionTokens: 320, cachedTokens: 1200,
                             prefillDuration: 1.5, generationDuration: 3.0)
        let rate = RateCalculator.rates(prev: s0, cur: s1)
        #expect(rate.decodeTPS != nil)
        #expect(abs((rate.decodeTPS ?? 0) - 110.0) < 0.01)
        #expect(abs((rate.prefillTPS ?? 0) - 1000.0) < 0.01)
        #expect(rate.cachedDelta == 1000)
        #expect(rate.promptDelta == 2000)
        #expect(!rate.reset)
    }

    @Test("RateCalculator resets cleanly on server restart counter drop")
    func rateCalculatorReset() {
        let t0 = Date(timeIntervalSince1970: 1000)
        let t1 = Date(timeIntervalSince1970: 1001)
        let s0 = StatsSample(date: t0, promptTokens: 5000, completionTokens: 800, cachedTokens: 1000,
                             prefillDuration: 2.0, generationDuration: 8.0)
        let s1 = StatsSample(date: t1, promptTokens: 100, completionTokens: 20, cachedTokens: 0,
                             prefillDuration: 0.1, generationDuration: 0.2)
        let rate = RateCalculator.rates(prev: s0, cur: s1)
        #expect(rate.reset)
        #expect(rate.decodeTPS == nil)
        #expect(rate.prefillTPS == nil)
    }

    @Test("ModelSettingsPatch serializes only touched keys including explicit nulls")
    func settingsPatchExplicitNulls() throws {
        let patch = ModelSettingsPatch(["temperature": .number(1.0), "mtp_fixed_depth": .null])
        let data = try JSONEncoder().encode(patch)
        let raw = String(decoding: data, as: UTF8.self)
        #expect(raw.contains("\"temperature\":1"))
        #expect(raw.contains("\"mtp_fixed_depth\":null"))
        #expect(!raw.contains("dflash_enabled"))
    }

    @Test("ExperimentRanking enforces tool-call, swap, and error gates")
    func experimentRankingGates() {
        var goodMetrics = ExperimentMetrics()
        goodMetrics.decodeTPSMedian = 106.5
        goodMetrics.prefillTPS8K = 2700
        goodMetrics.ttftWarmS = 0.25
        goodMetrics.ramGiBPeak = 29.8
        goodMetrics.swapDeltaBytes = 0
        goodMetrics.toolCallOK = true
        let good = Experiment(
            kind: "speed-check", model: "qwen4-35b-oq6e-mtp", serverProfile: "codex-64gb",
            memoryGuardGB: 48, preset: "flagship-64", settings: [:], diffFromBaseline: [:],
            sampling: "server", metrics: goodMetrics, env: ExperimentEnv(), baseline: false
        )
        var brokenMetrics = goodMetrics
        brokenMetrics.decodeTPSMedian = 140.0
        brokenMetrics.toolCallOK = false
        let brokenTool = Experiment(
            kind: "speed-check", model: "qwen4-35b-oq6e-mtp", serverProfile: "codex-64gb",
            memoryGuardGB: 48, preset: nil, settings: [:], diffFromBaseline: [:],
            sampling: "server", metrics: brokenMetrics, env: ExperimentEnv(), baseline: false
        )
        let best = ExperimentRanking.best([brokenTool, good], objective: .fastestDecode, model: "qwen4-35b-oq6e-mtp")
        #expect(best?.id == good.id)
    }

    @Test("Formatters match Alloy tabular binary GiB conventions with dot decimals")
    func formatters() {
        #expect(Fmt.tps(112.44) == "112.4")
        #expect(Fmt.tps(2710.2) == "2,710")
        #expect(Fmt.context(1_048_576) == "1M")
        #expect(Fmt.context(262_144) == "256K")
        #expect(Fmt.bytes(32_319_628_902) == "30.1 GiB")
        #expect(Fmt.bytes(536_870_912) == "512 MiB")
    }

    @Test("ModelEntry separates active PLE RAM estimate from disk footprint")
    func modelEntryPLETruthfulness() {
        let json: JSONValue = .object([
            "id": .string("qwen4-35b-oq6e-mtp"),
            "loaded": .bool(false),
            "estimated_size": .number(51_152_978_794),
            "qwen4_ple_ssd_offload_supported": .bool(true),
            "qwen4_ple_resident_bytes": .number(51_152_978_794),
            "qwen4_ple_mmap_bytes": .number(32_319_628_902),
            "settings": .object(["qwen4_ple_ssd_offload": .bool(true)]),
        ])
        let entry = ModelEntry(json: json)
        #expect(entry.estimatedRamBytes == 32_319_628_902)
        #expect(entry.diskFootprintBytes == 51_152_978_794)
        #expect(entry.displaySize == "~30.1 GiB")
    }

    @Test("SuggestedSpec adapts PLE offload to actual Mac RAM and refuses unknown models")
    func suggestedSpecHardwareMath() {
        let qwen6 = ModelEntry(json: .object([
            "id": .string("qwen4-35b-oq6e-mtp"),
            "config_model_type": .string("qwen4_moe"),
            "qwen4_ple_ssd_offload_supported": .bool(true),
            "qwen4_ple_resident_bytes": .number(51_152_978_794),
            "qwen4_ple_mmap_bytes": .number(32_319_628_902),
            "dflash_compatible": .bool(true),
            "a8_prefill_supported": .bool(true),
        ]))
        // On a 64 GB Mac (48 GiB guard), oQ6e (~47.6 GiB resident) MUST enable PLE SSD
        let spec64 = SuggestedSpec.forModel(qwen6, guardGB: 48.0, draftsDir: "/nonexistent")
        #expect(spec64 != nil)
        #expect(spec64?.settings["qwen4_ple_ssd_offload"] == .bool(true))
        #expect(spec64?.settings["temperature"] == .number(1.0))
        #expect(spec64?.settings["preserve_thinking"] == .bool(true))
        #expect(spec64?.settings["trust_remote_code"] == nil) // Never silently force custom code!

        // On a 128 GB Mac (96 GiB guard), oQ6e fits resident in RAM -> PLE SSD stays OFF for peak speed!
        let spec128 = SuggestedSpec.forModel(qwen6, guardGB: 96.0, draftsDir: "/nonexistent")
        #expect(spec128?.settings["qwen4_ple_ssd_offload"] == .bool(false))

        // Unrecognized checkpoint MUST return nil (never fabricate Qwen4 settings)
        let unknown = ModelEntry(json: .object(["id": .string("mystery-org/custom-7b-4bit")]))
        #expect(SuggestedSpec.forModel(unknown, guardGB: 48.0, draftsDir: "/nonexistent") == nil)
    }

    @Test("HFFitCalculator applies PLE-aware RAM estimates and accurate fit bands")
    func hfFitBands() {
        let guard48: Int64 = 48 * 1_073_741_824
        // Qwen4 oQ6e (45.4 GiB disk -> ~28.1 GiB RAM via PLE SSD on 48 GiB guard = Comfortable)
        let oq6 = HFFitCalculator.estimate(repoID: "mlx-community/Qwen4-35B-A3B-oQ6e-mtp", sizeBytes: Int64(45.4 * 1_073_741_824), limitBytes: guard48)
        #expect(oq6.usesPLE)
        #expect(oq6.band == .comfortable)

        // Qwen4 oQ8e (57.8 GiB disk -> ~35.8 GiB RAM via PLE SSD on 48 GiB guard = Tight)
        let oq8 = HFFitCalculator.estimate(repoID: "mlx-community/Qwen4-35B-A3B-oQ8e-mtp", sizeBytes: Int64(57.8 * 1_073_741_824), limitBytes: guard48)
        #expect(oq8.usesPLE)
        #expect(oq8.band == .tight)

        // 46.5 GiB dense non-PLE model on 48 GiB guard = Near limit (94–100%)
        let near = HFFitCalculator.estimate(repoID: "mlx-community/Dense-70B-4bit", sizeBytes: Int64(46.5 * 1_073_741_824), limitBytes: guard48)
        #expect(!near.usesPLE)
        #expect(near.band == .nearLimit)

        // 200 GiB model = Over limit
        let over = HFFitCalculator.estimate(repoID: "mlx-community/Huge-405B-4bit", sizeBytes: Int64(200 * 1_073_741_824), limitBytes: guard48)
        #expect(over.band == .overLimit)

        // Zero size = Unknown
        let unk = HFFitCalculator.estimate(repoID: "org/unknown", sizeBytes: 0, limitBytes: guard48)
        #expect(unk.band == .unknown)
    }

    @Test("SyntaxHighlighter tokenizes Python, JSON, and Swift accurately")
    func syntaxHighlighter() {
        let py = SyntaxHighlighter.tokenize("def foo():\n    # comment\n    return \"ok\" + 42", language: "python")
        #expect(py.contains { $0.kind == .keyword })
        #expect(py.contains { $0.kind == .comment })
        #expect(py.contains { $0.kind == .string })
        #expect(py.contains { $0.kind == .number })

        let json = SyntaxHighlighter.tokenize("{\"command\": \"uv\", \"enabled\": true}", language: "json")
        #expect(json.contains { $0.kind == .type }) // JSON keys highlighted as type/cyan
        #expect(json.contains { $0.kind == .string })
        #expect(json.contains { $0.kind == .keyword })
    }

    @Test("ModelMetadataBadge extracts clean family and quantization labels")
    func metadataBadges() {
        #expect(ModelMetadataBadge.family(for: "qwen4-35b-oq6e-mtp") == "Qwen4")
        #expect(ModelMetadataBadge.quant(for: "qwen4-35b-oq6e-mtp") == "oQ6e")
        #expect(ModelMetadataBadge.family(for: "inkling-2-mini-oq4e-mtp") == "Inkling")
        #expect(ModelMetadataBadge.quant(for: "qwen4-35b-unsloth-4bit") == "4-bit")
    }

    @Test("TweaksModel isolates drafts strictly by model ID")
    @MainActor
    func tweaksDraftIsolation() {
        let tm = TweaksModel()
        let mA = ModelEntry(json: .object(["id": .string("model-a"), "settings": .object(["temperature": .number(0.7)])]))
        let mB = ModelEntry(json: .object(["id": .string("model-b"), "settings": .object(["temperature": .number(0.7)])]))

        tm.selectModel(mA.id)
        tm.stage("temperature", value: .number(1.0), model: mA, draftsDir: "/tmp")
        #expect(tm.isDirty)
        #expect(tm.boundModelID == "model-a")

        // Switching to Model B MUST discard Model A's unsaved draft so it can never leak!
        tm.selectModel(mB.id)
        #expect(!tm.isDirty)
        #expect(tm.boundModelID == "model-b")
    }

    @Test("AccessibilityID registry produces distinct identifiers across screens")
    func accessibilityIDsUnique() {
        let ids = [
            AccessibilityID.toolbarStatusPill,
            AccessibilityID.toolbarServerControl,
            AccessibilityID.sidebarRoot,
            AccessibilityID.sidebarAddModel,
            AccessibilityID.sidebarMemoryFooter,
            AccessibilityID.modelsScreen,
            AccessibilityID.modelsHeroCard,
            AccessibilityID.modelsMemoryRing,
            AccessibilityID.chatScreen,
            AccessibilityID.chatComposerInput,
            AccessibilityID.chatComposerSendButton,
            AccessibilityID.connectScreen,
            AccessibilityID.connectMcpCard,
            AccessibilityID.connectMcpVerifyBtn,
            AccessibilityID.hfSheet,
            AccessibilityID.hfSearchField,
        ]
        #expect(Set(ids).count == ids.count)
    }

    @Test("MemoryRingMath keeps arc and free/overage totals consistent for loaded and unloaded models")
    func memoryRingMathConsistency() {
        let gib = Int64(1_073_741_824)
        let limit = 48 * gib

        // Loaded model (29.3 GiB) while server reports 32.3 GiB total -> 15.7 GiB free (matches sidebar)
        let loaded = MemoryRingMath.compute(
            primaryBytes: Int64(29.3 * Double(gib)),
            otherBytes: 0,
            serverUsedBytes: Int64(32.3 * Double(gib)),
            limitBytes: limit,
            isLoaded: true
        )
        #expect(!loaded.isOverLimit)
        #expect(abs((Double(loaded.signedRemainingBytes) / Double(gib)) - 15.7) < 0.05)

        // Unloaded model (34 GiB) while another model (29.3 GiB) is already loaded -> projected 63.3 GiB (over by 15.3 GiB)
        let unloadedOver = MemoryRingMath.compute(
            primaryBytes: 34 * gib,
            otherBytes: Int64(29.3 * Double(gib)),
            serverUsedBytes: Int64(29.3 * Double(gib)),
            limitBytes: limit,
            isLoaded: false
        )
        #expect(unloadedOver.isOverLimit)
        #expect(abs((Double(-unloadedOver.signedRemainingBytes) / Double(gib)) - 15.3) < 0.05)
        #expect(unloadedOver.primaryFraction + unloadedOver.otherFraction >= 0.999)
    }

    @Test("TelemetryStore hides models moved to Trash immediately and restores them if put back")
    func trashedModelFiltering() {
        let kept = ModelEntry(json: .object(["id": .string("kept-model"), "model_path": .string("/models/kept-model")]))
        let trashed = ModelEntry(json: .object(["id": .string("trashed-model"), "model_path": .string("/models/trashed-model")]))
        var trashedMap: [String: String] = ["trashed-model": "/models/trashed-model"]
        var onDisk: Set<String> = ["/models/kept-model"]

        let afterTrash = TelemetryStore.filterVisibleModels(
            [kept, trashed],
            checkLocalDisk: true,
            trashedPaths: &trashedMap,
            fileExists: { onDisk.contains($0) }
        )
        #expect(afterTrash.map(\.id) == ["kept-model"])

        // If user clicks "Put Back" in macOS Trash, model reappears automatically
        onDisk.insert("/models/trashed-model")
        let afterPutBack = TelemetryStore.filterVisibleModels(
            [kept, trashed],
            checkLocalDisk: true,
            trashedPaths: &trashedMap,
            fileExists: { onDisk.contains($0) }
        )
        #expect(afterPutBack.map(\.id) == ["kept-model", "trashed-model"])
        #expect(trashedMap.isEmpty)
    }

    @Test("Invalid ports clamp cleanly and never crash socket port check")
    func portValidationAndSafeSocket() {
        #expect(StudioSettings.clampPort(-1) == 8000)
        #expect(StudioSettings.clampPort(0) == 8000)
        #expect(StudioSettings.clampPort(65536) == 8000)
        #expect(StudioSettings.clampPort(8080) == 8080)
        #expect(ServerSupervisor.portInUse(-5) == false)
        #expect(ServerSupervisor.portInUse(0) == false)
        #expect(ServerSupervisor.portInUse(70000) == false)
    }

    @Test("Protected folder detection flags Documents, Downloads, and Desktop")
    func protectedFolderDetection() {
        let home = NSHomeDirectory()
        #expect(StudioSettings.isProtectedFolder("\(home)/Documents/workspace/repo"))
        #expect(StudioSettings.isProtectedFolder("\(home)/Downloads/repo"))
        #expect(StudioSettings.isProtectedFolder("\(home)/Desktop/repo"))
        #expect(!StudioSettings.isProtectedFolder("\(home)/.local/share/alloy"))
    }

    @Test("Hardware-proportional memory limit and cache sizing scale across Apple Silicon RAM tiers")
    func hardwareProportionalGuardAndCaches() {
        #expect(StudioSettings.autoMemoryGuardGB(forPhysicalGB: 24) == 18)
        #expect(StudioSettings.autoMemoryGuardGB(forPhysicalGB: 36) == 27)
        #expect(StudioSettings.autoMemoryGuardGB(forPhysicalGB: 48) == 36)
        #expect(StudioSettings.autoMemoryGuardGB(forPhysicalGB: 64) == 48)
        #expect(StudioSettings.autoMemoryGuardGB(forPhysicalGB: 96) == 72)
        #expect(StudioSettings.autoMemoryGuardGB(forPhysicalGB: 128) == 96)

        #expect(StudioSettings.ramScaledCacheSizes(forPhysicalGB: 36) == ("2GB", "32GB"))
        #expect(StudioSettings.ramScaledCacheSizes(forPhysicalGB: 64) == ("4GB", "64GB"))
        #expect(StudioSettings.ramScaledCacheSizes(forPhysicalGB: 128) == ("8GB", "64GB"))
    }

    @Test("Direct LaunchConfig builds declarative omlx serve arguments without touching model_settings")
    func directOmlxLaunchArguments() {
        let cfg = LaunchConfig(
            omlxBin: "/usr/local/bin/omlx",
            basePath: "/tmp/omlx",
            modelDir: "/tmp/omlx/models",
            cacheDir: "/tmp/omlx/cache",
            host: "127.0.0.1",
            port: 8000,
            guardGB: 48,
            hotCacheMaxSize: "4GB",
            ssdCacheMaxSize: "64GB",
            environment: [:]
        )
        let args = cfg.buildArguments()
        #expect(args.first == "serve")
        #expect(args.contains("--memory-guard-gb"))
        #expect(args.contains("48"))
        #expect(args.contains("--hot-cache-write-through"))
        #expect(args.contains("--paged-ssd-cache-max-size"))
        #expect(args.contains("--no-hf-cache"))
        #expect(args.contains("--sse-keepalive-mode"))
        let env = cfg.buildEnvironment()
        #expect(env["OMLX_CACHE_ENABLED"] == "true")
        #expect(env["OMLX_HOT_CACHE_WRITE_THROUGH"] == "true")
        #expect(env["OMLX_SUPERVISED"] == "alloy")
    }

    @Test("Onboarding defaults include installed catalogs needing setup or sync")
    func defaultOnboardingSelection() {
        func selection(_ id: String, installed: Bool = true, configured: Bool = false,
                       profile: Bool = false, drift: Bool = false) -> Set<ConnectClientTab> {
            let client = ClientStatus(json: .object([
                "id": .string(id), "installed": .bool(installed), "configured": .bool(configured),
                "profile_configured": .bool(profile), "catalog_drift": .object(["has_drift": .bool(drift)]),
            ]))
            return ConnectModel.defaultOnboardingSelection(from: [client])
        }
        for tab in [ConnectClientTab.pi, .opencode] {
            #expect(selection(tab.rawValue) == [tab])
            #expect(selection(tab.rawValue, configured: true, drift: true) == [tab])
            #expect(selection(tab.rawValue, configured: true).isEmpty)
            #expect(selection(tab.rawValue, installed: false, drift: true).isEmpty)
        }
        #expect(selection("codex", configured: true, drift: true).isEmpty)
        #expect(selection("codex", profile: true).isEmpty)
        #expect(selection("codex", profile: true, drift: true) == [.codex])
        #expect(selection("codex", installed: false, profile: true, drift: true).isEmpty)
        #expect(selection("claude", drift: true).isEmpty)
        #expect(selection("t3", drift: true).isEmpty)
    }

    @Test("Explicit onboarding targets preserve order and use the isolated Codex profile")
    func onboardingBridgeTargets() {
        #expect(ConnectModel.bridgeTargets(for: []).isEmpty)
        #expect(ConnectModel.bridgeTargets(for: [.claude]).isEmpty)
        #expect(ConnectModel.bridgeTargets(for: [.codex]) == ["codex-profile"])
        #expect(ConnectModel.bridgeTargets(for: Set(ConnectClientTab.allCases)) == ["pi", "opencode", "codex-profile"])

        let cm = ConnectModel()
        cm.toggleOnboarding(.claude)
        #expect(!cm.hasCustomizedSelection)
        cm.toggleOnboarding(.pi)
        #expect(cm.selectedOnboardingTabs == [.pi])
        cm.toggleOnboarding(.pi)
        #expect(cm.selectedOnboardingTabs.isEmpty)
        #expect(cm.hasCustomizedSelection)
    }

    @Test("CLI versions and update commands decode from local and registry results")
    func clientUpdateDecoding() {
        let local = ClientStatus(json: .object([
            "id": "codex", "installed": true, "version": "codex-cli 1.3.17",
            "clean_version": "1.3.17", "update_command": "brew upgrade --cask codex",
        ]))
        let update = ClientUpdateInfo(json: .object([
            "id": "codex", "installed_version": "1.3.17", "latest_version": "1.19.6",
            "update_available": true, "update_command": "brew upgrade --cask codex", "status": "update_available",
        ]))
        #expect(local.cleanVersion == "1.3.17")
        #expect(local.updateCommand == "brew upgrade --cask codex")
        #expect(update.id == local.id)
        #expect(update.installedVersion == local.cleanVersion)
        #expect(update.latestVersion == "1.19.6")
        #expect(update.updateAvailable)
        #expect(update.updateCommand == local.updateCommand)
        #expect(update.status == "update_available")

        let offline = ClientUpdateInfo(json: .object(["id": "codex", "latest_version": .null]))
        #expect(offline.status == "unavailable")
        #expect(!offline.updateAvailable)
        #expect(offline.latestVersion == nil)
        #expect(offline.updateCommand == nil)
        let legacy = ClientStatus(json: .object(["id": "pi"]))
        #expect(legacy.cleanVersion == nil)
        #expect(legacy.updateCommand == nil)
    }

    @Test("CatalogDrift and T3ProviderInstance decode accurately from studio bridge JSON")
    func catalogDriftAndT3BridgeDecoding() {
        let drift = CatalogDrift(json: .object([
            "has_drift": .bool(true),
            "auth_drift": .bool(true),
            "added": .array([.string("new-model")]),
            "removed": .array([.string("old-1"), .string("old-2")]),
            "updated": .array([]),
        ]))
        #expect(drift.hasDrift)
        #expect(drift.authDrift)
        #expect(drift.shortSummary == "+1 / -2 / API key updated")
        #expect(!CatalogDrift(json: .object([:])).authDrift)

        let inst = T3ProviderInstance(json: .object([
            "id": .string("pi"),
            "driver": .string("pi"),
            "display_name": .string("Pi (Local oMLX Bridge)"),
            "enabled": .bool(true),
            "local_bridge": .bool(true),
            "model_count": .number(3),
            "detail": .string("Bridges 3 local oMLX model(s)"),
        ]))
        #expect(inst.localBridge)
        #expect(inst.enabled)
        #expect(inst.modelCount == 3)
    }

    @Test("SpeculativeAdvisor recommends DFlash2 when draft exists, falls back to MTP when missing, and gates invalid configs")
    func speculativeAdvisorRecommendationsAndDiagnostics() {
        let qwen6 = ModelEntry(json: .object([
            "id": .string("qwen4-35b-oq6e-mtp"),
            "config_model_type": .string("qwen4_moe"),
            "dflash_compatible": .bool(true),
            "mtp_compatible": .bool(true),
            "qwen4_ple_ssd_offload_supported": .bool(true),
            "qwen4_ple_resident_bytes": .number(51_152_978_794),
            "qwen4_ple_mmap_bytes": .number(32_319_628_902),
        ]))
        let qwenDraft = DraftModel(slug: "qwen4-35b-dflash2", path: "/tmp/drafts/qwen4-35b-dflash2")
        let inklingDraft = DraftModel(slug: "inkling-2-mini-dflash2", path: "/tmp/drafts/inkling-2-mini-dflash2")

        // With matching local draft + PLE SSD offload -> DFlash2 Q4 Adaptive b6
        let recWithDraft = SpeculativeAdvisor.recommend(for: qwen6, guardGB: 48, drafts: [inklingDraft, qwenDraft], pleSSD: true)
        #expect(recWithDraft.mode == .dflash)
        #expect(recWithDraft.summary == "DFlash2 Q4 Adaptive b6")
        #expect(recWithDraft.settings["dflash_block_size"] == .number(6))
        #expect(recWithDraft.settings["dflash_verify_mode"] == .string("adaptive"))
        #expect(recWithDraft.missingDraft == nil)

        // Without local draft -> MTP fallback + reports missing Qwen4 draft download metadata
        let recNoDraft = SpeculativeAdvisor.recommend(for: qwen6, guardGB: 48, drafts: [inklingDraft], pleSSD: true)
        #expect(recNoDraft.mode == .mtp)
        #expect(recNoDraft.missingDraft?.slug == "qwen4-35b-dflash2")

        // Partition puts matching family draft first
        let parts = SpeculativeAdvisor.partitionDrafts([inklingDraft, qwenDraft], for: qwen6)
        #expect(parts.matching.map(\.slug) == ["qwen4-35b-dflash2"])
        #expect(parts.other.map(\.slug) == ["inkling-2-mini-dflash2"])

        // Diagnostics catch missing draft (error), mismatched draft (warn), Qwen4 block 8 (warn), and greedy+temp>0 (warn)
        let diagsMissing = SpeculativeAdvisor.diagnostics(
            for: qwen6,
            effective: { key in key == "dflash_enabled" ? .bool(true) : nil },
            drafts: [qwenDraft],
            guardGB: 48
        )
        #expect(diagsMissing.contains { $0.id == "dflash-no-draft" && $0.severity == .error })

        let diagsMismatch = SpeculativeAdvisor.diagnostics(
            for: qwen6,
            effective: { key in
                switch key {
                case "dflash_enabled": .bool(true)
                case "dflash_draft_model": .string(inklingDraft.path)
                case "dflash_block_size": .number(8)
                case "dflash_verify_mode": .string("greedy")
                case "temperature": .number(1.0)
                default: nil
                }
            },
            drafts: [inklingDraft, qwenDraft],
            guardGB: 48
        )
        #expect(diagsMismatch.contains { $0.id == "dflash-draft-mismatch" && $0.severity == .warn })
        #expect(diagsMismatch.contains { $0.id == "qwen4-block8" && $0.severity == .warn })
        #expect(diagsMismatch.contains { $0.id == "greedy-with-temp" && $0.severity == .warn })
    }

    @Test("ModelEntry.speculativeSummary formats DFlash2, MTP fixed/adaptive, and Off cleanly")
    func speculativeSummaryFormatting() {
        #expect(ModelEntry.speculativeSummary(from: [:]) == "Off")
        #expect(ModelEntry.speculativeSummary(from: [
            "dflash_enabled": .bool(true),
            "dflash_draft_quant_enabled": .bool(true),
            "dflash_draft_quant_weight_bits": .number(4),
            "dflash_verify_mode": .string("adaptive"),
            "dflash_block_size": .number(6),
        ]) == "DFlash2 Q4 Adaptive b6")
        #expect(ModelEntry.speculativeSummary(from: [
            "dflash_enabled": .bool(true),
            "dflash_draft_quant_enabled": .bool(false),
            "dflash_verify_mode": .string("dflash"),
            "dflash_block_size": .number(4),
        ]) == "DFlash2 FP16 Full b4")
        #expect(ModelEntry.speculativeSummary(from: [
            "mtp_enabled": .bool(true),
            "mtp_adaptive_max_depth": .number(4),
        ]) == "MTP auto≤4")
        #expect(ModelEntry.speculativeSummary(from: [
            "mtp_enabled": .bool(true),
            "mtp_fixed_depth": .number(2),
        ]) == "MTP d2")
    }

    @Test("ModelEntry detects trust_remote_code load refusals and lists top-level Python files")
    func trustRemoteCodeDetectionAndPythonFileListing() throws {
        #expect(ModelEntry.loadErrorRequiresTrustRemoteCode("Enable Trust Remote Code for this model if you trust it."))
        #expect(ModelEntry.loadErrorRequiresTrustRemoteCode("Loading requires you to pass trust_remote_code=True."))
        #expect(!ModelEntry.loadErrorRequiresTrustRemoteCode("HTTP 507: Insufficient memory to load model"))
        #expect(!ModelEntry.loadErrorRequiresTrustRemoteCode("Connection refused"))

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("alloy-trust-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try Data().write(to: tmp.appendingPathComponent("tokenization_qwen4.py"))
        try Data().write(to: tmp.appendingPathComponent("encoding_qwen4.py"))
        try Data().write(to: tmp.appendingPathComponent("config.json"))
        let sub = tmp.appendingPathComponent("subdir", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data().write(to: sub.appendingPathComponent("nested.py"))

        #expect(ModelEntry.pythonFiles(in: tmp.path) == ["encoding_qwen4.py", "tokenization_qwen4.py"])
        #expect(ModelEntry.pythonFiles(in: "") == [])
        #expect(ModelEntry.pythonFiles(in: tmp.appendingPathComponent("missing").path) == [])
    }

    @Test("LaunchConfig provisions private loopback keys and revokes legacy bypasses")
    func loopbackAdminAuthBootstrapping() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("alloy-auth-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        func makeConfig(host: String = "127.0.0.1", env: [String: String] = [:]) -> LaunchConfig {
            LaunchConfig(
                omlxBin: "/usr/bin/true", basePath: tmp.path, modelDir: tmp.path, cacheDir: tmp.path,
                host: host, port: 8000, guardGB: 48, hotCacheMaxSize: "4GB", ssdCacheMaxSize: "64GB",
                environment: env
            )
        }

        let settingsURL = tmp.appendingPathComponent("settings.json")
        let markerURL = tmp.appendingPathComponent(".alloy-auto-loopback-auth")
        #expect(makeConfig(host: "0.0.0.0").ensureLoopbackAdminAuthIfUnconfigured() == nil)
        #expect(makeConfig(env: ["OMLX_API_KEY": "secret"]).ensureLoopbackAdminAuthIfUnconfigured() == nil)
        #expect(!FileManager.default.fileExists(atPath: settingsURL.path))

        let generated = LaunchConfig.generateAlloyAPIKey()
        #expect(generated.range(of: #"^alloy_[A-Za-z0-9_-]{43}$"#, options: .regularExpression) != nil)
        let base64 = generated.dropFirst(LaunchConfig.alloyKeyPrefix.count)
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        #expect(Data(base64Encoded: base64 + "=")?.count == 32)
        #expect(generated != LaunchConfig.generateAlloyAPIKey())

        let fresh = tmp.appendingPathComponent("fresh", isDirectory: true)
        let freshKey = LaunchConfig.ensureLoopbackAdminAuthIfUnconfigured(basePath: fresh.path, host: "localhost", environment: [:])
        #expect(freshKey?.hasPrefix(LaunchConfig.alloyKeyPrefix) == true)
        let freshData = try Data(contentsOf: fresh.appendingPathComponent("settings.json"))
        let freshSettings = try JSONSerialization.jsonObject(with: freshData) as? [String: Any]
        #expect(((freshSettings?["server"] as? [String: Any])?["cors_origins"] as? [String]) == [])

        let legacy = #"{"auth":{"api_key":null,"skip_api_key_verification":true},"server":{"port":8000,"cors_origins":["*"]}}"#
        try Data(legacy.utf8).write(to: settingsURL)
        try Data().write(to: markerURL)
        let key = try #require(makeConfig(host: "::1").ensureLoopbackAdminAuthIfUnconfigured())
        #expect(key.hasPrefix(LaunchConfig.alloyKeyPrefix))
        #expect(!FileManager.default.fileExists(atPath: markerURL.path))
        let updated = try JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as? [String: Any]
        let auth = updated?["auth"] as? [String: Any]
        let server = updated?["server"] as? [String: Any]
        #expect((auth?["api_key"] as? String) == key)
        #expect((auth?["skip_api_key_verification"] as? Bool) == false)
        #expect((auth?["allow_unauthenticated_inference"] as? Bool) == false)
        #expect((server?["port"] as? Int) == 8000)
        #expect((server?["cors_origins"] as? [String]) == [])
        let attrs = try FileManager.default.attributesOfItem(atPath: settingsURL.path)
        #expect((attrs[.posixPermissions] as? Int) == 0o600)
        #expect(LaunchConfig.canEnableLoopbackAdminAuth(basePath: tmp.path, host: "127.0.0.1", environment: [:]))
        #expect(makeConfig().ensureLoopbackAdminAuthIfUnconfigured() == key)
        #expect(LaunchConfig.readAlloyManagedAPIKey(basePath: tmp.path, host: "localhost") == key)
        #expect(LaunchConfig.readAlloyManagedAPIKey(basePath: tmp.path, host: "192.0.2.1") == nil)

        let custom = #"{"auth":{"api_key":"alloy_existing","skip_api_key_verification":true},"server":{"cors_origins":["https://example.test"]}}"#
        try Data(custom.utf8).write(to: settingsURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: settingsURL.path)
        #expect(makeConfig().ensureLoopbackAdminAuthIfUnconfigured() == "alloy_existing")
        let preserved = try JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as? [String: Any]
        #expect(((preserved?["server"] as? [String: Any])?["cors_origins"] as? [String]) == ["https://example.test"])
        #expect(((preserved?["auth"] as? [String: Any])?["skip_api_key_verification"] as? Bool) == false)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: settingsURL.path)
        #expect(makeConfig().ensureLoopbackAdminAuthIfUnconfigured() == "alloy_existing")
        let hardened = try FileManager.default.attributesOfItem(atPath: settingsURL.path)
        #expect((hardened[.posixPermissions] as? Int) == 0o600)

        let keyed = #"{"auth":{"api_key":"user-key","skip_api_key_verification":true}}"#
        let nonLoopback = #"{"auth":{"skip_api_key_verification":true},"server":{"host":"0.0.0.0"}}"#
        let subKey = #"{"auth":{"sub_keys":[{"key":"other"}],"skip_api_key_verification":true}}"#
        for (contents, config, expectedKey) in [
            (keyed, makeConfig(), "user-key" as String?),
            (legacy, makeConfig(host: "0.0.0.0"), nil),
            (legacy, makeConfig(env: ["OMLX_API_KEY": "explicit"]), nil),
            (nonLoopback, makeConfig(), nil),
            (subKey, makeConfig(), nil),
        ] {
            try Data(contents.utf8).write(to: settingsURL)
            try Data().write(to: markerURL)
            #expect(!LaunchConfig.canEnableLoopbackAdminAuth(
                basePath: tmp.path, host: config.host, environment: config.environment
            ))
            #expect(config.ensureLoopbackAdminAuthIfUnconfigured() == nil)
            #expect(!FileManager.default.fileExists(atPath: markerURL.path))
            let revoked = try JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as? [String: Any]
            let auth = revoked?["auth"] as? [String: Any]
            #expect((auth?["skip_api_key_verification"] as? Bool) == false)
            #expect((auth?["api_key"] as? String) == expectedKey)
            #expect(LaunchConfig.readAlloyManagedAPIKey(basePath: tmp.path, host: "127.0.0.1") == nil)
        }

        // Parsing NUL-delimited argv (preserving spaces in --base-path and --model-dir)
        let spacedArgv = ["/opt/homebrew/bin/omlx", "serve", "--base-path", "/tmp/Application Support/oMLX", "--model-dir=/tmp/My Models", "--port", "8000"]
        #expect(ServerSupervisor.parseFlagPath("--base-path", from: spacedArgv) == "/tmp/Application Support/oMLX")
        #expect(ServerSupervisor.parseFlagPath("--model-dir", from: spacedArgv) == "/tmp/My Models")
        #expect(ServerSupervisor.parseFlagPath("--base-path", from: ["omlx", "serve", "--port", "8000"]) == nil)
        #expect(ServerSupervisor.processArguments(pid: getpid())?.isEmpty == false)
    }
}
