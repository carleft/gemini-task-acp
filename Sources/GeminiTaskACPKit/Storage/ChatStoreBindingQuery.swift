import Foundation
import SQLite3

/// Read-only queries used for new-chat discovery, snapshotting, and UUID binding.
struct ChatStoreBindingQuery {
    private let sqlite: ReadOnlySQLite

    init(sqlite: ReadOnlySQLite) {
        self.sqlite = sqlite
    }

    /// Every non-empty `ZCHATUUID` currently in `ZCHATINFOSTOREDMODEL`. No row-count cutoff.
    func allChatUUIDs() throws -> Set<String> {
        let sql = """
        SELECT ZCHATUUID
        FROM ZCHATINFOSTOREDMODEL
        WHERE IFNULL(ZCHATUUID, '') != ''
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        var ids: Set<String> = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else {
                throw StoreError.query(sqlite.errorMessage, code: sqlite.lastErrorCode)
            }
            let value = sqlite.columnText(statement, 0)
            if !value.isEmpty { ids.insert(value) }
        }
        return ids
    }

    /// Highest message `Z_PK`, or `nil` when `ZCHATMESSAGESTOREDMODEL` is empty.
    func maxMessagePK() throws -> Int64? {
        let sql = "SELECT MAX(Z_PK) FROM ZCHATMESSAGESTOREDMODEL"
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        let step = sqlite3_step(statement)
        if step == SQLITE_DONE { return nil }
        guard step == SQLITE_ROW else {
            throw StoreError.query(sqlite.errorMessage, code: sqlite.lastErrorCode)
        }
        if sqlite3_column_type(statement, 0) == SQLITE_NULL { return nil }
        return sqlite.columnInt64(statement, 0)
    }

    /// Chat UUIDs that currently have zero rows in `ZCHATMESSAGESTOREDMODEL` and `Z_OPT <= 1`
    /// (freshly prewarmed placeholders; excludes historical synced chats with `Z_OPT >= 2`).
    func emptyChatUUIDs() throws -> Set<String> {
        try zeroMessageChatSnapshot().emptyPlaceholders
    }

    /// Every chat UUID that currently has zero rows in `ZCHATMESSAGESTOREDMODEL`, regardless of
    /// `Z_OPT`. Used only as a sidebar-confirmed fallback when Gemini.app reuses an aborted or
    /// empty chat whose metadata row already had `Z_OPT > 1`.
    func zeroMessageChatUUIDs() throws -> Set<String> {
        try zeroMessageChatSnapshot().allZeroMessage
    }

    private func zeroMessageChatSnapshot() throws -> (
        emptyPlaceholders: Set<String>,
        allZeroMessage: Set<String>
    ) {
        let sql = """
        SELECT c.ZCHATUUID, IFNULL(c.Z_OPT, 0)
        FROM ZCHATINFOSTOREDMODEL c
        WHERE IFNULL(c.ZCHATUUID, '') != ''
          AND NOT EXISTS (
            SELECT 1 FROM ZCHATMESSAGESTOREDMODEL m
            WHERE m.ZCHATUUID = c.ZCHATUUID
          )
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        var emptyPlaceholders: Set<String> = []
        var allZeroMessage: Set<String> = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else {
                throw StoreError.query(sqlite.errorMessage, code: sqlite.lastErrorCode)
            }
            let value = sqlite.columnText(statement, 0)
            guard !value.isEmpty else { continue }
            allZeroMessage.insert(value)
            if sqlite.columnInt(statement, 1) <= 1 {
                emptyPlaceholders.insert(value)
            }
        }
        return (emptyPlaceholders, allZeroMessage)
    }

    func chatRowID(for chatUUID: String) throws -> Int64? {
        let needle = chatUUID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return nil }
        let sql = """
        SELECT rowid FROM ZCHATINFOSTOREDMODEL
        WHERE ZCHATUUID = ?1
        LIMIT 1
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        sqlite.bind(needle, to: statement, at: 1)
        let step = sqlite3_step(statement)
        if step == SQLITE_DONE { return nil }
        guard step == SQLITE_ROW else {
            throw StoreError.query(sqlite.errorMessage, code: sqlite.lastErrorCode)
        }
        return sqlite.columnInt64(statement, 0)
    }

    func chatZOpt(for chatUUID: String) throws -> Int? {
        let needle = chatUUID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return nil }
        let sql = """
        SELECT IFNULL(Z_OPT, 0) FROM ZCHATINFOSTOREDMODEL
        WHERE ZCHATUUID = ?1
        LIMIT 1
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        sqlite.bind(needle, to: statement, at: 1)
        let step = sqlite3_step(statement)
        if step == SQLITE_DONE { return nil }
        guard step == SQLITE_ROW else {
            throw StoreError.query(sqlite.errorMessage, code: sqlite.lastErrorCode)
        }
        return sqlite.columnInt(statement, 0)
    }

    /// Chat rows created after `afterRowID`, newest first.
    func chats(afterRowID: Int64) throws -> [NewChatRowCandidate] {
        let sql = """
        SELECT IFNULL(c.ZCHATUUID, ''), c.rowid, IFNULL(c.Z_OPT, 0),
               (SELECT COUNT(*) FROM ZCHATMESSAGESTOREDMODEL m WHERE m.ZCHATUUID = c.ZCHATUUID)
        FROM ZCHATINFOSTOREDMODEL c
        WHERE c.rowid > ?1
        ORDER BY c.rowid DESC
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        sqlite.bindInt64(afterRowID, to: statement, at: 1)
        var rows: [NewChatRowCandidate] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else {
                throw StoreError.query(sqlite.errorMessage, code: sqlite.lastErrorCode)
            }
            let uuid = sqlite.columnText(statement, 0)
            guard !uuid.isEmpty else { continue }
            rows.append(NewChatRowCandidate(
                chatUUID: uuid,
                chatRowID: sqlite.columnInt64(statement, 1),
                zOpt: sqlite.columnInt(statement, 2),
                messageCount: sqlite.columnInt(statement, 3)
            ))
        }
        return rows
    }

    /// New user turns after `afterMessagePK`, newest first. Historical backfills with
    /// `ZCREATEDTIME > 0` older than `minCreatedTimestamp` are excluded.
    func newUserMessageChats(
        afterMessagePK: Int64,
        minCreatedTimestamp: Double?
    ) throws -> [NewUserMessageCandidate] {
        let sql = """
        SELECT IFNULL(m.ZCHATUUID, ''), c.rowid, m.Z_PK, IFNULL(m.ZCREATEDTIME, 0)
        FROM ZCHATMESSAGESTOREDMODEL m
        JOIN ZCHATINFOSTOREDMODEL c ON c.ZCHATUUID = m.ZCHATUUID
        WHERE m.ZISUSERTURN = 1
          AND m.Z_PK > ?1
          AND m.ZENCRYPTEDPROTOBYTES IS NOT NULL
          AND length(m.ZENCRYPTEDPROTOBYTES) > 0
        ORDER BY m.Z_PK DESC
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        sqlite.bindInt64(afterMessagePK, to: statement, at: 1)
        var rows: [NewUserMessageCandidate] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else {
                throw StoreError.query(sqlite.errorMessage, code: sqlite.lastErrorCode)
            }
            let uuid = sqlite.columnText(statement, 0)
            guard !uuid.isEmpty else { continue }
            let created = sqlite.columnDouble(statement, 3)
            if let minCreatedTimestamp {
                if created <= 0 || created < minCreatedTimestamp {
                    continue
                }
            }
            rows.append(NewUserMessageCandidate(
                chatUUID: uuid,
                chatRowID: sqlite.columnInt64(statement, 1),
                messagePK: sqlite.columnInt64(statement, 2),
                createdTimestamp: created
            ))
        }
        return rows
    }

    func newChatStoreSnapshot() throws -> NewChatStoreSnapshot {
        let zeroMessage = try zeroMessageChatSnapshot()
        return NewChatStoreSnapshot(
            maxChatRowID: try maxChatRowID(),
            allChatUUIDs: try allChatUUIDs(),
            maxMessagePK: try maxMessagePK() ?? 0,
            emptyChatUUIDs: zeroMessage.emptyPlaceholders,
            zeroMessageChatUUIDs: zeroMessage.allZeroMessage
        )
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

    private func prepare(_ sql: String) throws -> OpaquePointer? {
        do {
            return try sqlite.prepare(sql)
        } catch let failure as SQLiteFailure {
            throw StoreError.query(failure.message, code: failure.code)
        }
    }
}
