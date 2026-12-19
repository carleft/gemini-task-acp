import Foundation

final class TurnPipelineTests {
    func runAll() throws {
        testNormalStreamingPhases()
        testMultipleThoughtStatusChunksSingleObsSeq()
        testLateThoughtAfterAnswerT3VsGeneric()
        testLineBufferingGlitchHoldReflowAndNormalizedMarkdown()
        testConsentInterruptFlushesTailThenResumes()
        testUserStopAndEmptyReplyWait()
        testF31StatusTransitionsStayOutOfF21Thoughts()
    }

    func testNormalStreamingPhases() {
        let engine = TurnEngine(thoughtPrefix: "thought-t1-pipe", dbSettle: 0, dbCompleteSettle: 0)
        let t3 = T3CodeTurnPresenter(turnTag: "t1-pipe")
        var phases: [TurnPhase] = []
        let frames: [TurnObservation] = [
            obs(thought: "Planning", markdown: "", stop: true, completion: .streaming),
            obs(thought: "Planning", markdown: "Hello", stop: true, completion: .streaming, bytes: 5),
            obs(thought: "Planning", markdown: "Hello world", stop: false, completion: .complete, bytes: 11),
        ]
        var now: TimeInterval = 0
        var seq = 0
        var last = TurnEngineOutput(
            phase: .pending,
            events: [],
            update: StreamUpdate(delta: "", emitted: "", authoritative: "", finished: false, ignoredGlitch: false),
            readyToFinish: false,
            needsReconcile: false,
            needsConfirmRead: false,
            canFinish: false,
            because: ""
        )
        for frame in frames {
            seq += 1
            now += 1
            last = engine.process(TurnEngineInput(observation: frame, obsSeq: seq, now: now))
            phases.append(last.phase)
            _ = t3.present(last.events, obsSeq: seq)
        }
        XCTAssertEqual(phases[0], .thinking)
        XCTAssertEqual(phases[1], .streaming)
        XCTAssertTrue(phases[2] == .settling || phases[2] == .streaming)
        now += 1
        seq += 1
        let finished = engine.finish(TurnEngineInput(observation: frames[2], obsSeq: seq, now: now, commitFinal: true))
        XCTAssertFalse(finished.needsReconcile)
        XCTAssertEqual(finished.update.emitted, "Hello world")
        XCTAssertTrue(finished.canFinish || finished.readyToFinish)
    }

    func testMultipleThoughtStatusChunksSingleObsSeq() {
        let t3 = T3CodeTurnPresenter(turnTag: "multi")
        let events: [TurnEvent] = [
            .thoughtDelta(line: "Line A", isAppend: false),
            .thoughtDelta(line: "Line B", isAppend: true),
            .activityStatus(lines: ["Working", "Done"], goalStatus: .running),
        ]
        let presented = t3.present(events, obsSeq: 7)
        let emits = presented.decisions.filter { $0.action == .emit }
        let thoughtEmits = emits.filter { $0.stream == .thought && $0.source == .f21 }
        let statusEmits = emits.filter { $0.stream == .status && $0.source == .f31 }
        XCTAssertEqual(thoughtEmits.count, 2)
        XCTAssertTrue(statusEmits.count >= 1)
        XCTAssertEqual(thoughtEmits[0].cumulativeLen, thoughtEmits[0].textLen)
        XCTAssertEqual(thoughtEmits[1].cumulativeLen, thoughtEmits[0].textLen + thoughtEmits[1].textLen)
        XCTAssertEqual(statusEmits.first?.cumulativeLen, statusEmits.first?.textLen)
        XCTAssertTrue(presented.decisions.allSatisfy { $0.obsSeq == 7 })
    }

    func testLateThoughtAfterAnswerT3VsGeneric() {
        let t3Engine = TurnEngine(thoughtPrefix: "thought-t3", dbSettle: 0, dbCompleteSettle: 0)
        let genericEngine = TurnEngine(thoughtPrefix: "thought-generic", dbSettle: 0, dbCompleteSettle: 0)
        let t3 = T3CodeTurnPresenter(turnTag: "t3")
        let generic = GenericTurnPresenter(turnTag: "generic")
        let thinking = obs(thought: "Step one", markdown: "", stop: true, completion: .streaming)
        let answering = obs(thought: "Step one", markdown: "Answer body\n", stop: false, completion: .complete, bytes: 12)
        let late = obs(thought: "Step one\nLate thought", markdown: "Answer body\n", stop: false, completion: .complete, bytes: 12)

        _ = t3.present(t3Engine.process(TurnEngineInput(observation: thinking, obsSeq: 1, now: 1)).events, obsSeq: 1)
        _ = t3.present(t3Engine.process(TurnEngineInput(observation: answering, obsSeq: 2, now: 2)).events, obsSeq: 2)
        let t3Late = t3.present(t3Engine.process(TurnEngineInput(observation: late, obsSeq: 3, now: 3)).events, obsSeq: 3)
        XCTAssertTrue(t3Late.events.isEmpty || t3Late.events.allSatisfy {
            if case .thought = $0 { return false }
            return true
        })
        XCTAssertTrue(t3Late.decisions.contains { $0.action == .drop && $0.reason == "late_thought_after_answer" && $0.source == .f21 })

        _ = generic.present(genericEngine.process(TurnEngineInput(observation: thinking, obsSeq: 1, now: 1)).events, obsSeq: 1)
        _ = generic.present(genericEngine.process(TurnEngineInput(observation: answering, obsSeq: 2, now: 2)).events, obsSeq: 2)
        let genericLate = generic.present(genericEngine.process(TurnEngineInput(observation: late, obsSeq: 3, now: 3)).events, obsSeq: 3)
        let lateThoughts = genericLate.events.compactMap { event -> (String, String)? in
            if case .thought(let text, let messageId, _) = event { return (text, messageId) }
            return nil
        }
        XCTAssertFalse(lateThoughts.isEmpty, "generic presenter must emit late thoughts")
        XCTAssertEqual(lateThoughts.first?.1, "thought-generic-1")
        XCTAssertTrue(lateThoughts.contains { $0.0.contains("Late thought") })
    }

    func testLineBufferingGlitchHoldReflowAndNormalizedMarkdown() {
        let engine = TurnEngine(thoughtPrefix: "thought-diff", dbSettle: 0, dbCompleteSettle: 0)
        let first = engine.process(TurnEngineInput(
            observation: obs(markdown: "stable completed line\nunfinished tail", stop: true, completion: .streaming, bytes: 10),
            obsSeq: 1,
            now: 1
        ))
        XCTAssertEqual(first.update.emitted, "stable completed line\n")
        XCTAssertTrue(first.update.heldChars > 0)
        XCTAssertTrue(first.events.contains { if case .diffDecision = $0 { return true }; return false })

        let glitch = engine.process(TurnEngineInput(
            observation: obs(markdown: "", stop: true, completion: .streaming, bytes: 10),
            obsSeq: 2,
            now: 2
        ))
        XCTAssertTrue(glitch.update.ignoredGlitch)
        XCTAssertEqual(glitch.update.authoritative, "stable completed line\nunfinished tail")

        let rewritten = engine.process(TurnEngineInput(
            observation: obs(markdown: "stable completed line\nrewritten unfinished tail", stop: true, completion: .streaming, bytes: 12),
            obsSeq: 3,
            now: 3
        ))
        XCTAssertTrue(rewritten.update.holding || rewritten.update.heldChars > 0)

        let persisted = engine.process(TurnEngineInput(
            observation: obs(markdown: "stable completed line\nrewritten unfinished tail", stop: true, completion: .streaming, bytes: 12),
            obsSeq: 4,
            now: 4
        ))
        XCTAssertTrue(persisted.update.reflowed || persisted.update.heldChars > 0 || persisted.update.emitted.hasPrefix("stable completed line"))

        let normalized = MarkdownParagraphNormalizer.normalize("第一段**加粗**。\n第二段继续说明。\n")
        let normEngine = TurnEngine(thoughtPrefix: "thought-norm", dbSettle: 0, dbCompleteSettle: 0)
        let streaming = normEngine.process(TurnEngineInput(
            observation: obs(markdown: normalized, stop: true, completion: .streaming, bytes: normalized.count),
            obsSeq: 1,
            now: 1
        ))
        XCTAssertFalse(streaming.update.reflowed)
        let done = normEngine.finish(TurnEngineInput(
            observation: obs(markdown: normalized, stop: false, completion: .complete, bytes: normalized.count),
            obsSeq: 2,
            now: 2,
            commitFinal: true
        ))
        XCTAssertEqual(done.update.emitted, normalized)
        XCTAssertFalse(done.update.reflowed)
    }

    func testConsentInterruptFlushesTailThenResumes() {
        let engine = TurnEngine(thoughtPrefix: "thought-perm", dbSettle: 0, dbCompleteSettle: 0)
        let t3 = T3CodeTurnPresenter(turnTag: "perm")
        let streaming = obs(markdown: "partial answer\nstill typing", stop: true, completion: .streaming, bytes: 8)
        let first = engine.process(TurnEngineInput(observation: streaming, obsSeq: 1, now: 1))
        XCTAssertEqual(first.update.emitted, "partial answer\n")
        let approval = ApprovalRequest(kind: "execute", title: "Run?", target: "echo hi", identity: "execute:echo hi")
        var waiting = streaming
        waiting.approval = approval
        waiting.stopVisible = true
        let interrupted = engine.process(TurnEngineInput(
            observation: waiting,
            obsSeq: 2,
            now: 2,
            interrupt: .approval
        ))
        XCTAssertEqual(interrupted.phase, .waitingPermission)
        XCTAssertTrue(interrupted.events.contains { if case .permissionRequired = $0 { return true }; return false })
        XCTAssertEqual(interrupted.update.emitted, "partial answer\nstill typing")
        let presented = t3.present(interrupted.events, obsSeq: 2)
        XCTAssertTrue(presented.events.contains { if case .permissionRequest = $0 { return true }; return false })

        var resumed = obs(markdown: "partial answer\nstill typing\nmore", stop: true, completion: .streaming, bytes: 12)
        resumed.approval = nil
        let after = engine.process(TurnEngineInput(observation: resumed, obsSeq: 3, now: 3))
        XCTAssertTrue(after.phase == .streaming || after.phase == .settling)
        XCTAssertTrue(after.update.authoritative.contains("more") || after.update.emitted.contains("partial answer"))
    }

    func testUserStopAndEmptyReplyWait() {
        let engine = TurnEngine(thoughtPrefix: "thought-stop", dbSettle: 0, dbCompleteSettle: 0, emptyWait: 6)
        let emptyStreaming = engine.process(TurnEngineInput(
            observation: obs(markdown: "", stop: true, completion: .streaming, bytes: 1),
            obsSeq: 1,
            now: 1
        ))
        XCTAssertFalse(emptyStreaming.readyToFinish)

        let stopped = engine.process(TurnEngineInput(
            observation: {
                var sample = obs(markdown: "", stop: false, completion: .stopped, bytes: 1)
                sample.wasStopped = true
                return sample
            }(),
            obsSeq: 2,
            now: 2
        ))
        XCTAssertFalse(stopped.readyToFinish, "empty reply must wait before ending")
        let later = engine.process(TurnEngineInput(
            observation: {
                var sample = obs(markdown: "", stop: false, completion: .stopped, bytes: 1)
                sample.wasStopped = true
                return sample
            }(),
            obsSeq: 3,
            now: 9
        ))
        XCTAssertTrue(later.readyToFinish)
        XCTAssertEqual(later.because, "db-stopped-empty")
    }

    func testF31StatusTransitionsStayOutOfF21Thoughts() {
        let engine = TurnEngine(thoughtPrefix: "thought-f31", dbSettle: 0, dbCompleteSettle: 0)
        let t3 = T3CodeTurnPresenter(turnTag: "f31")
        let generic = GenericTurnPresenter(turnTag: "f31g")
        var first = obs(thought: "Stating the required model identity", markdown: "", stop: true, completion: .streaming)
        first.remyStatusLines = ["Confirming identity as a Gemini model"]
        first.goalStatus = .running
        let out1 = engine.process(TurnEngineInput(observation: first, obsSeq: 1, now: 1))
        XCTAssertTrue(out1.events.contains { if case .thoughtDelta = $0 { return true }; return false })
        XCTAssertTrue(out1.events.contains { if case .activityStatus = $0 { return true }; return false })
        XCTAssertFalse(out1.events.contains {
            if case .thoughtDelta(let line, _) = $0 {
                return line.contains("Confirming identity")
            }
            return false
        })
        let t3First = t3.present(out1.events, obsSeq: 1)
        let t3Thought = t3First.events.compactMap { event -> String? in
            if case .thought(let text, _, _) = event { return text }
            return nil
        }.joined()
        XCTAssertTrue(t3Thought.contains("Stating the required model identity"), t3Thought)
        XCTAssertTrue(t3Thought.contains("Status: Confirming identity as a Gemini model"), t3Thought)

        let dup = t3.present(engine.process(TurnEngineInput(observation: first, obsSeq: 2, now: 2)).events, obsSeq: 2)
        XCTAssertTrue(dup.decisions.contains { $0.action == .drop && ($0.reason == "duplicate_status" || $0.reason == "empty_status") } || dup.events.isEmpty)

        var answered = first
        answered.markdown = "I am Gemini.\n"
        answered.stopVisible = false
        answered.dbCompletion = .complete
        _ = t3.present(engine.process(TurnEngineInput(observation: answered, obsSeq: 3, now: 3)).events, obsSeq: 3)

        var late = answered
        late.remyStatusLines = ["Confirming identity as a Gemini model", "Provided the required model identity information."]
        late.goalStatus = .done
        late.remyTaskComplete = true
        let lateOut = engine.process(TurnEngineInput(observation: late, obsSeq: 4, now: 4))
        XCTAssertTrue(lateOut.events.contains { if case .activityStatus = $0 { return true }; return false })
        let t3Late = t3.present(lateOut.events, obsSeq: 4)
        XCTAssertTrue(t3Late.decisions.contains { $0.action == .drop && $0.reason == "late_status_after_answer" })
        XCTAssertFalse(t3Late.events.contains { if case .thought = $0 { return true }; return false })

        let genericEngine = TurnEngine(thoughtPrefix: "thought-f31g", dbSettle: 0, dbCompleteSettle: 0)
        _ = generic.present(genericEngine.process(TurnEngineInput(observation: first, obsSeq: 1, now: 1)).events, obsSeq: 1)
        _ = generic.present(genericEngine.process(TurnEngineInput(observation: answered, obsSeq: 2, now: 2)).events, obsSeq: 2)
        let genericLate = generic.present(genericEngine.process(TurnEngineInput(observation: late, obsSeq: 3, now: 3)).events, obsSeq: 3)
        let genericThoughts = genericLate.events.compactMap { event -> (String, String)? in
            if case .thought(let text, let messageId, let source) = event, source == .f31 {
                return (text, messageId)
            }
            return nil
        }
        XCTAssertFalse(genericThoughts.isEmpty, "generic presenter must emit late f31 in a new block")
        XCTAssertEqual(genericThoughts.first?.1, "thought-f31g-1")
        XCTAssertTrue(genericThoughts.contains { $0.0.contains("Status: Provided the required model identity information.") })
    }

    private func obs(
        thought: String = "",
        markdown: String,
        stop: Bool,
        completion: DBCompletionSignal,
        bytes: Int = 1
    ) -> TurnObservation {
        TurnObservation(
            thoughtText: thought,
            markdown: markdown,
            stopVisible: stop,
            byteSize: bytes,
            replyFromDB: true,
            dbCompletion: completion,
            thoughts: thought.isEmpty ? [] : thought.components(separatedBy: "\n")
        )
    }
}
