import Foundation

/// Pure rule for recognizing Gemini's transient thinking placeholder lines.
enum ThinkingPlaceholder {
    static func isThinkingPlaceholder(_ text: String) -> Bool {
        let trimmed = text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".。…"))
            .lowercased()
        let placeholders: Set<String> = [
            "thinking it through",
            "thinking",
            "figuring this out",
            "思考中",
            "正在思考",
            "正在深入思考",
            "正在输入",
        ]
        return placeholders.contains(trimmed)
    }
}
