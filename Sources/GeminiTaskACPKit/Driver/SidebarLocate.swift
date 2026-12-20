import Foundation

/// Pure helpers for sidebar / search-sheet conversation matching and scroll probes.
enum SidebarLocate {
    static let searchRowPrefix = "gemini_search_row_"
    static let sidebarConversationPrefix = "sidebar.conversation."
    static let fullSweepStep = 0.075
    static let probeDedupeEpsilon = 0.004
    static let maxProbeGap = 0.08
    static let anchorOffsets: [Double] = [
        0, 0.03, -0.03, 0.06, -0.06, 0.10, -0.10, 0.14, -0.14, 0.18, -0.18,
    ]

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

    static func sidebarSuffix(_ identifier: String) -> String {
        if identifier.hasPrefix(sidebarConversationPrefix) {
            return String(identifier.dropFirst(sidebarConversationPrefix.count))
        }
        return identifier
    }

    static func sidebarButtonMatches(identifier: String, candidateIDs: Set<String>) -> Bool {
        matchesAny(sidebarSuffix(identifier), candidateIDs: candidateIDs)
    }

    static func searchRowID(from identifier: String) -> String? {
        let trimmed = trimmedID(identifier)
        guard trimmed.hasPrefix(searchRowPrefix) else { return nil }
        let suffix = String(trimmed.dropFirst(searchRowPrefix.count))
        return suffix.isEmpty ? nil : suffix
    }

    /// Exact id match for `gemini_search_row_<id>`. Titles are never consulted.
    static func searchRowMatches(identifier: String, candidateIDs: Set<String>) -> Bool {
        guard let rowID = searchRowID(from: identifier) else { return false }
        return matchesAny(rowID, candidateIDs: candidateIDs)
    }

    static func estimatedScroll(rank: Int, total: Int) -> Double {
        guard total > 1 else { return 0 }
        let clampedRank = min(max(rank, 0), total - 1)
        return Double(clampedRank) / Double(total - 1)
    }

    static func clampScroll(_ value: Double) -> Double {
        min(1, max(0, value))
    }

    static func dedupeScrollTargets(_ values: [Double], epsilon: Double = probeDedupeEpsilon) -> [Double] {
        var result: [Double] = []
        for raw in values {
            let clamped = clampScroll(raw)
            if result.contains(where: { abs($0 - clamped) <= epsilon }) { continue }
            result.append(clamped)
        }
        return result
    }

    static func anchorProbes(estimated: Double) -> [Double] {
        let origin = clampScroll(estimated)
        return dedupeScrollTargets(anchorOffsets.map { origin + $0 })
    }

    static func fullSweepTargets(step: Double = fullSweepStep) -> [Double] {
        let stride = min(max(step, 0.01), maxProbeGap)
        var values: [Double] = [0]
        var position = stride
        while position < 1 - 1e-9 {
            values.append(position)
            position += stride
        }
        values.append(1)
        return dedupeScrollTargets(values, epsilon: 1e-9)
    }

    static func maxAdjacentGap(_ values: [Double]) -> Double {
        guard values.count >= 2 else { return 0 }
        var maxGap = 0.0
        for index in 1..<values.count {
            maxGap = max(maxGap, abs(values[index] - values[index - 1]))
        }
        return maxGap
    }
}
