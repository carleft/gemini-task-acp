import Foundation

final class V060BlockerTests {
    func runAll() throws {
        try testSidecarPersistsEmptyChatUUIDMarker()
        try testIdleCloseFailsClosedOnUnreadableRegistry()
        try testPromoteSidecarSkipsWhenMarkerExternallyCleared()
        testUndeliverablePresenterImageCounter()
        testApprovalClickCapsBackupDismissalsAtThree()
    }

    private func testSidecarPersistsEmptyChatUUIDMarker() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("v060-empty-chat-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PendingTurnIsolationStore(directory: dir)
        let marker = UnsettledTurnMarker(
            chatUUID: "",
            storeDevice: 1,
            storeInode: 2,
            userPK: 3,
            assistantPK: 4,
            registeredAt: 10,
            kind: .maybeSent
        )
        XCTAssertTrue(store.upsert(sessionId: "first-turn", marker: marker))
        guard case .loaded(let entries) = store.loadResult() else {
            return XCTFail("expected loaded sidecar")
        }
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].marker.chatUUID, "")
    }

    private func testIdleCloseFailsClosedOnUnreadableRegistry() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("v060-close-strict-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let raw = """
        {"sessions":[
        {"sessionId":"s_good","chatUUID":"chat-g","cwd":"/tmp","model":"Neon","title":"","createdAt":1,"updatedAt":1,"turnCount":0},
        "not-a-record"
        ]}
        """
        try Data(raw.utf8).write(to: dir.appendingPathComponent("sessions.json"))
        let store = SessionStore(directory: dir, environment: [:])
        let transport = RecordingTransport()
        let server = AcpSessionServer(
            driver: MockAgentDriver(),
            sessions: store,
            mock: true,
            transport: transport,
            environment: [:]
        )
        server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
        server.handle(["jsonrpc": "2.0", "id": 2, "method": "session/close", "params": ["sessionId": "s_good"]])
        let resp = transport.waitForResponse(id: 2, timeout: 3)
        XCTAssertEqual((resp?["error"] as? [String: Any])?["code"] as? Int, -32603)
    }

    private func testPromoteSidecarSkipsWhenMarkerExternallyCleared() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("v060-stale-promote-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let sessions = SessionStore(directory: dir, environment: ["GEMINI_TASK_ACP_STATE_DIR": dir.path])
        let record = SessionRecord(
            sessionId: "s_side", chatUUID: "chat-z", cwd: "/tmp", model: "Neon", title: "", createdAt: 1, updatedAt: 1, turnCount: 1
        )
        XCTAssertEqual(sessions.upsert(record), .written)
        let marker = UnsettledTurnMarker(
            chatUUID: "chat-z", storeDevice: 1, storeInode: 2, userPK: 1, assistantPK: 2, registeredAt: 3, kind: .maybeSent
        )
        let sidecar = PendingTurnIsolationStore(directory: dir)
        XCTAssertTrue(sidecar.upsert(sessionId: "s_side", marker: marker))
        let transport = RecordingTransport()
        let server = AcpSessionServer(
            driver: MockAgentDriver(),
            sessions: sessions,
            mock: true,
            transport: transport,
            environment: ["GEMINI_TASK_ACP_STATE_DIR": dir.path]
        )
        server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
        XCTAssertTrue(sidecar.clear(sessionId: "s_side", matching: marker))
        server.handle([
            "jsonrpc": "2.0", "id": 2, "method": "session/prompt",
            "params": ["sessionId": "s_side", "prompt": [["type": "text", "text": "hi"]]],
        ])
        _ = transport.waitForResponse(id: 2, timeout: 5)
        XCTAssertNil(sessions.get("s_side")?.unsettledTurn)
    }

    private func testUndeliverablePresenterImageCounter() {
        var counters = TurnDispatchCounters()
        let emitter = TurnEventEmitter(transport: RecordingTransport(), turnLog: TurnLog())
        let decision = PresenterDecision(
            action: .drop,
            stream: .image,
            source: .image,
            reason: "undeliverable_image",
            messageId: "m1",
            text: "",
            textLen: 0,
            cumulativeLen: 0,
            reflowed: false,
            obsSeq: 1
        )
        emitter.emitPresented(
            PresenterOutput(events: [], decisions: [decision]),
            presenterClientID: "t3",
            sessionId: "s",
            turnId: "t",
            obsSeq: 1,
            trace: TurnTrace(env: [:]),
            counters: &counters
        )
        XCTAssertTrue(counters.undeliverablePresenterImages)
    }

    private func testApprovalClickCapsBackupDismissalsAtThree() {
        final class BackupCapDriver: AgentDriver {
            let pollInterval: TimeInterval = 0
            let approval: ApprovalRequest
            var allowFlags: [Bool] = []
            var presses = 0
            init(approval: ApprovalRequest) { self.approval = approval }
            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String { "c" }
            func observation(chatUUID: String) -> TurnObservation {
                TurnObservation(
                    thoughtText: "",
                    markdown: "partial",
                    stopVisible: true,
                    byteSize: 7,
                    approval: approval,
                    blocksFinish: true,
                    replyFromDB: true,
                    origin: .assistant,
                    dbCompletion: .streaming
                )
            }
            func waitForNextPoll(timeout: TimeInterval) {}
            func stopConversation(chatUUID: String) -> Bool { true }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
                resolveToolCard(chatUUID: chatUUID, allow: allow, expected: expected, shouldCancel: nil, lockTimeout: nil, allowBackupAlertDismiss: true)
            }
            func resolveToolCard(
                chatUUID: String?, allow: Bool, expected: ApprovalRequest?,
                shouldCancel: (() -> Bool)?, lockTimeout: TimeInterval?, allowBackupAlertDismiss: Bool
            ) -> ToolCardResolveResult {
                allowFlags.append(allowBackupAlertDismiss)
                if allowBackupAlertDismiss {
                    presses += 1
                    return .failure("backup-alert-dismissed")
                }
                return .failure("card-not-found:s0/c0/o0")
            }
        }
        let approval = ApprovalRequest(kind: "tool", title: "t", target: "x", identity: "id")
        let driver = BackupCapDriver(approval: approval)
        let log = TurnLog()
        let flow = TurnPermissionFlow(
            driver: driver,
            transport: PermissionAllowTransport(),
            turnLog: log,
            recorder: TurnTraceRecorder(turnLog: log)
        )
        let sample = driver.observation(chatUUID: "c")
        let trace = TurnTrace(env: [:])
        var perms = PermissionGate()
        var click = ApprovalClickCoordinator(policy: .instant)
        for poll in 1...4 {
            _ = flow.handleApprovalPoll(
                approval: approval,
                sample: sample,
                sessionId: "s-cap",
                chatUUID: "c",
                turnId: "t-cap",
                obsSeq: poll,
                turnDeadline: nil,
                trace: trace,
                control: TurnControl(),
                permissions: &perms,
                approvalClick: &click,
                finishClientCancel: { .stop("cancelled") },
                finishPermissionCancel: { .stop("cancelled") },
                failPermissionClick: { msg in .failure(msg) }
            )
        }
        XCTAssertEqual(driver.presses, ApprovalClickCoordinator.maxBackupAlertDismissals)
        XCTAssertEqual(driver.allowFlags, [true, true, true, false])
    }
}