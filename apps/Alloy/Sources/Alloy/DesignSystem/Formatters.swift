import Foundation

/// Formatters (§3.3). Pure and nonisolated so they can be unit-tested and used from any context.
nonisolated enum Fmt {
    static let gib: Double = 1_073_741_824

    /// tok/s: 1 decimal below 1000, grouped integer at 1000 and above. `—` for nil/zero/non-finite.
    static func tps(_ value: Double?) -> String {
        guard let value, value.isFinite, value > 0 else { return "—" }
        if value >= 1000 { return grouped(Int(value.rounded())) }
        return String(format: "%.1f", value)
    }

    static func gibString(_ bytes: Double?, decimals: Int = 1) -> String {
        guard let bytes, bytes.isFinite else { return "—" }
        return String(format: "%.\(decimals)f", bytes / gib)
    }

    static func gibString(_ bytes: Int64?, decimals: Int = 1) -> String {
        gibString(bytes.map(Double.init), decimals: decimals)
    }

    /// Unified binary byte formatter ("30.1 GiB", "512 MiB", "0 B") using dot decimals everywhere.
    static func bytes(_ value: Int64?) -> String {
        guard let value else { return "—" }
        let absVal = Double(abs(value))
        let sign = value < 0 ? "−" : ""
        let tib = gib * 1024
        let mib: Double = 1_048_576
        let kib: Double = 1024
        if absVal >= tib { return "\(sign)\(String(format: "%.1f", absVal / tib)) TiB" }
        if absVal >= gib { return "\(sign)\(String(format: "%.1f", absVal / gib)) GiB" }
        if absVal >= mib { return "\(sign)\(String(format: "%.0f", absVal / mib)) MiB" }
        if absVal >= kib { return "\(sign)\(String(format: "%.0f", absVal / kib)) KiB" }
        return "\(value) B"
    }

    /// Context window: `1M`, `256K`, `48K`, or the raw value under 1024.
    static func context(_ tokens: Int?) -> String {
        guard let tokens, tokens > 0 else { return "—" }
        if tokens >= 1_048_576, tokens % 1_048_576 == 0 { return "\(tokens / 1_048_576)M" }
        if tokens >= 1_000_000 { return String(format: "%.1fM", Double(tokens) / 1_048_576) }
        if tokens >= 1024 { return "\(tokens / 1024)K" }
        return "\(tokens)"
    }

    /// Durations: `0.29 s`, `4.2 s`, `48 s`, `3m 12s`, `2h 14m`.
    static func duration(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return "—" }
        if seconds < 1 { return String(format: "%.2f s", seconds) }
        if seconds < 10 { return String(format: "%.1f s", seconds) }
        if seconds < 60 { return String(format: "%.0f s", seconds) }
        let total = Int(seconds)
        if total < 3600 { return "\(total / 60)m \(total % 60)s" }
        return "\(total / 3600)h \((total % 3600) / 60)m"
    }

    /// Split numeric value and unit (`("0.14", "s")`) for typographic metric columns.
    static func durationParts(_ seconds: Double?) -> (value: String, unit: String?) {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return ("—", nil) }
        if seconds < 1 { return (String(format: "%.2f", seconds), "s") }
        if seconds < 10 { return (String(format: "%.1f", seconds), "s") }
        if seconds < 60 { return (String(format: "%.0f", seconds), "s") }
        return (duration(seconds), nil)
    }

    static func uptime(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return "—" }
        let total = Int(seconds)
        if total < 60 { return "\(total)s" }
        if total < 3600 { return "\(total / 60)m" }
        return "\(total / 3600)h \((total % 3600) / 60)m"
    }

    static func grouped(_ value: Int?) -> String {
        guard let value else { return "—" }
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.usesGroupingSeparator = true
        f.locale = Locale(identifier: "en_US")
        return f.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    static func percent(_ ratio: Double?, decimals: Int = 0) -> String {
        guard let ratio, ratio.isFinite else { return "—" }
        return String(format: "%.\(decimals)f %%", ratio * 100)
    }

    /// Signed percent delta for comparisons, e.g. `+12.4 %`.
    static func delta(_ new: Double?, vs old: Double?) -> String? {
        guard let new, let old, old != 0, new.isFinite, old.isFinite else { return nil }
        let d = (new - old) / old * 100
        return String(format: "%@%.1f %%", d >= 0 ? "+" : "−", abs(d))
    }

    static func shortTime(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .standard)
    }

    static func dayTime(_ date: Date) -> String {
        date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }
}
