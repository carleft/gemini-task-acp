import Foundation

/// Whether `Gemini.app`'s effective UI language is covered by `GeminiUICatalog`'s
/// built-in bilingual AX label tables (English and Simplified Chinese).
enum GeminiUILanguageSupport: String, Equatable {
    case supported
    case unsupported
    case unknown
}

/// Detected effective UI language of `Gemini.app` and how it was observed.
struct GeminiUILanguageInfo: Equatable {
    var language: String
    var source: String

    var support: GeminiUILanguageSupport {
        GeminiUILanguage.classify(language)
    }
}

/// Read-only detection and classification of `Gemini.app`'s effective UI language.
/// Never modifies preferences or touches `Bundle(url:)`'s process-lifetime cache.
enum GeminiUILanguage {
    static let overrideEnglishCommand = "defaults write com.google.GeminiMacOS AppleLanguages -array en"

    static func classify(_ raw: String?) -> GeminiUILanguageSupport {
        guard let cleaned = RuntimeConfig.cleaned(raw) else { return .unknown }
        var normalized = cleaned.lowercased()
        if let at = normalized.firstIndex(of: "@") {
            normalized = String(normalized[..<at])
        }
        if let dot = normalized.firstIndex(of: ".") {
            normalized = String(normalized[..<dot])
        }
        normalized = normalized.replacingOccurrences(of: "_", with: "-")
        let subtags = normalized.split(separator: "-", omittingEmptySubsequences: true).map(String.init)
        guard let primary = subtags.first else { return .unknown }
        if primary == "en" {
            return .supported
        }
        if primary == "zh" {
            // Stop before BCP-47 extension / private-use singletons (-u-, -t-, -x-, etc.).
            let coreSubtags = Array(subtags.dropFirst().prefix(while: { $0.count > 1 }))
            if let script = coreSubtags.first(where: {
                $0.count == 4 && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isLetter)
            }) {
                return script == "hans" ? .supported : .unsupported
            }
            if coreSubtags.contains("cn") || coreSubtags.contains("sg") {
                return .supported
            }
            return .unsupported
        }
        return .unsupported
    }

    /// Lists `.lproj` localization codes inside `Contents/Resources` without using `Bundle(url:)`.
    static func availableBundleLocalizations(at appURL: URL) -> [String] {
        let resourcesURL = appURL.appendingPathComponent("Contents/Resources")
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: resourcesURL.path) else {
            return []
        }
        return entries.compactMap { entry -> String? in
            guard entry.hasSuffix(".lproj") else { return nil }
            let name = String(entry.dropLast(".lproj".count))
            guard !name.isEmpty, name != "Base" else { return nil }
            return name
        }.sorted()
    }

    static func readAppPreferredLanguages(bundleID: String) -> [String]? {
        for host in [kCFPreferencesCurrentHost, kCFPreferencesAnyHost] {
            if let raw = CFPreferencesCopyValue(
                "AppleLanguages" as CFString,
                bundleID as CFString,
                kCFPreferencesCurrentUser,
                host
            ) as? [String] {
                let cleaned = raw.compactMap { RuntimeConfig.cleaned($0) }
                if !cleaned.isEmpty {
                    return cleaned
                }
            }
        }
        return nil
    }

    static func resolveEffectiveLanguage(
        axPreferredLanguage: String?,
        appPreferredLanguages: [String]?,
        systemPreferredLanguages: [String]?,
        availableLocalizations: [String]
    ) -> GeminiUILanguageInfo? {
        if let ax = RuntimeConfig.cleaned(axPreferredLanguage) {
            return GeminiUILanguageInfo(language: ax, source: "ax")
        }
        if let appLang = resolveFromPreferences(appPreferredLanguages, availableLocalizations: availableLocalizations) {
            return GeminiUILanguageInfo(language: appLang, source: "app_defaults")
        }
        if let sysLang = resolveFromPreferences(systemPreferredLanguages, availableLocalizations: availableLocalizations) {
            return GeminiUILanguageInfo(language: sysLang, source: "system_defaults")
        }
        return nil
    }

    static func detect(
        appURL: URL,
        bundleID: String,
        axPreferredLanguage: String?
    ) -> GeminiUILanguageInfo? {
        if let ax = RuntimeConfig.cleaned(axPreferredLanguage) {
            return GeminiUILanguageInfo(language: ax, source: "ax")
        }
        let available = availableBundleLocalizations(at: appURL)
        return resolveEffectiveLanguage(
            axPreferredLanguage: nil,
            appPreferredLanguages: readAppPreferredLanguages(bundleID: bundleID),
            systemPreferredLanguages: Locale.preferredLanguages,
            availableLocalizations: available
        )
    }

    private static func resolveFromPreferences(
        _ preferences: [String]?,
        availableLocalizations: [String]
    ) -> String? {
        guard let preferences else { return nil }
        let cleaned = preferences.compactMap { RuntimeConfig.cleaned($0) }
        guard !cleaned.isEmpty else { return nil }
        if !availableLocalizations.isEmpty,
           let matched = Bundle.preferredLocalizations(
               from: availableLocalizations,
               forPreferences: cleaned
           ).first,
           let normalized = RuntimeConfig.cleaned(matched) {
            return normalized
        }
        return cleaned.first
    }
}
