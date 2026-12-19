import Foundation
import SQLite3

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

enum StoreError: Error, Equatable, CustomStringConvertible {
    case open(String)
    case query(String)

    var description: String {
        switch self {
        case .open(let message):
            return message
        case .query(let message):
            return message
        }
    }
}

/// Read-only view of Gemini's `ChatInfo2.store`.
/// Selects plaintext IDs and sizes only. Never reads `ZENCRYPTEDPROTOBYTES`.
final class ChatStoreReader {
    let path: String
    private let sqlite: ReadOnlySQLite

    init(path: String) throws {
        self.path = path
        do {
            self.sqlite = try ReadOnlySQLite(path: path)
        } catch let failure as SQLiteFailure {
            throw StoreError.open(failure.message)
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
                throw StoreError.query(sqlite.errorMessage)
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
            throw StoreError.query(sqlite.errorMessage)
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
                throw StoreError.query(sqlite.errorMessage)
            }
            rows.append(ChatIDRow(
                chatUUID: sqlite.columnText(statement, 0),
                robinConversationID: sqlite.columnText(statement, 1)
            ))
        }
        return rows
    }

    func latestChatUUID() throws -> String? {
        let sql = "SELECT ZCHATUUID FROM ZCHATINFOSTOREDMODEL ORDER BY rowid DESC LIMIT 1"
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        let step = sqlite3_step(statement)
        if step == SQLITE_DONE { return nil }
        guard step == SQLITE_ROW else {
            throw StoreError.query(sqlite.errorMessage)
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
            throw StoreError.query(sqlite.errorMessage)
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
            throw StoreError.query(sqlite.errorMessage)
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
            throw StoreError.query(sqlite.errorMessage)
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
                throw StoreError.query(sqlite.errorMessage)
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

    /// Keeps `ChatStoreReader`'s public errors inside `StoreError`.
    private func prepare(_ sql: String) throws -> OpaquePointer? {
        do {
            return try sqlite.prepare(sql)
        } catch let failure as SQLiteFailure {
            throw StoreError.query(failure.message)
        }
    }
}
