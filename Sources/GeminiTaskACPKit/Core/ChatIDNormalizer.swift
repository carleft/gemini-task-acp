import Foundation

/// Pure string normalization and matching helpers for Gemini chat identifiers (`c_<token>`).
enum ChatIDNormalizer {
    static func trimmedID(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Chat ids are stored as `c_<token>`. Matching accepts either form.
    static func normalizedChatID(_ raw: String) -> String {
        let trimmed = trimmedID(raw)
        if trimmed.hasPrefix("c_") { return trimmed }
        if trimmed.isEmpty { return trimmed }
        return "c_" + trimmed
    }

    static func idsMatch(_ lhs: String, _ rhs: String) -> Bool {
        let left = trimmedID(lhs)
        let right = trimmedID(rhs)
        if left.isEmpty || right.isEmpty { return false }
        if left == right { return true }
        return normalizedChatID(left) == normalizedChatID(right)
    }

    static func seedCandidateIDs(_ chatUUID: String) -> Set<String> {
        var ids: Set<String> = []
        insertID(chatUUID, into: &ids)
        return ids
    }

    static func candidateIDs(input: String, chatUUID: String, robinConversationID: String) -> Set<String> {
        var ids: Set<String> = []
        insertID(input, into: &ids)
        insertID(chatUUID, into: &ids)
        insertID(robinConversationID, into: &ids)
        return ids
    }

    static func insertID(_ raw: String, into ids: inout Set<String>) {
        let trimmed = trimmedID(raw)
        guard !trimmed.isEmpty else { return }
        ids.insert(trimmed)
        ids.insert(normalizedChatID(trimmed))
        if trimmed.hasPrefix("c_"), trimmed.count > 2 {
            ids.insert(String(trimmed.dropFirst(2)))
        }
    }

    static func matchesAny(_ value: String, candidateIDs: Set<String>) -> Bool {
        let trimmed = trimmedID(value)
        guard !trimmed.isEmpty else { return false }
        if candidateIDs.contains(trimmed) { return true }
        return candidateIDs.contains { idsMatch($0, trimmed) }
    }
}
