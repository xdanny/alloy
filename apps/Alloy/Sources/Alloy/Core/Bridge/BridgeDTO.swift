import Foundation

// MARK: - Envelope

nonisolated struct BridgeError: LocalizedError, Sendable, Equatable {
    var code: String
    var message: String
    var hint: String

    var errorDescription: String? { hint.isEmpty ? message : "\(message) — \(hint)" }
}

// MARK: - info

nonisolated struct ManifestModel: Sendable, Equatable, Identifiable, Hashable {
    var id: String { slug }
    var slug: String
    var alias: String
    var repo: String
    var revision: String
    var contextWindow: Int
    var present: Bool
    var path: String

    init(json: JSONValue) {
        slug = json["slug"]?.string ?? "?"
        alias = json["alias"]?.string ?? slug
        repo = json["repo"]?.string ?? ""
        revision = json["revision"]?.string ?? ""
        contextWindow = json["context_window"]?.int ?? 262_144
        present = json["present"]?.bool ?? false
        path = json["path"]?.string ?? ""
    }
}

nonisolated struct DraftModel: Sendable, Equatable, Identifiable, Hashable {
    var id: String { slug }
    var slug: String
    var path: String
}

nonisolated struct StudioPreset: Sendable, Equatable, Identifiable, Hashable {
    var id: String
    var title: String
    var subtitle: String
    var serverProfile: ServerProfile?
    var memoryGuardGB: Double?
    var model: String
    var settings: [String: JSONValue]
    var thinking: String?
    var expectedDecodeTPS: Double?
    var expectedRAMGiB: Double?
    var expectedSource: String?

    init(json: JSONValue) {
        id = json["id"]?.string ?? UUID().uuidString
        title = json["title"]?.string ?? id
        subtitle = json["subtitle"]?.string ?? ""
        serverProfile = json["server_profile"]?.string.flatMap(ServerProfile.init(rawValue:))
        memoryGuardGB = json["memory_guard_gb"]?.double
        model = json["model"]?.string ?? ""
        settings = json["settings"]?.object ?? [:]
        thinking = json["client_defaults"]?["thinking"]?.string
        expectedDecodeTPS = json["expected"]?["decode_tps"]?.double
        expectedRAMGiB = json["expected"]?["ram_gib"]?.double
        expectedSource = json["expected"]?["source"]?.string
    }

    var statsLine: String {
        var parts: [String] = []
        if let t = expectedDecodeTPS { parts.append("\(Fmt.tps(t)) tok/s") }
        if let r = expectedRAMGiB { parts.append(String(format: "%.1f GiB", r)) }
        return parts.joined(separator: " · ")
    }

    static func list(from json: JSONValue) -> [StudioPreset] {
        (json["presets"]?.array ?? []).map(StudioPreset.init(json:))
    }
}

nonisolated struct BridgeInfo: Sendable, Equatable {
    var repoPath: String
    var omlxVenv: String
    var omlxBin: String
    var modelsDir: String
    var draftsDir: String
    var models: [ManifestModel]
    var drafts: [DraftModel]
    var presets: [StudioPreset]
    var servers: JSONValue
    var runtime: JSONValue?

    init(json: JSONValue) {
        repoPath = json["repo_path"]?.string ?? ""
        omlxVenv = json["omlx_venv"]?.string ?? ""
        omlxBin = json["omlx_bin"]?.string ?? ""
        modelsDir = json["models_dir"]?.string ?? ""
        draftsDir = json["drafts_dir"]?.string ?? ""
        models = (json["models"]?.array ?? []).map(ManifestModel.init(json:))
        drafts = (json["drafts"]?.array ?? []).map { DraftModel(slug: $0["slug"]?.string ?? "?", path: $0["path"]?.string ?? "") }
        presets = StudioPreset.list(from: json["studio_presets"] ?? .null)
        servers = json["servers"] ?? .null
        runtime = json["runtime"]
    }

    var omlxSHA: String? { runtime?["revision"]?.string.map { String($0.prefix(7)) } }
}

// MARK: - clients

nonisolated struct CatalogDrift: Sendable, Equatable {
    var hasDrift: Bool
    var authDrift: Bool
    var added: [String]
    var removed: [String]
    var updated: [String]
    var deletedDefault: String?

    init(json: JSONValue) {
        hasDrift = json["has_drift"]?.bool ?? false
        authDrift = json["auth_drift"]?.bool ?? false
        added = json["added"]?.stringArray ?? []
        removed = json["removed"]?.stringArray ?? []
        updated = json["updated"]?.stringArray ?? []
        deletedDefault = json["deleted_default"]?.string
    }

    var shortSummary: String {
        var parts: [String] = []
        if !added.isEmpty { parts.append("+\(added.count)") }
        if !removed.isEmpty { parts.append("-\(removed.count)") }
        if !updated.isEmpty { parts.append("\(updated.count) updated") }
        if deletedDefault != nil { parts.append("default removed") }
        if authDrift { parts.append("API key updated") }
        return parts.joined(separator: " / ")
    }
}

nonisolated struct T3ProviderInstance: Sendable, Equatable, Identifiable {
    var id: String
    var driver: String
    var displayName: String
    var enabled: Bool
    var localBridge: Bool
    var modelCount: Int
    var detail: String

    init(json: JSONValue) {
        id = json["id"]?.string ?? "?"
        driver = json["driver"]?.string ?? id
        displayName = json["display_name"]?.string ?? id
        enabled = json["enabled"]?.bool ?? false
        localBridge = json["local_bridge"]?.bool ?? false
        modelCount = json["model_count"]?.int ?? 0
        detail = json["detail"]?.string ?? ""
    }
}

nonisolated struct ClientStatus: Sendable, Equatable, Identifiable {
    var id: String
    var displayName: String
    var binary: String?
    var installed: Bool
    var version: String?
    var cleanVersion: String?
    var updateCommand: String?
    var proto: String
    var installHint: String
    var configPaths: [String]
    var configured: Bool
    var profileConfigured: Bool
    var launchScoped: Bool
    var omlxModels: [String]
    var currentDefault: String?
    var currentThinking: String?
    var drift: String?
    var catalogDrift: CatalogDrift?
    var note: String?
    // T3 Code / Pi extras
    var t3InstallHint: String?
    var t3App: String?
    var t3Binary: String?
    var t3Installed: Bool
    var t3PiEnabled: Bool
    var t3PiModels: [String]
    var providerInstances: [T3ProviderInstance]
    var installSteps: [String]
    var mcpRegistered: Bool
    var mcpConfigPath: String?
    var mcpSupportsAuto: Bool

    init(json: JSONValue) {
        id = json["id"]?.string ?? "?"
        displayName = json["display_name"]?.string ?? id
        binary = json["binary"]?.string
        installed = json["installed"]?.bool ?? (binary != nil)
        version = json["version"]?.string
        cleanVersion = json["clean_version"]?.string
        updateCommand = json["update_command"]?.string
        proto = json["protocol"]?.string ?? ""
        installHint = json["install_hint"]?.string ?? ""
        configPaths = json["config_paths"]?.stringArray ?? []
        configured = json["configured"]?.bool ?? false
        profileConfigured = json["profile_configured"]?.bool ?? false
        launchScoped = json["launch_scoped"]?.bool ?? false
        omlxModels = json["omlx_models"]?.stringArray ?? []
        currentDefault = json["current_default"]?.string
        currentThinking = json["current_thinking"]?.string
        drift = json["drift"]?.string
        if let cd = json["catalog_drift"], cd != .null {
            catalogDrift = CatalogDrift(json: cd)
        } else {
            catalogDrift = nil
        }
        note = json["note"]?.string
        t3InstallHint = json["t3_install_hint"]?.string
        t3App = json["t3_app"]?.string
        t3Binary = json["t3_binary"]?.string
        t3Installed = json["t3_installed"]?.bool ?? false
        t3PiEnabled = json["t3_pi_enabled"]?.bool ?? false
        t3PiModels = json["t3_pi_models"]?.stringArray ?? []
        providerInstances = (json["provider_instances"]?.array ?? []).map(T3ProviderInstance.init(json:))
        installSteps = json["install_steps"]?.stringArray ?? []
        mcpRegistered = json["mcp_registered"]?.bool ?? false
        mcpConfigPath = json["mcp_config_path"]?.string
        mcpSupportsAuto = json["mcp_supports_auto"]?.bool ?? false
    }
}

nonisolated struct ClientUpdateInfo: Sendable, Equatable, Identifiable {
    var id: String
    var installedVersion: String?
    var latestVersion: String?
    var updateAvailable: Bool
    var updateCommand: String?
    var status: String
    var note: String?

    init(json: JSONValue) {
        id = json["id"]?.string ?? "?"
        installedVersion = json["installed_version"]?.string
        latestVersion = json["latest_version"]?.string
        updateAvailable = json["update_available"]?.bool ?? false
        updateCommand = json["update_command"]?.string
        status = json["status"]?.string ?? "unavailable"
        note = json["note"]?.string
    }
}

nonisolated struct MCPToolSpec: Sendable, Equatable, Identifiable {
    var id: String { name }
    var name: String
    var description: String
    var schemaJSON: String

    init(json: JSONValue) {
        name = json["name"]?.string ?? ""
        description = json["description"]?.string ?? ""
        schemaJSON = json["input_schema"]?.prettyString ?? "{}"
    }
}

nonisolated struct MCPVerifyResult: Sendable, Equatable {
    var ok: Bool
    var toolCount: Int
    var tools: [String]
    var toolSpecs: [MCPToolSpec]
    var elapsedMs: Int?
    var statusOutput: String?
    var baseURL: String
    var error: String?

    init(json: JSONValue) {
        ok = json["ok"]?.bool ?? false
        toolCount = json["tool_count"]?.int ?? 0
        tools = json["tools"]?.stringArray ?? []
        toolSpecs = (json["tool_specs"]?.array ?? []).map(MCPToolSpec.init(json:)).filter { !$0.name.isEmpty }
        elapsedMs = json["elapsed_ms"]?.int
        statusOutput = json["status_output"]?.string
        baseURL = json["base_url"]?.string ?? ""
        error = json["error"]?.string
    }
}

// MARK: - configure / command

nonisolated struct PlannedWrite: Sendable, Equatable, Identifiable {
    var id: String { path }
    var path: String
    var before: String?
    var after: String
    var backup: String?
    var changed: Bool

    init(json: JSONValue) {
        path = json["path"]?.string ?? "?"
        before = json["before"]?.string
        after = json["after"]?.string ?? ""
        backup = json["backup"]?.string
        changed = json["changed"]?.bool ?? (before != after)
    }
}

nonisolated struct ConfigurePlan: Sendable, Equatable {
    var client: String
    var dryRun: Bool
    var writes: [PlannedWrite]
    var syncedClients: [String]
    var warnings: [String]
    var previewHash: String?

    init(json: JSONValue) {
        client = json["client"]?.string ?? ""
        dryRun = json["dry_run"]?.bool ?? false
        writes = (json["writes"]?.array ?? []).map(PlannedWrite.init(json:))
        syncedClients = json["synced_clients"]?.stringArray ?? []
        warnings = json["warnings"]?.stringArray ?? []
        previewHash = json["preview_hash"]?.string
    }

    var changedCount: Int { writes.filter(\.changed).count }
}

nonisolated struct LaunchCommand: Sendable, Equatable {
    var argv: [String]
    var env: [String: String]
    var shell: String
    var rawShell: String
    var cwd: String?

    init(json: JSONValue) {
        argv = json["argv"]?.stringArray ?? []
        env = (json["env"]?.object ?? [:]).compactMapValues(\.string)
        shell = json["shell"]?.string ?? ""
        rawShell = json["raw_shell"]?.string ?? shell
        cwd = json["cwd"]?.string
    }

    init(argv: [String], env: [String: String] = [:], shell: String, rawShell: String? = nil, cwd: String? = nil) {
        self.argv = argv
        self.env = env
        self.shell = shell
        self.rawShell = rawShell ?? shell
        self.cwd = cwd
    }
}
