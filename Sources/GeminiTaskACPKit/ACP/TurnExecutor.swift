import Foundation

final class TurnControl {
    private let lock = NSLock()
    private var cancelled = false
    private var outputClosed = false
    private var stopClaimed = false
    private var recordedStopEvidence: StopTurnEvidence?
    private var cancelHandlers: [UUID: () -> Void] = [:]

    func markOutputClosed() {
        lock.lock()
        outputClosed = true
        cancelled = true
        let handlers = Array(cancelHandlers.values)
        cancelHandlers.removeAll()
        lock.unlock()
        for handler in handlers {
            handler()
        }
    }

    func isOutputClosed() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return outputClosed
    }

    /// Claims the single AX `stopConversation` call for this turn so concurrent `cancel(_:)`
    /// and turn-loop exit paths never acquire `ax-ui.lock` twice for the same cancellation.
    func claimStopConversation() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if stopClaimed { return false }
        stopClaimed = true
        return true
    }

    func recordStopEvidence(_ evidence: StopTurnEvidence) {
        lock.lock()
        recordedStopEvidence = evidence
        lock.unlock()
    }

    func lastStopEvidence() -> StopTurnEvidence? {
        lock.lock()
        defer { lock.unlock() }
        return recordedStopEvidence
    }

    @discardableResult
    func addCancelHandler(_ handler: @escaping () -> Void) -> UUID {
        let token = UUID()
        lock.lock()
        if cancelled {
            lock.unlock()
            handler()
            return token
        }
        cancelHandlers[token] = handler
        lock.unlock()
        return token
    }

    func removeCancelHandler(_ token: UUID) {
        lock.lock()
        cancelHandlers.removeValue(forKey: token)
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let handlers = Array(cancelHandlers.values)
        cancelHandlers.removeAll()
        lock.unlock()
        for handler in handlers {
            handler()
        }
    }

    func isCancelled() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

/// Synchronized session lifecycle hooks supplied by `AcpSessionServer` for the duration of a single `runTurn` call.
protocol TurnExecutionHost: AnyObject {
    func currentAdapter() -> ClientAdapter
    func beginTurnLifecycle(sessionId: String)
    func recordTurnChatUUID(sessionId: String, chatUUID: String)
    func completeTurnLifecycle(sessionId: String) -> (shouldRelease: Bool, trackedChatUUID: String)
    func unsettledTurnFallbackMarkers() -> [String: UnsettledTurnMarker]
    func verifyTurnIsolationAdmission(record: SessionRecord) -> TurnIsolationAdmission
    func refreshUnsettledTurnClearance(sessionId: String, record: SessionRecord)
}

extension TurnExecutionHost {
    func unsettledTurnFallbackMarkers() -> [String: UnsettledTurnMarker] { [:] }
    func verifyTurnIsolationAdmission(record: SessionRecord) -> TurnIsolationAdmission { .allowed }
    func refreshUnsettledTurnClearance(sessionId: String, record: SessionRecord) {
        _ = sessionId
        _ = record
    }
}

final class TurnExecutor {
    private let driver: AgentDriver
    private let sessions: SessionStore
    private let transport: AcpTransport
    private let turnLog: TurnLog
    private let environmentOverride: [String: String]?
    private let emitter: TurnEventEmitter
    private let recorder: TurnTraceRecorder
    private let imageExportCoordinator: TurnImageExportCoordinator
    private let permissionFlow: TurnPermissionFlow
    private let submissionCoordinator: TurnSubmissionCoordinator
    private let finalizationCoordinator: TurnFinalizationCoordinator
    private let failureAnnotator: TurnFailureAnnotator
    private let promptInputImageStore: PromptInputImageStore

    init(
        driver: AgentDriver,
        sessions: SessionStore,
        transport: AcpTransport,
        turnLog: TurnLog,
        environmentOverride: [String: String]? = nil,
        promptInputImageStore: PromptInputImageStore = .shared
    ) {
        self.driver = driver
        self.sessions = sessions
        self.transport = transport
        self.turnLog = turnLog
        self.environmentOverride = environmentOverride
        self.promptInputImageStore = promptInputImageStore
        let recorder = TurnTraceRecorder(turnLog: turnLog)
        self.recorder = recorder
        self.emitter = TurnEventEmitter(transport: transport, turnLog: turnLog)
        self.imageExportCoordinator = TurnImageExportCoordinator(driver: driver, turnLog: turnLog)
        self.permissionFlow = TurnPermissionFlow(
            driver: driver,
            transport: transport,
            turnLog: turnLog,
            recorder: recorder,
            probePostClick: { [driver] uuid, req in
                driver.probePostClickState(chatUUID: uuid, expected: req)
            },
            probePostClickReadOnly: { [driver] uuid, req in
                driver.probePostClickStateReadOnly(chatUUID: uuid, expected: req)
            }
        )
        self.submissionCoordinator = TurnSubmissionCoordinator(
            driver: driver,
            sessions: sessions,
            turnLog: turnLog,
            recorder: recorder
        )
        self.finalizationCoordinator = TurnFinalizationCoordinator(
            turnLog: turnLog,
            recorder: recorder
        )
        self.failureAnnotator = TurnFailureAnnotator(driver: driver, turnLog: turnLog)
    }

    private var runtimeEnvironment: [String: String] {
        guard var env = environmentOverride else {
            return ProcessInfo.processInfo.environment
        }
        if RuntimeConfig.cleaned(env["GEMINI_TASK_ACP_STATE_DIR"]) == nil {
            env["GEMINI_TASK_ACP_STATE_DIR"] = sessions.directory.path
        }
        return env
    }

    struct TurnOutcome {
        var stopReason: String?
        var failure: String?
        var errorData: [String: Any]?

        static func stop(_ reason: String) -> TurnOutcome {
            TurnOutcome(stopReason: reason, failure: nil, errorData: nil)
        }

        static func failure(_ message: String, data: [String: Any]? = nil) -> TurnOutcome {
            TurnOutcome(stopReason: nil, failure: message, errorData: data)
        }
    }

    enum PermissionCancelCause: Equatable {
        case userCancelled
        case deadline
        case invalidResponse
        case transportClosed
        case noResponse
    }

    enum PermissionChoice {
        case allow
        case reject
        case cancelled(PermissionCancelCause)
    }

    private static func hasTerminalReply(_ sample: TurnObservation) -> Bool {
        sample.replyFromDB && sample.origin == .assistant && !sample.blocksFinish
            && sample.approval == nil && !sample.waitingForInput && !sample.hasToolConsentBlock
            && (sample.dbCompletion == .complete || sample.dbCompletion == .stopped)
    }

    /// A missing or unverified approval target does not justify another UI action.
    private func recordUnsettledPermissionStopIfNeeded(sample: TurnObservation, control: TurnControl) {
        if !Self.hasTerminalReply(sample) && control.lastStopEvidence() == nil {
            control.recordStopEvidence(.notAttempted)
        }
    }

    private static func permissionFailureIsolationData(
        sample: TurnObservation,
        evidence: StopTurnEvidence?
    ) -> [String: Any]? {
        guard !hasTerminalReply(sample) else { return nil }
        if let evidence, evidence.stopConfirmed { return nil }
        if let merged = TurnIsolationCoordinator.attachStopUnconfirmedData(to: nil, evidence: evidence) {
            return merged
        }
        return ["code": "STOP_UNCONFIRMED", "stopConfirmed": false]
    }

    func runTurn(
        host: TurnExecutionHost,
        record: SessionRecord,
        text: String,
        control: TurnControl,
        adapter: ClientAdapter? = nil,
        attachments: [PromptAttachment] = [],
        unhandledPromptBlocks: [UnhandledPromptBlock] = [],
        approvalClickRetryPolicy: ApprovalClickRetryPolicy? = nil
    ) -> TurnOutcome {
        host.beginTurnLifecycle(sessionId: record.sessionId)
        defer {
            let cleanup = host.completeTurnLifecycle(sessionId: record.sessionId)
            driver.endObservation()
            if cleanup.shouldRelease {
                let chat = cleanup.trackedChatUUID.isEmpty ? record.chatUUID : cleanup.trackedChatUUID
                if !chat.isEmpty {
                    driver.releaseSession(chatUUID: chat)
                }
            }
        }
        defer { cleanupTemporaryAttachments(attachments) }
        let environment = runtimeEnvironment
        let locale = L10n.resolve(environment: environment)
        if transport.outputClosed || control.isOutputClosed() {
            return .failure(
                L10n.acpTurnDeliveryFailed(locale: locale),
                data: [
                    "code": TurnTerminalOutcome.outcomeFailedCode,
                    "reason": "transport-closed",
                    "partial": false,
                ]
            )
        }
        if control.isCancelled() { return .stop("cancelled") }
        host.refreshUnsettledTurnClearance(sessionId: record.sessionId, record: record)
        switch host.verifyTurnIsolationAdmission(record: record) {
        case .allowed:
            break
        case .blockedUnsettled:
            return .failure(L10n.acpTurnFailed(locale: locale), data: ["code": "UNSETTLED_TURN", "stopConfirmed": false])
        case .groupLeaseBusy:
            return .failure(L10n.acpTurnAlreadyInProgress(locale: locale))
        case .sidecarUnreadable:
            return .failure(
                L10n.acpTurnFailed(locale: locale),
                data: ["code": "RECOVERY_SIDECAR_UNREADABLE", "stopConfirmed": false]
            )
        }
        if transport.outputClosed || control.isOutputClosed() {
            return .failure(
                L10n.acpTurnDeliveryFailed(locale: locale),
                data: [
                    "code": TurnTerminalOutcome.outcomeFailedCode,
                    "reason": "transport-closed",
                    "partial": false,
                ]
            )
        }
        let submitted: SubmittedTurn
        switch submissionCoordinator.submit(
            host: host,
            record: record,
            text: text,
            control: control,
            adapter: adapter,
            attachments: attachments,
            unhandledPromptBlocks: unhandledPromptBlocks,
            environment: environment
        ) {
        case .finished(let outcome):
            return outcome
        case .submitted(let value):
            submitted = value
        }
        var stored = submitted.stored
        let selected = submitted.selected
        let chatUUID = submitted.chatUUID
        let turnId = submitted.turnId
        let trace = submitted.trace
        var obsSeq = 0
        var polls = 0
        var counters = TurnDispatchCounters()
        var lastDbFingerprint = ""

        let turnTag = "t\(stored.turnCount)-\(turnId)"
        let engine = TurnEngine(
            thoughtPrefix: "thought-\(turnTag)",
            dbSettle: submitted.dbSettle,
            dbCompleteSettle: submitted.dbCompleteSettle,
            unresolvedConsentGrace: RuntimeConfig.unresolvedConsentGrace(environment: environment),
            locale: locale
        )
        let env = runtimeEnvironment
        let mediaDirectory = GeneratedImageMediaStore.resolvedDirectory(environment: env)
        let artifactDirectory = DocumentArtifactStore.resolvedDirectory(environment: env)
        let presenter = selected.makeTurnPresenter(
            turnTag: turnTag,
            locale: locale,
            mediaDirectory: mediaDirectory,
            artifactDirectory: artifactDirectory
        )
        defer {
            DocumentArtifactStore.clearTurnProtection()
            GeneratedImageMediaStore.clearTurnProtection()
        }
        let imageExport = imageExportCoordinator.makeInitialState(chatUUID: chatUUID)
        var permissions = PermissionGate()
        let clickRetryPolicy = approvalClickRetryPolicy ?? ApprovalClickRetryPolicy.from(environment: environment)
        let convergenceTimeout = RuntimeConfig.permissionConvergenceTimeout(environment: environment)
        let allowConvergenceTimeout = RuntimeConfig.allowPermissionConvergenceTimeout(environment: environment)
        var approvalClick = ApprovalClickCoordinator(policy: clickRetryPolicy)
        var lastLog = Date.distantPast
        let turnTimeout = RuntimeConfig.turnTimeout(environment: environment)
        let errorGrace = RuntimeConfig.errorGrace(environment: environment)
        var errorGraceTracker = TurnErrorGraceTracker(graceInterval: errorGrace)
        let deadline = turnTimeout.map { Date().addingTimeInterval($0) }
        imageExport.deadline = deadline
        var lastSample = TurnObservation(markdown: "", stopVisible: false, byteSize: 0)
        let stallTimeout = RuntimeConfig.stallTimeout(environment: environment)
        let maxResultRetryDuration = RuntimeConfig.resultRetryTimeout(environment: environment)
        var watchdog = TurnStallWatchdog(timeout: stallTimeout)
        var retryingSince: Date?
        var retryExhausted = false
        // Successful primary reads reset Storage's transient timer even when every
        // confirmation is busy. Keep a separate grace across unchanged primaries.
        var confirmationErrors = TurnErrorGraceTracker(
            graceInterval: min(stallTimeout, DBTurnCoordinator.defaultTransientGrace)
        )
        var stall: TurnStallWatchdog.Expiry?
        let turnLoopStartedAt = Date()
        var noUserRowWaitStartedAt: Date? = nil
        var inPendingUserRowPhase = false

        // PermissionGate mutates on resume. Share one decision per read with the finish path.
        func observeProgress(_ sample: TurnObservation, now: TimeInterval) -> Bool {
            let recovering = !sample.blocksFinish && sample.approval == nil && permissions.blocksFinish(
                cardVisible: false, stopVisible: sample.stopVisible,
                answer: sample.markdown, byteSize: sample.byteSize, now: now
            )
            stall = watchdog.observe(
                sample, waiting: recovering || sample.approval != nil,
                minimumWindow: engine.minimumFinishWindow(for: sample)
            )
            if watchdog.didReset { confirmationErrors.reset() }
            return recovering
        }

        func failObservation(
            _ sample: TurnObservation,
            shouldStop: Bool,
            noUserRowTimeoutSnapshot: NoUserRowTimeoutSnapshot? = nil,
            preProbeWaitMs: Int? = nil
        ) -> TurnOutcome {
            if shouldStop {
                _ = TurnStopCoordinator.stopIfNeeded(
                    driver: driver,
                    chatUUID: chatUUID,
                    control: control,
                    selectedOnly: true
                )
            }
            if !shouldStop && control.lastStopEvidence() == nil { control.recordStopEvidence(.notAttempted) }
            if sample.dbDiagnostic == "no-user-row-timeout" {
                let timeoutSec = DBTurnCoordinator.resolvedNoUserRowTimeout(environment: environment)
                let waitAnchor = noUserRowWaitStartedAt ?? turnLoopStartedAt
                let waitMs = preProbeWaitMs ?? max(0, Int((Date().timeIntervalSince(waitAnchor) * 1000).rounded()))
                let probeFields = NoUserRowTimeoutDiagnostics.logFields(snapshot: noUserRowTimeoutSnapshot)
                turnLog.layer(
                    "engine",
                    turnId: turnId,
                    obsSeq: obsSeq,
                    event: "no_user_row_timeout",
                    fields: "timeoutSec=\(timeoutSec) waitMs=\(waitMs) \(probeFields)"
                )
            }
            dispatch(
                output: engine.markFailed(reason: "error"),
                presenter: presenter,
                sessionId: stored.sessionId,
                turnId: turnId,
                obsSeq: obsSeq,
                sample: sample,
                trace: trace,
                chatUUID: chatUUID,
                imageExport: imageExport,
                control: control,
                counters: &counters
            )
            trace.recordEngineEvent(event: "fail", obsSeq: obsSeq, reason: "error")
            let outcome = failureAnnotator.annotate(
                message: L10n.Errors.renderMessage(sample.error ?? "error", locale: locale),
                plausible: GeminiRuntimeDriftHint.isDriftPlausible(kind: nil, invariantMessage: sample.error),
                reason: "observation_error",
                turnId: turnId,
                obsSeq: obsSeq,
                locale: locale
            )
            recorder.logEnd(
                trace: trace, turnId: turnId, obsSeq: obsSeq, stopReason: "failure", because: "error",
                sample: sample, engine: engine, polls: polls, counters: counters
            )
            return outcome
        }

        func isFreshResultEvidence(_ sample: TurnObservation) -> Bool {
            sample.origin == .assistant
                && sample.dbDiagnostic != "transient-error"
                && sample.dbDiagnostic != "transient-timeout"
                && sample.dbDiagnostic != "hard-failure"
                && (sample.resultEvidence == .failed || sample.resultEvidence == .unknown)
        }

        func hasPartialOutput() -> Bool {
            counters.hasPartialOutput
        }

        func finishDeliveryClosedTurn(_ sample: TurnObservation) -> TurnOutcome {
            let stopped = TurnStopCoordinator.stopIfNeeded(
                driver: driver,
                chatUUID: chatUUID,
                control: control,
                selectedOnly: false
            )
            _ = stopped
            let reason = "transport-closed"
            let partial = hasPartialOutput()
            var data: [String: Any] = [
                "code": TurnTerminalOutcome.outcomeFailedCode,
                "reason": reason,
                "partial": partial,
            ]
            data = TurnIsolationCoordinator.attachStopUnconfirmedData(
                to: data,
                evidence: control.lastStopEvidence()
            ) ?? data
            trace.recordEngineEvent(event: "fail", obsSeq: obsSeq, reason: reason)
            recorder.logEnd(
                trace: trace, turnId: turnId, obsSeq: obsSeq, stopReason: "failure", because: reason,
                sample: sample, engine: engine, polls: polls, counters: counters
            )
            return .failure(L10n.acpTurnDeliveryFailed(locale: locale), data: data)
        }

        func finishResultEvidenceTurn(_ sample: TurnObservation) -> TurnOutcome {
            let isUnknown = sample.resultEvidence == .unknown
            let reason = isUnknown ? "db-result-unknown" : "db-result-failed"
            let terminal = isUnknown
                ? TurnTerminalOutcome.unknown(reason: reason)
                : TurnTerminalOutcome.failure(reason: reason)
            dispatch(
                output: engine.finishFailure(
                    TurnEngineInput(
                        observation: sample,
                        obsSeq: obsSeq,
                        now: Date().timeIntervalSince1970,
                        commitFinal: true
                    ),
                    reason: reason,
                    terminal: terminal
                ),
                presenter: presenter,
                sessionId: stored.sessionId,
                turnId: turnId,
                obsSeq: obsSeq,
                sample: sample,
                trace: trace,
                chatUUID: chatUUID,
                imageExport: imageExport,
                control: control,
                counters: &counters
            )
            if isUnknown {
                _ = TurnStopCoordinator.stopIfNeeded(
                    driver: driver,
                    chatUUID: chatUUID,
                    control: control,
                    selectedOnly: true
                )
                if control.lastStopEvidence() == nil {
                    control.recordStopEvidence(.notAttempted)
                }
            }
            var data: [String: Any] = [
                "code": terminal.errorCode ?? TurnTerminalOutcome.outcomeFailedCode,
                "reason": reason,
                "partial": hasPartialOutput(),
            ]
            if isUnknown, control.lastStopEvidence()?.stopConfirmed != true {
                data["stopConfirmed"] = false
            }
            let message = isUnknown
                ? L10n.acpTurnOutcomeUnknown(locale: locale)
                : L10n.acpTurnFailed(locale: locale)
            recorder.logEnd(
                trace: trace, turnId: turnId, obsSeq: obsSeq, stopReason: "failure", because: reason,
                sample: sample, engine: engine, polls: polls, counters: counters
            )
            return .failure(message, data: data)
        }

        while deadline.map({ Date() < $0 }) ?? true {
            if transport.outputClosed {
                return finishDeliveryClosedTurn(lastSample)
            }
            if control.isCancelled() { break }
            let observeStarted = Date()
            let sample = driver.observation(chatUUID: chatUUID)
            lastSample = sample
            polls += 1
            obsSeq += 1
            trace.polls = polls
            trace.source = TurnTrace.observationSource(sample)
            trace.thoughtLen = max(trace.thoughtLen, sample.thoughtText.count)
            trace.recordObservation(sample, obsSeq: obsSeq)
            if polls == 1 {
                recorder.logBaseline(chatUUID: chatUUID, sample: sample, turnId: turnId, obsSeq: obsSeq)
            }
            let now = Date().timeIntervalSince1970
            if Date().timeIntervalSince(lastLog) > 2 {
                lastLog = Date()
                let obsMs = max(0, Int((Date().timeIntervalSince(observeStarted) * 1000).rounded()))
                StderrLog.layer(
                    "ax",
                    turnId: turnId,
                    obsSeq: obsSeq,
                    event: "observe",
                    fields: "ms=\(obsMs) stop=\(sample.stopVisible ? 1 : 0) consent=\(sample.hasToolConsentBlock ? 1 : 0) src=\(TurnTrace.observationSource(sample)) answerLen=\(sample.markdown.count) thoughtLen=\(sample.thoughtText.count) err=\(sample.error == nil ? 0 : 1)"
                )
                turnLog.layer(
                    "ax",
                    turnId: turnId,
                    obsSeq: obsSeq,
                    event: "observe",
                    fields: "ms=\(obsMs) stop=\(sample.stopVisible ? 1 : 0) consent=\(sample.hasToolConsentBlock ? 1 : 0) src=\(TurnTrace.observationSource(sample))"
                )
            }
            recorder.logDBChange(
                sample: sample,
                turnId: turnId,
                obsSeq: obsSeq,
                first: polls == 1,
                lastFingerprint: &lastDbFingerprint
            )
            if isFreshResultEvidence(sample) {
                return finishResultEvidenceTurn(sample)
            }
            if sample.origin == .assistant,
               sample.dbDiagnostic != "transient-error",
               sample.dbDiagnostic != "transient-timeout",
               sample.dbDiagnostic != "hard-failure" {
                inPendingUserRowPhase = false
                noUserRowWaitStartedAt = nil
            }
            if sample.origin == .assistant,
               sample.dbDiagnostic != "transient-error",
               sample.dbDiagnostic != "transient-timeout",
               sample.dbDiagnostic != "hard-failure",
               sample.resultEvidence == .retrying {
                engine.resetShorterPrefixEvidence()
                if retryingSince == nil {
                    retryingSince = Date()
                } else if Date().timeIntervalSince(retryingSince!) >= maxResultRetryDuration {
                    retryExhausted = true
                    break
                }
                approvalClick.noteCardHidden()
                permissions.cardHidden()
                _ = observeProgress(sample, now: now)
                if stall != nil { break }
                driver.waitForNextPoll(timeout: pollTimeout(for: sample))
                continue
            } else if sample.origin == .assistant,
                      sample.origin != .heldAfterAssistant,
                      sample.dbDiagnostic != "transient-error",
                      sample.dbDiagnostic != "transient-timeout",
                      sample.dbDiagnostic != "hard-failure",
                      sample.resultEvidence != .retrying {
                retryingSince = nil
            }
            if sample.error != nil {
                let errorEval = errorGraceTracker.evaluate(diagnostic: sample.dbDiagnostic)
                if errorEval.shouldFail {
                    if sample.dbDiagnostic == "no-user-row-timeout" {
                        if transport.outputClosed || control.isOutputClosed() {
                            return finishDeliveryClosedTurn(sample)
                        }
                        if control.isCancelled() {
                            return finishClientCancelTurn(
                                chatUUID: chatUUID,
                                engine: engine,
                                presenter: presenter,
                                stored: stored,
                                turnId: turnId,
                                obsSeq: obsSeq,
                                sample: sample,
                                trace: trace,
                                imageExport: imageExport,
                                control: control,
                                counters: &counters,
                                polls: polls
                            )
                        }
                        let preProbeWaitMs = max(0, Int((Date().timeIntervalSince(noUserRowWaitStartedAt ?? turnLoopStartedAt) * 1000).rounded()))
                        let timeoutSnapshot = driver.probeNoUserRowTimeoutState(
                            chatUUID: chatUUID,
                            shouldCancel: { control.isCancelled() }
                        )
                        if transport.outputClosed || control.isOutputClosed() {
                            return finishDeliveryClosedTurn(sample)
                        }
                        if control.isCancelled() {
                            return finishClientCancelTurn(
                                chatUUID: chatUUID,
                                engine: engine,
                                presenter: presenter,
                                stored: stored,
                                turnId: turnId,
                                obsSeq: obsSeq,
                                sample: sample,
                                trace: trace,
                                imageExport: imageExport,
                                control: control,
                                counters: &counters,
                                polls: polls
                            )
                        }
                        if let deadline, Date() >= deadline {
                            break
                        }
                        return failObservation(
                            sample,
                            shouldStop: errorEval.shouldStopConversation,
                            noUserRowTimeoutSnapshot: timeoutSnapshot,
                            preProbeWaitMs: preProbeWaitMs
                        )
                    }
                    return failObservation(sample, shouldStop: errorEval.shouldStopConversation)
                }
                engine.resetShorterPrefixEvidence()
                driver.waitForNextPoll(timeout: driver.pollInterval)
                continue
            }
            errorGraceTracker.reset()
            if sample.dbDiagnostic == "no-user-row" {
                inPendingUserRowPhase = true
                if noUserRowWaitStartedAt == nil {
                    noUserRowWaitStartedAt = Date()
                }
            } else if sample.dbDiagnostic == "no-user-row-timeout" {
                inPendingUserRowPhase = true
            } else if sample.dbDiagnostic == "transient-error" || sample.dbDiagnostic == "transient-timeout" {
                // Keep pending-user phase and wait anchor intact across inconclusive DB reads.
            } else if sample.dbDiagnostic == "awaiting-assistant-row"
                || sample.dbDiagnostic == "no-assistant-row-timeout"
                || sample.origin == .assistant
                || sample.origin == .heldAfterAssistant
                || sample.latestRowPK != nil
                || !sample.markdown.isEmpty
                || sample.dbDiagnostic != nil {
                inPendingUserRowPhase = false
                noUserRowWaitStartedAt = nil
            }
            let recovering = observeProgress(sample, now: now)
            if let approval = sample.approval {
                let output = engine.process(TurnEngineInput(
                    observation: sample,
                    obsSeq: obsSeq,
                    now: now,
                    interrupt: .approval
                ))
                dispatch(
                    output: output,
                    presenter: presenter,
                    sessionId: stored.sessionId,
                    turnId: turnId,
                    obsSeq: obsSeq,
                    sample: sample,
                    trace: trace,
                    chatUUID: chatUUID,
                    imageExport: imageExport,
                    control: control,
                    counters: &counters
                )
                var lastPermissionFailureReason: String? = nil
                let step = permissionFlow.handleApprovalPoll(
                    approval: approval,
                    sample: sample,
                    sessionId: stored.sessionId,
                    chatUUID: chatUUID,
                    turnId: turnId,
                    obsSeq: obsSeq,
                    turnDeadline: deadline,
                    trace: trace,
                    control: control,
                    permissions: &permissions,
                    approvalClick: &approvalClick,
                    convergenceTimeout: convergenceTimeout,
                    allowConvergenceTimeout: allowConvergenceTimeout,
                    locale: locale,
                    finishClientCancel: {
                        finishClientCancelTurn(
                            chatUUID: chatUUID,
                            engine: engine,
                            presenter: presenter,
                            stored: stored,
                            turnId: turnId,
                            obsSeq: obsSeq,
                            sample: sample,
                            trace: trace,
                            imageExport: imageExport,
                            control: control,
                            counters: &counters,
                            polls: polls
                        )
                    },
                    finishPermissionCancel: {
                        finishPermissionDeadlineTurn(
                            chatUUID: chatUUID,
                            engine: engine,
                            presenter: presenter,
                            stored: stored,
                            turnId: turnId,
                            obsSeq: obsSeq,
                            sample: sample,
                            trace: trace,
                            imageExport: imageExport,
                            control: control,
                            counters: &counters,
                            polls: polls
                        )
                    },
                    onClickFailureReason: { lastPermissionFailureReason = $0 },
                    failPermissionClick: { message in
                        permissionClickTurnFailure(
                            message: message,
                            resolveReason: lastPermissionFailureReason,
                            engine: engine,
                            presenter: presenter,
                            sessionId: stored.sessionId,
                            turnId: turnId,
                            obsSeq: obsSeq,
                            sample: sample,
                            trace: trace,
                            chatUUID: chatUUID,
                            imageExport: imageExport,
                            control: control,
                            counters: &counters,
                            polls: polls,
                            locale: locale
                        )
                    },
                    finishResultEvidence: { refreshed in
                        finishResultEvidenceTurn(refreshed)
                    },
                    finishDeliveryClosed: {
                        finishDeliveryClosedTurn(sample)
                    },
                    finishConvergenceTimeout: { convergence in
                        let postClickCardToken = convergence.lastPostClickCardState?.rawValue ?? "-"
                        let postClickStopToken = convergence.lastPostClickStopAX.map { $0 ? "1" : "0" } ?? "-"
                        let secondaryToken = convergence.lastSecondaryOutcome?.logToken ?? "none"
                        let probeSecondaryToken = convergence.lastObservedProbeSecondaryOutcome?.logToken ?? "-"
                        let effectiveTimeout = convergence.effectiveConvergenceTimeout(
                            convergenceTimeout: convergenceTimeout,
                            allowConvergenceTimeout: allowConvergenceTimeout
                        )
                        let settleModeToken = convergence.resolvedSettleMode ?? convergence.settleModeToken(
                            at: Date().timeIntervalSince1970,
                            timeout: effectiveTimeout
                        )
                        if convergence.hasObservedNewReply {
                            let stopRequested = sample.stopVisible && !convergence.fastSettled
                            if !stopRequested && !Self.hasTerminalReply(sample) {
                                control.recordStopEvidence(.notAttempted)
                            }
                            if stopRequested {
                                _ = TurnStopCoordinator.stopIfNeeded(
                                    driver: driver,
                                    chatUUID: chatUUID,
                                    control: control,
                                    selectedOnly: true
                                )
                            }
                            let stopResultToken = TurnStopCoordinator.stopResultLogToken(
                                control: control,
                                requested: stopRequested
                            )
                            turnLog.layer(
                                "engine",
                                turnId: turnId,
                                obsSeq: obsSeq,
                                event: "consent_convergence_reply_settled",
                                fields: "reason=\(convergence.reasonCode) actionField=\(convergence.allowActionField.map(String.init) ?? "none") semantics=\(convergence.semantics) comp=\(sample.dbCompletion.label) postClickCard=\(postClickCardToken) postClickStopAX=\(postClickStopToken) secondary=\(secondaryToken) probeSecondary=\(probeSecondaryToken) settleMode=\(settleModeToken) stopRequested=\(stopRequested ? 1 : 0) stopResult=\(stopResultToken)"
                            )
                            trace.recordEngineEvent(event: "consent_convergence_reply_settled", obsSeq: obsSeq, reason: convergence.reasonCode)
                            dispatch(
                                output: engine.finishPostClickReplySettled(
                                    observation: sample,
                                    obsSeq: obsSeq,
                                    now: now,
                                    reason: "post-click-reply-settled",
                                    openToolFailureReason: convergence.failureDetail
                                ),
                                presenter: presenter,
                                sessionId: stored.sessionId,
                                turnId: turnId,
                                obsSeq: obsSeq,
                                sample: sample,
                                trace: trace,
                                chatUUID: chatUUID,
                                imageExport: imageExport,
                                control: control,
                                counters: &counters
                            )
                            return ended(
                                &stored,
                                because: "post-click-reply-settled",
                                sample: sample,
                                engine: engine,
                                trace: trace,
                                turnId: turnId,
                                obsSeq: obsSeq,
                                polls: polls,
                                counters: counters,
                                control: control,
                                chatUUID: chatUUID
                            )
                        }
                        let stopRequested = !convergence.fastSettled
                        if !stopRequested && !Self.hasTerminalReply(sample) {
                            control.recordStopEvidence(.notAttempted)
                        }
                        if stopRequested {
                            _ = TurnStopCoordinator.stopIfNeeded(
                                driver: driver,
                                chatUUID: chatUUID,
                                control: control,
                                selectedOnly: true
                            )
                        }
                        let stopResultToken = TurnStopCoordinator.stopResultLogToken(
                            control: control,
                            requested: stopRequested
                        )
                        turnLog.layer(
                            "engine",
                            turnId: turnId,
                            obsSeq: obsSeq,
                            event: "consent_convergence_timeout",
                            fields: "reason=\(convergence.reasonCode) actionField=\(convergence.allowActionField.map(String.init) ?? "none") semantics=\(convergence.semantics) postClickCard=\(postClickCardToken) postClickStopAX=\(postClickStopToken) secondary=\(secondaryToken) probeSecondary=\(probeSecondaryToken) settleMode=\(settleModeToken) stopRequested=\(stopRequested ? 1 : 0) stopResult=\(stopResultToken)"
                        )
                        trace.recordEngineEvent(event: "consent_convergence_timeout", obsSeq: obsSeq, reason: convergence.reasonCode)
                        dispatch(
                            output: engine.finishWithControlledConsentFailure(
                                obsSeq: obsSeq,
                                reason: convergence.reasonCode,
                                failureReason: convergence.failureDetail,
                                notice: convergence.noticeText
                            ),
                            presenter: presenter,
                            sessionId: stored.sessionId,
                            turnId: turnId,
                            obsSeq: obsSeq,
                            sample: sample,
                            trace: trace,
                            chatUUID: chatUUID,
                            imageExport: imageExport,
                            control: control,
                            counters: &counters
                        )
                        return ended(
                            &stored,
                            because: convergence.reasonCode,
                            sample: sample,
                            engine: engine,
                            trace: trace,
                            turnId: turnId,
                            obsSeq: obsSeq,
                            polls: polls,
                            counters: counters,
                            control: control,
                            chatUUID: chatUUID
                        )
                    },
                    onPermissionReverseWait: {
                        watchdog.suspendForPermissionReverseRequest(at: Date().timeIntervalSince1970)
                    }
                )
                switch step {
                case .finish(let outcome):
                    return outcome
                case .continueLoop(let skipDriverPollWait):
                    if !skipDriverPollWait {
                        driver.waitForNextPoll(timeout: driver.pollInterval)
                    }
                    continue
                }
            }
            approvalClick.noteCardHidden()
            permissions.cardHidden()
            let interrupt: TurnInterrupt? = sample.waitingForInput ? .waitingForUser : nil
            let output = engine.process(TurnEngineInput(
                observation: sample,
                obsSeq: obsSeq,
                now: now,
                interrupt: interrupt
            ))
            dispatch(
                output: output,
                presenter: presenter,
                sessionId: stored.sessionId,
                turnId: turnId,
                obsSeq: obsSeq,
                sample: sample,
                trace: trace,
                chatUUID: chatUUID,
                imageExport: imageExport,
                control: control,
                counters: &counters
            )
            if sample.origin == .heldAfterAssistant || sample.blocksFinish || recovering {
                if stall != nil { break }
                driver.waitForNextPoll(timeout: pollTimeout(for: sample))
                continue
            }
            if sample.waitingForInput
                && !sample.browserWaitingForUser
                && engine.phase == .waitingUser
                && output.readyToFinish
                && output.because != TurnEngine.unresolvedConsentBlockReason {
                let blockedOutput = engine.finish(TurnEngineInput(
                    observation: sample,
                    obsSeq: obsSeq,
                    now: now,
                    commitFinal: true
                ))
                dispatch(
                    output: blockedOutput,
                    presenter: presenter,
                    sessionId: stored.sessionId,
                    turnId: turnId,
                    obsSeq: obsSeq,
                    sample: sample,
                    trace: trace,
                    chatUUID: chatUUID,
                    imageExport: imageExport,
                    control: control,
                    counters: &counters
                )
                if transport.outputClosed || control.isOutputClosed() {
                    return finishDeliveryClosedTurn(sample)
                }
                if blockedOutput.needsReconcile || !engine.turnHasEnded {
                    driver.waitForNextPoll(timeout: pollTimeout(for: sample))
                    continue
                }
                return ended(
                    &stored, because: "waitingForUser", sample: sample, engine: engine, trace: trace,
                    turnId: turnId, obsSeq: obsSeq, polls: polls, counters: counters,
                    control: control, chatUUID: chatUUID
                )
            }
            if output.readyToFinish {
                let finalSample = driver.observation(chatUUID: chatUUID)
                lastSample = finalSample
                polls += 1
                obsSeq += 1
                trace.polls = polls
                trace.source = TurnTrace.observationSource(finalSample)
                trace.thoughtLen = max(trace.thoughtLen, finalSample.thoughtText.count)
                trace.recordObservation(finalSample, obsSeq: obsSeq)
                recorder.logDBChange(
                    sample: finalSample,
                    turnId: turnId,
                    obsSeq: obsSeq,
                    first: false,
                    lastFingerprint: &lastDbFingerprint
                )
                if transport.outputClosed {
                    return finishDeliveryClosedTurn(finalSample)
                }
                if isFreshResultEvidence(finalSample) {
                    return finishResultEvidenceTurn(finalSample)
                }
                if finalSample.origin == .assistant,
                   finalSample.dbDiagnostic != "transient-error",
                   finalSample.dbDiagnostic != "transient-timeout",
                   finalSample.dbDiagnostic != "hard-failure",
                   finalSample.resultEvidence == .retrying {
                    engine.resetShorterPrefixEvidence()
                    if retryingSince == nil {
                        retryingSince = Date()
                    } else if Date().timeIntervalSince(retryingSince!) >= maxResultRetryDuration {
                        retryExhausted = true
                        break
                    }
                    _ = observeProgress(finalSample, now: Date().timeIntervalSince1970)
                    if stall != nil { break }
                    driver.waitForNextPoll(timeout: pollTimeout(for: finalSample))
                    continue
                }
                if finalSample.error != nil || finalSample.dbDiagnostic == "transient-error" {
                    let errorEval = confirmationErrors.evaluate(diagnostic: finalSample.dbDiagnostic)
                    if errorEval.shouldFail {
                        var failed = finalSample
                        if failed.error == nil {
                            failed.error = "DB reply temporarily unavailable: confirmation timeout"
                        }
                        return failObservation(failed, shouldStop: errorEval.shouldStopConversation)
                    }
                    engine.resetShorterPrefixEvidence()
                    driver.waitForNextPoll(timeout: driver.pollInterval)
                    continue
                }
                if finalSample.origin == .assistant { confirmationErrors.reset() }
                let finalNow = Date().timeIntervalSince1970
                let finalRecovering = observeProgress(finalSample, now: finalNow)
                let step = finalizationCoordinator.confirmAndFinalize(
                    previousSample: sample,
                    finalSample: finalSample,
                    finalNow: finalNow,
                    engine: engine,
                    trace: trace,
                    turnId: turnId,
                    obsSeq: obsSeq,
                    control: control,
                    recovering: finalRecovering,
                    dispatch: { output in
                        dispatch(
                            output: output,
                            presenter: presenter,
                            sessionId: stored.sessionId,
                            turnId: turnId,
                            obsSeq: obsSeq,
                            sample: finalSample,
                            trace: trace,
                            chatUUID: chatUUID,
                            imageExport: imageExport,
                            control: control,
                            counters: &counters
                        )
                    },
                    finishClientCancel: {
                        finishClientCancelTurn(
                            chatUUID: chatUUID,
                            engine: engine,
                            presenter: presenter,
                            stored: stored,
                            turnId: turnId,
                            obsSeq: obsSeq,
                            sample: finalSample,
                            trace: trace,
                            imageExport: imageExport,
                            control: control,
                            counters: &counters,
                            polls: polls
                        )
                    },
                    finishDeliveryClosed: {
                        finishDeliveryClosedTurn(finalSample)
                    },
                    finishEnded: { because in
                        if because == TurnEngine.unresolvedConsentBlockReason {
                            recordUnsettledPermissionStopIfNeeded(sample: finalSample,
                                control: control
                            )
                        }
                        return ended(
                            &stored, because: because, sample: finalSample, engine: engine, trace: trace,
                            turnId: turnId, obsSeq: obsSeq, polls: polls, counters: counters,
                            control: control, chatUUID: chatUUID
                        )
                    }
                )
                if case .finish(let outcome) = step { return outcome }
            }
            if stall != nil { break }
            driver.waitForNextPoll(timeout: pollTimeout(for: lastSample))
        }
        // Cancellation and the explicit whole-turn deadline take priority even
        // when they arrive during the same read that exhausted the idle window.
        if transport.outputClosed || control.isOutputClosed() {
            return finishDeliveryClosedTurn(lastSample)
        }
        if control.isCancelled() {
            return finishClientCancelTurn(
                chatUUID: chatUUID,
                engine: engine,
                presenter: presenter,
                stored: stored,
                turnId: turnId,
                obsSeq: obsSeq,
                sample: lastSample,
                trace: trace,
                imageExport: imageExport,
                control: control,
                counters: &counters,
                polls: polls
            )
        }
        if let deadline, Date() >= deadline { stall = nil }
        let skipStopForNoUserRow = stall == nil && inPendingUserRowPhase
        if skipStopForNoUserRow { control.recordStopEvidence(.notAttempted) }
        let stopped = skipStopForNoUserRow
            ? false
            : TurnStopCoordinator.stopIfNeeded(
                driver: driver,
                chatUUID: chatUUID,
                control: control,
                selectedOnly: true
            )
        let reason = retryExhausted
            ? "db-retry-exhausted"
            : (stall == nil ? "timeout" : "post_assistant_stall")
        var fields = "because=\(reason)"
        if let stall {
            fields += " window=\(Self.timeoutLabel(stall.window)) elapsed=\(Self.timeoutLabel(stall.elapsed))"
            fields += " origin=\(stall.origin.rawValue) polls=\(polls) stop=\(stopped ? 1 : 0)"
        }
        dispatch(
            output: engine.markFailed(reason: reason),
            presenter: presenter,
            sessionId: stored.sessionId,
            turnId: turnId,
            obsSeq: obsSeq,
            sample: lastSample,
            trace: trace,
            chatUUID: chatUUID,
            imageExport: imageExport,
            control: control,
            counters: &counters
        )
        trace.recordEngineEvent(event: "fail", obsSeq: obsSeq, reason: reason)
        trace.recordEngineEvent(event: "cancel", obsSeq: obsSeq, reason: reason)
        turnLog.layer("engine", turnId: turnId, obsSeq: obsSeq, event: "cancel", fields: fields)
        var timeoutData: [String: Any]? = (stall != nil || retryExhausted)
            ? ["code": TurnTerminalOutcome.outcomeFailedCode, "reason": reason]
            : nil
        if let deadline, Date() >= deadline, stall == nil {
            timeoutData = [
                "code": TurnTerminalOutcome.outcomeFailedCode,
                "reason": retryExhausted ? "db-retry-exhausted" : "turn-timeout",
            ]
        }
        if counters.hasPartialOutput {
            if timeoutData != nil {
                timeoutData?["partial"] = true
            }
        }
        timeoutData = TurnIsolationCoordinator.attachStopUnconfirmedData(
            to: timeoutData,
            evidence: control.lastStopEvidence()
        )
        let failureMessage: String
        if retryExhausted {
            failureMessage = L10n.acpTurnFailed(locale: locale)
        } else if let stall {
            failureMessage = L10n.acpPostAssistantStall(seconds: Self.timeoutLabel(stall.window), locale: locale)
        } else if timeoutData?["reason"] as? String == "turn-timeout" {
            failureMessage = L10n.acpTurnTimeout(seconds: Self.timeoutLabel(turnTimeout ?? 0), locale: locale)
        } else {
            failureMessage = L10n.acpTurnTimeout(seconds: Self.timeoutLabel(turnTimeout ?? 0), locale: locale)
        }
        let outcome = failureAnnotator.annotate(
            message: failureMessage,
            errorData: timeoutData,
            plausible: true,
            reason: reason,
            turnId: turnId,
            obsSeq: obsSeq,
            locale: locale
        )
        recorder.logEnd(
            trace: trace, turnId: turnId, obsSeq: obsSeq, stopReason: "failure", because: reason,
            sample: nil, engine: engine, polls: polls, counters: counters
        )
        return outcome
    }

    static func timeoutLabel(_ seconds: TimeInterval) -> String {
        TurnPollPolicy.timeoutLabel(seconds)
    }

    func ended(
        _ stored: inout SessionRecord,
        because: String,
        sample: TurnObservation,
        engine: TurnEngine,
        trace: TurnTrace,
        turnId: String,
        obsSeq: Int,
        polls: Int,
        counters: TurnDispatchCounters,
        control: TurnControl? = nil,
        chatUUID: String? = nil
    ) -> TurnOutcome {
        let now = Date().timeIntervalSince1970
        stored.updatedAt = now
        if sessions.get(stored.sessionId) != nil {
            switch sessions.mutate(stored.sessionId, { record in
                record.updatedAt = now
            }) {
            case .written, .unchanged:
                break
            case .notFound:
                StderrLog.write("turn end persistence skipped missing sessionId=\(stored.sessionId)")
            case .failed:
                StderrLog.write("turn end persistence failed sessionId=\(stored.sessionId)")
            }
        } else {
            StderrLog.write(
                "turn end persistence skipped missing sessionId=\(stored.sessionId); not recreating from stale snapshot"
            )
        }
        if counters.missingImage || sample.missingGeneratedImage {
            recorder.logEnd(
                trace: trace, turnId: turnId, obsSeq: obsSeq, stopReason: "failure", because: "image-unavailable",
                sample: sample, engine: engine, polls: polls, counters: counters
            )
            return .failure(L10n.acpImageUnavailable(locale: L10n.resolve(environment: runtimeEnvironment)),
                            data: ["code": "IMAGE_UNAVAILABLE"])
        }
        let terminal = TurnTerminalOutcome.fromFinishBecause(because)
        if terminal.isError {
            let locale = L10n.resolve(environment: runtimeEnvironment)
            let hasPartial = counters.hasPartialOutput
            if terminal.kind == .unknown, let control {
                if let chatUUID, !chatUUID.isEmpty {
                    _ = TurnStopCoordinator.stopIfNeeded(
                        driver: driver,
                        chatUUID: chatUUID,
                        control: control,
                        selectedOnly: true
                    )
                }
                if control.lastStopEvidence() == nil {
                    control.recordStopEvidence(.notAttempted)
                }
            }
            var errorData: [String: Any] = [
                "code": terminal.errorCode ?? TurnTerminalOutcome.outcomeUnknownCode,
                "reason": because,
                "partial": hasPartial,
            ]
            if terminal.kind == .unknown, control?.lastStopEvidence()?.stopConfirmed != true {
                errorData["stopConfirmed"] = false
            }
            recorder.logEnd(
                trace: trace, turnId: turnId, obsSeq: obsSeq, stopReason: "failure", because: because,
                sample: sample, engine: engine, polls: polls, counters: counters
            )
            return .failure(
                terminal.kind == .unknown ? L10n.acpTurnOutcomeUnknown(locale: locale) : L10n.acpTurnFailed(locale: locale),
                data: errorData
            )
        }
        recorder.logEnd(
            trace: trace, turnId: turnId, obsSeq: obsSeq, stopReason: terminal.acpStopReason, because: because,
            sample: sample, engine: engine, polls: polls, counters: counters
        )
        return .stop(terminal.acpStopReason)
    }

    func pollTimeout(for sample: TurnObservation) -> TimeInterval {
        TurnPollPolicy.pollTimeout(
            for: sample,
            fastInterval: driver.fastPollInterval,
            defaultInterval: driver.pollInterval
        )
    }

    func requestPermission(
        sessionId: String,
        approval: ApprovalRequest,
        turnId: String,
        obsSeq: Int,
        trace: TurnTrace? = nil
    ) -> PermissionChoice {
        permissionFlow.requestPermission(
            sessionId: sessionId,
            approval: approval,
            turnId: turnId,
            obsSeq: obsSeq,
            trace: trace
        )
    }

    func needsReconcile(_ update: StreamUpdate) -> Bool {
        TurnPollPolicy.needsReconcile(update)
    }

    func emit(sessionId: String, kind: String, text: String, messageId: String? = nil) {
        emitter.emit(sessionId: sessionId, kind: kind, text: text, messageId: messageId)
    }

    func emitToolCall(
        sessionId: String,
        toolCallId: String,
        title: String,
        kind: String,
        status: String,
        isUpdate: Bool,
        rawInput: [String: String],
        contentText: String?
    ) {
        emitter.emitToolCall(
            sessionId: sessionId,
            toolCallId: toolCallId,
            title: title,
            kind: kind,
            status: status,
            isUpdate: isUpdate,
            rawInput: rawInput,
            contentText: contentText
        )
    }

    func emitImageBlock(sessionId: String, dataBase64: String, mimeType: String, messageId: String?) {
        emitter.emitImageBlock(sessionId: sessionId, dataBase64: dataBase64, mimeType: mimeType, messageId: messageId)
    }

    private func finishPermissionDeadlineTurn(
        chatUUID: String,
        engine: TurnEngine,
        presenter: TurnPresenter,
        stored: SessionRecord,
        turnId: String,
        obsSeq: Int,
        sample: TurnObservation,
        trace: TurnTrace,
        imageExport: ImageExportTurnState,
        control: TurnControl,
        counters: inout TurnDispatchCounters,
        polls: Int
    ) -> TurnOutcome {
        let stopped = TurnStopCoordinator.stopIfNeeded(
            driver: driver,
            chatUUID: chatUUID,
            control: control,
            selectedOnly: false
        )
        let stopConfirmed = control.lastStopEvidence()?.stopConfirmed ?? stopped
        let locale = L10n.resolve(environment: runtimeEnvironment)
        let failureReason = "permission-deadline"
        turnLog.layer("engine", turnId: turnId, obsSeq: obsSeq, event: "fail", fields: "because=\(failureReason)")
        trace.recordEngineEvent(event: "fail", obsSeq: obsSeq, reason: failureReason)
        dispatch(
            output: engine.markFailed(reason: failureReason),
            presenter: presenter,
            sessionId: stored.sessionId,
            turnId: turnId,
            obsSeq: obsSeq,
            sample: sample,
            trace: trace,
            chatUUID: chatUUID,
            imageExport: imageExport,
            control: control,
            counters: &counters
        )
        var data: [String: Any] = [
            "code": TurnTerminalOutcome.outcomeFailedCode,
            "reason": failureReason,
            "stopConfirmed": stopConfirmed,
        ]
        if counters.hasPartialOutput { data["partial"] = true }
        data = TurnIsolationCoordinator.attachStopUnconfirmedData(to: data, evidence: control.lastStopEvidence()) ?? data
        recorder.logEnd(
            trace: trace, turnId: turnId, obsSeq: obsSeq, stopReason: "failure", because: failureReason,
            sample: sample, engine: engine, polls: polls, counters: counters
        )
        return failureAnnotator.annotate(
            message: L10n.acpTurnFailed(locale: locale),
            errorData: data,
            plausible: true,
            reason: failureReason,
            turnId: turnId,
            obsSeq: obsSeq,
            locale: locale
        )
    }

    private func finishClientCancelTurn(
        chatUUID: String,
        engine: TurnEngine,
        presenter: TurnPresenter,
        stored: SessionRecord,
        turnId: String,
        obsSeq: Int,
        sample: TurnObservation,
        trace: TurnTrace,
        imageExport: ImageExportTurnState,
        control: TurnControl,
        counters: inout TurnDispatchCounters,
        polls: Int
    ) -> TurnOutcome {
        _ = TurnStopCoordinator.stopIfNeeded(
            driver: driver,
            chatUUID: chatUUID,
            control: control,
            selectedOnly: false
        )
        turnLog.layer("engine", turnId: turnId, obsSeq: obsSeq, event: "cancel", fields: "because=client")
        trace.recordEngineEvent(event: "cancel", obsSeq: obsSeq, reason: "client")
        dispatch(
            output: engine.markStopped(reason: "client"),
            presenter: presenter,
            sessionId: stored.sessionId,
            turnId: turnId,
            obsSeq: obsSeq,
            sample: sample,
            trace: trace,
            chatUUID: chatUUID,
            imageExport: imageExport,
            control: control,
            counters: &counters
        )
        if let evidence = control.lastStopEvidence(), evidence.axPressed, !evidence.stopConfirmed {
            let locale = L10n.resolve(environment: runtimeEnvironment)
            let cancelData = TurnIsolationCoordinator.attachStopUnconfirmedData(to: nil, evidence: evidence)
            recorder.logEnd(
                trace: trace, turnId: turnId, obsSeq: obsSeq, stopReason: "failure", because: "stop_unconfirmed",
                sample: sample, engine: engine, polls: polls, counters: counters
            )
            return failureAnnotator.annotate(
                message: L10n.acpTurnFailed(locale: locale),
                errorData: cancelData,
                plausible: false,
                reason: "stop_unconfirmed",
                turnId: turnId,
                obsSeq: obsSeq,
                locale: locale
            )
        }
        recorder.logEnd(
            trace: trace, turnId: turnId, obsSeq: obsSeq, stopReason: "cancelled", because: "client",
            sample: sample, engine: engine, polls: polls, counters: counters
        )
        return .stop("cancelled")
    }

    private func permissionClickTurnFailure(
        message: String,
        resolveReason: String?,
        engine: TurnEngine,
        presenter: TurnPresenter,
        sessionId: String,
        turnId: String,
        obsSeq: Int,
        sample: TurnObservation,
        trace: TurnTrace,
        chatUUID: String,
        imageExport: ImageExportTurnState,
        control: TurnControl,
        counters: inout TurnDispatchCounters,
        polls: Int,
        locale: AppLocale
    ) -> TurnOutcome {
        recordUnsettledPermissionStopIfNeeded(sample: sample, control: control)
        dispatch(
            output: engine.markFailed(reason: "permission-click"),
            presenter: presenter,
            sessionId: sessionId,
            turnId: turnId,
            obsSeq: obsSeq,
            sample: sample,
            trace: trace,
            chatUUID: chatUUID,
            imageExport: imageExport,
            control: control,
            counters: &counters
        )
        trace.recordEngineEvent(event: "fail", obsSeq: obsSeq, reason: "permission-click")
        let plausible = GeminiRuntimeDriftHint.isDriftPlausible(kind: nil, invariantMessage: message)
            && GeminiRuntimeDriftHint.isDriftPlausiblePermissionClickReason(resolveReason)
        let renderedMessage = L10n.Errors.renderMessage(message, locale: locale)
        let isolationData = Self.permissionFailureIsolationData(
            sample: sample,
            evidence: control.lastStopEvidence()
        )
        let outcome = failureAnnotator.annotate(
            message: renderedMessage,
            errorData: isolationData,
            plausible: plausible,
            reason: "permission_click",
            turnId: turnId,
            obsSeq: obsSeq,
            locale: locale
        )
        recorder.logEnd(
            trace: trace, turnId: turnId, obsSeq: obsSeq, stopReason: "failure", because: "permission-click",
            sample: sample, engine: engine, polls: polls, counters: counters
        )
        return outcome
    }

    private func dispatch(
        output: TurnEngineOutput,
        presenter: TurnPresenter,
        sessionId: String,
        turnId: String,
        obsSeq: Int,
        sample: TurnObservation,
        trace: TurnTrace,
        chatUUID: String,
        imageExport: ImageExportTurnState,
        control: TurnControl,
        counters: inout TurnDispatchCounters
    ) {
        var output = output
        let failurePhase = output.phase == .stopped || output.phase == .failed
            || sample.dbCompletion == .stopped || sample.wasStopped || sample.error != nil
        let pastDeadline = imageExport.deadline.map { Date() >= $0 } ?? false
        let allowNewAXImageExport = !control.isCancelled() && !failurePhase && !pastDeadline
        output.events = imageExportCoordinator.materializeGeneratedImages(
            events: output.events,
            chatUUID: chatUUID,
            turnId: turnId,
            obsSeq: obsSeq,
            sample: sample,
            finishing: output.canFinish || output.terminal != nil,
            allowNewAXImageExport: allowNewAXImageExport,
            exportDeadline: imageExport.deadline,
            imageExport: imageExport,
            control: control
        )
        counters.missingImage = imageExport.missingImage
        turnLog.performBatch {
            self.recorder.recordEngineEvents(
                output.events,
                phase: output.phase,
                sample: sample,
                turnId: turnId,
                obsSeq: obsSeq,
                trace: trace,
                counters: &counters
            )
            let presented = presenter.present(output.events, obsSeq: obsSeq)
            self.emitter.emitPresented(
                presented,
                presenterClientID: presenter.clientID,
                sessionId: sessionId,
                turnId: turnId,
                obsSeq: obsSeq,
                trace: trace,
                counters: &counters
            )
        }
    }

    private func cleanupTemporaryAttachments(_ attachments: [PromptAttachment]) {
        promptInputImageStore.cleanup(attachments)
    }
}
