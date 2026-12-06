import Foundation

nonisolated struct SpecialToken: Sendable, Equatable, Hashable, Identifiable {
    var id: Int
    var text: String
    var category: String
}

nonisolated struct TemplateInspection: Sendable, Equatable {
    var kind: String
    var sourcePath: String?
    var source: String
    var tokenizerClass: String
    var requiresTrustRemoteCode: Bool
    var specialTokens: [SpecialToken]
    var kwargsSupported: [String]
    var eos: String?

    init(json: JSONValue) {
        kind = json["kind"]?.string ?? "unknown"
        sourcePath = json["source_path"]?.string
        source = json["source"]?.string ?? ""
        tokenizerClass = json["tokenizer_class"]?.string ?? ""
        requiresTrustRemoteCode = json["requires_trust_remote_code"]?.bool ?? false
        specialTokens = (json["special_tokens"]?.array ?? []).map {
            SpecialToken(id: $0["id"]?.int ?? -1, text: $0["text"]?.string ?? "", category: $0["category"]?.string ?? "other")
        }
        kwargsSupported = json["kwargs_supported"]?.stringArray ?? []
        eos = json["eos"]?.string
    }

    var kindLabel: String {
        let file = sourcePath.map { ($0 as NSString).lastPathComponent } ?? ""
        switch kind {
        case "python_segments": return "Python segment encoder · \(file)"
        case "jinja_file": return "Jinja · \(file)"
        case "jinja_config": return "Jinja · tokenizer_config.chat_template"
        default: return "No chat template found"
        }
    }

    var language: CodeLanguage { kind == "python_segments" ? .python : .jinja }
}

nonisolated struct RenderSegment: Sendable, Equatable, Hashable {
    var start: Int
    var end: Int
    var allowSpecial: Bool
    var tag: String
}

nonisolated struct TemplateRender: Sendable, Equatable {
    var ids: [Int]
    var tokenStrs: [String]
    var segments: [RenderSegment]
    var specialMask: [Bool]
    var categories: [String?]
    var count: Int
    var warnings: [String]

    init(json: JSONValue) {
        ids = json["ids"]?.array?.compactMap(\.int) ?? []
        tokenStrs = json["token_strs"]?.stringArray ?? []
        segments = (json["segments"]?.array ?? []).map {
            RenderSegment(start: $0["start"]?.int ?? 0, end: $0["end"]?.int ?? 0,
                          allowSpecial: $0["allow_special"]?.bool ?? false, tag: $0["tag"]?.string ?? "")
        }
        specialMask = json["special_mask"]?.array?.map { $0.bool ?? false } ?? []
        categories = json["categories"]?.array?.map(\.string) ?? []
        count = json["count"]?.int ?? ids.count
        warnings = json["warnings"]?.stringArray ?? []
    }

    func isSpecial(_ i: Int) -> Bool { specialMask.indices.contains(i) ? specialMask[i] : false }
    func category(_ i: Int) -> String? { categories.indices.contains(i) ? categories[i] : nil }
    func segment(for i: Int) -> RenderSegment? { segments.first { $0.start <= i && i < $0.end } }
    var specialCount: Int { specialMask.filter { $0 }.count }
}

/// Persistent NDJSON template worker (`codex-mlx studio template-worker`). Request ids echo back; the process
/// is restarted on the next request after a crash. Reads model files directly, so it works with oMLX offline.
actor TemplateWorker {
    private var process: Process?
    private var stdin: FileHandle?
    private var nextID = 1
    private var pending: [Int: CheckedContinuation<JSONValue, any Error>] = [:]
    private var lineBuffer = Data()
    private var stderrTail: [String] = []
    private var repoPath: String

    init(repoPath: String) { self.repoPath = repoPath }

    func setRepo(_ path: String) {
        guard path != repoPath else { return }
        repoPath = path
        shutdown()
    }

    func inspect(model: String, trustRemoteCode: Bool) async throws -> TemplateInspection {
        TemplateInspection(json: try await request(["op": "inspect", "model": .string(model), "trust_remote_code": .bool(trustRemoteCode)]))
    }

    func render(model: String, messages: [JSONValue], tools: [JSONValue], kwargs: [String: JSONValue],
                addGenerationPrompt: Bool, trustRemoteCode: Bool) async throws -> TemplateRender {
        TemplateRender(json: try await request([
            "op": "render", "model": .string(model), "messages": .array(messages), "tools": .array(tools),
            "kwargs": .object(kwargs), "add_generation_prompt": .bool(addGenerationPrompt),
            "trust_remote_code": .bool(trustRemoteCode),
        ]))
    }

    func shutdown() {
        if let process, process.isRunning { process.terminate() }
        process = nil
        stdin = nil
        failAll(OMLXError.invalidResponse("Template worker stopped"))
    }

    var isRunning: Bool { process?.isRunning == true }

    // MARK: Internals

    private func request(_ body: [String: JSONValue], timeout: TimeInterval = 180) async throws -> JSONValue {
        try await ensureRunning()
        let id = nextID
        nextID += 1
        var payload = body
        payload["id"] = JSONValue(id)
        let e = JSONEncoder()
        e.outputFormatting = [.withoutEscapingSlashes]
        var data = try e.encode(JSONValue.object(payload))
        data.append(UInt8(ascii: "\n"))
        let handle = stdin
        let response: JSONValue = try await withCheckedThrowingContinuation { cont in
            pending[id] = cont
            do {
                try handle?.write(contentsOf: data)
            } catch {
                pending.removeValue(forKey: id)
                cont.resume(throwing: OMLXError.transport("Template worker write failed: \(error.localizedDescription)"))
                return
            }
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                await self?.timeoutRequest(id)
            }
        }
        if response["ok"]?.bool == true { return response }
        throw OMLXError.invalidResponse(response["error"]?.string ?? "Template worker error")
    }

    private func timeoutRequest(_ id: Int) {
        if let cont = pending.removeValue(forKey: id) {
            cont.resume(throwing: OMLXError.transport("Template worker timed out"))
        }
    }

    private func ensureRunning() async throws {
        if let process, process.isRunning { return }
        let python = "\(repoPath)/.venv/bin/python"
        guard FileManager.default.isExecutableFile(atPath: python) else {
            throw OMLXError.invalidResponse("Repo venv not found at \(python). Run `uv sync` in the repo.")
        }
        var env = await ShellEnvironment.shared.environment()
        // Re-check after awaiting shell environment so concurrent first requests cannot launch duplicate workers.
        if let process, process.isRunning { return }
        env["PYTHONPATH"] = repoPath
        env["PYTHONUNBUFFERED"] = "1"
        env["TOKENIZERS_PARALLELISM"] = "false"
        env["TRANSFORMERS_VERBOSITY"] = "error"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: python)
        p.arguments = ["-m", "codex_mlx.studio", "template-worker"]
        p.currentDirectoryURL = URL(fileURLWithPath: repoPath)
        p.environment = env
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard !d.isEmpty else { return }
            Task { await self?.consume(d) }
        }
        errPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard !d.isEmpty else { return }
            Task { await self?.consumeStderr(d) }
        }
        p.terminationHandler = { [weak self] proc in
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            let status = proc.terminationStatus
            Task { await self?.handleExit(status: status) }
        }
        try p.run()
        process = p
        stdin = inPipe.fileHandleForWriting
        stderrTail.removeAll()
    }

    private func consume(_ data: Data) {
        lineBuffer.append(data)
        while let nl = lineBuffer.firstIndex(of: UInt8(ascii: "\n")) {
            let line = lineBuffer[lineBuffer.startIndex..<nl]
            lineBuffer.removeSubrange(lineBuffer.startIndex...nl)
            guard let json = try? JSONValue.parse(Data(line)) else { continue }
            if let id = json["id"]?.int, let cont = pending.removeValue(forKey: id) {
                cont.resume(returning: json)
            }
        }
    }

    private func consumeStderr(_ data: Data) {
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
        stderrTail.append(contentsOf: lines)
        if stderrTail.count > 30 { stderrTail.removeFirst(stderrTail.count - 30) }
    }

    private func handleExit(status: Int32) {
        process = nil
        stdin = nil
        let tail = stderrTail.suffix(4).joined(separator: "\n")
        failAll(OMLXError.invalidResponse("Template worker exited (\(status))" + (tail.isEmpty ? "" : ": \(tail)")))
    }

    private func failAll(_ error: any Error) {
        let conts = pending
        pending.removeAll()
        for (_, c) in conts { c.resume(throwing: error) }
    }
}
