import Foundation

/// Model ids shown to ACP clients. Reading this list does not press Next Model.
enum ModelCatalog {
    /// Tiers the Gemini Mac app is known to expose. A live reading is placed first.
    static let builtInTiers = ["Neon", "Hydrogen"]

    /// `GEMINI_TASK_ACP_MODELS` replaces the built-in tiers. The current model is still
    /// kept, so the variable can both replace the defaults and add the live selection.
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
        for name in configuredTiers(environment) { append(name) }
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

    private static func configuredTiers(_ environment: [String: String]) -> [String] {
        guard let raw = RuntimeConfig.first(["GEMINI_TASK_ACP_MODELS"], environment: environment)?.value else {
            return builtInTiers
        }
        let names = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return names.isEmpty ? builtInTiers : names
    }
}
