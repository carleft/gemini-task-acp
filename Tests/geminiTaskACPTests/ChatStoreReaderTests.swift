import Darwin
import Foundation
import SQLite3

final class ChatStoreReaderTests {
    private let sampleBlob = Data([0x01])

    private struct TestMessage {
        var pk: Int64
        var opt: Int = 1
        var chatUUID: String
        var isUser: Bool = false
        var messageIndex: Int
        var byteSize: Int = 0
        var messageUUID: String = ""
        var hasTaskArtifacts: Bool = false
        var encrypted: Data? = nil
        var createdTime: Double = 0
    }

    func testColumnBlob() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("blobs.store")
        try createStore(at: url.path, chats: ["c_one"], messages: [
            TestMessage(pk: 1, chatUUID: "c_one", messageIndex: 1, encrypted: Data([0xDE, 0xAD, 0xBE, 0xEF])),
            TestMessage(pk: 2, chatUUID: "c_one", messageIndex: 2, encrypted: Data()),
            TestMessage(pk: 3, chatUUID: "c_one", messageIndex: 3, encrypted: nil),
        ])

        let sqlite = try ReadOnlySQLite(path: url.path)
        let statement = try sqlite.prepare("SELECT ZENCRYPTEDPROTOBYTES FROM ZCHATMESSAGESTOREDMODEL ORDER BY Z_PK ASC")
        defer { sqlite3_finalize(statement) }

        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(sqlite.columnBlob(statement, 0), Data([0xDE, 0xAD, 0xBE, 0xEF]))
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(sqlite.columnBlob(statement, 0), Data())
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertNil(sqlite.columnBlob(statement, 0))
        XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)
    }

    func testLatestAssistantMeta() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("meta.store")
        try createStore(at: url.path, chats: ["c_one", "c_zero", "c_none"], messages: [
            TestMessage(pk: 1, chatUUID: "c_one", isUser: true, messageIndex: 3, byteSize: 30, messageUUID: "u1"),
            TestMessage(pk: 2, chatUUID: "c_one", messageIndex: 1, byteSize: 100, messageUUID: "m2"),
            TestMessage(pk: 3, opt: 2, chatUUID: "c_one", messageIndex: 2, byteSize: 300, messageUUID: "m3", hasTaskArtifacts: true),
            TestMessage(pk: 4, opt: 3, chatUUID: "c_one", messageIndex: 2, byteSize: 400, messageUUID: "m4", hasTaskArtifacts: false),
            TestMessage(pk: 5, chatUUID: "c_zero", messageIndex: 0, messageUUID: "m5"),
            TestMessage(pk: 6, chatUUID: "c_none", isUser: true, messageIndex: 0, messageUUID: "u6"),
        ])

        let reader = try ChatStoreReader(path: url.path)
        XCTAssertEqual(
            try reader.latestAssistantMeta(chatUUID: "c_one"),
            AssistantMessageMeta(
                pk: 4,
                opt: 3,
                messageIndex: 2,
                byteSize: 400,
                messageUUID: "m4",
                hasTaskArtifacts: false
            )
        )
        XCTAssertEqual(
            try reader.latestAssistantMeta(chatUUID: "c_zero"),
            AssistantMessageMeta(
                pk: 5,
                opt: 1,
                messageIndex: 0,
                byteSize: 0,
                messageUUID: "m5",
                hasTaskArtifacts: false
            )
        )
        XCTAssertNil(try reader.latestAssistantMeta(chatUUID: "c_none"))
        XCTAssertNil(try reader.latestAssistantMeta(chatUUID: "c_missing"))
    }

    func testAssistantRowsMeta() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("rows.store")
        var messages: [TestMessage] = [
            TestMessage(pk: 10, opt: 1, chatUUID: "c_multi", messageIndex: 0, byteSize: 10, messageUUID: "m10", encrypted: sampleBlob),
            TestMessage(pk: 11, opt: 2, chatUUID: "c_multi", messageIndex: 0, byteSize: 11, messageUUID: "m11", encrypted: sampleBlob),
            TestMessage(pk: 12, chatUUID: "c_multi", messageIndex: 1, byteSize: 12, messageUUID: "m12", hasTaskArtifacts: true, encrypted: sampleBlob),
            TestMessage(pk: 13, chatUUID: "c_multi", messageIndex: 1, byteSize: 13, messageUUID: "m13", encrypted: sampleBlob),
            TestMessage(pk: 14, chatUUID: "c_multi", messageIndex: 2, byteSize: 14, messageUUID: "m14", encrypted: sampleBlob),
            TestMessage(pk: 15, chatUUID: "c_multi", isUser: true, messageIndex: 3, byteSize: 15, messageUUID: "u15"),
            TestMessage(pk: 16, chatUUID: "c_multi", messageIndex: 4, byteSize: 16, messageUUID: "m16", encrypted: sampleBlob),
            TestMessage(pk: 17, chatUUID: "c_multi", messageIndex: 0, byteSize: 17, messageUUID: "m17", encrypted: sampleBlob),
            TestMessage(pk: 18, chatUUID: "c_multi", messageIndex: 5, byteSize: 18, messageUUID: "m18", encrypted: nil),
            TestMessage(pk: 20, chatUUID: "c_other", messageIndex: 5, byteSize: 20, messageUUID: "m20", encrypted: sampleBlob),
        ]
        for offset in 0..<130 {
            messages.append(TestMessage(
                pk: Int64(1000 + offset),
                chatUUID: "c_many",
                messageIndex: offset,
                byteSize: offset,
                messageUUID: "many-\(offset)",
                encrypted: sampleBlob
            ))
        }
        try createStore(at: url.path, chats: ["c_multi", "c_other", "c_many"], messages: messages)

        let reader = try ChatStoreReader(path: url.path)

        let all = try reader.assistantRowsMeta(chatUUID: "c_multi", afterIndex: nil)
        XCTAssertEqual(all.map(\.pk), [10, 11, 17, 12, 13, 14, 16])
        XCTAssertEqual(all.first?.messageIndex, 0, "afterIndex nil must include ZMESSAGEINDEX = 0")
        XCTAssertEqual(
            all.first,
            AssistantMessageMeta(
                pk: 10,
                opt: 1,
                messageIndex: 0,
                byteSize: 10,
                messageUUID: "m10",
                hasTaskArtifacts: false
            )
        )
        XCTAssertEqual(all[1].opt, 2)
        XCTAssertTrue(all.first(where: { $0.pk == 12 })?.hasTaskArtifacts == true)

        let afterZero = try reader.assistantRowsMeta(chatUUID: "c_multi", afterIndex: 0)
        XCTAssertEqual(afterZero.map(\.pk), [12, 13, 14, 16])
        XCTAssertEqual(afterZero.map(\.messageIndex), [1, 1, 2, 4])

        let excludingTie = try reader.assistantRowsMeta(chatUUID: "c_multi", afterIndex: 0, excludingPK: 13)
        XCTAssertEqual(excludingTie.map(\.pk), [17, 12, 13, 14, 16])

        let tupleCursor = try reader.assistantRowsMeta(chatUUID: "c_multi", afterIndex: 0, excludingPK: 10)
        XCTAssertTrue(tupleCursor.map(\.pk).contains(17), "same ZMESSAGEINDEX with newer PK must be included")
        XCTAssertEqual(tupleCursor.map(\.pk), [11, 17, 12, 13, 14, 16])

        let excludingBaseline = try reader.assistantRowsMeta(chatUUID: "c_multi", afterIndex: nil, excludingPK: 10)
        XCTAssertEqual(excludingBaseline.map(\.pk), [11, 17, 12, 13, 14, 16])

        let remainingTurnRows = try reader.assistantRowsMeta(chatUUID: "c_multi", afterIndex: 0, excludingPK: 12, limit: 2)
        XCTAssertEqual(remainingTurnRows.map(\.pk), [14, 16])

        XCTAssertFalse(all.map(\.pk).contains(18), "NULL/empty blobs must be filtered out")

        let other = try reader.assistantRowsMeta(chatUUID: "c_other", afterIndex: nil)
        XCTAssertEqual(other.map(\.pk), [20])

        XCTAssertEqual(try reader.assistantRowsMeta(chatUUID: "c_missing", afterIndex: nil), [])

        let cappedHigh = try reader.assistantRowsMeta(chatUUID: "c_many", afterIndex: nil, limit: 1000)
        XCTAssertEqual(cappedHigh.count, 130)
        let cappedLow = try reader.assistantRowsMeta(chatUUID: "c_many", afterIndex: nil, limit: 0)
        XCTAssertEqual(cappedLow.map(\.pk), [1129])
        let cappedOne = try reader.assistantRowsMeta(chatUUID: "c_many", afterIndex: 0, limit: 1)
        XCTAssertEqual(cappedOne.map(\.pk), [1129])
        try testManyRowsTailPreserved()
    }

    private func testManyRowsTailPreserved() throws {
        var messages: [TestMessage] = []
        for offset in 0..<40 {
            messages.append(TestMessage(
                pk: Int64(2000 + offset),
                chatUUID: "c_forty",
                messageIndex: 1,
                byteSize: offset,
                messageUUID: "f-\(offset)",
                encrypted: sampleBlob
            ))
        }
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("forty.store")
        try createStore(at: url.path, chats: ["c_forty"], messages: messages)
        let tailReader = try ChatStoreReader(path: url.path)
        let rows = try tailReader.assistantRowsMeta(chatUUID: "c_forty", afterIndex: 1, excludingPK: 2000, limit: 128)
        XCTAssertEqual(rows.last?.pk, 2039)
        XCTAssertEqual(rows.count, 39)
    }

    func testEncryptedAssistantRow() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("encrypted.store")
        try createStore(at: url.path, chats: ["c_one", "c_two", "c_none"], messages: [
            TestMessage(
                pk: 1,
                opt: 2,
                chatUUID: "c_one",
                messageIndex: 1,
                byteSize: 111,
                messageUUID: "e1",
                hasTaskArtifacts: true,
                encrypted: Data([0x01, 0x02, 0x03])
            ),
            TestMessage(pk: 2, chatUUID: "c_one", messageIndex: 2, messageUUID: "e2", encrypted: nil),
            TestMessage(pk: 3, chatUUID: "c_one", messageIndex: 3, messageUUID: "e3", encrypted: Data()),
            TestMessage(pk: 4, chatUUID: "c_one", isUser: true, messageIndex: 4, messageUUID: "u4", encrypted: Data([0xAA, 0xBB])),
            TestMessage(pk: 6, opt: 1, chatUUID: "c_one", messageIndex: 5, messageUUID: "e6", encrypted: Data([0xFF])),
            TestMessage(
                pk: 5,
                opt: 3,
                chatUUID: "c_two",
                messageIndex: 2,
                byteSize: 555,
                messageUUID: "e5",
                hasTaskArtifacts: true,
                encrypted: Data([0x0A, 0x0B, 0x0C, 0x0D])
            ),
            TestMessage(pk: 9, opt: 4, chatUUID: "c_two", messageIndex: 2, messageUUID: "e9", encrypted: Data([0xCC, 0xDD])),
            TestMessage(pk: 7, chatUUID: "c_none", messageIndex: 1, messageUUID: "e7", encrypted: nil),
            TestMessage(pk: 8, chatUUID: "c_none", messageIndex: 2, messageUUID: "e8", encrypted: Data()),
        ])

        let reader = try ChatStoreReader(path: url.path)

        XCTAssertEqual(
            try reader.encryptedAssistantRow(pk: 1),
            EncryptedAssistantRow(
                pk: 1,
                opt: 2,
                messageIndex: 1,
                byteSize: 111,
                messageUUID: "e1",
                hasTaskArtifacts: true,
                encryptedBytes: Data([0x01, 0x02, 0x03]),
                chatUUID: "c_one"
            )
        )
        XCTAssertEqual(
            try reader.encryptedAssistantRow(pk: 5),
            EncryptedAssistantRow(
                pk: 5,
                opt: 3,
                messageIndex: 2,
                byteSize: 555,
                messageUUID: "e5",
                hasTaskArtifacts: true,
                encryptedBytes: Data([0x0A, 0x0B, 0x0C, 0x0D]),
                chatUUID: "c_two"
            )
        )
        XCTAssertNil(try reader.encryptedAssistantRow(pk: 2), "NULL blob must be nil")
        XCTAssertNil(try reader.encryptedAssistantRow(pk: 3), "empty blob must be nil")
        XCTAssertNil(try reader.encryptedAssistantRow(pk: 4), "user turn must be nil")
        XCTAssertNil(try reader.encryptedAssistantRow(pk: 999))

        XCTAssertEqual(
            try reader.latestEncryptedAssistantRow(),
            EncryptedAssistantRow(
                pk: 9,
                opt: 4,
                messageIndex: 2,
                byteSize: 0,
                messageUUID: "e9",
                hasTaskArtifacts: false,
                encryptedBytes: Data([0xCC, 0xDD])
            )
        )
        XCTAssertEqual(try reader.latestEncryptedAssistantRow(chatUUID: "c_one")?.pk, 6)
        XCTAssertEqual(try reader.latestEncryptedAssistantRow(chatUUID: "c_two")?.pk, 9)
        XCTAssertEqual(
            try reader.latestEncryptedAssistantRow(chatUUID: "c_two")?.encryptedBytes,
            Data([0xCC, 0xDD])
        )
        XCTAssertNil(try reader.latestEncryptedAssistantRow(chatUUID: "c_none"))
        XCTAssertNil(try reader.latestEncryptedAssistantRow(chatUUID: "c_missing"))
        XCTAssertEqual(try reader.latestEncryptedAssistantRow(chatUUID: "")?.pk, 9)
    }

    func testStoreErrorIsTransient() {
        XCTAssertTrue(StoreError.query("busy", code: SQLITE_BUSY).isTransient)
        XCTAssertTrue(StoreError.query("locked", code: SQLITE_LOCKED).isTransient)
        XCTAssertTrue(StoreError.open("busy", code: 5 | (1 << 8)).isTransient)
        XCTAssertTrue(StoreError.query("busy extended", code: SQLITE_BUSY | (1 << 8)).isTransient)
        XCTAssertFalse(StoreError.query("error", code: SQLITE_ERROR).isTransient)
        XCTAssertFalse(StoreError.open("corrupt", code: SQLITE_CORRUPT).isTransient)
        XCTAssertFalse(StoreError.open("default").isTransient)
        XCTAssertEqual(StoreError.open("default").sqliteCode, 0)
        XCTAssertEqual(StoreError.query("busy", code: SQLITE_BUSY).sqliteCode, SQLITE_BUSY)
        XCTAssertEqual(StoreError.query("busy", code: SQLITE_BUSY).description, "busy")
        XCTAssertEqual(StoreError.open("open failed", code: SQLITE_CANTOPEN).description, "open failed")
    }

    func testPersistentChatStoreReopensAfterInodeChange() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let storePath = dir.appendingPathComponent("ChatInfo2.store").path
        try createStore(at: storePath, chats: ["c_old"], messages: [
            TestMessage(pk: 1, chatUUID: "c_old", messageIndex: 1, byteSize: 10, messageUUID: "old", encrypted: Data([0x01])),
        ])

        let store = PersistentChatStore(pathProvider: { storePath }, pathRefreshInterval: 15)
        let firstGeneration = store.generation
        let firstChat: String? = try store.withReader { try $0.latestChatUUID() ?? "" }
        XCTAssertEqual(firstChat, "c_old")
        let firstCount: Int? = try store.withReader { try $0.messageCount(chatUUID: "c_old") }
        XCTAssertEqual(firstCount, 1)

        let replacementPath = dir.appendingPathComponent("ChatInfo2.store.replacement").path
        try createStore(at: replacementPath, chats: ["c_new"], messages: [
            TestMessage(pk: 1, chatUUID: "c_new", messageIndex: 1, byteSize: 20, messageUUID: "new", encrypted: Data([0x02])),
        ])
        XCTAssertEqual(rename(replacementPath, storePath), 0)
        try? FileManager.default.removeItem(atPath: storePath + "-shm")
        try? FileManager.default.removeItem(atPath: storePath + "-wal")
        // A recreated WAL-mode store brings its own `-wal` sidecar; carry it over so the
        // read-only open sees a valid (empty) WAL instead of SQLITE_CANTOPEN.
        XCTAssertTrue(FileManager.default.fileExists(atPath: replacementPath + "-wal"))
        XCTAssertEqual(rename(replacementPath + "-wal", storePath + "-wal"), 0)
        try? FileManager.default.removeItem(atPath: replacementPath + "-shm")

        let secondChat: String? = try store.withReader { try $0.latestChatUUID() ?? "" }
        XCTAssertEqual(secondChat, "c_new")
        XCTAssertGreaterThan(store.generation, firstGeneration)
        let newCount: Int? = try store.withReader { try $0.messageCount(chatUUID: "c_new") }
        XCTAssertEqual(newCount, 1)
        let oldCount: Int? = try store.withReader { try $0.messageCount(chatUUID: "c_old") }
        XCTAssertEqual(oldCount, 0)
    }

    func testLatestActiveAssistantChatUUID() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("active.store")
        try createStore(at: url.path, chats: ["c_active", "c_new_empty"], messages: [
            TestMessage(
                pk: 1,
                chatUUID: "c_active",
                messageIndex: 0,
                byteSize: 10,
                messageUUID: "a1",
                encrypted: Data([0x01, 0x02]),
                createdTime: 1_000
            ),
            TestMessage(
                pk: 2,
                chatUUID: "c_new_empty",
                isUser: true,
                messageIndex: 0,
                messageUUID: "u2",
                createdTime: 3_000
            ),
            TestMessage(
                pk: 3,
                chatUUID: "c_new_empty",
                messageIndex: 0,
                byteSize: 0,
                messageUUID: "e3",
                encrypted: Data(),
                createdTime: 4_000
            ),
            TestMessage(
                pk: 4,
                chatUUID: "c_new_empty",
                messageIndex: 1,
                messageUUID: "e4",
                encrypted: nil,
                createdTime: 5_000
            ),
        ])

        let reader = try ChatStoreReader(path: url.path)
        XCTAssertEqual(try reader.latestChatUUID(), "c_new_empty")
        XCTAssertEqual(try reader.latestActiveAssistantChatUUID(), "c_active")
    }

    func runAll() throws {
        try testColumnBlob()
        try testLatestActiveAssistantChatUUID()
        try testLatestAssistantMeta()
        try testAssistantRowsMeta()
        try testEncryptedAssistantRow()
        testStoreErrorIsTransient()
        try testPersistentChatStoreReopensAfterInodeChange()
        try testPersistentChatStoreExpectedPathMismatchFailsClosed()
        try testPersistentChatStoreDefaultRefreshesPathEachAccess()
        try testPersistentChatStoreAmbiguousStoreSingleUnlock()
        try testPersistentChatStoreExpectedPathMismatchPreservesCachedReader()
    }

    func testPersistentChatStoreAmbiguousStoreSingleUnlock() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("ambiguous.store").path
        try createStore(at: path, chats: ["c_a"], messages: [
            TestMessage(pk: 1, chatUUID: "c_a", messageIndex: 0, messageUUID: "m1"),
        ])
        let ambiguous = PersistentChatStore(locationProvider: {
            StoreLocation(alias: nil, aliasSource: StoreLocation.ambiguousSource, path: path)
        }, pathRefreshInterval: 0)
        do {
            _ = try ambiguous.withReader { _ in }
            XCTFail("expected ambiguousStore")
        } catch StoreError.ambiguousStore {
        } catch {
            XCTFail("expected ambiguousStore, got \(error)")
        }
        let resolved = PersistentChatStore(locationProvider: {
            StoreLocation(alias: "user1", aliasSource: "test", path: path)
        }, pathRefreshInterval: 0)
        XCTAssertEqual(try resolved.withReader { try $0.latestChatUUID() }, "c_a")
    }

    func testPersistentChatStoreExpectedPathMismatchPreservesCachedReader() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let pathA = dir.appendingPathComponent("a.store").path
        let pathB = dir.appendingPathComponent("b.store").path
        try createStore(at: pathA, chats: ["c_a"], messages: [
            TestMessage(pk: 1, chatUUID: "c_a", messageIndex: 0, messageUUID: "m_a"),
        ])
        try createStore(at: pathB, chats: ["c_b"], messages: [
            TestMessage(pk: 1, chatUUID: "c_b", messageIndex: 0, messageUUID: "m_b"),
        ])
        var current = pathA
        let store = PersistentChatStore(locationProvider: {
            StoreLocation(alias: "user1", aliasSource: "test", path: current)
        }, pathRefreshInterval: 0)
        _ = try store.withReader { _ in }
        current = pathB
        do {
            _ = try store.withReader(expectedPath: pathA) { _ in }
            XCTFail("expected storeChanged")
        } catch StoreError.storeChanged {
        }
        current = pathA
        XCTAssertEqual(try store.withReader(expectedPath: pathA) { try $0.latestChatUUID() }, "c_a")
    }

    func testPersistentChatStoreExpectedPathMismatchFailsClosed() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let pathA = dir.appendingPathComponent("a.store").path
        let pathB = dir.appendingPathComponent("b.store").path
        try createStore(at: pathA, chats: ["c_a"], messages: [])
        try createStore(at: pathB, chats: ["c_b"], messages: [])
        var current = pathA
        let store = PersistentChatStore(pathProvider: { current }, pathRefreshInterval: 0)
        _ = try store.withReader { _ in }
        current = pathB
        do {
            _ = try store.withReader(expectedPath: pathA) { _ in }
            XCTFail("expected storeChanged")
        } catch StoreError.storeChanged {
        } catch {
            XCTFail("expected storeChanged, got \(error)")
        }
    }

    func testPersistentChatStoreDefaultRefreshesPathEachAccess() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let pathA = dir.appendingPathComponent("ChatInfo2.store").path
        let pathB = dir.appendingPathComponent("other.store").path
        try createStore(at: pathA, chats: ["c_a"], messages: [
            TestMessage(pk: 1, chatUUID: "c_a", messageIndex: 0, messageUUID: "m1"),
        ])
        try createStore(at: pathB, chats: ["c_b"], messages: [
            TestMessage(pk: 1, chatUUID: "c_b", messageIndex: 0, messageUUID: "m2"),
        ])
        var current = pathA
        let store = PersistentChatStore(pathProvider: { current })
        XCTAssertEqual(try store.withReader { try $0.latestChatUUID() }, "c_a")
        current = pathB
        XCTAssertEqual(try store.withReader { try $0.latestChatUUID() }, "c_b")
    }

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gemini-task-acp-chatstore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func createStore(at path: String, chats: [String], messages: [TestMessage]) throws {
        var db: OpaquePointer?
        let openCode = sqlite3_open(path, &db)
        guard openCode == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            throw fixtureError("sqlite3_open failed (\(openCode)) for \(path)")
        }
        defer { sqlite3_close(db) }

        try exec(db, "PRAGMA journal_mode=WAL;")
        try exec(db, """
        CREATE TABLE ZCHATINFOSTOREDMODEL (
          ZCHATUUID TEXT,
          ZROBINCONVERSATIONID TEXT,
          ZENCRYPTEDPROTOBYTES BLOB
        );
        CREATE TABLE ZCHATMESSAGESTOREDMODEL (
          Z_PK INTEGER PRIMARY KEY,
          Z_OPT INTEGER,
          ZCHATUUID TEXT,
          ZISUSERTURN INTEGER,
          ZMESSAGEINDEX INTEGER,
          ZBYTESIZE INTEGER,
          ZMESSAGEUUID TEXT,
          ZHASTASKARTIFACTS INTEGER,
          ZCREATEDTIME REAL,
          ZENCRYPTEDPROTOBYTES BLOB
        );
        """)
        for chat in chats {
            try exec(db, "INSERT INTO ZCHATINFOSTOREDMODEL (ZCHATUUID, ZROBINCONVERSATIONID) VALUES ('\(chat)', '');")
        }
        for message in messages {
            try exec(db, insertSQL(message))
        }
    }

    private func exec(_ db: OpaquePointer, _ sql: String) throws {
        let code = sqlite3_exec(db, sql, nil, nil, nil)
        guard code == SQLITE_OK else {
            throw fixtureError("sqlite3_exec failed (\(code)): \(String(cString: sqlite3_errmsg(db)))")
        }
    }

    private func insertSQL(_ message: TestMessage) -> String {
        let blob = message.encrypted.map(hexLiteral) ?? "NULL"
        return """
        INSERT INTO ZCHATMESSAGESTOREDMODEL
          (Z_PK, Z_OPT, ZCHATUUID, ZISUSERTURN, ZMESSAGEINDEX, ZBYTESIZE, ZMESSAGEUUID, ZHASTASKARTIFACTS, ZCREATEDTIME, ZENCRYPTEDPROTOBYTES)
        VALUES (\(message.pk), \(message.opt), '\(message.chatUUID)', \(message.isUser ? 1 : 0), \(message.messageIndex), \(message.byteSize), '\(message.messageUUID)', \(message.hasTaskArtifacts ? 1 : 0), \(message.createdTime), \(blob));
        """
    }

    private func hexLiteral(_ data: Data) -> String {
        "X'" + data.map { String(format: "%02X", $0) }.joined() + "'"
    }

    private func fixtureError(_ message: String) -> NSError {
        NSError(domain: "ChatStoreReaderTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
