import Foundation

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

    func runTurn(record: SessionRecord, text: String, control: TurnControl) -> TurnOutcome {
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
        if control.isCancelled() { return .stop("cancelled") }
        var stored = record
        let firstTurn = stored.chatUUID.isEmpty
        let scratchFirstTurn = firstTurn && titles.isFolderlessSession(stored.cwd)
        let prompt = firstTurn && !scratchFirstTurn ? "[Working Directory: \(stored.cwd)]\n\n\(text)" : text
        let environment = ProcessInfo.processInfo.environment
        let turnId = String(UUID().uuidString.prefix(8)).lowercased()
        let replySource = RuntimeConfig.replySource(environment: environment).rawValue
        let trace = TurnTrace()
        let turnStart = Date()
        turnLog.begin(
            sessionId: stored.sessionId,
            chatUUID: stored.chatUUID,
            prompt: text,
            turnId: turnId,
            replySource: replySource,
            tailHoldback: answerTailHoldback,
            dbSettle: RuntimeConfig.dbSettleInterval(environment: environment),
            dbCompleteSettle: RuntimeConfig.dbCompleteSettleInterval(environment: environment),
            dbThoughts: RuntimeConfig.dbThoughtsEnabled(environment: environment),
            startedAt: turnStart
        )
        let chatUUID: String
        let sendStarted = Date()
        do {
            beginSubmit()
            defer { endSubmit() }
            chatUUID = try driver.submit(
                existingChatUUID: stored.chatUUID,
                mountDir: scratchFirstTurn ? "" : (firstTurn ? (stored.mountDir ?? "") : ""),
                model: stored.model,
                prompt: prompt
            )
            let sendMs = max(0, Int((Date().timeIntervalSince(sendStarted) * 1000).rounded()))
            turnLog.event("send_prompt elapsedMs=\(sendMs) ok=1", dedupe: false)
            lock.lock()
            turnChatUUIDs[stored.sessionId] = chatUUID
            lock.unlock()
        } catch {
            let sendMs = max(0, Int((Date().timeIntervalSince(sendStarted) * 1000).rounded()))
            turnLog.event("send_prompt elapsedMs=\(sendMs) ok=0 err=\(String(describing: error))", dedupe: false)
            trace.begin(
                sessionId: stored.sessionId,
                chatUUID: stored.chatUUID,
                prompt: text,
                turnId: turnId,
                replySourceMode: replySource,
                startedAt: turnStart
            )
            logEnd(
                trace: trace,
                stopReason: "failure",
                because: "send_prompt",
                sample: nil,
                answer: nil
            )
            return .failure(String(describing: error))
        }
        trace.begin(
            sessionId: stored.sessionId,
            chatUUID: chatUUID,
            prompt: text,
            turnId: turnId,
            replySourceMode: replySource,
            startedAt: turnStart
        )
        turnLog.event(
            "baseline chatUUID=\(chatUUID) dbValid=- dbIdx=- dbPK=- axCount=-",
            dedupe: false
        )
        if control.isCancelled() {
            _ = driver.stopConversation(chatUUID: chatUUID)
            turnLog.event("cancel because=client", dedupe: false)
            logEnd(trace: trace, stopReason: "cancelled", because: "client", sample: nil, answer: nil)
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
        var thought = ThoughtStream(
            idPrefix: "thought-\(turnTag)",
            dedupAcrossTurn: replySource != "ax"
        )
        let answerMessageID = "msg-\(turnTag)"
        var answer = StreamingDiffEngine(tailHoldback: answerTailHoldback)
        var hasEmittedAnswerChunk = false
        var gate = TurnEndGate()
        var permissions = PermissionGate()
        var lastLog = Date.distantPast
        let turnTimeout = RuntimeConfig.turnTimeout(environment: environment)
        let errorGrace = RuntimeConfig.errorGrace(environment: environment)
        let deadline = turnTimeout.map { Date().addingTimeInterval($0) }
        var errorSince: Date?
        while deadline.map({ Date() < $0 }) ?? true {
            if control.isCancelled() {
                _ = driver.stopConversation(chatUUID: chatUUID)
                turnLog.event("cancel because=client", dedupe: false)
                logEnd(trace: trace, stopReason: "cancelled", because: "client", sample: nil, answer: answer)
                return .stop("cancelled")
            }
            let sample = driver.observation(chatUUID: chatUUID)
            trace.polls += 1
            trace.source = sample.replyFromDB ? "db" : "ax"
            trace.thoughtLen = max(trace.thoughtLen, sample.thoughtText.count)
            trace.recordObservation(sample)
            if trace.polls == 1 {
                logBaseline(chatUUID: chatUUID, sample: sample)
            }
            let now = Date().timeIntervalSince1970
            if Date().timeIntervalSince(lastLog) > 2 {
                lastLog = Date()
                StderrLog.write("observe thought=\(sample.thoughtText.count) answer=\(sample.markdown.count) copy=\(sample.hasCopyResponse) stop=\(sample.stopVisible) bytes=\(sample.byteSize) tool=\(sample.approval?.target ?? "-") error=\(sample.error ?? "-")")
            }
            if let error = sample.error {
                turnLog.event(observationLine(sample, emittedLen: answer.emitted.count, authLen: answer.authoritative.count, held: max(0, answer.authoritative.count - answer.emitted.count)), dedupe: false)
                let since = errorSince ?? Date()
                if errorSince == nil { errorSince = since }
                if Date().timeIntervalSince(since) >= errorGrace {
                    _ = driver.stopConversation(chatUUID: chatUUID)
                    turnLog.event("stopReason=failure because=error error=\(error)")
                    logEnd(trace: trace, stopReason: "failure", because: "error", sample: sample, answer: answer)
                    return .failure(error)
                }
                driver.waitForNextPoll(timeout: driver.pollInterval)
                continue
            }
            errorSince = nil
            if let approval = sample.approval {
                let approvalUpdate = publish(sample, sessionId: stored.sessionId, answerMessageID: answerMessageID, thought: &thought, answer: &answer, now: now, hasEmittedAnswerChunk: &hasEmittedAnswerChunk, trace: trace)
                turnLog.event(observationLine(sample, emittedLen: approvalUpdate.emitted.count, authLen: approvalUpdate.authoritative.count, held: approvalUpdate.heldChars), dedupe: false)
                turnLog.event("approval kind=\(approval.kind)")
                if permissions.claim(approval) {
                    beginApproval()
                    defer { endApproval() }
                    switch requestPermission(sessionId: stored.sessionId, approval: approval, trace: trace) {
                    case .allow:
                        let clicked = driver.resolveToolCard(allow: true)
                        turnLog.event("click decision=allow result=\(clicked)")
                    case .reject:
                        let clicked = driver.resolveToolCard(allow: false)
                        turnLog.event("click decision=reject result=\(clicked)")
                    case .cancelled:
                        _ = driver.stopConversation(chatUUID: chatUUID)
                        turnLog.event("cancel because=permission", dedupe: false)
                        logEnd(trace: trace, stopReason: "cancelled", because: "permission", sample: sample, answer: answer)
                        return .stop("cancelled")
                    }
                    permissions.resolved(now: Date().timeIntervalSince1970, byteSize: sample.byteSize, answer: sample.markdown)
                }
                driver.waitForNextPoll(timeout: driver.pollInterval)
                continue
            }
            permissions.cardHidden()
            let update = publish(sample, sessionId: stored.sessionId, answerMessageID: answerMessageID, thought: &thought, answer: &answer, now: now, hasEmittedAnswerChunk: &hasEmittedAnswerChunk, trace: trace)
            turnLog.event(observationLine(sample, emittedLen: update.emitted.count, authLen: update.authoritative.count, held: update.heldChars), dedupe: false)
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
            if readyToFinish(sample, update: update, gate: &gate, now: now) {
                let finalSample = driver.observation(chatUUID: chatUUID)
                trace.polls += 1
                trace.source = finalSample.replyFromDB ? "db" : "ax"
                trace.thoughtLen = max(trace.thoughtLen, finalSample.thoughtText.count)
                trace.recordObservation(finalSample)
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
                var finalUpdate = publish(
                    finalSample,
                    sessionId: stored.sessionId,
                    answerMessageID: answerMessageID,
                    thought: &thought,
                    answer: &answer,
                    now: finalNow,
                    commitReflow: true,
                    hasEmittedAnswerChunk: &hasEmittedAnswerChunk,
                    trace: trace
                )
                turnLog.event(observationLine(finalSample, emittedLen: finalUpdate.emitted.count, authLen: finalUpdate.authoritative.count, held: finalUpdate.heldChars), dedupe: false)
                if needsReconcile(finalUpdate) {
                    finalUpdate = publish(
                        finalSample,
                        sessionId: stored.sessionId,
                        answerMessageID: answerMessageID,
                        thought: &thought,
                        answer: &answer,
                        now: Date().timeIntervalSince1970,
                        commitReflow: true,
                        hasEmittedAnswerChunk: &hasEmittedAnswerChunk,
                        trace: trace
                    )
                    turnLog.event(observationLine(finalSample, emittedLen: finalUpdate.emitted.count, authLen: finalUpdate.authoritative.count, held: finalUpdate.heldChars), dedupe: false)
                }
                if needsReconcile(finalUpdate) {
                    turnLog.event("reconcile_pending emittedLen=\(finalUpdate.emitted.count) authLen=\(finalUpdate.authoritative.count)")
                    driver.waitForNextPoll(timeout: pollTimeout(for: finalSample))
                    continue
                }
                if finalUpdate.reflowed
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
                        turnLog.event("cancel because=client", dedupe: false)
                        logEnd(trace: trace, stopReason: "cancelled", because: "client", sample: finalSample, answer: answer)
                        return .stop("cancelled")
                    }
                    logConfirmRead(sample: finalSample, update: finalUpdate)
                    return ended(&stored, prompt: text, because: "reflow", sample: finalSample, answer: answer, trace: trace)
                }
                let changed = finalSample.markdown != sample.markdown
                    || finalSample.thoughtText != sample.thoughtText
                    || finalSample.dbCompletion != sample.dbCompletion
                if changed || !readyToFinish(finalSample, update: finalUpdate, gate: &gate, now: finalNow) {
                    driver.waitForNextPoll(timeout: pollTimeout(for: finalSample))
                    continue
                }
                if control.isCancelled() {
                    _ = driver.stopConversation(chatUUID: chatUUID)
                    turnLog.event("cancel because=client", dedupe: false)
                    logEnd(trace: trace, stopReason: "cancelled", because: "client", sample: finalSample, answer: answer)
                    return .stop("cancelled")
                }
                let because: String
                if finalSample.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if finalSample.dbCompletion == .stopped {
                        because = "db-stopped-empty"
                    } else {
                        because = "empty-settled"
                    }
                } else if finalSample.replyFromDB {
                    switch finalSample.dbCompletion {
                    case .complete:
                        because = "db-complete"
                    case .stopped:
                        because = "db-stopped"
                    case .streaming, .unknown:
                        because = "db-settled"
                    }
                } else if finalSample.hasCopyResponse {
                    because = "copy-settled"
                } else {
                    because = "settled"
                }
                logConfirmRead(sample: finalSample, update: finalUpdate)
                return ended(&stored, prompt: text, because: because, sample: finalSample, answer: answer, trace: trace)
            }
            driver.waitForNextPoll(timeout: pollTimeout(for: sample))
        }
        _ = driver.stopConversation(chatUUID: chatUUID)
        turnLog.event("stopReason=failure because=timeout")
        logEnd(trace: trace, stopReason: "failure", because: "timeout", sample: nil, answer: answer)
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
        answer: StreamingDiffEngine,
        trace: TurnTrace
    ) -> TurnOutcome {
        stored.updatedAt = Date().timeIntervalSince1970
        sessions.upsert(stored)
        turnLog.event("stopReason=end_turn because=\(because) \(observationLine(sample, emittedLen: answer.emitted.count, authLen: answer.authoritative.count, held: max(0, answer.authoritative.count - answer.emitted.count)))")
        logEnd(trace: trace, stopReason: "end_turn", because: because, sample: sample, answer: answer)
        return .stop("end_turn", renamePrompt: prompt)
    }
    func pollTimeout(for sample: TurnObservation) -> TimeInterval {
        if sample.stopVisible || sample.hasCopyResponse || !sample.markdown.isEmpty {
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
    func requestPermission(sessionId: String, approval: ApprovalRequest, trace: TurnTrace? = nil) -> PermissionChoice {
        let callID = "call-" + String(UUID().uuidString.prefix(8)).lowercased()
        let params: [String: Any] = [
            "sessionId": sessionId,
            "toolCall": [
                "toolCallId": callID,
                "title": approval.title,
                "kind": approval.acpKind,
                "status": "pending",
                "rawInput": approval.rawInput,
            ],
            "options": [
                ["optionId": "allow-once", "name": "Allow once", "kind": "allow_once"],
                ["optionId": "reject-once", "name": "Reject once", "kind": "reject_once"],
            ],
        ]
        let optionCount = (params["options"] as? [Any])?.count ?? 0
        turnLog.event("permission_req session/request_permission kind=\(approval.acpKind) optionCount=\(optionCount)", dedupe: false)
        trace?.recordAcpSend(kind: "permission_request", text: "[\(approval.acpKind)] \(approval.title)")
        let started = Date()
        let response = transport.sendReverseRequest(
            method: "session/request_permission",
            params: params,
            timeout: 600
        )
        let elapsedMs = max(0, Int((Date().timeIntervalSince(started) * 1000).rounded()))
        let decision: String
        let responseSummary: String
        if response == nil {
            decision = "cancelled"
            responseSummary = "outcome=no_response_or_failed"
        } else {
            switch AcpCodec.permissionDecision(response) {
            case .some(true):
                decision = "allow"
                responseSummary = "outcome=selected optionId=allow-once"
            case .some(false):
                decision = "reject"
                responseSummary = "outcome=selected optionId=reject-once"
            case .none:
                decision = "cancelled"
                responseSummary = "outcome=cancelled"
            }
        }
        turnLog.event("permission_res outcome kind=\(approval.acpKind) optionCount=\(optionCount) decision=\(decision) elapsedMs=\(elapsedMs)", dedupe: false)
        trace?.recordAcpSend(kind: "permission_response", text: responseSummary)
        switch AcpCodec.permissionDecision(response) {
        case .some(true):
            return .allow
        case .some(false):
            return .reject
        case .none:
            return .cancelled
        }
    }
    func publish(
        _ sample: TurnObservation,
        sessionId: String,
        answerMessageID: String,
        thought: inout ThoughtStream,
        answer: inout StreamingDiffEngine,
        now: TimeInterval,
        commitReflow: Bool = false,
        hasEmittedAnswerChunk: inout Bool,
        trace: TurnTrace
    ) -> StreamUpdate {
        // Once the answer has started, a late thought would split the reply and
        // open a second reasoning block below it. Keep streaming the thought
        // snapshot internally only while no answer chunk has gone out yet.
        if !hasEmittedAnswerChunk && answer.emitted.isEmpty {
            for chunk in thought.pushChunks(sample.thoughtText) {
                emit(sessionId: sessionId, kind: "agent_thought_chunk", text: chunk.text, messageId: chunk.messageId)
                trace.thoughtChunks += 1
                trace.thoughtLen = max(trace.thoughtLen, thought.history.count)
                trace.recordAcpSend(kind: "agent_thought_chunk", text: chunk.text, messageId: chunk.messageId)
                turnLog.event(
                    "emit_thought chunkLen=\(chunk.text.count) totalThought=\(thought.history.count) chunkIdx=\(trace.thoughtChunks)",
                    dedupe: false
                )
            }
        }
        let answerEmpty = sample.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let fastCopy = sample.hasCopyResponse
            && !sample.replyFromDB
            && !sample.blocksFinish
            && !sample.stopVisible
            && !answerEmpty
            && sample.approval == nil
            && !sample.waitingForInput
        let environment = ProcessInfo.processInfo.environment
        let dbSettle = RuntimeConfig.dbSettleInterval(environment: environment)
        let dbCompleteSettle = RuntimeConfig.dbCompleteSettleInterval(environment: environment)
        let settle: TimeInterval
        if sample.replyFromDB {
            let protoFinished = sample.dbCompletion == .complete || sample.dbCompletion == .stopped
            let reconciled = answer.emitted == answer.authoritative
            if protoFinished && reconciled && !sample.stopVisible && !sample.waitingForInput && sample.approval == nil {
                settle = dbCompleteSettle
            } else {
                settle = dbSettle
            }
        } else {
            settle = 0.5
        }
        let flushTail = sample.approval != nil || sample.waitingForInput
        let prevEmitted = answer.emitted.count
        let update = answer.push(StreamSample(
            text: sample.markdown,
            stopVisible: sample.stopVisible || answerEmpty || sample.approval != nil,
            byteSize: sample.byteSize,
            now: now,
            hasCopyResponse: fastCopy,
            isStreaming: (sample.stopVisible || sample.dbCompletion == .streaming)
                && sample.approval == nil
                && !sample.waitingForInput,
            flushTail: flushTail
        ), settle: settle, commitReflow: commitReflow)
        logDiffEvents(update: update, sample: sample, prevEmitted: prevEmitted)
        trace.recordDiffDecision(stream: "answer", update: update)
        if update.reflowed {
            trace.reflows += 1
        }
        if !update.delta.isEmpty {
            emit(sessionId: sessionId, kind: "agent_message_chunk", text: update.delta, messageId: answerMessageID)
            hasEmittedAnswerChunk = true
            trace.answerChunks += 1
            trace.recordAcpSend(
                kind: "agent_message_chunk",
                text: update.delta,
                reflowed: update.reflowed,
                messageId: answerMessageID
            )
            turnLog.event(
                "emit_answer chunkLen=\(update.delta.count) totalEmitted=\(update.emitted.count) authLen=\(update.authoritative.count) held=\(update.heldChars) reflow=\(update.reflowed ? 1 : 0) chunkIdx=\(trace.answerChunks)",
                dedupe: false
            )
        }
        return update
    }
    func needsReconcile(_ update: StreamUpdate) -> Bool {
        !update.authoritative.isEmpty && update.emitted != update.authoritative
    }
    func readyToFinish(
        _ sample: TurnObservation,
        update: StreamUpdate,
        gate: inout TurnEndGate,
        now: TimeInterval
    ) -> Bool {
        if needsReconcile(update) { return false }
        let empty = sample.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return gate.ready(
            stopVisible: sample.stopVisible,
            answerEmpty: empty,
            waiting: sample.waitingForInput,
            approving: sample.approval != nil,
            updateFinished: update.finished,
            now: now
        )
    }
    func observationLine(_ sample: TurnObservation, emittedLen: Int? = nil, authLen: Int? = nil, held: Int? = nil) -> String {
        let source = sample.replyFromDB ? "db" : "ax"
        let diagnostic = sample.dbDiagnostic
        let opt = diagnosticValue(diagnostic, key: "opt")
        let rows = diagnosticValue(diagnostic, key: "rows")
        let deliv = diagnosticValue(diagnostic, key: "deliv")
        let goal = diagnosticValue(diagnostic, key: "goal")
        let comp = sample.dbCompletion == .unknown ? diagnosticValue(diagnostic, key: "comp") : sample.dbCompletion.label
        let signal = sample.dbCompletion.label
        let card = sample.approval?.kind ?? "-"
        let emitted = emittedLen ?? 0
        let auth = authLen ?? emitted
        let heldChars = held ?? max(0, auth - emitted)
        let error = sample.error.map { " error=\($0)" } ?? ""
        let db = diagnostic.map { " db=\($0)" } ?? ""
        return "obs opt=\(opt) src=\(source) stop=\(sample.stopVisible ? 1 : 0) comp=\(comp) signal=\(signal) deliv=\(deliv) goal=\(goal) rows=\(rows) answerLen=\(sample.markdown.count) emittedLen=\(emitted) authLen=\(auth) held=\(heldChars) thLen=\(sample.thoughtText.count) wait=\(sample.waitingForInput ? 1 : 0) card=\(card) lw=\(sample.lightweightAX ? 1 : 0)\(db)\(error)"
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

    private func logBaseline(chatUUID: String, sample: TurnObservation) {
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
        turnLog.event(
            "baseline chatUUID=\(chatUUID) dbValid=\(dbValid) dbIdx=\(dbIdx) dbPK=\(dbPK) axCount=\(axCount)",
            dedupe: false
        )
    }

    private func logDiffEvents(update: StreamUpdate, sample: TurnObservation, prevEmitted: Int) {
        if update.holding {
            turnLog.event(
                "diff_event kind=hold shared=\(update.sharedPrefixCount) prevEmitted=\(prevEmitted) curLen=\(sample.markdown.count)",
                dedupe: false
            )
        } else if update.ignoredGlitch {
            turnLog.event(
                "diff_event kind=glitch curLen=\(sample.markdown.count) emittedLen=\(update.emitted.count) authLen=\(update.authoritative.count)",
                dedupe: false
            )
        }
        if update.reflowed {
            turnLog.event(
                "diff_event kind=reflow shared=\(update.sharedPrefixCount) prevEmitted=\(prevEmitted) curLen=\(update.authoritative.count)",
                dedupe: false
            )
        }
        if update.holdbackFlushed > 0 {
            let reason = update.holdbackFlushReason.isEmpty ? "calm" : update.holdbackFlushReason
            turnLog.event(
                "diff_event kind=holdback_flush flushedChars=\(update.holdbackFlushed) reason=\(reason)",
                dedupe: false
            )
        }
    }

    private func logConfirmRead(sample: TurnObservation, update: StreamUpdate) {
        turnLog.event(
            "confirm_read fromDB=\(sample.replyFromDB ? 1 : 0) comp=\(sample.dbCompletion.label) answerLen=\(sample.markdown.count) emittedLen=\(update.emitted.count) authLen=\(update.authoritative.count) reflowed=\(update.reflowed ? 1 : 0)",
            dedupe: false
        )
    }

    private func logEnd(
        trace: TurnTrace,
        stopReason: String,
        because: String,
        sample: TurnObservation?,
        answer: StreamingDiffEngine?
    ) {
        let emittedLen = answer?.emitted.count ?? 0
        let authLen = answer?.authoritative.count ?? 0
        let thoughtLen = max(trace.thoughtLen, sample?.thoughtText.count ?? 0)
        let src = sample.map { $0.replyFromDB ? "db" : "ax" } ?? trace.source
        turnLog.event(
            "end stopReason=\(stopReason) because=\(because) elapsedMs=\(trace.elapsedMs()) polls=\(trace.polls) answerChunks=\(trace.answerChunks) thoughtChunks=\(trace.thoughtChunks) reflows=\(trace.reflows) emittedLen=\(emittedLen) authLen=\(authLen) thoughtLen=\(thoughtLen) src=\(src)",
            dedupe: false
        )
        trace.recordTurnEnd(stopReason: stopReason, because: because, sample: sample)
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
