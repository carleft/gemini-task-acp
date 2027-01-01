import Foundation

struct ChatIDRow: Equatable {
    var chatUUID: String
    var robinConversationID: String
}

/// Read-only sidebar placement for one `ZCHATINFOSTOREDMODEL` row.
struct SidebarRankInfo: Equatable {
    /// 0-based index in `WHERE Z_OPT > 1 ORDER BY ZLASTUPDATEDTIME DESC, Z_PK DESC`.
    /// `nil` when the matched row is not in the sidebar (`Z_OPT <= 1`).
    var rank: Int?
    /// Count of rows with `Z_OPT > 1`.
    var total: Int
    /// Input id plus the row's non-empty `ZCHATUUID` / `ZROBINCONVERSATIONID`.
    var candidateIDs: Set<String>
    var zOpt: Int
    var chatUUID: String
    var robinConversationID: String
}

struct EncryptedChatInfoRow: Equatable {
    var chatUUID: String
    var robinConversationID: String
    var encryptedBytes: Data
}

struct IDCorpus: Equatable {
    var total: Int
    var same: Int
    var different: Int
    var robinEmpty: Int
}

struct TurnMeta: Equatable {
    var isUser: Bool
    var index: Int
    var byteSize: Int
}

struct AssistantMessageMeta: Equatable {
    var pk: Int64
    var opt: Int
    var messageIndex: Int
    var byteSize: Int
    var messageUUID: String
    var hasTaskArtifacts: Bool
}

struct MessageMeta: Equatable {
    var pk: Int64
    var opt: Int
    var isUser: Bool
    var messageIndex: Int
    var byteSize: Int
    var messageUUID: String
    var hasTaskArtifacts: Bool
}

struct EncryptedAssistantRow: Equatable {
    var pk: Int64
    var opt: Int
    var messageIndex: Int
    var byteSize: Int
    var messageUUID: String
    var hasTaskArtifacts: Bool
    var encryptedBytes: Data
    var chatUUID: String = ""
    var isUser: Bool = false
}

enum StoreError: Error, Equatable, CustomStringConvertible {
    case open(String, code: Int32 = 0)
    case query(String, code: Int32 = 0)
    case storeChanged(String)
    case ambiguousStore(String)

    var sqliteCode: Int32 {
        switch self {
        case .open(_, let code), .query(_, let code):
            return code
        case .storeChanged, .ambiguousStore:
            return 0
        }
    }

    var isTransient: Bool {
        switch self {
        case .storeChanged, .ambiguousStore:
            return false
        case .open, .query:
            return ReadOnlySQLite.isTransient(sqliteCode)
        }
    }

    var description: String {
        switch self {
        case .open(let message, _), .query(let message, _):
            return message
        case .storeChanged(let message), .ambiguousStore(let message):
            return message
        }
    }
}
