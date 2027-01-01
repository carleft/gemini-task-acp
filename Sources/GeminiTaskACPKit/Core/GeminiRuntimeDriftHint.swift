import Foundation

struct GeminiRuntimeDriftAnnotation {
    var message: String
    var errorData: [String: Any]?
    var compatibility: GeminiVersionCompatibility
    var installedVersion: String
    var verifiedBaseline: String
}

/// Evaluates whether a runtime turn failure could plausibly stem from `Gemini.app` UI or
/// protobuf/DB schema drift, and formats a localized diagnostic hint when the installed
/// `Gemini.app` version falls outside `GeminiCompatibilityBaseline`.
enum GeminiRuntimeDriftHint {
    /// Environment/user/input errors whose root cause is local state rather than upstream drift.
    private static let nonDriftErrorMessages: Set<String> = [
        "Accessibility permission is not granted",
        "Gemini.app is not running",
        "Gemini.app is not signed in. Open Gemini, sign in, and try again.",
        "No Gemini main window",
        "Window unavailable",
        "Main window disappeared during the operation",
        "macOS is locked; WindowServer will not expose the main window to Accessibility.",
        "The display is asleep; the main window is temporarily unreadable.",
        "Both prompt and image attachments are empty",
        "prompt attachments are not supported by this driver",
        "Clipboard was modified by another app; aborted image paste to avoid overwriting it",
        "Failed to write image file URL to clipboard",
        "Selected conversation changed before sending; aborted to avoid sending to the wrong chat.",
    ]

    /// Local Keychain auth/availability failure tokens (distinct from keystore wire-format drift).
    private static let nonDriftKeychainSubstrings: [String] = [
        "Keychain access denied",
        "Keychain interaction not allowed",
        "Keychain item not found",
        "Keychain error (",
        "keystore disabled",
    ]

    /// Local-state permission-click resolve reasons unrelated to upstream AX/UI drift.
    private static let nonDriftPermissionClickReasons: Set<String> = [
        "no-app",
        "screen-locked",
        "display-asleep",
        "no-window",
        "ax-lock-timeout",
        "ax-lock-failed",
        "ax-lock-cancelled",
        "cancelled",
        "host-level-allow-blocked",
        "expanded-scope-allow-blocked",
    ]

    private static func isNonDriftPermissionClickReason(_ reason: String) -> Bool {
        if nonDriftPermissionClickReasons.contains(reason) { return true }
        return reason.hasPrefix("ambiguous-card-match")
    }

    private static func isLocalKeychainOrAvailabilityReason(_ text: String) -> Bool {
        nonDriftKeychainSubstrings.contains(where: { text.contains($0) })
    }

    static func isDriftPlausiblePermissionClickReason(_ reason: String?) -> Bool {
        guard let cleaned = RuntimeConfig.cleaned(reason) else { return true }
        return !isNonDriftPermissionClickReason(cleaned)
    }

    static func isDriftPlausible(kind: RuntimeErrorKind?, invariantMessage: String?) -> Bool {
        if let kind {
            switch kind {
            case .accessibilityDenied,
                 .notSignedIn,
                 .appNotRunning,
                 .noMainWindow,
                 .screenLocked,
                 .displayAsleep,
                 .imageInputInvalid,
                 .axLockTimeout,
                 .axLockCancelled:
                return false
            case .dbReplyUnavailable(let reason),
                 .dbReplyReadFailed(let reason):
                return !isLocalKeychainOrAvailabilityReason(reason)
            case .failedTurnError:
                return false
            case .newChatNotFound,
                 .modelUnavailable,
                 .maybeSent,
                 .dbSendFailed,
                 .dbBaselineInvalid:
                return true
            }
        }
        if let raw = RuntimeConfig.cleaned(invariantMessage) {
            if nonDriftErrorMessages.contains(raw) {
                return false
            }
            if raw.hasPrefix("Failed to acquire AX process lock (") {
                return false
            }
            if raw.hasPrefix("permission click blocked (host-level-allow-blocked)")
                || raw.hasPrefix("permission click blocked (expanded-scope-allow-blocked)")
                || raw.hasPrefix("permission click blocked (ambiguous-card-match)") {
                return false
            }
            if isLocalKeychainOrAvailabilityReason(raw) {
                return false
            }
        }
        return true
    }

    static func isDriftPlausible(error: Error) -> Bool {
        if let runtimeError = error as? LocalizedRuntimeError {
            return isDriftPlausible(
                kind: runtimeError.errorKind,
                invariantMessage: runtimeError.invariantMessage
            )
        }
        return isDriftPlausible(kind: nil, invariantMessage: String(describing: error))
    }

    static func hintText(
        versionInfo: GeminiAppVersionInfo,
        locale: AppLocale = L10n.current
    ) -> String? {
        let baseline = GeminiCompatibilityBaseline.verifiedRangeLabel
        let display = versionInfo.displayVersion
        switch versionInfo.compatibility {
        case .newer:
            return L10n.pick(
                locale,
                en: "Note: Installed Gemini.app (\(display)) is newer than the verified baseline (\(baseline)); this failure may be caused by an upstream Gemini.app update. Run `\(Product.name) bugreport` for diagnostics.",
                zh: "提示：当前 Gemini.app（\(display)）高于已验证基线（\(baseline)），此故障可能由上游版本更新引起。请运行 `\(Product.name) bugreport` 生成诊断包。"
            )
        case .older:
            return L10n.pick(
                locale,
                en: "Note: Installed Gemini.app (\(display)) is older than the verified baseline (\(baseline)); consider updating Gemini.app.",
                zh: "提示：当前 Gemini.app（\(display)）低于已验证基线（\(baseline)），建议更新 Gemini.app。"
            )
        case .verified, .unknown:
            return nil
        }
    }

    static func annotate(
        message: String,
        errorData: [String: Any]?,
        versionInfo: GeminiAppVersionInfo?,
        locale: AppLocale = L10n.current
    ) -> GeminiRuntimeDriftAnnotation? {
        guard let versionInfo,
              let hint = hintText(versionInfo: versionInfo, locale: locale) else {
            return nil
        }
        let baseline = GeminiCompatibilityBaseline.verifiedRangeLabel
        let annotatedMessage = message.contains(hint) ? message : "\(message)\n\(hint)"
        var mergedData = errorData ?? [:]
        mergedData["geminiVersionDrift"] = [
            "compatibility": versionInfo.compatibility.rawValue,
            "installedVersion": versionInfo.displayVersion,
            "verifiedBaseline": baseline,
        ]
        return GeminiRuntimeDriftAnnotation(
            message: annotatedMessage,
            errorData: mergedData,
            compatibility: versionInfo.compatibility,
            installedVersion: versionInfo.displayVersion,
            verifiedBaseline: baseline
        )
    }
}
