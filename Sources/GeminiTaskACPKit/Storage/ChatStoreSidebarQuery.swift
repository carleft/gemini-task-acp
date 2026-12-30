import Foundation
import SQLite3

/// Read-only `ZCHATINFOSTOREDMODEL` sidebar, existence, and chat-lookup queries.
struct ChatStoreSidebarQuery {
    private let sqlite: ReadOnlySQLite

    init(sqlite: ReadOnlySQLite) {
        self.sqlite = sqlite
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
            candidateIDs: ChatIDNormalizer.candidateIDs(
                input: needle,
                chatUUID: row.chatUUID,
                robinConversationID: row.robinConversationID
            ),
            zOpt: row.zOpt,
            chatUUID: row.chatUUID,
            robinConversationID: row.robinConversationID
        )
    }

    /// True when `ZCHATINFOSTOREDMODEL` still contains a row with `ZCHATUUID = chatUUID`.
    func chatExists(chatUUID: String) throws -> Bool {
        let needle = chatUUID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return false }
        let sql = """
        SELECT 1
        FROM ZCHATINFOSTOREDMODEL
        WHERE ZCHATUUID = ?1
        LIMIT 1
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        sqlite.bind(needle, to: statement, at: 1)
        let step = sqlite3_step(statement)
        if step == SQLITE_DONE { return false }
        guard step == SQLITE_ROW else {
            throw StoreError.query(sqlite.errorMessage, code: sqlite.lastErrorCode)
        }
        return true
    }

    /// True when any `ZCHATINFOSTOREDMODEL` row matches a candidate `ZCHATUUID` or Robin id.
    /// Placeholder `Z_OPT = 1` rows still count as present. Missing rows return `false`.
    func chatExists(matching candidateIDs: Set<String>) throws -> Bool {
        var needles: [String] = []
        var seen = Set<String>()
        for raw in candidateIDs {
            for needle in orderedLookupNeedles(ChatIDNormalizer.trimmedID(raw)) {
                if seen.insert(needle).inserted {
                    needles.append(needle)
                }
            }
        }
        guard !needles.isEmpty else { return false }
        let placeholders = Array(repeating: "?", count: needles.count).joined(separator: ", ")
        let sql = """
        SELECT 1
        FROM ZCHATINFOSTOREDMODEL
        WHERE ZCHATUUID IN (\(placeholders)) OR ZROBINCONVERSATIONID IN (\(placeholders))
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
        let step = sqlite3_step(statement)
        if step == SQLITE_DONE { return false }
        guard step == SQLITE_ROW else {
            throw StoreError.query(sqlite.errorMessage, code: sqlite.lastErrorCode)
        }
        return true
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

    /// Resolves sidebar button identifiers (`ZCHATUUID` or `ZROBINCONVERSATIONID`) in one or few queries.
    func sidebarChatMetas(matching identifiers: [String]) throws -> [String: ChatStoreReader.SidebarChatMeta] {
        let trimmed = identifiers
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let needles = Array(Set(trimmed))
        guard !needles.isEmpty else { return [:] }

        var lookupNeedles: [String] = []
        var seenNeedles = Set<String>()
        for needle in needles {
            for expanded in orderedLookupNeedles(needle) where seenNeedles.insert(expanded).inserted {
                lookupNeedles.append(expanded)
            }
        }

        struct FetchedRow {
            var pk: Int64
            var zOpt: Int
            var chatUUID: String
            var robinConversationID: String
            var messageCount: Int
        }
        var fetched: [FetchedRow] = []
        let chunkSize = 500
        var offset = 0
        while offset < lookupNeedles.count {
            let chunk = Array(lookupNeedles[offset..<min(offset + chunkSize, lookupNeedles.count)])
            offset += chunkSize
            let placeholders = (1...chunk.count).map { "?\($0)" }.joined(separator: ", ")
            let robinPlaceholders = (1...chunk.count).map { "?\(chunk.count + $0)" }.joined(separator: ", ")
            let sql = """
            SELECT c.Z_PK, IFNULL(c.Z_OPT, 0), c.ZCHATUUID, IFNULL(c.ZROBINCONVERSATIONID, ''),
                   IFNULL(m.cnt, 0)
            FROM ZCHATINFOSTOREDMODEL c
            LEFT JOIN (
              SELECT ZCHATUUID, COUNT(*) AS cnt
              FROM ZCHATMESSAGESTOREDMODEL
              GROUP BY ZCHATUUID
            ) m ON m.ZCHATUUID = c.ZCHATUUID
            WHERE c.ZCHATUUID IN (\(placeholders))
               OR IFNULL(c.ZROBINCONVERSATIONID, '') IN (\(robinPlaceholders))
            """
            let statement = try prepare(sql)
            defer { sqlite3_finalize(statement) }
            for (index, needle) in chunk.enumerated() {
                sqlite.bind(needle, to: statement, at: Int32(index + 1))
                sqlite.bind(needle, to: statement, at: Int32(chunk.count + index + 1))
            }
            while true {
                let step = sqlite3_step(statement)
                if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW else {
                    throw StoreError.query(sqlite.errorMessage, code: sqlite.lastErrorCode)
                }
                fetched.append(FetchedRow(
                    pk: sqlite.columnInt64(statement, 0),
                    zOpt: sqlite.columnInt(statement, 1),
                    chatUUID: sqlite.columnText(statement, 2),
                    robinConversationID: sqlite.columnText(statement, 3),
                    messageCount: sqlite.columnInt(statement, 4)
                ))
            }
        }

        func meta(for row: FetchedRow) -> ChatStoreReader.SidebarChatMeta {
            ChatStoreReader.SidebarChatMeta(
                chatUUID: row.chatUUID,
                rowID: row.pk,
                messageCount: row.messageCount
            )
        }

        var out: [String: ChatStoreReader.SidebarChatMeta] = [:]
        for needle in needles {
            guard let row = resolveUniqueMatch(for: needle, rows: fetched, meta: {
                SidebarMatchRow(
                    pk: $0.pk,
                    zOpt: $0.zOpt,
                    chatUUID: $0.chatUUID,
                    robinConversationID: $0.robinConversationID
                )
            }) else { continue }
            out[needle] = meta(for: row)
            let chatUUID = row.chatUUID
            if !chatUUID.isEmpty, out[chatUUID] == nil,
               resolveUniqueMatch(for: chatUUID, rows: fetched, meta: {
                   SidebarMatchRow(
                       pk: $0.pk,
                       zOpt: $0.zOpt,
                       chatUUID: $0.chatUUID,
                       robinConversationID: $0.robinConversationID
                   )
               })?.chatUUID == chatUUID {
                out[chatUUID] = meta(for: row)
            }
        }
        return out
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

    private struct SidebarMatchRow {
        var pk: Int64
        var zOpt: Int
        var chatUUID: String
        var robinConversationID: String
    }

    private struct MatchedChatInfoRow {
        var pk: Int64
        var zOpt: Int
        var chatUUID: String
        var robinConversationID: String
        var updatedTime: Double
        var encryptedBytes: Data?
    }

    private func resolveUniqueMatch<T>(
        for needle: String,
        rows: [T],
        meta: (T) -> SidebarMatchRow
    ) -> T? {
        let needles = orderedLookupNeedles(needle)
        guard let primary = needles.first else { return nil }
        let needleSet = Set(needles)

        func pick(from tier: [T]) -> T? {
            let distinctUUIDs = Set(tier.map { meta($0).chatUUID }.filter { !$0.isEmpty })
            guard distinctUUIDs.count == 1 else { return nil }
            return tier.max { lhs, rhs in
                let l = meta(lhs)
                let r = meta(rhs)
                if l.zOpt != r.zOpt { return l.zOpt < r.zOpt }
                return l.pk < r.pk
            }
        }

        let tier0 = rows.filter { meta($0).chatUUID == primary }
        if let match = pick(from: tier0) { return match }

        let tier1 = rows.filter {
            let m = meta($0)
            return m.chatUUID != primary && needleSet.contains(m.chatUUID)
        }
        if let match = pick(from: tier1) { return match }

        let tier2 = rows.filter { meta($0).robinConversationID == primary }
        if let match = pick(from: tier2) { return match }

        let tier3 = rows.filter {
            let m = meta($0)
            return m.robinConversationID != primary && needleSet.contains(m.robinConversationID)
        }
        return pick(from: tier3)
    }

    private func orderedLookupNeedles(_ needle: String) -> [String] {
        var ordered: [String] = []
        var seen = Set<String>()
        func add(_ raw: String) {
            let trimmed = ChatIDNormalizer.trimmedID(raw)
            guard !trimmed.isEmpty, !seen.contains(trimmed) else { return }
            seen.insert(trimmed)
            ordered.append(trimmed)
            let normalized = ChatIDNormalizer.normalizedChatID(trimmed)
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
        guard needles.first != nil else { return nil }
        let placeholders = Array(repeating: "?", count: needles.count).joined(separator: ", ")
        let sql = """
        SELECT Z_PK, IFNULL(Z_OPT, 0), IFNULL(ZCHATUUID, ''), IFNULL(ZROBINCONVERSATIONID, ''),
               IFNULL(ZLASTUPDATEDTIME, 0), ZENCRYPTEDPROTOBYTES
        FROM ZCHATINFOSTOREDMODEL
        WHERE ZCHATUUID IN (\(placeholders)) OR ZROBINCONVERSATIONID IN (\(placeholders))
        LIMIT 32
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
        var fetched: [MatchedChatInfoRow] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else {
                throw StoreError.query(sqlite.errorMessage, code: sqlite.lastErrorCode)
            }
            fetched.append(MatchedChatInfoRow(
                pk: sqlite.columnInt64(statement, 0),
                zOpt: sqlite.columnInt(statement, 1),
                chatUUID: sqlite.columnText(statement, 2),
                robinConversationID: sqlite.columnText(statement, 3),
                updatedTime: sqlite.columnDouble(statement, 4),
                encryptedBytes: sqlite.columnBlob(statement, 5)
            ))
        }
        return resolveUniqueMatch(for: needle, rows: fetched) { row in
            SidebarMatchRow(
                pk: row.pk,
                zOpt: row.zOpt,
                chatUUID: row.chatUUID,
                robinConversationID: row.robinConversationID
            )
        }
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

    private func prepare(_ sql: String) throws -> OpaquePointer? {
        do {
            return try sqlite.prepare(sql)
        } catch let failure as SQLiteFailure {
            throw StoreError.query(failure.message, code: failure.code)
        }
    }
}