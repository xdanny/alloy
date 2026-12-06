import Foundation

nonisolated enum OMLXError: LocalizedError, Sendable, Equatable {
    case http(status: Int, detail: String)
    case transport(String)
    case invalidResponse(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .http(let status, let detail): detail.isEmpty ? "HTTP \(status)" : detail
        case .transport(let message): message
        case .invalidResponse(let message): message
        case .cancelled: "Cancelled"
        }
    }

    var status: Int? { if case .http(let s, _) = self { return s } else { return nil } }

    /// Extract oMLX's `detail` (FastAPI) or OpenAI/Anthropic `error.message`.
    static func detail(from data: Data) -> String {
        if let json = try? JSONValue.parse(data) {
            if let d = json["detail"]?.string { return d }
            if let arr = json["detail"]?.array {
                return arr.compactMap { $0["msg"]?.string }.joined(separator: "; ")
            }
            if let m = json["error"]?["message"]?.string { return m }
            if let m = json["message"]?.string { return m }
        }
        return String(decoding: data.prefix(600), as: UTF8.self)
    }
}

nonisolated enum OMLXPaths {
    /// Percent-encode a model id for use as one path component of `/admin/api/models/{id}/…`.
    static func modelComponent(_ id: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#%")
        return id.addingPercentEncoding(withAllowedCharacters: allowed) ?? id
    }

    static func model(_ id: String, _ suffix: String) -> String {
        "/admin/api/models/\(modelComponent(id))/\(suffix)"
    }
}

/// Typed oMLX HTTP client (F1–F10). Sends a Bearer header only when the user configured a key.
actor OMLXClient {
    private(set) var baseURL: URL
    private var apiKey: String?
    private let session: URLSession
    private let streamSession: URLSession

    init(baseURL: URL, apiKey: String? = nil) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.httpMaximumConnectionsPerHost = 8
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: config)
        let streamConfig = URLSessionConfiguration.ephemeral
        streamConfig.timeoutIntervalForRequest = 3600
        streamConfig.timeoutIntervalForResource = 6 * 3600
        streamConfig.requestCachePolicy = .reloadIgnoringLocalCacheData
        streamSession = URLSession(configuration: streamConfig)
    }

    func configure(baseURL: URL, apiKey: String?) {
        self.baseURL = baseURL
        self.apiKey = apiKey?.isEmpty == true ? nil : apiKey
    }

    // MARK: Core

    func makeRequest(_ method: String, _ path: String, body: JSONValue? = nil, timeout: TimeInterval = 15,
                     accept: String = "application/json") -> URLRequest {
        var url = baseURL
        let parts = path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        if var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) {
            var basePath = comps.percentEncodedPath
            while basePath.last == "/" { basePath.removeLast() }
            let route = parts[0].drop(while: { $0 == "/" })
            comps.percentEncodedPath = basePath + "/" + route
            if parts.count == 2 { comps.percentEncodedQuery = String(parts[1]) }
            url = comps.url ?? url
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = timeout
        req.setValue(accept, forHTTPHeaderField: "Accept")
        if let apiKey { req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let e = JSONEncoder()
            e.outputFormatting = [.withoutEscapingSlashes]
            req.httpBody = try? e.encode(body)
        }
        return req
    }

    @discardableResult
    func send(_ method: String, _ path: String, body: JSONValue? = nil, timeout: TimeInterval = 15) async throws -> (JSONValue, Int) {
        let req = makeRequest(method, path, body: body, timeout: timeout)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch is CancellationError {
            throw OMLXError.cancelled
        } catch let error as URLError where error.code == .cancelled {
            throw OMLXError.cancelled
        } catch {
            throw OMLXError.transport(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw OMLXError.invalidResponse("No HTTP response") }
        guard (200..<300).contains(http.statusCode) else {
            throw OMLXError.http(status: http.statusCode, detail: OMLXError.detail(from: data))
        }
        if data.isEmpty { return (.null, http.statusCode) }
        do {
            return (try JSONValue.parse(data), http.statusCode)
        } catch {
            throw OMLXError.invalidResponse("Invalid JSON from \(path)")
        }
    }

    func get(_ path: String, timeout: TimeInterval = 15) async throws -> JSONValue {
        try await send("GET", path, timeout: timeout).0
    }

    // MARK: Liveness & telemetry

    /// Decode `/health`, accepting HTTP 503 when pinned oMLX reports `status: "loading"` or `"starting"`.
    func health() async throws -> Health {
        let req = makeRequest("GET", "/health", timeout: 2.5)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch is CancellationError {
            throw OMLXError.cancelled
        } catch let error as URLError where error.code == .cancelled {
            throw OMLXError.cancelled
        } catch {
            throw OMLXError.transport(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw OMLXError.invalidResponse("No HTTP response") }
        if (200..<300).contains(http.statusCode) {
            return Health(json: (try? JSONValue.parse(data)) ?? .object([:]))
        }
        if http.statusCode == 503, let parsed = try? JSONValue.parse(data) {
            let h = Health(json: parsed)
            let st = h.status.lowercased()
            if st == "loading" || st == "starting" {
                return h
            }
        }
        throw OMLXError.http(status: http.statusCode, detail: OMLXError.detail(from: data))
    }

    var endpointHostPort: String {
        let h = baseURL.host() ?? "127.0.0.1"
        let p = baseURL.port ?? 8000
        return "\(h):\(p)"
    }

    var endpointPort: Int { baseURL.port ?? 8000 }
    func stats() async throws -> ServerStats { ServerStats(json: try await get("/admin/api/stats", timeout: 4)) }
    func models() async throws -> [ModelEntry] {
        let json = try await get("/admin/api/models", timeout: 8)
        return (json["models"]?.array ?? json.array ?? []).map(ModelEntry.init(json:))
    }
    func benchActive() async throws -> BenchActive { BenchActive(json: try await get("/admin/api/bench/active", timeout: 4)) }
    func serverInfo() async throws -> JSONValue { try await get("/admin/api/server-info", timeout: 4) }

    func logs(lines: Int = 400) async throws -> String {
        try await get("/admin/api/logs?lines=\(lines)", timeout: 6)["logs"]?.string ?? ""
    }

    // MARK: Model lifecycle

    @discardableResult
    func load(_ id: String) async throws -> JSONValue {
        try await send("POST", OMLXPaths.model(id, "load"), timeout: 900).0
    }

    @discardableResult
    func unload(_ id: String) async throws -> JSONValue {
        try await send("POST", OMLXPaths.model(id, "unload"), timeout: 120).0
    }

    func abort(model: String, request: String) async throws {
        try await send("POST", OMLXPaths.model(model, "requests/\(OMLXPaths.modelComponent(request))/abort"))
    }

    @discardableResult
    func putSettings(_ id: String, patch: ModelSettingsPatch) async throws -> JSONValue {
        try await send("PUT", OMLXPaths.model(id, "settings"), body: .object(patch.values), timeout: 30).0
    }

    @discardableResult
    func putGlobalSettings(_ patch: [String: JSONValue]) async throws -> JSONValue {
        try await send("PUT", "/admin/api/global-settings", body: .object(patch), timeout: 15).0
    }

    var isLocalHost: Bool {
        let host = (baseURL.host() ?? "").lowercased()
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    // MARK: Cache & server

    @discardableResult
    func reloadModels() async throws -> JSONValue { try await send("POST", "/admin/api/reload", timeout: 60).0 }
    @discardableResult
    func deleteHFModel(_ id: String) async throws -> JSONValue {
        try await send("DELETE", "/admin/api/hf/models/\(OMLXPaths.modelComponent(id))", timeout: 60).0
    }
    @discardableResult
    func clearHotCache() async throws -> JSONValue { try await send("POST", "/admin/api/hot-cache/clear", timeout: 60).0 }
    @discardableResult
    func clearSSDCache() async throws -> JSONValue { try await send("POST", "/admin/api/ssd-cache/clear", timeout: 300).0 }
    @discardableResult
    func restartServer() async throws -> JSONValue { try await send("POST", "/admin/api/server/restart", timeout: 10).0 }

    // MARK: Tokenize & bench

    func tokenize(_ request: TokenizeChatRequest) async throws -> TokenizeResponse {
        TokenizeResponse(json: try await send("POST", "/v1/tokenize", body: request.json, timeout: 60).0)
    }

    func benchStart(_ request: BenchmarkRequest) async throws -> JSONValue {
        try await send("POST", "/admin/api/bench/start", body: request.json, timeout: 30).0
    }

    func benchCancel(_ id: String) async throws {
        try await send("POST", "/admin/api/bench/\(OMLXPaths.modelComponent(id))/cancel")
    }

    // MARK: Hugging Face search & mount

    func hfSearch(query: String, sort: String = "trending", limit: Int = 30, mlxOnly: Bool = true, maxSizeBytes: Int64? = nil) async throws -> JSONValue {
        let q = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        var path = "/admin/api/hf/search?q=\(q)&sort=\(sort)&limit=\(limit)&mlx_only=\(mlxOnly)"
        if let maxSizeBytes, maxSizeBytes > 0 { path += "&max_size=\(maxSizeBytes)" }
        return try await get(path, timeout: 25)
    }

    func hfRecommended() async throws -> JSONValue {
        try await get("/admin/api/hf/recommended", timeout: 20)
    }

    func hfDownload(repoID: String) async throws -> JSONValue {
        try await send("POST", "/admin/api/hf/download", body: .object(["repo_id": .string(repoID)]), timeout: 30).0
    }

    func hfTasks() async throws -> JSONValue {
        try await get("/admin/api/hf/tasks", timeout: 10)
    }

    func hfCancel(taskID: String) async throws {
        _ = try await send("POST", "/admin/api/hf/cancel/\(OMLXPaths.modelComponent(taskID))", timeout: 15)
    }

    // MARK: Streaming

    /// POST a streaming request (`/v1/chat/completions`, `/v1/responses`, `/v1/messages`) and yield SSE events.
    func stream(_ path: String, body: JSONValue, extraHeaders: [String: String] = [:]) -> AsyncThrowingStream<SSEEvent, any Error> {
        var req = makeRequest("POST", path, body: body, timeout: 3600, accept: "text/event-stream")
        for (k, v) in extraHeaders { req.setValue(v, forHTTPHeaderField: k) }
        return Self.sse(session: streamSession, request: req)
    }

    func benchStream(_ id: String) -> AsyncThrowingStream<SSEEvent, any Error> {
        let req = makeRequest("GET", "/admin/api/bench/\(OMLXPaths.modelComponent(id))/stream", timeout: 3600, accept: "text/event-stream")
        return Self.sse(session: streamSession, request: req)
    }

    nonisolated static func sse(session: URLSession, request: URLRequest) -> AsyncThrowingStream<SSEEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let (bytes, response) = try await session.bytes(for: request)
                    guard let http = response as? HTTPURLResponse else { throw OMLXError.invalidResponse("No HTTP response") }
                    if !(200..<300).contains(http.statusCode) {
                        var data = Data()
                        for try await b in bytes { data.append(b); if data.count > 64_000 { break } }
                        throw OMLXError.http(status: http.statusCode, detail: OMLXError.detail(from: data))
                    }
                    var parser = SSEParser()
                    var chunk: [UInt8] = []
                    chunk.reserveCapacity(1024)
                    for try await byte in bytes {
                        chunk.append(byte)
                        if byte == UInt8(ascii: "\n") {
                            for event in parser.feed(chunk) { continuation.yield(event) }
                            chunk.removeAll(keepingCapacity: true)
                        }
                    }
                    if !chunk.isEmpty { for event in parser.feed(chunk) { continuation.yield(event) } }
                    if let last = parser.finish() { continuation.yield(last) }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: OMLXError.cancelled)
                } catch let error as URLError where error.code == .cancelled {
                    continuation.finish(throwing: OMLXError.cancelled)
                } catch let error as OMLXError {
                    continuation.finish(throwing: error)
                } catch {
                    continuation.finish(throwing: OMLXError.transport(error.localizedDescription))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
