import Darwin
import Foundation
import Synchronization
import Testing
@testable import Alloy

@Suite("Chat harnesses")
struct HarnessRunnerTests {
    private static let apiKey = "harness-fixture-super-secret"
    private static let project = "/Users/example/Project with spaces"
    private static let runDirectory = "/private/tmp/Alloy Harness Run"
    private static let prompt = "-first line\n@second 🧪\n"

    private static let model = ModelEntry(json: .object([
        "id": "qwen4-fixture",
        "model_context_length": 131_072,
        "reasoning_effort_options": .array(["off", "low", "medium", "high", "xhigh"]),
        "settings": .object(["max_context_window": 32_768, "max_tokens": 2_048]),
        "preserve_thinking_default": true,
    ]))

    @Test func harnessMetadataAndDirect() async throws {
        #expect(ChatHarness.allCases.map(\.label) == ["Direct", "Pi", "Codex", "OpenCode", "Claude"])
        #expect(ChatHarness.direct.executableName == nil)
        #expect(ChatHarness.direct.connectTabID == nil)
        #expect(ChatHarness.direct.installHint == nil)
        #expect(await HarnessRunner.resolveExecutable(for: .direct) == nil)
        #expect(throws: (any Error).self) { try Self.build(.direct) }
        #expect(ChatHarness.pi.protocolLabel == "/v1/chat/completions")
        #expect(ChatHarness.codex.protocolLabel == "/v1/responses")
        #expect(ChatHarness.opencode.protocolLabel == "/v1/chat/completions")
        #expect(ChatHarness.claude.protocolLabel == "/v1/messages")
        #expect(ChatHarness.opencode.candidatePaths.first == "~/.opencode/bin/opencode")
        for harness in ChatHarness.allCases where harness.isCLI {
            #expect(harness.connectTabID == harness.id)
            #expect(harness.installHint?.isEmpty == false)
            #expect(harness.candidatePaths.count == 3)
        }
    }

    @Test(arguments: [ChatHarness.pi, .codex, .opencode, .claude])
    func credentialIsolation(_ harness: ChatHarness) throws {
        let plan = try Self.build(harness)
        #expect(plan.environment["PATH"] == "/opt/homebrew/bin:/bin")
        #expect(plan.environment["USER"] == "example")
        #expect(plan.environment["LANG"] == "en_US.UTF-8")
        #expect(plan.environment["LC_CTYPE"] == "UTF-8")
        #expect(plan.environment["OMLX_API_KEY"] == Self.apiKey)
        #expect(plan.environment["HOME"] == Self.runDirectory + "/home")
        #expect(plan.environment["TMPDIR"] == Self.runDirectory + "/tmp")
        #expect(plan.environment["XDG_CONFIG_HOME"] == Self.runDirectory + "/xdg/config")
        #expect(plan.environment["XDG_DATA_HOME"] == Self.runDirectory + "/xdg/data")
        #expect(plan.environment["XDG_CACHE_HOME"] == Self.runDirectory + "/xdg/cache")
        #expect(plan.environment["XDG_STATE_HOME"] == Self.runDirectory + "/xdg/state")
        #expect(plan.environment["NO_PROXY"] == "127.0.0.1,localhost")
        for key in ["OPENAI_API_KEY", "ANTHROPIC_AUTH_TOKEN", "GITHUB_TOKEN", "HTTP_PROXY", "NODE_OPTIONS"] {
            #expect(plan.environment[key] == nil)
        }
        let secretsInEnv = plan.environment.filter { $0.value.contains(Self.apiKey) }.keys.sorted()
        #expect(secretsInEnv == (harness == .claude ? ["ANTHROPIC_API_KEY", "OMLX_API_KEY"] : ["OMLX_API_KEY"]))
        #expect(!plan.arguments.contains { $0.contains(Self.apiKey) || $0.contains(Self.prompt) })
        #expect(!plan.filesToWrite.values.contains { String(decoding: $0, as: UTF8.self).contains(Self.apiKey) })
        #expect(plan.promptStdin == Data(Self.prompt.utf8))
        #expect(try Self.build(harness, key: "").environment["OMLX_API_KEY"] == "omlx-local")
        #expect(try Self.build(harness, key: nil).environment["OMLX_API_KEY"] == "omlx-local")
    }

    @Test func piArgvAndModelSchema() throws {
        let plan = try Self.build(.pi)
        let agent = Self.runDirectory + "/pi"
        #expect(plan.arguments == [
            "--agent-dir", agent, "--print", "--mode", "json", "--no-session", "--offline",
            "--no-approve", "--no-extensions", "--no-mcp", "--no-skills", "--no-prompt-templates",
            "--no-themes", "--no-context-files", "--tools", "read,grep,find,ls",
            "--provider", "omlx", "--model", "qwen4-fixture", "--thinking", "high",
        ])
        #expect(plan.workingDirectory == Self.project)
        let bytes = try #require(plan.filesToWrite[agent + "/models.json"])
        let config = try JSONValue.parse(bytes)
        let provider = try #require(config["providers"]?["omlx"])
        #expect(provider["baseUrl"]?.string == "http://127.0.0.1:8000/prefix/v1")
        #expect(provider["api"]?.string == "openai-completions")
        #expect(provider["apiKey"]?.string == "$OMLX_API_KEY")
        #expect(provider["authHeader"]?.bool == true)
        #expect(provider["models"]?.array?.count == 1)
        let model = try #require(provider["models"]?[0])
        #expect(model["id"]?.string == "qwen4-fixture")
        #expect(model["contextWindow"]?.int == 32_768)
        #expect(model["maxTokens"]?.int == 2_048)
        #expect(model["input"]?.stringArray == ["text"])
        #expect(model["reasoning"]?.bool == true)
        #expect(model["thinkingLevelMap"]?["xhigh"]?.string == "xhigh")
        #expect(model["thinkingLevelMap"]?["minimal"]?.isNull == true)
        #expect(model["thinkingLevelMap"]?["max"]?.isNull == true)
        let compat = try #require(model["compat"])
        #expect(compat["thinkingFormat"]?.string == "chat-template")
        #expect(compat["supportsReasoningEffort"]?.bool == true)
        let kwargs = try #require(compat["chatTemplateKwargs"])
        #expect(kwargs["enable_thinking"]?["$var"]?.string == "thinking.enabled")
        #expect(kwargs["reasoning_effort"]?["$var"]?.string == "thinking.effort")
        #expect(kwargs["reasoning_effort"]?["omitWhenOff"]?.bool == true)
        #expect(kwargs["preserve_thinking"]?.bool == true)
    }

    @Test func thinkingUsesModelCapabilities() throws {
        let plain = ModelEntry(json: .object(["id": "plain", "model_context_length": 1024]))
        let plan = try Self.build(.pi, model: plain, thinking: "high", cwd: nil)
        #expect(!plan.arguments.contains("--thinking"))
        #expect(plan.workingDirectory == Self.runDirectory + "/work")
        let bytes = try #require(plan.filesToWrite[Self.runDirectory + "/pi/models.json"])
        let model = try #require(try JSONValue.parse(bytes)["providers"]?["omlx"]?["models"]?[0])
        #expect(model["reasoning"]?.bool == false)
        #expect(model["compat"] == nil)
        #expect(model["maxTokens"]?.int == 1024)
        #expect(try !Self.build(.pi, thinking: "max").arguments.contains("--thinking"))
        #expect(try Array(Self.build(.pi, thinking: "off").arguments.suffix(2)) == ["--thinking", "off"])

        let templateOnly = ModelEntry(json: .object(["id": "template-only", "thinking_modes": .array(["auto", "off"])]))
        let templatePlan = try Self.build(.pi, model: templateOnly, thinking: "medium")
        let templateBytes = try #require(templatePlan.filesToWrite[Self.runDirectory + "/pi/models.json"])
        let compat = try JSONValue.parse(templateBytes)["providers"]?["omlx"]?["models"]?[0]?["compat"]
        #expect(compat?["supportsReasoningEffort"]?.bool == false)
        #expect(compat?["chatTemplateKwargs"]?["reasoning_effort"] == nil)
        #expect(templatePlan.arguments.suffix(2) == ["--thinking", "medium"])
    }

    @Test func codexArgvAndProvider() throws {
        let plan = try Self.build(.codex)
        #expect(plan.arguments == [
            "exec", "--json", "--ephemeral", "--ignore-user-config", "--ignore-rules",
            "--skip-git-repo-check", "--color", "never", "--sandbox", "read-only", "-C", Self.project, "-m", "qwen4-fixture",
            "-c", #"approval_policy="never""#, "-c", #"web_search="disabled""#,
            "-c", #"shell_environment_policy.inherit="none""#, "-c", #"model_provider="omlx""#,
            "-c", #"model_providers.omlx.name="oMLX""#,
            "-c", #"model_providers.omlx.base_url="http://127.0.0.1:8000/prefix/v1""#,
            "-c", #"model_providers.omlx.env_key="OMLX_API_KEY""#,
            "-c", #"model_providers.omlx.wire_api="responses""#,
            "-c", "model_providers.omlx.requires_openai_auth=false",
            "-c", "model_context_window=32768", "-",
        ])
        #expect(plan.environment["CODEX_HOME"] == Self.runDirectory + "/codex")
        #expect(plan.workingDirectory == Self.project)
        #expect(plan.filesToWrite.isEmpty)
        let noContext = ModelEntry(json: .object(["id": "plain", "model_context_length": 0]))
        #expect(try !Self.build(.codex, model: noContext).arguments.contains { $0.hasPrefix("model_context_window") })
    }

    @Test func openCodeArgvAndRestrictedConfig() throws {
        let plan = try Self.build(.opencode)
        #expect(plan.arguments == [
            "run", "--pure", "--format", "json", "--thinking", "--title", "Alloy harness test",
            "--dir", Self.project, "--model", "omlx/qwen4-fixture",
        ])
        #expect(plan.workingDirectory == Self.runDirectory + "/work")
        #expect(plan.filesToWrite.isEmpty)
        let rawConfig = try #require(plan.environment["OPENCODE_CONFIG_CONTENT"])
        let config = try JSONValue.parse(rawConfig)
        #expect(config["enabled_providers"]?.stringArray == ["omlx"])
        #expect(config["share"]?.string == "disabled")
        #expect(config["autoupdate"]?.bool == false)
        #expect(config["mcp"]?.object?.isEmpty == true)
        #expect(config["lsp"]?.bool == false)
        #expect(config["formatter"]?.bool == false)
        #expect(config["permission"] == .object(["*": "deny", "read": "allow", "glob": "allow", "grep": "allow", "list": "allow"]))
        #expect(rawConfig.contains(#""permission":{"*":"deny","#))
        let provider = try #require(config["provider"]?["omlx"])
        #expect(provider["npm"]?.string == "@ai-sdk/openai-compatible")
        #expect(provider["options"]?["baseURL"]?.string == "http://127.0.0.1:8000/prefix/v1")
        #expect(provider["options"]?["apiKey"]?.string == "{env:OMLX_API_KEY}")
        #expect(provider["models"]?["qwen4-fixture"]?["limit"]?["context"]?.int == 32_768)
        #expect(provider["models"]?["qwen4-fixture"]?["limit"]?["output"]?.int == 2_048)
        #expect(provider["models"]?["qwen4-fixture"]?["tool_call"]?.bool == true)
        for flag in ["PROJECT_CONFIG", "DEFAULT_PLUGINS", "MODELS_FETCH", "AUTOUPDATE", "SHARE", "LSP_DOWNLOAD", "CLAUDE_CODE"] {
            #expect(plan.environment["OPENCODE_DISABLE_" + flag] == "1")
        }
    }

    @Test func claudeArgvAndProvider() throws {
        let plan = try Self.build(.claude)
        #expect(plan.arguments == [
            "--bare", "--print", "--verbose", "--input-format", "text", "--output-format", "stream-json",
            "--include-partial-messages", "--no-session-persistence", "--strict-mcp-config", "--no-chrome",
            "--model", "qwen4-fixture", "--permission-mode", "dontAsk",
            "--tools", "Read,Glob,Grep", "--allowedTools", "Read,Glob,Grep",
        ])
        #expect(plan.workingDirectory == Self.project)
        #expect(plan.filesToWrite.isEmpty)
        #expect(plan.environment["CLAUDE_CONFIG_DIR"] == Self.runDirectory + "/claude")
        #expect(plan.environment["ANTHROPIC_BASE_URL"] == "http://127.0.0.1:8000/prefix")
        #expect(plan.environment["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] == "1")
        #expect(plan.environment["CLAUDE_CODE_ATTRIBUTION_HEADER"] == "0")
        for key in ["ANTHROPIC_MODEL", "ANTHROPIC_DEFAULT_OPUS_MODEL", "ANTHROPIC_DEFAULT_SONNET_MODEL",
                    "ANTHROPIC_DEFAULT_HAIKU_MODEL", "CLAUDE_CODE_SUBAGENT_MODEL"] {
            #expect(plan.environment[key] == "qwen4-fixture")
        }
    }

    @Test(arguments: [ChatHarness.pi, .codex, .opencode, .claude])
    func sessionLaunchPlans(_ harness: ChatHarness) throws {
        let directory = "/private/tmp/Alloy Session"
        let id = "eaf91835-3054-4c45-b39b-4e4b39676822"
        let first = try Self.build(harness, session: HarnessSessionConfig(
            sessionDirectory: directory, sessionID: id, isResume: false
        ))
        let resumed = try Self.build(harness, session: HarnessSessionConfig(
            sessionDirectory: directory, sessionID: id, isResume: true
        ))
        let fallback = try Self.build(harness, session: HarnessSessionConfig(
            sessionDirectory: directory, sessionID: "", isResume: true
        ))
        let ephemeral = try Self.build(harness)
        #expect(ephemeral.sessionDirectory == nil)

        for plan in [first, resumed, fallback] {
            #expect(plan.sessionDirectory == directory)
            #expect(plan.runDirectory == Self.runDirectory)
            #expect(plan.promptStdin == Data(Self.prompt.utf8))
            #expect(plan.environment["OMLX_API_KEY"] == Self.apiKey)
            #expect(!plan.arguments.contains { $0.contains(Self.apiKey) || $0.contains(Self.prompt) })
            #expect(plan.filesToWrite.keys.allSatisfy { $0.hasPrefix(Self.runDirectory + "/") })
            #expect(!plan.filesToWrite.values.contains { String(decoding: $0, as: UTF8.self).contains(Self.apiKey) })
            #expect(!plan.environment.values.contains { $0.hasPrefix("/Users/example/") })
        }

        switch harness {
        case .pi:
            let args = ["--session-dir", directory + "/pi-sessions", "--session-id", id]
            var expected = ephemeral.arguments
            let index = try #require(expected.firstIndex(of: "--no-session"))
            expected.replaceSubrange(index...index, with: args)
            #expect(first.arguments == expected)
            #expect(resumed.arguments == expected)
            #expect(!fallback.arguments.contains("--session-id"))
            #expect(fallback.arguments.contains(directory + "/pi-sessions"))
            #expect(first.environment == ephemeral.environment)
        case .codex:
            #expect(first.arguments == ephemeral.arguments.filter { $0 != "--ephemeral" })
            #expect(resumed.arguments == [
                "exec", "resume", "--json", "--ignore-user-config", "--ignore-rules", "--skip-git-repo-check",
                "-m", "qwen4-fixture", "-c", #"approval_policy="never""#, "-c", #"sandbox_mode="read-only""#,
                "-c", #"web_search="disabled""#, "-c", #"shell_environment_policy.inherit="none""#,
                "-c", #"model_provider="omlx""#, "-c", #"model_providers.omlx.name="oMLX""#,
                "-c", #"model_providers.omlx.base_url="http://127.0.0.1:8000/prefix/v1""#,
                "-c", #"model_providers.omlx.env_key="OMLX_API_KEY""#,
                "-c", #"model_providers.omlx.wire_api="responses""#,
                "-c", "model_providers.omlx.requires_openai_auth=false",
                "-c", "model_context_window=32768", id, "-",
            ])
            #expect(fallback.arguments.suffix(2) == ["--last", "-"])
            #expect(resumed.workingDirectory == Self.project)
            #expect(first.environment["CODEX_HOME"] == directory + "/codex")
            #expect(resumed.environment == first.environment)
        case .opencode:
            #expect(first.arguments == ephemeral.arguments)
            #expect(resumed.arguments == first.arguments + ["--session", id])
            #expect(fallback.arguments == first.arguments + ["--continue"])
            #expect(first.environment["XDG_DATA_HOME"] == directory + "/xdg/data")
            #expect(first.environment["XDG_STATE_HOME"] == directory + "/xdg/state")
            #expect(first.environment["XDG_CACHE_HOME"] == ephemeral.environment["XDG_CACHE_HOME"])
            #expect(first.environment["OPENCODE_CONFIG_CONTENT"] == ephemeral.environment["OPENCODE_CONFIG_CONTENT"])
            #expect(resumed.environment == first.environment)
            let cached = try Self.build(harness, cache: "/private/tmp/AlloyCache", session: HarnessSessionConfig(
                sessionDirectory: directory, sessionID: id, isResume: true
            ))
            #expect(cached.environment["XDG_CACHE_HOME"] == "/private/tmp/AlloyCache")
        case .claude:
            let shared = ephemeral.arguments.filter { $0 != "--no-session-persistence" }
            #expect(first.arguments == shared + ["--session-id", id])
            #expect(resumed.arguments == shared + ["--resume", id])
            #expect(fallback.arguments == shared + ["--continue"])
            #expect(first.environment["CLAUDE_CONFIG_DIR"] == directory + "/claude")
            #expect(first.environment["HOME"] == directory + "/home")
            #expect(resumed.environment == first.environment)
            let invalidUUID = try Self.build(harness, session: HarnessSessionConfig(
                sessionDirectory: directory, sessionID: "not-a-uuid", isResume: false
            ))
            #expect(invalidUUID.arguments == shared)
        case .direct:
            Issue.record("Direct does not launch a CLI")
        }
    }

    @Test func sessionPlanValidatesPathsAndUsesStableWorkspace() throws {
        let relative = HarnessSessionConfig(sessionDirectory: "relative-session", sessionID: nil, isResume: false)
        #expect(throws: (any Error).self) { try Self.build(.pi, session: relative) }
        let directory = "/private/tmp/Alloy Session"
        let invalidID = HarnessSessionConfig(sessionDirectory: directory, sessionID: "--last", isResume: true)
        #expect(throws: (any Error).self) { try Self.build(.codex, session: invalidID) }
        let session = HarnessSessionConfig(sessionDirectory: directory, sessionID: nil, isResume: false)
        let workspace = directory + "/work"
        for harness in [ChatHarness.pi, .codex, .claude] {
            #expect(try Self.build(harness, cwd: nil, session: session).workingDirectory == workspace)
        }
        let openCode = try Self.build(.opencode, cwd: nil, session: session)
        #expect(openCode.workingDirectory == Self.runDirectory + "/work")
        #expect(openCode.arguments.contains(workspace))
    }

    @Test func extractsSessionIDsFromJSONL() {
        let fixtures: [(ChatHarness, String)] = [
            (.pi, #"{"type":"session_start","session_id":"fixture-session"}"#),
            (.pi, #"{"type":"agent_start","sessionId":"fixture-session"}"#),
            (.pi, #"{"type":"session","id":"fixture-session"}"#),
            (.codex, #"{"type":"thread.started","thread_id":"fixture-session"}"#),
            (.codex, #"{"type":"turn.started","session_id":"fixture-session"}"#),
            (.opencode, #"{"type":"step_start","sessionID":"fixture-session"}"#),
            (.opencode, #"{"type":"step_start","part":{"sessionID":"fixture-session"}}"#),
            (.claude, #"{"type":"system","subtype":"init","session_id":"fixture-session"}"#),
        ]
        for (harness, event) in fixtures {
            var reducer = HarnessEventReducer(harness: harness)
            #expect(reducer.snapshot().sessionID == nil)
            Self.consume(&reducer, [event, #"{"type":"ignored"}"#])
            #expect(reducer.snapshot().sessionID == "fixture-session", "\(harness.label) \(event)")
        }
    }

    @Test func sessionHandleLifecycle() throws {
        let handle = HarnessSessionHandle(harness: .pi, modelID: Self.model.id, workingDirectory: Self.project,
                                          endpointGeneration: 4)
        defer { handle.cleanup() }
        let first = handle.nextConfig()
        let root = URL(fileURLWithPath: first.sessionDirectory, isDirectory: true)
        #expect(root.deletingLastPathComponent().path == FileManager.default.temporaryDirectory.path)
        #expect(root.lastPathComponent.hasPrefix("alloy-harness-session-"))
        let permissions = try FileManager.default.attributesOfItem(atPath: root.path)[.posixPermissions] as? Int
        #expect(permissions == 0o700)
        #expect(!first.isResume)
        #expect(handle.turnCount == 0)
        #expect(first.sessionID == handle.sessionID)
        #expect(UUID(uuidString: handle.sessionID) != nil)
        #expect(handle.matches(harness: .pi, modelID: Self.model.id, workingDirectory: Self.project, endpointGeneration: 4))
        #expect(!handle.matches(harness: .claude, modelID: Self.model.id, workingDirectory: Self.project, endpointGeneration: 4))
        #expect(!handle.matches(harness: .pi, modelID: "different", workingDirectory: Self.project, endpointGeneration: 4))
        #expect(!handle.matches(harness: .pi, modelID: Self.model.id, workingDirectory: nil, endpointGeneration: 4))
        #expect(!handle.matches(harness: .pi, modelID: Self.model.id, workingDirectory: Self.project, endpointGeneration: 5))

        handle.recordCompletedTurn(snapshotSessionID: "reported-id")
        #expect(handle.nextConfig() == HarnessSessionConfig(
            sessionDirectory: first.sessionDirectory, sessionID: "reported-id", isResume: true
        ))
        handle.recordCompletedTurn(snapshotSessionID: nil)
        #expect(handle.sessionID == "reported-id")
        #expect(handle.turnCount == 2)
        handle.cleanup()
        handle.cleanup()
        #expect(!FileManager.default.fileExists(atPath: root.path))
        #expect(!handle.matches(harness: .pi, modelID: Self.model.id, workingDirectory: Self.project, endpointGeneration: 4))
        handle.recordCompletedTurn(snapshotSessionID: "late")
        #expect(handle.turnCount == 2)

        var codex: HarnessSessionHandle? = HarnessSessionHandle(
            harness: .codex, modelID: Self.model.id, workingDirectory: nil, endpointGeneration: 4
        )
        let unassigned = try #require(codex?.nextConfig())
        #expect(unassigned.sessionID == nil)
        #expect(unassigned.sessionDirectory != root.path)
        #expect(FileManager.default.fileExists(atPath: unassigned.sessionDirectory))
        codex = nil
        #expect(!FileManager.default.fileExists(atPath: unassigned.sessionDirectory))
    }

    @Test(arguments: ["file:///tmp/server", "http://user:password@localhost", "http://localhost?token=hidden", "https://localhost/#token"])
    func rejectsUnsupportedBaseURL(_ url: String) throws {
        let baseURL = try #require(URL(string: url))
        #expect(throws: (any Error).self) { try Self.build(.codex, url: baseURL) }
    }

    @Test func byteFramingAcrossUTF8AndCRLF() throws {
        var reducer = HarnessEventReducer(harness: .codex)
        let first = #"{"type":"item.completed","item":{"id":"m1","type":"agent_message","text":"🧪 ✓"}}"#
        let last = #"{"type":"turn.completed","usage":{"input_tokens":8,"output_tokens":2}}"#
        let data = Data((first + "\r\n\r\n" + last).utf8)
        let allLines = data.flatMap { reducer.feed(Data([$0])) }
        #expect(allLines == [Data(first.utf8)])
        for line in allLines { reducer.consume(line) }
        let trailingLine = reducer.finish()
        reducer.consume(try #require(trailingLine))
        let remainder = reducer.finish()
        #expect(remainder == nil)
        #expect(reducer.snapshot().content == "🧪 ✓")
        #expect(reducer.snapshot().usage?.promptTokens == 8)
    }

    @Test func piDeltasSnapshotsToolLifecycleAndUsage() throws {
        var reducer = HarnessEventReducer(harness: .pi)
        Self.consume(&reducer, [
            #"{"type":"message_start","message":{"role":"assistant"}}"#,
            #"{"type":"message_update","assistantMessageEvent":{"type":"thinking_delta","contentIndex":0,"delta":"Think"}}"#,
            #"{"type":"message_update","assistantMessageEvent":{"type":"thinking_end","contentIndex":0,"content":"Think first"}}"#,
            #"{"type":"message_update","assistantMessageEvent":{"type":"text_delta","contentIndex":1,"delta":"Let me "},"usage":{"input":10,"output":2,"cacheRead":2}}"#,
            #"{"type":"message_update","assistantMessageEvent":{"type":"text_delta","contentIndex":1,"delta":"read."}}"#,
            #"{"type":"message_update","assistantMessageEvent":{"type":"text_end","contentIndex":1,"content":"Let me read."}}"#,
            #"{"type":"message_update","assistantMessageEvent":{"type":"toolcall_start","contentIndex":2,"id":"read-1","toolName":"read"}}"#,
            #"{"type":"message_update","assistantMessageEvent":{"type":"toolcall_delta","contentIndex":2,"delta":"{\"path\":"}}"#,
        ])
        #expect(reducer.snapshot().content == "Let me read.")
        #expect(reducer.snapshot().reasoning == "Think first")
        #expect(reducer.snapshot().toolCalls.first?.arguments == #"{"path":"#)
        #expect(reducer.snapshot().toolCalls.first?.status == .running)
        Self.consume(&reducer, [
            #"{"type":"message_update","assistantMessageEvent":{"type":"toolcall_end","contentIndex":2,"toolCall":{"id":"read-1","name":"read","arguments":{"path":"README.md"}}}}"#,
            #"{"type":"message_end","message":{"role":"assistant","content":[{"type":"thinking","thinking":"Think first"},{"type":"text","text":"Let me read."},{"type":"toolCall","id":"read-1","name":"read","arguments":{"path":"README.md"}}],"usage":{"input":10,"output":4,"cacheRead":2,"cacheWrite":1},"stopReason":"toolUse"}}"#,
            #"{"type":"tool_execution_start","toolCallId":"read-1","toolName":"read","args":{"path":"README.md"}}"#,
            #"{"type":"tool_execution_update","toolCallId":"read-1","partialResult":{"content":[{"type":"text","text":"Par"}]}}"#,
        ])
        #expect(reducer.snapshot().toolCalls.first?.output == "Par")
        Self.consume(&reducer, [
            #"{"type":"tool_execution_end","toolCallId":"read-1","result":{"content":[{"type":"text","text":"Done"}]},"isError":false,"durationMs":7}"#,
            #"{"type":"tool_execution_end","toolCallId":"read-2","toolName":"read","result":{"content":[{"type":"text","text":"Missing"}]},"isError":true}"#,
            #"{"type":"message_start","message":{"role":"assistant"}}"#,
            #"{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":" Here it is."}],"usage":{"input":16,"output":3,"cacheRead":8},"stopReason":"stop"}}"#,
            #"{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":" Here it is."}],"usage":{"input":16,"output":3,"cacheRead":8},"stopReason":"stop"}}"#,
            #"{"type":"agent_end","messages":[{"role":"assistant","content":[{"type":"text","text":" Here it is."}]}],"willRetry":false}"#,
            #"{"type":"agent_settled","aborted":false}"#,
        ])
        let result = reducer.snapshot(exitCode: 0, finished: true)
        #expect(result.content == "Let me read. Here it is.")
        #expect(result.reasoning == "Think first")
        #expect(result.toolCalls.map(\.id) == ["read-1", "read-2"])
        #expect(result.toolCalls.map(\.status) == [.completed, .error])
        #expect(result.toolCalls.first?.toolCall.parsedArguments?["path"]?.string == "README.md")
        #expect(result.toolCalls.first?.output == "Done")
        #expect(result.toolCalls.first?.durationMs == 7)
        #expect(result.usage == ChatUsage(promptTokens: 37, completionTokens: 7, cachedTokens: 10))
        #expect(result.terminalError == nil)
    }

    @Test func piRecoveredErrorIsOnlyDiagnostic() {
        var reducer = HarnessEventReducer(harness: .pi)
        Self.consume(&reducer, [
            #"{"type":"message_end","message":{"role":"assistant","stopReason":"error","errorMessage":"Temporary upstream failure"}}"#,
            #"{"type":"agent_end","willRetry":true}"#,
            #"{"type":"message_start","message":{"role":"assistant"}}"#,
            #"{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"Recovered"}],"stopReason":"stop"}}"#,
            #"{"type":"agent_settled","aborted":false}"#,
        ])
        let snapshot = reducer.snapshot(exitCode: 0, finished: true)
        #expect(snapshot.content == "Recovered")
        #expect(snapshot.diagnostics == ["Temporary upstream failure"])
        #expect(snapshot.terminalError == nil)
    }

    @Test func codexItemsAreSnapshotsAndRecoveredWarningsAreDiagnostic() {
        var reducer = HarnessEventReducer(harness: .codex)
        Self.consume(&reducer, [
            #"{"type":"error","message":"Reconnecting"}"#,
            #"{"type":"item.started","item":{"id":"r","type":"reasoning","text":"Che"}}"#,
            #"{"type":"item.completed","item":{"id":"r","type":"reasoning","text":"Checking"}}"#,
            #"{"type":"item.started","item":{"id":"c","type":"command_execution","command":"ls","status":"in_progress"}}"#,
            #"{"type":"item.updated","item":{"id":"c","type":"command_execution","aggregated_output":"READ","status":"in_progress"}}"#,
            #"{"type":"item.completed","item":{"id":"c","type":"command_execution","aggregated_output":"README.md","exit_code":0,"status":"completed","duration_ms":9}}"#,
            #"{"type":"item.completed","item":{"id":"mcp","type":"mcp_tool_call","tool":"read","arguments":{"x":1},"status":"failed","error":{"message":"Unavailable"}}}"#,
            #"{"type":"item.updated","item":{"id":"a","type":"agent_message","text":"Here"}}"#,
            #"{"type":"item.completed","item":{"id":"a","type":"agent_message","text":"Here it is"}}"#,
            #"{"type":"turn.completed","usage":{"input_tokens":18,"cached_input_tokens":4,"output_tokens":6,"reasoning_output_tokens":3}}"#,
        ])
        let result = reducer.snapshot(exitCode: 0, finished: true)
        #expect(result.content == "Here it is")
        #expect(result.reasoning == "Checking")
        #expect(result.diagnostics == ["Reconnecting"])
        #expect(result.terminalError == nil)
        #expect(result.toolCalls.map(\.id) == ["c", "mcp"])
        #expect(result.toolCalls.map(\.status) == [.completed, .error])
        #expect(result.toolCalls.first?.arguments == "ls")
        #expect(result.toolCalls.first?.output == "README.md")
        #expect(result.toolCalls.first?.durationMs == 9)
        #expect(result.toolCalls.last?.output == "Unavailable")
        #expect(result.usage == ChatUsage(promptTokens: 18, completionTokens: 6, cachedTokens: 4, reasoningTokens: 3))
    }

    @Test func openCodeDeduplicatesPartsAndCountsEachStepOnce() {
        var reducer = HarnessEventReducer(harness: .opencode)
        Self.consume(&reducer, [
            #"{"type":"reasoning","part":{"id":"reason","text":"Consider"}}"#,
            #"{"type":"text","part":{"id":"text","text":"Hello"}}"#,
            #"{"type":"text","part":{"id":"text","text":"Hello world"}}"#,
            #"{"type":"tool_use","part":{"id":"part1","callID":"read-1","tool":"read","state":{"status":"running","input":{"filePath":"README.md"}}}}"#,
            #"{"type":"tool_use","part":{"id":"part1","callID":"read-1","tool":"read","state":{"status":"completed","output":"Content","time":{"start":100,"end":118}}}}"#,
            #"{"type":"tool_use","part":{"id":"part2","tool":"grep","state":{"status":"error","error":"No match"}}}"#,
            #"{"type":"step_finish","part":{"id":"step1","tokens":{"input":10,"output":3,"reasoning":2,"cache":{"read":4,"write":2}}}}"#,
            #"{"type":"step_finish","part":{"id":"step1","tokens":{"input":10,"output":3,"reasoning":2,"cache":{"read":4,"write":2}}}}"#,
            #"{"type":"step_finish","part":{"id":"step2","tokens":{"input":8,"output":6,"reasoning":1,"cache":{"read":4}}}}"#,
        ])
        let result = reducer.snapshot(exitCode: 0, finished: true)
        #expect(result.content == "Hello world")
        #expect(result.reasoning == "Consider")
        #expect(result.toolCalls.map(\.id) == ["read-1", "part2"])
        #expect(result.toolCalls.map(\.status) == [.completed, .error])
        #expect(result.toolCalls.first?.toolCall.parsedArguments?["filePath"]?.string == "README.md")
        #expect(result.toolCalls.first?.output == "Content")
        #expect(result.toolCalls.first?.durationMs == 18)
        #expect(result.toolCalls.last?.output == "No match")
        #expect(result.usage == ChatUsage(promptTokens: 28, completionTokens: 9, cachedTokens: 8, reasoningTokens: 3))
        #expect(result.terminalError == nil)
        #expect(HarnessEventReducer(harness: .opencode).snapshot(exitCode: 0, finished: true).terminalError ==
                "OpenCode exited before completing a step.")
    }

    @Test func claudeDeduplicatesBlockSnapshotsWithSharedMessageID() {
        var reducer = HarnessEventReducer(harness: .claude)
        Self.consume(&reducer, [
            #"{"type":"stream_event","api_message_id":"wrapper","event":{"type":"message_start","message":{"id":"msg","usage":{"input_tokens":10,"cache_read_input_tokens":4}}}}"#,
            #"{"type":"stream_event","api_message_id":"wrapper","event":{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}}"#,
            #"{"type":"stream_event","api_message_id":"wrapper","event":{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"Think"}}}"#,
            #"{"type":"assistant","uuid":"a","message":{"id":"msg","content":[{"type":"thinking","thinking":"Thinking"}]}}"#,
            #"{"type":"stream_event","event":{"type":"content_block_stop","index":0}}"#,
            #"{"type":"stream_event","event":{"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}}"#,
            #"{"type":"stream_event","event":{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Look "}}}"#,
            #"{"type":"stream_event","event":{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"here"}}}"#,
            #"{"type":"assistant","uuid":"b","message":{"id":"msg","content":[{"type":"text","text":"Look here."}]}}"#,
            #"{"type":"stream_event","event":{"type":"content_block_stop","index":1}}"#,
            #"{"type":"stream_event","event":{"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"tool-1","name":"Read","input":{}}}}"#,
            #"{"type":"stream_event","event":{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{\"file_path\":"}}}"#,
        ])
        #expect(reducer.snapshot().content == "Look here.")
        #expect(reducer.snapshot().reasoning == "Thinking")
        #expect(reducer.snapshot().toolCalls.first?.arguments == #"{"file_path":"#)
        Self.consume(&reducer, [
            #"{"type":"stream_event","event":{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"\"README.md\"}"}}}"#,
            #"{"type":"assistant","uuid":"c","message":{"id":"msg","content":[{"type":"tool_use","id":"tool-1","name":"Read","input":{"file_path":"README.md"}}]}}"#,
            #"{"type":"stream_event","event":{"type":"content_block_stop","index":2}}"#,
            #"{"type":"assistant","uuid":"b","message":{"id":"msg","content":[{"type":"text","text":"Look here."}]}}"#,
            #"{"type":"stream_event","event":{"type":"message_delta","usage":{"output_tokens":5}}}"#,
            #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"tool-1","is_error":true,"content":[{"type":"text","text":"Denied"}]}]}}"#,
            #"{"type":"assistant","message":{"id":"next","content":[{"type":"text","text":" Done."}]}}"#,
        ])
        #expect(reducer.snapshot().usage == ChatUsage(promptTokens: 14, completionTokens: 5, cachedTokens: 4))
        Self.consume(&reducer, [
            #"{"type":"result","subtype":"success","result":"Duplicate final text","usage":{"input_tokens":20,"output_tokens":8,"cache_read_input_tokens":7,"cache_creation_input_tokens":3}}"#,
        ])
        let result = reducer.snapshot(exitCode: 0, finished: true)
        #expect(result.content == "Look here. Done.")
        #expect(result.reasoning == "Thinking")
        #expect(result.toolCalls.map(\.id) == ["tool-1"])
        #expect(result.toolCalls.first?.status == .error)
        #expect(result.toolCalls.first?.output == "Denied")
        #expect(result.toolCalls.first?.toolCall.parsedArguments?["file_path"]?.string == "README.md")
        #expect(result.usage == ChatUsage(promptTokens: 30, completionTokens: 8, cachedTokens: 7))
        #expect(result.terminalError == nil)
    }

    @Test func claudeResultIsFallbackWhenNoAssistantTextArrives() {
        var reducer = HarnessEventReducer(harness: .claude)
        Self.consume(&reducer, [#"{"type":"result","subtype":"success","result":"Fallback"}"#])
        #expect(reducer.snapshot(exitCode: 0, finished: true).content == "Fallback")
    }

    @Test(arguments: [
        [#"{"type":"message_end","message":{"role":"assistant","stopReason":"error","errorMessage":"Provider refused"}}"#,
         #"{"type":"agent_settled","aborted":false}"#],
        [#"{"type":"turn.failed","error":{"message":"Provider refused"}}"#],
        [#"{"type":"error","error":{"name":"APIError","data":{"message":"Provider refused"}}}"#],
        [#"{"type":"result","subtype":"error_during_execution","is_error":true,"errors":["Provider refused"]}"#],
    ].enumerated().map { FailureFixture(harness: ChatHarness.allCases[$0.offset + 1], lines: $0.element) })
    func structuredErrorWinsEvenWhenExitCodeIsZero(_ fixture: FailureFixture) {
        var reducer = HarnessEventReducer(harness: fixture.harness)
        Self.consume(&reducer, fixture.lines)
        let snapshot = reducer.snapshot(exitCode: 0, finished: true)
        #expect(snapshot.exitCode == 0)
        #expect(snapshot.terminalError == "Provider refused")
        #expect(snapshot.diagnostics.contains("Provider refused"))
    }

    @Test(.timeLimit(.minutes(1)))
    func subprocessDrainsBothPipesReceivesPromptAndCleansUp() async throws {
        let prompt = Self.prompt + String(repeating: "input 🧪\n", count: 40_000)
        let run = Self.freshRunDirectory()
        let plan = Self.fixturePlan(run: run, prompt: prompt, script: #"""
            use Cwd 'getcwd';
            use JSON::PP 'encode_json';
            alarm 10;
            die "wrong working directory" unless getcwd() =~ m{/work$};
            for my $var (qw(HOME TMPDIR XDG_CONFIG_HOME XDG_DATA_HOME XDG_CACHE_HOME XDG_STATE_HOME CODEX_HOME)) {
                die "missing directory $var" unless -d $ENV{$var};
            }
            my @mode = stat("$ENV{HOME}/..");
            die "run directory was not private" unless ($mode[2] & 0777) == 0700;
            open(my $file, '<', 'config.json') or die $!;
            die "wrong fixture config" unless <$file> eq "fixture config";
            close $file;
            select(STDERR); $| = 1; select(STDOUT); $| = 1;
            my $warning = "warning " x 2000;
            for (1..6) {
                print STDERR $warning;
                print '{"type":"item.updated","item":{"id":"a","type":"agent_message","text":"', ('x' x 12000), '"}}', "\n";
            }
            my $key = $ENV{OMLX_API_KEY};
            print STDERR "\nkey: ", substr($key, 0, 12);
            select(undef,undef,undef,0.12);
            print STDERR substr($key, 12), " final warning\n";
            local $/;
            my $prompt = <STDIN>;
            print encode_json({type => 'item.completed', item => {
                id => 'a', type => 'agent_message',
                text => "bytes=" . length($prompt) . "; ends_with_input=" . ($prompt =~ /input .{4}\n$/ ? 'yes' : 'no')
            }}), "\r\n";
            print '{"type":"turn.completed","usage":{"input_tokens":19,"output_tokens":5}}';
            """#, files: [run + "/work/config.json": Data("fixture config".utf8)])
        let updates = Mutex([HarnessRunSnapshot]())
        let result = await HarnessRunner.run(plan: plan) { snapshot in
            updates.withLock { $0.append(snapshot) }
        }
        let observed = updates.withLock { $0 }
        #expect(result.content == "bytes=\(prompt.utf8.count); ends_with_input=yes")
        #expect(result.finished)
        #expect(result.exitCode == 0)
        #expect(result.terminalError == nil)
        #expect(result.usage == ChatUsage(promptTokens: 19, completionTokens: 5))
        #expect(result.firstOutput.map { $0 > 0 && $0 <= result.elapsed } == true)
        #expect(result.stderrTail.utf8.count <= 16_384)
        #expect(result.stderrTail.contains("key: [redacted] final warning"))
        #expect(observed.contains { !$0.finished && $0.firstOutput != nil })
        #expect(observed.last == result)
        #expect(!observed.contains { $0.stderrTail.contains(Self.apiKey.prefix(12)) })
        #expect(!FileManager.default.fileExists(atPath: run))
    }

    @Test(.timeLimit(.minutes(1)))
    func subprocessReportsRedactedStructuredFailureEvenWithExitZero() async {
        let run = Self.freshRunDirectory()
        let plan = Self.fixturePlan(run: run, script: #"""
            use JSON::PP 'encode_json';
            my $key = $ENV{OMLX_API_KEY};
            print encode_json({type => "thread.started", thread_id => $key}), "\n";
            print encode_json({type => "turn.failed", error => {message => "Rejected $key"}}), "\n";
            print STDERR "Auth $key\n";
            """#)
        let result = await HarnessRunner.run(plan: plan)
        #expect(result.finished)
        #expect(result.exitCode == 0)
        #expect(result.sessionID == nil)
        #expect(result.terminalError == "Rejected [redacted]")
        #expect(result.diagnostics == ["Rejected [redacted]"])
        #expect(result.stderrTail == "Auth [redacted]\n")
        #expect(!FileManager.default.fileExists(atPath: run))
    }

    @Test(.timeLimit(.minutes(1)))
    func subprocessKeepsPrivateSessionAcrossRuns() async throws {
        let handle = HarnessSessionHandle(harness: .codex, modelID: Self.model.id, workingDirectory: nil,
                                          endpointGeneration: 0)
        defer { handle.cleanup() }
        let root = handle.sessionDirectory
        let marker = root + "/codex/marker"
        let script = #"""
            my $root = $ENV{CODEX_HOME} . "/..";
            for my $dir (qw(pi-sessions codex xdg xdg/data xdg/state claude home work)) {
                my @mode = lstat("$root/$dir");
                die "session directory $dir missing or not private" unless -d _ && ($mode[2] & 0777) == 0700;
            }
            my $marker = "$ENV{CODEX_HOME}/marker";
            my $mode = -e $marker ? "resumed" : "created";
            open(my $file, '>>', $marker) or die $!;
            print $file "$mode\n";
            close $file;
            print '{"type":"thread.started","thread_id":"fixture-thread"}', "\n";
            """#
        for expected in ["created\n", "created\nresumed\n"] {
            let run = Self.freshRunDirectory()
            let result = await HarnessRunner.run(plan: Self.fixturePlan(run: run, script: script, sessionDirectory: root))
            #expect(result.terminalError == nil, "\(result.stderrTail)")
            #expect(result.sessionID == "fixture-thread")
            #expect(!FileManager.default.fileExists(atPath: run))
            #expect(try String(contentsOfFile: marker, encoding: .utf8) == expected)
        }
        handle.cleanup()
        #expect(!FileManager.default.fileExists(atPath: root))
    }

    @Test(.timeLimit(.minutes(1)))
    func subprocessRejectsOverlappingPathsAndSymlinkedSessionStorage() async throws {
        let handle = HarnessSessionHandle(harness: .codex, modelID: Self.model.id, workingDirectory: nil,
                                          endpointGeneration: 0)
        defer { handle.cleanup() }
        let root = handle.sessionDirectory
        let overlapping = await HarnessRunner.run(plan: Self.fixturePlan(run: root, script: "", sessionDirectory: root))
        #expect(overlapping.terminalError?.contains("requires its own temporary directory") == true)
        #expect(FileManager.default.fileExists(atPath: root))

        let target = Self.freshRunDirectory()
        try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(atPath: target) }
        try FileManager.default.createSymbolicLink(atPath: root + "/xdg", withDestinationPath: target)
        let run = Self.freshRunDirectory()
        let symlinked = await HarnessRunner.run(plan: Self.fixturePlan(run: run, script: "", sessionDirectory: root))
        #expect(symlinked.terminalError?.contains("must be private and owned") == true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: target).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: run))
    }

    @Test(.timeLimit(.minutes(1)))
    func subprocessHandlesEarlyExitAndBrokenStdin() async {
        let run = Self.freshRunDirectory()
        let plan = Self.fixturePlan(run: run, prompt: String(repeating: "never read", count: 100_000), script: #"exit 4;"#)
        let result = await HarnessRunner.run(plan: plan)
        #expect(result.exitCode == 4)
        #expect(result.terminalError == "Codex exited with status 4.")
        #expect(result.firstOutput == nil)
        #expect(!FileManager.default.fileExists(atPath: run))
    }

    @Test(.timeLimit(.minutes(1)))
    func subprocessLaunchFailureCleansUpAndPreservesExistingDirectories() async throws {
        let missingRun = Self.freshRunDirectory()
        let missing = Self.fixturePlan(run: missingRun, script: "", executable: "/nonexistent/alloy-harness-fixture")
        let launchResult = await HarnessRunner.run(plan: missing)
        #expect(launchResult.finished)
        #expect(launchResult.exitCode == nil)
        #expect(launchResult.terminalError?.contains("Launch Codex") == true)
        #expect(!FileManager.default.fileExists(atPath: missingRun))

        let existingRun = Self.freshRunDirectory()
        try FileManager.default.createDirectory(atPath: existingRun, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(atPath: existingRun) }
        let existing = Self.fixturePlan(run: existingRun, script: "")
        let existingResult = await HarnessRunner.run(plan: existing)
        #expect(existingResult.finished)
        #expect(existingResult.exitCode == nil)
        #expect(existingResult.terminalError?.contains("Create harness run directory") == true)
        #expect(FileManager.default.fileExists(atPath: existingRun))
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellationSendsTERMAndPreservesOutput() async throws {
        let run = Self.freshRunDirectory()
        let plan = Self.fixturePlan(run: run, script: #"""
            alarm 10;
            $SIG{TERM} = sub { print STDERR "received TERM\n"; exit 42; };
            $| = 1;
            print '{"type":"item.completed","item":{"id":"a","type":"agent_message","text":"ready"}}', "\n";
            while (1) { sleep 1; }
            """#)
        let (ready, signal) = AsyncStream.makeStream(of: Bool.self)
        let task = Task {
            await HarnessRunner.run(plan: plan) { snapshot in
                if snapshot.content == "ready" { signal.yield(true) }
                if snapshot.finished { signal.finish() }
            }
        }
        defer { task.cancel() }
        var events = ready.makeAsyncIterator()
        try #require(await events.next() == true)
        task.cancel()
        let result = await task.value
        #expect(result.finished)
        #expect(result.content == "ready")
        #expect(result.exitCode == 42)
        #expect(result.stderrTail == "received TERM\n")
        #expect(result.terminalError == "Harness run cancelled.")
        #expect(!FileManager.default.fileExists(atPath: run))
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellationEscalatesToKILLForTheGroupAndDetachedDescendants() async throws {
        let run = Self.freshRunDirectory()
        let plan = Self.fixturePlan(run: run, script: #"""
            use POSIX 'setsid';
            alarm 10;
            $SIG{TERM} = 'IGNORE';
            pipe(my $ready, my $signal) or die $!;
            my $child = fork();
            die "fork failed" unless defined $child;
            if ($child == 0) {
                alarm 10;
                close $ready;
                setsid() != -1 or die "setsid failed: $!";
                print $signal "ready\n";
                close $signal;
                while (1) { sleep 1; }
            }
            close $signal;
            die "descendant not ready" unless <$ready> eq "ready\n";
            close $ready;
            $| = 1;
            print '{"type":"item.completed","item":{"id":"child","type":"agent_message","text":"', $child, '"}}', "\n";
            while (1) { sleep 1; }
            """#)
        let (ready, signal) = AsyncStream.makeStream(of: pid_t.self)
        let task = Task {
            await HarnessRunner.run(plan: plan) { snapshot in
                if let pid = pid_t(snapshot.content) { signal.yield(pid) }
                if snapshot.finished { signal.finish() }
            }
        }
        defer { task.cancel() }
        var events = ready.makeAsyncIterator()
        let child = try #require(await events.next())
        var before = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        try #require(proc_pidinfo(child, PROC_PIDTBSDINFO, 0, &before, size) == size)
        #expect(getpgid(child) == child)
        task.cancel()
        let result = await task.value
        var after = proc_bsdinfo()
        let found = proc_pidinfo(child, PROC_PIDTBSDINFO, 0, &after, size)
        let stillRunning = found == size && before.pbi_start_tvsec == after.pbi_start_tvsec
            && before.pbi_start_tvusec == after.pbi_start_tvusec && after.pbi_status != 5 // SZOMB
        #expect(!stillRunning)
        #expect(result.finished)
        #expect(result.exitCode == 128 + SIGKILL)
        #expect(result.elapsed >= 2)
        #expect(result.terminalError == "Harness run cancelled.")
        #expect(!FileManager.default.fileExists(atPath: run))
    }

    struct FailureFixture: Sendable {
        let harness: ChatHarness
        let lines: [String]
    }

    private static func consume(_ reducer: inout HarnessEventReducer, _ lines: [String]) {
        for line in lines { reducer.consume(Data(line.utf8)) }
    }

    private static func build(
        _ harness: ChatHarness, model: ModelEntry = model, key: String? = apiKey,
        url: URL = URL(string: "http://127.0.0.1:8000/prefix/v1/")!,
        thinking: String? = "high", cwd: String? = project,
        cache: String? = nil, session: HarnessSessionConfig? = nil
    ) throws -> HarnessLaunchPlan {
        try HarnessLaunchPlan.build(
            harness: harness, executable: "/opt/homebrew/bin/" + harness.rawValue, model: model,
            baseURL: url, apiKey: key, prompt: prompt, workingDirectory: cwd,
            runDirectory: runDirectory, thinkingLevel: thinking, opencodeCacheDirectory: cache, session: session,
            baseEnvironment: [
                "PATH": "/opt/homebrew/bin:/bin", "USER": "example", "LANG": "en_US.UTF-8", "LC_CTYPE": "UTF-8",
                "HOME": "/Users/example", "TMPDIR": "/Users/example/tmp", "XDG_CONFIG_HOME": "/Users/example/config",
                "OPENAI_API_KEY": "cloud-fixture", "ANTHROPIC_AUTH_TOKEN": "cloud-fixture",
                "ANTHROPIC_API_KEY": "cloud-fixture", "GITHUB_TOKEN": "cloud-fixture",
                "HTTP_PROXY": "http://example.test", "NODE_OPTIONS": "--require user-script",
                "CODEX_HOME": "/Users/example/.codex", "OPENCODE_CONFIG_CONTENT": "{}",
            ]
        )
    }

    private static func freshRunDirectory() -> String {
        FileManager.default.temporaryDirectory.appendingPathComponent("AlloyHarnessTests-\(UUID())").path
    }

    @Test(.timeLimit(.minutes(3)))
    func liveAllFourHarnessesAgainstLocalOMLX() async throws {
        guard ProcessInfo.processInfo.environment["ALLOY_LIVE_HARNESS_TEST"] == "1" else { return }
        let baseURL = URL(string: ProcessInfo.processInfo.environment["OMLX_BASE_URL"] ?? "http://127.0.0.1:8000")!
        let modelID = ProcessInfo.processInfo.environment["ALLOY_LIVE_MODEL"] ?? "inkling-2-mini-oq4e-mtp"
        let client = OMLXClient(baseURL: baseURL, apiKey: ProcessInfo.processInfo.environment["OMLX_API_KEY"])
        let models = try await client.models()
        let model = try #require(models.first(where: { $0.id == modelID }), "Model \(modelID) not found on \(baseURL)")
        let baseEnv = await ShellEnvironment.shared.environment()

        for harness in [ChatHarness.pi, .codex, .opencode, .claude] {
            guard let exe = await HarnessRunner.resolveExecutable(for: harness) else {
                Issue.record("Missing executable for \(harness.label)")
                continue
            }
            let plan = try HarnessLaunchPlan.build(
                harness: harness,
                executable: exe,
                model: model,
                baseURL: baseURL,
                apiKey: ProcessInfo.processInfo.environment["OMLX_API_KEY"],
                prompt: "Reply with the exact token: ALLOY_OK",
                workingDirectory: nil,
                runDirectory: Self.freshRunDirectory(),
                thinkingLevel: "off",
                baseEnvironment: baseEnv
            )
            let snap = await HarnessRunner.run(plan: plan)
            print("[LIVE \(harness.label)] exit=\(String(describing: snap.exitCode)) elapsed=\(String(format: "%.2f", snap.elapsed))s err=\(snap.terminalError ?? "none") content=\(snap.content.prefix(120))")
            #expect(snap.terminalError == nil, "\(harness.label) failed: \(snap.terminalError ?? "") | stderr: \(snap.stderrTail.prefix(400))")
            #expect(snap.exitCode == 0, "\(harness.label) exit code: \(String(describing: snap.exitCode)) | stderr: \(snap.stderrTail.prefix(400))")
            #expect(!snap.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "\(harness.label) returned empty content")
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["ALLOY_LIVE_MULTITURN_TEST"] == "1"),
          .timeLimit(.minutes(10)))
    func liveMultiTurnAndToolCallAgainstLocalOMLX() async throws {
        let environment = ProcessInfo.processInfo.environment
        let baseURL = try #require(URL(string: environment["OMLX_BASE_URL"] ?? "http://127.0.0.1:8000"))
        let modelID = environment["ALLOY_LIVE_MODEL"] ?? "inkling-2-mini-oq4e-mtp"
        let apiKey = environment["OMLX_API_KEY"]
        let models = try await OMLXClient(baseURL: baseURL, apiKey: apiKey).models()
        let model = try #require(models.first { $0.id == modelID }, "Model \(modelID) not found on \(baseURL)")
        let baseEnv = await ShellEnvironment.shared.environment()
        let workspace = URL(fileURLWithPath: Self.freshRunDirectory(), isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: workspace) }

        let filename = "verification-token.txt"
        let file = workspace.appendingPathComponent(filename)
        for harness in [ChatHarness.pi, .codex, .opencode, .claude] {
            guard let exe = await HarnessRunner.resolveExecutable(for: harness) else {
                Issue.record("Missing executable for \(harness.label)")
                continue
            }
            let recallToken = "RECALL_\(UUID().uuidString)"
            let fileToken = "FILE_\(UUID().uuidString)"
            try fileToken.write(to: file, atomically: true, encoding: .utf8)
            let handle = HarnessSessionHandle(harness: harness, modelID: model.id, workingDirectory: workspace.path,
                                              endpointGeneration: 0)
            defer { handle.cleanup() }

            func run(_ prompt: String) async throws -> HarnessRunSnapshot {
                let plan = try HarnessLaunchPlan.build(
                    harness: harness, executable: exe, model: model, baseURL: baseURL, apiKey: apiKey,
                    prompt: prompt, workingDirectory: workspace.path, runDirectory: Self.freshRunDirectory(),
                    thinkingLevel: "off", session: handle.nextConfig(), baseEnvironment: baseEnv
                )
                return await HarnessRunner.run(plan: plan)
            }

            let first = try await run("Remember this token for my next message: \(recallToken). Reply only with ACK.")
            let firstContext = "\(harness.label) turn 1: \(first.terminalError ?? "") \(first.stderrTail.prefix(400))"
            #expect(first.exitCode == 0 && first.terminalError == nil, "\(firstContext)")
            guard first.exitCode == 0, first.terminalError == nil else { continue }
            #expect(first.content.contains("ACK"), "\(harness.label) did not acknowledge turn 1")
            handle.recordCompletedTurn(snapshotSessionID: first.sessionID)

            let second = try await run("""
                Retrieve the token I asked you to remember in my previous message. Use a read-only tool now to read
                \(filename) in the current directory. Reply with the remembered token and the file's contents.
                """)
            let secondContext = "\(harness.label) turn 2: \(second.terminalError ?? "") \(second.stderrTail.prefix(400))"
            #expect(second.exitCode == 0 && second.terminalError == nil, "\(secondContext)")
            #expect(second.content.contains(recallToken), "\(harness.label) did not recall turn 1")
            #expect(second.content.contains(fileToken), "\(harness.label) did not return the file token")
            #expect(second.toolCalls.contains {
                $0.status == .completed && $0.arguments.contains(filename) && $0.output?.contains(fileToken) == true
            }, "\(harness.label) did not finish a file-read tool call")
            #expect(try String(contentsOf: file, encoding: .utf8) == fileToken)
        }
    }

    private static func fixturePlan(
        run: String, prompt: String = "", script: String,
        executable: String = "/usr/bin/perl", files: [String: Data] = [:], sessionDirectory: String? = nil
    ) -> HarnessLaunchPlan {
        HarnessLaunchPlan(
            harness: .codex, executable: executable, arguments: ["-e", script],
            environment: [
                "PATH": "/usr/bin:/bin", "HOME": run + "/home", "TMPDIR": run + "/tmp",
                "XDG_CONFIG_HOME": run + "/xdg/config", "XDG_DATA_HOME": run + "/xdg/data",
                "XDG_CACHE_HOME": run + "/xdg/cache", "XDG_STATE_HOME": run + "/xdg/state",
                "CODEX_HOME": (sessionDirectory ?? run) + "/codex", "OMLX_API_KEY": apiKey,
            ],
            workingDirectory: run + "/work", runDirectory: run,
            filesToWrite: files, promptStdin: Data(prompt.utf8), sessionDirectory: sessionDirectory
        )
    }
}
