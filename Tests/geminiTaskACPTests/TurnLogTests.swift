import Foundation

final class TurnLogTests {
    func runAll() throws {
        try testTimestampedLinesAndMirroredArchive()
        try testPruneKeepsMostRecentThirtyTurns()
        try testZeroPlaintextInvariant()
        try testTurnExecutorEmitsStructuredEvents()
    }

    func testTimestampedLinesAndMirroredArchive() throws {
        let root = try makeTempDir("turnlog-stamp")
        defer { try? FileManager.default.removeItem(at: root) }
        let log = TurnLog(environment: [:], directory: root.path)
        log.begin(sessionId: "sess-stamp", chatUUID: "c_stamp", prompt: "PROMPT_BODY_SHOULD_NOT_APPEAR")
        log.event("obs opt=- src=ax stop=1 answerLen=2 emittedLen=0 authLen=2 held=2")
        log.event("emit_answer chunkLen=2 totalEmitted=2 authLen=2 held=0 reflow=0 chunkIdx=1")
        let lastTurn = try String(contentsOfFile: log.path, encoding: .utf8)
        let archive = try String(contentsOfFile: log.archivePath, encoding: .utf8)
        XCTAssertEqual(lastTurn, archive, "last-turn.log and the per-turn archive must match")
        let lines = lastTurn.components(separatedBy: "\n").filter { !$0.isEmpty }
        XCTAssertGreaterThan(lines.count, 2)
        let pattern = try NSRegularExpression(
            pattern: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z \+\d{5}ms "#
        )
        for line in lines {
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            XCTAssertTrue(pattern.firstMatch(in: line, range: range) != nil, line)
        }
        XCTAssertTrue(lastTurn.contains("promptLen=29"), lastTurn)
        XCTAssertFalse(lastTurn.contains("PROMPT_BODY_SHOULD_NOT_APPEAR"), lastTurn)
        XCTAssertTrue(FileManager.default.fileExists(atPath: log.archivePath))
        XCTAssertTrue(log.archivePath.contains("/turns/"), log.archivePath)
    }

    func testPruneKeepsMostRecentThirtyTurns() throws {
        let root = try makeTempDir("turnlog-prune")
        defer { try? FileManager.default.removeItem(at: root) }
        let log = TurnLog(environment: ["GEMINI_TASK_ACP_LOG_DIR": root.path])
        for index in 0..<35 {
            log.begin(sessionId: "sess-\(index)", chatUUID: "c_\(index)", prompt: "p\(index)")
            log.event("obs answerLen=\(index)")
            Thread.sleep(forTimeInterval: 0.002)
        }
        let turnsDir = root.appendingPathComponent("turns")
        let files = try FileManager.default.contentsOfDirectory(atPath: turnsDir.path)
            .filter { $0.hasSuffix(".log") }
            .sorted()
        XCTAssertEqual(files.count, 30, "turns/ must keep at most 30 archives, got \(files.count)")
        let lastTurn = try String(contentsOfFile: log.path, encoding: .utf8)
        XCTAssertTrue(lastTurn.contains("sessionId=sess-34"), lastTurn)
        XCTAssertFalse(lastTurn.contains("sessionId=sess-0 "), lastTurn)
    }

    func testZeroPlaintextInvariant() throws {
        let root = try makeTempDir("turnlog-redact")
        defer { try? FileManager.default.removeItem(at: root) }
        let prompt = "PROMPT_SENTINEL_7c1e_do_not_log"
        let answer = "ANSWER_SENTINEL_7c1e_do_not_log"
        let thought = "THOUGHT_SENTINEL_7c1e_do_not_log"
        let result = try runLoggedTurn(
            root: root,
            prompt: prompt,
            driver: SentinelTurnDriver(answer: answer, thought: thought)
        )
        XCTAssertTrue(result.finished, "sentinel turn should finish")
        XCTAssertEqual(result.emitted, answer)
        let combined = result.archive
        XCTAssertFalse(combined.contains(prompt), combined)
        XCTAssertFalse(combined.contains(answer), combined)
        XCTAssertFalse(combined.contains(thought), combined)
        XCTAssertTrue(combined.contains("promptLen=\(prompt.count)"), combined)
        XCTAssertTrue(combined.contains("answerLen=\(answer.count)"), combined)
        XCTAssertTrue(combined.contains("thLen=\(thought.count)"), combined)
    }

    func testTurnExecutorEmitsStructuredEvents() throws {
        let root = try makeTempDir("turnlog-exec")
        defer { try? FileManager.default.removeItem(at: root) }
        let answer = "structured-answer-body-for-counts"
        let thought = "structured thought step"
        let result = try runLoggedTurn(
            root: root,
            prompt: "hello-structured",
            driver: SentinelTurnDriver(answer: answer, thought: thought)
        )
        XCTAssertTrue(result.finished, "structured turn should finish")
        let log = result.archive
        XCTAssertTrue(log.contains(" begin "), log)
        XCTAssertTrue(log.contains(" obs "), log)
        XCTAssertTrue(log.contains(" emit_answer "), log)
        XCTAssertTrue(log.contains(" diff_event "), log)
        XCTAssertTrue(log.contains(" confirm_read "), log)
        XCTAssertTrue(log.contains(" end "), log)
        XCTAssertTrue(log.contains("emittedLen=\(answer.count)"), log)
        XCTAssertTrue(log.contains("authLen=\(answer.count)"), log)
        XCTAssertTrue(result.lastTurn.contains(" end "), result.lastTurn)
        XCTAssertFalse(result.lastTurn.isEmpty)
        XCTAssertFalse(log.contains(answer), log)
        XCTAssertFalse(log.contains(thought), log)
        XCTAssertFalse(result.lastTurn.contains(answer), result.lastTurn)
        XCTAssertFalse(result.lastTurn.contains(thought), result.lastTurn)
    }

    private struct LoggedTurnResult {
        var finished: Bool
        var emitted: String
        var lastTurn: String
        var archive: String
    }

    private func runLoggedTurn(root: URL, prompt: String, driver: AgentDriver) throws -> LoggedTurnResult {
        let cwd = root.appendingPathComponent("home/scratch/turnlog")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        var result = LoggedTurnResult(finished: false, emitted: "", lastTurn: "", archive: "")
        withEnvironment([
            "T3CODE_HOME": root.appendingPathComponent("home").path,
            "GEMINI_TASK_ACP_LOG_DIR": root.path,
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
            "GEMINI_TASK_ACP_TURN_TIMEOUT": "5",
        ]) {
            let transport = RecordingTransport()
            let server = AcpSessionServer(
                driver: driver,
                sessions: SessionStore(directory: root.appendingPathComponent("state"), environment: [:]),
                mock: false,
                transport: transport
            )
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
            server.handle([
                "jsonrpc": "2.0",
                "id": 2,
                "method": "session/new",
                "params": ["cwd": cwd.path, "mcpServers": []],
            ])
            let sessionId = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
            server.handle([
                "jsonrpc": "2.0",
                "id": 3,
                "method": "session/prompt",
                "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": prompt]]],
            ])
            let finished = transport.waitForResponse(id: 3, timeout: 5)
            result.finished = finished != nil && finished?["error"] == nil
            result.emitted = transport.recordedMessageText()
            result.lastTurn = (try? String(contentsOfFile: root.appendingPathComponent("last-turn.log").path, encoding: .utf8)) ?? ""
            let turnsDir = root.appendingPathComponent("turns")
            let archives = ((try? FileManager.default.contentsOfDirectory(atPath: turnsDir.path)) ?? [])
                .filter { $0.hasSuffix(".log") }
                .sorted()
            if let name = archives.last {
                result.archive = (try? String(contentsOfFile: turnsDir.appendingPathComponent(name).path, encoding: .utf8)) ?? ""
            }
        }
        return result
    }

    private func makeTempDir(_ name: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}

/// Streams a thought, then a held answer tail, then settles. Bodies are sentinels for redaction checks.
private final class SentinelTurnDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.04
    let fastPollInterval: TimeInterval = 0.04
    private let lock = NSLock()
    private var startedAt = Date()
    private let answer: String
    private let thought: String

    init(answer: String, thought: String) {
        self.answer = answer
        self.thought = thought
    }

    func health() -> EnvironmentReport { EnvironmentReport() }
    func currentModelName() -> String? { "Neon" }
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        _ = mountDir
        _ = model
        _ = prompt
        lock.lock()
        startedAt = Date()
        lock.unlock()
        return existingChatUUID.isEmpty ? "c_turnlog" : existingChatUUID
    }
    func observation(chatUUID: String) -> TurnObservation {
        _ = chatUUID
        lock.lock()
        let elapsed = Date().timeIntervalSince(startedAt)
        lock.unlock()
        if elapsed < 0.08 {
            return TurnObservation(
                thoughtText: thought,
                markdown: "",
                hasCopyResponse: false,
                stopVisible: true,
                byteSize: 1,
                replyFromDB: true,
                dbCompletion: .streaming
            )
        }
        if elapsed < 0.20 {
            return TurnObservation(
                thoughtText: thought,
                markdown: answer,
                hasCopyResponse: false,
                stopVisible: true,
                byteSize: 8,
                replyFromDB: true,
                dbCompletion: .streaming
            )
        }
        return TurnObservation(
            thoughtText: thought,
            markdown: answer,
            hasCopyResponse: false,
            stopVisible: false,
            byteSize: 8,
            replyFromDB: true,
            dbCompletion: .complete
        )
    }
    func resolveToolCard(allow: Bool) -> Bool {
        _ = allow
        return true
    }
    func stopConversation(chatUUID: String) -> Bool {
        _ = chatUUID
        return true
    }
    func renameConversation(chatUUID: String, title: String) -> Bool {
        _ = chatUUID
        _ = title
        return true
    }
    func renameFailure() -> String { "" }
}
