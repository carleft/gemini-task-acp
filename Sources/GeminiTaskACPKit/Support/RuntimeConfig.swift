import Foundation

enum RuntimeConfig {
    /// Returns the first non-empty trimmed value from `keys` in order.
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
            ["GEMINI_TASK_ACP_TURN_TIMEOUT"],
            environment: environment
        )?.value,
        let seconds = BoundedTime.parseStrictlyPositiveSeconds(raw) else { return nil }
        return seconds
    }

    static func stallTimeout(environment: [String: String] = ProcessInfo.processInfo.environment) -> TimeInterval {
        guard let raw = cleaned(environment["GEMINI_TASK_ACP_STALL_TIMEOUT"]),
              let seconds = TimeInterval(raw), seconds > 0, (3 * seconds).isFinite else { return 600 }
        return seconds
    }

    /// Max duration to remain in `resultEvidence == .retrying` before failing the turn (bounded queue hold).
    static func resultRetryTimeout(environment: [String: String] = ProcessInfo.processInfo.environment) -> TimeInterval {
        guard let raw = cleaned(environment["GEMINI_TASK_ACP_RESULT_RETRY_TIMEOUT"]),
              let seconds = TimeInterval(raw), seconds > 0 else { return 90 }
        return min(seconds, 90)
    }

    /// `GEMINI_TASK_ACP_ERROR_GRACE` in seconds before a persistent observation error ends the turn.
    /// `0` fails on the first error sample; unset, negative, or invalid uses 15s.
    static func errorGrace(environment: [String: String] = ProcessInfo.processInfo.environment) -> TimeInterval {
        guard let raw = first(
            ["GEMINI_TASK_ACP_ERROR_GRACE"],
            environment: environment
        )?.value,
        let seconds = BoundedTime.parseNonNegativeSeconds(raw) else { return 15 }
        return seconds
    }

    /// `GEMINI_TASK_ACP_UNRESOLVED_CONSENT_GRACE` in seconds before an unresolved consent block
    /// (without an `f24` action card and with no new progress) ends the turn cleanly.
    /// Default is 4s; `0` ends on the first eligible poll; unset, negative, or invalid uses 4s.
    static func unresolvedConsentGrace(environment: [String: String] = ProcessInfo.processInfo.environment) -> TimeInterval {
        guard let raw = first(
            ["GEMINI_TASK_ACP_UNRESOLVED_CONSENT_GRACE"],
            environment: environment
        )?.value,
        let seconds = TimeInterval(raw),
        seconds.isFinite,
        seconds >= 0 else { return 4.0 }
        return seconds
    }

    static let permissionConvergenceTimeoutKey = "GEMINI_TASK_ACP_PERMISSION_CONVERGENCE_TIMEOUT"
    static let defaultPermissionConvergenceTimeout: TimeInterval = 12.0

    /// `GEMINI_TASK_ACP_PERMISSION_CONVERGENCE_TIMEOUT` in seconds before a post-click
    /// host-level deny or unexpected secondary dialog (defensive cancel / cancel-not-found / untouched)
    /// ends the turn. Normal allow/deny and folder-sheet flows use
    /// `GEMINI_TASK_ACP_ALLOW_PERMISSION_CONVERGENCE_TIMEOUT` instead.
    /// Default is 12s; non-negative finite values are accepted.
    static func permissionConvergenceTimeout(environment: [String: String] = ProcessInfo.processInfo.environment) -> TimeInterval {
        guard let raw = first([permissionConvergenceTimeoutKey], environment: environment)?.value,
              let seconds = TimeInterval(raw),
              seconds.isFinite,
              seconds >= 0 else { return defaultPermissionConvergenceTimeout }
        return seconds
    }

    static let allowPermissionConvergenceTimeoutKey = "GEMINI_TASK_ACP_ALLOW_PERMISSION_CONVERGENCE_TIMEOUT"
    static let defaultAllowPermissionConvergenceTimeout: TimeInterval = 45.0

    /// `GEMINI_TASK_ACP_ALLOW_PERMISSION_CONVERGENCE_TIMEOUT` in seconds before a normal
    /// (non-host-level-deny) permission click whose DB approval stays stuck blocked ends the turn.
    /// Default is 45s; non-negative finite values are accepted.
    static func allowPermissionConvergenceTimeout(environment: [String: String] = ProcessInfo.processInfo.environment) -> TimeInterval {
        guard let raw = first([allowPermissionConvergenceTimeoutKey], environment: environment)?.value,
              let seconds = TimeInterval(raw),
              seconds.isFinite,
              seconds >= 0 else { return defaultAllowPermissionConvergenceTimeout }
        return seconds
    }

    static let noUserRowTimeoutKey = "GEMINI_TASK_ACP_NO_USER_ROW_TIMEOUT"
    static let defaultNoUserRowTimeout: TimeInterval = 45.0

    /// `GEMINI_TASK_ACP_NO_USER_ROW_TIMEOUT` in seconds while waiting for a new user row in the DB.
    /// Default is 45s; values must be finite and strictly positive.
    static func noUserRowTimeout(environment: [String: String] = ProcessInfo.processInfo.environment) -> TimeInterval {
        guard let raw = first([noUserRowTimeoutKey], environment: environment)?.value,
              let seconds = TimeInterval(raw),
              seconds.isFinite,
              seconds > 0 else { return defaultNoUserRowTimeout }
        return seconds
    }

    /// `GEMINI_TASK_ACP_DB_SETTLE` in seconds. DB flushes land every 0.7–2s, so the default is 2s.
    static func dbSettleInterval(environment: [String: String] = ProcessInfo.processInfo.environment) -> TimeInterval {
        guard let raw = first(
            ["GEMINI_TASK_ACP_DB_SETTLE"],
            environment: environment
        )?.value,
        let seconds = BoundedTime.parseStrictlyPositiveSeconds(raw) else { return 2.0 }
        return seconds
    }

    /// `GEMINI_TASK_ACP_DB_COMPLETE_SETTLE` in seconds. Used when the proto reports `.complete` or `.stopped`.
    static func dbCompleteSettleInterval(environment: [String: String] = ProcessInfo.processInfo.environment) -> TimeInterval {
        guard let raw = first(
            ["GEMINI_TASK_ACP_DB_COMPLETE_SETTLE"],
            environment: environment
        )?.value,
        let seconds = BoundedTime.parseStrictlyPositiveSeconds(raw) else { return 0.15 }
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

    /// `GEMINI_TASK_ACP_STATE_DIR` > `~/.config/gemini-task-acp`.
    static func stateDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let override = first(["GEMINI_TASK_ACP_STATE_DIR"], environment: environment) {
            return URL(fileURLWithPath: override.value, isDirectory: true)
        }
        let home: String
        if let envHome = cleaned(environment["HOME"]), envHome.hasPrefix("/") {
            home = envHome
        } else {
            home = NSHomeDirectory()
        }
        return URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent(".config/gemini-task-acp", isDirectory: true)
    }

    /// `GEMINI_TASK_ACP_AUTO_WAKE` > `config.json` (`auto-wake`) > `true`.
    static func autoWakeDisplay(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        config: UserConfig? = nil
    ) -> Bool {
        let detail = UserConfig.resolveDetail(key: .autoWake, environment: environment, config: config)
        return detail.effectiveValue == "true"
    }

    static let axLockTimeoutKey = "GEMINI_TASK_ACP_AX_LOCK_TIMEOUT"
    static let defaultAXLockTimeout: TimeInterval = 30.0

    /// `GEMINI_TASK_ACP_AX_LOCK_TIMEOUT` in seconds (default `30.0`). Invalid, non-finite, or `<= 0` falls back to `30.0`.
    static func axLockTimeout(environment: [String: String] = ProcessInfo.processInfo.environment) -> TimeInterval {
        guard let raw = first([axLockTimeoutKey], environment: environment)?.value,
              let seconds = TimeInterval(raw),
              seconds.isFinite,
              seconds > 0 else {
            return defaultAXLockTimeout
        }
        return seconds
    }

    /// `GEMINI_TASK_ACP_DECODE_F13_CONSENT` — default `true`. Set `0` / `false` / `no` to fall back to the 4s unresolved-consent grace.
    static func decodeF13Consent(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard let raw = first(["GEMINI_TASK_ACP_DECODE_F13_CONSENT"], environment: environment)?.value.lowercased() else {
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

    static let defaultDeleteOnCloseTimeout: TimeInterval = 12
    static let minDeleteOnCloseTimeout: TimeInterval = 1
    static let maxDeleteOnCloseTimeout: TimeInterval = 30
    static let defaultGCMinAge: TimeInterval = 3600

    /// `GEMINI_TASK_ACP_DELETE_ON_CLOSE` > `config.json` (`delete-on-close`) > `.off`.
    /// Empty string is treated as unset. Unknown values fall back to `.off` and invoke `onUnknown`.
    static func deleteOnClosePolicy(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        config: UserConfig? = nil,
        onUnknown: ((String) -> Void)? = nil
    ) -> DeleteOnClosePolicy {
        let loaded = config ?? UserConfig.load(environment: environment)
        let configuredRaw: String?
        if let envValue = cleaned(environment[deleteOnCloseKey]) {
            configuredRaw = envValue
        } else if let cfgValue = (config ?? UserConfig.load(environment: environment)).rawValue(for: .deleteOnClose) {
            configuredRaw = cfgValue
        } else {
            return .off
        }
        let detail = UserConfig.resolveDetail(key: .deleteOnClose, environment: environment, config: loaded)
        if !detail.isValid, let configuredRaw {
            onUnknown?(configuredRaw)
        }
        switch detail.effectiveValue.lowercased() {
        case "delegated":
            return .delegated
        case "all":
            return .all
        case "off":
            return .off
        default:
            onUnknown?(detail.effectiveValue)
            return .off
        }
    }

    /// `GEMINI_TASK_ACP_DELETE_ON_CLOSE_TIMEOUT` in seconds (default 12, clamped to 1...30).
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
              seconds >= 0, Int(exactly: seconds.rounded()) != nil else {
            return defaultGCMinAge
        }
        return seconds
    }
}

/// `session/close` 自动删除策略。
/// - `off`（默认）：不触发 Gemini AX 删除；仅释放 driver，并对非空子任务对话标记 `closedAt` 待 `gc-chats` 清理。
/// - `delegated`（opt-in）：关闭时自动通过 AX 删除子任务对话（会触发 Gemini 确认弹窗短暂抢焦点）。
/// - `all`（opt-in）：关闭时自动通过 AX 删除所有有 `chatUUID` 的对话（会触发 Gemini 确认弹窗短暂抢焦点）。
enum DeleteOnClosePolicy: String, Equatable {
    case off
    case delegated
    case all
}
