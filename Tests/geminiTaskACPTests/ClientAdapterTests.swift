import Foundation
import SQLite3

final class ClientAdapterTests {
    func runAll() throws {
        try testSessionStoreRoundTrip()
        testStateDirPrefersNewPrefix()
        try testReadOnlySQLiteBasics()
        try testSQLiteFileWatcherImmediateAndDebounced()
        try testSQLiteFileWatcherMissingFileAndRearm()
        try testGenericClientRenamesWithoutWatchingT3()
        try testSessionRecordDecodesLegacyThreadID()
        try testExplicitNonT3ClientStaysGenericWhenPromptQuotesT3()
        try testT3SweepSkipsHistoricalSessionWithoutThreadID()
        try testResumeDoesNotStampEnvThreadOntoHistoricalSession()
        testAdaptersMakeTurnPresenters()
    }

    func testAdaptersMakeTurnPresenters() {
        let generic = GenericClientAdapter().makeTurnPresenter(turnTag: "t1-abcd1234")
        XCTAssertEqual(generic.clientID, "generic")
        let t3 = T3CodeClientAdapter().makeTurnPresenter(turnTag: "t1-abcd1234")
        XCTAssertEqual(t3.clientID, "t3")
        let presented = t3.present([
            .activityStatus(lines: ["  Confirming identity  "], goalStatus: .running)
        ], obsSeq: 1)
        XCTAssertEqual(presented.events.count, 1)
        if case .thought(let text, let messageId, let source, let cumulativeLen) = presented.events[0] {
            XCTAssertEqual(text, "Status: Confirming identity")
            XCTAssertEqual(messageId, "thought-t1-abcd1234-1")
            XCTAssertEqual(source, .f31)
            XCTAssertEqual(cumulativeLen, text.count)
        } else {
            XCTAssertTrue(false, "expected f31 thought presentation")
        }
    }

    func testSessionStoreRoundTrip() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-state-\(UUID().uuidString)")
        let store = SessionStore(directory: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let record = SessionRecord(
            sessionId: "sess_1",
            chatUUID: "c_1",
            cwd: "/tmp/proj",
            mountDir: "/tmp",
            model: "flash",
            title: "probe",
            createdAt: 10,
            updatedAt: 11,
            turnCount: 2
        )
        store.upsert(record)
        let reloaded = SessionStore(directory: directory)
        XCTAssertEqual(reloaded.get("sess_1"), record)
        XCTAssertEqual(reloaded.all().count, 1)
        var renamed = record
        renamed.renamed = true
        renamed.title = "[T3] kept"
        store.upsert(renamed)
        renamed.turnCount = 3
        renamed.title = "wiped"
        store.upsert(renamed)
        let kept = store.get("sess_1")
        XCTAssertEqual(kept?.title, "[T3] kept" as String?)
        XCTAssertEqual(kept?.turnCount, 3 as Int?)
        XCTAssertEqual(kept?.renamed, true as Bool?)
        let legacy = directory.appendingPathComponent("sessions.json")
        let old = """
        [{"sessionId":"sess_old","chatUUID":"c_old","cwd":"/tmp","model":"flash","title":"old","createdAt":1,"updatedAt":2,"turnCount":1}]
        """
        try old.write(to: legacy, atomically: true, encoding: .utf8)
        let legacyStore = SessionStore(directory: directory)
        XCTAssertEqual(legacyStore.get("sess_old")?.renamed, false as Bool?)
        XCTAssertEqual(legacyStore.get("sess_old")?.title, "old" as String?)
        XCTAssertEqual(legacyStore.get("sess_old")?.lastSyncedTitle, "" as String?)
        XCTAssertEqual(legacyStore.get("sess_old")?.t3ThreadID, "" as String?)
        XCTAssertEqual(legacyStore.get("sess_old")?.titleSeed, "" as String?)
        XCTAssertEqual(legacyStore.get("sess_old")?.titlePrefix, "" as String?)
        XCTAssertNil(legacyStore.get("sess_old")?.mountDir)
        store.mutate("sess_1") { record in
            record.title = "[T3] 查询当前模型身份"
            record.lastSyncedTitle = "[T3] 查询当前模型身份"
            record.renamed = true
        }
        var second = store.get("sess_1")!
        second.turnCount = 2
        second.title = "wiped"
        second.lastSyncedTitle = ""
        store.upsert(second)
        XCTAssertEqual(store.get("sess_1")?.lastSyncedTitle, "[T3] 查询当前模型身份" as String?)
        XCTAssertEqual(store.get("sess_1")?.title, "[T3] 查询当前模型身份" as String?)
        store.mutate("sess_1") { record in
            record.title = "[T3] 用户改名"
            record.lastSyncedTitle = "[T3] 用户改名"
        }
        var third = store.get("sess_1")!
        third.turnCount = 3
        third.title = "wiped again"
        third.lastSyncedTitle = "[T3] 查询当前模型身份"
        store.upsert(third)
        XCTAssertEqual(store.get("sess_1")?.turnCount, 3 as Int?)
        XCTAssertEqual(store.get("sess_1")?.lastSyncedTitle, "[T3] 用户改名" as String?)
        XCTAssertEqual(store.get("sess_1")?.title, "[T3] 用户改名" as String?)
        store.mutate("sess_1") { record in
            record.titlePrefix = "[T3] "
        }
        let keptPrefix = SessionStore(directory: directory)
        XCTAssertEqual(keptPrefix.get("sess_1")?.titlePrefix, "[T3] " as String?)
        var cleared = keptPrefix.get("sess_1")!
        cleared.turnCount = 4
        cleared.titlePrefix = ""
        keptPrefix.upsert(cleared)
        XCTAssertEqual(keptPrefix.get("sess_1")?.turnCount, 4 as Int?)
        XCTAssertEqual(keptPrefix.get("sess_1")?.titlePrefix, "[T3] " as String?)
    }

    func testStateDirPrefersNewPrefix() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemini-task-acp-state-\(UUID().uuidString)")
        let preferred = root.appendingPathComponent("new")
        let legacy = root.appendingPathComponent("old")
        let preferredStore = SessionStore(environment: [
            "GEMINI_TASK_ACP_STATE_DIR": preferred.path,
            "GEMDEX_STATE_DIR": legacy.path,
        ])
        XCTAssertEqual(preferredStore.directory.standardizedFileURL.path, preferred.standardizedFileURL.path)
        let legacyStore = SessionStore(environment: ["GEMDEX_STATE_DIR": legacy.path])
        XCTAssertEqual(legacyStore.directory.standardizedFileURL.path, legacy.standardizedFileURL.path)
    }

    func testReadOnlySQLiteBasics() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ro-sqlite-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("store?odd#name.sqlite")
        var writer: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &writer), SQLITE_OK)
        let sql = """
        CREATE TABLE items (name TEXT, count INTEGER);
        INSERT INTO items VALUES ('alpha', 42);
        """
        XCTAssertEqual(sqlite3_exec(writer, sql, nil, nil, nil), SQLITE_OK)
        sqlite3_close(writer)

        let uri = ReadOnlySQLite.uri(for: url.path)
        XCTAssertTrue(uri.hasPrefix("file://"))
        XCTAssertTrue(uri.hasSuffix("?mode=ro"))
        XCTAssertTrue(uri.contains("%3F") || uri.contains("%3f"), uri)
        XCTAssertTrue(uri.contains("%23"), uri)

        let sqlite = try ReadOnlySQLite(path: url.path)
        XCTAssertEqual(sqlite.path, url.path)
        let statement = try sqlite.prepare("SELECT name, count FROM items WHERE count > ?1 AND name = ?2")
        defer { sqlite3_finalize(statement) }
        sqlite.bindInt(40, to: statement, at: 1)
        sqlite.bind("alpha", to: statement, at: 2)
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(sqlite.columnText(statement, 0), "alpha")
        XCTAssertEqual(sqlite.columnInt(statement, 1), 42)
        XCTAssertEqual(sqlite.columnInt64(statement, 1), 42)
        XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)

        let exact = try sqlite.prepare("SELECT count FROM items WHERE count = ?1")
        defer { sqlite3_finalize(exact) }
        sqlite.bindInt64(42, to: exact, at: 1)
        XCTAssertEqual(sqlite3_step(exact), SQLITE_ROW)
        XCTAssertEqual(sqlite.columnInt64(exact, 0), 42)

        var rejectedWrite = false
        do {
            try sqlite.exec("CREATE TABLE write_probe (id INTEGER);")
        } catch let failure as SQLiteFailure {
            rejectedWrite = true
            XCTAssertFalse(failure.isTransient)
        }
        XCTAssertTrue(rejectedWrite)

        XCTAssertTrue(ReadOnlySQLite.isTransient(SQLITE_BUSY))
        XCTAssertTrue(ReadOnlySQLite.isTransient(SQLITE_LOCKED))
        XCTAssertTrue(ReadOnlySQLite.isTransient(SQLITE_BUSY | Int32(1 << 8)))
        XCTAssertFalse(ReadOnlySQLite.isTransient(SQLITE_ERROR))
        XCTAssertFalse(ReadOnlySQLite.isTransient(SQLITE_READONLY))

        let missing = dir.appendingPathComponent("missing.sqlite")
        var missingThrew = false
        do {
            _ = try ReadOnlySQLite(path: missing.path)
        } catch {
            missingThrew = true
        }
        XCTAssertTrue(missingThrew)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
    }

    func testSQLiteFileWatcherImmediateAndDebounced() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sqlite-watch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("state.sqlite")
        let walURL = URL(fileURLWithPath: dbURL.path + "-wal")
        FileManager.default.createFile(atPath: dbURL.path, contents: Data())
        FileManager.default.createFile(atPath: walURL.path, contents: Data())

        let immediate = SQLiteFileWatcher(label: "test.sqlite.immediate", debounceDelay: 0)
        defer { immediate.stop() }
        let immediateHit = DispatchSemaphore(value: 0)
        immediate.watch(databasePath: dbURL.path) {
            immediateHit.signal()
        }
        usleep(60_000)
        let started = CFAbsoluteTimeGetCurrent()
        let walHandle = try FileHandle(forWritingTo: walURL)
        walHandle.seekToEndOfFile()
        walHandle.write(Data("one".utf8))
        try walHandle.close()
        XCTAssertEqual(immediateHit.wait(timeout: .now() + 1.5), .success)
        XCTAssertTrue(CFAbsoluteTimeGetCurrent() - started < 0.8)

        let debounced = SQLiteFileWatcher(label: "test.sqlite.debounced", debounceDelay: 0.15)
        defer { debounced.stop() }
        let lock = NSLock()
        var hits = 0
        let debouncedHit = DispatchSemaphore(value: 0)
        debounced.watch(databasePath: dbURL.path) {
            lock.lock()
            hits += 1
            lock.unlock()
            debouncedHit.signal()
        }
        usleep(60_000)
        let burst = try FileHandle(forWritingTo: walURL)
        burst.seekToEndOfFile()
        for _ in 0..<5 {
            burst.write(Data("burst".utf8))
        }
        try burst.close()
        XCTAssertEqual(debouncedHit.wait(timeout: .now() + 2.0), .success)
        Thread.sleep(forTimeInterval: 0.45)
        lock.lock()
        let totalHits = hits
        lock.unlock()
        XCTAssertEqual(totalHits, 1)
    }

    func testSQLiteFileWatcherMissingFileAndRearm() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sqlite-watch-missing-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("state.sqlite")

        let watcher = SQLiteFileWatcher(label: "test.sqlite.missing", debounceDelay: 0.05)
        defer { watcher.stop() }
        let lock = NSLock()
        var hits = 0
        watcher.watch(databasePath: dbURL.path) {
            lock.lock()
            hits += 1
            lock.unlock()
        }
        func hitCount() -> Int {
            lock.lock()
            defer { lock.unlock() }
            return hits
        }
        func waitForHits(_ target: Int) -> Bool {
            let deadline = Date().addingTimeInterval(3.0)
            while Date() < deadline {
                if hitCount() >= target { return true }
                usleep(20_000)
            }
            return hitCount() >= target
        }
        usleep(100_000)

        FileManager.default.createFile(atPath: dbURL.path, contents: Data())
        XCTAssertTrue(waitForHits(1), "missing database creation did not wake the watcher")

        let handle = try FileHandle(forWritingTo: dbURL)
        handle.seekToEndOfFile()
        handle.write(Data("row".utf8))
        try handle.close()
        XCTAssertTrue(waitForHits(2), "database update after creation did not wake the watcher")

        let beforeDelete = hitCount()
        try FileManager.default.removeItem(at: dbURL)
        Thread.sleep(forTimeInterval: 0.15)
        FileManager.default.createFile(atPath: dbURL.path, contents: Data("new".utf8))
        XCTAssertTrue(waitForHits(beforeDelete + 1), "recreated database did not rearm the watcher")
    }

    func testGenericClientRenamesWithoutWatchingT3() throws {
        XCTAssertEqual(
            ClientAdapterRegistry.select(clientTitle: "Zed", clientName: "zed", environment: [:]).id,
            "generic"
        )
        XCTAssertNil(GenericClientAdapter().makeExternalTitleSource(environment: [:], homeDirectory: "/tmp"))
        XCTAssertEqual(
            ClientAdapterRegistry.select(
                clientTitle: "",
                clientName: "",
                environment: ["T3CODE_THREAD_ID": "thread-env"]
            ).id,
            "t3"
        )
        XCTAssertEqual(
            ClientAdapterRegistry.select(
                clientTitle: "T3 Code",
                clientName: "t3",
                environment: ["GEMINI_TASK_ACP_CLIENT_ADAPTER": "generic"]
            ).id,
            "generic"
        )
        XCTAssertEqual(
            ClientAdapterRegistry.select(
                clientTitle: "Zed",
                clientName: "zed",
                environment: ["GEMINI_TASK_ACP_CLIENT_ADAPTER": "t3"]
            ).id,
            "t3"
        )
        let generic = GenericClientAdapter()
        let t3 = T3CodeClientAdapter()
        XCTAssertFalse(generic.isPromptEnvelope("<user_request>hi</user_request>"))
        XCTAssertTrue(generic.isPromptEnvelope("[Working Directory: /tmp]\n\nhi"))
        XCTAssertTrue(t3.isPromptEnvelope("<t3_code_instructions>mode</t3_code_instructions>"))
        XCTAssertEqual(
            generic.resolveTitlePrefix(
                environment: [:],
                clientTitle: "",
                clientName: "",
                prompt: "You are running in T3 Code."
            ),
            .text("[ACP] ")
        )
        XCTAssertEqual(
            generic.resolveTitlePrefix(environment: [:], clientTitle: "Zed", clientName: "zed", prompt: "hi"),
            .text("[Zed] ")
        )
        XCTAssertEqual(
            t3.resolveTitlePrefix(
                environment: [:],
                clientTitle: "",
                clientName: "",
                prompt: "You are running in T3 Code."
            ),
            .text("[T3] ")
        )
        XCTAssertEqual(t3.extractPromptSummary("<user_request>只取标签</user_request>", limit: 24), "只取标签")
        XCTAssertEqual(
            generic.extractPromptSummary("<user_request>只取标签</user_request>", limit: 24),
            TitlePrefix.promptSnippet("<user_request>只取标签</user_request>", limit: 24)
        )

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("generic-client-\(UUID().uuidString)")
        let authorized = root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: authorized, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plist = root.appendingPathComponent("Gemini.plist")
        let dict: NSDictionary = ["test_connected_folders": [authorized.path]]
        XCTAssertTrue(dict.write(toFile: plist.path, atomically: true))
        let dbURL = root.appendingPathComponent("statev2.sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        sqlite3_exec(
            db,
            """
            CREATE TABLE orchestration_v2_projection_threads (thread_id TEXT PRIMARY KEY, title TEXT NOT NULL);
            INSERT INTO orchestration_v2_projection_threads (thread_id, title) VALUES ('thread-proof', 'FROM-SQLITE');
            """,
            nil,
            nil,
            nil
        )
        sqlite3_close(db)

        withEnvironment(
            [
                "GEMINI_TASK_ACP_PLIST": plist.path,
                "GEMINI_TASK_ACP_USER_ALIAS": "user9",
                "GEMINI_TASK_ACP_PREWARM": "0",
                "GEMINI_TASK_ACP_CLIENT_ADAPTER": "generic",
                "T3CODE_THREAD_ID": "thread-proof",
                "GEMINI_TASK_ACP_T3_STATE_DB": dbURL.path,
            ],
            clearing: [
                "T3CODE_HOME",
                "GEMINI_TASK_ACP_TITLE_PREFIX",
                "GEMINI_TASK_ACP_ALLOW_FOLDERLESS",
                "GEMINI_TASK_ACP_SCRATCH_DIRS",
            ]
        ) {
            let driver = MockAgentDriver()
            let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
            let transport = RecordingTransport()
            let server = AcpSessionServer(driver: driver, sessions: store, mock: false, transport: transport)
            server.handle([
                "jsonrpc": "2.0",
                "id": 1,
                "method": "initialize",
                "params": ["protocolVersion": 1, "clientInfo": ["name": "zed", "title": "Zed"]],
            ])
            server.handle([
                "jsonrpc": "2.0",
                "id": 2,
                "method": "session/new",
                "params": ["cwd": authorized.path, "mcpServers": []],
            ])
            let sessionId = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
            XCTAssertFalse(sessionId.isEmpty)
            XCTAssertEqual(store.get(sessionId)?.t3ThreadID, "")

            server.handle([
                "jsonrpc": "2.0",
                "id": 3,
                "method": "session/prompt",
                "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "hello zed"]]],
            ])
            let finished = transport.waitForResponse(id: 3, timeout: 3)
            XCTAssertEqual((finished?["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")
            let promptDeadline = Date().addingTimeInterval(3)
            while Date() < promptDeadline && store.get(sessionId)?.lastSyncedTitle != "[Zed] hello zed" {
                usleep(20_000)
            }
            XCTAssertEqual(store.get(sessionId)?.lastSyncedTitle, "[Zed] hello zed")
            XCTAssertFalse((store.get(sessionId)?.lastSyncedTitle ?? "").contains("FROM-SQLITE"))

            server.handle([
                "jsonrpc": "2.0",
                "id": 4,
                "method": "session/set_title",
                "params": ["sessionId": sessionId, "title": "手动标题"],
            ])
            XCTAssertEqual(
                (transport.response(id: 4)?["result"] as? [String: Any])?["title"] as? String,
                "[Zed] 手动标题"
            )
            let renameDeadline = Date().addingTimeInterval(3)
            while Date() < renameDeadline && store.get(sessionId)?.lastSyncedTitle != "[Zed] 手动标题" {
                usleep(20_000)
            }
            XCTAssertEqual(store.get(sessionId)?.lastSyncedTitle, "[Zed] 手动标题")
            var handle: OpaquePointer?
            sqlite3_open(dbURL.path, &handle)
            sqlite3_exec(
                handle,
                "UPDATE orchestration_v2_projection_threads SET title = 'AFTER-WATCH' WHERE thread_id = 'thread-proof';",
                nil,
                nil,
                nil
            )
            sqlite3_close(handle)
            Thread.sleep(forTimeInterval: 0.6)
            XCTAssertEqual(store.get(sessionId)?.lastSyncedTitle, "[Zed] 手动标题")
        }
    }

    func testSessionRecordDecodesLegacyThreadID() throws {
        let json = """
        {"sessionId":"sess_legacy","chatUUID":"c","cwd":"/tmp/proj","model":"flash","title":"old","createdAt":1,"updatedAt":2,"turnCount":1,"t3ThreadID":"thread-legacy"}
        """
        let decoded = try JSONDecoder().decode(SessionRecord.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.t3ThreadID, "thread-legacy")
        XCTAssertEqual(decoded.clientMetadata["t3ThreadID"], "thread-legacy")
        let encoded = try JSONEncoder().encode(decoded)
        let again = try JSONDecoder().decode(SessionRecord.self, from: encoded)
        XCTAssertEqual(again, decoded)
        XCTAssertEqual(again.t3ThreadID, "thread-legacy")
        XCTAssertEqual(again.clientMetadata["t3ThreadID"], "thread-legacy")
        let payload = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        XCTAssertEqual(payload?["t3ThreadID"] as? String, "thread-legacy")
    }

    func testExplicitNonT3ClientStaysGenericWhenPromptQuotesT3() throws {
        XCTAssertEqual(
            ClientAdapterRegistry.select(clientTitle: "chat3", clientName: "git3", environment: ["T3CODE_THREAD_ID": "thread-env"]).id,
            "generic"
        )
        XCTAssertEqual(
            ClientAdapterRegistry.select(clientTitle: "chat3code", clientName: "git3-code", environment: [:]).id,
            "generic"
        )
        XCTAssertEqual(
            ClientAdapterRegistry.select(clientTitle: "", clientName: "t3-code", environment: [:]).id,
            "t3"
        )
        XCTAssertEqual(
            ClientAdapterRegistry.select(clientTitle: "Zed", clientName: "zed", environment: ["T3CODE_THREAD_ID": "thread-env", "T3CODE_HOME": "/tmp/t3"]).id,
            "generic"
        )
        XCTAssertNil(ClientAdapterRegistry.upgradeIfNeeded(
            currentID: "generic",
            environment: ["T3CODE_THREAD_ID": "thread-env"],
            params: ["threadId": "thread-env"],
            prompt: "You are running in T3 Code.\n<t3_code_instructions>stay</t3_code_instructions>",
            overrideLocked: false,
            clientTitle: "Zed",
            clientName: "zed"
        ))
        XCTAssertEqual(
            ClientAdapterRegistry.upgradeIfNeeded(
                currentID: "generic",
                environment: [:],
                params: [:],
                prompt: "<t3_code_instructions>hi</t3_code_instructions>",
                overrideLocked: false,
                clientTitle: "",
                clientName: "acp"
            )?.id,
            "t3"
        )
        XCTAssertEqual(
            TitlePrefix.resolve(environment: [:], clientTitle: "", clientName: "chat3", prompt: "hi"),
            .text("[chat3] ")
        )

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("zed-pin-\(UUID().uuidString)")
        let authorized = root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: authorized, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plist = root.appendingPathComponent("Gemini.plist")
        XCTAssertTrue((["test_connected_folders": [authorized.path]] as NSDictionary).write(toFile: plist.path, atomically: true))
        let dbURL = root.appendingPathComponent("statev2.sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        sqlite3_exec(
            db,
            """
            CREATE TABLE orchestration_v2_projection_threads (thread_id TEXT PRIMARY KEY, title TEXT NOT NULL);
            INSERT INTO orchestration_v2_projection_threads (thread_id, title) VALUES ('thread-zed', 'FROM-SQLITE');
            """,
            nil, nil, nil
        )
        sqlite3_close(db)
        withEnvironment(
            [
                "GEMINI_TASK_ACP_PLIST": plist.path,
                "GEMINI_TASK_ACP_USER_ALIAS": "user9",
                "GEMINI_TASK_ACP_PREWARM": "0",
                "T3CODE_THREAD_ID": "thread-zed",
                "GEMINI_TASK_ACP_T3_STATE_DB": dbURL.path,
            ],
            clearing: ["T3CODE_HOME", "GEMINI_TASK_ACP_TITLE_PREFIX", "GEMINI_TASK_ACP_CLIENT_ADAPTER"]
        ) {
            let driver = MockAgentDriver()
            let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
            let transport = RecordingTransport()
            let server = AcpSessionServer(driver: driver, sessions: store, mock: false, transport: transport)
            server.handle([
                "jsonrpc": "2.0", "id": 1, "method": "initialize",
                "params": ["protocolVersion": 1, "clientInfo": ["name": "zed", "title": "Zed"]],
            ])
            server.handle([
                "jsonrpc": "2.0", "id": 2, "method": "session/new",
                "params": ["cwd": authorized.path, "threadId": "thread-zed", "mcpServers": []],
            ])
            let sessionId = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
            XCTAssertFalse(sessionId.isEmpty)
            XCTAssertEqual(store.get(sessionId)?.t3ThreadID, "")
            let prompt = "hello zed\nYou are running in T3 Code.\n<t3_code_instructions>mode</t3_code_instructions>"
            server.handle([
                "jsonrpc": "2.0", "id": 3, "method": "session/prompt",
                "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": prompt]]],
            ])
            let finished = transport.waitForResponse(id: 3, timeout: 3)
            XCTAssertEqual((finished?["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline && (store.get(sessionId)?.lastSyncedTitle ?? "").isEmpty {
                usleep(20_000)
            }
            let title = store.get(sessionId)?.lastSyncedTitle ?? ""
            XCTAssertTrue(title.hasPrefix("[Zed] "))
            XCTAssertFalse(title.contains("FROM-SQLITE"))
            XCTAssertFalse(title.hasPrefix("[T3]"))
            XCTAssertEqual(store.get(sessionId)?.t3ThreadID, "")
        }
    }

    func testT3SweepSkipsHistoricalSessionWithoutThreadID() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("zed-history-\(UUID().uuidString)")
        let t3Home = root.appendingPathComponent("t3home")
        let scratch = t3Home.appendingPathComponent("scratch/job")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let dbURL = t3Home.appendingPathComponent("userdata/statev2.sqlite")
        try FileManager.default.createDirectory(at: dbURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let plist = root.appendingPathComponent("empty.plist")
        XCTAssertTrue(NSDictionary().write(toFile: plist.path, atomically: true))
        func writeTitle(_ title: String) {
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
            defer { sqlite3_close(db) }
            let sql = """
            CREATE TABLE IF NOT EXISTS orchestration_v2_projection_threads (thread_id TEXT PRIMARY KEY, title TEXT NOT NULL);
            INSERT INTO orchestration_v2_projection_threads (thread_id, title)
            VALUES ('thread-live', '\(title)')
            ON CONFLICT(thread_id) DO UPDATE SET title = excluded.title;
            """
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        }
        writeTitle("LIVE-TITLE")
        withEnvironment([
            "T3CODE_HOME": t3Home.path,
            "T3CODE_THREAD_ID": "thread-live",
            "GEMINI_TASK_ACP_PLIST": plist.path,
            "GEMINI_TASK_ACP_USER_ALIAS": "user9",
            "GEMINI_TASK_ACP_TITLE_PREFIX": "[T3] ",
            "GEMINI_TASK_ACP_PREWARM": "0",
        ], clearing: ["GEMINI_TASK_ACP_T3_STATE_DB", "GEMINI_TASK_ACP_CLIENT_ADAPTER"]) {
            let driver = MockAgentDriver()
            let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
            let historical = SessionRecord(
                sessionId: "sess_zed_old",
                chatUUID: "chat-zed-old",
                cwd: "/tmp/zed-project",
                mountDir: "/tmp/zed-project",
                model: "flash",
                title: "[Zed] historical",
                createdAt: 1,
                updatedAt: 1,
                turnCount: 1,
                lastSyncedTitle: "[Zed] historical",
                titlePrefix: "[Zed] "
            )
            store.upsert(historical)
            let transport = RecordingTransport()
            let server = AcpSessionServer(driver: driver, sessions: store, mock: false, transport: transport)
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1, "clientInfo": ["name": "T3 Code"]]])
            server.handle([
                "jsonrpc": "2.0", "id": 2, "method": "session/new",
                "params": ["cwd": scratch.path, "mcpServers": []],
            ])
            let sessionId = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
            XCTAssertEqual(store.get(sessionId)?.t3ThreadID, "thread-live")
            writeTitle("SHOULD-NOT-TOUCH-ZED")
            Thread.sleep(forTimeInterval: 0.8)
            XCTAssertEqual(store.get("sess_zed_old")?.lastSyncedTitle, "[Zed] historical")
            XCTAssertEqual(store.get("sess_zed_old")?.title, "[Zed] historical")
            XCTAssertEqual(store.get("sess_zed_old")?.t3ThreadID, "")
            XCTAssertFalse(driver.renames.contains { $0.chatUUID == "chat-zed-old" })
        }
    }

    func testResumeDoesNotStampEnvThreadOntoHistoricalSession() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("resume-generic-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        withEnvironment(
            [
                "T3CODE_THREAD_ID": "thread-unrelated",
                "GEMINI_TASK_ACP_PREWARM": "0",
                "GEMINI_TASK_ACP_TITLE_PREFIX": "[T3] ",
            ],
            clearing: ["T3CODE_HOME", "GEMINI_TASK_ACP_T3_STATE_DB", "GEMINI_TASK_ACP_CLIENT_ADAPTER"]
        ) {
            let driver = MockAgentDriver()
            let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
            store.upsert(SessionRecord(
                sessionId: "sess_generic_old",
                chatUUID: "chat-generic-old",
                cwd: "/tmp/generic-project",
                mountDir: "/tmp/generic-project",
                model: "flash",
                title: "generic chat",
                createdAt: 1,
                updatedAt: 1,
                turnCount: 1
            ))
            let transport = RecordingTransport()
            let server = AcpSessionServer(driver: driver, sessions: store, mock: false, transport: transport)
            server.handle([
                "jsonrpc": "2.0", "id": 1, "method": "initialize",
                "params": ["protocolVersion": 1, "clientInfo": ["name": "T3 Code"]],
            ])
            server.handle([
                "jsonrpc": "2.0", "id": 2, "method": "session/resume",
                "params": ["sessionId": "sess_generic_old"],
            ])
            XCTAssertTrue(transport.response(id: 2)?["result"] != nil)
            XCTAssertNil(transport.response(id: 2)?["error"])
            XCTAssertEqual(store.get("sess_generic_old")?.t3ThreadID, "")

            server.handle([
                "jsonrpc": "2.0", "id": 3, "method": "session/resume",
                "params": ["sessionId": "sess_generic_old", "threadId": "thread-explicit"],
            ])
            XCTAssertEqual(store.get("sess_generic_old")?.t3ThreadID, "thread-explicit")
        }
    }
}
