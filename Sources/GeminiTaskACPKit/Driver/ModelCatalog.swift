import Foundation

/// Dynamic model catalog for ACP clients backed by explicit env override, Gemini.app's
/// authoritative Task-mode model picker cache/probe, and `seenNewModelBadgeIDs` plist fallback
/// (zero hardcoded model names; DB model attributions are never used as switchable candidates).
enum ModelCatalog {
    static let seenNewModelBadgeIDsKeySuffix = "_com.google.Gemini.seenNewModelBadgeIDs"
    private static let seenNewModelBadgeIDsFallbackKey = "com.google.Gemini.seenNewModelBadgeIDs"

    /// Explicit model list from `GEMINI_TASK_ACP_MODELS`, or `nil` when unset/empty.
    static func configuredModels(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String]? {
        guard let raw = RuntimeConfig.first(["GEMINI_TASK_ACP_MODELS"], environment: environment)?.value else {
            return nil
        }
        var ordered: [String] = []
        for piece in raw.split(separator: ",") {
            let normalized = ModelNameNormalizer.normalizeRaw(String(piece))
            guard shouldDriveModelPicker(normalized) else { continue }
            if ordered.contains(where: { $0.caseInsensitiveCompare(normalized) == .orderedSame }) {
                continue
            }
            ordered.append(normalized)
        }
        return ordered.isEmpty ? nil : ordered
    }

    /// Parses one `seenNewModelBadgeIDs` entry (e.g. `"Neon4p0"`, `"Helium4p0"`) into a clean
    /// switchable model name by stripping a trailing `\d+p\d+` version suffix and validating.
    static func parseBadgeModelName(_ raw: String) -> String? {
        let trimmed = ModelNameNormalizer.sanitize(raw)
        guard !trimmed.isEmpty else { return nil }
        let stripped: String
        if let range = trimmed.range(of: #"\d+[pP]\d+$"#, options: .regularExpression) {
            stripped = String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            stripped = trimmed
        }
        guard !stripped.isEmpty else { return nil }
        guard let first = stripped.unicodeScalars.first,
              CharacterSet.letters.contains(first) else {
            return nil
        }
        // Reject opaque hex ids (e.g. 16-char hex tokens).
        if stripped.count >= 8,
           stripped.range(of: #"^[0-9a-fA-F]+$"#, options: .regularExpression) != nil {
            return nil
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " .-_"))
        guard stripped.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            return nil
        }
        let normalized = ModelNameNormalizer.normalizeRaw(stripped)
        guard shouldDriveModelPicker(normalized) else { return nil }
        return normalized
    }

    /// Pure plist dictionary parser for `<alias>_com.google.Gemini.seenNewModelBadgeIDs`.
    static func badgeModelNames(
        fromPlistDictionary dict: [String: Any],
        alias: String?
    ) -> [String] {
        let key: String
        if let cleanAlias = RuntimeConfig.cleaned(alias) {
            key = cleanAlias + seenNewModelBadgeIDsKeySuffix
        } else {
            key = seenNewModelBadgeIDsFallbackKey
        }
        guard let rawEntries = dict[key] as? [String] else {
            return []
        }
        var ordered: [String] = []
        for entry in rawEntries {
            guard let parsed = parseBadgeModelName(entry) else { continue }
            if ordered.contains(where: { $0.caseInsensitiveCompare(parsed) == .orderedSame }) {
                continue
            }
            ordered.append(parsed)
        }
        return ordered
    }

    /// Reads `seenNewModelBadgeIDs` from `com.google.GeminiMacOS.plist`.
    static func badgeModelNames(
        home: String = NSHomeDirectory(),
        environment: [String: String] = ProcessInfo.processInfo.environment,
        alias: String? = nil,
        plistPath: String? = nil
    ) -> [String] {
        let file = plistPath ?? FolderAuthResolver.plistPath(home: home, environment: environment)
        guard let rawDict = NSDictionary(contentsOfFile: file) as? [String: Any] else {
            return []
        }
        let explicitAlias = RuntimeConfig.cleaned(alias)
        if let explicitAlias {
            return badgeModelNames(fromPlistDictionary: rawDict, alias: explicitAlias)
        }
        let location = AccountResolver.resolveStore(home: home, environment: environment)
        if location.isAmbiguous || location.alias == nil {
            return []
        }
        return badgeModelNames(fromPlistDictionary: rawDict, alias: location.alias)
    }

    /// Switchable model list shown in `availableModels` and `configOptions[model].options`.
    /// Precedence:
    /// 1. `GEMINI_TASK_ACP_MODELS` env override (includes `current` only if it is in the env list).
    /// 2. `pickerModels` (authoritative, picker order preserved).
    /// 3. `current` (if switchable) + `badgeModels` fallback.
    /// Non-switchable entries (`Auto`, `default`, external provider IDs) are excluded.
    static func availableNames(
        current: String?,
        pickerModels: [String] = [],
        badgeModels: [String] = [],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        var ordered: [String] = []
        func append(_ raw: String) {
            let normalized = ModelNameNormalizer.normalizeRaw(raw)
            guard shouldDriveModelPicker(normalized) else { return }
            if ordered.contains(where: { $0.caseInsensitiveCompare(normalized) == .orderedSame }) {
                return
            }
            ordered.append(normalized)
        }

        if let envModels = configuredModels(environment: environment) {
            if let current {
                let normCurrent = ModelNameNormalizer.normalizeRaw(current)
                if let match = envModels.first(where: { $0.caseInsensitiveCompare(normCurrent) == .orderedSame }) {
                    append(match)
                }
            }
            for name in envModels { append(name) }
            return ordered
        }

        let cleanedPicker = ModelPickerCache.cleanModels(pickerModels)
        if !cleanedPicker.isEmpty {
            return cleanedPicker
        }

        if let current { append(current) }
        for name in badgeModels { append(name) }
        return ordered
    }

    /// Sanitizes a selected/persisted model id against the authoritative available catalog so stale
    /// non-picker values (e.g. legacy `"Nano Banana 3"`) never re-enter `availableModels` or `currentModelId`.
    static func sanitizeSelected(
        selected: String,
        available: [String],
        liveCurrent: String? = nil
    ) -> String {
        let normalizedSelected = ModelNameNormalizer.normalizeRaw(selected)
        if ModelNameNormalizer.isAuto(normalizedSelected) {
            return normalizedSelected
        }
        if !available.isEmpty {
            if !normalizedSelected.isEmpty,
               let match = available.first(where: { $0.caseInsensitiveCompare(normalizedSelected) == .orderedSame })
            {
                return match
            }
            if let live = liveCurrent.map(ModelNameNormalizer.normalizeRaw), !live.isEmpty {
                if ModelNameNormalizer.isAuto(live) {
                    return live
                }
                if let liveMatch = available.first(where: { $0.caseInsensitiveCompare(live) == .orderedSame }) {
                    return liveMatch
                }
            }
            return available[0]
        }
        if ModelNameNormalizer.isObservedModel(normalizedSelected) {
            return normalizedSelected
        }
        if let live = liveCurrent.map(ModelNameNormalizer.normalizeRaw),
           ModelNameNormalizer.isObservedModel(live)
        {
            return live
        }
        return ModelNameNormalizer.defaultPlaceholder
    }

    static func state(
        selected: String,
        pickerModels: [String] = [],
        badgeModels: [String] = [],
        liveCurrent: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> (configOptions: [[String: Any]], models: [String: Any]) {
        let available = availableNames(
            current: liveCurrent,
            pickerModels: pickerModels,
            badgeModels: badgeModels,
            environment: environment
        )
        let current = sanitizeSelected(
            selected: selected,
            available: available,
            liveCurrent: liveCurrent
        )
        let choices: [[String: Any]] = available.map { ["value": $0, "name": $0] }
        let config: [String: Any] = [
            "id": "model",
            "name": "Model",
            "category": "model",
            "type": "select",
            "currentValue": current,
            "options": choices,
        ]
        let models: [String: Any] = [
            "currentModelId": current,
            "availableModels": available.map { ["modelId": $0, "name": $0] as [String: Any] },
        ]
        return ([config], models)
    }

    static func shouldDriveModelPicker(_ model: String) -> Bool {
        ModelNameNormalizer.isSwitchable(model)
    }

    static func modelMatches(_ actual: String, _ target: String) -> Bool {
        let left = actual.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let right = target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if left.isEmpty || right.isEmpty { return false }
        return left == right || left.contains(right) || right.contains(left)
    }
}
