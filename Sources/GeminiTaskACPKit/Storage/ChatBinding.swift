import Foundation

struct ChatDatabase: Equatable {
    let store: PersistentChatStore?
    let path: String
    let generation: UInt64
    let device: UInt64
    let inode: UInt64

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.store === rhs.store && lhs.path == rhs.path && lhs.generation == rhs.generation &&
            lhs.device == rhs.device && lhs.inode == rhs.inode
    }
}

struct ChatBinding: Equatable {
    let database: ChatDatabase
    let uuid: String?
    let aliases: Set<String>

    // Synthetic drivers have no database file.
    static func synthetic(_ id: String, exists: Bool = true) -> Self {
        Self(database: ChatDatabase(store: nil, path: "", generation: 0, device: 0, inode: 0),
             uuid: exists ? id : nil, aliases: ChatIDNormalizer.seedCandidateIDs(id))
    }
}

struct DeleteAttempt: Codable, Equatable {
    let startedAt: Double
    let uuid: String
    let aliases: Set<String>
    let device: UInt64
    let inode: UInt64
}

/// Cross-turn gate persisted on `SessionRecord` when a send or stop outcome remains unconfirmed (P0.6§6).
enum UnsettledTurnKind: String, Codable, Equatable {
    case maybeSent = "maybe_sent"
    case stopUnconfirmed = "stop_unconfirmed"
    case persistenceFailed = "persistence_failed"
}

struct UnsettledTurnMarker: Codable, Equatable {
    var chatUUID: String
    var storeDevice: UInt64
    var storeInode: UInt64
    var userPK: Int64
    var assistantPK: Int64
    var registeredAt: Double
    var kind: UnsettledTurnKind
    var baselineValid: Bool? = nil
    /// Prompt send clock pinned with the pre-submit DB baseline (R2); absent on legacy markers.
    var turnStartedAt: Double? = nil

    func effectiveTurnStartedAt() -> TimeInterval? {
        turnStartedAt ?? registeredAt
    }

    func matchesStore(device: UInt64, inode: UInt64) -> Bool {
        storeDevice == device && storeInode == inode
    }
}

enum BindingError: Error {
    case unavailable, ambiguous
}

extension ChatStoreReader {
    /// Every lookup must return the very same row, including the reverse Robin lookup.
    /// Two identical physical rows also fail because each lookup returns both.
    func verifiedBinding(_ id: String) throws -> (String?, Set<String>) {
        try withReadSnapshot { try verifiedBindingInSnapshot(id) }
    }

    /// Caller must already be inside `withReadSnapshot` (no nested BEGIN).
    func verifiedBindingInSnapshot(_ id: String) throws -> (String?, Set<String>) {
        var aliases = ChatIDNormalizer.seedCandidateIDs(id)
        guard !aliases.isEmpty else { throw BindingError.ambiguous }
        var checked = Set<String>()
        var match: ChatIDRow?
        while let key = aliases.subtracting(checked).first {
            checked.insert(key)
            let rows = try chats(matching: key)
            guard !rows.isEmpty else { continue }
            guard rows.count == 1, let row = rows.first,
                  ChatIDNormalizer.idsMatch(row.chatUUID, id),
                  match == nil || match == row else { throw BindingError.ambiguous }
            match = row
            ChatIDNormalizer.insertID(row.robinConversationID, into: &aliases)
        }
        return (match?.chatUUID, aliases)
    }

    struct LatestTurnDBMetas: Equatable {
        let assistant: AssistantMessageMeta?
        let user: MessageMeta?
        let boundChatUUID: String
    }

    /// Single read snapshot: verified binding, both turn cursors, pinned to this reader path.
    func latestTurnDBMetasVerified(chatUUID: String) throws -> LatestTurnDBMetas {
        try withReadSnapshot {
            let (canonical, _) = try verifiedBindingInSnapshot(chatUUID)
            guard let bound = canonical, !bound.isEmpty else { throw BindingError.unavailable }
            let assistant = try latestAssistantMeta(chatUUID: bound)
            let user = try latestUserMeta(chatUUID: bound)
            // A provisional row can acquire ciphertext later without advancing its PK.
            guard bound == chatUUID, try rawUserPKs(chatUUID: bound, afterPK: user?.pk ?? 0).isEmpty else {
                throw BindingError.ambiguous
            }
            return LatestTurnDBMetas(assistant: assistant, user: user, boundChatUUID: bound)
        }
    }
}
