import Darwin
import Foundation
import Security

nonisolated struct LaunchConfig: Sendable, Equatable {
    var omlxBin: String
    var basePath: String
    var modelDir: String
    var cacheDir: String
    var host: String
    var port: Int
    var guardGB: Double
    var hotCacheMaxSize: String
    var ssdCacheMaxSize: String
    var environment: [String: String]

    var guardString: String {
        guardGB.rounded() == guardGB ? String(Int(guardGB)) : String(format: "%g", guardGB)
    }

    /// Declarative `omlx serve` CLI arguments — never mutates `~/.omlx/model_settings.json`
    /// and explicitly sets cache/guard flags so prior CLI benchmark runs cannot poison settings.json.
    func buildArguments() -> [String] {
        [
            "serve",
            "--base-path", basePath,
            "--host", host,
            "--port", String(port),
            "--model-dir", modelDir,
            "--paged-ssd-cache-dir", cacheDir,
            "--no-hf-cache",
            "--memory-guard-gb", guardString,
            "--hot-cache-max-size", hotCacheMaxSize,
            "--hot-cache-write-through",
            "--paged-ssd-cache-max-size", ssdCacheMaxSize,
            "--max-concurrent-requests", "4",
            "--sse-keepalive-mode", "chunk",
        ]
    }

    func buildEnvironment() -> [String: String] {
        var env = environment
        env["OMLX_SUPERVISED"] = "alloy"
        env["PYTHONUNBUFFERED"] = "1"
        env["OMLX_CACHE_ENABLED"] = "true"
        env["OMLX_HOT_CACHE_ONLY"] = "false"
        env["OMLX_HOT_CACHE_WRITE_THROUGH"] = "true"
        env["OMLX_MARKITDOWN_ENABLED"] = "false"
        if env["OMLX_DECODE_BURST_MAX_STEPS"] == nil {
            env["OMLX_DECODE_BURST_MAX_STEPS"] = "64"
        }
        if env["OMLX_DECODE_BURST_BUDGET_SINGLE_S"] == nil {
            env["OMLX_DECODE_BURST_BUDGET_SINGLE_S"] = "0.2"
        }
        return env
    }

    static let alloyKeyPrefix = "alloy_"
    private static let autoLoopbackAuthMarker = ".alloy-auto-loopback-auth"

    static func isLoopbackHost(_ host: String) -> Bool {
        let normalized = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["127.0.0.1", "localhost", "::1", "[::1]"].contains(normalized)
    }

    static func generateAlloyAPIKey() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        precondition(status == errSecSuccess, "Could not generate an oMLX API key")
        let encoded = Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return alloyKeyPrefix + encoded
    }

    private static func readSettings(_ url: URL) throws -> [String: Any] {
        do {
            let data = try Data(contentsOf: url)
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  root["auth"] == nil || root["auth"] is NSNull || root["auth"] is [String: Any] else {
                throw OMLXError.invalidResponse("Invalid settings in \(url.path)")
            }
            return root
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return [:]
        }
    }

    static func readAlloyManagedAPIKey(basePath: String, host: String) -> String? {
        guard isLoopbackHost(host),
              let root = try? readSettings(URL(fileURLWithPath: basePath).appendingPathComponent("settings.json")),
              let auth = root["auth"] as? [String: Any],
              let key = auth["api_key"] as? String, key.hasPrefix(alloyKeyPrefix) else { return nil }
        return key
    }

    private static func hasEnvKey(_ environment: [String: String]) -> Bool {
        !(environment["OMLX_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    private static func canProvision(_ root: [String: Any], auth: [String: Any]) -> Bool {
        if let configuredHost = (root["server"] as? [String: Any])?["host"] as? String,
           !configuredHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !isLoopbackHost(configuredHost) { return false }
        if let subKeys = auth["sub_keys"] as? [Any], !subKeys.isEmpty { return false }
        return true
    }

    static func canEnableLoopbackAdminAuth(basePath: String, host: String, environment: [String: String]) -> Bool {
        guard isLoopbackHost(host), !hasEnvKey(environment),
              let root = try? readSettings(URL(fileURLWithPath: basePath).appendingPathComponent("settings.json"))
        else { return false }
        let auth = root["auth"] as? [String: Any] ?? [:]
        let key = auth["api_key"] as? String ?? ""
        return canProvision(root, auth: auth)
            && (key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || key.hasPrefix(alloyKeyPrefix))
    }

    private static func narrowWildcardCORS(_ root: inout [String: Any], provisioning: Bool) -> Bool {
        if root["server"] == nil || root["server"] is NSNull {
            guard provisioning else { return false }
            root["server"] = ["cors_origins": [String]()]
            return true
        }
        guard var server = root["server"] as? [String: Any],
              (server["cors_origins"] as? [String]) == ["*"] || (provisioning && server["cors_origins"] == nil)
        else { return false }
        server["cors_origins"] = [String]()
        root["server"] = server
        return true
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private static func writeSettings(_ root: [String: Any], to url: URL) throws {
        var data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
        data.append(0x0A)
        let template = url.deletingLastPathComponent().appendingPathComponent(".alloy-settings-XXXXXX").path
        var tmpPath = Array(template.utf8CString)
        let fd = mkstemp(&tmpPath)
        guard fd >= 0 else { throw posixError() }
        let path = tmpPath.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        defer { _ = unlink(path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard fchmod(fd, 0o600) == 0 else { throw posixError() }
        try handle.write(contentsOf: data)
        try handle.close()
        guard rename(path, url.path) == 0 else { throw posixError() }
    }

    @discardableResult
    static func ensureLoopbackAdminAuthIfUnconfigured(basePath: String, host: String, environment: [String: String]) -> String? {
        try? prepareLoopbackAdminAuth(basePath: basePath, host: host, environment: environment)
    }

    fileprivate static func prepareLoopbackAdminAuth(basePath: String, host: String, environment: [String: String]) throws -> String? {
        let fm = FileManager.default
        let baseURL = URL(fileURLWithPath: basePath, isDirectory: true)
        let settingsURL = baseURL.appendingPathComponent("settings.json")
        let markerURL = baseURL.appendingPathComponent(autoLoopbackAuthMarker)
        let localUnkeyed = isLoopbackHost(host) && !hasEnvKey(environment)
        if !fm.fileExists(atPath: baseURL.path) {
            guard localUnkeyed else { return nil }
            try fm.createDirectory(at: baseURL, withIntermediateDirectories: true)
        }

        // The CLI holds the same directory lock while it reads and provisions settings.
        let fd = open(baseURL.path, O_RDONLY)
        guard fd >= 0 else { throw posixError() }
        defer { _ = close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw posixError() }

        let legacyBypass = fm.fileExists(atPath: markerURL.path)
        var root: [String: Any]
        do {
            root = try readSettings(settingsURL)
        } catch {
            if legacyBypass { throw error }
            return nil
        }
        var auth = root["auth"] as? [String: Any] ?? [:]
        var key: String?
        var changed = false
        if legacyBypass && (auth["skip_api_key_verification"] as? Bool) != false {
            auth["skip_api_key_verification"] = false
            changed = true
        }
        if localUnkeyed && canProvision(root, auth: auth) {
            let apiKey = auth["api_key"] as? String ?? ""
            if apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let newKey = generateAlloyAPIKey()
                key = newKey
                auth["api_key"] = newKey
                auth["skip_api_key_verification"] = false
                auth["allow_unauthenticated_inference"] = false
                _ = narrowWildcardCORS(&root, provisioning: true)
                changed = true
            } else if apiKey.hasPrefix(alloyKeyPrefix) {
                key = apiKey
                changed = narrowWildcardCORS(&root, provisioning: false) || changed
                if (auth["skip_api_key_verification"] as? Bool) == true {
                    auth["skip_api_key_verification"] = false
                    changed = true
                }
            }
        }
        if changed {
            root["auth"] = auth
            try writeSettings(root, to: settingsURL)
        } else if key != nil {
            let attrs = try fm.attributesOfItem(atPath: settingsURL.path)
            if (attrs[.posixPermissions] as? Int) != 0o600, chmod(settingsURL.path, 0o600) != 0 {
                throw posixError()
            }
        }
        if legacyBypass { try fm.removeItem(at: markerURL) }
        return key
    }

    @discardableResult
    func ensureLoopbackAdminAuthIfUnconfigured() -> String? {
        Self.ensureLoopbackAdminAuthIfUnconfigured(basePath: basePath, host: host, environment: environment)
    }
}

nonisolated enum SupervisorExit: Sendable, Equatable {
    case stopped
    case restarting
    case unexpected(code: Int32)
}

/// Alloy is the oMLX supervisor: spawns `omlx serve` directly with hardware-proportional global flags,
/// never touching `~/.omlx/model_settings.json`. Pipes logs and respawns on explicit restart only.
actor ServerSupervisor {
    private var process: Process?
    private var launchGeneration: UInt64 = 0
    private var stopping = false
    private var restarting = false
    private var lastConfig: LaunchConfig?
    private let onOutput: @Sendable (String, Bool) -> Void
    private let onExit: @Sendable (SupervisorExit) -> Void
    private let onSpawn: @Sendable (Int32, String?) -> Void

    init(onOutput: @escaping @Sendable (String, Bool) -> Void,
         onExit: @escaping @Sendable (SupervisorExit) -> Void,
         onSpawn: @escaping @Sendable (Int32, String?) -> Void) {
        self.onOutput = onOutput
        self.onExit = onExit
        self.onSpawn = onSpawn
    }

    var childPID: Int32? { process?.isRunning == true ? process?.processIdentifier : nil }
    var config: LaunchConfig? { lastConfig }

    nonisolated static func resolveOMLXBinary(preferred: String?, environment: [String: String]) -> String? {
        let fm = FileManager.default
        let home = NSHomeDirectory()
        var candidates: [String] = []
        if let envBin = environment["OMLX_BIN"], !envBin.isEmpty {
            candidates.append((envBin as NSString).expandingTildeInPath)
        }
        if let preferred, !preferred.isEmpty {
            candidates.append((preferred as NSString).expandingTildeInPath)
        }
        candidates.append("\(home)/.local/share/omlx-venv/bin/omlx")
        candidates.append("/opt/homebrew/bin/omlx")
        candidates.append("/usr/local/bin/omlx")
        if let pathEnv = environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                candidates.append("\(dir)/omlx")
            }
        }
        for candidate in candidates {
            if fm.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    @discardableResult
    func start(_ config: LaunchConfig) throws -> Int32 {
        if let process, process.isRunning { return process.processIdentifier }
        guard (1...65535).contains(config.port) else {
            throw OMLXError.invalidResponse("Invalid port \(config.port). Choose a port between 1 and 65535 in Settings.")
        }
        if Self.portInUse(config.port) {
            throw OMLXError.invalidResponse("Port \(config.port) is already in use. Attach to the running server or stop it first.")
        }
        guard FileManager.default.isExecutableFile(atPath: config.omlxBin) else {
            throw OMLXError.invalidResponse("oMLX binary not found at \(config.omlxBin). Run `alloy setup --no-download` first.")
        }
        let managedKey = try LaunchConfig.prepareLoopbackAdminAuth(
            basePath: config.basePath, host: config.host, environment: config.environment
        )
        launchGeneration &+= 1
        let gen = launchGeneration
        let p = Process()
        p.executableURL = URL(fileURLWithPath: config.omlxBin)
        p.arguments = config.buildArguments()
        p.environment = config.buildEnvironment()
        p.qualityOfService = .userInitiated
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        let onOutput = self.onOutput
        out.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if !d.isEmpty { onOutput(String(decoding: d, as: UTF8.self), false) }
        }
        err.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if !d.isEmpty { onOutput(String(decoding: d, as: UTF8.self), true) }
        }
        p.terminationHandler = { [weak self] proc in
            out.fileHandleForReading.readabilityHandler = nil
            err.fileHandleForReading.readabilityHandler = nil
            let status = proc.terminationStatus
            Task { await self?.handleExit(generation: gen, status: status) }
        }
        try p.run()
        process = p
        lastConfig = config
        stopping = false
        restarting = false
        onSpawn(p.processIdentifier, managedKey)
        onOutput("[alloy] spawned omlx serve (pid \(p.processIdentifier)) · :\(config.port) · guard \(config.guardString) GB · hot \(config.hotCacheMaxSize) / ssd \(config.ssdCacheMaxSize)\n", false)
        return p.processIdentifier
    }

    /// SIGTERM, wait up to `timeout` seconds, then SIGKILL. Always revokes any pending restart.
    func stop(timeout: TimeInterval = 10) async {
        restarting = false
        guard let process, process.isRunning else {
            stopping = false
            return
        }
        stopping = true
        let pid = process.processIdentifier
        kill(pid, SIGTERM)
        if await !Self.waitForExit(pid: pid, timeout: timeout) {
            onOutput("[alloy] pid \(pid) ignored SIGTERM for \(Int(timeout.rounded())) s — sending SIGKILL\n", true)
            kill(pid, SIGKILL)
        }
    }

    /// Restart our own child: SIGTERM, then respawn with the same config on exit.
    func restart(with newConfig: LaunchConfig? = nil) async throws {
        if let newConfig { lastConfig = newConfig }
        guard let process, process.isRunning else {
            guard let config = lastConfig else { throw OMLXError.invalidResponse("No previous launch to restart") }
            try start(config)
            return
        }
        stopping = false
        restarting = true
        let pid = process.processIdentifier
        kill(pid, SIGTERM)
        if await !Self.waitForExit(pid: pid, timeout: 15) { kill(pid, SIGKILL) }
    }

    /// Stop a server we did not start (after user confirmation).
    func stopExternal(pid: Int32) async -> Bool {
        guard pid > 1 else { return false }
        kill(pid, SIGTERM)
        if await Self.waitForExit(pid: pid, timeout: 10) { return true }
        kill(pid, SIGKILL)
        return await Self.waitForExit(pid: pid, timeout: 3)
    }

    /// Reads the exact NUL-delimited `argv` array of a local process via `KERN_PROCARGS2`,
    /// preserving spaces in paths without spawning `ps`.
    nonisolated static func processArguments(pid: Int32) -> [String]? {
        guard pid > 1 else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size: Int = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else {
            return nil
        }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else {
            return nil
        }
        return parseKernProcArgs2(Data(buffer.prefix(size)))
    }

    nonisolated static func parseKernProcArgs2(_ data: Data) -> [String]? {
        let intSize = MemoryLayout<Int32>.size
        guard data.count > intSize else { return nil }
        let argc = data.withUnsafeBytes { $0.load(as: Int32.self) }
        guard argc > 0, argc < 4096 else { return nil }
        var idx = intSize
        // Skip exec_path (NUL-terminated) and trailing NUL padding before argv[0].
        while idx < data.count && data[idx] != 0 { idx += 1 }
        while idx < data.count && data[idx] == 0 { idx += 1 }
        var args: [String] = []
        args.reserveCapacity(Int(argc))
        while idx < data.count && args.count < Int(argc) {
            let start = idx
            while idx < data.count && data[idx] != 0 { idx += 1 }
            let arg = String(decoding: data[start..<idx], as: UTF8.self)
            args.append(arg)
            if idx < data.count { idx += 1 }
        }
        return args.count == Int(argc) ? args : nil
    }

    nonisolated static func parseFlagPath(_ flag: String, from arguments: [String]) -> String? {
        let prefix = "\(flag)="
        for (idx, tok) in arguments.enumerated() {
            if tok == flag, arguments.indices.contains(idx + 1) {
                let raw = arguments[idx + 1]
                if !raw.isEmpty { return (raw as NSString).expandingTildeInPath }
            } else if tok.hasPrefix(prefix) {
                let raw = String(tok.dropFirst(prefix.count))
                if !raw.isEmpty { return (raw as NSString).expandingTildeInPath }
            }
        }
        return nil
    }

    /// Returns the live PID of Homebrew's `homebrew.mxcl.omlx` LaunchAgent if loaded and running.
    nonisolated static func homebrewOMLXServicePID() -> Int32? {
        let check = Process()
        check.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        check.arguments = ["list", "homebrew.mxcl.omlx"]
        let pipe = Pipe()
        check.standardOutput = pipe
        check.standardError = FileHandle.nullDevice
        do {
            try check.run()
            let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            check.waitUntilExit()
            guard check.terminationStatus == 0 else { return nil }
            // `launchctl list <label>` prints `"PID" = 12345;`
            for line in output.split(separator: "\n") where line.contains("\"PID\"") {
                let digits = line.split(whereSeparator: { !$0.isNumber })
                if let token = digits.first, let pid = Int32(token), pid > 1 {
                    return pid
                }
            }
            return nil
        } catch {
            return nil
        }
    }

    /// Restarts Homebrew's `omlx` service cleanly.
    nonisolated static func restartHomebrewOMLXService() -> Bool {
        let brewPaths = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]
        guard let brew = brewPaths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return false
        }
        let restart = Process()
        restart.executableURL = URL(fileURLWithPath: brew)
        restart.arguments = ["services", "restart", "omlx"]
        restart.standardOutput = FileHandle.nullDevice
        restart.standardError = FileHandle.nullDevice
        do {
            try restart.run()
            restart.waitUntilExit()
            return restart.terminationStatus == 0
        } catch {
            return false
        }
    }

    /// Synchronous best-effort SIGTERM used from `applicationWillTerminate`.
    nonisolated static func terminateSync(pid: Int32) {
        guard pid > 1 else { return }
        kill(pid, SIGTERM)
    }

    private func handleExit(generation: UInt64, status: Int32) {
        guard generation == launchGeneration else { return }
        process = nil
        if restarting && !stopping {
            restarting = false
            onExit(.restarting)
            if let config = lastConfig {
                do {
                    try start(config)
                } catch {
                    onOutput("[studio] respawn failed: \(error.localizedDescription)\n", true)
                    onExit(.unexpected(code: -1))
                }
            }
        } else if stopping {
            stopping = false
            restarting = false
            onExit(.stopped)
        } else {
            restarting = false
            onExit(.unexpected(code: status))
        }
    }

    nonisolated static func waitForExit(pid: Int32, timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if kill(pid, 0) != 0, errno == ESRCH { return true }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return kill(pid, 0) != 0
    }

    /// True when something accepts TCP connections on 127.0.0.1:port.
    nonisolated static func portInUse(_ port: Int) -> Bool {
        guard let validPort = UInt16(exactly: port), validPort > 0 else { return false }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(validPort.bigEndian)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result == 0
    }
}
