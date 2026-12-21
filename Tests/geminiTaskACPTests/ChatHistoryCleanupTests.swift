import Foundation
import SQLite3

final class ChatHistoryCleanupTests {
    func runAll() throws {
        testAcpCodecAdvertisesSessionCloseCapability()
        try testSessionRecordBackwardCompatibleDecodingAndSerialization()
        try testSessionStoreToleratesUnknownClientKindAndBadRecords()
        try testSessionStoreMergesAcrossInstancesWithFileLock()
        try testAcpServerPersistsAndBackfillsSessionIdentity()
        try testSessionCloseFullMatrix()
        try testSessionCloseDuringActiveTurnCancelsThenDeletes()
        try testSessionCloseNotificationWithoutID()
        try testSessionCloseIdempotentUnknownAndFastPath()
        try testSessionCloseBudgetExhaustedSkipsDeleteAndKeepsRecord()
        try testGCChatsFullScenarios()
        try testGCChatsHelpAndReadOnlyDBFailure()
        try testDoctorReadOnlySessionCleanupSummary()
        try testChatStoreReaderChatExists()
        testGeminiUICatalogDeleteMatching()
    }

    // 1. AcpCodec advertises sessionCapabilities.close
    func testAcpCodecAdvertisesSessionCloseCapability() {
        let result = AcpCodec.initializeResult(requestedVersion: 1)
        let caps = result["agentCapabilities"] as? [String: Any]
        let sessionCaps = caps?["sessionCapabilities"] as? [String: Any]
        let closeCap = sessionCaps?["close"] as? [String: Any]
        XCTAssertNotNil(closeCap)
        XCTAssertEqual(closeCap?.isEmpty, true)
        XCTAssertNotNil(sessionCaps?["resume"] as? [String: Any])
        XCTAssertNotNil(sessionCaps?["title"] as? [String: Any])
    }

    // 2. SessionRecord backward compatibility & new fields serialization
    func testSessionRecordBackwardCompatibleDecodingAndSerialization() throws {
        let legacyJSON = """
        {
          "sessionId": "sess_legacy",
          "chatUUID": "chat-legacy-1",
          "cwd": "/tmp/work",
          "model": "Neon",
          "title": "Old",
          "createdAt": 100,
          "updatedAt": 200,
          "turnCount": 3
        }
        """
        let decodedLegacy = try JSONDecoder().decode(SessionRecord.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decodedLegacy.sessionId, "sess_legacy")
        XCTAssertEqual(decodedLegacy.chatUUID, "chat-legacy-1")
        XCTAssertNil(decodedLegacy.threadId)
        XCTAssertNil(decodedLegacy.clientKind)
        XCTAssertFalse(decodedLegacy.isDelegated)

        XCTAssertEqual(
            SessionClientKind.classify(threadId: "thread:delegated-task:abc", adapterId: GenericClientAdapter().id),
            .t3Delegated
        )
        XCTAssertEqual(
            SessionClientKind.classify(threadId: "thread:main-1", adapterId: T3CodeClientAdapter().id),
            .t3Main
        )
        XCTAssertEqual(
            SessionClientKind.classify(threadId: nil, adapterId: T3CodeClientAdapter().id),
            .t3Main
        )
        XCTAssertEqual(
            SessionClientKind.classify(threadId: "thread:other", adapterId: GenericClientAdapter().id),
            .generic
        )

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("session-compat-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = SessionStore(directory: dir, environment: [:])
        let delegated = SessionRecord(
            sessionId: "sess_del",
            chatUUID: "chat-del-1",
            cwd: "/tmp/work",
            mountDir: nil,
            model: "Neon",
            title: "Sub",
            createdAt: 10,
            updatedAt: 20,
            turnCount: 1,
            threadId: "thread:delegated-task:sub-1",
            clientKind: .t3Delegated
        )
        store.upsert(delegated)

        // Reload from disk to verify round-trip serialization.
        let reloadedStore = SessionStore(directory: dir, environment: [:])
        let reloaded = reloadedStore.get("sess_del")
        XCTAssertEqual(reloaded?.threadId, "thread:delegated-task:sub-1")
        XCTAssertEqual(reloaded?.clientKind, .t3Delegated)
        XCTAssertEqual(reloaded?.isDelegated, true)

        // Subsequent upsert without threadId/clientKind preserves persisted identity.
        var updated = delegated
        updated.threadId = nil
        updated.clientKind = nil
        updated.turnCount = 2
        reloadedStore.upsert(updated)
        let preserved = reloadedStore.get("sess_del")
        XCTAssertEqual(preserved?.threadId, "thread:delegated-task:sub-1")
        XCTAssertEqual(preserved?.clientKind, .t3Delegated)
        XCTAssertEqual(preserved?.turnCount, 2)
    }

    // 2b. SessionStore tolerates unknown clientKind and malformed records
    func testSessionStoreToleratesUnknownClientKindAndBadRecords() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("session-tolerant-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let raw = """
        [
          {
            "sessionId": "s_unknown_kind",
            "chatUUID": "chat-unknown",
            "cwd": "/tmp/work",
            "model": "Neon",
            "title": "UnknownKind",
            "createdAt": 1,
            "updatedAt": 2,
            "turnCount": 1,
            "threadId": "thread:main-1",
            "clientKind": "future-kind-from-newer-build"
          },
          { "sessionId": "s_bad", "cwd": "/tmp/work" },
          {
            "sessionId": "s_good",
            "chatUUID": "chat-good",
            "cwd": "/tmp/work",
            "model": "Neon",
            "title": "Good",
            "createdAt": 1,
            "updatedAt": 3,
            "turnCount": 2,
            "threadId": "thread:delegated-task:1",
            "clientKind": "t3-delegated"
          }
        ]
        """
        try Data(raw.utf8).write(to: dir.appendingPathComponent("sessions.json"))

        let store = SessionStore(directory: dir, environment: [:])
        XCTAssertEqual(Set(store.all().map(\.sessionId)), ["s_unknown_kind", "s_good"])
        let unknown = store.get("s_unknown_kind")
        XCTAssertNotNil(unknown)
        XCTAssertNil(unknown?.clientKind)
        XCTAssertFalse(unknown?.isDelegated ?? true)
        XCTAssertNil(store.get("s_bad"))
        XCTAssertEqual(store.get("s_good")?.clientKind, .t3Delegated)

        // A subsequent write must preserve the valid records instead of wiping the file.
        store.upsert(SessionRecord(
            sessionId: "s_new",
            chatUUID: "",
            cwd: "/tmp/work",
            mountDir: nil,
            model: "Neon",
            title: "New",
            createdAt: 4,
            updatedAt: 4,
            turnCount: 0,
            threadId: nil,
            clientKind: .t3Main
        ))
        let reloaded = SessionStore(directory: dir, environment: [:])
        XCTAssertEqual(Set(reloaded.all().map(\.sessionId)), ["s_unknown_kind", "s_good", "s_new"])
    }

    // 2c. Two SessionStore instances merge upsert/remove through sessions.lock (flock)
    func testSessionStoreMergesAcrossInstancesWithFileLock() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("session-flock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func record(_ id: String) -> SessionRecord {
            SessionRecord(
                sessionId: id,
                chatUUID: "chat-\(id)",
                cwd: "/tmp",
                mountDir: nil,
                model: "Neon",
                title: id,
                createdAt: 1,
                updatedAt: 1,
                turnCount: 0,
                threadId: nil,
                clientKind: .generic
            )
        }

        let storeA = SessionStore(directory: dir, environment: [:])
        let storeB = SessionStore(directory: dir, environment: [:])

        // Alternating writes from two instances that each hold a stale in-memory snapshot.
        storeA.upsert(record("a1"))
        storeB.upsert(record("b1"))
        XCTAssertEqual(
            Set(SessionStore(directory: dir, environment: [:]).all().map(\.sessionId)),
            ["a1", "b1"]
        )

        storeA.remove("a1")
        storeB.upsert(record("b2"))
        XCTAssertEqual(
            Set(SessionStore(directory: dir, environment: [:]).all().map(\.sessionId)),
            ["b1", "b2"]
        )

        // Concurrent writes from both instances.
        let group = DispatchGroup()
        for index in 0..<12 {
            DispatchQueue.global().async(group: group) {
                storeA.upsert(record("a_\(index)"))
            }
            DispatchQueue.global().async(group: group) {
                storeB.upsert(record("b_\(index)"))
            }
        }
        group.wait()

        let finalStore = SessionStore(directory: dir, environment: [:])
        let expected = Set(["b1", "b2"]
            + (0..<12).map { "a_\($0)" }
            + (0..<12).map { "b_\($0)" })
        XCTAssertEqual(Set(finalStore.all().map(\.sessionId)), expected)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("sessions.lock").path))
    }

    // 3. AcpServer session/new & delayed upgrade backfill
    func testAcpServerPersistsAndBackfillsSessionIdentity() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("identity-\(UUID().uuidString)")
        let cwd = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 3a. Direct T3 delegated session on session/new
        do {
            let store = SessionStore(directory: root.appendingPathComponent("state-del"), environment: [:])
            let transport = RecordingTransport()
            let server = AcpSessionServer(
                driver: MockAgentDriver(),
                sessions: store,
                mock: false,
                transport: transport,
                environment: [:]
            )
            server.handle([
                "jsonrpc": "2.0", "id": 1, "method": "initialize",
                "params": ["protocolVersion": 1, "clientInfo": ["name": "T3 Code"]],
            ])
            server.handle([
                "jsonrpc": "2.0", "id": 2, "method": "session/new",
                "params": ["cwd": cwd.path, "threadId": "thread:delegated-task:worker-1"],
            ])
            let sid = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
            let rec = store.get(sid)
            XCTAssertEqual(rec?.threadId, "thread:delegated-task:worker-1")
            XCTAssertEqual(rec?.clientKind, .t3Delegated)
        }

        // 3b. Delayed T3 upgrade on first session/prompt backfills threadId and clientKind
        do {
            let store = SessionStore(directory: root.appendingPathComponent("state-upgrade"), environment: [:])
            let transport = RecordingTransport()
            let server = AcpSessionServer(
                driver: MockAgentDriver(),
                sessions: store,
                mock: false,
                transport: transport,
                environment: ["GEMINI_TASK_ACP_LOG": root.appendingPathComponent("upgrade.log").path]
            )
            // Initialize without clientInfo -> starts as generic
            server.handle([
                "jsonrpc": "2.0", "id": 1, "method": "initialize",
                "params": ["protocolVersion": 1],
            ])
            server.handle([
                "jsonrpc": "2.0", "id": 2, "method": "session/new",
                "params": ["cwd": cwd.path],
            ])
            let sid = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
            XCTAssertEqual(store.get(sid)?.clientKind, .generic)
            XCTAssertNil(store.get(sid)?.threadId)

            // First prompt triggers delayed T3 adapter upgrade via _meta.threadId
            server.handle([
                "jsonrpc": "2.0", "id": 3, "method": "session/prompt",
                "params": [
                    "sessionId": sid,
                    "_meta": ["threadId": "thread:delegated-task:late-1"],
                    "prompt": [["type": "text", "text": "hello"]],
                ],
            ])
            let finished = transport.waitForResponse(id: 3, timeout: 5)
            XCTAssertEqual((finished?["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")
            let updated = store.get(sid)
            XCTAssertEqual(updated?.threadId, "thread:delegated-task:late-1")
            XCTAssertEqual(updated?.clientKind, .t3Delegated)
        }
    }

    // 4. session/close full matrix
    func testSessionCloseFullMatrix() throws {
        // Policy parsing & unknown fallback
        var unknownWarnings: [String] = []
        XCTAssertEqual(RuntimeConfig.deleteOnClosePolicy(environment: [:]), .delegated)
        XCTAssertEqual(RuntimeConfig.deleteOnClosePolicy(environment: ["GEMINI_TASK_ACP_DELETE_ON_CLOSE": "OFF"]), .off)
        XCTAssertEqual(RuntimeConfig.deleteOnClosePolicy(environment: ["GEMINI_TASK_ACP_DELETE_ON_CLOSE": "All"]), .all)
        XCTAssertEqual(
            RuntimeConfig.deleteOnClosePolicy(environment: ["GEMINI_TASK_ACP_DELETE_ON_CLOSE": "weird"]) { unknownWarnings.append($0) },
            .delegated
        )
        XCTAssertEqual(unknownWarnings, ["weird"])
        XCTAssertEqual(RuntimeConfig.deleteOnCloseTimeout(environment: [:]), 8)
        XCTAssertEqual(RuntimeConfig.deleteOnCloseTimeout(environment: ["GEMINI_TASK_ACP_DELETE_ON_CLOSE_TIMEOUT": "0.5"]), 1)
        XCTAssertEqual(RuntimeConfig.deleteOnCloseTimeout(environment: ["GEMINI_TASK_ACP_DELETE_ON_CLOSE_TIMEOUT": "99"]), 30)
        XCTAssertEqual(RuntimeConfig.gcMinAge(environment: [:]), 3600)
        XCTAssertEqual(RuntimeConfig.gcMinAge(environment: ["GEMINI_TASK_ACP_GC_MIN_AGE": "0"]), 0)
        XCTAssertEqual(RuntimeConfig.gcMinAge(environment: ["GEMINI_TASK_ACP_GC_MIN_AGE": "-5"]), 3600)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("close-matrix-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        func makeStore(_ name: String, records: [SessionRecord]) -> SessionStore {
            let store = SessionStore(directory: root.appendingPathComponent(name), environment: [:])
            for r in records { store.upsert(r) }
            return store
        }

        // 4a. Default policy ("delegated"):
        // - empty chatUUID shell -> removed directly without calling deleteConversation
        // - t3Delegated -> deleted & removed from sessions.json
        // - t3Main -> NOT deleted, kept in sessions.json for session/resume
        do {
            let driver = MockAgentDriver()
            let store = makeStore("delegated", records: [
                SessionRecord(sessionId: "s_shell", chatUUID: "", cwd: "/tmp", mountDir: nil, model: "Neon", title: "", createdAt: 1, updatedAt: 1, turnCount: 0, threadId: nil, clientKind: .t3Main),
                SessionRecord(sessionId: "s_del", chatUUID: "chat-del", cwd: "/tmp", mountDir: nil, model: "Neon", title: "", createdAt: 1, updatedAt: 1, turnCount: 1, threadId: "thread:delegated-task:1", clientKind: .t3Delegated),
                SessionRecord(sessionId: "s_main", chatUUID: "chat-main", cwd: "/tmp", mountDir: nil, model: "Neon", title: "", createdAt: 1, updatedAt: 1, turnCount: 1, threadId: "thread:main-1", clientKind: .t3Main),
            ])
            let transport = RecordingTransport()
            let server = AcpSessionServer(driver: driver, sessions: store, mock: false, transport: transport, environment: [:])
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])

            server.handle(["jsonrpc": "2.0", "id": 2, "method": "session/close", "params": ["sessionId": "s_shell"]])
            let closeShell = transport.waitForResponse(id: 2, timeout: 2)
            XCTAssertNotNil(closeShell)
            XCTAssertNil(closeShell?["error"])
            XCTAssertNil(store.get("s_shell"))
            XCTAssertEqual(driver.recordedDeletedChatUUIDs(), [])

            server.handle(["jsonrpc": "2.0", "id": 3, "method": "session/close", "params": ["sessionId": "s_del"]])
            let closeDel = transport.waitForResponse(id: 3, timeout: 2)
            XCTAssertNotNil(closeDel)
            XCTAssertNil(closeDel?["error"])
            XCTAssertNil(store.get("s_del"))
            XCTAssertEqual(driver.recordedDeletedChatUUIDs(), ["chat-del"])

            server.handle(["jsonrpc": "2.0", "id": 4, "method": "session/close", "params": ["sessionId": "s_main"]])
            let closeMain = transport.waitForResponse(id: 4, timeout: 2)
            XCTAssertNotNil(closeMain)
            XCTAssertNil(closeMain?["error"])
            XCTAssertNotNil(store.get("s_main"))
            XCTAssertEqual(driver.recordedDeletedChatUUIDs(), ["chat-del"])

            // Main session remains resumable
            server.handle(["jsonrpc": "2.0", "id": 5, "method": "session/resume", "params": ["sessionId": "s_main"]])
            XCTAssertNil(transport.response(id: 5)?["error"])
        }

        // 4b. Policy "off": delegated chat is NOT deleted and stays in sessions.json
        do {
            let driver = MockAgentDriver()
            let store = makeStore("off", records: [
                SessionRecord(sessionId: "s_del", chatUUID: "chat-del", cwd: "/tmp", mountDir: nil, model: "Neon", title: "", createdAt: 1, updatedAt: 1, turnCount: 1, threadId: "thread:delegated-task:1", clientKind: .t3Delegated),
            ])
            let transport = RecordingTransport()
            let server = AcpSessionServer(
                driver: driver,
                sessions: store,
                mock: false,
                transport: transport,
                environment: ["GEMINI_TASK_ACP_DELETE_ON_CLOSE": "off"]
            )
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "session/close", "params": ["sessionId": "s_del"]])
            XCTAssertNil(transport.response(id: 1)?["error"])
            XCTAssertEqual(driver.recordedDeletedChatUUIDs(), [])
            XCTAssertNotNil(store.get("s_del"))
        }

        // 4c. Policy "all": main chat IS deleted and removed
        do {
            let driver = MockAgentDriver()
            let store = makeStore("all", records: [
                SessionRecord(sessionId: "s_main", chatUUID: "chat-main", cwd: "/tmp", mountDir: nil, model: "Neon", title: "", createdAt: 1, updatedAt: 1, turnCount: 1, threadId: "thread:main-1", clientKind: .t3Main),
            ])
            let transport = RecordingTransport()
            let server = AcpSessionServer(
                driver: driver,
                sessions: store,
                mock: false,
                transport: transport,
                environment: ["GEMINI_TASK_ACP_DELETE_ON_CLOSE": "all"]
            )
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "session/close", "params": ["sessionId": "s_main"]])
            let closeAll = transport.waitForResponse(id: 1, timeout: 2)
            XCTAssertNotNil(closeAll)
            XCTAssertNil(closeAll?["error"])
            XCTAssertEqual(driver.recordedDeletedChatUUIDs(), ["chat-main"])
            XCTAssertNil(store.get("s_main"))
        }

        // 4d. Delete failure keeps record in sessions.json for gc-chats and does NOT return JSON-RPC error
        do {
            let driver = MockAgentDriver()
            driver.setMockDeleteResult(false)
            let store = makeStore("fail", records: [
                SessionRecord(sessionId: "s_del", chatUUID: "chat-fail", cwd: "/tmp", mountDir: nil, model: "Neon", title: "", createdAt: 1, updatedAt: 1, turnCount: 1, threadId: "thread:delegated-task:fail", clientKind: .t3Delegated),
            ])
            let transport = RecordingTransport()
            let server = AcpSessionServer(driver: driver, sessions: store, mock: false, transport: transport, environment: [:])
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "session/close", "params": ["sessionId": "s_del"]])
            let closeFail = transport.waitForResponse(id: 1, timeout: 2)
            XCTAssertNotNil(closeFail)
            XCTAssertNil(closeFail?["error"])
            XCTAssertNotNil(closeFail?["result"])
            XCTAssertEqual(driver.recordedDeletedChatUUIDs(), ["chat-fail"])
            XCTAssertNotNil(store.get("s_del"))
        }
    }

    // 4e. Active turn: cancel then delete before responding to session/close
    func testSessionCloseDuringActiveTurnCancelsThenDeletes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("close-active-\(UUID().uuidString)")
        let cwd = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        final class BlockingDeleteDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.02
            private let lock = NSLock()
            private var observed = false
            private var events: [String] = []
            let sawObservation = DispatchSemaphore(value: 0)
            let releaseObservation = DispatchSemaphore(value: 0)

            func recordedEvents() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return events
            }

            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                existingChatUUID.isEmpty ? "chat-active-del" : existingChatUUID
            }
            func observation(chatUUID: String) -> TurnObservation {
                lock.lock()
                let first = !observed
                observed = true
                lock.unlock()
                if first {
                    sawObservation.signal()
                    _ = releaseObservation.wait(timeout: .now() + 5)
                }
                return TurnObservation(markdown: "working", stopVisible: true, byteSize: 7, replyFromDB: true, dbCompletion: .streaming)
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult { .success }
            func stopConversation(chatUUID: String) -> Bool {
                lock.lock()
                events.append("stop:\(chatUUID)")
                lock.unlock()
                return true
            }
            func deleteConversation(chatUUID: String, timeout: TimeInterval) -> Bool {
                lock.lock()
                events.append("delete:\(chatUUID)")
                lock.unlock()
                return true
            }
            func releaseSession(chatUUID: String) {
                lock.lock()
                events.append("release:\(chatUUID)")
                lock.unlock()
            }
        }

        let driver = BlockingDeleteDriver()
        let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
        let transport = RecordingTransport()
        let server = AcpSessionServer(
            driver: driver,
            sessions: store,
            mock: false,
            transport: transport,
            environment: ["GEMINI_TASK_ACP_LOG": root.appendingPathComponent("active.log").path]
        )
        server.handle([
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": ["protocolVersion": 1, "clientInfo": ["name": "T3 Code"]],
        ])
        server.handle([
            "jsonrpc": "2.0", "id": 2, "method": "session/new",
            "params": ["cwd": cwd.path, "threadId": "thread:delegated-task:active"],
        ])
        let sid = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
        server.handle([
            "jsonrpc": "2.0", "id": 3, "method": "session/prompt",
            "params": ["sessionId": sid, "prompt": [["type": "text", "text": "go"]]],
        ])
        XCTAssertEqual(driver.sawObservation.wait(timeout: .now() + 3), .success)

        // Close while turn is running -> must cancel, wait for turn exit, then delete & remove
        server.handle(["jsonrpc": "2.0", "id": 4, "method": "session/close", "params": ["sessionId": sid]])
        XCTAssertFalse(driver.recordedEvents().contains("delete:chat-active-del"))
        driver.releaseObservation.signal()

        let promptResp = transport.waitForResponse(id: 3, timeout: 3)
        XCTAssertEqual((promptResp?["result"] as? [String: Any])?["stopReason"] as? String, "cancelled")
        let closeResp = transport.waitForResponse(id: 4, timeout: 3)
        XCTAssertNotNil(closeResp)
        XCTAssertNil(closeResp?["error"])

        let events = driver.recordedEvents()
        let stopIdx = events.firstIndex(of: "stop:chat-active-del")
        let deleteIdx = events.firstIndex(of: "delete:chat-active-del")
        let releaseIdx = events.firstIndex(of: "release:chat-active-del")
        XCTAssertNotNil(stopIdx)
        XCTAssertNotNil(deleteIdx)
        XCTAssertNotNil(releaseIdx)
        if let s = stopIdx, let d = deleteIdx, let r = releaseIdx {
            XCTAssertTrue(s < d && d < r, "expected stop < delete < release, got \(events)")
        }
        XCTAssertNil(store.get(sid))
    }

    // 4f. Notification form of session/close (without id)
    func testSessionCloseNotificationWithoutID() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("close-notif-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let driver = MockAgentDriver()
        let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
        store.upsert(SessionRecord(
            sessionId: "s_notif",
            chatUUID: "chat-notif",
            cwd: "/tmp",
            mountDir: nil,
            model: "Neon",
            title: "",
            createdAt: 1,
            updatedAt: 1,
            turnCount: 1,
            threadId: "thread:delegated-task:notif",
            clientKind: .t3Delegated
        ))
        let transport = RecordingTransport()
        let server = AcpSessionServer(driver: driver, sessions: store, mock: false, transport: transport, environment: [:])
        server.handle(["jsonrpc": "2.0", "method": "session/close", "params": ["sessionId": "s_notif"]])
        let notifDeadline = Date().addingTimeInterval(2)
        while Date() < notifDeadline && store.get("s_notif") != nil {
            usleep(10_000)
        }
        XCTAssertEqual(driver.recordedDeletedChatUUIDs(), ["chat-notif"])
        XCTAssertNil(store.get("s_notif"))
    }

    // 4g. Repeated session/close is idempotent; unknown sessionId does not error;
    // non-UI close responds immediately even while another session's turn is queued/running.
    func testSessionCloseIdempotentUnknownAndFastPath() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("close-fast-\(UUID().uuidString)")
        let cwd = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        do {
            let driver = MockAgentDriver()
            let store = SessionStore(directory: root.appendingPathComponent("idem"), environment: [:])
            store.upsert(SessionRecord(
                sessionId: "s_del",
                chatUUID: "chat-idem",
                cwd: "/tmp",
                mountDir: nil,
                model: "Neon",
                title: "",
                createdAt: 1,
                updatedAt: 1,
                turnCount: 1,
                threadId: "thread:delegated-task:idem",
                clientKind: .t3Delegated
            ))
            let transport = RecordingTransport()
            let server = AcpSessionServer(driver: driver, sessions: store, mock: false, transport: transport, environment: [:])

            server.handle(["jsonrpc": "2.0", "id": 1, "method": "session/close", "params": ["sessionId": "s_del"]])
            let first = transport.waitForResponse(id: 1, timeout: 2)
            XCTAssertNotNil(first)
            XCTAssertNil(first?["error"])
            XCTAssertNil(store.get("s_del"))
            XCTAssertEqual(driver.recordedDeletedChatUUIDs(), ["chat-idem"])

            server.handle(["jsonrpc": "2.0", "id": 2, "method": "session/close", "params": ["sessionId": "s_del"]])
            let second = transport.waitForResponse(id: 2, timeout: 2)
            XCTAssertNotNil(second)
            XCTAssertNil(second?["error"])
            XCTAssertEqual(driver.recordedDeletedChatUUIDs(), ["chat-idem"])

            server.handle(["jsonrpc": "2.0", "id": 3, "method": "session/close", "params": ["sessionId": "s_unknown"]])
            let unknown = transport.waitForResponse(id: 3, timeout: 2)
            XCTAssertNotNil(unknown)
            XCTAssertNil(unknown?["error"])
            XCTAssertNotNil(unknown?["result"])
        }

        do {
            final class BlockingTurnDriver: AgentDriver {
                let pollInterval: TimeInterval = 0.02
                let sawObservation = DispatchSemaphore(value: 0)
                let releaseObservation = DispatchSemaphore(value: 0)
                private let lock = NSLock()
                private var observed = false
                private var deleted: [String] = []

                func deletedChats() -> [String] {
                    lock.lock()
                    defer { lock.unlock() }
                    return deleted
                }
                func health() -> EnvironmentReport { EnvironmentReport() }
                func currentModelName() -> String? { "Neon" }
                func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                    existingChatUUID.isEmpty ? "chat-blocked" : existingChatUUID
                }
                func observation(chatUUID: String) -> TurnObservation {
                    lock.lock()
                    let first = !observed
                    observed = true
                    lock.unlock()
                    if first {
                        sawObservation.signal()
                        _ = releaseObservation.wait(timeout: .now() + 5)
                    }
                    return TurnObservation(markdown: "working", stopVisible: true, byteSize: 7, replyFromDB: true, dbCompletion: .streaming)
                }
                func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult { .success }
                func stopConversation(chatUUID: String) -> Bool { true }
                func deleteConversation(chatUUID: String, timeout: TimeInterval) -> Bool {
                    lock.lock()
                    deleted.append(chatUUID)
                    lock.unlock()
                    return true
                }
            }

            let driver = BlockingTurnDriver()
            let store = SessionStore(directory: root.appendingPathComponent("fastpath"), environment: [:])
            let transport = RecordingTransport()
            let server = AcpSessionServer(
                driver: driver,
                sessions: store,
                mock: false,
                transport: transport,
                environment: ["GEMINI_TASK_ACP_LOG": root.appendingPathComponent("fastpath.log").path]
            )
            server.handle([
                "jsonrpc": "2.0", "id": 1, "method": "initialize",
                "params": ["protocolVersion": 1, "clientInfo": ["name": "T3 Code"]],
            ])
            server.handle([
                "jsonrpc": "2.0", "id": 2, "method": "session/new",
                "params": ["cwd": cwd.path, "threadId": "thread:delegated-task:blocked"],
            ])
            let blockedSid = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
            XCTAssertFalse(blockedSid.isEmpty)

            store.upsert(SessionRecord(
                sessionId: "s_shell",
                chatUUID: "",
                cwd: "/tmp",
                mountDir: nil,
                model: "Neon",
                title: "",
                createdAt: 1,
                updatedAt: 1,
                turnCount: 0,
                threadId: nil,
                clientKind: .t3Main
            ))

            server.handle([
                "jsonrpc": "2.0", "id": 3, "method": "session/prompt",
                "params": ["sessionId": blockedSid, "prompt": [["type": "text", "text": "go"]]],
            ])
            XCTAssertEqual(driver.sawObservation.wait(timeout: .now() + 3), .success)

            let started = Date()
            server.handle(["jsonrpc": "2.0", "id": 4, "method": "session/close", "params": ["sessionId": "s_shell"]])
            let fastResp = transport.waitForResponse(id: 4, timeout: 1)
            let elapsed = Date().timeIntervalSince(started)
            XCTAssertNotNil(fastResp, "non-UI close must not queue behind an unrelated active turn")
            XCTAssertNil(fastResp?["error"])
            XCTAssertTrue(elapsed < 0.8, "fast path took \(elapsed)s")
            XCTAssertNil(store.get("s_shell"))
            XCTAssertEqual(driver.deletedChats(), [])

            driver.releaseObservation.signal()
            _ = transport.waitForResponse(id: 3, timeout: 3)
        }
    }

    // 4h. Total close budget covers waiting for the active turn + AX delete.
    // When the budget is exhausted, skip AX delete, release the driver, and keep the record for GC.
    func testSessionCloseBudgetExhaustedSkipsDeleteAndKeepsRecord() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("close-budget-\(UUID().uuidString)")
        let cwd = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        final class SlowTurnDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.02
            let sawObservation = DispatchSemaphore(value: 0)
            let releaseObservation = DispatchSemaphore(value: 0)
            private let lock = NSLock()
            private var observed = false
            private var deleted: [String] = []
            private var released: [String] = []

            func deletedChats() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return deleted
            }
            func releasedChats() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return released
            }
            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                existingChatUUID.isEmpty ? "chat-slow" : existingChatUUID
            }
            func observation(chatUUID: String) -> TurnObservation {
                lock.lock()
                let first = !observed
                observed = true
                lock.unlock()
                if first {
                    sawObservation.signal()
                    _ = releaseObservation.wait(timeout: .now() + 5)
                }
                return TurnObservation(markdown: "working", stopVisible: true, byteSize: 7, replyFromDB: true, dbCompletion: .streaming)
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult { .success }
            func stopConversation(chatUUID: String) -> Bool { true }
            func deleteConversation(chatUUID: String, timeout: TimeInterval) -> Bool {
                lock.lock()
                deleted.append(chatUUID)
                lock.unlock()
                return true
            }
            func releaseSession(chatUUID: String) {
                lock.lock()
                released.append(chatUUID)
                lock.unlock()
            }
        }

        let driver = SlowTurnDriver()
        let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
        let transport = RecordingTransport()
        let server = AcpSessionServer(
            driver: driver,
            sessions: store,
            mock: false,
            transport: transport,
            environment: [
                "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("slow.log").path,
                "GEMINI_TASK_ACP_DELETE_ON_CLOSE_TIMEOUT": "1",
            ]
        )
        server.handle([
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": ["protocolVersion": 1, "clientInfo": ["name": "T3 Code"]],
        ])
        server.handle([
            "jsonrpc": "2.0", "id": 2, "method": "session/new",
            "params": ["cwd": cwd.path, "threadId": "thread:delegated-task:slow"],
        ])
        let sid = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
        XCTAssertFalse(sid.isEmpty)
        server.handle([
            "jsonrpc": "2.0", "id": 3, "method": "session/prompt",
            "params": ["sessionId": sid, "prompt": [["type": "text", "text": "go"]]],
        ])
        XCTAssertEqual(driver.sawObservation.wait(timeout: .now() + 3), .success)

        server.handle(["jsonrpc": "2.0", "id": 4, "method": "session/close", "params": ["sessionId": sid]])
        // Let the shared close budget expire while the turn is still finishing.
        usleep(1_100_000)
        driver.releaseObservation.signal()
        _ = transport.waitForResponse(id: 3, timeout: 3)
        let closeResp = transport.waitForResponse(id: 4, timeout: 3)
        XCTAssertNotNil(closeResp)
        XCTAssertNil(closeResp?["error"])
        XCTAssertEqual(driver.deletedChats(), [], "budget exhaustion must skip AX delete")
        XCTAssertEqual(driver.releasedChats(), ["chat-slow"])
        XCTAssertNotNil(store.get(sid), "record must be kept for gc-chats")
    }

    // 5. gc-chats full scenarios
    func testGCChatsFullScenarios() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gc-chats-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let now: TimeInterval = 10_000
        let oldTime: TimeInterval = now - 7200
        let recentTime: TimeInterval = now - 60

        func seedStore(_ name: String) -> SessionStore {
            let store = SessionStore(directory: root.appendingPathComponent(name), environment: [:])
            let records: [SessionRecord] = [
                // 1. Expired empty shell -> eligible in both modes
                SessionRecord(sessionId: "s_empty_old", chatUUID: "", cwd: "/tmp", mountDir: nil, model: "Neon", title: "", createdAt: oldTime, updatedAt: oldTime, turnCount: 0, threadId: nil, clientKind: .t3Main),
                // 2. Active empty shell -> skipped by --older-than
                SessionRecord(sessionId: "s_empty_active", chatUUID: "", cwd: "/tmp", mountDir: nil, model: "Neon", title: "", createdAt: recentTime, updatedAt: recentTime, turnCount: 0, threadId: nil, clientKind: .t3Delegated),
                // 3. Expired delegated chat still in DB -> live-chat
                SessionRecord(sessionId: "s_del_live_1", chatUUID: "chat-del-live", cwd: "/tmp", mountDir: nil, model: "Neon", title: "", createdAt: oldTime, updatedAt: oldTime, turnCount: 1, threadId: "thread:delegated-task:1", clientKind: .t3Delegated),
                // 4. Duplicate session pointing to same delegated chat -> deduplicated AX delete
                SessionRecord(sessionId: "s_del_live_dup", chatUUID: "chat-del-live", cwd: "/tmp", mountDir: nil, model: "Neon", title: "", createdAt: oldTime, updatedAt: oldTime, turnCount: 1, threadId: "thread:delegated-task:1", clientKind: .t3Delegated),
                // 5. Expired delegated chat already missing in DB -> stale-registry (no AX)
                SessionRecord(sessionId: "s_del_stale", chatUUID: "chat-del-missing", cwd: "/tmp", mountDir: nil, model: "Neon", title: "", createdAt: oldTime, updatedAt: oldTime, turnCount: 1, threadId: "thread:delegated-task:2", clientKind: .t3Delegated),
                // 6. Expired delegated chat whose delete will fail -> kept in sessions.json
                SessionRecord(sessionId: "s_del_fail", chatUUID: "chat-del-fail", cwd: "/tmp", mountDir: nil, model: "Neon", title: "", createdAt: oldTime, updatedAt: oldTime, turnCount: 1, threadId: "thread:delegated-task:3", clientKind: .t3Delegated),
                // 7. Expired main thread -> protected under --delegated-only, eligible under --all
                SessionRecord(sessionId: "s_main_old", chatUUID: "chat-main-old", cwd: "/tmp", mountDir: nil, model: "Neon", title: "", createdAt: oldTime, updatedAt: oldTime, turnCount: 2, threadId: "thread:main-1", clientKind: .t3Main),
                // 8. Expired untagged legacy record -> protected under --delegated-only, eligible under --all
                SessionRecord(sessionId: "s_legacy_old", chatUUID: "chat-legacy-old", cwd: "/tmp", mountDir: nil, model: "Neon", title: "", createdAt: oldTime, updatedAt: oldTime, turnCount: 2, threadId: nil, clientKind: nil),
            ]
            for r in records { store.upsert(r) }
            return store
        }

        let liveDB: Set<String> = ["chat-del-live", "chat-del-fail", "chat-main-old", "chat-legacy-old"]

        // 5a. Dry-run: zero side effects
        do {
            let store = seedStore("dryrun")
            var deletedCalls: [String] = []
            var stdout = Data()
            let code = GCChatsCommand.run(
                ["--json"],
                sessions: store,
                environment: [:],
                now: now,
                chatExists: { liveDB.contains($0) },
                deleteChat: { deletedCalls.append($0); return true },
                writeStdout: { stdout.append($0) }
            )
            XCTAssertEqual(code, 0)
            XCTAssertEqual(deletedCalls, [])
            XCTAssertEqual(store.all().count, 8)
            guard let obj = (try? JSONSerialization.jsonObject(with: stdout)) as? [String: Any] else {
                XCTAssertTrue(false, "expected json object")
                return
            }
            XCTAssertEqual(obj["mode"] as? String, "dry-run")
            XCTAssertEqual(obj["scope"] as? String, "delegated-only")
            XCTAssertEqual(obj["emptyShellCount"] as? Int, 1)
            XCTAssertEqual(obj["staleRegistryCount"] as? Int, 1)
            XCTAssertEqual(obj["liveChatCount"] as? Int, 2) // chat-del-live (deduped) + chat-del-fail
            XCTAssertEqual(obj["skippedRecentCount"] as? Int, 1)
            XCTAssertEqual(obj["skippedUntaggedCount"] as? Int, 1)
            XCTAssertEqual(obj["skippedNonDelegatedCount"] as? Int, 1)
        }

        // 5b. --apply under default --delegated-only: dedups live delete, cleans empty + stale, preserves active/main/legacy/failed
        do {
            let store = seedStore("apply-delegated")
            var deletedCalls: [String] = []
            var stdout = Data()
            let code = GCChatsCommand.run(
                ["--apply", "--json"],
                sessions: store,
                environment: [:],
                now: now,
                chatExists: { liveDB.contains($0) },
                deleteChat: { uuid in
                    deletedCalls.append(uuid)
                    return uuid != "chat-del-fail"
                },
                writeStdout: { stdout.append($0) }
            )
            XCTAssertEqual(code, 1) // 1 failure (chat-del-fail)
            XCTAssertEqual(Set(deletedCalls), Set(["chat-del-live", "chat-del-fail"]))
            XCTAssertEqual(deletedCalls.count, 2) // chat-del-live deleted only once despite 2 records
            XCTAssertNil(store.get("s_empty_old"))
            XCTAssertNil(store.get("s_del_live_1"))
            XCTAssertNil(store.get("s_del_live_dup"))
            XCTAssertNil(store.get("s_del_stale"))
            XCTAssertNotNil(store.get("s_empty_active"))
            XCTAssertNotNil(store.get("s_del_fail"))
            XCTAssertNotNil(store.get("s_main_old"))
            XCTAssertNotNil(store.get("s_legacy_old"))

            guard let obj = (try? JSONSerialization.jsonObject(with: stdout)) as? [String: Any] else {
                XCTAssertTrue(false, "expected json object")
                return
            }
            XCTAssertEqual(obj["deletedShellCount"] as? Int, 1)
            XCTAssertEqual(obj["deletedStaleRegistryCount"] as? Int, 1)
            XCTAssertEqual(obj["deletedChatCount"] as? Int, 1)
            XCTAssertEqual(obj["failedCount"] as? Int, 1)
        }

        // 5c. --apply --all: also covers main & untagged legacy, still respects --older-than
        do {
            let store = seedStore("apply-all")
            var deletedCalls: [String] = []
            let code = GCChatsCommand.run(
                ["--apply", "--all", "--older-than", "3600"],
                sessions: store,
                environment: [:],
                now: now,
                chatExists: { liveDB.contains($0) },
                deleteChat: { uuid in
                    deletedCalls.append(uuid)
                    return true
                },
                writeStdout: { _ in }
            )
            XCTAssertEqual(code, 0)
            XCTAssertEqual(Set(deletedCalls), Set(["chat-del-live", "chat-del-fail", "chat-main-old", "chat-legacy-old"]))
            XCTAssertEqual(store.all().map(\.sessionId), ["s_empty_active"])
        }

        // 5d. Invalid arguments return exit code 2
        do {
            let store = seedStore("invalid")
            XCTAssertEqual(
                GCChatsCommand.run(["--delegated-only", "--all"], sessions: store, now: now, chatExists: { _ in false }, deleteChat: { _ in true }, writeStdout: { _ in }),
                2
            )
            XCTAssertEqual(
                GCChatsCommand.run(["--older-than", "-10"], sessions: store, now: now, chatExists: { _ in false }, deleteChat: { _ in true }, writeStdout: { _ in }),
                2
            )
            XCTAssertEqual(
                GCChatsCommand.run(["--bogus"], sessions: store, now: now, chatExists: { _ in false }, deleteChat: { _ in true }, writeStdout: { _ in }),
                2
            )
        }
    }

    // 5e. gc-chats --help exit 0 and read-only DB error safety
    func testGCChatsHelpAndReadOnlyDBFailure() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gc-chats-edge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let now: TimeInterval = 10_000
        let old: TimeInterval = now - 7200

        // --help / -h exit 0 without touching sessions or deleting chats.
        do {
            let store = SessionStore(directory: root.appendingPathComponent("help"), environment: [:])
            store.upsert(SessionRecord(
                sessionId: "s1",
                chatUUID: "c1",
                cwd: "/tmp",
                mountDir: nil,
                model: "Neon",
                title: "",
                createdAt: old,
                updatedAt: old,
                turnCount: 1,
                threadId: "thread:delegated-task:1",
                clientKind: .t3Delegated
            ))
            for flag in ["--help", "-h"] {
                var stdout = Data()
                var deleteCalled = false
                let code = GCChatsCommand.run(
                    [flag],
                    sessions: store,
                    environment: [:],
                    now: now,
                    chatExists: { _ in true },
                    deleteChat: { _ in deleteCalled = true; return true },
                    writeStdout: { stdout.append($0) }
                )
                XCTAssertEqual(code, 0)
                XCTAssertTrue(String(decoding: stdout, as: UTF8.self).contains("gc-chats"))
                XCTAssertFalse(deleteCalled)
                XCTAssertNotNil(store.get("s1"))
            }
        }

        // Read-only DB error: --apply reports failure, skips AX delete, and keeps sessions.json.
        do {
            let dir = root.appendingPathComponent("db-error")
            let store = SessionStore(directory: dir, environment: [:])
            store.upsert(SessionRecord(
                sessionId: "s_live",
                chatUUID: "c_live",
                cwd: "/tmp",
                mountDir: nil,
                model: "Neon",
                title: "",
                createdAt: old,
                updatedAt: old,
                turnCount: 1,
                threadId: "thread:delegated-task:1",
                clientKind: .t3Delegated
            ))
            var stdout = Data()
            var deleted: [String] = []
            let code = GCChatsCommand.run(
                ["--apply", "--json"],
                sessions: store,
                environment: [:],
                now: now,
                chatExists: { _ in throw DriverError(message: "db unavailable") },
                deleteChat: { deleted.append($0); return true },
                writeStdout: { stdout.append($0) }
            )
            XCTAssertEqual(code, 1)
            XCTAssertEqual(deleted, [])
            XCTAssertNotNil(store.get("s_live"))
            let reloaded = SessionStore(directory: dir, environment: [:])
            XCTAssertEqual(reloaded.all().map(\.sessionId), ["s_live"])
            let obj = (try? JSONSerialization.jsonObject(with: stdout)) as? [String: Any]
            XCTAssertEqual(obj?["failedCount"] as? Int, 1)
        }
    }

    // 5e. Doctor read-only cleanup summary
    func testDoctorReadOnlySessionCleanupSummary() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("doctor-cleanup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let now: TimeInterval = 10_000
        let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
        store.upsert(SessionRecord(sessionId: "s1", chatUUID: "", cwd: "/tmp", mountDir: nil, model: "Neon", title: "", createdAt: 100, updatedAt: 100, turnCount: 0, threadId: nil, clientKind: .t3Main))
        store.upsert(SessionRecord(sessionId: "s2", chatUUID: "c_del", cwd: "/tmp", mountDir: nil, model: "Neon", title: "", createdAt: 100, updatedAt: 100, turnCount: 1, threadId: "thread:delegated-task:1", clientKind: .t3Delegated))
        store.upsert(SessionRecord(sessionId: "s3", chatUUID: "c_main", cwd: "/tmp", mountDir: nil, model: "Neon", title: "", createdAt: 100, updatedAt: 100, turnCount: 1, threadId: "thread:main-1", clientKind: .t3Main))
        store.upsert(SessionRecord(sessionId: "s4", chatUUID: "c_recent", cwd: "/tmp", mountDir: nil, model: "Neon", title: "", createdAt: now - 30, updatedAt: now - 30, turnCount: 1, threadId: "thread:delegated-task:2", clientKind: .t3Delegated))
        store.upsert(SessionRecord(sessionId: "s5", chatUUID: "c_gone", cwd: "/tmp", mountDir: nil, model: "Neon", title: "", createdAt: 100, updatedAt: 100, turnCount: 1, threadId: "thread:delegated-task:3", clientKind: .t3Delegated))

        let liveChats: Set<String> = ["c_del", "c_main"]
        let cleanup = GCChatsCommand.inspectReclaimable(
            sessions: store,
            now: now,
            minAge: 3600,
            chatExists: { liveChats.contains($0) }
        )
        XCTAssertEqual(cleanup.totalSessions, 5)
        XCTAssertEqual(cleanup.reclaimableEmptyShells, 1)
        XCTAssertEqual(cleanup.staleRegistryCount, 1)
        XCTAssertEqual(cleanup.reclaimableDelegatedChats, 1)
        XCTAssertEqual(cleanup.unverifiedDelegatedChats, 0)
        XCTAssertTrue(cleanup.dbReadable)
        XCTAssertEqual(cleanup.reclaimableTotal, 3)
        XCTAssertTrue(cleanup.text().contains("gc-chats"))
        XCTAssertTrue(cleanup.text().contains("DB 已消失"))

        // DB unreadable: degrade safely and say so in the text.
        let degraded = GCChatsCommand.inspectReclaimable(
            sessions: store,
            now: now,
            minAge: 3600,
            chatExists: { _ in throw DriverError(message: "db unavailable") }
        )
        XCTAssertFalse(degraded.dbReadable)
        XCTAssertEqual(degraded.unverifiedDelegatedChats, 2)
        XCTAssertTrue(degraded.text().contains("只读 DB 不可读"))

        var stdout = Data()
        let code = DoctorCommand.run(
            ["--json"],
            healthProvider: {
                var r = EnvironmentReport()
                r.accessibilityTrusted = true
                r.geminiInstalled = true
                r.geminiRunning = true
                r.mainWindow = true
                r.storeReadable = true
                return r
            },
            decryptCheckProvider: {
                DecryptCheckReport(
                    ok: true,
                    mode: "db",
                    storePath: "",
                    keystoreState: "ok",
                    loadedKeyVersions: [],
                    topLevelVarints: [:]
                )
            },
            sessionCleanupProvider: { cleanup },
            writeStdout: { stdout.append($0) }
        )
        XCTAssertEqual(code, 0)
        guard let obj = (try? JSONSerialization.jsonObject(with: stdout)) as? [String: Any] else {
            XCTAssertTrue(false, "expected json object")
            return
        }
        let cleanupObj = obj["sessionCleanup"] as? [String: Any]
        XCTAssertEqual(cleanupObj?["reclaimableEmptyShells"] as? Int, 1)
        XCTAssertEqual(cleanupObj?["staleRegistryCount"] as? Int, 1)
        XCTAssertEqual(cleanupObj?["reclaimableDelegatedChats"] as? Int, 1)
        XCTAssertEqual(cleanupObj?["reclaimableTotal"] as? Int, 3)
        XCTAssertEqual(cleanupObj?["dbReadable"] as? Bool, true)
        // Store must remain completely untouched
        XCTAssertEqual(store.all().count, 5)
    }

    // 5f. ChatStoreReader.chatExists read-only query
    func testChatStoreReaderChatExists() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("exists-\(UUID().uuidString).store")
        defer { try? FileManager.default.removeItem(at: url) }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
        CREATE TABLE ZCHATINFOSTOREDMODEL (ZCHATUUID TEXT, ZROBINCONVERSATIONID TEXT, ZENCRYPTEDPROTOBYTES BLOB);
        INSERT INTO ZCHATINFOSTOREDMODEL VALUES ('c_present', '', NULL);
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        let reader = try ChatStoreReader(path: url.path)
        XCTAssertTrue(try reader.chatExists(chatUUID: "c_present"))
        XCTAssertFalse(try reader.chatExists(chatUUID: "c_absent"))
        XCTAssertFalse(try reader.chatExists(chatUUID: "   "))
    }

    // 6. GeminiUICatalog EN/ZH delete menu & confirm sheet button matching
    func testGeminiUICatalogDeleteMatching() {
        // Context menu item matching
        XCTAssertTrue(GeminiUICatalog.isDeleteMenuItem(identifier: "performAction", title: "Delete", description: ""))
        XCTAssertTrue(GeminiUICatalog.isDeleteMenuItem(identifier: "performAction", title: "删除", description: ""))
        XCTAssertTrue(GeminiUICatalog.isDeleteMenuItem(identifier: "  performAction  ", title: "Delete", description: ""))
        XCTAssertTrue(GeminiUICatalog.isDeleteMenuItem(identifier: "", title: "", description: "Delete"))
        XCTAssertFalse(GeminiUICatalog.isDeleteMenuItem(identifier: "performAction", title: "Rename", description: ""))
        XCTAssertFalse(GeminiUICatalog.isDeleteMenuItem(identifier: "performAction", title: "Pin", description: ""))
        XCTAssertFalse(GeminiUICatalog.isDeleteMenuItem(identifier: "performAction", title: "Delete all", description: ""))
        XCTAssertFalse(GeminiUICatalog.isDeleteMenuItem(identifier: "otherAction", title: "Delete", description: "Delete"))
        XCTAssertFalse(GeminiUICatalog.isDeleteMenuItem(identifier: "delete", title: "Delete", description: ""))

        // Confirm sheet title matching
        XCTAssertTrue(GeminiUICatalog.isDeleteConfirmSheetTitle("Delete this chat?"))
        XCTAssertTrue(GeminiUICatalog.isDeleteConfirmSheetTitle("Delete this task?"))
        XCTAssertTrue(GeminiUICatalog.isDeleteConfirmSheetTitle("要删除此对话吗？"))
        XCTAssertTrue(GeminiUICatalog.isDeleteConfirmSheetTitle("要删除此任务吗？"))
        XCTAssertFalse(GeminiUICatalog.isDeleteConfirmSheetTitle("Rename this chat"))
        XCTAssertFalse(GeminiUICatalog.isDeleteConfirmSheetTitle("Stop task?"))

        // Confirm vs Cancel button matching: action-button-2 / Cancel / 取消 MUST NEVER match confirm!
        XCTAssertTrue(GeminiUICatalog.isDeleteConfirmButton(identifier: "action-button-1", title: "", description: "Delete"))
        XCTAssertTrue(GeminiUICatalog.isDeleteConfirmButton(identifier: "action-button-1", title: "删除", description: ""))
        XCTAssertTrue(GeminiUICatalog.isDeleteConfirmButton(identifier: "", title: "Delete", description: ""))
        XCTAssertTrue(GeminiUICatalog.isDeleteConfirmButton(identifier: "", title: "", description: "删除"))

        XCTAssertTrue(GeminiUICatalog.isDeleteCancelButton(identifier: "action-button-2", title: "", description: "Cancel"))
        XCTAssertTrue(GeminiUICatalog.isDeleteCancelButton(identifier: "action-button-2", title: "取消", description: ""))
        XCTAssertFalse(GeminiUICatalog.isDeleteConfirmButton(identifier: "action-button-2", title: "Cancel", description: "Cancel"))
        XCTAssertFalse(GeminiUICatalog.isDeleteConfirmButton(identifier: "action-button-2", title: "Delete", description: "Delete"))
        XCTAssertFalse(GeminiUICatalog.isDeleteConfirmButton(identifier: "action-button-1", title: "Cancel", description: "Cancel"))
        XCTAssertFalse(GeminiUICatalog.isDeleteConfirmButton(identifier: "", title: "取消", description: ""))
    }
}
