import Foundation

/// Thread-safe byte accumulator for process pipes.
nonisolated final class LockedBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) { lock.lock(); data.append(chunk); lock.unlock() }
    func take() -> Data { lock.lock(); defer { lock.unlock() }; return data }
}

nonisolated struct ProcessResult: Sendable {
    var status: Int32
    var stdout: String
    var stderr: String
    var timedOut: Bool
}

/// One-shot subprocess runner with timeout. Reads both pipes concurrently so large outputs never deadlock.
nonisolated enum ProcessRunner {
    static func run(_ executable: String, _ arguments: [String], environment: [String: String]? = nil,
                    cwd: String? = nil, stdin: Data? = nil, timeout: TimeInterval = 30) async -> ProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        if let cwd { process.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        let inPipe = Pipe()
        process.standardInput = stdin == nil ? FileHandle.nullDevice : inPipe
        let outBuf = LockedBuffer(), errBuf = LockedBuffer()
        out.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if !d.isEmpty { outBuf.append(d) }
        }
        err.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if !d.isEmpty { errBuf.append(d) }
        }
        let timedOut = LockedFlag()
        let finished = LockedFlag()
        return await withCheckedContinuation { (cont: CheckedContinuation<ProcessResult, Never>) in
            process.terminationHandler = { p in
                finished.set()
                out.fileHandleForReading.readabilityHandler = nil
                err.fileHandleForReading.readabilityHandler = nil
                if let rest = try? out.fileHandleForReading.readToEnd() { outBuf.append(rest) }
                if let rest = try? err.fileHandleForReading.readToEnd() { errBuf.append(rest) }
                cont.resume(returning: ProcessResult(
                    status: p.terminationStatus,
                    stdout: String(decoding: outBuf.take(), as: UTF8.self),
                    stderr: String(decoding: errBuf.take(), as: UTF8.self),
                    timedOut: timedOut.value))
            }
            do {
                try process.run()
                if let stdin {
                    inPipe.fileHandleForWriting.write(stdin)
                    try? inPipe.fileHandleForWriting.close()
                }
                let pid = process.processIdentifier
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                    if !finished.value {
                        timedOut.set()
                        kill(pid, SIGTERM)
                    }
                }
            } catch {
                out.fileHandleForReading.readabilityHandler = nil
                err.fileHandleForReading.readabilityHandler = nil
                cont.resume(returning: ProcessResult(status: -1, stdout: "", stderr: error.localizedDescription, timedOut: false))
            }
        }
    }
}

nonisolated final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
    func set() { lock.lock(); flag = true; lock.unlock() }
}

/// Login-shell environment (F16): a Finder-launched app does not inherit the zsh PATH.
/// Captured once (cached), then used for every child process and binary lookup.
actor ShellEnvironment {
    static let shared = ShellEnvironment()

    private var cached: [String: String]?

    func environment() async -> [String: String] {
        if let cached { return cached }
        var env = ProcessInfo.processInfo.environment
        let marker = "__CMS_PATH__"
        let result = await ProcessRunner.run("/bin/zsh", ["-lc", "printf '\(marker)%s\(marker)' \"$PATH\""], timeout: 6)
        if let range = result.stdout.range(of: marker),
           let end = result.stdout.range(of: marker, range: range.upperBound..<result.stdout.endIndex) {
            let path = String(result.stdout[range.upperBound..<end.lowerBound])
            if !path.isEmpty { env["PATH"] = path }
        }
        let home = NSHomeDirectory()
        let extras = ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "\(home)/.opencode/bin", "/usr/bin", "/bin"]
        var parts = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        for e in extras where !parts.contains(e) { parts.append(e) }
        env["PATH"] = parts.joined(separator: ":")
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        env.removeValue(forKey: "__CFBundleIdentifier")
        cached = env
        return env
    }

    /// Resolve a binary: explicit candidates first, then the login-shell PATH.
    func resolve(_ name: String, candidates: [String] = []) async -> String? {
        let fm = FileManager.default
        for raw in candidates {
            let path = (raw as NSString).expandingTildeInPath
            if fm.isExecutableFile(atPath: path) { return path }
        }
        let env = await environment()
        for dir in (env["PATH"] ?? "").split(separator: ":") {
            let path = "\(dir)/\(name)"
            if fm.isExecutableFile(atPath: path) { return path }
        }
        return nil
    }
}
