import Foundation

final class TurnTraceTests {
    func runAll() throws {
        try testDefaultOffCreatesZeroFiles()
        try testToggleFileActivationAndDynamicDeactivation()
        try testEnvVarActivation()
        try testPermissionsAndArchivePruning()
        try testSymlinkRefusalOnLastTrace()
        try testObservationDedupAndChangeKinds()
        try testTurnExecutorWritesHoldbackReflowAndExactClientAnswer()
    }

    func testDefaultOffCreatesZeroFiles() throws {
        let root = try makeTempDir("trace-off")
        defer { try? FileManager.default.removeItem(at: root) }
        let traceDir = root.appendingPathComponent("traces")
        let tracer = TurnTrace(logDir: root.path, traceDir: traceDir.path, env: [:])
        tracer.begin(
            sessionId: "sess-off",
            chatUUID: "c_off",
            prompt: "PROMPT_SHOULD_NOT_LAND",
            turnId: "abcd1234",
            replySourceMode: "auto"
        )
        tracer.recordObservation(TurnObservation(markdown: "secret-answer", stopVisible: true, byteSize: 4))
        tracer.recordTurnEnd(stopReason: "end_turn", because: "settled", sample: nil)
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        XCTAssertTrue(leftovers.isEmpty, "default OFF must create zero files, got \(leftovers)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: traceDir.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("last-trace.jsonl").path))
    }

    func testToggleFileActivationAndDynamicDeactivation() throws {
        let root = try makeTempDir("trace-toggle")
        defer { try? FileManager.default.removeItem(at: root) }
        let toggle = root.appendingPathComponent("trace-content.enabled")
        try Data().write(to: toggle)
        let tracer = TurnTrace(logDir: root.path, env: [:])
        tracer.begin(
            sessionId: "sess-file",
            chatUUID: "c_file",
            prompt: "hello toggle",
            turnId: "fileturn1",
            replySourceMode: "db"
        )
        tracer.recordTurnEnd(stopReason: "end_turn", because: "settled", sample: nil)
        let first = try readJSONL(root.appendingPathComponent("last-trace.jsonl").path)
        XCTAssertEqual(first.first?["type"] as? String, "turn_begin")
        XCTAssertEqual(first.first?["traceTrigger"] as? String, "file")
        XCTAssertEqual(first.last?["type"] as? String, "turn_end")
        try FileManager.default.removeItem(at: toggle)
        let before = try String(contentsOf: root.appendingPathComponent("last-trace.jsonl"), encoding: .utf8)
        let archivesBefore = archiveNames(in: root.appendingPathComponent("traces").path)
        tracer.begin(
            sessionId: "sess-file-2",
            chatUUID: "c_file_2",
            prompt: "second turn",
            turnId: "fileturn2",
            replySourceMode: "db"
        )
        tracer.recordObservation(TurnObservation(markdown: "should-not-write", stopVisible: false, byteSize: 1))
        tracer.recordTurnEnd(stopReason: "end_turn", because: "settled", sample: nil)
        let after = try String(contentsOf: root.appendingPathComponent("last-trace.jsonl"), encoding: .utf8)
        XCTAssertEqual(after, before, "removing the toggle must deactivate tracing on the next begin")
        XCTAssertEqual(archiveNames(in: root.appendingPathComponent("traces").path), archivesBefore)
    }

    func testEnvVarActivation() throws {
        let root = try makeTempDir("trace-env")
        defer { try? FileManager.default.removeItem(at: root) }
        let tracer = TurnTrace(
            logDir: root.path,
            env: ["GEMINI_TASK_ACP_TRACE_CONTENT": "1"]
        )
        tracer.begin(
            sessionId: "sess-env",
            chatUUID: "c_env",
            prompt: "env prompt",
            turnId: "envturn01",
            replySourceMode: "auto"
        )
        tracer.recordTurnEnd(stopReason: "end_turn", because: "settled", sample: nil)
        let events = try readJSONL(root.appendingPathComponent("last-trace.jsonl").path)
        XCTAssertEqual(events.first?["traceTrigger"] as? String, "env")
        XCTAssertEqual(events.first?["v"] as? Int, 1)
        XCTAssertEqual(TurnTrace.activationTrigger(logDir: root.path, env: ["GEMINI_TASK_ACP_TRACE_CONTENT": "YES"]), "env")
        XCTAssertEqual(TurnTrace.activationTrigger(logDir: root.path, env: ["GEMINI_TASK_ACP_TRACE_CONTENT": "on"]), "env")
        XCTAssertNil(TurnTrace.activationTrigger(logDir: root.path, env: ["GEMINI_TASK_ACP_TRACE_CONTENT": "0"]))
    }

    func testPermissionsAndArchivePruning() throws {
        let root = try makeTempDir("trace-perm")
        defer { try? FileManager.default.removeItem(at: root) }
        let traces = root.appendingPathComponent("traces")
        try FileManager.default.createDirectory(at: traces, withIntermediateDirectories: true)
        for index in 0..<22 {
            let name = String(format: "20200101-000000-%03d-old%05d.jsonl", index, index)
            try "old\n".write(to: traces.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        try "keep-me\n".write(to: traces.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        let tracer = TurnTrace(
            logDir: root.path,
            env: ["GEMINI_TASK_ACP_TRACE_CONTENT": "true"]
        )
        tracer.begin(
            sessionId: "sess-perm",
            chatUUID: "c_perm",
            prompt: "perm",
            turnId: "permturn",
            replySourceMode: "ax"
        )
        tracer.recordTurnEnd(stopReason: "end_turn", because: "settled", sample: nil)
        let lastTrace = root.appendingPathComponent("last-trace.jsonl").path
        XCTAssertEqual(posixPermissions(lastTrace), 0o600)
        let archives = archiveNames(in: traces.path)
        XCTAssertTrue(archives.count <= 20, "archive pruning must keep at most 20 jsonl files, got \(archives.count)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: traces.appendingPathComponent("notes.txt").path))
        if let newest = archives.last {
            XCTAssertEqual(posixPermissions(traces.appendingPathComponent(newest).path), 0o600)
        } else {
            XCTAssertTrue(false, "expected a current archive")
        }
        XCTAssertEqual(posixPermissions(traces.path), 0o700)
    }

    func testSymlinkRefusalOnLastTrace() throws {
        let root = try makeTempDir("trace-symlink")
        defer { try? FileManager.default.removeItem(at: root) }
        let victim = root.appendingPathComponent("victim.txt")
        try "DO_NOT_OVERWRITE".write(to: victim, atomically: true, encoding: .utf8)
        let lastTrace = root.appendingPathComponent("last-trace.jsonl")
        try FileManager.default.createSymbolicLink(at: lastTrace, withDestinationURL: victim)
        let tracer = TurnTrace(
            logDir: root.path,
            env: ["GEMINI_TASK_ACP_TRACE_CONTENT": "1"]
        )
        tracer.begin(
            sessionId: "sess-link",
            chatUUID: "c_link",
            prompt: "symlink",
            turnId: "linkturn",
            replySourceMode: "auto"
        )
        tracer.recordTurnEnd(stopReason: "end_turn", because: "settled", sample: nil)
        let victimText = try String(contentsOf: victim, encoding: .utf8)
        XCTAssertEqual(victimText, "DO_NOT_OVERWRITE", "O_NOFOLLOW must refuse to write through last-trace.jsonl")
        let archives = archiveNames(in: root.appendingPathComponent("traces").path)
        XCTAssertEqual(archives.count, 1)
        let archiveText = try String(
            contentsOf: root.appendingPathComponent("traces").appendingPathComponent(archives[0]),
            encoding: .utf8
        )
        XCTAssertTrue(archiveText.contains("\"type\":\"turn_begin\""), archiveText)
    }

    func testObservationDedupAndChangeKinds() throws {
        XCTAssertEqual(TurnTrace.changeKind(previous: nil, current: "a"), "initial")
        XCTAssertEqual(TurnTrace.changeKind(previous: "a", current: "a"), "unchanged")
        XCTAssertEqual(TurnTrace.changeKind(previous: "hel", current: "hello"), "append")
        XCTAssertEqual(TurnTrace.changeKind(previous: "hello", current: "help"), "rewrite")
        XCTAssertEqual(TurnTrace.changeKind(previous: "hello", current: "hell"), "shrink")
        XCTAssertEqual(TurnTrace.changeKind(previous: "hello", current: ""), "cleared")

        let root = try makeTempDir("trace-obs")
        defer { try? FileManager.default.removeItem(at: root) }
        let tracer = TurnTrace(
            logDir: root.path,
            env: ["GEMINI_TASK_ACP_TRACE_CONTENT": "1"]
        )
        tracer.begin(
            sessionId: "sess-obs",
            chatUUID: "c_obs",
            prompt: "obs",
            turnId: "obsturn1",
            replySourceMode: "auto"
        )
        let first = TurnObservation(thoughtText: "think", markdown: "hel", stopVisible: true, byteSize: 3)
        tracer.recordObservation(first)
        tracer.recordObservation(first)
        tracer.recordObservation(TurnObservation(thoughtText: "think", markdown: "hello", stopVisible: true, byteSize: 5))
        tracer.recordObservation(TurnObservation(thoughtText: "think", markdown: "help!", stopVisible: true, byteSize: 5))
        tracer.recordObservation(TurnObservation(thoughtText: "think", markdown: "help", stopVisible: true, byteSize: 4))
        tracer.recordObservation(TurnObservation(thoughtText: "think", markdown: "", stopVisible: false, byteSize: 4))
        tracer.recordTurnEnd(stopReason: "end_turn", because: "settled", sample: nil)
        let events = try readJSONL(root.appendingPathComponent("last-trace.jsonl").path)
        let observations = events.filter { $0["type"] as? String == "observation_change" }
        XCTAssertEqual(observations.count, 5, "unchanged polls must be skipped")
        XCTAssertEqual(observations[0]["answerChangeKind"] as? String, "initial")
        XCTAssertEqual(observations[1]["answerChangeKind"] as? String, "append")
        XCTAssertEqual(observations[2]["answerChangeKind"] as? String, "rewrite")
        XCTAssertEqual(observations[3]["answerChangeKind"] as? String, "shrink")
        XCTAssertEqual(observations[4]["answerChangeKind"] as? String, "cleared")
        XCTAssertEqual(observations[0]["seq"] as? Int, 1)
        XCTAssertEqual(observations[4]["seq"] as? Int, 5)
        XCTAssertEqual(observations[1]["answer"] as? String, "hello")
        XCTAssertEqual(observations[1]["answerLen"] as? Int, 5)
    }

    func testTurnExecutorWritesHoldbackReflowAndExactClientAnswer() throws {
        let root = try makeTempDir("trace-exec")
        defer { try? FileManager.default.removeItem(at: root) }
        let cwd = root.appendingPathComponent("home/scratch/trace")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        let firstAnswer = "abcdefghijklmnopqrstuvwxyz0123456789ABCD"
        let rewritten = "ZZZZ rewritten body that is long enough"
        var finished = false
        var emitted = ""
        var lastTurnLog = ""
        withEnvironment([
            "T3CODE_HOME": root.appendingPathComponent("home").path,
            "GEMINI_TASK_ACP_LOG_DIR": root.path,
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
            "GEMINI_TASK_ACP_TURN_TIMEOUT": "6",
            "GEMINI_TASK_ACP_TRACE_CONTENT": "1",
            "GEMINI_TASK_ACP_REPLY_SOURCE": "ax",
        ]) {
            let transport = RecordingTransport()
            let server = AcpSessionServer(
                driver: HoldbackReflowDriver(firstAnswer: firstAnswer, rewritten: rewritten),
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
                "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "trace-e2e-prompt"]]],
            ])
            let response = transport.waitForResponse(id: 3, timeout: 6)
            finished = response != nil && response?["error"] == nil
            emitted = transport.recordedMessageText()
            lastTurnLog = (try? String(contentsOfFile: root.appendingPathComponent("last-turn.log").path, encoding: .utf8)) ?? ""
        }
        XCTAssertTrue(finished, "holdback/reflow turn should finish")
        XCTAssertFalse(lastTurnLog.contains(firstAnswer), lastTurnLog)
        XCTAssertFalse(lastTurnLog.contains(rewritten), lastTurnLog)
        let events = try readJSONL(root.appendingPathComponent("last-trace.jsonl").path)
        let types = events.compactMap { $0["type"] as? String }
        XCTAssertTrue(types.contains("turn_begin"), "\(types)")
        XCTAssertTrue(types.contains("observation_change"), "\(types)")
        XCTAssertTrue(types.contains("diff_decision"), "\(types)")
        XCTAssertTrue(types.contains("acp_send"), "\(types)")
        XCTAssertTrue(types.contains("turn_end"), "\(types)")
        XCTAssertEqual(events.first?["traceTrigger"] as? String, "env")
        let holdbacks = events.filter {
            ($0["type"] as? String) == "diff_decision" && ($0["kind"] as? String) == "holdback"
        }
        XCTAssertFalse(holdbacks.isEmpty, "expected a holdback decision")
        let heldTail = holdbacks.first?["heldTail"] as? String ?? ""
        XCTAssertFalse(heldTail.isEmpty, "holdback must record the exact heldTail")
        XCTAssertTrue(firstAnswer.hasSuffix(heldTail) || rewritten.hasSuffix(heldTail), heldTail)
        let reflows = events.filter {
            ($0["type"] as? String) == "diff_decision" && ($0["kind"] as? String) == "reflow"
        }
        XCTAssertFalse(reflows.isEmpty, "expected a reflow decision")
        let sends = events.filter { ($0["type"] as? String) == "acp_send" }
        let answerChunks = sends.filter { ($0["kind"] as? String) == "agent_message_chunk" }
        let joined = answerChunks.compactMap { $0["text"] as? String }.joined()
        XCTAssertEqual(joined, emitted)
        let end = events.last { $0["type"] as? String == "turn_end" }
        XCTAssertEqual(end?["finalClientAnswer"] as? String, joined)
        XCTAssertEqual(end?["finalDbAnswer"] as? String, rewritten)
        let exact = end?["answerExactMatch"] as? Bool ?? ((end?["answerExactMatch"] as? NSNumber)?.boolValue ?? false)
        XCTAssertEqual(exact, (end?["finalDbAnswer"] as? String) == (end?["finalClientAnswer"] as? String))
        XCTAssertTrue(types.contains("acp_send"))
        let thoughtSends = sends.filter { ($0["kind"] as? String) == "agent_thought_chunk" }
        XCTAssertFalse(thoughtSends.isEmpty, "expected thought chunks in the trace")
    }

    private func makeTempDir(_ name: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func readJSONL(_ path: String) throws -> [[String: Any]] {
        let text = try String(contentsOfFile: path, encoding: .utf8)
        return text.split(separator: "\n", omittingEmptySubsequences: true).compactMap { line in
            let data = Data(line.utf8)
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
    }

    private func archiveNames(in dir: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [])
            .filter { TurnTrace.isArchiveName($0) }
            .sorted()
    }

    private func posixPermissions(_ path: String) -> Int {
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        return (attrs?[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }
}

/// Streams a long answer (tail holdback), rewrites it (candidate hold + reflow), then settles.
private final class HoldbackReflowDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.04
    let fastPollInterval: TimeInterval = 0.04
    private let lock = NSLock()
    private var startedAt = Date()
    private let firstAnswer: String
    private let rewritten: String

    init(firstAnswer: String, rewritten: String) {
        self.firstAnswer = firstAnswer
        self.rewritten = rewritten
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
        return existingChatUUID.isEmpty ? "c_trace" : existingChatUUID
    }
    func observation(chatUUID: String) -> TurnObservation {
        _ = chatUUID
        lock.lock()
        let elapsed = Date().timeIntervalSince(startedAt)
        lock.unlock()
        if elapsed < 0.08 {
            return TurnObservation(
                thoughtText: "planning the rewrite",
                markdown: "",
                hasCopyResponse: false,
                stopVisible: true,
                byteSize: 1
            )
        }
        if elapsed < 0.28 {
            return TurnObservation(
                thoughtText: "planning the rewrite",
                markdown: firstAnswer,
                hasCopyResponse: false,
                stopVisible: true,
                byteSize: firstAnswer.count
            )
        }
        if elapsed < 0.55 {
            return TurnObservation(
                thoughtText: "planning the rewrite",
                markdown: rewritten,
                hasCopyResponse: false,
                stopVisible: true,
                byteSize: rewritten.count
            )
        }
        return TurnObservation(
            thoughtText: "planning the rewrite",
            markdown: rewritten,
            hasCopyResponse: true,
            stopVisible: false,
            byteSize: rewritten.count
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
