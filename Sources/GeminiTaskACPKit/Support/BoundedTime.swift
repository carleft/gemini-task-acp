import Foundation

/// Shared finite second parsing and safe timestamp formatting for env vars, logs, and JSON.
enum BoundedTime {
    /// Upper bound for env-configured durations (well below values that break `Int` conversion in logs).
    static let maxReasonableSeconds: TimeInterval = 86_400 * 366

    static func parseStrictlyPositiveSeconds(_ raw: String) -> TimeInterval? {
        guard let seconds = TimeInterval(raw),
              seconds.isFinite,
              !seconds.isNaN,
              seconds > 0,
              seconds <= maxReasonableSeconds else {
            return nil
        }
        return seconds
    }

    static func parseNonNegativeSeconds(_ raw: String) -> TimeInterval? {
        guard let seconds = TimeInterval(raw),
              seconds.isFinite,
              !seconds.isNaN,
              seconds >= 0,
              seconds <= maxReasonableSeconds else {
            return nil
        }
        return seconds
    }

    /// Formats a duration for turn logs without trapping on out-of-range or non-finite values.
    static func logSeconds(_ value: TimeInterval) -> String {
        if value.isNaN { return "nan" }
        if value.isInfinite { return value > 0 ? "inf" : "-inf" }
        guard value.isFinite else { return "nan" }
        let rounded = value.rounded()
        if abs(value - rounded) < 1e-9, let whole = Int(exactly: rounded) {
            return String(whole)
        }
        return String(format: "%g", value)
    }

    /// Validates a wall-clock style timestamp for JSON export as an integer epoch second.
    static func unixTimestampSeconds(_ value: TimeInterval) -> Int? {
        guard value.isFinite,
              !value.isNaN,
              value >= 0,
              value <= Double(Int.max),
              value == value.rounded() else {
            return nil
        }
        return Int(value)
    }
}