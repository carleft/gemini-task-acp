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

enum BindingError: Error {
    case unavailable, ambiguous
}

extension ChatStoreReader {
    /// Every lookup must return the very same row, including the reverse Robin lookup.
    /// Two identical physical rows also fail because each lookup returns both.
    func verifiedBinding(_ id: String) throws -> (String?, Set<String>) {
        try withReadSnapshot {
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
    }
}
