import Foundation

/// Pure model-name sanitization, normalization, and classification helpers shared by
/// Storage (`ChatMessageProto`, `ChatMessageDecryptor`), Driver (`ModelCatalog`), and ACP.
enum ModelNameNormalizer {
    static let defaultPlaceholder = "default"
    static let autoModelName = "Auto"

    /// Strips newlines and control characters, caps at 128 characters, and trims whitespace.
    static func sanitize(_ raw: String) -> String {
        var cleaned = ""
        cleaned.reserveCapacity(min(raw.count, 128))
        for scalar in raw.unicodeScalars {
            if scalar == "\n" || scalar == "\r" || CharacterSet.controlCharacters.contains(scalar) {
                continue
            }
            cleaned.unicodeScalars.append(scalar)
            if cleaned.count >= 128 {
                break
            }
        }
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Normalizes a single raw model string from DB (`f47`/`f28`), AX, or external input.
    /// - `"Used auto model selection"` -> `"Auto"`
    /// - `"Used <Name> model"` -> `"<Name>"`
    /// - Any other `"Used ..."` attribution sentence -> `""` (never exposed verbatim)
    /// - Plain model names (e.g. `"Helium"`, `"Display Model"`) pass through sanitized.
    static func normalizeRaw(_ raw: String) -> String {
        let cleaned = sanitize(raw)
        guard !cleaned.isEmpty else { return "" }
        let lowered = cleaned.lowercased()
        guard lowered.hasPrefix("used ") else {
            return cleaned
        }

        var sentence = cleaned
        while sentence.last == "." || sentence.last == " " || sentence.last == "\t" {
            sentence.removeLast()
        }
        let sentenceLower = sentence.lowercased()
        if sentenceLower == "used auto model selection" {
            return autoModelName
        }
        if sentenceLower.hasSuffix(" model") {
            let prefixLen = "used ".count
            let suffixLen = " model".count
            if sentence.count > prefixLen + suffixLen {
                let start = sentence.index(sentence.startIndex, offsetBy: prefixLen)
                let end = sentence.index(sentence.endIndex, offsetBy: -suffixLen)
                let extracted = String(sentence[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
                if extracted.isEmpty { return "" }
                let extractedLower = extracted.lowercased()
                if extractedLower == "auto" || extractedLower == "auto model selection" {
                    return autoModelName
                }
                return extracted
            }
        }
        return ""
    }

    /// Prefers `f47` (`displayName`), falling back to `f28` (`attributionName`).
    static func normalize(displayName: String, attributionName: String) -> String {
        let display = normalizeRaw(displayName)
        if !display.isEmpty { return display }
        return normalizeRaw(attributionName)
    }

    static func isAuto(_ raw: String) -> Bool {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "auto"
    }

    static func isPlaceholder(_ raw: String) -> Bool {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == defaultPlaceholder
    }

    static func isExternalProviderID(_ raw: String) -> Bool {
        let folded = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !folded.isEmpty else { return false }
        return folded.contains("/")
            || folded.hasPrefix("group")
            || folded.hasPrefix("gpt")
            || folded.hasPrefix("codex")
            || folded.hasPrefix("claude")
    }

    /// Valid as a displayed/observed current model (includes `"Auto"`, excludes empty, `"default"`, external IDs).
    static func isObservedModel(_ raw: String) -> Bool {
        let normalized = normalizeRaw(raw)
        guard !normalized.isEmpty else { return false }
        guard !isPlaceholder(normalized), !isExternalProviderID(normalized) else { return false }
        return true
    }

    /// Valid as a switchable Gemini picker option (excludes empty, `"default"`, `"Auto"`, external IDs).
    static func isSwitchable(_ raw: String) -> Bool {
        let normalized = normalizeRaw(raw)
        guard !normalized.isEmpty else { return false }
        guard !isPlaceholder(normalized), !isAuto(normalized), !isExternalProviderID(normalized) else {
            return false
        }
        return true
    }
}
