import Foundation

/// Per-turn AX image export bookkeeping. Card ids stay out of logs.
final class ImageExportTurnState {
    var exportedCardIDs: Set<String> = []
    var cache: [String: ExportedGeneratedImage] = [:]
    var pending: [PendingImageExport] = []
    var turnStartConversationImageCount: Int? = nil
}

struct PendingImageExport {
    var image: DecodedGeneratedImage
    var obsSeq: Int
}

final class TurnControl {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    func isCancelled() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

extension AcpSessionServer {
    struct TurnOutcome {
        var stopReason: String?
        var failure: String?
        var renamePrompt: String?

        static func stop(_ reason: String, renamePrompt: String? = nil) -> TurnOutcome {
            TurnOutcome(stopReason: reason, failure: nil, renamePrompt: renamePrompt)
        }

        static func failure(_ message: String) -> TurnOutcome {
            TurnOutcome(stopReason: nil, failure: message, renamePrompt: nil)
        }
    }

    enum PermissionChoice {
        case allow
        case reject
        case cancelled
    }

    func runTurn(
        record: SessionRecord,
        text: String,
        control: TurnControl,
        adapter: ClientAdapter? = nil,
        attachments: [PromptAttachment] = [],
        unhandledPromptBlocks: [UnhandledPromptBlock] = [],
        approvalClickRetryPolicy: ApprovalClickRetryPolicy? = nil
    ) -> TurnOutcome {
        lock.lock()
        runningSessionId = record.sessionId
        lock.unlock()
        defer {
            lock.lock()
            if runningSessionId == record.sessionId {
                runningSessionId = nil
            }
            let pendingRelease = releaseAfterTurn.remove(record.sessionId) != nil
            let tracked = turnChatUUIDs[record.sessionId] ?? ""
            if pendingRelease {
                turnChatUUIDs[record.sessionId] = nil
            }
            lock.unlock()
            driver.endObservation()
            if pendingRelease {
                let chat = tracked.isEmpty ? record.chatUUID : tracked
                if !chat.isEmpty {
                    driver.releaseSession(chatUUID: chat)
                }
            }
        }
        defer { cleanupTemporaryAttachments(attachments) }
        if control.isCancelled() { return .stop("cancelled") }
        var stored = record
        let firstTurn = stored.chatUUID.isEmpty
        let scratchFirstTurn = firstTurn && titles.isFolderlessSession(stored.cwd)
        let prompt = firstTurn && !scratchFirstTurn ? "[Working Directory: \(stored.cwd)]\n\n\(text)" : text
        let environment = ProcessInfo.processInfo.environment
        let turnId = String(UUID().uuidString.prefix(8)).lowercased()
        let replySource = "db"
        let selected = adapter ?? self.adapter
        let trace = TurnTrace()
        let turnStart = Date()
        let dbSettle = RuntimeConfig.dbSettleInterval(environment: environment)
        let dbCompleteSettle = RuntimeConfig.dbCompleteSettleInterval(environment: environment)
        turnLog.begin(
            sessionId: stored.sessionId,
            chatUUID: stored.chatUUID,
            prompt: text,
            turnId: turnId,
            replySource: replySource,
            dbSettle: dbSettle,
            dbCompleteSettle: dbCompleteSettle,
            startedAt: turnStart
        )
        logPromptIngress(
            turnId: turnId,
            attachments: attachments,
            unhandledPromptBlocks: unhandledPromptBlocks,
            trace: nil
        )
        var obsSeq = 0
        var polls = 0
        var answerChunks = 0
        var thoughtChunks = 0
        var statusChunks = 0
        var reflows = 0
        var lastDbFingerprint = ""
        let chatUUID: String
        let sendStarted = Date()
        do {
            beginSubmit()
            defer { endSubmit() }
            chatUUID = try driver.submit(
                existingChatUUID: stored.chatUUID,
                mountDir: scratchFirstTurn ? "" : (firstTurn ? (stored.mountDir ?? "") : ""),
                model: stored.model,
                prompt: prompt,
                attachments: attachments
            )
            let sendMs = max(0, Int((Date().timeIntervalSince(sendStarted) * 1000).rounded()))
            turnLog.layer("acp", turnId: turnId, obsSeq: 0, event: "send_prompt", fields: "elapsedMs=\(sendMs) ok=1")
            lock.lock()
            turnChatUUIDs[stored.sessionId] = chatUUID
            lock.unlock()
        } catch {
            let sendMs = max(0, Int((Date().timeIntervalSince(sendStarted) * 1000).rounded()))
            turnLog.layer("acp", turnId: turnId, obsSeq: 0, event: "send_prompt", fields: "elapsedMs=\(sendMs) ok=0 err=1")
            trace.begin(
                sessionId: stored.sessionId,
                chatUUID: stored.chatUUID,
                prompt: text,
                turnId: turnId,
                startedAt: turnStart,
                clientAdapter: selected.id
            )
            logPromptIngress(
                turnId: turnId,
                attachments: attachments,
                unhandledPromptBlocks: unhandledPromptBlocks,
                trace: trace,
                writeTurnLog: false
            )
            logEnd(
                trace: trace,
                turnId: turnId,
                obsSeq: 0,
                stopReason: "failure",
                because: "send_prompt",
                sample: nil,
                engine: nil,
                polls: 0,
                answerChunks: 0,
                thoughtChunks: 0,
                statusChunks: 0,
                reflows: 0
            )
            return .failure(String(describing: error))
        }
        trace.begin(
            sessionId: stored.sessionId,
            chatUUID: chatUUID,
            prompt: text,
            turnId: turnId,
            startedAt: turnStart,
            clientAdapter: selected.id
        )
        logPromptIngress(
            turnId: turnId,
            attachments: attachments,
            unhandledPromptBlocks: unhandledPromptBlocks,
            trace: trace,
            writeTurnLog: false
        )
        if control.isCancelled() {
            _ = driver.stopConversation(chatUUID: chatUUID)
            turnLog.layer("engine", turnId: turnId, obsSeq: 0, event: "cancel", fields: "because=client")
            trace.recordEngineEvent(event: "cancel", obsSeq: 0, reason: "client")
            logEnd(
                trace: trace, turnId: turnId, obsSeq: 0, stopReason: "cancelled", because: "client",
                sample: nil, engine: nil, polls: 0, answerChunks: 0, thoughtChunks: 0, statusChunks: 0, reflows: 0
            )
            return .stop("cancelled")
        }
        let now = Date().timeIntervalSince1970
        stored.chatUUID = chatUUID
        stored.turnCount += 1
        stored.updatedAt = now
        if stored.titleSeed.isEmpty {
            stored.titleSeed = titles.promptSummary(text)
        }
        if stored.title.isEmpty {
            stored.title = stored.titleSeed
        }
        if stored.titlePrefix.isEmpty {
            let remembered = titles.rememberedPrefix(record: stored, prompt: text)
            if !remembered.isEmpty {
                stored.titlePrefix = remembered
            }
        }
        sessions.upsert(stored)
        titles.checkExternalTitleAsync(sessionId: stored.sessionId)

        let turnTag = "t\(stored.turnCount)-\(turnId)"
        let engine = TurnEngine(
            thoughtPrefix: "thought-\(turnTag)",
            dbSettle: dbSettle,
            dbCompleteSettle: dbCompleteSettle
        )
        let presenter = selected.makeTurnPresenter(turnTag: turnTag)
        let imageExport = ImageExportTurnState()
        let baselinePK = driver.turnBaselineAssistantPK(chatUUID: chatUUID)
        let baselineCount = driver.conversationImageCount(
            chatUUID: chatUUID,
            upToInclusivePK: baselinePK
        )
        if baselinePK != nil {
            imageExport.turnStartConversationImageCount = baselineCount
        } else if !firstTurn {
            imageExport.turnStartConversationImageCount = baselineCount ?? 0
        } else {
            imageExport.turnStartConversationImageCount = 0
        }
        var permissions = PermissionGate()
        let clickRetryPolicy = approvalClickRetryPolicy ?? ApprovalClickRetryPolicy.from(environment: environment)
        var approvalClick = ApprovalClickCoordinator(policy: clickRetryPolicy)
        var lastLog = Date.distantPast
        let turnTimeout = RuntimeConfig.turnTimeout(environment: environment)
        let errorGrace = RuntimeConfig.errorGrace(environment: environment)
        let deadline = turnTimeout.map { Date().addingTimeInterval($0) }
        var errorSince: Date?
        var lastSample = TurnObservation(markdown: "", stopVisible: false, byteSize: 0)
        while deadline.map({ Date() < $0 }) ?? true {
            if control.isCancelled() {
                return finishClientCancelTurn(
                    driver: driver,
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
                    answerChunks: &answerChunks,
                    thoughtChunks: &thoughtChunks,
                    statusChunks: &statusChunks,
                    reflows: &reflows,
                    polls: polls
                )
            }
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
                logBaseline(chatUUID: chatUUID, sample: sample, turnId: turnId, obsSeq: obsSeq)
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
            logDBChange(
                sample: sample,
                turnId: turnId,
                obsSeq: obsSeq,
                first: polls == 1,
                lastFingerprint: &lastDbFingerprint
            )
            if sample.error != nil {
                let since = errorSince ?? Date()
                if errorSince == nil { errorSince = since }
                let diagnostic = sample.dbDiagnostic ?? ""
                let bypassErrorGrace = diagnostic == "no-user-row-timeout"
                    || diagnostic == "no-assistant-row-timeout"
                    || diagnostic == "transient-timeout"
                    || diagnostic == "hard-failure"
                if bypassErrorGrace || Date().timeIntervalSince(since) >= errorGrace {
                    if diagnostic != "no-user-row-timeout" {
                        _ = driver.stopConversation(chatUUID: chatUUID)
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
                        answerChunks: &answerChunks,
                        thoughtChunks: &thoughtChunks,
                        statusChunks: &statusChunks,
                        reflows: &reflows
                    )
                    trace.recordEngineEvent(event: "fail", obsSeq: obsSeq, reason: "error")
                    logEnd(
                        trace: trace, turnId: turnId, obsSeq: obsSeq, stopReason: "failure", because: "error",
                        sample: sample, engine: engine, polls: polls, answerChunks: answerChunks,
                        thoughtChunks: thoughtChunks, statusChunks: statusChunks, reflows: reflows
                    )
                    return .failure(sample.error ?? "error")
                }
                driver.waitForNextPoll(timeout: driver.pollInterval)
                continue
            }
            errorSince = nil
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
                    answerChunks: &answerChunks,
                    thoughtChunks: &thoughtChunks,
                    statusChunks: &statusChunks,
                    reflows: &reflows
                )
                let pollNow = Date().timeIntervalSince1970
                var skipDriverPollWait = false
                if permissions.claim(approval) {
                    beginApproval()
                    defer { endApproval() }
                    switch requestPermission(sessionId: stored.sessionId, approval: approval, turnId: turnId, obsSeq: obsSeq, trace: trace) {
                    case .allow:
                        if let failure = applyPermissionClick(
                            allow: true,
                            approval: approval,
                            sample: sample,
                            approvalClick: &approvalClick,
                            permissions: &permissions,
                            engine: engine,
                            presenter: presenter,
                            stored: &stored,
                            driver: driver,
                            chatUUID: chatUUID,
                            control: control,
                            turnId: turnId,
                            obsSeq: obsSeq,
                            trace: trace,
                            imageExport: imageExport,
                            answerChunks: &answerChunks,
                            thoughtChunks: &thoughtChunks,
                            statusChunks: &statusChunks,
                            reflows: &reflows,
                            polls: polls
                        ) {
                            return failure
                        }
                    case .reject:
                        if let failure = applyPermissionClick(
                            allow: false,
                            approval: approval,
                            sample: sample,
                            approvalClick: &approvalClick,
                            permissions: &permissions,
                            engine: engine,
                            presenter: presenter,
                            stored: &stored,
                            driver: driver,
                            chatUUID: chatUUID,
                            control: control,
                            turnId: turnId,
                            obsSeq: obsSeq,
                            trace: trace,
                            imageExport: imageExport,
                            answerChunks: &answerChunks,
                            thoughtChunks: &thoughtChunks,
                            statusChunks: &statusChunks,
                            reflows: &reflows,
                            polls: polls
                        ) {
                            return failure
                        }
                    case .cancelled:
                        approvalClick.clearRetry()
                        _ = driver.stopConversation(chatUUID: chatUUID)
                        turnLog.layer("engine", turnId: turnId, obsSeq: obsSeq, event: "cancel", fields: "because=permission")
                        trace.recordEngineEvent(event: "cancel", obsSeq: obsSeq, reason: "permission")
                        dispatch(
                            output: engine.markStopped(reason: "permission"),
                            presenter: presenter,
                            sessionId: stored.sessionId,
                            turnId: turnId,
                            obsSeq: obsSeq,
                            sample: sample,
                            trace: trace,
                            chatUUID: chatUUID,
                            imageExport: imageExport,
                            control: control,
                            answerChunks: &answerChunks,
                            thoughtChunks: &thoughtChunks,
                            statusChunks: &statusChunks,
                            reflows: &reflows
                        )
                        logEnd(
                            trace: trace, turnId: turnId, obsSeq: obsSeq, stopReason: "cancelled", because: "permission",
                            sample: sample, engine: engine, polls: polls, answerChunks: answerChunks,
                            thoughtChunks: thoughtChunks, statusChunks: statusChunks, reflows: reflows
                        )
                        return .stop("cancelled")
                    }
                } else {
                    switch approvalClick.pollAction(approval: approval, now: pollNow) {
                    case .idle:
                        break
                    case .waitUntil(let retryDeadline):
                        waitForApprovalClickRetry(
                            until: retryDeadline,
                            turnDeadline: deadline,
                            driver: driver,
                            control: control
                        )
                        if control.isCancelled() {
                            return finishClientCancelTurn(
                                driver: driver,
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
                                answerChunks: &answerChunks,
                                thoughtChunks: &thoughtChunks,
                                statusChunks: &statusChunks,
                                reflows: &reflows,
                                polls: polls
                            )
                        }
                        skipDriverPollWait = true
                    case .retryClick(let allow):
                        beginApproval()
                        defer { endApproval() }
                        let resolve = clickToolCard(
                            driver: driver,
                            chatUUID: chatUUID,
                            allow: allow,
                            approval: approval,
                            control: control,
                            policy: approvalClick.policy
                        )
                        if control.isCancelled() {
                            return finishClientCancelTurn(
                                driver: driver,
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
                                answerChunks: &answerChunks,
                                thoughtChunks: &thoughtChunks,
                                statusChunks: &statusChunks,
                                reflows: &reflows,
                                polls: polls
                            )
                        }
                        logPermissionClick(
                            allow: allow,
                            resolve: resolve,
                            turnId: turnId,
                            obsSeq: obsSeq
                        )
                        let nowAfterClick = Date().timeIntervalSince1970
                        if resolve.ok {
                            approvalClick.recordSuccessfulClick()
                            permissions.resolved(
                                now: nowAfterClick,
                                byteSize: sample.byteSize,
                                answer: sample.markdown
                            )
                        } else {
                            let action = approvalClick.recordRetryClickFailure(now: nowAfterClick)
                            if case .failTurn(let message) = action {
                                return permissionClickTurnFailure(
                                    message: message,
                                    engine: engine,
                                    presenter: presenter,
                                    stored: &stored,
                                    turnId: turnId,
                                    obsSeq: obsSeq,
                                    sample: sample,
                                    trace: trace,
                                    chatUUID: chatUUID,
                                    imageExport: imageExport,
                                    control: control,
                                    answerChunks: &answerChunks,
                                    thoughtChunks: &thoughtChunks,
                                    statusChunks: &statusChunks,
                                    reflows: &reflows,
                                    polls: polls
                                )
                            }
                        }
                    case .failTurn(let message):
                        return permissionClickTurnFailure(
                            message: message,
                            engine: engine,
                            presenter: presenter,
                            stored: &stored,
                            turnId: turnId,
                            obsSeq: obsSeq,
                            sample: sample,
                            trace: trace,
                            chatUUID: chatUUID,
                            imageExport: imageExport,
                            control: control,
                            answerChunks: &answerChunks,
                            thoughtChunks: &thoughtChunks,
                            statusChunks: &statusChunks,
                            reflows: &reflows,
                            polls: polls
                        )
                    }
                }
                if !skipDriverPollWait {
                    driver.waitForNextPoll(timeout: driver.pollInterval)
                }
                continue
            }
            approvalClick.clearRetry()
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
                answerChunks: &answerChunks,
                thoughtChunks: &thoughtChunks,
                statusChunks: &statusChunks,
                reflows: &reflows
            )
            if sample.waitingForInput && !sample.browserWaitingForUser && engine.phase == .waitingUser && output.readyToFinish {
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
                    answerChunks: &answerChunks,
                    thoughtChunks: &thoughtChunks,
                    statusChunks: &statusChunks,
                    reflows: &reflows
                )
                if blockedOutput.needsReconcile {
                    driver.waitForNextPoll(timeout: pollTimeout(for: sample))
                    continue
                }
                return ended(
                    &stored, prompt: text, because: "waitingForUser", sample: sample, engine: engine, trace: trace,
                    turnId: turnId, obsSeq: obsSeq, polls: polls, answerChunks: answerChunks,
                    thoughtChunks: thoughtChunks, statusChunks: statusChunks, reflows: reflows
                )
            }
            if sample.blocksFinish {
                driver.waitForNextPoll(timeout: pollTimeout(for: sample))
                continue
            }
            if permissions.blocksFinish(
                cardVisible: false,
                stopVisible: sample.stopVisible,
                answer: sample.markdown,
                byteSize: sample.byteSize,
                now: now
            ) {
                driver.waitForNextPoll(timeout: pollTimeout(for: sample))
                continue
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
                logDBChange(
                    sample: finalSample,
                    turnId: turnId,
                    obsSeq: obsSeq,
                    first: false,
                    lastFingerprint: &lastDbFingerprint
                )
                let finalNow = Date().timeIntervalSince1970
                if finalSample.blocksFinish || finalSample.approval != nil || finalSample.waitingForInput || permissions.blocksFinish(
                    cardVisible: finalSample.approval != nil,
                    stopVisible: finalSample.stopVisible,
                    answer: finalSample.markdown,
                    byteSize: finalSample.byteSize,
                    now: finalNow
                ) {
                    driver.waitForNextPoll(timeout: pollTimeout(for: finalSample))
                    continue
                }
                var finalOutput = engine.finish(TurnEngineInput(
                    observation: finalSample,
                    obsSeq: obsSeq,
                    now: finalNow,
                    commitFinal: true
                ))
                dispatch(
                    output: finalOutput,
                    presenter: presenter,
                    sessionId: stored.sessionId,
                    turnId: turnId,
                    obsSeq: obsSeq,
                    sample: finalSample,
                    trace: trace,
                    chatUUID: chatUUID,
                    imageExport: imageExport,
                    control: control,
                    answerChunks: &answerChunks,
                    thoughtChunks: &thoughtChunks,
                    statusChunks: &statusChunks,
                    reflows: &reflows
                )
                if finalOutput.needsReconcile {
                    finalOutput = engine.finish(TurnEngineInput(
                        observation: finalSample,
                        obsSeq: obsSeq,
                        now: Date().timeIntervalSince1970,
                        commitFinal: true
                    ))
                    dispatch(
                        output: finalOutput,
                        presenter: presenter,
                        sessionId: stored.sessionId,
                        turnId: turnId,
                        obsSeq: obsSeq,
                        sample: finalSample,
                        trace: trace,
                        chatUUID: chatUUID,
                        imageExport: imageExport,
                        control: control,
                        answerChunks: &answerChunks,
                        thoughtChunks: &thoughtChunks,
                        statusChunks: &statusChunks,
                        reflows: &reflows
                    )
                }
                if finalOutput.needsReconcile {
                    turnLog.layer(
                        "engine",
                        turnId: turnId,
                        obsSeq: obsSeq,
                        event: "reconcile_pending",
                        fields: "emittedLen=\(finalOutput.update.emitted.count) authLen=\(finalOutput.update.authoritative.count)"
                    )
                    driver.waitForNextPoll(timeout: pollTimeout(for: finalSample))
                    continue
                }
                if finalOutput.update.reflowed
                    && finalSample.replyFromDB
                    && finalSample.dbCompletion != .streaming
                    && !finalSample.stopVisible
                    && !finalSample.blocksFinish
                    && finalSample.approval == nil
                    && !finalSample.waitingForInput
                    && !permissions.blocksFinish(
                        cardVisible: false,
                        stopVisible: finalSample.stopVisible,
                        answer: finalSample.markdown,
                        byteSize: finalSample.byteSize,
                        now: finalNow
                    ) {
                    if control.isCancelled() {
                        _ = driver.stopConversation(chatUUID: chatUUID)
                        turnLog.layer("engine", turnId: turnId, obsSeq: obsSeq, event: "cancel", fields: "because=client")
                        trace.recordEngineEvent(event: "cancel", obsSeq: obsSeq, reason: "client")
                        if engine.phase != .complete {
                            dispatch(
                                output: engine.markStopped(reason: "client"),
                                presenter: presenter,
                                sessionId: stored.sessionId,
                                turnId: turnId,
                                obsSeq: obsSeq,
                                sample: finalSample,
                                trace: trace,
                                chatUUID: chatUUID,
                                imageExport: imageExport,
                                control: control,
                                answerChunks: &answerChunks,
                                thoughtChunks: &thoughtChunks,
                                statusChunks: &statusChunks,
                                reflows: &reflows
                            )
                        }
                        logEnd(
                            trace: trace, turnId: turnId, obsSeq: obsSeq, stopReason: "cancelled", because: "client",
                            sample: finalSample, engine: engine, polls: polls, answerChunks: answerChunks,
                            thoughtChunks: thoughtChunks, statusChunks: statusChunks, reflows: reflows
                        )
                        return .stop("cancelled")
                    }
                    logConfirmRead(sample: finalSample, update: finalOutput.update, turnId: turnId, obsSeq: obsSeq, trace: trace)
                    return ended(
                        &stored, prompt: text, because: "reflow", sample: finalSample, engine: engine, trace: trace,
                        turnId: turnId, obsSeq: obsSeq, polls: polls, answerChunks: answerChunks,
                        thoughtChunks: thoughtChunks, statusChunks: statusChunks, reflows: reflows
                    )
                }
                let changed = finalSample.markdown != sample.markdown
                    || finalSample.thoughtText != sample.thoughtText
                    || finalSample.dbCompletion != sample.dbCompletion
                    || finalSample.remyStatusLines != sample.remyStatusLines
                    || finalSample.remyToolCalls != sample.remyToolCalls
                    || finalSample.generatedImages != sample.generatedImages
                    || finalSample.followUpSuggestions != sample.followUpSuggestions
                    || finalSample.documentArtifacts != sample.documentArtifacts
                    || finalSample.webSources != sample.webSources
                    || finalSample.unhandledMessageTreeFields != sample.unhandledMessageTreeFields
                if changed || !finalOutput.readyToFinish {
                    driver.waitForNextPoll(timeout: pollTimeout(for: finalSample))
                    continue
                }
                if control.isCancelled() {
                    _ = driver.stopConversation(chatUUID: chatUUID)
                    turnLog.layer("engine", turnId: turnId, obsSeq: obsSeq, event: "cancel", fields: "because=client")
                    trace.recordEngineEvent(event: "cancel", obsSeq: obsSeq, reason: "client")
                    if engine.phase != .complete {
                        dispatch(
                            output: engine.markStopped(reason: "client"),
                            presenter: presenter,
                            sessionId: stored.sessionId,
                            turnId: turnId,
                            obsSeq: obsSeq,
                            sample: finalSample,
                            trace: trace,
                            chatUUID: chatUUID,
                            imageExport: imageExport,
                            control: control,
                            answerChunks: &answerChunks,
                            thoughtChunks: &thoughtChunks,
                            statusChunks: &statusChunks,
                            reflows: &reflows
                        )
                    }
                    logEnd(
                        trace: trace, turnId: turnId, obsSeq: obsSeq, stopReason: "cancelled", because: "client",
                        sample: finalSample, engine: engine, polls: polls, answerChunks: answerChunks,
                        thoughtChunks: thoughtChunks, statusChunks: statusChunks, reflows: reflows
                    )
                    return .stop("cancelled")
                }
                logConfirmRead(sample: finalSample, update: finalOutput.update, turnId: turnId, obsSeq: obsSeq, trace: trace)
                return ended(
                    &stored, prompt: text, because: finalOutput.because, sample: finalSample, engine: engine, trace: trace,
                    turnId: turnId, obsSeq: obsSeq, polls: polls, answerChunks: answerChunks,
                    thoughtChunks: thoughtChunks, statusChunks: statusChunks, reflows: reflows
                )
            }
            driver.waitForNextPoll(timeout: pollTimeout(for: sample))
        }
        _ = driver.stopConversation(chatUUID: chatUUID)
        dispatch(
            output: engine.markFailed(reason: "timeout"),
            presenter: presenter,
            sessionId: stored.sessionId,
            turnId: turnId,
            obsSeq: obsSeq,
            sample: lastSample,
            trace: trace,
            chatUUID: chatUUID,
            imageExport: imageExport,
            control: control,
            answerChunks: &answerChunks,
            thoughtChunks: &thoughtChunks,
            statusChunks: &statusChunks,
            reflows: &reflows
        )
        trace.recordEngineEvent(event: "fail", obsSeq: obsSeq, reason: "timeout")
        trace.recordEngineEvent(event: "cancel", obsSeq: obsSeq, reason: "timeout")
        turnLog.layer("engine", turnId: turnId, obsSeq: obsSeq, event: "cancel", fields: "because=timeout")
        logEnd(
            trace: trace, turnId: turnId, obsSeq: obsSeq, stopReason: "failure", because: "timeout",
            sample: nil, engine: engine, polls: polls, answerChunks: answerChunks,
            thoughtChunks: thoughtChunks, statusChunks: statusChunks, reflows: reflows
        )
        return .failure("回合在 \(Self.timeoutLabel(turnTimeout ?? 0)) 秒内没有结束")
    }
    static func timeoutLabel(_ seconds: TimeInterval) -> String {
        if seconds == seconds.rounded() { return String(Int(seconds)) }
        return String(format: "%g", seconds)
    }
    func ended(
        _ stored: inout SessionRecord,
        prompt: String,
        because: String,
        sample: TurnObservation,
        engine: TurnEngine,
        trace: TurnTrace,
        turnId: String,
        obsSeq: Int,
        polls: Int,
        answerChunks: Int,
        thoughtChunks: Int,
        statusChunks: Int,
        reflows: Int
    ) -> TurnOutcome {
        stored.updatedAt = Date().timeIntervalSince1970
        sessions.upsert(stored)
        logEnd(
            trace: trace, turnId: turnId, obsSeq: obsSeq, stopReason: "end_turn", because: because,
            sample: sample, engine: engine, polls: polls, answerChunks: answerChunks,
            thoughtChunks: thoughtChunks, statusChunks: statusChunks, reflows: reflows
        )
        return .stop("end_turn", renamePrompt: prompt)
    }
    func pollTimeout(for sample: TurnObservation) -> TimeInterval {
        if sample.stopVisible || !sample.markdown.isEmpty || !sample.generatedImages.isEmpty {
            return driver.fastPollInterval
        }
        return driver.pollInterval
    }
    func beginSubmit() {
        lock.lock()
        submitInFlightCount += 1
        lock.unlock()
    }
    func endSubmit() {
        lock.lock()
        submitInFlightCount = max(0, submitInFlightCount - 1)
        let unblocked = submitInFlightCount == 0 && approvalActiveCount == 0
        lock.unlock()
        if unblocked {
            titles.renameMayProceed()
        }
    }
    func beginApproval() {
        lock.lock()
        approvalActiveCount += 1
        lock.unlock()
    }
    func endApproval() {
        lock.lock()
        approvalActiveCount = max(0, approvalActiveCount - 1)
        let unblocked = submitInFlightCount == 0 && approvalActiveCount == 0
        lock.unlock()
        if unblocked {
            titles.renameMayProceed()
        }
    }
    func requestPermission(
        sessionId: String,
        approval: ApprovalRequest,
        turnId: String,
        obsSeq: Int,
        trace: TurnTrace? = nil
    ) -> PermissionChoice {
        let callID = "call-" + String(UUID().uuidString.prefix(8)).lowercased()
        var rawInput = approval.rawInput
        let body = approval.body.trimmingCharacters(in: .whitespacesAndNewlines)
        if !body.isEmpty,
           body != approval.title.trimmingCharacters(in: .whitespacesAndNewlines),
           body != approval.target.trimmingCharacters(in: .whitespacesAndNewlines) {
            rawInput["description"] = body
        }
        let params: [String: Any] = [
            "sessionId": sessionId,
            "toolCall": [
                "toolCallId": callID,
                "title": approval.title,
                "kind": approval.acpKind,
                "status": "pending",
                "rawInput": rawInput,
            ],
            "options": [
                ["optionId": "allow-once", "name": "Allow once", "kind": "allow_once"],
                ["optionId": "reject-once", "name": "Reject once", "kind": "reject_once"],
            ],
        ]
        let optionCount = (params["options"] as? [Any])?.count ?? 0
        turnLog.layer(
            "acp",
            turnId: turnId,
            obsSeq: obsSeq,
            event: "permission_req",
            fields: "method=session/request_permission kind=\(approval.acpKind) optionCount=\(optionCount)"
        )
        turnLog.layer(
            "acp",
            turnId: turnId,
            obsSeq: obsSeq,
            event: "acp_send",
            fields: "kind=permission_request messageId=- textLen=0 cumulativeLen=0 reflowed=0 source=-"
        )
        trace?.recordAcpSend(kind: "permission_request", text: "[\(approval.acpKind)]", obsSeq: obsSeq)
        let started = Date()
        let response = transport.sendReverseRequest(
            method: "session/request_permission",
            params: params,
            timeout: 600
        )
        let elapsedMs = max(0, Int((Date().timeIntervalSince(started) * 1000).rounded()))
        let decision: String
        let outcome: String
        let responseSummary: String
        if response == nil {
            decision = "cancelled"
            outcome = "no_response_or_failed"
            responseSummary = "outcome=no_response_or_failed"
        } else {
            switch AcpCodec.permissionDecision(response) {
            case .some(true):
                decision = "allow"
                outcome = "selected"
                responseSummary = "outcome=selected optionId=allow-once"
            case .some(false):
                decision = "reject"
                outcome = "selected"
                responseSummary = "outcome=selected optionId=reject-once"
            case .none:
                decision = "cancelled"
                outcome = "cancelled"
                responseSummary = "outcome=cancelled"
            }
        }
        turnLog.layer(
            "acp",
            turnId: turnId,
            obsSeq: obsSeq,
            event: "permission_res",
            fields: "outcome=\(outcome) decision=\(decision) kind=\(approval.acpKind) optionCount=\(optionCount) elapsedMs=\(elapsedMs)"
        )
        turnLog.layer(
            "acp",
            turnId: turnId,
            obsSeq: obsSeq,
            event: "acp_send",
            fields: "kind=permission_response messageId=- textLen=0 cumulativeLen=0 reflowed=0 source=-"
        )
        trace?.recordAcpSend(kind: "permission_response", text: responseSummary, obsSeq: obsSeq)
        switch AcpCodec.permissionDecision(response) {
        case .some(true):
            return .allow
        case .some(false):
            return .reject
        case .none:
            return .cancelled
        }
    }

    private func logPermissionClick(
        allow: Bool,
        resolve: ToolCardResolveResult,
        turnId: String,
        obsSeq: Int
    ) {
        let decision = allow ? "allow" : "reject"
        var fields = "decision=\(decision) result=\(resolve.logResultToken)"
        if !resolve.ok {
            fields += " reason=\(resolve.reason)"
        }
        turnLog.layer("ax", turnId: turnId, obsSeq: obsSeq, event: "click", fields: fields)
    }

    private func applyPermissionClick(
        allow: Bool,
        approval: ApprovalRequest,
        sample: TurnObservation,
        approvalClick: inout ApprovalClickCoordinator,
        permissions: inout PermissionGate,
        engine: TurnEngine,
        presenter: TurnPresenter,
        stored: inout SessionRecord,
        driver: AgentDriver,
        chatUUID: String,
        control: TurnControl,
        turnId: String,
        obsSeq: Int,
        trace: TurnTrace,
        imageExport: ImageExportTurnState,
        answerChunks: inout Int,
        thoughtChunks: inout Int,
        statusChunks: inout Int,
        reflows: inout Int,
        polls: Int
    ) -> TurnOutcome? {
        let resolve = clickToolCard(
            driver: driver,
            chatUUID: chatUUID,
            allow: allow,
            approval: approval,
            control: control,
            policy: approvalClick.policy
        )
        if control.isCancelled() {
            return finishClientCancelTurn(
                driver: driver,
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
                answerChunks: &answerChunks,
                thoughtChunks: &thoughtChunks,
                statusChunks: &statusChunks,
                reflows: &reflows,
                polls: polls
            )
        }
        logPermissionClick(allow: allow, resolve: resolve, turnId: turnId, obsSeq: obsSeq)
        let nowAfterClick = Date().timeIntervalSince1970
        if resolve.ok {
            approvalClick.recordSuccessfulClick()
            permissions.resolved(now: nowAfterClick, byteSize: sample.byteSize, answer: sample.markdown)
            return nil
        }
        approvalClick.recordFirstClickFailure(approval: approval, allow: allow, now: nowAfterClick)
        if approvalClick.retry?.exhausted(policy: approvalClick.policy) == true {
            let decision = allow ? "allow" : "deny"
            let rounds = approvalClick.retry?.completedPollRounds ?? 1
            let message = "failed to click the \(decision) button in Gemini.app after \(rounds) attempt(s); try clicking it manually in Gemini.app"
            StderrLog.write("ax: resolveToolCard failed reason=\(resolve.reason) kind=\(approval.kind)")
            return permissionClickTurnFailure(
                message: message,
                engine: engine,
                presenter: presenter,
                stored: &stored,
                turnId: turnId,
                obsSeq: obsSeq,
                sample: sample,
                trace: trace,
                chatUUID: chatUUID,
                imageExport: imageExport,
                control: control,
                answerChunks: &answerChunks,
                thoughtChunks: &thoughtChunks,
                statusChunks: &statusChunks,
                reflows: &reflows,
                polls: polls
            )
        }
        StderrLog.write("ax: resolveToolCard will retry reason=\(resolve.reason) kind=\(approval.kind)")
        return nil
    }

    private func finishClientCancelTurn(
        driver: AgentDriver,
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
        answerChunks: inout Int,
        thoughtChunks: inout Int,
        statusChunks: inout Int,
        reflows: inout Int,
        polls: Int
    ) -> TurnOutcome {
        _ = driver.stopConversation(chatUUID: chatUUID)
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
            answerChunks: &answerChunks,
            thoughtChunks: &thoughtChunks,
            statusChunks: &statusChunks,
            reflows: &reflows
        )
        logEnd(
            trace: trace, turnId: turnId, obsSeq: obsSeq, stopReason: "cancelled", because: "client",
            sample: sample, engine: engine, polls: polls, answerChunks: answerChunks,
            thoughtChunks: thoughtChunks, statusChunks: statusChunks, reflows: reflows
        )
        return .stop("cancelled")
    }

    private func permissionClickTurnFailure(
        message: String,
        engine: TurnEngine,
        presenter: TurnPresenter,
        stored: inout SessionRecord,
        turnId: String,
        obsSeq: Int,
        sample: TurnObservation,
        trace: TurnTrace,
        chatUUID: String,
        imageExport: ImageExportTurnState,
        control: TurnControl,
        answerChunks: inout Int,
        thoughtChunks: inout Int,
        statusChunks: inout Int,
        reflows: inout Int,
        polls: Int
    ) -> TurnOutcome {
        dispatch(
            output: engine.markFailed(reason: "permission-click"),
            presenter: presenter,
            sessionId: stored.sessionId,
            turnId: turnId,
            obsSeq: obsSeq,
            sample: sample,
            trace: trace,
            chatUUID: chatUUID,
            imageExport: imageExport,
            control: control,
            answerChunks: &answerChunks,
            thoughtChunks: &thoughtChunks,
            statusChunks: &statusChunks,
            reflows: &reflows
        )
        trace.recordEngineEvent(event: "fail", obsSeq: obsSeq, reason: "permission-click")
        logEnd(
            trace: trace, turnId: turnId, obsSeq: obsSeq, stopReason: "failure", because: "permission-click",
            sample: sample, engine: engine, polls: polls, answerChunks: answerChunks,
            thoughtChunks: thoughtChunks, statusChunks: statusChunks, reflows: reflows
        )
        return .failure(message)
    }

    private func waitForApprovalClickRetry(
        until retryDeadline: TimeInterval,
        turnDeadline: Date?,
        driver: AgentDriver,
        control: TurnControl
    ) {
        while Date().timeIntervalSince1970 < retryDeadline {
            if turnDeadline.map({ Date() >= $0 }) == true { return }
            if control.isCancelled() { return }
            let remaining = retryDeadline - Date().timeIntervalSince1970
            driver.waitForNextPoll(timeout: min(0.1, max(0, remaining)))
            if control.isCancelled() { return }
        }
    }

    private func clickToolCard(
        driver: AgentDriver,
        chatUUID: String,
        allow: Bool,
        approval: ApprovalRequest,
        control: TurnControl,
        policy: ApprovalClickRetryPolicy
    ) -> ToolCardResolveResult {
        let attempts = max(1, policy.intraRoundAttempts)
        var last = ToolCardResolveResult.failure("card-not-found")
        for attempt in 0..<attempts {
            if control.isCancelled() { return .failure("cancelled") }
            let resolve = driver.resolveToolCard(chatUUID: chatUUID, allow: allow, expected: approval)
            if resolve.ok { return resolve }
            last = resolve
            if attempt + 1 < attempts, policy.intraRoundDelay > 0 {
                Thread.sleep(forTimeInterval: policy.intraRoundDelay)
                if control.isCancelled() { return .failure("cancelled") }
            }
        }
        StderrLog.write("ax: resolveToolCard failed after \(attempts) intra-round attempts kind=\(approval.kind) reason=\(last.reason)")
        return last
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
        answerChunks: inout Int,
        thoughtChunks: inout Int,
        statusChunks: inout Int,
        reflows: inout Int
    ) {
        var output = output
        output.events = materializeGeneratedImages(
            events: output.events,
            chatUUID: chatUUID,
            turnId: turnId,
            obsSeq: obsSeq,
            sample: sample,
            finishing: output.canFinish
                || output.phase == .complete
                || output.phase == .stopped
                || output.phase == .failed,
            imageExport: imageExport,
            control: control
        )
        for event in output.events {
            switch event {
            case .phaseChanged(let from, let to, let reason):
                turnLog.layer(
                    "engine",
                    turnId: turnId,
                    obsSeq: obsSeq,
                    event: "phase_change",
                    fields: "from=\(from.rawValue) to=\(to.rawValue) reason=\(reason)"
                )
                trace.recordEngineEvent(
                    event: "phase_change",
                    obsSeq: obsSeq,
                    fromPhase: from.rawValue,
                    toPhase: to.rawValue,
                    phase: to.rawValue,
                    reason: reason
                )
            case .diffDecision(let update):
                logDiffDecision(update: update, sample: sample, turnId: turnId, obsSeq: obsSeq)
                trace.recordDiffDecision(stream: "answer", update: update, obsSeq: obsSeq)
            case .permissionRequired:
                trace.recordEngineEvent(event: "permission_required", obsSeq: obsSeq, reason: "approval")
            case .turnEnded(let reason):
                trace.recordEngineEvent(
                    event: "turn_ended",
                    obsSeq: obsSeq,
                    phase: output.phase.rawValue,
                    reason: reason
                )
            case .answerDelta(_, let reflowed, _):
                if reflowed { reflows += 1 }
            case .toolCall(let call, let isUpdate, let status, _):
                turnLog.layer(
                    "engine",
                    turnId: turnId,
                    obsSeq: obsSeq,
                    event: isUpdate ? "tool_call_update" : "tool_call",
                    fields: "toolCallIdLen=\(call.stableID.count) toolCallIdSuffix=\(call.shortIDSuffix) kind=\(call.acpKind) status=\(status) tools=\(sample.remyToolCalls.count)"
                )
            case .imageGenerated(let image, _):
                turnLog.layer(
                    "engine",
                    turnId: turnId,
                    obsSeq: obsSeq,
                    event: "image",
                    fields: "imageKey=\(image.shortKey) mimeType=\(image.mimeType ?? "-") byteSize=\(image.byteSize) images=\(sample.generatedImages.count) block=\(image.blockSource)"
                )
            default:
                break
            }
        }
        let presented = presenter.present(output.events, obsSeq: obsSeq)
        var nextThoughtChunk = thoughtChunks
        var nextStatusChunk = statusChunks
        var nextAnswerChunk = answerChunks
        for decision in presented.decisions {
            trace.recordPresenterDecision(decision, client: presenter.clientID)
            let source = decision.source?.rawValue ?? "-"
            let messageId = decision.messageId.isEmpty ? "-" : decision.messageId
            if decision.action == .emit {
                let chunkIdx: Int
                switch decision.stream {
                case .thought:
                    nextThoughtChunk += 1
                    chunkIdx = nextThoughtChunk
                case .status:
                    nextStatusChunk += 1
                    chunkIdx = nextStatusChunk
                case .answer:
                    nextAnswerChunk += 1
                    chunkIdx = nextAnswerChunk
                case .toolCall, .image:
                    chunkIdx = 0
                }
                turnLog.layer(
                    "presenter",
                    turnId: turnId,
                    obsSeq: obsSeq,
                    event: "presenter_emit",
                    fields: "stream=\(decision.stream.rawValue) client=\(presenter.clientID) messageId=\(messageId) textLen=\(decision.textLen) totalLen=\(decision.cumulativeLen) chunkIdx=\(chunkIdx) reflowed=\(decision.reflowed ? 1 : 0) source=\(source)"
                )
            } else {
                var dropFields = "stream=\(decision.stream.rawValue) client=\(presenter.clientID) reason=\(decision.reason) textLen=\(decision.textLen) source=\(source) messageId=\(messageId)"
                if !decision.imageKey.isEmpty {
                    dropFields += " imageKey=\(decision.imageKey)"
                }
                turnLog.layer(
                    "presenter",
                    turnId: turnId,
                    obsSeq: obsSeq,
                    event: "presenter_drop",
                    fields: dropFields
                )
            }
        }
        for event in presented.events {
            switch event {
            case .thought(let text, let messageId, let source, let cumulative):
                emit(sessionId: sessionId, kind: "agent_thought_chunk", text: text, messageId: messageId)
                if source == .f31 {
                    statusChunks += 1
                    trace.statusChunks = statusChunks
                } else {
                    thoughtChunks += 1
                    trace.thoughtChunks = thoughtChunks
                }
                trace.recordAcpSend(
                    kind: "agent_thought_chunk",
                    text: text,
                    messageId: messageId,
                    source: source.rawValue,
                    obsSeq: obsSeq,
                    cumulativeLen: cumulative
                )
                turnLog.layer(
                    "acp",
                    turnId: turnId,
                    obsSeq: obsSeq,
                    event: "acp_send",
                    fields: "kind=agent_thought_chunk messageId=\(messageId) textLen=\(text.count) cumulativeLen=\(cumulative) reflowed=0 source=\(source.rawValue)"
                )
            case .answer(let text, let messageId, let reflowed, let cumulative):
                emit(sessionId: sessionId, kind: "agent_message_chunk", text: text, messageId: messageId)
                answerChunks += 1
                trace.answerChunks = answerChunks
                if reflowed { trace.reflows += 1 }
                trace.recordAcpSend(
                    kind: "agent_message_chunk",
                    text: text,
                    reflowed: reflowed,
                    messageId: messageId,
                    obsSeq: obsSeq,
                    cumulativeLen: cumulative
                )
                turnLog.layer(
                    "acp",
                    turnId: turnId,
                    obsSeq: obsSeq,
                    event: "acp_send",
                    fields: "kind=agent_message_chunk messageId=\(messageId) textLen=\(text.count) cumulativeLen=\(cumulative) reflowed=\(reflowed ? 1 : 0) source=-"
                )
            case .toolCall(let toolCallId, let title, let kind, let status, let isUpdate, let rawInput, let contentText, _):
                emitToolCall(
                    sessionId: sessionId,
                    toolCallId: toolCallId,
                    title: title,
                    kind: kind,
                    status: status,
                    isUpdate: isUpdate,
                    rawInput: rawInput,
                    contentText: contentText
                )
                let suffix = toolCallId.count <= 6 ? toolCallId : String(toolCallId.suffix(6))
                trace.recordToolCallSend(
                    isUpdate: isUpdate,
                    toolCallId: toolCallId,
                    toolKind: kind,
                    status: status,
                    obsSeq: obsSeq
                )
                turnLog.layer(
                    "acp",
                    turnId: turnId,
                    obsSeq: obsSeq,
                    event: "acp_send",
                    fields: "kind=\(isUpdate ? "tool_call_update" : "tool_call") toolCallIdLen=\(toolCallId.count) toolCallIdSuffix=\(suffix) toolKind=\(kind) status=\(status) source=f31_tool"
                )
            case .richMedia(let text, let messageId, let source, let cumulative):
                emit(sessionId: sessionId, kind: "agent_message_chunk", text: text, messageId: messageId)
                trace.recordAcpSend(
                    kind: "agent_message_chunk",
                    text: text,
                    messageId: messageId,
                    source: source.rawValue,
                    obsSeq: obsSeq,
                    cumulativeLen: cumulative
                )
                turnLog.layer(
                    "acp",
                    turnId: turnId,
                    obsSeq: obsSeq,
                    event: "acp_send",
                    fields: "kind=agent_message_chunk messageId=\(messageId) textLen=\(text.count) cumulativeLen=\(cumulative) reflowed=0 source=\(source.rawValue)"
                )
            case .image(let markdownText, let imageDataBase64, let mimeType, let renderMode, let imageKey, let byteSize, let messageId, _):
                if let imageDataBase64, let mimeType, renderMode == "acp_image_block" {
                    emitImageBlock(sessionId: sessionId, dataBase64: imageDataBase64, mimeType: mimeType, messageId: messageId)
                } else if let markdownText {
                    emit(sessionId: sessionId, kind: "agent_message_chunk", text: markdownText, messageId: messageId)
                }
                trace.recordImageSend(
                    renderMode: renderMode,
                    mimeType: mimeType,
                    byteSize: byteSize,
                    imageKey: imageKey,
                    obsSeq: obsSeq,
                    markdownLen: markdownText?.count ?? 0,
                    messageId: messageId
                )
                turnLog.layer(
                    "acp",
                    turnId: turnId,
                    obsSeq: obsSeq,
                    event: "acp_send",
                    fields: "kind=agent_message_chunk messageId=\(messageId) textLen=\(markdownText?.count ?? 0) mimeType=\(mimeType ?? "-") byteSize=\(byteSize) imageKey=\(imageKey) renderMode=\(renderMode) source=image"
                )
            case .permissionRequest:
                break
            }
        }
    }

    private func refreshPendingImage(
        _ pending: DecodedGeneratedImage,
        sample: TurnObservation
    ) -> DecodedGeneratedImage {
        let latest = sample.generatedImages.first { $0.dedupKey == pending.dedupKey }
            ?? pending.urlKey.flatMap { urlKey in
                sample.generatedImages.first { $0.urlKey == urlKey }
            }
        guard let latest else { return pending }
        return DecodedMediaSupport.mergeImageMetadata(latest, pending)
    }

    private func logImageExport(turnId: String, obsSeq: Int, fields: String) {
        StderrLog.layer("ax", turnId: turnId, obsSeq: obsSeq, event: "image_export", fields: fields)
        turnLog.layer("ax", turnId: turnId, obsSeq: obsSeq, event: "image_export", fields: fields)
    }

    private func materializeGeneratedImages(
        events: [TurnEvent],
        chatUUID: String,
        turnId: String,
        obsSeq: Int,
        sample: TurnObservation,
        finishing: Bool,
        imageExport: ImageExportTurnState,
        control: TurnControl
    ) -> [TurnEvent] {
        let axExportEnabled = ImageExportSupport.axExportEnabled()
        let canDefer = axExportEnabled && driver.supportsAXImageExport
        let turnSettled = finishing
            || sample.dbCompletion == .complete
            || sample.dbCompletion == .stopped
        var output: [TurnEvent] = []

        func stripImages(_ batch: [TurnEvent]) -> [TurnEvent] {
            batch.filter { event in
                if case .imageGenerated = event { return false }
                return true
            }
        }

        if control.isCancelled() {
            imageExport.pending.removeAll()
            return stripImages(events)
        }

        if canDefer && turnSettled && !imageExport.pending.isEmpty {
            let pending = imageExport.pending
            imageExport.pending.removeAll()
            for item in pending {
                if control.isCancelled() {
                    imageExport.pending.removeAll()
                    return stripImages(output + events)
                }
                let refreshed = refreshPendingImage(item.image, sample: sample)
                if refreshed.data != nil {
                    output.append(.imageGenerated(image: refreshed, obsSeq: obsSeq))
                    continue
                }
                if let materialized = exportOrFallbackImage(
                    image: refreshed,
                    eventSeq: obsSeq,
                    chatUUID: chatUUID,
                    turnId: turnId,
                    obsSeq: obsSeq,
                    imageExport: imageExport,
                    sample: sample,
                    control: control,
                    axExportEnabled: axExportEnabled,
                    allowDefer: false,
                    isRetry: true
                ) {
                    output.append(materialized)
                }
            }
        }

        for event in events {
            guard case .imageGenerated(let image, let eventSeq) = event else {
                output.append(event)
                continue
            }
            if control.isCancelled() {
                imageExport.pending.removeAll()
                return stripImages(output)
            }
            if imageExport.pending.contains(where: { $0.image.dedupKey == image.dedupKey }) {
                continue
            }
            if let materialized = exportOrFallbackImage(
                image: image,
                eventSeq: eventSeq,
                chatUUID: chatUUID,
                turnId: turnId,
                obsSeq: obsSeq,
                imageExport: imageExport,
                sample: sample,
                control: control,
                axExportEnabled: axExportEnabled,
                allowDefer: canDefer && !turnSettled,
                isRetry: false
            ) {
                output.append(materialized)
            }
        }
        if control.isCancelled() {
            imageExport.pending.removeAll()
            return stripImages(output)
        }
        return output
    }

    /// Returns a presentable image event, or `nil` when the image is deferred or dropped.
    private func exportOrFallbackImage(
        image: DecodedGeneratedImage,
        eventSeq: Int,
        chatUUID: String,
        turnId: String,
        obsSeq: Int,
        imageExport: ImageExportTurnState,
        sample: TurnObservation,
        control: TurnControl,
        axExportEnabled: Bool,
        allowDefer: Bool,
        isRetry: Bool
    ) -> TurnEvent? {
        if let data = image.data, !data.isEmpty {
            return .imageGenerated(image: image, obsSeq: eventSeq)
        }
        if let cached = imageExport.cache[image.dedupKey] {
            let enriched = image.withMaterializedData(
                cached.data,
                mimeType: cached.mimeType,
                widthPx: cached.widthPx,
                heightPx: cached.heightPx
            )
            return .imageGenerated(image: enriched, obsSeq: eventSeq)
        }
        guard axExportEnabled else {
            return .imageGenerated(image: image, obsSeq: eventSeq)
        }
        if control.isCancelled() {
            var fields = "result=cancelled ms=0"
            if isRetry { fields += " retry=true" }
            logImageExport(turnId: turnId, obsSeq: obsSeq, fields: fields)
            return nil
        }
        let started = Date()
        let slotKey = image.slotKey ?? image.dedupKey
        let messagePK = image.slotKey.flatMap(Self.pkFromSlotKey) ?? sample.latestRowPK ?? 0
        let address: DBImageAddress?
        if messagePK > 0 {
            address = driver.computeImageAddress(
                chatUUID: chatUUID,
                messagePK: messagePK,
                imageSlotKey: slotKey
            )
        } else {
            address = nil
        }
        guard let minIdx = imageExport.turnStartConversationImageCount else {
            var fields = "result=deferred_baseline ms=0 slot=\(slotKey)"
            if isRetry { fields += " retry=true" }
            logImageExport(turnId: turnId, obsSeq: obsSeq, fields: fields)
            return nil
        }
        let exported = driver.exportGeneratedImage(
            chatUUID: chatUUID,
            image: image,
            excludedCardIdentifiers: imageExport.exportedCardIDs,
            address: address,
            minConversationImageIndex: minIdx,
            shouldCancel: { control.isCancelled() }
        )
        let elapsed = max(0, Int((Date().timeIntervalSince(started) * 1000).rounded()))
        let selectionFields = imageExportSelectionFields(
            driver: driver,
            address: address,
            minIdx: minIdx
        )
        if control.isCancelled() {
            var fields = "result=cancelled ms=\(elapsed) \(selectionFields)"
            if isRetry { fields += " retry=true" }
            logImageExport(turnId: turnId, obsSeq: obsSeq, fields: fields)
            return nil
        }
        if let exported {
            if let card = exported.cardIdentifier, !card.isEmpty {
                imageExport.exportedCardIDs.insert(card)
            }
            imageExport.cache[image.dedupKey] = exported
            let ms = exported.elapsedMs > 0 ? exported.elapsedMs : elapsed
            var fields = "result=ok mimeType=\(exported.mimeType) byteSize=\(exported.data.count) ms=\(ms) \(selectionFields)"
            if isRetry { fields += " retry=true" }
            logImageExport(turnId: turnId, obsSeq: obsSeq, fields: fields)
            let enriched = image.withMaterializedData(
                exported.data,
                mimeType: exported.mimeType,
                widthPx: exported.widthPx,
                heightPx: exported.heightPx
            )
            return .imageGenerated(image: enriched, obsSeq: eventSeq)
        }
        var missFields = "result=miss ms=\(elapsed) \(selectionFields)"
        if allowDefer {
            missFields += " deferred=true"
        } else if isRetry {
            missFields += " retry=true"
        }
        logImageExport(turnId: turnId, obsSeq: obsSeq, fields: missFields)
        if allowDefer {
            if !imageExport.pending.contains(where: { $0.image.dedupKey == image.dedupKey }) {
                imageExport.pending.append(PendingImageExport(image: image, obsSeq: eventSeq))
            }
            return nil
        }
        return .imageGenerated(image: image, obsSeq: eventSeq)
    }

    private func imageExportSelectionFields(
        driver: AgentDriver,
        address: DBImageAddress?,
        minIdx: Int
    ) -> String {
        let reported = driver.lastImageExportLogFields()
        if !reported.isEmpty { return reported }
        guard let address else {
            return "selection=no_address cards=0 dbTotal=0 targetIdx=-1 minIdx=\(minIdx)"
        }
        return "selection=miss cards=0 dbTotal=\(address.totalConversationImages) targetIdx=\(address.conversationImageIndex) minIdx=\(minIdx)"
    }

    private static func pkFromSlotKey(_ slotKey: String) -> Int64? {
        // slot:pk418:f19.f21:0:0
        guard slotKey.hasPrefix("slot:pk") else { return nil }
        let rest = slotKey.dropFirst("slot:pk".count)
        let digits = rest.prefix(while: { $0.isNumber })
        return Int64(digits)
    }

    func needsReconcile(_ update: StreamUpdate) -> Bool {
        !update.authoritative.isEmpty && update.emitted != update.authoritative
    }
    func emit(sessionId: String, kind: String, text: String, messageId: String? = nil) {
        var update: [String: Any] = [
            "sessionUpdate": kind,
            "content": [
                "type": "text",
                "text": text,
            ],
        ]
        if let messageId, !messageId.isEmpty {
            update["messageId"] = messageId
        }
        transport.notify(method: "session/update", params: [
            "sessionId": sessionId,
            "update": update,
        ])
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
        var update: [String: Any] = [
            "sessionUpdate": isUpdate ? "tool_call_update" : "tool_call",
            "toolCallId": toolCallId,
            "title": title,
            "kind": kind,
            "status": status,
        ]
        if !rawInput.isEmpty {
            update["rawInput"] = rawInput
        }
        if let contentText, !contentText.isEmpty {
            update["content"] = [
                [
                    "type": "content",
                    "content": [
                        "type": "text",
                        "text": contentText,
                    ],
                ],
            ]
        }
        transport.notify(method: "session/update", params: [
            "sessionId": sessionId,
            "update": update,
        ])
    }

    func emitImageBlock(sessionId: String, dataBase64: String, mimeType: String, messageId: String?) {
        var update: [String: Any] = [
            "sessionUpdate": "agent_message_chunk",
            "content": [
                "type": "image",
                "data": dataBase64,
                "mimeType": mimeType,
            ],
        ]
        if let messageId, !messageId.isEmpty {
            update["messageId"] = messageId
        }
        transport.notify(method: "session/update", params: [
            "sessionId": sessionId,
            "update": update,
        ])
    }

    private func logBaseline(chatUUID: String, sample: TurnObservation, turnId: String, obsSeq: Int) {
        let diagnostic = sample.dbDiagnostic
        let dbValid: String
        if diagnostic == "invalid-baseline" {
            dbValid = "0"
        } else if sample.replyFromDB || diagnostic != nil {
            dbValid = "1"
        } else {
            dbValid = "-"
        }
        let dbIdx = diagnosticValue(diagnostic, key: "idx")
        let dbPK = diagnosticValue(diagnostic, key: "pk")
        let axCount = diagnosticValue(diagnostic, key: "rows")
        turnLog.layer(
            "db",
            turnId: turnId,
            obsSeq: obsSeq,
            event: "baseline",
            fields: "chatUUID=\(chatUUID) dbValid=\(dbValid) dbIdx=\(dbIdx) dbPK=\(dbPK) axCount=\(axCount)"
        )
    }

    private func logDBChange(
        sample: TurnObservation,
        turnId: String,
        obsSeq: Int,
        first: Bool,
        lastFingerprint: inout String
    ) {
        let diagnostic = sample.dbDiagnostic
        let source = TurnTrace.observationSource(sample)
        let pk = sample.latestRowPK.map(String.init) ?? diagnosticValue(diagnostic, key: "pk")
        let opt = diagnosticValue(diagnostic, key: "opt")
        let idx = diagnosticValue(diagnostic, key: "idx")
        let rows = sample.rowCount > 0 ? String(sample.rowCount) : diagnosticValue(diagnostic, key: "rows")
        let deliv = sample.deliveryStatus.map(String.init) ?? diagnosticValue(diagnostic, key: "deliv")
        let remyChars = sample.remyStatusLines.reduce(0) { $0 + $1.count }
        var fingerprintParts: [String] = [source, pk, opt, idx, rows]
        fingerprintParts.append(String(sample.activityBlockCount))
        fingerprintParts.append(sample.stopVisible ? "1" : "0")
        fingerprintParts.append(sample.dbCompletion.label)
        fingerprintParts.append(deliv)
        fingerprintParts.append(sample.goalStatus.label)
        fingerprintParts.append(String(sample.markdown.count))
        fingerprintParts.append(String(sample.thoughtText.count))
        fingerprintParts.append(String(sample.remyStatusLines.count))
        fingerprintParts.append(String(remyChars))
        fingerprintParts.append(String(sample.remyToolCalls.count))
        fingerprintParts.append(String(sample.generatedImages.count))
        fingerprintParts.append(String(sample.actionCards.count))
        fingerprintParts.append(sample.pendingActionCard == nil ? "0" : "1")
        fingerprintParts.append(sample.hasToolConsentBlock ? "1" : "0")
        fingerprintParts.append(sample.hasElicitationsBlock ? "1" : "0")
        fingerprintParts.append(sample.waitingForInput ? "1" : "0")
        fingerprintParts.append(sample.error == nil ? "0" : "1")
        fingerprintParts.append(String(sample.followUpSuggestions?.items.count ?? 0))
        fingerprintParts.append(String(sample.documentArtifacts.count))
        fingerprintParts.append(String(sample.webSources.count))
        fingerprintParts.append(Self.unhandledFieldToken(sample.unhandledMessageTreeFields))
        let diagLabel = diagnostic.flatMap { value -> String? in
            value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : value
        } ?? "-"
        fingerprintParts.append(diagLabel)
        let fingerprint = fingerprintParts.joined(separator: "|")
        let diagToken: String
        if diagLabel != "-",
           diagLabel.unicodeScalars.allSatisfy({
               !CharacterSet.whitespacesAndNewlines.contains($0) && $0 != "="
           }) {
            diagToken = diagLabel
        } else {
            diagToken = "-"
        }
        let changed = fingerprint != lastFingerprint
        if !first && !changed && sample.error == nil { return }
        lastFingerprint = fingerprint
        turnLog.layer(
            "db",
            turnId: turnId,
            obsSeq: obsSeq,
            event: "db_change",
            fields: "changed=\(changed || first ? 1 : 0) src=\(source) diag=\(diagToken) pk=\(pk) opt=\(opt) idx=\(idx) rows=\(rows) act=\(sample.activityBlockCount) stop=\(sample.stopVisible ? 1 : 0) comp=\(sample.dbCompletion.label) signal=\(TurnTrace.completionSignal(sample)) deliv=\(deliv) goal=\(sample.goalStatus.label) answerLen=\(sample.markdown.count) thLen=\(sample.thoughtText.count) remyLines=\(sample.remyStatusLines.count) remyChars=\(remyChars) tools=\(sample.remyToolCalls.count) images=\(sample.generatedImages.count) actionCards=\(sample.actionCards.count) pendingCard=\(sample.pendingActionCard == nil ? 0 : 1) consent=\(sample.hasToolConsentBlock ? 1 : 0) elicit=\(sample.hasElicitationsBlock ? 1 : 0) wait=\(sample.waitingForInput ? 1 : 0) err=\(sample.error == nil ? 0 : 1) f52=\(sample.followUpSuggestions?.items.count ?? 0) f61=\(sample.documentArtifacts.count) sources=\(sample.webSources.count) unkF19=\(Self.unhandledFieldToken(sample.unhandledMessageTreeFields))"
        )
    }

    private func logDiffDecision(update: StreamUpdate, sample: TurnObservation, turnId: String, obsSeq: Int) {
        let kind: String
        if update.holding {
            kind = "hold"
        } else if update.ignoredGlitch {
            kind = "glitch"
        } else if update.reflowed {
            kind = "reflow"
        } else if update.resynced {
            kind = "resync"
        } else if update.holdbackFlushed > 0 {
            kind = "holdback_flush"
        } else if update.heldChars > 0 {
            kind = "holdback"
        } else {
            return
        }
        let reason = update.holdbackFlushReason.isEmpty ? kind : update.holdbackFlushReason
        turnLog.layer(
            "engine",
            turnId: turnId,
            obsSeq: obsSeq,
            event: "diff_decision",
            fields: "kind=\(kind) stream=answer shared=\(update.sharedPrefixCount) prevEmitted=\(update.previousEmittedCount) curLen=\(sample.markdown.count) emittedLen=\(update.emitted.count) authLen=\(update.authoritative.count) held=\(update.heldChars) flushedChars=\(update.holdbackFlushed) reason=\(reason) reflow=\(update.reflowed ? 1 : 0)"
        )
    }

    private func logConfirmRead(sample: TurnObservation, update: StreamUpdate, turnId: String, obsSeq: Int, trace: TurnTrace) {
        turnLog.layer(
            "engine",
            turnId: turnId,
            obsSeq: obsSeq,
            event: "confirm_read",
            fields: "fromDB=\(sample.replyFromDB ? 1 : 0) comp=\(sample.dbCompletion.label) answerLen=\(sample.markdown.count) emittedLen=\(update.emitted.count) authLen=\(update.authoritative.count) reflowed=\(update.reflowed ? 1 : 0)"
        )
        trace.recordEngineEvent(
            event: "confirm_read",
            obsSeq: obsSeq,
            reason: sample.dbCompletion.label,
            emittedLen: update.emitted.count,
            authoritativeLen: update.authoritative.count,
            heldChars: update.heldChars,
            reflowed: update.reflowed
        )
    }

    private func logEnd(
        trace: TurnTrace,
        turnId: String,
        obsSeq: Int,
        stopReason: String,
        because: String,
        sample: TurnObservation?,
        engine: TurnEngine?,
        polls: Int,
        answerChunks: Int,
        thoughtChunks: Int,
        statusChunks: Int,
        reflows: Int
    ) {
        let emittedLen = engine?.emittedAnswer.count ?? 0
        let authLen = engine?.authoritativeAnswer.count ?? 0
        let thoughtLen = max(trace.thoughtLen, sample?.thoughtText.count ?? 0)
        let src = sample.map { TurnTrace.observationSource($0) } ?? trace.source
        turnLog.layer(
            "engine",
            turnId: turnId,
            obsSeq: obsSeq,
            event: "end",
            fields: "stopReason=\(stopReason) because=\(because) elapsedMs=\(trace.elapsedMs()) polls=\(polls) answerChunks=\(answerChunks) thoughtChunks=\(thoughtChunks) statusChunks=\(statusChunks) toolCalls=\(sample?.remyToolCalls.count ?? 0) images=\(sample?.generatedImages.count ?? 0) reflows=\(reflows) emittedLen=\(emittedLen) authLen=\(authLen) thoughtLen=\(thoughtLen) src=\(src)"
        )
        trace.recordTurnEnd(stopReason: stopReason, because: because, sample: sample)
    }

    private func cleanupTemporaryAttachments(_ attachments: [PromptAttachment]) {
        PromptInputImageStore.shared.cleanup(attachments)
    }

    private func logPromptIngress(
        turnId: String,
        attachments: [PromptAttachment],
        unhandledPromptBlocks: [UnhandledPromptBlock],
        trace: TurnTrace?,
        writeTurnLog: Bool = true
    ) {
        if !unhandledPromptBlocks.isEmpty {
            let types = unhandledPromptBlocks.map { sanitizeLogToken($0.type) }.joined(separator: ",")
            let hasDataCount = unhandledPromptBlocks.filter(\.hasData).count
            let hasURICount = unhandledPromptBlocks.filter(\.hasURI).count
            let mimeTypes = unhandledPromptBlocks
                .compactMap(\.mimeType)
                .map { sanitizeLogToken($0) }
                .filter { !$0.isEmpty }
                .joined(separator: ",")
            let fields = "count=\(unhandledPromptBlocks.count) types=\(types.isEmpty ? "-" : types) mimeTypes=\(mimeTypes.isEmpty ? "-" : mimeTypes) hasDataCount=\(hasDataCount) hasURICount=\(hasURICount)"
            if writeTurnLog {
                turnLog.layer("acp", turnId: turnId, obsSeq: 0, event: "unhandled_prompt_blocks", fields: fields)
            }
            trace?.recordEngineEvent(event: "unhandled_prompt_blocks", obsSeq: 0, reason: fields)
        }
        if !attachments.isEmpty {
            let mimeTypes = attachments.map { sanitizeLogToken($0.mimeType) }.joined(separator: ",")
            let totalBytes = attachments.reduce(0) { $0 + max(0, $1.byteCount) }
            let tempCount = attachments.filter(\.isTemporary).count
            let fields = "count=\(attachments.count) mimeTypes=\(mimeTypes.isEmpty ? "-" : mimeTypes) totalBytes=\(totalBytes) tempCount=\(tempCount)"
            if writeTurnLog {
                turnLog.layer("acp", turnId: turnId, obsSeq: 0, event: "prompt_attachments", fields: fields)
            }
            trace?.recordEngineEvent(event: "prompt_attachments", obsSeq: 0, reason: fields)
        }
    }

    private func sanitizeLogToken(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var cleaned = ""
        for scalar in trimmed.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) || scalar == "/" || scalar == "." || scalar == "-" || scalar == "_" {
                cleaned.unicodeScalars.append(scalar)
            }
            if cleaned.count >= 64 { break }
        }
        return cleaned
    }

    private static func unhandledFieldToken(_ fields: [UnhandledMessageTreeField]) -> String {
        DecodedMediaSupport.unhandledFieldToken(fields)
    }

    private func diagnosticValue(_ diagnostic: String?, key: String) -> String {
        guard let diagnostic, !diagnostic.isEmpty else { return "-" }
        for part in diagnostic.split(separator: " ") {
            let pair = part.split(separator: "=", maxSplits: 1)
            if pair.count == 2, pair[0] == key {
                return String(pair[1])
            }
        }
        return "-"
    }
}
