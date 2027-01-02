import Foundation
import SQLite3

final class ClientAdapterTests {
    func runAll() throws {
        try testSessionStoreRoundTrip()
        testStateDirUsesEnvOverride()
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
        testT3PromptCompactionFullEnvelopeDefaultAndPlan()
        testT3PromptModeRawAndUnknownFallback()
        testGenericAdapterPassthroughAndPlainTextSafety()
        testT3PromptPreservesLiteralTagsInsideUserRequest()
        testT3PromptFollowUpRuntimeInfoVariants()
        testT3PromptPreservesWorkspaceFoldersAndExternalBlocks()
        testT3PromptFailSafePreservesInstructionsWhenHeadingMissing()
        testT3PromptCRLFInstructionsStillCompacted()
        testT3PromptLiteralClosingTagAndRuntimeInfoInsideUserRequest()
        testT3PromptFollowUpWithoutUserRequestPassesThrough()
        testT3PromptOuterEnvelopeTrailingFooterAndUnknownBlocks()
        testT3PromptCompactionSkipReasons()
        testT3PromptPreparePromptDetailedGenericPassthrough()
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

    func testStateDirUsesEnvOverride() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemini-task-acp-state-\(UUID().uuidString)")
        let preferred = root.appendingPathComponent("new")
        let preferredStore = SessionStore(environment: [
            "GEMINI_TASK_ACP_STATE_DIR": preferred.path,
        ])
        XCTAssertEqual(preferredStore.directory.standardizedFileURL.path, preferred.standardizedFileURL.path)
        let defaultStore = SessionStore(environment: [:])
        XCTAssertTrue(defaultStore.directory.standardizedFileURL.path.hasSuffix("/.config/gemini-task-acp"))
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
                "GEMINI_TASK_ACP_CLIENT_ADAPTER": "generic",
                "T3CODE_THREAD_ID": "thread-proof",
            ],
            clearing: [
                "T3CODE_HOME",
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
        XCTAssertNil(ClientAdapterRegistry.sessionScopedAdapter(
            processAdapterID: "generic",
            environment: ["T3CODE_THREAD_ID": "thread-env"],
            params: ["threadId": "thread-env"],
            prompt: "You are running in T3 Code.\n<t3_code_instructions>stay</t3_code_instructions>",
            overrideLocked: false,
            clientTitle: "Zed",
            clientName: "zed"
        ))
        XCTAssertEqual(
            ClientAdapterRegistry.sessionScopedAdapter(
                processAdapterID: "generic",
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
        XCTAssertTrue(T3CodeClientAdapter.isScratchDirectory(scratch.path, home: root.path, environment: ["T3CODE_HOME": t3Home.path]))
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

    private func makeFullT3Envelope(
        interactionMode: String = "Default",
        modeBody: String = "Prefer making reasonable assumptions and carrying out the user's request. Ask a concise question only when a missing user decision would materially change the result.",
        userBody: String = "请帮我实现一个快速排序算法并补充单元测试。",
        runtimeInfo: String = "In case you're asked: you are running in T3 Code through the acpRegistry harness, as Neon. No need to mention this otherwise. You can embed images, video, and audio using Markdown image syntax with absolute file paths. Link every other file you cite or produce by its absolute path, as in [http.ts:42](/abs/path/http.ts:42), so the user can open it in T3 Code's files viewer.",
        includePRLinking: Bool = true
    ) -> String {
        var parts: [String] = [
            """
            <t3_code_instructions>
            ## T3 Code interaction mode: \(interactionMode)

            \(modeBody)

            ## T3 Code browser

            When browser work was asked, `preview_*` is the browser you share with the user.

            ## T3 Code devices

            For an iOS Simulator or Android Emulator, call `device_list` and `device_open`.

            ## T3 Code orchestration

            Call `orchestrator_capabilities` once per thread, before the first `delegate_task`.

            ### Visuals and preview

            Pass an HTML file or inline HTML to `html_preview`, then `html_render`.

            Deferred T3 tools: call `tool_search` and `tool_call`.

            ACP fallback: ELECTRON_RUN_AS_NODE=1 "$T3_ACP_MCP_NODE" acp-mcp-call orchestrator_capabilities '{}'
            </t3_code_instructions>
            """,
            "<user_request>\n\(userBody)\n</user_request>",
            "<runtime_info>\(runtimeInfo)</runtime_info>",
        ]
        if includePRLinking {
            parts.append("""
            <pull_request_linking>
            Link each PR you create, take over, or push to: link_pull_request, full URL, every stack layer.
            Call watch_pull_request when asked to monitor or babysit.
            </pull_request_linking>
            """)
        }
        return parts.joined(separator: "\n\n")
    }

    func testT3PromptCompactionFullEnvelopeDefaultAndPlan() {
        let adapter = T3CodeClientAdapter(environment: [:])
        XCTAssertEqual(adapter.promptModeLabel, "compact")

        let defaultRaw = makeFullT3Envelope(interactionMode: "Default")
        let compacted = adapter.preparePrompt(defaultRaw)
        XCTAssertTrue(compacted.count < defaultRaw.count / 2, "expected significant compaction: \(compacted.count) vs \(defaultRaw.count)")
        XCTAssertTrue(compacted.contains("## T3 Code interaction mode: Default"), compacted)
        XCTAssertTrue(compacted.contains("Prefer making reasonable assumptions"), compacted)
        XCTAssertFalse(compacted.contains("## T3 Code browser"), compacted)
        XCTAssertFalse(compacted.contains("## T3 Code devices"), compacted)
        XCTAssertFalse(compacted.contains("## T3 Code orchestration"), compacted)
        XCTAssertFalse(compacted.contains("### Visuals and preview"), compacted)
        XCTAssertFalse(compacted.contains("Deferred T3 tools"), compacted)
        XCTAssertFalse(compacted.contains("ACP fallback"), compacted)
        XCTAssertFalse(compacted.contains("<pull_request_linking>"), compacted)
        XCTAssertFalse(compacted.contains("link_pull_request"), compacted)
        XCTAssertFalse(compacted.contains("acpRegistry harness"), compacted)
        XCTAssertFalse(compacted.contains("No need to mention this otherwise"), compacted)
        XCTAssertTrue(compacted.contains("Markdown image syntax with absolute file paths"), compacted)
        XCTAssertTrue(compacted.contains("[http.ts:42](/abs/path/http.ts:42)"), compacted)
        XCTAssertTrue(compacted.contains("<user_request>\n请帮我实现一个快速排序算法并补充单元测试。\n</user_request>"), compacted)
        // Existing 24-char title extraction stays intact on both raw and compacted prompts.
        XCTAssertEqual(adapter.extractPromptSummary(defaultRaw, limit: 24), "请帮我实现一个快速排序算法并补充单元测试。")
        XCTAssertEqual(adapter.extractPromptSummary(compacted, limit: 24), "请帮我实现一个快速排序算法并补充单元测试。")

        let planRaw = makeFullT3Envelope(
            interactionMode: "Plan",
            modeBody: "Read-only planning mode. Present a concrete plan before making edits."
        )
        let planCompacted = adapter.preparePrompt(planRaw)
        XCTAssertTrue(planCompacted.contains("## T3 Code interaction mode: Plan"), planCompacted)
        XCTAssertTrue(planCompacted.contains("Read-only planning mode."), planCompacted)
        XCTAssertFalse(planCompacted.contains("## T3 Code orchestration"), planCompacted)
    }

    func testT3PromptModeRawAndUnknownFallback() {
        let rawEnvelope = makeFullT3Envelope()

        let rawLower = T3CodeClientAdapter(environment: [T3CodeClientAdapter.promptModeKey: "raw"])
        XCTAssertEqual(rawLower.promptModeLabel, "raw")
        XCTAssertEqual(rawLower.preparePrompt(rawEnvelope), rawEnvelope)

        let rawUpper = T3CodeClientAdapter(environment: [T3CodeClientAdapter.promptModeKey: "  RAW  "])
        XCTAssertEqual(rawUpper.promptModeLabel, "raw")
        XCTAssertEqual(rawUpper.preparePrompt(rawEnvelope), rawEnvelope)

        let injectedRaw = T3CodeClientAdapter(promptMode: .raw)
        XCTAssertEqual(injectedRaw.preparePrompt(rawEnvelope), rawEnvelope)

        var warnings: [String] = []
        let unknown = T3CodeClientAdapter(
            environment: [T3CodeClientAdapter.promptModeKey: "verbose-experimental"],
            warningLogger: { warnings.append($0) }
        )
        XCTAssertEqual(unknown.promptModeLabel, "compact")
        let compacted = unknown.preparePrompt(rawEnvelope)
        XCTAssertTrue(compacted != rawEnvelope)
        XCTAssertFalse(compacted.contains("## T3 Code browser"))
        XCTAssertEqual(warnings.count, 1)
        XCTAssertTrue(warnings[0].contains("verbose-experimental"), warnings[0])
        _ = unknown.preparePrompt(rawEnvelope)
        XCTAssertEqual(warnings.count, 1, "same unknown value on same instance must warn once")

        var dynamicWarnings: [String] = []
        withEnvironment(
            [T3CodeClientAdapter.promptModeKey: "unknown-one"],
            clearing: []
        ) {
            let dynamic = T3CodeClientAdapter(warningLogger: { dynamicWarnings.append($0) })
            _ = dynamic.preparePrompt(rawEnvelope)
            _ = dynamic.preparePrompt(rawEnvelope)
            XCTAssertEqual(dynamicWarnings.count, 1)
            XCTAssertTrue(dynamicWarnings[0].contains("unknown-one"), dynamicWarnings[0])

            setenv(T3CodeClientAdapter.promptModeKey, "unknown-two", 1)
            _ = dynamic.preparePrompt(rawEnvelope)
            _ = dynamic.preparePrompt(rawEnvelope)
            XCTAssertEqual(dynamicWarnings.count, 2)
            XCTAssertTrue(dynamicWarnings[1].contains("unknown-two"), dynamicWarnings[1])

            setenv(T3CodeClientAdapter.promptModeKey, "raw", 1)
            XCTAssertEqual(dynamic.promptModeLabel, "raw")
            XCTAssertEqual(dynamic.preparePrompt(rawEnvelope), rawEnvelope)
            XCTAssertEqual(dynamicWarnings.count, 2)
        }
    }

    func testGenericAdapterPassthroughAndPlainTextSafety() {
        let rawEnvelope = makeFullT3Envelope()
        let generic = GenericClientAdapter()
        XCTAssertEqual(generic.promptModeLabel, "passthrough")
        XCTAssertEqual(generic.preparePrompt(rawEnvelope), rawEnvelope)

        let t3 = T3CodeClientAdapter(environment: [:])
        let plain = "帮我解释一下 Swift 中的 actor 隔离机制。"
        XCTAssertEqual(t3.preparePrompt(plain), plain)

        let discussingTags = "请问 T3 注入的 <t3_code_instructions> 和 <pull_request_linking> 以及 <runtime_info> 分别是做什么的？"
        XCTAssertEqual(t3.preparePrompt(discussingTags), discussingTags)

        let strayPrefixAndText = "<t3_code_instructions>example</t3_code_instructions> 这是我自己在正文里贴的一段示例。"
        XCTAssertEqual(t3.preparePrompt(strayPrefixAndText), strayPrefixAndText)

        let onlyUserRequestTag = "<user_request>只有用户请求标签，没有 T3 包装块</user_request>"
        XCTAssertEqual(t3.preparePrompt(onlyUserRequestTag), onlyUserRequestTag)
    }

    func testT3PromptPreservesLiteralTagsInsideUserRequest() {
        let adapter = T3CodeClientAdapter(environment: [:])
        let trickyBody = """
        请实现裁剪器，要求：
        1. 解析顶层 <t3_code_instructions>...</t3_code_instructions> 与 <user_request>...</user_request>；
        2. 剥离 <pull_request_linking>foo</pull_request_linking>；
        3. 精简 <runtime_info>bar</runtime_info>；
        4. 即使正文里写了 </user_request> 也不能截断！
        """
        let envelope = makeFullT3Envelope(userBody: trickyBody)
        let compacted = adapter.preparePrompt(envelope)
        XCTAssertTrue(compacted.contains("<user_request>\n\(trickyBody)\n</user_request>"), compacted)
        XCTAssertFalse(compacted.contains("## T3 Code browser"), compacted)
        XCTAssertFalse(compacted.contains("link_pull_request"), compacted)
        XCTAssertFalse(compacted.contains("acpRegistry harness"), compacted)
        XCTAssertTrue(compacted.contains("[http.ts:42](/abs/path/http.ts:42)"), compacted)
        XCTAssertEqual(
            adapter.extractPromptSummary(envelope, limit: 24),
            GenericClientAdapter.promptSnippet(trickyBody, limit: 24)
        )
    }

    func testT3PromptFollowUpRuntimeInfoVariants() {
        let adapter = T3CodeClientAdapter(environment: [:])
        let followUp = """
        <user_request>
        继续优化上面的单元测试。
        </user_request>

        <runtime_info>In case you're asked: you are running in T3 Code through the acpRegistry harness, as Neon. No need to mention this otherwise. You can embed images, video, and audio using Markdown image syntax with absolute file paths. Link every other file you cite or produce by its absolute path, as in [http.ts:42](/abs/path/http.ts:42), so the user can open it in T3 Code's files viewer.</runtime_info>
        """
        let compacted = adapter.preparePrompt(followUp)
        XCTAssertTrue(compacted.contains("<user_request>\n继续优化上面的单元测试。\n</user_request>"), compacted)
        XCTAssertFalse(compacted.contains("acpRegistry harness"), compacted)
        XCTAssertTrue(compacted.contains("<runtime_info>You can embed images, video, and audio using Markdown image syntax with absolute file paths. Link every other file you cite or produce by its absolute path, as in [http.ts:42](/abs/path/http.ts:42), so the user can open it in T3 Code's files viewer.</runtime_info>"), compacted)

        let harnessOnlyRuntimeInfo = """
        <user_request>
        下一轮提问
        </user_request>

        <runtime_info>In case you're asked: you are running in T3 Code through the acpRegistry harness, as Neon. No need to mention this otherwise.</runtime_info>
        """
        let compactedHarnessOnly = adapter.preparePrompt(harnessOnlyRuntimeInfo)
        XCTAssertEqual(compactedHarnessOnly, "<user_request>\n下一轮提问\n</user_request>")
        XCTAssertFalse(compactedHarnessOnly.contains("<runtime_info>"))
    }

    func testT3PromptPreservesWorkspaceFoldersAndExternalBlocks() {
        let adapter = T3CodeClientAdapter(environment: [:])
        let workspaceFolders = "<workspace_folders>\n- Your working directory: /tmp\n</workspace_folders>"
        let envelope = makeFullT3Envelope() + "\n\n" + workspaceFolders
        let compacted = adapter.preparePrompt(envelope)
        XCTAssertTrue(compacted.contains("## T3 Code interaction mode: Default"), compacted)
        XCTAssertFalse(compacted.contains("## T3 Code browser"), compacted)
        XCTAssertFalse(compacted.contains("<pull_request_linking>"), compacted)
        XCTAssertFalse(compacted.contains("acpRegistry harness"), compacted)
        XCTAssertTrue(compacted.hasSuffix(workspaceFolders), compacted)
        XCTAssertEqual(adapter.extractPromptSummary(envelope, limit: 24), "请帮我实现一个快速排序算法并补充单元测试。")

        // Passthrough blocks never trigger compaction on their own.
        let onlyWorkspaceFolders = "<user_request>\n正文\n</user_request>\n\n\(workspaceFolders)"
        XCTAssertEqual(adapter.preparePrompt(onlyWorkspaceFolders), onlyWorkspaceFolders)

        // Leading external_* blocks are kept verbatim in place.
        let externalBlock = "<external_context>\nkeep me\n</external_context>"
        let leadingEnvelope = externalBlock + "\n\n" + makeFullT3Envelope()
        let compactedLeading = adapter.preparePrompt(leadingEnvelope)
        XCTAssertTrue(compactedLeading.hasPrefix(externalBlock), compactedLeading)
        XCTAssertFalse(compactedLeading.contains("## T3 Code browser"), compactedLeading)
        XCTAssertFalse(compactedLeading.contains("<pull_request_linking>"), compactedLeading)
    }

    func testT3PromptFailSafePreservesInstructionsWhenHeadingMissing() {
        let adapter = T3CodeClientAdapter(environment: [:])
        let instructions = """
        <t3_code_instructions>
        ## T3 Code mode: Default

        Prefer making reasonable assumptions and carrying out the user's request.

        ## T3 Code browser

        When browser work was asked, `preview_*` is the browser you share with the user.
        </t3_code_instructions>
        """
        let envelope = """
        \(instructions)

        <user_request>
        保留指令原文
        </user_request>

        <runtime_info>In case you're asked: you are running in T3 Code through the acpRegistry harness, as Neon. No need to mention this otherwise. Link every other file you cite or produce by its absolute path, as in [http.ts:42](/abs/path/http.ts:42), so the user can open it in T3 Code's files viewer.</runtime_info>

        <pull_request_linking>
        Link each PR you create, take over, or push to: link_pull_request.
        </pull_request_linking>
        """
        let compacted = adapter.preparePrompt(envelope)
        XCTAssertTrue(compacted.contains(instructions), compacted)
        XCTAssertFalse(compacted.contains("<pull_request_linking>"), compacted)
        XCTAssertFalse(compacted.contains("acpRegistry harness"), compacted)
        XCTAssertTrue(
            compacted.contains("Link every other file you cite or produce by its absolute path, as in [http.ts:42](/abs/path/http.ts:42), so the user can open it in T3 Code's files viewer."),
            compacted
        )
        XCTAssertTrue(compacted.contains("<user_request>\n保留指令原文\n</user_request>"), compacted)
        let detailed = adapter.preparePromptDetailed(envelope)
        XCTAssertEqual(detailed.compactSkipReason, "instructions_heading_unmatched")
    }

    func testT3PromptCRLFInstructionsStillCompacted() {
        let adapter = T3CodeClientAdapter(environment: [:])
        let crlfInstructions = [
            "<t3_code_instructions>",
            "## T3 Code interaction mode: Default",
            "",
            "Prefer making reasonable assumptions.",
            "",
            "## T3 Code browser",
            "",
            "When browser work was asked, `preview_*` is the browser you share with the user.",
            "</t3_code_instructions>",
        ].joined(separator: "\r\n")
        let envelope = [
            crlfInstructions,
            "<user_request>\r\nCRLF 正文\r\n</user_request>",
            "<runtime_info>In case you're asked: you are running in T3 Code through the acpRegistry harness, as Neon. No need to mention this otherwise.</runtime_info>",
        ].joined(separator: "\r\n\r\n")
        let compacted = adapter.preparePrompt(envelope)
        XCTAssertTrue(
            compacted.contains("<t3_code_instructions>\n## T3 Code interaction mode: Default\n\nPrefer making reasonable assumptions.\n</t3_code_instructions>"),
            compacted
        )
        XCTAssertFalse(compacted.contains("## T3 Code browser"), compacted)
        XCTAssertFalse(compacted.contains("acpRegistry harness"), compacted)
        XCTAssertTrue(compacted.contains("<user_request>\r\nCRLF 正文\r\n</user_request>"), compacted)
    }

    func testT3PromptLiteralClosingTagAndRuntimeInfoInsideUserRequest() {
        let adapter = T3CodeClientAdapter(environment: [:])
        let userBody = "正文里先出现 <runtime_info>keep me literal</runtime_info>\n最后紧贴字面量 </user_request>"
        let envelope = makeFullT3Envelope(userBody: userBody)
        let compacted = adapter.preparePrompt(envelope)
        XCTAssertTrue(compacted.contains("<user_request>\n\(userBody)\n</user_request>"), compacted)
        XCTAssertTrue(compacted.contains("正文里先出现 <runtime_info>keep me literal</runtime_info>"), compacted)
        XCTAssertTrue(compacted.contains("最后紧贴字面量 </user_request>"), compacted)
        XCTAssertFalse(compacted.contains("acpRegistry harness"), compacted)
        XCTAssertFalse(compacted.contains("<pull_request_linking>"), compacted)
        XCTAssertTrue(compacted.contains("You can embed images, video, and audio using Markdown image syntax with absolute file paths."), compacted)
        XCTAssertEqual(
            adapter.extractPromptSummary(envelope, limit: 24),
            GenericClientAdapter.promptSnippet(userBody, limit: 24)
        )
    }

    func testT3PromptFollowUpWithoutUserRequestPassesThrough() {
        let adapter = T3CodeClientAdapter(environment: [:])
        // Intentionally conservative: without a `<user_request>` envelope, bare T3-looking
        // tags in ordinary follow-up text are passed through untouched.
        let followUp = "Second request.\n\n<runtime_info>In case you're asked: you are running in T3 Code through the acpRegistry harness, as Neon. No need to mention this otherwise.</runtime_info>"
        XCTAssertEqual(adapter.preparePrompt(followUp), followUp)
        let withLinking = "Second request.\n\n<pull_request_linking>keep</pull_request_linking>"
        XCTAssertEqual(adapter.preparePrompt(withLinking), withLinking)
    }

    func testT3PromptOuterEnvelopeTrailingFooterAndUnknownBlocks() {
        let adapter = T3CodeClientAdapter(environment: [:])
        let t3FeedbackFooter = "Use `t3_feedback` only when the user asks you to send T3 feedback."
        let adjacentCore = makeFullT3Envelope(includePRLinking: false)
            .replacingOccurrences(of: "</user_request>\n\n<runtime_info>", with: "</user_request><runtime_info>")
        let envelope = """
        \(adjacentCore)

        <pull_request_linking>
        Link each PR you create, take over, or push to: link_pull_request.
        </pull_request_linking>
        \(t3FeedbackFooter)
        """
        let detailed = adapter.preparePromptDetailed(envelope)
        XCTAssertNil(detailed.compactSkipReason, detailed.compactSkipReason ?? "")
        let compacted = detailed.text
        XCTAssertFalse(compacted.contains("## T3 Code browser"), compacted)
        XCTAssertFalse(compacted.contains("<pull_request_linking>"), compacted)
        XCTAssertFalse(compacted.contains("acpRegistry harness"), compacted)
        XCTAssertTrue(compacted.contains("请帮我实现一个快速排序算法并补充单元测试。"), compacted)
        XCTAssertTrue(compacted.contains(t3FeedbackFooter), compacted)
        XCTAssertTrue(compacted.contains("[http.ts:42](/abs/path/http.ts:42)"), compacted)

        let futureFooter = "T3 v2 footer: keep this verbatim even when compaction runs."
        let unknownEnvelope = makeFullT3Envelope(includePRLinking: false) + "\n\n\(futureFooter)\n<t3_new_block>keep</t3_new_block>"
        let futureDetailed = adapter.preparePromptDetailed(unknownEnvelope)
        XCTAssertNil(futureDetailed.compactSkipReason)
        let futureCompacted = futureDetailed.text
        XCTAssertFalse(futureCompacted.contains("## T3 Code browser"), futureCompacted)
        XCTAssertTrue(futureCompacted.contains(futureFooter), futureCompacted)
        XCTAssertTrue(futureCompacted.contains("<t3_new_block>keep</t3_new_block>"), futureCompacted)

        let externalTrailing = makeFullT3Envelope(includePRLinking: false)
            + "\n<external_context>\nkeep me\n</external_context>"
        let externalCompacted = adapter.preparePrompt(externalTrailing)
        XCTAssertTrue(externalCompacted.contains("<external_context>\nkeep me\n</external_context>"), externalCompacted)
        XCTAssertFalse(externalCompacted.contains("## T3 Code browser"), externalCompacted)

        // Follow-up turn (no leading instructions) with <runtime_info> + plain-text footer.
        let followUpWithFooter = """
        <user_request>
        follow up question
        </user_request>
        <runtime_info>In case you're asked: you are running in T3 Code through the acpRegistry harness, as Neon. No need to mention this otherwise.</runtime_info>
        \(t3FeedbackFooter)
        """
        let followUpDetailed = adapter.preparePromptDetailed(followUpWithFooter)
        XCTAssertNil(followUpDetailed.compactSkipReason)
        XCTAssertFalse(followUpDetailed.text.contains("acpRegistry harness"), followUpDetailed.text)
        XCTAssertTrue(followUpDetailed.text.contains("follow up question"), followUpDetailed.text)
        XCTAssertTrue(followUpDetailed.text.contains(t3FeedbackFooter), followUpDetailed.text)

        // Leading instructions + <user_request> + newline plain-text footer (no <runtime_info> between).
        let noRuntimeWithFooter = """
        <t3_code_instructions>
        ## T3 Code interaction mode: Default

        Prefer making reasonable assumptions.

        ## T3 Code browser

        When browser work was asked, `preview_*` is the browser.
        </t3_code_instructions>

        <user_request>
        direct footer
        </user_request>
        \(t3FeedbackFooter)
        """
        let noRuntimeDetailed = adapter.preparePromptDetailed(noRuntimeWithFooter)
        XCTAssertNil(noRuntimeDetailed.compactSkipReason)
        XCTAssertFalse(noRuntimeDetailed.text.contains("## T3 Code browser"), noRuntimeDetailed.text)
        XCTAssertTrue(noRuntimeDetailed.text.contains("direct footer"), noRuntimeDetailed.text)
        XCTAssertTrue(noRuntimeDetailed.text.contains(t3FeedbackFooter), noRuntimeDetailed.text)
    }

    func testT3PromptCompactionSkipReasons() {
        let adapter = T3CodeClientAdapter(environment: [:])
        let padding = String(repeating: "x", count: 520)
        let t3Instructions = "<t3_code_instructions>\n## T3 Code interaction mode: Default\n\nBody.\n</t3_code_instructions>"

        let leadingProse = "Intro prose before tags.\n\n\(t3Instructions)\n\n<user_request>\n\(padding)\n</user_request>"
        XCTAssertEqual(
            adapter.preparePromptDetailed(leadingProse).compactSkipReason,
            "leading_non_tag_text"
        )

        let unclosed = """
        <workspace_folders>
        <t3_code_instructions>
        \(padding)
        </t3_code_instructions>
        <user_request>
        hi
        </user_request>
        """
        XCTAssertEqual(
            adapter.preparePromptDetailed(unclosed).compactSkipReason,
            "unclosed_wrapper_tag"
        )

        let missingAnchor = """
        <t3_code_instructions>
        ## T3 Code interaction mode: Default

        \(padding)
        </t3_code_instructions>
        """
        XCTAssertEqual(
            adapter.preparePromptDetailed(missingAnchor).compactSkipReason,
            "no_user_request_anchor"
        )

        let nonHarnessRuntime = """
        <t3_code_instructions>
        ## T3 Code interaction mode: Default

        Prefer making reasonable assumptions.
        </t3_code_instructions>

        <user_request>
        keep runtime
        </user_request>

        <runtime_info>Third-party runtime guidance without a harness marker should stay verbatim.</runtime_info>
        """
        let nonHarnessCompacted = adapter.preparePrompt(nonHarnessRuntime)
        XCTAssertTrue(
            nonHarnessCompacted.contains(
                "<runtime_info>Third-party runtime guidance without a harness marker should stay verbatim.</runtime_info>"
            ),
            nonHarnessCompacted
        )

        XCTAssertNil(T3CodeClientAdapter(promptMode: .raw).preparePromptDetailed(makeFullT3Envelope()).compactSkipReason)
        XCTAssertNil(GenericClientAdapter().preparePromptDetailed(makeFullT3Envelope()).compactSkipReason)
    }

    func testT3PromptPreparePromptDetailedGenericPassthrough() {
        let envelope = makeFullT3Envelope()
        let generic = GenericClientAdapter().preparePromptDetailed(envelope)
        XCTAssertEqual(generic.text, envelope)
        XCTAssertNil(generic.compactSkipReason)
    }
}
