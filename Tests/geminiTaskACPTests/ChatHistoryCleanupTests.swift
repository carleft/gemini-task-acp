import ApplicationServices
import Foundation
import SQLite3

final class ChatHistoryCleanupTests {
    private func testUnsettledGroupSurvivesManualAndPendingGC() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(directory: root, environment: [:])
        for (id, chat) in [("owner", ""), ("alias", "c_A"), ("unrelated", "B")] {
            var row = SessionRecord(sessionId: id, chatUUID: chat, cwd: "/tmp", model: "Neon",
                                    title: "", createdAt: 1, updatedAt: 1, turnCount: 1,
                                    closedAt: 2, pendingDeleteAt: 2)
            if id == "owner" {
                row.unsettledTurn = UnsettledTurnMarker(
                    chatUUID: "A", storeDevice: 1, storeInode: 2, userPK: 3, assistantPK: 4,
                    registeredAt: 5, kind: .stopUnconfirmed
                )
            }
            XCTAssertEqual(store.upsert(row), .written)
        }
        guard var stale = store.get("owner") else { XCTFail("missing owner"); return }
        stale.unsettledTurn = nil
        _ = store.upsert(stale)
        XCTAssertNotNil(store.get("owner")?.unsettledTurn)
        var calls: [String] = []
        let delete: GCChatsCommand.Delete = { chat, _, gate in
            guard gate.check() else { return .skipped }
            calls.append(chat)
            return .deleted
        }
        let manual = GCChatsCommand.runManualApplyWithLock(
            arguments: ["--apply", "--all", "--older-than", "0"], sessions: store,
            now: 10000, lockTimeout: 2, lookup: { .synthetic($0) },
            deleteChatDetailed: delete, writeStdout: { _ in }
        )
        XCTAssertEqual(manual, 0)
        XCTAssertEqual(calls, ["B"])
        let pending = GCChatsCommand.drainPending(
            sessions: store, lookup: { .synthetic($0) }, deleteChatDetailed: delete
        )
        XCTAssertEqual(pending, 0)
        XCTAssertEqual(calls, ["B"])
        XCTAssertEqual(store.get("owner")?.unsettledTurn?.chatUUID, "A")
        XCTAssertEqual(store.get("alias")?.chatUUID, "c_A")
    }

    func runAll() throws {
        try testUnsettledGroupSurvivesManualAndPendingGC()
        try testExplicitAgeAndStrictState()
        try testDeletionOwnershipAndRestart()
        testOwnedDeleteControls()
        testDeleteAXTree()
        try testResumeAndDeleteLeaseOrdering()
        try testPendingGroupChangedOrWriteFailed()
        try testDelegationCannotOverridePinnedClient()
        testAcpCodecAdvertisesSessionCloseCapability()
        try testSessionRecordBackwardCompatibleDecodingAndSerialization()
        try testSessionStoreToleratesUnknownClientKindAndBadRecords()
        try testSessionStoreMergesAcrossInstancesWithFileLock()
        try testAcpServerPersistsAndBackfillsSessionIdentity()
        try testSessionCloseFullMatrix()
        try testSessionCloseDuringActiveTurnCancelsThenDeletes()
        try testSessionCloseNearDeliveryReleasesLeaseAndCoalescesResponseIDs()
        try testSessionCloseNotificationWithoutID()
        try testSessionCloseIdempotentUnknownAndFastPath()
        try testSessionCloseBudgetExhaustedSkipsDeleteAndKeepsRecord()
        try testSessionCloseBudgetExhaustedMissingRowDoesNotClaimMarkedPending()
        try testIdleClosePersistsPendingAndTriggersSweep()
        try testIdleSessionCloseLeaseFailureDoesNotLeakPendingCloseIDs()
        try testGCChatsFullScenarios()
        try testGCChatsHelpAndReadOnlyDBFailure()
        try testDoctorReadOnlySessionCleanupSummary()
        try testChatStoreReaderChatExists()
        testGeminiUICatalogDeleteMatching()
        testDeleteMenuAttemptCoordinatorBackgroundFirstAndFallback()
        testShowMenuHandleSynchronizationAndSettling()
        try testServeDrainsPendingCloseSessionOnEOF()
        try testRunningTurnCloseReleasesLeaseBeforeSweep()
        try testSessionRecordClosedAtRoundTripAndReactivationClearsClosedAt()
        try testGCChatsAndDoctorTreatClosedAtAsImmediatelyReclaimable()
        try testSessionCloseDefaultOffDuringActiveTurnMarksClosedAtWithoutDelete()
        try testSessionCloseDuringFirstTurnSubmitCancelBackfillsChatUUID()
        try testSessionCloseRepeatedDefaultOffPreservesClosedAtWithoutDelete()
        try testGCChatsAllReclaimsRecentClosedNonDelegatedRecord()
        try testFirstTurnCancelBeforeSessionClosePersistsChatUUIDAndIsReclaimable()
        try testDecoupledSweeperDrainPendingAndSafetyGuards()
        try testDetachedProcessLauncherIsolation()
        try testManualGCRevalidatesResumedLeasedAndSharedSessions()
        try testManualGCApplyDrainsPendingQueuedWhileHoldingLock()
        try testManualGCDelegatedOnlyDoesNotDrainPreExistingMainPending()
        try testDrainPendingWaitsForManualGCLockAndDeletesPendingMainSession()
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
        XCTAssertNil(decodedLegacy.closedAt)
        XCTAssertFalse(decodedLegacy.isDelegated)

        XCTAssertEqual(
            SessionClientKind.classify(threadId: "thread:delegated-task:abc", adapterId: GenericClientAdapter().id),
            .generic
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
        // Undecodable row must remain preserved on disk so strict reads stay fail-closed.
        let rawAfter = (try? String(contentsOf: dir.appendingPathComponent("sessions.json"), encoding: .utf8)) ?? ""
        XCTAssertTrue(rawAfter.contains("s_bad"), "undecodable entry must be preserved verbatim across writes")
        var threwStrict = false
        do {
            _ = try reloaded.allFreshStrict()
        } catch {
            threwStrict = true
        }
        XCTAssertTrue(threwStrict, "allFreshStrict must remain fail-closed while undecodable entry is preserved")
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
        XCTAssertEqual(RuntimeConfig.deleteOnClosePolicy(environment: [:]), .off)
        XCTAssertEqual(RuntimeConfig.deleteOnClosePolicy(environment: ["GEMINI_TASK_ACP_DELETE_ON_CLOSE": ""]), .off)
        XCTAssertEqual(RuntimeConfig.deleteOnClosePolicy(environment: ["GEMINI_TASK_ACP_DELETE_ON_CLOSE": "OFF"]), .off)
        XCTAssertEqual(RuntimeConfig.deleteOnClosePolicy(environment: ["GEMINI_TASK_ACP_DELETE_ON_CLOSE": "delegated"]), .delegated)
        XCTAssertEqual(RuntimeConfig.deleteOnClosePolicy(environment: ["GEMINI_TASK_ACP_DELETE_ON_CLOSE": "All"]), .all)
        XCTAssertEqual(
            RuntimeConfig.deleteOnClosePolicy(environment: ["GEMINI_TASK_ACP_DELETE_ON_CLOSE": "weird"]) { unknownWarnings.append($0) },
            .off
        )
        XCTAssertEqual(unknownWarnings, ["weird"])
        XCTAssertEqual(RuntimeConfig.deleteOnCloseTimeout(environment: [:]), 12)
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

        // 4a. Opt-in policy ("delegated"):
        // - empty chatUUID shell -> removed directly without calling deleteConversation
        // - t3Delegated -> deleted & removed from sessions.json
        // - t3Main -> NOT deleted, NOT marked closedAt, kept in sessions.json for session/resume
        do {
            let driver = MockAgentDriver()
            let store = makeStore("delegated", records: [
                SessionRecord(sessionId: "s_shell", chatUUID: "", cwd: "/tmp", mountDir: nil, model: "Neon", title: "", createdAt: 1, updatedAt: 1, turnCount: 0, threadId: nil, clientKind: .t3Main),
                SessionRecord(sessionId: "s_del", chatUUID: "chat-del", cwd: "/tmp", mountDir: nil, model: "Neon", title: "", createdAt: 1, updatedAt: 1, turnCount: 1, threadId: "thread:delegated-task:1", clientKind: .t3Delegated),
                SessionRecord(sessionId: "s_main", chatUUID: "chat-main", cwd: "/tmp", mountDir: nil, model: "Neon", title: "", createdAt: 1, updatedAt: 1, turnCount: 1, threadId: "thread:main-1", clientKind: .t3Main),
            ])
            let transport = RecordingTransport()
            let sweepLock = NSLock()
            var sweepCalls = 0
            let server = AcpSessionServer(
                driver: driver,
                sessions: store,
                mock: false,
                transport: transport,
                environment: ["GEMINI_TASK_ACP_DELETE_ON_CLOSE": "delegated"],
                deleteSweepTrigger: {
                    sweepLock.lock()
                    sweepCalls += 1
                    sweepLock.unlock()
                }
            )
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])

            server.handle(["jsonrpc": "2.0", "id": 2, "method": "session/close", "params": ["sessionId": "s_shell"]])
            let closeShell = transport.waitForResponse(id: 2, timeout: 2)
            XCTAssertNotNil(closeShell)
            XCTAssertNil(closeShell?["error"])
            XCTAssertNil(store.get("s_shell"))
            XCTAssertEqual(sweepCalls, 0)

            server.handle(["jsonrpc": "2.0", "id": 3, "method": "session/close", "params": ["sessionId": "s_del"]])
            let closeDel = transport.waitForResponse(id: 3, timeout: 2)
            XCTAssertNotNil(closeDel)
            XCTAssertNil(closeDel?["error"])
            // Decoupled close marks pendingDeleteAt + closedAt, hides from session/list, and fires sweeper trigger without calling AX delete synchronously.
            XCTAssertNotNil(store.get("s_del")?.closedAt)
            XCTAssertNotNil(store.get("s_del")?.pendingDeleteAt)
            XCTAssertEqual(sweepCalls, 1)

            server.handle(["jsonrpc": "2.0", "id": 10, "method": "session/list", "params": [:]])
            let listed = ((transport.response(id: 10)?["result"] as? [String: Any])?["sessions"] as? [[String: Any]]) ?? []
            let listedIDs = Set(listed.compactMap { $0["sessionId"] as? String })
            XCTAssertFalse(listedIDs.contains("s_del"), "pendingDeleteAt sessions must be filtered from session/list")
            XCTAssertTrue(listedIDs.contains("s_main"))

            server.handle(["jsonrpc": "2.0", "id": 4, "method": "session/close", "params": ["sessionId": "s_main"]])
            let closeMain = transport.waitForResponse(id: 4, timeout: 2)
            XCTAssertNotNil(closeMain)
            XCTAssertNil(closeMain?["error"])
            XCTAssertNotNil(store.get("s_main"))
            XCTAssertNil(store.get("s_main")?.closedAt)
            XCTAssertNil(store.get("s_main")?.pendingDeleteAt)
            XCTAssertEqual(sweepCalls, 1)

            // Main session remains resumable
            server.handle(["jsonrpc": "2.0", "id": 5, "method": "session/resume", "params": ["sessionId": "s_main"]])
            XCTAssertNil(transport.response(id: 5)?["error"])
        }

        // 4b. Default policy ("off"): zero AX delete; empty shell removed; delegated marked closedAt (NOT pendingDeleteAt); t3Main untouched
        do {
            let driver = MockAgentDriver()
            let store = makeStore("off-default", records: [
                SessionRecord(sessionId: "s_shell", chatUUID: "", cwd: "/tmp", mountDir: nil, model: "Neon", title: "", createdAt: 1, updatedAt: 1, turnCount: 0, threadId: nil, clientKind: .t3Delegated),
                SessionRecord(sessionId: "s_del", chatUUID: "chat-del", cwd: "/tmp", mountDir: nil, model: "Neon", title: "", createdAt: 1, updatedAt: 1, turnCount: 1, threadId: "thread:delegated-task:1", clientKind: .t3Delegated),
                SessionRecord(sessionId: "s_main", chatUUID: "chat-main", cwd: "/tmp", mountDir: nil, model: "Neon", title: "", createdAt: 1, updatedAt: 1, turnCount: 1, threadId: "thread:main-1", clientKind: .t3Main),
            ])
            let transport = RecordingTransport()
            var sweepCalls = 0
            let server = AcpSessionServer(
                driver: driver,
                sessions: store,
                mock: false,
                transport: transport,
                environment: [:],
                deleteSweepTrigger: { sweepCalls += 1 }
            )
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "session/close", "params": ["sessionId": "s_shell"]])
            XCTAssertNotNil(transport.response(id: 1))
            XCTAssertNil(transport.response(id: 1)?["error"])
            XCTAssertNil(store.get("s_shell"))

            server.handle(["jsonrpc": "2.0", "id": 2, "method": "session/close", "params": ["sessionId": "s_del"]])
            XCTAssertNotNil(transport.response(id: 2))
            XCTAssertNil(transport.response(id: 2)?["error"])
            let closedDel = store.get("s_del")
            XCTAssertNotNil(closedDel)
            XCTAssertNotNil(closedDel?.closedAt)
            XCTAssertNil(closedDel?.pendingDeleteAt)
            XCTAssertEqual(closedDel?.updatedAt, 1)
            XCTAssertEqual(sweepCalls, 0)

            server.handle(["jsonrpc": "2.0", "id": 3, "method": "session/close", "params": ["sessionId": "s_main"]])
            XCTAssertNotNil(transport.response(id: 3))
            XCTAssertNil(transport.response(id: 3)?["error"])
            let keptMain = store.get("s_main")
            XCTAssertNotNil(keptMain)
            XCTAssertNil(keptMain?.closedAt)
            XCTAssertNil(keptMain?.pendingDeleteAt)
            XCTAssertEqual(sweepCalls, 0)
        }

        // 4c. Policy "all": main chat is marked pendingDeleteAt + triggers sweeper without blocking on AX
        do {
            let driver = MockAgentDriver()
            let store = makeStore("all", records: [
                SessionRecord(sessionId: "s_main", chatUUID: "chat-main", cwd: "/tmp", mountDir: nil, model: "Neon", title: "", createdAt: 1, updatedAt: 1, turnCount: 1, threadId: "thread:main-1", clientKind: .t3Main),
            ])
            let transport = RecordingTransport()
            var sweepCalls = 0
            let server = AcpSessionServer(
                driver: driver,
                sessions: store,
                mock: false,
                transport: transport,
                environment: ["GEMINI_TASK_ACP_DELETE_ON_CLOSE": "all"],
                deleteSweepTrigger: { sweepCalls += 1 }
            )
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "session/close", "params": ["sessionId": "s_main"]])
            let closeAll = transport.waitForResponse(id: 1, timeout: 2)
            XCTAssertNotNil(closeAll)
            XCTAssertNil(closeAll?["error"])
            XCTAssertNotNil(store.get("s_main")?.closedAt)
            XCTAssertNotNil(store.get("s_main")?.pendingDeleteAt)
            XCTAssertEqual(sweepCalls, 1)
        }

        // 4d. Delete-on-close persistence mark succeeds even if delete fails later in sweeper (never returns JSON-RPC error)
        do {
            let driver = MockAgentDriver()
            let store = makeStore("fail", records: [
                SessionRecord(sessionId: "s_del", chatUUID: "chat-fail", cwd: "/tmp", mountDir: nil, model: "Neon", title: "", createdAt: 1, updatedAt: 1, turnCount: 1, threadId: "thread:delegated-task:fail", clientKind: .t3Delegated),
            ])
            let transport = RecordingTransport()
            var sweepCalls = 0
            let server = AcpSessionServer(
                driver: driver,
                sessions: store,
                mock: false,
                transport: transport,
                environment: ["GEMINI_TASK_ACP_DELETE_ON_CLOSE": "delegated"],
                deleteSweepTrigger: { sweepCalls += 1 }
            )
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "session/close", "params": ["sessionId": "s_del"]])
            let closeFail = transport.waitForResponse(id: 1, timeout: 2)
            XCTAssertNotNil(closeFail)
            XCTAssertNil(closeFail?["error"])
            XCTAssertNotNil(closeFail?["result"])
            var attempts = 0
            XCTAssertEqual(GCChatsCommand.drainPending(sessions: store, lookup: { .synthetic($0) },
                deleteChatDetailed: { _, _, _ in attempts += 1; return .transientFailure(reason: "busy") }), 1)
            XCTAssertEqual(attempts, 1)
            let failedRecord = SessionStore(directory: store.directory, environment: [:]).get("s_del")
            XCTAssertNotNil(failedRecord)
            XCTAssertNotNil(failedRecord?.closedAt)
            XCTAssertNotNil(failedRecord?.pendingDeleteAt)
            XCTAssertEqual(sweepCalls, 1)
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
            func releaseSession(chatUUID: String) {
                lock.lock()
                events.append("release:\(chatUUID)")
                lock.unlock()
            }
        }

        let driver = BlockingDeleteDriver()
        let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
        let transport = RecordingTransport()
        let sweep = DispatchSemaphore(value: 0)
        let server = AcpSessionServer(
            driver: driver,
            sessions: store,
            mock: false,
            transport: transport,
            environment: [
                "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("active.log").path,
                "GEMINI_TASK_ACP_DELETE_ON_CLOSE": "delegated",
            ],
            deleteSweepTrigger: { sweep.signal() }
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

        // Close while a turn is running must wait for cancellation before scheduling cleanup.
        server.handle(["jsonrpc": "2.0", "id": 4, "method": "session/close", "params": ["sessionId": sid]])
        XCTAssertEqual(sweep.wait(timeout: .now()), .timedOut)
        driver.releaseObservation.signal()

        let promptResp = transport.waitForResponse(id: 3, timeout: 3)
        XCTAssertEqual((promptResp?["result"] as? [String: Any])?["stopReason"] as? String, "cancelled")
        let closeResp = transport.waitForResponse(id: 4, timeout: 3)
        XCTAssertNotNil(closeResp)
        XCTAssertNil(closeResp?["error"])

        let events = driver.recordedEvents()
        let stopIdx = events.firstIndex(of: "stop:chat-active-del")
        let releaseIdx = events.firstIndex(of: "release:chat-active-del")
        XCTAssertNotNil(stopIdx)
        XCTAssertNotNil(releaseIdx)
        if let s = stopIdx, let r = releaseIdx {
            XCTAssertTrue(s < r, "expected stop < release, got \(events)")
        }
        XCTAssertEqual(sweep.wait(timeout: .now() + 2), .success)
        XCTAssertNotNil(store.get(sid)?.closedAt)
        XCTAssertNotNil(store.get(sid)?.pendingDeleteAt)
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
        let sweepFired = DispatchSemaphore(value: 0)
        let server = AcpSessionServer(
            driver: driver,
            sessions: store,
            mock: false,
            transport: transport,
            environment: ["GEMINI_TASK_ACP_DELETE_ON_CLOSE": "delegated"],
            deleteSweepTrigger: { sweepFired.signal() }
        )
        server.handle(["jsonrpc": "2.0", "method": "session/close", "params": ["sessionId": "s_notif"]])
        XCTAssertEqual(sweepFired.wait(timeout: .now() + 2), .success)
        XCTAssertNotNil(store.get("s_notif")?.closedAt)
        XCTAssertNotNil(store.get("s_notif")?.pendingDeleteAt)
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
            var sweepCalls = 0
            let server = AcpSessionServer(
                driver: driver,
                sessions: store,
                mock: false,
                transport: transport,
                environment: ["GEMINI_TASK_ACP_DELETE_ON_CLOSE": "delegated"],
                deleteSweepTrigger: { sweepCalls += 1 }
            )

            server.handle(["jsonrpc": "2.0", "id": 1, "method": "session/close", "params": ["sessionId": "s_del"]])
            let first = transport.waitForResponse(id: 1, timeout: 2)
            XCTAssertNotNil(first)
            XCTAssertNil(first?["error"])
            XCTAssertNotNil(store.get("s_del")?.pendingDeleteAt)
            XCTAssertEqual(sweepCalls, 1)

            server.handle(["jsonrpc": "2.0", "id": 2, "method": "session/close", "params": ["sessionId": "s_del"]])
            let second = transport.waitForResponse(id: 2, timeout: 2)
            XCTAssertNotNil(second)
            XCTAssertNil(second?["error"])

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
            store.upsert(SessionRecord(
                sessionId: "s_del_fast",
                chatUUID: "chat-del-fast",
                cwd: "/tmp",
                mountDir: nil,
                model: "Neon",
                title: "",
                createdAt: 1,
                updatedAt: 1,
                turnCount: 1,
                threadId: "thread:delegated-task:fast",
                clientKind: .t3Delegated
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

            let delStarted = Date()
            server.handle(["jsonrpc": "2.0", "id": 5, "method": "session/close", "params": ["sessionId": "s_del_fast"]])
            let delFastResp = transport.waitForResponse(id: 5, timeout: 1)
            let delElapsed = Date().timeIntervalSince(delStarted)
            XCTAssertNotNil(delFastResp, "default off delegated close must use fast path")
            XCTAssertNil(delFastResp?["error"])
            XCTAssertTrue(delElapsed < 0.8, "delegated fast path took \(delElapsed)s")
            XCTAssertNotNil(store.get("s_del_fast")?.closedAt)
            XCTAssertEqual(store.get("s_del_fast")?.updatedAt, 1)
            XCTAssertNil(store.get("s_del_fast")?.pendingDeleteAt)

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
            private var released: [String] = []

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
                "GEMINI_TASK_ACP_DELETE_ON_CLOSE": "delegated",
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
        XCTAssertNotNil(try store.getFresh(sid)?.pendingDeleteAt)
        XCTAssertEqual(driver.releasedChats(), ["chat-slow"])
        let kept = store.get(sid)
        XCTAssertNotNil(kept, "record must be kept for gc-chats")
        XCTAssertNotNil(kept?.closedAt, "budget-exhausted record must be marked closedAt for gc-chats")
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
        XCTAssertTrue(cleanup.text().contains("missing from DB"))

        // DB unreadable: degrade safely and say so in the text.
        let degraded = GCChatsCommand.inspectReclaimable(
            sessions: store,
            now: now,
            minAge: 3600,
            chatExists: { _ in throw DriverError(message: "db unavailable") }
        )
        XCTAssertFalse(degraded.dbReadable)
        XCTAssertEqual(degraded.unverifiedDelegatedChats, 2)
        XCTAssertTrue(degraded.text().contains("read-only DB unreadable"))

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
        XCTAssertTrue(GeminiUICatalog.isDeleteMenuItem(identifier: "delete", title: "Delete", description: ""))

        // Confirm sheet title matching
        XCTAssertTrue(GeminiUICatalog.isDeleteConfirmSheetTitle("Delete this chat?"))
        XCTAssertTrue(GeminiUICatalog.isDeleteConfirmSheetTitle("Delete this task?"))
        XCTAssertTrue(GeminiUICatalog.isDeleteConfirmSheetTitle("要删除此对话吗？"))
        XCTAssertTrue(GeminiUICatalog.isDeleteConfirmSheetTitle("要删除此任务吗？"))
        XCTAssertFalse(GeminiUICatalog.isDeleteConfirmSheetTitle("Rename this chat"))
        XCTAssertFalse(GeminiUICatalog.isDeleteConfirmSheetTitle("Stop task?"))

        for copy in ["Delete", "删除", ""] {
            XCTAssertFalse(GeminiUICatalog.isDeleteCancelButton(identifier: "action-button-2", title: copy, description: ""))
        }
        for copy in ["Archive", "取消", ""] {
            XCTAssertFalse(GeminiUICatalog.isDeleteConfirmButton(identifier: "action-button-1", title: copy, description: ""))
        }
        XCTAssertFalse(GeminiUICatalog.isDeleteConfirmButton(identifier: "action-button-1", title: "Delete", description: "Cancel"))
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

    // 7. DeleteMenuAttemptCoordinator: background-first, optional activation fallback
    func testDeleteMenuAttemptCoordinatorBackgroundFirstAndFallback() {
        var fallbackCalled = false
        let bgSuccess = DeleteMenuAttemptCoordinator.run(
            remaining: { 5.0 },
            backgroundAttempt: { .confirmClicked },
            activatedFallbackAttempt: { fallbackCalled = true; return .confirmClicked }
        )
        XCTAssertEqual(bgSuccess, .confirmClicked)
        XCTAssertFalse(fallbackCalled, "background success must not trigger activation fallback")

        fallbackCalled = false
        let fgFallback = DeleteMenuAttemptCoordinator.run(
            remaining: { 3.0 },
            backgroundAttempt: { .menuNotFound(-25204) },
            activatedFallbackAttempt: { fallbackCalled = true; return .confirmClicked }
        )
        XCTAssertEqual(fgFallback, .confirmClicked)
        XCTAssertTrue(fallbackCalled, "sufficient budget after background miss should run fallback")

        fallbackCalled = false
        let lowBudget = DeleteMenuAttemptCoordinator.run(
            remaining: { 1.0 },
            backgroundAttempt: { .menuNotFound(-25204) },
            activatedFallbackAttempt: { fallbackCalled = true; return .confirmClicked }
        )
        XCTAssertEqual(lowBudget, .failed("menu_not_found(ax=-25204)"))
        XCTAssertFalse(fallbackCalled, "insufficient budget must skip activation fallback")

        fallbackCalled = false
        let postDeleteFail = DeleteMenuAttemptCoordinator.run(
            remaining: { 5.0 },
            backgroundAttempt: { .failed("confirm_sheet_not_found(menuPress=0)") },
            activatedFallbackAttempt: { fallbackCalled = true; return .confirmClicked }
        )
        XCTAssertEqual(postDeleteFail, .failed("confirm_sheet_not_found(menuPress=0)"))
        XCTAssertFalse(fallbackCalled, "failure after Delete click must not retry")
    }

    func testShowMenuHandleSynchronizationAndSettling() {
        let handle = LiveGeminiAXDriver.ShowMenuHandle(maxTimeout: 0.5)
        XCTAssertFalse(handle.isCompleted)
        XCTAssertFalse(handle.wait(timeout: 0))
        XCTAssertEqual(handle.axError, .success)

        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.02) {
            handle.finish(with: .cannotComplete)
        }
        XCTAssertTrue(handle.waitUntilSettled(remainingBudget: 1.0))
        XCTAssertTrue(handle.isCompleted)
        XCTAssertEqual(handle.axError, .cannotComplete)
        XCTAssertTrue(handle.wait(timeout: 0), "subsequent waits must return immediately once settled")
    }

    // 8. serve() drains pending session/close cleanup on stdin EOF
    func testServeDrainsPendingCloseSessionOnEOF() throws {
        final class ScriptedTransport: AcpTransport {
            var outputClosed: Bool { false }
            private var messages: [[String: Any]]
            private let lock = NSLock()
            private var responses: [String: [String: Any]] = [:]

            init(messages: [[String: Any]]) {
                self.messages = messages
            }

            func readMessage() -> [String: Any]? {
                guard !messages.isEmpty else { return nil }
                return messages.removeFirst()
            }
            func deliverIfResponse(_ message: [String: Any]) -> Bool { false }
            @discardableResult func respond(id: Any, result: Any) -> FrameWriteResult {
                lock.lock()
                responses[JsonRpcTransport.idKey(id)] = ["id": id, "result": result]
                lock.unlock()
                return .complete
            }
            @discardableResult func respondError(id: Any, code: Int, message: String) -> FrameWriteResult { .complete }
            @discardableResult func notify(method: String, params: [String: Any]) -> FrameWriteResult { .complete }
            func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval) -> [String: Any]? { nil }
            func response(id: Any) -> [String: Any]? {
                lock.lock()
                defer { lock.unlock() }
                return responses[JsonRpcTransport.idKey(id)]
            }

            @discardableResult func respondError(id: Any, code: Int, message: String, data: [String: Any]?) -> FrameWriteResult { respondError(id: id, code: code, message: message) }

            func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval, control: TurnControl?, onWritten: (() -> Void)?) -> [String: Any]? { onWritten?(); return sendReverseRequest(method: method, params: params, timeout: timeout) }
}

        final class DelayedDeleteDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.02
            private let lock = NSLock()

            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String { "chat-eof" }
            func observation(chatUUID: String) -> TurnObservation {
                TurnObservation(markdown: "ok", stopVisible: false, byteSize: 2, replyFromDB: true, dbCompletion: .complete)
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult { .success }
            func stopConversation(chatUUID: String) -> Bool { true }
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("eof-drain-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
        store.upsert(SessionRecord(
            sessionId: "s_eof",
            chatUUID: "chat-eof",
            cwd: "/tmp",
            mountDir: nil,
            model: "Neon",
            title: "",
            createdAt: 1,
            updatedAt: 1,
            turnCount: 1,
            threadId: "thread:delegated-task:eof",
            clientKind: .t3Delegated
        ))
        let driver = DelayedDeleteDriver()
        let transport = ScriptedTransport(messages: [
            ["jsonrpc": "2.0", "id": 1, "method": "session/close", "params": ["sessionId": "s_eof"]],
        ])
        let sweepFired = DispatchSemaphore(value: 0)
        let server = AcpSessionServer(
            driver: driver,
            sessions: store,
            mock: false,
            transport: transport,
            environment: [
                "GEMINI_TASK_ACP_DELETE_ON_CLOSE": "delegated",
                "GEMINI_TASK_ACP_DELETE_ON_CLOSE_TIMEOUT": "5",
            ],
            deleteSweepTrigger: { sweepFired.signal() }
        )
        let code = server.serve()
        XCTAssertEqual(code, 0)
        XCTAssertEqual(sweepFired.wait(timeout: .now() + 2), .success, "serve() must mark pendingDeleteAt and trigger detached sweeper before returning on EOF")
        XCTAssertNotNil(try store.getFresh("s_eof")?.pendingDeleteAt)
        XCTAssertNotNil(transport.response(id: 1))
    }

    // 9. SessionRecord closedAt round-trip and reactivation clears closedAt
    func testSessionRecordClosedAtRoundTripAndReactivationClearsClosedAt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("closed-at-\(UUID().uuidString)")
        let cwd = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Codable round-trip with closedAt set
        let original = SessionRecord(
            sessionId: "sess_closed_rt",
            chatUUID: "chat-rt",
            cwd: FolderAuthResolver.canonical(cwd.path),
            mountDir: nil,
            model: "Neon",
            title: "Sub",
            createdAt: 100,
            updatedAt: 200,
            turnCount: 1,
            threadId: "thread:delegated-task:rt",
            clientKind: .t3Delegated,
            closedAt: 350.5
        )
        let encoded = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(SessionRecord.self, from: encoded)
        XCTAssertEqual(decoded.closedAt, 350.5)

        // Persist via SessionStore and reload
        let stateDir = root.appendingPathComponent("state")
        let store = SessionStore(directory: stateDir, environment: [:])
        store.upsert(original)
        let reloaded = SessionStore(directory: stateDir, environment: [:]).get("sess_closed_rt")
        XCTAssertEqual(reloaded?.closedAt, 350.5)

        // session/resume clears closedAt
        let transport = RecordingTransport()
        let server = AcpSessionServer(
            driver: MockAgentDriver(),
            sessions: store,
            mock: false,
            transport: transport,
            environment: ["GEMINI_TASK_ACP_LOG": root.appendingPathComponent("reactivate.log").path]
        )
        server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
        server.handle(["jsonrpc": "2.0", "id": 2, "method": "session/resume", "params": ["sessionId": "sess_closed_rt"]])
        XCTAssertNil(transport.response(id: 2)?["error"])
        XCTAssertNil(store.get("sess_closed_rt")?.closedAt)

        // Mark closedAt again and submit a new turn -> TurnSubmissionCoordinator clears closedAt
        store.mutate("sess_closed_rt") { $0.closedAt = 400 }
        XCTAssertEqual(store.get("sess_closed_rt")?.closedAt, 400)
        server.handle([
            "jsonrpc": "2.0", "id": 3, "method": "session/prompt",
            "params": ["sessionId": "sess_closed_rt", "prompt": [["type": "text", "text": "hello again"]]],
        ])
        let promptResp = transport.waitForResponse(id: 3, timeout: 5)
        XCTAssertEqual((promptResp?["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")
        XCTAssertNil(store.get("sess_closed_rt")?.closedAt)
    }

    // 10. gc-chats and inspectReclaimable treat closedAt records as immediately reclaimable when the age flag is omitted
    func testGCChatsAndDoctorTreatClosedAtAsImmediatelyReclaimable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gc-closed-at-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let now: TimeInterval = 10_000
        let recent: TimeInterval = now - 30
        let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
        // Recent delegated with closedAt -> immediately eligible under delegated-only
        store.upsert(SessionRecord(
            sessionId: "s_del_closed",
            chatUUID: "chat-del-closed",
            cwd: "/tmp",
            mountDir: nil,
            model: "Neon",
            title: "",
            createdAt: recent,
            updatedAt: recent,
            turnCount: 1,
            threadId: "thread:delegated-task:closed",
            clientKind: .t3Delegated,
            closedAt: now - 5
        ))
        // Recent delegated WITHOUT closedAt -> still skipped by --older-than / minAge
        store.upsert(SessionRecord(
            sessionId: "s_del_active",
            chatUUID: "chat-del-active",
            cwd: "/tmp",
            mountDir: nil,
            model: "Neon",
            title: "",
            createdAt: recent,
            updatedAt: recent,
            turnCount: 1,
            threadId: "thread:delegated-task:active",
            clientKind: .t3Delegated,
            closedAt: nil
        ))
        // Recent main with closedAt -> still protected under --delegated-only scope
        store.upsert(SessionRecord(
            sessionId: "s_main_closed",
            chatUUID: "chat-main-closed",
            cwd: "/tmp",
            mountDir: nil,
            model: "Neon",
            title: "",
            createdAt: recent,
            updatedAt: recent,
            turnCount: 1,
            threadId: "thread:main-1",
            clientKind: .t3Main,
            closedAt: now - 5
        ))
        // Recent empty shell -> still subject to minAge / --older-than
        store.upsert(SessionRecord(
            sessionId: "s_shell_recent",
            chatUUID: "",
            cwd: "/tmp",
            mountDir: nil,
            model: "Neon",
            title: "",
            createdAt: recent,
            updatedAt: recent,
            turnCount: 0,
            threadId: nil,
            clientKind: .t3Delegated,
            closedAt: now - 5
        ))

        let liveDB: Set<String> = ["chat-del-closed", "chat-del-active", "chat-main-closed"]

        // inspectReclaimable (doctor): closedAt delegated bypasses minAge; recent active & recent shell do not
        let cleanup = GCChatsCommand.inspectReclaimable(
            sessions: store,
            now: now,
            minAge: 3600,
            chatExists: { liveDB.contains($0) }
        )
        XCTAssertEqual(cleanup.totalSessions, 4)
        XCTAssertEqual(cleanup.reclaimableEmptyShells, 0)
        XCTAssertEqual(cleanup.staleRegistryCount, 0)
        XCTAssertEqual(cleanup.reclaimableDelegatedChats, 1)
        XCTAssertEqual(cleanup.reclaimableTotal, 1)

        // gc-chats dry-run: s_del_closed enters liveChat; s_del_active & s_shell_recent skipped as recent; s_main_closed skipped as non-delegated
        var dryStdout = Data()
        let dryCode = GCChatsCommand.run(
            ["--json"],
            sessions: store,
            environment: [:],
            now: now,
            chatExists: { liveDB.contains($0) },
            deleteChat: { _ in true },
            writeStdout: { dryStdout.append($0) }
        )
        XCTAssertEqual(dryCode, 0)
        let dryObj = (try? JSONSerialization.jsonObject(with: dryStdout)) as? [String: Any]
        XCTAssertEqual(dryObj?["liveChatCount"] as? Int, 1)
        XCTAssertEqual(dryObj?["skippedRecentCount"] as? Int, 2)
        XCTAssertEqual(dryObj?["skippedNonDelegatedCount"] as? Int, 1)

        // gc-chats --apply: deletes chat-del-closed and removes s_del_closed; keeps the other 3
        var deletedChats: [String] = []
        let applyCode = GCChatsCommand.run(
            ["--apply"],
            sessions: store,
            environment: [:],
            now: now,
            chatExists: { liveDB.contains($0) },
            deleteChat: { deletedChats.append($0); return true },
            writeStdout: { _ in }
        )
        XCTAssertEqual(applyCode, 0)
        XCTAssertEqual(deletedChats, ["chat-del-closed"])
        XCTAssertNil(store.get("s_del_closed"))
        XCTAssertNotNil(store.get("s_del_active"))
        XCTAssertNotNil(store.get("s_main_closed"))
        XCTAssertNotNil(store.get("s_shell_recent"))
    }

    // 11. Default off + active turn close (finalizeCloseSession): no AX delete, releases session, keeps record with closedAt
    func testSessionCloseDefaultOffDuringActiveTurnMarksClosedAtWithoutDelete() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("close-active-off-\(UUID().uuidString)")
        let cwd = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        final class ActiveOffDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.02
            let sawObservation = DispatchSemaphore(value: 0)
            let releaseObservation = DispatchSemaphore(value: 0)
            private let lock = NSLock()
            private var observed = false
            private var released: [String] = []

            func releasedChats() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return released
            }
            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                existingChatUUID.isEmpty ? "chat-active-off" : existingChatUUID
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
            func releaseSession(chatUUID: String) {
                lock.lock()
                released.append(chatUUID)
                lock.unlock()
            }
        }

        let driver = ActiveOffDriver()
        let stateDir = root.appendingPathComponent("state")
        let store = SessionStore(directory: stateDir, environment: [:])
        let transport = RecordingTransport()
        let server = AcpSessionServer(
            driver: driver,
            sessions: store,
            mock: false,
            transport: transport,
            environment: ["GEMINI_TASK_ACP_LOG": root.appendingPathComponent("active-off.log").path]
        )
        server.handle([
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": ["protocolVersion": 1, "clientInfo": ["name": "T3 Code"]],
        ])
        server.handle([
            "jsonrpc": "2.0", "id": 2, "method": "session/new",
            "params": ["cwd": cwd.path, "threadId": "thread:delegated-task:active-off"],
        ])
        let sid = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
        XCTAssertFalse(sid.isEmpty)

        server.handle([
            "jsonrpc": "2.0", "id": 3, "method": "session/prompt",
            "params": ["sessionId": sid, "prompt": [["type": "text", "text": "go"]]],
        ])
        XCTAssertEqual(driver.sawObservation.wait(timeout: .now() + 3), .success)

        server.handle(["jsonrpc": "2.0", "id": 4, "method": "session/close", "params": ["sessionId": sid]])
        driver.releaseObservation.signal()

        let promptResp = transport.waitForResponse(id: 3, timeout: 3)
        XCTAssertEqual((promptResp?["result"] as? [String: Any])?["stopReason"] as? String, "cancelled")
        let closeResp = transport.waitForResponse(id: 4, timeout: 3)
        XCTAssertNotNil(closeResp)
        XCTAssertNil(closeResp?["error"])

        XCTAssertNil(try store.getFresh(sid)?.pendingDeleteAt)
        XCTAssertEqual(driver.releasedChats(), ["chat-active-off"])
        let kept = SessionStore(directory: stateDir, environment: [:]).get(sid)
        XCTAssertEqual(kept?.chatUUID, "chat-active-off")
        XCTAssertNotNil(kept?.closedAt)
    }

    // 12. First-turn submit blocked -> session/close cancels before upsert -> markPendingCleanup backfills chatUUID and closedAt
    func testSessionCloseDuringFirstTurnSubmitCancelBackfillsChatUUID() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("close-submit-cancel-\(UUID().uuidString)")
        let cwd = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        final class BlockingSubmitDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.02
            let enteredSubmit = DispatchSemaphore(value: 0)
            let releaseSubmit = DispatchSemaphore(value: 0)
            private let lock = NSLock()
            private var released: [String] = []

            func releasedChats() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return released
            }
            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                enteredSubmit.signal()
                _ = releaseSubmit.wait(timeout: .now() + 5)
                return "chat-first-submit-cancel"
            }
            func observation(chatUUID: String) -> TurnObservation {
                TurnObservation(markdown: "", stopVisible: false, byteSize: 0, replyFromDB: true, dbCompletion: .complete)
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult { .success }
            func stopConversation(chatUUID: String) -> Bool { true }
            func releaseSession(chatUUID: String) {
                lock.lock()
                released.append(chatUUID)
                lock.unlock()
            }
        }

        let driver = BlockingSubmitDriver()
        let stateDir = root.appendingPathComponent("state")
        let store = SessionStore(directory: stateDir, environment: [:])
        let transport = RecordingTransport()
        let server = AcpSessionServer(
            driver: driver,
            sessions: store,
            mock: false,
            transport: transport,
            environment: ["GEMINI_TASK_ACP_LOG": root.appendingPathComponent("submit-cancel.log").path]
        )
        server.handle([
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": ["protocolVersion": 1, "clientInfo": ["name": "T3 Code"]],
        ])
        server.handle([
            "jsonrpc": "2.0", "id": 2, "method": "session/new",
            "params": ["cwd": cwd.path, "threadId": "thread:delegated-task:submit-cancel"],
        ])
        let sid = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
        XCTAssertFalse(sid.isEmpty)
        XCTAssertEqual(store.get(sid)?.chatUUID, "")

        server.handle([
            "jsonrpc": "2.0", "id": 3, "method": "session/prompt",
            "params": ["sessionId": sid, "prompt": [["type": "text", "text": "first turn"]]],
        ])
        XCTAssertEqual(driver.enteredSubmit.wait(timeout: .now() + 3), .success)

        // Close while driver.submit is still in-flight -> sets control.cancel() so coordinator skips upsert
        server.handle(["jsonrpc": "2.0", "id": 4, "method": "session/close", "params": ["sessionId": sid]])
        driver.releaseSubmit.signal()

        let promptResp = transport.waitForResponse(id: 3, timeout: 3)
        XCTAssertEqual((promptResp?["result"] as? [String: Any])?["stopReason"] as? String, "cancelled")
        let closeResp = transport.waitForResponse(id: 4, timeout: 3)
        XCTAssertNotNil(closeResp)
        XCTAssertNil(closeResp?["error"])

        XCTAssertNil(try store.getFresh(sid)?.pendingDeleteAt)
        XCTAssertEqual(driver.releasedChats(), ["chat-first-submit-cancel"])
        let reloaded = SessionStore(directory: stateDir, environment: [:]).get(sid)
        XCTAssertEqual(reloaded?.chatUUID, "chat-first-submit-cancel")
        XCTAssertNotNil(reloaded?.closedAt)
    }

    // 13. Repeated/idempotent session/close under default off preserves original closedAt and zero AX deletes;
    // set_config_option / set_model mutate without clobbering closedAt
    func testSessionCloseRepeatedDefaultOffPreservesClosedAtWithoutDelete() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("close-repeat-off-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let stateDir = root.appendingPathComponent("state")
        let store = SessionStore(directory: stateDir, environment: [:])
        store.upsert(SessionRecord(
            sessionId: "s_del_repeat",
            chatUUID: "chat-del-repeat",
            cwd: "/tmp",
            mountDir: nil,
            model: "Neon",
            title: "",
            createdAt: 1,
            updatedAt: 1,
            turnCount: 1,
            threadId: "thread:delegated-task:repeat",
            clientKind: .t3Delegated
        ))
        let driver = MockAgentDriver()
        driver.setMockPickerModels(["Neon", "Helium"])
        let transport = RecordingTransport()
        let server = AcpSessionServer(
            driver: driver,
            sessions: store,
            mock: false,
            transport: transport,
            environment: [:]
        )

        server.handle(["jsonrpc": "2.0", "id": 1, "method": "session/close", "params": ["sessionId": "s_del_repeat"]])
        XCTAssertNotNil(transport.response(id: 1))
        XCTAssertNil(transport.response(id: 1)?["error"])
        let firstClosedAt = store.get("s_del_repeat")?.closedAt
        XCTAssertNotNil(firstClosedAt)
        XCTAssertNil(try store.getFresh("s_del_repeat")?.pendingDeleteAt)

        usleep(30_000)
        server.handle(["jsonrpc": "2.0", "id": 2, "method": "session/close", "params": ["sessionId": "s_del_repeat"]])
        XCTAssertNotNil(transport.response(id: 2))
        XCTAssertNil(transport.response(id: 2)?["error"])
        XCTAssertNil(try store.getFresh("s_del_repeat")?.pendingDeleteAt)
        XCTAssertEqual(store.get("s_del_repeat")?.closedAt, firstClosedAt)
        XCTAssertEqual(SessionStore(directory: stateDir, environment: [:]).get("s_del_repeat")?.closedAt, firstClosedAt)

        // Non-active model updates must not clobber closedAt
        server.handle(["jsonrpc": "2.0", "id": 3, "method": "initialize", "params": ["protocolVersion": 1]])
        server.handle([
            "jsonrpc": "2.0", "id": 4, "method": "session/set_config_option",
            "params": ["sessionId": "s_del_repeat", "configId": "model", "value": "Helium"],
        ])
        XCTAssertNil(transport.response(id: 4)?["error"])
        XCTAssertEqual(store.get("s_del_repeat")?.model, "Helium")
        XCTAssertEqual(store.get("s_del_repeat")?.closedAt, firstClosedAt)

        server.handle([
            "jsonrpc": "2.0", "id": 5, "method": "session/set_model",
            "params": ["sessionId": "s_del_repeat", "modelId": "Neon"],
        ])
        XCTAssertNil(transport.response(id: 5)?["error"])
        XCTAssertEqual(store.get("s_del_repeat")?.model, "Neon")
        XCTAssertEqual(store.get("s_del_repeat")?.closedAt, firstClosedAt)
    }

    // 14. gc-chats --all reclaims recent non-delegated record when closedAt != nil, while still skipping active non-delegated
    func testGCChatsAllReclaimsRecentClosedNonDelegatedRecord() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gc-all-closed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let now: TimeInterval = 10_000
        let recent: TimeInterval = now - 30
        let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
        store.upsert(SessionRecord(
            sessionId: "s_main_closed",
            chatUUID: "chat-main-closed",
            cwd: "/tmp",
            mountDir: nil,
            model: "Neon",
            title: "",
            createdAt: recent,
            updatedAt: recent,
            turnCount: 1,
            threadId: "thread:main-1",
            clientKind: .t3Main,
            closedAt: now - 5
        ))
        store.upsert(SessionRecord(
            sessionId: "s_main_active",
            chatUUID: "chat-main-active",
            cwd: "/tmp",
            mountDir: nil,
            model: "Neon",
            title: "",
            createdAt: recent,
            updatedAt: recent,
            turnCount: 1,
            threadId: "thread:main-2",
            clientKind: .t3Main,
            closedAt: nil
        ))

        let liveDB: Set<String> = ["chat-main-closed", "chat-main-active"]
        var deletedChats: [String] = []
        var stdout = Data()
        let code = GCChatsCommand.run(
            ["--apply", "--all", "--json"],
            sessions: store,
            environment: [:],
            now: now,
            chatExists: { liveDB.contains($0) },
            deleteChat: { deletedChats.append($0); return true },
            writeStdout: { stdout.append($0) }
        )
        XCTAssertEqual(code, 0)
        XCTAssertEqual(deletedChats, ["chat-main-closed"])
        XCTAssertNil(store.get("s_main_closed"))
        XCTAssertNotNil(store.get("s_main_active"))
        let obj = (try? JSONSerialization.jsonObject(with: stdout)) as? [String: Any]
        XCTAssertEqual(obj?["deletedChatCount"] as? Int, 1)
        XCTAssertEqual(obj?["skippedRecentCount"] as? Int, 1)
    }

    // 15. First-turn submit succeeds -> session/cancel finishes turn -> later session/close (default off)
    // must preserve chatUUID, mark closedAt without AX delete, and remain reclaimable by gc-chats --apply
    func testFirstTurnCancelBeforeSessionClosePersistsChatUUIDAndIsReclaimable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cancel-then-close-\(UUID().uuidString)")
        let cwd = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        final class BlockingSubmitDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.02
            let enteredSubmit = DispatchSemaphore(value: 0)
            let releaseSubmit = DispatchSemaphore(value: 0)
            private let lock = NSLock()
            private var released: [String] = []

            func releasedChats() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return released
            }
            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                enteredSubmit.signal()
                _ = releaseSubmit.wait(timeout: .now() + 5)
                return "chat-first-cancel-then-close"
            }
            func observation(chatUUID: String) -> TurnObservation {
                TurnObservation(markdown: "", stopVisible: false, byteSize: 0, replyFromDB: true, dbCompletion: .complete)
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult { .success }
            func stopConversation(chatUUID: String) -> Bool { true }
            func releaseSession(chatUUID: String) {
                lock.lock()
                released.append(chatUUID)
                lock.unlock()
            }
        }

        let driver = BlockingSubmitDriver()
        let stateDir = root.appendingPathComponent("state")
        let store = SessionStore(directory: stateDir, environment: [:])
        let transport = RecordingTransport()
        let server = AcpSessionServer(
            driver: driver,
            sessions: store,
            mock: false,
            transport: transport,
            environment: ["GEMINI_TASK_ACP_LOG": root.appendingPathComponent("cancel-then-close.log").path]
        )
        server.handle([
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": ["protocolVersion": 1, "clientInfo": ["name": "T3 Code"]],
        ])
        server.handle([
            "jsonrpc": "2.0", "id": 2, "method": "session/new",
            "params": ["cwd": cwd.path, "threadId": "thread:delegated-task:cancel-then-close"],
        ])
        let sid = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
        XCTAssertFalse(sid.isEmpty)
        XCTAssertEqual(store.get(sid)?.chatUUID, "")

        server.handle([
            "jsonrpc": "2.0", "id": 3, "method": "session/prompt",
            "params": ["sessionId": sid, "prompt": [["type": "text", "text": "first turn"]]],
        ])
        XCTAssertEqual(driver.enteredSubmit.wait(timeout: .now() + 3), .success)

        // Client cancels first and waits for the turn to deliver before sending session/close.
        server.handle(["jsonrpc": "2.0", "method": "session/cancel", "params": ["sessionId": sid]])
        driver.releaseSubmit.signal()

        let promptResp = transport.waitForResponse(id: 3, timeout: 3)
        XCTAssertEqual((promptResp?["result"] as? [String: Any])?["stopReason"] as? String, "cancelled")

        let afterCancel = SessionStore(directory: stateDir, environment: [:]).get(sid)
        XCTAssertEqual(afterCancel?.chatUUID, "chat-first-cancel-then-close")
        XCTAssertEqual(afterCancel?.turnCount, 0)
        XCTAssertNil(afterCancel?.closedAt)

        // Later session/close under default off must preserve the record and mark closedAt.
        server.handle(["jsonrpc": "2.0", "id": 4, "method": "session/close", "params": ["sessionId": sid]])
        let closeResp = transport.waitForResponse(id: 4, timeout: 3)
        XCTAssertNotNil(closeResp)
        XCTAssertNil(closeResp?["error"])
        XCTAssertNil(try store.getFresh(sid)?.pendingDeleteAt)
        XCTAssertEqual(driver.releasedChats(), ["chat-first-cancel-then-close"])

        let reloaded = SessionStore(directory: stateDir, environment: [:]).get(sid)
        XCTAssertNotNil(reloaded, "cancelled first-turn session must not be removed as an empty shell")
        XCTAssertEqual(reloaded?.chatUUID, "chat-first-cancel-then-close")
        XCTAssertNotNil(reloaded?.closedAt)
        XCTAssertEqual(reloaded?.turnCount, 0)

        // Follow-up gc-chats --apply must reclaim the closed delegated chat.
        var gcDeleted: [String] = []
        let gcCode = GCChatsCommand.run(
            ["--apply"],
            sessions: SessionStore(directory: stateDir, environment: [:]),
            environment: [:],
            now: Date().timeIntervalSince1970,
            chatExists: { $0 == "chat-first-cancel-then-close" },
            deleteChat: { gcDeleted.append($0); return true },
            writeStdout: { _ in }
        )
        XCTAssertEqual(gcCode, 0)
        XCTAssertEqual(gcDeleted, ["chat-first-cancel-then-close"])
        XCTAssertNil(SessionStore(directory: stateDir, environment: [:]).get(sid))
    }

    private func pendingCloseResponseIDKeys(on server: AcpSessionServer) -> [String] {
        for child in Mirror(reflecting: server).children {
            if child.label == "pendingCloseResponseIDs", let map = child.value as? [String: [Any]] {
                return Array(map.keys)
            }
        }
        return []
    }

    func testSessionCloseNearDeliveryReleasesLeaseAndCoalescesResponseIDs() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("close-lease-handoff-\(UUID().uuidString)")
        let cwd = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        final class BlockingDeleteDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.02
            private let lock = NSLock()
            private var observed = false
            let sawObservation = DispatchSemaphore(value: 0)
            let releaseObservation = DispatchSemaphore(value: 0)

            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                existingChatUUID.isEmpty ? "chat-lease-handoff" : existingChatUUID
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
            func releaseSession(chatUUID: String) {}
        }

        let stateDir = root.appendingPathComponent("state")
        let driver = BlockingDeleteDriver()
        let store = SessionStore(directory: stateDir, environment: [:])
        let transport = RecordingTransport()
        let server = AcpSessionServer(
            driver: driver,
            sessions: store,
            mock: false,
            transport: transport,
            environment: [
                "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("lease-handoff.log").path,
                "GEMINI_TASK_ACP_DELETE_ON_CLOSE": "delegated",
            ]
        )
        server.handle([
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": ["protocolVersion": 1, "clientInfo": ["name": "T3 Code"]],
        ])
        server.handle([
            "jsonrpc": "2.0", "id": 2, "method": "session/new",
            "params": ["cwd": cwd.path, "threadId": "thread:delegated-task:lease-handoff"],
        ])
        let sid = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
        server.handle([
            "jsonrpc": "2.0", "id": 3, "method": "session/prompt",
            "params": ["sessionId": sid, "prompt": [["type": "text", "text": "go"]]],
        ])
        XCTAssertEqual(driver.sawObservation.wait(timeout: .now() + 3), .success)

        server.handle(["jsonrpc": "2.0", "id": 4, "method": "session/close", "params": ["sessionId": sid]])
        server.handle(["jsonrpc": "2.0", "id": 5, "method": "session/close", "params": ["sessionId": sid]])
        server.handle(["jsonrpc": "2.0", "method": "session/close", "params": ["sessionId": sid]])
        switch SessionTurnLease.tryAcquire(directory: store.directory, sessionId: sid) {
        case .busy:
            break
        case .acquired(let lease):
            XCTFail("lease must stay held until close responds")
            lease.release()
        case .failed(let err):
            XCTFail("unexpected lease failure errno=\(err)")
        }

        driver.releaseObservation.signal()
        let promptResp = transport.waitForResponse(id: 3, timeout: 3)
        XCTAssertEqual((promptResp?["result"] as? [String: Any])?["stopReason"] as? String, "cancelled")
        let close4 = transport.waitForResponse(id: 4, timeout: 3)
        let close5 = transport.waitForResponse(id: 5, timeout: 3)
        XCTAssertNotNil(close4)
        XCTAssertNotNil(close5)

        switch SessionTurnLease.tryAcquire(directory: store.directory, sessionId: sid) {
        case .acquired(let lease):
            lease.release()
        case .busy:
            XCTFail("lease must be re-acquirable immediately after close responds")
        case .failed(let err):
            XCTFail("unexpected lease failure errno=\(err)")
        }
        XCTAssertEqual(pendingCloseResponseIDKeys(on: server), [])
    }

    func testSessionCloseBudgetExhaustedMissingRowDoesNotClaimMarkedPending() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("close-budget-missing-\(UUID().uuidString)")
        let cwd = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        final class SlowTurnDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.02
            let sawObservation = DispatchSemaphore(value: 0)
            let releaseObservation = DispatchSemaphore(value: 0)
            private let lock = NSLock()
            private var observed = false
            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                existingChatUUID.isEmpty ? "chat-budget-missing" : existingChatUUID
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
            func releaseSession(chatUUID: String) {}
        }

        let logPath = root.appendingPathComponent("budget-missing.log")
        let stateDir = root.appendingPathComponent("state")
        let driver = SlowTurnDriver()
        let store = SessionStore(directory: stateDir, environment: [:])
        let transport = RecordingTransport()
        let server = AcpSessionServer(
            driver: driver,
            sessions: store,
            mock: false,
            transport: transport,
            environment: [
                "GEMINI_TASK_ACP_LOG": logPath.path,
                "GEMINI_TASK_ACP_DELETE_ON_CLOSE": "delegated",
                "GEMINI_TASK_ACP_DELETE_ON_CLOSE_TIMEOUT": "1",
            ]
        )
        server.handle([
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": ["protocolVersion": 1, "clientInfo": ["name": "T3 Code"]],
        ])
        server.handle([
            "jsonrpc": "2.0", "id": 2, "method": "session/new",
            "params": ["cwd": cwd.path, "threadId": "thread:delegated-task:budget-missing"],
        ])
        let sid = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
        server.handle([
            "jsonrpc": "2.0", "id": 3, "method": "session/prompt",
            "params": ["sessionId": sid, "prompt": [["type": "text", "text": "go"]]],
        ])
        XCTAssertEqual(driver.sawObservation.wait(timeout: .now() + 3), .success)
        XCTAssertEqual(store.remove(sid), .written)

        server.handle(["jsonrpc": "2.0", "id": 4, "method": "session/close", "params": ["sessionId": sid]])
        usleep(1_100_000)
        driver.releaseObservation.signal()
        _ = transport.waitForResponse(id: 3, timeout: 3)
        let closeResp = transport.waitForResponse(id: 4, timeout: 3)
        XCTAssertNotNil(closeResp)
        XCTAssertNil(closeResp?["error"])
        let log = (try? String(contentsOf: logPath, encoding: .utf8)) ?? ""
        XCTAssertFalse(log.contains("marked pending deletion and retained record"))
    }

    func testIdleClosePersistsPendingAndTriggersSweep() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("close-delete-missing-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let logPath = root.appendingPathComponent("delete-missing.log")
        let stateDir = root.appendingPathComponent("state")
        let store = SessionStore(directory: stateDir, environment: [:])
        store.upsert(SessionRecord(
            sessionId: "s_del_miss",
            chatUUID: "chat-delete-missing",
            cwd: "/tmp",
            mountDir: nil,
            model: "Neon",
            title: "",
            createdAt: 1,
            updatedAt: 1,
            turnCount: 1,
            threadId: "thread:delegated-task:delete-missing",
            clientKind: .t3Delegated
        ))
        let driver = MockAgentDriver()
        let transport = RecordingTransport()
        let sweep = DispatchSemaphore(value: 0)
        let server = AcpSessionServer(
            driver: driver,
            sessions: store,
            mock: false,
            transport: transport,
            environment: [
                "GEMINI_TASK_ACP_LOG": logPath.path,
                "GEMINI_TASK_ACP_DELETE_ON_CLOSE": "delegated",
            ],
            deleteSweepTrigger: { sweep.signal() }
        )
        server.handle([
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": ["protocolVersion": 1, "clientInfo": ["name": "T3 Code"]],
        ])
        server.handle(["jsonrpc": "2.0", "id": 2, "method": "session/close", "params": ["sessionId": "s_del_miss"]])
        let closeResp = transport.waitForResponse(id: 2, timeout: 3)
        XCTAssertNotNil(closeResp)
        XCTAssertNil(closeResp?["error"])
        let log = (try? String(contentsOf: logPath, encoding: .utf8)) ?? ""
        XCTAssertFalse(log.contains("marked pending deletion and retained record"))
        XCTAssertEqual(sweep.wait(timeout: .now() + 2), .success)
        XCTAssertNotNil(SessionStore(directory: stateDir, environment: [:]).get("s_del_miss")?.pendingDeleteAt)
    }

    func testIdleSessionCloseLeaseFailureDoesNotLeakPendingCloseIDs() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("close-lease-leak-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let stateDir = root.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        let leasePath = stateDir.appendingPathComponent("session-leases")
        try Data("not-a-directory".utf8).write(to: leasePath)

        let store = SessionStore(directory: stateDir, environment: [:])
        store.upsert(SessionRecord(
            sessionId: "s_lease_fail",
            chatUUID: "chat-lease-fail",
            cwd: "/tmp",
            mountDir: nil,
            model: "Neon",
            title: "",
            createdAt: 1,
            updatedAt: 1,
            turnCount: 1
        ))
        let transport = RecordingTransport()
        let server = AcpSessionServer(
            driver: MockAgentDriver(),
            sessions: store,
            mock: true,
            transport: transport,
            environment: [:]
        )
        server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
        server.handle(["jsonrpc": "2.0", "id": 2, "method": "session/close", "params": ["sessionId": "s_lease_fail"]])
        let failResp = transport.waitForResponse(id: 2, timeout: 2)
        XCTAssertNotNil(failResp?["error"])
        XCTAssertEqual(pendingCloseResponseIDKeys(on: server), [])
        server.handle(["jsonrpc": "2.0", "method": "session/close", "params": ["sessionId": "s_lease_fail"]])
        XCTAssertEqual(pendingCloseResponseIDKeys(on: server), [])

        try? FileManager.default.removeItem(at: leasePath)
        try FileManager.default.createDirectory(at: leasePath, withIntermediateDirectories: true)
        server.handle(["jsonrpc": "2.0", "id": 3, "method": "session/close", "params": ["sessionId": "s_lease_fail"]])
        let okResp = transport.waitForResponse(id: 3, timeout: 2)
        XCTAssertNotNil(okResp)
        XCTAssertNil(okResp?["error"])
        XCTAssertEqual(pendingCloseResponseIDKeys(on: server), [])
    }

    func testRunningTurnCloseReleasesLeaseBeforeSweep() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("running-delete-lease-\(UUID().uuidString)")
        let cwd = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        final class SlowDeleteDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.02
            let sawObservation = DispatchSemaphore(value: 0)
            let releaseObservation = DispatchSemaphore(value: 0)
            private let lock = NSLock()
            private var observed = false

            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                existingChatUUID.isEmpty ? "chat-running-delete" : existingChatUUID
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
            func releaseSession(chatUUID: String) {}
        }

        let stateDir = root.appendingPathComponent("state")
        let driver = SlowDeleteDriver()
        let store = SessionStore(directory: stateDir, environment: [:])
        let transport = RecordingTransport()
        let sweep = DispatchSemaphore(value: 0)
        let server = AcpSessionServer(
            driver: driver,
            sessions: store,
            mock: false,
            transport: transport,
            environment: [
                "GEMINI_TASK_ACP_DELETE_ON_CLOSE": "delegated",
                "GEMINI_TASK_ACP_DELETE_ON_CLOSE_TIMEOUT": "5",
            ],
            deleteSweepTrigger: { sweep.signal() }
        )
        server.handle([
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": ["protocolVersion": 1, "clientInfo": ["name": "T3 Code"]],
        ])
        server.handle([
            "jsonrpc": "2.0", "id": 2, "method": "session/new",
            "params": ["cwd": cwd.path, "threadId": "thread:delegated-task:running-delete"],
        ])
        let sid = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
        server.handle([
            "jsonrpc": "2.0", "id": 3, "method": "session/prompt",
            "params": ["sessionId": sid, "prompt": [["type": "text", "text": "go"]]],
        ])
        XCTAssertEqual(driver.sawObservation.wait(timeout: .now() + 3), .success)
        server.handle(["jsonrpc": "2.0", "id": 4, "method": "session/close", "params": ["sessionId": sid]])
        driver.releaseObservation.signal()
        _ = transport.waitForResponse(id: 3, timeout: 3)
        let closeResp = transport.waitForResponse(id: 4, timeout: 3)
        XCTAssertNotNil(closeResp)
        XCTAssertNil(closeResp?["error"])
        XCTAssertNotNil(store.get(sid)?.pendingDeleteAt)
        XCTAssertEqual(sweep.wait(timeout: .now() + 2), .success)
        switch SessionTurnLease.tryAcquire(directory: store.directory, sessionId: sid) {
        case .acquired(let lease):
            lease.release()
        default:
            XCTFail("lease must be released after decoupled close completes")
        }
    }

    func testDecoupledSweeperDrainPendingAndSafetyGuards() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sweeper-guards-\(UUID().uuidString)")
        let stateDir = root.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let now = Date().timeIntervalSince1970
        let store = SessionStore(directory: stateDir, environment: [:])
        // 1. Off-policy delegated record (closedAt set, pendingDeleteAt == nil) must NOT be touched.
        store.upsert(SessionRecord(
            sessionId: "s_off", chatUUID: "chat-off", cwd: "/tmp", mountDir: nil, model: "Neon",
            title: "", createdAt: now - 10, updatedAt: now - 10, turnCount: 1,
            threadId: "thread:delegated-task:off", clientKind: .t3Delegated,
            closedAt: now - 5, pendingDeleteAt: nil
        ))
        // 2. Two records queued for deletion (batch deferRestore test).
        store.upsert(SessionRecord(
            sessionId: "s_p1", chatUUID: "chat-p1", cwd: "/tmp", mountDir: nil, model: "Neon",
            title: "", createdAt: now - 10, updatedAt: now - 10, turnCount: 1,
            threadId: "thread:delegated-task:p1", clientKind: .t3Delegated,
            closedAt: now - 5, pendingDeleteAt: now - 4
        ))
        store.upsert(SessionRecord(
            sessionId: "s_p2", chatUUID: "chat-p2", cwd: "/tmp", mountDir: nil, model: "Neon",
            title: "", createdAt: now - 10, updatedAt: now - 10, turnCount: 1,
            threadId: "thread:delegated-task:p2", clientKind: .t3Delegated,
            closedAt: now - 5, pendingDeleteAt: now - 3
        ))
        // 3. Permanent failure clears pendingDeleteAt while preserving closedAt.
        store.upsert(SessionRecord(
            sessionId: "s_perm", chatUUID: "chat-perm", cwd: "/tmp", mountDir: nil, model: "Neon",
            title: "", createdAt: now - 10, updatedAt: now - 10, turnCount: 1,
            threadId: "thread:delegated-task:perm", clientKind: .t3Delegated,
            closedAt: now - 5, pendingDeleteAt: now - 2
        ))
        // 4. Transient failure keeps pendingDeleteAt intact.
        store.upsert(SessionRecord(
            sessionId: "s_trans", chatUUID: "chat-trans", cwd: "/tmp", mountDir: nil, model: "Neon",
            title: "", createdAt: now - 10, updatedAt: now - 10, turnCount: 1,
            threadId: "thread:delegated-task:trans", clientKind: .t3Delegated,
            closedAt: now - 5, pendingDeleteAt: now - 1
        ))
        // 5. Shared chatUUID with an active sibling (pendingDeleteAt == nil) must NOT be deleted.
        store.upsert(SessionRecord(
            sessionId: "s_dup_del", chatUUID: "chat-shared", cwd: "/tmp", mountDir: nil, model: "Neon",
            title: "", createdAt: now - 10, updatedAt: now - 10, turnCount: 1,
            threadId: "thread:delegated-task:dup", clientKind: .t3Delegated,
            closedAt: now - 5, pendingDeleteAt: now - 0.5
        ))
        store.upsert(SessionRecord(
            sessionId: "s_dup_active", chatUUID: "chat-shared", cwd: "/tmp", mountDir: nil, model: "Neon",
            title: "", createdAt: now - 10, updatedAt: now - 10, turnCount: 1,
            threadId: "thread:main-active", clientKind: .t3Main,
            closedAt: nil, pendingDeleteAt: nil
        ))

        var calls: [(chat: String, deferRestore: Bool)] = []
        var finishCalls = 0
        var highPriority = false
        let code = GCChatsCommand.drainPending(
            sessions: store,
            lookup: { .synthetic($0) },
            deleteChatDetailed: { chatUUID, deferRestore, shouldProceed in
                if chatUUID == "chat-p2" {
                    // Simulate session/resume happening right before acquiring ax-ui.lock.
                    _ = store.mutate("s_p2") {
                        $0.closedAt = nil
                        $0.pendingDeleteAt = nil
                    }
                    XCTAssertFalse(shouldProceed.check(), "resumed session must fail shouldProceed under lock")
                    return .skipped
                }
                XCTAssertTrue(shouldProceed.check())
                calls.append((chatUUID, deferRestore))
                if chatUUID == "chat-perm" { return .permanentFailure(reason: "sidebar_row_not_found") }
                if chatUUID == "chat-trans" { return .transientFailure(reason: "ax_lock_timeout") }
                // Trigger a simulated high-priority arrival after first delete.
                if chatUUID == "chat-p1" { highPriority = true }
                return .deleted
            },
            finishBatch: { finishCalls += 1 },
            hasPendingHighPriority: { highPriority }
        )
        XCTAssertEqual(code, 1)
        XCTAssertEqual(calls.map(\.chat), ["chat-p1", "chat-perm", "chat-trans"])
        XCTAssertTrue(calls[0].deferRestore, "first item with more queued and no high-priority waiter should defer restore")
        XCTAssertTrue(finishCalls >= 1, "must restore batch state when yielding to high-priority waiter")
        XCTAssertNotNil(store.get("s_off"), "off-policy record must remain untouched")
        XCTAssertNil(store.get("s_p1"), "deleted record must be removed")
        XCTAssertNotNil(store.get("s_p2"), "resumed record must survive")
        XCTAssertNil(store.get("s_p2")?.pendingDeleteAt)
        XCTAssertNotNil(store.get("s_perm")?.closedAt, "permanent failure must preserve closedAt")
        XCTAssertNil(store.get("s_perm")?.pendingDeleteAt, "permanent failure must clear pendingDeleteAt")
        XCTAssertNotNil(store.get("s_trans")?.pendingDeleteAt, "transient failure must retain pendingDeleteAt")
        XCTAssertNotNil(store.get("s_dup_del"), "record sharing chatUUID with active sibling must not be deleted")
        XCTAssertNotNil(store.get("s_dup_active"))

        // Transient chatExists error must retain pendingDeleteAt rather than clearing it permanently.
        let storeErrCode = GCChatsCommand.drainPending(
            sessions: store,
            lookup: { chatUUID in
                if chatUUID == "chat-trans" {
                    throw DriverError(message: "cannot open ChatInfo2.store read-only")
                }
                return .synthetic(chatUUID)
            },
            deleteChatDetailed: { _, _, _ in
                XCTFail("must not delete when chatExists throws")
                return .skipped
            }
        )
        XCTAssertEqual(storeErrCode, 1)
        XCTAssertNotNil(store.get("s_trans")?.pendingDeleteAt, "chatExists throw must retain pendingDeleteAt")

        // Hidden --drain-pending mode must reject any extra/conflicting flags with exit code 2.
        XCTAssertEqual(GCChatsCommand.run(["--drain-pending", "--dry-run"]), 2)
        XCTAssertEqual(GCChatsCommand.run(["--drain-pending", "--bogus"]), 2)

        // When a pending sibling holds an active SessionTurnLease on a shared chatUUID, drainPending must not delete.
        let sharedDelAt = now - 0.1
        _ = store.upsert(SessionRecord(
            sessionId: "s_shared_a", chatUUID: "chat-leased-shared", cwd: "/tmp", mountDir: nil, model: "Neon",
            title: "", createdAt: now - 10, updatedAt: now - 10, turnCount: 1,
            threadId: "thread:delegated-task:shared-a", clientKind: .t3Delegated,
            closedAt: now - 1, pendingDeleteAt: sharedDelAt
        ))
        _ = store.upsert(SessionRecord(
            sessionId: "s_shared_b", chatUUID: "chat-leased-shared", cwd: "/tmp", mountDir: nil, model: "Neon",
            title: "", createdAt: now - 10, updatedAt: now - 10, turnCount: 1,
            threadId: "thread:delegated-task:shared-b", clientKind: .t3Delegated,
            closedAt: now - 1, pendingDeleteAt: sharedDelAt
        ))
        guard case .acquired(let siblingLease) = SessionTurnLease.tryAcquire(directory: store.directory, sessionId: "s_shared_b") else {
            XCTFail("expected to acquire sibling lease")
            return
        }
        defer { siblingLease.release() }
        let sharedCode = GCChatsCommand.drainPending(
            sessions: store,
            lookup: { .synthetic($0) },
            deleteChatDetailed: { chatUUID, _, _ in
                if chatUUID == "chat-leased-shared" {
                    XCTFail("must not delete shared chat while sibling lease is held")
                }
                return .skipped
            }
        )
        XCTAssertEqual(sharedCode, 0)
        XCTAssertNotNil(store.get("s_shared_a")?.pendingDeleteAt)
        XCTAssertNotNil(store.get("s_shared_b")?.pendingDeleteAt)
    }

    func testDetachedProcessLauncherIsolation() throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("detached-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }

        let pid = DetachedProcessLauncher.launchDetached(
            executablePath: "/bin/sh",
            arguments: ["-c", "sleep 0.4; /usr/bin/python3 -c 'import os,sys; open(sys.argv[1], \"w\").write(str(os.getsid(0)))' '\(marker.path)'"]
        )
        guard let childPID = pid else {
            XCTFail("expected valid detached child pid")
            return
        }
        let parentSID = getsid(getpid())
        let childSID = getsid(childPID)
        XCTAssertTrue(childSID > 0, "getsid(childPID) must succeed, got \(childSID)")
        XCTAssertNotEqual(childSID, parentSID, "detached child must run in its own session (POSIX_SPAWN_SETSID)")

        let deadline = Date().addingTimeInterval(3.0)
        var recorded = ""
        while Date() < deadline {
            if let text = try? String(contentsOf: marker, encoding: .utf8) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if Int32(trimmed) != nil {
                    recorded = trimmed
                    break
                }
            }
            usleep(25_000)
        }
        XCTAssertEqual(Int32(recorded), childSID, "marker must record the detached child's own session id, got '\(recorded)'")
    }

    func testManualGCRevalidatesResumedLeasedAndSharedSessions() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("manual-gc-guards-\(UUID().uuidString)")
        let stateDir = root.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let now = Date().timeIntervalSince1970
        let store = SessionStore(directory: stateDir, environment: [:])

        // 1. Session closed when snapshot is taken, then resumed during chatExists lookup.
        _ = store.upsert(SessionRecord(
            sessionId: "s_resumed", chatUUID: "chat-resumed", cwd: "/tmp", mountDir: nil, model: "Neon",
            title: "", createdAt: now - 10, updatedAt: now, turnCount: 1,
            threadId: "thread:delegated-task:resumed", clientKind: .t3Delegated,
            closedAt: now - 1, pendingDeleteAt: now - 1
        ))
        // 2. Closed delegated session whose lease is actively held.
        _ = store.upsert(SessionRecord(
            sessionId: "s_leased", chatUUID: "chat-leased", cwd: "/tmp", mountDir: nil, model: "Neon",
            title: "", createdAt: now - 10, updatedAt: now, turnCount: 1,
            threadId: "thread:delegated-task:leased", clientKind: .t3Delegated,
            closedAt: now - 1, pendingDeleteAt: now - 1
        ))
        // 3. Closed delegated session sharing a chatUUID with a protected main session.
        _ = store.upsert(SessionRecord(
            sessionId: "s_shared_del", chatUUID: "chat-shared-main", cwd: "/tmp", mountDir: nil, model: "Neon",
            title: "", createdAt: now - 7200, updatedAt: now - 7200, turnCount: 1,
            threadId: "thread:delegated-task:shared", clientKind: .t3Delegated,
            closedAt: now - 1, pendingDeleteAt: nil
        ))
        _ = store.upsert(SessionRecord(
            sessionId: "s_shared_main", chatUUID: "chat-shared-main", cwd: "/tmp", mountDir: nil, model: "Neon",
            title: "", createdAt: now - 7200, updatedAt: now - 7200, turnCount: 1,
            threadId: "thread:main-protected", clientKind: .t3Main,
            closedAt: nil, pendingDeleteAt: nil
        ))
        // 4. Eligible delegated session whose delete proceeds normally.
        _ = store.upsert(SessionRecord(
            sessionId: "s_ok", chatUUID: "chat-ok", cwd: "/tmp", mountDir: nil, model: "Neon",
            title: "", createdAt: now - 7200, updatedAt: now - 7200, turnCount: 1,
            threadId: "thread:delegated-task:ok", clientKind: .t3Delegated,
            closedAt: now - 1, pendingDeleteAt: nil
        ))

        guard case .acquired(let activeLease) = SessionTurnLease.tryAcquire(directory: stateDir, sessionId: "s_leased") else {
            XCTFail("expected to acquire active lease on s_leased")
            return
        }
        defer { activeLease.release() }

        var deletedChats: [String] = []
        let summary = GCChatsCommand.execute(
            options: GCChatsOptions(apply: true, all: false, olderThan: 0),
            sessions: store,
            now: now,
            chatExists: { chatUUID in
                if chatUUID == "chat-resumed" {
                    _ = store.mutate("s_resumed") {
                        $0.closedAt = nil
                        $0.pendingDeleteAt = nil
                        $0.updatedAt = now
                    }
                }
                return true
            },
            deleteChat: { chatUUID in
                deletedChats.append(chatUUID)
                return true
            }
        )

        XCTAssertEqual(summary.failedCount, 0)
        XCTAssertEqual(deletedChats, ["chat-ok"])
        XCTAssertNotNil(store.get("s_resumed"), "resumed session must survive manual GC")
        XCTAssertNotNil(store.get("s_leased"), "leased session must survive manual GC")
        XCTAssertNotNil(store.get("s_shared_del"), "delegated sibling sharing main chat must survive --delegated-only")
        XCTAssertNotNil(store.get("s_shared_main"), "main session must survive --delegated-only")
        XCTAssertNil(store.get("s_ok"), "eligible session must be deleted and removed")

        // Verify deleteChatDetailed's under-lock shouldProceed check blocks a late resume.
        _ = store.upsert(SessionRecord(
            sessionId: "s_late_resume", chatUUID: "chat-late-resume", cwd: "/tmp", mountDir: nil, model: "Neon",
            title: "", createdAt: now - 7200, updatedAt: now - 7200, turnCount: 1,
            threadId: "thread:delegated-task:late", clientKind: .t3Delegated,
            closedAt: now - 1, pendingDeleteAt: nil
        ))
        var ignored: Set<GCChatsCommand.PendingDeleteKey> = []
        let lateSummary = GCChatsCommand.execute(
            options: GCChatsOptions(apply: true, all: false, olderThan: 3600),
            sessions: store,
            now: now,
            lookup: { .synthetic($0) },
            deleteChatDetailed: { chatUUID, _, shouldProceed in
                XCTAssertEqual(chatUUID, "chat-late-resume")
                _ = store.mutate("s_late_resume") {
                    $0.closedAt = nil
                    $0.updatedAt = now
                }
                XCTAssertFalse(shouldProceed.check(), "shouldProceed must turn false when resumed before AX lock")
                return .skipped
            },
            attemptedPendingKeys: &ignored
        )
        XCTAssertEqual(lateSummary.failedCount, 0)
        XCTAssertEqual(lateSummary.deletedChatCount, 0)
        XCTAssertNotNil(store.get("s_late_resume"))
    }

    func testManualGCApplyDrainsPendingQueuedWhileHoldingLock() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("manual-gc-drain-\(UUID().uuidString)")
        let stateDir = root.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let now = Date().timeIntervalSince1970
        let store = SessionStore(directory: stateDir, environment: [:])
        _ = store.upsert(SessionRecord(
            sessionId: "s_old", chatUUID: "chat-old", cwd: "/tmp", mountDir: nil, model: "Neon",
            title: "", createdAt: now - 7200, updatedAt: now - 7200, turnCount: 1,
            threadId: "thread:delegated-task:old", clientKind: .t3Delegated
        ))
        _ = store.upsert(SessionRecord(
            sessionId: "s_recent", chatUUID: "chat-recent", cwd: "/tmp", mountDir: nil, model: "Neon",
            title: "", createdAt: now, updatedAt: now, turnCount: 1,
            threadId: "thread:delegated-task:recent", clientKind: .t3Delegated
        ))
        _ = store.upsert(SessionRecord(
            sessionId: "s_fail_pending", chatUUID: "chat-fail-pending", cwd: "/tmp", mountDir: nil, model: "Neon",
            title: "", createdAt: now - 7200, updatedAt: now - 7200, turnCount: 1,
            threadId: "thread:delegated-task:fail", clientKind: .t3Delegated,
            closedAt: now - 7200, pendingDeleteAt: now - 1
        ))

        var concurrentSweeperDeleteCalls = 0
        var concurrentSweeperResult: Int32 = -1
        var deletedCalls: [String] = []
        let exitCode = GCChatsCommand.runManualApplyWithLock(
            arguments: ["--apply", "--older-than", "3600"],
            sessions: store,
            now: now,
            lockTimeout: 2,
            lookup: { .synthetic($0) },
            deleteChatDetailed: { chatUUID, _, shouldProceed in
                guard shouldProceed.check() else { return .skipped }
                deletedCalls.append(chatUUID)
                if chatUUID == "chat-old" {
                    // Simulate a close + detached sweeper arriving while manual GC holds gc.lock.
                    _ = store.mutate("s_recent") {
                        $0.closedAt = now
                        $0.pendingDeleteAt = now
                    }
                    concurrentSweeperResult = GCChatsCommand.drainPending(
                        sessions: store,
                        lookup: { .synthetic($0) },
                        deleteChatDetailed: { _, _, _ in
                            concurrentSweeperDeleteCalls += 1
                            return .deleted
                        }
                    )
                    return .deleted
                }
                if chatUUID == "chat-fail-pending" {
                    return .transientFailure(reason: "ax_lock_timeout")
                }
                return .deleted
            },
            writeStdout: { _ in }
        )

        XCTAssertEqual(exitCode, 1, "manual failure on chat-fail-pending must be preserved")
        XCTAssertEqual(concurrentSweeperResult, 0)
        XCTAssertEqual(concurrentSweeperDeleteCalls, 0, "concurrent sweeper must back off while manual GC holds gc.lock")
        XCTAssertNil(store.get("s_old"))
        XCTAssertNil(store.get("s_recent"), "manual GC must drain newly queued pendingDeleteAt after releasing gc.lock")
        XCTAssertNotNil(store.get("s_fail_pending")?.pendingDeleteAt, "transient failure must retain pendingDeleteAt")
        XCTAssertEqual(
            deletedCalls.filter { $0 == "chat-fail-pending" }.count,
            1,
            "failed pendingDeleteAt record already attempted by manual pass must not be retried immediately"
        )
        XCTAssertTrue(deletedCalls.contains("chat-recent"))
    }

    func testManualGCDelegatedOnlyDoesNotDrainPreExistingMainPending() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("manual-gc-scope-\(UUID().uuidString)")
        let stateDir = root.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let now = Date().timeIntervalSince1970
        let store = SessionStore(directory: stateDir, environment: [:])
        // Pre-existing main chat with pendingDeleteAt must NOT be swept by --delegated-only.
        _ = store.upsert(SessionRecord(
            sessionId: "s_main_pre", chatUUID: "chat-main-pre", cwd: "/tmp", mountDir: nil, model: "Neon",
            title: "", createdAt: now - 10, updatedAt: now, turnCount: 1,
            threadId: "thread:main-1", clientKind: .t3Main,
            closedAt: now - 1, pendingDeleteAt: now - 1
        ))
        // Pre-existing old delegated chat to trigger a manual delete window.
        _ = store.upsert(SessionRecord(
            sessionId: "s_old_del", chatUUID: "chat-old-del", cwd: "/tmp", mountDir: nil, model: "Neon",
            title: "", createdAt: now - 7200, updatedAt: now - 7200, turnCount: 1,
            threadId: "thread:delegated-task:old", clientKind: .t3Delegated
        ))
        // Recent delegated chat that closes DURING the manual pass.
        _ = store.upsert(SessionRecord(
            sessionId: "s_new_del", chatUUID: "chat-new-del", cwd: "/tmp", mountDir: nil, model: "Neon",
            title: "", createdAt: now, updatedAt: now, turnCount: 1,
            threadId: "thread:delegated-task:new", clientKind: .t3Delegated
        ))

        var deletedTargets: [String] = []
        var output = Data()
        let rc = GCChatsCommand.runManualApplyWithLock(
            arguments: ["--apply", "--delegated-only", "--json"],
            sessions: store,
            environment: ["GEMINI_TASK_ACP_DELETE_ON_CLOSE": "off"],
            now: now,
            lockTimeout: 2,
            lookup: { .synthetic($0) },
            deleteChatDetailed: { chatUUID, _, shouldProceed in
                guard shouldProceed.check() else { return .skipped }
                deletedTargets.append(chatUUID)
                if chatUUID == "chat-old-del" {
                    _ = store.mutate("s_new_del") {
                        $0.closedAt = now
                        $0.pendingDeleteAt = now
                    }
                }
                return .deleted
            },
            writeStdout: { output.append($0) }
        )

        XCTAssertEqual(rc, 0)
        guard let report = (try? JSONSerialization.jsonObject(with: output)) as? [String: Any] else {
            return XCTFail("expected json summary")
        }
        XCTAssertEqual(report["deletedChatCount"] as? Int, 1)
        XCTAssertEqual(report["skippedNonDelegatedCount"] as? Int, 1)
        XCTAssertFalse(deletedTargets.contains("chat-main-pre"), "pre-existing main pending chat must not be swept by --delegated-only")
        XCTAssertTrue(deletedTargets.contains("chat-old-del"))
        XCTAssertTrue(deletedTargets.contains("chat-new-del"), "newly queued close during lock window must still be caught up")
        XCTAssertNotNil(store.get("s_main_pre"))
        XCTAssertNil(store.get("s_old_del"))
        XCTAssertNil(store.get("s_new_del"))

        // With no eligible delegated chats, --apply --delegated-only --json reports 0 and deletes nothing.
        var noOpDeleted: [String] = []
        var noOpOutput = Data()
        let noOpRC = GCChatsCommand.runManualApplyWithLock(
            arguments: ["--apply", "--delegated-only", "--json"],
            sessions: store,
            environment: ["GEMINI_TASK_ACP_DELETE_ON_CLOSE": "off"],
            now: now,
            lockTimeout: 2,
            lookup: { .synthetic($0) },
            deleteChatDetailed: { chatUUID, _, shouldProceed in
                guard shouldProceed.check() else { return .skipped }
                noOpDeleted.append(chatUUID)
                return .deleted
            },
            writeStdout: { noOpOutput.append($0) }
        )
        XCTAssertEqual(noOpRC, 0)
        XCTAssertEqual(noOpDeleted, [])
        XCTAssertNotNil(store.get("s_main_pre"))
    }

    func testDrainPendingWaitsForManualGCLockAndDeletesPendingMainSession() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("delayed-sweeper-\(UUID().uuidString)")
        let stateDir = root.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let now = Date().timeIntervalSince1970
        let manualStore = SessionStore(directory: stateDir, environment: [:])
        let sweeperStore = SessionStore(directory: stateDir, environment: [:])
        _ = manualStore.upsert(SessionRecord(
            sessionId: "s_main", chatUUID: "chat-main", cwd: "/tmp", mountDir: nil, model: "Neon",
            title: "", createdAt: now - 10, updatedAt: now, turnCount: 1,
            threadId: "thread:main-1", clientKind: .t3Main,
            closedAt: now - 1, pendingDeleteAt: now - 1
        ))
        _ = manualStore.upsert(SessionRecord(
            sessionId: "s_old_del", chatUUID: "chat-old-del", cwd: "/tmp", mountDir: nil, model: "Neon",
            title: "", createdAt: now - 7200, updatedAt: now - 7200, turnCount: 1,
            threadId: "thread:delegated-task:old", clientKind: .t3Delegated
        ))

        let sweeperStarted = DispatchSemaphore(value: 0)
        let sweeperDone = DispatchSemaphore(value: 0)
        var sweeperRC: Int32 = -1
        var sweeperDeleted: [String] = []
        var manualDeleted: [String] = []

        let manualRC = GCChatsCommand.runManualApplyWithLock(
            arguments: ["--apply", "--delegated-only"],
            sessions: manualStore,
            now: now,
            lockTimeout: 2,
            lookup: { .synthetic($0) },
            deleteChatDetailed: { chatUUID, _, shouldProceed in
                guard shouldProceed.check() else { return .skipped }
                manualDeleted.append(chatUUID)
                if chatUUID == "chat-old-del" {
                    // Spawn delayed sweeper while manual GC holds gc.lock.
                    DispatchQueue.global().async {
                        sweeperStarted.signal()
                        sweeperRC = GCChatsCommand.drainPending(
                            sessions: sweeperStore,
                            lookup: { .synthetic($0) },
                            deleteChatDetailed: { id, _, check in
                                guard check.check() else { return .skipped }
                                sweeperDeleted.append(id)
                                return .deleted
                            },
                            lockTimeout: 3.0
                        )
                        sweeperDone.signal()
                    }
                    _ = sweeperStarted.wait(timeout: .now() + 2.0)
                    // Keep holding gc.lock briefly so sweeper hits lock contention and must wait.
                    Thread.sleep(forTimeInterval: 0.15)
                }
                return .deleted
            },
            writeStdout: { _ in }
        )

        XCTAssertEqual(manualRC, 0)
        XCTAssertEqual(manualDeleted, ["chat-old-del"], "manual --delegated-only must not touch main session")
        XCTAssertEqual(sweeperDone.wait(timeout: .now() + 4.0), .success, "waiting sweeper must finish after manual GC unlocks")
        XCTAssertEqual(sweeperRC, 0)
        XCTAssertEqual(sweeperDeleted, ["chat-main"], "delayed sweeper must wait for gc.lock and drain pending main session")
        XCTAssertNil(sweeperStore.get("s_main"))
        XCTAssertNil(manualStore.get("s_old_del"))

        // Non-zero lockTimeout returns 1 when lock cannot be acquired in time.
        guard let heldFD = GCChatsCommand.tryAcquireGCLock(directory: stateDir, timeout: 0) else {
            return XCTFail("expected to hold gc.lock")
        }
        defer { GCChatsCommand.releaseGCLock(heldFD) }
        let timedOutRC = GCChatsCommand.drainPending(
            sessions: sweeperStore,
            lookup: { .synthetic($0) },
            deleteChatDetailed: { _, _, _ in .skipped },
            lockTimeout: 0.1
        )
        XCTAssertEqual(timedOutRC, 1, "drainPending with lockTimeout>0 must report timeout rather than silently succeeding")
    }
}

extension ChatHistoryCleanupTests {
    private func pending(_ id: String = "A") -> SessionRecord {
        SessionRecord(sessionId: id, chatUUID: id, cwd: "/tmp", model: "Neon", title: "",
                      createdAt: 1, updatedAt: 2, turnCount: 1, clientKind: .t3Delegated,
                      closedAt: 100, pendingDeleteAt: 101)
    }

    func testExplicitAgeAndStrictState() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SessionStore(directory: dir, environment: [:])
        XCTAssertEqual(try store.allFreshStrict(), [])
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("sessions.json")
        try Data("[]".utf8).write(to: file)
        XCTAssertEqual(try store.allFreshStrict(), [])
        try FileManager.default.removeItem(at: file)
        XCTAssertNil(try? store.allFreshStrict())
        try Data("[]".utf8).write(to: file)
        let invalid = SessionStore(directory: file, environment: [:])
        XCTAssertNil(try? invalid.allFreshStrict())
        XCTAssertEqual(GCChatsCommand.inspectReclaimable(sessions: invalid).status, "WARN")
        XCTAssertEqual(GCChatsCommand.drainPending(sessions: invalid, lookup: { .synthetic($0) },
            deleteChatDetailed: { _, _, _ in .deleted }), 1)
        var row = pending()
        for kind: SessionClientKind? in [.t3Main, .generic, nil, .t3Delegated] {
            row.clientKind = kind
            row.threadId = "thread:delegated-task:x"
            XCTAssertEqual(row.isDelegated, kind == .t3Delegated)
            row.threadId = "thread:delegated-task:"
            XCTAssertFalse(row.isDelegated)
        }
        _ = store.upsert(pending())
        for args in [["--older-than", "3600"], ["--older-than=3600"]] {
            for apply in [true, false] {
                let options = try GCChatsCommand.parseArguments(args + (apply ? ["--apply", "--all"] : [])).get()
                for now in [99.0, 3699, 3700] {
                    var clicks = 0
                    let result = GCChatsCommand.execute(options: options, sessions: store, now: now,
                        chatExists: { _ in true }, deleteChat: { _ in clicks += 1; return false })
                    XCTAssertEqual(clicks, apply && now == 3700 ? 1 : 0)
                    XCTAssertEqual(result.liveChatCount, now == 3700 ? 1 : 0)
                    XCTAssertEqual(result.skippedRecentCount, now < 3700 ? 1 : 0)
                    if apply && now == 3700 { break }
                }
            }
        }
        for id in ["", "A"] {
            var recent = pending()
            recent.chatUUID = id
            recent.updatedAt = 4000
            _ = store.upsert(recent)
            for age in ["3600", "0"] {
                let options = try GCChatsCommand.parseArguments(["--apply", "--all", "--older-than", age]).get()
                let result = GCChatsCommand.execute(options: options, sessions: store, now: 3900,
                    chatExists: { _ in false }, deleteChat: { _ in XCTFail("future"); return false })
                XCTAssertEqual(result.skippedRecentCount, 1)
                XCTAssertNotNil(try store.getFresh("A"))
            }
        }
        XCTAssertNil(try? GCChatsCommand.parseArguments(["--older-than=1e100"]).get())
        XCTAssertEqual(RuntimeConfig.gcMinAge(environment: [RuntimeConfig.gcMinAgeKey: "1e100"]), 3600)
        let data = try JSONEncoder().encode(pending())
        let json = String(decoding: data, as: UTF8.self)
        var damaged = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        damaged["clientKind"] = ["bad"]
        let malformed = String(decoding: try JSONSerialization.data(withJSONObject: [damaged]), as: UTF8.self)
        for bad in [malformed, "{", "[\(json),{}]", "[\(json),\(json)]"] {
            try Data(bad.utf8).write(to: dir.appendingPathComponent("sessions.json"))
            XCTAssertFalse(GCChatsCommand.inspectReclaimable(sessions: store).registryReadable)
            XCTAssertEqual(GCChatsCommand.drainPending(sessions: store, lookup: { .synthetic($0) },
                deleteChatDetailed: { _, _, _ in XCTFail("invalid pending"); return .deleted }), 1)
            XCTAssertEqual(GCChatsCommand.execute(options: GCChatsOptions(olderThan: 0), sessions: store,
                now: 500, chatExists: { _ in true }, deleteChat: { _ in false }).failedCount, 1)
            var output = Data()
            defer { XCTAssertEqual(try? Data(contentsOf: file), Data(bad.utf8)) }
            let rc = GCChatsCommand.runManualApplyWithLock(arguments: ["--apply", "--json"],
                sessions: store, lockTimeout: 0, lookup: { .synthetic($0) },
                deleteChatDetailed: { _, _, _ in XCTFail("bad state"); return .deleted },
                writeStdout: { output.append($0) })
            XCTAssertEqual(rc, 1)
            XCTAssertEqual((try JSONSerialization.jsonObject(with: output) as? [String: Any])?["ok"] as? Bool, false)
        }
    }

    func testDeletionOwnershipAndRestart() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("db").path
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        func sql(_ s: String) { XCTAssertEqual(sqlite3_exec(db, s, nil, nil, nil), SQLITE_OK) }
        sql("CREATE TABLE ZCHATINFOSTOREDMODEL(Z_PK INTEGER PRIMARY KEY, ZCHATUUID TEXT, ZROBINCONVERSATIONID TEXT, Z_OPT INTEGER)")
        sql("INSERT INTO ZCHATINFOSTOREDMODEL VALUES (1,'A','B',2),(2,'c_B','B',1)")
        func openStore() -> SessionStore { SessionStore(directory: dir, environment: [:]) }
        let chats = PersistentChatStore(pathProvider: { path })
        XCTAssertNil(try? chats.binding("A"))
        XCTAssertNil(try? chats.binding("B"))
        sql("DELETE FROM ZCHATINFOSTOREDMODEL WHERE Z_PK=2")
        let target = try chats.binding("A")
        XCTAssertEqual(target.uuid, "A")
        XCTAssertNil(try? chats.binding("B"))
        let sessions = openStore()
        _ = sessions.upsert(pending())
        let ambiguous = GCChatsCommand.inspectReclaimable(sessions: sessions, lookup: { _ in throw BindingError.ambiguous })
        XCTAssertTrue(ambiguous.dbReadable)
        XCTAssertEqual(ambiguous.status, "WARN")
        XCTAssertTrue(ambiguous.text(locale: .zhHans).contains("未确认"))
        var active = pending("B")
        active.pendingDeleteAt = nil
        active.closedAt = nil
        _ = sessions.upsert(active)
        XCTAssertEqual(GCChatsCommand.drainPending(sessions: sessions, lookup: chats.binding,
            deleteChatDetailed: { _, _, _ in XCTFail("active Robin sibling"); return .deleted }), 0)
        XCTAssertEqual(try sessions.allFreshStrict().count, 2)
        _ = sessions.remove("B")
        var presses = 0
        func drain() -> Int32 {
            GCChatsCommand.drainPending(sessions: openStore(), lookup: chats.binding,
                deleteChatDetailed: { _, _, gate in
                    guard gate.begin() else { return .skipped }
                    XCTAssertTrue(gate.check())
                    presses += 1
                    return .resultUnknown
                })
        }
        XCTAssertEqual(drain(), 1)
        XCTAssertNotNil(openStore().get("A")?.deleteAttempt)
        XCTAssertEqual(drain(), 1)
        XCTAssertEqual(GCChatsCommand.runManualApplyWithLock(arguments: ["--apply", "--all"],
            sessions: openStore(), lockTimeout: 0, lookup: chats.binding,
            deleteChatDetailed: { _, _, _ in XCTFail("retry"); return .deleted }, writeStdout: { _ in }), 1)
        let transport = RecordingTransport()
        let server = AcpSessionServer(driver: MockAgentDriver(), sessions: openStore(), mock: false,
                                      transport: transport, environment: [:])
        server.handle(["id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
        for (i, method) in ["resume", "set_title", "set_model", "set_config_option", "prompt"].enumerated() {
            server.handle(["id": i+2, "method": "session/" + method, "params": [
                "sessionId": "A", "title": "x", "modelId": "Neon", "configId": "model", "value": "Neon", "prompt": [["type":"text","text":"hi"]]
            ]])
            XCTAssertNotNil(transport.response(id: i+2)?["error"])
        }
        XCTAssertEqual(openStore().get("A")?.chatUUID, "A")
        let report = GCChatsCommand.inspectReclaimable(sessions: openStore(), lookup: chats.binding)
        XCTAssertTrue(report.dbReadable)
        XCTAssertEqual(report.status, "WARN")
        XCTAssertFalse(report.text(locale: .en).contains("DB unreadable"))
        XCTAssertEqual(GCChatsCommand.drainPending(sessions: openStore(), lookup: { key in
            let other = ChatIDNormalizer.idsMatch(key, "A") ? "B" : "A"
            sql("UPDATE ZCHATINFOSTOREDMODEL SET ZCHATUUID='\(other)', ZROBINCONVERSATIONID='\(other)'")
            return try chats.binding(key)
        }, deleteChatDetailed: { _, _, _ in XCTFail("mixed snapshots"); return .deleted }), 1)
        XCTAssertNotNil(openStore().get("A")?.deleteAttempt)
        sqlite3_close(db)
        db = nil
        try FileManager.default.moveItem(atPath: path, toPath: path + ".original")
        var other: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &other), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(other, "CREATE TABLE ZCHATINFOSTOREDMODEL(ZCHATUUID TEXT, ZROBINCONVERSATIONID TEXT)", nil, nil, nil), SQLITE_OK)
        sqlite3_close(other)
        XCTAssertFalse(chats.disappeared(target))
        XCTAssertEqual(drain(), 1)
        XCTAssertNotNil(openStore().get("A")?.deleteAttempt)
        try FileManager.default.removeItem(atPath: path)
        try FileManager.default.moveItem(atPath: path + ".original", toPath: path)
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        sql("DELETE FROM ZCHATINFOSTOREDMODEL")
        XCTAssertEqual(drain(), 0)
        XCTAssertNil(openStore().get("A"))
        XCTAssertEqual(presses, 1)
        sql("INSERT INTO ZCHATINFOSTOREDMODEL VALUES (1,'A','B',2)")
        _ = openStore().upsert(pending())
        for risk in ["preflight", "success", "rollbackFailure"] {
            if risk == "rollbackFailure" {
                sql("INSERT INTO ZCHATINFOSTOREDMODEL VALUES (1,'A','B',2)")
                _ = openStore().upsert(pending())
            }
            var clicks = [Int]()
            let rc = GCChatsCommand.drainPending(sessions: openStore(), lookup: chats.binding,
                deleteChatDetailed: { _, _, gate in
                    var ui: DeleteControlFlow<Int>? = .empty
                    let result = DeleteControlFlow<Int>.run(snapshot: { ui }, show: { ui = .menu(1,2) },
                        wait: { _, check in _ = check() }, valid: gate.check, begin: {
                            guard gate.begin() else { return false }
                            if risk != "success" { ui = nil }
                            if risk == "rollbackFailure" {
                                var linked = self.pending("linked")
                                linked.chatUUID = "c_A"
                                _ = openStore().upsert(linked)
                            }
                            return true
                        }, rollback: gate.rollback, press: { node in
                            clicks.append(node)
                            if node == 2 { ui = .sheet(3,4) } else { sql("DELETE FROM ZCHATINFOSTOREDMODEL") }
                            return true
                        }, cancel: { _ in }, menuTimeout: 1)
                    return result == .confirmClicked && chats.disappeared(gate.target) ? .deleted : .resultUnknown
                })
            XCTAssertEqual(clicks, risk == "success" ? [2,4] : [])
            XCTAssertEqual(rc, risk == "success" ? 0 : 1)
            if risk == "preflight" { XCTAssertEqual(openStore().get("A"), pending()) }
            if risk == "rollbackFailure" {
                XCTAssertNotNil(openStore().get("A")?.deleteAttempt)
                XCTAssertNotNil(openStore().get("linked"))
            }
            if risk == "success" { XCTAssertNil(openStore().get("A")) }
        }
    }

    func testDeleteAXTree() {
        for risk in ["nestedMenu", "nestedSheet", "wrongRow", "foreignAttribute", "renamed", "switched", "ok", "zh"] {
            var presses = [Int](), restored = [Int](), cancelled = [Int]()
            var shown = false
            var main = 20
            let roles = [0:"AXApplication", 9:"AXRow", 20:"AXWindow", 30:"AXWindow", 10:"AXButton",
                         1:"AXMenu", 2:"AXMenuItem", 3:"AXSheet", 4:"AXButton", 6:"AXGroup"]
            let parents = [10:9, 9:20, 1:risk == "nestedMenu" ? 30 : 6, 6:10, 2:1,
                           3:risk == "nestedSheet" ? 30 : 20, 4:3, 30:risk == "nestedMenu" ? 10 : 20]
            let id = "sidebar.conversation." + (risk == "wrongRow" ? "B" : risk == "zh" ? "c_A" : "A")
            let label = risk == "zh" ? "删除" : "Delete"
            let tree = DeleteTree<Int>(window: 20, role: { roles[$0] ?? "" }, parent: { parents[$0] },
                windowConsistent: { risk != "foreignAttribute" || $0 != 6 },
                identifier: { [10:id, 4:"action-button-1", 2:"performAction"][$0] ?? "" },
                title: { risk == "renamed" && $0 == 4 ? "Archive" : label }, description: { _ in "" },
                children: { [0:[20], 20:[10], 10:shown && presses.isEmpty ? [6] : [], 6:[1], 1:[2], 3:[4]][$0] ?? [] },
                sheets: { $0 == 20 && !presses.isEmpty ? [3] : [] }, enabled: { _ in true },
                titleMatches: { _ in GeminiUICatalog.isDeleteConfirmSheetTitle(risk == "zh" ? "要删除此任务吗？" : "Delete this chat?") })
            _ = DeleteControlFlow<Int>.run(snapshot: {
                tree.snapshot(root: 0, row: 10, uuid: "A", aliases: ["A","B","c_A"], preflight: { main == 20 }, pin: { main == 20 })
            }, show: { shown = true }, wait: { _, check in _ = check() }, valid: { true }, begin: { true },
            press: { presses.append($0); if risk == "switched" { main = 30 }; return true },
            cancel: { cancelled.append($0) }, menuTimeout: 1)
            DeleteControlFlow<Int>.restore(original: 20, current: { main }, scroll: { restored.append(main) },
                collapse: { restored.append(main) })
            XCTAssertEqual(restored, risk == "switched" ? [] : [20,20])
            XCTAssertEqual(cancelled, [])
            XCTAssertEqual(presses, ["ok","zh"].contains(risk) ? [2,4] :
                (["nestedSheet","renamed","switched"].contains(risk) ? [2] : []), risk)
        }
        for risk in ["gone","stuck","changed","duplicate","foreign"] {
            var calls = [Int]()
            let result = DeleteControlFlow<Int>.clearOrphan(read: {
                if risk == "foreign" { return nil }
                if risk == "duplicate" { return [3,4] }
                if !calls.isEmpty && risk == "gone" { return [] }
                return [3]
            }, owned: { _ in risk != "changed" }, cancel: { calls.append($0) },
            wait: { check in check() })
            XCTAssertEqual(result, risk == "gone")
            XCTAssertEqual(calls, ["gone","stuck"].contains(risk) ? [3] : [])
        }
    }

    func testOwnedDeleteControls() {
        for risk in ["staleMenu", "staleConfirm", "lateMenu", "lateConfirm", "missingMenuItem", "missingButton", "old", "otherWindow", "foreign", "multiple", "truncated", "changed", "db", "write",
                     "staleButton", "noSheet", "confirmError", "otherSheet", "ok"] {
            var presses: [Int] = [], cancels: [Int] = []
            var shown = false
            var validations = 0
            var polls = 0
            let result = DeleteControlFlow<Int>.run(snapshot: {
                if risk == "staleMenu" && validations >= 3 { return nil }
                if risk == "staleConfirm" && validations >= 4 { return .sheet(3, 7) }
                if risk == "truncated" || (!presses.isEmpty && risk == "changed") { return nil }
                let sheet = !presses.isEmpty && risk != "noSheet"
                let old = risk == "old" || risk == "otherWindow"
                if shown { polls += 1 }
                let menu = old || (shown && polls > 1 && !sheet)
                let parents = [1: risk == "foreign" || risk == "otherWindow" ? 99 : 10, 2: 1,
                               3: risk == "otherSheet" ? 99 : 20, 4: 3, 10: 20, 5: 1]
                return .resolve(row: 10, window: 20, rows: [10],
                    menus: menu ? (risk == "multiple" ? [1, 6] : [1]) : [], sheets: sheet ? [3] : [],
                    actions: menu && !(risk == "missingMenuItem" && polls == 2) ? [risk == "staleButton" && polls > 2 ? 5 : 2] : [],
                    confirms: sheet && !(risk == "missingButton" && polls == 5) ? [4] : [], belongs: { parents[$0] == $1 },
                    enabled: { !($0 == 2 && risk == "lateMenu" && polls == 2 || $0 == 4 && risk == "lateConfirm" && polls == 5) },
                    titleMatches: { _ in true })
            }, show: { shown = true }, wait: { _, check in for _ in 0..<4 { if check() { break } } },
            valid: { validations += 1; return risk != "db" || presses.isEmpty }, begin: { risk != "write" },
            press: { presses.append($0); return $0 == 4 && risk != "confirmError" },
            cancel: { cancels.append($0) }, menuTimeout: 1)
            XCTAssertEqual(presses, ["ok", "confirmError", "lateMenu", "lateConfirm", "missingMenuItem", "missingButton"].contains(risk) ? [2,4] :
                (["changed","db","noSheet","otherSheet","staleConfirm"].contains(risk) ? [2] : []), risk)
            XCTAssertEqual(result == .confirmClicked, ["ok","lateMenu","lateConfirm","missingMenuItem","missingButton"].contains(risk))
            if ["old", "otherWindow", "foreign", "multiple", "otherSheet"].contains(risk) {
                XCTAssertEqual(cancels, [])
            }
        }
    }

    func testResumeAndDeleteLeaseOrdering() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let sessions = SessionStore(directory: dir, environment: [:])
        let peer = SessionStore(directory: dir, environment: [:])
        let driver = MockAgentDriver()
        let transport = RecordingTransport()
        let server = AcpSessionServer(driver: driver, sessions: sessions, mock: false, transport: transport, environment: [:])
        server.handle(["id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
        func resume(_ id: Int) {
            server.handle(["id": id, "method": "session/resume", "params": ["sessionId": "A"]])
        }
        _ = sessions.upsert(pending())
        for n in 2...4 {
            var probes = 0
            driver.bindingProbe = { id in
                probes += 1
                if n == 2 { throw BindingError.unavailable }
                if n == 3 { return .synthetic(id, exists: false) }
                if probes == 2 { _ = peer.mutate("A") { $0.pendingDeleteAt = 200 } }
                return .synthetic(id)
            }
            resume(n)
            XCTAssertNotNil(transport.response(id: n)?["error"])
            XCTAssertNotNil(try peer.getFresh("A")?.pendingDeleteAt)
        }
        driver.bindingProbe = { id in
            XCTAssertEqual(GCChatsCommand.drainPending(sessions: peer, lookup: { .synthetic($0) },
                deleteChatDetailed: { _, _, _ in XCTFail("resume owns lease"); return .deleted }), 0)
            return .synthetic(id)
        }
        resume(5)
        XCTAssertNil(transport.response(id: 5)?["error"])
        XCTAssertNil(try peer.getFresh("A")?.pendingDeleteAt)
        driver.bindingProbe = nil
        _ = peer.upsert(pending())
        XCTAssertEqual(GCChatsCommand.drainPending(sessions: peer, lookup: { .synthetic($0) },
            deleteChatDetailed: { _, _, gate in
                resume(6)
                XCTAssertNotNil(transport.response(id: 6)?["error"])
                XCTAssertTrue(gate.begin())
                resume(7)
                XCTAssertNotNil(transport.response(id: 7)?["error"])
                return .resultUnknown
            }), 1)
        resume(8)
        XCTAssertNotNil(transport.response(id: 8)?["error"])
        XCTAssertTrue(driver.recordedSubmittedModels().isEmpty)
        XCTAssertTrue(transport.recordedUpdates().isEmpty)
        guard case .acquired(let lease) = SessionTurnLease.tryAcquire(directory: dir, sessionId: "A") else {
            return XCTFail("lease leaked")
        }
        lease.release()
    }

    func testPendingGroupChangedOrWriteFailed() throws {
        for risk in ["added", "duringLookup", "removed", "changed", "save", "post", "stale", "corrupt"] {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: dir) }
            let sessions = SessionStore(directory: dir, environment: [:])
            let peer = SessionStore(directory: dir, environment: [:])
            _ = sessions.upsert(pending())
            var second = pending("second")
            second.chatUUID = "c_A"
            if risk == "removed" { _ = sessions.upsert(second) }
            var calls = 0, lookups = 0
            let lock = dir.appendingPathComponent("sessions.lock")
            let rc = GCChatsCommand.runManualApplyWithLock(arguments: ["--apply", "--older-than=0"],
                sessions: sessions, now: 500, lockTimeout: 0, lookup: { id in
                    lookups += 1
                    return .synthetic(id, exists: risk != "stale" || lookups > 1)
                }, deleteChatDetailed: { _, _, gate in
                    if risk == "duringLookup" {
                        XCTAssertFalse(gate.validate("A") { id in
                            _ = peer.upsert(second)
                            return .synthetic(id)
                        })
                        return .skipped
                    }
                    if risk == "added" { _ = peer.upsert(second) }
                    if risk == "removed" { _ = peer.remove("second") }
                    if risk == "changed" { _ = peer.mutate("A") { $0.pendingDeleteAt = 123 } }
                    if risk == "corrupt" {
                        try? Data("{".utf8).write(to: dir.appendingPathComponent("sessions.json"))
                    }
                    func blockSave() {
                        try? FileManager.default.removeItem(at: lock)
                        try? FileManager.default.createDirectory(at: lock, withIntermediateDirectories: true)
                    }
                    if risk == "save" { blockSave() }
                    guard gate.check(), gate.begin() else { return .skipped }
                    calls += 1
                    if risk == "post" { blockSave() }
                    return .deleted
                }, writeStdout: { _ in })
            XCTAssertEqual(calls, risk == "post" ? 1 : 0, risk)
            if ["post", "save", "corrupt", "stale"].contains(risk) { XCTAssertEqual(rc, 1) }
            if risk != "corrupt" {
                let kept = try peer.getFresh("A")
                XCTAssertEqual(kept?.chatUUID, "A")
                XCTAssertEqual(kept?.deleteAttempt != nil, risk == "post")
            }
        }
    }

    func testDelegationCannotOverridePinnedClient() throws {
        let thread = "thread:delegated-task:x"
        for (name, policy) in [("Zed","all"), ("Zed","off"), ("Zed","delegated"), ("T3 Code","delegated")] {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: dir) }
            let sessions = SessionStore(directory: dir, environment: [:])
            var env = ["T3CODE_THREAD_ID": thread, "GEMINI_TASK_ACP_DELETE_ON_CLOSE": policy]
            var sweeps = 0
            if name == "T3 Code" { env["GEMINI_TASK_ACP_CLIENT_ADAPTER"] = "generic" }
            let transport = RecordingTransport()
            let server = AcpSessionServer(driver: MockAgentDriver(), sessions: sessions, mock: false,
                                          transport: transport, environment: env, deleteSweepTrigger: { sweeps += 1 })
            server.handle(["id": 1, "method": "initialize", "params": ["protocolVersion": 1, "clientInfo": ["name": name]]])
            server.handle(["id": 2, "method": "session/new", "params": ["cwd": "/tmp", "threadId": thread]])
            let sid = (transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String ?? ""
            XCTAssertEqual(sessions.get(sid)?.clientKind, .generic)
            _ = sessions.mutate(sid) { $0.chatUUID = "A" }
            server.handle(["id": 3, "method": "session/resume", "params": ["sessionId": sid, "threadId": thread]])
            XCTAssertEqual(sessions.get(sid)?.isDelegated, false)
            server.handle(["id": 4, "method": "session/close", "params": ["sessionId": sid]])
            XCTAssertEqual(sweeps, policy == "all" ? 1 : 0)
            var closed = try sessions.getFresh(sid)
            XCTAssertEqual(closed?.pendingDeleteAll, policy == "all" ? true : nil)
            closed?.pendingDeleteAt = nil
            XCTAssertNil(closed?.pendingDeleteAll)
            var old = pending("old")
            old.clientKind = .generic
            old.threadId = thread
            _ = sessions.upsert(old)
            var calls = 0
            XCTAssertEqual(GCChatsCommand.drainPending(sessions: sessions, lookup: { .synthetic($0) },
                deleteChatDetailed: { id, _, _ in XCTAssertEqual(id, "A"); calls += 1; return .deleted }), 0)
            XCTAssertEqual(calls, policy == "all" ? 1 : 0)
            let disk = SessionStore(directory: dir, environment: [:])
            XCTAssertNotNil(disk.get("old")?.pendingDeleteAt)
            XCTAssertEqual(disk.get(sid) == nil, policy == "all")
            XCTAssertEqual(GCChatsCommand.inspectReclaimable(sessions: sessions, minAge: 0,
                chatExists: { _ in true }).reclaimableTotal, 0)
        }
    }
}
