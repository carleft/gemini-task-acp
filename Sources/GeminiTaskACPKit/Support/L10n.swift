import Foundation

enum AppLocale: String, Equatable, Sendable {
    case en
    case zhHans = "zh-Hans"
}

enum L10n {
    private enum LocaleToken: Equatable {
        case en
        case zhHans
        case unsupported
    }

    /// POSIX/gettext locale precedence:
    /// - Effective base locale: `LC_ALL` > `LC_MESSAGES` > `LANG`; set-but-empty values fall through.
    /// - `C`/`POSIX` (including `C.*`) forces English and ignores `LANGUAGE`.
    /// - Otherwise a non-empty `LANGUAGE` colon-list with at least one non-empty entry wins:
    ///   unknown entries are skipped and the first `en*`/`zh*` entry decides; if none match,
    ///   output falls back to English. Colon-only values (e.g. `":"`) fall through to the base locale.
    /// - Without an effective `LANGUAGE` entry, the base locale decides; unsupported values fall back to English.
    /// - `AppleLanguages` is intentionally ignored.
    static func resolve(environment: [String: String]) -> AppLocale {
        guard let baseRaw = ["LC_ALL", "LC_MESSAGES", "LANG"].lazy.compactMap({ key -> String? in
            guard let raw = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else { return nil }
            return raw
        }).first else {
            return .en
        }

        if isPOSIXLocale(baseRaw) {
            return .en
        }

        if let languageRaw = environment["LANGUAGE"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !languageRaw.isEmpty {
            let entries = languageRaw
                .split(separator: ":", omittingEmptySubsequences: true)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if !entries.isEmpty {
                for entry in entries {
                    switch tokenize(entry) {
                    case .zhHans: return .zhHans
                    case .en: return .en
                    case .unsupported: continue
                    }
                }
                return .en
            }
        }

        switch tokenize(baseRaw) {
        case .zhHans: return .zhHans
        case .en, .unsupported: return .en
        }
    }

    static var current: AppLocale { resolve(environment: ProcessInfo.processInfo.environment) }

    static func pick(_ locale: AppLocale, en: String, zh: String) -> String {
        switch locale {
        case .en: return en
        case .zhHans: return zh
        }
    }

    private static func normalize(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let at = value.firstIndex(of: "@") {
            value = String(value[..<at])
        }
        if let dot = value.firstIndex(of: ".") {
            value = String(value[..<dot])
        }
        return value.replacingOccurrences(of: "_", with: "-")
    }

    private static func isPOSIXLocale(_ raw: String) -> Bool {
        let value = normalize(raw)
        return value == "c" || value == "posix"
    }

    private static func tokenize(_ raw: String) -> LocaleToken {
        let value = normalize(raw)
        if value == "zh" || value.hasPrefix("zh-") {
            return .zhHans
        }
        if value == "en" || value.hasPrefix("en-") || value == "c" || value == "posix" {
            return .en
        }
        return .unsupported
    }
}
