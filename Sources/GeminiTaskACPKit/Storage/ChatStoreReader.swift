import Foundation
import SQLite3

struct ChatIDRow: Equatable {
    var chatUUID: String
    var robinConversationID: String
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

struct EncryptedAssistantRow: Equatable {
    var pk: Int64
    var opt: Int
    var messageIndex: Int
    var byteSize: Int
    var messageUUID: String
    var hasTaskArtifacts: Bool
    var encryptedBytes: Data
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
/// Plaintext metadata methods select IDs, sizes, and flags only and never read
/// `ZENCRYPTEDPROTOBYTES`; encrypted-row methods read `ZENCRYPTEDPROTOBYTES`
/// strictly read-only through `ReadOnlySQLite`.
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

    /// Keeps `ChatStoreReader`'s public errors inside `StoreError`.
    private func prepare(_ sql: String) throws -> OpaquePointer? {
        do {
            return try sqlite.prepare(sql)
        } catch let failure as SQLiteFailure {
            throw StoreError.query(failure.message, code: failure.code)
        }
    }
}
