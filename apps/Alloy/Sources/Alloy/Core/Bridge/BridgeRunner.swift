import Foundation

/// One-shot `alloy studio … --json` calls (§4.6). Fast path: `<repo>/.venv/bin/python -m alloy.studio`
/// (works before/after the CLI subparser is wired); fallback: `uv run --project <repo> python -m alloy.studio`.
/// stdout carries exactly one JSON envelope `{"bridge":1,"ok":…}`; human logs go to stderr.
nonisolated enum BridgeRunner {
    static func invocation(repo: String, args: [String]) async -> (String, [String])? {
        let venvPython = "\(repo)/.venv/bin/python"
        if FileManager.default.isExecutableFile(atPath: venvPython) {
            return (venvPython, ["-m", "alloy.studio"] + args)
        }
        if let uv = await ShellEnvironment.shared.resolve("uv", candidates: ["~/.local/bin/uv", "/opt/homebrew/bin/uv"]) {
            return (uv, ["run", "--quiet", "--project", repo, "python", "-m", "alloy.studio"] + args)
        }
        return nil
    }

    static func call(repo: String, _ args: [String], timeout: TimeInterval = 30) async throws -> JSONValue {
        guard let (exe, argv) = await invocation(repo: repo, args: args) else {
            throw BridgeError(code: "no_python", message: "Neither \(repo)/.venv nor uv was found",
                              hint: "Run `uv sync` in the repo, or set the repo path in Settings.")
        }
        var env = await ShellEnvironment.shared.environment()
        env["PYTHONPATH"] = repo
        let baseURL = args.firstIndex(of: "--base-url").flatMap { args.dropFirst($0 + 1).first }
            ?? env["OMLX_BASE_URL"] ?? "http://127.0.0.1"
        if let key = Keychain.read() {
            let isLoopback = LaunchConfig.isLoopbackHost(URL(string: baseURL)?.host() ?? "")
            if !key.hasPrefix(LaunchConfig.alloyKeyPrefix) || isLoopback {
                env["OMLX_API_KEY"] = key
            }
        }
        let result = await ProcessRunner.run(exe, argv, environment: env, cwd: repo, timeout: timeout)
        if result.timedOut {
            throw BridgeError(code: "timeout", message: "Bridge call timed out after \(Int(timeout)) s: studio \(args.first ?? "")", hint: "")
        }
        let line = result.stdout.split(separator: "\n").last(where: { $0.hasPrefix("{") }).map(String.init)
        guard let line, let json = try? JSONValue.parse(line) else {
            let tail = result.stderr.split(separator: "\n").suffix(6).joined(separator: "\n")
            throw BridgeError(code: "bad_output", message: "Bridge returned no JSON envelope (exit \(result.status))",
                              hint: tail.isEmpty ? "Is alloy/studio.py present in the repo?" : tail)
        }
        if json["ok"]?.bool == true { return json["data"] ?? .null }
        let err = json["error"] ?? .null
        throw BridgeError(code: err["code"]?.string ?? "error", message: err["message"]?.string ?? "Bridge call failed",
                          hint: err["hint"]?.string ?? "")
    }

    // MARK: Typed commands

    static func info(repo: String, probeRuntime: Bool = false) async throws -> BridgeInfo {
        BridgeInfo(json: try await call(repo: repo, ["info", "--json"] + (probeRuntime ? ["--probe-runtime"] : []),
                                        timeout: probeRuntime ? 30 : 15))
    }

    static func clients(repo: String, defaultModel: String?, baseURL: String? = nil) async throws -> [ClientStatus] {
        let order = ["pi", "codex", "opencode", "claude"]
        var args = ["clients", "--clients"] + order + ["--json"]
        if let defaultModel { args += ["--default-model", defaultModel] }
        if let baseURL, !baseURL.isEmpty { args += ["--base-url", baseURL] }
        let json = try await call(repo: repo, args, timeout: 40)
        let dict = json["clients"]?.object ?? [:]
        return order.compactMap { dict[$0].map(ClientStatus.init(json:)) }
    }

    static func checkUpdates(repo: String) async throws -> [String: ClientUpdateInfo] {
        let json = try await call(repo: repo, ["check-updates", "--clients", "pi", "codex", "opencode", "claude", "--json"], timeout: 12)
        return (json["updates"]?.object ?? [:]).mapValues(ClientUpdateInfo.init(json:))
    }

    static func configure(repo: String, client: String, model: String?, thinking: String?, context: Int?,
                          baseURL: String, makeDefault: Bool, t3: Bool, dryRun: Bool, expectedHash: String? = nil) async throws -> ConfigurePlan {
        var args = ["configure", client, "--base-url", baseURL, "--json"]
        if let model, !model.isEmpty { args += ["--model", model] }
        if let thinking { args += ["--thinking", thinking] }
        if let context { args += ["--context", String(context)] }
        if makeDefault { args.append("--make-default") }
        if t3 { args.append("--t3") }
        if dryRun { args.append("--dry-run") }
        if let expectedHash { args += ["--expected-hash", expectedHash] }
        return ConfigurePlan(json: try await call(repo: repo, args))
    }

    static func configureT3(repo: String, driver: String = "pi", enabled: Bool = true, dryRun: Bool, expectedHash: String? = nil) async throws -> ConfigurePlan {
        var args = ["configure", "t3", "--driver", driver, "--json"]
        if !enabled { args.append("--disable") }
        if dryRun { args.append("--dry-run") }
        if let expectedHash { args += ["--expected-hash", expectedHash] }
        return ConfigurePlan(json: try await call(repo: repo, args))
    }

    static func syncClients(repo: String, clients: [String]? = nil, model: String? = nil, baseURL: String, dryRun: Bool,
                            expectedHash: String? = nil) async throws -> ConfigurePlan {
        var args = ["sync", "--base-url", baseURL, "--json"]
        if let clients {
            args.append("--clients")
            args.append(contentsOf: clients)
        }
        if let model, !model.isEmpty { args += ["--model", model] }
        if dryRun { args.append("--dry-run") }
        if let expectedHash { args += ["--expected-hash", expectedHash] }
        return ConfigurePlan(json: try await call(repo: repo, args))
    }

    static func configureMCP(repo: String, client: String, baseURL: String, dryRun: Bool, expectedHash: String? = nil) async throws -> ConfigurePlan {
        var args = ["configure-mcp", client, "--base-url", baseURL, "--json"]
        if dryRun { args.append("--dry-run") }
        if let expectedHash { args += ["--expected-hash", expectedHash] }
        return ConfigurePlan(json: try await call(repo: repo, args))
    }

    static func verifyMCP(repo: String, baseURL: String) async throws -> MCPVerifyResult {
        let json = try await call(repo: repo, ["verify-mcp", "--base-url", baseURL, "--json"], timeout: 20)
        return MCPVerifyResult(json: json)
    }

    static func command(repo: String, client: String, model: String, thinking: String?, context: Int?,
                        baseURL: String, tiers: (opus: String?, sonnet: String?, haiku: String?),
                        crossSession: Bool, cwd: String?) async throws -> LaunchCommand {
        var args = ["command", client, "--model", model, "--base-url", baseURL, "--json"]
        if let thinking { args += ["--thinking", thinking] }
        if let context { args += ["--context", String(context)] }
        if let o = tiers.opus { args += ["--opus", o] }
        if let s = tiers.sonnet { args += ["--sonnet", s] }
        if let h = tiers.haiku { args += ["--haiku", h] }
        if crossSession { args.append("--cross-session") }
        if let cwd, !cwd.isEmpty { args += ["--cwd", cwd] }
        return LaunchCommand(json: try await call(repo: repo, args))
    }
}

/// Reads `profiles/studio-presets.json` directly when the bridge is unavailable (same file, same schema).
nonisolated enum PresetCatalog {
    static func load(repo: String) -> [StudioPreset] {
        let url = URL(fileURLWithPath: repo).appendingPathComponent("profiles/studio-presets.json")
        guard let data = try? Data(contentsOf: url), let json = try? JSONValue.parse(data) else { return [] }
        return StudioPreset.list(from: json)
    }
}
