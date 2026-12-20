import Foundation
import SQLite3

final class ClientAdapterTests {
    func runAll() throws {
        try testSessionStoreRoundTrip()
        testStateDirPrefersNewPrefix()
        try testReadOnlySQLiteBasics()
        try testSQLiteFileWatcherImmediateAndDebounced()
        try testSQLiteFileWatcherMissingFileAndRearm()
        try testGenericClientStaysGenericAndSeedsLocalTitle()
        try testSessionRecordDecodesLegacyTitleSyncFields()
        try testExplicitNonT3ClientStaysGenericWhenPromptQuotesT3()
        testAdaptersMakeTurnPresenters()
        testPromptSummariesAndUnspecifiedClients()
        testT3ThreadDetectionHelpers()
        try testScratchFolderlessAndAdapterPinning()
    }

    func testAdaptersMakeTurnPresenters() {
        let generic = GenericClientAdapter().makeTurnPresenter(turnTag: "t1-abcd1234")
        XCTAssertEqual(generic.clientID, "generic")
        let t3 = T3CodeClientAdapter().makeTurnPresenter(turnTag: "t1-abcd1234")
        XCTAssertEqual(t3.clientID, "t3")
        let presented = t3.present([
            .activityStatus(lines: ["  Confirming identity  "], goalStatus: .running)
        ], obsSeq: 1)
        XCTAssertTrue(presented.events.isEmpty)
        XCTAssertTrue(presented.decisions.contains {
            $0.action == .drop && $0.source == .f31 && $0.reason == "suppressed_f31_status"
        })
        XCTAssertFalse(presented.decisions.contains { $0.text.contains("Status:") })
    }

    func testPromptSummariesAndUnspecifiedClients() {
        XCTAssertEqual(GenericClientAdapter.promptSnippet("  hello\nworld  "), "hello world")
        XCTAssertEqual(GenericClientAdapter.promptSnippet(String(repeating: "题", count: 30)).count, 24)
        XCTAssertEqual(
            GenericClientAdapter().extractPromptSummary("<user_request>只取标签</user_request>", limit: 24),
            GenericClientAdapter.promptSnippet("<user_request>只取标签</user_request>", limit: 24)
        )
        XCTAssertEqual(T3CodeClientAdapter().extractPromptSummary("<user_request>只取标签</user_request>", limit: 24), "只取标签")
        XCTAssertEqual(T3CodeClientAdapter().extractPromptSummary("  给会话\n加标题  ", limit: 24), "给会话 加标题")
        XCTAssertTrue(ClientAdapterRegistry.isUnspecifiedClient(title: "", name: ""))
        XCTAssertTrue(ClientAdapterRegistry.isUnspecifiedClient(title: "", name: "acp"))
        XCTAssertTrue(ClientAdapterRegistry.isUnspecifiedClient(title: "client", name: ""))
        XCTAssertFalse(ClientAdapterRegistry.isUnspecifiedClient(title: "Zed", name: "zed"))
        XCTAssertFalse(ClientAdapterRegistry.isExplicitNonT3(title: "", name: "acp"))
        XCTAssertTrue(ClientAdapterRegistry.isExplicitNonT3(title: "Zed", name: "zed"))
        XCTAssertFalse(ClientAdapterRegistry.isExplicitNonT3(title: "T3 Code", name: "t3"))
    }

    func testT3ThreadDetectionHelpers() {
        XCTAssertEqual(
            ClientAdapterRegistry.threadID(environment: [ClientAdapterRegistry.threadEnvironmentKey: " from-env "], params: nil),
            "from-env"
        )
        XCTAssertEqual(
            ClientAdapterRegistry.threadID(environment: [ClientAdapterRegistry.threadEnvironmentKey: "env"], params: ["threadId": " param "]),
            "param"
        )
        XCTAssertEqual(
            ClientAdapterRegistry.threadID(environment: [:], params: ["_meta": ["threadId": "meta"]]),
            "meta"
        )
        let mcp: [String: Any] = [
            "mcpServers": [
                ["name": "t3-code", "env": [["name": "T3CODE_THREAD_ID", "value": " mcp "]]],
            ],
        ]
        XCTAssertEqual(ClientAdapterRegistry.threadID(environment: [:], params: mcp), "mcp")
        XCTAssertEqual(
            ClientAdapterRegistry.select(
                clientTitle: "",
                clientName: "",
                environment: ["GEMINI_TASK_ACP_T3_STATE_DB": "/tmp/statev2.sqlite"]
            ).id,
            "generic"
        )
        XCTAssertEqual(
            ClientAdapterRegistry.select(
                clientTitle: "",
                clientName: "",
                environment: ["T3CODE_HOME": "/tmp/t3"]
            ).id,
            "t3"
        )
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
        store.mutate("sess_1") { stored in
            stored.title = "kept"
        }
        var stale = record
        stale.turnCount = 3
        stale.title = ""
        store.upsert(stale)
        XCTAssertEqual(store.get("sess_1")?.title, "kept" as String?)
        XCTAssertEqual(store.get("sess_1")?.turnCount, 3 as Int?)
        var revert = store.get("sess_1")!
        revert.turnCount = 4
        revert.title = "wiped"
        store.upsert(revert)
        XCTAssertEqual(store.get("sess_1")?.title, "kept" as String?)
        XCTAssertEqual(store.get("sess_1")?.turnCount, 4 as Int?)
        let legacy = directory.appendingPathComponent("sessions.json")
        let old = """
        [{"sessionId":"sess_old","chatUUID":"c_old","cwd":"/tmp","model":"flash","title":"old","createdAt":1,"updatedAt":2,"turnCount":1}]
        """
        try old.write(to: legacy, atomically: true, encoding: .utf8)
        let legacyStore = SessionStore(directory: directory)
        XCTAssertEqual(legacyStore.get("sess_old")?.title, "old" as String?)
        XCTAssertNil(legacyStore.get("sess_old")?.mountDir)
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

    func testGenericClientStaysGenericAndSeedsLocalTitle() throws {
        XCTAssertEqual(
            ClientAdapterRegistry.select(clientTitle: "Zed", clientName: "zed", environment: [:]).id,
            "generic"
        )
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

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("generic-client-\(UUID().uuidString)")
        let authorized = root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: authorized, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plist = root.appendingPathComponent("Gemini.plist")
        let dict: NSDictionary = ["test_connected_folders": [authorized.path]]
        XCTAssertTrue(dict.write(toFile: plist.path, atomically: true))

        withEnvironment(
            [
                "GEMINI_TASK_ACP_PLIST": plist.path,
                "GEMINI_TASK_ACP_USER_ALIAS": "user9",
                "GEMINI_TASK_ACP_PREWARM": "0",
                "GEMINI_TASK_ACP_CLIENT_ADAPTER": "generic",
                "T3CODE_THREAD_ID": "thread-proof",
            ],
            clearing: [
                "T3CODE_HOME",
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

            server.handle([
                "jsonrpc": "2.0",
                "id": 3,
                "method": "session/prompt",
                "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "hello zed"]]],
            ])
            let finished = transport.waitForResponse(id: 3, timeout: 3)
            XCTAssertEqual((finished?["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")
            XCTAssertEqual(store.get(sessionId)?.title, "hello zed")
            XCTAssertEqual(server.currentAdapter().id, "generic")

            server.handle([
                "jsonrpc": "2.0",
                "id": 4,
                "method": "session/set_title",
                "params": ["sessionId": sessionId, "title": "手动标题"],
            ])
            XCTAssertEqual(
                (transport.response(id: 4)?["result"] as? [String: Any])?["title"] as? String,
                "手动标题"
            )
            XCTAssertEqual(store.get(sessionId)?.title, "手动标题")
        }
    }

    func testSessionRecordDecodesLegacyTitleSyncFields() throws {
        let emptyTitleJSON = """
        {"sessionId":"sess_promoted","chatUUID":"c","cwd":"/tmp/proj","model":"flash","title":"","createdAt":1,"updatedAt":2,"turnCount":0,"lastSyncedTitle":"[T3] Legacy"}
        """
        let promoted = try JSONDecoder().decode(SessionRecord.self, from: Data(emptyTitleJSON.utf8))
        XCTAssertEqual(promoted.title, "[T3] Legacy")

        let json = """
        {"sessionId":"sess_legacy","chatUUID":"c","cwd":"/tmp/proj","model":"flash","title":"old","createdAt":1,"updatedAt":2,"turnCount":1,"renamed":true,"lastSyncedTitle":"[T3] old","t3ThreadID":"thread-legacy","clientMetadata":{"t3ThreadID":"thread-legacy"},"titleSeed":"seed","titlePrefix":"[T3] "}
        """
        let decoded = try JSONDecoder().decode(SessionRecord.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.sessionId, "sess_legacy")
        XCTAssertEqual(decoded.title, "old")
        XCTAssertEqual(decoded.chatUUID, "c")
        let encoded = try JSONEncoder().encode(decoded)
        let again = try JSONDecoder().decode(SessionRecord.self, from: encoded)
        XCTAssertEqual(again, decoded)
        let payload = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        XCTAssertNil(payload?["renamed"])
        XCTAssertNil(payload?["lastSyncedTitle"])
        XCTAssertNil(payload?["t3ThreadID"])
        XCTAssertNil(payload?["clientMetadata"])
        XCTAssertNil(payload?["titleSeed"])
        XCTAssertNil(payload?["titlePrefix"])
        XCTAssertEqual(payload?["title"] as? String, "old")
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

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("zed-pin-\(UUID().uuidString)")
        let authorized = root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: authorized, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plist = root.appendingPathComponent("Gemini.plist")
        XCTAssertTrue((["test_connected_folders": [authorized.path]] as NSDictionary).write(toFile: plist.path, atomically: true))
        withEnvironment(
            [
                "GEMINI_TASK_ACP_PLIST": plist.path,
                "GEMINI_TASK_ACP_USER_ALIAS": "user9",
                "GEMINI_TASK_ACP_PREWARM": "0",
                "T3CODE_THREAD_ID": "thread-zed",
            ],
            clearing: ["T3CODE_HOME", "GEMINI_TASK_ACP_CLIENT_ADAPTER"]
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
            let prompt = "hello zed\nYou are running in T3 Code.\n<t3_code_instructions>mode</t3_code_instructions>"
            server.handle([
                "jsonrpc": "2.0", "id": 3, "method": "session/prompt",
                "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": prompt]]],
            ])
            let finished = transport.waitForResponse(id: 3, timeout: 3)
            XCTAssertEqual((finished?["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")
            XCTAssertEqual(server.currentAdapter().id, "generic")
            XCTAssertEqual(
                store.get(sessionId)?.title,
                GenericClientAdapter().extractPromptSummary(prompt, limit: 24)
            )
        }
    }

    func testScratchFolderlessAndAdapterPinning() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("t3-scratch-\(UUID().uuidString)")
        let t3Home = root.appendingPathComponent("t3home")
        let scratch = t3Home.appendingPathComponent("scratch/job")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertTrue(FolderAuthResolver.isT3ScratchDirectory(scratch.path, home: root.path, environment: ["T3CODE_HOME": t3Home.path]))
        XCTAssertTrue(T3CodeClientAdapter().isFolderlessSession(
            cwd: scratch.path,
            environment: ["T3CODE_HOME": t3Home.path],
            home: root.path
        ))
        XCTAssertFalse(GenericClientAdapter().isFolderlessSession(
            cwd: scratch.path,
            environment: ["T3CODE_HOME": t3Home.path],
            home: root.path
        ))
        withEnvironment(
            [
                "T3CODE_HOME": t3Home.path,
                "GEMINI_TASK_ACP_PREWARM": "0",
            ],
            clearing: ["GEMINI_TASK_ACP_CLIENT_ADAPTER"]
        ) {
            let driver = MockAgentDriver()
            let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
            let transport = RecordingTransport()
            let server = AcpSessionServer(driver: driver, sessions: store, mock: false, transport: transport)
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1, "clientInfo": ["name": "T3 Code"]]])
            XCTAssertEqual(server.currentAdapter().id, "t3")
            server.handle([
                "jsonrpc": "2.0", "id": 2, "method": "session/new",
                "params": ["cwd": scratch.path, "mcpServers": []],
            ])
            let sessionId = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
            XCTAssertFalse(sessionId.isEmpty)
            XCTAssertNil(store.get(sessionId)?.mountDir)
        }
    }
}
