import SwiftUI

/// Shared status model (§2.0).
enum ServerPhase: Equatable {
    case stopped
    case starting(since: Date)
    case ready(idle: Bool)
    case loadingModel(String)
    case benchmarking(benchID: String)
    case degraded(reason: String)
    case failed(message: String, exitCode: Int32?)
    case external(pid: Int32)

    var color: Color {
        switch self {
        case .stopped: Palette.Status.idle
        case .starting: Palette.Status.warn
        case .ready, .external: Palette.Status.ok
        case .loadingModel: Palette.Status.busy
        case .benchmarking: Palette.Status.bench
        case .degraded: Palette.Status.warn
        case .failed: Palette.Status.bad
        }
    }

    var label: String {
        switch self {
        case .stopped: "Stopped"
        case .starting: "Starting…"
        case .ready(let idle): idle ? "Ready" : "Generating"
        case .loadingModel(let alias): "Loading \(alias)"
        case .benchmarking: "Benchmark"
        case .degraded(let reason): "Ready · \(reason)"
        case .failed: "Failed"
        case .external: "Ready (external)"
        }
    }

    var isRunning: Bool {
        switch self {
        case .stopped, .starting, .failed: false
        default: true
        }
    }

    var isGenerating: Bool { if case .ready(false) = self { return true } else { return false } }
    var isStarting: Bool { if case .starting = self { return true } else { return false } }
    var isFailed: Bool { if case .failed = self { return true } else { return false } }
    var isExternal: Bool { if case .external = self { return true } else { return false } }

    var symbol: String {
        switch self {
        case .stopped: "stop.circle"
        case .starting: "hourglass"
        case .ready, .external: "checkmark.circle"
        case .loadingModel: "arrow.down.circle"
        case .benchmarking: "speedometer"
        case .degraded: "exclamationmark.triangle"
        case .failed: "xmark.octagon"
        }
    }
}
