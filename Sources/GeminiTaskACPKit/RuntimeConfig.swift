import Foundation

enum RuntimeConfig {
    /// `GEMINI_TASK_ACP_*` wins. `GEMDEX_*` remains as a fallback for older shells.
    static func first(_ keys: [String], environment: [String: String]) -> (key: String, value: String)? {
        for key in keys {
            if let value = cleaned(environment[key]) {
                return (key, value)
            }
        }
        return nil
    }

    static func cleaned(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
