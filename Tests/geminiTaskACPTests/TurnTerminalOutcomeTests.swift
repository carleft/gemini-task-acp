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
        testFromFinishBecauseWhitelistAndUnknown()
        testFinishFailureFirstFrameContent()
        testFinishFailureEmptyFrameFlushesTailWithoutReplay()
        testFinishFailureNoRichMediaAndIdempotent()
        testSettlingPhaseDefersUntilCommitAndAllowsInterrupts()
        try testEmitPresentedStopsAndSkipsCountersOnPartialWrite()
        try testTurnExecutorResultEvidenceAndTransportClosed()
        try testP08ReviewRegressions()
        testStallWatchdogRetryingIgnoresBrowserWait()
        try testTurnExecutorRetryingExhaustedWithBrowserWait()
        try testTurnExecutorNoUserRowThenRetryingExhaustedStopsOnce()
    }

    func testMappingTable() {
        let stopped = TurnTerminalOutcome.fromFinishBecause("db-stopped")
        XCTAssertEqual(stopped.phase, .stopped)
        XCTAssertEqual(stopped.openToolStatus, "cancelled")
        XCTAssertEqual(stopped.acpStopReason, "cancelled")
        XCTAssertFalse(stopped.isError)

        let complete = TurnTerminalOutcome.fromFinishBecause("db-complete")
        XCTAssertEqual(complete.phase, .complete)
        XCTAssertEqual(complete.openToolStatus, "completed")
        XCTAssertEqual(complete.acpStopReason, "end_turn")
        XCTAssertFalse(complete.isError)

        let consent = TurnTerminalOutcome.fromFinishBecause(TurnEngine.unresolvedConsentBlockReason)
        XCTAssertEqual(consent.openToolStatus, "failed")
        XCTAssertEqual(consent.acpStopReason, "end_turn")
        XCTAssertFalse(consent.isError)
    }

    func testFromFinishBecauseWhitelistAndUnknown() {
        for because in ["db-complete", "db-settled", "empty-settled", "waitingForUser"] {
            let outcome = TurnTerminalOutcome.fromFinishBecause(because)
            XCTAssertEqual(outcome.kind, .success, because)
            XCTAssertEqual(outcome.acpStopReason, "end_turn", because)
            XCTAssertNil(outcome.errorCode, because)
        }
        let stoppedEmpty = TurnTerminalOutcome.fromFinishBecause("db-stopped-empty")
        XCTAssertEqual(stoppedEmpty.kind, .cancelled)
        XCTAssertEqual(stoppedEmpty.acpStopReason, "cancelled")
        for because in [
            TurnTerminalOutcome.unresolvedConsentBlockReason,
            "requires-user-consent",
            "app-connection-required",
            "post-click-reply-settled",
        ] {
            let outcome = TurnTerminalOutcome.fromFinishBecause(because)
            XCTAssertEqual(outcome.openToolStatus, "failed", because)
            XCTAssertEqual(outcome.acpStopReason, "end_turn", because)
            XCTAssertEqual(outcome.phase, .complete, because)
            XCTAssertEqual(outcome.kind, .controlledFailure, because)
        }
        let mystery = TurnTerminalOutcome.fromFinishBecause("not-a-real-because")
        XCTAssertEqual(mystery.errorCode, TurnTerminalOutcome.outcomeUnknownCode)
        XCTAssertEqual(mystery.kind, .unknown)
        XCTAssertTrue(mystery.isError)
        XCTAssertEqual(mystery.acpStopReason, "failure")
        let explicit = TurnTerminalOutcome.failure(reason: "db-error")
        XCTAssertEqual(explicit.errorCode, TurnTerminalOutcome.outcomeFailedCode)
        XCTAssertEqual(explicit.kind, .explicitFailure)
    }

    func testFinishFailureFirstFrameContent() {
        let engine = TurnEngine(thoughtPrefix: "term-fail-first", dbSettle: 0, dbCompleteSettle: 0)
        let openCall = DecodedToolCall(toolCallId: "tc-fail", name: "run", summary: "Run")
        var sample = terminalObs(markdown: "partial", completion: .streaming)
        sample.generatedImages = [DecodedGeneratedImage(dedupKey: "img-fail", blockSource: "gen")]
        sample.remyToolCalls = [openCall]
        let failed = engine.finishFailure(
            TurnEngineInput(observation: sample, obsSeq: 1, now: 1),
            reason: "db-error"
        )
        XCTAssertEqual(failed.terminal?.errorCode, TurnTerminalOutcome.outcomeFailedCode)
        XCTAssertTrue(failed.update.emitted.contains("partial"))
        XCTAssertTrue(failed.events.contains { if case .imageGenerated = $0 { return true }; return false })
        XCTAssertTrue(failed.events.contains {
            if case .toolCall(let call, true, "failed", _, _) = $0 { return call.toolCallId == "tc-fail" }
            return false
        })
        XCTAssertFalse(failed.events.contains { if case .followUpSuggestions = $0 { return true }; return false })
        XCTAssertFalse(failed.events.contains { if case .documentArtifacts = $0 { return true }; return false })
        XCTAssertFalse(failed.events.contains { if case .webSources = $0 { return true }; return false })
        XCTAssertEqual(failed.events.filter { if case .turnEnded = $0 { return true }; return false }.count, 1)
        XCTAssertTrue(engine.turnHasEnded)
    }

    func testFinishFailureEmptyFrameFlushesTailWithoutReplay() {
        let engine = TurnEngine(thoughtPrefix: "term-fail-tail", dbSettle: 0, dbCompleteSettle: 0)
        var streaming = terminalObs(markdown: "Alpha\n\nBeta", completion: .streaming)
        streaming.stopVisible = true
        let mid = engine.process(TurnEngineInput(observation: streaming, obsSeq: 1, now: 1))
        XCTAssertEqual(mid.update.emitted, "Alpha\n")
        let emittedBeforeFail = mid.update.emitted
        var emptyFail = terminalObs(markdown: "", completion: .streaming)
        emptyFail.stopVisible = false
        let failed = engine.finishFailure(
            TurnEngineInput(observation: emptyFail, obsSeq: 2, now: 2),
            reason: "db-error"
        )
        XCTAssertEqual(failed.update.emitted, "Alpha\n\nBeta")
        let deltas = failed.events.compactMap { event -> String? in
            if case .answerDelta(let text, _, _) = event { return text }
            return nil
        }
        XCTAssertEqual(deltas.joined(), "\nBeta")
        XCTAssertEqual(emittedBeforeFail + deltas.joined(), "Alpha\n\nBeta")
    }

    func testFinishFailureNoRichMediaAndIdempotent() {
        let engine = TurnEngine(thoughtPrefix: "term-fail-idem", dbSettle: 0, dbCompleteSettle: 0)
        var sample = terminalObs(markdown: "Done", completion: .complete)
        sample.followUpSuggestions = DecodedFollowUpSuggestions(
            header: "Next",
            items: [DecodedSuggestionItem(label: "A", prompt: "a", description: "")],
            dedupKey: "fu"
        )
        sample.documentArtifacts = [DecodedDocumentArtifact(title: "Doc", dedupKey: "doc-1")]
        let first = engine.finishFailure(
            TurnEngineInput(observation: sample, obsSeq: 1, now: 1),
            reason: "db-error"
        )
        XCTAssertFalse(first.events.contains { if case .followUpSuggestions = $0 { return true }; return false })
        let second = engine.finishFailure(
            TurnEngineInput(observation: sample, obsSeq: 2, now: 2),
            reason: "db-error"
        )
        XCTAssertTrue(second.events.isEmpty)
        let afterProcess = engine.process(TurnEngineInput(observation: sample, obsSeq: 3, now: 3))
        XCTAssertTrue(afterProcess.events.isEmpty)
        let afterFinish = engine.finish(TurnEngineInput(observation: sample, obsSeq: 4, now: 4, commitFinal: true))
        XCTAssertTrue(afterFinish.events.isEmpty)
    }

    func testSettlingPhaseDefersUntilCommitAndAllowsInterrupts() {
        let engine = TurnEngine(thoughtPrefix: "term-settling", dbSettle: 0, dbCompleteSettle: 0)
        var settled = terminalObs(markdown: "Alpha", completion: .complete)
        settled.stopVisible = false
        _ = engine.process(TurnEngineInput(observation: settled, obsSeq: 1, now: 1))
        let ready = engine.process(TurnEngineInput(observation: settled, obsSeq: 2, now: 2))
        XCTAssertTrue(ready.readyToFinish)
        XCTAssertEqual(engine.phase, .settling)
        XCTAssertFalse(engine.turnHasEnded)

        var approval = settled
        approval.approval = ApprovalRequest(
            kind: "tool",
            title: "Allow git?",
            target: "git status",
            identity: "card-1",
            allowLabel: "Allow",
            denyLabel: "Deny"
        )
        _ = engine.process(TurnEngineInput(observation: approval, obsSeq: 2, now: 2, interrupt: .approval))
        XCTAssertEqual(engine.phase, .waitingPermission)
        XCTAssertFalse(engine.turnHasEnded)

        var f52 = settled
        f52.waitingForInput = true
        f52.hasElicitationsBlock = true
        f52.followUpSuggestions = DecodedFollowUpSuggestions(
            header: "Pick",
            items: [DecodedSuggestionItem(label: "A", prompt: "a", description: "")],
            dedupKey: "f52"
        )
        let ask = engine.process(TurnEngineInput(observation: f52, obsSeq: 3, now: 3, interrupt: .waitingForUser))
        XCTAssertEqual(engine.phase, .waitingUser)
        XCTAssertFalse(ask.events.contains { if case .turnEnded = $0 { return true }; return false })

        let failed = engine.finishFailure(
            TurnEngineInput(observation: settled, obsSeq: 4, now: 4),
            reason: "db-error"
        )
        XCTAssertEqual(failed.phase, .failed)
        XCTAssertTrue(engine.turnHasEnded)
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
        let trace = TurnTrace(logDir: logDir, traceDir: logDir, env: [:])
        let gitCall = DecodedToolCall(toolCallId: "tc-cancel", name: "run", summary: "Run")
        var settled = terminalObs(markdown: "Hello", completion: .complete)
        settled.stopVisible = false
        settled.remyToolCalls = [gitCall]

        let engine = TurnEngine(thoughtPrefix: "term-cancel-race", dbSettle: 0, dbCompleteSettle: 0)
        _ = engine.process(TurnEngineInput(observation: settled, obsSeq: 1, now: 1))
        let ready = engine.process(TurnEngineInput(observation: settled, obsSeq: 2, now: 2))
        XCTAssertTrue(ready.readyToFinish)
        XCTAssertEqual(engine.phase, .settling)
        XCTAssertFalse(engine.turnHasEnded)

        let controlBeforeCommit = TurnControl()
        controlBeforeCommit.cancel()
        var turnEndedBeforeCommit = 0
        let beforeCommit = coordinator.confirmAndFinalize(
            previousSample: settled,
            finalSample: settled,
            finalNow: 3,
            engine: engine,
            trace: trace,
            turnId: "cancel-before-commit",
            obsSeq: 3,
            control: controlBeforeCommit,
            recovering: false,
            dispatch: { output in
                turnEndedBeforeCommit += output.events.filter { if case .turnEnded = $0 { return true }; return false }.count
            },
            finishClientCancel: {
                let stopped = engine.markStopped(reason: "client")
                turnEndedBeforeCommit += stopped.events.filter { if case .turnEnded = $0 { return true }; return false }.count
                XCTAssertEqual(engine.phase, .stopped)
                XCTAssertTrue(stopped.events.contains {
                    if case .toolCall(let call, true, "cancelled", _, _) = $0 { return call.toolCallId == "tc-cancel" }
                    return false
                })
                return .stop("cancelled")
            },
            finishEnded: { _ in
                TestLog.fail("client cancel should win before commit")
                return .stop("end_turn")
            }
        )
        if case .finish(let outcome) = beforeCommit {
            XCTAssertEqual(outcome.stopReason, "cancelled")
        } else {
            TestLog.fail("expected finish on client cancel before commit")
        }
        XCTAssertEqual(turnEndedBeforeCommit, 1)

        let engineDispatch = TurnEngine(thoughtPrefix: "term-cancel-dispatch", dbSettle: 0, dbCompleteSettle: 0)
        _ = engineDispatch.process(TurnEngineInput(observation: settled, obsSeq: 1, now: 1))
        XCTAssertTrue(engineDispatch.process(TurnEngineInput(observation: settled, obsSeq: 2, now: 2)).readyToFinish)
        let controlDispatch = TurnControl()
        var turnEndedOnDispatch = 0
        let duringDispatch = coordinator.confirmAndFinalize(
            previousSample: settled,
            finalSample: settled,
            finalNow: 3,
            engine: engineDispatch,
            trace: trace,
            turnId: "cancel-during-dispatch",
            obsSeq: 3,
            control: controlDispatch,
            recovering: false,
            dispatch: { output in
                turnEndedOnDispatch += output.events.filter { if case .turnEnded = $0 { return true }; return false }.count
                if output.canFinish {
                    controlDispatch.cancel()
                }
            },
            finishClientCancel: {
                TestLog.fail("committed terminal must not flip to client cancel")
                return .stop("cancelled")
            },
            finishEnded: { because in
                XCTAssertEqual(because, "db-complete")
                XCTAssertTrue(engineDispatch.turnHasEnded)
                return .stop("end_turn")
            }
        )
        if case .finish(let outcome) = duringDispatch {
            XCTAssertEqual(outcome.stopReason, "end_turn")
        } else {
            TestLog.fail("expected finish with committed db-complete")
        }
        XCTAssertEqual(turnEndedOnDispatch, 1)

        let engineCandidate = TurnEngine(thoughtPrefix: "term-cancel-candidate", dbSettle: 0, dbCompleteSettle: 0)
        var candidateSample = settled
        candidateSample.remyToolCalls = [gitCall]
        _ = engineCandidate.process(TurnEngineInput(observation: candidateSample, obsSeq: 1, now: 1))
        XCTAssertTrue(engineCandidate.process(TurnEngineInput(observation: candidateSample, obsSeq: 2, now: 2)).readyToFinish)
        XCTAssertEqual(engineCandidate.phase, .settling)
        XCTAssertFalse(engineCandidate.turnHasEnded)
        let candidateStopped = engineCandidate.markStopped(reason: "client")
        XCTAssertEqual(candidateStopped.phase, .stopped)
        XCTAssertEqual(
            candidateStopped.events.filter { if case .turnEnded = $0 { return true }; return false }.count,
            1
        )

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
        var settled = terminalObs(markdown: "Alpha", completion: .complete)
        settled.stopVisible = false
        _ = engine.process(TurnEngineInput(observation: settled, obsSeq: 1, now: 1))
        XCTAssertTrue(engine.process(TurnEngineInput(observation: settled, obsSeq: 2, now: 2)).readyToFinish)
        var stoppedReflow = settled
        stoppedReflow.dbCompletion = .stopped
        stoppedReflow.wasStopped = true
        stoppedReflow.markdown = "Bravo"
        stoppedReflow.byteSize = 5
        let trace = TurnTrace(logDir: logDir, traceDir: logDir, env: [:])
        var turnEndedBeforeStable = 0
        let shiftStep = coordinator.confirmAndFinalize(
            previousSample: settled,
            finalSample: stoppedReflow,
            finalNow: 3,
            engine: engine,
            trace: trace,
            turnId: "stopped-reflow",
            obsSeq: 3,
            control: TurnControl(),
            recovering: false,
            dispatch: { output in
                turnEndedBeforeStable += output.events.filter { if case .turnEnded = $0 { return true }; return false }.count
            },
            finishClientCancel: { .stop("cancelled") },
            finishEnded: { _ in
                TestLog.fail("must not finish before stable stopped reflow")
                return .stop("end_turn")
            }
        )
        if case .continuePolling = shiftStep {
            XCTAssertEqual(turnEndedBeforeStable, 0)
        } else {
            TestLog.fail("stopped reflow must continue until stable")
        }
        _ = engine.process(TurnEngineInput(observation: stoppedReflow, obsSeq: 4, now: 4))
        var finishCalls = 0
        var turnEndedOnStable = 0
        let stableStep = coordinator.confirmAndFinalize(
            previousSample: stoppedReflow,
            finalSample: stoppedReflow,
            finalNow: 5,
            engine: engine,
            trace: trace,
            turnId: "stopped-reflow",
            obsSeq: 5,
            control: TurnControl(),
            recovering: false,
            dispatch: { output in
                turnEndedOnStable += output.events.filter { if case .turnEnded = $0 { return true }; return false }.count
            },
            finishClientCancel: { .stop("cancelled") },
            finishEnded: { because in
                finishCalls += 1
                XCTAssertEqual(because, "db-stopped")
                XCTAssertEqual(
                    TurnTerminalOutcome.fromFinishBecause(because).acpStopReason,
                    "cancelled"
                )
                return .stop(TurnTerminalOutcome.fromFinishBecause(because).acpStopReason)
            }
        )
        if case .finish(let outcome) = stableStep {
            XCTAssertEqual(outcome.stopReason, "cancelled")
        } else {
            TestLog.fail("expected cancelled finish after stable stopped reflow")
        }
        XCTAssertEqual(finishCalls, 1)
        XCTAssertEqual(turnEndedOnStable, 1)
        XCTAssertTrue(engine.emittedAnswer.contains("Bravo"), engine.emittedAnswer)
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
        prev.stopVisible = false
        prev.documentArtifacts = [DecodedDocumentArtifact(title: "Notes", dedupKey: "doc-1")]
        _ = engine.process(TurnEngineInput(observation: prev, obsSeq: 1, now: 1))
        XCTAssertTrue(engine.process(TurnEngineInput(observation: prev, obsSeq: 2, now: 2)).readyToFinish)
        var reflowed = prev
        reflowed.markdown = "Bravo"
        reflowed.byteSize = 5
        let trace = TurnTrace(logDir: logDir, traceDir: logDir, env: [:])
        var endedOnReflow = 0
        let reflowStep = coordinator.confirmAndFinalize(
            previousSample: prev,
            finalSample: reflowed,
            finalNow: 3,
            engine: engine,
            trace: trace,
            turnId: "complete-reflow",
            obsSeq: 3,
            control: TurnControl(),
            recovering: false,
            dispatch: { output in
                endedOnReflow += output.events.filter { if case .turnEnded = $0 { return true }; return false }.count
            },
            finishClientCancel: { .stop("cancelled") },
            finishEnded: { _ in
                TestLog.fail("rewrite must not end before stable confirmation")
                return .stop("end_turn")
            }
        )
        if case .continuePolling = reflowStep {
            XCTAssertEqual(endedOnReflow, 0)
        } else {
            TestLog.fail("complete reflow must defer terminal until stable")
        }
        _ = engine.process(TurnEngineInput(observation: reflowed, obsSeq: 4, now: 4))
        var richMediaOnFinish = 0
        var becauseSeen = ""
        let stableStep = coordinator.confirmAndFinalize(
            previousSample: reflowed,
            finalSample: reflowed,
            finalNow: 5,
            engine: engine,
            trace: trace,
            turnId: "complete-reflow",
            obsSeq: 5,
            control: TurnControl(),
            recovering: false,
            dispatch: { output in
                richMediaOnFinish += output.events.filter {
                    if case .documentArtifacts = $0 { return true }
                    return false
                }.count
            },
            finishClientCancel: { .stop("cancelled") },
            finishEnded: { because in
                becauseSeen = because
                return .stop("end_turn")
            }
        )
        if case .finish(let outcome) = stableStep {
            XCTAssertEqual(becauseSeen, "db-complete")
            XCTAssertEqual(outcome.stopReason, "end_turn")
            XCTAssertEqual(richMediaOnFinish, 1)
        } else {
            TestLog.fail("expected stable db-complete after reflow")
        }

        let engineStopped = TurnEngine(thoughtPrefix: "term-complete-reflow-stop", dbSettle: 0, dbCompleteSettle: 0)
        _ = engineStopped.process(TurnEngineInput(observation: reflowed, obsSeq: 1, now: 1))
        XCTAssertTrue(engineStopped.process(TurnEngineInput(observation: reflowed, obsSeq: 2, now: 2)).readyToFinish)
        var stoppedAfterReflow = reflowed
        stoppedAfterReflow.dbCompletion = .stopped
        stoppedAfterReflow.wasStopped = true
        let stoppedShift = coordinator.confirmAndFinalize(
            previousSample: reflowed,
            finalSample: stoppedAfterReflow,
            finalNow: 6,
            engine: engineStopped,
            trace: trace,
            turnId: "complete-reflow-stopped",
            obsSeq: 6,
            control: TurnControl(),
            recovering: false,
            dispatch: { _ in },
            finishClientCancel: { .stop("cancelled") },
            finishEnded: { _ in
                TestLog.fail("stopped shift after reflow must defer terminal")
                return .stop("end_turn")
            }
        )
        if case .continuePolling = stoppedShift {
        } else {
            TestLog.fail("rewrite followed by stopped must continue until stable")
        }
        _ = engineStopped.process(TurnEngineInput(observation: stoppedAfterReflow, obsSeq: 7, now: 7))
        let stoppedStep = coordinator.confirmAndFinalize(
            previousSample: stoppedAfterReflow,
            finalSample: stoppedAfterReflow,
            finalNow: 8,
            engine: engineStopped,
            trace: trace,
            turnId: "complete-reflow-stopped",
            obsSeq: 8,
            control: TurnControl(),
            recovering: false,
            dispatch: { _ in },
            finishClientCancel: { .stop("cancelled") },
            finishEnded: { because in
                XCTAssertEqual(because, "db-stopped")
                return .stop("cancelled")
            }
        )
        if case .finish(let outcome) = stoppedStep {
            XCTAssertEqual(outcome.stopReason, "cancelled")
        } else {
            TestLog.fail("rewrite followed by stopped must finish cancelled")
        }
    }

    func testDeferredToolCompletionUntilCommit() {
        let openCall = DecodedToolCall(toolCallId: "tc-defer", name: "run", summary: "Run")

        let engine = TurnEngine(thoughtPrefix: "term-defer-tools", dbSettle: 0, dbCompleteSettle: 0)
        var sample = terminalObs(markdown: "partial", completion: .stopped)
        sample.wasStopped = true
        sample.remyTaskComplete = true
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
        XCTAssertEqual(
            finished.events.filter { if case .turnEnded = $0 { return true }; return false }.count,
            1
        )

        let completeEngine = TurnEngine(thoughtPrefix: "term-defer-complete-stop", dbSettle: 0, dbCompleteSettle: 0)
        var complete = terminalObs(markdown: "Done", completion: .complete)
        complete.remyToolCalls = [openCall]
        _ = completeEngine.process(TurnEngineInput(observation: complete, obsSeq: 1, now: 1))
        XCTAssertFalse(completeEngine.process(TurnEngineInput(observation: complete, obsSeq: 2, now: 2)).events.contains {
            if case .toolCall(_, true, "completed", _, _) = $0 { return true }
            return false
        })
        var stopped = complete
        stopped.dbCompletion = .stopped
        stopped.wasStopped = true
        let stoppedFinish = completeEngine.finish(TurnEngineInput(observation: stopped, obsSeq: 3, now: 3, commitFinal: true))
        XCTAssertEqual(stoppedFinish.phase, .stopped)
        XCTAssertEqual(
            stoppedFinish.events.filter { if case .turnEnded = $0 { return true }; return false }.count,
            1
        )
        XCTAssertTrue(stoppedFinish.events.contains {
            if case .toolCall(let call, true, "cancelled", _, _) = $0 { return call.toolCallId == "tc-defer" }
            return false
        })

        let streamEngine = TurnEngine(thoughtPrefix: "term-defer-stream-stop", dbSettle: 0, dbCompleteSettle: 0)
        var streaming = terminalObs(markdown: "Streaming", completion: .streaming)
        streaming.stopVisible = true
        streaming.remyToolCalls = [openCall]
        XCTAssertFalse(streamEngine.process(TurnEngineInput(observation: streaming, obsSeq: 1, now: 1)).events.contains {
            if case .toolCall(_, true, "completed", _, _) = $0 { return true }
            return false
        })
        let stoppedStream = streamEngine.markStopped(reason: "client")
        XCTAssertEqual(
            stoppedStream.events.filter { if case .turnEnded = $0 { return true }; return false }.count,
            1
        )
        XCTAssertTrue(stoppedStream.events.contains {
            if case .toolCall(let call, true, "cancelled", _, _) = $0 { return call.toolCallId == "tc-defer" }
            return false
        })

        let remyEngine = TurnEngine(thoughtPrefix: "term-defer-remy", dbSettle: 0, dbCompleteSettle: 0)
        var remy = terminalObs(markdown: "Still going", completion: .streaming)
        remy.stopVisible = true
        remy.remyTaskComplete = true
        remy.remyToolCalls = [openCall]
        let unstable = remyEngine.process(TurnEngineInput(observation: remy, obsSeq: 1, now: 1))
        XCTAssertFalse(unstable.readyToFinish)
        XCTAssertFalse(unstable.events.contains {
            if case .toolCall(_, true, "completed", _, _) = $0 { return true }
            return false
        })
        var completeRemy = remy
        completeRemy.dbCompletion = .complete
        completeRemy.stopVisible = false
        _ = remyEngine.process(TurnEngineInput(observation: completeRemy, obsSeq: 2, now: 2))
        XCTAssertTrue(remyEngine.process(TurnEngineInput(observation: completeRemy, obsSeq: 3, now: 3)).readyToFinish)
        let committed = remyEngine.finish(TurnEngineInput(observation: completeRemy, obsSeq: 4, now: 4, commitFinal: true))
        XCTAssertEqual(committed.phase, .complete)
        XCTAssertEqual(
            committed.events.filter { if case .turnEnded = $0 { return true }; return false }.count,
            1
        )
        XCTAssertTrue(committed.events.contains {
            if case .toolCall(let call, true, "completed", _, _) = $0 { return call.toolCallId == "tc-defer" }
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

    func testEmitPresentedStopsAndSkipsCountersOnPartialWrite() throws {
        final class PartialAfterOneTransport: AcpTransport {
            private(set) var closed = false
            private(set) var notifyCalls = 0
            var failAtCall: Int
            init(failAtCall: Int) { self.failAtCall = failAtCall }
            var outputClosed: Bool { closed }
            func readMessage() -> [String: Any]? { nil }
            func deliverIfResponse(_ message: [String: Any]) -> Bool { false }
            @discardableResult func respond(id: Any, result: Any) -> FrameWriteResult { closed ? .notWritten : .complete }
            @discardableResult func respondError(id: Any, code: Int, message: String) -> FrameWriteResult { closed ? .notWritten : .complete }
            @discardableResult func respondError(id: Any, code: Int, message: String, data: [String: Any]?) -> FrameWriteResult { closed ? .notWritten : .complete }
            @discardableResult func notify(method: String, params: [String: Any]) -> FrameWriteResult {
                notifyCalls += 1
                if notifyCalls >= failAtCall {
                    closed = true
                    return .partial
                }
                return .complete
            }
            func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval) -> [String: Any]? { nil }
            func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval, control: TurnControl?, onWritten: (() -> Void)?) -> [String: Any]? {
                return nil
            }
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("p08-emit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let transport = PartialAfterOneTransport(failAtCall: 2)
        let log = TurnLog(environment: [:], directory: dir.path)
        let trace = TurnTrace(logDir: dir.path, traceDir: dir.path, env: ["GEMINI_TASK_ACP_TRACE_CONTENT": "1"])
        trace.begin(sessionId: "s", chatUUID: "c", prompt: "p", turnId: "t-partial", clientAdapter: "generic")
        var counters = TurnDispatchCounters()
        let emitter = TurnEventEmitter(transport: transport, turnLog: log)
        let presented = PresenterOutput(
            events: [
                .answer(text: "first", messageId: "m1", reflowed: false, cumulativeLen: 5),
                .answer(text: "second", messageId: "m1", reflowed: true, cumulativeLen: 11),
                .answer(text: "third", messageId: "m1", reflowed: false, cumulativeLen: 16),
            ],
            decisions: []
        )
        emitter.emitPresented(
            presented, presenterClientID: "generic", sessionId: "s",
            turnId: "t-partial", obsSeq: 1, trace: trace, counters: &counters
        )
        XCTAssertEqual(transport.notifyCalls, 2)
        XCTAssertEqual(counters.answerChunks, 1)
        XCTAssertEqual(counters.reflows, 0)
        XCTAssertEqual(trace.answerChunks, 1)
        XCTAssertEqual(trace.reflows, 0)
    }

    func testTurnExecutorResultEvidenceAndTransportClosed() throws {
        final class EvidenceDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.01
            let fastPollInterval: TimeInterval = 0.01
            var evidence: TurnResultEvidence
            var markdown: String
            var stopCalled = 0
            init(evidence: TurnResultEvidence, markdown: String) {
                self.evidence = evidence
                self.markdown = markdown
            }
            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String { "chat-p08" }
            func observation(chatUUID: String) -> TurnObservation {
                TurnObservation(
                    markdown: markdown,
                    stopVisible: false,
                    byteSize: max(1, markdown.utf8.count),
                    error: evidence == .none ? nil : "synthetic",
                    replyFromDB: true,
                    origin: .assistant,
                    dbDiagnostic: "res=\(evidence)",
                    dbCompletion: .unknown,
                    remyToolCalls: [DecodedToolCall(toolCallId: "tc-1", name: "shell", summary: "", explanation: "run", action: "", toolCallType: 0)],
                    resultEvidence: evidence
                )
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult { .failure("not-implemented") }
            func stopConversation(chatUUID: String) -> Bool { stopCalled += 1; return true }
            func stopSelectedConversation(chatUUID: String) -> Bool { stopCalled += 1; return false }
            func lastStopEvidence() -> StopTurnEvidence? {
                stopCalled > 0 ? StopTurnEvidence(outcome: .axPressedUnconfirmed, stopConfirmed: false, axPressed: true) : nil
            }
        }

        for (evidence, expectedCode) in [
            (TurnResultEvidence.failed, TurnTerminalOutcome.outcomeFailedCode),
            (TurnResultEvidence.unknown, TurnTerminalOutcome.outcomeUnknownCode),
        ] {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("p08-exec-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let driver = EvidenceDriver(evidence: evidence, markdown: "partial body")
            let transport = RecordingTransport()
            let sessions = SessionStore(directory: dir, environment: [:])
            let server = AcpSessionServer(
                driver: driver, sessions: sessions, mock: false, transport: transport,
                environment: ["GEMINI_TASK_ACP_STATE_DIR": dir.path, "GEMINI_TASK_ACP_LOG_DIR": dir.path]
            )
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1, "clientInfo": ["name": "zed"]]])
            server.handle(["jsonrpc": "2.0", "id": 2, "method": "session/new", "params": ["cwd": dir.path, "mcpServers": []]])
            let sid = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
            server.handle(["jsonrpc": "2.0", "id": 3, "method": "session/prompt", "params": ["sessionId": sid, "prompt": [["type": "text", "text": "go"]]]])
            let resp = transport.waitForResponse(id: 3, timeout: 4.0)
            let errObj = resp?["error"] as? [String: Any]
            XCTAssertEqual(errObj?["code"] as? Int, -32603)
            let data = errObj?["data"] as? [String: Any]
            XCTAssertEqual(data?["code"] as? String, expectedCode)
            XCTAssertEqual(data?["partial"] as? Bool, true)
            if evidence == .unknown {
                XCTAssertEqual(driver.stopCalled, 1)
                XCTAssertEqual(data?["stopConfirmed"] as? Bool, false)
                XCTAssertEqual(sessions.get(sid)?.unsettledTurn?.kind, .stopUnconfirmed)
            } else {
                XCTAssertEqual(driver.stopCalled, 0)
                XCTAssertNil(sessions.get(sid)?.unsettledTurn)
            }
            XCTAssertTrue(transport.recordedMessageText().contains("partial body"))
            let failedTool = transport.recordedUpdates().contains { item in
                let update = (item["params"] as? [String: Any])?["update"] as? [String: Any]
                return update?["toolCallId"] as? String == "tc-1" && update?["status"] as? String == "failed"
            }
            XCTAssertTrue(failedTool, "open tool must close as failed on \(evidence)")
        }
    }

    func testP08ReviewRegressions() throws {
        // 1. P0-3: First-frame write failure must leave counters.hasPartialOutput == false.
        final class FailFirstTransport: AcpTransport {
            private(set) var closed = false
            var outputClosed: Bool { closed }
            func readMessage() -> [String: Any]? { nil }
            func deliverIfResponse(_ message: [String: Any]) -> Bool { false }
            @discardableResult func respond(id: Any, result: Any) -> FrameWriteResult { .notWritten }
            @discardableResult func respondError(id: Any, code: Int, message: String) -> FrameWriteResult { .notWritten }
            @discardableResult func respondError(id: Any, code: Int, message: String, data: [String: Any]?) -> FrameWriteResult { .notWritten }
            @discardableResult func notify(method: String, params: [String: Any]) -> FrameWriteResult {
                closed = true
                return .partial
            }
            func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval) -> [String: Any]? { nil }
            func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval, control: TurnControl?, onWritten: (() -> Void)?) -> [String: Any]? {
                control?.markOutputClosed()
                closed = true
                return nil
            }
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("p08-r2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = TurnLog(environment: [:], directory: dir.path)
        let trace = TurnTrace(logDir: dir.path, traceDir: dir.path, env: [:])
        let failFirst = FailFirstTransport()
        var counters = TurnDispatchCounters()
        let emitter = TurnEventEmitter(transport: failFirst, turnLog: log)
        emitter.emitPresented(
            PresenterOutput(events: [
                .answer(text: "boom", messageId: "m1", reflowed: false, cumulativeLen: 4),
                .image(markdownText: nil, imageDataBase64: "AA==", mimeType: "image/png", renderMode: "acp_image_block", imageKey: "k1", byteSize: 1, messageId: "m1", obsSeq: 1),
            ], decisions: []),
            presenterClientID: "generic", sessionId: "s", turnId: "t", obsSeq: 1, trace: trace, counters: &counters
        )
        XCTAssertFalse(counters.hasPartialOutput)
        XCTAssertEqual(counters.answerChunks, 0)
        XCTAssertEqual(counters.imageChunks, 0)

        // 2. P0-1: clickToolCard pre-click DB reread seeing .failed invokes finishResultEvidence with refreshed frame and zero clicks.
        final class RereadFailDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.01
            let fastPollInterval: TimeInterval = 0.01
            var clicks = 0
            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String { "c" }
            func observation(chatUUID: String) -> TurnObservation {
                TurnObservation(
                    markdown: "refreshed-tail",
                    stopVisible: false,
                    byteSize: 14,
                    error: "failed",
                    replyFromDB: true,
                    origin: .assistant,
                    dbDiagnostic: "res=failed",
                    dbCompletion: .unknown,
                    resultEvidence: .failed
                )
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
                clicks += 1
                return .failure("should-not-click")
            }
            func stopConversation(chatUUID: String) -> Bool { true }
        }
        let rereadDriver = RereadFailDriver()
        let flow = TurnPermissionFlow(driver: rereadDriver, transport: PermissionAllowTransport(), turnLog: log, recorder: TurnTraceRecorder(turnLog: log))
        let approval = ApprovalRequest(kind: "tool", title: "Run?", target: "ls", identity: "a1", allowLabel: "Allow", denyLabel: "Deny")
        var perms = PermissionGate()
        var clickCoord = ApprovalClickCoordinator(policy: ApprovalClickRetryPolicy(maxPollRounds: 2, pollBackoff: 0.01, intraRoundAttempts: 2, intraRoundDelay: 0.01))
        var seenRefreshed: TurnObservation?
        var clickFailCalled = false
        let sample = TurnObservation(markdown: "old", stopVisible: true, byteSize: 3, approval: approval, replyFromDB: true, origin: .assistant)
        let step = flow.handleApprovalPoll(
            approval: approval, sample: sample, sessionId: "s", chatUUID: "c", turnId: "t", obsSeq: 1,
            turnDeadline: nil, trace: trace, control: TurnControl(), permissions: &perms, approvalClick: &clickCoord,
            finishClientCancel: { .stop("cancelled") },
            finishPermissionCancel: { .stop("cancelled") },
            failPermissionClick: { _ in clickFailCalled = true; return .failure("click-fail") },
            finishResultEvidence: { obs in seenRefreshed = obs; return .failure("ev", data: ["code": "GEMINI_TURN_FAILED"]) }
        )
        XCTAssertEqual(rereadDriver.clicks, 0)
        XCTAssertFalse(clickFailCalled)
        XCTAssertEqual(seenRefreshed?.markdown, "refreshed-tail")
        if case .finish(let outcome) = step {
            XCTAssertEqual(outcome.errorData?["code"] as? String, "GEMINI_TURN_FAILED")
        } else {
            XCTFail("expected .finish from result evidence")
        }

        // 3. P0-2: Output close during requestPermission routes to finishDeliveryClosed, never cancelled.
        let closedFlow = TurnPermissionFlow(driver: rereadDriver, transport: FailFirstTransport(), turnLog: log, recorder: TurnTraceRecorder(turnLog: log))
        var perms2 = PermissionGate()
        var clickCoord2 = ApprovalClickCoordinator(policy: ApprovalClickRetryPolicy(maxPollRounds: 1, pollBackoff: 0, intraRoundAttempts: 1, intraRoundDelay: 0))
        var closedCalled = false
        var cancelCalled = false
        let closedStep = closedFlow.handleApprovalPoll(
            approval: approval, sample: sample, sessionId: "s", chatUUID: "c", turnId: "t2", obsSeq: 1,
            turnDeadline: nil, trace: trace, control: TurnControl(), permissions: &perms2, approvalClick: &clickCoord2,
            finishClientCancel: { cancelCalled = true; return .stop("cancelled") },
            finishPermissionCancel: { cancelCalled = true; return .stop("cancelled") },
            failPermissionClick: { _ in .failure("click-fail") },
            finishDeliveryClosed: { closedCalled = true; return .failure("closed", data: ["reason": "transport-closed"]) }
        )
        XCTAssertTrue(closedCalled)
        XCTAssertFalse(cancelCalled)
        if case .finish(let outcome) = closedStep {
            XCTAssertEqual(outcome.errorData?["reason"] as? String, "transport-closed")
        } else {
            XCTFail("expected .finish from delivery closed")
        }

        // 4. P0-2 / P2-1: TurnFinalizationCoordinator routes to finishDeliveryClosed when dispatch closes output.
        let finCoord = TurnFinalizationCoordinator(turnLog: log, recorder: TurnTraceRecorder(turnLog: log))
        let finEngine = TurnEngine(dbSettle: 0, dbCompleteSettle: 0)
        let finSample = terminalObs(markdown: "Done", completion: .complete)
        let finControl = TurnControl()
        var finClosed = false
        var finCancel = false
        var finEnded = false
        let finStep = finCoord.confirmAndFinalize(
            previousSample: finSample, finalSample: finSample, finalNow: 1,
            engine: finEngine, trace: trace, turnId: "t-fin", obsSeq: 1, control: finControl, recovering: false,
            dispatch: { _ in finControl.markOutputClosed() },
            finishClientCancel: { finCancel = true; return .stop("cancelled") },
            finishDeliveryClosed: { finClosed = true; return .failure("closed", data: ["reason": "transport-closed"]) },
            finishEnded: { _ in finEnded = true; return .stop("end_turn") }
        )
        XCTAssertTrue(finClosed)
        XCTAssertFalse(finCancel)
        XCTAssertFalse(finEnded)
        if case .finish(let outcome) = finStep {
            XCTAssertEqual(outcome.errorData?["reason"] as? String, "transport-closed")
        } else {
            XCTFail("expected .finish from finalization delivery closed")
        }

        // 5. P1-1 (rereview): TurnSubmissionCoordinator after submit succeeds with outputClosed returns delivery failure, never cancelled.
        final class CloseOnSubmitDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.01
            let fastPollInterval: TimeInterval = 0.01
            let control: TurnControl
            init(control: TurnControl) { self.control = control }
            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                control.markOutputClosed()
                return "chat-post-submit"
            }
            func observation(chatUUID: String) -> TurnObservation {
                TurnObservation(markdown: "", stopVisible: false, byteSize: 0)
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult { .failure("na") }
            func stopConversation(chatUUID: String) -> Bool { true }
        }
        final class NoopSubmitHost: TurnExecutionHost {
            func currentAdapter() -> ClientAdapter { GenericClientAdapter() }
            func beginTurnLifecycle(sessionId: String) {}
            func recordTurnChatUUID(sessionId: String, chatUUID: String) {}
            func completeTurnLifecycle(sessionId: String) -> (shouldRelease: Bool, trackedChatUUID: String) { (false, "") }
        }
        let subControl = TurnControl()
        let subStore = SessionStore(directory: dir.appendingPathComponent("sub"), environment: [:])
        let subRecord = SessionRecord(sessionId: "s-sub", chatUUID: "", cwd: dir.path, model: "Neon", title: "", createdAt: 1, updatedAt: 1, turnCount: 0)
        _ = subStore.upsert(subRecord)
        let subCoord = TurnSubmissionCoordinator(driver: CloseOnSubmitDriver(control: subControl), sessions: subStore, turnLog: log, recorder: TurnTraceRecorder(turnLog: log))
        let subRes = subCoord.submit(host: NoopSubmitHost(), record: subRecord, text: "hi", control: subControl, adapter: nil, attachments: [], unhandledPromptBlocks: [], environment: [:])
        if case .finished(let outcome) = subRes {
            XCTAssertNil(outcome.stopReason)
            XCTAssertEqual(outcome.errorData?["reason"] as? String, "transport-closed")
            XCTAssertEqual(outcome.errorData?["code"] as? String, TurnTerminalOutcome.outcomeFailedCode)
        } else {
            XCTFail("expected .finished delivery failure after post-submit outputClosed")
        }

        // 6. P1-2 (rereview): Screen-lock wait woken by outputClosed routes to finishDeliveryClosed, never cancelled.
        final class ScreenLockCloseDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.01
            let fastPollInterval: TimeInterval = 0.01
            let approval: ApprovalRequest
            init(approval: ApprovalRequest) { self.approval = approval }
            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String { "c" }
            func observation(chatUUID: String) -> TurnObservation {
                TurnObservation(markdown: "old", stopVisible: true, byteSize: 3, approval: approval, replyFromDB: true, origin: .assistant)
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
                .failure("screen-locked")
            }
            func stopConversation(chatUUID: String) -> Bool { true }
        }
        let lockControl = TurnControl()
        var lockClosed = false
        var lockCancel = false
        let lockFlow = TurnPermissionFlow(
            driver: ScreenLockCloseDriver(approval: approval),
            transport: PermissionAllowTransport(),
            turnLog: log,
            recorder: TurnTraceRecorder(turnLog: log),
            screenLockedCheck: { true },
            screenLockWaitCap: 5,
            screenLockPollInterval: 0.05
        )
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
            lockControl.markOutputClosed()
        }
        var lockPerms = PermissionGate()
        var lockClickCoord = ApprovalClickCoordinator(policy: ApprovalClickRetryPolicy(maxPollRounds: 2, pollBackoff: 0.01, intraRoundAttempts: 1, intraRoundDelay: 0.01))
        let lockStep = lockFlow.handleApprovalPoll(
            approval: approval, sample: sample, sessionId: "s", chatUUID: "c", turnId: "t-lock", obsSeq: 1,
            turnDeadline: nil, trace: trace, control: lockControl, permissions: &lockPerms, approvalClick: &lockClickCoord,
            finishClientCancel: { lockCancel = true; return .stop("cancelled") },
            finishPermissionCancel: { lockCancel = true; return .stop("cancelled") },
            failPermissionClick: { _ in .failure("click-fail") },
            finishDeliveryClosed: { lockClosed = true; return .failure("closed", data: ["reason": "transport-closed"]) }
        )
        XCTAssertTrue(lockClosed)
        XCTAssertFalse(lockCancel)
        if case .finish(let outcome) = lockStep {
            XCTAssertEqual(outcome.errorData?["reason"] as? String, "transport-closed")
        } else {
            XCTFail("expected .finish from screen-lock delivery closed")
        }
    }

    func testStallWatchdogRetryingIgnoresBrowserWait() {
        var now = 0.0
        var watchdog = TurnStallWatchdog(timeout: 5, clock: { now })
        var row = TurnObservation(markdown: "", stopVisible: true, byteSize: 0, origin: .assistant)
        row.resultEvidence = .retrying
        row.browserWaitingForUser = true
        row.waitingForInput = true
        XCTAssertNil(watchdog.observe(row))
        now = 6
        XCTAssertNotNil(watchdog.observe(row))
    }

    func testTurnExecutorNoUserRowThenRetryingExhaustedStopsOnce() throws {
        final class NoUserThenRetryDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.001
            let fastPollInterval: TimeInterval = 0.001
            private var polls = 0
            var stopSelectedCalls = 0
            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                existingChatUUID.isEmpty ? "c-retry-nouser" : existingChatUUID
            }
            func observation(chatUUID: String) -> TurnObservation {
                polls += 1
                if polls == 1 {
                    return TurnObservation(
                        markdown: "",
                        stopVisible: false,
                        byteSize: 0,
                        replyFromDB: true,
                        dbDiagnostic: "no-user-row"
                    )
                }
                return TurnObservation(
                    markdown: "",
                    stopVisible: false,
                    byteSize: 0,
                    replyFromDB: true,
                    origin: .assistant,
                    dbDiagnostic: "res=retrying",
                    resultEvidence: .retrying
                )
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
                .failure("skip")
            }
            func stopConversation(chatUUID: String) -> Bool { true }
            func stopSelectedConversation(chatUUID: String) -> Bool { stopSelectedCalls += 1; return true }
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("retry-nouser-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let driver = NoUserThenRetryDriver()
        let transport = RecordingTransport()
        let sessions = SessionStore(directory: dir, environment: [:])
        let server = AcpSessionServer(
            driver: driver,
            sessions: sessions,
            mock: false,
            transport: transport,
            environment: [
                "GEMINI_TASK_ACP_STATE_DIR": dir.path,
                "GEMINI_TASK_ACP_LOG_DIR": dir.path,
                "GEMINI_TASK_ACP_RESULT_RETRY_TIMEOUT": "0.05",
            ]
        )
        server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1, "clientInfo": ["name": "zed"]]])
        server.handle(["jsonrpc": "2.0", "id": 2, "method": "session/new", "params": ["cwd": dir.path, "mcpServers": []]])
        let sid = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
        server.handle(["jsonrpc": "2.0", "id": 3, "method": "session/prompt", "params": ["sessionId": sid, "prompt": [["type": "text", "text": "go"]]]])
        let resp = transport.waitForResponse(id: 3, timeout: 4.0)
        let data = (resp?["error"] as? [String: Any])?["data"] as? [String: Any]
        XCTAssertEqual(data?["reason"] as? String, "db-retry-exhausted")
        XCTAssertEqual(driver.stopSelectedCalls, 1)
    }

    func testTurnExecutorRetryingExhaustedWithBrowserWait() throws {
        final class RetryingDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.001
            let fastPollInterval: TimeInterval = 0.001
            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                existingChatUUID
            }
            func observation(chatUUID: String) -> TurnObservation {
                var sample = TurnObservation(
                    markdown: "",
                    stopVisible: false,
                    byteSize: 0,
                    replyFromDB: true,
                    origin: .assistant,
                    dbDiagnostic: "res=retrying",
                    resultEvidence: .retrying
                )
                sample.browserWaitingForUser = true
                sample.waitingForInput = true
                return sample
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
                .failure("skip")
            }
            func stopConversation(chatUUID: String) -> Bool { true }
            func stopSelectedConversation(chatUUID: String) -> Bool { true }
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("retry-exhaust-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let transport = RecordingTransport()
        let sessions = SessionStore(directory: dir, environment: [:])
        let env: [String: String] = [
            "GEMINI_TASK_ACP_STATE_DIR": dir.path,
            "GEMINI_TASK_ACP_LOG_DIR": dir.path,
            "GEMINI_TASK_ACP_RESULT_RETRY_TIMEOUT": "0.05",
        ]
        let server = AcpSessionServer(
            driver: RetryingDriver(),
            sessions: sessions,
            mock: false,
            transport: transport,
            environment: env
        )
        server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1, "clientInfo": ["name": "zed"]]])
        server.handle(["jsonrpc": "2.0", "id": 2, "method": "session/new", "params": ["cwd": dir.path, "mcpServers": []]])
        let sid = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
        let started = Date()
        server.handle(["jsonrpc": "2.0", "id": 3, "method": "session/prompt", "params": ["sessionId": sid, "prompt": [["type": "text", "text": "go"]]]])
        let resp = transport.waitForResponse(id: 3, timeout: 4.0)
        XCTAssertTrue(Date().timeIntervalSince(started) < 2.0)
        let data = (resp?["error"] as? [String: Any])?["data"] as? [String: Any]
        XCTAssertEqual(data?["reason"] as? String, "db-retry-exhausted")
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