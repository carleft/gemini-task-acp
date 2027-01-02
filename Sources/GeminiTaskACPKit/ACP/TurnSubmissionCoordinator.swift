import Foundation

struct SubmittedTurn {
    var stored: SessionRecord
    var selected: ClientAdapter
    var chatUUID: String
    var firstTurn: Bool
    var turnId: String
    var trace: TurnTrace
    var dbSettle: TimeInterval
    var dbCompleteSettle: TimeInterval
}

enum TurnSubmissionResult {
    case submitted(SubmittedTurn)
    case finished(TurnExecutor.TurnOutcome)
}

/// Prepares the turn prompt, submits it via `AgentDriver`, handles pre-loop cancellation, and updates session state.
struct TurnSubmissionCoordinator {
    private let driver: AgentDriver
    private let sessions: SessionStore
    private let turnLog: TurnLog
    private let recorder: TurnTraceRecorder

    init(
        driver: AgentDriver,
        sessions: SessionStore,
        turnLog: TurnLog,
        recorder: TurnTraceRecorder
    ) {
        self.driver = driver
        self.sessions = sessions
        self.turnLog = turnLog
        self.recorder = recorder
    }

    func submit(
        host: TurnExecutionHost,
        record: SessionRecord,
        text: String,
        control: TurnControl,
        adapter: ClientAdapter?,
        attachments: [PromptAttachment],
        unhandledPromptBlocks: [UnhandledPromptBlock],
        environment: [String: String]
    ) -> TurnSubmissionResult {
        var stored: SessionRecord
        do {
            guard let fresh = try sessions.getFresh(record.sessionId), !fresh.deletionBlocked else {
                let locale = L10n.resolve(environment: environment)
                return .finished(.failure(L10n.acpUnknownSession(locale: locale)))
            }
            stored = fresh
        } catch {
            let locale = L10n.resolve(environment: environment)
            return .finished(.failure(L10n.acpTurnFailed(locale: locale)))
        }
        switch host.verifyTurnIsolationAdmission(record: stored) {
        case .allowed:
            break
        case .blockedUnsettled:
            return .finished(.failure(
                L10n.acpTurnFailed(locale: L10n.resolve(environment: environment)),
                data: ["code": "UNSETTLED_TURN", "stopConfirmed": false]
            ))
        case .groupLeaseBusy:
            return .finished(.failure(L10n.acpTurnAlreadyInProgress(locale: L10n.resolve(environment: environment))))
        case .sidecarUnreadable:
            return .finished(.failure(
                L10n.acpTurnFailed(locale: L10n.resolve(environment: environment)),
                data: ["code": "RECOVERY_SIDECAR_UNREADABLE", "stopConfirmed": false]
            ))
        }
        let firstTurn = stored.chatUUID.isEmpty
        let selected = adapter ?? host.currentAdapter()
        let scratchFirstTurn = firstTurn && selected.isFolderlessSession(
            cwd: stored.cwd,
            environment: environment,
            home: NSHomeDirectory()
        )
        let preparation = selected.preparePromptDetailed(text)
        let preparedText = preparation.text
        let prompt = firstTurn && !scratchFirstTurn ? "[Working Directory: \(stored.cwd)]\n\n\(preparedText)" : preparedText
        let turnId = String(UUID().uuidString.prefix(8)).lowercased()
        let replySource = "db"
        let trace = TurnTrace(env: environment)
        let turnStart = Date()
        let dbSettle = RuntimeConfig.dbSettleInterval(environment: environment)
        let dbCompleteSettle = RuntimeConfig.dbCompleteSettleInterval(environment: environment)
        turnLog.begin(
            sessionId: stored.sessionId,
            chatUUID: stored.chatUUID,
            prompt: preparedText,
            rawPromptLen: text.count,
            promptMode: selected.promptModeLabel,
            turnId: turnId,
            replySource: replySource,
            dbSettle: dbSettle,
            dbCompleteSettle: dbCompleteSettle,
            startedAt: turnStart
        )
        if let skipReason = preparation.compactSkipReason {
            turnLog.layer(
                "acp",
                turnId: turnId,
                obsSeq: 0,
                event: "compact_skipped",
                fields: "reason=\(skipReason) rawPromptLen=\(text.count) promptLen=\(preparedText.count)"
            )
            StderrLog.write(
                "compact_skipped turnId=\(turnId) reason=\(skipReason) rawPromptLen=\(text.count) promptLen=\(preparedText.count)"
            )
        }
        recorder.logPromptIngress(
            turnId: turnId,
            attachments: attachments,
            unhandledPromptBlocks: unhandledPromptBlocks,
            trace: nil
        )
        let chatUUID: String
        let sendStarted = Date()
        let consumedRequestedModel = RuntimeConfig.cleaned(stored.requestedModel)
        let requestedModel = consumedRequestedModel ?? ""
        do {
            guard let current = try sessions.getFresh(stored.sessionId), !current.deletionBlocked,
                  current.chatUUID == stored.chatUUID else {
                return .finished(.failure(L10n.acpTurnFailed(locale: L10n.resolve(environment: environment))))
            }
            stored = current
            switch host.verifyTurnIsolationAdmission(record: stored) {
            case .allowed:
                break
            case .blockedUnsettled:
                return .finished(.failure(
                    L10n.acpTurnFailed(locale: L10n.resolve(environment: environment)),
                    data: ["code": "UNSETTLED_TURN", "stopConfirmed": false]
                ))
            case .groupLeaseBusy:
                return .finished(.failure(L10n.acpTurnAlreadyInProgress(locale: L10n.resolve(environment: environment))))
            case .sidecarUnreadable:
                return .finished(.failure(
                    L10n.acpTurnFailed(locale: L10n.resolve(environment: environment)),
                    data: ["code": "RECOVERY_SIDECAR_UNREADABLE", "stopConfirmed": false]
                ))
            }
            chatUUID = try driver.submit(
                existingChatUUID: stored.chatUUID,
                mountDir: scratchFirstTurn ? "" : (firstTurn ? (stored.mountDir ?? "") : ""),
                model: requestedModel,
                prompt: prompt,
                attachments: attachments,
                shouldCancel: { control.isCancelled() }
            )
            let sendMs = max(0, Int((Date().timeIntervalSince(sendStarted) * 1000).rounded()))
            let submitDiag = driver.lastSubmitDiagnostics()
            let confirmToken = submitDiag?.confirm.rawValue ?? "unknown"
            let bindingToken = submitDiag?.binding.rawValue ?? "unknown"
            let failedTurnRetried = submitDiag?.failedTurnRetried == true
            var sendFields = "elapsedMs=\(sendMs) ok=1 confirm=\(confirmToken) binding=\(bindingToken)"
            if failedTurnRetried {
                sendFields += " failedTurnRetried=1"
                turnLog.layer(
                    "ax",
                    turnId: turnId,
                    obsSeq: 0,
                    event: "failed_turn_retry",
                    fields: "phase=submit_new clicked=1"
                )
            }
            turnLog.layer(
                "acp",
                turnId: turnId,
                obsSeq: 0,
                event: "send_prompt",
                fields: sendFields
            )
            host.recordTurnChatUUID(sessionId: stored.sessionId, chatUUID: chatUUID)
            host.snapshotIsolationBaseline(sessionId: stored.sessionId, chatUUID: chatUUID)
        } catch {
            let sendMs = max(0, Int((Date().timeIntervalSince(sendStarted) * 1000).rounded()))
            let driverError = error as? DriverError
            // Cancellation cannot undo an attempted send. Preserve the no-retry signal.
            let isMaybeSent = driverError?.maybeSent == true
            let outputClosed = control.isOutputClosed()
            let cancelled = driverError?.kind == .axLockCancelled || control.isCancelled()
            if outputClosed && !isMaybeSent {
                let locale = L10n.resolve(environment: environment)
                turnLog.layer("acp", turnId: turnId, obsSeq: 0, event: "send_prompt", fields: "elapsedMs=\(sendMs) ok=0 outputClosed=1")
                beginTraceAndRecordIngress(
                    trace: trace,
                    sessionId: stored.sessionId,
                    chatUUID: stored.chatUUID,
                    prompt: text,
                    turnId: turnId,
                    startedAt: turnStart,
                    clientAdapter: selected.id,
                    attachments: attachments,
                    unhandledPromptBlocks: unhandledPromptBlocks
                )
                trace.recordEngineEvent(event: "fail", obsSeq: 0, reason: "transport-closed")
                recorder.logEnd(
                    trace: trace,
                    turnId: turnId,
                    obsSeq: 0,
                    stopReason: "failure",
                    because: "transport-closed",
                    sample: nil,
                    engine: nil,
                    polls: 0,
                    counters: TurnDispatchCounters()
                )
                return .finished(.failure(
                    L10n.acpTurnDeliveryFailed(locale: locale),
                    data: [
                        "code": TurnTerminalOutcome.outcomeFailedCode,
                        "reason": "transport-closed",
                        "partial": false,
                    ]
                ))
            }
            if cancelled && !isMaybeSent {
                turnLog.layer("acp", turnId: turnId, obsSeq: 0, event: "send_prompt", fields: "elapsedMs=\(sendMs) ok=0 cancelled=1")
                beginTraceAndRecordIngress(
                    trace: trace,
                    sessionId: stored.sessionId,
                    chatUUID: stored.chatUUID,
                    prompt: text,
                    turnId: turnId,
                    startedAt: turnStart,
                    clientAdapter: selected.id,
                    attachments: attachments,
                    unhandledPromptBlocks: unhandledPromptBlocks
                )
                turnLog.layer("engine", turnId: turnId, obsSeq: 0, event: "cancel", fields: "because=client")
                trace.recordEngineEvent(event: "cancel", obsSeq: 0, reason: "client")
                recorder.logEnd(
                    trace: trace,
                    turnId: turnId,
                    obsSeq: 0,
                    stopReason: "cancelled",
                    because: "client",
                    sample: nil,
                    engine: nil,
                    polls: 0,
                    counters: TurnDispatchCounters()
                )
                return .finished(.stop("cancelled"))
            }
            let isUnavailableModel = !isMaybeSent && driverError?.unavailableModel == true
            if isUnavailableModel, let consumed = consumedRequestedModel {
                let now = Date().timeIntervalSince1970
                let resetResult = sessions.mutate(stored.sessionId, requireActive: true) { record in
                    if RuntimeConfig.cleaned(record.requestedModel) == consumed {
                        record.requestedModel = nil
                        record.updatedAt = now
                    }
                }
                switch resetResult {
                case .written, .unchanged, .notFound:
                    break
                case .failed:
                    StderrLog.write(
                        "unavailable-model requestedModel reset failed sessionId=\(stored.sessionId)"
                    )
                }
            }
            let maybeSent = isMaybeSent ? 1 : 0
            let errorData: [String: Any]?
            if isMaybeSent {
                host.snapshotIsolationBaseline(sessionId: stored.sessionId, chatUUID: stored.chatUUID)
                var data: [String: Any] = ["code": "MAYBE_SENT", "maybeSent": true]
                if outputClosed {
                    data["transportClosed"] = true
                } else if cancelled {
                    data["cancelled"] = true
                }
                errorData = data
            } else if case .failedTurnError(let retried) = driverError?.kind {
                errorData = ["code": "GEMINI_FAILED_TURN", "maybeSent": false, "retried": retried]
            } else if isUnavailableModel {
                errorData = ["code": "MODEL_UNAVAILABLE"]
            } else {
                errorData = nil
            }
            let errKindToken = driverError?.kind?.logToken ?? driverError?.stage?.rawValue ?? "unknown"
            turnLog.layer(
                "acp",
                turnId: turnId,
                obsSeq: 0,
                event: "send_prompt",
                fields: "elapsedMs=\(sendMs) ok=0 err=1 maybeSent=\(maybeSent) errKind=\(errKindToken)"
            )
            beginTraceAndRecordIngress(
                trace: trace,
                sessionId: stored.sessionId,
                chatUUID: stored.chatUUID,
                prompt: text,
                turnId: turnId,
                startedAt: turnStart,
                clientAdapter: selected.id,
                attachments: attachments,
                unhandledPromptBlocks: unhandledPromptBlocks
            )
            if let timeoutSnapshot = driver.lastSubmitTimeoutSnapshot() {
                let fields = timeoutSnapshot.logFields()
                turnLog.layer(
                    "ax",
                    turnId: turnId,
                    obsSeq: 0,
                    event: "submit_timeout_snapshot",
                    fields: fields
                )
                StderrLog.write("submit_timeout_snapshot turnId=\(turnId) \(fields)")
                trace.recordEngineEvent(event: "submit_timeout_snapshot", obsSeq: 0, reason: fields)
            }
            let locale = L10n.resolve(environment: environment)
            let annotator = TurnFailureAnnotator(driver: driver, turnLog: turnLog)
            var message = L10n.Errors.render(error, locale: locale)
            if isMaybeSent && !message.contains("MAYBE_SENT") {
                let warning = L10n.Errors.renderKind(.maybeSent, locale: locale)
                message = driverError?.kind == .maybeSent ? warning + " " + message : warning
            }
            let outcome = annotator.annotate(
                message: message,
                errorData: errorData,
                plausible: GeminiRuntimeDriftHint.isDriftPlausible(error: error),
                reason: "send_prompt",
                turnId: turnId,
                obsSeq: 0,
                locale: locale
            )
            recorder.logEnd(
                trace: trace,
                turnId: turnId,
                obsSeq: 0,
                stopReason: "failure",
                because: "send_prompt",
                sample: nil,
                engine: nil,
                polls: 0,
                counters: TurnDispatchCounters()
            )
            return .finished(outcome)
        }
        beginTraceAndRecordIngress(
            trace: trace,
            sessionId: stored.sessionId,
            chatUUID: chatUUID,
            prompt: text,
            turnId: turnId,
            startedAt: turnStart,
            clientAdapter: selected.id,
            attachments: attachments,
            unhandledPromptBlocks: unhandledPromptBlocks,
            afterBegin: {
                if driver.lastSubmitDiagnostics()?.failedTurnRetried == true {
                    trace.recordEngineEvent(event: "failed_turn_retry", obsSeq: 0, reason: "submit_new")
                }
            }
        )
        if control.isCancelled() {
            let persistedChatUUID = chatUUID.trimmingCharacters(in: .whitespacesAndNewlines)
            let now = Date().timeIntervalSince1970
            if let persistError = Self.persistBindingAfterSend(
                sessions: sessions,
                sessionId: stored.sessionId,
                chatUUID: persistedChatUUID,
                consumedRequestedModel: consumedRequestedModel,
                fallbackTitle: nil,
                incrementTurnCount: false,
                now: now,
                environment: environment,
                turnId: turnId,
                trace: trace,
                recorder: recorder
            ) {
                if !persistedChatUUID.isEmpty {
                    _ = TurnStopCoordinator.stopIfNeeded(
                        driver: driver,
                        chatUUID: persistedChatUUID,
                        control: control,
                        selectedOnly: false
                    )
                }
                return persistError
            }
            if !persistedChatUUID.isEmpty {
                _ = TurnStopCoordinator.stopIfNeeded(
                    driver: driver,
                    chatUUID: persistedChatUUID,
                    control: control,
                    selectedOnly: false
                )
            }
            if control.isOutputClosed() {
                let locale = L10n.resolve(environment: environment)
                var data: [String: Any] = [
                    "code": TurnTerminalOutcome.outcomeFailedCode,
                    "reason": "transport-closed",
                    "partial": false,
                ]
                data = TurnIsolationCoordinator.attachStopUnconfirmedData(
                    to: data,
                    evidence: control.lastStopEvidence()
                ) ?? data
                trace.recordEngineEvent(event: "fail", obsSeq: 0, reason: "transport-closed")
                recorder.logEnd(
                    trace: trace, turnId: turnId, obsSeq: 0, stopReason: "failure", because: "transport-closed",
                    sample: nil, engine: nil, polls: 0, counters: TurnDispatchCounters()
                )
                return .finished(.failure(L10n.acpTurnDeliveryFailed(locale: locale), data: data))
            }
            turnLog.layer("engine", turnId: turnId, obsSeq: 0, event: "cancel", fields: "because=client")
            trace.recordEngineEvent(event: "cancel", obsSeq: 0, reason: "client")
            recorder.logEnd(
                trace: trace, turnId: turnId, obsSeq: 0, stopReason: "cancelled", because: "client",
                sample: nil, engine: nil, polls: 0, counters: TurnDispatchCounters()
            )
            return .finished(.stop("cancelled"))
        }
        let now = Date().timeIntervalSince1970
        let fallbackTitle = selected.extractPromptSummary(text, limit: 24)
        if let persistError = Self.persistBindingAfterSend(
            sessions: sessions,
            sessionId: stored.sessionId,
            chatUUID: chatUUID,
            consumedRequestedModel: consumedRequestedModel,
            fallbackTitle: fallbackTitle,
            incrementTurnCount: true,
            now: now,
            environment: environment,
            turnId: turnId,
            trace: trace,
            recorder: recorder
        ) {
            return persistError
        }
        stored = sessions.get(stored.sessionId) ?? stored
        return .submitted(SubmittedTurn(
            stored: stored,
            selected: selected,
            chatUUID: chatUUID,
            firstTurn: firstTurn,
            turnId: turnId,
            trace: trace,
            dbSettle: dbSettle,
            dbCompleteSettle: dbCompleteSettle
        ))
    }

    private static func persistBindingAfterSend(
        sessions: SessionStore,
        sessionId: String,
        chatUUID: String,
        consumedRequestedModel: String?,
        fallbackTitle: String?,
        incrementTurnCount: Bool,
        now: TimeInterval,
        environment: [String: String],
        turnId: String,
        trace: TurnTrace,
        recorder: TurnTraceRecorder
    ) -> TurnSubmissionResult? {
        let trimmedChatUUID = chatUUID.trimmingCharacters(in: .whitespacesAndNewlines)
        var conflict = false
        let writeResult = sessions.mutate(sessionId, requireActive: true) { record in
            let bound = record.chatUUID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !bound.isEmpty, !trimmedChatUUID.isEmpty, !ChatIDNormalizer.idsMatch(bound, trimmedChatUUID) {
                conflict = true
                return
            }
            if !trimmedChatUUID.isEmpty {
                record.chatUUID = trimmedChatUUID
            }
            if let consumed = consumedRequestedModel,
               RuntimeConfig.cleaned(record.requestedModel) == consumed {
                record.requestedModel = nil
            }
            if incrementTurnCount {
                record.turnCount += 1
            }
            record.updatedAt = now
            record.closedAt = nil
            if let fallbackTitle,
               record.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                record.title = fallbackTitle
            }
        }
        if conflict {
            StderrLog.write(
                "post-submit chatUUID conflict sessionId=\(sessionId) incomingLen=\(trimmedChatUUID.count)"
            )
            return postSendPersistenceFailure(
                environment: environment,
                turnId: turnId,
                trace: trace,
                recorder: recorder
            )
        }
        switch writeResult {
        case .written, .unchanged:
            return nil
        case .notFound:
            StderrLog.write("post-submit session row missing during mutate sessionId=\(sessionId)")
            return postSendPersistenceFailure(
                environment: environment,
                turnId: turnId,
                trace: trace,
                recorder: recorder
            )
        case .failed:
            StderrLog.write("post-submit session persistence failed sessionId=\(sessionId)")
            return postSendPersistenceFailure(
                environment: environment,
                turnId: turnId,
                trace: trace,
                recorder: recorder
            )
        }
    }

    private func beginTraceAndRecordIngress(
        trace: TurnTrace,
        sessionId: String,
        chatUUID: String,
        prompt: String,
        turnId: String,
        startedAt: Date,
        clientAdapter: String,
        attachments: [PromptAttachment],
        unhandledPromptBlocks: [UnhandledPromptBlock],
        afterBegin: (() -> Void)? = nil
    ) {
        trace.begin(
            sessionId: sessionId,
            chatUUID: chatUUID,
            prompt: prompt,
            turnId: turnId,
            startedAt: startedAt,
            clientAdapter: clientAdapter
        )
        afterBegin?()
        recorder.logPromptIngress(
            turnId: turnId,
            attachments: attachments,
            unhandledPromptBlocks: unhandledPromptBlocks,
            trace: trace,
            writeTurnLog: false
        )
    }

    private static func postSendPersistenceFailure(
        environment: [String: String],
        turnId: String,
        trace: TurnTrace,
        recorder: TurnTraceRecorder
    ) -> TurnSubmissionResult {
        let locale = L10n.resolve(environment: environment)
        recorder.logEnd(
            trace: trace,
            turnId: turnId,
            obsSeq: 0,
            stopReason: "failure",
            because: "post_submit_persistence",
            sample: nil,
            engine: nil,
            polls: 0,
            counters: TurnDispatchCounters()
        )
        return .finished(.failure(
            L10n.acpTurnFailed(locale: locale),
            data: ["code": "PERSISTENCE_FAILED", "maybeSent": true]
        ))
    }
}
