import Foundation
import SQLite3

/// Read-only `ZCHATMESSAGESTOREDMODEL` turn metadata and encrypted row queries.
struct ChatStoreMessageQuery {
    private let sqlite: ReadOnlySQLite

    init(sqlite: ReadOnlySQLite) {
        self.sqlite = sqlite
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

    /// Include provisional rows even before their encrypted payload arrives.
    func rawUserPKs(chatUUID: String, afterPK: Int64) throws -> [Int64] {
        let statement = try prepare("""
        SELECT Z_PK FROM ZCHATMESSAGESTOREDMODEL
        WHERE ZCHATUUID = ?1 AND ZISUSERTURN = 1 AND Z_PK > ?2 LIMIT 2
        """)
        defer { sqlite3_finalize(statement) }
        sqlite.bind(chatUUID, to: statement, at: 1)
        sqlite.bindInt64(afterPK, to: statement, at: 2)
        var rows: [Int64] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return rows
            case SQLITE_ROW: rows.append(sqlite.columnInt64(statement, 0))
            default: throw StoreError.query(sqlite.errorMessage, code: sqlite.lastErrorCode)
            }
        }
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
               IFNULL(ZMESSAGEUUID, ''), IFNULL(ZHASTASKARTIFACTS, 0), ZENCRYPTEDPROTOBYTES,
               IFNULL(ZCHATUUID, '')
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
            encryptedBytes: blob,
            chatUUID: sqlite.columnText(statement, 7)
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

    func recentEncryptedAssistantRows(chatUUID: String? = nil, limit: Int) throws -> [EncryptedAssistantRow] {
        let capped = max(1, min(limit, 256))
        let columns = """
        SELECT Z_PK, IFNULL(Z_OPT, 0), IFNULL(ZMESSAGEINDEX, 0), IFNULL(ZBYTESIZE, 0),
               IFNULL(ZMESSAGEUUID, ''), IFNULL(ZHASTASKARTIFACTS, 0), ZENCRYPTEDPROTOBYTES,
               IFNULL(ZCHATUUID, ''), IFNULL(ZISUSERTURN, 0)
        FROM ZCHATMESSAGESTOREDMODEL
        """
        let cleanChat = RuntimeConfig.cleaned(chatUUID)
        let sql: String
        if cleanChat != nil {
            sql = columns + """

            WHERE ZCHATUUID = ?1 AND ZISUSERTURN = 0
              AND ZENCRYPTEDPROTOBYTES IS NOT NULL AND length(ZENCRYPTEDPROTOBYTES) > 0
            ORDER BY ZMESSAGEINDEX DESC, Z_PK DESC
            LIMIT ?2
            """
        } else {
            sql = columns + """

            WHERE ZISUSERTURN = 0
              AND ZENCRYPTEDPROTOBYTES IS NOT NULL AND length(ZENCRYPTEDPROTOBYTES) > 0
            ORDER BY Z_PK DESC
            LIMIT ?1
            """
        }
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        if let cleanChat {
            sqlite.bind(cleanChat, to: statement, at: 1)
            sqlite.bindInt(capped, to: statement, at: 2)
        } else {
            sqlite.bindInt(capped, to: statement, at: 1)
        }
        var rows: [EncryptedAssistantRow] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else {
                throw StoreError.query(sqlite.errorMessage, code: sqlite.lastErrorCode)
            }
            guard let blob = sqlite.columnBlob(statement, 6), !blob.isEmpty else { continue }
            rows.append(EncryptedAssistantRow(
                pk: sqlite.columnInt64(statement, 0),
                opt: sqlite.columnInt(statement, 1),
                messageIndex: sqlite.columnInt(statement, 2),
                byteSize: sqlite.columnInt(statement, 3),
                messageUUID: sqlite.columnText(statement, 4),
                hasTaskArtifacts: sqlite.columnInt(statement, 5) != 0,
                encryptedBytes: blob,
                chatUUID: sqlite.columnText(statement, 7),
                isUser: sqlite.columnInt(statement, 8) != 0
            ))
        }
        return rows
    }

    private func prepare(_ sql: String) throws -> OpaquePointer? {
        do {
            return try sqlite.prepare(sql)
        } catch let failure as SQLiteFailure {
            throw StoreError.query(failure.message, code: failure.code)
        }
    }
}
