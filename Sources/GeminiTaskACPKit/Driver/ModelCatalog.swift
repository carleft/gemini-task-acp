import Foundation

/// Dynamic model catalog for ACP clients backed by explicit env override, observed
/// DB/AX models, and Gemini's `seenNewModelBadgeIDs` plist entries (zero hardcoded model names).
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
        let resolvedAlias = RuntimeConfig.cleaned(alias)
            ?? AccountResolver.resolveStore(home: home, environment: environment).alias
        return badgeModelNames(fromPlistDictionary: rawDict, alias: resolvedAlias)
    }

    /// Switchable model list shown in `availableModels` and `configOptions[model].options`.
    /// - When `GEMINI_TASK_ACP_MODELS` is set: `current` (if switchable) + env list.
    /// - Otherwise: `current` (if switchable) + recent DB models + plist badge models.
    /// Non-switchable entries (`Auto`, `default`, external provider IDs) are excluded.
    static func availableNames(
        current: String?,
        recentDBModels: [String] = [],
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
        if let current { append(current) }
        if let envModels = configuredModels(environment: environment) {
            for name in envModels { append(name) }
            return ordered
        }
        for name in recentDBModels { append(name) }
        for name in badgeModels { append(name) }
        return ordered
    }

    static func state(
        selected: String,
        recentDBModels: [String] = [],
        badgeModels: [String] = [],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> (configOptions: [[String: Any]], models: [String: Any]) {
        let normalizedSelected = ModelNameNormalizer.normalizeRaw(selected)
        let fallbackCurrent = normalizedSelected.isEmpty
            ? ModelNameNormalizer.defaultPlaceholder
            : normalizedSelected
        let available = availableNames(
            current: fallbackCurrent,
            recentDBModels: recentDBModels,
            badgeModels: badgeModels,
            environment: environment
        )
        let current = available.first { $0.caseInsensitiveCompare(fallbackCurrent) == .orderedSame } ?? fallbackCurrent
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
