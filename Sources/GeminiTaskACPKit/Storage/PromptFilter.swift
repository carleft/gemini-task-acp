import Foundation

/// Prompt-row matching. No accessibility types: callers pass already extracted text.
enum PromptFilter {
    static func isUserPrompt(
        _ part: ExtractedTurn,
        ignoredPrompts: [String],
        promptEnvelope: (String) -> Bool
    ) -> Bool {
        if part.hasCopyResponse || !part.thoughtText.isEmpty { return false }
        let answer = part.answerText.trimmingCharacters(in: .whitespacesAndNewlines)
        if answer.isEmpty { return false }
        if promptEnvelope(answer) { return true }
        return ignoredPrompts.contains { matchesSubmittedPrompt(answer, prompt: $0) }
    }

    /// Generic ACP envelope: a working-directory header and nothing client-specific.
    static func defaultPromptEnvelope(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[Working Directory:")
    }

    static func matchesSubmittedPrompt(_ candidate: String, prompt: String) -> Bool {
        let rawCandidate = normalizePromptText(candidate, stripAngleTags: false)
        let rawPrompt = normalizePromptText(prompt, stripAngleTags: false)
        guard !rawCandidate.isEmpty, !rawPrompt.isEmpty else { return false }
        if rawCandidate == rawPrompt { return true }
        let normCandidate = normalizePromptText(candidate, stripAngleTags: true)
        let normPrompt = normalizePromptText(prompt, stripAngleTags: true)
        guard !normCandidate.isEmpty, !normPrompt.isEmpty else { return false }
        if normCandidate == normPrompt { return true }
        if normCandidate.count >= 24 && (normPrompt.contains(normCandidate) || normCandidate.contains(normPrompt)) {
            return true
        }
        if normCandidate.count >= 40 && normPrompt.count >= 40 {
            var shared = 0
            for (lhs, rhs) in zip(normCandidate, normPrompt) {
                if lhs != rhs { break }
                shared += 1
                if shared >= 40 { return true }
            }
        }
        return false
    }

    private static func normalizePromptText(_ text: String, stripAngleTags: Bool) -> String {
        var working = text
        if stripAngleTags {
            working = stripShortAngleTags(working)
        }
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(working.unicodeScalars.count)
        var lastWasSpace = true
        for scalar in working.lowercased().unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                if !lastWasSpace {
                    scalars.append(" ")
                    lastWasSpace = true
                }
                continue
            }
            switch scalar {
            case "#", "*", "`", "_", "~", ">", "•", "-":
                if !lastWasSpace {
                    scalars.append(" ")
                    lastWasSpace = true
                }
            default:
                scalars.append(scalar)
                lastWasSpace = false
            }
        }
        var normalized = String(scalars)
        if normalized.hasSuffix(" ") {
            normalized.removeLast()
        }
        return normalized
    }

    private static func stripShortAngleTags(_ text: String) -> String {
        guard text.contains("<") else { return text }
        var output = ""
        output.reserveCapacity(text.count)
        var index = text.startIndex
        while index < text.endIndex {
            if text[index] == "<" {
                var cursor = text.index(after: index)
                var length = 0
                var closed: String.Index?
                while cursor < text.endIndex && length < 64 {
                    let ch = text[cursor]
                    if ch == ">" {
                        closed = cursor
                        break
                    }
                    if ch == "\n" || ch == "\r" || ch == "<" {
                        break
                    }
                    cursor = text.index(after: cursor)
                    length += 1
                }
                if let end = closed, length > 0 {
                    output.append(" ")
                    index = text.index(after: end)
                    continue
                }
            }
            output.append(text[index])
            index = text.index(after: index)
        }
        return output
    }
}
