import Darwin
import Foundation

nonisolated struct LaunchConfig: Sendable, Equatable {
    var repoPath: String
    var profile: ServerProfile
    var port: Int
    var guardGB: Double?
    var environment: [String: String]
}

nonisolated enum SupervisorExit: Sendable, Equatable {
    case stopped
    case restarting
    case unexpected(code: Int32)
}

/// Studio is the oMLX supervisor (F8/F17): spawns `/bin/bash scripts/serve.sh <profile>` directly so the child
/// PID becomes the oMLX PID after `exec`, sets `OMLX_SUPERVISED`, pipes logs, respawns on restart only.
actor ServerSupervisor {
    private var process: Process?
    private var launchGeneration: UInt64 = 0
    private var stopping = false
    private var restarting = false
    private var lastConfig: LaunchConfig?
    private let onOutput: @Sendable (String, Bool) -> Void
    private let onExit: @Sendable (SupervisorExit) -> Void
    private let onSpawn: @Sendable (Int32) -> Void

    init(onOutput: @escaping @Sendable (String, Bool) -> Void,
         onExit: @escaping @Sendable (SupervisorExit) -> Void,
         onSpawn: @escaping @Sendable (Int32) -> Void) {
        self.onOutput = onOutput
        self.onExit = onExit
        self.onSpawn = onSpawn
    }

    var childPID: Int32? { process?.isRunning == true ? process?.processIdentifier : nil }
    var config: LaunchConfig? { lastConfig }

    @discardableResult
    func start(_ config: LaunchConfig) throws -> Int32 {
        if let process, process.isRunning { return process.processIdentifier }
        guard (1...65535).contains(config.port) else {
            throw OMLXError.invalidResponse("Invalid port \(config.port). Choose a port between 1 and 65535 in Settings.")
        }
        if Self.portInUse(config.port) {
            throw OMLXError.invalidResponse("Port \(config.port) is already in use. Attach to the running server or stop it first.")
        }
        let script = "\(config.repoPath)/scripts/serve.sh"
        guard FileManager.default.fileExists(atPath: script) else {
            throw OMLXError.invalidResponse("serve.sh not found at \(script). Set the repo path in Settings.")
        }
        launchGeneration &+= 1
        let gen = launchGeneration
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = [script, config.profile.rawValue]
        p.currentDirectoryURL = URL(fileURLWithPath: config.repoPath)
        var env = config.environment
        env["OMLX_PORT"] = String(config.port)
        env["OMLX_SUPERVISED"] = "codex-mlx-studio"
        env["PYTHONUNBUFFERED"] = "1"
        if let guardGB = config.guardGB {
            env["OMLX_MEMORY_GUARD_GB"] = guardGB.rounded() == guardGB ? String(Int(guardGB)) : String(guardGB)
        } else {
            env.removeValue(forKey: "OMLX_MEMORY_GUARD_GB")
        }
        p.environment = env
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
        onSpawn(p.processIdentifier)
        onOutput("[studio] spawned serve.sh \(config.profile.rawValue) · pid \(p.processIdentifier)" +
                 (config.guardGB.map { " · guard \($0) GB" } ?? "") + "\n", false)
        return p.processIdentifier
    }

    /// SIGTERM, wait up to 10 s, then SIGKILL. Always revokes any pending restart.
    func stop() async {
        restarting = false
        guard let process, process.isRunning else {
            stopping = false
            return
        }
        stopping = true
        let pid = process.processIdentifier
        kill(pid, SIGTERM)
        if await !Self.waitForExit(pid: pid, timeout: 10) {
            onOutput("[studio] pid \(pid) ignored SIGTERM for 10 s — sending SIGKILL\n", true)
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
