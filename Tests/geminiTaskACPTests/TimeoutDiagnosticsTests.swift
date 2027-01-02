import CryptoKit
import Foundation

final class TimeoutDiagnosticsTests {
    func runAll() throws {
        testRuntimeErrorKindLogTokenOmitsAssociatedValues()
        testAllowPermissionConvergenceTimeoutBoundaries()
        testNoUserRowTimeoutBoundaries()
        try testTurnSubmissionCoordinatorFailureLogsErrKind()
        testDBTurnCoordinatorResolvedNoUserRowTimeout()
        testEffectiveConvergenceTimeoutRouting()
        testHostLevelDenyTimeoutNotFastSettleUsesMutatingProbe()
        testUnexpectedSecondaryUsesShortTimeoutNormalAllowContinues()
        testProbeCancellationFinishesClientCancelNotConvergenceTimeout()
        testTotalCapReadOnlyProbeFreezesSettleModeAndProbeSecondary()
        testSecondaryDistinctFromProbeSecondary()
        try testNoUserRowTimeoutTurnLogFields()
        testSendConfirmSignalEvaluatorPrecedence()
        try testTurnSubmissionCoordinatorSuccessLogsConfirmBinding()
        try testSubmitFailureStageLogsErrKindWithoutLeakingMessage()
        testStagedDriverErrorL10nPreservesAxErrAndChatUUID()
        testNoUserRowTimeoutDiagnosticsClassifyRecentUser()
        testNoUserRowTimeoutSnapshotInvariantDiscardsControlsWhenNotMatch()
        try testNoUserRowTimeoutProbeLogsFields()
        try testNoUserRowTimeoutCancelDuringProbeFinishesClientCancel()
        testConvergenceRecoveredOnRereadWhenApprovalCleared()
        testConvergenceRecoveredOnRereadWhenDedupKeyChanged()
        testConvergenceRereadDbErrorFailsClosedIntoTimeout()
        try testConvergenceTimeoutUsesStopSelectedAndLogsStopRequested()
        testFastSettledSkipsStopSelectedOnConvergenceTimeout()
        testMaterialActivityProgressExtendsWithoutNewReply()
        testMaterialActivityIgnoresOperationCount()
        testHostLevelDenyDoesNotExtendOnMaterialActivity()
        try testTurnTimeoutSkipsStopOnNoUserRowDiagnostic()
        try testTurnTimeoutStillStopsOnAwaitingAssistantRow()
        testScreenLockWaitUnlocksWithoutBurningRetryRound()
        testScreenLockWaitCancelRoutesClientCancel()
        testScreenLockBudgetExhaustedFailsNonDrift()
        testScreenLockYieldsToTurnDeadline()
        try testNoUserRowTimeoutNilProbeCancelFinishesClientCancel()
        try testNoUserRowTimeoutTurnDeadlineDuringProbeYields()
        testConvergenceRereadRecoversWhenNewReplyMarkdownAppears()
        testScreenLockTransientWhileUnlockedBurnsRetryEvenAfterPriorWait()
        testUnlockRetryRejectsHeldAndTransientThenAllowsFreshA()
        testUnlockRetryRejectsContextMismatch()
        testUnlockRetryRejectsTargetChangeWithSameDedupKey()
        testNormalRetryRejectsTargetChangeWithSameDedupKey()
        testReleaseSessionClearsSendPressedAtByChat()
        testToolCardMatchingRejectsConcreteTargetConflicts()
        testFolderAndMultilineCommandParsingAndMatching()
        testLongCommandIndentationAndPunctuatedPaths()
        testIntraRoundRetryReReadsDBAndAbortsOnChangedTarget()
        testScreenLockTransientFourRoundsExhausts()
        testConvergenceRereadRecoversOnMaterialActivityGrowth()
        testNewTextUpdatesActivityHighWater()
        try testTurnTimeoutKeepsNoUserRowSafeguardAcrossTransientRead()
        testComposerWriteCoordinatorTracksWindowAndComposerFound()
        testSendButtonPressCoordinatorRecordsFirstPressTimestampOnly()
        try testLiveSnapshotFailureMapsToDbSnapshotFailedStage()
        try testConvergenceTimeoutLogsFailedStopResult()
        testSubmitTimeoutSnapshotLogFieldsFormatting()
        testSubmitTimeoutSignInGuardRequiresZeroDeltas()
        testTurnLogIsPrioritySubmitTimeoutSnapshot()
        try testLastSubmitTimeoutSnapshotClearedOnSubmitEntry()
        try testTurnSubmissionCoordinatorFailureLogsSubmitTimeoutSnapshot()
        testFailedTurnRetryGuardPreconditions()
        testFailedTurnTerminalErrorMaybeSentClassification()
        testTurnLogIsPriorityFailedTurnRetry()
        try testTurnSubmissionCoordinatorLogsFailedTurnRetryOnSuccessAndErrorDataOnFailure()
    }

    func testRuntimeErrorKindLogTokenOmitsAssociatedValues() {
        XCTAssertEqual(RuntimeErrorKind.modelUnavailable(requested: "secret-model", current: "other").logToken, "modelUnavailable")
        XCTAssertEqual(RuntimeErrorKind.dbReplyUnavailable(reason: "sensitive").logToken, "dbReplyUnavailable")
        XCTAssertEqual(RuntimeErrorKind.imageInputInvalid(detail: "path").logToken, "imageInputInvalid")
        XCTAssertEqual(RuntimeErrorKind.axLockTimeout(seconds: 99).logToken, "axLockTimeout")
        XCTAssertEqual(RuntimeErrorKind.maybeSent.logToken, "maybeSent")
        XCTAssertFalse(RuntimeErrorKind.maybeSent.logToken.contains("secret"))
    }

    func testAllowPermissionConvergenceTimeoutBoundaries() {
        let key = RuntimeConfig.allowPermissionConvergenceTimeoutKey
        let def = RuntimeConfig.defaultAllowPermissionConvergenceTimeout
        XCTAssertEqual(RuntimeConfig.allowPermissionConvergenceTimeout(environment: [:]), def)
        XCTAssertEqual(RuntimeConfig.allowPermissionConvergenceTimeout(environment: [key: ""]), def)
        XCTAssertEqual(RuntimeConfig.allowPermissionConvergenceTimeout(environment: [key: "0"]), 0)
        XCTAssertEqual(RuntimeConfig.allowPermissionConvergenceTimeout(environment: [key: "30"]), 30)
        XCTAssertEqual(RuntimeConfig.allowPermissionConvergenceTimeout(environment: [key: "-1"]), def)
        XCTAssertEqual(RuntimeConfig.allowPermissionConvergenceTimeout(environment: [key: "abc"]), def)
    }

    func testNoUserRowTimeoutBoundaries() {
        let key = RuntimeConfig.noUserRowTimeoutKey
        let def = RuntimeConfig.defaultNoUserRowTimeout
        XCTAssertEqual(def, 45.0)
        XCTAssertEqual(RuntimeConfig.noUserRowTimeout(environment: [:]), def)
        XCTAssertEqual(RuntimeConfig.noUserRowTimeout(environment: [key: ""]), def)
        XCTAssertEqual(RuntimeConfig.noUserRowTimeout(environment: [key: "60"]), 60)
        XCTAssertEqual(RuntimeConfig.noUserRowTimeout(environment: [key: "0"]), def)
        XCTAssertEqual(RuntimeConfig.noUserRowTimeout(environment: [key: "-1"]), def)
        XCTAssertEqual(RuntimeConfig.noUserRowTimeout(environment: [key: "abc"]), def)
    }

    func testTurnSubmissionCoordinatorFailureLogsErrKind() throws {
        final class FailSubmitDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.01
            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { nil }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                throw DriverError(message: "no main", kind: .noMainWindow)
            }
            func observation(chatUUID: String) -> TurnObservation {
                TurnObservation(markdown: "", stopVisible: false, byteSize: 0)
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
                .success
            }
            func stopConversation(chatUUID: String) -> Bool { true }
        }
        final class NoopHost: TurnExecutionHost {
            func currentAdapter() -> ClientAdapter { GenericClientAdapter() }
            func beginTurnLifecycle(sessionId: String) {}
            func recordTurnChatUUID(sessionId: String, chatUUID: String) {}
            func completeTurnLifecycle(sessionId: String) -> (shouldRelease: Bool, trackedChatUUID: String) { (false, "") }
        }

        let dir = try makeTempDir("send-prompt-errkind")
        defer { try? FileManager.default.removeItem(at: dir) }
        let logDir = dir.appendingPathComponent("logs")
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let logFile = logDir.appendingPathComponent("turn.log").path
        let turnLog = TurnLog(environment: ["GEMINI_TASK_ACP_LOG": logFile], directory: logDir.path)
        let store = SessionStore(directory: dir, environment: [:])
        let coordinator = TurnSubmissionCoordinator(
            driver: FailSubmitDriver(),
            sessions: store,
            turnLog: turnLog,
            recorder: TurnTraceRecorder(turnLog: turnLog)
        )
        let now = Date().timeIntervalSince1970
        let record = SessionRecord(
            sessionId: "sess-errkind",
            chatUUID: "",
            cwd: "/tmp",
            mountDir: nil,
            model: "Pro",
            title: "",
            createdAt: now,
            updatedAt: now,
            turnCount: 0
        )
        XCTAssertEqual(store.upsert(record), .written)
        coordinator.submit(
            host: NoopHost(),
            record: record,
            text: "hello",
            control: TurnControl(),
            adapter: GenericClientAdapter(),
            attachments: [],
            unhandledPromptBlocks: [],
            environment: [:]
        )
        let content = (try? String(contentsOfFile: logFile, encoding: .utf8)) ?? ""
        XCTAssertTrue(content.contains("send_prompt"), content)
        XCTAssertTrue(content.contains("errKind=noMainWindow"), content)
        XCTAssertFalse(content.contains("errKind=unknown"), content)
    }

    func testDBTurnCoordinatorResolvedNoUserRowTimeout() {
        XCTAssertEqual(DBTurnCoordinator.resolvedNoUserRowTimeout(override: 9), 9)
        let key = RuntimeConfig.noUserRowTimeoutKey
        XCTAssertEqual(
            DBTurnCoordinator.resolvedNoUserRowTimeout(override: nil, environment: [key: "22"]),
            22
        )
        XCTAssertEqual(DBTurnCoordinator.resolvedNoUserRowTimeout(override: nil, environment: [:]), 45.0)
        XCTAssertEqual(DBTurnCoordinator.defaultNoUserRowTimeout, RuntimeConfig.defaultNoUserRowTimeout)
    }

    func testEffectiveConvergenceTimeoutRouting() {
        let hostDeny = PostClickConvergence(
            dedupKey: "k",
            clickedAt: 0,
            reasonCode: "r",
            failureDetail: "d",
            noticeText: "n",
            baselineMarkdown: "b",
            allowActionField: 8,
            semantics: "connectExternalApp",
            isHostLevelDeny: true
        )
        XCTAssertEqual(hostDeny.effectiveConvergenceTimeout(convergenceTimeout: 12, allowConvergenceTimeout: 45), 12)

        var unexpected = hostDeny
        unexpected.isHostLevelDeny = false
        unexpected.lastSecondaryOutcome = .unexpectedDialogUntouched
        XCTAssertEqual(unexpected.effectiveConvergenceTimeout(convergenceTimeout: 12, allowConvergenceTimeout: 45), 12)

        var folder = unexpected
        folder.lastSecondaryOutcome = .pressedFolderSheet
        XCTAssertEqual(folder.effectiveConvergenceTimeout(convergenceTimeout: 12, allowConvergenceTimeout: 45), 45)

        var normal = folder
        normal.lastSecondaryOutcome = nil
        XCTAssertEqual(normal.effectiveConvergenceTimeout(convergenceTimeout: 12, allowConvergenceTimeout: 45), 45)
    }

    func testHostLevelDenyTimeoutNotFastSettleUsesMutatingProbe() {
        let approval = hostLevelDenyApproval(identity: "host-timeout-probe")
        var mutatingCalls = 0
        var readOnlyCalls = 0
        var convergenceTimeoutCalls = 0
        let flow = makeFlow(
            approval: approval,
            mutatingProbe: { _, _ in
                mutatingCalls += 1
                return PostClickAXProbe(
                    cardState: .present,
                    stopVisibleAX: true,
                    secondaryDialogOutcome: .none,
                    secondaryChecked: true
                )
            },
            readOnlyProbe: { _, _ in
                readOnlyCalls += 1
                return nil
            }
        )
        var permissions = PermissionGate()
        _ = permissions.claim(approval)
        var approvalClick = ApprovalClickCoordinator(policy: .instant)
        beginConvergence(
            approvalClick: &approvalClick,
            approval: approval,
            clickedAtOffset: -13,
            isHostLevelDeny: true
        )
        let sample = stuckApprovalSample(approval: approval)
        let step = poll(
            flow: flow,
            approval: approval,
            sample: sample,
            permissions: &permissions,
            approvalClick: &approvalClick,
            finishConvergenceTimeout: { conv in
                convergenceTimeoutCalls += 1
                XCTAssertEqual(conv.settleModeToken(at: Date().timeIntervalSince1970, timeout: 12), "timeout")
                XCTAssertNotEqual(conv.fastSettled, true)
                return .stop("end_turn")
            }
        )
        guard case .finish = step else {
            return XCTFail("host deny past 12s must finish via convergence timeout")
        }
        XCTAssertEqual(mutatingCalls, 1)
        XCTAssertEqual(readOnlyCalls, 0)
        XCTAssertEqual(convergenceTimeoutCalls, 1)
    }

    func testUnexpectedSecondaryUsesShortTimeoutNormalAllowContinues() {
        let normalAllow = inTaskToolApproval(identity: "normal-allow-13s")
        XCTAssertContinueAtThirteenSeconds(
            approval: normalAllow,
            lastSecondary: nil,
            label: "normal allow"
        )

        let normalReject = inTaskToolApproval(identity: "normal-reject-13s")
        XCTAssertContinueAtThirteenSeconds(
            approval: normalReject,
            lastSecondary: nil,
            label: "normal reject"
        )

        let folderApproval = inTaskToolApproval(identity: "folder-sheet-13s")
        XCTAssertContinueAtThirteenSeconds(
            approval: folderApproval,
            lastSecondary: .pressedFolderSheet,
            label: "folder sheet"
        )

        let unexpected = inTaskToolApproval(identity: "unexpected-secondary-13s")
        var finished = false
        let flow = makeFlow(approval: unexpected)
        var permissions = PermissionGate()
        _ = permissions.claim(unexpected)
        var approvalClick = ApprovalClickCoordinator(policy: .instant)
        beginConvergence(
            approvalClick: &approvalClick,
            approval: unexpected,
            clickedAtOffset: -13,
            lastSecondaryOutcome: .unexpectedDialogUntouched
        )
        let step = poll(
            flow: flow,
            approval: unexpected,
            sample: stuckApprovalSample(approval: unexpected),
            permissions: &permissions,
            approvalClick: &approvalClick,
            finishConvergenceTimeout: { _ in
                finished = true
                return .stop("end_turn")
            }
        )
        guard case .finish = step, finished else {
            return XCTFail("unexpected secondary must finish at 12s effective timeout")
        }
    }

    func testProbeCancellationFinishesClientCancelNotConvergenceTimeout() {
        let approval = hostLevelDenyApproval(identity: "probe-cancel-host")
        for scenario in 0..<2 {
            var convergenceHits = 0
            var clientCancelHits = 0
            let control = TurnControl()
            let flow = makeFlow(
                approval: approval,
                mutatingProbe: { _, _ in
                    control.cancel()
                    if scenario == 0 { return nil }
                    return PostClickAXProbe(cardState: .present, stopVisibleAX: true, secondaryDialogOutcome: .none, secondaryChecked: true)
                }
            )
            var permissions = PermissionGate()
            _ = permissions.claim(approval)
            var approvalClick = ApprovalClickCoordinator(policy: .instant)
            beginConvergence(approvalClick: &approvalClick, approval: approval, clickedAtOffset: -1, isHostLevelDeny: true)
            let step = poll(
                flow: flow,
                approval: approval,
                sample: stuckApprovalSample(approval: approval),
                permissions: &permissions,
                approvalClick: &approvalClick,
                control: control,
                finishClientCancel: {
                    clientCancelHits += 1
                    return .stop("cancelled")
                },
                finishConvergenceTimeout: { _ in
                    convergenceHits += 1
                    return .stop("end_turn")
                }
            )
            guard case .finish(let outcome) = step, outcome.stopReason == "cancelled" else {
                return XCTFail("cancel during probe must finish client cancel (scenario \(scenario))")
            }
            XCTAssertEqual(clientCancelHits, 1)
            XCTAssertEqual(convergenceHits, 0)
        }

        let allowApproval = inTaskToolApproval(identity: "probe-cancel-readonly")
        var readOnlyConvergenceHits = 0
        var readOnlyCancelHits = 0
        let roControl = TurnControl()
        let roFlow = makeFlow(
            approval: allowApproval,
            readOnlyProbe: { _, _ in
                roControl.cancel()
                return PostClickAXProbe(cardState: .present, stopVisibleAX: true, secondaryDialogOutcome: .none, secondaryChecked: true)
            }
        )
        var roPermissions = PermissionGate()
        _ = roPermissions.claim(allowApproval)
        var roClick = ApprovalClickCoordinator(policy: .instant)
        let now = Date().timeIntervalSince1970
        roClick.beginConvergence(PostClickConvergence(
            dedupKey: allowApproval.dedupKey,
            clickedAt: now,
            startedAt: now - 181,
            reasonCode: "requires-user-consent",
            failureDetail: "d",
            noticeText: "n",
            baselineMarkdown: "waiting",
            allowActionField: nil,
            semantics: ToolConsentActionSemantics.inTaskTool.rawValue,
            hasObservedNewReply: true
        ))
        var jitterSample = stuckApprovalSample(approval: allowApproval)
        jitterSample.markdown = "progress"
        let roStep = poll(
            flow: roFlow,
            approval: allowApproval,
            sample: jitterSample,
            permissions: &roPermissions,
            approvalClick: &roClick,
            control: roControl,
            finishClientCancel: {
                readOnlyCancelHits += 1
                return .stop("cancelled")
            },
            finishConvergenceTimeout: { _ in
                readOnlyConvergenceHits += 1
                return .stop("end_turn")
            }
        )
        guard case .finish(let roOutcome) = roStep, roOutcome.stopReason == "cancelled" else {
            return XCTFail("read-only probe cancel must finish client cancel")
        }
        XCTAssertEqual(readOnlyCancelHits, 1)
        XCTAssertEqual(readOnlyConvergenceHits, 0)
    }

    func testTotalCapReadOnlyProbeFreezesSettleModeAndProbeSecondary() {
        let approval = inTaskToolApproval(identity: "total-cap-readonly")
        var readOnlyCalls = 0
        var mutatingCalls = 0
        let flow = makeFlow(
            approval: approval,
            mutatingProbe: { _, _ in
                mutatingCalls += 1
                return nil
            },
            readOnlyProbe: { _, _ in
                readOnlyCalls += 1
                return PostClickAXProbe(
                    cardState: .present,
                    stopVisibleAX: true,
                    secondaryDialogOutcome: .none,
                    secondaryChecked: true
                )
            }
        )
        var permissions = PermissionGate()
        _ = permissions.claim(approval)
        var approvalClick = ApprovalClickCoordinator(policy: .instant)
        let now = Date().timeIntervalSince1970
        approvalClick.beginConvergence(PostClickConvergence(
            dedupKey: approval.dedupKey,
            clickedAt: now,
            startedAt: now - 181,
            reasonCode: "requires-user-consent",
            failureDetail: "d",
            noticeText: "n",
            baselineMarkdown: "waiting",
            allowActionField: nil,
            semantics: ToolConsentActionSemantics.inTaskTool.rawValue
        ))
        var progressSample = stuckApprovalSample(approval: approval)
        progressSample.markdown = "progress text"
        var finished: PostClickConvergence?
        let step45 = poll(
            flow: flow,
            approval: approval,
            sample: progressSample,
            permissions: &permissions,
            approvalClick: &approvalClick,
            finishConvergenceTimeout: { conv in
                finished = conv
                return .stop("end_turn")
            }
        )
        guard case .finish = step45 else {
            return XCTFail("expected total-cap finish with 12/45 settings")
        }
        XCTAssertEqual(readOnlyCalls, 1)
        XCTAssertEqual(mutatingCalls, 0)
        XCTAssertEqual(finished?.resolvedSettleMode, "total-cap")
        XCTAssertEqual(finished?.lastObservedProbeSecondaryOutcome, .some(SecondaryDialogOutcome.none))

        readOnlyCalls = 0
        mutatingCalls = 0
        _ = permissions.claim(approval)
        var approvalClick12 = ApprovalClickCoordinator(policy: .instant)
        approvalClick12.beginConvergence(PostClickConvergence(
            dedupKey: approval.dedupKey,
            clickedAt: now,
            startedAt: now - 61,
            reasonCode: "requires-user-consent",
            failureDetail: "d",
            noticeText: "n",
            baselineMarkdown: "waiting",
            allowActionField: nil,
            semantics: ToolConsentActionSemantics.inTaskTool.rawValue
        ))
        progressSample.markdown = "progress again"
        finished = nil
        let step12 = poll(
            flow: flow,
            approval: approval,
            sample: progressSample,
            permissions: &permissions,
            approvalClick: &approvalClick12,
            convergenceTimeout: 12,
            allowConvergenceTimeout: 12,
            finishConvergenceTimeout: { conv in
                finished = conv
                return .stop("end_turn")
            }
        )
        guard case .finish = step12 else {
            return XCTFail("expected total-cap finish with 12/12 settings")
        }
        XCTAssertEqual(readOnlyCalls, 1)
        XCTAssertEqual(mutatingCalls, 0)
        XCTAssertEqual(finished?.resolvedSettleMode, "total-cap")
    }

    func testSecondaryDistinctFromProbeSecondary() {
        let approval = inTaskToolApproval(identity: "secondary-probe-distinct")
        var logContent = ""
        let logDir = FileManager.default.temporaryDirectory.appendingPathComponent("probe-secondary-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: logDir) }
        let log = TurnLog(environment: ["GEMINI_TASK_ACP_LOG": logDir.appendingPathComponent("turn.log").path], directory: logDir.path)

        let delayedFlow = makeFlow(
            approval: approval,
            readOnlyProbe: { _, _ in
                PostClickAXProbe(
                    cardState: .present,
                    stopVisibleAX: true,
                    secondaryDialogOutcome: .unexpectedDialogUntouched,
                    secondaryChecked: true
                )
            },
            turnLog: log
        )
        var permissions = PermissionGate()
        _ = permissions.claim(approval)
        var delayedClick = ApprovalClickCoordinator(policy: .instant)
        beginConvergence(approvalClick: &delayedClick, approval: approval, clickedAtOffset: -46, lastSecondaryOutcome: nil)
        _ = poll(
            flow: delayedFlow,
            approval: approval,
            sample: stuckApprovalSample(approval: approval),
            permissions: &permissions,
            approvalClick: &delayedClick,
            finishConvergenceTimeout: { conv in
                XCTAssertNil(conv.lastSecondaryOutcome)
                XCTAssertEqual(conv.lastObservedProbeSecondaryOutcome, .unexpectedDialogUntouched)
                return .stop("end_turn")
            }
        )
        logContent = (try? String(contentsOf: logDir.appendingPathComponent("turn.log"), encoding: .utf8)) ?? ""

        let priorFlow = makeFlow(
            approval: approval,
            readOnlyProbe: { _, _ in
                PostClickAXProbe(cardState: .gone, stopVisibleAX: false, secondaryDialogOutcome: .none, secondaryChecked: true)
            },
            turnLog: log
        )
        _ = permissions.claim(approval)
        var priorClick = ApprovalClickCoordinator(policy: .instant)
        beginConvergence(
            approvalClick: &priorClick,
            approval: approval,
            clickedAtOffset: -13,
            lastSecondaryOutcome: .defensiveCancelledUnexpectedDialog(viaIdentifier: true)
        )
        _ = poll(
            flow: priorFlow,
            approval: approval,
            sample: stuckApprovalSample(approval: approval),
            permissions: &permissions,
            approvalClick: &priorClick,
            finishConvergenceTimeout: { conv in
                XCTAssertEqual(conv.lastSecondaryOutcome, .defensiveCancelledUnexpectedDialog(viaIdentifier: true))
                XCTAssertEqual(conv.lastObservedProbeSecondaryOutcome, .some(SecondaryDialogOutcome.none))
                return .stop("end_turn")
            }
        )

        let unavailableLogDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("probe-unavailable-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: unavailableLogDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: unavailableLogDir) }
        let unavailableLog = TurnLog(
            environment: ["GEMINI_TASK_ACP_LOG": unavailableLogDir.appendingPathComponent("turn.log").path],
            directory: unavailableLogDir.path
        )
        unavailableLog.begin(sessionId: "s", chatUUID: "c", prompt: "p")
        let unavailableFlow = makeFlow(
            approval: approval,
            readOnlyProbe: { _, _ in nil },
            turnLog: unavailableLog
        )
        _ = permissions.claim(approval)
        var unavailableClick = ApprovalClickCoordinator(policy: .instant)
        beginConvergence(approvalClick: &unavailableClick, approval: approval, clickedAtOffset: -46)
        let unavailableStep = poll(
            flow: unavailableFlow,
            approval: approval,
            sample: stuckApprovalSample(approval: approval),
            permissions: &permissions,
            approvalClick: &unavailableClick,
            finishConvergenceTimeout: { _ in .stop("end_turn") }
        )
        guard case .finish = unavailableStep else {
            return XCTFail("expected allow-timeout finish to log unavailable probe")
        }
        unavailableLog.performBatch {}
        let unavailableContent = (try? String(
            contentsOf: unavailableLogDir.appendingPathComponent("turn.log"),
            encoding: .utf8
        )) ?? ""
        XCTAssertTrue(unavailableContent.contains("post_click_probe probe=unavailable"), unavailableContent)
        _ = logContent
    }

    func testNoUserRowTimeoutTurnLogFields() throws {
        let dir = try makeTempDir("no-user-row-turn-log")
        defer { try? FileManager.default.removeItem(at: dir) }
        let logFile = dir.appendingPathComponent("turn.log").path
        let turnLog = TurnLog(environment: ["GEMINI_TASK_ACP_LOG": logFile], directory: dir.path)
        let store = SessionStore(directory: dir, environment: [:])
        let driver = NoUserRowTimeoutScriptDriver()
        let host = TimeoutDiagnosticsNoopHost()
        let executor = TurnExecutor(
            driver: driver,
            sessions: store,
            transport: RecordingTransport(),
            turnLog: turnLog,
            environmentOverride: [
                "GEMINI_TASK_ACP_TURN_TIMEOUT": "30",
                "GEMINI_TASK_ACP_LOG": logFile,
                "GEMINI_TASK_ACP_ERROR_GRACE": "0",
            ]
        )
        let now = Date().timeIntervalSince1970
        let record = SessionRecord(
            sessionId: "sess-nur-timeout",
            chatUUID: "c-nur",
            cwd: "/tmp",
            mountDir: "/tmp",
            model: "Neon",
            title: "",
            createdAt: now,
            updatedAt: now,
            turnCount: 0
        )
        XCTAssertEqual(store.upsert(record), .written)
        let outcome = executor.runTurn(host: host, record: record, text: "hi", control: TurnControl())
        XCTAssertNotNil(outcome.failure)
        let content = try String(contentsOfFile: logFile, encoding: .utf8)
        let timeoutLine = content.split(separator: "\n").first { $0.contains("no_user_row_timeout") }
        XCTAssertNotNil(timeoutLine, content)
        let line = String(timeoutLine!)
        XCTAssertTrue(line.contains("timeoutSec="), line)
        XCTAssertTrue(line.contains("waitMs="), line)
        XCTAssertFalse(line.contains("stop="), line)
        XCTAssertTrue(line.contains("probe=unavailable"), line)
        XCTAssertTrue(line.contains("selected=unknown"), line)
        XCTAssertTrue(line.contains("recentUser=unknown"), line)
    }

    func testSendConfirmSignalEvaluatorPrecedence() {
        let base = (
            hasText: true,
            hasAttachments: false,
            attachmentChipsDropped: false,
            composerStatus: SendConfirmSignalEvaluator.ComposerStatus.nonEmpty,
            sendButtonDisabled: false
        )
        XCTAssertEqual(
            SendConfirmSignalEvaluator.evaluate(
                stopButtonVisible: true,
                dbNewUserRowConfirmed: true,
                hasText: base.hasText,
                hasAttachments: base.hasAttachments,
                attachmentChipsDropped: base.attachmentChipsDropped,
                composerStatus: base.composerStatus,
                sendButtonDisabled: base.sendButtonDisabled
            ),
            .stopAX
        )
        XCTAssertEqual(
            SendConfirmSignalEvaluator.evaluate(
                stopButtonVisible: false,
                dbNewUserRowConfirmed: true,
                hasText: base.hasText,
                hasAttachments: base.hasAttachments,
                attachmentChipsDropped: base.attachmentChipsDropped,
                composerStatus: base.composerStatus,
                sendButtonDisabled: base.sendButtonDisabled
            ),
            .dbUser
        )
        XCTAssertEqual(
            SendConfirmSignalEvaluator.evaluate(
                stopButtonVisible: false,
                dbNewUserRowConfirmed: false,
                hasText: false,
                hasAttachments: true,
                attachmentChipsDropped: true,
                composerStatus: .nonEmpty,
                sendButtonDisabled: false
            ),
            .chipsDropped
        )
        XCTAssertEqual(
            SendConfirmSignalEvaluator.evaluate(
                stopButtonVisible: false,
                dbNewUserRowConfirmed: false,
                hasText: true,
                hasAttachments: false,
                attachmentChipsDropped: false,
                composerStatus: .emptyAttachedVerified,
                sendButtonDisabled: true
            ),
            .emptyAndDisabled
        )
        XCTAssertNil(
            SendConfirmSignalEvaluator.evaluate(
                stopButtonVisible: false,
                dbNewUserRowConfirmed: false,
                hasText: false,
                hasAttachments: true,
                attachmentChipsDropped: false,
                composerStatus: .nonEmpty,
                sendButtonDisabled: false
            )
        )
    }

    func testTurnSubmissionCoordinatorSuccessLogsConfirmBinding() throws {
        final class SuccessDiagnosticsDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.01
            let diagnostics: SubmitDiagnostics
            init(diagnostics: SubmitDiagnostics) { self.diagnostics = diagnostics }
            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { nil }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                _ = mountDir
                _ = model
                _ = prompt
                return existingChatUUID.isEmpty ? "new-bound" : existingChatUUID
            }
            func observation(chatUUID: String) -> TurnObservation {
                _ = chatUUID
                return TurnObservation(markdown: "", stopVisible: false, byteSize: 0)
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
                .success
            }
            func stopConversation(chatUUID: String) -> Bool { _ = chatUUID; return true }
            func lastSubmitDiagnostics() -> SubmitDiagnostics? { diagnostics }
        }

        let cases: [(SubmitDiagnostics, String, String)] = [
            (SubmitDiagnostics(confirm: .stopAX, binding: .existing), "confirm=stopAX", "binding=existing"),
            (SubmitDiagnostics(confirm: .dbUser, binding: .newWithUser), "confirm=dbUser", "binding=newWithUser"),
            (SubmitDiagnostics(confirm: .dbFallback, binding: .newWithoutUser), "confirm=dbFallback", "binding=newWithoutUser"),
        ]
        for (diag, confirmToken, bindingToken) in cases {
            let dir = try makeTempDir("send-prompt-success-diag")
            defer { try? FileManager.default.removeItem(at: dir) }
            let logFile = dir.appendingPathComponent("turn.log").path
            let turnLog = TurnLog(environment: ["GEMINI_TASK_ACP_LOG": logFile], directory: dir.path)
            let store = SessionStore(directory: dir, environment: [:])
            let coordinator = TurnSubmissionCoordinator(
                driver: SuccessDiagnosticsDriver(diagnostics: diag),
                sessions: store,
                turnLog: turnLog,
                recorder: TurnTraceRecorder(turnLog: turnLog)
            )
            let now = Date().timeIntervalSince1970
            let record = SessionRecord(
                sessionId: "sess-\(diag.binding.rawValue)",
                chatUUID: diag.binding == .existing ? "c1" : "",
                cwd: "/tmp",
                mountDir: nil,
                model: "Pro",
                title: "",
                createdAt: now,
                updatedAt: now,
                turnCount: 0
            )
            XCTAssertEqual(store.upsert(record), .written)
            let result = coordinator.submit(
                host: TimeoutDiagnosticsNoopHost(),
                record: record,
                text: "hello",
                control: TurnControl(),
                adapter: GenericClientAdapter(),
                attachments: [],
                unhandledPromptBlocks: [],
                environment: [:]
            )
            guard case .submitted = result else {
                XCTFail("expected submitted for \(diag)")
                continue
            }
            let content = try String(contentsOfFile: logFile, encoding: .utf8)
            XCTAssertTrue(content.contains("send_prompt"), content)
            XCTAssertTrue(content.contains(confirmToken), content)
            XCTAssertTrue(content.contains(bindingToken), content)
        }
    }

    func testSubmitFailureStageLogsErrKindWithoutLeakingMessage() throws {
        let stages: [SubmitFailureStage] = [
            .sidebarFocusFailed,
            .selectionDrifted,
            .composerWriteFailed,
            .sendButtonUnavailable,
            .sendClickFailed,
        ]
        for stage in stages {
            let dir = try makeTempDir("send-prompt-stage-\(stage.rawValue)")
            defer { try? FileManager.default.removeItem(at: dir) }
            let logFile = dir.appendingPathComponent("turn.log").path
            let turnLog = TurnLog(environment: ["GEMINI_TASK_ACP_LOG": logFile], directory: dir.path)
            let store = SessionStore(directory: dir, environment: [:])
            final class StageFailDriver: AgentDriver {
                let pollInterval: TimeInterval = 0.01
                let stage: SubmitFailureStage
                init(stage: SubmitFailureStage) { self.stage = stage }
                func health() -> EnvironmentReport { EnvironmentReport() }
                func currentModelName() -> String? { nil }
                func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                    _ = existingChatUUID
                    _ = mountDir
                    _ = model
                    _ = prompt
                    throw DriverError(message: "SECRET_RAW_MESSAGE_SHOULD_NOT_LOG", stage: stage)
                }
                func observation(chatUUID: String) -> TurnObservation {
                    _ = chatUUID
                    return TurnObservation(markdown: "", stopVisible: false, byteSize: 0)
                }
                func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
                    .success
                }
                func stopConversation(chatUUID: String) -> Bool { _ = chatUUID; return true }
            }
            let coordinator = TurnSubmissionCoordinator(
                driver: StageFailDriver(stage: stage),
                sessions: store,
                turnLog: turnLog,
                recorder: TurnTraceRecorder(turnLog: turnLog)
            )
            let now = Date().timeIntervalSince1970
            let record = SessionRecord(
                sessionId: "sess-\(stage.rawValue)",
                chatUUID: "",
                cwd: "/tmp",
                mountDir: nil,
                model: "Pro",
                title: "",
                createdAt: now,
                updatedAt: now,
                turnCount: 0
            )
            XCTAssertEqual(store.upsert(record), .written)
            coordinator.submit(
                host: TimeoutDiagnosticsNoopHost(),
                record: record,
                text: "hello",
                control: TurnControl(),
                adapter: GenericClientAdapter(),
                attachments: [],
                unhandledPromptBlocks: [],
                environment: [:]
            )
            let content = try String(contentsOfFile: logFile, encoding: .utf8)
            XCTAssertTrue(content.contains("errKind=\(stage.rawValue)"), content)
            XCTAssertFalse(content.contains("SECRET_RAW_MESSAGE_SHOULD_NOT_LOG"), content)
        }
    }

    func testStagedDriverErrorL10nPreservesAxErrAndChatUUID() {
        let sidebar = DriverError(
            message: "Failed to select conversation in sidebar (axErr=-25204)",
            stage: .sidebarFocusFailed
        )
        let renderedSidebar = L10n.Errors.render(sidebar, locale: .zhHans)
        XCTAssertTrue(renderedSidebar.contains("axErr="))

        let notFound = DriverError(
            message: "Conversation not found in sidebar: secret-chat-uuid",
            stage: .sidebarChatNotFound
        )
        let renderedChat = L10n.Errors.render(notFound, locale: .zhHans)
        XCTAssertTrue(renderedChat.contains("secret-chat-uuid"))
    }

    func testNoUserRowTimeoutDiagnosticsClassifyRecentUser() {
        let boundChat = "bound-chat"
        let otherChat = "other-chat"
        let candidates: Set<String> = [boundChat]
        let chats = [
            NewUserMessageCandidate(chatUUID: boundChat, chatRowID: 1, messagePK: 10, createdTimestamp: 100),
        ]
        XCTAssertEqual(
            NoUserRowTimeoutDiagnostics.classifyRecentUser(candidateIDs: candidates, chats: chats),
            .bound
        )
        let otherOnly = [
            NewUserMessageCandidate(chatUUID: otherChat, chatRowID: 2, messagePK: 11, createdTimestamp: 101),
        ]
        XCTAssertEqual(
            NoUserRowTimeoutDiagnostics.classifyRecentUser(candidateIDs: candidates, chats: otherOnly),
            .otherOnly
        )
        XCTAssertEqual(
            NoUserRowTimeoutDiagnostics.classifyRecentUser(candidateIDs: candidates, chats: []),
            .none
        )
    }

    func testNoUserRowTimeoutSnapshotInvariantDiscardsControlsWhenNotMatch() {
        let otherNil = NoUserRowTimeoutDiagnostics.snapshot(
            selected: .other,
            stopAX: false,
            sendEnabled: true,
            composer: .nonempty,
            recentUser: .none
        )
        XCTAssertNil(otherNil.stopAX)
        XCTAssertNil(otherNil.sendEnabled)
        XCTAssertNil(otherNil.composer)
        XCTAssertNil(otherNil.failedCard)
        XCTAssertTrue(NoUserRowTimeoutDiagnostics.controlsNilUnlessSelectedMatch(otherNil))
        let noneNil = NoUserRowTimeoutDiagnostics.snapshot(
            selected: .none,
            stopAX: true,
            sendEnabled: false,
            composer: .empty,
            recentUser: .unknown
        )
        XCTAssertNil(noneNil.stopAX)
        XCTAssertNil(noneNil.sendEnabled)
        XCTAssertNil(noneNil.composer)
        let otherWithControls = NoUserRowTimeoutSnapshot(
            selected: .other,
            stopAX: false,
            sendEnabled: true,
            composer: .nonempty,
            recentUser: .none
        )
        XCTAssertFalse(NoUserRowTimeoutDiagnostics.controlsNilUnlessSelectedMatch(otherWithControls))
        let match = NoUserRowTimeoutDiagnostics.snapshot(
            selected: .match,
            stopAX: false,
            sendEnabled: true,
            composer: .nonempty,
            recentUser: .none
        )
        XCTAssertEqual(match.stopAX, false)
        XCTAssertEqual(match.sendEnabled, true)
        XCTAssertEqual(match.composer, .nonempty)
        XCTAssertTrue(NoUserRowTimeoutDiagnostics.controlsNilUnlessSelectedMatch(match))
        let matchFailedCard = NoUserRowTimeoutDiagnostics.snapshot(
            selected: .match,
            stopAX: false,
            sendEnabled: true,
            composer: .empty,
            recentUser: .none,
            failedCard: true
        )
        XCTAssertEqual(matchFailedCard.failedCard, true)
        XCTAssertTrue(NoUserRowTimeoutDiagnostics.logFields(snapshot: matchFailedCard).contains("failedCard=1"))
    }

    func testNoUserRowTimeoutProbeLogsFields() throws {
        let snapshot = NoUserRowTimeoutSnapshot(
            selected: .match,
            stopAX: false,
            sendEnabled: true,
            composer: .nonempty,
            recentUser: .none
        )
        let driver = NoUserRowTimeoutProbeScriptDriver(snapshot: snapshot)
        let dir = try makeTempDir("no-user-row-probe-log")
        defer { try? FileManager.default.removeItem(at: dir) }
        let logFile = dir.appendingPathComponent("turn.log").path
        let turnLog = TurnLog(environment: ["GEMINI_TASK_ACP_LOG": logFile], directory: dir.path)
        let store = SessionStore(directory: dir, environment: [:])
        let executor = TurnExecutor(
            driver: driver,
            sessions: store,
            transport: RecordingTransport(),
            turnLog: turnLog,
            environmentOverride: [
                "GEMINI_TASK_ACP_TURN_TIMEOUT": "30",
                "GEMINI_TASK_ACP_LOG": logFile,
                "GEMINI_TASK_ACP_ERROR_GRACE": "0",
            ]
        )
        let now = Date().timeIntervalSince1970
        let record = SessionRecord(
            sessionId: "sess-nur-probe",
            chatUUID: "c-nur",
            cwd: "/tmp",
            mountDir: "/tmp",
            model: "Neon",
            title: "",
            createdAt: now,
            updatedAt: now,
            turnCount: 0
        )
        XCTAssertEqual(store.upsert(record), .written)
        _ = executor.runTurn(host: TimeoutDiagnosticsNoopHost(), record: record, text: "hi", control: TurnControl())
        let content = try String(contentsOfFile: logFile, encoding: .utf8)
        let line = content.split(separator: "\n").first { $0.contains("no_user_row_timeout") }.map(String.init)
        XCTAssertNotNil(line, content)
        XCTAssertTrue(line!.contains("selected=match"), line!)
        XCTAssertTrue(line!.contains("stopAX=0"), line!)
        XCTAssertTrue(line!.contains("sendEnabled=1"), line!)
        XCTAssertTrue(line!.contains("composer=nonempty"), line!)
        XCTAssertTrue(line!.contains("recentUser=none"), line!)
    }

    func testNoUserRowTimeoutCancelDuringProbeFinishesClientCancel() throws {
        let control = TurnControl()
        let driver = NoUserRowTimeoutCancelProbeDriver(onProbe: { control.cancel() })
        let dir = try makeTempDir("no-user-row-probe-cancel")
        defer { try? FileManager.default.removeItem(at: dir) }
        let logFile = dir.appendingPathComponent("turn.log").path
        let turnLog = TurnLog(environment: ["GEMINI_TASK_ACP_LOG": logFile], directory: dir.path)
        let store = SessionStore(directory: dir, environment: [:])
        let executor = TurnExecutor(
            driver: driver,
            sessions: store,
            transport: RecordingTransport(),
            turnLog: turnLog,
            environmentOverride: [
                "GEMINI_TASK_ACP_TURN_TIMEOUT": "30",
                "GEMINI_TASK_ACP_LOG": logFile,
                "GEMINI_TASK_ACP_ERROR_GRACE": "0",
            ]
        )
        let now = Date().timeIntervalSince1970
        let record = SessionRecord(
            sessionId: "sess-nur-probe-cancel",
            chatUUID: "c-nur",
            cwd: "/tmp",
            mountDir: "/tmp",
            model: "Neon",
            title: "",
            createdAt: now,
            updatedAt: now,
            turnCount: 0
        )
        XCTAssertEqual(store.upsert(record), .written)
        let outcome = executor.runTurn(
            host: TimeoutDiagnosticsNoopHost(),
            record: record,
            text: "hi",
            control: control
        )
        XCTAssertEqual(outcome.stopReason, "cancelled")
        XCTAssertNil(outcome.failure)
        let content = try String(contentsOfFile: logFile, encoding: .utf8)
        XCTAssertFalse(content.contains("no_user_row_timeout"), content)
        XCTAssertTrue(content.contains("cancel because=client"), content)
    }

    func testConvergenceRecoveredOnRereadWhenApprovalCleared() {
        let approval = inTaskToolApproval(identity: "reread-approval-cleared")
        var convergenceHits = 0
        let driver = PermissionConvergenceTestDriver(approval: approval)
        driver.observationScript = [
            TurnObservation(
                markdown: "progress",
                stopVisible: false,
                byteSize: 8,
                dbCompletion: .streaming
            ),
        ]
        let logDir = FileManager.default.temporaryDirectory.appendingPathComponent("reread-clear-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: logDir) }
        let log = TurnLog(
            environment: ["GEMINI_TASK_ACP_LOG": logDir.appendingPathComponent("turn.log").path],
            directory: logDir.path
        )
        log.begin(sessionId: "s", chatUUID: "c", prompt: "p")
        let flow = makeFlow(driver: driver, approval: approval, readOnlyProbe: { _, _ in nil }, turnLog: log)
        var permissions = PermissionGate()
        _ = permissions.claim(approval)
        var approvalClick = ApprovalClickCoordinator(policy: .instant)
        beginConvergence(approvalClick: &approvalClick, approval: approval, clickedAtOffset: -46)
        let step = poll(
            flow: flow,
            approval: approval,
            sample: stuckApprovalSample(approval: approval),
            permissions: &permissions,
            approvalClick: &approvalClick,
            finishConvergenceTimeout: { _ in
                convergenceHits += 1
                return .stop("end_turn")
            }
        )
        guard case .continueLoop(let skip) = step, skip else {
            return XCTFail("expected recovery continueLoop")
        }
        XCTAssertEqual(convergenceHits, 0)
        XCTAssertEqual(approvalClick.convergence?.rereadRecoveryDeferred, true)
        XCTAssertEqual(driver.stopSelectedCalls, 0)
        let content = (try? String(contentsOf: logDir.appendingPathComponent("turn.log"), encoding: .utf8)) ?? ""
        XCTAssertTrue(content.contains("consent_convergence_recovered_on_reread reason=approval_cleared deferred=1"), content)
        // Simulate a one-read flicker (A -> nil -> A): the second A poll must terminate cleanly without re-clicking.
        let step2 = poll(
            flow: flow,
            approval: approval,
            sample: stuckApprovalSample(approval: approval),
            permissions: &permissions,
            approvalClick: &approvalClick,
            finishConvergenceTimeout: { _ in
                convergenceHits += 1
                return .stop("end_turn")
            }
        )
        guard case .finish = step2 else {
            return XCTFail("expected bounded timeout on A -> nil -> A flicker")
        }
        XCTAssertEqual(convergenceHits, 1)
        XCTAssertNil(approvalClick.convergence)
    }

    func testConvergenceRecoveredOnRereadWhenDedupKeyChanged() {
        let approval = inTaskToolApproval(identity: "reread-dedup-changed")
        let other = inTaskToolApproval(identity: "reread-dedup-other")
        var convergenceHits = 0
        let driver = PermissionConvergenceTestDriver(approval: approval)
        driver.observationScript = [stuckApprovalSample(approval: other)]
        let flow = makeFlow(driver: driver, approval: approval, readOnlyProbe: { _, _ in nil })
        var permissions = PermissionGate()
        _ = permissions.claim(approval)
        var approvalClick = ApprovalClickCoordinator(policy: .instant)
        beginConvergence(approvalClick: &approvalClick, approval: approval, clickedAtOffset: -46)
        let step = poll(
            flow: flow,
            approval: approval,
            sample: stuckApprovalSample(approval: approval),
            permissions: &permissions,
            approvalClick: &approvalClick,
            finishConvergenceTimeout: { _ in
                convergenceHits += 1
                return .stop("end_turn")
            }
        )
        guard case .continueLoop(let skip) = step, skip else {
            return XCTFail("expected deferred recovery on dedup change")
        }
        XCTAssertEqual(convergenceHits, 0)
        XCTAssertEqual(approvalClick.convergence?.rereadRecoveryDeferred, true)
        // Simulate A -> B -> A flicker: must terminate bounded without re-claiming or re-clicking A.
        let step2 = poll(
            flow: flow,
            approval: approval,
            sample: stuckApprovalSample(approval: approval),
            permissions: &permissions,
            approvalClick: &approvalClick,
            finishConvergenceTimeout: { _ in
                convergenceHits += 1
                return .stop("end_turn")
            }
        )
        guard case .finish = step2 else {
            return XCTFail("expected bounded timeout on A -> B -> A flicker")
        }
        XCTAssertEqual(convergenceHits, 1)
        XCTAssertNil(approvalClick.convergence)
    }

    func testConvergenceRereadDbErrorFailsClosedIntoTimeout() {
        let approval = inTaskToolApproval(identity: "reread-db-error")
        var convergenceHits = 0
        let driver = PermissionConvergenceTestDriver(approval: approval)
        driver.observationScript = [
            TurnObservation(markdown: "", stopVisible: false, byteSize: 0, error: "db-busy", dbDiagnostic: "db-timeout"),
        ]
        let flow = makeFlow(driver: driver, approval: approval, readOnlyProbe: { _, _ in nil })
        var permissions = PermissionGate()
        _ = permissions.claim(approval)
        var approvalClick = ApprovalClickCoordinator(policy: .instant)
        beginConvergence(approvalClick: &approvalClick, approval: approval, clickedAtOffset: -46)
        let step = poll(
            flow: flow,
            approval: approval,
            sample: stuckApprovalSample(approval: approval),
            permissions: &permissions,
            approvalClick: &approvalClick,
            finishConvergenceTimeout: { _ in
                convergenceHits += 1
                return .stop("end_turn")
            }
        )
        guard case .finish = step else {
            return XCTFail("expected timeout finish when reread has error")
        }
        XCTAssertEqual(convergenceHits, 1)
    }

    func testConvergenceTimeoutUsesStopSelectedAndLogsStopRequested() throws {
        let approval = inTaskToolApproval(identity: "stop-selected-timeout")
        let driver = ConvergenceStopTelemetryDriver(approval: approval)
        let dir = try makeTempDir("conv-stop-selected")
        defer { try? FileManager.default.removeItem(at: dir) }
        let logFile = dir.appendingPathComponent("turn.log").path
        let turnLog = TurnLog(environment: ["GEMINI_TASK_ACP_LOG": logFile], directory: dir.path)
        let store = SessionStore(directory: dir, environment: [:])
        let transport = RecordingPermissionTransport()
        let executor = TurnExecutor(
            driver: driver,
            sessions: store,
            transport: transport,
            turnLog: turnLog,
            environmentOverride: [
                "GEMINI_ACP_TEST_MODE": "1",
                "GEMINI_TASK_ACP_PERMISSION_CONVERGENCE_TIMEOUT": "0.05",
                "GEMINI_TASK_ACP_ALLOW_PERMISSION_CONVERGENCE_TIMEOUT": "0.05",
                "GEMINI_TASK_ACP_LOG": logFile,
            ]
        )
        let now = Date().timeIntervalSince1970
        let record = SessionRecord(
            sessionId: "sess-conv-stop",
            chatUUID: "c-conv",
            cwd: "/tmp",
            mountDir: "/tmp",
            model: "Neon",
            title: "",
            createdAt: now,
            updatedAt: now,
            turnCount: 0
        )
        XCTAssertEqual(store.upsert(record), .written)
        _ = executor.runTurn(host: TimeoutDiagnosticsNoopHost(), record: record, text: "hi", control: TurnControl())
        XCTAssertEqual(driver.stopSelectedCalls, 1)
        XCTAssertEqual(driver.stopConversationCalls, 0)
        let content = try String(contentsOfFile: logFile, encoding: .utf8)
        XCTAssertTrue(content.contains("consent_convergence_timeout"), content)
        XCTAssertTrue(content.contains("stopRequested=1 stopResult=1"), content)
    }

    func testFastSettledSkipsStopSelectedOnConvergenceTimeout() {
        var convergence = PostClickConvergence(
            dedupKey: "k",
            clickedAt: 0,
            reasonCode: "requires-user-consent",
            failureDetail: "d",
            noticeText: "n",
            baselineMarkdown: "w",
            allowActionField: nil,
            semantics: ToolConsentActionSemantics.inTaskTool.rawValue,
            fastSettled: true
        )
        XCTAssertEqual(convergence.settleModeToken(at: 10, timeout: 45), "ax-fast")
        convergence.fastSettled = false
        XCTAssertEqual(convergence.settleModeToken(at: 46, timeout: 45), "timeout")
    }

    func testMaterialActivityProgressExtendsWithoutNewReply() {
        let approval = inTaskToolApproval(identity: "material-activity")
        let flow = makeFlow(approval: approval)
        var permissions = PermissionGate()
        _ = permissions.claim(approval)
        var approvalClick = ApprovalClickCoordinator(policy: .instant)
        let now = Date().timeIntervalSince1970
        approvalClick.beginConvergence(PostClickConvergence(
            dedupKey: approval.dedupKey,
            clickedAt: now - 5,
            reasonCode: "requires-user-consent",
            failureDetail: "d",
            noticeText: "n",
            baselineMarkdown: "waiting",
            allowActionField: nil,
            semantics: approval.actionSemantics.rawValue
        ))
        var sample = stuckApprovalSample(approval: approval)
        sample.activityBlockCount = 1
        let step = poll(
            flow: flow,
            approval: approval,
            sample: sample,
            permissions: &permissions,
            approvalClick: &approvalClick,
            convergenceTimeout: 12,
            allowConvergenceTimeout: 45
        )
        guard case .continueLoop(let skip) = step, skip == false else {
            return XCTFail("expected continue on material progress")
        }
        let convergence = approvalClick.convergence
        XCTAssertNotNil(convergence)
        XCTAssertFalse(convergence?.hasObservedNewReply ?? true)
        XCTAssertGreaterThan(convergence?.clickedAt ?? 0, now - 5)
    }

    func testMaterialActivityIgnoresOperationCount() {
        var convergence = PostClickConvergence(
            dedupKey: "k",
            clickedAt: 0,
            reasonCode: "r",
            failureDetail: "d",
            noticeText: "n",
            baselineMarkdown: "w",
            allowActionField: nil,
            semantics: "inTaskTool"
        )
        var sample = TurnObservation(markdown: "w", stopVisible: true, byteSize: 1)
        sample.operationCount = 5
        XCTAssertFalse(convergence.recordMaterialActivityProgress(sample: sample, at: 1))
        sample.activityBlockCount = 1
        XCTAssertTrue(convergence.recordMaterialActivityProgress(sample: sample, at: 2))
    }

    func testHostLevelDenyDoesNotExtendOnMaterialActivity() {
        var convergence = PostClickConvergence(
            dedupKey: "k",
            clickedAt: 0,
            reasonCode: "r",
            failureDetail: "d",
            noticeText: "n",
            baselineMarkdown: "w",
            allowActionField: 8,
            semantics: "connectExternalApp",
            isHostLevelDeny: true
        )
        var sample = TurnObservation(markdown: "w", stopVisible: true, byteSize: 1, activityBlockCount: 3)
        XCTAssertFalse(convergence.recordMaterialActivityProgress(sample: sample, at: 1))
    }

    func testTurnTimeoutSkipsStopOnNoUserRowDiagnostic() throws {
        let driver = NoUserRowTurnTimeoutStopDriver(skipStopDiagnostic: "no-user-row")
        let dir = try makeTempDir("turn-timeout-nur")
        defer { try? FileManager.default.removeItem(at: dir) }
        let logFile = dir.appendingPathComponent("turn.log").path
        let turnLog = TurnLog(environment: ["GEMINI_TASK_ACP_LOG": logFile], directory: dir.path)
        let store = SessionStore(directory: dir, environment: [:])
        let executor = TurnExecutor(
            driver: driver,
            sessions: store,
            transport: RecordingTransport(),
            turnLog: turnLog,
            environmentOverride: [
                "GEMINI_TASK_ACP_TURN_TIMEOUT": "0.08",
                "GEMINI_TASK_ACP_LOG": logFile,
                "GEMINI_TASK_ACP_ERROR_GRACE": "0",
            ]
        )
        let now = Date().timeIntervalSince1970
        let record = SessionRecord(
            sessionId: "sess-nur-stop",
            chatUUID: "c-nur",
            cwd: "/tmp",
            mountDir: "/tmp",
            model: "Neon",
            title: "",
            createdAt: now,
            updatedAt: now,
            turnCount: 0
        )
        XCTAssertEqual(store.upsert(record), .written)
        _ = executor.runTurn(host: TimeoutDiagnosticsNoopHost(), record: record, text: "hi", control: TurnControl())
        XCTAssertEqual(driver.stopSelectedCalls, 0)
    }

    func testTurnTimeoutStillStopsOnAwaitingAssistantRow() throws {
        let driver = NoUserRowTurnTimeoutStopDriver(skipStopDiagnostic: "awaiting-assistant-row")
        let dir = try makeTempDir("turn-timeout-awaiting")
        defer { try? FileManager.default.removeItem(at: dir) }
        let logFile = dir.appendingPathComponent("turn.log").path
        let turnLog = TurnLog(environment: ["GEMINI_TASK_ACP_LOG": logFile], directory: dir.path)
        let store = SessionStore(directory: dir, environment: [:])
        let executor = TurnExecutor(
            driver: driver,
            sessions: store,
            transport: RecordingTransport(),
            turnLog: turnLog,
            environmentOverride: [
                "GEMINI_TASK_ACP_TURN_TIMEOUT": "0.08",
                "GEMINI_TASK_ACP_LOG": logFile,
                "GEMINI_TASK_ACP_ERROR_GRACE": "0",
            ]
        )
        let now = Date().timeIntervalSince1970
        let record = SessionRecord(
            sessionId: "sess-await-stop",
            chatUUID: "c-await",
            cwd: "/tmp",
            mountDir: "/tmp",
            model: "Neon",
            title: "",
            createdAt: now,
            updatedAt: now,
            turnCount: 0
        )
        XCTAssertEqual(store.upsert(record), .written)
        _ = executor.runTurn(host: TimeoutDiagnosticsNoopHost(), record: record, text: "hi", control: TurnControl())
        XCTAssertEqual(driver.stopSelectedCalls, 1)
    }

    func testScreenLockWaitUnlocksWithoutBurningRetryRound() {
        let approval = inTaskToolApproval(identity: "screen-lock-unlock")
        var lockChecks = 0
        var resolveCalls = 0
        let driver = ScreenLockPermissionDriver(approval: approval) {
            resolveCalls += 1
            return resolveCalls == 1 ? .failure("screen-locked") : .success
        }
        let flow = makeFlow(
            driver: driver,
            approval: approval,
            screenLockedCheck: {
                lockChecks += 1
                return lockChecks < 2
            },
            screenLockWaitCap: 0.2,
            screenLockPollInterval: 0.02
        )
        var permissions = PermissionGate()
        var approvalClick = ApprovalClickCoordinator(policy: .instant)
        let outcome = flow.handleApprovalPoll(
            approval: approval,
            sample: stuckApprovalSample(approval: approval),
            sessionId: "s",
            chatUUID: "c",
            turnId: "t",
            obsSeq: 1,
            turnDeadline: nil,
            trace: TurnTrace(logDir: NSTemporaryDirectory(), env: [:]),
            control: TurnControl(),
            permissions: &permissions,
            approvalClick: &approvalClick,
            convergenceTimeout: 12,
            allowConvergenceTimeout: 45,
            fastSettleCalmPeriod: 0,
            finishClientCancel: { .stop("cancelled") },
            finishPermissionCancel: { .stop("cancelled") },
            failPermissionClick: { .failure($0) },
            finishConvergenceTimeout: { _ in .stop("end_turn") }
        )
        guard case .continueLoop(let skip) = outcome, skip else {
            return XCTFail("expected continue after unlock")
        }
        XCTAssertEqual(resolveCalls, 1, "no extra resolve while locked")
        XCTAssertEqual(approvalClick.retry?.completedPollRounds ?? 0, 0)
        XCTAssertEqual(approvalClick.retry?.requiresFreshObservation, true)
        // Drive a second poll with a fresh decrypted assistant observation to verify resumed click executes.
        let outcome2 = flow.handleApprovalPoll(
            approval: approval,
            sample: stuckApprovalSample(approval: approval),
            sessionId: "s",
            chatUUID: "c",
            turnId: "t",
            obsSeq: 2,
            turnDeadline: nil,
            trace: TurnTrace(logDir: NSTemporaryDirectory(), env: [:]),
            control: TurnControl(),
            permissions: &permissions,
            approvalClick: &approvalClick,
            convergenceTimeout: 12,
            allowConvergenceTimeout: 45,
            fastSettleCalmPeriod: 0,
            finishClientCancel: { .stop("cancelled") },
            finishPermissionCancel: { .stop("cancelled") },
            failPermissionClick: { .failure($0) },
            finishConvergenceTimeout: { _ in .stop("end_turn") }
        )
        guard case .continueLoop = outcome2 else {
            return XCTFail("expected continueLoop after resumed click")
        }
        XCTAssertEqual(resolveCalls, 2)
        XCTAssertNotNil(approvalClick.convergence)
    }

    func testScreenLockWaitCancelRoutesClientCancel() {
        let approval = inTaskToolApproval(identity: "screen-lock-cancel")
        let control = TurnControl()
        let driver = ScreenLockPermissionDriver(approval: approval) { .failure("screen-locked") }
        let flow = makeFlow(
            driver: driver,
            approval: approval,
            screenLockedCheck: { true },
            screenLockWaitCap: 5,
            screenLockPollInterval: 5.0
        )
        var permissions = PermissionGate()
        var approvalClick = ApprovalClickCoordinator(policy: .instant)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.02) {
            control.cancel()
        }
        let started = Date()
        let outcome = flow.handleApprovalPoll(
            approval: approval,
            sample: stuckApprovalSample(approval: approval),
            sessionId: "s",
            chatUUID: "c",
            turnId: "t",
            obsSeq: 1,
            turnDeadline: nil,
            trace: TurnTrace(logDir: NSTemporaryDirectory(), env: [:]),
            control: control,
            permissions: &permissions,
            approvalClick: &approvalClick,
            fastSettleCalmPeriod: 0,
            finishClientCancel: { .stop("cancelled") },
            finishPermissionCancel: { .stop("cancelled") },
            failPermissionClick: { .failure($0) }
        )
        let elapsedMs = Date().timeIntervalSince(started) * 1000
        guard case .finish(let step) = outcome, step.stopReason == "cancelled" else {
            return XCTFail("expected client cancel")
        }
        XCTAssertTrue(elapsedMs < 500, "expected semaphore wake well before 5s poll interval, got \(elapsedMs)ms")
    }

    func testScreenLockBudgetExhaustedFailsNonDrift() {
        let approval = inTaskToolApproval(identity: "screen-lock-exhausted")
        var failureReason: String?
        let driver = ScreenLockPermissionDriver(approval: approval) { .failure("screen-locked") }
        let flow = makeFlow(
            driver: driver,
            approval: approval,
            screenLockedCheck: { true },
            screenLockWaitCap: 0.05,
            screenLockPollInterval: 0.02
        )
        var permissions = PermissionGate()
        var approvalClick = ApprovalClickCoordinator(policy: .instant)
        let outcome = flow.handleApprovalPoll(
            approval: approval,
            sample: stuckApprovalSample(approval: approval),
            sessionId: "s",
            chatUUID: "c",
            turnId: "t",
            obsSeq: 1,
            turnDeadline: nil,
            trace: TurnTrace(logDir: NSTemporaryDirectory(), env: [:]),
            control: TurnControl(),
            permissions: &permissions,
            approvalClick: &approvalClick,
            fastSettleCalmPeriod: 0,
            finishClientCancel: { .stop("cancelled") },
            finishPermissionCancel: { .stop("cancelled") },
            onClickFailureReason: { failureReason = $0 },
            failPermissionClick: { message in
                let plausible = GeminiRuntimeDriftHint.isDriftPlausiblePermissionClickReason(failureReason)
                XCTAssertFalse(plausible)
                return .failure(message)
            }
        )
        guard case .finish(let step) = outcome, step.failure != nil else {
            return XCTFail("expected failure when lock budget exhausted")
        }
        XCTAssertEqual(failureReason, "screen-locked")
        XCTAssertTrue(approvalClick.screenLockWaitedSeconds >= 0.05)
    }

    func testScreenLockYieldsToTurnDeadline() {
        let approval = inTaskToolApproval(identity: "screen-lock-deadline")
        let driver = ScreenLockPermissionDriver(approval: approval) { .failure("screen-locked") }
        let flow = makeFlow(
            driver: driver,
            approval: approval,
            screenLockedCheck: { true },
            screenLockWaitCap: 10,
            screenLockPollInterval: 0.02
        )
        var permissions = PermissionGate()
        var approvalClick = ApprovalClickCoordinator(policy: .instant)
        let deadline = Date().addingTimeInterval(0.05)
        let outcome = flow.handleApprovalPoll(
            approval: approval,
            sample: stuckApprovalSample(approval: approval),
            sessionId: "s",
            chatUUID: "c",
            turnId: "t",
            obsSeq: 1,
            turnDeadline: deadline,
            trace: TurnTrace(logDir: NSTemporaryDirectory(), env: [:]),
            control: TurnControl(),
            permissions: &permissions,
            approvalClick: &approvalClick,
            fastSettleCalmPeriod: 0,
            finishClientCancel: { .stop("cancelled") },
            finishPermissionCancel: { .stop("cancelled") },
            failPermissionClick: { .failure($0) }
        )
        guard case .continueLoop(let skip) = outcome, skip else {
            return XCTFail("expected yield to turn deadline")
        }
    }

    func testConvergenceRereadRecoversWhenNewReplyMarkdownAppears() {
        let approval = inTaskToolApproval(identity: "reread-new-markdown")
        var convergenceHits = 0
        let driver = PermissionConvergenceTestDriver(approval: approval)
        driver.observationScript = [
            TurnObservation(
                thoughtText: "",
                markdown: "new reply arrived during probe",
                stopVisible: true,
                byteSize: 30,
                approval: approval,
                blocksFinish: true,
                replyFromDB: true,
                dbCompletion: .streaming
            ),
        ]
        let flow = makeFlow(driver: driver, approval: approval, readOnlyProbe: { _, _ in nil })
        var permissions = PermissionGate()
        _ = permissions.claim(approval)
        var approvalClick = ApprovalClickCoordinator(policy: .instant)
        beginConvergence(approvalClick: &approvalClick, approval: approval, clickedAtOffset: -46)
        let step = poll(
            flow: flow,
            approval: approval,
            sample: stuckApprovalSample(approval: approval),
            permissions: &permissions,
            approvalClick: &approvalClick,
            finishConvergenceTimeout: { _ in
                convergenceHits += 1
                return .stop("end_turn")
            }
        )
        guard case .continueLoop(let skip) = step, skip else {
            return XCTFail("expected continueLoop after new markdown on reread")
        }
        XCTAssertEqual(convergenceHits, 0)
        XCTAssertEqual(approvalClick.convergence?.hasObservedNewReply, true)
        XCTAssertEqual(approvalClick.convergence?.baselineMarkdown, "new reply arrived during probe")
    }

    func testScreenLockTransientWhileUnlockedBurnsRetryEvenAfterPriorWait() {
        let approval = inTaskToolApproval(identity: "screen-lock-flap-unlocked")
        let driver = ScreenLockPermissionDriver(approval: approval) { .failure("screen-locked") }
        let flow = makeFlow(
            driver: driver,
            approval: approval,
            screenLockedCheck: { false },
            screenLockWaitCap: 180,
            screenLockPollInterval: 0.02
        )
        var permissions = PermissionGate()
        _ = permissions.claim(approval)
        var approvalClick = ApprovalClickCoordinator(policy: .instant)
        approvalClick.retry = ApprovalClickRetryTracker(
            dedupKey: approval.dedupKey,
            allow: true,
            completedPollRounds: 1,
            nextAttemptAt: Date().timeIntervalSince1970 - 1,
            allowActionField: approval.allowActionField,
            isHostLevelConsent: approval.isHostLevelConsent,
            semantics: approval.actionSemantics.rawValue,
            expectedApproval: approval
        )
        approvalClick.screenLockWaitedSeconds = 10
        let step = flow.handleApprovalPoll(
            approval: approval,
            sample: stuckApprovalSample(approval: approval),
            sessionId: "s",
            chatUUID: "c",
            turnId: "t",
            obsSeq: 1,
            turnDeadline: nil,
            trace: TurnTrace(logDir: NSTemporaryDirectory(), env: [:]),
            control: TurnControl(),
            permissions: &permissions,
            approvalClick: &approvalClick,
            fastSettleCalmPeriod: 0,
            finishClientCancel: { .stop("cancelled") },
            finishPermissionCancel: { .stop("cancelled") },
            failPermissionClick: { .failure($0) }
        )
        guard case .continueLoop(let skip) = step, !skip else {
            return XCTFail("expected backed-off retry when OS is unlocked after prior wait")
        }
        XCTAssertEqual(approvalClick.retry?.completedPollRounds, 2)
        XCTAssertEqual(approvalClick.screenLockWaitedSeconds, 10)
    }

    func testUnlockRetryRejectsHeldAndTransientThenAllowsFreshA() {
        let approval = inTaskToolApproval(identity: "unlock-reval")
        var resolveCalls = 0
        let driver = ScreenLockPermissionDriver(approval: approval) {
            resolveCalls += 1
            return .success
        }
        let flow = makeFlow(driver: driver, approval: approval, screenLockedCheck: { false })
        var permissions = PermissionGate()
        _ = permissions.claim(approval)
        var approvalClick = ApprovalClickCoordinator(policy: .instant)
        approvalClick.armRetryAfterUnlock(
            approval: approval,
            allow: true,
            now: Date().timeIntervalSince1970,
            revalidationTimeout: 15
        )
        var held = stuckApprovalSample(approval: approval)
        held.origin = .heldAfterAssistant
        let heldStep = poll(flow: flow, approval: approval, sample: held, permissions: &permissions, approvalClick: &approvalClick)
        guard case .continueLoop = heldStep else {
            return XCTFail("expected wait on held snapshot after unlock")
        }
        XCTAssertEqual(resolveCalls, 0)
        var transient = stuckApprovalSample(approval: approval)
        transient.origin = .none
        transient.dbDiagnostic = "transient-error"
        let transientStep = poll(flow: flow, approval: approval, sample: transient, permissions: &permissions, approvalClick: &approvalClick)
        guard case .continueLoop = transientStep else {
            return XCTFail("expected wait on transient snapshot after unlock")
        }
        XCTAssertEqual(resolveCalls, 0)
        let freshStep = poll(flow: flow, approval: approval, sample: stuckApprovalSample(approval: approval), permissions: &permissions, approvalClick: &approvalClick)
        guard case .continueLoop = freshStep else {
            return XCTFail("expected resumed click on fresh assistant observation")
        }
        XCTAssertEqual(resolveCalls, 1)
    }

    func testUnlockRetryRejectsContextMismatch() {
        let approval = inTaskToolApproval(identity: "unlock-ctx")
        var changed = approval
        changed.actionSemantics = .connectExternalApp
        var resolveCalls = 0
        let driver = ScreenLockPermissionDriver(approval: approval) {
            resolveCalls += 1
            return .success
        }
        let flow = makeFlow(driver: driver, approval: approval, screenLockedCheck: { false })
        var permissions = PermissionGate()
        _ = permissions.claim(approval)
        var approvalClick = ApprovalClickCoordinator(policy: .instant)
        approvalClick.armRetryAfterUnlock(
            approval: approval,
            allow: true,
            now: Date().timeIntervalSince1970,
            revalidationTimeout: 15
        )
        let step = poll(flow: flow, approval: changed, sample: stuckApprovalSample(approval: changed), permissions: &permissions, approvalClick: &approvalClick)
        guard case .finish(let outcome) = step, outcome.failure != nil else {
            return XCTFail("expected failure when decision context changed while locked")
        }
        XCTAssertEqual(resolveCalls, 0)
    }

    func testUnlockRetryRejectsTargetChangeWithSameDedupKey() {
        func makeCard(_ path: String) -> ApprovalRequest {
            ApprovalRequest.fromDBActionCard(
                DecodedActionCard(
                    cardID: "",
                    title: "Allow folder access?",
                    body: "Review folder",
                    allowLabel: "Allow",
                    denyLabel: "Reject",
                    actionKindCode: 5,
                    targetPath: path
                ),
                pk: 123,
                toolCalls: []
            )
        }
        let cardA = makeCard("/tmp/A")
        let cardB = makeCard("/tmp/B")
        XCTAssertEqual(cardA.dedupKey, cardB.dedupKey)
        XCTAssertNotEqual(cardA.target, cardB.target)

        var lockChecks = 0
        var resolveCalls = 0
        let driver = ScreenLockPermissionDriver(approval: cardA) {
            resolveCalls += 1
            return resolveCalls == 1 ? .failure("screen-locked") : .success
        }
        let flow = makeFlow(driver: driver, approval: cardA, screenLockedCheck: {
            lockChecks += 1
            return lockChecks < 2
        })
        var permissions = PermissionGate()
        var approvalClick = ApprovalClickCoordinator(policy: .production)
        let firstStep = poll(
            flow: flow,
            approval: cardA,
            sample: stuckApprovalSample(approval: cardA),
            permissions: &permissions,
            approvalClick: &approvalClick
        )
        guard case .continueLoop = firstStep else {
            return XCTFail("expected screen-lock arming on first poll")
        }
        XCTAssertEqual(approvalClick.retry?.requiresFreshObservation, true)

        let secondStep = poll(
            flow: flow,
            approval: cardB,
            sample: stuckApprovalSample(approval: cardB),
            permissions: &permissions,
            approvalClick: &approvalClick
        )
        guard case .finish(let outcome) = secondStep, outcome.failure != nil else {
            return XCTFail("expected failure when approval target changed while screen was locked")
        }
        XCTAssertEqual(resolveCalls, 1, "driver must not be called again with changed target /tmp/B")
    }

    func testNormalRetryRejectsTargetChangeWithSameDedupKey() {
        func makeCard(_ path: String) -> ApprovalRequest {
            ApprovalRequest.fromDBActionCard(
                DecodedActionCard(
                    cardID: "",
                    title: "Allow folder access?",
                    body: "Review folder",
                    allowLabel: "Allow",
                    denyLabel: "Reject",
                    actionKindCode: 5,
                    targetPath: path
                ),
                pk: 456,
                toolCalls: []
            )
        }
        let cardA = makeCard("/tmp/A")
        let cardB = makeCard("/tmp/B")
        var resolveCalls = 0
        let driver = ScreenLockPermissionDriver(approval: cardA) {
            resolveCalls += 1
            return .failure("card-not-found")
        }
        let flow = makeFlow(driver: driver, approval: cardA, screenLockedCheck: { false })
        var permissions = PermissionGate()
        var approvalClick = ApprovalClickCoordinator(policy: .instant)
        let firstStep = poll(
            flow: flow,
            approval: cardA,
            sample: stuckApprovalSample(approval: cardA),
            permissions: &permissions,
            approvalClick: &approvalClick
        )
        guard case .continueLoop = firstStep else {
            return XCTFail("expected retry scheduled on first transient failure")
        }
        let secondStep = poll(
            flow: flow,
            approval: cardB,
            sample: stuckApprovalSample(approval: cardB),
            permissions: &permissions,
            approvalClick: &approvalClick
        )
        guard case .finish(let outcome) = secondStep, outcome.failure != nil else {
            return XCTFail("expected failure when approval target changed before retry")
        }
        XCTAssertEqual(resolveCalls, 1, "driver must not retry allow=true on changed target /tmp/B")
    }

    func testReleaseSessionClearsSendPressedAtByChat() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("release-send-ts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SessionStore(directory: dir, environment: [:])
        let live = LiveGeminiAXDriver(sessions: store)
        let now = Date().timeIntervalSince1970
        for index in 0..<16 {
            let id = "chat-\(index)"
            live.armedSendPressedAt = now + Double(index)
            live.commitBaseline(chatUUID: id)
            live.releaseSession(chatUUID: id)
        }
        XCTAssertEqual(live.baselines.count, 0)
        XCTAssertEqual(live.sendPressedAtByChat.count, 0)
    }

    func testToolCardMatchingRejectsConcreteTargetConflicts() {
        func makeFolderCard(_ path: String, cardID: String = "") -> ApprovalRequest {
            ApprovalRequest.fromDBActionCard(
                DecodedActionCard(
                    cardID: cardID,
                    title: "Allow folder access?",
                    body: "Review folder",
                    allowLabel: "Allow",
                    denyLabel: "Reject",
                    actionKindCode: 5,
                    targetPath: path
                ),
                pk: 123,
                toolCalls: []
            )
        }
        let expectedA = makeFolderCard("/tmp/A")
        let observedB = ToolConfirmation.parseApproval("Allow access to /tmp/B")!
        XCTAssertFalse(ToolCardMatching.requestMatchesExpected(observedB, expected: expectedA))

        let observedDifferentParentSameBase = ToolConfirmation.parseApproval("Allow access to /other/A")!
        XCTAssertFalse(ToolCardMatching.requestMatchesExpected(observedDifferentParentSameBase, expected: expectedA))

        let observedBareMismatch = ApprovalRequest(
            kind: "folder",
            title: "Allow access to B",
            target: "B",
            identity: "folder:B"
        )
        XCTAssertFalse(ToolCardMatching.requestMatchesExpected(observedBareMismatch, expected: expectedA))

        let observedBareMatch = ApprovalRequest(
            kind: "folder",
            title: "Allow access to A",
            target: "A",
            identity: "folder:A"
        )
        // P0-2: bare basename without parent path must not auto-match an absolute folder target.
        XCTAssertFalse(ToolCardMatching.requestMatchesExpected(observedBareMatch, expected: expectedA))

        let observedTrailingSlash = ToolConfirmation.parseApproval("Allow access to /tmp/A/")!
        XCTAssertTrue(ToolCardMatching.requestMatchesExpected(observedTrailingSlash, expected: expectedA))

        let observedPlaceholder = ApprovalRequest(
            kind: "folder",
            title: "Allow access to folder",
            target: "folders",
            identity: "folder:folders"
        )
        XCTAssertFalse(ToolCardMatching.requestMatchesExpected(observedPlaceholder, expected: expectedA))
        // P0-2: placeholder folder/command targets must never match via kind/title/prompt fallbacks.
        XCTAssertFalse(ToolCardMatching.requestMatchesExpected(observedPlaceholder, expected: observedPlaceholder))
        XCTAssertFalse(ToolCardMatching.folderSecondarySheetMatches(sheetText: "Allow access to /tmp/A?", expected: observedPlaceholder))
        let literalCommandPlaceholder = ApprovalRequest(kind: "command", title: "Run Command", target: "command", identity: "cmd:placeholder")
        let emptyCommandTarget = ApprovalRequest(kind: "command", title: "Run Command", target: "", identity: "cmd:empty")
        let concretePwd = ApprovalRequest(kind: "command", title: "Run Command", target: "pwd", identity: "cmd:pwd")
        XCTAssertFalse(ToolCardMatching.requestMatchesExpected(concretePwd, expected: literalCommandPlaceholder))
        XCTAssertFalse(ToolCardMatching.requestMatchesExpected(concretePwd, expected: emptyCommandTarget))
        XCTAssertFalse(ToolCardMatching.requestMatchesExpected(literalCommandPlaceholder, expected: literalCommandPlaceholder))

        // Same dedupKey and same title with different concrete targets must fail closed.
        let cardBSameKey = makeFolderCard("/tmp/B")
        XCTAssertEqual(expectedA.dedupKey, cardBSameKey.dedupKey)
        XCTAssertFalse(ToolCardMatching.requestMatchesExpected(cardBSameKey, expected: expectedA))

        // Commands with concrete target conflicts (including substring extensions) must fail closed.
        let expectedCmd = ToolConfirmation.parseApproval("Run echo alpha?")!
        let observedCmdBeta = ToolConfirmation.parseApproval("Run echo beta?")!
        let observedCmdInjected = ToolConfirmation.parseApproval("Run echo alpha && rm -rf /?")!
        let observedCmdBackticks = ApprovalRequest(
            kind: "execute",
            title: "Run echo alpha?",
            target: "`echo alpha`",
            identity: "execute:echo alpha"
        )
        XCTAssertFalse(ToolCardMatching.requestMatchesExpected(observedCmdBeta, expected: expectedCmd))
        XCTAssertFalse(ToolCardMatching.requestMatchesExpected(observedCmdInjected, expected: expectedCmd))
        XCTAssertTrue(ToolCardMatching.requestMatchesExpected(observedCmdBackticks, expected: expectedCmd))

        // Cross-kind collision with identical target text must fail closed.
        let executeWithFolderPath = ApprovalRequest(
            kind: "execute",
            title: "Run /tmp/A?",
            target: "/tmp/A",
            identity: "execute:/tmp/A"
        )
        XCTAssertFalse(ToolCardMatching.requestMatchesExpected(executeWithFolderPath, expected: expectedA))

        XCTAssertFalse(ToolCardMatching.folderSecondarySheetMatches(
            sheetText: "Run /tmp/A?",
            expected: expectedA
        ))
        XCTAssertFalse(ToolCardMatching.folderSecondarySheetMatches(
            sheetText: "/tmp/A",
            expected: expectedA
        ))
        let bareLeafExpected = ApprovalRequest(
            kind: "folder",
            title: "Allow access to A",
            target: "/tmp/A",
            identity: "folder:/tmp/A"
        )
        XCTAssertFalse(ToolCardMatching.folderSecondarySheetMatches(
            sheetText: "Allow access to A?",
            expected: bareLeafExpected
        ))
        let bareFolderA = ApprovalRequest(
            kind: "folder",
            title: "Allow access to A",
            target: "A",
            identity: "folder:A"
        )
        XCTAssertFalse(ToolCardMatching.requestMatchesExpected(bareFolderA, expected: bareFolderA))
        XCTAssertFalse(ToolCardMatching.folderSecondarySheetMatches(
            sheetText: "Allow access to A?",
            expected: bareFolderA
        ))
    }

    func testFolderAndMultilineCommandParsingAndMatching() {
        func makeFolderCard(_ path: String) -> ApprovalRequest {
            ApprovalRequest.fromDBActionCard(
                DecodedActionCard(
                    cardID: "",
                    title: "Allow folder access?",
                    body: "Review folder",
                    allowLabel: "Allow",
                    denyLabel: "Reject",
                    actionKindCode: 5,
                    targetPath: path
                ),
                pk: 123,
                toolCalls: []
            )
        }
        let folderA = makeFolderCard("/tmp/A")
        let folderAB = makeFolderCard("/tmp/A B")

        let parsedSame = ToolConfirmation.parseApproval("Allow access to /tmp/A?")!
        XCTAssertEqual(parsedSame.target, "/tmp/A")
        XCTAssertTrue(ToolCardMatching.requestMatchesExpected(parsedSame, expected: folderA))

        let parsedSpace = ToolConfirmation.parseApproval("Allow access to /tmp/A B?")!
        XCTAssertEqual(parsedSpace.target, "/tmp/A B")
        XCTAssertTrue(ToolCardMatching.requestMatchesExpected(parsedSpace, expected: folderAB))
        XCTAssertFalse(ToolCardMatching.requestMatchesExpected(parsedSpace, expected: folderA))

        let parsedComma = ToolConfirmation.parseApproval("Connect folders\n/tmp/A,docs")!
        XCTAssertEqual(parsedComma.target, "/tmp/A,docs")
        XCTAssertFalse(ToolCardMatching.requestMatchesExpected(parsedComma, expected: folderA))

        let parsedBullet = ToolConfirmation.parseApproval("Allow access to the following folder(s):\n• /tmp/A B")!
        XCTAssertEqual(parsedBullet.target, "/tmp/A B")
        XCTAssertTrue(ToolCardMatching.requestMatchesExpected(parsedBullet, expected: folderAB))
        XCTAssertFalse(ToolCardMatching.requestMatchesExpected(parsedBullet, expected: folderA))

        let parsedZhSame = ToolConfirmation.parseApproval("要授予对“/tmp/A”的访问权限吗？")!
        XCTAssertEqual(parsedZhSame.target, "/tmp/A")
        XCTAssertTrue(ToolCardMatching.requestMatchesExpected(parsedZhSame, expected: folderA))

        let parsedZhOther = ToolConfirmation.parseApproval("要授予对“/tmp/B”的访问权限吗？")!
        XCTAssertEqual(parsedZhOther.target, "/tmp/B")
        XCTAssertFalse(ToolCardMatching.requestMatchesExpected(parsedZhOther, expected: folderA))

        let parsedInternalQ = ToolConfirmation.parseApproval("Allow access to /tmp/A?B?")!
        XCTAssertEqual(parsedInternalQ.target, "/tmp/A?B")
        XCTAssertFalse(ToolCardMatching.requestMatchesExpected(parsedInternalQ, expected: folderA))
        XCTAssertTrue(ToolCardMatching.requestMatchesExpected(parsedInternalQ, expected: makeFolderCard("/tmp/A?B")))

        let parsedDotLine = ToolConfirmation.parseApproval("Connect folders\n/tmp/A.")!
        XCTAssertEqual(parsedDotLine.target, "/tmp/A.")
        XCTAssertFalse(ToolCardMatching.requestMatchesExpected(parsedDotLine, expected: folderA))
        XCTAssertTrue(ToolCardMatching.requestMatchesExpected(parsedDotLine, expected: makeFolderCard("/tmp/A.")))

        let parsedDotEn = ToolConfirmation.parseApproval("Allow access to /tmp/A.?")!
        XCTAssertEqual(parsedDotEn.target, "/tmp/A.")
        XCTAssertFalse(ToolCardMatching.requestMatchesExpected(parsedDotEn, expected: folderA))

        let parsedContainsFolder = ToolConfirmation.parseApproval("Allow access to TestFolder?")!
        XCTAssertEqual(parsedContainsFolder.target, "TestFolder")
        // P0-2: bare folder name without parent directory must not match absolute path.
        XCTAssertFalse(ToolCardMatching.requestMatchesExpected(parsedContainsFolder, expected: makeFolderCard("/tmp/TestFolder")))

        let expectedCmd = ApprovalRequest.fromDBActionCard(
            DecodedActionCard(title: "Run Command", detailLabel: "Command", detailText: "echo alpha", actionKindCode: 2),
            pk: 1,
            toolCalls: []
        )
        let cmdEnSame = ToolConfirmation.parseApproval("Run Command\nCommand\necho alpha")!
        let cmdEnBody = ToolConfirmation.parseApproval("Run Command\nAllow the following command\nCommand\necho alpha")!
        let cmdEnOther = ToolConfirmation.parseApproval("Run Command\nCommand\necho beta")!
        let cmdZhBody = ToolConfirmation.parseApproval("运行命令\n允许运行以下命令\n此命令可能会修改文件\n命令\necho alpha")!
        let cmdZhOther = ToolConfirmation.parseApproval("运行命令\n命令\necho beta")!
        let cmdMultiline = ToolConfirmation.parseApproval("Run Command\nCommand\necho alpha\necho beta")!
        let cmdEmpty = ToolConfirmation.parseApproval("Run Command")!
        XCTAssertEqual(cmdEnSame.target, "echo alpha")
        XCTAssertEqual(cmdEnBody.target, "echo alpha")
        XCTAssertEqual(cmdEnOther.target, "echo beta")
        XCTAssertEqual(cmdZhBody.target, "echo alpha")
        XCTAssertEqual(cmdZhOther.target, "echo beta")
        XCTAssertEqual(cmdEmpty.target, "command")
        XCTAssertTrue(ToolCardMatching.requestMatchesExpected(cmdEnSame, expected: expectedCmd))
        XCTAssertTrue(ToolCardMatching.requestMatchesExpected(cmdEnBody, expected: expectedCmd))
        XCTAssertTrue(ToolCardMatching.requestMatchesExpected(cmdZhBody, expected: expectedCmd))
        XCTAssertFalse(ToolCardMatching.requestMatchesExpected(cmdEnOther, expected: expectedCmd))
        XCTAssertFalse(ToolCardMatching.requestMatchesExpected(cmdZhOther, expected: expectedCmd))
        XCTAssertFalse(ToolCardMatching.requestMatchesExpected(cmdMultiline, expected: expectedCmd))
        XCTAssertFalse(ToolCardMatching.requestMatchesExpected(cmdEmpty, expected: expectedCmd))
    }

    func testLongCommandIndentationAndPunctuatedPaths() {
        func checkCommand(_ db: String, _ ax: String, _ wanted: Bool) {
            let expected = ApprovalRequest.fromDBActionCard(
                DecodedActionCard(title: "Run Command", detailLabel: "Command", detailText: db, actionKindCode: 2),
                pk: 1,
                toolCalls: []
            )
            let parsed = ToolConfirmation.parseApproval("Run Command\nCommand\n" + ax)!
            XCTAssertEqual(ToolCardMatching.requestMatchesExpected(parsed, expected: expected), wanted)
        }
        for length in [420, 421, 610] {
            let cmd = "echo " + String(repeating: "a", count: length - 25)
            checkCommand(cmd, cmd, true)
        }
        let python = "python3 - <<'PY'\nif True:\n    print(42)\nPY"
        checkCommand(python, python, true)
        checkCommand("cat <<'EOF'\nhello\nEOF", "cat <<'EOF'\n  hello\nEOF", false)
        checkCommand("echo alpha", "cat <<'EOF'\nRun echo alpha?\nEOF", false)
        checkCommand("echo alpha", "echo alpha\necho beta", false)

        func checkFolder(_ path: String, _ ax: String, _ wanted: Bool) {
            let expected = ApprovalRequest.fromDBActionCard(
                DecodedActionCard(title: "Connect folders", actionKindCode: 5, targetPath: path),
                pk: 1,
                toolCalls: []
            )
            let parsed = ToolConfirmation.parseApproval(ax)!
            XCTAssertEqual(ToolCardMatching.requestMatchesExpected(parsed, expected: expected), wanted)
        }
        checkFolder("/tmp/A", "Allow access to /tmp/A? B?", false)
        checkFolder("/tmp/A? B", "Allow access to /tmp/A? B?", true)
        checkFolder("/tmp/A", "允许访问 /tmp/A?B？", false)
        checkFolder("/tmp/A?B", "要授予对“/tmp/A?B”的访问权限吗？", true)
    }

    func testIntraRoundRetryReReadsDBAndAbortsOnChangedTarget() {
        func makeCard(_ path: String) -> ApprovalRequest {
            ApprovalRequest.fromDBActionCard(
                DecodedActionCard(
                    cardID: "",
                    title: "Allow folder access?",
                    body: "Review folder",
                    allowLabel: "Allow",
                    denyLabel: "Reject",
                    actionKindCode: 5,
                    targetPath: path
                ),
                pk: 789,
                toolCalls: []
            )
        }
        let cardA = makeCard("/tmp/A")
        let cardB = makeCard("/tmp/B")
        XCTAssertEqual(cardA.dedupKey, cardB.dedupKey)

        let policy = ApprovalClickRetryPolicy(
            maxPollRounds: 4,
            pollBackoff: 0,
            intraRoundAttempts: 3,
            intraRoundDelay: 0
        )

        // 1. Target mutates in DB before attempt 0 (while waiting for user) -> immediate abort with 0 clicks.
        var firstResolveCalls = 0
        var firstObsCalls = 0
        let firstDriver = ScreenLockPermissionDriver(approval: cardA) {
            firstResolveCalls += 1
            return .success
        }
        firstDriver.observationScript = {
            firstObsCalls += 1
            return self.stuckApprovalSample(approval: cardB)
        }
        let firstFlow = makeFlow(driver: firstDriver, approval: cardA, screenLockedCheck: { false })
        var firstPermissions = PermissionGate()
        var firstClick = ApprovalClickCoordinator(policy: policy)
        let firstStep = poll(
            flow: firstFlow,
            approval: cardA,
            sample: stuckApprovalSample(approval: cardA),
            permissions: &firstPermissions,
            approvalClick: &firstClick
        )
        guard case .finish(let firstOutcome) = firstStep, firstOutcome.failure != nil else {
            return XCTFail("expected non-retryable failure when DB target changed before first click")
        }
        XCTAssertEqual(firstObsCalls, 1, "DB must be re-read before first click")
        XCTAssertEqual(firstResolveCalls, 0, "driver must not click when DB target already changed")

        // 2. Target mutates in DB between attempt 0 and attempt 1 -> immediate non-retryable abort.
        var resolveCalls = 0
        var obsCalls = 0
        let driver = ScreenLockPermissionDriver(approval: cardA) {
            resolveCalls += 1
            return .failure("card-not-found")
        }
        driver.observationScript = {
            obsCalls += 1
            return self.stuckApprovalSample(approval: obsCalls == 1 ? cardA : cardB)
        }
        let flow = makeFlow(driver: driver, approval: cardA, screenLockedCheck: { false })
        var permissions = PermissionGate()
        var approvalClick = ApprovalClickCoordinator(policy: policy)
        let step = poll(
            flow: flow,
            approval: cardA,
            sample: stuckApprovalSample(approval: cardA),
            permissions: &permissions,
            approvalClick: &approvalClick
        )
        guard case .finish(let outcome) = step, outcome.failure != nil else {
            return XCTFail("expected non-retryable failure when DB target changed during intra-round retry")
        }
        XCTAssertEqual(obsCalls, 2, "DB must be re-read before attempt 0 and attempt 1")
        XCTAssertEqual(resolveCalls, 1, "driver must not retry once DB target changed")

        // 3. Approval clears in DB before attempt 0 -> stops without clicking.
        var clearResolveCalls = 0
        var clearObsCalls = 0
        let clearDriver = ScreenLockPermissionDriver(approval: cardA) {
            clearResolveCalls += 1
            return .failure("card-not-found")
        }
        clearDriver.observationScript = {
            clearObsCalls += 1
            var cleared = self.stuckApprovalSample(approval: cardA)
            cleared.approval = nil
            return cleared
        }
        let clearFlow = makeFlow(driver: clearDriver, approval: cardA, screenLockedCheck: { false })
        var clearPermissions = PermissionGate()
        var clearClick = ApprovalClickCoordinator(policy: policy)
        let clearStep = poll(
            flow: clearFlow,
            approval: cardA,
            sample: stuckApprovalSample(approval: cardA),
            permissions: &clearPermissions,
            approvalClick: &clearClick
        )
        guard case .continueLoop = clearStep else {
            return XCTFail("expected loop to defer to outer poll when DB card disappeared")
        }
        XCTAssertEqual(clearObsCalls, 1)
        XCTAssertEqual(clearResolveCalls, 0)

        // 4. Held .noNewRow snapshot (stale cached approval) must not authorize clicking.
        var heldResolveCalls = 0
        var heldObsCalls = 0
        let heldDriver = ScreenLockPermissionDriver(approval: cardA) {
            heldResolveCalls += 1
            return .success
        }
        heldDriver.observationScript = {
            heldObsCalls += 1
            var held = self.stuckApprovalSample(approval: cardA)
            held.origin = .heldAfterAssistant
            return held
        }
        let heldFlow = makeFlow(driver: heldDriver, approval: cardA, screenLockedCheck: { false })
        var heldPermissions = PermissionGate()
        var heldClick = ApprovalClickCoordinator(policy: policy)
        let heldStep = poll(
            flow: heldFlow,
            approval: cardA,
            sample: stuckApprovalSample(approval: cardA),
            permissions: &heldPermissions,
            approvalClick: &heldClick
        )
        guard case .continueLoop = heldStep else {
            return XCTFail("expected held cached observation to refuse clicking")
        }
        XCTAssertEqual(heldObsCalls, 1)
        XCTAssertEqual(heldResolveCalls, 0)
    }

    func testScreenLockTransientFourRoundsExhausts() {
        let approval = inTaskToolApproval(identity: "screen-lock-4-rounds")
        var resolveCalls = 0
        let driver = ScreenLockPermissionDriver(approval: approval) {
            resolveCalls += 1
            return .failure("screen-locked")
        }
        let flow = makeFlow(driver: driver, approval: approval, screenLockedCheck: { false })
        var permissions = PermissionGate()
        var approvalClick = ApprovalClickCoordinator(policy: .instant)
        for round in 1...3 {
            let step = poll(flow: flow, approval: approval, sample: stuckApprovalSample(approval: approval), permissions: &permissions, approvalClick: &approvalClick)
            guard case .continueLoop = step else {
                return XCTFail("expected continue on round \(round)")
            }
            XCTAssertEqual(approvalClick.retry?.completedPollRounds, round)
        }
        let finalStep = poll(flow: flow, approval: approval, sample: stuckApprovalSample(approval: approval), permissions: &permissions, approvalClick: &approvalClick)
        guard case .finish(let outcome) = finalStep, outcome.failure != nil else {
            return XCTFail("expected exhaustion on round 4")
        }
        XCTAssertEqual(resolveCalls, 4)
    }

    func testConvergenceRereadRecoversOnMaterialActivityGrowth() {
        let approval = inTaskToolApproval(identity: "reread-activity")
        var convergenceHits = 0
        let driver = PermissionConvergenceTestDriver(approval: approval)
        var progressed = stuckApprovalSample(approval: approval)
        progressed.activityBlockCount = 1
        driver.observationScript = [progressed]
        let flow = makeFlow(driver: driver, approval: approval, readOnlyProbe: { _, _ in nil })
        var permissions = PermissionGate()
        _ = permissions.claim(approval)
        var approvalClick = ApprovalClickCoordinator(policy: .instant)
        beginConvergence(approvalClick: &approvalClick, approval: approval, clickedAtOffset: -46)
        let step = poll(
            flow: flow,
            approval: approval,
            sample: stuckApprovalSample(approval: approval),
            permissions: &permissions,
            approvalClick: &approvalClick,
            finishConvergenceTimeout: { _ in
                convergenceHits += 1
                return .stop("end_turn")
            }
        )
        guard case .continueLoop(let skip) = step, skip else {
            return XCTFail("expected recovery on reread material activity growth")
        }
        XCTAssertEqual(convergenceHits, 0)
        XCTAssertEqual(approvalClick.convergence?.lastActivityBlockCount, 1)
        XCTAssertEqual(approvalClick.convergence?.hasObservedNewReply, false)
    }

    func testNewTextUpdatesActivityHighWater() {
        let approval = inTaskToolApproval(identity: "text-high-water")
        let flow = makeFlow(approval: approval)
        var permissions = PermissionGate()
        _ = permissions.claim(approval)
        var approvalClick = ApprovalClickCoordinator(policy: .instant)
        beginConvergence(approvalClick: &approvalClick, approval: approval, clickedAtOffset: -5)
        var sample = stuckApprovalSample(approval: approval)
        sample.markdown = "new streaming text"
        sample.activityBlockCount = 3
        sample.remyToolCalls = [DecodedToolCall(toolCallId: "t1", name: "read", summary: "r")]
        let step = poll(flow: flow, approval: approval, sample: sample, permissions: &permissions, approvalClick: &approvalClick)
        guard case .continueLoop = step else {
            return XCTFail("expected continue on new reply text")
        }
        XCTAssertEqual(approvalClick.convergence?.lastActivityBlockCount, 3)
        XCTAssertEqual(approvalClick.convergence?.lastToolCallCount, 1)
        // Repeating the same counts must not count as material progress.
        XCTAssertFalse(approvalClick.convergence?.recordMaterialActivityProgress(sample: sample, at: Date().timeIntervalSince1970 + 1) ?? true)
    }

    func testTurnTimeoutKeepsNoUserRowSafeguardAcrossTransientRead() throws {
        let driver = NoUserRowTransientTurnTimeoutDriver()
        let dir = try makeTempDir("turn-timeout-nur-transient")
        defer { try? FileManager.default.removeItem(at: dir) }
        let logFile = dir.appendingPathComponent("turn.log").path
        let turnLog = TurnLog(environment: ["GEMINI_TASK_ACP_LOG": logFile], directory: dir.path)
        let store = SessionStore(directory: dir, environment: [:])
        let executor = TurnExecutor(
            driver: driver,
            sessions: store,
            transport: RecordingTransport(),
            turnLog: turnLog,
            environmentOverride: [
                "GEMINI_TASK_ACP_TURN_TIMEOUT": "0.08",
                "GEMINI_TASK_ACP_LOG": logFile,
                "GEMINI_TASK_ACP_ERROR_GRACE": "0",
            ]
        )
        let now = Date().timeIntervalSince1970
        let record = SessionRecord(
            sessionId: "sess-nur-transient",
            chatUUID: "c-nur-t",
            cwd: "/tmp",
            mountDir: "/tmp",
            model: "Neon",
            title: "",
            createdAt: now,
            updatedAt: now,
            turnCount: 0
        )
        XCTAssertEqual(store.upsert(record), .written)
        _ = executor.runTurn(host: TimeoutDiagnosticsNoopHost(), record: record, text: "hi", control: TurnControl())
        XCTAssertEqual(driver.stopSelectedCalls, 0)
    }

    func testComposerWriteCoordinatorTracksWindowAndComposerFound() {
        let noWin = ComposerWriteCoordinator.writeWithRetry(
            maxAttempts: 2,
            backoffSeconds: [],
            sleep: { _ in },
            invalidateCache: {},
            attemptWrite: { _ in
                ComposerWriteCoordinator.AttemptOutcome(succeeded: false, axErrorRaw: 1, windowFound: false, composerFound: false)
            }
        )
        XCTAssertFalse(noWin.lastWindowFound)
        XCTAssertFalse(noWin.lastComposerFound)

        let noComposer = ComposerWriteCoordinator.writeWithRetry(
            maxAttempts: 2,
            backoffSeconds: [],
            sleep: { _ in },
            invalidateCache: {},
            attemptWrite: { _ in
                ComposerWriteCoordinator.AttemptOutcome(succeeded: false, axErrorRaw: 1, windowFound: true, composerFound: false)
            }
        )
        XCTAssertTrue(noComposer.lastWindowFound)
        XCTAssertFalse(noComposer.lastComposerFound)
    }

    func testSendButtonPressCoordinatorRecordsFirstPressTimestampOnly() {
        var beforeCount = 0
        var pressCount = 0
        let outcome = SendButtonPressCoordinator.pressOnce(
            initial: "b1",
            refresh: { "b2" },
            validate: {},
            onBeforeFirstPress: { beforeCount += 1 },
            press: { button in
                pressCount += 1
                XCTAssertEqual(button, "b2")
                return 0
            }
        )
        XCTAssertEqual(outcome, .pressedOnce)
        XCTAssertEqual(pressCount, 1)
        XCTAssertEqual(beforeCount, 1)
    }

    func testLiveSnapshotFailureMapsToDbSnapshotFailedStage() throws {
        let dir = try makeTempDir("empty-sqlite")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbFile = dir.appendingPathComponent("empty.store")
        XCTAssertTrue(FileManager.default.createFile(atPath: dbFile.path, contents: Data()))
        let store = PersistentChatStore(pathProvider: { dbFile.path })
        let driver = LiveGeminiAXDriver(chatStore: store, sessions: SessionStore(directory: dir, environment: [:]))
        do {
            _ = try driver.snapshotStoreBeforeNewChat()
            XCTFail("expected snapshotStoreBeforeNewChat to throw DriverError")
        } catch let err as DriverError {
            XCTAssertEqual(err.stage, .dbSnapshotFailed)
        } catch {
            XCTFail("expected DriverError with dbSnapshotFailed stage, got \(type(of: error))")
        }
    }

    func testSubmitTimeoutSnapshotLogFieldsFormatting() {
        let snapshot = SubmitTimeoutSnapshot(
            phase: .writeSendMaybeSent,
            confirm: .unknown,
            elapsedMs: 42,
            sheets: nil,
            auxWindows: 1,
            popovers: 0,
            signIn: false,
            taskMode: true,
            stopAX: nil,
            sendEnabled: true,
            composerState: .empty,
            composerEnabled: false,
            sidebarState: .none,
            dbChatDelta: 2,
            dbUserDelta: nil,
            probeMs: 7,
            truncated: true,
            axErr: -25200
        )
        let line = snapshot.logFields()
        XCTAssertTrue(line.contains("phase=writeSendMaybeSent"))
        XCTAssertTrue(line.contains("sheets=-"))
        XCTAssertTrue(line.contains("signIn=0"))
        XCTAssertTrue(line.contains("taskMode=1"))
        XCTAssertTrue(line.contains("dbUserDelta=-"))
        XCTAssertTrue(line.contains("truncated=1"))
        XCTAssertFalse(line.contains("stop="))
        let failedPhase = SubmitTimeoutSnapshot(
            phase: .captureChatUUIDFailedTurn,
            confirm: .stopAX,
            elapsedMs: 1,
            sheets: nil,
            auxWindows: nil,
            popovers: nil,
            signIn: nil,
            taskMode: nil,
            stopAX: false,
            sendEnabled: nil,
            composerState: .unknown,
            composerEnabled: nil,
            sidebarState: .none,
            dbChatDelta: 0,
            dbUserDelta: 0,
            probeMs: 1,
            truncated: false,
            axErr: 0,
            failedCard: true,
            retryClicked: true
        )
        let failedLine = failedPhase.logFields()
        XCTAssertTrue(failedLine.contains("phase=captureChatUUIDFailedTurn"))
        XCTAssertTrue(failedLine.contains("failedCard=1"))
        XCTAssertTrue(failedLine.contains("retryClicked=1"))
        XCTAssertFalse(failedLine.contains("failedCard=0"))
    }

    func testSubmitTimeoutSignInGuardRequiresZeroDeltas() {
        XCTAssertTrue(SubmitTimeoutSignInGuard.shouldFailSignedOut(signInVisible: true, dbChatDelta: 0, dbUserDelta: 0))
        XCTAssertFalse(SubmitTimeoutSignInGuard.shouldFailSignedOut(signInVisible: true, dbChatDelta: 1, dbUserDelta: 0))
        XCTAssertFalse(SubmitTimeoutSignInGuard.shouldFailSignedOut(signInVisible: true, dbChatDelta: 0, dbUserDelta: 2))
        XCTAssertFalse(SubmitTimeoutSignInGuard.shouldFailSignedOut(signInVisible: true, dbChatDelta: nil, dbUserDelta: 0))
        XCTAssertFalse(SubmitTimeoutSignInGuard.shouldFailSignedOut(signInVisible: false, dbChatDelta: 0, dbUserDelta: 0))
    }

    func testTurnLogIsPrioritySubmitTimeoutSnapshot() {
        XCTAssertTrue(TurnLog.isPriority("layer=ax event=submit_timeout_snapshot phase=writeSendMaybeSent"))
        XCTAssertFalse(TurnLog.isPriority("layer=ax event=other_snapshot"))
    }

    func testLastSubmitTimeoutSnapshotClearedOnSubmitEntry() throws {
        let dir = try makeTempDir("submit-snapshot-clear")
        defer { try? FileManager.default.removeItem(at: dir) }

        final class ZeroCallKeystore: KeyProviding {
            var keyCalls = 0
            var statusCalls = 0
            var probeCalls = 0
            var loadNonInteractiveCalls = 0

            func key(keyID: UInt32, version: UInt32, allowReload: Bool) throws -> SymmetricKey {
                _ = (keyID, version, allowReload)
                keyCalls += 1
                throw KeystoreError.disabled
            }

            func status() -> KeystoreStatus {
                statusCalls += 1
                return KeystoreStatus(state: "unloaded", loadedVersions: [], failureReason: nil)
            }

            func probeLoad(allowInteraction: Bool) -> Result<[UInt32], KeystoreError> {
                _ = allowInteraction
                probeCalls += 1
                return .failure(.disabled)
            }

            func loadNonInteractiveIfNeeded() -> Result<[UInt32], KeystoreError> {
                loadNonInteractiveCalls += 1
                return .failure(.disabled)
            }

            func setInteractionHandler(_ handler: ((KeychainInteractionPhase) -> Void)?) {}
        }

        var dbPathCalls = 0
        var performCalls = 0
        let keystore = ZeroCallKeystore()
        let store = PersistentChatStore(pathProvider: {
            dbPathCalls += 1
            return dir.appendingPathComponent("missing.store").path
        })
        let lock = AXProcessLock(directory: dir)
        let pickerCache = ModelPickerCache(directory: dir)
        let driver = LiveGeminiAXDriver(
            keystore: keystore,
            chatStore: store,
            sessions: SessionStore(directory: dir, environment: [:]),
            axProcessLock: lock,
            pickerCache: pickerCache
        )

        let staleSnapshot = SubmitTimeoutSnapshot(
            phase: .captureChatUUIDTimeout,
            confirm: .stopAX,
            elapsedMs: 1,
            sheets: nil,
            auxWindows: nil,
            popovers: nil,
            signIn: nil,
            taskMode: nil,
            stopAX: nil,
            sendEnabled: nil,
            composerState: .unknown,
            composerEnabled: nil,
            sidebarState: .skipped,
            dbChatDelta: nil,
            dbUserDelta: nil,
            probeMs: 0,
            truncated: false,
            axErr: 0
        )

        func seedStaleSubmitState() {
            driver.lastSubmitTimeoutSnapshotValue = staleSnapshot
            driver.lastSubmitDiagnosticsValue = SubmitDiagnostics(confirm: .stopAX, binding: .existing)
        }

        seedStaleSubmitState()
        var cancelThrown: DriverError?
        do {
            _ = try driver.submit(
                existingChatUUID: "stale-snapshot-chat",
                mountDir: "",
                model: "",
                prompt: "hello",
                attachments: [],
                shouldCancel: { true },
                performSubmit: {
                    performCalls += 1
                    return "unexpected"
                }
            )
            XCTFail("expected axLockCancelled")
        } catch let err as DriverError {
            cancelThrown = err
        }
        XCTAssertEqual(cancelThrown?.kind, .axLockCancelled)
        XCTAssertNil(driver.lastSubmitTimeoutSnapshot())
        XCTAssertNil(driver.lastSubmitDiagnostics())
        XCTAssertEqual(performCalls, 0)
        XCTAssertEqual(dbPathCalls, 0)
        XCTAssertEqual(keystore.keyCalls, 0)
        XCTAssertEqual(keystore.statusCalls, 0)
        XCTAssertEqual(keystore.probeCalls, 0)
        XCTAssertEqual(keystore.loadNonInteractiveCalls, 0)

        seedStaleSubmitState()
        performCalls = 0
        // Confirmation and UUID capture can throw cancellation after the physical press.
        do {
            _ = try driver.submit(existingChatUUID: "", mountDir: "", model: "", prompt: "hello",
                attachments: [], shouldCancel: nil, performSubmit: {
                    driver.submitSendPressAttempted = true
                    throw DriverError(message: "cancel during capture", kind: .axLockCancelled)
                })
            XCTFail("expected MAYBE_SENT")
        } catch let err as DriverError {
            XCTAssertTrue(err.maybeSent)
            XCTAssertEqual(err.kind, .maybeSent)
        }
        XCTAssertFalse(driver.sync { driver.submitSendPressAttempted })
        var stubThrown: DriverError?
        do {
            _ = try driver.submit(
                existingChatUUID: "stale-snapshot-chat",
                mountDir: "",
                model: "",
                prompt: "hello",
                attachments: [],
                shouldCancel: nil,
                performSubmit: {
                    performCalls += 1
                    XCTAssertNil(driver.lastSubmitTimeoutSnapshotValue)
                    XCTAssertNil(driver.lastSubmitDiagnosticsValue)
                    throw DriverError(message: "stubbed", kind: .appNotRunning)
                }
            )
            XCTFail("expected stubbed driver error")
        } catch let err as DriverError {
            stubThrown = err
        }
        XCTAssertEqual(stubThrown?.message, "stubbed")
        XCTAssertEqual(performCalls, 1)
        XCTAssertNil(driver.lastSubmitTimeoutSnapshot())
        XCTAssertNil(driver.lastSubmitDiagnostics())
        XCTAssertEqual(dbPathCalls, 0)
        XCTAssertEqual(keystore.keyCalls, 0)
        XCTAssertEqual(keystore.statusCalls, 0)
        XCTAssertEqual(keystore.probeCalls, 0)
        XCTAssertEqual(keystore.loadNonInteractiveCalls, 0)
    }

    func testTurnSubmissionCoordinatorFailureLogsSubmitTimeoutSnapshot() throws {
        let snapshot = SubmitTimeoutSnapshot(
            phase: .writeSendMaybeSent,
            confirm: .unknown,
            elapsedMs: 9,
            sheets: 0,
            auxWindows: nil,
            popovers: nil,
            signIn: nil,
            taskMode: nil,
            stopAX: nil,
            sendEnabled: nil,
            composerState: .unknown,
            composerEnabled: nil,
            sidebarState: .skipped,
            dbChatDelta: 0,
            dbUserDelta: 0,
            probeMs: 3,
            truncated: false,
            axErr: 0
        )
        final class TimeoutSnapshotFailDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.01
            let snapshot: SubmitTimeoutSnapshot
            var cancelOnSubmit: TurnControl?
            init(snapshot: SubmitTimeoutSnapshot) { self.snapshot = snapshot }
            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { nil }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                if let control = cancelOnSubmit {
                    control.cancel()
                    throw DriverError(message: "MAYBE_SENT", maybeSent: true, kind: .failedTurnError(retried: false))
                }
                throw DriverError(message: "MAYBE_SENT", maybeSent: true, kind: .maybeSent)
            }
            func observation(chatUUID: String) -> TurnObservation {
                TurnObservation(markdown: "", stopVisible: false, byteSize: 0)
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
                .success
            }
            func stopConversation(chatUUID: String) -> Bool { true }
            func lastSubmitTimeoutSnapshot() -> SubmitTimeoutSnapshot? { snapshot }
        }

        let dir = try makeTempDir("submit-timeout-snapshot-log")
        defer { try? FileManager.default.removeItem(at: dir) }
        let logFile = dir.appendingPathComponent("turn.log").path
        let turnLog = TurnLog(environment: ["GEMINI_TASK_ACP_LOG": logFile], directory: dir.path)
        let store = SessionStore(directory: dir, environment: [:])
        let driver = TimeoutSnapshotFailDriver(snapshot: snapshot)
        let coordinator = TurnSubmissionCoordinator(
            driver: driver,
            sessions: store,
            turnLog: turnLog,
            recorder: TurnTraceRecorder(turnLog: turnLog)
        )
        let now = Date().timeIntervalSince1970
        let record = SessionRecord(
            sessionId: "sess-timeout-snapshot",
            chatUUID: "",
            cwd: "/tmp",
            mountDir: nil,
            model: "Pro",
            title: "",
            createdAt: now,
            updatedAt: now,
            turnCount: 0
        )
        XCTAssertEqual(store.upsert(record), .written)
        coordinator.submit(
            host: TimeoutDiagnosticsNoopHost(),
            record: record,
            text: "hello",
            control: TurnControl(),
            adapter: GenericClientAdapter(),
            attachments: [],
            unhandledPromptBlocks: [],
            environment: [:]
        )
        let content = try String(contentsOfFile: logFile, encoding: .utf8)
        XCTAssertTrue(content.contains("submit_timeout_snapshot"), content)
        XCTAssertTrue(content.contains("phase=writeSendMaybeSent"), content)

        let control = TurnControl()
        driver.cancelOnSubmit = control
        let result = coordinator.submit(
            host: TimeoutDiagnosticsNoopHost(), record: record, text: "hello", control: control,
            adapter: GenericClientAdapter(), attachments: [], unhandledPromptBlocks: [], environment: [:]
        )
        guard case .finished(let outcome) = result else { return XCTFail("expected uncertain submission") }
        XCTAssertTrue(control.isCancelled())
        XCTAssertTrue(outcome.failure?.contains("MAYBE_SENT") == true)
        XCTAssertEqual(outcome.errorData?["code"] as? String, "MAYBE_SENT")
        XCTAssertEqual(outcome.errorData?["maybeSent"] as? Bool, true)
        XCTAssertEqual(outcome.errorData?["cancelled"] as? Bool, true)
    }

    func testFailedTurnRetryGuardPreconditions() {
        let before = NewChatStoreSnapshot(
            maxChatRowID: 10,
            allChatUUIDs: ["c_existing", "c_empty"],
            maxMessagePK: 5,
            emptyChatUUIDs: ["c_empty"]
        )
        let brandNewID = "c_6f4cb33289ab7af4"
        func input(
            retryAttempted: Bool = false,
            confirm: SubmitConfirmReason = .stopAX,
            dbUserDelta: Int? = 0,
            signIn: Bool? = false,
            stopAX: Bool? = false,
            failedCard: Bool? = true,
            tryAgainEnabled: Bool = true,
            live: SidebarSelectionReadResult = .selected(brandNewID),
            nonSpacer: Int = 1
        ) -> FailedTurnRetryGuard.RetryEligibility {
            let resolvedID: String? = {
                if case .selected(let raw) = live { return raw }
                return brandNewID
            }()
            let selectionSafe = FailedTurnRetryGuard.selectionSafe(
                before: before,
                initialSelection: .selected("c_empty"),
                liveSelection: live,
                selectedChatUUID: resolvedID,
                nonSpacerRowCount: nonSpacer
            )
            return FailedTurnRetryGuard.RetryEligibility(
                retryAttempted: retryAttempted,
                confirm: confirm,
                dbUserDelta: dbUserDelta,
                signInVisible: signIn,
                stopAX: stopAX,
                failedCard: failedCard,
                tryAgainEnabled: tryAgainEnabled,
                selectionSafe: selectionSafe,
                cancelledOrLocked: false
            )
        }
        XCTAssertTrue(FailedTurnRetryGuard.shouldAttemptRetry(input()))
        XCTAssertTrue(FailedTurnRetryGuard.shouldAttemptRetry(input(live: .selected("c_empty"), nonSpacer: 1)))
        XCTAssertTrue(FailedTurnRetryGuard.shouldAttemptRetry(input(dbUserDelta: 0, live: .noneSelected, nonSpacer: 2)))
        XCTAssertFalse(FailedTurnRetryGuard.shouldAttemptRetry(input(retryAttempted: true)))
        XCTAssertFalse(FailedTurnRetryGuard.shouldAttemptRetry(input(confirm: .dbUser)))
        XCTAssertFalse(FailedTurnRetryGuard.shouldAttemptRetry(input(dbUserDelta: 1)))
        XCTAssertFalse(FailedTurnRetryGuard.shouldAttemptRetry(input(dbUserDelta: nil)))
        XCTAssertFalse(FailedTurnRetryGuard.shouldAttemptRetry(input(signIn: true)))
        XCTAssertFalse(FailedTurnRetryGuard.shouldAttemptRetry(input(stopAX: true)))
        XCTAssertFalse(FailedTurnRetryGuard.shouldAttemptRetry(input(stopAX: nil)))
        XCTAssertFalse(FailedTurnRetryGuard.shouldAttemptRetry(input(failedCard: false)))
        XCTAssertFalse(FailedTurnRetryGuard.shouldAttemptRetry(input(tryAgainEnabled: false)))
        XCTAssertFalse(FailedTurnRetryGuard.shouldAttemptRetry(input(live: .selected("c_existing"), nonSpacer: 1)))
        XCTAssertFalse(FailedTurnRetryGuard.shouldAttemptRetry(input(live: .unreadable, nonSpacer: 3)))
        XCTAssertFalse(FailedTurnRetryGuard.selectionSafe(
            before: before,
            initialSelection: .selected(brandNewID),
            liveSelection: .selected("c_empty"),
            selectedChatUUID: "c_empty",
            nonSpacerRowCount: 1
        ))
    }

    func testFailedTurnTerminalErrorMaybeSentClassification() {
        XCTAssertTrue(FailedTurnRetryGuard.shouldFailDefinitive(
            dbUserDelta: 0, failedCard: true, stopAX: false, signInVisible: false, selectionSafe: true, retryAttempted: true
        ))
        XCTAssertFalse(FailedTurnRetryGuard.shouldFailDefinitive(
            dbUserDelta: 0, failedCard: false, stopAX: false, signInVisible: false, selectionSafe: true, retryAttempted: true
        ))
        XCTAssertFalse(FailedTurnRetryGuard.shouldFailDefinitive(
            dbUserDelta: 0, failedCard: nil, stopAX: false, signInVisible: false, selectionSafe: true, retryAttempted: false
        ))
        XCTAssertFalse(FailedTurnRetryGuard.shouldFailDefinitive(
            dbUserDelta: 0, failedCard: true, stopAX: true, signInVisible: false, selectionSafe: true, retryAttempted: false
        ))
        XCTAssertFalse(FailedTurnRetryGuard.shouldFailDefinitive(
            dbUserDelta: nil, failedCard: true, stopAX: false, signInVisible: false, selectionSafe: true, retryAttempted: false
        ))
        XCTAssertFalse(FailedTurnRetryGuard.shouldFailDefinitive(
            dbUserDelta: 0, failedCard: true, stopAX: false, signInVisible: false, selectionSafe: false, retryAttempted: false
        ))
    }

    func testTurnLogIsPriorityFailedTurnRetry() {
        XCTAssertTrue(TurnLog.isPriority("layer=ax event=failed_turn_retry phase=submit_new"))
    }

    func testTurnSubmissionCoordinatorLogsFailedTurnRetryOnSuccessAndErrorDataOnFailure() throws {
        final class RetrySuccessDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.01
            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { nil }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String { "chat-ok" }
            func lastSubmitDiagnostics() -> SubmitDiagnostics? {
                SubmitDiagnostics(confirm: .stopAX, binding: .newWithUser, failedTurnRetried: true)
            }
            func observation(chatUUID: String) -> TurnObservation {
                TurnObservation(markdown: "", stopVisible: false, byteSize: 0)
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult { .success }
            func stopConversation(chatUUID: String) -> Bool { true }
        }
        final class FailedTurnDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.01
            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { nil }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                throw DriverError(
                    message: L10n.Errors.renderKind(.failedTurnError(retried: true), locale: .en),
                    maybeSent: false,
                    kind: .failedTurnError(retried: true)
                )
            }
            func observation(chatUUID: String) -> TurnObservation {
                TurnObservation(markdown: "", stopVisible: false, byteSize: 0)
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult { .success }
            func stopConversation(chatUUID: String) -> Bool { true }
        }

        let dir = try makeTempDir("failed-turn-coordinator")
        defer { try? FileManager.default.removeItem(at: dir) }
        let logFile = dir.appendingPathComponent("turn.log").path
        let turnLog = TurnLog(environment: ["GEMINI_TASK_ACP_LOG": logFile], directory: dir.path)
        let store = SessionStore(directory: dir, environment: [:])
        let now = Date().timeIntervalSince1970
        let record = SessionRecord(
            sessionId: "sess-failed-turn",
            chatUUID: "",
            cwd: "/tmp",
            mountDir: nil,
            model: "Pro",
            title: "",
            createdAt: now,
            updatedAt: now,
            turnCount: 0
        )
        XCTAssertEqual(store.upsert(record), .written)

        _ = TurnSubmissionCoordinator(
            driver: RetrySuccessDriver(),
            sessions: store,
            turnLog: turnLog,
            recorder: TurnTraceRecorder(turnLog: turnLog)
        ).submit(
            host: TimeoutDiagnosticsNoopHost(),
            record: record,
            text: "hello",
            control: TurnControl(),
            adapter: GenericClientAdapter(),
            attachments: [],
            unhandledPromptBlocks: [],
            environment: [:]
        )
        let content = try String(contentsOfFile: logFile, encoding: .utf8)
        XCTAssertTrue(content.contains("failedTurnRetried=1"), content)
        XCTAssertTrue(content.contains("failed_turn_retry"), content)

        let failResult = TurnSubmissionCoordinator(
            driver: FailedTurnDriver(),
            sessions: store,
            turnLog: turnLog,
            recorder: TurnTraceRecorder(turnLog: turnLog)
        ).submit(
            host: TimeoutDiagnosticsNoopHost(),
            record: record,
            text: "hello",
            control: TurnControl(),
            adapter: GenericClientAdapter(),
            attachments: [],
            unhandledPromptBlocks: [],
            environment: [:]
        )
        guard case .finished(let outcome) = failResult, outcome.failure != nil else {
            XCTFail("expected failure outcome")
            return
        }
        XCTAssertEqual(outcome.errorData?["code"] as? String, "GEMINI_FAILED_TURN")
        XCTAssertEqual(outcome.errorData?["maybeSent"] as? Bool, false)
        XCTAssertEqual(outcome.errorData?["retried"] as? Bool, true)
    }

    func testConvergenceTimeoutLogsFailedStopResult() throws {
        let approval = inTaskToolApproval(identity: "stop-selected-failed")
        let driver = ConvergenceStopTelemetryDriver(approval: approval)
        driver.stopSelectedResult = false
        let dir = try makeTempDir("conv-stop-failed")
        defer { try? FileManager.default.removeItem(at: dir) }
        let logFile = dir.appendingPathComponent("turn.log").path
        let turnLog = TurnLog(environment: ["GEMINI_TASK_ACP_LOG": logFile], directory: dir.path)
        let store = SessionStore(directory: dir, environment: [:])
        let executor = TurnExecutor(
            driver: driver,
            sessions: store,
            transport: RecordingPermissionTransport(),
            turnLog: turnLog,
            environmentOverride: [
                "GEMINI_ACP_TEST_MODE": "1",
                "GEMINI_TASK_ACP_PERMISSION_CONVERGENCE_TIMEOUT": "0.05",
                "GEMINI_TASK_ACP_ALLOW_PERMISSION_CONVERGENCE_TIMEOUT": "0.05",
                "GEMINI_TASK_ACP_LOG": logFile,
            ]
        )
        let now = Date().timeIntervalSince1970
        let record = SessionRecord(
            sessionId: "sess-conv-stop-fail",
            chatUUID: "c-conv-fail",
            cwd: "/tmp",
            mountDir: "/tmp",
            model: "Neon",
            title: "",
            createdAt: now,
            updatedAt: now,
            turnCount: 0
        )
        XCTAssertEqual(store.upsert(record), .written)
        _ = executor.runTurn(host: TimeoutDiagnosticsNoopHost(), record: record, text: "hi", control: TurnControl())
        XCTAssertEqual(driver.stopSelectedCalls, 1)
        let content = try String(contentsOfFile: logFile, encoding: .utf8)
        XCTAssertTrue(content.contains("stopRequested=1 stopResult=0"), content)
    }

    func testNoUserRowTimeoutNilProbeCancelFinishesClientCancel() throws {
        let control = TurnControl()
        let driver = NoUserRowTimeoutNilProbeCancelDriver(onProbe: { control.cancel() })
        let dir = try makeTempDir("nur-nil-probe-cancel")
        defer { try? FileManager.default.removeItem(at: dir) }
        let logFile = dir.appendingPathComponent("turn.log").path
        let turnLog = TurnLog(environment: ["GEMINI_TASK_ACP_LOG": logFile], directory: dir.path)
        let store = SessionStore(directory: dir, environment: [:])
        let executor = TurnExecutor(
            driver: driver,
            sessions: store,
            transport: RecordingTransport(),
            turnLog: turnLog,
            environmentOverride: [
                "GEMINI_TASK_ACP_TURN_TIMEOUT": "30",
                "GEMINI_TASK_ACP_LOG": logFile,
                "GEMINI_TASK_ACP_ERROR_GRACE": "0",
            ]
        )
        let now = Date().timeIntervalSince1970
        let record = SessionRecord(
            sessionId: "sess-nur-nil-cancel",
            chatUUID: "c-nur",
            cwd: "/tmp",
            mountDir: "/tmp",
            model: "Neon",
            title: "",
            createdAt: now,
            updatedAt: now,
            turnCount: 0
        )
        XCTAssertEqual(store.upsert(record), .written)
        let outcome = executor.runTurn(
            host: TimeoutDiagnosticsNoopHost(),
            record: record,
            text: "hi",
            control: control
        )
        XCTAssertEqual(outcome.stopReason, "cancelled")
        let content = try String(contentsOfFile: logFile, encoding: .utf8)
        XCTAssertFalse(content.contains("no_user_row_timeout"), content)
    }

    func testNoUserRowTimeoutTurnDeadlineDuringProbeYields() throws {
        let driver = NoUserRowTimeoutSlowProbeDriver()
        let dir = try makeTempDir("nur-deadline-probe")
        defer { try? FileManager.default.removeItem(at: dir) }
        let logFile = dir.appendingPathComponent("turn.log").path
        let turnLog = TurnLog(environment: ["GEMINI_TASK_ACP_LOG": logFile], directory: dir.path)
        let store = SessionStore(directory: dir, environment: [:])
        let executor = TurnExecutor(
            driver: driver,
            sessions: store,
            transport: RecordingTransport(),
            turnLog: turnLog,
            environmentOverride: [
                "GEMINI_TASK_ACP_TURN_TIMEOUT": "0.12",
                "GEMINI_TASK_ACP_LOG": logFile,
                "GEMINI_TASK_ACP_ERROR_GRACE": "0",
            ]
        )
        let now = Date().timeIntervalSince1970
        let record = SessionRecord(
            sessionId: "sess-nur-deadline",
            chatUUID: "c-nur",
            cwd: "/tmp",
            mountDir: "/tmp",
            model: "Neon",
            title: "",
            createdAt: now,
            updatedAt: now,
            turnCount: 0
        )
        XCTAssertEqual(store.upsert(record), .written)
        let outcome = executor.runTurn(host: TimeoutDiagnosticsNoopHost(), record: record, text: "hi", control: TurnControl())
        XCTAssertNotNil(outcome.failure)
        XCTAssertEqual(driver.probeCalls, 1)
        XCTAssertEqual(driver.stopSelectedCalls, 0)
        let content = try String(contentsOfFile: logFile, encoding: .utf8)
        XCTAssertFalse(content.contains("no_user_row_timeout"), content)
    }

    // MARK: - Helpers

    private func makeTempDir(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("gta-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func hostLevelDenyApproval(identity: String) -> ApprovalRequest {
        ApprovalRequest(
            kind: "tool",
            title: "Connect Git",
            target: "Git",
            identity: "db-action-card:f13:\(identity)",
            stableIdentity: "db-action-card:f13:\(identity)",
            allowLabel: "Continue",
            denyLabel: "Not now",
            allowButtonID: "ToolConsentActionButton_1",
            denyButtonID: "ToolConsentActionButton_0",
            allowActionField: 8,
            actionSemantics: .connectExternalApp
        )
    }

    private func inTaskToolApproval(identity: String) -> ApprovalRequest {
        ApprovalRequest(
            kind: "tool",
            title: "Run Tool",
            target: "Tool",
            identity: "db-action-card:f13:\(identity)",
            stableIdentity: "db-action-card:f13:\(identity)",
            allowLabel: "Allow",
            denyLabel: "Cancel",
            allowButtonID: "ToolConsentActionButton_1",
            denyButtonID: "ToolConsentActionButton_0",
            allowActionField: nil,
            actionSemantics: .inTaskTool
        )
    }

    private func stuckApprovalSample(approval: ApprovalRequest) -> TurnObservation {
        TurnObservation(
            thoughtText: "",
            markdown: "waiting",
            stopVisible: true,
            byteSize: 7,
            approval: approval,
            blocksFinish: true,
            replyFromDB: true,
            origin: .assistant,
            dbCompletion: .streaming
        )
    }

    private func beginConvergence(
        approvalClick: inout ApprovalClickCoordinator,
        approval: ApprovalRequest,
        clickedAtOffset: TimeInterval,
        isHostLevelDeny: Bool = false,
        lastSecondaryOutcome: SecondaryDialogOutcome? = nil
    ) {
        let now = Date().timeIntervalSince1970
        approvalClick.beginConvergence(PostClickConvergence(
            dedupKey: approval.dedupKey,
            clickedAt: now + clickedAtOffset,
            reasonCode: "requires-user-consent",
            failureDetail: "detail",
            noticeText: "notice",
            baselineMarkdown: "waiting",
            allowActionField: approval.allowActionField,
            semantics: approval.actionSemantics.rawValue,
            isHostLevelDeny: isHostLevelDeny,
            lastSecondaryOutcome: lastSecondaryOutcome
        ))
    }

    private func makeFlow(
        driver: AgentDriver? = nil,
        approval: ApprovalRequest,
        mutatingProbe: ((String, ApprovalRequest) -> PostClickAXProbe?)? = nil,
        readOnlyProbe: ((String, ApprovalRequest) -> PostClickAXProbe?)? = nil,
        turnLog: TurnLog = TurnLog(),
        screenLockedCheck: @escaping () -> Bool = { false },
        screenLockWaitCap: TimeInterval = 180,
        screenLockPollInterval: TimeInterval = 2
    ) -> TurnPermissionFlow {
        TurnPermissionFlow(
            driver: driver ?? PermissionConvergenceTestDriver(approval: approval),
            transport: AllowOncePermissionTransport(),
            turnLog: turnLog,
            recorder: TurnTraceRecorder(turnLog: turnLog),
            probePostClick: mutatingProbe,
            probePostClickReadOnly: readOnlyProbe,
            screenLockedCheck: screenLockedCheck,
            screenLockWaitCap: screenLockWaitCap,
            screenLockPollInterval: screenLockPollInterval
        )
    }

    private func poll(
        flow: TurnPermissionFlow,
        approval: ApprovalRequest,
        sample: TurnObservation,
        permissions: inout PermissionGate,
        approvalClick: inout ApprovalClickCoordinator,
        obsSeq: Int = 3,
        control: TurnControl = TurnControl(),
        convergenceTimeout: TimeInterval = 12,
        allowConvergenceTimeout: TimeInterval = 45,
        finishClientCancel: @escaping () -> TurnExecutor.TurnOutcome = { .stop("cancelled") },
        finishConvergenceTimeout: @escaping (PostClickConvergence) -> TurnExecutor.TurnOutcome = { _ in .stop("end_turn") }
    ) -> TurnPermissionStepResult {
        flow.handleApprovalPoll(
            approval: approval,
            sample: sample,
            sessionId: "s",
            chatUUID: "c",
            turnId: "t",
            obsSeq: obsSeq,
            turnDeadline: nil,
            trace: TurnTrace(logDir: NSTemporaryDirectory(), env: [:]),
            control: control,
            permissions: &permissions,
            approvalClick: &approvalClick,
            convergenceTimeout: convergenceTimeout,
            allowConvergenceTimeout: allowConvergenceTimeout,
            fastSettleCalmPeriod: 0,
            finishClientCancel: finishClientCancel,
            finishPermissionCancel: { .stop("cancelled") },
            failPermissionClick: { .failure($0) },
            finishConvergenceTimeout: finishConvergenceTimeout
        )
    }

    private func XCTAssertContinueAtThirteenSeconds(
        approval: ApprovalRequest,
        lastSecondary: SecondaryDialogOutcome?,
        label: String
    ) {
        let flow = makeFlow(approval: approval)
        var permissions = PermissionGate()
        _ = permissions.claim(approval)
        var approvalClick = ApprovalClickCoordinator(policy: .instant)
        beginConvergence(
            approvalClick: &approvalClick,
            approval: approval,
            clickedAtOffset: -13,
            lastSecondaryOutcome: lastSecondary
        )
        var convergenceHits = 0
        let step = poll(
            flow: flow,
            approval: approval,
            sample: stuckApprovalSample(approval: approval),
            permissions: &permissions,
            approvalClick: &approvalClick,
            finishConvergenceTimeout: { _ in
                convergenceHits += 1
                return .stop("end_turn")
            }
        )
        if case .finish = step {
            XCTFail("\(label) must not finish at 13s with 12/45 timeouts")
        }
        XCTAssertEqual(convergenceHits, 0)
    }
}

private final class TimeoutDiagnosticsNoopHost: TurnExecutionHost {
    func currentAdapter() -> ClientAdapter { GenericClientAdapter() }
    func beginTurnLifecycle(sessionId: String) {}
    func recordTurnChatUUID(sessionId: String, chatUUID: String) {}
    func completeTurnLifecycle(sessionId: String) -> (shouldRelease: Bool, trackedChatUUID: String) { (false, "") }
}

private final class NoUserRowTimeoutProbeScriptDriver: AgentDriver {
    let snapshot: NoUserRowTimeoutSnapshot
    private var observationCalls = 0
    init(snapshot: NoUserRowTimeoutSnapshot) { self.snapshot = snapshot }
    let pollInterval: TimeInterval = 0.01
    func health() -> EnvironmentReport { EnvironmentReport() }
    func currentModelName() -> String? { "Neon" }
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        _ = mountDir
        _ = model
        _ = prompt
        return existingChatUUID.isEmpty ? "c-nur" : existingChatUUID
    }
    func observation(chatUUID: String) -> TurnObservation {
        _ = chatUUID
        observationCalls += 1
        if observationCalls == 1 {
            return TurnObservation(markdown: "", stopVisible: false, byteSize: 0, dbDiagnostic: "no-user-row")
        }
        return TurnObservation(
            markdown: "",
            stopVisible: true,
            byteSize: 0,
            error: "Timed out waiting for new user message in Gemini DB (no-user-row-timeout; chat may be misbound or send failed)",
            dbDiagnostic: "no-user-row-timeout"
        )
    }
    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
        .success
    }
    func stopConversation(chatUUID: String) -> Bool { _ = chatUUID; return true }
    func probeNoUserRowTimeoutState(chatUUID: String, shouldCancel: (() -> Bool)?) -> NoUserRowTimeoutSnapshot? {
        _ = chatUUID
        _ = shouldCancel
        return snapshot
    }
}

private final class NoUserRowTimeoutCancelProbeDriver: AgentDriver {
    let onProbe: () -> Void
    private var observationCalls = 0
    init(onProbe: @escaping () -> Void) { self.onProbe = onProbe }
    let pollInterval: TimeInterval = 0.01
    func health() -> EnvironmentReport { EnvironmentReport() }
    func currentModelName() -> String? { "Neon" }
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        _ = mountDir
        _ = model
        _ = prompt
        return existingChatUUID.isEmpty ? "c-nur" : existingChatUUID
    }
    func observation(chatUUID: String) -> TurnObservation {
        _ = chatUUID
        observationCalls += 1
        if observationCalls == 1 {
            return TurnObservation(markdown: "", stopVisible: false, byteSize: 0, dbDiagnostic: "no-user-row")
        }
        return TurnObservation(
            markdown: "",
            stopVisible: true,
            byteSize: 0,
            error: "Timed out waiting for new user message in Gemini DB (no-user-row-timeout; chat may be misbound or send failed)",
            dbDiagnostic: "no-user-row-timeout"
        )
    }
    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
        .success
    }
    func stopConversation(chatUUID: String) -> Bool { _ = chatUUID; return true }
    func probeNoUserRowTimeoutState(chatUUID: String, shouldCancel: (() -> Bool)?) -> NoUserRowTimeoutSnapshot? {
        _ = chatUUID
        _ = shouldCancel
        onProbe()
        return NoUserRowTimeoutSnapshot(
            selected: .match,
            stopAX: false,
            sendEnabled: true,
            composer: .nonempty,
            recentUser: .none
        )
    }
}

private final class NoUserRowTimeoutScriptDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.01
    private var observationCalls = 0

    func health() -> EnvironmentReport { EnvironmentReport() }
    func currentModelName() -> String? { "Neon" }
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        _ = mountDir
        _ = model
        _ = prompt
        return existingChatUUID.isEmpty ? "c-nur" : existingChatUUID
    }
    func observation(chatUUID: String) -> TurnObservation {
        _ = chatUUID
        observationCalls += 1
        if observationCalls == 1 {
            return TurnObservation(
                markdown: "",
                stopVisible: false,
                byteSize: 0,
                dbDiagnostic: "no-user-row"
            )
        }
        return TurnObservation(
            markdown: "",
            stopVisible: true,
            byteSize: 0,
            error: "Timed out waiting for new user message in Gemini DB (no-user-row-timeout; chat may be misbound or send failed)",
            dbDiagnostic: "no-user-row-timeout"
        )
    }
    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
        _ = chatUUID
        _ = allow
        _ = expected
        return .success
    }
    func stopConversation(chatUUID: String) -> Bool {
        _ = chatUUID
        return true
    }
}

private final class AllowOncePermissionTransport: AcpTransport {
    var outputClosed: Bool { false }
    func readMessage() -> [String: Any]? { nil }
    func deliverIfResponse(_ message: [String: Any]) -> Bool { false }
    @discardableResult func respond(id: Any, result: Any) -> FrameWriteResult { .complete }
    @discardableResult func respondError(id: Any, code: Int, message: String) -> FrameWriteResult { .complete }
    @discardableResult func notify(method: String, params: [String: Any]) -> FrameWriteResult { .complete }
    func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval) -> [String: Any]? {
        _ = params
        _ = timeout
        guard method == "session/request_permission" else { return nil }
        return ["result": ["outcome": ["outcome": "selected", "optionId": "allow-once"]]]
    }

    @discardableResult func respondError(id: Any, code: Int, message: String, data: [String: Any]?) -> FrameWriteResult { respondError(id: id, code: code, message: message) }

    func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval, control: TurnControl?, onWritten: (() -> Void)?) -> [String: Any]? { onWritten?(); return sendReverseRequest(method: method, params: params, timeout: timeout) }
}

private final class RecordingPermissionTransport: AcpTransport {
    var outputClosed: Bool { false }
    func readMessage() -> [String: Any]? { nil }
    func deliverIfResponse(_ message: [String: Any]) -> Bool { false }
    @discardableResult func respond(id: Any, result: Any) -> FrameWriteResult { .complete }
    @discardableResult func respondError(id: Any, code: Int, message: String) -> FrameWriteResult { .complete }
    @discardableResult func notify(method: String, params: [String: Any]) -> FrameWriteResult { .complete }
    func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval) -> [String: Any]? {
        _ = params
        _ = timeout
        guard method == "session/request_permission" else { return nil }
        return ["result": ["outcome": ["outcome": "selected", "optionId": "allow-once"]]]
    }

    @discardableResult func respondError(id: Any, code: Int, message: String, data: [String: Any]?) -> FrameWriteResult { respondError(id: id, code: code, message: message) }

    func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval, control: TurnControl?, onWritten: (() -> Void)?) -> [String: Any]? { onWritten?(); return sendReverseRequest(method: method, params: params, timeout: timeout) }
}

private final class ConvergenceStopTelemetryDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.01
    let approval: ApprovalRequest
    private var polls = 0
    var stopSelectedCalls = 0
    var stopConversationCalls = 0
    var stopSelectedResult = true

    init(approval: ApprovalRequest) { self.approval = approval }

    func health() -> EnvironmentReport { EnvironmentReport() }
    func currentModelName() -> String? { "Neon" }
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        _ = mountDir
        _ = model
        _ = prompt
        polls = 0
        return existingChatUUID.isEmpty ? "c-conv" : existingChatUUID
    }
    func observation(chatUUID: String) -> TurnObservation {
        _ = chatUUID
        polls += 1
        return TurnObservation(
            markdown: polls <= 4 ? "partial" : "partial",
            stopVisible: true,
            byteSize: 7,
            approval: approval,
            blocksFinish: true,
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
    func stopConversation(chatUUID: String) -> Bool {
        _ = chatUUID
        stopConversationCalls += 1
        return true
    }
    func stopSelectedConversation(chatUUID: String) -> Bool {
        _ = chatUUID
        stopSelectedCalls += 1
        return stopSelectedResult
    }
}


private final class NoUserRowTurnTimeoutStopDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.01
    let skipStopDiagnostic: String
  private var polls = 0
    var stopSelectedCalls = 0

    init(skipStopDiagnostic: String) { self.skipStopDiagnostic = skipStopDiagnostic }

    func health() -> EnvironmentReport { EnvironmentReport() }
    func currentModelName() -> String? { "Neon" }
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        _ = mountDir
        _ = model
        _ = prompt
        return existingChatUUID.isEmpty ? "c-nur" : existingChatUUID
    }
    func observation(chatUUID: String) -> TurnObservation {
        _ = chatUUID
        polls += 1
        return TurnObservation(
            markdown: "",
            stopVisible: false,
            byteSize: 0,
            dbDiagnostic: skipStopDiagnostic
        )
    }
    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
        .success
    }
    func stopConversation(chatUUID: String) -> Bool { _ = chatUUID; return true }
    func stopSelectedConversation(chatUUID: String) -> Bool {
        _ = chatUUID
        stopSelectedCalls += 1
        return true
    }
}


private final class ScreenLockPermissionDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.01
    let approval: ApprovalRequest
    let resolveScript: () -> ToolCardResolveResult
    var observationScript: (() -> TurnObservation)?

    init(approval: ApprovalRequest, resolveScript: @escaping () -> ToolCardResolveResult) {
        self.approval = approval
        self.resolveScript = resolveScript
    }

    func health() -> EnvironmentReport { EnvironmentReport() }
    func currentModelName() -> String? { "Neon" }
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        _ = mountDir
        _ = model
        _ = prompt
        return "c"
    }
    func observation(chatUUID: String) -> TurnObservation {
        _ = chatUUID
        if let observationScript { return observationScript() }
        return TurnObservation(
            markdown: "waiting",
            stopVisible: true,
            byteSize: 7,
            approval: approval,
            blocksFinish: true,
            replyFromDB: true,
            origin: .assistant,
            dbCompletion: .streaming
        )
    }
    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
        _ = chatUUID
        _ = allow
        _ = expected
        return resolveScript()
    }
    func stopConversation(chatUUID: String) -> Bool { _ = chatUUID; return true }
}

private final class NoUserRowTimeoutNilProbeCancelDriver: AgentDriver {
    let onProbe: () -> Void
    private var observationCalls = 0
    init(onProbe: @escaping () -> Void) { self.onProbe = onProbe }
    let pollInterval: TimeInterval = 0.01
    func health() -> EnvironmentReport { EnvironmentReport() }
    func currentModelName() -> String? { "Neon" }
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        _ = mountDir
        _ = model
        _ = prompt
        return existingChatUUID.isEmpty ? "c-nur" : existingChatUUID
    }
    func observation(chatUUID: String) -> TurnObservation {
        _ = chatUUID
        observationCalls += 1
        if observationCalls == 1 {
            return TurnObservation(markdown: "", stopVisible: false, byteSize: 0, dbDiagnostic: "no-user-row")
        }
        return TurnObservation(
            markdown: "",
            stopVisible: true,
            byteSize: 0,
            error: "timeout",
            dbDiagnostic: "no-user-row-timeout"
        )
    }
    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
        .success
    }
    func stopConversation(chatUUID: String) -> Bool { _ = chatUUID; return true }
    func probeNoUserRowTimeoutState(chatUUID: String, shouldCancel: (() -> Bool)?) -> NoUserRowTimeoutSnapshot? {
        _ = chatUUID
        _ = shouldCancel
        onProbe()
        return nil
    }
}

private final class NoUserRowTimeoutSlowProbeDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.01
    private var observationCalls = 0
    var probeCalls = 0
    var stopSelectedCalls = 0
    func health() -> EnvironmentReport { EnvironmentReport() }
    func currentModelName() -> String? { "Neon" }
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        _ = mountDir
        _ = model
        _ = prompt
        return existingChatUUID.isEmpty ? "c-nur" : existingChatUUID
    }
    func observation(chatUUID: String) -> TurnObservation {
        _ = chatUUID
        observationCalls += 1
        if observationCalls == 1 {
            return TurnObservation(markdown: "", stopVisible: false, byteSize: 0, dbDiagnostic: "no-user-row")
        }
        return TurnObservation(
            markdown: "",
            stopVisible: true,
            byteSize: 0,
            error: "timeout",
            dbDiagnostic: "no-user-row-timeout"
        )
    }
    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
        .success
    }
    func stopConversation(chatUUID: String) -> Bool { _ = chatUUID; return true }
    func stopSelectedConversation(chatUUID: String) -> Bool {
        _ = chatUUID
        stopSelectedCalls += 1
        return true
    }
    func probeNoUserRowTimeoutState(chatUUID: String, shouldCancel: (() -> Bool)?) -> NoUserRowTimeoutSnapshot? {
        _ = chatUUID
        probeCalls += 1
        let enteredAt = Date()
        while Date().timeIntervalSince(enteredAt) < 0.16 {
            if shouldCancel?() == true { return nil }
            Thread.sleep(forTimeInterval: 0.005)
        }
        return nil
    }
}

private final class NoUserRowTransientTurnTimeoutDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.01
    private var observationCalls = 0
    var stopSelectedCalls = 0
    func health() -> EnvironmentReport { EnvironmentReport() }
    func currentModelName() -> String? { "Neon" }
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        _ = mountDir
        _ = model
        _ = prompt
        return existingChatUUID.isEmpty ? "c-nur-t" : existingChatUUID
    }
    func observation(chatUUID: String) -> TurnObservation {
        _ = chatUUID
        observationCalls += 1
        if observationCalls == 1 {
            return TurnObservation(markdown: "", stopVisible: true, byteSize: 0, dbDiagnostic: "no-user-row")
        }
        return TurnObservation(markdown: "", stopVisible: true, byteSize: 0, dbDiagnostic: "transient-error")
    }
    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
        .success
    }
    func stopConversation(chatUUID: String) -> Bool { _ = chatUUID; return true }
    func stopSelectedConversation(chatUUID: String) -> Bool {
        _ = chatUUID
        stopSelectedCalls += 1
        return true
    }
}

private final class PermissionConvergenceTestDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.01
    let approval: ApprovalRequest
    var observationScript: [TurnObservation] = []
    private var observationIndex = 0
    var stopSelectedCalls = 0
    var stopConversationCalls = 0
    var stopSelectedResult = true

    init(approval: ApprovalRequest) {
        self.approval = approval
    }

    func health() -> EnvironmentReport { EnvironmentReport() }
    func currentModelName() -> String? { "Neon" }
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        _ = mountDir
        _ = model
        _ = prompt
        return existingChatUUID.isEmpty ? "c_perm" : existingChatUUID
    }
    func observation(chatUUID: String) -> TurnObservation {
        _ = chatUUID
        if observationIndex < observationScript.count {
            let next = observationScript[observationIndex]
            observationIndex += 1
            return next
        }
        return TurnObservation(
            thoughtText: "",
            markdown: "waiting",
            stopVisible: true,
            byteSize: 7,
            approval: approval,
            blocksFinish: true,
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
    func stopConversation(chatUUID: String) -> Bool {
        _ = chatUUID
        stopConversationCalls += 1
        return true
    }
    func stopSelectedConversation(chatUUID: String) -> Bool {
        _ = chatUUID
        stopSelectedCalls += 1
        return stopSelectedResult
    }
}
