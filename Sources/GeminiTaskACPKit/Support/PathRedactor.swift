import Foundation

/// Deterministic redaction helpers for `bugreport` diagnostic bundles.
/// Scrubs local usernames, home directory prefixes, account aliases, and signing PII
/// from paths, text logs, and JSON snapshots, and filters environment variables through a strict allowlist.
enum PathRedactor {
    private static let usersPathRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?:/private)?/Users/[^/\s"'`,;:)\]}?&#]+"#,
        options: [.caseInsensitive]
    )
    private static let encodedUsersPathRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?:%2Fprivate)?%2FUsers%2F[^%\s"'`,;:)\]}?&#]+"#,
        options: [.caseInsensitive]
    )
    private static let storeAliasRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(com\.google\.GeminiMacOS/(?:Gemini|Data)/)([^/\s"'`,;:)\]}?&#]+)"#,
        options: [.caseInsensitive]
    )

    /// Client-agnostic non-secret runtime environment variables allowed in bugreport `manifest.json`.
    /// Path-valued entries are passed through `redactText`. Client-specific keys are supplied by `Adapters/`.
    static let safeEnvironmentKeys: [String] = [
        "GEMINI_TASK_ACP_CLIENT_ADAPTER",
        "GEMINI_TASK_ACP_DELETE_ON_CLOSE",
        "GEMINI_TASK_ACP_DELETE_ON_CLOSE_TIMEOUT",
        "GEMINI_TASK_ACP_GC_MIN_AGE",
        "GEMINI_TASK_ACP_KEYCHAIN_INTERACTION",
        "GEMINI_TASK_ACP_AUTO_WAKE",
        "GEMINI_TASK_ACP_AX_LOCK_TIMEOUT",
        "GEMINI_TASK_ACP_TURN_TIMEOUT",
        "GEMINI_TASK_ACP_ERROR_GRACE",
        "GEMINI_TASK_ACP_DB_SETTLE",
        "GEMINI_TASK_ACP_DB_COMPLETE_SETTLE",
        "GEMINI_TASK_ACP_UNRESOLVED_CONSENT_GRACE",
        "GEMINI_TASK_ACP_PERMISSION_CONVERGENCE_TIMEOUT",
        "GEMINI_TASK_ACP_ALLOW_PERMISSION_CONVERGENCE_TIMEOUT",
        "GEMINI_TASK_ACP_NO_USER_ROW_TIMEOUT",
        "GEMINI_TASK_ACP_DECODE_F13_CONSENT",
        "GEMINI_TASK_ACP_TRACE_CONTENT",
        "GEMINI_TASK_ACP_MODELS",
        "GEMINI_TASK_ACP_STATE_DIR",
        "GEMINI_TASK_ACP_LOG_DIR",
        "GEMINI_TASK_ACP_LOG",
        "GEMINI_TASK_ACP_BRIDGE_LOG",
        "GEMINI_TASK_ACP_TRACE_DIR",
        "GEMINI_TASK_ACP_CHAT_STORE",
        "GEMINI_TASK_ACP_ACCOUNT_CONFIG",
        "GEMINI_TASK_ACP_PLIST",
        "GEMINI_TASK_ACP_SCRATCH_DIRS",
        "LC_ALL",
        "LC_MESSAGES",
        "LANG",
        "LANGUAGE",
    ]

    /// Redacts home directory paths (with path boundary + case-insensitive matching),
    /// `/Users/<name>`, percent-encoded `%2FUsers%2F<name>`, Gemini store `<alias>` segments,
    /// and any explicitly known resolved account aliases from free text.
    static func redactText(
        _ input: String,
        homeDirectory: String = NSHomeDirectory(),
        extraAliases: [String] = []
    ) -> String {
        guard !input.isEmpty else { return input }
        var output = input

        let trimmedHome = homeDirectory.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !trimmedHome.isEmpty {
            let normalizedHome = "/" + trimmedHome
            let escaped = NSRegularExpression.escapedPattern(for: normalizedHome)
            let pattern = #"(?:/private)?\#(escaped)(?=$|[/\s"'`,;:)\]}?&#])"#
            if let homeRegex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let range = NSRange(output.startIndex..<output.endIndex, in: output)
                output = homeRegex.stringByReplacingMatches(
                    in: output,
                    options: [],
                    range: range,
                    withTemplate: "~"
                )
            }
        }

        if let regex = usersPathRegex {
            let range = NSRange(output.startIndex..<output.endIndex, in: output)
            output = regex.stringByReplacingMatches(
                in: output,
                options: [],
                range: range,
                withTemplate: "/Users/<USER>"
            )
        }

        if let encodedRegex = encodedUsersPathRegex {
            let range = NSRange(output.startIndex..<output.endIndex, in: output)
            output = encodedRegex.stringByReplacingMatches(
                in: output,
                options: [],
                range: range,
                withTemplate: "%2FUsers%2F<USER>"
            )
        }

        if let aliasRegex = storeAliasRegex {
            let range = NSRange(output.startIndex..<output.endIndex, in: output)
            output = aliasRegex.stringByReplacingMatches(
                in: output,
                options: [],
                range: range,
                withTemplate: "$1<ALIAS>"
            )
        }

        for rawAlias in extraAliases {
            guard let alias = RuntimeConfig.cleaned(rawAlias), alias.count >= 2 else { continue }
            let escaped = NSRegularExpression.escapedPattern(for: alias)
            let pattern = #"(?<=^|[/\s"'`,;:=(\[{])\#(escaped)(?=$|[/\s"'`,;:)\]}?&#])"#
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let range = NSRange(output.startIndex..<output.endIndex, in: output)
                output = regex.stringByReplacingMatches(
                    in: output,
                    options: [],
                    range: range,
                    withTemplate: "<ALIAS>"
                )
            }
        }

        return output
    }

    /// Redacts certificate authority Common Names so personal names, emails, or Team IDs never leak,
    /// while preserving non-PII certificate class prefixes for diagnostics.
    static func redactSigningAuthority(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let safePrefixes = [
            "Developer ID Application:",
            "Apple Development:",
            "Apple Distribution:",
            "Mac Developer:",
            "3rd Party Mac Developer Application:",
        ]
        for prefix in safePrefixes {
            if trimmed.lowercased().hasPrefix(prefix.lowercased()) {
                return "\(prefix) <REDACTED>"
            }
        }
        return "<REDACTED>"
    }

    /// Recursively redacts string values inside a JSON-compatible Foundation object.
    /// Redacts `"alias"`, `"teamIdentifier"`, and `"authority"` (certificate Common Name) in addition to paths.
    static func redactJSON(
        _ value: Any,
        homeDirectory: String = NSHomeDirectory(),
        extraAliases: [String] = []
    ) -> Any {
        if let str = value as? String {
            return redactText(str, homeDirectory: homeDirectory, extraAliases: extraAliases)
        }
        if let array = value as? [Any] {
            return array.map { redactJSON($0, homeDirectory: homeDirectory, extraAliases: extraAliases) }
        }
        if let dict = value as? [String: Any] {
            var result: [String: Any] = [:]
            result.reserveCapacity(dict.count)
            for (key, item) in dict {
                if key == "alias", let rawAlias = item as? String, !rawAlias.isEmpty {
                    result[key] = "<ALIAS>"
                } else if key == "teamIdentifier", let rawTeam = item as? String, !rawTeam.isEmpty {
                    result[key] = "<TEAM_ID>"
                } else if key == "authority", let rawAuthority = item as? String, !rawAuthority.isEmpty {
                    result[key] = redactSigningAuthority(rawAuthority)
                } else if key == "connectedFolders", let rawFolders = item as? [Any] {
                    result[key] = rawFolders.enumerated().map { idx, _ in "<AUTHORIZED_DIR_\(idx + 1)>" }
                } else {
                    result[key] = redactJSON(item, homeDirectory: homeDirectory, extraAliases: extraAliases)
                }
            }
            return result
        }
        return value
    }

    /// Returns a redacted allowlist snapshot of non-sensitive runtime environment variables.
    static func safeEnvironmentSnapshot(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = NSHomeDirectory(),
        extraAllowedKeys: [String] = [],
        extraAliases: [String] = []
    ) -> [String: String] {
        var result: [String: String] = [:]
        var allowedKeys = safeEnvironmentKeys
        for key in extraAllowedKeys where !allowedKeys.contains(key) {
            allowedKeys.append(key)
        }
        for key in allowedKeys {
            guard let value = RuntimeConfig.cleaned(environment[key]) else { continue }
            result[key] = redactText(value, homeDirectory: homeDirectory, extraAliases: extraAliases)
        }
        return result
    }
}
