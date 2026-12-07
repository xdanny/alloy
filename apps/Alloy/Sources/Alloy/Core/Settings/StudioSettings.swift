import Foundation
import ServiceManagement

nonisolated enum ServerProfile: String, CaseIterable, Identifiable, Sendable, Codable {
    case codex64 = "codex-64gb"
    case codex36 = "codex-36gb"
    case benchNoCache = "bench-nocache"
    case benchSSDOnly = "bench-ssd-only"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .codex64: "64 GB"
        case .codex36: "36 GB"
        case .benchNoCache: "Bench: no cache"
        case .benchSSDOnly: "Bench: SSD only"
        }
    }

    var menuTitle: String {
        switch self {
        case .codex64: "64 GB (guard 48)"
        case .codex36: "36 GB (guard 27)"
        case .benchNoCache: "Bench: no cache"
        case .benchSSDOnly: "Bench: SSD only"
        }
    }

    var defaultGuardGB: Double? {
        switch self {
        case .codex64: 48
        case .codex36: 27
        default: nil
        }
    }
}

/// User preferences persisted to UserDefaults (API key lives in the Keychain, see `Keychain`).
@Observable
final class StudioSettings {
    private let defaults: UserDefaults?
    private let usesKeychain: Bool

    var repoPath: String { didSet { defaults?.set(repoPath, forKey: "repoPath") } }
    var host: String { didSet { defaults?.set(host, forKey: "host") } }
    var port: Int {
        didSet {
            let clamped = StudioSettings.clampPort(port)
            if port != clamped { port = clamped; return }
            defaults?.set(port, forKey: "port")
        }
    }
    var terminal: TerminalApp { didSet { defaults?.set(terminal.rawValue, forKey: "terminal") } }
    var projectDirectory: String { didSet { defaults?.set(projectDirectory, forKey: "projectDirectory") } }
    var serverProfile: ServerProfile { didSet { defaults?.set(serverProfile.rawValue, forKey: "serverProfile") } }
    /// Optional custom memory guard in GB; nil = hardware-proportional Auto (~75% of physical RAM).
    var customGuardGB: Double? { didSet { defaults?.set(customGuardGB, forKey: "customGuardGB") } }
    var ramBudgetGB: Double { didSet { defaults?.set(ramBudgetGB, forKey: "ramBudgetGB") } }
    var autoSaveSpeedChecks: Bool { didSet { defaults?.set(autoSaveSpeedChecks, forKey: "autoSaveSpeedChecks") } }
    var autoSyncHarnesses: Bool { didSet { defaults?.set(autoSyncHarnesses, forKey: "autoSyncHarnesses") } }
    var confirmBeforeRestart: Bool { didSet { defaults?.set(confirmBeforeRestart, forKey: "confirmBeforeRestart") } }
    var showLogOnFailure: Bool { didSet { defaults?.set(showLogOnFailure, forKey: "showLogOnFailure") } }
    var apiKey: String? {
        didSet { if usesKeychain { Keychain.write(apiKey) } }
    }

    init(defaults: UserDefaults? = .standard, usesKeychain: Bool = true) {
        self.defaults = defaults
        self.usesKeychain = usesKeychain
        let savedRepo = defaults?.string(forKey: "repoPath")
        if let savedRepo,
           StudioSettings.isProtectedFolder(savedRepo),
           let bundled = StudioSettings.bundledRuntimePath(),
           !StudioSettings.isProtectedFolder(bundled),
           StudioSettings.isValidRepo(bundled) {
            repoPath = bundled
            defaults?.set(bundled, forKey: "repoPath")
        } else if let savedRepo, StudioSettings.isValidRepo(savedRepo) {
            repoPath = savedRepo
        } else {
            repoPath = StudioSettings.detectRepoPath()
        }
        host = defaults?.string(forKey: "host") ?? "127.0.0.1"
        let storedPort = defaults?.integer(forKey: "port") ?? 0
        port = StudioSettings.clampPort(storedPort == 0 ? 8000 : storedPort)
        terminal = TerminalApp(rawValue: defaults?.string(forKey: "terminal") ?? "") ?? .terminal
        projectDirectory = defaults?.string(forKey: "projectDirectory") ?? NSHomeDirectory()
        let physicalGB = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824.0
        let detectedProfile: ServerProfile = physicalGB <= 42.0 ? .codex36 : .codex64
        serverProfile = ServerProfile(rawValue: defaults?.string(forKey: "serverProfile") ?? "") ?? detectedProfile
        customGuardGB = defaults?.object(forKey: "customGuardGB") as? Double
        let autoGuard = StudioSettings.autoMemoryGuardGB(forPhysicalGB: physicalGB)
        let budget = defaults?.double(forKey: "ramBudgetGB") ?? 0
        ramBudgetGB = budget == 0 ? autoGuard : budget
        autoSaveSpeedChecks = defaults?.object(forKey: "autoSaveSpeedChecks") as? Bool ?? true
        autoSyncHarnesses = defaults?.object(forKey: "autoSyncHarnesses") as? Bool ?? true
        confirmBeforeRestart = defaults?.object(forKey: "confirmBeforeRestart") as? Bool ?? true
        showLogOnFailure = defaults?.object(forKey: "showLogOnFailure") as? Bool ?? true
        apiKey = usesKeychain ? Keychain.read() : nil
    }

    var rootURL: URL { URL(string: "http://\(hostPort)") ?? URL(string: "http://127.0.0.1:8000")! }
    var openAIBase: String { "http://\(hostPort)/v1" }
    var anthropicBase: String { "http://\(hostPort)" }
    var hostPort: String {
        let address = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return "\(address):\(port)"
    }

    var connectionAPIKey: String? {
        if apiKey?.hasPrefix(LaunchConfig.alloyKeyPrefix) == true && !LaunchConfig.isLoopbackHost(host) {
            return nil
        }
        return apiKey
    }

    var physicalMemoryGB: Double { Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824.0 }
    var autoMemoryGuardGB: Double { StudioSettings.autoMemoryGuardGB(forPhysicalGB: physicalMemoryGB) }
    var effectiveGuardGB: Double { customGuardGB ?? autoMemoryGuardGB }

    var memoryLimitDisplayLabel: String {
        if let custom = customGuardGB {
            let formatted = custom.rounded() == custom ? "\(Int(custom))" : String(format: "%.1f", custom)
            return "\(formatted) GB limit"
        }
        return "Auto (\(Int(autoMemoryGuardGB)) GB)"
    }

    var ramScaledCacheSizes: (hot: String, ssd: String) {
        StudioSettings.ramScaledCacheSizes(forPhysicalGB: physicalMemoryGB)
    }

    /// Hardware-proportional memory limit (~75% of physical RAM, minimum 8 GB).
    static func autoMemoryGuardGB(forPhysicalGB physicalGB: Double) -> Double {
        max(8.0, floor(physicalGB * 0.75))
    }

    /// RAM-proportional KV hot/SSD cache sizes for declarative direct `omlx serve` launches.
    static func ramScaledCacheSizes(forPhysicalGB physicalGB: Double) -> (hot: String, ssd: String) {
        if physicalGB <= 38.0 { return ("2GB", "32GB") }
        if physicalGB <= 72.0 { return ("4GB", "64GB") }
        return ("8GB", "64GB")
    }

    var repoIsValid: Bool { StudioSettings.isValidRepo(repoPath) }

    static func clampPort(_ raw: Int) -> Int {
        (1...65535).contains(raw) ? raw : 8000
    }

    static func isProtectedFolder(_ path: String) -> Bool {
        let home = NSHomeDirectory()
        return path.hasPrefix("\(home)/Documents/") || path == "\(home)/Documents"
            || path.hasPrefix("\(home)/Downloads/") || path == "\(home)/Downloads"
            || path.hasPrefix("\(home)/Desktop/") || path == "\(home)/Desktop"
    }

    static func bundledRuntimePath() -> String? {
        guard let plistRepo = Bundle.main.object(forInfoDictionaryKey: "AlloyRepoPath") as? String,
              !plistRepo.isEmpty else { return nil }
        return plistRepo
    }

    static func isValidRepo(_ path: String) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: "\(path)/locks/manifest.json")
            && fm.fileExists(atPath: "\(path)/scripts/serve.sh")
            && fm.fileExists(atPath: "\(path)/alloy/__init__.py")
            && fm.fileExists(atPath: "\(path)/bench/serving/api.py")
    }

    /// Resolve repo path cleanly without touching TCC-protected folders unless explicitly configured:
    /// 1) `AlloyRepoPath` stamped in Info.plist during `./scripts/install-alloy.sh` / `build-app.sh`
    /// 2) Walking up from the running `.app` / executable (dev builds)
    /// 3) Standard standalone install root `~/.local/share/alloy`
    static func detectRepoPath() -> String {
        if let plistRepo = Bundle.main.object(forInfoDictionaryKey: "AlloyRepoPath") as? String,
           !plistRepo.isEmpty,
           isValidRepo(plistRepo) {
            return plistRepo
        }
        var url = Bundle.main.bundleURL
        for _ in 0..<8 {
            if isValidRepo(url.path) {
                return url.path
            }
            url.deleteLastPathComponent()
        }
        let standard = "\(NSHomeDirectory())/.local/share/alloy"
        if isValidRepo(standard) { return standard }
        return standard
    }

    // MARK: Launch at login (bundle only)

    var canLaunchAtLogin: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                NSLog("Alloy: launch at login change failed: \(error.localizedDescription)")
            }
        }
    }
}
