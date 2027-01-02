import Darwin
import Foundation

final class EOFTransport: AcpTransport {
    var outputClosed: Bool { false }
    func readMessage() -> [String: Any]? { nil }
    func deliverIfResponse(_ message: [String: Any]) -> Bool { false }
    func respond(id: Any, result: Any) -> FrameWriteResult { .complete }
    func respondError(id: Any, code: Int, message: String) -> FrameWriteResult { .complete }
    func respondError(id: Any, code: Int, message: String, data: [String: Any]?) -> FrameWriteResult { .complete }
    func notify(method: String, params: [String: Any]) -> FrameWriteResult { .complete }
    func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval, control: TurnControl?, onWritten: (() -> Void)?) -> [String: Any]? {
        nil
    }
}

final class P11RemediationTests {
    func runAll() throws {
        testMarkFailedSuppressesStaleRichOutput()
        testStallWatchdogPreservesPreWaitElapsed()
        testJsonRpcOversizedFrameRejected()
        testJsonRpcDeliverIfResponseRequiresWaiterOrShape()
        testJsonRpcReadChunkIgnoresEINTR()
        testSessionSetModeRequiresInitialize()
        try testPendingSidecarTwoEntriesAndClear()
        try testCorruptSidecarFailsClosed()
        testMarkerDigestIsCanonical()
        try testRecoverTurnPreviewAndApply()
        try testRecoverTurnGuardsAndSidecarOnly()
        try testDeletionBlockedRejectsMutations()
        try testRecoverySidecarReplayBlocksAdmission()
        try testRecoveryReplayClearCycle()
        try testOutputClosureMidTurnDoesNotSelfWait()
        try testPendingSidecarConcurrentReadDuringUpdates()
    }

    private func testMarkFailedSuppressesStaleRichOutput() {
        let engine = TurnEngine(thoughtPrefix: "p11", dbSettle: 0, dbCompleteSettle: 0, unresolvedConsentGrace: 1)
        var sample = TurnObservation(markdown: "answer", stopVisible: true, byteSize: 6, replyFromDB: true, dbCompletion: .streaming)
        sample.followUpSuggestions = DecodedFollowUpSuggestions(
            header: "Next",
            items: [DecodedSuggestionItem(label: "next?", prompt: "next?")],
            dedupKey: "fu-1"
        )
        sample.documentArtifacts = [DecodedDocumentArtifact(title: "doc", dedupKey: "doc-1")]
        sample.webSources = [DecodedWebSource(title: "src", url: "https://example.com", dedupKey: "ws-1")]
        _ = engine.process(TurnEngineInput(observation: sample, obsSeq: 1, now: 1))
        let failed = engine.markFailed(reason: "error")
        XCTAssertFalse(failed.events.contains { if case .followUpSuggestions = $0 { return true }; return false })
        XCTAssertFalse(failed.events.contains { if case .documentArtifacts = $0 { return true }; return false })
        XCTAssertFalse(failed.events.contains { if case .webSources = $0 { return true }; return false })
        XCTAssertEqual(failed.events.filter { if case .turnEnded = $0 { return true }; return false }.count, 1)
        let engineTool = TurnEngine(thoughtPrefix: "p11-tool", dbSettle: 0, dbCompleteSettle: 0, unresolvedConsentGrace: 1)
        var toolSample = TurnObservation(markdown: "ok", stopVisible: true, byteSize: 2, replyFromDB: true, dbCompletion: .streaming)
        toolSample.remyToolCalls = [DecodedToolCall(toolCallId: "t1", name: "Run")]
        _ = engineTool.process(TurnEngineInput(observation: toolSample, obsSeq: 1, now: 1))
        let toolFailed = engineTool.markFailed(reason: "error")
        let failedTools = toolFailed.events.compactMap { event -> String? in
            if case .toolCall(_, _, let status, _, _) = event, status == "failed" { return "t1:failed" }
            return nil
        }
        XCTAssertEqual(failedTools, ["t1:failed"])
        XCTAssertEqual(toolFailed.events.filter { if case .turnEnded = $0 { return true }; return false }.count, 1)
        let engine2 = TurnEngine(thoughtPrefix: "p11b", dbSettle: 0, dbCompleteSettle: 0, unresolvedConsentGrace: 1)
        _ = engine2.process(TurnEngineInput(observation: sample, obsSeq: 1, now: 1))
        let failureOut = engine2.finishFailure(
            TurnEngineInput(observation: sample, obsSeq: 2, now: 2),
            reason: "error"
        )
        XCTAssertFalse(failureOut.events.contains { if case .followUpSuggestions = $0 { return true }; return false })
        XCTAssertEqual(failureOut.events.filter { if case .turnEnded = $0 { return true }; return false }.count, 1)
    }

    private func testStallWatchdogPreservesPreWaitElapsed() {
        var now = 0.0
        var watchdog = TurnStallWatchdog(timeout: 10, clock: { now })
        var row = TurnObservation(markdown: "x", stopVisible: true, byteSize: 1, replyFromDB: true, dbCompletion: .streaming)
        row.origin = .assistant
        XCTAssertNil(watchdog.observe(row))
        now = 8
        XCTAssertNil(watchdog.observe(row))
        row.approval = ApprovalRequest(kind: "execute", title: "Run", target: "t", identity: "id")
        XCTAssertNil(watchdog.observe(row))
        now = 800
        XCTAssertNil(watchdog.observe(row))
        row.approval = nil
        XCTAssertNil(watchdog.observe(row))
        now = 803
        XCTAssertNotNil(watchdog.observe(row))
    }

    private func testJsonRpcOversizedFrameRejected() {
        XCTAssertFalse(JsonRpcTransport.wouldRejectFrame(currentBufferLength: 0, incomingBytes: 1024))
        XCTAssertTrue(JsonRpcTransport.wouldRejectFrame(currentBufferLength: JsonRpcTransport.maxFrameBytes, incomingBytes: 1))
    }

    private func testJsonRpcDeliverIfResponseRequiresWaiterOrShape() {
        let transport = JsonRpcTransport(inputFD: STDIN_FILENO, outputFD: STDOUT_FILENO)
        XCTAssertFalse(transport.deliverIfResponse(["jsonrpc": "2.0", "id": 9]))
        XCTAssertTrue(transport.deliverIfResponse(["jsonrpc": "2.0", "id": 9, "result": [:]]))
        XCTAssertFalse(transport.deliverIfResponse(["jsonrpc": "2.0", "params": [:]]))
    }

    private func testJsonRpcReadChunkIgnoresEINTR() {
        var chunk = [UInt8](repeating: 0, count: 8)
        var inPipe: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.pipe(&inPipe), 0)
        defer {
            Darwin.close(inPipe[0])
            Darwin.close(inPipe[1])
        }
        _ = "x\n".data(using: .utf8).map { Darwin.write(inPipe[1], $0.withUnsafeBytes { $0.baseAddress! }, $0.count) }
        XCTAssertGreaterThan(JsonRpcTransport.readChunkIgnoringEINTR(inputFD: inPipe[0], chunk: &chunk), 0)
    }

    private func testSessionSetModeRequiresInitialize() {
        let transport = RecordingTransport()
        let server = AcpSessionServer(
            driver: MockAgentDriver(),
            sessions: SessionStore(directory: FileManager.default.temporaryDirectory, environment: [:]),
            mock: true,
            transport: transport
        )
        server.handle(["jsonrpc": "2.0", "id": 42, "method": "session/set_mode", "params": ["mode": "chat"]])
        let resp = transport.response(id: 42)
        XCTAssertNil(resp?["result"])
        XCTAssertEqual((resp?["error"] as? [String: Any])?["code"] as? Int, -32600)
    }

    private func testRecoverTurnPreviewAndApply() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("p11-cli-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let env = ["GEMINI_TASK_ACP_STATE_DIR": dir.path, "HOME": dir.path]
        let sessions = SessionStore(directory: dir, environment: env)
        let marker = UnsettledTurnMarker(
            chatUUID: "chat-cli", storeDevice: 1, storeInode: 2, userPK: 5, assistantPK: 6, registeredAt: 10, kind: .maybeSent
        )
        var record = SessionRecord(
            sessionId: "cli-s", chatUUID: "chat-cli", cwd: "/tmp", model: "Neon", title: "", createdAt: 1, updatedAt: 1, turnCount: 1
        )
        record.unsettledTurn = marker
        XCTAssertEqual(sessions.upsert(record), .written)
        let digest = PendingTurnIsolationStore.markerDigest(marker)
        XCTAssertEqual(digest, "76a8788357237d399eb2c1dda598606629830bcc50a61a43da443602c492fd8a")
        XCTAssertEqual(RecoverTurnCommand.run(["--session", "cli-s"], environment: env), 0)
        XCTAssertEqual(RecoverTurnCommand.run(["--session", "cli-s", "--expect-marker", "00", "--apply"], environment: env), 1)
        XCTAssertEqual(RecoverTurnCommand.run(["--session", "cli-s", "--expect-marker", digest, "--apply"], environment: env), 0)
        XCTAssertNil(sessions.get("cli-s")?.unsettledTurn)
        XCTAssertEqual(sessions.get("cli-s")?.chatUUID, "chat-cli")
    }

    private func testDeletionBlockedRejectsMutations() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("p11-delete-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cwd = dir.appendingPathComponent("ws")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        let harness = try PipeServerHarness(
            stateDir: dir,
            environment: ["GEMINI_TASK_ACP_MODELS": "Neon", "GEMINI_TASK_ACP_STATE_DIR": dir.path]
        )
        defer { harness.shutdown() }
        harness.send(["id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
        XCTAssertNotNil(harness.waitForResponse(id: 1, timeout: 2))
        harness.send(["id": 2, "method": "session/new", "params": ["cwd": cwd.path, "mcpServers": []]])
        let sessionId = ((harness.waitForResponse(id: 2, timeout: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
        XCTAssertFalse(sessionId.isEmpty)
        let store = SessionStore(directory: dir, environment: ["GEMINI_TASK_ACP_STATE_DIR": dir.path])
        _ = store.mutate(sessionId) { row in row.pendingDeleteAt = Date().timeIntervalSince1970 }
        harness.send(["id": 3, "method": "session/prompt", "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "hi"]]]])
        XCTAssertNotNil(harness.waitForResponse(id: 3, timeout: 2)?["error"])
        harness.send(["id": 4, "method": "unstable_setSessionModel", "params": ["sessionId": sessionId, "model": "Neon"]])
        XCTAssertNotNil(harness.waitForResponse(id: 4, timeout: 2)?["error"])
        harness.send(["id": 5, "method": "session/set_title", "params": ["sessionId": sessionId, "title": "t"]])
        XCTAssertNotNil(harness.waitForResponse(id: 5, timeout: 2)?["error"])
    }

    private func testRecoverySidecarReplayBlocksAdmission() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("p11-fault-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let env = ["GEMINI_TASK_ACP_STATE_DIR": dir.path, "HOME": dir.path]
        let sessions = SessionStore(directory: dir, environment: env)
        let record = SessionRecord(
            sessionId: "fault-s", chatUUID: "", cwd: "/tmp", model: "Neon", title: "", createdAt: 1, updatedAt: 1, turnCount: 1
        )
        XCTAssertEqual(sessions.upsert(record), .written)
        let marker = UnsettledTurnMarker(
            chatUUID: "chat-f", storeDevice: 1, storeInode: 2, userPK: 1, assistantPK: 2, registeredAt: 3, kind: .persistenceFailed
        )
        XCTAssertTrue(PendingTurnIsolationStore(directory: dir).upsert(sessionId: "fault-s", marker: marker))
        let server = AcpSessionServer(
            driver: MockAgentDriver(),
            sessions: sessions,
            mock: true,
            transport: EOFTransport(),
            environment: env
        )
        XCTAssertEqual(server.serve(), 0)
        let fresh = try sessions.getFresh("fault-s")
        let admission = server.verifyTurnIsolationAdmission(record: fresh ?? record)
        guard case .blockedUnsettled(let sid) = admission else {
            return XCTFail("expected blocked unsettled after recovery replay")
        }
        XCTAssertEqual(sid, "fault-s")
    }

    private func testPendingSidecarTwoEntriesAndClear() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("p11-sidecar-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PendingTurnIsolationStore(directory: dir)
        let markerA = UnsettledTurnMarker(chatUUID: "chat-a", storeDevice: 1, storeInode: 2, userPK: 1, assistantPK: 2, registeredAt: 1, kind: .maybeSent)
        let markerB = UnsettledTurnMarker(chatUUID: "chat-b", storeDevice: 1, storeInode: 2, userPK: 3, assistantPK: 4, registeredAt: 2, kind: .stopUnconfirmed)
        XCTAssertTrue(store.upsert(sessionId: "session-a", marker: markerA))
        XCTAssertTrue(store.upsert(sessionId: "session-b", marker: markerB))
        guard case .loaded(let loaded) = store.loadResult() else {
            return XCTFail("expected loaded sidecar")
        }
        XCTAssertEqual(Set(loaded.map(\.sessionId)), ["session-a", "session-b"])
        XCTAssertTrue(store.clear(sessionId: "session-a", matching: markerA))
        guard case .loaded(let afterClear) = store.loadResult() else {
            return XCTFail("expected loaded sidecar after clear")
        }
        XCTAssertEqual(afterClear.map(\.sessionId), ["session-b"])
        let reload = PendingTurnIsolationStore(directory: dir)
        guard case .loaded(let reloaded) = reload.loadResult() else {
            return XCTFail("expected reloaded sidecar")
        }
        XCTAssertEqual(reloaded.map(\.sessionId), ["session-b"])
    }

    private func testCorruptSidecarFailsClosed() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("p11-corrupt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent(PendingTurnIsolationStore.fileName)
        try Data("{not-json".utf8).write(to: path, options: .atomic)
        let store = PendingTurnIsolationStore(directory: dir)
        guard case .unreadable = store.loadResult() else {
            return XCTFail("corrupt sidecar must be unreadable")
        }
        XCTAssertFalse(store.upsert(sessionId: "s", marker: UnsettledTurnMarker(
            chatUUID: "c", storeDevice: 1, storeInode: 1, userPK: 1, assistantPK: 1, registeredAt: 1, kind: .maybeSent
        )))
        let sessions = SessionStore(directory: dir, environment: ["GEMINI_TASK_ACP_STATE_DIR": dir.path])
        let record = SessionRecord(sessionId: "s", chatUUID: "c", cwd: "/tmp", model: "Neon", title: "", createdAt: 1, updatedAt: 1, turnCount: 1)
        XCTAssertEqual(sessions.upsert(record), .written)
        let server = AcpSessionServer(driver: MockAgentDriver(), sessions: sessions, mock: true, transport: EOFTransport(), environment: ["GEMINI_TASK_ACP_STATE_DIR": dir.path])
        guard case .sidecarUnreadable = server.verifyTurnIsolationAdmission(record: record) else {
            return XCTFail("corrupt sidecar must fail closed on admission")
        }
    }

    private func testMarkerDigestIsCanonical() {
        let marker = UnsettledTurnMarker(
            chatUUID: "chat-cli", storeDevice: 1, storeInode: 2, userPK: 5, assistantPK: 6, registeredAt: 10, kind: .maybeSent
        )
        XCTAssertEqual(
            PendingTurnIsolationStore.markerDigest(marker),
            "76a8788357237d399eb2c1dda598606629830bcc50a61a43da443602c492fd8a"
        )
    }

    private func testRecoverTurnGuardsAndSidecarOnly() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("p11-recover-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let env = ["GEMINI_TASK_ACP_STATE_DIR": dir.path, "HOME": dir.path]
        let sessions = SessionStore(directory: dir, environment: env)
        let marker = UnsettledTurnMarker(chatUUID: "only-sidecar", storeDevice: 1, storeInode: 2, userPK: 1, assistantPK: 2, registeredAt: 3, kind: .persistenceFailed)
        let digest = PendingTurnIsolationStore.markerDigest(marker)
        XCTAssertTrue(PendingTurnIsolationStore(directory: dir).upsert(sessionId: "side-only", marker: marker))
        XCTAssertEqual(RecoverTurnCommand.run(["--session", "side-only", "--expect-marker", digest, "--apply"], environment: env), 0)
        guard case .missing = PendingTurnIsolationStore(directory: dir).loadResult() else {
            return XCTFail("sidecar-only marker should clear")
        }
    }

    private func testRecoveryReplayClearCycle() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("p11-cycle-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let env = ["GEMINI_TASK_ACP_STATE_DIR": dir.path, "HOME": dir.path]
        let sessions = SessionStore(directory: dir, environment: env)
        let record = SessionRecord(sessionId: "cycle-s", chatUUID: "chat-cycle", cwd: "/tmp", model: "Neon", title: "", createdAt: 1, updatedAt: 1, turnCount: 1)
        XCTAssertEqual(sessions.upsert(record), .written)
        let marker = UnsettledTurnMarker(
            chatUUID: "chat-cycle", storeDevice: 7, storeInode: 42, userPK: 1, assistantPK: 2, registeredAt: 3, kind: .persistenceFailed
        )
        XCTAssertTrue(PendingTurnIsolationStore(directory: dir).upsert(sessionId: "cycle-s", marker: marker))
        let driver = MockAgentDriver()
        driver.mockUnsettledTerminalConfirmed = false
        let blockedServer = AcpSessionServer(driver: driver, sessions: sessions, mock: true, transport: EOFTransport(), environment: env)
        XCTAssertEqual(blockedServer.serve(), 0)
        let blockedRecord = try sessions.getFresh("cycle-s")
        guard case .blockedUnsettled = blockedServer.verifyTurnIsolationAdmission(record: blockedRecord ?? record) else {
            return XCTFail("expected blocked after replay")
        }
        driver.mockUnsettledTerminalConfirmed = true
        TurnIsolationCoordinator.tryClearUnsettledIfTerminal(
            driver: driver,
            sessions: sessions,
            sessionId: "cycle-s",
            record: blockedRecord ?? record,
            fallback: blockedServer.unsettledTurnFallbackMarkers()["cycle-s"],
            recovery: PendingTurnIsolationStore(directory: dir),
            clearFallback: { _ in }
        )
        XCTAssertNil(sessions.get("cycle-s")?.unsettledTurn)
        guard case .missing = PendingTurnIsolationStore(directory: dir).loadResult() else {
            return XCTFail("sidecar should clear after DB terminal clearance")
        }
        let clearServer = AcpSessionServer(driver: driver, sessions: sessions, mock: true, transport: EOFTransport(), environment: env)
        XCTAssertEqual(clearServer.serve(), 0)
        guard case .allowed = clearServer.verifyTurnIsolationAdmission(record: try sessions.getFresh("cycle-s") ?? record) else {
            return XCTFail("admission should stay clear after restart")
        }
    }

    private func testPendingSidecarConcurrentReadDuringUpdates() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("p11-sidecar-race-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let writer = PendingTurnIsolationStore(directory: dir)
        let readerStore = PendingTurnIsolationStore(directory: dir)
        let markerA = UnsettledTurnMarker(
            chatUUID: "chat-a", storeDevice: 1, storeInode: 2, userPK: 1, assistantPK: 2, registeredAt: 1, kind: .maybeSent
        )
        let markerB = UnsettledTurnMarker(
            chatUUID: "chat-b", storeDevice: 1, storeInode: 2, userPK: 3, assistantPK: 4, registeredAt: 2, kind: .stopUnconfirmed
        )
        XCTAssertTrue(writer.upsert(sessionId: "s-a", marker: markerA))
        final class MissingFlag: @unchecked Sendable {
            var value = false
        }
        let done = DispatchSemaphore(value: 0)
        let sawMissing = MissingFlag()
        let reader = Thread {
            for _ in 0..<5_000 {
                if case .missing = readerStore.loadResult() {
                    sawMissing.value = true
                    break
                }
                Thread.sleep(forTimeInterval: 0.000_01)
            }
            done.signal()
        }
        reader.start()
        for round in 0..<200 {
            XCTAssertTrue(writer.upsert(sessionId: "s-a", marker: markerA))
            XCTAssertTrue(writer.upsert(sessionId: "s-b", marker: markerB))
            XCTAssertTrue(writer.clear(sessionId: "s-b", matching: markerB))
            if round.isMultiple(of: 17) {
                XCTAssertTrue(writer.upsert(sessionId: "s-a", marker: markerA))
            }
        }
        XCTAssertEqual(done.wait(timeout: .now() + 5), .success)
        XCTAssertFalse(sawMissing.value)
    }

    private func testOutputClosureMidTurnDoesNotSelfWait() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("p11-out-\(UUID().uuidString)")
        let cwd = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var writerCalls = 0
        let stateDir = root.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        let harnessEnv: [String: String] = [
            "GEMINI_TASK_ACP_MODELS": "Neon",
            "GEMINI_TASK_ACP_STATE_DIR": stateDir.path,
            "GEMINI_TASK_ACP_STALL_TIMEOUT": "30",
        ]
        let transport = JsonRpcTransport(
            inputFD: -1,
            outputFD: -1,
            writer: { _, _, count in
                writerCalls += 1
                if writerCalls == 1 { return count }
                errno = EPIPE
                return -1
            }
        )
        let sessions = SessionStore(directory: stateDir, environment: harnessEnv)
        let driver = MockAgentDriver()
        let server = AcpSessionServer(driver: driver, sessions: sessions, mock: true, transport: transport, environment: harnessEnv)
        let record = SessionRecord(sessionId: "out-s", chatUUID: "", cwd: cwd.path, model: "Neon", title: "", createdAt: 1, updatedAt: 1, turnCount: 1)
        XCTAssertEqual(sessions.upsert(record), .written)
        let control = TurnControl()
        let started = Date()
        DispatchQueue.global().async {
            _ = server.runTurn(record: record, text: "hello", control: control)
        }
        for _ in 0..<50 where writerCalls < 2 {
            Thread.sleep(forTimeInterval: 0.02)
        }
        Thread.sleep(forTimeInterval: 0.2)
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertTrue(transport.outputClosed || writerCalls >= 2)
        XCTAssertTrue(elapsed < 3.0, "output closure must not wait for turnQueue EOF barrier")
        XCTAssertNil(sessions.get("out-s")?.unsettledTurn, "must not register bogus stopUnconfirmed while turn still running")
    }
}