import Foundation

/// Store identity captured before a new-task send (or before prewarm `startNewTask`).
struct NewChatStoreSnapshot: Equatable {
    var maxChatRowID: Int64
    var allChatUUIDs: Set<String>
    var maxMessagePK: Int64
    var emptyChatUUIDs: Set<String>
    var zeroMessageChatUUIDs: Set<String> = []

    static let empty = NewChatStoreSnapshot(
        maxChatRowID: 0,
        allChatUUIDs: [],
        maxMessagePK: 0,
        emptyChatUUIDs: [],
        zeroMessageChatUUIDs: []
    )
}

struct NewUserMessageCandidate: Equatable {
    var chatUUID: String
    var chatRowID: Int64
    var messagePK: Int64
    var createdTimestamp: Double
}

struct NewChatRowCandidate: Equatable {
    var chatUUID: String
    var chatRowID: Int64
    var zOpt: Int
    var messageCount: Int
}

struct SidebarChatCandidate: Equatable {
    var chatUUID: String
    var isSelected: Bool
    var chatRowID: Int64?
    var messageCount: Int
    var hasRecentUserMessage: Bool
}

/// Pure new-chat binding rules. No AX, no SQLite writes.
enum NewChatBindingSupport {
    static let backfillToleranceSeconds: Double = 60

    static func minCreatedTimestamp(turnStartedAt: Date) -> Double {
        turnStartedAt.timeIntervalSinceReferenceDate - backfillToleranceSeconds
    }

    static func isEligibleMessageChat(
        _ candidate: NewUserMessageCandidate,
        before: NewChatStoreSnapshot,
        prewarmedPlaceholderUUID: String?
    ) -> Bool {
        if candidate.chatRowID > before.maxChatRowID { return true }
        if before.emptyChatUUIDs.contains(candidate.chatUUID) { return true }
        if let prewarmedPlaceholderUUID, !prewarmedPlaceholderUUID.isEmpty,
           candidate.chatUUID == prewarmedPlaceholderUUID {
            return true
        }
        return false
    }

    static func isEligibleSidebarChat(
        _ candidate: SidebarChatCandidate,
        before: NewChatStoreSnapshot
    ) -> Bool {
        let rowID = candidate.chatRowID ?? 0
        let isBrandNew = !before.allChatUUIDs.contains(candidate.chatUUID)
            && rowID > before.maxChatRowID
        let isFilledPlaceholder = before.emptyChatUUIDs.contains(candidate.chatUUID)
            && candidate.messageCount >= 1
            && candidate.hasRecentUserMessage
        return isBrandNew || isFilledPlaceholder
    }

    /// Selects the chat UUID for a just-sent new task. Returns `nil` while still waiting.
    static func selectNewChatUUID(
        before: NewChatStoreSnapshot,
        newUserMessages: [NewUserMessageCandidate],
        newChatRows: [NewChatRowCandidate],
        sidebar: [SidebarChatCandidate],
        prewarmedPlaceholderUUID: String?,
        selectedSidebarUUID: String?,
        allowPriority2: Bool,
        allowPriority2WithoutMessages: Bool,
        allowSidebarFallback: Bool,
        allowAmbiguousFallback: Bool = false
    ) -> String? {
        let eligibleMessages = newUserMessages.filter {
            isEligibleMessageChat($0, before: before, prewarmedPlaceholderUUID: prewarmedPlaceholderUUID)
        }
        if let chosen = pickMessageCandidate(
            eligibleMessages,
            prewarmedPlaceholderUUID: prewarmedPlaceholderUUID,
            selectedSidebarUUID: selectedSidebarUUID,
            allowAmbiguousFallback: allowAmbiguousFallback
        ) {
            return chosen
        }

        if allowPriority2 {
            let brandNew = newChatRows.filter { row in
                row.chatRowID > before.maxChatRowID && !before.allChatUUIDs.contains(row.chatUUID)
            }
            let ready = brandNew.filter { row in
                if row.messageCount > 0 || row.zOpt > 1 { return true }
                return allowPriority2WithoutMessages
            }
            let distinctReady = Set(ready.map(\.chatUUID))
            if distinctReady.count > 1 {
                if let prewarmedPlaceholderUUID, !prewarmedPlaceholderUUID.isEmpty,
                   let match = ready.first(where: { $0.chatUUID == prewarmedPlaceholderUUID }) {
                    return match.chatUUID
                }
                if let selectedSidebarUUID, !selectedSidebarUUID.isEmpty,
                   let match = ready.first(where: { $0.chatUUID == selectedSidebarUUID }) {
                    return match.chatUUID
                }
                if !allowAmbiguousFallback {
                    return nil
                }
            }
            if let prewarmedPlaceholderUUID, !prewarmedPlaceholderUUID.isEmpty,
               let match = ready.first(where: { $0.chatUUID == prewarmedPlaceholderUUID }) {
                return match.chatUUID
            }
            if let selectedSidebarUUID, !selectedSidebarUUID.isEmpty,
               let match = ready.first(where: { $0.chatUUID == selectedSidebarUUID }) {
                return match.chatUUID
            }
            if let withMessages = ready.first(where: { $0.messageCount > 0 }) {
                return withMessages.chatUUID
            }
            if let newest = ready.first {
                return newest.chatUUID
            }
        }

        // Priority 3: Gemini.app may silently reuse a currently open 0-message chat whose
        // ZCHATINFOSTOREDMODEL row already had Z_OPT > 1 (e.g. a prior aborted/unpersisted turn).
        // Require BOTH zero prior message rows AND explicit live AX sidebar selection match so
        // concurrent sends on other devices to historical synced chats can never be misbound.
        if allowPriority2,
           let selectedSidebarUUID,
           !selectedSidebarUUID.isEmpty,
           reusedZeroMessageCandidates(newUserMessages, before: before)
               .contains(where: { $0.chatUUID == selectedSidebarUUID }) {
            return selectedSidebarUUID
        }

        if allowSidebarFallback {
            let eligible = sidebar.filter { isEligibleSidebarChat($0, before: before) }
            if let selected = eligible.first(where: \.isSelected) {
                return selected.chatUUID
            }
            if let selectedSidebarUUID,
               let match = eligible.first(where: { $0.chatUUID == selectedSidebarUUID }) {
                return match.chatUUID
            }
            return eligible.first?.chatUUID
        }

        return nil
    }

    /// How much sidebar AX work `selectCapturedChatUUID` needs before giving up or falling back.
    enum CaptureAXRequirement: Equatable {
        case none
        case selectedUUIDOnly
        case fullSidebarScan
    }

    static func eligibleNewUserMessages(
        _ messages: [NewUserMessageCandidate],
        before: NewChatStoreSnapshot,
        prewarmedPlaceholderUUID: String?
    ) -> [NewUserMessageCandidate] {
        messages.filter {
            isEligibleMessageChat($0, before: before, prewarmedPlaceholderUUID: prewarmedPlaceholderUUID)
        }
    }

    static func reusedZeroMessageCandidates(
        _ messages: [NewUserMessageCandidate],
        before: NewChatStoreSnapshot
    ) -> [NewUserMessageCandidate] {
        messages.filter { before.zeroMessageChatUUIDs.contains($0.chatUUID) }
    }

    static func requiresSelectedSidebarUUID(
        eligibleMessages: [NewUserMessageCandidate],
        prewarmedPlaceholderUUID: String?,
        newChatRows: [NewChatRowCandidate],
        before: NewChatStoreSnapshot,
        allowPriority2: Bool,
        allowPriority2WithoutMessages: Bool
    ) -> Bool {
        let distinctEligible = Set(eligibleMessages.map(\.chatUUID))
        if distinctEligible.count > 1 {
            if let prewarmedPlaceholderUUID, !prewarmedPlaceholderUUID.isEmpty,
               eligibleMessages.contains(where: { $0.chatUUID == prewarmedPlaceholderUUID }) {
                return false
            }
            return true
        }
        guard allowPriority2, eligibleMessages.isEmpty else { return false }
        let brandNew = newChatRows.filter { row in
            row.chatRowID > before.maxChatRowID && !before.allChatUUIDs.contains(row.chatUUID)
        }
        let ready = brandNew.filter { row in
            if row.messageCount > 0 || row.zOpt > 1 { return true }
            return allowPriority2WithoutMessages
        }
        let distinctReady = Set(ready.map(\.chatUUID))
        guard distinctReady.count > 1 else { return false }
        if let prewarmedPlaceholderUUID, !prewarmedPlaceholderUUID.isEmpty,
           ready.contains(where: { $0.chatUUID == prewarmedPlaceholderUUID }) {
            return false
        }
        let withMessages = ready.filter { $0.messageCount > 0 }
        if Set(withMessages.map(\.chatUUID)).count > 1 { return true }
        if !withMessages.isEmpty { return false }
        return distinctReady.count > 1
    }

    static func captureAXRequirement(
        before: NewChatStoreSnapshot,
        newUserMessages: [NewUserMessageCandidate],
        newChatRows: [NewChatRowCandidate],
        prewarmedPlaceholderUUID: String?,
        allowPriority2: Bool,
        allowPriority2WithoutMessages: Bool,
        allowSidebarFallback: Bool
    ) -> CaptureAXRequirement {
        let eligible = eligibleNewUserMessages(
            newUserMessages,
            before: before,
            prewarmedPlaceholderUUID: prewarmedPlaceholderUUID
        )
        let distinctEligible = Set(eligible.map(\.chatUUID))
        if distinctEligible.count == 1 {
            return .none
        }
        if distinctEligible.count > 1 {
            if let prewarmedPlaceholderUUID, !prewarmedPlaceholderUUID.isEmpty,
               eligible.contains(where: { $0.chatUUID == prewarmedPlaceholderUUID }) {
                return .none
            }
            return .selectedUUIDOnly
        }
        if requiresSelectedSidebarUUID(
            eligibleMessages: eligible,
            prewarmedPlaceholderUUID: prewarmedPlaceholderUUID,
            newChatRows: newChatRows,
            before: before,
            allowPriority2: allowPriority2,
            allowPriority2WithoutMessages: allowPriority2WithoutMessages
        ) {
            return .selectedUUIDOnly
        }
        if selectNewChatUUID(
            before: before,
            newUserMessages: newUserMessages,
            newChatRows: newChatRows,
            sidebar: [],
            prewarmedPlaceholderUUID: prewarmedPlaceholderUUID,
            selectedSidebarUUID: nil,
            allowPriority2: allowPriority2,
            allowPriority2WithoutMessages: allowPriority2WithoutMessages,
            allowSidebarFallback: false
        ) != nil {
            return .none
        }
        if allowPriority2,
           allowSidebarFallback,
           !reusedZeroMessageCandidates(newUserMessages, before: before).isEmpty {
            return .selectedUUIDOnly
        }
        if allowSidebarFallback {
            return .fullSidebarScan
        }
        return .none
    }

    struct SidebarBindingRow: Equatable {
        var identifier: String
        var chatUUID: String
        var isSelected: Bool
        var chatRowID: Int64?
        var messageCount: Int
        var hasRecentUserMessage: Bool
    }

    static func sidebarCandidates(from rows: [SidebarBindingRow]) -> (
        candidates: [SidebarChatCandidate],
        selectedChatUUID: String?
    ) {
        var selectedChatUUID: String?
        let candidates = rows.map { row in
            if row.isSelected, selectedChatUUID == nil { selectedChatUUID = row.chatUUID }
            return SidebarChatCandidate(
                chatUUID: row.chatUUID,
                isSelected: row.isSelected,
                chatRowID: row.chatRowID,
                messageCount: row.messageCount,
                hasRecentUserMessage: row.hasRecentUserMessage
            )
        }
        return (candidates, selectedChatUUID)
    }

    private static func pickMessageCandidate(
        _ candidates: [NewUserMessageCandidate],
        prewarmedPlaceholderUUID: String?,
        selectedSidebarUUID: String?,
        allowAmbiguousFallback: Bool
    ) -> String? {
        guard !candidates.isEmpty else { return nil }
        if let prewarmedPlaceholderUUID, !prewarmedPlaceholderUUID.isEmpty,
           candidates.contains(where: { $0.chatUUID == prewarmedPlaceholderUUID }) {
            return prewarmedPlaceholderUUID
        }
        if let selectedSidebarUUID, !selectedSidebarUUID.isEmpty,
           candidates.contains(where: { $0.chatUUID == selectedSidebarUUID }) {
            return selectedSidebarUUID
        }
        if Set(candidates.map(\.chatUUID)).count > 1, !allowAmbiguousFallback {
            return nil
        }
        let newest = candidates.max { lhs, rhs in
            if lhs.messagePK != rhs.messagePK { return lhs.messagePK < rhs.messagePK }
            return lhs.chatRowID < rhs.chatRowID
        }
        return newest?.chatUUID
    }
}
