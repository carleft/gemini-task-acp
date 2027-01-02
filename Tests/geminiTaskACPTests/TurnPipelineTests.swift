import ApplicationServices
import Foundation

final class TurnPipelineTests {
    func runAll() throws {
        testStallConfiguration()
        testStallWindowsAndNoise()
        testStallProgressAndConfirmation()
        testStallWaitsAndRecovery()
        testShortStallTimeoutRespectsEngineWindows()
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
        testUnresolvedConsentBlockConvergesAndFailsOpenToolCalls()
        testBlockedThenPendingActionCardWithinGraceUsesPermissionFlow()
        testUnresolvedConsentBlockResetsGraceOnProgressAndHandlesCancel()
        testBrowserWaitingForUserDoesNotConvergeAsConsentBlock()
        testF52ElicitationTakesPriorityOverUnresolvedConsentBlock()
        testControlPlaneTruncatedStoppedAllowsReadyToFinish()
        testControlPlaneTruncatedBlocksReadyToFinish()
        testStickyConsentBlockWithRunningGoalDoesNotConverge()
        testConfirmReadMaterialChangePreventsPrematureConsentFinish()
        testApprovalFlickerWithTrailingRowPKChangeReattachesLedger()
        testFallbackToolCallFailurePreservesIDTitleAndShowsFailureReason()
        testMixedOpenAndCompletedToolsIdempotentFinishAndTimeout()
        testHostLevelConsentSkipsPermissionRequestAndPassesThroughReply()
        testHostLevelConsentConvergenceTimeoutEndsCleanlyWithStructuredReason()
        testUnexpectedSecondaryDialogCancelNotFoundConvergesWithoutRetry()
        testSameApprovalNewReplyTextDoesNotClearConvergenceAndSettlesCleanly()
        testNormalSuccessClickStuckBlockedConvergesAndTimesOut()
        testCrossCardSwitchClearsOldConvergenceAndRetry()
        testPermissionConvergenceTimeoutBoundaries()
        testDefensiveCancelledUnexpectedDialogEndToEnd()
        testPostClickReplySettledEndToEndWithActiveApproval()
        testHostLevelDenyRetryKeepsAllowFalseAndSkipsPermissionRequest()
        testUnexpectedDialogUntouchedConvergesAndTimesOut()
        testTurnTraceRecorderLogsRedactedPermissionClickFields()
        testPostClickConvergenceTotalCapAndJitterRegression()
        testHostLevelDenyBlindIDBlockedDoesNotRetryInfinitely()
        testHostLevelDenyPostClickAXDeclinedFastSettles()
        testHostLevelDenyPostClickAXStopVisibleWaitsForReply()
        testHostLevelDenyPostClickAXFastSettleEndToEnd()
        testPostClickConvergenceCalmPeriodReset()
        testPostClickProbeSecondaryDialogOutcomes()
        testMaybeBeginConvergencePreservesInitialSecondaryDialogOutcome()
        testPostClickProbeSecondaryDialogChangeLogsOnce()
        testRetryClickHostLevelDenyBlindIDBlockedDoesNotRetry()
        testBareBlockedGoalWithoutToolConsentDoesNotTriggerUnresolvedConsentBlock()
        testBlockedGoalWithToolConsentBlockStillTriggersUnresolvedConsentBlock()
        testP04ApprovalNilFlickerRetainsSinglePromptAndClick()
        testP04UncertainCannotCompleteClickSingleResolveWithProductionPolicy()
        testPermissionClickFailureOutcomeRegistersStopUnconfirmedKind()
        testP04DirectCardFlickerABAAndLedgerMatrix()
        testP07UnknownBaselineDefersWithoutAXExport()
        testP07MissingSlotKeySkipsAXExport()
        testP07SupportsAXFalseNeverCallsExport()
        testP07InlineBytesBypassExportDriver()
        testP07IncompleteImageSettlesOnlyAfterConfirmation()
        testP07FailurePhaseFlushesPendingWithoutExportRetry()
        testP07ExportDeadlineSkipsDriverCall()
        testP07AddressChatMismatchSkipsExport()
        testP07BelowBaselineSkipsExport()
        testP07SettledRetrySkipsAlreadyAttemptedExport()
        testBackupAlertRunnerGuardsAndMidTurnRecovery()
    }

    func testPermissionClickFailureOutcomeRegistersStopUnconfirmedKind() {
        let evidence = StopTurnEvidence(outcome: .axPressedUnconfirmed, stopConfirmed: false, axPressed: true)
        let detail =
            "permission click failed (host-level-deny-blind-id-blocked); please handle it manually in Gemini.app"
        let data = TurnIsolationCoordinator.attachStopUnconfirmedData(to: nil, evidence: evidence)
        let outcome = TurnExecutor.TurnOutcome.failure(detail, data: data)
        XCTAssertEqual(
            TurnIsolationCoordinator.registrationKind(outcome: outcome, evidence: evidence, sendAttempted: true),
            .stopUnconfirmed
        )
        XCTAssertTrue(outcome.failure?.contains("host-level-deny-blind-id-blocked") == true)
        XCTAssertEqual(outcome.errorData?["code"] as? String, "STOP_UNCONFIRMED")
    }

    func testP04ApprovalNilFlickerRetainsSinglePromptAndClick() {
        let approval = ApprovalRequest(
            kind: "tool",
            title: "Run?",
            target: "echo hi",
            identity: "db-action-card:flicker",
            stableIdentity: "db-action-card:flicker",
            allowLabel: "Allow once",
            denyLabel: "Cancel"
        )
        let driver = ScriptPermissionDriver(approval: approval, approvalPolls: 3)
        driver.resolveScript = { _ in .success }
        let transport = RecordingPermissionTransport()
        let logDir = FileManager.default.temporaryDirectory.appendingPathComponent("p04-flicker-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: logDir) }
        let log = TurnLog(environment: [:], directory: logDir)
        let flow = TurnPermissionFlow(
            driver: driver,
            transport: transport,
            turnLog: log,
            recorder: TurnTraceRecorder(turnLog: log)
        )
        let trace = TurnTrace(logDir: logDir, traceDir: logDir, env: [:])
        let sample = TurnObservation(
            thoughtText: "",
            markdown: "partial",
            stopVisible: true,
            byteSize: 7,
            approval: approval,
            blocksFinish: true,
            replyFromDB: true,
            origin: .assistant,
            dbCompletion: .streaming,
            latestRowPK: 10
        )
        var permissions = PermissionGate()
        var approvalClick = ApprovalClickCoordinator(policy: .instant)
        let control = TurnControl()
        let first = flow.handleApprovalPoll(
            approval: approval,
            sample: sample,
            sessionId: "s",
            chatUUID: "c",
            turnId: "t",
            obsSeq: 1,
            turnDeadline: nil,
            trace: trace,
            control: control,
            permissions: &permissions,
            approvalClick: &approvalClick,
            finishClientCancel: { .stop("cancelled") },
            finishPermissionCancel: { .stop("cancelled") },
            failPermissionClick: { .failure($0) }
        )
        if case .finish = first { return XCTFail("expected continue after first click") }
        XCTAssertEqual(transport.permissionRequestCount, 1)
        XCTAssertEqual(driver.resolveCallCount, 1)
        XCTAssertNotNil(approvalClick.convergence)
        approvalClick.noteCardHidden()
        permissions.cardHidden()
        let second = flow.handleApprovalPoll(
            approval: approval,
            sample: sample,
            sessionId: "s",
            chatUUID: "c",
            turnId: "t",
            obsSeq: 2,
            turnDeadline: nil,
            trace: trace,
            control: control,
            permissions: &permissions,
            approvalClick: &approvalClick,
            finishClientCancel: { .stop("cancelled") },
            finishPermissionCancel: { .stop("cancelled") },
            failPermissionClick: { .failure($0) }
        )
        if case .finish = second { return XCTFail("flicker should resume convergence") }
        XCTAssertEqual(transport.permissionRequestCount, 1)
        XCTAssertEqual(driver.resolveCallCount, 1)
        XCTAssertNotNil(approvalClick.convergence)
    }

    func testP04UncertainCannotCompleteClickSingleResolveWithProductionPolicy() {
        let approval = ApprovalRequest(
            kind: "tool",
            title: "Run?",
            target: "ls",
            identity: "db-action-card:uncertain",
            stableIdentity: "db-action-card:uncertain",
            allowLabel: "Allow once",
            denyLabel: "Cancel"
        )
        let driver = ScriptPermissionDriver(approval: approval, approvalPolls: 3)
        driver.resolveScript = { _ in
            ToolCardResolveResult(
                ok: false,
                reason: "ax-press-failed:axErr=\(AXError.cannotComplete.rawValue)",
                pressAttempted: true
            )
        }
        let transport = RecordingPermissionTransport()
        let logDir = FileManager.default.temporaryDirectory.appendingPathComponent("p04-uncertain-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: logDir) }
        let log = TurnLog(environment: [:], directory: logDir)
        let flow = TurnPermissionFlow(
            driver: driver,
            transport: transport,
            turnLog: log,
            recorder: TurnTraceRecorder(turnLog: log)
        )
        let trace = TurnTrace(logDir: logDir, traceDir: logDir, env: [:])
        let sample = TurnObservation(
            thoughtText: "",
            markdown: "partial",
            stopVisible: true,
            byteSize: 7,
            approval: approval,
            blocksFinish: true,
            replyFromDB: true,
            origin: .assistant,
            dbCompletion: .streaming,
            latestRowPK: 12
        )
        var permissions = PermissionGate()
        var approvalClick = ApprovalClickCoordinator(policy: .production)
        _ = flow.handleApprovalPoll(
            approval: approval,
            sample: sample,
            sessionId: "s",
            chatUUID: "c",
            turnId: "t",
            obsSeq: 1,
            turnDeadline: nil,
            trace: trace,
            control: TurnControl(),
            permissions: &permissions,
            approvalClick: &approvalClick,
            finishClientCancel: { .stop("cancelled") },
            finishPermissionCancel: { .stop("cancelled") },
            failPermissionClick: { .failure($0) }
        )
        XCTAssertEqual(transport.permissionRequestCount, 1)
        XCTAssertEqual(driver.resolveCallCount, 1)
        XCTAssertEqual(approvalClick.convergence?.isUncertainClick, true)
    }

    func testP04DirectCardFlickerABAAndLedgerMatrix() {
        let toolCall = DecodedToolCall(toolCallId: "tc-p04", name: "run", summary: "run")
        func sample(
            for approval: ApprovalRequest?,
            markdown: String = "partial",
            origin: TurnObservationOrigin = .assistant,
            rowPK: Int64 = 10
        ) -> TurnObservation {
            TurnObservation(
                thoughtText: "",
                markdown: markdown,
                stopVisible: true,
                byteSize: markdown.count,
                approval: approval,
                blocksFinish: approval != nil,
                replyFromDB: true,
                origin: origin,
                dbCompletion: .streaming,
                activityBlockCount: 2,
                latestRowPK: rowPK,
                remyToolCalls: [toolCall]
            )
        }
        func makeFlow(driver: AgentDriver, transport: RecordingPermissionTransport) -> (
            TurnPermissionFlow,
            TurnTrace,
            TurnLog
        ) {
            let logDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("p04-ledger-\(UUID().uuidString)").path
            let log = TurnLog(environment: [:], directory: logDir)
            let trace = TurnTrace(logDir: logDir, traceDir: logDir, env: [:])
            let flow = TurnPermissionFlow(
                driver: driver,
                transport: transport,
                turnLog: log,
                recorder: TurnTraceRecorder(turnLog: log)
            )
            return (flow, trace, log)
        }
        let commonHandlers = (
            finishClientCancel: { TurnExecutor.TurnOutcome.stop("cancelled") },
            finishPermissionCancel: { TurnExecutor.TurnOutcome.stop("cancelled") },
            failPermissionClick: { TurnExecutor.TurnOutcome.failure($0) }
        )

        let approvalA = ApprovalRequest(
            kind: "tool", title: "A", target: "echo a", identity: "db-action-card:a", stableIdentity: "db-action-card:a",
            allowLabel: "Allow once", denyLabel: "Cancel"
        )
        let approvalB = ApprovalRequest(
            kind: "tool", title: "B", target: "echo b", identity: "db-action-card:b", stableIdentity: "db-action-card:b",
            allowLabel: "Allow once", denyLabel: "Cancel"
        )
        let driverABA = ScriptPermissionDriver(approval: approvalA, approvalPolls: 5)
        let transportABA = RecordingPermissionTransport()
        let (flowABA, traceABA, _) = makeFlow(driver: driverABA, transport: transportABA)
        var permissionsABA = PermissionGate()
        var clickABA = ApprovalClickCoordinator(policy: .instant)
        let control = TurnControl()
        driverABA.observationApproval = approvalA
        _ = flowABA.handleApprovalPoll(
            approval: approvalA, sample: sample(for: approvalA), sessionId: "s", chatUUID: "c", turnId: "t", obsSeq: 1,
            turnDeadline: nil, trace: traceABA, control: control, permissions: &permissionsABA, approvalClick: &clickABA,
            finishClientCancel: commonHandlers.finishClientCancel, finishPermissionCancel: commonHandlers.finishPermissionCancel,
            failPermissionClick: commonHandlers.failPermissionClick
        )
        driverABA.observationApproval = approvalB
        _ = flowABA.handleApprovalPoll(
            approval: approvalB, sample: sample(for: approvalB), sessionId: "s", chatUUID: "c", turnId: "t", obsSeq: 2,
            turnDeadline: nil, trace: traceABA, control: control, permissions: &permissionsABA, approvalClick: &clickABA,
            finishClientCancel: commonHandlers.finishClientCancel, finishPermissionCancel: commonHandlers.finishPermissionCancel,
            failPermissionClick: commonHandlers.failPermissionClick
        )
        driverABA.observationApproval = approvalA
        _ = flowABA.handleApprovalPoll(
            approval: approvalA, sample: sample(for: approvalA), sessionId: "s", chatUUID: "c", turnId: "t", obsSeq: 3,
            turnDeadline: nil, trace: traceABA, control: control, permissions: &permissionsABA, approvalClick: &clickABA,
            finishClientCancel: commonHandlers.finishClientCancel, finishPermissionCancel: commonHandlers.finishPermissionCancel,
            failPermissionClick: commonHandlers.failPermissionClick
        )
        XCTAssertEqual(transportABA.permissionRequestCount, 2)
        XCTAssertEqual(driverABA.resolveCallCount, 2)
        XCTAssertEqual(clickABA.convergence?.dedupKey, approvalA.dedupKey)

        let approvalA1 = ApprovalRequest(
            kind: "tool", title: "A", target: "echo a", identity: "db-action-card:a1", stableIdentity: "db-action-card:a1",
            allowLabel: "Allow once", denyLabel: "Cancel"
        )
        let approvalA2 = ApprovalRequest(
            kind: "tool", title: "A2", target: "echo z", identity: "db-action-card:a2", stableIdentity: "db-action-card:a2",
            allowLabel: "Allow once", denyLabel: "Cancel"
        )
        let driverNil = ScriptPermissionDriver(approval: approvalA1, approvalPolls: 5)
        let transportNil = RecordingPermissionTransport()
        let (flowNil, traceNil, _) = makeFlow(driver: driverNil, transport: transportNil)
        var permissionsNil = PermissionGate()
        var clickNil = ApprovalClickCoordinator(policy: .instant)
        driverNil.observationApproval = approvalA1
        _ = flowNil.handleApprovalPoll(
            approval: approvalA1, sample: sample(for: approvalA1), sessionId: "s", chatUUID: "c", turnId: "t", obsSeq: 1,
            turnDeadline: nil, trace: traceNil, control: control, permissions: &permissionsNil, approvalClick: &clickNil,
            finishClientCancel: commonHandlers.finishClientCancel, finishPermissionCancel: commonHandlers.finishPermissionCancel,
            failPermissionClick: commonHandlers.failPermissionClick
        )
        clickNil.noteCardHidden()
        permissionsNil.cardHidden()
        driverNil.observationApproval = approvalA2
        _ = flowNil.handleApprovalPoll(
            approval: approvalA2, sample: sample(for: approvalA2), sessionId: "s", chatUUID: "c", turnId: "t", obsSeq: 2,
            turnDeadline: nil, trace: traceNil, control: control, permissions: &permissionsNil, approvalClick: &clickNil,
            finishClientCancel: commonHandlers.finishClientCancel, finishPermissionCancel: commonHandlers.finishPermissionCancel,
            failPermissionClick: commonHandlers.failPermissionClick
        )
        XCTAssertEqual(transportNil.permissionRequestCount, 2)

        var warned = ApprovalRequest(
            kind: "tool", title: "W", target: "cmd", identity: "db-action-card:w", stableIdentity: "db-action-card:w",
            allowLabel: "Allow once", denyLabel: "Cancel", warningText: "first"
        )
        let driverWarn = ScriptPermissionDriver(approval: warned, approvalPolls: 5)
        let transportWarn = RecordingPermissionTransport()
        let (flowWarn, traceWarn, _) = makeFlow(driver: driverWarn, transport: transportWarn)
        var permissionsWarn = PermissionGate()
        var clickWarn = ApprovalClickCoordinator(policy: .instant)
        driverWarn.observationApproval = warned
        _ = flowWarn.handleApprovalPoll(
            approval: warned, sample: sample(for: warned), sessionId: "s", chatUUID: "c", turnId: "t", obsSeq: 1,
            turnDeadline: nil, trace: traceWarn, control: control, permissions: &permissionsWarn, approvalClick: &clickWarn,
            finishClientCancel: commonHandlers.finishClientCancel, finishPermissionCancel: commonHandlers.finishPermissionCancel,
            failPermissionClick: commonHandlers.failPermissionClick
        )
        warned.warningText = "second"
        clickWarn.noteCardHidden()
        permissionsWarn.cardHidden()
        driverWarn.observationApproval = warned
        _ = flowWarn.handleApprovalPoll(
            approval: warned, sample: sample(for: warned), sessionId: "s", chatUUID: "c", turnId: "t", obsSeq: 2,
            turnDeadline: nil, trace: traceWarn, control: control, permissions: &permissionsWarn, approvalClick: &clickWarn,
            finishClientCancel: commonHandlers.finishClientCancel, finishPermissionCancel: commonHandlers.finishPermissionCancel,
            failPermissionClick: commonHandlers.failPermissionClick
        )
        XCTAssertEqual(transportWarn.permissionRequestCount, 2)

        let host = ApprovalRequest(
            kind: "tool", title: "Host", target: "Tool", identity: "db-action-card:host", stableIdentity: "db-action-card:host",
            allowLabel: "Continue", denyLabel: "Not now", allowActionField: 8, actionSemantics: .connectExternalApp
        )
        let driverHost = ScriptPermissionDriver(approval: host, approvalPolls: 5)
        let transportHost = RecordingPermissionTransport()
        let (flowHost, traceHost, _) = makeFlow(driver: driverHost, transport: transportHost)
        var permissionsHost = PermissionGate()
        var clickHost = ApprovalClickCoordinator(policy: .instant)
        driverHost.observationApproval = host
        _ = flowHost.handleApprovalPoll(
            approval: host, sample: sample(for: host), sessionId: "s", chatUUID: "c", turnId: "t", obsSeq: 1,
            turnDeadline: nil, trace: traceHost, control: control, permissions: &permissionsHost, approvalClick: &clickHost,
            finishClientCancel: commonHandlers.finishClientCancel, finishPermissionCancel: commonHandlers.finishPermissionCancel,
            failPermissionClick: commonHandlers.failPermissionClick
        )
        clickHost.noteCardHidden()
        permissionsHost.cardHidden()
        driverHost.observationApproval = host
        _ = flowHost.handleApprovalPoll(
            approval: host, sample: sample(for: host), sessionId: "s", chatUUID: "c", turnId: "t", obsSeq: 2,
            turnDeadline: nil, trace: traceHost, control: control, permissions: &permissionsHost, approvalClick: &clickHost,
            finishClientCancel: commonHandlers.finishClientCancel, finishPermissionCancel: commonHandlers.finishPermissionCancel,
            failPermissionClick: commonHandlers.failPermissionClick
        )
        XCTAssertEqual(transportHost.permissionRequestCount, 0)
        XCTAssertEqual(driverHost.resolveCallCount, 1)

        let driverHeld = ScriptPermissionDriver(approval: approvalA, approvalPolls: 5)
        let transportHeld = RecordingPermissionTransport()
        let (flowHeld, traceHeld, _) = makeFlow(driver: driverHeld, transport: transportHeld)
        var permissionsHeld = PermissionGate()
        var clickHeld = ApprovalClickCoordinator(policy: .instant)
        driverHeld.observationApproval = approvalA
        _ = flowHeld.handleApprovalPoll(
            approval: approvalA, sample: sample(for: approvalA), sessionId: "s", chatUUID: "c", turnId: "t", obsSeq: 1,
            turnDeadline: nil, trace: traceHeld, control: control, permissions: &permissionsHeld, approvalClick: &clickHeld,
            finishClientCancel: commonHandlers.finishClientCancel, finishPermissionCancel: commonHandlers.finishPermissionCancel,
            failPermissionClick: commonHandlers.failPermissionClick
        )
        driverHeld.observationApproval = approvalA
        _ = flowHeld.handleApprovalPoll(
            approval: approvalA, sample: sample(for: approvalA, origin: .heldAfterAssistant), sessionId: "s", chatUUID: "c",
            turnId: "t", obsSeq: 2, turnDeadline: nil, trace: traceHeld, control: control, permissions: &permissionsHeld,
            approvalClick: &clickHeld, finishClientCancel: commonHandlers.finishClientCancel,
            finishPermissionCancel: commonHandlers.finishPermissionCancel,
            failPermissionClick: commonHandlers.failPermissionClick
        )
        driverHeld.observationApproval = approvalA
        _ = flowHeld.handleApprovalPoll(
            approval: approvalA, sample: sample(for: approvalA), sessionId: "s", chatUUID: "c", turnId: "t", obsSeq: 3,
            turnDeadline: nil, trace: traceHeld, control: control, permissions: &permissionsHeld, approvalClick: &clickHeld,
            finishClientCancel: commonHandlers.finishClientCancel, finishPermissionCancel: commonHandlers.finishPermissionCancel,
            failPermissionClick: commonHandlers.failPermissionClick
        )
        XCTAssertEqual(transportHeld.permissionRequestCount, 1)
        XCTAssertEqual(driverHeld.resolveCallCount, 1)

        let driverUncertain = ScriptPermissionDriver(approval: approvalA, approvalPolls: 5)
        driverUncertain.resolveScript = { _ in
            ToolCardResolveResult(ok: false, reason: "ax-press-failed:axErr=\(AXError.cannotComplete.rawValue)", pressAttempted: true)
        }
        let transportUncertain = RecordingPermissionTransport()
        let (flowUncertain, traceUncertain, _) = makeFlow(driver: driverUncertain, transport: transportUncertain)
        var permissionsUncertain = PermissionGate()
        var clickUncertain = ApprovalClickCoordinator(policy: .instant)
        var uncertainFailure: String?
        driverUncertain.observationApproval = approvalA
        _ = flowUncertain.handleApprovalPoll(
            approval: approvalA, sample: sample(for: approvalA), sessionId: "s", chatUUID: "c", turnId: "t", obsSeq: 1,
            turnDeadline: nil, trace: traceUncertain, control: control, permissions: &permissionsUncertain,
            approvalClick: &clickUncertain, convergenceTimeout: 0.02, allowConvergenceTimeout: 0.02,
            finishClientCancel: commonHandlers.finishClientCancel, finishPermissionCancel: commonHandlers.finishPermissionCancel,
            failPermissionClick: { msg in uncertainFailure = msg; return .failure(msg) }
        )
        Thread.sleep(forTimeInterval: 0.03)
        driverUncertain.observationApproval = approvalA
        let timeoutStep = flowUncertain.handleApprovalPoll(
            approval: approvalA, sample: sample(for: approvalA), sessionId: "s", chatUUID: "c", turnId: "t", obsSeq: 2,
            turnDeadline: nil, trace: traceUncertain, control: control, permissions: &permissionsUncertain,
            approvalClick: &clickUncertain, convergenceTimeout: 0.02, allowConvergenceTimeout: 0.02,
            finishClientCancel: commonHandlers.finishClientCancel, finishPermissionCancel: commonHandlers.finishPermissionCancel,
            failPermissionClick: { msg in uncertainFailure = msg; return .failure(msg) }
        )
        if case .finish = timeoutStep {
            XCTAssertTrue(uncertainFailure?.contains("uncertain outcome") == true, uncertainFailure ?? "")
        } else {
            XCTFail("expected uncertain convergence timeout failure")
        }

        let recoveryDriver = RecoveringObservationDriver(initial: approvalA)
        let transportRecovery = RecordingPermissionTransport()
        let logDir = FileManager.default.temporaryDirectory.appendingPathComponent("p04-rec-\(UUID().uuidString)").path
        let log = TurnLog(environment: [:], directory: logDir)
        let traceRecovery = TurnTrace(logDir: logDir, traceDir: logDir, env: [:])
        let flowRecovery = TurnPermissionFlow(
            driver: recoveryDriver,
            transport: transportRecovery,
            turnLog: log,
            recorder: TurnTraceRecorder(turnLog: log),
            probePostClickReadOnly: { _, _ in
                PostClickAXProbe(cardState: .gone, stopVisibleAX: false, secondaryDialogOutcome: .none)
            }
        )
        var permissionsRecovery = PermissionGate()
        var clickRecovery = ApprovalClickCoordinator(policy: .instant)
        _ = flowRecovery.handleApprovalPoll(
            approval: approvalA, sample: sample(for: approvalA), sessionId: "s", chatUUID: "c", turnId: "t", obsSeq: 1,
            turnDeadline: nil, trace: traceRecovery, control: control, permissions: &permissionsRecovery,
            approvalClick: &clickRecovery, convergenceTimeout: 0.02, allowConvergenceTimeout: 0.02,
            finishClientCancel: commonHandlers.finishClientCancel, finishPermissionCancel: commonHandlers.finishPermissionCancel,
            failPermissionClick: commonHandlers.failPermissionClick,
            finishConvergenceTimeout: { _ in .stop("end_turn") }
        )
        recoveryDriver.clearApprovalAfterReads = 1
        Thread.sleep(forTimeInterval: 0.03)
        let deferred = flowRecovery.handleApprovalPoll(
            approval: approvalA, sample: sample(for: approvalA), sessionId: "s", chatUUID: "c", turnId: "t", obsSeq: 2,
            turnDeadline: nil, trace: traceRecovery, control: control, permissions: &permissionsRecovery,
            approvalClick: &clickRecovery, convergenceTimeout: 0.02, allowConvergenceTimeout: 0.02,
            finishClientCancel: commonHandlers.finishClientCancel, finishPermissionCancel: commonHandlers.finishPermissionCancel,
            failPermissionClick: commonHandlers.failPermissionClick,
            finishConvergenceTimeout: { _ in .stop("end_turn") }
        )
        if case .continueLoop = deferred {
            XCTAssertTrue(clickRecovery.convergence?.rereadRecoveryDeferred == true)
        } else {
            XCTFail("expected deferred convergence recovery continueLoop")
        }
        Thread.sleep(forTimeInterval: 0.03)
        let recovered = flowRecovery.handleApprovalPoll(
            approval: approvalA, sample: sample(for: approvalA), sessionId: "s", chatUUID: "c", turnId: "t", obsSeq: 3,
            turnDeadline: nil, trace: traceRecovery, control: control, permissions: &permissionsRecovery,
            approvalClick: &clickRecovery, convergenceTimeout: 0.02, allowConvergenceTimeout: 0.02,
            finishClientCancel: commonHandlers.finishClientCancel, finishPermissionCancel: commonHandlers.finishPermissionCancel,
            failPermissionClick: commonHandlers.failPermissionClick,
            finishConvergenceTimeout: { _ in .stop("end_turn") }
        )
        if case .finish(let outcome) = recovered {
            XCTAssertEqual(outcome.stopReason, "end_turn")
        } else {
            XCTFail("expected convergence recovery end_turn")
        }
    }

    func testApprovalFlickerWithTrailingRowPKChangeReattachesLedger() {
        let approval = ApprovalRequest(
            kind: "command",
            title: "Run Command",
            target: "echo once",
            identity: "db-action-card:p14",
            stableIdentity: "db-action-card:p14",
            allowLabel: "Allow once",
            denyLabel: "Cancel"
        )
        let logDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("p14-ledger-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: logDir) }
        let log = TurnLog(environment: [:], directory: logDir)
        let trace = TurnTrace(logDir: logDir, traceDir: logDir, env: [:])
        let driver = ScriptPermissionDriver(approval: approval, approvalPolls: 5)
        driver.observationApproval = approval
        driver.resolveScript = { _ in
            ToolCardResolveResult(ok: false, reason: "axErr=-25204", pressAttempted: true)
        }
        let transport = RecordingPermissionTransport()
        let flow = TurnPermissionFlow(
            driver: driver,
            transport: transport,
            turnLog: log,
            recorder: TurnTraceRecorder(turnLog: log)
        )
        var permissions = PermissionGate()
        var click = ApprovalClickCoordinator(policy: .instant)
        let control = TurnControl()

        // Poll 1: card originates from row PK 10; click returns .uncertain.
        let s1 = TurnObservation(
            markdown: "",
            stopVisible: true,
            byteSize: 10,
            approval: approval,
            blocksFinish: true,
            replyFromDB: true,
            origin: .assistant,
            dbCompletion: .streaming,
            activityBlockCount: 2,
            latestRowPK: 10,
            approvalSourceRowPK: 10
        )
        _ = flow.handleApprovalPoll(
            approval: approval, sample: s1, sessionId: "s", chatUUID: "c", turnId: "t", obsSeq: 1,
            turnDeadline: nil, trace: trace, control: control, permissions: &permissions, approvalClick: &click,
            finishClientCancel: { .stop("cancelled") },
            finishPermissionCancel: { .stop("cancelled") },
            failPermissionClick: { .failure($0) }
        )
        XCTAssertEqual(transport.permissionRequestCount, 1)
        XCTAssertEqual(driver.resolveCallCount, 1)

        // Flicker: card temporarily hidden.
        click.noteCardHidden()
        permissions.cardHidden()

        // Poll 2: card inherited from row PK 10 while aggregate latestRowPK advanced to 11.
        // Ledger must reattach and neither re-prompt nor re-click.
        let s2 = TurnObservation(
            markdown: "",
            stopVisible: true,
            byteSize: 12,
            approval: approval,
            blocksFinish: true,
            replyFromDB: true,
            origin: .assistant,
            dbCompletion: .streaming,
            activityBlockCount: 2,
            latestRowPK: 11,
            approvalSourceRowPK: 10
        )
        _ = flow.handleApprovalPoll(
            approval: approval, sample: s2, sessionId: "s", chatUUID: "c", turnId: "t", obsSeq: 2,
            turnDeadline: nil, trace: trace, control: control, permissions: &permissions, approvalClick: &click,
            finishClientCancel: { .stop("cancelled") },
            finishPermissionCancel: { .stop("cancelled") },
            failPermissionClick: { .failure($0) }
        )
        XCTAssertEqual(transport.permissionRequestCount, 1)
        XCTAssertEqual(driver.resolveCallCount, 1)
        XCTAssertEqual(click.convergence?.dedupKey, approval.dedupKey)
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
            because: "",
            terminal: nil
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

        var driver = ScriptPermissionDriver(approval: approval, approvalPolls: 4)
        driver.resolveScript = { call in
            call == 1 ? .failure("card-not-found:s0/c0/o0") : .success
        }
        let transport = PermissionAllowTransport()
        var outcome = runApprovalClickTurn(driver: driver, transport: transport, policy: instant)
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(outcome.stopReason, "end_turn")
        XCTAssertEqual(transport.permissionRequestCount, 1)
        XCTAssertEqual(driver.resolveCallCount, 2)

        driver = ScriptPermissionDriver(approval: approval, approvalPolls: 2)
        driver.resolveScript = { _ in .failure("ax-press-failed") }
        let transport2 = PermissionAllowTransport()
        outcome = runApprovalClickTurn(driver: driver, transport: transport2, policy: instant)
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(outcome.stopReason, "end_turn")
        XCTAssertEqual(transport2.permissionRequestCount, 1)
        XCTAssertEqual(driver.resolveCallCount, 1)

        driver = ScriptPermissionDriver(approval: approval, approvalPolls: 2)
        driver.resolveScript = { _ in .failure("missing-button") }
        let transport3 = PermissionAllowTransport()
        outcome = runApprovalClickTurn(driver: driver, transport: transport3, policy: oneRound)
        XCTAssertNil(outcome.stopReason)
        XCTAssertNotNil(outcome.failure)
        XCTAssertEqual(transport3.permissionRequestCount, 1)
        XCTAssertEqual(driver.stopCalls, 0)

        driver = ScriptPermissionDriver(approval: approval, approvalPolls: 4)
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

    func testUnresolvedConsentBlockConvergesAndFailsOpenToolCalls() {
        let engine = TurnEngine(
            thoughtPrefix: "thought-unresolved",
            dbSettle: 0,
            dbCompleteSettle: 0,
            unresolvedConsentGrace: 4.0
        )
        let gitCall = DecodedToolCall(
            toolCallId: "tc-git-1",
            name: "git_status",
            summary: "Checking git status",
            explanation: "Checking git status"
        )
        var initial = obs(thought: "Inspecting repository", markdown: "", stop: true, completion: .streaming, bytes: 1)
        initial.remyToolCalls = [gitCall]
        initial.goalStatus = .running
        let out1 = engine.process(TurnEngineInput(observation: initial, obsSeq: 1, now: 1.0))
        XCTAssertTrue(out1.events.contains {
            if case .toolCall(let call, false, "in_progress", _, _) = $0 { return call.toolCallId == "tc-git-1" }
            return false
        })

        // Hint markdown arrives while blocked without a pendingActionCard:
        // open tool call must NOT be mis-marked as completed.
        var blocked = initial
        blocked.markdown = "请手动开启 Git app 以继续。"
        blocked.hasToolConsentBlock = true
        blocked.goalStatus = .blocked
        blocked.pendingActionCard = nil
        blocked.approval = nil
        blocked.byteSize = 30
        let out2 = engine.process(TurnEngineInput(observation: blocked, obsSeq: 2, now: 2.0))
        XCTAssertFalse(out2.readyToFinish)
        XCTAssertFalse(out2.events.contains {
            if case .toolCall(_, true, "completed", _, _) = $0 { return true }
            return false
        })
        XCTAssertFalse(out2.events.contains {
            if case .permissionRequired = $0 { return true }
            return false
        })

        // Still inside grace window (2.0 + 3.0 < 6.0).
        let out3 = engine.process(TurnEngineInput(observation: blocked, obsSeq: 3, now: 5.0))
        XCTAssertFalse(out3.readyToFinish)
        XCTAssertFalse(out3.events.contains {
            if case .toolCall(_, true, "completed", _, _) = $0 { return true }
            return false
        })

        // Past grace window (6.5 - 2.0 >= 4.0): ready to converge with unresolved-consent-block.
        let out4 = engine.process(TurnEngineInput(observation: blocked, obsSeq: 4, now: 6.5))
        XCTAssertTrue(out4.readyToFinish)
        XCTAssertEqual(out4.because, TurnEngine.unresolvedConsentBlockReason)
        XCTAssertFalse(out4.needsReconcile)

        let finished = engine.finish(TurnEngineInput(observation: blocked, obsSeq: 5, now: 6.6, commitFinal: true))
        XCTAssertTrue(finished.canFinish)
        XCTAssertEqual(finished.phase, .complete)
        XCTAssertEqual(finished.because, TurnEngine.unresolvedConsentBlockReason)
        XCTAssertTrue(finished.events.contains {
            if case .toolCall(let call, true, "failed", _, let failureReason) = $0 {
                return call.toolCallId == "tc-git-1"
                    && call.explanation == "Checking git status"
                    && failureReason == TurnEngine.unresolvedConsentToolFailureReason
            }
            return false
        })
        XCTAssertFalse(finished.events.contains {
            if case .toolCall(_, true, "completed", _, _) = $0 { return true }
            return false
        })
        let emittedAnswers = finished.events.compactMap { event -> String? in
            if case .answerDelta(let text, _, _) = event { return text }
            return nil
        }.joined()
        XCTAssertTrue(emittedAnswers.contains(TurnEngine.unresolvedConsentNotice), emittedAnswers)
        XCTAssertTrue(finished.update.emitted.contains(TurnEngine.unresolvedConsentNotice), finished.update.emitted)
        XCTAssertTrue(engine.emittedAnswer.contains(TurnEngine.unresolvedConsentNotice), engine.emittedAnswer)
        XCTAssertTrue(engine.authoritativeAnswer.contains(TurnEngine.unresolvedConsentNotice), engine.authoritativeAnswer)
        XCTAssertTrue(finished.events.contains {
            if case .turnEnded(let reason) = $0 { return reason == TurnEngine.unresolvedConsentBlockReason }
            return false
        })
    }

    func testBareBlockedGoalWithoutToolConsentDoesNotTriggerUnresolvedConsentBlock() {
        // f24 folder consent can write goal=blocked before its action card arrives (>4s).
        // Without hasToolConsentBlock, the bare blocked goal must not trip the 4s fallback.
        let engine = TurnEngine(
            thoughtPrefix: "thought-bare-blocked",
            dbSettle: 0,
            dbCompleteSettle: 0,
            unresolvedConsentGrace: 4.0
        )
        var sample = obs(markdown: "Connecting folders", stop: true, completion: .streaming, bytes: 18)
        sample.goalStatus = .blocked
        sample.hasToolConsentBlock = false
        sample.pendingActionCard = nil
        sample.approval = nil

        _ = engine.process(TurnEngineInput(observation: sample, obsSeq: 1, now: 1.0))
        let out = engine.process(TurnEngineInput(observation: sample, obsSeq: 2, now: 6.0))
        XCTAssertFalse(out.readyToFinish)
        XCTAssertNotEqual(out.because, TurnEngine.unresolvedConsentBlockReason)
        XCTAssertFalse(engine.isUnresolvedConsentBlockReady(sample: sample, now: 6.0))
    }

    func testBlockedGoalWithToolConsentBlockStillTriggersUnresolvedConsentBlock() {
        let engine = TurnEngine(
            thoughtPrefix: "thought-consent-blocked",
            dbSettle: 0,
            dbCompleteSettle: 0,
            unresolvedConsentGrace: 4.0
        )
        var sample = obs(markdown: "Waiting for consent", stop: true, completion: .streaming, bytes: 20)
        sample.goalStatus = .blocked
        sample.hasToolConsentBlock = true
        sample.pendingActionCard = nil
        sample.approval = nil

        _ = engine.process(TurnEngineInput(observation: sample, obsSeq: 1, now: 1.0))
        let out = engine.process(TurnEngineInput(observation: sample, obsSeq: 2, now: 6.0))
        XCTAssertTrue(out.readyToFinish)
        XCTAssertEqual(out.because, TurnEngine.unresolvedConsentBlockReason)
        XCTAssertTrue(engine.isUnresolvedConsentBlockReady(sample: sample, now: 6.0))
    }

    func testBlockedThenPendingActionCardWithinGraceUsesPermissionFlow() {
        let engine = TurnEngine(
            thoughtPrefix: "thought-late-card",
            dbSettle: 0,
            dbCompleteSettle: 0,
            unresolvedConsentGrace: 4.0
        )
        let gitCall = DecodedToolCall(
            toolCallId: "tc-cmd-1",
            name: "run_command",
            summary: "Running git status"
        )
        var blocked = obs(markdown: "Waiting for approval", stop: true, completion: .streaming, bytes: 20)
        blocked.remyToolCalls = [gitCall]
        blocked.hasToolConsentBlock = true
        blocked.goalStatus = .blocked
        blocked.pendingActionCard = nil
        blocked.approval = nil

        let out1 = engine.process(TurnEngineInput(observation: blocked, obsSeq: 1, now: 10.0))
        XCTAssertFalse(out1.readyToFinish)
        XCTAssertFalse(out1.events.contains {
            if case .toolCall(_, true, "completed", _, _) = $0 { return true }
            return false
        })

        // 1 second later, f24 pendingActionCard / approval arrives: must NOT abort early.
        let card = DecodedActionCard(cardID: "http://googleusercontent.com/action_card_content/late")
        let approval = ApprovalRequest(
            kind: "command",
            title: "运行命令",
            target: "git status",
            identity: "db-action-card:\(card.cardID)",
            stableIdentity: "db-action-card:\(card.cardID)"
        )
        var withCard = blocked
        withCard.pendingActionCard = card
        withCard.approval = approval
        withCard.blocksFinish = true

        let out2 = engine.process(TurnEngineInput(
            observation: withCard,
            obsSeq: 2,
            now: 11.0,
            interrupt: .approval
        ))
        XCTAssertFalse(out2.readyToFinish)
        XCTAssertEqual(out2.phase, .waitingPermission)
        XCTAssertTrue(out2.events.contains {
            if case .permissionRequired(let req) = $0 { return req.identity == approval.identity }
            return false
        })
        XCTAssertFalse(out2.events.contains {
            if case .toolCall(_, true, "completed", _, _) = $0 { return true }
            return false
        })
        XCTAssertFalse(out2.events.contains {
            if case .toolCall(_, true, "failed", _, _) = $0 { return true }
            return false
        })
    }

    func testUnresolvedConsentBlockResetsGraceOnProgressAndHandlesCancel() {
        let engine = TurnEngine(
            thoughtPrefix: "thought-reset-cancel",
            dbSettle: 0,
            dbCompleteSettle: 0,
            unresolvedConsentGrace: 3.0
        )
        var blocked = obs(markdown: "Waiting step 1", stop: true, completion: .streaming, bytes: 14)
        blocked.hasToolConsentBlock = true
        blocked.goalStatus = .blocked
        blocked.remyToolCalls = [
            DecodedToolCall(toolCallId: "tc-reset-1", name: "git_diff", summary: "diff"),
        ]

        _ = engine.process(TurnEngineInput(observation: blocked, obsSeq: 1, now: 1.0))
        // New answer progress at t=3.5 resets the 3s grace timer.
        var progressed = blocked
        progressed.markdown = "Waiting step 1\nWaiting step 2"
        progressed.byteSize = 30
        let out2 = engine.process(TurnEngineInput(observation: progressed, obsSeq: 2, now: 3.5))
        XCTAssertFalse(out2.readyToFinish)

        // At t=5.0, only 1.5s elapsed since reset -> still NOT ready.
        let out3 = engine.process(TurnEngineInput(observation: progressed, obsSeq: 3, now: 5.0))
        XCTAssertFalse(out3.readyToFinish)

        // Cancel during grace period marks open tools cancelled and ends stopped.
        let stopped = engine.markStopped(reason: "client")
        XCTAssertEqual(stopped.phase, .stopped)
        XCTAssertTrue(stopped.events.contains {
            if case .toolCall(_, true, "cancelled", _, _) = $0 { return true }
            return false
        })
        XCTAssertTrue(stopped.events.contains {
            if case .turnEnded(let reason) = $0 { return reason == "client" }
            return false
        })
    }

    func testBrowserWaitingForUserDoesNotConvergeAsConsentBlock() {
        let engine = TurnEngine(
            thoughtPrefix: "thought-browser-wait",
            dbSettle: 0,
            dbCompleteSettle: 0,
            unresolvedConsentGrace: 1.0
        )
        var sample = obs(markdown: "Please complete login in browser", stop: true, completion: .streaming, bytes: 32)
        sample.waitingForInput = true
        sample.browserWaitingForUser = true
        sample.goalStatus = .blocked

        let out1 = engine.process(TurnEngineInput(observation: sample, obsSeq: 1, now: 1.0))
        XCTAssertFalse(out1.readyToFinish)
        XCTAssertEqual(out1.phase, .waitingUser)

        let out2 = engine.process(TurnEngineInput(observation: sample, obsSeq: 2, now: 10.0))
        XCTAssertFalse(out2.readyToFinish)
        XCTAssertNotEqual(out2.because, TurnEngine.unresolvedConsentBlockReason)
        XCTAssertFalse(engine.isUnresolvedConsentBlockReady(sample: sample, now: 10.0))
    }

    func testF52ElicitationTakesPriorityOverUnresolvedConsentBlock() {
        let suggestions = DecodedFollowUpSuggestions(
            header: "Choose one",
            items: [DecodedSuggestionItem(label: "Option A", prompt: "A")],
            dedupKey: "f52-1"
        )
        for grace in [0.0, 4.0] {
            let engine = TurnEngine(
                thoughtPrefix: "thought-f52-\(grace)",
                dbSettle: 0,
                dbCompleteSettle: 0,
                unresolvedConsentGrace: grace
            )
            var sample = obs(markdown: "Which option?", stop: false, completion: .streaming, bytes: 13)
            sample.waitingForInput = true
            sample.hasElicitationsBlock = true
            sample.hasToolConsentBlock = false
            sample.goalStatus = .blocked
            sample.followUpSuggestions = suggestions

            let out = engine.process(TurnEngineInput(observation: sample, obsSeq: 1, now: 1.0))
            XCTAssertTrue(out.readyToFinish)
            XCTAssertEqual(out.because, "waitingForUser")
            XCTAssertFalse(engine.isUnresolvedConsentBlockReady(sample: sample, now: 10.0))
        }

        // Empty-shell f52 (followUpSuggestions delayed) must NOT be misclassified as unresolved consent block.
        let shellEngine = TurnEngine(
            thoughtPrefix: "thought-f52-shell",
            dbSettle: 0,
            dbCompleteSettle: 0,
            unresolvedConsentGrace: 1.0
        )
        var shell = obs(markdown: "", stop: true, completion: .streaming, bytes: 1)
        shell.waitingForInput = true
        shell.hasElicitationsBlock = true
        shell.hasToolConsentBlock = false
        shell.goalStatus = .blocked
        shell.followUpSuggestions = nil

        _ = shellEngine.process(TurnEngineInput(observation: shell, obsSeq: 1, now: 1.0))
        let later = shellEngine.process(TurnEngineInput(observation: shell, obsSeq: 2, now: 10.0))
        XCTAssertFalse(later.readyToFinish)
        XCTAssertNotEqual(later.because, TurnEngine.unresolvedConsentBlockReason)
        XCTAssertFalse(shellEngine.isUnresolvedConsentBlockReady(sample: shell, now: 10.0))
    }

    func testStickyConsentBlockWithRunningGoalDoesNotConverge() {
        let engine = TurnEngine(
            thoughtPrefix: "thought-sticky",
            dbSettle: 0,
            dbCompleteSettle: 0,
            unresolvedConsentGrace: 1.0
        )
        var sample = obs(markdown: "", stop: true, completion: .streaming, bytes: 1)
        sample.hasToolConsentBlock = true
        sample.goalStatus = .running
        sample.remyToolCalls = [
            DecodedToolCall(toolCallId: "tc-long-cmd", name: "run_command", summary: "Running long command"),
        ]

        _ = engine.process(TurnEngineInput(observation: sample, obsSeq: 1, now: 1.0))
        let out2 = engine.process(TurnEngineInput(observation: sample, obsSeq: 2, now: 10.0))
        XCTAssertFalse(out2.readyToFinish)
        XCTAssertNotEqual(out2.because, TurnEngine.unresolvedConsentBlockReason)
        XCTAssertFalse(engine.isUnresolvedConsentBlockReady(sample: sample, now: 10.0))
        XCTAssertFalse(out2.events.contains {
            if case .toolCall(_, true, "failed", _, _) = $0 { return true }
            return false
        })
    }

    func testConfirmReadMaterialChangePreventsPrematureConsentFinish() {
        let logDir = FileManager.default.temporaryDirectory.appendingPathComponent("confirm-read-log-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: logDir) }
        let log = TurnLog(environment: [:], directory: logDir)
        let recorder = TurnTraceRecorder(turnLog: log)
        let coordinator = TurnFinalizationCoordinator(turnLog: log, recorder: recorder)

        let engine = TurnEngine(
            thoughtPrefix: "thought-confirm",
            dbSettle: 0,
            dbCompleteSettle: 0,
            unresolvedConsentGrace: 0
        )
        var prev = obs(markdown: "Waiting for Git app", stop: true, completion: .streaming, bytes: 19)
        prev.hasToolConsentBlock = true
        prev.goalStatus = .blocked
        let readyOut = engine.process(TurnEngineInput(observation: prev, obsSeq: 1, now: 1.0))
        XCTAssertTrue(readyOut.readyToFinish)
        XCTAssertEqual(readyOut.because, TurnEngine.unresolvedConsentBlockReason)

        // Case 1: finalSample gains a pendingActionCard -> continuePolling without finishing.
        var withCard = prev
        withCard.pendingActionCard = DecodedActionCard(cardID: "http://googleusercontent.com/action_card_content/confirm")
        let trace = TurnTrace(logDir: logDir, traceDir: logDir, env: [:])
        let cardStep = coordinator.confirmAndFinalize(
            previousSample: prev,
            finalSample: withCard,
            finalNow: 1.1,
            engine: engine,
            trace: trace,
            turnId: "t-confirm",
            obsSeq: 2,
            control: TurnControl(),
            recovering: false,
            dispatch: { _ in },
            finishClientCancel: { .stop("cancelled") },
            finishEnded: { _ in .stop("end_turn") }
        )
        if case .continuePolling = cardStep {
            XCTAssertNotEqual(engine.phase, .complete)
        } else {
            TestLog.fail("expected continuePolling when pendingActionCard appears during confirm-read")
        }

        // Case 2: finalSample has a material change (webSources / dbCompletion) with grace=0 ->
        // engine.finish must NOT be called before continuePolling.
        var changed = prev
        changed.webSources = [DecodedWebSource(title: "Docs", url: "https://example.com", dedupKey: "ws-1")]
        changed.dbCompletion = .complete
        var dispatchedEvents: [TurnEvent] = []
        let changeStep = coordinator.confirmAndFinalize(
            previousSample: prev,
            finalSample: changed,
            finalNow: 1.2,
            engine: engine,
            trace: trace,
            turnId: "t-confirm",
            obsSeq: 3,
            control: TurnControl(),
            recovering: false,
            dispatch: { dispatchedEvents.append(contentsOf: $0.events) },
            finishClientCancel: { .stop("cancelled") },
            finishEnded: { _ in .stop("end_turn") }
        )
        if case .continuePolling = changeStep {
            XCTAssertNotEqual(engine.phase, .complete)
            XCTAssertFalse(dispatchedEvents.contains {
                if case .turnEnded = $0 { return true }
                return false
            })
        } else {
            TestLog.fail("expected continuePolling when finalSample changes during confirm-read")
        }
    }

    func testFallbackToolCallFailurePreservesIDTitleAndShowsFailureReason() {
        let engine = TurnEngine(
            thoughtPrefix: "thought-fallback",
            dbSettle: 0,
            dbCompleteSettle: 0,
            unresolvedConsentGrace: 1.0
        )
        let presenter = BaseTurnPresenter(turnTag: "fallback")
        let fallbackCall = DecodedToolCall(
            toolCallId: "",
            toolExecutionId: "",
            name: "git_status",
            summary: "Check status",
            explanation: "Check status"
        )
        var blocked = obs(markdown: "Waiting for Git app", stop: true, completion: .streaming, bytes: 19)
        blocked.hasToolConsentBlock = true
        blocked.goalStatus = .blocked
        blocked.remyToolCalls = [fallbackCall]

        let out1 = engine.process(TurnEngineInput(observation: blocked, obsSeq: 1, now: 1.0))
        let presented1 = presenter.present(out1.events, obsSeq: 1)
        var startID = ""
        var startTitle = ""
        for event in presented1.events {
            if case .toolCall(let id, let title, _, let status, false, _, _, _) = event, status == "in_progress" {
                startID = id
                startTitle = title
            }
        }
        XCTAssertTrue(startID.hasPrefix("fallback:"), startID)
        XCTAssertEqual(startTitle, "Check status")

        _ = engine.process(TurnEngineInput(observation: blocked, obsSeq: 2, now: 2.5))
        let finished = engine.finish(TurnEngineInput(observation: blocked, obsSeq: 3, now: 2.6, commitFinal: true))
        let presented2 = presenter.present(finished.events, obsSeq: 3)
        var endID = ""
        var endTitle = ""
        var endRawInput: [String: String] = [:]
        var endContent: String?
        for event in presented2.events {
            if case .toolCall(let id, let title, _, let status, true, let rawInput, let contentText, _) = event,
               status == "failed" {
                endID = id
                endTitle = title
                endRawInput = rawInput
                endContent = contentText
            }
        }
        XCTAssertEqual(endID, startID)
        XCTAssertEqual(endTitle, startTitle)
        XCTAssertEqual(endRawInput["failureReason"], TurnEngine.unresolvedConsentToolFailureReason)
        XCTAssertTrue(endContent?.contains(TurnEngine.unresolvedConsentToolFailureReason) ?? false)
    }

    func testMixedOpenAndCompletedToolsIdempotentFinishAndTimeout() {
        let engine = TurnEngine(
            thoughtPrefix: "thought-mixed",
            dbSettle: 0,
            dbCompleteSettle: 0,
            unresolvedConsentGrace: 2.0
        )
        let doneCall = DecodedToolCall(toolCallId: "tc-done", name: "read_file", summary: "Read file")
        var step1 = obs(markdown: "Read done.", stop: true, completion: .streaming, bytes: 10)
        step1.remyToolCalls = [doneCall]
        step1.goalStatus = .running
        let out1 = engine.process(TurnEngineInput(observation: step1, obsSeq: 1, now: 1.0))
        XCTAssertFalse(out1.events.contains {
            if case .toolCall(_, true, "completed", _, _) = $0 { return true }
            return false
        })

        let openA = DecodedToolCall(toolCallId: "tc-open-a", name: "git_status", summary: "Git status")
        let openB = DecodedToolCall(toolCallId: "tc-open-b", name: "git_diff", summary: "Git diff")
        var step2 = obs(markdown: "Read done.", stop: true, completion: .streaming, bytes: 10)
        step2.remyToolCalls = [doneCall, openA, openB]
        step2.hasToolConsentBlock = true
        step2.goalStatus = .blocked
        _ = engine.process(TurnEngineInput(observation: step2, obsSeq: 2, now: 2.0))
        _ = engine.process(TurnEngineInput(observation: step2, obsSeq: 3, now: 4.5))

        let finished = engine.finish(TurnEngineInput(observation: step2, obsSeq: 4, now: 4.6, commitFinal: true))
        let failedIDs = finished.events.compactMap { event -> String? in
            if case .toolCall(let call, true, "failed", _, _) = event { return call.toolCallId }
            return nil
        }
        XCTAssertEqual(Set(failedIDs), Set(["tc-done", "tc-open-a", "tc-open-b"]))

        // Duplicate finish is idempotent (no duplicate turnEnded).
        let again = engine.finish(TurnEngineInput(observation: step2, obsSeq: 5, now: 4.7, commitFinal: true))
        XCTAssertEqual(again.phase, .complete)
        XCTAssertFalse(again.events.contains { if case .turnEnded = $0 { return true }; return false })

        // Timeout during grace marks open tools failed and ends with timeout.
        let timeoutEngine = TurnEngine(
            thoughtPrefix: "thought-timeout",
            dbSettle: 0,
            dbCompleteSettle: 0,
            unresolvedConsentGrace: 10.0
        )
        _ = timeoutEngine.process(TurnEngineInput(observation: step2, obsSeq: 1, now: 1.0))
        let timedOut = timeoutEngine.markFailed(reason: "timeout")
        XCTAssertEqual(timedOut.phase, .failed)
        XCTAssertTrue(timedOut.events.contains {
            if case .turnEnded(let reason) = $0 { return reason == "timeout" }
            return false
        })
        let timeoutFailedIDs = timedOut.events.compactMap { event -> String? in
            if case .toolCall(let call, true, "failed", _, _) = event { return call.toolCallId }
            return nil
        }
        XCTAssertEqual(Set(timeoutFailedIDs), Set(["tc-done", "tc-open-a", "tc-open-b"]))
    }

    func testHostLevelConsentSkipsPermissionRequestAndPassesThroughReply() {
        let neutralApproval = ApprovalRequest(
            kind: "tool",
            title: "Action",
            target: "Tool",
            identity: "db-action-card:f13:neutral_4",
            stableIdentity: "db-action-card:f13:neutral_4",
            allowLabel: "OK",
            denyLabel: "Dismiss",
            allowButtonID: "ToolConsentActionButton_1",
            denyButtonID: "ToolConsentActionButton_0",
            allowActionField: 4,
            actionSemantics: .showConsentDialog
        )
        let driver = HostConsentScriptDriver(
            approval: neutralApproval,
            approvalPolls: 2,
            afterApprovalReply: "Gemini declined and continued normally."
        )
        let transport = RecordingPermissionTransport()
        let outcome = runHostConsentTurn(
            driver: driver,
            transport: transport,
            convergenceTimeout: "12"
        )
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(outcome.stopReason, "end_turn")
        XCTAssertEqual(transport.permissionRequestCount, 0)
        XCTAssertEqual(driver.recordedAllows, [false])
        XCTAssertEqual(driver.stopCalls, 0)
        let assistantText = transport.recordedMessageText()
        XCTAssertTrue(assistantText.contains("Gemini declined and continued normally."), assistantText)
        XCTAssertFalse(assistantText.contains("manual authorization confirmation in Gemini.app"), assistantText)
    }

    func testHostLevelConsentConvergenceTimeoutEndsCleanlyWithStructuredReason() {
        let cases: [(UInt64, ToolConsentActionSemantics, String)] = [
            (4, .showConsentDialog, "requires-user-consent"),
            (8, .connectExternalApp, "app-connection-required"),
            (10, .updateSettings, "requires-user-consent"),
        ]
        for (field, semantics, expectedReason) in cases {
            let approval = ApprovalRequest(
                kind: "tool",
                title: "Connect Tool",
                target: "Tool",
                identity: "db-action-card:f13:timeout_\(field)",
                stableIdentity: "db-action-card:f13:timeout_\(field)",
                allowLabel: "Continue",
                denyLabel: "Not now",
                allowButtonID: "ToolConsentActionButton_1",
                denyButtonID: "ToolConsentActionButton_0",
                allowActionField: field,
                actionSemantics: semantics
            )
            let driver = HostConsentScriptDriver(
                approval: approval,
                approvalPolls: .max,
                toolCalls: [DecodedToolCall(toolCallId: "tc-host-\(field)", name: "git_status", summary: "Git status")]
            )
            let transport = RecordingPermissionTransport()
            let outcome = runHostConsentTurn(
                driver: driver,
                transport: transport,
                convergenceTimeout: "0.08"
            )
            XCTAssertNil(outcome.failure)
            XCTAssertEqual(outcome.stopReason, "end_turn")
            XCTAssertEqual(transport.permissionRequestCount, 0)
            XCTAssertEqual(driver.recordedAllows, [false])
            XCTAssertEqual(driver.stopCalls, 1)
            XCTAssertTrue(
                transport.hasFailedToolCall(reasonSubstring: expectedReason),
                "expected failed tool call with reason \(expectedReason)"
            )
        }
    }

    func testUnexpectedSecondaryDialogCancelNotFoundConvergesWithoutRetry() {
        let inTaskApproval = ApprovalRequest(
            kind: "tool",
            title: "Run Action",
            target: "Tool",
            identity: "db-action-card:f13:unexpected_dialog",
            stableIdentity: "db-action-card:f13:unexpected_dialog",
            allowLabel: "Allow",
            denyLabel: "Cancel",
            allowButtonID: "ToolConsentActionButton_1",
            denyButtonID: "ToolConsentActionButton_0",
            allowActionField: nil,
            actionSemantics: .inTaskTool
        )
        let driver = HostConsentScriptDriver(
            approval: inTaskApproval,
            approvalPolls: .max,
            toolCalls: [DecodedToolCall(toolCallId: "tc-unexpected", name: "git_status", summary: "Git status")]
        )
        driver.resolveResult = ToolCardResolveResult(
            ok: true,
            reason: "ok",
            secondaryDialogOutcome: .unexpectedDialogCancelNotFound
        )
        let transport = RecordingPermissionTransport()
        let outcome = runHostConsentTurn(
            driver: driver,
            transport: transport,
            convergenceTimeout: "0.08"
        )
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(outcome.stopReason, "end_turn")
        XCTAssertEqual(transport.permissionRequestCount, 1)
        XCTAssertEqual(driver.recordedAllows, [true])
        XCTAssertEqual(driver.stopCalls, 1)
        XCTAssertTrue(transport.hasFailedToolCall(reasonSubstring: "requires-user-consent"))
        let notice = transport.recordedMessageText()
        XCTAssertTrue(notice.contains("no button was clicked automatically"), notice)
        XCTAssertFalse(notice.contains("Automatic authorization was declined"), notice)
    }

    func testSameApprovalNewReplyTextDoesNotClearConvergenceAndSettlesCleanly() {
        let approval = ApprovalRequest(
            kind: "tool",
            title: "Run Action",
            target: "Tool",
            identity: "db-action-card:f13:same_card_new_text",
            stableIdentity: "db-action-card:f13:same_card_new_text",
            allowLabel: "Allow",
            denyLabel: "Cancel",
            allowButtonID: "ToolConsentActionButton_1",
            denyButtonID: "ToolConsentActionButton_0",
            allowActionField: nil,
            actionSemantics: .inTaskTool
        )
        let logDir = FileManager.default.temporaryDirectory.appendingPathComponent("b1-conv-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: logDir) }
        let log = TurnLog(environment: [:], directory: logDir)
        let recorder = TurnTraceRecorder(turnLog: log)
        let trace = TurnTrace(logDir: logDir, traceDir: logDir, env: [:])
        let driver = HostConsentScriptDriver(
            approval: approval,
            approvalPolls: .max,
            markdownAfterFirstPoll: "Gemini declined inline."
        )
        let transport = RecordingPermissionTransport()
        let flow = TurnPermissionFlow(driver: driver, transport: transport, turnLog: log, recorder: recorder)

        var permissions = PermissionGate()
        var approvalClick = ApprovalClickCoordinator(policy: .instant)
        let control = TurnControl()
        var settledConvergence: PostClickConvergence?

        let firstSample = TurnObservation(
            thoughtText: "",
            markdown: "partial",
            stopVisible: true,
            byteSize: 7,
            approval: approval,
            blocksFinish: true,
            replyFromDB: true,
            dbCompletion: .streaming,
            goalStatus: .blocked
        )
        let step1 = flow.handleApprovalPoll(
            approval: approval,
            sample: firstSample,
            sessionId: "s-b1",
            chatUUID: "c-b1",
            turnId: "t-b1",
            obsSeq: 1,
            turnDeadline: nil,
            trace: trace,
            control: control,
            permissions: &permissions,
            approvalClick: &approvalClick,
            convergenceTimeout: 12.0,
            finishClientCancel: { .stop("cancelled") },
            finishPermissionCancel: { .stop("cancelled") },
            failPermissionClick: { .failure($0) },
            finishConvergenceTimeout: { conv in
                settledConvergence = conv
                return .stop("end_turn")
            }
        )
        if case .continueLoop = step1 {} else {
            TestLog.fail("expected continueLoop after initial approval click")
        }
        XCTAssertNotNil(approvalClick.convergence)
        XCTAssertFalse(approvalClick.convergence?.hasObservedNewReply ?? true)

        var updatedSample = firstSample
        updatedSample.markdown = "Gemini declined inline."
        updatedSample.byteSize = updatedSample.markdown.count
        _ = driver.observation(chatUUID: "c-b1")
        let step2 = flow.handleApprovalPoll(
            approval: approval,
            sample: updatedSample,
            sessionId: "s-b1",
            chatUUID: "c-b1",
            turnId: "t-b1",
            obsSeq: 2,
            turnDeadline: nil,
            trace: trace,
            control: control,
            permissions: &permissions,
            approvalClick: &approvalClick,
            convergenceTimeout: 12.0,
            finishClientCancel: { .stop("cancelled") },
            finishPermissionCancel: { .stop("cancelled") },
            failPermissionClick: { .failure($0) },
            finishConvergenceTimeout: { conv in
                settledConvergence = conv
                return .stop("end_turn")
            }
        )
        if case .continueLoop = step2 {} else {
            TestLog.fail("expected continueLoop when same approval gets new reply text")
        }
        XCTAssertNotNil(approvalClick.convergence, "convergence must not be cleared while approval is still active")
        XCTAssertTrue(approvalClick.convergence?.hasObservedNewReply ?? false)
        XCTAssertEqual(approvalClick.convergence?.baselineMarkdown, "Gemini declined inline.")

        // Once convergence timeout elapses with no further text, it settles via finishConvergenceTimeout
        // with hasObservedNewReply == true so TurnExecutor ends cleanly without an error notice.
        let step3 = flow.handleApprovalPoll(
            approval: approval,
            sample: updatedSample,
            sessionId: "s-b1",
            chatUUID: "c-b1",
            turnId: "t-b1",
            obsSeq: 3,
            turnDeadline: nil,
            trace: trace,
            control: control,
            permissions: &permissions,
            approvalClick: &approvalClick,
            convergenceTimeout: 0.0,
            allowConvergenceTimeout: 0.0,
            finishClientCancel: { .stop("cancelled") },
            finishPermissionCancel: { .stop("cancelled") },
            failPermissionClick: { .failure($0) },
            finishConvergenceTimeout: { conv in
                settledConvergence = conv
                return .stop("end_turn")
            }
        )
        if case .finish = step3 {} else {
            TestLog.fail("expected finish after convergence timeout on stalled approval")
        }
        XCTAssertNil(approvalClick.convergence)
        XCTAssertTrue(settledConvergence?.hasObservedNewReply ?? false)
    }

    func testNormalSuccessClickStuckBlockedConvergesAndTimesOut() {
        let inTaskApproval = ApprovalRequest(
            kind: "tool",
            title: "Run Tool",
            target: "Tool",
            identity: "db-action-card:f13:normal_stuck_blocked",
            stableIdentity: "db-action-card:f13:normal_stuck_blocked",
            allowLabel: "Allow",
            denyLabel: "Cancel",
            allowButtonID: "ToolConsentActionButton_1",
            denyButtonID: "ToolConsentActionButton_0",
            allowActionField: nil,
            actionSemantics: .inTaskTool
        )
        let driver = HostConsentScriptDriver(
            approval: inTaskApproval,
            approvalPolls: .max,
            toolCalls: [DecodedToolCall(toolCallId: "tc-normal-stuck", name: "git_status", summary: "Git status")]
        )
        driver.resolveResult = .success
        let transport = RecordingPermissionTransport()
        let outcome = runHostConsentTurn(
            driver: driver,
            transport: transport,
            convergenceTimeout: "0.08"
        )
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(outcome.stopReason, "end_turn")
        XCTAssertEqual(transport.permissionRequestCount, 1)
        XCTAssertEqual(driver.recordedAllows, [true])
        XCTAssertEqual(driver.stopCalls, 1)
        XCTAssertTrue(transport.hasFailedToolCall(reasonSubstring: "permission-not-converged"))
        let notice = transport.recordedMessageText()
        XCTAssertTrue(notice.contains("remained waiting for confirmation"), notice)
    }

    func testCrossCardSwitchClearsOldConvergenceAndRetry() {
        let approvalA = ApprovalRequest(
            kind: "tool",
            title: "Card A",
            target: "ToolA",
            identity: "db-action-card:f13:card_a",
            stableIdentity: "db-action-card:f13:card_a",
            allowLabel: "Allow",
            denyLabel: "Cancel",
            allowButtonID: "ToolConsentActionButton_1",
            denyButtonID: "ToolConsentActionButton_0",
            allowActionField: nil,
            actionSemantics: .inTaskTool
        )
        let approvalB = ApprovalRequest(
            kind: "tool",
            title: "Card B",
            target: "ToolB",
            identity: "db-action-card:f13:card_b",
            stableIdentity: "db-action-card:f13:card_b",
            allowLabel: "Allow",
            denyLabel: "Cancel",
            allowButtonID: "ToolConsentActionButton_1",
            denyButtonID: "ToolConsentActionButton_0",
            allowActionField: nil,
            actionSemantics: .inTaskTool
        )
        let logDir = FileManager.default.temporaryDirectory.appendingPathComponent("cross-card-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: logDir) }
        let log = TurnLog(environment: [:], directory: logDir)
        let recorder = TurnTraceRecorder(turnLog: log)
        let trace = TurnTrace(logDir: logDir, traceDir: logDir, env: [:])
        let driver = HostConsentScriptDriver(approval: approvalA, approvalPolls: .max)
        let transport = RecordingPermissionTransport()
        let flow = TurnPermissionFlow(driver: driver, transport: transport, turnLog: log, recorder: recorder)

        var permissions = PermissionGate()
        var approvalClick = ApprovalClickCoordinator(policy: .instant)
        let control = TurnControl()

        let sampleA = TurnObservation(
            thoughtText: "",
            markdown: "partial A",
            stopVisible: true,
            byteSize: 9,
            approval: approvalA,
            blocksFinish: true,
            replyFromDB: true,
            dbCompletion: .streaming,
            goalStatus: .blocked
        )
        _ = flow.handleApprovalPoll(
            approval: approvalA,
            sample: sampleA,
            sessionId: "s-cross",
            chatUUID: "c-cross",
            turnId: "t-cross",
            obsSeq: 1,
            turnDeadline: nil,
            trace: trace,
            control: control,
            permissions: &permissions,
            approvalClick: &approvalClick,
            convergenceTimeout: 12.0,
            finishClientCancel: { .stop("cancelled") },
            finishPermissionCancel: { .stop("cancelled") },
            failPermissionClick: { .failure($0) }
        )
        XCTAssertEqual(approvalClick.convergence?.dedupKey, approvalA.dedupKey)
        // Seed a stale retry tracker for card A to ensure claiming card B clears both retry and convergence.
        approvalClick.recordFirstClickFailure(approval: approvalA, allow: true, now: 1)
        XCTAssertEqual(approvalClick.retry?.dedupKey, approvalA.dedupKey)

        // Immediately switch to card B with no nil-approval poll in between.
        let sampleB = TurnObservation(
            thoughtText: "",
            markdown: "partial B",
            stopVisible: true,
            byteSize: 9,
            approval: approvalB,
            blocksFinish: true,
            replyFromDB: true,
            dbCompletion: .streaming,
            goalStatus: .blocked
        )
        driver.resolveResult = .failure("card-not-found:s0/c0/o0")
        _ = flow.handleApprovalPoll(
            approval: approvalB,
            sample: sampleB,
            sessionId: "s-cross",
            chatUUID: "c-cross",
            turnId: "t-cross",
            obsSeq: 2,
            turnDeadline: nil,
            trace: trace,
            control: control,
            permissions: &permissions,
            approvalClick: &approvalClick,
            convergenceTimeout: 12.0,
            finishClientCancel: { .stop("cancelled") },
            finishPermissionCancel: { .stop("cancelled") },
            failPermissionClick: { .failure($0) }
        )
        XCTAssertEqual(transport.permissionRequestCount, 2, "card B must be claimed cleanly")
        XCTAssertNil(approvalClick.convergence, "old convergence from card A must be cleared when switching to card B")
        XCTAssertEqual(approvalClick.retry?.dedupKey, approvalB.dedupKey, "retry must belong to card B, not card A")
    }

    func testPermissionConvergenceTimeoutBoundaries() {
        let key = "GEMINI_TASK_ACP_PERMISSION_CONVERGENCE_TIMEOUT"
        let def = RuntimeConfig.defaultPermissionConvergenceTimeout
        XCTAssertEqual(RuntimeConfig.permissionConvergenceTimeout(environment: [:]), def)
        XCTAssertEqual(RuntimeConfig.permissionConvergenceTimeout(environment: [key: ""]), def)
        XCTAssertEqual(RuntimeConfig.permissionConvergenceTimeout(environment: [key: "0"]), 0)
        XCTAssertEqual(RuntimeConfig.permissionConvergenceTimeout(environment: [key: "2.5"]), 2.5)
        XCTAssertEqual(RuntimeConfig.permissionConvergenceTimeout(environment: [key: "-1"]), def)
        XCTAssertEqual(RuntimeConfig.permissionConvergenceTimeout(environment: [key: "abc"]), def)
        XCTAssertEqual(RuntimeConfig.permissionConvergenceTimeout(environment: [key: "nan"]), def)
        XCTAssertEqual(RuntimeConfig.permissionConvergenceTimeout(environment: [key: "inf"]), def)
    }

    func testDefensiveCancelledUnexpectedDialogEndToEnd() {
        let inTaskApproval = ApprovalRequest(
            kind: "tool",
            title: "Run Action",
            target: "Tool",
            identity: "db-action-card:f13:defensive_cancel_e2e",
            stableIdentity: "db-action-card:f13:defensive_cancel_e2e",
            allowLabel: "Allow",
            denyLabel: "Cancel",
            allowButtonID: "ToolConsentActionButton_1",
            denyButtonID: "ToolConsentActionButton_0",
            allowActionField: nil,
            actionSemantics: .inTaskTool
        )
        let driver = HostConsentScriptDriver(
            approval: inTaskApproval,
            approvalPolls: .max,
            toolCalls: [DecodedToolCall(toolCallId: "tc-defensive-cancel", name: "git_status", summary: "Git status")]
        )
        driver.resolveResult = ToolCardResolveResult(
            ok: true,
            reason: "ok",
            secondaryDialogOutcome: .defensiveCancelledUnexpectedDialog(viaIdentifier: true)
        )
        let transport = RecordingPermissionTransport()
        let outcome = runHostConsentTurn(
            driver: driver,
            transport: transport,
            convergenceTimeout: "0.08"
        )
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(outcome.stopReason, "end_turn")
        XCTAssertEqual(transport.permissionRequestCount, 1)
        XCTAssertEqual(driver.recordedAllows, [true])
        XCTAssertEqual(driver.stopCalls, 1)
        XCTAssertTrue(transport.hasFailedToolCall(reasonSubstring: "requires-user-consent"))
        let notice = transport.recordedMessageText()
        XCTAssertTrue(notice.contains("automatically cancelled"), notice)
    }

    func testPostClickReplySettledEndToEndWithActiveApproval() {
        let hostApproval = ApprovalRequest(
            kind: "tool",
            title: "Connect Git",
            target: "Git",
            identity: "db-action-card:f13:b1_active_approval_reply",
            stableIdentity: "db-action-card:f13:b1_active_approval_reply",
            allowLabel: "Continue",
            denyLabel: "Not now",
            allowButtonID: "ToolConsentActionButton_1",
            denyButtonID: "ToolConsentActionButton_0",
            allowActionField: 8,
            actionSemantics: .connectExternalApp
        )
        let driver = HostConsentScriptDriver(
            approval: hostApproval,
            approvalPolls: .max,
            toolCalls: [DecodedToolCall(toolCallId: "tc-b1-git", name: "git_status", summary: "Git status")],
            markdownAfterFirstPoll: "Git is not connected; I will continue without Git tools."
        )
        driver.stopVisibleWhileApproved = false
        let transport = RecordingPermissionTransport()
        let outcome = runHostConsentTurn(
            driver: driver,
            transport: transport,
            convergenceTimeout: "0.08"
        )
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(outcome.stopReason, "end_turn")
        XCTAssertEqual(transport.permissionRequestCount, 0)
        XCTAssertEqual(driver.recordedAllows, [false])
        XCTAssertEqual(driver.stopCalls, 0, "should not call stopConversation when stopVisible is false")
        let assistantText = transport.recordedMessageText()
        XCTAssertTrue(assistantText.contains("Git is not connected; I will continue without Git tools."), assistantText)
        XCTAssertFalse(assistantText.contains("no follow-up reply"), assistantText)
        XCTAssertFalse(assistantText.contains("in Gemini.app"), assistantText)
        XCTAssertTrue(
            transport.hasFailedToolCall(reasonSubstring: "app-connection-required"),
            "open tool call must be closed as failed instead of remaining in_progress"
        )
    }

    func testHostLevelDenyRetryKeepsAllowFalseAndSkipsPermissionRequest() {
        let hostApproval = ApprovalRequest(
            kind: "tool",
            title: "Connect Git",
            target: "Git",
            identity: "db-action-card:f13:deny_retry_8",
            stableIdentity: "db-action-card:f13:deny_retry_8",
            allowLabel: "Continue",
            denyLabel: "Not now",
            allowButtonID: "ToolConsentActionButton_1",
            denyButtonID: "ToolConsentActionButton_0",
            allowActionField: 8,
            actionSemantics: .connectExternalApp
        )
        let driver = HostConsentScriptDriver(
            approval: hostApproval,
            approvalPolls: 5,
            afterApprovalReply: "Declined after retry."
        )
        driver.resolveScript = { callNumber in
            callNumber == 1 ? .failure("card-not-found:s0/c0/o0") : .success
        }
        let transport = RecordingPermissionTransport()
        let outcome = runHostConsentTurn(
            driver: driver,
            transport: transport,
            convergenceTimeout: "12"
        )
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(outcome.stopReason, "end_turn")
        XCTAssertEqual(transport.permissionRequestCount, 0)
        XCTAssertEqual(driver.recordedAllows, [false, false])
        XCTAssertEqual(driver.stopCalls, 0)
        let assistantText = transport.recordedMessageText()
        XCTAssertTrue(assistantText.contains("Declined after retry."), assistantText)
    }

    func testUnexpectedDialogUntouchedConvergesAndTimesOut() {
        let inTaskApproval = ApprovalRequest(
            kind: "tool",
            title: "Run Action",
            target: "Tool",
            identity: "db-action-card:f13:unexpected_untouched",
            stableIdentity: "db-action-card:f13:unexpected_untouched",
            allowLabel: "Allow",
            denyLabel: "Cancel",
            allowButtonID: "ToolConsentActionButton_1",
            denyButtonID: "ToolConsentActionButton_0",
            allowActionField: nil,
            actionSemantics: .inTaskTool
        )
        let driver = HostConsentScriptDriver(
            approval: inTaskApproval,
            approvalPolls: .max,
            toolCalls: [DecodedToolCall(toolCallId: "tc-untouched", name: "git_status", summary: "Git status")]
        )
        driver.resolveResult = ToolCardResolveResult(
            ok: true,
            reason: "ok",
            secondaryDialogOutcome: .unexpectedDialogUntouched
        )
        let transport = RecordingPermissionTransport()
        let outcome = runHostConsentTurn(
            driver: driver,
            transport: transport,
            convergenceTimeout: "0.08"
        )
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(outcome.stopReason, "end_turn")
        XCTAssertEqual(transport.permissionRequestCount, 1)
        XCTAssertEqual(driver.recordedAllows, [true])
        XCTAssertEqual(driver.stopCalls, 1)
        XCTAssertTrue(transport.hasFailedToolCall(reasonSubstring: "requires-user-consent"))
        let notice = transport.recordedMessageText()
        XCTAssertTrue(notice.contains("automatic cancellation did not take effect"), notice)
    }

    func testTurnTraceRecorderLogsRedactedPermissionClickFields() {
        let logDir = FileManager.default.temporaryDirectory.appendingPathComponent("trace-click-audit-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: logDir) }
        let logFile = URL(fileURLWithPath: logDir).appendingPathComponent("turn.log").path
        let log = TurnLog(environment: ["GEMINI_TASK_ACP_LOG": logFile], directory: logDir)
        log.begin(sessionId: "s-audit", chatUUID: "c-audit", prompt: "p")
        let recorder = TurnTraceRecorder(turnLog: log)
        let resolve = ToolCardResolveResult(
            ok: true,
            reason: "ok",
            secondaryDialogOutcome: .defensiveCancelledUnexpectedDialog(viaIdentifier: true),
            secondaryChecked: true,
            allowActionField: 8,
            actionSemantics: ToolConsentActionSemantics.connectExternalApp.rawValue,
            clickedButtonID: "ToolConsentActionButton_0",
            clickedMatchPriority: 4
        )
        recorder.logPermissionClick(
            allow: false,
            resolve: resolve,
            turnId: "t-audit",
            obsSeq: 3,
            decisionOverride: "deny-host-consent"
        )
        let content = (try? String(contentsOfFile: logFile, encoding: .utf8)) ?? ""
        XCTAssertTrue(content.contains("decision=deny-host-consent"), content)
        XCTAssertTrue(content.contains("actionField=8"), content)
        XCTAssertTrue(content.contains("semantics=connectExternalApp"), content)
        XCTAssertTrue(content.contains("buttonID=ToolConsentActionButton_0"), content)
        XCTAssertTrue(content.contains("matchPrio=4"), content)
        XCTAssertTrue(content.contains("allow=0"), content)
        XCTAssertTrue(content.contains("secondary=defensive-cancel-id"), content)
        XCTAssertTrue(content.contains("secondaryChecked=1"), content)

        recorder.logPostClickProbe(
            probe: PostClickAXProbe(
                cardState: .declined,
                stopVisibleAX: false,
                secondaryDialogOutcome: .none,
                secondaryChecked: true
            ),
            turnId: "t-audit",
            obsSeq: 4
        )
        let afterProbe = (try? String(contentsOfFile: logFile, encoding: .utf8)) ?? ""
        XCTAssertTrue(afterProbe.contains("postClickCard=declined"), afterProbe)
        XCTAssertTrue(afterProbe.contains("postClickStopAX=0"), afterProbe)
    }

    func testHostLevelDenyBlindIDBlockedDoesNotRetryInfinitely() {
        let approval = ApprovalRequest(
            kind: "tool",
            title: "Connect Git",
            target: "Git",
            identity: "db-action-card:f13:blind_id",
            stableIdentity: "db-action-card:f13:blind_id",
            allowLabel: "Continue",
            denyLabel: "Not now",
            allowButtonID: "ToolConsentActionButton_1",
            denyButtonID: "ToolConsentActionButton_0",
            allowActionField: 8,
            actionSemantics: .connectExternalApp
        )
        let driver = ScriptPermissionDriver(approval: approval, approvalPolls: 5)
        driver.resolveScript = { _ in
            ToolCardResolveResult(
                ok: false,
                reason: "host-level-deny-blind-id-blocked",
                allowActionField: 8,
                actionSemantics: ToolConsentActionSemantics.connectExternalApp.rawValue,
                clickedButtonID: "ToolConsentActionButton_0",
                clickedMatchPriority: 2
            )
        }
        let logDir = FileManager.default.temporaryDirectory.appendingPathComponent("blind-id-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: logDir) }
        let log = TurnLog(environment: [:], directory: logDir)
        let transport = RecordingPermissionTransport()
        let recorder = TurnTraceRecorder(turnLog: log)
        let flow = TurnPermissionFlow(driver: driver, transport: transport, turnLog: log, recorder: recorder)
        let sample = TurnObservation(
            thoughtText: "",
            markdown: "waiting",
            stopVisible: true,
            byteSize: 7,
            approval: approval,
            blocksFinish: true,
            replyFromDB: true,
            dbCompletion: .streaming
        )
        var permissions = PermissionGate()
        var approvalClick = ApprovalClickCoordinator(policy: .production)
        let trace = TurnTrace(logDir: logDir, traceDir: logDir, env: [:])
        var failureMessage: String?
        let step = flow.handleApprovalPoll(
            approval: approval,
            sample: sample,
            sessionId: "s-blind",
            chatUUID: "c-blind",
            turnId: "t-blind",
            obsSeq: 1,
            turnDeadline: nil,
            trace: trace,
            control: TurnControl(),
            permissions: &permissions,
            approvalClick: &approvalClick,
            finishClientCancel: { .stop("cancelled") },
            finishPermissionCancel: { .stop("cancelled") },
            failPermissionClick: { msg in
                failureMessage = msg
                return .failure(msg)
            }
        )
        guard case .finish(let outcome) = step else {
            return XCTFail("expected immediate non-retryable failure")
        }
        XCTAssertEqual(driver.resolveCallCount, 1)
        XCTAssertEqual(transport.permissionRequestCount, 0)
        XCTAssertEqual(outcome.failure, failureMessage)
        XCTAssertTrue(failureMessage?.contains("host-level-deny-blind-id-blocked") == true)
    }

    func testHostLevelDenyPostClickAXDeclinedFastSettles() {
        let approval = ApprovalRequest(
            kind: "tool",
            title: "Connect Git",
            target: "Git",
            identity: "db-action-card:f13:fast_settle",
            stableIdentity: "db-action-card:f13:fast_settle",
            allowLabel: "Continue",
            denyLabel: "Not now",
            allowButtonID: "ToolConsentActionButton_1",
            denyButtonID: "ToolConsentActionButton_0",
            allowActionField: 8,
            actionSemantics: .connectExternalApp
        )
        let driver = ScriptPermissionDriver(approval: approval, approvalPolls: 5)
        driver.resolveScript = { _ in
            ToolCardResolveResult(
                ok: true,
                reason: "ok",
                secondaryDialogOutcome: .none,
                secondaryChecked: true,
                allowActionField: 8,
                actionSemantics: ToolConsentActionSemantics.connectExternalApp.rawValue,
                clickedButtonID: "ToolConsentActionButton_0",
                clickedMatchPriority: 4
            )
        }
        let logDir = FileManager.default.temporaryDirectory.appendingPathComponent("fast-settle-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: logDir) }
        let logFile = URL(fileURLWithPath: logDir).appendingPathComponent("turn.log").path
        let log = TurnLog(environment: ["GEMINI_TASK_ACP_LOG": logFile], directory: logDir)
        log.begin(sessionId: "s-fast", chatUUID: "c-fast", prompt: "p")
        let transport = RecordingPermissionTransport()
        let recorder = TurnTraceRecorder(turnLog: log)
        let flow = TurnPermissionFlow(
            driver: driver,
            transport: transport,
            turnLog: log,
            recorder: recorder,
            probePostClick: { _, _ in
                PostClickAXProbe(cardState: .declined, stopVisibleAX: false, secondaryDialogOutcome: .none, secondaryChecked: true)
            }
        )
        let sample = TurnObservation(
            thoughtText: "",
            markdown: "waiting",
            stopVisible: true,
            byteSize: 7,
            approval: approval,
            blocksFinish: true,
            replyFromDB: true,
            dbCompletion: .streaming
        )
        var permissions = PermissionGate()
        var approvalClick = ApprovalClickCoordinator(policy: .instant)
        let trace = TurnTrace(logDir: logDir, traceDir: logDir, env: [:])

        // First poll: claims host-level approval and clicks deny.
        let first = flow.handleApprovalPoll(
            approval: approval,
            sample: sample,
            sessionId: "s-fast",
            chatUUID: "c-fast",
            turnId: "t-fast",
            obsSeq: 1,
            turnDeadline: nil,
            trace: trace,
            control: TurnControl(),
            permissions: &permissions,
            approvalClick: &approvalClick,
            convergenceTimeout: 12.0,
            fastSettleCalmPeriod: 0.05,
            finishClientCancel: { .stop("cancelled") },
            finishPermissionCancel: { .stop("cancelled") },
            failPermissionClick: { .failure($0) }
        )
        if case .finish = first {
            return XCTFail("should not finish on initial click poll")
        }

        // Second poll starts the calm timer; third poll after calm period finishes immediately without waiting 12s.
        var settledConvergence: PostClickConvergence?
        let second = flow.handleApprovalPoll(
            approval: approval,
            sample: sample,
            sessionId: "s-fast",
            chatUUID: "c-fast",
            turnId: "t-fast",
            obsSeq: 2,
            turnDeadline: nil,
            trace: trace,
            control: TurnControl(),
            permissions: &permissions,
            approvalClick: &approvalClick,
            convergenceTimeout: 12.0,
            fastSettleCalmPeriod: 0.05,
            finishClientCancel: { .stop("cancelled") },
            finishPermissionCancel: { .stop("cancelled") },
            failPermissionClick: { .failure($0) },
            finishConvergenceTimeout: { conv in
                settledConvergence = conv
                return .stop("end_turn")
            }
        )
        if case .finish = second {
            return XCTFail("should wait for calm period before fast-settling")
        }
        Thread.sleep(forTimeInterval: 0.07)
        let third = flow.handleApprovalPoll(
            approval: approval,
            sample: sample,
            sessionId: "s-fast",
            chatUUID: "c-fast",
            turnId: "t-fast",
            obsSeq: 3,
            turnDeadline: nil,
            trace: trace,
            control: TurnControl(),
            permissions: &permissions,
            approvalClick: &approvalClick,
            convergenceTimeout: 12.0,
            fastSettleCalmPeriod: 0.05,
            finishClientCancel: { .stop("cancelled") },
            finishPermissionCancel: { .stop("cancelled") },
            failPermissionClick: { .failure($0) },
            finishConvergenceTimeout: { conv in
                settledConvergence = conv
                return .stop("end_turn")
            }
        )
        guard case .finish(let outcome) = third else {
            return XCTFail("expected fast-settle finish after calm period")
        }
        XCTAssertEqual(outcome.stopReason, "end_turn")
        XCTAssertEqual(settledConvergence?.lastPostClickCardState, .declined)
        XCTAssertEqual(settledConvergence?.lastPostClickStopAX, false)
        let content = (try? String(contentsOfFile: logFile, encoding: .utf8)) ?? ""
        XCTAssertTrue(content.contains("postClickCard=declined"), content)
        XCTAssertTrue(content.contains("postClickStopAX=0"), content)
    }

    func testHostLevelDenyPostClickAXStopVisibleWaitsForReply() {
        let approval = ApprovalRequest(
            kind: "tool",
            title: "Connect Git",
            target: "Git",
            identity: "db-action-card:f13:stop_visible",
            stableIdentity: "db-action-card:f13:stop_visible",
            allowLabel: "Continue",
            denyLabel: "Not now",
            allowButtonID: "ToolConsentActionButton_1",
            denyButtonID: "ToolConsentActionButton_0",
            allowActionField: 8,
            actionSemantics: .connectExternalApp
        )
        let driver = ScriptPermissionDriver(approval: approval, approvalPolls: 5)
        driver.resolveScript = { _ in
            ToolCardResolveResult(
                ok: true,
                reason: "ok",
                secondaryDialogOutcome: .none,
                secondaryChecked: true,
                allowActionField: 8,
                actionSemantics: ToolConsentActionSemantics.connectExternalApp.rawValue,
                clickedButtonID: "ToolConsentActionButton_0",
                clickedMatchPriority: 4
            )
        }
        let logDir = FileManager.default.temporaryDirectory.appendingPathComponent("stop-visible-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: logDir) }
        let log = TurnLog(environment: [:], directory: logDir)
        let transport = RecordingPermissionTransport()
        let recorder = TurnTraceRecorder(turnLog: log)
        let flow = TurnPermissionFlow(
            driver: driver,
            transport: transport,
            turnLog: log,
            recorder: recorder,
            probePostClick: { _, _ in
                PostClickAXProbe(cardState: .gone, stopVisibleAX: true, secondaryDialogOutcome: .none, secondaryChecked: true)
            }
        )
        let waitingSample = TurnObservation(
            thoughtText: "",
            markdown: "waiting",
            stopVisible: true,
            byteSize: 7,
            approval: approval,
            blocksFinish: true,
            replyFromDB: true,
            dbCompletion: .streaming
        )
        var permissions = PermissionGate()
        var approvalClick = ApprovalClickCoordinator(policy: .instant)
        let trace = TurnTrace(logDir: logDir, traceDir: logDir, env: [:])

        _ = flow.handleApprovalPoll(
            approval: approval,
            sample: waitingSample,
            sessionId: "s-stop",
            chatUUID: "c-stop",
            turnId: "t-stop",
            obsSeq: 1,
            turnDeadline: nil,
            trace: trace,
            control: TurnControl(),
            permissions: &permissions,
            approvalClick: &approvalClick,
            convergenceTimeout: 12.0,
            fastSettleCalmPeriod: 0.0,
            finishClientCancel: { .stop("cancelled") },
            finishPermissionCancel: { .stop("cancelled") },
            failPermissionClick: { .failure($0) }
        )
        let second = flow.handleApprovalPoll(
            approval: approval,
            sample: waitingSample,
            sessionId: "s-stop",
            chatUUID: "c-stop",
            turnId: "t-stop",
            obsSeq: 2,
            turnDeadline: nil,
            trace: trace,
            control: TurnControl(),
            permissions: &permissions,
            approvalClick: &approvalClick,
            convergenceTimeout: 12.0,
            fastSettleCalmPeriod: 0.0,
            finishClientCancel: { .stop("cancelled") },
            finishPermissionCancel: { .stop("cancelled") },
            failPermissionClick: { .failure($0) }
        )
        if case .finish = second {
            return XCTFail("must not fast-settle while real AX Stop is still visible")
        }
        XCTAssertEqual(approvalClick.convergence?.lastPostClickCardState, .gone)
        XCTAssertEqual(approvalClick.convergence?.lastPostClickStopAX, true)
        XCTAssertNil(approvalClick.convergence?.declinedOrGoneSince)

        // When DB delivers new reply text, convergence tracks progress instead of timing out.
        let replySample = TurnObservation(
            thoughtText: "",
            markdown: "Gemini follow-up reply after deny",
            stopVisible: false,
            byteSize: 33,
            approval: approval,
            blocksFinish: false,
            replyFromDB: true,
            dbCompletion: .complete
        )
        let third = flow.handleApprovalPoll(
            approval: approval,
            sample: replySample,
            sessionId: "s-stop",
            chatUUID: "c-stop",
            turnId: "t-stop",
            obsSeq: 3,
            turnDeadline: nil,
            trace: trace,
            control: TurnControl(),
            permissions: &permissions,
            approvalClick: &approvalClick,
            convergenceTimeout: 12.0,
            fastSettleCalmPeriod: 0.0,
            finishClientCancel: { .stop("cancelled") },
            finishPermissionCancel: { .stop("cancelled") },
            failPermissionClick: { .failure($0) }
        )
        if case .finish = third {
            return XCTFail("should keep waiting and pass through new reply text")
        }
        XCTAssertEqual(approvalClick.convergence?.hasObservedNewReply, true)
        XCTAssertEqual(approvalClick.convergence?.baselineMarkdown, "Gemini follow-up reply after deny")
    }

    func testPostClickConvergenceTotalCapAndJitterRegression() {
        // 1. Pure PostClickConvergence.isTotalCapExceeded / isTimedOut unit checks.
        let conv = PostClickConvergence(
            dedupKey: "k-cap",
            clickedAt: 100.0,
            startedAt: 100.0,
            reasonCode: "requires-user-consent",
            failureDetail: "detail",
            noticeText: "notice",
            baselineMarkdown: "A",
            allowActionField: 8,
            semantics: ToolConsentActionSemantics.connectExternalApp.rawValue
        )
        // timeout == 0 must NOT trip totalCap before 60s has elapsed.
        XCTAssertFalse(conv.isTotalCapExceeded(at: 100.0, timeout: 0.0))
        XCTAssertFalse(conv.isTotalCapExceeded(at: 159.9, timeout: 0.0))
        XCTAssertTrue(conv.isTotalCapExceeded(at: 160.0, timeout: 0.0))
        // totalCap scales as max(timeout * 4, 60.0) when timeout > 15s.
        XCTAssertFalse(conv.isTotalCapExceeded(at: 179.9, timeout: 20.0))
        XCTAssertTrue(conv.isTotalCapExceeded(at: 180.0, timeout: 20.0))
        // Even if clickedAt was refreshed to `now`, isTimedOut still triggers once startedAt hits totalCap.
        var refreshed = conv
        refreshed.clickedAt = 160.0
        XCTAssertTrue(refreshed.isTimedOut(at: 160.0, timeout: 12.0))
        refreshed.clickedAt = 159.0
        XCTAssertFalse(refreshed.isTimedOut(at: 159.0, timeout: 12.0))

        // 2. Regression: per-poll markdown jitter ("A" <-> "B") must still hit totalCap in TurnPermissionFlow.
        let approval = ApprovalRequest(
            kind: "tool",
            title: "Connect Git",
            target: "Git",
            identity: "db-action-card:f13:jitter_cap",
            stableIdentity: "db-action-card:f13:jitter_cap",
            allowLabel: "Continue",
            denyLabel: "Not now",
            allowButtonID: "ToolConsentActionButton_1",
            denyButtonID: "ToolConsentActionButton_0",
            allowActionField: 8,
            actionSemantics: .connectExternalApp
        )
        let logDir = FileManager.default.temporaryDirectory.appendingPathComponent("jitter-cap-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: logDir) }
        let log = TurnLog(environment: [:], directory: logDir)
        let recorder = TurnTraceRecorder(turnLog: log)
        let trace = TurnTrace(logDir: logDir, traceDir: logDir, env: [:])
        let driver = HostConsentScriptDriver(approval: approval, approvalPolls: .max)
        let transport = RecordingPermissionTransport()
        let flow = TurnPermissionFlow(driver: driver, transport: transport, turnLog: log, recorder: recorder)

        var permissions = PermissionGate()
        _ = permissions.claim(approval)
        var approvalClick = ApprovalClickCoordinator(policy: .instant)
        let now = Date().timeIntervalSince1970
        approvalClick.beginConvergence(PostClickConvergence(
            dedupKey: approval.dedupKey,
            clickedAt: now,
            startedAt: now,
            reasonCode: "app-connection-required",
            failureDetail: "detail",
            noticeText: "notice",
            baselineMarkdown: "A",
            allowActionField: 8,
            semantics: ToolConsentActionSemantics.connectExternalApp.rawValue
        ))

        let sampleB = TurnObservation(
            thoughtText: "",
            markdown: "B",
            stopVisible: true,
            byteSize: 1,
            approval: approval,
            blocksFinish: true,
            replyFromDB: true,
            dbCompletion: .streaming,
            goalStatus: .blocked
        )
        var settled: PostClickConvergence?
        // With fresh startedAt and timeout == 0.0, new reply text must NOT falsely trigger totalCap.
        let freshStep = flow.handleApprovalPoll(
            approval: approval,
            sample: sampleB,
            sessionId: "s-jitter",
            chatUUID: "c-jitter",
            turnId: "t-jitter",
            obsSeq: 1,
            turnDeadline: nil,
            trace: trace,
            control: TurnControl(),
            permissions: &permissions,
            approvalClick: &approvalClick,
            convergenceTimeout: 0.0,
            finishClientCancel: { .stop("cancelled") },
            finishPermissionCancel: { .stop("cancelled") },
            failPermissionClick: { .failure($0) },
            finishConvergenceTimeout: { conv in
                settled = conv
                return .stop("end_turn")
            }
        )
        if case .continueLoop = freshStep {} else {
            TestLog.fail("expected continueLoop when startedAt is fresh even if timeout == 0")
        }
        XCTAssertNotNil(approvalClick.convergence)
        XCTAssertNil(settled)
        XCTAssertTrue(approvalClick.convergence?.hasObservedNewReply ?? false)
        XCTAssertEqual(approvalClick.convergence?.baselineMarkdown, "B")

        // Backdate startedAt past the 60s total cap while keeping clickedAt fresh; jitter to "A" must finish.
        var aged = approvalClick.convergence!
        aged.startedAt = now - 61.0
        aged.clickedAt = now
        approvalClick.convergence = aged
        var sampleA = sampleB
        sampleA.markdown = "A"
        let cappedStep = flow.handleApprovalPoll(
            approval: approval,
            sample: sampleA,
            sessionId: "s-jitter",
            chatUUID: "c-jitter",
            turnId: "t-jitter",
            obsSeq: 2,
            turnDeadline: nil,
            trace: trace,
            control: TurnControl(),
            permissions: &permissions,
            approvalClick: &approvalClick,
            convergenceTimeout: 12.0,
            allowConvergenceTimeout: 12.0,
            finishClientCancel: { .stop("cancelled") },
            finishPermissionCancel: { .stop("cancelled") },
            failPermissionClick: { .failure($0) },
            finishConvergenceTimeout: { conv in
                settled = conv
                return .stop("end_turn")
            }
        )
        if case .finish = cappedStep {} else {
            TestLog.fail("expected finish when totalCap is exceeded during per-poll jitter")
        }
        XCTAssertNil(approvalClick.convergence)
        XCTAssertNotNil(settled)
        XCTAssertTrue(settled?.hasObservedNewReply ?? false)
        XCTAssertEqual(settled?.baselineMarkdown, "A")
    }

    func testHostLevelDenyPostClickAXFastSettleEndToEnd() {
        let hostApproval = ApprovalRequest(
            kind: "tool",
            title: "Connect Git",
            target: "Git",
            identity: "db-action-card:f13:fast_settle_e2e",
            stableIdentity: "db-action-card:f13:fast_settle_e2e",
            allowLabel: "Continue",
            denyLabel: "Not now",
            allowButtonID: "ToolConsentActionButton_1",
            denyButtonID: "ToolConsentActionButton_0",
            allowActionField: 8,
            actionSemantics: .connectExternalApp
        )
        let driver = HostConsentScriptDriver(
            approval: hostApproval,
            approvalPolls: .max,
            toolCalls: [DecodedToolCall(toolCallId: "tc-fast-e2e", name: "git_status", summary: "Git status")]
        )
        driver.probePostClickHandler = { _, _ in
            PostClickAXProbe(
                cardState: .declined,
                stopVisibleAX: false,
                secondaryDialogOutcome: .none,
                secondaryChecked: true
            )
        }
        let transport = RecordingPermissionTransport()
        var capturedLog = ""
        let outcome = runHostConsentTurn(
            driver: driver,
            transport: transport,
            convergenceTimeout: "12",
            onLog: { capturedLog = $0 }
        )
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(outcome.stopReason, "end_turn")
        XCTAssertEqual(transport.permissionRequestCount, 0)
        XCTAssertEqual(driver.recordedAllows, [false])
        XCTAssertEqual(driver.stopSelectedCalls, 0)
        XCTAssertEqual(driver.stopCalls, 0)
        XCTAssertTrue(capturedLog.contains("postClickCard=declined"), capturedLog)
        XCTAssertTrue(capturedLog.contains("postClickStopAX=0"), capturedLog)
        XCTAssertTrue(capturedLog.contains("secondary=none"), capturedLog)
        XCTAssertTrue(capturedLog.contains("settleMode=ax-fast"), capturedLog)
        XCTAssertTrue(capturedLog.contains("stopRequested=0 stopResult=-"), capturedLog)
    }

    func testPostClickConvergenceCalmPeriodReset() {
        var conv = PostClickConvergence(
            dedupKey: "k-calm",
            clickedAt: 10.0,
            startedAt: 10.0,
            reasonCode: "app-connection-required",
            failureDetail: "detail",
            noticeText: "notice",
            baselineMarkdown: "waiting",
            allowActionField: 8,
            semantics: ToolConsentActionSemantics.connectExternalApp.rawValue,
            isHostLevelDeny: true
        )
        let declinedProbe = PostClickAXProbe(cardState: .declined, stopVisibleAX: false, secondaryDialogOutcome: .none, secondaryChecked: true)
        let stopVisibleProbe = PostClickAXProbe(cardState: .gone, stopVisibleAX: true, secondaryDialogOutcome: .none, secondaryChecked: true)
        let presentProbe = PostClickAXProbe(cardState: .present, stopVisibleAX: false, secondaryDialogOutcome: .none, secondaryChecked: true)

        XCTAssertFalse(conv.recordPostClickProbe(declinedProbe, at: 10.0))
        XCTAssertEqual(conv.declinedOrGoneSince, 10.0)

        XCTAssertFalse(conv.recordPostClickProbe(stopVisibleProbe, at: 10.8))
        XCTAssertNil(conv.declinedOrGoneSince)
        XCTAssertFalse(conv.fastSettled)

        XCTAssertFalse(conv.recordPostClickProbe(declinedProbe, at: 11.0))
        XCTAssertEqual(conv.declinedOrGoneSince, 11.0)

        XCTAssertFalse(conv.recordPostClickProbe(presentProbe, at: 11.9))
        XCTAssertNil(conv.declinedOrGoneSince)
        XCTAssertFalse(conv.fastSettled)

        XCTAssertFalse(conv.recordPostClickProbe(declinedProbe, at: 12.0))
        XCTAssertEqual(conv.declinedOrGoneSince, 12.0)
        XCTAssertFalse(conv.recordPostClickProbe(declinedProbe, at: 13.4))
        XCTAssertTrue(conv.recordPostClickProbe(declinedProbe, at: 13.5))
        XCTAssertTrue(conv.fastSettled)
        XCTAssertEqual(conv.settleModeToken(at: 13.5, timeout: 12.0), "ax-fast")
    }

    func testPostClickProbeSecondaryDialogOutcomes() {
        var conv = PostClickConvergence(
            dedupKey: "k-secondary",
            clickedAt: 10.0,
            startedAt: 10.0,
            reasonCode: "app-connection-required",
            failureDetail: "initial",
            noticeText: "initial",
            baselineMarkdown: "waiting",
            allowActionField: 8,
            semantics: ToolConsentActionSemantics.connectExternalApp.rawValue,
            isHostLevelDeny: true
        )
        let declined = PostClickAXProbe(cardState: .declined, stopVisibleAX: false, secondaryDialogOutcome: .none, secondaryChecked: true)
        XCTAssertFalse(conv.recordPostClickProbe(declined, at: 10.0))
        XCTAssertEqual(conv.declinedOrGoneSince, 10.0)

        // Even after calm period elapsed, a delayed defensive Cancel resets declinedOrGoneSince and does not settle immediately.
        let delayedCancel = PostClickAXProbe(
            cardState: .declined,
            stopVisibleAX: false,
            secondaryDialogOutcome: .defensiveCancelledUnexpectedDialog(viaIdentifier: true),
            secondaryChecked: true
        )
        XCTAssertFalse(conv.recordPostClickProbe(delayedCancel, at: 12.0))
        XCTAssertEqual(conv.declinedOrGoneSince, 12.0)
        XCTAssertFalse(conv.fastSettled)
        XCTAssertEqual(conv.lastSecondaryOutcome, .defensiveCancelledUnexpectedDialog(viaIdentifier: true))
        XCTAssertEqual(conv.reasonCode, "requires-user-consent")
        XCTAssertTrue(conv.failureDetail.contains("automatically clicked Cancel"), conv.failureDetail)
        XCTAssertTrue(conv.noticeText.contains("automatically cancelled"), conv.noticeText)

        XCTAssertFalse(conv.recordPostClickProbe(declined, at: 13.0))
        XCTAssertTrue(conv.recordPostClickProbe(declined, at: 13.5))
        XCTAssertTrue(conv.fastSettled)

        // unexpectedDialogCancelNotFound updates reasonCode, failureDetail, noticeText, and lastSecondaryOutcome.
        var notFoundConv = PostClickConvergence(
            dedupKey: "k-not-found",
            clickedAt: 10.0,
            startedAt: 10.0,
            reasonCode: "app-connection-required",
            failureDetail: "initial",
            noticeText: "initial",
            baselineMarkdown: "waiting",
            allowActionField: 8,
            semantics: ToolConsentActionSemantics.connectExternalApp.rawValue,
            isHostLevelDeny: true
        )
        let cancelNotFound = PostClickAXProbe(
            cardState: .present,
            stopVisibleAX: false,
            secondaryDialogOutcome: .unexpectedDialogCancelNotFound,
            secondaryChecked: true
        )
        XCTAssertFalse(notFoundConv.recordPostClickProbe(cancelNotFound, at: 10.5))
        XCTAssertEqual(notFoundConv.lastSecondaryOutcome, .unexpectedDialogCancelNotFound)
        XCTAssertEqual(notFoundConv.reasonCode, "requires-user-consent")
        XCTAssertTrue(notFoundConv.failureDetail.contains("no explicit Cancel button was found"), notFoundConv.failureDetail)
        XCTAssertTrue(notFoundConv.noticeText.contains("no button was clicked automatically"), notFoundConv.noticeText)

        // unexpectedDialogUntouched updates failureDetail and noticeText.
        let untouched = PostClickAXProbe(
            cardState: .present,
            stopVisibleAX: false,
            secondaryDialogOutcome: .unexpectedDialogUntouched,
            secondaryChecked: true
        )
        XCTAssertFalse(notFoundConv.recordPostClickProbe(untouched, at: 10.6))
        XCTAssertEqual(notFoundConv.lastSecondaryOutcome, .unexpectedDialogUntouched)
        XCTAssertTrue(notFoundConv.failureDetail.contains("automatic Cancel click failed"), notFoundConv.failureDetail)
        XCTAssertTrue(notFoundConv.noticeText.contains("automatic cancellation did not take effect"), notFoundConv.noticeText)
    }

    func testMaybeBeginConvergencePreservesInitialSecondaryDialogOutcome() {
        let hostApproval = ApprovalRequest(
            kind: "tool",
            title: "Connect Git",
            target: "Git",
            identity: "db-action-card:f13:initial_secondary",
            stableIdentity: "db-action-card:f13:initial_secondary",
            allowLabel: "Continue",
            denyLabel: "Not now",
            allowButtonID: "ToolConsentActionButton_1",
            denyButtonID: "ToolConsentActionButton_0",
            allowActionField: 8,
            actionSemantics: .connectExternalApp
        )
        let driver = HostConsentScriptDriver(
            approval: hostApproval,
            approvalPolls: .max,
            toolCalls: [DecodedToolCall(toolCallId: "tc-initial-secondary", name: "git_status", summary: "Git status")]
        )
        driver.resolveResult = ToolCardResolveResult(
            ok: true,
            reason: "ok",
            secondaryDialogOutcome: .defensiveCancelledUnexpectedDialog(viaIdentifier: true)
        )
        let transport = RecordingPermissionTransport()
        var capturedLog = ""
        let outcome = runHostConsentTurn(
            driver: driver,
            transport: transport,
            convergenceTimeout: "0.08",
            onLog: { capturedLog = $0 }
        )
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(outcome.stopReason, "end_turn")
        XCTAssertTrue(capturedLog.contains("consent_convergence_timeout"), capturedLog)
        XCTAssertTrue(capturedLog.contains("secondary=defensive-cancel-id"), capturedLog)
        XCTAssertFalse(capturedLog.contains("secondary=none"), capturedLog)
    }

    func testPostClickProbeSecondaryDialogChangeLogsOnce() {
        let hostApproval = ApprovalRequest(
            kind: "tool",
            title: "Connect Git",
            target: "Git",
            identity: "db-action-card:f13:probe_dedup",
            stableIdentity: "db-action-card:f13:probe_dedup",
            allowLabel: "Continue",
            denyLabel: "Not now",
            allowButtonID: "ToolConsentActionButton_1",
            denyButtonID: "ToolConsentActionButton_0",
            allowActionField: 8,
            actionSemantics: .connectExternalApp
        )
        let driver = HostConsentScriptDriver(
            approval: hostApproval,
            approvalPolls: .max,
            toolCalls: [DecodedToolCall(toolCallId: "tc-probe-dedup", name: "git_status", summary: "Git status")]
        )
        var probeCalls = 0
        driver.probePostClickHandler = { _, _ in
            probeCalls += 1
            switch probeCalls {
            case 1:
                return PostClickAXProbe(
                    cardState: .declined,
                    stopVisibleAX: false,
                    secondaryDialogOutcome: .none,
                    secondaryChecked: true
                )
            case 2:
                return PostClickAXProbe(
                    cardState: .declined,
                    stopVisibleAX: false,
                    secondaryDialogOutcome: .defensiveCancelledUnexpectedDialog(viaIdentifier: true),
                    secondaryChecked: true
                )
            default:
                return PostClickAXProbe(
                    cardState: .declined,
                    stopVisibleAX: false,
                    secondaryDialogOutcome: .none,
                    secondaryChecked: true
                )
            }
        }
        let transport = RecordingPermissionTransport()
        var capturedLog = ""
        let outcome = runHostConsentTurn(
            driver: driver,
            transport: transport,
            convergenceTimeout: "0.4",
            onLog: { capturedLog = $0 }
        )
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(outcome.stopReason, "end_turn")
        XCTAssertGreaterThan(probeCalls, 3, "expected repeated post-click probes before convergence timeout")
        let probeLines = capturedLog
            .components(separatedBy: "\n")
            .filter { $0.contains("post_click_probe") }
        XCTAssertEqual(probeLines.count, 3, capturedLog)
        XCTAssertEqual(probeLines.filter { $0.contains("secondary=defensive-cancel-id") }.count, 1, capturedLog)
        XCTAssertEqual(probeLines.filter { $0.contains("secondary=none") }.count, 2, capturedLog)
    }

    func testRetryClickHostLevelDenyBlindIDBlockedDoesNotRetry() {
        let approval = ApprovalRequest(
            kind: "tool",
            title: "Connect Git",
            target: "Git",
            identity: "db-action-card:f13:retry_blind_id",
            stableIdentity: "db-action-card:f13:retry_blind_id",
            allowLabel: "Continue",
            denyLabel: "Not now",
            allowButtonID: "ToolConsentActionButton_1",
            denyButtonID: "ToolConsentActionButton_0",
            allowActionField: 8,
            actionSemantics: .connectExternalApp
        )
        let driver = ScriptPermissionDriver(approval: approval, approvalPolls: 5)
        driver.resolveScript = { call in
            if call == 1 {
                return .failure("card-not-found:s0/c0/o0")
            }
            return ToolCardResolveResult(
                ok: false,
                reason: "host-level-deny-blind-id-blocked",
                allowActionField: 8,
                actionSemantics: ToolConsentActionSemantics.connectExternalApp.rawValue,
                clickedButtonID: "ToolConsentActionButton_0",
                clickedMatchPriority: 2
            )
        }
        let logDir = FileManager.default.temporaryDirectory.appendingPathComponent("retry-blind-id-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: logDir) }
        let log = TurnLog(environment: [:], directory: logDir)
        let transport = RecordingPermissionTransport()
        let recorder = TurnTraceRecorder(turnLog: log)
        let flow = TurnPermissionFlow(driver: driver, transport: transport, turnLog: log, recorder: recorder)
        let sample = TurnObservation(
            thoughtText: "",
            markdown: "waiting",
            stopVisible: true,
            byteSize: 7,
            approval: approval,
            blocksFinish: true,
            replyFromDB: true,
            dbCompletion: .streaming
        )
        var permissions = PermissionGate()
        var approvalClick = ApprovalClickCoordinator(policy: .instant)
        let trace = TurnTrace(logDir: logDir, traceDir: logDir, env: [:])
        var failureMessage: String?

        let first = flow.handleApprovalPoll(
            approval: approval,
            sample: sample,
            sessionId: "s-retry-blind",
            chatUUID: "c-retry-blind",
            turnId: "t-retry-blind",
            obsSeq: 1,
            turnDeadline: nil,
            trace: trace,
            control: TurnControl(),
            permissions: &permissions,
            approvalClick: &approvalClick,
            finishClientCancel: { .stop("cancelled") },
            finishPermissionCancel: { .stop("cancelled") },
            failPermissionClick: { msg in
                failureMessage = msg
                return .failure(msg)
            }
        )
        if case .finish = first {
            return XCTFail("expected first transient card-not-found to schedule retry")
        }
        XCTAssertNotNil(approvalClick.retry)

        let second = flow.handleApprovalPoll(
            approval: approval,
            sample: sample,
            sessionId: "s-retry-blind",
            chatUUID: "c-retry-blind",
            turnId: "t-retry-blind",
            obsSeq: 2,
            turnDeadline: nil,
            trace: trace,
            control: TurnControl(),
            permissions: &permissions,
            approvalClick: &approvalClick,
            finishClientCancel: { .stop("cancelled") },
            finishPermissionCancel: { .stop("cancelled") },
            failPermissionClick: { msg in
                failureMessage = msg
                return .failure(msg)
            }
        )
        guard case .finish(let outcome) = second else {
            return XCTFail("expected immediate non-retryable failure on retryClick")
        }
        XCTAssertEqual(driver.resolveCallCount, 2)
        XCTAssertNil(approvalClick.retry)
        XCTAssertNil(approvalClick.convergence)
        XCTAssertEqual(outcome.failure, failureMessage)
        XCTAssertTrue(failureMessage?.contains("host-level-deny-blind-id-blocked") == true)
    }

    private func runHostConsentTurn(
        driver: HostConsentScriptDriver,
        transport: RecordingPermissionTransport,
        convergenceTimeout: String,
        onLog: ((String) -> Void)? = nil
    ) -> AcpSessionServer.TurnOutcome {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("host-consent-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cwd = root.appendingPathComponent("scratch")
        try? FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        let logFile = root.appendingPathComponent("last-turn.log").path
        var outcome = AcpSessionServer.TurnOutcome.failure("not run")
        withEnvironment([
            "T3CODE_HOME": root.appendingPathComponent("home").path,
            "GEMINI_TASK_ACP_LOG": logFile,
            "GEMINI_TASK_ACP_DB_SETTLE": "0",
            "GEMINI_TASK_ACP_DB_COMPLETE_SETTLE": "0",
            "GEMINI_TASK_ACP_TURN_TIMEOUT": "5",
            "GEMINI_TASK_ACP_PERMISSION_CONVERGENCE_TIMEOUT": convergenceTimeout,
            "GEMINI_TASK_ACP_ALLOW_PERMISSION_CONVERGENCE_TIMEOUT": convergenceTimeout,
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
                sessionId: "host-consent-session",
                chatUUID: "",
                cwd: cwd.path,
                mountDir: nil,
                model: "Neon",
                title: "",
                createdAt: now,
                updatedAt: now,
                turnCount: 0
            )
            store.upsert(record)
            outcome = server.runTurn(
                record: record,
                text: "hi",
                control: TurnControl(),
                approvalClickRetryPolicy: ApprovalClickRetryPolicy(
                    maxPollRounds: 2,
                    pollBackoff: 0,
                    intraRoundAttempts: 1,
                    intraRoundDelay: 0
                )
            )
        }
        if let onLog {
            let text = (try? String(contentsOfFile: logFile, encoding: .utf8)) ?? ""
            onLog(text)
        }
        return outcome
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
                turnCount: 0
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

    private func testBackupAlertRunnerGuardsAndMidTurnRecovery() {
        func makeOps(
            detail: String,
            hasCard: Bool = false,
            dismissCalled: UnsafeMutablePointer<Int>,
            dismissResult: Bool = true
        ) -> ToolCardResolveOps<Int, Int> {
            ToolCardResolveOps(
                isChatMatched: { _ in true },
                invalidateSidebarCache: {},
                focusTarget: { _ in (false, nil) },
                refreshAndCheckChatMatched: { _ in true },
                refreshWindowAfterMatch: {},
                isAgentViewActive: { false },
                scanCards: {
                    ToolCardScanOutcome(
                        hasCard: hasCard,
                        allowButton: hasCard ? 1 : nil,
                        denyButton: hasCard ? 2 : nil,
                        detail: detail
                    )
                },
                refreshAndScanCards: { nil },
                isButtonEnabled: { _ in true },
                pressButton: { _ in .success },
                pressDecisionSheet: {},
                restoreFocusArtifacts: { _ in },
                recordHealth: { _, _ in },
                dismissBackupAlert: {
                    dismissCalled.pointee += 1
                    return dismissResult
                },
                shouldCancel: { false },
                waitUntil: { _, _, body in body() }
            )
        }

        // 1. allow == true, inTaskTool, card-not-found:s0/c0/o0 -> invokes dismissBackupAlert and returns backup-alert-dismissed.
        var called = 0
        let dismissed = ToolCardResolveRunner.run(
            chatUUID: "c-1",
            allow: true,
            actionSemantics: ToolConsentActionSemantics.inTaskTool.rawValue,
            ops: makeOps(detail: "card-not-found:s0/c0/o0", dismissCalled: &called, dismissResult: true)
        )
        XCTAssertEqual(called, 1)
        XCTAssertFalse(dismissed.ok)
        XCTAssertEqual(dismissed.reason, "backup-alert-dismissed")
        XCTAssertEqual(dismissed.clickOutcome, .notAttempted)

        // 2. allow == false -> NEVER dismisses backup alert.
        called = 0
        let denyResult = ToolCardResolveRunner.run(
            chatUUID: "c-1",
            allow: false,
            actionSemantics: ToolConsentActionSemantics.inTaskTool.rawValue,
            ops: makeOps(detail: "card-not-found:s0/c0/o0", dismissCalled: &called)
        )
        XCTAssertEqual(called, 0)
        XCTAssertEqual(denyResult.reason, "card-not-found:s0/c0/o0")

        // 3. Host-level consent -> NEVER dismisses backup alert.
        called = 0
        let hostDeny = ToolCardResolveRunner.run(
            chatUUID: "c-1",
            allow: false,
            actionSemantics: ToolConsentActionSemantics.connectExternalApp.rawValue,
            ops: makeOps(detail: "card-not-found:s0/c0/o0", dismissCalled: &called)
        )
        XCTAssertEqual(called, 0)
        XCTAssertEqual(hostDeny.reason, "card-not-found:s0/c0/o0")

        // 4. Non-empty / ambiguous card scan -> NEVER dismisses backup alert.
        called = 0
        let partialScan = ToolCardResolveRunner.run(
            chatUUID: "c-1",
            allow: true,
            actionSemantics: ToolConsentActionSemantics.inTaskTool.rawValue,
            ops: makeOps(detail: "card-not-found:s0/c1/o0", dismissCalled: &called)
        )
        XCTAssertEqual(called, 0)
        XCTAssertEqual(partialScan.reason, "card-not-found:s0/c1/o0")

        called = 0
        let ambiguous = ToolCardResolveRunner.run(
            chatUUID: "c-1",
            allow: true,
            actionSemantics: ToolConsentActionSemantics.inTaskTool.rawValue,
            ops: makeOps(detail: "ambiguous-card-match:n=2", dismissCalled: &called)
        )
        XCTAssertEqual(called, 0)
        XCTAssertEqual(ambiguous.reason, "ambiguous-card-match:n=2")

        // 5. Real tool card found -> presses Allow directly, never touches backup alert.
        called = 0
        let realCard = ToolCardResolveRunner.run(
            chatUUID: "c-1",
            allow: true,
            actionSemantics: ToolConsentActionSemantics.inTaskTool.rawValue,
            ops: makeOps(detail: "card-not-found:s0/c1/o0", hasCard: true, dismissCalled: &called)
        )
        XCTAssertEqual(called, 0)
        XCTAssertTrue(realCard.ok)

        // 6. Mid-turn flow: backup-alert-dismissed once, then real Allow click succeeds on next poll.
        let approval = ApprovalRequest(
            kind: "command",
            title: "Run Command",
            target: "echo ok",
            identity: "db-action-card:backup-mid-turn",
            stableIdentity: "db-action-card:backup-mid-turn",
            allowLabel: "Allow once",
            denyLabel: "Cancel"
        )
        let driver = ScriptPermissionDriver(approval: approval, approvalPolls: 4)
        driver.resolveScript = { call in
            call == 1 ? .failure("backup-alert-dismissed") : .success
        }
        let logDir = FileManager.default.temporaryDirectory.appendingPathComponent("backup-alert-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: logDir) }
        let log = TurnLog(environment: [:], directory: logDir)
        let transport = RecordingPermissionTransport()
        let flow = TurnPermissionFlow(
            driver: driver,
            transport: transport,
            turnLog: log,
            recorder: TurnTraceRecorder(turnLog: log)
        )
        let trace = TurnTrace(logDir: logDir, traceDir: logDir, env: [:])
        let sample = TurnObservation(
            thoughtText: "",
            markdown: "",
            stopVisible: true,
            byteSize: 10,
            approval: approval,
            blocksFinish: true,
            replyFromDB: true,
            dbCompletion: .streaming
        )
        var permissions = PermissionGate()
        var approvalClick = ApprovalClickCoordinator(policy: .instant)
        var failureMessage: String?

        let step1 = flow.handleApprovalPoll(
            approval: approval,
            sample: sample,
            sessionId: "s-backup",
            chatUUID: "c-backup",
            turnId: "t-backup",
            obsSeq: 1,
            turnDeadline: nil,
            trace: trace,
            control: TurnControl(),
            permissions: &permissions,
            approvalClick: &approvalClick,
            finishClientCancel: { .stop("cancelled") },
            finishPermissionCancel: { .stop("cancelled") },
            failPermissionClick: { msg in failureMessage = msg; return .failure(msg) }
        )
        if case .finish = step1 {
            return XCTFail("backup-alert-dismissed must not fail the turn")
        }
        XCTAssertEqual(approvalClick.backupAlertDismissals, 1)
        XCTAssertEqual(approvalClick.retry?.completedPollRounds, 0)
        XCTAssertNil(failureMessage)

        let step2 = flow.handleApprovalPoll(
            approval: approval,
            sample: sample,
            sessionId: "s-backup",
            chatUUID: "c-backup",
            turnId: "t-backup",
            obsSeq: 2,
            turnDeadline: nil,
            trace: trace,
            control: TurnControl(),
            permissions: &permissions,
            approvalClick: &approvalClick,
            finishClientCancel: { .stop("cancelled") },
            finishPermissionCancel: { .stop("cancelled") },
            failPermissionClick: { msg in failureMessage = msg; return .failure(msg) }
        )
        if case .finish = step2 {
            return XCTFail("expected recovery click to succeed")
        }
        XCTAssertEqual(driver.resolveCallCount, 2)
        XCTAssertEqual(approvalClick.backupAlertDismissals, 0)
        XCTAssertNil(approvalClick.retry)
        XCTAssertNotNil(approvalClick.convergence)
        XCTAssertNil(failureMessage)

        // 7. Stuck backup alert fails cleanly after maxBackupAlertDismissals.
        let stuckDriver = ScriptPermissionDriver(approval: approval, approvalPolls: 8)
        stuckDriver.resolveScript = { _ in .failure("backup-alert-dismissed") }
        let stuckFlow = TurnPermissionFlow(
            driver: stuckDriver,
            transport: RecordingPermissionTransport(),
            turnLog: log,
            recorder: TurnTraceRecorder(turnLog: log)
        )
        var stuckPerms = PermissionGate()
        var stuckClick = ApprovalClickCoordinator(policy: .instant)
        var stuckFailure: String?
        var stuckReason: String?
        for poll in 1...(ApprovalClickCoordinator.maxBackupAlertDismissals + 1) {
            let step = stuckFlow.handleApprovalPoll(
                approval: approval,
                sample: sample,
                sessionId: "s-backup-stuck",
                chatUUID: "c-backup-stuck",
                turnId: "t-backup-stuck",
                obsSeq: poll,
                turnDeadline: nil,
                trace: trace,
                control: TurnControl(),
                permissions: &stuckPerms,
                approvalClick: &stuckClick,
                finishClientCancel: { .stop("cancelled") },
                finishPermissionCancel: { .stop("cancelled") },
                onClickFailureReason: { stuckReason = $0 },
                failPermissionClick: { msg in stuckFailure = msg; return .failure(msg) }
            )
            if poll <= ApprovalClickCoordinator.maxBackupAlertDismissals {
                if case .finish = step {
                    return XCTFail("should retry backup dismissal on poll \(poll)")
                }
            } else {
                if case .continueLoop = step {
                    return XCTFail("should fail cleanly after exceeding maxBackupAlertDismissals")
                }
            }
        }
        XCTAssertEqual(stuckReason, "backup-alert-stuck")
        XCTAssertTrue(stuckFailure?.contains("backup failure alert") == true)
    }
}

private final class RecoveringObservationDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.01
    let approval: ApprovalRequest
    var clearApprovalAfterReads = 0
    private var reads = 0

    init(initial: ApprovalRequest) {
        approval = initial
    }

    func health() -> EnvironmentReport { EnvironmentReport() }
    func currentModelName() -> String? { "Neon" }
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        existingChatUUID.isEmpty ? "c_recovery" : existingChatUUID
    }

    func observation(chatUUID: String) -> TurnObservation {
        _ = chatUUID
        reads += 1
        let pendingApproval = (clearApprovalAfterReads > 0 && reads >= clearApprovalAfterReads) ? nil : approval
        return TurnObservation(
            thoughtText: "",
            markdown: "partial",
            stopVisible: true,
            byteSize: 7,
            approval: pendingApproval,
            blocksFinish: pendingApproval != nil,
            replyFromDB: true,
            origin: .assistant,
            dbCompletion: .streaming
        )
    }

    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
        _ = chatUUID
        _ = allow
        _ = expected
        return .success
    }

    func stopConversation(chatUUID: String) -> Bool { true }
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
    /// When set, `observation` and DB re-read paths use this instead of `approval`.
    var observationApproval: ApprovalRequest?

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
        let activeApproval = observationApproval ?? approval
        if poll <= approvalPolls {
            return TurnObservation(
                thoughtText: "",
                markdown: "partial",
                stopVisible: true,
                byteSize: 7,
                approval: activeApproval,
                blocksFinish: true,
                replyFromDB: true,
                origin: .assistant,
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
}

private final class HostConsentScriptDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.01
    private let lock = NSLock()
    private var polls = 0
    let approval: ApprovalRequest
    let approvalPolls: Int
    let afterApprovalReply: String
    let toolCalls: [DecodedToolCall]
    let markdownAfterFirstPoll: String?
    var stopVisibleWhileApproved: Bool = true
    var recordedAllows: [Bool] = []
    var stopCalls = 0
    var stopSelectedCalls = 0
    var resolveResult: ToolCardResolveResult = .success
    var resolveScript: ((Int) -> ToolCardResolveResult)? = nil
    var probePostClickHandler: ((String, ApprovalRequest) -> PostClickAXProbe?)? = nil

    init(
        approval: ApprovalRequest,
        approvalPolls: Int,
        afterApprovalReply: String = "",
        toolCalls: [DecodedToolCall] = [],
        markdownAfterFirstPoll: String? = nil
    ) {
        self.approval = approval
        self.approvalPolls = approvalPolls
        self.afterApprovalReply = afterApprovalReply
        self.toolCalls = toolCalls
        self.markdownAfterFirstPoll = markdownAfterFirstPoll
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
        return existingChatUUID.isEmpty ? "c_host_consent" : existingChatUUID
    }

    func observation(chatUUID: String) -> TurnObservation {
        _ = chatUUID
        lock.lock()
        polls += 1
        let poll = polls
        lock.unlock()
        if poll <= approvalPolls {
            let md = (poll >= 2 ? markdownAfterFirstPoll : nil) ?? "partial"
            return TurnObservation(
                thoughtText: "",
                markdown: md,
                stopVisible: stopVisibleWhileApproved,
                byteSize: md.count,
                approval: approval,
                blocksFinish: true,
                replyFromDB: true,
                origin: .assistant,
                dbCompletion: .streaming,
                remyToolCalls: toolCalls,
                goalStatus: .blocked
            )
        }
        return TurnObservation(
            thoughtText: "",
            markdown: afterApprovalReply,
            stopVisible: false,
            byteSize: afterApprovalReply.count,
            replyFromDB: true,
            dbCompletion: .complete,
            remyToolCalls: toolCalls,
            goalStatus: .done
        )
    }

    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
        _ = chatUUID
        _ = expected
        lock.lock()
        recordedAllows.append(allow)
        let callNumber = recordedAllows.count
        lock.unlock()
        if let script = resolveScript {
            return script(callNumber)
        }
        return resolveResult
    }

    func stopConversation(chatUUID: String) -> Bool {
        _ = chatUUID
        lock.lock()
        stopCalls += 1
        lock.unlock()
        return true
    }

    func stopSelectedConversation(chatUUID: String) -> Bool {
        lock.lock()
        stopSelectedCalls += 1
        lock.unlock()
        return stopConversation(chatUUID: chatUUID)
    }

    func probePostClickState(chatUUID: String, expected: ApprovalRequest) -> PostClickAXProbe? {
        probePostClickHandler?(chatUUID, expected)
    }
}

private final class RecordingPermissionTransport: AcpTransport {
    var outputClosed: Bool { false }
    private let lock = NSLock()
    private var updates: [[String: Any]] = []
    var permissionRequestCount = 0

    func readMessage() -> [String: Any]? { nil }
    func deliverIfResponse(_ message: [String: Any]) -> Bool { false }
    @discardableResult func respond(id: Any, result: Any) -> FrameWriteResult { .complete }
    @discardableResult func respondError(id: Any, code: Int, message: String) -> FrameWriteResult { .complete }

    @discardableResult func notify(method: String, params: [String: Any]) -> FrameWriteResult {
        lock.lock()
        updates.append(["method": method, "params": params])
        lock.unlock()
        return .complete
    }

    func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval) -> [String: Any]? {
        _ = params
        _ = timeout
        guard method == "session/request_permission" else { return nil }
        lock.lock()
        permissionRequestCount += 1
        lock.unlock()
        return [
            "result": [
                "outcome": [
                    "outcome": "selected",
                    "optionId": "allow-once",
                ],
            ],
        ]
    }

    func recordedMessageText() -> String {
        lock.lock()
        let snapshot = updates
        lock.unlock()
        return snapshot.compactMap { item -> String? in
            let params = item["params"] as? [String: Any]
            let update = params?["update"] as? [String: Any]
            guard update?["sessionUpdate"] as? String == "agent_message_chunk" else { return nil }
            let content = update?["content"] as? [String: Any]
            return content?["text"] as? String
        }.joined()
    }

    func hasFailedToolCall(reasonSubstring: String) -> Bool {
        lock.lock()
        let snapshot = updates
        lock.unlock()
        return snapshot.contains { item in
            guard let params = item["params"] as? [String: Any],
                  let update = params["update"] as? [String: Any],
                  update["sessionUpdate"] as? String == "tool_call_update",
                  update["status"] as? String == "failed" else {
                return false
            }
            if let rawInput = update["rawInput"] as? [String: Any],
               let reason = rawInput["failureReason"] as? String,
               reason.contains(reasonSubstring) {
                return true
            }
            if let content = update["content"] as? [[String: Any]] {
                for entry in content {
                    if let inner = entry["content"] as? [String: Any],
                       let text = inner["text"] as? String,
                       text.contains(reasonSubstring) {
                        return true
                    }
                }
            }
            return false
        }
    }

    @discardableResult func respondError(id: Any, code: Int, message: String, data: [String: Any]?) -> FrameWriteResult { respondError(id: id, code: code, message: message) }

    func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval, control: TurnControl?, onWritten: (() -> Void)?) -> [String: Any]? { onWritten?(); return sendReverseRequest(method: method, params: params, timeout: timeout) }
}

private extension TurnPipelineTests {
    func testStallConfiguration() {
        XCTAssertNil(RuntimeConfig.turnTimeout(environment: [:]))
        XCTAssertEqual(RuntimeConfig.stallTimeout(environment: [:]), 600)
        let key = "GEMINI_TASK_ACP_STALL_TIMEOUT"
        for value in ["", "bad", "nan", "inf", "-inf", "0", "-0.01", "1e309", "1e308"] {
            XCTAssertEqual(RuntimeConfig.stallTimeout(environment: [key: value]), 600, value)
        }
        XCTAssertEqual(RuntimeConfig.stallTimeout(environment: [key: " 0.25 "]), 0.25)
        XCTAssertFalse(TurnPollPolicy.timeoutLabel(1e100).isEmpty)
        XCTAssertTrue(L10n.acpPostAssistantStall(seconds: "600", locale: .zhHans).contains("600 秒"))
        XCTAssertTrue(L10n.acpPostAssistantStall(seconds: "600", locale: .zhHans).contains("重试"))
    }

    func testStallWindowsAndNoise() {
        var row = obs(markdown: "a", stop: true, completion: .streaming)
        row.origin = .assistant
        row.latestRowPK = 5
        row.rowCount = 3
        row.activityBlockCount = 2
        row.operationCount = 4
        func check(_ sample: TurnObservation, _ window: TimeInterval) {
            var now = 0.0
            var watchdog = TurnStallWatchdog(timeout: 10, clock: { now })
            XCTAssertNil(watchdog.observe(sample))
            var noisy = sample
            noisy.byteSize += 5
            noisy.unhandledMessageTreeFields = [UnhandledMessageTreeField(fieldNumber: 91, wireType: 2, byteSize: 15)]
            noisy.dbDiagnostic = "opt=42"
            noisy.stopVisible.toggle()
            noisy.latestRowPK = 1
            noisy.rowCount = 1
            noisy.activityBlockCount = 1
            noisy.operationCount = 1
            now = 4
            XCTAssertNil(watchdog.observe(noisy))
            var hold = sample
            hold.origin = .heldAfterAssistant
            hold.blocksFinish = true
            now = 8
            XCTAssertNil(watchdog.observe(hold))
            now = window - 0.001
            XCTAssertNil(watchdog.observe(sample))
            now = window
            XCTAssertEqual(watchdog.observe(sample)?.window, window)
            XCTAssertEqual(watchdog.observe(hold)?.elapsed, window)
        }
        check(row, 10)
        row.goalStatus = .running
        check(row, 30)
        row.goalStatus = .unspecified
        row.deliveryStatus = 1
        check(row, 30)
        row.deliveryStatus = 2
        row.remyToolCalls = [DecodedToolCall(name: "tool")]
        check(row, 30)
        row.remyTaskComplete = true
        check(row, 10)
        row.remyTaskComplete = false
        for status in [RemyGoalStatus.done, .failed] {
            row.goalStatus = status
            check(row, 10)
        }
    }

    func testStallProgressAndConfirmation() {
        var now = 0.0
        var watchdog = TurnStallWatchdog(timeout: 10, clock: { now })
        var row = obs(thought: "t", markdown: "a", stop: true, completion: .streaming)
        XCTAssertNil(watchdog.observe(row))
        now = 1000
        XCTAssertNil(watchdog.observe(row))
        row.origin = .assistant
        XCTAssertNil(watchdog.observe(row))
        let edits: [(inout TurnObservation) -> Void] = [
            { $0.markdown = "b" }, { $0.thoughtText = "u" }, { $0.thoughts = ["v"] },
            { $0.remyStatusLines = ["A"] }, { $0.remyStatusLines = ["B"] },
            { $0.goalStatus = .done }, { $0.deliveryStatus = 2 }, { $0.remyTaskComplete = true },
            { $0.remyToolCalls = [DecodedToolCall(name: "a")] }, { $0.remyToolCalls[0].name = "b" },
            { $0.generatedImages = [DecodedGeneratedImage(dedupKey: "1", blockSource: "x")] },
            { $0.documentArtifacts = [DecodedDocumentArtifact(inlineContent: "a")] },
            { $0.documentArtifacts[0].inlineContent = "b" }, { $0.latestRowPK = 42 },
            { $0.activityBlockCount += 1 }, { $0.operationCount += 1 }, { $0.rowCount += 1 },
        ]
        for edit in edits {
            now += 10
            edit(&row)
            XCTAssertNil(watchdog.observe(row))
        }
        now += 10
        row.stopVisible = false
        row.dbCompletion = .complete
        XCTAssertNil(watchdog.observe(row))
        var hold = row
        hold.origin = .heldAfterAssistant
        hold.blocksFinish = true
        for _ in 1...9 {
            now += 1
            XCTAssertNil(watchdog.observe(hold))
            XCTAssertNil(watchdog.observe(row))
        }
        now += 1
        XCTAssertEqual(watchdog.observe(row)?.origin, .assistant)
        XCTAssertEqual(watchdog.observe(hold)?.origin, .heldAfterAssistant)
        let engine = TurnEngine(dbCompleteSettle: 0)
        let complete = obs(markdown: "done", stop: false, completion: .complete)
        _ = engine.process(TurnEngineInput(observation: complete, obsSeq: 1, now: now))
        let ready = engine.process(TurnEngineInput(observation: complete, obsSeq: 2, now: now + 1))
        XCTAssertEqual(ready.phase, .settling)
        XCTAssertTrue(ready.readyToFinish)
        XCTAssertEqual(engine.markFailed(reason: "post_assistant_stall").phase, .failed)
        var uncached = TurnStallWatchdog(timeout: 10, clock: { now })
        XCTAssertNil(uncached.observe(hold))
        now += 10
        XCTAssertEqual(uncached.observe(hold)?.window, 10)
    }

    func testShortStallTimeoutRespectsEngineWindows() {
        let engine = TurnEngine(dbSettle: 2, dbCompleteSettle: 0.25, emptyWait: 6, unresolvedConsentGrace: 4)
        var row = obs(markdown: "", stop: false, completion: .complete)
        row.origin = .assistant
        func check(_ sample: TurnObservation, expected: TimeInterval) {
            var now = 0.0
            var watchdog = TurnStallWatchdog(timeout: 0.01, clock: { now })
            let minimum = engine.minimumFinishWindow(for: sample)
            XCTAssertNil(watchdog.observe(sample, minimumWindow: minimum))
            XCTAssertNil(watchdog.observe(sample, minimumWindow: minimum))
            now = expected - 0.001
            XCTAssertNil(watchdog.observe(sample, minimumWindow: minimum))
            now = expected
            XCTAssertEqual(watchdog.observe(sample, minimumWindow: minimum)?.window, expected)
        }
        check(row, expected: 6)
        row.markdown = "settling"
        check(row, expected: 0.25)
        row.dbCompletion = .stopped
        check(row, expected: 0.25)
        row.dbCompletion = .unknown
        check(row, expected: 2)
        row.dbCompletion = .streaming
        row.goalStatus = .blocked
        row.waitingForInput = true
        row.hasToolConsentBlock = true
        check(row, expected: 4)
    }

    func testStallWaitsAndRecovery() {
        enum PauseMode: CaseIterable {
            case input
            case browser
            case recovery
        }
        for mode in PauseMode.allCases {
            var now = 0.0
            var watchdog = TurnStallWatchdog(timeout: 10, clock: { now })
            var row = obs(markdown: "", stop: true, completion: .streaming)
            row.origin = .assistant
            row.goalStatus = .blocked
            row.hasElicitationsBlock = true
            XCTAssertNil(watchdog.observe(row), "mode=\(mode)")
            now = 8
            row.waitingForInput = mode == .input
            row.browserWaitingForUser = mode == .browser
            XCTAssertNil(watchdog.observe(row, waiting: mode == .recovery), "mode=\(mode)")
            now = 800
            XCTAssertNil(watchdog.observe(row, waiting: mode == .recovery), "mode=\(mode)")
            row.waitingForInput = false
            row.browserWaitingForUser = false
            XCTAssertNil(watchdog.observe(row), "mode=\(mode)")
            now = 801
            XCTAssertNil(watchdog.observe(row), "mode=\(mode)")
            now = 802
            XCTAssertEqual(watchdog.observe(row)?.elapsed, 10, "mode=\(mode)")
        }
    }

    func testControlPlaneTruncatedStoppedAllowsReadyToFinish() {
        var obs = TurnObservation(
            markdown: "stopped",
            stopVisible: true,
            byteSize: 10,
            replyFromDB: true,
            dbCompletion: .stopped,
            wasStopped: true
        )
        obs.controlPlaneTruncated = true
        XCTAssertFalse(TurnEngine.controlPlaneBlocksFinish(obs))
    }

    func testControlPlaneTruncatedBlocksReadyToFinish() {
        let engine = TurnEngine()
        var obs = TurnObservation(
            markdown: "done",
            stopVisible: false,
            byteSize: 10,
            blocksFinish: true,
            replyFromDB: true,
            dbCompletion: .complete
        )
        obs.controlPlaneTruncated = true
        let out = engine.process(TurnEngineInput(observation: obs, obsSeq: 1, now: 1))
        XCTAssertFalse(out.readyToFinish)
        XCTAssertFalse(engine.isUnresolvedConsentBlocked(obs))
    }

    func testP07UnknownBaselineDefersWithoutAXExport() {
        let driver = P07ImageExportTestDriver(
            baseline: .unknown,
            supportsAX: true,
            address: sampleDBAddress()
        )
        let (events, log) = runP07Materialize(
            driver: driver,
            image: urlOnlyImage(slotKey: "slot:pk418:f19.f21:0:0"),
            finishing: false,
            allowNewAX: true
        )
        XCTAssertEqual(driver.exportCallCount, 0)
        XCTAssertTrue(log.contains("result=deferred_baseline"), log)
        XCTAssertTrue(events.isEmpty)
    }

    func testP07MissingSlotKeySkipsAXExport() {
        let driver = P07ImageExportTestDriver(
            baseline: .verifiedEmpty,
            supportsAX: true,
            address: sampleDBAddress()
        )
        let image = DecodedGeneratedImage(
            dedupKey: "url:no-slot",
            url: "https://img.example/a.png",
            blockSource: "f19.f21"
        )
        let (_, log) = runP07Materialize(driver: driver, image: image, finishing: true, allowNewAX: true)
        XCTAssertEqual(driver.exportCallCount, 0)
        XCTAssertTrue(log.contains("result=no_address"), log)
    }

    func testP07SupportsAXFalseNeverCallsExport() {
        let driver = P07ImageExportTestDriver(
            baseline: .verifiedEmpty,
            supportsAX: false,
            address: sampleDBAddress()
        )
        let (events, log) = runP07Materialize(
            driver: driver,
            image: urlOnlyImage(slotKey: "slot:pk418:f19.f21:0:0"),
            finishing: true,
            allowNewAX: true
        )
        XCTAssertEqual(driver.exportCallCount, 0)
        XCTAssertTrue(log.contains("result=capability_off"), log)
        XCTAssertEqual(events.count, 1)
        XCTAssertNil(events.first.flatMap { event -> Data? in
            if case .imageGenerated(let img, _) = event { return img.data }
            return nil
        })
    }

    func testP07IncompleteImageSettlesOnlyAfterConfirmation() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        for recovered in [true, false] {
            let driver = P07ImageExportTestDriver(baseline: .verifiedEmpty, supportsAX: false, address: sampleDBAddress())
            let turnLog = TurnLog(environment: [:], directory: dir.path)
            turnLog.begin(sessionId: "p07-incomplete", chatUUID: "chat", prompt: "")
            let coordinator = TurnImageExportCoordinator(driver: driver, turnLog: turnLog)
            let state = coordinator.makeInitialState(chatUUID: "chat")
            var image = urlOnlyImage(slotKey: "slot:pk418:f19.f21:0:0")
            image.url = nil
            image.data = Data(ToolCallImageTests.tinyPNG().prefix(12))
            var sample = TurnObservation(markdown: "caption", stopVisible: false, byteSize: 7, dbCompletion: .complete)
            func observe(_ final: Bool) -> [TurnEvent] {
                sample.generatedImages = [image]
                return coordinator.materializeGeneratedImages(
                    events: final ? [] : [.imageGenerated(image: image, obsSeq: 1)], chatUUID: "chat",
                    turnId: "t", obsSeq: final ? 2 : 1, sample: sample, finishing: final,
                    allowNewAXImageExport: true, exportDeadline: nil, imageExport: state, control: TurnControl())
            }
            XCTAssertTrue(observe(false).isEmpty)
            XCTAssertFalse(state.missingImage)
            if recovered { image.data = ToolCallImageTests.tinyPNG() }
            XCTAssertEqual(observe(true).count, recovered ? 1 : 0)
            XCTAssertEqual(state.missingImage, !recovered)
            XCTAssertEqual(driver.exportCallCount, 0)
        }
    }

    func testP07InlineBytesBypassExportDriver() {
        let png = ToolCallImageTests.tinyPNG()
        XCTAssertNil(ImageExportSupport.verifiedImageMIME(Data(png.prefix(12))))
        let driver = P07ImageExportTestDriver(
            baseline: .verifiedEmpty,
            supportsAX: true,
            address: sampleDBAddress()
        )
        var image = urlOnlyImage(slotKey: "slot:pk418:f19.f21:0:0")
        image.data = png
        let (events, log) = runP07Materialize(driver: driver, image: image, finishing: true, allowNewAX: true)
        XCTAssertEqual(driver.exportCallCount, 0)
        XCTAssertFalse(log.contains("image_export"), log)
        XCTAssertEqual(events.count, 1)
        if case .imageGenerated(let out, _) = events[0] {
            XCTAssertEqual(out.data, png)
        } else {
            XCTFail("expected imageGenerated")
        }
    }

    func testP07FailurePhaseFlushesPendingWithoutExportRetry() {
        let driver = P07ImageExportTestDriver(
            baseline: .verifiedEmpty,
            supportsAX: true,
            address: sampleDBAddress(),
            missExport: true
        )
        let image = urlOnlyImage(slotKey: "slot:pk418:f19.f21:0:0")
        let logDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("p07-fail-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: logDir) }
        let log = TurnLog(environment: [:], directory: logDir)
        let coordinator = TurnImageExportCoordinator(driver: driver, turnLog: log)
        let sample = TurnObservation(markdown: "x", stopVisible: false, byteSize: 1, dbCompletion: .streaming)
        let control = TurnControl()
        let pendingState = coordinator.makeInitialState(chatUUID: "chat")
        _ = coordinator.materializeGeneratedImages(
            events: [.imageGenerated(image: image, obsSeq: 1)],
            chatUUID: "chat",
            turnId: "t",
            obsSeq: 1,
            sample: sample,
            finishing: false,
            allowNewAXImageExport: true,
            exportDeadline: nil,
            imageExport: pendingState,
            control: control
        )
        XCTAssertEqual(driver.exportCallCount, 1)
        XCTAssertFalse(pendingState.pending.isEmpty)
        let failedSample = sample
        let flushed = coordinator.materializeGeneratedImages(
            events: [],
            chatUUID: "chat",
            turnId: "t",
            obsSeq: 2,
            sample: failedSample,
            finishing: false,
            allowNewAXImageExport: false,
            exportDeadline: nil,
            imageExport: pendingState,
            control: control
        )
        XCTAssertEqual(driver.exportCallCount, 1)
        XCTAssertTrue(pendingState.pending.isEmpty)
        XCTAssertEqual(flushed.count, 1)
        if case .imageGenerated(let out, _) = flushed[0] {
            XCTAssertEqual(out.url, image.url)
            XCTAssertNil(out.data)
        } else {
            XCTFail("expected url fallback image")
        }
        let logText = (try? String(contentsOfFile: log.path, encoding: .utf8)) ?? ""
        XCTAssertFalse(logText.contains("retry=true"), logText)
    }

    func testP07AddressChatMismatchSkipsExport() {
        var address = sampleDBAddress()
        address.chatUUID = "other-chat"
        let driver = P07ImageExportTestDriver(
            baseline: .verifiedEmpty,
            supportsAX: true,
            address: address
        )
        let (_, log) = runP07Materialize(
            driver: driver,
            image: urlOnlyImage(slotKey: "slot:pk418:f19.f21:0:0"),
            finishing: true,
            allowNewAX: true
        )
        XCTAssertEqual(driver.exportCallCount, 0)
        XCTAssertTrue(log.contains("result=address_chat_mismatch"), log)
        XCTAssertFalse(log.contains("slot:"), log)
    }

    func testP07BelowBaselineSkipsExport() {
        var address = sampleDBAddress()
        address.conversationImageIndex = 0
        let driver = P07ImageExportTestDriver(
            baseline: .assistantPK(100),
            supportsAX: true,
            address: address,
            baselineImageCount: 2
        )
        let (_, log) = runP07Materialize(
            driver: driver,
            image: urlOnlyImage(slotKey: "slot:pk418:f19.f21:0:0"),
            finishing: true,
            allowNewAX: true
        )
        XCTAssertEqual(driver.exportCallCount, 0)
        XCTAssertTrue(log.contains("result=below_baseline"), log)
        XCTAssertTrue(log.contains("minIdx=2"), log)
    }

    func testP07SettledRetrySkipsAlreadyAttemptedExport() {
        let driver = P07ImageExportTestDriver(
            baseline: .verifiedEmpty,
            supportsAX: true,
            address: sampleDBAddress(),
            missExport: true
        )
        let image = urlOnlyImage(slotKey: "slot:pk418:f19.f21:0:0")
        let logDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("p07-retry-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: logDir) }
        let log = TurnLog(environment: [:], directory: logDir)
        log.begin(sessionId: "p07-retry", chatUUID: "chat", prompt: "")
        let coordinator = TurnImageExportCoordinator(driver: driver, turnLog: log)
        let state = coordinator.makeInitialState(chatUUID: "chat")
        var sample = TurnObservation(markdown: "x", stopVisible: false, byteSize: 1, dbCompletion: .streaming)
        let control = TurnControl()
        _ = coordinator.materializeGeneratedImages(
            events: [.imageGenerated(image: image, obsSeq: 1)],
            chatUUID: "chat",
            turnId: "t",
            obsSeq: 1,
            sample: sample,
            finishing: false,
            allowNewAXImageExport: true,
            exportDeadline: nil,
            imageExport: state,
            control: control
        )
        XCTAssertEqual(driver.exportCallCount, 1)
        XCTAssertFalse(state.pending.isEmpty)
        sample.dbCompletion = .complete
        _ = coordinator.materializeGeneratedImages(
            events: [],
            chatUUID: "chat",
            turnId: "t",
            obsSeq: 2,
            sample: sample,
            finishing: true,
            allowNewAXImageExport: true,
            exportDeadline: nil,
            imageExport: state,
            control: control
        )
        XCTAssertEqual(driver.exportCallCount, 1)
        let logText = (try? String(contentsOfFile: log.path, encoding: .utf8)) ?? ""
        XCTAssertTrue(logText.contains("result=already_attempted"), logText)
    }

    func testP07ExportDeadlineSkipsDriverCall() {
        let driver = P07ImageExportTestDriver(
            baseline: .verifiedEmpty,
            supportsAX: true,
            address: sampleDBAddress()
        )
        let past = Date().addingTimeInterval(-1)
        let (_, log) = runP07Materialize(
            driver: driver,
            image: urlOnlyImage(slotKey: "slot:pk418:f19.f21:0:0"),
            finishing: true,
            allowNewAX: true,
            exportDeadline: past
        )
        XCTAssertEqual(driver.exportCallCount, 0)
        XCTAssertTrue(log.contains("result=deadline"), log)
    }

    func runP07Materialize(
        driver: P07ImageExportTestDriver,
        image: DecodedGeneratedImage,
        finishing: Bool,
        allowNewAX: Bool,
        exportDeadline: Date? = nil
    ) -> ([TurnEvent], String) {
        let logDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("p07-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: logDir) }
        let log = TurnLog(environment: [:], directory: logDir)
        log.begin(sessionId: "p07", chatUUID: "chat", prompt: "")
        let coordinator = TurnImageExportCoordinator(driver: driver, turnLog: log)
        let imageExport = coordinator.makeInitialState(chatUUID: "chat")
        let sample = TurnObservation(
            markdown: "x",
            stopVisible: false,
            byteSize: 1,
            dbCompletion: finishing ? .complete : .streaming
        )
        let events = coordinator.materializeGeneratedImages(
            events: [.imageGenerated(image: image, obsSeq: 1)],
            chatUUID: "chat",
            turnId: "t",
            obsSeq: 1,
            sample: sample,
            finishing: finishing,
            allowNewAXImageExport: allowNewAX,
            exportDeadline: exportDeadline,
            imageExport: imageExport,
            control: TurnControl()
        )
        let logText = (try? String(contentsOfFile: log.path, encoding: .utf8)) ?? ""
        return (events, logText)
    }

    func urlOnlyImage(slotKey: String) -> DecodedGeneratedImage {
        DecodedGeneratedImage(
            dedupKey: slotKey,
            url: "https://img.example/p07.png",
            altText: "cube",
            blockSource: "f19.f21",
            slotKey: slotKey
        )
    }

    func sampleDBAddress() -> DBImageAddress {
        DBImageAddress(
            chatUUID: "chat",
            messagePK: 418,
            messageUUID: "m",
            messageIndex: 0,
            assistantTurnOrdinal: 0,
            totalAssistantTurnsInChat: 1,
            imageIndexInMessage: 0,
            messageImageCount: 1,
            conversationImageIndex: 0,
            totalConversationImages: 1
        )
    }
}

private final class P07ImageExportTestDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.01
    private let baseline: ImageExportBaseline
    private let supportsAX: Bool
    private let address: DBImageAddress?
    private let baselineImageCount: Int?
    private let missExport: Bool
    private let exportPayload: ExportedGeneratedImage
    private(set) var exportCallCount = 0

    init(
        baseline: ImageExportBaseline,
        supportsAX: Bool,
        address: DBImageAddress?,
        missExport: Bool = false,
        baselineImageCount: Int? = 0
    ) {
        self.baseline = baseline
        self.supportsAX = supportsAX
        self.address = address
        self.baselineImageCount = baselineImageCount
        self.missExport = missExport
        self.exportPayload = ExportedGeneratedImage(
            data: Data([0x01]),
            mimeType: "image/png",
            cardIdentifier: "card0",
            widthPx: 1,
            heightPx: 1,
            elapsedMs: 1
        )
    }

    var supportsAXImageExport: Bool { supportsAX }

    func imageExportBaseline(chatUUID: String) -> ImageExportBaseline {
        _ = chatUUID
        return baseline
    }

    func computeImageAddress(chatUUID: String, messagePK: Int64, imageSlotKey: String) -> DBImageAddress? {
        _ = chatUUID
        _ = messagePK
        _ = imageSlotKey
        return address
    }

    func conversationImageCount(chatUUID: String, upToInclusivePK: Int64?) -> Int? {
        _ = chatUUID
        _ = upToInclusivePK
        return baselineImageCount
    }

    func exportGeneratedImage(
        chatUUID: String,
        image: DecodedGeneratedImage,
        excludedCardIdentifiers: Set<String>,
        address: DBImageAddress?,
        minConversationImageIndex: Int,
        shouldCancel: @escaping () -> Bool
    ) -> ExportedGeneratedImage? {
        _ = chatUUID
        _ = image
        _ = excludedCardIdentifiers
        _ = address
        _ = minConversationImageIndex
        if shouldCancel() { return nil }
        exportCallCount += 1
        return missExport ? nil : exportPayload
    }

    func health() -> EnvironmentReport { EnvironmentReport() }
    func currentModelName() -> String? { nil }
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        _ = mountDir
        _ = model
        _ = prompt
        return existingChatUUID
    }
    func observation(chatUUID: String) -> TurnObservation {
        _ = chatUUID
        return TurnObservation(markdown: "", stopVisible: false, byteSize: 0)
    }
    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
        _ = chatUUID
        _ = expected
        _ = allow
        return .success
    }
    func stopConversation(chatUUID: String) -> Bool {
        _ = chatUUID
        return true
    }
}
