import Foundation

enum ReplySourceMode: String, Equatable {
    case auto
    case db
    case ax
}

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

    /// `GEMINI_TASK_ACP_REPLY_SOURCE` (`auto` / `db` / `ax`). Case-insensitive. Default `.auto`.
    static func replySource(environment: [String: String] = ProcessInfo.processInfo.environment) -> ReplySourceMode {
        guard let raw = first(
            ["GEMINI_TASK_ACP_REPLY_SOURCE", "GEMDEX_REPLY_SOURCE"],
            environment: environment
        )?.value.lowercased(),
        let mode = ReplySourceMode(rawValue: raw) else {
            return .auto
        }
        return mode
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

    /// `GEMINI_TASK_ACP_DB_THOUGHTS` — default `true`. `0` / `false` / `no` / `off` disables DB thoughts.
    static func dbThoughtsEnabled(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard let raw = first(["GEMINI_TASK_ACP_DB_THOUGHTS"], environment: environment)?.value.lowercased() else {
            return true
        }
        switch raw {
        case "0", "false", "no", "off":
            return false
        default:
            return true
        }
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
}
