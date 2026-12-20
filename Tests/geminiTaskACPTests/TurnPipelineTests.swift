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
        testT3DistinctThoughtAndStatusMessageIds()
        testCrossSourceDedupBetweenF21AndF31()
        testStreamingPrefixCrossSourceDedup()
        testShortF31StatusNotDroppedByF21Prefix()
        testT3DroppedStepAppendDoesNotGlueToPriorThought()
        testGenericDuplicateStatusAfterAnswerDoesNotAdvanceBlock()
        testTurnEngineFinishEmitsCompleteAndTurnEnded()
        testApprovalClickRetryCoordinatorScenarios()
        testRunTurnApprovalClickRetryScenarios()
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
        let statusDrops = presented.decisions.filter { $0.stream == .status && $0.source == .f31 }
        XCTAssertEqual(thoughtEmits.count, 2)
        XCTAssertEqual(statusDrops.count, 2)
        XCTAssertTrue(statusDrops.allSatisfy { $0.action == .drop && $0.reason == "suppressed_f31_status" })
        XCTAssertEqual(thoughtEmits[0].messageId, "thought-multi-1")
        XCTAssertEqual(thoughtEmits[1].messageId, "thought-multi-1")
        XCTAssertEqual(thoughtEmits[0].text, "Line A")
        XCTAssertEqual(thoughtEmits[1].text, "Line B")
        XCTAssertFalse(thoughtEmits[0].text.hasPrefix("\n"))
        XCTAssertFalse(presented.events.contains { event in
            if case .thought(let text, _, _, _) = event { return text.contains("Status:") }
            return false
        })
        XCTAssertEqual(thoughtEmits[0].cumulativeLen, thoughtEmits[0].textLen)
        XCTAssertEqual(thoughtEmits[1].cumulativeLen, thoughtEmits[0].textLen + thoughtEmits[1].textLen)
        XCTAssertTrue(presented.decisions.allSatisfy { $0.obsSeq == 7 })
        let thoughtEvents = presented.events.compactMap { event -> (String, String, Int)? in
            if case .thought(let text, let messageId, let source, let cumulativeLen) = event, source == .f21 {
                return (text, messageId, cumulativeLen)
            }
            return nil
        }
        XCTAssertEqual(thoughtEvents.map(\.1), ["thought-multi-1", "thought-multi-1"])
        XCTAssertEqual(thoughtEvents.last?.2, thoughtEmits[1].cumulativeLen)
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
            if case .thought(let text, let messageId, _, _) = event { return (text, messageId) }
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
            observation: obs(markdown: "CHANGED completed line\nunfinished tail", stop: true, completion: .streaming, bytes: 12),
            obsSeq: 3,
            now: 3
        ))
        XCTAssertTrue(rewritten.update.holding)
        XCTAssertEqual(rewritten.update.emitted, "stable completed line\n")

        let persisted = engine.process(TurnEngineInput(
            observation: obs(markdown: "CHANGED completed line\nunfinished tail", stop: true, completion: .streaming, bytes: 12),
            obsSeq: 4,
            now: 4
        ))
        XCTAssertTrue(persisted.update.reflowed)
        XCTAssertEqual(persisted.update.emitted, "CHANGED completed line\n")
        XCTAssertTrue(persisted.events.contains {
            if case .answerDelta(_, let reflowed, _) = $0 { return reflowed }
            return false
        })
        XCTAssertTrue(persisted.events.contains { if case .diffDecision = $0 { return true }; return false })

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
            if case .thought(let text, _, _, _) = event { return text }
            return nil
        }.joined(separator: "\n\n")
        XCTAssertTrue(t3Thought.contains("Stating the required model identity"), t3Thought)
        XCTAssertFalse(t3Thought.contains("Status:"), t3Thought)
        XCTAssertFalse(t3Thought.contains("Confirming identity as a Gemini model"), t3Thought)
        XCTAssertTrue(t3First.decisions.contains {
            $0.action == .drop && $0.reason == "suppressed_f31_status" && $0.source == .f31
        })

        let dup = t3.present(engine.process(TurnEngineInput(observation: first, obsSeq: 2, now: 2)).events, obsSeq: 2)
        XCTAssertTrue(dup.events.isEmpty)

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
        XCTAssertTrue(t3Late.decisions.contains { $0.action == .drop && $0.reason == "suppressed_f31_status" })
        XCTAssertFalse(t3Late.events.contains { if case .thought = $0 { return true }; return false })

        let genericEngine = TurnEngine(thoughtPrefix: "thought-f31g", dbSettle: 0, dbCompleteSettle: 0)
        _ = generic.present(genericEngine.process(TurnEngineInput(observation: first, obsSeq: 1, now: 1)).events, obsSeq: 1)
        _ = generic.present(genericEngine.process(TurnEngineInput(observation: answered, obsSeq: 2, now: 2)).events, obsSeq: 2)
        let genericLate = generic.present(genericEngine.process(TurnEngineInput(observation: late, obsSeq: 3, now: 3)).events, obsSeq: 3)
        XCTAssertFalse(genericLate.events.contains { if case .thought = $0 { return true }; return false })
        XCTAssertTrue(genericLate.decisions.contains {
            $0.action == .drop && $0.reason == "suppressed_f31_status" && $0.source == .f31
        })
        XCTAssertFalse(genericLate.decisions.contains { $0.text.contains("Status:") })
    }

    func testT3DistinctThoughtAndStatusMessageIds() {
        let t3 = T3CodeTurnPresenter(turnTag: "t1-steps")
        let first = t3.present([
            .thoughtDelta(line: "Planning the work", isAppend: false),
            .thoughtDelta(line: " more detail", isAppend: true),
            .thoughtDelta(line: "Checking files", isAppend: false),
            .activityStatus(lines: ["Reading sources", "Writing notes"], goalStatus: .running),
        ], obsSeq: 1)
        let thoughtIds = first.events.compactMap { event -> String? in
            if case .thought(_, let messageId, _, _) = event { return messageId }
            return nil
        }
        XCTAssertEqual(thoughtIds, [
            "thought-t1-steps-1",
            "thought-t1-steps-1",
            "thought-t1-steps-2",
        ])
        let texts = first.events.compactMap { event -> String? in
            if case .thought(let text, _, _, _) = event { return text }
            return nil
        }
        XCTAssertEqual(texts, [
            "Planning the work",
            " more detail",
            "Checking files",
        ])
        XCTAssertFalse(texts.contains { $0.hasPrefix("\n") })
        XCTAssertTrue(first.decisions.contains { $0.reason == "suppressed_f31_status" && $0.source == .f31 })

        _ = t3.present([.answerDelta(text: "Done.", reflowed: false, update: StreamUpdate(delta: "Done.", emitted: "Done.", authoritative: "Done.", finished: true, ignoredGlitch: false))], obsSeq: 2)
        let lateThought = t3.present([.thoughtDelta(line: "Late thought", isAppend: false)], obsSeq: 3)
        XCTAssertTrue(lateThought.events.isEmpty)
        XCTAssertTrue(lateThought.decisions.contains { $0.action == .drop && $0.reason == "late_thought_after_answer" && $0.source == .f21 })
        let lateStatus = t3.present([.activityStatus(lines: ["Late status"], goalStatus: .done)], obsSeq: 4)
        XCTAssertTrue(lateStatus.events.isEmpty)
        XCTAssertTrue(lateStatus.decisions.contains { $0.action == .drop && $0.reason == "suppressed_f31_status" && $0.source == .f31 })
    }

    func testCrossSourceDedupBetweenF21AndF31() {
        let t3StatusFirst = T3CodeTurnPresenter(turnTag: "cross-a")
        _ = t3StatusFirst.present([
            .activityStatus(lines: ["Confirming identity as a Gemini model"], goalStatus: .running)
        ], obsSeq: 1)
        let t3ThoughtAfterStatus = t3StatusFirst.present([
            .thoughtDelta(line: "Confirming identity as a Gemini model", isAppend: false)
        ], obsSeq: 2)
        XCTAssertEqual(t3ThoughtAfterStatus.events.count, 1)
        XCTAssertTrue(t3ThoughtAfterStatus.decisions.contains {
            $0.action == .emit && $0.stream == .thought && $0.source == .f21
        })

        let t3ThoughtFirst = T3CodeTurnPresenter(turnTag: "cross-b")
        _ = t3ThoughtFirst.present([
            .thoughtDelta(line: "Confirming identity as a Gemini model", isAppend: false)
        ], obsSeq: 1)
        let t3StatusDup = t3ThoughtFirst.present([
            .activityStatus(lines: ["Confirming identity as a Gemini model"], goalStatus: .running)
        ], obsSeq: 2)
        XCTAssertTrue(t3StatusDup.events.isEmpty)
        XCTAssertTrue(t3StatusDup.decisions.contains {
            $0.action == .drop && $0.stream == .status && $0.source == .f31 && $0.reason == "suppressed_f31_status"
        })

        let genericStatusFirst = GenericTurnPresenter(turnTag: "cross-g1")
        _ = genericStatusFirst.present([
            .activityStatus(lines: ["Confirming identity as a Gemini model"], goalStatus: .running)
        ], obsSeq: 1)
        let genericThoughtAfterStatus = genericStatusFirst.present([
            .thoughtDelta(line: "Confirming identity as a Gemini model", isAppend: false)
        ], obsSeq: 2)
        XCTAssertTrue(genericThoughtAfterStatus.decisions.contains { $0.action == .emit && $0.source == .f21 })

        let genericThoughtFirst = GenericTurnPresenter(turnTag: "cross-g2")
        _ = genericThoughtFirst.present([
            .thoughtDelta(line: "Confirming identity as a Gemini model", isAppend: false)
        ], obsSeq: 1)
        let genericStatusDup = genericThoughtFirst.present([
            .activityStatus(lines: ["Confirming identity as a Gemini model"], goalStatus: .running)
        ], obsSeq: 2)
        XCTAssertTrue(genericStatusDup.decisions.contains { $0.reason == "suppressed_f31_status" && $0.source == .f31 })
    }

    func testStreamingPrefixCrossSourceDedup() {
        let t3F31First = T3CodeTurnPresenter(turnTag: "prefix-a")
        _ = t3F31First.present([
            .activityStatus(lines: ["Checking files now"], goalStatus: .running),
        ], obsSeq: 1)
        let f21Prefix = t3F31First.present([
            .thoughtDelta(line: "Checking", isAppend: false),
            .thoughtDelta(line: " files", isAppend: true),
        ], obsSeq: 2)
        XCTAssertEqual(f21Prefix.events.count, 2)
        XCTAssertTrue(f21Prefix.decisions.contains {
            $0.action == .emit && $0.source == .f21 && $0.text == "Checking"
        })

        let t3F21First = T3CodeTurnPresenter(turnTag: "prefix-b")
        _ = t3F21First.present([
            .thoughtDelta(line: "Reading", isAppend: false),
        ], obsSeq: 1)
        let f31Full = t3F21First.present([
            .activityStatus(lines: ["Reading sources"], goalStatus: .running),
        ], obsSeq: 2)
        XCTAssertTrue(f31Full.events.isEmpty)
        XCTAssertTrue(f31Full.decisions.contains {
            $0.action == .drop && $0.source == .f31 && $0.reason == "suppressed_f31_status"
        })
    }

    func testShortF31StatusNotDroppedByF21Prefix() {
        let t3 = T3CodeTurnPresenter(turnTag: "short-f31-t3")
        _ = t3.present([
            .thoughtDelta(line: "OK, checking the database schema", isAppend: false),
        ], obsSeq: 1)
        let shortStatus = t3.present([
            .activityStatus(lines: ["OK"], goalStatus: .running),
        ], obsSeq: 2)
        XCTAssertTrue(shortStatus.events.isEmpty)
        XCTAssertTrue(shortStatus.decisions.contains {
            $0.action == .drop && $0.source == .f31 && $0.reason == "suppressed_f31_status"
        })
        XCTAssertFalse(shortStatus.decisions.contains { $0.text.contains("Status:") })

        let prefixStatus = t3.present([
            .activityStatus(lines: ["OK, c"], goalStatus: .running),
        ], obsSeq: 3)
        XCTAssertTrue(prefixStatus.events.isEmpty)
        XCTAssertTrue(prefixStatus.decisions.contains {
            $0.action == .drop && $0.source == .f31 && $0.reason == "suppressed_f31_status"
        })

        let exactStatus = t3.present([
            .activityStatus(lines: ["OK, checking the database schema"], goalStatus: .running),
        ], obsSeq: 4)
        XCTAssertTrue(exactStatus.events.isEmpty)
        XCTAssertTrue(exactStatus.decisions.contains {
            $0.action == .drop && $0.source == .f31 && $0.reason == "suppressed_f31_status"
        })

        let reverse = T3CodeTurnPresenter(turnTag: "short-f31-reverse")
        _ = reverse.present([
            .thoughtDelta(line: "Checking the database schema", isAppend: false),
        ], obsSeq: 1)
        let reversePrefix = reverse.present([
            .activityStatus(lines: ["Checking the database schema thoroughly"], goalStatus: .running),
        ], obsSeq: 2)
        XCTAssertTrue(reversePrefix.events.isEmpty)
        XCTAssertTrue(reversePrefix.decisions.contains {
            $0.action == .drop && $0.source == .f31 && $0.reason == "suppressed_f31_status"
        })

        let generic = GenericTurnPresenter(turnTag: "short-f31-generic")
        _ = generic.present([
            .thoughtDelta(line: "OK, checking the database schema", isAppend: false),
        ], obsSeq: 1)
        let genericShort = generic.present([
            .activityStatus(lines: ["OK"], goalStatus: .running),
        ], obsSeq: 2)
        XCTAssertTrue(genericShort.events.isEmpty)
        XCTAssertTrue(genericShort.decisions.contains { $0.reason == "suppressed_f31_status" })
        let genericPrefix = generic.present([
            .activityStatus(lines: ["OK, c"], goalStatus: .running),
        ], obsSeq: 3)
        XCTAssertTrue(genericPrefix.events.isEmpty)
        XCTAssertTrue(genericPrefix.decisions.contains {
            $0.action == .drop && $0.source == .f31 && $0.reason == "suppressed_f31_status"
        })
    }

    func testT3DroppedStepAppendDoesNotGlueToPriorThought() {
        let t3 = T3CodeTurnPresenter(turnTag: "glue")
        _ = t3.present([.thoughtDelta(line: "Planning", isAppend: false)], obsSeq: 1)
        _ = t3.present([.activityStatus(lines: ["Checking files"], goalStatus: .running)], obsSeq: 2)
        let next = t3.present([.thoughtDelta(line: "Checking files", isAppend: false)], obsSeq: 3)
        XCTAssertEqual(next.events.count, 1)
        let append = t3.present([.thoughtDelta(line: " now", isAppend: true)], obsSeq: 4)
        XCTAssertEqual(append.events.count, 1)
        XCTAssertTrue(append.decisions.contains {
            $0.action == .emit && $0.source == .f21 && $0.text == " now"
        })
    }

    func testGenericDuplicateStatusAfterAnswerDoesNotAdvanceBlock() {
        let generic = GenericTurnPresenter(turnTag: "block")
        _ = generic.present([.thoughtDelta(line: "Step one", isAppend: false)], obsSeq: 1)
        _ = generic.present([
            .activityStatus(lines: ["Working"], goalStatus: .running),
        ], obsSeq: 2)
        _ = generic.present([
            .answerDelta(
                text: "Answer",
                reflowed: false,
                update: StreamUpdate(delta: "Answer", emitted: "Answer", authoritative: "Answer", finished: true, ignoredGlitch: false)
            )
        ], obsSeq: 3)
        let duplicate = generic.present([
            .activityStatus(lines: ["Working"], goalStatus: .running)
        ], obsSeq: 4)
        XCTAssertTrue(duplicate.events.isEmpty)
        XCTAssertTrue(duplicate.decisions.isEmpty || duplicate.decisions.allSatisfy {
            $0.action == .drop && $0.reason == "suppressed_f31_status"
        })

        let firstLate = generic.present([
            .thoughtDelta(line: "Finished", isAppend: false)
        ], obsSeq: 5)
        let firstIds = firstLate.events.compactMap { event -> String? in
            if case .thought(_, let messageId, _, _) = event { return messageId }
            return nil
        }
        XCTAssertEqual(firstIds, ["thought-block-1"])

        let next = generic.present([
            .thoughtDelta(line: "Wrapped", isAppend: false)
        ], obsSeq: 6)
        let nextText = next.events.compactMap { event -> String? in
            if case .thought(let text, _, _, _) = event { return text }
            return nil
        }.joined()
        XCTAssertTrue(nextText.contains("Wrapped"), nextText)
        XCTAssertFalse(nextText.contains("Status:"), nextText)
        XCTAssertTrue(nextText.hasPrefix("\n\n"), "same post-answer block must keep thoughtHasContent")
    }

    func testTurnEngineFinishEmitsCompleteAndTurnEnded() {
        let engine = TurnEngine(thoughtPrefix: "thought-finish", dbSettle: 0, dbCompleteSettle: 0)
        _ = engine.process(TurnEngineInput(
            observation: obs(thought: "Planning", markdown: "Hello", stop: true, completion: .streaming, bytes: 5),
            obsSeq: 1,
            now: 1
        ))
        _ = engine.process(TurnEngineInput(
            observation: obs(thought: "Planning", markdown: "Hello world", stop: false, completion: .unknown, bytes: 11),
            obsSeq: 2,
            now: 2
        ))
        XCTAssertFalse(engine.phase == .complete)
        let finished = engine.finish(TurnEngineInput(
            observation: obs(thought: "Planning", markdown: "Hello world", stop: false, completion: .unknown, bytes: 11),
            obsSeq: 3,
            now: 3,
            commitFinal: true
        ))
        XCTAssertTrue(finished.canFinish)
        XCTAssertEqual(finished.phase, .complete)
        XCTAssertEqual(engine.phase, .complete)
        XCTAssertTrue(finished.events.contains {
            if case .phaseChanged(_, let to, _) = $0 { return to == .complete }
            return false
        })
        XCTAssertTrue(finished.events.contains {
            if case .turnEnded(let reason) = $0 { return reason == finished.because }
            return false
        })
        let turnEndedCount = finished.events.filter {
            if case .turnEnded = $0 { return true }
            return false
        }.count
        XCTAssertEqual(turnEndedCount, 1)

        let again = engine.finish(TurnEngineInput(
            observation: obs(thought: "Planning", markdown: "Hello world", stop: false, completion: .unknown, bytes: 11),
            obsSeq: 4,
            now: 4,
            commitFinal: true
        ))
        XCTAssertEqual(again.phase, .complete)
        XCTAssertEqual(engine.phase, .complete)
        XCTAssertFalse(again.events.contains { if case .turnEnded = $0 { return true }; return false })

        let stopped = engine.markStopped(reason: "client")
        XCTAssertEqual(stopped.phase, .complete)
        XCTAssertTrue(stopped.events.isEmpty)
        XCTAssertEqual(engine.phase, .complete)
    }

    func testApprovalClickRetryCoordinatorScenarios() {
        let policy = ApprovalClickRetryPolicy(maxPollRounds: 4, pollBackoff: 0, intraRoundAttempts: 1, intraRoundDelay: 0)
        let approval = ApprovalRequest(
            kind: "folder",
            title: "Connect Folders: magpie",
            target: "magpie",
            identity: "db-action-card:card-magpie",
            stableIdentity: "db-action-card:card-magpie"
        )
        var gate = PermissionGate()
        XCTAssertTrue(gate.claim(approval))
        XCTAssertFalse(gate.claim(approval), "permission must not be requested twice for the same card")

        var coordinator = ApprovalClickCoordinator(policy: policy)
        coordinator.recordFirstClickFailure(approval: approval, allow: true, now: 1)
        if case .retryClick(let allow) = coordinator.pollAction(approval: approval, now: 2) {
            XCTAssertTrue(allow)
        } else {
            TestLog.fail("expected retryClick after first failure")
        }
        coordinator.recordSuccessfulClick()
        gate.resolved(now: 2, byteSize: 4, answer: "ok", grace: 0)
        XCTAssertFalse(gate.blocksFinish(cardVisible: false, stopVisible: true, answer: "ok", byteSize: 4, now: 2))

        coordinator = ApprovalClickCoordinator(policy: policy)
        coordinator.recordFirstClickFailure(approval: approval, allow: true, now: 1)
        coordinator.clearRetry()
        XCTAssertNil(coordinator.retry)

        let shortPolicy = ApprovalClickRetryPolicy(maxPollRounds: 2, pollBackoff: 0, intraRoundAttempts: 1, intraRoundDelay: 0)
        coordinator = ApprovalClickCoordinator(policy: shortPolicy)
        coordinator.recordFirstClickFailure(approval: approval, allow: false, now: 1)
        _ = coordinator.pollAction(approval: approval, now: 2)
        let failure = coordinator.recordRetryClickFailure(now: 3)
        if case .failTurn(let message) = failure {
            XCTAssertTrue(message.contains("deny"))
            XCTAssertTrue(message.contains("2 attempt"))
        } else {
            TestLog.fail("expected failTurn after bounded retries")
        }
    }

    func testRunTurnApprovalClickRetryScenarios() {
        let approval = ApprovalRequest(
            kind: "execute",
            title: "Run echo hi?",
            target: "echo hi",
            identity: "execute:echo hi",
            stableIdentity: "execute:echo hi"
        )
        let instant = ApprovalClickRetryPolicy(
            maxPollRounds: 4,
            pollBackoff: 0,
            intraRoundAttempts: 1,
            intraRoundDelay: 0
        )
        let oneRound = ApprovalClickRetryPolicy(
            maxPollRounds: 1,
            pollBackoff: 0,
            intraRoundAttempts: 1,
            intraRoundDelay: 0
        )
        let backoff = ApprovalClickRetryPolicy(
            maxPollRounds: 4,
            pollBackoff: 0.25,
            intraRoundAttempts: 1,
            intraRoundDelay: 0
        )

        var driver = ScriptPermissionDriver(approval: approval, approvalPolls: 2)
        driver.resolveScript = { call in
            call == 1 ? .failure("card-not-found:s0/c0/o0") : .success
        }
        let transport = PermissionAllowTransport()
        var outcome = runApprovalClickTurn(driver: driver, transport: transport, policy: instant)
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(outcome.stopReason, "end_turn")
        XCTAssertEqual(transport.permissionRequestCount, 1)
        XCTAssertEqual(driver.resolveCallCount, 2)

        driver = ScriptPermissionDriver(approval: approval, approvalPolls: 1)
        driver.resolveScript = { _ in .failure("ax-press-failed") }
        let transport2 = PermissionAllowTransport()
        outcome = runApprovalClickTurn(driver: driver, transport: transport2, policy: instant)
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(outcome.stopReason, "end_turn")
        XCTAssertEqual(transport2.permissionRequestCount, 1)
        XCTAssertEqual(driver.resolveCallCount, 1)

        driver = ScriptPermissionDriver(approval: approval, approvalPolls: 1)
        driver.resolveScript = { _ in .failure("missing-button") }
        let transport3 = PermissionAllowTransport()
        outcome = runApprovalClickTurn(driver: driver, transport: transport3, policy: oneRound)
        XCTAssertNil(outcome.stopReason)
        XCTAssertNotNil(outcome.failure)
        XCTAssertEqual(transport3.permissionRequestCount, 1)
        XCTAssertEqual(driver.stopCalls, 0)

        driver = ScriptPermissionDriver(approval: approval, approvalPolls: 2)
        driver.resolveScript = { _ in .failure("card-not-found:s0/c0/o0") }
        let transport4 = PermissionAllowTransport()
        let control = TurnControl()
        let group = DispatchGroup()
        group.enter()
        var cancelled: AcpSessionServer.TurnOutcome?
        DispatchQueue.global(qos: .userInitiated).async {
            cancelled = self.runApprovalClickTurn(
                driver: driver,
                transport: transport4,
                policy: backoff,
                control: control
            )
            group.leave()
        }
        Thread.sleep(forTimeInterval: 0.08)
        control.cancel()
        group.wait()
        XCTAssertEqual(cancelled?.stopReason, "cancelled")
        XCTAssertTrue(driver.stopCalls >= 1)
    }

    private func runApprovalClickTurn(
        driver: ScriptPermissionDriver,
        transport: PermissionAllowTransport,
        policy: ApprovalClickRetryPolicy,
        control: TurnControl = TurnControl()
    ) -> AcpSessionServer.TurnOutcome {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("perm-click-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cwd = root.appendingPathComponent("scratch")
        try? FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        var outcome = AcpSessionServer.TurnOutcome.failure("not run")
        withEnvironment([
            "T3CODE_HOME": root.appendingPathComponent("home").path,
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
            "GEMINI_TASK_ACP_DB_SETTLE": "0",
            "GEMINI_TASK_ACP_DB_COMPLETE_SETTLE": "0",
            "GEMINI_TASK_ACP_TURN_TIMEOUT": "5",
        ]) {
            let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
            let server = AcpSessionServer(
                driver: driver,
                sessions: store,
                mock: false,
                transport: transport
            )
            let now = Date().timeIntervalSince1970
            let record = SessionRecord(
                sessionId: "perm-session",
                chatUUID: "",
                cwd: cwd.path,
                mountDir: nil,
                model: "Neon",
                title: "",
                createdAt: now,
                updatedAt: now,
                turnCount: 0,
                titleSeed: "hi"
            )
            store.upsert(record)
            outcome = server.runTurn(
                record: record,
                text: "hi",
                control: control,
                approvalClickRetryPolicy: policy
            )
        }
        return outcome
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

private final class ScriptPermissionDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.01
    private let lock = NSLock()
    private var polls = 0
    let approval: ApprovalRequest
    let approvalPolls: Int
    var resolveCallCount = 0
    var stopCalls = 0
    var resolveScript: (Int) -> ToolCardResolveResult = { _ in .success }

    init(approval: ApprovalRequest, approvalPolls: Int) {
        self.approval = approval
        self.approvalPolls = approvalPolls
    }

    func health() -> EnvironmentReport { EnvironmentReport() }
    func currentModelName() -> String? { "Neon" }
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        _ = mountDir
        _ = model
        _ = prompt
        lock.lock()
        polls = 0
        lock.unlock()
        return existingChatUUID.isEmpty ? "c_perm_click" : existingChatUUID
    }

    func observation(chatUUID: String) -> TurnObservation {
        _ = chatUUID
        lock.lock()
        polls += 1
        let poll = polls
        lock.unlock()
        if poll <= approvalPolls {
            return TurnObservation(
                thoughtText: "",
                markdown: "partial",
                stopVisible: true,
                byteSize: 7,
                approval: approval,
                blocksFinish: true,
                replyFromDB: true,
                dbCompletion: .streaming
            )
        }
        return TurnObservation(
            thoughtText: "",
            markdown: "final answer",
            stopVisible: false,
            byteSize: 12,
            replyFromDB: true,
            dbCompletion: .complete
        )
    }

    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
        _ = chatUUID
        _ = allow
        _ = expected
        lock.lock()
        resolveCallCount += 1
        let call = resolveCallCount
        lock.unlock()
        return resolveScript(call)
    }

    func stopConversation(chatUUID: String) -> Bool {
        _ = chatUUID
        lock.lock()
        stopCalls += 1
        lock.unlock()
        return true
    }

    func renameConversation(chatUUID: String, title: String) -> Bool {
        _ = chatUUID
        _ = title
        return true
    }

    func renameFailure() -> String { "" }
}
