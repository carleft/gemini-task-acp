import Foundation

enum RuntimeConfig {
    /// `GEMINI_TASK_ACP_*` wins. `GEMDEX_*` remains as a fallback for older shells.
    static func first(_ keys: [String], environment: [String: String]) -> (key: String, value: String)? {
        for key in keys {
            if let value = cleaned(environment[key]) {
                return (key, value)
            }
        }
        return nil
    }

    static func cleaned(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    /// `GEMINI_TASK_ACP_TURN_TIMEOUT` in seconds. Unset or non-positive means no overall turn cap.
    static func turnTimeout(environment: [String: String] = ProcessInfo.processInfo.environment) -> TimeInterval? {
        guard let raw = first(
            ["GEMINI_TASK_ACP_TURN_TIMEOUT", "GEMDEX_TURN_TIMEOUT"],
            environment: environment
        )?.value,
        let seconds = TimeInterval(raw),
        seconds > 0 else { return nil }
        return seconds
    }

    /// `GEMINI_TASK_ACP_ERROR_GRACE` in seconds before a persistent observation error ends the turn.
    /// `0` fails on the first error sample; unset, negative, or invalid uses 15s.
    static func errorGrace(environment: [String: String] = ProcessInfo.processInfo.environment) -> TimeInterval {
        guard let raw = first(
            ["GEMINI_TASK_ACP_ERROR_GRACE", "GEMDEX_ERROR_GRACE"],
            environment: environment
        )?.value,
        let seconds = TimeInterval(raw),
        seconds >= 0 else { return 15 }
        return seconds
    }

    /// `GEMINI_TASK_ACP_DB_SETTLE` in seconds. DB flushes land every 0.7–2s, so the default is 2s.
    static func dbSettleInterval(environment: [String: String] = ProcessInfo.processInfo.environment) -> TimeInterval {
        guard let raw = first(
            ["GEMINI_TASK_ACP_DB_SETTLE", "GEMDEX_DB_SETTLE"],
            environment: environment
        )?.value,
        let seconds = TimeInterval(raw),
        seconds > 0 else { return 2.0 }
        return seconds
    }

    /// `GEMINI_TASK_ACP_DB_COMPLETE_SETTLE` in seconds. Used when the proto reports `.complete` or `.stopped`.
    static func dbCompleteSettleInterval(environment: [String: String] = ProcessInfo.processInfo.environment) -> TimeInterval {
        guard let raw = first(
            ["GEMINI_TASK_ACP_DB_COMPLETE_SETTLE"],
            environment: environment
        )?.value,
        let seconds = TimeInterval(raw),
        seconds > 0 else { return 0.15 }
        return seconds
    }

    /// `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION` — `0` / `false` / `no` disables interactive Keychain prompts.
    static func keychainInteractionAllowed(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard let raw = first(["GEMINI_TASK_ACP_KEYCHAIN_INTERACTION"], environment: environment)?.value.lowercased() else {
            return true
        }
        switch raw {
        case "0", "false", "no":
            return false
        default:
            return true
        }
    }

    static let deleteOnCloseKey = "GEMINI_TASK_ACP_DELETE_ON_CLOSE"
    static let deleteOnCloseTimeoutKey = "GEMINI_TASK_ACP_DELETE_ON_CLOSE_TIMEOUT"
    static let gcMinAgeKey = "GEMINI_TASK_ACP_GC_MIN_AGE"

    static let defaultDeleteOnCloseTimeout: TimeInterval = 8
    static let minDeleteOnCloseTimeout: TimeInterval = 1
    static let maxDeleteOnCloseTimeout: TimeInterval = 30
    static let defaultGCMinAge: TimeInterval = 3600

    /// `GEMINI_TASK_ACP_DELETE_ON_CLOSE` — `delegated` (default) | `off` | `all`.
    /// Empty string is treated as unset. Unknown values fall back to `.delegated` and invoke `onUnknown`.
    static func deleteOnClosePolicy(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        onUnknown: ((String) -> Void)? = nil
    ) -> DeleteOnClosePolicy {
        guard let raw = cleaned(environment[deleteOnCloseKey]) else {
            return .delegated
        }
        switch raw.lowercased() {
        case "delegated":
            return .delegated
        case "off":
            return .off
        case "all":
            return .all
        default:
            onUnknown?(raw)
            return .delegated
        }
    }

    /// `GEMINI_TASK_ACP_DELETE_ON_CLOSE_TIMEOUT` in seconds (default 8, clamped to 1...30).
    static func deleteOnCloseTimeout(environment: [String: String] = ProcessInfo.processInfo.environment) -> TimeInterval {
        guard let raw = cleaned(environment[deleteOnCloseTimeoutKey]),
              let seconds = TimeInterval(raw),
              seconds.isFinite,
              seconds > 0 else {
            return defaultDeleteOnCloseTimeout
        }
        return min(maxDeleteOnCloseTimeout, max(minDeleteOnCloseTimeout, seconds))
    }

    /// `GEMINI_TASK_ACP_GC_MIN_AGE` in seconds (default 3600). Non-negative values are accepted; negative or invalid falls back to 3600.
    static func gcMinAge(environment: [String: String] = ProcessInfo.processInfo.environment) -> TimeInterval {
        guard let raw = cleaned(environment[gcMinAgeKey]),
              let seconds = TimeInterval(raw),
              seconds.isFinite,
              seconds >= 0 else {
            return defaultGCMinAge
        }
        return seconds
    }
}

enum DeleteOnClosePolicy: String, Equatable {
    case delegated
    case off
    case all

    func shouldDelete(record: SessionRecord) -> Bool {
        switch self {
        case .off:
            return false
        case .all:
            return true
        case .delegated:
            return record.isDelegated
        }
    }
}
