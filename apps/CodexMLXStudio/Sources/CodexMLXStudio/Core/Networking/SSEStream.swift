import Foundation

nonisolated struct SSEEvent: Sendable, Equatable {
    var event: String?
    var data: String

    var isDone: Bool { data == "[DONE]" }
    var json: JSONValue? { isDone ? nil : try? JSONValue.parse(data) }
}

/// Incremental Server-Sent Events parser. Works on raw bytes so blank lines (event boundaries) survive —
/// `AsyncLineSequence` drops them. Handles `\r\n`, comment keepalives (`: keepalive`), multi-line `data:`,
/// and `[DONE]`.
nonisolated struct SSEParser: Sendable {
    private var buffer: [UInt8] = []
    private var eventName: String?
    private var dataLines: [String] = []

    init() {}

    /// Feed bytes; returns every event completed by them.
    mutating func feed<S: Sequence>(_ bytes: S) -> [SSEEvent] where S.Element == UInt8 {
        var out: [SSEEvent] = []
        for byte in bytes {
            if byte == UInt8(ascii: "\n") {
                if buffer.last == UInt8(ascii: "\r") { buffer.removeLast() }
                let line = String(decoding: buffer, as: UTF8.self)
                buffer.removeAll(keepingCapacity: true)
                if let event = feed(line: line) { out.append(event) }
            } else {
                buffer.append(byte)
            }
        }
        return out
    }

    /// Feed one complete line (without the newline).
    mutating func feed(line: String) -> SSEEvent? {
        if line.isEmpty { return dispatch() }
        if line.hasPrefix(":") { return nil }
        let field: Substring
        var value: Substring
        if let colon = line.firstIndex(of: ":") {
            field = line[..<colon]
            value = line[line.index(after: colon)...]
            if value.hasPrefix(" ") { value = value.dropFirst() }
        } else {
            field = Substring(line)
            value = ""
        }
        switch field {
        case "data": dataLines.append(String(value))
        case "event": eventName = String(value)
        default: break
        }
        return nil
    }

    /// Flush a trailing event when the stream closes without a final blank line.
    mutating func finish() -> SSEEvent? {
        if !buffer.isEmpty {
            let line = String(decoding: buffer, as: UTF8.self)
            buffer.removeAll()
            if let e = feed(line: line) { return e }
        }
        return dispatch()
    }

    private mutating func dispatch() -> SSEEvent? {
        defer { eventName = nil; dataLines.removeAll() }
        guard !dataLines.isEmpty else { return nil }
        return SSEEvent(event: eventName, data: dataLines.joined(separator: "\n"))
    }
}
