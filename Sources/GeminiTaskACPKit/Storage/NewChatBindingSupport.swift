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
        allowSidebarFallback: Bool
    ) -> String? {
        let eligibleMessages = newUserMessages.filter {
            isEligibleMessageChat($0, before: before, prewarmedPlaceholderUUID: prewarmedPlaceholderUUID)
        }
        if !eligibleMessages.isEmpty {
            if let prewarmedPlaceholderUUID, !prewarmedPlaceholderUUID.isEmpty {
                let targetRows = eligibleMessages.filter { $0.chatUUID == prewarmedPlaceholderUUID }
                if targetRows.count > 1 { return nil }
                if targetRows.count == 1 { return prewarmedPlaceholderUUID }
                return nil
            }
            if eligibleMessages.filter({ $0.chatUUID == eligibleMessages[0].chatUUID }).count > 1,
               Set(eligibleMessages.map(\.chatUUID)).count == 1 {
                return nil
            }
            if let selectedSidebarUUID, !selectedSidebarUUID.isEmpty,
               eligibleMessages.contains(where: { $0.chatUUID == selectedSidebarUUID }) {
                let forSelected = eligibleMessages.filter { $0.chatUUID == selectedSidebarUUID }
                if forSelected.count == 1 { return selectedSidebarUUID }
                return nil
            }
            let distinct = Set(eligibleMessages.map(\.chatUUID))
            if distinct.count == 1, let only = distinct.first {
                let rowsForOnly = eligibleMessages.filter { $0.chatUUID == only }
                if rowsForOnly.count == 1 { return only }
                return nil
            }
            return nil
        }

        if allowPriority2 {
            let brandNew = newChatRows.filter { row in
                row.chatRowID > before.maxChatRowID && !before.allChatUUIDs.contains(row.chatUUID)
            }
            let ready = brandNew.filter { row in
                if row.messageCount > 0 || row.zOpt > 1 { return true }
                return allowPriority2WithoutMessages
            }
            if !ready.isEmpty {
                if let prewarmedPlaceholderUUID, !prewarmedPlaceholderUUID.isEmpty {
                    if ready.contains(where: { $0.chatUUID == prewarmedPlaceholderUUID }) {
                        return prewarmedPlaceholderUUID
                    }
                    return nil
                }
                if let selectedSidebarUUID, !selectedSidebarUUID.isEmpty,
                   ready.contains(where: { $0.chatUUID == selectedSidebarUUID }) {
                    return selectedSidebarUUID
                }
                let distinctReady = Set(ready.map(\.chatUUID))
                if distinctReady.count == 1, let only = distinctReady.first {
                    return only
                }
                if distinctReady.count > 1 {
                    return nil
                }
            }
        }

        if allowSidebarFallback {
            let eligible = sidebar.filter { isEligibleSidebarChat($0, before: before) }
            let selected = eligible.filter(\.isSelected)
            if !selected.isEmpty {
                let distinctSelected = Set(selected.map(\.chatUUID))
                if distinctSelected.count == 1 {
                    return selected[0].chatUUID
                }
                return nil
            }
            if let selectedSidebarUUID, !selectedSidebarUUID.isEmpty,
               eligible.contains(where: { $0.chatUUID == selectedSidebarUUID }) {
                return selectedSidebarUUID
            }
            let distinctEligible = Set(eligible.map(\.chatUUID))
            if distinctEligible.count == 1, let only = distinctEligible.first {
                return only
            }
            return nil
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

    /// True when an unpinned send sees a fresh or provisional user row on a high-`Z_OPT` zero-message chat.
    static func hasConflictingZeroMessageUserRow(
        _ rawNewUserMessages: [NewUserMessageCandidate],
        before: NewChatStoreSnapshot,
        minCreatedTimestamp: Double
    ) -> Bool {
        rawNewUserMessages.contains { candidate in
            guard before.zeroMessageChatUUIDs.contains(candidate.chatUUID),
                  !before.emptyChatUUIDs.contains(candidate.chatUUID) else { return false }
            return candidate.createdTimestamp <= 0 || candidate.createdTimestamp >= minCreatedTimestamp
        }
    }

    /// True only when there is exactly one eligible new user row, optionally pinned to `verifiedTargetUUID`.
    static func hasUniqueEligibleNewUserRow(
        _ messages: [NewUserMessageCandidate],
        before: NewChatStoreSnapshot,
        verifiedTargetUUID: String?,
        prewarmedPlaceholderUUID: String?
    ) -> Bool {
        let pin = verifiedTargetUUID ?? prewarmedPlaceholderUUID
        let eligible = eligibleNewUserMessages(
            messages,
            before: before,
            prewarmedPlaceholderUUID: prewarmedPlaceholderUUID ?? verifiedTargetUUID
        )
        if let pin, !pin.isEmpty {
            let forTarget = eligible.filter { $0.chatUUID == pin }
            return forTarget.count == 1
        }
        guard eligible.count == 1 else { return false }
        return true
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
        return true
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
}