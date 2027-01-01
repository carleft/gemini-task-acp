import Foundation

final class P06IsolationTests {
    func runAll() throws {
        try testSessionRecordUnsettledRoundTrip()
        try testAdmissionBlocksSharedChatSibling()
        try testMaybeSentRegistersAndBlocksSecondPrompt()
        try testReadOnlyTerminalClearsMarker()
        try testStaleMarkerCannotClearNewerMarker()
        try testCloseDoesNotClearUnsettledEvidence()
        testRegistrationKindMaybeSentAndStopUnconfirmed()
        testStopUnconfirmedErrorData()
        try testBlockedSubmitGroupLeaseCancelCloseAndRestartIsolation()
        try testNoUserRowTimeoutIsolationWithoutStopAndLateClearance()
        try testPermissionClickFailureIsolationBlocksSiblingAndClearsOnLateTerminal()
        try testRestartWithMarkerOnlyChatUUIDBackfillsBeforeNewDriverSubmit()
        try testBlockedUnsettledClearanceDoesNotBlockServeLoopCancelOrIndependentRPC()
    }

    private func testSessionRecordUnsettledRoundTrip() throws {
        let marker = UnsettledTurnMarker(
            chatUUID: "chat-a",
            storeDevice: 9,
            storeInode: 8,
            userPK: 10,
            assistantPK: 11,
            registeredAt: 100,
            kind: .maybeSent
        )
        var record = SessionRecord(
            sessionId: "s1",
            chatUUID: "chat-a",
            cwd: "/tmp",
            mountDir: nil,
            model: "Neon",
            title: "",
            createdAt: 1,
            updatedAt: 2,
            turnCount: 1
        )
        record.unsettledTurn = marker
        let data = try JSONEncoder().encode(record)
        let decoded = try JSONDecoder().decode(SessionRecord.self, from: data)
        XCTAssertEqual(decoded.unsettledTurn, marker)

        let legacy = """
        {"sessionId":"legacy","chatUUID":"c","cwd":"/tmp","model":"Neon","title":"","createdAt":1,"updatedAt":1,"turnCount":0}
        """
        let old = try JSONDecoder().decode(SessionRecord.self, from: Data(legacy.utf8))
        XCTAssertNil(old.unsettledTurn)
    }

    private func testAdmissionBlocksSharedChatSibling() throws {
        let rows = [
            SessionRecord(sessionId: "a", chatUUID: "chat-x", cwd: "/tmp", model: "Neon", title: "", createdAt: 1, updatedAt: 1, turnCount: 1),
            SessionRecord(sessionId: "b", chatUUID: "chat-x", cwd: "/tmp", model: "Neon", title: "", createdAt: 1, updatedAt: 1, turnCount: 1),
        ]
        var blocked = rows[0]
        blocked.unsettledTurn = UnsettledTurnMarker(
            chatUUID: "chat-x", storeDevice: 1, storeInode: 2, userPK: 3, assistantPK: 4, registeredAt: 1, kind: .stopUnconfirmed
        )
        var unbound = blocked
        unbound.chatUUID = ""
        let group = SessionRecord.group([unbound, rows[1]], id: "b", aliases: ["chat-x"])
        XCTAssertEqual(group.map(\.sessionId), ["a", "b"])
        let status = TurnIsolationCoordinator.admissionStatus(
            sessionId: "b",
            record: rows[1],
            rows: [blocked, rows[1]],
            fallbackBySession: [:]
        )
        if case .blockedUnsettled(let sid) = status {
            XCTAssertEqual(sid, "a")
        } else {
            XCTFail("expected blocked unsettled")
        }
    }

    private func testMaybeSentRegistersAndBlocksSecondPrompt() throws {
        final class MaybeSentDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.01
            private let lock = NSLock()
            private var submitCalls = 0
            func submitCount() -> Int {
                lock.lock()
                defer { lock.unlock() }
                return submitCalls
            }
            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                lock.lock()
                submitCalls += 1
                lock.unlock()
                throw DriverError(message: "MAYBE_SENT", maybeSent: true, kind: .maybeSent)
            }
            func submit(
                existingChatUUID: String,
                mountDir: String,
                model: String,
                prompt: String,
                attachments: [PromptAttachment],
                shouldCancel: (() -> Bool)?
            ) throws -> String {
                try submit(existingChatUUID: existingChatUUID, mountDir: mountDir, model: model, prompt: prompt)
            }
            func observation(chatUUID: String) -> TurnObservation {
                TurnObservation(markdown: "", stopVisible: false, byteSize: 0)
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult { .success }
            func stopConversation(chatUUID: String) -> Bool { true }
            func storeIdentity(forChatUUID chatUUID: String) -> (UInt64, UInt64)? { (5, 6) }
            func unsettledTurnBaseline(chatUUID: String) -> StopTurnBaseline? {
                StopTurnBaseline(userPK: 1, assistantPK: 2)
            }
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("p06-iso-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let driver = MaybeSentDriver()
        let store = SessionStore(directory: root, environment: [:])
        let transport = RecordingTransport()
        let server = AcpSessionServer(
            driver: driver,
            sessions: store,
            mock: true,
            transport: transport,
            environment: ["GEMINI_TASK_ACP_LOG": root.appendingPathComponent("turn.log").path]
        )
        server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
        server.handle(["jsonrpc": "2.0", "id": 2, "method": "session/new", "params": ["cwd": root.path, "mcpServers": []]])
        let sid = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
        XCTAssertFalse(sid.isEmpty)
        server.handle([
            "jsonrpc": "2.0", "id": 3, "method": "session/prompt",
            "params": ["sessionId": sid, "prompt": [["type": "text", "text": "x"]]],
        ])
        let first = transport.waitForResponse(id: 3, timeout: 3)
        let firstError = first?["error"] as? [String: Any]
        let firstData = firstError?["data"] as? [String: Any]
        XCTAssertEqual(firstError?["code"] as? Int, -32603)
        XCTAssertEqual(firstData?["code"] as? String, "MAYBE_SENT")
        XCTAssertEqual(firstData?["maybeSent"] as? Bool, true)
        XCTAssertEqual(driver.submitCount(), 1)
        XCTAssertEqual(store.get(sid)?.unsettledTurn?.kind, .maybeSent)

        server.handle([
            "jsonrpc": "2.0", "id": 4, "method": "session/prompt",
            "params": ["sessionId": sid, "prompt": [["type": "text", "text": "y"]]],
        ])
        let second = transport.waitForResponse(id: 4, timeout: 2)
        let secondError = second?["error"] as? [String: Any]
        let secondData = secondError?["data"] as? [String: Any]
        XCTAssertEqual(secondError?["code"] as? Int, -32603)
        XCTAssertEqual(secondData?["code"] as? String, "UNSETTLED_TURN")
        XCTAssertEqual(secondData?["stopConfirmed"] as? Bool, false)
        XCTAssertEqual(driver.submitCount(), 1)
    }

    private func testReadOnlyTerminalClearsMarker() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("p06-clear-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let driver = MockAgentDriver()
        driver.setMockUnsettledTerminalConfirmed(true)
        let store = SessionStore(directory: root, environment: [:])
        var record = SessionRecord(
            sessionId: "s", chatUUID: "chat-m", cwd: "/tmp", model: "Neon", title: "", createdAt: 1, updatedAt: 1, turnCount: 1
        )
        record.unsettledTurn = UnsettledTurnMarker(
            chatUUID: "chat-m", storeDevice: 7, storeInode: 42, userPK: 10, assistantPK: 11,
            registeredAt: 50, kind: .stopUnconfirmed
        )
        XCTAssertEqual(store.upsert(record), .written)
        TurnIsolationCoordinator.tryClearUnsettledIfTerminal(
            driver: driver,
            sessions: store,
            sessionId: "s",
            record: record,
            fallback: nil,
            clearFallback: { _ in }
        )
        XCTAssertNil(store.get("s")?.unsettledTurn)
    }

    private func testStaleMarkerCannotClearNewerMarker() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("p06-stale-clear-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let driver = MockAgentDriver()
        driver.setMockUnsettledTerminalConfirmed(true)
        let store = SessionStore(directory: root, environment: [:])
        let newMarker = UnsettledTurnMarker(
            chatUUID: "chat-m", storeDevice: 7, storeInode: 42, userPK: 20, assistantPK: 21,
            registeredAt: 200, kind: .stopUnconfirmed
        )
        var current = SessionRecord(
            sessionId: "s", chatUUID: "chat-m", cwd: "/tmp", model: "Neon", title: "", createdAt: 1, updatedAt: 2, turnCount: 2
        )
        current.unsettledTurn = newMarker
        XCTAssertEqual(store.upsert(current), .written)

        let oldMarker = UnsettledTurnMarker(
            chatUUID: "chat-m", storeDevice: 7, storeInode: 42, userPK: 10, assistantPK: 11,
            registeredAt: 100, kind: .stopUnconfirmed
        )
        var staleRecord = current
        staleRecord.unsettledTurn = oldMarker
        TurnIsolationCoordinator.tryClearUnsettledIfTerminal(
            driver: driver,
            sessions: store,
            sessionId: "s",
            record: staleRecord,
            fallback: oldMarker,
            clearFallback: { _ in }
        )
        XCTAssertEqual(store.get("s")?.unsettledTurn, newMarker)

        var mismatchedCursor = newMarker
        mismatchedCursor.userPK = 10
        mismatchedCursor.assistantPK = 11
        var mismatchedCursorRecord = current
        mismatchedCursorRecord.unsettledTurn = mismatchedCursor
        TurnIsolationCoordinator.tryClearUnsettledIfTerminal(
            driver: driver,
            sessions: store,
            sessionId: "s",
            record: mismatchedCursorRecord,
            fallback: nil,
            clearFallback: { _ in }
        )
        XCTAssertEqual(store.get("s")?.unsettledTurn, newMarker)

        var mismatchedStore = newMarker
        mismatchedStore.storeInode = 99
        var mismatchedStoreRecord = current
        mismatchedStoreRecord.unsettledTurn = mismatchedStore
        TurnIsolationCoordinator.tryClearUnsettledIfTerminal(
            driver: driver,
            sessions: store,
            sessionId: "s",
            record: mismatchedStoreRecord,
            fallback: nil,
            clearFallback: { _ in }
        )
        XCTAssertEqual(store.get("s")?.unsettledTurn, newMarker)

        TurnIsolationCoordinator.tryClearUnsettledIfTerminal(
            driver: driver,
            sessions: store,
            sessionId: "s",
            record: current,
            fallback: nil,
            clearFallback: { _ in }
        )
        XCTAssertNil(store.get("s")?.unsettledTurn)
    }

    private func testCloseDoesNotClearUnsettledEvidence() throws {
        var record = SessionRecord(
            sessionId: "s-close",
            chatUUID: "chat-close",
            cwd: "/tmp",
            mountDir: nil,
            model: "Neon",
            title: "",
            createdAt: 1,
            updatedAt: 1,
            turnCount: 1,
            threadId: "thread:delegated-task:1",
            clientKind: .t3Delegated
        )
        record.unsettledTurn = UnsettledTurnMarker(
            chatUUID: "chat-close", storeDevice: 1, storeInode: 1, userPK: 1, assistantPK: 1,
            registeredAt: 2, kind: .maybeSent
        )
        XCTAssertTrue(record.hasUnsettledTurn)
        record.closedAt = 99
        record.pendingDeleteAt = 100
        XCTAssertNotNil(record.unsettledTurn)
    }

    private func testRegistrationKindMaybeSentAndStopUnconfirmed() {
        let maybe = TurnExecutor.TurnOutcome.failure("x", data: ["code": "MAYBE_SENT", "maybeSent": true])
        XCTAssertEqual(
            TurnIsolationCoordinator.registrationKind(outcome: maybe, evidence: nil, sendAttempted: false),
            .maybeSent
        )
        let evidence = StopTurnEvidence(outcome: .axPressedUnconfirmed, stopConfirmed: false, axPressed: true)
        let fail = TurnExecutor.TurnOutcome.failure("t")
        XCTAssertEqual(
            TurnIsolationCoordinator.registrationKind(outcome: fail, evidence: evidence, sendAttempted: true),
            .stopUnconfirmed
        )
        let failedStop = StopTurnEvidence(outcome: .axPressFailed, stopConfirmed: false, axPressed: false)
        XCTAssertEqual(
            TurnIsolationCoordinator.registrationKind(outcome: fail, evidence: failedStop, sendAttempted: true),
            .stopUnconfirmed
        )
    }

    private func testStopUnconfirmedErrorData() {
        let evidence = StopTurnEvidence(outcome: .axPressedUnconfirmed, stopConfirmed: false, axPressed: true)
        let data = TurnIsolationCoordinator.attachStopUnconfirmedData(to: ["reason": "timeout"], evidence: evidence)
        XCTAssertEqual(data?["code"] as? String, "STOP_UNCONFIRMED")
        XCTAssertEqual(data?["stopConfirmed"] as? Bool, false)
        XCTAssertEqual(data?["reason"] as? String, "timeout")

        let unpressed = StopTurnEvidence(outcome: .axPressFailed, stopConfirmed: false, axPressed: false)
        let unpressedData = TurnIsolationCoordinator.attachStopUnconfirmedData(to: ["reason": "cancel"], evidence: unpressed)
        XCTAssertEqual(unpressedData?["code"] as? String, "STOP_UNCONFIRMED")
        XCTAssertEqual(unpressedData?["stopConfirmed"] as? Bool, false)
        XCTAssertEqual(unpressedData?["reason"] as? String, "cancel")
    }

    private func probeCrossProcessSessionLease(directory: URL, sessionId: String) throws -> String {
        let lockPath = directory
            .appendingPathComponent(SessionTurnLease.leasesDirectoryName)
            .appendingPathComponent(SessionTurnLease.lockFileName(for: sessionId))
            .path
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = [
            "-c",
            """
            import errno, fcntl, os, sys
            path = sys.argv[1]
            if not os.path.exists(path):
                print("MISSING")
                sys.exit(0)
            fd = os.open(path, os.O_RDWR | os.O_NOFOLLOW)
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError as exc:
                if exc.errno in (errno.EAGAIN, errno.EWOULDBLOCK):
                    print("BUSY")
                else:
                    print(f"ERROR:{exc.errno}")
            else:
                fcntl.flock(fd, fcntl.LOCK_UN)
                print("ACQUIRED")
            finally:
                os.close(fd)
            """,
            lockPath,
        ]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "EMPTY"
    }

    private func testBlockedSubmitGroupLeaseCancelCloseAndRestartIsolation() throws {
        final class ControllableBlockingDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.01
            let submitEntered = DispatchSemaphore(value: 0)
            let releaseSubmit = DispatchSemaphore(value: 0)

            private let lock = NSLock()
            private var blockFirstSubmitA = true
            private var submits: [String] = []
            private var stops: [String] = []
            private var lastEvidence: StopTurnEvidence?
            private var terminalConfirmedA = false

            func setTerminalConfirmedA(_ confirmed: Bool) {
                lock.lock()
                terminalConfirmedA = confirmed
                lock.unlock()
            }

            func submitCalls() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return submits
            }

            func stopCallCount() -> Int {
                lock.lock()
                defer { lock.unlock() }
                return stops.count
            }

            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }

            func chatBinding(_ id: String) throws -> ChatBinding {
                if ChatIDNormalizer.idsMatch(id, "c_A") {
                    return ChatBinding(
                        database: ChatDatabase(store: nil, path: "", generation: 1, device: 77, inode: 88),
                        uuid: "c_A",
                        aliases: ["A", "c_A"]
                    )
                }
                if ChatIDNormalizer.idsMatch(id, "c_B") {
                    return ChatBinding(
                        database: ChatDatabase(store: nil, path: "", generation: 1, device: 77, inode: 99),
                        uuid: "c_B",
                        aliases: ["B", "c_B"]
                    )
                }
                throw BindingError.unavailable
            }

            func storeIdentity(forChatUUID chatUUID: String) -> (UInt64, UInt64)? {
                if ChatIDNormalizer.idsMatch(chatUUID, "c_A") { return (77, 88) }
                if ChatIDNormalizer.idsMatch(chatUUID, "c_B") { return (77, 99) }
                return nil
            }

            func unsettledTurnBaseline(chatUUID: String) -> StopTurnBaseline? {
                if ChatIDNormalizer.idsMatch(chatUUID, "c_A") {
                    return StopTurnBaseline(userPK: 10, assistantPK: 11)
                }
                if ChatIDNormalizer.idsMatch(chatUUID, "c_B") {
                    return StopTurnBaseline(userPK: 20, assistantPK: 21)
                }
                return nil
            }

            func confirmUnsettledTurnTerminal(chatUUID: String, marker: UnsettledTurnMarker) -> Bool {
                lock.lock()
                let confirmed = terminalConfirmedA
                lock.unlock()
                guard confirmed,
                      ChatIDNormalizer.idsMatch(chatUUID, "c_A"),
                      ChatIDNormalizer.idsMatch(marker.chatUUID, "c_A"),
                      marker.matchesStore(device: 77, inode: 88),
                      marker.userPK == 10,
                      marker.assistantPK == 11 else {
                    return false
                }
                return true
            }

            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                try submit(
                    existingChatUUID: existingChatUUID,
                    mountDir: mountDir,
                    model: model,
                    prompt: prompt,
                    attachments: [],
                    shouldCancel: nil
                )
            }

            func submit(
                existingChatUUID: String,
                mountDir: String,
                model: String,
                prompt: String,
                attachments: [PromptAttachment],
                shouldCancel: (() -> Bool)?
            ) throws -> String {
                lock.lock()
                submits.append(existingChatUUID)
                let shouldBlock = blockFirstSubmitA && ChatIDNormalizer.idsMatch(existingChatUUID, "c_A")
                if shouldBlock {
                    blockFirstSubmitA = false
                }
                lock.unlock()
                if shouldBlock {
                    submitEntered.signal()
                    _ = releaseSubmit.wait(timeout: .now() + 5.0)
                    return "c_A"
                }
                return existingChatUUID
            }

            func observation(chatUUID: String) -> TurnObservation {
                if ChatIDNormalizer.idsMatch(chatUUID, "c_B") {
                    return TurnObservation(
                        markdown: "ok-b",
                        stopVisible: false,
                        byteSize: 4,
                        replyFromDB: true,
                        origin: .assistant,
                        dbCompletion: .complete,
                        latestRowPK: 21
                    )
                }
                lock.lock()
                let confirmed = terminalConfirmedA
                lock.unlock()
                if confirmed && ChatIDNormalizer.idsMatch(chatUUID, "c_A") {
                    return TurnObservation(
                        markdown: "ok-a-late",
                        stopVisible: false,
                        byteSize: 9,
                        replyFromDB: true,
                        origin: .assistant,
                        dbCompletion: .complete,
                        latestRowPK: 12
                    )
                }
                return TurnObservation(
                    markdown: "",
                    stopVisible: true,
                    byteSize: 0,
                    replyFromDB: true,
                    origin: .assistant,
                    dbCompletion: .streaming,
                    latestRowPK: 11
                )
            }

            func waitForNextPoll(timeout: TimeInterval) {
                Thread.sleep(forTimeInterval: min(max(timeout, 0.005), 0.02))
            }

            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
                .success
            }

            func stopConversation(chatUUID: String) -> Bool {
                recordUnpressedStop(chatUUID: chatUUID)
            }

            func stopSelectedConversation(chatUUID: String) -> Bool {
                recordUnpressedStop(chatUUID: chatUUID)
            }

            private func recordUnpressedStop(chatUUID: String) -> Bool {
                lock.lock()
                stops.append(chatUUID)
                lastEvidence = StopTurnEvidence(outcome: .axPressFailed, stopConfirmed: false, axPressed: false)
                lock.unlock()
                return false
            }

            func lastStopEvidence() -> StopTurnEvidence? {
                lock.lock()
                defer { lock.unlock() }
                return lastEvidence
            }
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("p06-group-e2e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let env = ["GEMINI_TASK_ACP_LOG": root.appendingPathComponent("turn.log").path]
        let driver = ControllableBlockingDriver()
        let store1 = SessionStore(directory: root, environment: [:])
        let now = Date().timeIntervalSince1970
        let recA = SessionRecord(
            sessionId: "sess-a", chatUUID: "A", cwd: root.path, model: "Neon", title: "",
            createdAt: now, updatedAt: now, turnCount: 1
        )
        let recCA = SessionRecord(
            sessionId: "sess-ca", chatUUID: "c_A", cwd: root.path, model: "Neon", title: "",
            createdAt: now, updatedAt: now, turnCount: 1
        )
        let recB = SessionRecord(
            sessionId: "sess-b", chatUUID: "B", cwd: root.path, model: "Neon", title: "",
            createdAt: now, updatedAt: now, turnCount: 1
        )
        XCTAssertEqual(store1.upsert(recA), .written)
        XCTAssertEqual(store1.upsert(recCA), .written)
        XCTAssertEqual(store1.upsert(recB), .written)

        let transport1 = RecordingTransport()
        let server1 = AcpSessionServer(
            driver: driver,
            sessions: store1,
            mock: true,
            transport: transport1,
            environment: env
        )
        server1.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])

        var released = false
        defer {
            if !released {
                driver.releaseSubmit.signal()
            }
        }

        server1.handle([
            "jsonrpc": "2.0", "id": 10, "method": "session/prompt",
            "params": ["sessionId": "sess-a", "prompt": [["type": "text", "text": "block-a"]]],
        ])
        XCTAssertEqual(driver.submitEntered.wait(timeout: .now() + 5.0), .success)

        // While A submit is blocked, another process cannot acquire lease for either sess-a or alias sess-ca.
        XCTAssertEqual(try probeCrossProcessSessionLease(directory: root, sessionId: "sess-a"), "BUSY")
        XCTAssertEqual(try probeCrossProcessSessionLease(directory: root, sessionId: "sess-ca"), "BUSY")

        // Duplicate cancel/close while submit is blocked must invoke Stop at most once.
        server1.handle(["jsonrpc": "2.0", "method": "session/cancel", "params": ["sessionId": "sess-a"]])
        server1.handle(["jsonrpc": "2.0", "method": "session/cancel", "params": ["sessionId": "sess-a"]])
        server1.handle(["jsonrpc": "2.0", "id": 11, "method": "session/close", "params": ["sessionId": "sess-a"]])
        server1.handle(["jsonrpc": "2.0", "id": 12, "method": "session/close", "params": ["sessionId": "sess-a"]])

        released = true
        driver.releaseSubmit.signal()

        let promptResp = transport1.waitForResponse(id: 10, timeout: 5.0)
        XCTAssertNotNil(transport1.waitForResponse(id: 11, timeout: 5.0))
        XCTAssertNotNil(transport1.waitForResponse(id: 12, timeout: 5.0))

        XCTAssertEqual(driver.stopCallCount(), 1)
        let promptError = promptResp?["error"] as? [String: Any]
        let promptData = promptError?["data"] as? [String: Any]
        XCTAssertEqual(promptError?["code"] as? Int, -32603)
        XCTAssertEqual(promptData?["code"] as? String, "STOP_UNCONFIRMED")
        XCTAssertEqual(promptData?["stopConfirmed"] as? Bool, false)

        let persistedMarker = store1.get("sess-a")?.unsettledTurn
        XCTAssertEqual(persistedMarker?.kind, .stopUnconfirmed)
        XCTAssertEqual(persistedMarker?.storeDevice, 77)
        XCTAssertEqual(persistedMarker?.storeInode, 88)
        XCTAssertEqual(persistedMarker?.userPK, 10)
        XCTAssertEqual(persistedMarker?.assistantPK, 11)

        // Simulate restart: brand-new SessionStore and AcpSessionServer backed by the same directory.
        let store2 = SessionStore(directory: root, environment: [:])
        let transport2 = RecordingTransport()
        let server2 = AcpSessionServer(
            driver: driver,
            sessions: store2,
            mock: true,
            transport: transport2,
            environment: env
        )
        server2.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
        XCTAssertEqual(store2.get("sess-a")?.unsettledTurn, persistedMarker)

        let submitsBeforeRestartChecks = driver.submitCalls().count

        // Alias sibling c_A must be blocked with zero submit.
        server2.handle([
            "jsonrpc": "2.0", "id": 2, "method": "session/prompt",
            "params": ["sessionId": "sess-ca", "prompt": [["type": "text", "text": "alias-after-restart"]]],
        ])
        let aliasResp = transport2.waitForResponse(id: 2, timeout: 3.0)
        let aliasError = aliasResp?["error"] as? [String: Any]
        let aliasData = aliasError?["data"] as? [String: Any]
        XCTAssertEqual(aliasError?["code"] as? Int, -32603)
        XCTAssertEqual(aliasData?["code"] as? String, "UNSETTLED_TURN")
        XCTAssertEqual(aliasData?["stopConfirmed"] as? Bool, false)
        XCTAssertEqual(driver.submitCalls().count, submitsBeforeRestartChecks)

        // Original session A must also remain blocked with zero submit.
        server2.handle([
            "jsonrpc": "2.0", "id": 3, "method": "session/prompt",
            "params": ["sessionId": "sess-a", "prompt": [["type": "text", "text": "a-after-restart"]]],
        ])
        let aResp = transport2.waitForResponse(id: 3, timeout: 3.0)
        let aError = aResp?["error"] as? [String: Any]
        let aData = aError?["data"] as? [String: Any]
        XCTAssertEqual(aError?["code"] as? Int, -32603)
        XCTAssertEqual(aData?["code"] as? String, "UNSETTLED_TURN")
        XCTAssertEqual(aData?["stopConfirmed"] as? Bool, false)
        XCTAssertEqual(driver.submitCalls().count, submitsBeforeRestartChecks)

        // Unrelated session B must remain usable while A is unsettled.
        server2.handle([
            "jsonrpc": "2.0", "id": 4, "method": "session/prompt",
            "params": ["sessionId": "sess-b", "prompt": [["type": "text", "text": "hello-b"]]],
        ])
        let bResp = transport2.waitForResponse(id: 4, timeout: 5.0)
        XCTAssertEqual((bResp?["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")
        XCTAssertTrue(driver.submitCalls().contains("B"))
        XCTAssertEqual(store2.get("sess-a")?.unsettledTurn, persistedMarker)

        // Only a late read-only terminal confirmation for the same turn clears the marker and unblocks c_A.
        driver.setTerminalConfirmedA(true)
        server2.handle([
            "jsonrpc": "2.0", "id": 5, "method": "session/prompt",
            "params": ["sessionId": "sess-ca", "prompt": [["type": "text", "text": "resume-ca"]]],
        ])
        let lateResp = transport2.waitForResponse(id: 5, timeout: 5.0)
        XCTAssertEqual((lateResp?["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")
        XCTAssertNil(store2.get("sess-a")?.unsettledTurn)
    }

    // P0 #1: no-user-row-timeout skips Stop but must still surface STOP_UNCONFIRMED,
    // persist an unsettled marker, block retries/GC, leave unrelated B usable, and clear on late terminal DB state.
    private func testNoUserRowTimeoutIsolationWithoutStopAndLateClearance() throws {
        final class NoUserRowTimeoutDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.01

            private let lock = NSLock()
            private var submits: [String] = []
            private var stops: [String] = []
            private var terminalConfirmedA = false

            func setTerminalConfirmedA(_ confirmed: Bool) {
                lock.lock()
                terminalConfirmedA = confirmed
                lock.unlock()
            }

            func submitCalls() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return submits
            }

            func stopCallCount() -> Int {
                lock.lock()
                defer { lock.unlock() }
                return stops.count
            }

            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }

            func chatBinding(_ id: String) throws -> ChatBinding {
                if ChatIDNormalizer.idsMatch(id, "c_A") {
                    return ChatBinding(
                        database: ChatDatabase(store: nil, path: "", generation: 1, device: 77, inode: 88),
                        uuid: "c_A",
                        aliases: ["A", "c_A"]
                    )
                }
                if ChatIDNormalizer.idsMatch(id, "c_B") {
                    return ChatBinding(
                        database: ChatDatabase(store: nil, path: "", generation: 1, device: 77, inode: 99),
                        uuid: "c_B",
                        aliases: ["B", "c_B"]
                    )
                }
                throw BindingError.unavailable
            }

            func storeIdentity(forChatUUID chatUUID: String) -> (UInt64, UInt64)? {
                if ChatIDNormalizer.idsMatch(chatUUID, "c_A") { return (77, 88) }
                if ChatIDNormalizer.idsMatch(chatUUID, "c_B") { return (77, 99) }
                return nil
            }

            func unsettledTurnBaseline(chatUUID: String) -> StopTurnBaseline? {
                if ChatIDNormalizer.idsMatch(chatUUID, "c_A") {
                    return StopTurnBaseline(userPK: 10, assistantPK: 11)
                }
                if ChatIDNormalizer.idsMatch(chatUUID, "c_B") {
                    return StopTurnBaseline(userPK: 20, assistantPK: 21)
                }
                return nil
            }

            func confirmUnsettledTurnTerminal(chatUUID: String, marker: UnsettledTurnMarker) -> Bool {
                lock.lock()
                let confirmed = terminalConfirmedA
                lock.unlock()
                guard confirmed,
                      ChatIDNormalizer.idsMatch(chatUUID, "c_A"),
                      ChatIDNormalizer.idsMatch(marker.chatUUID, "c_A"),
                      marker.matchesStore(device: 77, inode: 88),
                      marker.userPK == 10,
                      marker.assistantPK == 11 else {
                    return false
                }
                return true
            }

            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                try submit(
                    existingChatUUID: existingChatUUID,
                    mountDir: mountDir,
                    model: model,
                    prompt: prompt,
                    attachments: [],
                    shouldCancel: nil
                )
            }

            func submit(
                existingChatUUID: String,
                mountDir: String,
                model: String,
                prompt: String,
                attachments: [PromptAttachment],
                shouldCancel: (() -> Bool)?
            ) throws -> String {
                _ = mountDir
                _ = model
                _ = prompt
                _ = attachments
                _ = shouldCancel
                lock.lock()
                submits.append(existingChatUUID)
                lock.unlock()
                if ChatIDNormalizer.idsMatch(existingChatUUID, "c_A") {
                    return "c_A"
                }
                return existingChatUUID
            }

            func observation(chatUUID: String) -> TurnObservation {
                if ChatIDNormalizer.idsMatch(chatUUID, "c_B") {
                    return TurnObservation(
                        markdown: "ok-b",
                        stopVisible: false,
                        byteSize: 4,
                        replyFromDB: true,
                        origin: .assistant,
                        dbCompletion: .complete,
                        latestRowPK: 21
                    )
                }
                lock.lock()
                let confirmed = terminalConfirmedA
                lock.unlock()
                if confirmed && ChatIDNormalizer.idsMatch(chatUUID, "c_A") {
                    return TurnObservation(
                        markdown: "ok-a-late",
                        stopVisible: false,
                        byteSize: 9,
                        replyFromDB: true,
                        origin: .assistant,
                        dbCompletion: .complete,
                        latestRowPK: 12
                    )
                }
                return TurnObservation(
                    markdown: "",
                    stopVisible: false,
                    byteSize: 0,
                    error: DBTurnCoordinator.noUserRowTimeoutError,
                    replyFromDB: false,
                    origin: .none,
                    dbDiagnostic: "no-user-row-timeout"
                )
            }

            func waitForNextPoll(timeout: TimeInterval) {
                Thread.sleep(forTimeInterval: min(max(timeout, 0.005), 0.02))
            }

            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
                .success
            }

            func stopConversation(chatUUID: String) -> Bool {
                lock.lock()
                stops.append(chatUUID)
                lock.unlock()
                return false
            }

            func stopSelectedConversation(chatUUID: String) -> Bool {
                stopConversation(chatUUID: chatUUID)
            }
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("p06-no-user-row-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Deliberately omit GEMINI_TASK_ACP_TURN_TIMEOUT so failObservation handles no-user-row-timeout directly.
        let env = ["GEMINI_TASK_ACP_LOG": root.appendingPathComponent("turn.log").path]
        let driver = NoUserRowTimeoutDriver()
        let store = SessionStore(directory: root, environment: [:])
        let now = Date().timeIntervalSince1970
        let recA = SessionRecord(
            sessionId: "sess-a",
            chatUUID: "A",
            cwd: root.path,
            model: "Neon",
            title: "",
            createdAt: now - 3600,
            updatedAt: now - 3600,
            turnCount: 1,
            clientKind: .t3Delegated,
            closedAt: now - 3600
        )
        let recCA = SessionRecord(
            sessionId: "sess-ca",
            chatUUID: "c_A",
            cwd: root.path,
            model: "Neon",
            title: "",
            createdAt: now,
            updatedAt: now,
            turnCount: 1
        )
        let recB = SessionRecord(
            sessionId: "sess-b",
            chatUUID: "B",
            cwd: root.path,
            model: "Neon",
            title: "",
            createdAt: now,
            updatedAt: now,
            turnCount: 1
        )
        XCTAssertEqual(store.upsert(recA), .written)
        XCTAssertEqual(store.upsert(recCA), .written)
        XCTAssertEqual(store.upsert(recB), .written)

        let transport = RecordingTransport()
        let server = AcpSessionServer(
            driver: driver,
            sessions: store,
            mock: true,
            transport: transport,
            environment: env
        )
        server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
        XCTAssertNotNil(transport.waitForResponse(id: 1, timeout: 2.0))

        server.handle([
            "jsonrpc": "2.0", "id": 2, "method": "session/prompt",
            "params": ["sessionId": "sess-a", "prompt": [["type": "text", "text": "missing-user-row"]]],
        ])
        let firstResp = transport.waitForResponse(id: 2, timeout: 5.0)
        let firstError = firstResp?["error"] as? [String: Any]
        let firstData = firstError?["data"] as? [String: Any]
        XCTAssertEqual(driver.stopCallCount(), 0)
        XCTAssertEqual(firstError?["code"] as? Int, -32603)
        XCTAssertEqual(firstData?["code"] as? String, "STOP_UNCONFIRMED")
        XCTAssertEqual(firstData?["stopConfirmed"] as? Bool, false)

        let persistedMarker = store.get("sess-a")?.unsettledTurn
        XCTAssertEqual(persistedMarker?.kind, .stopUnconfirmed)
        XCTAssertEqual(persistedMarker?.storeDevice, 77)
        XCTAssertEqual(persistedMarker?.storeInode, 88)
        XCTAssertEqual(persistedMarker?.userPK, 10)
        XCTAssertEqual(persistedMarker?.assistantPK, 11)

        let submitsAfterFailure = driver.submitCalls().count
        XCTAssertEqual(submitsAfterFailure, 1)

        // Resubmitting on the original session must be blocked with zero extra submits.
        server.handle([
            "jsonrpc": "2.0", "id": 3, "method": "session/prompt",
            "params": ["sessionId": "sess-a", "prompt": [["type": "text", "text": "retry-a"]]],
        ])
        let retryAResp = transport.waitForResponse(id: 3, timeout: 3.0)
        let retryAError = retryAResp?["error"] as? [String: Any]
        let retryAData = retryAError?["data"] as? [String: Any]
        XCTAssertEqual(retryAError?["code"] as? Int, -32603)
        XCTAssertEqual(retryAData?["code"] as? String, "UNSETTLED_TURN")
        XCTAssertEqual(retryAData?["stopConfirmed"] as? Bool, false)
        XCTAssertEqual(driver.submitCalls().count, submitsAfterFailure)

        // Alias sibling c_A must also be blocked with zero extra submits.
        server.handle([
            "jsonrpc": "2.0", "id": 4, "method": "session/prompt",
            "params": ["sessionId": "sess-ca", "prompt": [["type": "text", "text": "retry-ca"]]],
        ])
        let retryCAResp = transport.waitForResponse(id: 4, timeout: 3.0)
        let retryCAError = retryCAResp?["error"] as? [String: Any]
        let retryCAData = retryCAError?["data"] as? [String: Any]
        XCTAssertEqual(retryCAError?["code"] as? Int, -32603)
        XCTAssertEqual(retryCAData?["code"] as? String, "UNSETTLED_TURN")
        XCTAssertEqual(retryCAData?["stopConfirmed"] as? Bool, false)
        XCTAssertEqual(driver.submitCalls().count, submitsAfterFailure)

        // Delegated sess-a must be protected from GC deletion while its unsettled marker is present.
        var deletedByGC: [String] = []
        let gcExit = GCChatsCommand.run(
            ["--apply", "--delegated-only", "--older-than", "0"],
            sessions: store,
            environment: env,
            now: now + 60,
            chatExists: { _ in true },
            deleteChat: { id in
                deletedByGC.append(id)
                return true
            },
            writeStdout: { _ in }
        )
        XCTAssertEqual(gcExit, 0)
        XCTAssertTrue(deletedByGC.isEmpty)
        XCTAssertNotNil(store.get("sess-a")?.unsettledTurn)

        // Unrelated session B must remain usable while A is unsettled.
        server.handle([
            "jsonrpc": "2.0", "id": 5, "method": "session/prompt",
            "params": ["sessionId": "sess-b", "prompt": [["type": "text", "text": "hello-b"]]],
        ])
        let bResp = transport.waitForResponse(id: 5, timeout: 5.0)
        XCTAssertEqual((bResp?["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")
        XCTAssertTrue(driver.submitCalls().contains("B"))
        XCTAssertNotNil(store.get("sess-a")?.unsettledTurn)

        // Late read-only terminal DB state clears the marker and allows retry on c_A.
        driver.setTerminalConfirmedA(true)
        server.handle([
            "jsonrpc": "2.0", "id": 6, "method": "session/prompt",
            "params": ["sessionId": "sess-ca", "prompt": [["type": "text", "text": "late-clear-ca"]]],
        ])
        let lateResp = transport.waitForResponse(id: 6, timeout: 5.0)
        XCTAssertEqual((lateResp?["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")
        XCTAssertNil(store.get("sess-a")?.unsettledTurn)
    }

  // R1: non-retryable permission-click failure must Stop (or record unconfirmed), surface
    // STOP_UNCONFIRMED with the concrete failure text, persist isolation, block aliases/GC, and clear on late terminal DB proof.
    private func testPermissionClickFailureIsolationBlocksSiblingAndClearsOnLateTerminal() throws {
        final class AllowPermissionRecordingTransport: AcpTransport {
            var outputClosed: Bool { false }
            private let lock = NSLock()
            private var responses: [String: [String: Any]] = [:]
            private let signal = DispatchSemaphore(value: 0)

            func readMessage() -> [String: Any]? { nil }
            func deliverIfResponse(_ message: [String: Any]) -> Bool { false }
            @discardableResult func respond(id: Any, result: Any) -> FrameWriteResult {
                lock.lock()
                responses[JsonRpcTransport.idKey(id)] = ["id": id, "result": result]
                lock.unlock()
                signal.signal()
                return .complete
            }
            @discardableResult func respondError(id: Any, code: Int, message: String) -> FrameWriteResult {
                return respondError(id: id, code: code, message: message, data: nil)
            }
            @discardableResult func respondError(id: Any, code: Int, message: String, data: [String: Any]?) -> FrameWriteResult {
                var error: [String: Any] = ["code": code, "message": message]
                error["data"] = data
                lock.lock()
                responses[JsonRpcTransport.idKey(id)] = ["id": id, "error": error]
                lock.unlock()
                signal.signal()
                return .complete
            }
            @discardableResult func notify(method: String, params: [String: Any]) -> FrameWriteResult { .complete }
            func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval) -> [String: Any]? {
                _ = params
                _ = timeout
                guard method == "session/request_permission" else { return nil }
                return [
                    "result": [
                        "outcome": [
                            "outcome": "selected",
                            "optionId": "allow-once",
                        ],
                    ],
                ]
            }
            func waitForResponse(id: Any, timeout: TimeInterval) -> [String: Any]? {
                let deadline = Date().addingTimeInterval(timeout)
                while Date() < deadline {
                    lock.lock()
                    let found = responses[JsonRpcTransport.idKey(id)]
                    lock.unlock()
                    if let found { return found }
                    _ = signal.wait(timeout: .now() + 0.05)
                }
                lock.lock()
                defer { lock.unlock() }
                return responses[JsonRpcTransport.idKey(id)]
            }

            func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval, control: TurnControl?, onWritten: (() -> Void)?) -> [String: Any]? { onWritten?(); return sendReverseRequest(method: method, params: params, timeout: timeout) }
}

        let approval = ApprovalRequest(
            kind: "tool",
            title: "Connect",
            target: "Git",
            identity: "db-action-card:r1-perm",
            stableIdentity: "db-action-card:r1-perm",
            allowLabel: "Allow once",
            denyLabel: "Cancel"
        )

        final class PermissionClickFailDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.01
            private let approval: ApprovalRequest
            private let lock = NSLock()
            private var submits: [String] = []
            private var stops: [String] = []
            private var terminalConfirmedA = false
            private var lastEvidence: StopTurnEvidence?

            init(approval: ApprovalRequest) {
                self.approval = approval
            }

            func setTerminalConfirmedA(_ confirmed: Bool) {
                lock.lock()
                terminalConfirmedA = confirmed
                lock.unlock()
            }

            func submitCalls() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return submits
            }
            func stopCallCount() -> Int {
                lock.lock()
                defer { lock.unlock() }
                return stops.count
            }

            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }

            func chatBinding(_ id: String) throws -> ChatBinding {
                if ChatIDNormalizer.idsMatch(id, "c_A") {
                    return ChatBinding(
                        database: ChatDatabase(store: nil, path: "", generation: 1, device: 77, inode: 88),
                        uuid: "c_A",
                        aliases: ["A", "c_A"]
                    )
                }
                if ChatIDNormalizer.idsMatch(id, "c_B") {
                    return ChatBinding(
                        database: ChatDatabase(store: nil, path: "", generation: 1, device: 77, inode: 99),
                        uuid: "c_B",
                        aliases: ["B", "c_B"]
                    )
                }
                throw BindingError.unavailable
            }

            func storeIdentity(forChatUUID chatUUID: String) -> (UInt64, UInt64)? {
                if ChatIDNormalizer.idsMatch(chatUUID, "c_A") { return (77, 88) }
                if ChatIDNormalizer.idsMatch(chatUUID, "c_B") { return (77, 99) }
                return nil
            }

            func unsettledTurnBaseline(chatUUID: String) -> StopTurnBaseline? {
                if ChatIDNormalizer.idsMatch(chatUUID, "c_A") {
                    return StopTurnBaseline(userPK: 10, assistantPK: 11)
                }
                if ChatIDNormalizer.idsMatch(chatUUID, "c_B") {
                    return StopTurnBaseline(userPK: 20, assistantPK: 21)
                }
                return nil
            }

            func confirmUnsettledTurnTerminal(chatUUID: String, marker: UnsettledTurnMarker) -> Bool {
                lock.lock()
                let confirmed = terminalConfirmedA
                lock.unlock()
                guard confirmed,
                      ChatIDNormalizer.idsMatch(chatUUID, "c_A"),
                      ChatIDNormalizer.idsMatch(marker.chatUUID, "c_A"),
                      marker.matchesStore(device: 77, inode: 88),
                      marker.userPK == 10,
                      marker.assistantPK == 11 else {
                    return false
                }
                return true
            }

            func submit(
                existingChatUUID: String,
                mountDir: String,
                model: String,
                prompt: String,
                attachments: [PromptAttachment],
                shouldCancel: (() -> Bool)?
            ) throws -> String {
                _ = mountDir
                _ = model
                _ = prompt
                _ = attachments
                _ = shouldCancel
                lock.lock()
                submits.append(existingChatUUID)
                lock.unlock()
                if ChatIDNormalizer.idsMatch(existingChatUUID, "c_A") { return "c_A" }
                return existingChatUUID
            }

            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                try submit(
                    existingChatUUID: existingChatUUID,
                    mountDir: mountDir,
                    model: model,
                    prompt: prompt,
                    attachments: [],
                    shouldCancel: nil
                )
            }

            func observation(chatUUID: String) -> TurnObservation {
                if ChatIDNormalizer.idsMatch(chatUUID, "c_B") {
                    return TurnObservation(
                        markdown: "ok-b",
                        stopVisible: false,
                        byteSize: 4,
                        replyFromDB: true,
                        origin: .assistant,
                        dbCompletion: .complete,
                        latestRowPK: 21
                    )
                }
                lock.lock()
                let confirmed = terminalConfirmedA
                lock.unlock()
                if confirmed && ChatIDNormalizer.idsMatch(chatUUID, "c_A") {
                    return TurnObservation(
                        markdown: "ok-a-late",
                        stopVisible: false,
                        byteSize: 9,
                        replyFromDB: true,
                        origin: .assistant,
                        dbCompletion: .complete,
                        latestRowPK: 12
                    )
                }
                return TurnObservation(
                    markdown: "waiting-tool",
                    stopVisible: false,
                    byteSize: 12,
                    approval: approval,
                    blocksFinish: true,
                    replyFromDB: true,
                    origin: .assistant,
                    dbCompletion: .streaming
                )
            }

            func waitForNextPoll(timeout: TimeInterval) {
                Thread.sleep(forTimeInterval: min(max(timeout, 0.005), 0.02))
            }

            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
                _ = chatUUID
                _ = allow
                _ = expected
                return ToolCardResolveResult(ok: false, reason: "host-level-deny-blind-id-blocked")
            }

            func stopConversation(chatUUID: String) -> Bool {
                lock.lock()
                stops.append(chatUUID)
                lastEvidence = StopTurnEvidence(outcome: .axPressedUnconfirmed, stopConfirmed: false, axPressed: true)
                lock.unlock()
                return false
            }

            func stopSelectedConversation(chatUUID: String) -> Bool {
                stopConversation(chatUUID: chatUUID)
            }

            func lastStopEvidence() -> StopTurnEvidence? {
                lock.lock()
                defer { lock.unlock() }
                return lastEvidence
            }
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("p06-perm-fail-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let env = [
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("turn.log").path,
            "GEMINI_TASK_ACP_TURN_TIMEOUT": "8",
        ]
        let driver = PermissionClickFailDriver(approval: approval)
        let store = SessionStore(directory: root, environment: [:])
        let now = Date().timeIntervalSince1970
        let recA = SessionRecord(
            sessionId: "sess-a", chatUUID: "A", cwd: root.path, model: "Neon", title: "",
            createdAt: now, updatedAt: now, turnCount: 1
        )
        let recCA = SessionRecord(
            sessionId: "sess-ca", chatUUID: "c_A", cwd: root.path, model: "Neon", title: "",
            createdAt: now, updatedAt: now, turnCount: 1
        )
        let recB = SessionRecord(
            sessionId: "sess-b", chatUUID: "B", cwd: root.path, model: "Neon", title: "",
            createdAt: now, updatedAt: now, turnCount: 1
        )
        XCTAssertEqual(store.upsert(recA), .written)
        XCTAssertEqual(store.upsert(recCA), .written)
        XCTAssertEqual(store.upsert(recB), .written)

        let transport = AllowPermissionRecordingTransport()
        let server = AcpSessionServer(
            driver: driver,
            sessions: store,
            mock: true,
            transport: transport,
            environment: env
        )
        server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])

        server.handle([
            "jsonrpc": "2.0", "id": 2, "method": "session/prompt",
            "params": ["sessionId": "sess-a", "prompt": [["type": "text", "text": "needs-permission"]]],
        ])
        let firstResp = transport.waitForResponse(id: 2, timeout: 8.0)
        let firstError = firstResp?["error"] as? [String: Any]
        let firstData = firstError?["data"] as? [String: Any]
        XCTAssertEqual(driver.stopCallCount(), 0)
        XCTAssertEqual(firstError?["code"] as? Int, -32603)
        XCTAssertEqual(firstData?["code"] as? String, "STOP_UNCONFIRMED")
        XCTAssertEqual(firstData?["stopConfirmed"] as? Bool, false)
        let message = firstError?["message"] as? String ?? ""
        XCTAssertTrue(message.contains("host-level-deny-blind-id-blocked") || message.contains("permission click failed"))

        let persistedMarker = store.get("sess-a")?.unsettledTurn
        XCTAssertEqual(persistedMarker?.kind, .stopUnconfirmed)

        server.handle([
            "jsonrpc": "2.0", "id": 3, "method": "session/prompt",
            "params": ["sessionId": "sess-ca", "prompt": [["type": "text", "text": "retry-ca"]]],
        ])
        let retryResp = transport.waitForResponse(id: 3, timeout: 3.0)
        let retryData = (retryResp?["error"] as? [String: Any])?["data"] as? [String: Any]
        XCTAssertEqual(retryData?["code"] as? String, "UNSETTLED_TURN")
        XCTAssertEqual(driver.submitCalls().count, 1)

        server.handle([
            "jsonrpc": "2.0", "id": 4, "method": "session/prompt",
            "params": ["sessionId": "sess-b", "prompt": [["type": "text", "text": "hello-b"]]],
        ])
        let bResp = transport.waitForResponse(id: 4, timeout: 5.0)
        XCTAssertEqual((bResp?["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")

        var deletedByGC: [String] = []
        let gcExit = GCChatsCommand.run(
            ["--apply", "--delegated-only", "--older-than", "0"],
            sessions: store,
            environment: env,
            now: now + 60,
            chatExists: { _ in true },
            deleteChat: { id in
                deletedByGC.append(id)
                return true
            },
            writeStdout: { _ in }
        )
        XCTAssertEqual(gcExit, 0)
        XCTAssertTrue(deletedByGC.isEmpty)

        driver.setTerminalConfirmedA(true)
        server.handle([
            "jsonrpc": "2.0", "id": 5, "method": "session/prompt",
            "params": ["sessionId": "sess-ca", "prompt": [["type": "text", "text": "late-clear"]]],
        ])
        let lateResp = transport.waitForResponse(id: 5, timeout: 5.0)
        XCTAssertEqual((lateResp?["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")
        XCTAssertNil(store.get("sess-a")?.unsettledTurn)
    }

    // P1 #1: after restart, if row.chatUUID is empty while marker.chatUUID is known,
    // confirming terminal state must backfill row.chatUUID before the new driver submits.
    private func testRestartWithMarkerOnlyChatUUIDBackfillsBeforeNewDriverSubmit() throws {
        final class PostRestartDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.01

            private let lock = NSLock()
            private var terminalConfirmed = false
            private var receivedExistingIDs: [String] = []

            func setTerminalConfirmed(_ confirmed: Bool) {
                lock.lock()
                terminalConfirmed = confirmed
                lock.unlock()
            }

            func receivedExistingChatUUIDs() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return receivedExistingIDs
            }

            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }

            func chatBinding(_ id: String) throws -> ChatBinding {
                if ChatIDNormalizer.idsMatch(id, "chat-a") {
                    return ChatBinding(
                        database: ChatDatabase(store: nil, path: "", generation: 1, device: 77, inode: 88),
                        uuid: "chat-a",
                        aliases: ["chat-a"]
                    )
                }
                throw BindingError.unavailable
            }

            func storeIdentity(forChatUUID chatUUID: String) -> (UInt64, UInt64)? {
                ChatIDNormalizer.idsMatch(chatUUID, "chat-a") ? (77, 88) : nil
            }

            func unsettledTurnBaseline(chatUUID: String) -> StopTurnBaseline? {
                ChatIDNormalizer.idsMatch(chatUUID, "chat-a")
                    ? StopTurnBaseline(userPK: 10, assistantPK: 11)
                    : nil
            }

            func confirmUnsettledTurnTerminal(chatUUID: String, marker: UnsettledTurnMarker) -> Bool {
                lock.lock()
                let confirmed = terminalConfirmed
                lock.unlock()
                guard confirmed,
                      ChatIDNormalizer.idsMatch(chatUUID, "chat-a"),
                      ChatIDNormalizer.idsMatch(marker.chatUUID, "chat-a"),
                      marker.matchesStore(device: 77, inode: 88),
                      marker.userPK == 10,
                      marker.assistantPK == 11 else {
                    return false
                }
                return true
            }

            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                try submit(
                    existingChatUUID: existingChatUUID,
                    mountDir: mountDir,
                    model: model,
                    prompt: prompt,
                    attachments: [],
                    shouldCancel: nil
                )
            }

            func submit(
                existingChatUUID: String,
                mountDir: String,
                model: String,
                prompt: String,
                attachments: [PromptAttachment],
                shouldCancel: (() -> Bool)?
            ) throws -> String {
                _ = mountDir
                _ = model
                _ = prompt
                _ = attachments
                _ = shouldCancel
                lock.lock()
                receivedExistingIDs.append(existingChatUUID)
                lock.unlock()
                return existingChatUUID.isEmpty ? "wrong-new-chat" : existingChatUUID
            }

            func observation(chatUUID: String) -> TurnObservation {
                _ = chatUUID
                return TurnObservation(
                    markdown: "ok-after-backfill",
                    stopVisible: false,
                    byteSize: 17,
                    replyFromDB: true,
                    origin: .assistant,
                    dbCompletion: .complete,
                    latestRowPK: 12
                )
            }

            func waitForNextPoll(timeout: TimeInterval) {
                Thread.sleep(forTimeInterval: min(max(timeout, 0.005), 0.02))
            }

            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
                .success
            }

            func stopConversation(chatUUID: String) -> Bool { true }
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("p06-marker-backfill-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let env = ["GEMINI_TASK_ACP_LOG": root.appendingPathComponent("turn.log").path]
        let now = Date().timeIntervalSince1970
        let marker = UnsettledTurnMarker(
            chatUUID: "chat-a",
            storeDevice: 77,
            storeInode: 88,
            userPK: 10,
            assistantPK: 11,
            registeredAt: now,
            kind: .persistenceFailed,
            baselineValid: true
        )
        let store1 = SessionStore(directory: root, environment: [:])
        var shell = SessionRecord(
            sessionId: "sess-shell",
            chatUUID: "",
            cwd: root.path,
            model: "Neon",
            title: "",
            createdAt: now,
            updatedAt: now,
            turnCount: 0
        )
        shell.unsettledTurn = marker
        XCTAssertEqual(store1.upsert(shell), .written)

        // Simulate restart with a fresh SessionStore, fresh AcpSessionServer, and brand-new driver (no local unresolved dict).
        let store2 = SessionStore(directory: root, environment: [:])
        XCTAssertEqual(store2.get("sess-shell")?.chatUUID, "")
        XCTAssertEqual(store2.get("sess-shell")?.unsettledTurn, marker)
        let driver2 = PostRestartDriver()
        let transport2 = RecordingTransport()
        let server2 = AcpSessionServer(
            driver: driver2,
            sessions: store2,
            mock: true,
            transport: transport2,
            environment: env
        )
        server2.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
        XCTAssertNotNil(transport2.waitForResponse(id: 1, timeout: 2.0))

        // While terminal state is not confirmed, session must stay blocked with empty chatUUID untouched.
        server2.handle([
            "jsonrpc": "2.0", "id": 2, "method": "session/prompt",
            "params": ["sessionId": "sess-shell", "prompt": [["type": "text", "text": "still-unsettled"]]],
        ])
        let blockedResp = transport2.waitForResponse(id: 2, timeout: 3.0)
        let blockedError = blockedResp?["error"] as? [String: Any]
        let blockedData = blockedError?["data"] as? [String: Any]
        XCTAssertEqual(blockedError?["code"] as? Int, -32603)
        XCTAssertEqual(blockedData?["code"] as? String, "UNSETTLED_TURN")
        XCTAssertEqual(blockedData?["stopConfirmed"] as? Bool, false)
        XCTAssertTrue(driver2.receivedExistingChatUUIDs().isEmpty)
        XCTAssertEqual(store2.get("sess-shell")?.chatUUID, "")
        XCTAssertEqual(store2.get("sess-shell")?.unsettledTurn, marker)

        // Once terminal state is confirmed, clearance must backfill marker.chatUUID so driver2 submits to "chat-a".
        driver2.setTerminalConfirmed(true)
        server2.handle([
            "jsonrpc": "2.0", "id": 3, "method": "session/prompt",
            "params": ["sessionId": "sess-shell", "prompt": [["type": "text", "text": "after-terminal"]]],
        ])
        let resumedResp = transport2.waitForResponse(id: 3, timeout: 5.0)
        XCTAssertEqual((resumedResp?["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")
        XCTAssertEqual(driver2.receivedExistingChatUUIDs(), ["chat-a"])
        XCTAssertEqual(store2.get("sess-shell")?.chatUUID, "chat-a")
        XCTAssertNil(store2.get("sess-shell")?.unsettledTurn)
        let fresh = try store2.getFresh("sess-shell")
        XCTAssertEqual(fresh?.chatUUID, "chat-a")
        XCTAssertNil(fresh?.unsettledTurn)
    }

    // P1 #2: real pipe serve() loop must keep handling independent RPCs and session/cancel
    // while unsettled-turn clearance is blocked.
    private func testBlockedUnsettledClearanceDoesNotBlockServeLoopCancelOrIndependentRPC() throws {
        final class BlockingClearanceDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.01
            let turnBEntered = DispatchSemaphore(value: 0)
            let clearanceEntered = DispatchSemaphore(value: 0)
            let cancelDeliveredToB = DispatchSemaphore(value: 0)

            private let lock = NSLock()
            private let releaseClearance = DispatchSemaphore(value: 0)
            private var didBlockClearanceA = false
            private var clearanceReleased = false
            private var forceReleased = false

            func releaseClearanceNow() {
                lock.lock()
                let shouldSignal = !clearanceReleased
                clearanceReleased = true
                lock.unlock()
                if shouldSignal {
                    releaseClearance.signal()
                }
            }

            func releaseAll() {
                lock.lock()
                forceReleased = true
                let shouldSignal = !clearanceReleased
                clearanceReleased = true
                lock.unlock()
                if shouldSignal {
                    releaseClearance.signal()
                }
            }

            private func isForceReleased() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                return forceReleased
            }

            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }

            func chatBinding(_ id: String) throws -> ChatBinding {
                if ChatIDNormalizer.idsMatch(id, "chat-a") {
                    return ChatBinding(
                        database: ChatDatabase(store: nil, path: "", generation: 1, device: 77, inode: 88),
                        uuid: "chat-a",
                        aliases: ["chat-a"]
                    )
                }
                if ChatIDNormalizer.idsMatch(id, "chat-b") {
                    return ChatBinding(
                        database: ChatDatabase(store: nil, path: "", generation: 1, device: 77, inode: 99),
                        uuid: "chat-b",
                        aliases: ["chat-b"]
                    )
                }
                throw BindingError.unavailable
            }

            func storeIdentity(forChatUUID chatUUID: String) -> (UInt64, UInt64)? {
                if ChatIDNormalizer.idsMatch(chatUUID, "chat-a") { return (77, 88) }
                if ChatIDNormalizer.idsMatch(chatUUID, "chat-b") { return (77, 99) }
                return nil
            }

            func unsettledTurnBaseline(chatUUID: String) -> StopTurnBaseline? {
                if ChatIDNormalizer.idsMatch(chatUUID, "chat-a") {
                    return StopTurnBaseline(userPK: 10, assistantPK: 11)
                }
                if ChatIDNormalizer.idsMatch(chatUUID, "chat-b") {
                    return StopTurnBaseline(userPK: 20, assistantPK: 21)
                }
                return nil
            }

            func confirmUnsettledTurnTerminal(chatUUID: String, marker: UnsettledTurnMarker) -> Bool {
                _ = marker
                guard ChatIDNormalizer.idsMatch(chatUUID, "chat-a") else { return false }
                var shouldBlock = false
                lock.lock()
                if !didBlockClearanceA {
                    didBlockClearanceA = true
                    shouldBlock = true
                }
                lock.unlock()
                if shouldBlock {
                    clearanceEntered.signal()
                    _ = releaseClearance.wait(timeout: .now() + 4.0)
                }
                return false
            }

            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                try submit(
                    existingChatUUID: existingChatUUID,
                    mountDir: mountDir,
                    model: model,
                    prompt: prompt,
                    attachments: [],
                    shouldCancel: nil
                )
            }

            func submit(
                existingChatUUID: String,
                mountDir: String,
                model: String,
                prompt: String,
                attachments: [PromptAttachment],
                shouldCancel: (() -> Bool)?
            ) throws -> String {
                _ = mountDir
                _ = model
                _ = prompt
                _ = attachments
                if ChatIDNormalizer.idsMatch(existingChatUUID, "chat-b") {
                    turnBEntered.signal()
                    let deadline = Date().addingTimeInterval(4.0)
                    while Date() < deadline {
                        if shouldCancel?() == true {
                            cancelDeliveredToB.signal()
                            throw DriverError(message: "cancelled", kind: .axLockCancelled)
                        }
                        if isForceReleased() {
                            throw DriverError(message: "released", kind: .axLockCancelled)
                        }
                        Thread.sleep(forTimeInterval: 0.01)
                    }
                    throw DriverError(message: "timeout", kind: .axLockCancelled)
                }
                return existingChatUUID
            }

            func observation(chatUUID: String) -> TurnObservation {
                _ = chatUUID
                return TurnObservation(
                    markdown: "ok",
                    stopVisible: false,
                    byteSize: 2,
                    replyFromDB: true,
                    origin: .assistant,
                    dbCompletion: .complete,
                    latestRowPK: 21
                )
            }

            func waitForNextPoll(timeout: TimeInterval) {
                Thread.sleep(forTimeInterval: min(max(timeout, 0.005), 0.02))
            }

            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
                .success
            }

            func stopConversation(chatUUID: String) -> Bool { true }
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("p06-pipe-clearance-\(UUID().uuidString)")
        let stateDir = root.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let env = ["GEMINI_TASK_ACP_LOG": root.appendingPathComponent("turn.log").path]
        let now = Date().timeIntervalSince1970
        let seedStore = SessionStore(directory: stateDir, environment: [:])
        var recA = SessionRecord(
            sessionId: "sess-a",
            chatUUID: "chat-a",
            cwd: root.path,
            model: "Neon",
            title: "",
            createdAt: now,
            updatedAt: now,
            turnCount: 1
        )
        recA.unsettledTurn = UnsettledTurnMarker(
            chatUUID: "chat-a",
            storeDevice: 77,
            storeInode: 88,
            userPK: 10,
            assistantPK: 11,
            registeredAt: now,
            kind: .stopUnconfirmed,
            baselineValid: true
        )
        let recB = SessionRecord(
            sessionId: "sess-b",
            chatUUID: "chat-b",
            cwd: root.path,
            model: "Neon",
            title: "",
            createdAt: now,
            updatedAt: now,
            turnCount: 1
        )
        XCTAssertEqual(seedStore.upsert(recA), .written)
        XCTAssertEqual(seedStore.upsert(recB), .written)

        let driver = BlockingClearanceDriver()
        let harness = try PipeServerHarness(stateDir: stateDir, environment: env, driver: driver)
        defer { harness.shutdown() }
        defer { driver.releaseAll() }

        harness.send(["id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
        XCTAssertNotNil(harness.waitForResponse(id: 1, timeout: 2.0))

        harness.send([
            "id": 2,
            "method": "session/prompt",
            "params": ["sessionId": "sess-b", "prompt": [["type": "text", "text": "hold-b"]]],
        ])
        XCTAssertEqual(driver.turnBEntered.wait(timeout: .now() + 3.0), .success)

        harness.send([
            "id": 3,
            "method": "session/prompt",
            "params": ["sessionId": "sess-a", "prompt": [["type": "text", "text": "trigger-clearance-a"]]],
        ])
        // A must queue behind B. Its verification cannot delay cancel(B).
        harness.send(["id": 4, "method": "session/list", "params": [:]])
        harness.send(["method": "session/cancel", "params": ["sessionId": "sess-b"]])

        let listResp = harness.waitForResponse(id: 4, timeout: 1.0)
        let cancelArrived = driver.cancelDeliveredToB.wait(timeout: .now() + 1.0) == .success
        XCTAssertNotNil(listResp, "independent RPC must respond while unsettled clearance is blocked")
        XCTAssertNotNil((listResp?["result"] as? [String: Any])?["sessions"])
        XCTAssertTrue(cancelArrived, "session/cancel must reach active turn B while unsettled clearance is blocked")

        XCTAssertEqual(driver.clearanceEntered.wait(timeout: .now() + 3.0), .success)
        harness.send(["id": 5, "method": "session/list", "params": [:]])
        XCTAssertNotNil(harness.waitForResponse(id: 5, timeout: 1.0)?["result"])
        driver.releaseClearanceNow()

        let respB = harness.waitForResponse(id: 2, timeout: 3.0)
        XCTAssertEqual((respB?["result"] as? [String: Any])?["stopReason"] as? String, "cancelled")

        let respA = harness.waitForResponse(id: 3, timeout: 3.0)
        let errorA = respA?["error"] as? [String: Any]
        let dataA = errorA?["data"] as? [String: Any]
        XCTAssertEqual(errorA?["code"] as? Int, -32603)
        XCTAssertEqual(dataA?["code"] as? String, "UNSETTLED_TURN")
        XCTAssertEqual(dataA?["stopConfirmed"] as? Bool, false)
    }
}