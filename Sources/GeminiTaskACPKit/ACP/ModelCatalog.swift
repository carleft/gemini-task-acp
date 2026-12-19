import Foundation

/// Model ids shown to ACP clients. Prefers live probed models over built-in defaults.
enum ModelCatalog {
    /// Fallback tiers used only when no live model list has been probed and `GEMINI_TASK_ACP_MODELS` is unset.
    static let builtInTiers = ["Neon", "Hydrogen"]

    /// `GEMINI_TASK_ACP_MODELS` replaces both probed and built-in tiers.
    /// Otherwise a non-empty `discovered` list from Gemini replaces `builtInTiers`.
    /// The current model is always kept and placed first.
    static func names(
        current: String?,
        discovered: [String] = [],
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
        for name in configuredTiers(discovered: discovered, environment: environment) { append(name) }
        if ordered.isEmpty { append(builtInTiers[0]) }
        return ordered
    }

    static func state(
        selected: String,
        discovered: [String] = [],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> (configOptions: [[String: Any]], models: [String: Any]) {
        let available = names(current: selected, discovered: discovered, environment: environment)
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

    private static func configuredTiers(discovered: [String], environment: [String: String]) -> [String] {
        if let raw = RuntimeConfig.first(["GEMINI_TASK_ACP_MODELS"], environment: environment)?.value {
            let names = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if !names.isEmpty { return names }
        }
        let cleaned = discovered.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if !cleaned.isEmpty { return cleaned }
        return builtInTiers
    }
}
