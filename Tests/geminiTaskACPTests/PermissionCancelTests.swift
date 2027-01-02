import Darwin
import Foundation

final class PermissionCancelTests {
    func runAll() throws {
        testPermissionMalformedSelectionsFailClosed()
        testTurnControlCancelHandlers()
        testJsonRpcTransportFastExitDoesNotWriteFrame()
        try testSessionCancelUnblocksPermissionAndNextTurnSucceeds()
        try testTurnDeadlineBoundsPermissionWait()
        try testEOFUnblocksPendingPermissionWaitCleanly()
        try testSessionCloseDuringPendingPermissionCompletesWithoutHanging()
    }

    private func testPermissionMalformedSelectionsFailClosed() {
        let offered = PermissionOfferedOption.standardRequest
        let badPayloads: [[String: Any]] = [
            [
                "result": [
                    "outcome": [
                        "outcome": "selected",
                        "optionId": "allow-once",
                        "kind": "reject_always",
                    ] as [String: Any],
                ],
            ],
            [
                "result": [
                    "outcome": [
                        "outcome": "selected",
                        "optionId": false,
                        "kind": "allow_once",
                    ] as [String: Any],
                ],
            ],
            [
                "result": [
                    "outcome": [
                        "outcome": "selected",
                        "kind": "allow_once",
                    ] as [String: Any],
                ],
            ],
            [
                "result": [
                    "outcome": [
                        "outcome": "selected",
                        "optionId": " allow-once ",
                    ] as [String: Any],
                ],
            ],
            [
                "result": ["outcome": " ALLOW-ONCE "],
            ],
            [
                "result": [
                    "outcome": [
                        "outcome": "selected",
                        "optionId": "allow-once",
                        "kind": NSNull(),
                    ] as [String: Any],
                ],
            ],
        ]
        for payload in badPayloads {
            XCTAssertNil(
                AcpCodec.permissionDecision(payload, offeredOptions: offered),
                "malformed permission payload must fail closed: \(payload)"
            )
        }
        XCTAssertTrue(
            AcpCodec.permissionDecision(
                ["result": ["outcome": "allow_once"]],
                offeredOptions: offered
            ) == true
        )
    }

    private func testTurnControlCancelHandlers() {
        let control = TurnControl()
        let lock = NSLock()
        var fired: [String] = []

        let removedToken = control.addCancelHandler {
            lock.lock()
            fired.append("removed")
            lock.unlock()
        }
        control.removeCancelHandler(removedToken)

        control.addCancelHandler {
            lock.lock()
            fired.append("first")
            lock.unlock()
        }
        control.addCancelHandler {
            lock.lock()
            fired.append("second")
            lock.unlock()
        }

        control.cancel()
        control.cancel()

        lock.lock()
        let afterCancel = fired
        lock.unlock()
        XCTAssertEqual(afterCancel.count, 2)
        XCTAssertTrue(afterCancel.contains("first"))
        XCTAssertTrue(afterCancel.contains("second"))
        XCTAssertFalse(afterCancel.contains("removed"))

        // Adding a handler after cancellation fires immediately outside the lock.
        var immediate = false
        control.addCancelHandler {
            immediate = true
        }
        XCTAssertTrue(immediate)
    }

    private func testJsonRpcTransportFastExitDoesNotWriteFrame() {
        var inPipe: [Int32] = [-1, -1]
        var outPipe: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.pipe(&inPipe), 0)
        XCTAssertEqual(Darwin.pipe(&outPipe), 0)
        defer {
            Darwin.close(inPipe[0])
            Darwin.close(inPipe[1])
            Darwin.close(outPipe[0])
            Darwin.close(outPipe[1])
        }

        // Set outPipe[0] non-blocking so we can assert zero bytes were written.
        let flags = Darwin.fcntl(outPipe[0], F_GETFL, 0)
        _ = Darwin.fcntl(outPipe[0], F_SETFL, flags | O_NONBLOCK)

        let transport = JsonRpcTransport(inputFD: inPipe[0], outputFD: outPipe[1])
        let zeroTimeout = transport.sendReverseRequest(
            method: "session/request_permission",
            params: ["sessionId": "s1"],
            timeout: 0,
            control: nil
        )
        XCTAssertNil(zeroTimeout)

        let cancelledControl = TurnControl()
        cancelledControl.cancel()
        let cancelledResult = transport.sendReverseRequest(
            method: "session/request_permission",
            params: ["sessionId": "s1"],
            timeout: 10,
            control: cancelledControl
        )
        XCTAssertNil(cancelledResult)

        var probe = [UInt8](repeating: 0, count: 64)
        let n = Darwin.read(outPipe[0], &probe, probe.count)
        XCTAssertEqual(n, -1)
        XCTAssertEqual(errno, EAGAIN)
    }

    private func testSessionCancelUnblocksPermissionAndNextTurnSucceeds() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("perm-cancel-\(UUID().uuidString)")
        let cwd = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let logPath = root.appendingPathComponent("last-turn.log").path
        try withEnvironment(["GEMINI_TASK_ACP_LOG": logPath]) {
            let harness = try PipeServerHarness(
                stateDir: root.appendingPathComponent("state"),
                environment: [
                    "GEMINI_TASK_ACP_LOG": logPath,
                    "GEMINI_TASK_ACP_MODELS": "Neon",
                    "GEMINI_TASK_ACP_STALL_TIMEOUT": "1.1",
                ]
            )
            defer { harness.shutdown() }

            harness.send(["id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
            XCTAssertNotNil(harness.waitForResponse(id: 1, timeout: 2.0))

            harness.send(["id": 2, "method": "session/new", "params": ["cwd": cwd.path, "mcpServers": []]])
            let created = harness.waitForResponse(id: 2, timeout: 2.0)
            let sessionId = ((created?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
            XCTAssertFalse(sessionId.isEmpty)

            harness.send([
                "id": 3,
                "method": "session/prompt",
                "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "please [mock-approval]"]]],
            ])
            let permReq = harness.waitForMethod("session/request_permission", timeout: 2.0)
            XCTAssertNotNil(permReq, "expected session/request_permission reverse request")

            Thread.sleep(forTimeInterval: 1.2)
            XCTAssertNil(harness.waitForResponse(id: 3, timeout: 0))
            let cancelStarted = Date()
            harness.send(["method": "session/cancel", "params": ["sessionId": sessionId]])
            let cancelResp = harness.waitForResponse(id: 3, timeout: 2.0)
            let cancelElapsed = Date().timeIntervalSince(cancelStarted)

            XCTAssertNotNil(cancelResp, "expected cancelled prompt response")
            XCTAssertEqual((cancelResp?["result"] as? [String: Any])?["stopReason"] as? String, "cancelled")
            XCTAssertTrue(cancelElapsed < 1.0, "session/cancel took \(cancelElapsed)s, expected < 1.0s")

            let turnLog = (try? String(contentsOfFile: logPath, encoding: .utf8)) ?? ""
            XCTAssertTrue(turnLog.contains("because=client"), "expected because=client in turn log:\n\(turnLog)")

            // Follow-up prompt must succeed immediately on turnQueue.
            harness.send([
                "id": 4,
                "method": "session/prompt",
                "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "hello"]]],
            ])
            let followUp = harness.waitForResponse(id: 4, timeout: 3.0)
            XCTAssertNotNil(followUp, "follow-up prompt after cancelled permission must not be blocked")
            XCTAssertEqual((followUp?["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")
        }
    }

    private func testTurnDeadlineBoundsPermissionWait() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("perm-deadline-\(UUID().uuidString)")
        let cwd = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let harness = try PipeServerHarness(
            stateDir: root.appendingPathComponent("state"),
            environment: [
                "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
                "GEMINI_TASK_ACP_MODELS": "Neon",
                "GEMINI_TASK_ACP_TURN_TIMEOUT": "0.3",
                "GEMINI_TASK_ACP_STALL_TIMEOUT": "0.05",
            ]
        )
        defer { harness.shutdown() }

        harness.send(["id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
        XCTAssertNotNil(harness.waitForResponse(id: 1, timeout: 2.0))

        harness.send(["id": 2, "method": "session/new", "params": ["cwd": cwd.path, "mcpServers": []]])
        let sessionId = ((harness.waitForResponse(id: 2, timeout: 2.0)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
        XCTAssertFalse(sessionId.isEmpty)

        let started = Date()
        harness.send([
            "id": 3,
            "method": "session/prompt",
            "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "please [mock-approval]"]]],
        ])
        let permReq = harness.waitForMethod("session/request_permission", timeout: 1.5)
        XCTAssertNotNil(permReq, "expected session/request_permission before deadline")

        let resp = harness.waitForResponse(id: 3, timeout: 2.0)
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertNotNil(resp, "turnDeadline must bound permission wait")
        XCTAssertTrue(elapsed < 1.5, "turnDeadline permission wait took \(elapsed)s, expected < 1.5s")
        XCTAssertNil((resp?["result"] as? [String: Any])?["stopReason"] as? String)
        let error = resp?["error"] as? [String: Any]
        XCTAssertEqual(error?["code"] as? Int, -32603)
        let data = error?["data"] as? [String: Any]
        XCTAssertEqual(data?["code"] as? String, "GEMINI_TURN_FAILED")
        XCTAssertEqual(data?["reason"] as? String, "permission-deadline")
        XCTAssertEqual(data?["stopConfirmed"] as? Bool, true)
    }

    private func testEOFUnblocksPendingPermissionWaitCleanly() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("perm-eof-\(UUID().uuidString)")
        let cwd = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let harness = try PipeServerHarness(
            stateDir: root.appendingPathComponent("state"),
            environment: [
                "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
                "GEMINI_TASK_ACP_MODELS": "Neon",
            ]
        )
        defer { harness.shutdown() }

        harness.send(["id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
        XCTAssertNotNil(harness.waitForResponse(id: 1, timeout: 2.0))

        harness.send(["id": 2, "method": "session/new", "params": ["cwd": cwd.path, "mcpServers": []]])
        let sessionId = ((harness.waitForResponse(id: 2, timeout: 2.0)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
        XCTAssertFalse(sessionId.isEmpty)

        harness.send([
            "id": 3,
            "method": "session/prompt",
            "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "please [mock-approval]"]]],
        ])
        XCTAssertNotNil(harness.waitForMethod("session/request_permission", timeout: 2.0))

        let eofStarted = Date()
        harness.closeInput()
        let exited = harness.waitForServeExit(timeout: 2.0)
        let eofElapsed = Date().timeIntervalSince(eofStarted)

        XCTAssertTrue(exited, "serve() must exit cleanly on EOF during pending permission wait")
        XCTAssertTrue(eofElapsed < 1.0, "EOF exit took \(eofElapsed)s, expected < 1.0s")
        let resp = harness.waitForResponse(id: 3, timeout: 1.5)
        XCTAssertNotNil(resp, "in-flight permission wait should unblock and finish after EOF")
        XCTAssertEqual((resp?["result"] as? [String: Any])?["stopReason"] as? String, "cancelled")
    }

    private func testSessionCloseDuringPendingPermissionCompletesWithoutHanging() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("perm-close-\(UUID().uuidString)")
        let cwd = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let harness = try PipeServerHarness(
            stateDir: root.appendingPathComponent("state"),
            environment: [
                "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
                "GEMINI_TASK_ACP_MODELS": "Neon",
            ]
        )
        defer { harness.shutdown() }

        harness.send(["id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
        XCTAssertNotNil(harness.waitForResponse(id: 1, timeout: 2.0))

        harness.send(["id": 2, "method": "session/new", "params": ["cwd": cwd.path, "mcpServers": []]])
        let sessionId = ((harness.waitForResponse(id: 2, timeout: 2.0)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
        XCTAssertFalse(sessionId.isEmpty)

        harness.send([
            "id": 3,
            "method": "session/prompt",
            "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "please [mock-approval]"]]],
        ])
        XCTAssertNotNil(harness.waitForMethod("session/request_permission", timeout: 2.0))

        let closeStarted = Date()
        harness.send(["id": 4, "method": "session/close", "params": ["sessionId": sessionId]])

        let promptResp = harness.waitForResponse(id: 3, timeout: 2.0)
        let closeResp = harness.waitForResponse(id: 4, timeout: 2.0)
        let closeElapsed = Date().timeIntervalSince(closeStarted)

        XCTAssertEqual((promptResp?["result"] as? [String: Any])?["stopReason"] as? String, "cancelled")
        XCTAssertNotNil(closeResp, "session/close must respond without hanging")
        XCTAssertNil(closeResp?["error"])
        XCTAssertTrue(closeElapsed < 1.5, "session/close during permission took \(closeElapsed)s, expected < 1.5s")
    }
}

final class PipeServerHarness {
    private var inReadFD: Int32 = -1
    private var inWriteFD: Int32 = -1
    private var outReadFD: Int32 = -1
    private var outWriteFD: Int32 = -1
    private let lock = NSLock()
    private var messages: [[String: Any]] = []
    private let messageSignal = DispatchSemaphore(value: 0)
    private let serveDone = DispatchSemaphore(value: 0)
    private let readerDone = DispatchSemaphore(value: 0)
    private var serveExited = false
    private let server: AcpSessionServer

    init(stateDir: URL, environment: [String: String], driver: AgentDriver = MockAgentDriver()) throws {
        var inPipe: [Int32] = [-1, -1]
        var outPipe: [Int32] = [-1, -1]
        guard Darwin.pipe(&inPipe) == 0, Darwin.pipe(&outPipe) == 0 else {
            throw NSError(domain: "PipeServerHarness", code: 1)
        }
        self.inReadFD = inPipe[0]
        self.inWriteFD = inPipe[1]
        self.outReadFD = outPipe[0]
        self.outWriteFD = outPipe[1]

        let transport = JsonRpcTransport(inputFD: inReadFD, outputFD: outWriteFD)
        let store = SessionStore(directory: stateDir, environment: [:])
        self.server = AcpSessionServer(
            driver: driver,
            sessions: store,
            mock: true,
            transport: transport,
            environment: environment
        )

        let readFD = outReadFD
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            defer { self?.readerDone.signal() }
            var buffer = Data()
            var chunk = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = chunk.withUnsafeMutableBytes { raw in
                    Darwin.read(readFD, raw.baseAddress, raw.count)
                }
                if count <= 0 { break }
                buffer.append(contentsOf: chunk[0..<count])
                while let nl = buffer.firstIndex(of: 10) {
                    let line = Data(buffer.prefix(upTo: nl))
                    buffer.removeSubrange(buffer.startIndex...nl)
                    if line.isEmpty { continue }
                    if let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] {
                        self?.record(obj)
                    }
                }
            }
        }

        let srv = self.server
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            _ = srv.serve()
            self?.lock.lock()
            self?.serveExited = true
            self?.lock.unlock()
            self?.serveDone.signal()
        }
    }

    private func record(_ message: [String: Any]) {
        lock.lock()
        messages.append(message)
        lock.unlock()
        messageSignal.signal()
    }

    func send(_ object: [String: Any]) {
        var payload = object
        if payload["jsonrpc"] == nil {
            payload["jsonrpc"] = "2.0"
        }
        guard var data = try? JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes]) else {
            return
        }
        data.append(0x0A)
        lock.lock()
        let fd = inWriteFD
        lock.unlock()
        guard fd >= 0 else { return }
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let wrote = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if wrote <= 0 { break }
                offset += wrote
            }
        }
    }

    func closeInput() {
        lock.lock()
        let fd = inWriteFD
        inWriteFD = -1
        lock.unlock()
        if fd >= 0 {
            Darwin.close(fd)
        }
    }

    func waitForServeExit(timeout: TimeInterval) -> Bool {
        lock.lock()
        if serveExited {
            lock.unlock()
            return true
        }
        lock.unlock()
        return serveDone.wait(timeout: .now() + timeout) == .success
    }

    func responseCount(id: Any) -> Int {
        let key = JsonRpcTransport.idKey(id)
        lock.lock()
        defer { lock.unlock() }
        return messages.filter { $0["method"] == nil && $0["id"].map(JsonRpcTransport.idKey) == key }.count
    }

    func waitForResponse(id: Any, timeout: TimeInterval) -> [String: Any]? {
        let key = JsonRpcTransport.idKey(id)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let found = findMessage({ msg in
                msg["method"] == nil && msg["id"].map(JsonRpcTransport.idKey) == key
            }) {
                return found
            }
            _ = messageSignal.wait(timeout: .now() + 0.02)
        }
        return findMessage { msg in
            msg["method"] == nil && msg["id"].map(JsonRpcTransport.idKey) == key
        }
    }

    func waitForMethod(_ method: String, timeout: TimeInterval) -> [String: Any]? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let found = findMessage({ ($0["method"] as? String) == method }) {
                return found
            }
            _ = messageSignal.wait(timeout: .now() + 0.02)
        }
        return findMessage { ($0["method"] as? String) == method }
    }

    private func findMessage(_ predicate: ([String: Any]) -> Bool) -> [String: Any]? {
        lock.lock()
        defer { lock.unlock() }
        return messages.first(where: predicate)
    }

    func shutdown() {
        closeInput()
        _ = waitForServeExit(timeout: 2.0)
        // Give any in-flight turnQueue work a brief moment to finish writing before closing output pipe.
        lock.lock()
        let outW = outWriteFD
        outWriteFD = -1
        let inR = inReadFD
        inReadFD = -1
        lock.unlock()
        if outW >= 0 { Darwin.close(outW) }
        _ = readerDone.wait(timeout: .now() + 1.0)
        lock.lock()
        let outR = outReadFD
        outReadFD = -1
        lock.unlock()
        if outR >= 0 { Darwin.close(outR) }
        if inR >= 0 { Darwin.close(inR) }
    }
}
