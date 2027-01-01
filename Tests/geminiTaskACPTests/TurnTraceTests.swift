import Darwin
import Foundation

final class TurnTraceTests {
    private static func validTurnBeginJSONLine(turnId: String) -> String {
        let payload: [String: Any] = [
            "v": 1,
            "type": "turn_begin",
            "ts": "2020-01-01T00:00:00.000Z",
            "elapsedMs": 0,
            "turnId": turnId,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: data, encoding: .utf8) else {
            return ""
        }
        return text + "\n"
    }
    func runAll() throws {
        try testDefaultOffCreatesZeroFiles()
        try testToggleFileActivationAndDynamicDeactivation()
        try testEnvVarActivation()
        try testPermissionsAndArchivePruning()
        try testSymlinkRefusalOnLastTrace()
        try testObservationDedupAndChangeKinds()
        try testTurnExecutorWritesHoldbackReflowAndExactClientAnswer()
        try testGoldenTraceThoughtOrderDriftAndMessageIds()
        try test2045ThoughtOrderDriftStaysFalseWhenF31StaysOutOfThoughts()
        try testNormalizedDBParagraphsKeepExactClientAnswer()
        try testF31StatusStaysOutOfThoughtTraceAndExactAnswer()
        try testDistinctMessageIdsJoinClientThoughtsAndStatus()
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
        )
        tracer.recordObservation(TurnObservation(markdown: "secret-answer", stopVisible: true, byteSize: 4), obsSeq: 1)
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
        )
        tracer.recordObservation(TurnObservation(markdown: "should-not-write", stopVisible: false, byteSize: 1), obsSeq: 1)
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
        chmod(traces.path, 0o755)
        for index in 0..<22 {
            let name = String(format: "20200101-000000-%03d-%08x.jsonl", index, index + 0x1000)
            let line = Self.validTurnBeginJSONLine(turnId: String(format: "%08x", index + 0x1000))
            try line.write(to: traces.appendingPathComponent(name), atomically: true, encoding: .utf8)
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
            turnId: "abcd1234",
        )
        tracer.recordTurnEnd(stopReason: "end_turn", because: "settled", sample: nil)
        let lastTrace = root.appendingPathComponent("last-trace.jsonl").path
        XCTAssertEqual(posixPermissions(lastTrace), 0o600)
        let tracesFD = open(traces.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThan(tracesFD, 0)
        defer { close(tracesFD) }
        let archives = archiveNames(in: traces.path).filter { name in
            TurnTrace.isManagedArchiveFile(dirFD: tracesFD, name: name)
        }
        XCTAssertEqual(archives.count, 20, "archive pruning must keep exactly 20 jsonl archives")
        XCTAssertFalse(archives.contains(String(format: "20200101-000000-%03d-%08x.jsonl", 0, 0x1000)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: traces.appendingPathComponent("notes.txt").path))
        if let newest = archives.last {
            XCTAssertEqual(posixPermissions(traces.appendingPathComponent(newest).path), 0o600)
        } else {
            XCTAssertTrue(false, "expected a current archive")
        }
        XCTAssertEqual(posixPermissions(traces.path), 0o755, "pre-existing traces dir must keep its mode")
        let freshRoot = try makeTempDir("trace-fresh-perm")
        defer { try? FileManager.default.removeItem(at: freshRoot) }
        let freshTracer = TurnTrace(
            logDir: freshRoot.path,
            env: ["GEMINI_TASK_ACP_TRACE_CONTENT": "true"]
        )
        freshTracer.begin(
            sessionId: "sess-fresh",
            chatUUID: "c_fresh",
            prompt: "fresh",
            turnId: "fresh01",
        )
        freshTracer.recordTurnEnd(stopReason: "end_turn", because: "settled", sample: nil)
        XCTAssertEqual(posixPermissions(freshRoot.appendingPathComponent("traces").path), 0o700)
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
        )
        tracer.recordTurnEnd(stopReason: "end_turn", because: "settled", sample: nil)
        let victimText = try String(contentsOf: victim, encoding: .utf8)
        XCTAssertEqual(victimText, "DO_NOT_OVERWRITE", "O_NOFOLLOW must refuse to write through last-trace.jsonl")
        XCTAssertTrue(FileManager.default.fileExists(atPath: lastTrace.path))
        var lst = stat()
        XCTAssertEqual(lstat(lastTrace.path, &lst), 0)
        XCTAssertEqual(lst.st_mode & S_IFMT, S_IFLNK)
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
        )
        let first = TurnObservation(thoughtText: "think", markdown: "hel", stopVisible: true, byteSize: 3)
        tracer.recordObservation(first, obsSeq: 1)
        tracer.recordObservation(first, obsSeq: 2)
        tracer.recordObservation(TurnObservation(thoughtText: "think", markdown: "hello", stopVisible: true, byteSize: 5), obsSeq: 3)
        tracer.recordObservation(TurnObservation(thoughtText: "think", markdown: "help!", stopVisible: true, byteSize: 5), obsSeq: 4)
        tracer.recordObservation(TurnObservation(thoughtText: "think", markdown: "help", stopVisible: true, byteSize: 4), obsSeq: 5)
        tracer.recordObservation(TurnObservation(thoughtText: "think", markdown: "", stopVisible: false, byteSize: 4), obsSeq: 6)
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
        let firstAnswer = "stable completed line\nunfinished tail"
        let rewritten = "stable completed line\nrewritten unfinished tail"
        var finished = false
        var emitted = ""
        var lastTurnLog = ""
        withEnvironment([
            "T3CODE_HOME": root.appendingPathComponent("home").path,
            "GEMINI_TASK_ACP_LOG_DIR": root.path,
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
            "GEMINI_TASK_ACP_TURN_TIMEOUT": "6",
            "GEMINI_TASK_ACP_TRACE_CONTENT": "1",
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
        XCTAssertTrue(types.contains("engine_event"), "\(types)")
        XCTAssertTrue(types.contains("presenter_decision"), "\(types)")
        XCTAssertTrue(types.contains("acp_send"), "\(types)")
        XCTAssertTrue(types.contains("turn_end"), "\(types)")
        XCTAssertEqual(events.first?["obsSeq"] as? Int, 0)
        XCTAssertEqual(events.first?["clientAdapter"] as? String, "t3")
        XCTAssertEqual(events.first?["traceTrigger"] as? String, "env")
        let holdbacks = events.filter {
            ($0["type"] as? String) == "diff_decision" && ($0["kind"] as? String) == "holdback"
        }
        XCTAssertFalse(holdbacks.isEmpty, "expected a holdback decision")
        let heldTail = holdbacks.first?["heldTail"] as? String ?? ""
        XCTAssertFalse(heldTail.isEmpty, "holdback must record the exact heldTail")
        XCTAssertTrue(firstAnswer.hasSuffix(heldTail) || rewritten.hasSuffix(heldTail), heldTail)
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
        XCTAssertTrue(
            thoughtSends.allSatisfy { ($0["messageId"] as? String)?.isEmpty == false },
            "thought acp_send events must include messageId"
        )
    }

    func testGoldenTraceThoughtOrderDriftAndMessageIds() throws {
        XCTAssertFalse(TurnTrace.detectThoughtOrderDrift(thoughts: ["B"], seen: []))
        XCTAssertFalse(TurnTrace.detectThoughtOrderDrift(thoughts: ["A", "B"], seen: ["A"]))
        XCTAssertTrue(TurnTrace.detectThoughtOrderDrift(thoughts: ["A", "B"], seen: ["B"]))

        let line1 = "Generating one hundred random numbers"
        let line2 = "Drafting 100 random numbers for your request"
        let line3 = "Generated a sequence of one hundred unique random numbers."
        let frames = [
            [line1],
            [line2, line1],
            [line2, line1, line3],
        ]
        let root = try makeTempDir("trace-golden")
        defer { try? FileManager.default.removeItem(at: root) }
        let tracer = TurnTrace(
            logDir: root.path,
            env: ["GEMINI_TASK_ACP_TRACE_CONTENT": "1"]
        )
        tracer.begin(
            sessionId: "sess-golden",
            chatUUID: "c_golden",
            prompt: "generate 100 random numbers",
            turnId: "0b38f3c2",
        )
        var stream = ThoughtStream(idPrefix: "thought-0b38f3c2", dedupAcrossTurn: true)
        var emittedChunks: [ThoughtChunk] = []
        for (index, thoughts) in frames.enumerated() {
            tracer.recordObservation(TurnObservation(
                thoughtText: thoughts.joined(separator: "\n"),
                markdown: "",
                stopVisible: true,
                byteSize: index + 1,
                replyFromDB: true,
                thoughts: thoughts,
                thoughtField21Count: thoughts.count
            ), obsSeq: index + 1)
            let chunks = stream.pushChunks(thoughts.joined(separator: "\n"))
            emittedChunks.append(contentsOf: chunks)
            for chunk in chunks {
                tracer.recordAcpSend(kind: "agent_thought_chunk", text: chunk.text, messageId: chunk.messageId, obsSeq: index + 1)
            }
        }
        tracer.recordTurnEnd(
            stopReason: "end_turn",
            because: "settled",
            sample: TurnObservation(
                thoughtText: frames[2].joined(separator: "\n"),
                markdown: "done",
                stopVisible: false,
                byteSize: 4,
                replyFromDB: true,
                thoughts: frames[2],
                thoughtField21Count: 3
            )
        )

        XCTAssertEqual(emittedChunks.count, 3)
        XCTAssertEqual(emittedChunks[0].text, line1)
        XCTAssertEqual(emittedChunks[1].text, "\n\n" + line2)
        XCTAssertEqual(emittedChunks[2].text, "\n\n" + line3)

        let events = try readJSONL(root.appendingPathComponent("last-trace.jsonl").path)
        let observations = events.filter { $0["type"] as? String == "observation_change" }
        XCTAssertEqual(observations.count, 3)
        XCTAssertEqual(observations[0]["thoughtField21Count"] as? Int, 1)
        XCTAssertEqual(observations[1]["thoughtField21Count"] as? Int, 2)
        XCTAssertEqual(observations[2]["thoughtField21Count"] as? Int, 3)
        XCTAssertEqual(observations[1]["thoughts"] as? [String], [line2, line1])

        let sends = events.filter { ($0["type"] as? String) == "acp_send" }
        XCTAssertEqual(sends.count, 3)
        XCTAssertEqual(sends[0]["text"] as? String, line1)
        XCTAssertEqual(sends[1]["text"] as? String, "\n\n" + line2)
        XCTAssertEqual(sends[2]["text"] as? String, "\n\n" + line3)
        XCTAssertEqual(sends[0]["messageId"] as? String, "thought-0b38f3c2")
        XCTAssertEqual(sends[1]["messageId"] as? String, "thought-0b38f3c2")
        XCTAssertEqual(sends[2]["messageId"] as? String, "thought-0b38f3c2")

        let end = events.last { $0["type"] as? String == "turn_end" }
        let clientThoughts = end?["finalClientThoughts"] as? String ?? ""
        XCTAssertEqual(clientThoughts, line1 + "\n\n" + line2 + "\n\n" + line3)
        XCTAssertFalse(clientThoughts.contains(line1 + line2), "adjacent thoughts must not glue together")
        XCTAssertEqual(clientThoughts.components(separatedBy: line1).count - 1, 1)
        XCTAssertEqual(clientThoughts.components(separatedBy: line2).count - 1, 1)
        XCTAssertEqual(clientThoughts.components(separatedBy: line3).count - 1, 1)
        let drift = end?["thoughtOrderDrift"] as? Bool ?? ((end?["thoughtOrderDrift"] as? NSNumber)?.boolValue ?? false)
        XCTAssertTrue(drift, "prepended thought line must set thoughtOrderDrift")
    }

    func test2045ThoughtOrderDriftStaysFalseWhenF31StaysOutOfThoughts() throws {
        let stating = "Stating the required model identity"
        let drafting = "Drafting the identity reply"
        let frames: [[String]] = [
            [],
            [stating],
            [stating, drafting],
            [stating, drafting],
            [stating, drafting],
        ]
        let root = try makeTempDir("trace-2045")
        defer { try? FileManager.default.removeItem(at: root) }
        let tracer = TurnTrace(
            logDir: root.path,
            env: ["GEMINI_TASK_ACP_TRACE_CONTENT": "1"]
        )
        tracer.begin(
            sessionId: "sess-2045",
            chatUUID: "c_2045",
            prompt: "who are you",
            turnId: "187083df",
        )
        var stream = ThoughtStream(idPrefix: "thought-t1-187083df", dedupAcrossTurn: true)
        var emittedChunks: [ThoughtChunk] = []
        for (index, thoughts) in frames.enumerated() {
            let answer = index >= 3 ? "I am Gemini." : ""
            tracer.recordObservation(TurnObservation(
                thoughtText: thoughts.joined(separator: "\n"),
                markdown: answer,
                stopVisible: index < 3,
                byteSize: index + 1,
                replyFromDB: true,
                thoughts: thoughts,
                thoughtField21Count: thoughts.count
            ), obsSeq: index + 1)
            if index < 3 {
                let chunks = stream.pushChunks(thoughts.joined(separator: "\n"))
                emittedChunks.append(contentsOf: chunks)
                for chunk in chunks {
                    tracer.recordAcpSend(kind: "agent_thought_chunk", text: chunk.text, messageId: chunk.messageId, obsSeq: index + 1)
                }
            }
            if index == 3 {
                tracer.recordAcpSend(kind: "agent_message_chunk", text: answer, messageId: "msg-t1-187083df", obsSeq: index + 1)
            }
        }
        tracer.recordTurnEnd(
            stopReason: "end_turn",
            because: "db-complete",
            sample: TurnObservation(
                thoughtText: "\(stating)\n\(drafting)",
                markdown: "I am Gemini.",
                stopVisible: false,
                byteSize: 5,
                replyFromDB: true,
                thoughts: [stating, drafting],
                thoughtField21Count: 2
            )
        )

        XCTAssertEqual(emittedChunks.count, 2)
        XCTAssertEqual(emittedChunks[0], ThoughtChunk(messageId: "thought-t1-187083df", text: stating))
        XCTAssertEqual(emittedChunks[1], ThoughtChunk(messageId: "thought-t1-187083df", text: "\n\n" + drafting))

        let events = try readJSONL(root.appendingPathComponent("last-trace.jsonl").path)
        let observations = events.filter { $0["type"] as? String == "observation_change" }
        XCTAssertEqual(observations[0]["thoughts"] as? [String], [])
        XCTAssertEqual(observations[1]["thoughts"] as? [String], [stating])
        XCTAssertEqual(observations[2]["thoughts"] as? [String], [stating, drafting])
        let sends = events.filter { ($0["type"] as? String) == "acp_send" }
        let thoughtSends = sends.filter { ($0["kind"] as? String) == "agent_thought_chunk" }
        XCTAssertEqual(thoughtSends.count, 2)
        XCTAssertEqual(Set(thoughtSends.compactMap { $0["messageId"] as? String }), ["thought-t1-187083df"])
        let answerIndex = sends.firstIndex { ($0["kind"] as? String) == "agent_message_chunk" } ?? -1
        XCTAssertTrue(answerIndex >= 0)
        let postAnswerThoughts = sends.suffix(from: answerIndex).filter { ($0["kind"] as? String) == "agent_thought_chunk" }
        XCTAssertTrue(postAnswerThoughts.isEmpty, "late thoughts must not emit after the answer")
        let end = events.last { $0["type"] as? String == "turn_end" }
        let drift = end?["thoughtOrderDrift"] as? Bool ?? ((end?["thoughtOrderDrift"] as? NSNumber)?.boolValue ?? false)
        XCTAssertFalse(drift, "f21-only thoughts must not report thoughtOrderDrift")
    }

    func testNormalizedDBParagraphsKeepExactClientAnswer() throws {
        let raw = "第一段**加粗**。\n第二段继续说明。\n第三段收束全文。\n"
        let normalized = MarkdownParagraphNormalizer.normalize(raw)
        XCTAssertEqual(normalized, "第一段**加粗**。\n\n第二段继续说明。\n\n第三段收束全文。\n")

        let root = try makeTempDir("trace-paragraphs")
        defer { try? FileManager.default.removeItem(at: root) }
        let cwd = root.appendingPathComponent("home/scratch/paragraphs")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        var finished = false
        var emitted = ""
        withEnvironment([
            "T3CODE_HOME": root.appendingPathComponent("home").path,
            "GEMINI_TASK_ACP_LOG_DIR": root.path,
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
            "GEMINI_TASK_ACP_TURN_TIMEOUT": "6",
            "GEMINI_TASK_ACP_TRACE_CONTENT": "1",
        ]) {
            let transport = RecordingTransport()
            let server = AcpSessionServer(
                driver: NormalizedParagraphDriver(markdown: normalized),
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
                "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "paragraphs"]]],
            ])
            let response = transport.waitForResponse(id: 3, timeout: 6)
            finished = response != nil && response?["error"] == nil
            emitted = transport.recordedMessageText()
        }
        XCTAssertTrue(finished, "normalized paragraph turn should finish")
        XCTAssertEqual(emitted, normalized)
        let events = try readJSONL(root.appendingPathComponent("last-trace.jsonl").path)
        let end = events.last { $0["type"] as? String == "turn_end" }
        XCTAssertEqual(end?["finalDbAnswer"] as? String, normalized)
        XCTAssertEqual(end?["finalClientAnswer"] as? String, normalized)
        let exact = end?["answerExactMatch"] as? Bool ?? ((end?["answerExactMatch"] as? NSNumber)?.boolValue ?? false)
        XCTAssertTrue(exact, "normalized DB paragraphs must keep answerExactMatch")
        XCTAssertEqual(end?["reflowCount"] as? Int ?? (end?["reflowCount"] as? NSNumber)?.intValue ?? -1, 0)
        XCTAssertEqual(end?["statusChunkCount"] as? Int ?? (end?["statusChunkCount"] as? NSNumber)?.intValue ?? -1, 0)
        XCTAssertTrue(end?["finalRemyStatusLines"] != nil)
        XCTAssertTrue(end?["finalClientStatus"] != nil)
        XCTAssertTrue(end?["presenterDropCount"] != nil)
    }

    func testF31StatusStaysOutOfThoughtTraceAndExactAnswer() throws {
        let root = try makeTempDir("trace-f31")
        defer { try? FileManager.default.removeItem(at: root) }
        let tracer = TurnTrace(
            logDir: root.path,
            env: ["GEMINI_TASK_ACP_TRACE_CONTENT": "1"]
        )
        tracer.begin(
            sessionId: "sess-f31",
            chatUUID: "c_f31",
            prompt: "status",
            turnId: "f31turn1",
            clientAdapter: "t3"
        )
        tracer.recordObservation(TurnObservation(
            thoughtText: "Stating the required model identity",
            markdown: "",
            stopVisible: true,
            byteSize: 1,
            replyFromDB: true,
            thoughts: ["Stating the required model identity"],
            thoughtField21Count: 1,
            remyStatusLines: ["Confirming identity as a Gemini model"],
            goalStatus: .running
        ), obsSeq: 1)
        tracer.recordAcpSend(
            kind: "agent_thought_chunk",
            text: "Stating the required model identity",
            messageId: "thought-t1-f31turn1",
            source: "f21"
        )
        tracer.recordPresenterDecision(
            PresenterDecision(
                action: .drop,
                stream: .status,
                source: .f31,
                reason: "suppressed_f31_status",
                messageId: "thought-t1-f31turn1",
                text: "Confirming identity as a Gemini model",
                textLen: 37,
                cumulativeLen: 0,
                reflowed: false,
                obsSeq: 1
            ),
            client: "t3"
        )
        tracer.recordEngineEvent(event: "phase_change", obsSeq: 1, fromPhase: "pending", toPhase: "thinking", reason: "thoughts")
        tracer.recordAcpSend(kind: "agent_message_chunk", text: "I am Gemini.", messageId: "msg-t1-f31turn1")
        tracer.recordTurnEnd(
            stopReason: "end_turn",
            because: "db-complete",
            sample: TurnObservation(
                thoughtText: "Stating the required model identity",
                markdown: "I am Gemini.",
                stopVisible: false,
                byteSize: 2,
                replyFromDB: true,
                thoughts: ["Stating the required model identity"],
                thoughtField21Count: 1,
                remyStatusLines: ["Confirming identity as a Gemini model"],
                goalStatus: .done,
                remyTaskComplete: true
            )
        )
        let events = try readJSONL(root.appendingPathComponent("last-trace.jsonl").path)
        let observations = events.filter { $0["type"] as? String == "observation_change" }
        XCTAssertEqual(observations.first?["thoughts"] as? [String], ["Stating the required model identity"])
        XCTAssertEqual(observations.first?["remyStatusLines"] as? [String], ["Confirming identity as a Gemini model"])
        XCTAssertEqual(observations.first?["goalStatus"] as? String, "running")
        XCTAssertTrue(events.contains { $0["type"] as? String == "engine_event" })
        XCTAssertTrue(events.contains { $0["type"] as? String == "presenter_decision" })
        let end = events.last { $0["type"] as? String == "turn_end" }
        XCTAssertEqual(end?["finalClientThoughts"] as? String, "Stating the required model identity")
        XCTAssertEqual(end?["finalClientStatus"] as? String, "")
        XCTAssertEqual(end?["statusChunkCount"] as? Int ?? (end?["statusChunkCount"] as? NSNumber)?.intValue ?? -1, 0)
        XCTAssertEqual(end?["thoughtChunkCount"] as? Int ?? (end?["thoughtChunkCount"] as? NSNumber)?.intValue ?? -1, 1)
        let drift = end?["thoughtOrderDrift"] as? Bool ?? ((end?["thoughtOrderDrift"] as? NSNumber)?.boolValue ?? false)
        XCTAssertFalse(drift)
        let exact = end?["answerExactMatch"] as? Bool ?? ((end?["answerExactMatch"] as? NSNumber)?.boolValue ?? false)
        XCTAssertTrue(exact)
        XCTAssertEqual(end?["answerExactMatch"] as? Bool ?? exact, (end?["finalDbAnswer"] as? String) == (end?["finalClientAnswer"] as? String))
    }

    func testDistinctMessageIdsJoinClientThoughtsAndStatus() throws {
        XCTAssertEqual(
            TurnTrace.appendClientChunk(existing: "Step one", text: " more", messageId: "thought-t1-a-1", previousMessageId: "thought-t1-a-1"),
            "Step one more"
        )
        XCTAssertEqual(
            TurnTrace.appendClientChunk(existing: "Step one more", text: "Step two", messageId: "thought-t1-a-2", previousMessageId: "thought-t1-a-1"),
            "Step one more\n\nStep two"
        )

        let root = try makeTempDir("trace-msgid")
        defer { try? FileManager.default.removeItem(at: root) }
        let tracer = TurnTrace(
            logDir: root.path,
            env: ["GEMINI_TASK_ACP_TRACE_CONTENT": "1"]
        )
        tracer.begin(
            sessionId: "sess-msgid",
            chatUUID: "c_msgid",
            prompt: "steps",
            turnId: "msgid001",
            clientAdapter: "t3"
        )
        tracer.recordAcpSend(kind: "agent_thought_chunk", text: "Planning the work", messageId: "thought-t1-msgid001-1", source: "f21")
        tracer.recordAcpSend(kind: "agent_thought_chunk", text: " more", messageId: "thought-t1-msgid001-1", source: "f21")
        tracer.recordAcpSend(kind: "agent_thought_chunk", text: "Checking files", messageId: "thought-t1-msgid001-2", source: "f21")
        tracer.recordTurnEnd(stopReason: "end_turn", because: "db-complete", sample: nil)
        let events = try readJSONL(root.appendingPathComponent("last-trace.jsonl").path)
        let end = events.last { $0["type"] as? String == "turn_end" }
        XCTAssertEqual(end?["finalClientThoughts"] as? String, "Planning the work more\n\nChecking files")
        XCTAssertEqual(end?["finalClientStatus"] as? String, "")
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

/// Serves already-normalized DB markdown, matching `DBReplySnapshot.markdown`.
private final class NormalizedParagraphDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.04
    let fastPollInterval: TimeInterval = 0.04
    private let lock = NSLock()
    private var startedAt = Date()
    private let markdown: String

    init(markdown: String) {
        self.markdown = markdown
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
        return existingChatUUID.isEmpty ? "c_paragraphs" : existingChatUUID
    }
    func observation(chatUUID: String) -> TurnObservation {
        _ = chatUUID
        lock.lock()
        let elapsed = Date().timeIntervalSince(startedAt)
        lock.unlock()
        if elapsed < 0.08 {
            return TurnObservation(
                markdown: "",
                stopVisible: true,
                byteSize: 1,
                replyFromDB: true,
                dbCompletion: .streaming
            )
        }
        let streaming = elapsed < 0.28
        let partial: String
        if streaming {
            let firstBreak = markdown.range(of: "\n\n")?.lowerBound ?? markdown.endIndex
            partial = String(markdown[..<firstBreak])
        } else {
            partial = markdown
        }
        return TurnObservation(
            markdown: partial,
            stopVisible: streaming,
            byteSize: partial.count,
            replyFromDB: true,
            dbCompletion: streaming ? .streaming : .complete
        )
    }
    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
        _ = chatUUID
        _ = expected
        _ = allow
        return .success    }
    func stopConversation(chatUUID: String) -> Bool {
        _ = chatUUID
        return true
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
                stopVisible: true,
                byteSize: 1,
                replyFromDB: true,
                dbCompletion: .streaming
            )
        }
        if elapsed < 0.28 {
            return TurnObservation(
                thoughtText: "planning the rewrite",
                markdown: firstAnswer,
                stopVisible: true,
                byteSize: firstAnswer.count,
                replyFromDB: true,
                dbCompletion: .streaming
            )
        }
        if elapsed < 0.55 {
            return TurnObservation(
                thoughtText: "planning the rewrite",
                markdown: rewritten,
                stopVisible: true,
                byteSize: rewritten.count,
                replyFromDB: true,
                dbCompletion: .streaming
            )
        }
        return TurnObservation(
            thoughtText: "planning the rewrite",
            markdown: rewritten,
            stopVisible: false,
            byteSize: rewritten.count,
            replyFromDB: true,
            dbCompletion: .complete
        )
    }
    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
        _ = chatUUID
        _ = expected
        _ = allow
        return .success    }
    func stopConversation(chatUUID: String) -> Bool {
        _ = chatUUID
        return true
    }
}
