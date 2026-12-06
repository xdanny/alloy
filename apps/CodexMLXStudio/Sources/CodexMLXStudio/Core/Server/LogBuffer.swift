import Foundation
import SwiftUI

nonisolated struct LogLine: Identifiable, Sendable, Equatable {
    enum Level: Sendable { case debug, info, warning, error }
    let id: Int
    let date: Date
    let text: String
    let isStderr: Bool

    var level: Level {
        if text.contains("ERROR") || text.contains("Traceback") || text.contains("CRITICAL") { return .error }
        if text.contains("WARNING") || text.contains("WARN ") { return .warning }
        if text.contains("DEBUG") { return .debug }
        return .info
    }
}

/// Bounded ring buffer (5,000 lines) of supervised stdout/stderr, observable on the main actor.
@Observable
final class LogBuffer {
    static let capacity = 5000
    private(set) var lines: [LogLine] = []
    private var nextID = 0
    private var partial: [Bool: String] = [:]

    func append(chunk: String, stderr: Bool) {
        let text = (partial[stderr] ?? "") + chunk
        var pieces = text.components(separatedBy: "\n")
        partial[stderr] = pieces.removeLast()
        guard !pieces.isEmpty else { return }
        let now = Date()
        for piece in pieces where !piece.isEmpty {
            lines.append(LogLine(id: nextID, date: now, text: piece.replacingOccurrences(of: "\r", with: ""), isStderr: stderr))
            nextID += 1
        }
        if lines.count > Self.capacity { lines.removeFirst(lines.count - Self.capacity) }
    }

    func appendSystem(_ text: String) {
        lines.append(LogLine(id: nextID, date: Date(), text: "[studio] \(text)", isStderr: false))
        nextID += 1
        if lines.count > Self.capacity { lines.removeFirst(lines.count - Self.capacity) }
    }

    /// Replace with lines fetched from `/admin/api/logs` (external server).
    func replace(withRemote text: String) {
        let now = Date()
        lines = text.split(separator: "\n", omittingEmptySubsequences: true).suffix(Self.capacity).map { piece in
            defer { nextID += 1 }
            return LogLine(id: nextID, date: now, text: String(piece), isStderr: false)
        }
    }

    func clear() { lines.removeAll(); partial.removeAll() }

    func tail(_ n: Int) -> String { lines.suffix(n).map(\.text).joined(separator: "\n") }
}
