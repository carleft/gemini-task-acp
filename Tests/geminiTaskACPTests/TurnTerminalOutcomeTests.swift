import Foundation

final class TurnTerminalOutcomeTests {
    func runAll() throws {
        testMappingTable()
        testDbStoppedEmptyFinish()
        testDbStoppedWithPartialMarkdown()
        testDbCompleteFinish()
        testPureMediaEmptyMarkdown()
        testEmptySettledFinish()
        testWaitingForUserFinish()
        testUnresolvedConsentBlockFinish()
        testClientCancelRacesConfirmRead()
        testFinishIdempotentAndNextTurnClean()
        testConfirmReadCompletionChangeDefersTerminalCommit()
        testConfirmReadThoughtMetadataDriftDefersWithoutStranding()
        testStoppedReflowWaitsForStableTerminal()
        testCompletedReflowFastPathEndTurn()
        testDeferredToolCompletionUntilCommit()
        testWireToolStatusNeverCancelled()
    }

    func testMappingTable() {
        let stopped = TurnTerminalOutcome.fromFinishBecause("db-stopped")
        XCTAssertEqual(stopped.phase, .stopped)
        XCTAssertEqual(stopped.openToolStatus, "cancelled")
        XCTAssertEqual(stopped.acpStopReason, "cancelled")

        let complete = TurnTerminalOutcome.fromFinishBecause("db-complete")
        XCTAssertEqual(complete.phase, .complete)
        XCTAssertEqual(complete.openToolStatus, "completed")
        XCTAssertEqual(complete.acpStopReason, "end_turn")

        let consent = TurnTerminalOutcome.fromFinishBecause(TurnEngine.unresolvedConsentBlockReason)
        XCTAssertEqual(consent.openToolStatus, "failed")
        XCTAssertEqual(consent.acpStopReason, "end_turn")
    }

    func testDbStoppedEmptyFinish() {
        let engine = TurnEngine(thoughtPrefix: "term-stopped-empty", dbSettle: 0, dbCompleteSettle: 0, emptyWait: 0)
        var sample = terminalObs(markdown: "", completion: .stopped)
        sample.wasStopped = true
        let openCall = DecodedToolCall(toolCallId: "tc-open", name: "run", summary: "Run")
        sample.remyToolCalls = [openCall]
        _ = engine.process(TurnEngineInput(observation: sample, obsSeq: 1, now: 1))
        let finished = engine.finish(TurnEngineInput(observation: sample, obsSeq: 2, now: 9, commitFinal: true))
        assertTerminal(
            finished,
            because: "db-stopped-empty",
            phase: .stopped,
            acpStopReason: "cancelled",
            openToolStatus: "cancelled",
            openToolID: "tc-open"
        )
        let outcome = TurnExecutorTurnEndHarness.acpOutcome(forBecause: finished.because)
        XCTAssertEqual(outcome, "cancelled")
    }

    func testDbStoppedWithPartialMarkdown() {
        let engine = TurnEngine(thoughtPrefix: "term-stopped-partial", dbSettle: 0, dbCompleteSettle: 0, emptyWait: 0)
        var sample = terminalObs(markdown: "partial answer", completion: .stopped)
        sample.wasStopped = true
        let openCall = DecodedToolCall(toolCallId: "tc-stopped", name: "search", summary: "Search")
        sample.remyToolCalls = [openCall]
        _ = engine.process(TurnEngineInput(observation: sample, obsSeq: 1, now: 1))
        let finished = engine.finish(TurnEngineInput(observation: sample, obsSeq: 2, now: 2, commitFinal: true))
        assertTerminal(
            finished,
            because: "db-stopped",
            phase: .stopped,
            acpStopReason: "cancelled",
            openToolStatus: "cancelled",
            openToolID: "tc-stopped"
        )
        XCTAssertTrue(finished.update.emitted.contains("partial answer"))
    }

    func testDbCompleteFinish() {
        let engine = TurnEngine(thoughtPrefix: "term-complete", dbSettle: 0, dbCompleteSettle: 0)
        let sample = terminalObs(markdown: "Done.", completion: .complete)
        _ = engine.process(TurnEngineInput(observation: sample, obsSeq: 1, now: 1))
        let finished = engine.finish(TurnEngineInput(observation: sample, obsSeq: 2, now: 2, commitFinal: true))
        assertTerminal(
            finished,
            because: "db-complete",
            phase: .complete,
            acpStopReason: "end_turn",
            openToolStatus: "completed",
            openToolID: nil
        )
    }

    func testPureMediaEmptyMarkdown() {
        let engine = TurnEngine(thoughtPrefix: "term-media", dbSettle: 0, dbCompleteSettle: 0)
        var sample = terminalObs(markdown: "", completion: .complete)
        sample.stopVisible = false
        sample.generatedImages = [
            DecodedGeneratedImage(dedupKey: "img-1", blockSource: "gen")
        ]
        _ = engine.process(TurnEngineInput(observation: sample, obsSeq: 1, now: 1))
        let settled = engine.process(TurnEngineInput(observation: sample, obsSeq: 2, now: 2))
        XCTAssertTrue(settled.readyToFinish)
        let finished = engine.finish(TurnEngineInput(observation: sample, obsSeq: 3, now: 3, commitFinal: true))
        assertTerminal(
            finished,
            because: "db-complete",
            phase: .complete,
            acpStopReason: "end_turn",
            openToolStatus: "completed",
            openToolID: nil
        )
    }

    func testEmptySettledFinish() {
        let engine = TurnEngine(thoughtPrefix: "term-empty", dbSettle: 0, dbCompleteSettle: 0, emptyWait: 0)
        var streaming = terminalObs(markdown: "", completion: .streaming)
        streaming.stopVisible = true
        _ = engine.process(TurnEngineInput(observation: streaming, obsSeq: 1, now: 1))
        var settled = terminalObs(markdown: "", completion: .unknown)
        settled.stopVisible = false
        let ready = engine.process(TurnEngineInput(observation: settled, obsSeq: 2, now: 8))
        XCTAssertEqual(ready.because, "empty-settled")
        let finished = engine.finish(TurnEngineInput(observation: settled, obsSeq: 3, now: 9, commitFinal: true))
        assertTerminal(
            finished,
            because: "empty-settled",
            phase: .complete,
            acpStopReason: "end_turn",
            openToolStatus: "completed",
            openToolID: nil
        )
    }

    func testWaitingForUserFinish() {
        let engine = TurnEngine(thoughtPrefix: "term-f52", dbSettle: 0, dbCompleteSettle: 0)
        let sample = TurnObservation(
            markdown: "Choose",
            stopVisible: false,
            byteSize: 6,
            waitingForInput: true,
            replyFromDB: true,
            dbCompletion: .streaming,
            goalStatus: .blocked,
            hasElicitationsBlock: true,
            followUpSuggestions: DecodedFollowUpSuggestions(
                header: "Next",
                items: [DecodedSuggestionItem(label: "A", prompt: "a", description: "")],
                dedupKey: "f52"
            )
        )
        _ = engine.process(TurnEngineInput(observation: sample, obsSeq: 1, now: 1, interrupt: .waitingForUser))
        let finished = engine.finish(TurnEngineInput(observation: sample, obsSeq: 2, now: 2, commitFinal: true))
        assertTerminal(
            finished,
            because: "waitingForUser",
            phase: .complete,
            acpStopReason: "end_turn",
            openToolStatus: "completed",
            openToolID: nil
        )
    }

    func testUnresolvedConsentBlockFinish() {
        let engine = TurnEngine(
            thoughtPrefix: "term-consent",
            dbSettle: 0,
            dbCompleteSettle: 0,
            unresolvedConsentGrace: 0
        )
        let gitCall = DecodedToolCall(toolCallId: "tc-git", name: "git_status", summary: "status")
        var sample = terminalObs(markdown: "Blocked", completion: .streaming)
        sample.hasToolConsentBlock = true
        sample.goalStatus = .blocked
        sample.remyToolCalls = [gitCall]
        _ = engine.process(TurnEngineInput(observation: sample, obsSeq: 1, now: 1))
        let finished = engine.finish(TurnEngineInput(observation: sample, obsSeq: 2, now: 2, commitFinal: true))
        assertTerminal(
            finished,
            because: TurnEngine.unresolvedConsentBlockReason,
            phase: .complete,
            acpStopReason: "end_turn",
            openToolStatus: "failed",
            openToolID: "tc-git"
        )
    }

    func testClientCancelRacesConfirmRead() {
        let logDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("term-cancel-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: logDir) }
        let coordinator = TurnFinalizationCoordinator(
            turnLog: TurnLog(environment: [:], directory: logDir),
            recorder: TurnTraceRecorder(turnLog: TurnLog(environment: [:], directory: logDir))
        )
        let engine = TurnEngine(thoughtPrefix: "term-cancel-race", dbSettle: 0, dbCompleteSettle: 0)
        let sample = terminalObs(markdown: "Hello", completion: .complete)
        _ = engine.process(TurnEngineInput(observation: sample, obsSeq: 1, now: 1))
        let control = TurnControl()
        control.cancel()
        var turnEndedEmissions = 0
        let step = coordinator.confirmAndFinalize(
            previousSample: sample,
            finalSample: sample,
            finalNow: 2,
            engine: engine,
            trace: TurnTrace(logDir: logDir, traceDir: logDir, env: [:]),
            turnId: "cancel-race",
            obsSeq: 2,
            control: control,
            recovering: false,
            dispatch: { output in
                turnEndedEmissions += output.events.filter { if case .turnEnded = $0 { return true }; return false }.count
            },
            finishClientCancel: {
                let stopped = engine.markStopped(reason: "client")
                turnEndedEmissions += stopped.events.filter { if case .turnEnded = $0 { return true }; return false }.count
                return .stop("cancelled")
            },
            finishEnded: { _ in
                TestLog.fail("client cancel should win over confirm-read finish")
                return .stop("end_turn")
            }
        )
        if case .finish(let outcome) = step {
            XCTAssertEqual(outcome.stopReason, "cancelled")
        } else {
            TestLog.fail("expected finish on client cancel")
        }
        XCTAssertEqual(turnEndedEmissions, 1)

        let nextEngine = TurnEngine(thoughtPrefix: "term-next", dbSettle: 0, dbCompleteSettle: 0)
        let nextSample = terminalObs(markdown: "Next turn", completion: .complete)
        _ = nextEngine.process(TurnEngineInput(observation: nextSample, obsSeq: 1, now: 1))
        let nextFinished = nextEngine.finish(TurnEngineInput(observation: nextSample, obsSeq: 2, now: 2, commitFinal: true))
        XCTAssertTrue(nextFinished.canFinish)
        XCTAssertEqual(nextFinished.terminal?.acpStopReason, "end_turn")
    }

    func testFinishIdempotentAndNextTurnClean() {
        let engine = TurnEngine(thoughtPrefix: "term-idempotent", dbSettle: 0, dbCompleteSettle: 0)
        let sample = terminalObs(markdown: "Once", completion: .complete)
        _ = engine.process(TurnEngineInput(observation: sample, obsSeq: 1, now: 1))
        let first = engine.finish(TurnEngineInput(observation: sample, obsSeq: 2, now: 2, commitFinal: true))
        XCTAssertEqual(first.terminal?.acpStopReason, "end_turn")
        let second = engine.finish(TurnEngineInput(observation: sample, obsSeq: 3, now: 3, commitFinal: true))
        XCTAssertFalse(second.events.contains { if case .turnEnded = $0 { return true }; return false })
    }

    func testConfirmReadCompletionChangeDefersTerminalCommit() {
        let logDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("term-complete-stopped-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: logDir) }
        let coordinator = TurnFinalizationCoordinator(
            turnLog: TurnLog(environment: [:], directory: logDir),
            recorder: TurnTraceRecorder(turnLog: TurnLog(environment: [:], directory: logDir))
        )
        let engine = TurnEngine(thoughtPrefix: "term-confirm-shift", dbSettle: 0, dbCompleteSettle: 0)
        var settled = terminalObs(markdown: "Alpha", completion: .complete)
        settled.byteSize = 5
        settled.stopVisible = false
        _ = engine.process(TurnEngineInput(observation: settled, obsSeq: 1, now: 1))

        var stoppedConfirm = settled
        stoppedConfirm.dbCompletion = .stopped
        stoppedConfirm.wasStopped = true
        var turnEndedDuringShift = 0
        let trace = TurnTrace(logDir: logDir, traceDir: logDir, env: [:])
        let shiftStep = coordinator.confirmAndFinalize(
            previousSample: settled,
            finalSample: stoppedConfirm,
            finalNow: 2,
            engine: engine,
            trace: trace,
            turnId: "confirm-shift",
            obsSeq: 2,
            control: TurnControl(),
            recovering: false,
            dispatch: { output in
                turnEndedDuringShift += output.events.filter { if case .turnEnded = $0 { return true }; return false }.count
            },
            finishClientCancel: { .stop("cancelled") },
            finishEnded: { _ in .stop("end_turn") }
        )
        if case .continuePolling = shiftStep {
            XCTAssertEqual(turnEndedDuringShift, 0, "must not commit terminal on material change")
        } else {
            TestLog.fail("expected continuePolling when completion changes during confirm-read")
        }

        var finishEndedCalls = 0
        var turnEndedOnFinish = 0
        let stableStep = coordinator.confirmAndFinalize(
            previousSample: stoppedConfirm,
            finalSample: stoppedConfirm,
            finalNow: 3,
            engine: engine,
            trace: trace,
            turnId: "confirm-shift",
            obsSeq: 3,
            control: TurnControl(),
            recovering: false,
            dispatch: { output in
                turnEndedOnFinish += output.events.filter { if case .turnEnded = $0 { return true }; return false }.count
            },
            finishClientCancel: { .stop("cancelled") },
            finishEnded: { because in
                finishEndedCalls += 1
                XCTAssertEqual(because, "db-stopped")
                return .stop("cancelled")
            }
        )
        if case .finish(let outcome) = stableStep {
            XCTAssertEqual(outcome.stopReason, "cancelled")
        } else {
            TestLog.fail("expected finish after stable stopped confirmation")
        }
        XCTAssertEqual(finishEndedCalls, 1)
        XCTAssertEqual(turnEndedOnFinish, 1)
    }

    func testConfirmReadThoughtMetadataDriftDefersWithoutStranding() {
        let logDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("term-thought-drift-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: logDir) }
        let coordinator = TurnFinalizationCoordinator(
            turnLog: TurnLog(environment: [:], directory: logDir),
            recorder: TurnTraceRecorder(turnLog: TurnLog(environment: [:], directory: logDir))
        )
        let engine = TurnEngine(thoughtPrefix: "term-thought-drift", dbSettle: 0, dbCompleteSettle: 0)
        var settled = terminalObs(markdown: "Alpha", completion: .complete)
        settled.byteSize = 5
        settled.thoughtText = "Thinking 1"
        _ = engine.process(TurnEngineInput(observation: settled, obsSeq: 1, now: 1))

        var drifted = settled
        drifted.thoughtText = "Thinking 2"
        var turnEndedDuringDrift = 0
        let trace = TurnTrace(logDir: logDir, traceDir: logDir, env: [:])
        let driftStep = coordinator.confirmAndFinalize(
            previousSample: settled,
            finalSample: drifted,
            finalNow: 2,
            engine: engine,
            trace: trace,
            turnId: "thought-drift",
            obsSeq: 2,
            control: TurnControl(),
            recovering: false,
            dispatch: { output in
                turnEndedDuringDrift += output.events.filter { if case .turnEnded = $0 { return true }; return false }.count
            },
            finishClientCancel: { .stop("cancelled") },
            finishEnded: { _ in .stop("end_turn") }
        )
        if case .continuePolling = driftStep {
            XCTAssertEqual(turnEndedDuringDrift, 0, "must not commit terminal on thought metadata drift")
        } else {
            TestLog.fail("expected continuePolling on thoughtText-only drift during confirm-read")
        }

        var finishCalls = 0
        var turnEndedOnStable = 0
        let stableStep = coordinator.confirmAndFinalize(
            previousSample: drifted,
            finalSample: drifted,
            finalNow: 3,
            engine: engine,
            trace: trace,
            turnId: "thought-drift",
            obsSeq: 3,
            control: TurnControl(),
            recovering: false,
            dispatch: { output in
                turnEndedOnStable += output.events.filter { if case .turnEnded = $0 { return true }; return false }.count
            },
            finishClientCancel: { .stop("cancelled") },
            finishEnded: { because in
                finishCalls += 1
                XCTAssertEqual(because, "db-complete")
                return .stop("end_turn")
            }
        )
        if case .finish(let outcome) = stableStep {
            XCTAssertEqual(outcome.stopReason, "end_turn")
        } else {
            TestLog.fail("expected clean finish on stable confirmation after thoughtText drift")
        }
        XCTAssertEqual(finishCalls, 1)
        XCTAssertEqual(turnEndedOnStable, 1)
    }

    func testStoppedReflowWaitsForStableTerminal() {
        let logDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("term-stopped-reflow-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: logDir) }
        let coordinator = TurnFinalizationCoordinator(
            turnLog: TurnLog(environment: [:], directory: logDir),
            recorder: TurnTraceRecorder(turnLog: TurnLog(environment: [:], directory: logDir))
        )
        let engine = TurnEngine(thoughtPrefix: "term-stopped-reflow", dbSettle: 0, dbCompleteSettle: 0)
        var prev = terminalObs(markdown: "Alpha", completion: .stopped)
        prev.wasStopped = true
        _ = engine.process(TurnEngineInput(observation: prev, obsSeq: 1, now: 1))
        var reflowed = prev
        reflowed.markdown = "Bravo"
        reflowed.byteSize = 5
        let trace = TurnTrace(logDir: logDir, traceDir: logDir, env: [:])
        var reflowEndedCalled = false
        let step = coordinator.confirmAndFinalize(
            previousSample: prev,
            finalSample: reflowed,
            finalNow: 2,
            engine: engine,
            trace: trace,
            turnId: "stopped-reflow",
            obsSeq: 2,
            control: TurnControl(),
            recovering: false,
            dispatch: { _ in },
            finishClientCancel: { .stop("cancelled") },
            finishEnded: { because in
                reflowEndedCalled = true
                XCTAssertEqual(because, "reflow")
                return .stop("end_turn")
            }
        )
        if case .continuePolling = step {
            XCTAssertFalse(reflowEndedCalled)
        } else {
            TestLog.fail("stopped reflow must not use reflow end_turn shortcut")
        }
    }

    func testCompletedReflowFastPathEndTurn() {
        let logDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("term-complete-reflow-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: logDir) }
        let coordinator = TurnFinalizationCoordinator(
            turnLog: TurnLog(environment: [:], directory: logDir),
            recorder: TurnTraceRecorder(turnLog: TurnLog(environment: [:], directory: logDir))
        )
        let engine = TurnEngine(thoughtPrefix: "term-complete-reflow", dbSettle: 0, dbCompleteSettle: 0)
        var prev = terminalObs(markdown: "Alpha", completion: .complete)
        _ = engine.process(TurnEngineInput(observation: prev, obsSeq: 1, now: 1))
        var reflowed = prev
        reflowed.markdown = "Bravo"
        reflowed.byteSize = 5
        let trace = TurnTrace(logDir: logDir, traceDir: logDir, env: [:])
        var becauseSeen = ""
        let step = coordinator.confirmAndFinalize(
            previousSample: prev,
            finalSample: reflowed,
            finalNow: 2,
            engine: engine,
            trace: trace,
            turnId: "complete-reflow",
            obsSeq: 2,
            control: TurnControl(),
            recovering: false,
            dispatch: { _ in },
            finishClientCancel: { .stop("cancelled") },
            finishEnded: { because in
                becauseSeen = because
                return .stop("end_turn")
            }
        )
        if case .finish(let outcome) = step {
            XCTAssertEqual(becauseSeen, "reflow")
            XCTAssertEqual(outcome.stopReason, "end_turn")
        } else {
            TestLog.fail("expected reflow fast-path finish for complete terminal rewrite")
        }
    }

    func testDeferredToolCompletionUntilCommit() {
        let engine = TurnEngine(thoughtPrefix: "term-defer-tools", dbSettle: 0, dbCompleteSettle: 0)
        var sample = terminalObs(markdown: "partial", completion: .stopped)
        sample.wasStopped = true
        sample.remyTaskComplete = true
        let openCall = DecodedToolCall(toolCallId: "tc-defer", name: "run", summary: "Run")
        sample.remyToolCalls = [openCall]
        let probe = engine.process(TurnEngineInput(observation: sample, obsSeq: 1, now: 1, commitFinal: false))
        XCTAssertFalse(probe.events.contains {
            if case .toolCall(_, true, "completed", _, _) = $0 { return true }
            return false
        })
        let finished = engine.finish(TurnEngineInput(observation: sample, obsSeq: 2, now: 2, commitFinal: true))
        XCTAssertTrue(finished.events.contains {
            if case .toolCall(let call, true, "cancelled", _, _) = $0 { return call.toolCallId == "tc-defer" }
            return false
        })
    }

    func testWireToolStatusNeverCancelled() {
        let transport = RecordingTransport()
        let emitter = TurnEventEmitter(
            transport: transport,
            turnLog: TurnLog(environment: [:], directory: FileManager.default.temporaryDirectory.path)
        )
        let allowed: Set<String> = ["pending", "in_progress", "completed", "failed"]
        emitter.emitToolCall(
            sessionId: "s-wire",
            toolCallId: "tc-wire",
            title: "Run",
            kind: "execute",
            status: "cancelled",
            isUpdate: true,
            rawInput: [:],
            contentText: nil
        )
        XCTAssertEqual(transport.recordedUpdates().count, 1)
        let update = (transport.recordedUpdates()[0]["params"] as? [String: Any])?["update"] as? [String: Any]
        let wireStatus = update?["status"] as? String ?? ""
        XCTAssertNotEqual(wireStatus, "cancelled")
        XCTAssertTrue(allowed.contains(wireStatus), "wire status must be ACP v1: \(wireStatus)")
        XCTAssertEqual(wireStatus, "failed")
    }

    private func assertTerminal(
        _ output: TurnEngineOutput,
        because: String,
        phase: TurnPhase,
        acpStopReason: String,
        openToolStatus: String,
        openToolID: String?
    ) {
        XCTAssertTrue(output.canFinish, "expected canFinish for because=\(because)")
        XCTAssertEqual(output.because, because)
        XCTAssertEqual(output.phase, phase)
        XCTAssertEqual(output.terminal?.phase, phase)
        XCTAssertEqual(output.terminal?.acpStopReason, acpStopReason)
        XCTAssertEqual(output.terminal?.openToolStatus, openToolStatus)
        if let openToolID {
            XCTAssertTrue(output.events.contains {
                if case .toolCall(let call, true, openToolStatus, _, _) = $0 { return call.toolCallId == openToolID }
                return false
            })
        }
        XCTAssertEqual(TurnTerminalOutcome.fromFinishBecause(because).acpStopReason, acpStopReason)
    }

    private func terminalObs(markdown: String, completion: DBCompletionSignal) -> TurnObservation {
        TurnObservation(
            thoughtText: "",
            markdown: markdown,
            stopVisible: completion == .streaming,
            byteSize: max(1, markdown.utf8.count),
            replyFromDB: true,
            dbCompletion: completion
        )
    }
}

private enum TurnExecutorTurnEndHarness {
    static func acpOutcome(forBecause because: String) -> String {
        TurnTerminalOutcome.fromFinishBecause(because).acpStopReason
    }
}