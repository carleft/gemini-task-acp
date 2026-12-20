import Foundation
import SQLite3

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

    var sqliteCode: Int32 {
        switch self {
        case .open(_, let code), .query(_, let code):
            return code
        }
    }

    var isTransient: Bool {
        ReadOnlySQLite.isTransient(sqliteCode)
    }

    var description: String {
        switch self {
        case .open(let message, _), .query(let message, _):
            return message
        }
    }
}

/// Read-only view of Gemini's `ChatInfo2.store`.
/// Most methods avoid `ZENCRYPTEDPROTOBYTES`; `encryptedChatInfo(matching:)` reads
/// that column strictly read-only through `ReadOnlySQLite`.
final class ChatStoreReader {
    let path: String
    private let sqlite: ReadOnlySQLite

    init(path: String) throws {
        self.path = path
        do {
            self.sqlite = try ReadOnlySQLite(path: path)
        } catch let failure as SQLiteFailure {
            throw StoreError.open(failure.message, code: failure.code)
        }
    }

    /// Sidebar rank for a chat or Robin conversation id. Returns `nil` only when no
    /// `ZCHATINFOSTOREDMODEL` row matches. Placeholder `Z_OPT = 1` rows return `rank == nil`.
    func sidebarRank(matching chatUUID: String) throws -> SidebarRankInfo? {
        let needle = chatUUID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return nil }
        guard let row = try matchedChatInfoRow(matching: needle) else { return nil }
        let total = try sidebarVisibleCount()
        var rank: Int?
        if row.zOpt > 1 {
            rank = try sidebarRankIndex(updatedTime: row.updatedTime, pk: row.pk)
        }
        return SidebarRankInfo(
            rank: rank,
            total: total,
            candidateIDs: SidebarLocate.candidateIDs(
                input: needle,
                chatUUID: row.chatUUID,
                robinConversationID: row.robinConversationID
            ),
            zOpt: row.zOpt,
            chatUUID: row.chatUUID,
            robinConversationID: row.robinConversationID
        )
    }

    /// Encrypted ChatInfo blob for title fallback. Read-only; never writes the store.
    func encryptedChatInfo(matching chatUUID: String) throws -> EncryptedChatInfoRow? {
        let needle = chatUUID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return nil }
        guard let row = try matchedChatInfoRow(matching: needle) else { return nil }
        guard let blob = row.encryptedBytes, !blob.isEmpty else { return nil }
        return EncryptedChatInfoRow(
            chatUUID: row.chatUUID,
            robinConversationID: row.robinConversationID,
            encryptedBytes: blob
        )
    }

    func chats(matching suffix: String) throws -> [ChatIDRow] {
        let sql = """
        SELECT ZCHATUUID, IFNULL(ZROBINCONVERSATIONID, '')
        FROM ZCHATINFOSTOREDMODEL
        WHERE ZCHATUUID = ?1 OR ZROBINCONVERSATIONID = ?1
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        sqlite.bind(suffix, to: statement, at: 1)
        var rows: [ChatIDRow] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else {
                throw StoreError.query(sqlite.errorMessage, code: sqlite.lastErrorCode)
            }
            rows.append(ChatIDRow(
                chatUUID: sqlite.columnText(statement, 0),
                robinConversationID: sqlite.columnText(statement, 1)
            ))
        }
        return rows
    }

    func corpus() throws -> IDCorpus {
        let sql = """
        SELECT
          COUNT(*),
          SUM(CASE WHEN IFNULL(ZROBINCONVERSATIONID, '') != '' AND ZROBINCONVERSATIONID = ZCHATUUID THEN 1 ELSE 0 END),
          SUM(CASE WHEN IFNULL(ZROBINCONVERSATIONID, '') != '' AND ZROBINCONVERSATIONID != ZCHATUUID THEN 1 ELSE 0 END),
          SUM(CASE WHEN IFNULL(ZROBINCONVERSATIONID, '') = '' THEN 1 ELSE 0 END)
        FROM ZCHATINFOSTOREDMODEL
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        let step = sqlite3_step(statement)
        guard step == SQLITE_ROW else {
            throw StoreError.query(sqlite.errorMessage, code: sqlite.lastErrorCode)
        }
        return IDCorpus(
            total: sqlite.columnInt(statement, 0),
            same: sqlite.columnInt(statement, 1),
            different: sqlite.columnInt(statement, 2),
            robinEmpty: sqlite.columnInt(statement, 3)
        )
    }

    func recentChats(limit: Int) throws -> [ChatIDRow] {
        let capped = max(1, min(limit, 500))
        let sql = """
        SELECT ZCHATUUID, IFNULL(ZROBINCONVERSATIONID, '')
        FROM ZCHATINFOSTOREDMODEL
        ORDER BY rowid DESC
        LIMIT ?1
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        sqlite.bindInt(capped, to: statement, at: 1)
        var rows: [ChatIDRow] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else {
                throw StoreError.query(sqlite.errorMessage, code: sqlite.lastErrorCode)
            }
            rows.append(ChatIDRow(
                chatUUID: sqlite.columnText(statement, 0),
                robinConversationID: sqlite.columnText(statement, 1)
            ))
        }
        return rows
    }

    func latestActiveAssistantChatUUID() throws -> String? {
        let sql = """
        SELECT ZCHATUUID
        FROM ZCHATMESSAGESTOREDMODEL
        WHERE ZISUSERTURN = 0
          AND ZENCRYPTEDPROTOBYTES IS NOT NULL
          AND length(ZENCRYPTEDPROTOBYTES) > 0
        ORDER BY ZCREATEDTIME DESC, Z_PK DESC
        LIMIT 1
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        let step = sqlite3_step(statement)
        if step == SQLITE_DONE { return nil }
        guard step == SQLITE_ROW else {
            throw StoreError.query(sqlite.errorMessage, code: sqlite.lastErrorCode)
        }
        let value = sqlite.columnText(statement, 0)
        return value.isEmpty ? nil : value
    }

    func latestChatUUID() throws -> String? {
        let sql = "SELECT ZCHATUUID FROM ZCHATINFOSTOREDMODEL ORDER BY rowid DESC LIMIT 1"
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        let step = sqlite3_step(statement)
        if step == SQLITE_DONE { return nil }
        guard step == SQLITE_ROW else {
            throw StoreError.query(sqlite.errorMessage, code: sqlite.lastErrorCode)
        }
        let value = sqlite.columnText(statement, 0)
        return value.isEmpty ? nil : value
    }

    func maxChatRowID() throws -> Int64 {
        let sql = "SELECT IFNULL(MAX(rowid), 0) FROM ZCHATINFOSTOREDMODEL"
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        let step = sqlite3_step(statement)
        guard step == SQLITE_ROW else {
            throw StoreError.query(sqlite.errorMessage, code: sqlite.lastErrorCode)
        }
        return sqlite.columnInt64(statement, 0)
    }

    func latestChatUUID(afterRowID: Int64) throws -> String? {
        let sql = "SELECT ZCHATUUID FROM ZCHATINFOSTOREDMODEL WHERE rowid > ?1 ORDER BY rowid DESC LIMIT 1"
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        sqlite.bindInt64(afterRowID, to: statement, at: 1)
        let step = sqlite3_step(statement)
        if step == SQLITE_DONE { return nil }
        guard step == SQLITE_ROW else {
            throw StoreError.query(sqlite.errorMessage, code: sqlite.lastErrorCode)
        }
        let value = sqlite.columnText(statement, 0)
        return value.isEmpty ? nil : value
    }

    func messageCount(chatUUID: String) throws -> Int {
        let sql = "SELECT COUNT(*) FROM ZCHATMESSAGESTOREDMODEL WHERE ZCHATUUID = ?1"
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        sqlite.bind(chatUUID, to: statement, at: 1)
        let step = sqlite3_step(statement)
        guard step == SQLITE_ROW else {
            throw StoreError.query(sqlite.errorMessage, code: sqlite.lastErrorCode)
        }
        return sqlite.columnInt(statement, 0)
    }

    func latestTurns(chatUUID: String) throws -> (assistant: TurnMeta?, user: TurnMeta?) {
        let sql = """
        SELECT ZISUSERTURN, ZMESSAGEINDEX, IFNULL(ZBYTESIZE, 0)
        FROM ZCHATMESSAGESTOREDMODEL
        WHERE ZCHATUUID = ?1
        ORDER BY ZMESSAGEINDEX DESC
        LIMIT 40
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        sqlite.bind(chatUUID, to: statement, at: 1)
        var assistant: TurnMeta?
        var user: TurnMeta?
        while assistant == nil || user == nil {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else {
                throw StoreError.query(sqlite.errorMessage, code: sqlite.lastErrorCode)
            }
            let isUser = sqlite.columnInt(statement, 0) != 0
            let meta = TurnMeta(
                isUser: isUser,
                index: sqlite.columnInt(statement, 1),
                byteSize: sqlite.columnInt(statement, 2)
            )
            if isUser {
                if user == nil { user = meta }
            } else if assistant == nil {
                assistant = meta
            }
        }
        return (assistant, user)
    }

    func latestUserMeta(chatUUID: String) throws -> MessageMeta? {
        let sql = """
        SELECT Z_PK, IFNULL(Z_OPT, 0), IFNULL(ZISUSERTURN, 1), IFNULL(ZMESSAGEINDEX, 0),
               IFNULL(ZBYTESIZE, 0), IFNULL(ZMESSAGEUUID, ''), IFNULL(ZHASTASKARTIFACTS, 0)
        FROM ZCHATMESSAGESTOREDMODEL
        WHERE ZCHATUUID = ?1 AND ZISUSERTURN = 1
          AND ZENCRYPTEDPROTOBYTES IS NOT NULL AND length(ZENCRYPTEDPROTOBYTES) > 0
        ORDER BY ZMESSAGEINDEX DESC, Z_PK DESC
        LIMIT 1
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        sqlite.bind(chatUUID, to: statement, at: 1)
        let step = sqlite3_step(statement)
        if step == SQLITE_DONE { return nil }
        guard step == SQLITE_ROW else {
            throw StoreError.query(sqlite.errorMessage, code: sqlite.lastErrorCode)
        }
        return MessageMeta(
            pk: sqlite.columnInt64(statement, 0),
            opt: sqlite.columnInt(statement, 1),
            isUser: sqlite.columnInt(statement, 2) != 0,
            messageIndex: sqlite.columnInt(statement, 3),
            byteSize: sqlite.columnInt(statement, 4),
            messageUUID: sqlite.columnText(statement, 5),
            hasTaskArtifacts: sqlite.columnInt(statement, 6) != 0
        )
    }

    func userRowsMeta(
        chatUUID: String,
        afterIndex: Int?,
        excludingPK: Int64? = nil,
        limit: Int = 32
    ) throws -> [MessageMeta] {
        let capped = max(1, min(limit, 128))
        var sql = """
        SELECT Z_PK, IFNULL(Z_OPT, 0), IFNULL(ZISUSERTURN, 1), IFNULL(ZMESSAGEINDEX, 0),
               IFNULL(ZBYTESIZE, 0), IFNULL(ZMESSAGEUUID, ''), IFNULL(ZHASTASKARTIFACTS, 0)
        FROM ZCHATMESSAGESTOREDMODEL
        WHERE ZCHATUUID = ?1 AND ZISUSERTURN = 1
          AND ZENCRYPTEDPROTOBYTES IS NOT NULL AND length(ZENCRYPTEDPROTOBYTES) > 0
        """
        var nextIndex: Int32 = 2
        var afterIndexPosition: Int32?
        var excludingPKPosition: Int32?
        if afterIndex != nil && excludingPK != nil {
            sql += "\n  AND (ZMESSAGEINDEX > ?\(nextIndex) OR (ZMESSAGEINDEX = ?\(nextIndex) AND Z_PK > ?\(nextIndex + 1)))"
            afterIndexPosition = nextIndex
            excludingPKPosition = nextIndex + 1
            nextIndex += 2
        } else if afterIndex != nil {
            sql += "\n  AND ZMESSAGEINDEX > ?\(nextIndex)"
            afterIndexPosition = nextIndex
            nextIndex += 1
        } else if excludingPK != nil {
            sql += "\n  AND Z_PK != ?\(nextIndex)"
            excludingPKPosition = nextIndex
            nextIndex += 1
        }
        let limitPosition = nextIndex
        sql += "\nORDER BY ZMESSAGEINDEX DESC, Z_PK DESC\nLIMIT ?\(limitPosition)"

        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        sqlite.bind(chatUUID, to: statement, at: 1)
        if let afterIndex, let position = afterIndexPosition {
            sqlite.bindInt(afterIndex, to: statement, at: position)
        }
        if let excludingPK, let position = excludingPKPosition {
            sqlite.bindInt64(excludingPK, to: statement, at: position)
        }
        sqlite.bindInt(capped, to: statement, at: limitPosition)
        var rows: [MessageMeta] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else {
                throw StoreError.query(sqlite.errorMessage, code: sqlite.lastErrorCode)
            }
            rows.append(MessageMeta(
                pk: sqlite.columnInt64(statement, 0),
                opt: sqlite.columnInt(statement, 1),
                isUser: sqlite.columnInt(statement, 2) != 0,
                messageIndex: sqlite.columnInt(statement, 3),
                byteSize: sqlite.columnInt(statement, 4),
                messageUUID: sqlite.columnText(statement, 5),
                hasTaskArtifacts: sqlite.columnInt(statement, 6) != 0
            ))
        }
        return rows.reversed()
    }

    func latestAssistantMeta(chatUUID: String) throws -> AssistantMessageMeta? {
        let sql = """
        SELECT Z_PK, IFNULL(Z_OPT, 0), IFNULL(ZMESSAGEINDEX, 0), IFNULL(ZBYTESIZE, 0),
               IFNULL(ZMESSAGEUUID, ''), IFNULL(ZHASTASKARTIFACTS, 0)
        FROM ZCHATMESSAGESTOREDMODEL
        WHERE ZCHATUUID = ?1 AND ZISUSERTURN = 0
        ORDER BY ZMESSAGEINDEX DESC, Z_PK DESC
        LIMIT 1
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        sqlite.bind(chatUUID, to: statement, at: 1)
        let step = sqlite3_step(statement)
        if step == SQLITE_DONE { return nil }
        guard step == SQLITE_ROW else {
            throw StoreError.query(sqlite.errorMessage, code: sqlite.lastErrorCode)
        }
        return AssistantMessageMeta(
            pk: sqlite.columnInt64(statement, 0),
            opt: sqlite.columnInt(statement, 1),
            messageIndex: sqlite.columnInt(statement, 2),
            byteSize: sqlite.columnInt(statement, 3),
            messageUUID: sqlite.columnText(statement, 4),
            hasTaskArtifacts: sqlite.columnInt(statement, 5) != 0
        )
    }

    func assistantRowsMeta(
        chatUUID: String,
        afterIndex: Int?,
        excludingPK: Int64? = nil,
        limit: Int = 128
    ) throws -> [AssistantMessageMeta] {
        let capped = max(1, min(limit, 256))
        var sql = """
        SELECT Z_PK, IFNULL(Z_OPT, 0), IFNULL(ZMESSAGEINDEX, 0), IFNULL(ZBYTESIZE, 0),
               IFNULL(ZMESSAGEUUID, ''), IFNULL(ZHASTASKARTIFACTS, 0)
        FROM ZCHATMESSAGESTOREDMODEL
        WHERE ZCHATUUID = ?1 AND ZISUSERTURN = 0
          AND ZENCRYPTEDPROTOBYTES IS NOT NULL AND length(ZENCRYPTEDPROTOBYTES) > 0
        """
        var nextIndex: Int32 = 2
        var afterIndexPosition: Int32?
        var excludingPKPosition: Int32?
        if afterIndex != nil && excludingPK != nil {
            sql += "\n  AND (ZMESSAGEINDEX > ?\(nextIndex) OR (ZMESSAGEINDEX = ?\(nextIndex) AND Z_PK > ?\(nextIndex + 1)))"
            afterIndexPosition = nextIndex
            excludingPKPosition = nextIndex + 1
            nextIndex += 2
        } else if afterIndex != nil {
            sql += "\n  AND ZMESSAGEINDEX > ?\(nextIndex)"
            afterIndexPosition = nextIndex
            nextIndex += 1
        } else if excludingPK != nil {
            sql += "\n  AND Z_PK != ?\(nextIndex)"
            excludingPKPosition = nextIndex
            nextIndex += 1
        }
        let limitPosition = nextIndex
        sql += "\nORDER BY ZMESSAGEINDEX DESC, Z_PK DESC\nLIMIT ?\(limitPosition)"

        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        sqlite.bind(chatUUID, to: statement, at: 1)
        if let afterIndex, let position = afterIndexPosition {
            sqlite.bindInt(afterIndex, to: statement, at: position)
        }
        if let excludingPK, let position = excludingPKPosition {
            sqlite.bindInt64(excludingPK, to: statement, at: position)
        }
        sqlite.bindInt(capped, to: statement, at: limitPosition)
        var rows: [AssistantMessageMeta] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else {
                throw StoreError.query(sqlite.errorMessage, code: sqlite.lastErrorCode)
            }
            rows.append(AssistantMessageMeta(
                pk: sqlite.columnInt64(statement, 0),
                opt: sqlite.columnInt(statement, 1),
                messageIndex: sqlite.columnInt(statement, 2),
                byteSize: sqlite.columnInt(statement, 3),
                messageUUID: sqlite.columnText(statement, 4),
                hasTaskArtifacts: sqlite.columnInt(statement, 5) != 0
            ))
        }
        return rows.reversed()
    }

    func allMessageMetas(chatUUID: String) throws -> [MessageMeta] {
        let sql = """
        SELECT Z_PK, IFNULL(Z_OPT, 0), IFNULL(ZISUSERTURN, 0), IFNULL(ZMESSAGEINDEX, 0),
               IFNULL(ZBYTESIZE, 0), IFNULL(ZMESSAGEUUID, ''), IFNULL(ZHASTASKARTIFACTS, 0)
        FROM ZCHATMESSAGESTOREDMODEL
        WHERE ZCHATUUID = ?1
          AND ZENCRYPTEDPROTOBYTES IS NOT NULL AND length(ZENCRYPTEDPROTOBYTES) > 0
        ORDER BY ZMESSAGEINDEX ASC, Z_PK ASC
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        sqlite.bind(chatUUID, to: statement, at: 1)
        var rows: [MessageMeta] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else {
                throw StoreError.query(sqlite.errorMessage, code: sqlite.lastErrorCode)
            }
            rows.append(MessageMeta(
                pk: sqlite.columnInt64(statement, 0),
                opt: sqlite.columnInt(statement, 1),
                isUser: sqlite.columnInt(statement, 2) != 0,
                messageIndex: sqlite.columnInt(statement, 3),
                byteSize: sqlite.columnInt(statement, 4),
                messageUUID: sqlite.columnText(statement, 5),
                hasTaskArtifacts: sqlite.columnInt(statement, 6) != 0
            ))
        }
        return rows
    }

    func encryptedRow(pk: Int64) throws -> EncryptedAssistantRow? {
        let sql = """
        SELECT Z_PK, IFNULL(Z_OPT, 0), IFNULL(ZMESSAGEINDEX, 0), IFNULL(ZBYTESIZE, 0),
               IFNULL(ZMESSAGEUUID, ''), IFNULL(ZHASTASKARTIFACTS, 0), ZENCRYPTEDPROTOBYTES,
               IFNULL(ZCHATUUID, ''), IFNULL(ZISUSERTURN, 0)
        FROM ZCHATMESSAGESTOREDMODEL
        WHERE Z_PK = ?1
        LIMIT 1
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        sqlite.bindInt64(pk, to: statement, at: 1)
        let step = sqlite3_step(statement)
        if step == SQLITE_DONE { return nil }
        guard step == SQLITE_ROW else {
            throw StoreError.query(sqlite.errorMessage, code: sqlite.lastErrorCode)
        }
        guard let blob = sqlite.columnBlob(statement, 6), !blob.isEmpty else { return nil }
        return EncryptedAssistantRow(
            pk: sqlite.columnInt64(statement, 0),
            opt: sqlite.columnInt(statement, 1),
            messageIndex: sqlite.columnInt(statement, 2),
            byteSize: sqlite.columnInt(statement, 3),
            messageUUID: sqlite.columnText(statement, 4),
            hasTaskArtifacts: sqlite.columnInt(statement, 5) != 0,
            encryptedBytes: blob,
            chatUUID: sqlite.columnText(statement, 7),
            isUser: sqlite.columnInt(statement, 8) != 0
        )
    }

    func encryptedAssistantRow(pk: Int64) throws -> EncryptedAssistantRow? {
        let sql = """
        SELECT Z_PK, IFNULL(Z_OPT, 0), IFNULL(ZMESSAGEINDEX, 0), IFNULL(ZBYTESIZE, 0),
               IFNULL(ZMESSAGEUUID, ''), IFNULL(ZHASTASKARTIFACTS, 0), ZENCRYPTEDPROTOBYTES
        FROM ZCHATMESSAGESTOREDMODEL
        WHERE Z_PK = ?1 AND ZISUSERTURN = 0
        LIMIT 1
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        sqlite.bindInt64(pk, to: statement, at: 1)
        let step = sqlite3_step(statement)
        if step == SQLITE_DONE { return nil }
        guard step == SQLITE_ROW else {
            throw StoreError.query(sqlite.errorMessage, code: sqlite.lastErrorCode)
        }
        guard let blob = sqlite.columnBlob(statement, 6), !blob.isEmpty else { return nil }
        return EncryptedAssistantRow(
            pk: sqlite.columnInt64(statement, 0),
            opt: sqlite.columnInt(statement, 1),
            messageIndex: sqlite.columnInt(statement, 2),
            byteSize: sqlite.columnInt(statement, 3),
            messageUUID: sqlite.columnText(statement, 4),
            hasTaskArtifacts: sqlite.columnInt(statement, 5) != 0,
            encryptedBytes: blob
        )
    }

    func latestEncryptedAssistantRow(chatUUID: String? = nil) throws -> EncryptedAssistantRow? {
        let columns = """
        SELECT Z_PK, IFNULL(Z_OPT, 0), IFNULL(ZMESSAGEINDEX, 0), IFNULL(ZBYTESIZE, 0),
               IFNULL(ZMESSAGEUUID, ''), IFNULL(ZHASTASKARTIFACTS, 0), ZENCRYPTEDPROTOBYTES
        FROM ZCHATMESSAGESTOREDMODEL
        """
        let sql: String
        if let chatUUID, !chatUUID.isEmpty {
            sql = columns + """

            WHERE ZCHATUUID = ?1 AND ZISUSERTURN = 0
              AND ZENCRYPTEDPROTOBYTES IS NOT NULL AND length(ZENCRYPTEDPROTOBYTES) > 0
            ORDER BY ZMESSAGEINDEX DESC, Z_PK DESC
            LIMIT 1
            """
        } else {
            sql = columns + """

            WHERE ZISUSERTURN = 0
              AND ZENCRYPTEDPROTOBYTES IS NOT NULL AND length(ZENCRYPTEDPROTOBYTES) > 0
            ORDER BY Z_PK DESC
            LIMIT 1
            """
        }
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        if let chatUUID, !chatUUID.isEmpty {
            sqlite.bind(chatUUID, to: statement, at: 1)
        }
        let step = sqlite3_step(statement)
        if step == SQLITE_DONE { return nil }
        guard step == SQLITE_ROW else {
            throw StoreError.query(sqlite.errorMessage, code: sqlite.lastErrorCode)
        }
        guard let blob = sqlite.columnBlob(statement, 6), !blob.isEmpty else { return nil }
        return EncryptedAssistantRow(
            pk: sqlite.columnInt64(statement, 0),
            opt: sqlite.columnInt(statement, 1),
            messageIndex: sqlite.columnInt(statement, 2),
            byteSize: sqlite.columnInt(statement, 3),
            messageUUID: sqlite.columnText(statement, 4),
            hasTaskArtifacts: sqlite.columnInt(statement, 5) != 0,
            encryptedBytes: blob
        )
    }

    private struct MatchedChatInfoRow {
        var pk: Int64
        var zOpt: Int
        var chatUUID: String
        var robinConversationID: String
        var updatedTime: Double
        var encryptedBytes: Data?
    }

    private func orderedLookupNeedles(_ needle: String) -> [String] {
        var ordered: [String] = []
        var seen = Set<String>()
        func add(_ raw: String) {
            let trimmed = SidebarLocate.trimmedID(raw)
            guard !trimmed.isEmpty, !seen.contains(trimmed) else { return }
            seen.insert(trimmed)
            ordered.append(trimmed)
            let normalized = SidebarLocate.normalizedChatID(trimmed)
            if !seen.contains(normalized) {
                seen.insert(normalized)
                ordered.append(normalized)
            }
            if trimmed.hasPrefix("c_"), trimmed.count > 2 {
                let bare = String(trimmed.dropFirst(2))
                if !seen.contains(bare) {
                    seen.insert(bare)
                    ordered.append(bare)
                }
            }
        }
        add(needle)
        return ordered
    }

    private func matchedChatInfoRow(matching needle: String) throws -> MatchedChatInfoRow? {
        let needles = orderedLookupNeedles(needle)
        guard let primary = needles.first else { return nil }
        let placeholders = Array(repeating: "?", count: needles.count).joined(separator: ", ")
        let sql = """
        SELECT Z_PK, IFNULL(Z_OPT, 0), IFNULL(ZCHATUUID, ''), IFNULL(ZROBINCONVERSATIONID, ''),
               IFNULL(ZLASTUPDATEDTIME, 0), ZENCRYPTEDPROTOBYTES
        FROM ZCHATINFOSTOREDMODEL
        WHERE ZCHATUUID IN (\(placeholders)) OR ZROBINCONVERSATIONID IN (\(placeholders))
        ORDER BY CASE
          WHEN ZCHATUUID = ? THEN 0
          WHEN ZCHATUUID IN (\(placeholders)) THEN 1
          WHEN ZROBINCONVERSATIONID = ? THEN 2
          ELSE 3
        END, Z_OPT DESC, Z_PK DESC
        LIMIT 1
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        var position: Int32 = 1
        for value in needles {
            sqlite.bind(value, to: statement, at: position)
            position += 1
        }
        for value in needles {
            sqlite.bind(value, to: statement, at: position)
            position += 1
        }
        sqlite.bind(primary, to: statement, at: position)
        position += 1
        for value in needles {
            sqlite.bind(value, to: statement, at: position)
            position += 1
        }
        sqlite.bind(primary, to: statement, at: position)
        let step = sqlite3_step(statement)
        if step == SQLITE_DONE { return nil }
        guard step == SQLITE_ROW else {
            throw StoreError.query(sqlite.errorMessage, code: sqlite.lastErrorCode)
        }
        return MatchedChatInfoRow(
            pk: sqlite.columnInt64(statement, 0),
            zOpt: sqlite.columnInt(statement, 1),
            chatUUID: sqlite.columnText(statement, 2),
            robinConversationID: sqlite.columnText(statement, 3),
            updatedTime: sqlite.columnDouble(statement, 4),
            encryptedBytes: sqlite.columnBlob(statement, 5)
        )
    }

    private func sidebarVisibleCount() throws -> Int {
        let sql = "SELECT COUNT(*) FROM ZCHATINFOSTOREDMODEL WHERE IFNULL(Z_OPT, 0) > 1"
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        let step = sqlite3_step(statement)
        guard step == SQLITE_ROW else {
            throw StoreError.query(sqlite.errorMessage, code: sqlite.lastErrorCode)
        }
        return sqlite.columnInt(statement, 0)
    }

    private func sidebarRankIndex(updatedTime: Double, pk: Int64) throws -> Int {
        let sql = """
        SELECT COUNT(*)
        FROM ZCHATINFOSTOREDMODEL
        WHERE IFNULL(Z_OPT, 0) > 1
          AND (
            IFNULL(ZLASTUPDATEDTIME, 0) > ?1
            OR (IFNULL(ZLASTUPDATEDTIME, 0) = ?1 AND Z_PK > ?2)
          )
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, updatedTime)
        sqlite.bindInt64(pk, to: statement, at: 2)
        let step = sqlite3_step(statement)
        guard step == SQLITE_ROW else {
            throw StoreError.query(sqlite.errorMessage, code: sqlite.lastErrorCode)
        }
        return sqlite.columnInt(statement, 0)
    }

    /// Keeps `ChatStoreReader`'s public errors inside `StoreError`.
    private func prepare(_ sql: String) throws -> OpaquePointer? {
        do {
            return try sqlite.prepare(sql)
        } catch let failure as SQLiteFailure {
            throw StoreError.query(failure.message, code: failure.code)
        }
    }
}
