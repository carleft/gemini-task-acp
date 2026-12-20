import Foundation

/// Model ids shown to ACP clients, backed by static tiers, env overrides, and Gemini's plist.
enum ModelCatalog {
    /// Built-in fallback tiers used when `GEMINI_TASK_ACP_MODELS` is unset.
    static let builtInTiers = ["Neon", "Hydrogen"]
    static let remySelectedModeKeySuffix = "_remy_com.google.Gemini.selectedBardModeID"
    static let selectedModeKeySuffix = "_com.google.Gemini.selectedBardModeID"

    /// `GEMINI_TASK_ACP_MODELS` replaces `builtInTiers`.
    /// The current model is always kept and placed first.
    static func names(
        current: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        var ordered: [String] = []
        func append(_ raw: String) {
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return }
            if ordered.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) { return }
            ordered.append(name)
        }
        if let current { append(current) }
        for name in configuredTiers(environment: environment) { append(name) }
        if ordered.isEmpty { append(builtInTiers[0]) }
        return ordered
    }

    static func state(
        selected: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> (configOptions: [[String: Any]], models: [String: Any]) {
        let available = names(current: selected, environment: environment)
        let current = available.first { $0.caseInsensitiveCompare(selected) == .orderedSame } ?? available[0]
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

    static func configuredTiers(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        if let raw = RuntimeConfig.first(["GEMINI_TASK_ACP_MODELS"], environment: environment)?.value {
            let names = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if !names.isEmpty { return names }
        }
        return builtInTiers
    }

    /// Reads the active model from `com.google.GeminiMacOS.plist` without touching AX.
    /// Prefers `<alias>_remy_com.google.Gemini.selectedBardModeID`, falling back to
    /// `<alias>_com.google.Gemini.selectedBardModeID`. Returns `nil` when absent or unmapped.
    static func currentModelFromPlist(
        home: String = NSHomeDirectory(),
        environment: [String: String] = ProcessInfo.processInfo.environment,
        alias: String? = nil,
        plistPath: String? = nil
    ) -> String? {
        let file = plistPath ?? FolderAuthResolver.plistPath(home: home, environment: environment)
        guard let rawDict = NSDictionary(contentsOfFile: file) as? [String: Any] else {
            return nil
        }
        let resolvedAlias = RuntimeConfig.cleaned(alias)
            ?? AccountResolver.resolveStore(home: home, environment: environment).alias
        return currentModel(fromPlistDictionary: rawDict, alias: resolvedAlias, environment: environment)
    }

    /// Pure plist dictionary parser for unit testing and zero-AX current-model lookup.
    static func currentModel(
        fromPlistDictionary dict: [String: Any],
        alias: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        let candidates = configuredTiers(environment: environment)
        var lookupKeys: [String] = []
        if let cleanAlias = RuntimeConfig.cleaned(alias) {
            lookupKeys.append(cleanAlias + remySelectedModeKeySuffix)
            lookupKeys.append(cleanAlias + selectedModeKeySuffix)
        } else {
            lookupKeys.append("remy_com.google.Gemini.selectedBardModeID")
            lookupKeys.append("com.google.Gemini.selectedBardModeID")
        }
        for key in lookupKeys {
            guard let raw = dict[key] as? String else { continue }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if let mapped = resolveModelName(fromModeID: trimmed, candidates: candidates) {
                return mapped
            }
        }
        return nil
    }

    /// Maps a plist `selectedBardModeID` string to a known `ModelCatalog` tier name.
    /// Only exact (case-insensitive) model names are accepted. Gemini may store opaque
    /// mode ids (for example `e6fa609c3fa255c0`); those return `nil` so callers fall back
    /// to a read-only AX label read instead of guessing.
    static func resolveModelName(fromModeID rawModeID: String, candidates: [String]) -> String? {
        let trimmed = rawModeID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return candidates
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty && $0.caseInsensitiveCompare(trimmed) == .orderedSame }
    }

    static func shouldDriveModelPicker(_ model: String) -> Bool {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return false }
        let folded = trimmed.lowercased()
        if folded.contains("/") || folded.hasPrefix("group") || folded.hasPrefix("gpt")
            || folded.hasPrefix("codex") || folded.hasPrefix("claude") {
            return false
        }
        return true
    }

    /// True only when `model` is an explicit Gemini model we know about: a configured
    /// tier (`GEMINI_TASK_ACP_MODELS` or built-ins) or the observed live model label.
    static func isKnownGeminiModel(
        _ model: String,
        currentModel: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard shouldDriveModelPicker(trimmed) else { return false }
        if configuredTiers(environment: environment).contains(where: {
            $0.caseInsensitiveCompare(trimmed) == .orderedSame
        }) {
            return true
        }
        if let currentModel, modelMatches(currentModel, trimmed) {
            return true
        }
        return false
    }

    static func modelMatches(_ actual: String, _ target: String) -> Bool {
        let left = actual.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let right = target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if left.isEmpty || right.isEmpty { return false }
        return left == right || left.contains(right) || right.contains(left)
    }

    /// Resolves the live model name without guessing: exact plist mapping first, then a
    /// short-lived cache, then one read-only AX label read. Never presses Next Model.
    static func resolveLiveModel(
        plistModel: String?,
        cachedModel: String?,
        cachedAge: TimeInterval,
        cacheTTL: TimeInterval = 5,
        readAX: () -> String?
    ) -> String? {
        if let exact = RuntimeConfig.cleaned(plistModel) { return exact }
        if let cached = RuntimeConfig.cleaned(cachedModel), cachedAge < cacheTTL { return cached }
        return RuntimeConfig.cleaned(readAX())
    }

    /// The UI label is authoritative when readable; the plist is only a fallback because
    /// Gemini flushes `selectedBardModeID` lazily after a manual model switch.
    static func resolvedCurrentModelForSwitch(
        uiModel: String?,
        plistModel: String?,
        cachedModel: String? = nil,
        cachedAge: TimeInterval = .infinity,
        cacheTTL: TimeInterval = 5
    ) -> String? {
        if let ui = RuntimeConfig.cleaned(uiModel) { return ui }
        if let plist = RuntimeConfig.cleaned(plistModel) { return plist }
        if let cached = RuntimeConfig.cleaned(cachedModel), cachedAge < cacheTTL { return cached }
        return nil
    }

    /// Returns `true` only when the observed current model already matches `target`.
    /// A stale plist claim must not suppress a switch when the UI shows another model.
    static func shouldSkipModelSwitch(
        target: String,
        uiModel: String?,
        plistModel: String?,
        cachedModel: String? = nil,
        cachedAge: TimeInterval = .infinity,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        let observed = resolvedCurrentModelForSwitch(
            uiModel: uiModel,
            plistModel: plistModel,
            cachedModel: cachedModel,
            cachedAge: cachedAge
        )
        guard isKnownGeminiModel(target, currentModel: observed, environment: environment) else {
            return false
        }
        guard let observed else { return false }
        return modelMatches(observed, target)
    }

    /// Returns `false` (skip AX switching) when no explicit known Gemini model was requested
    /// or when the known current model already matches `target`.
    static func shouldSwitchModel(
        target: String,
        currentKnownModel: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard isKnownGeminiModel(target, currentModel: currentKnownModel, environment: environment) else {
            return false
        }
        if let current = currentKnownModel, modelMatches(current, target) {
            return false
        }
        return true
    }
}
