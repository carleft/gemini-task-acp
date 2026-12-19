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
        let chatUUID: String
        do {
            beginSubmit()
            defer { endSubmit() }
            chatUUID = try driver.submit(
                existingChatUUID: stored.chatUUID,
                mountDir: scratchFirstTurn ? "" : (firstTurn ? (stored.mountDir ?? "") : ""),
                model: stored.model,
                prompt: prompt
            )
            lock.lock()
            turnChatUUIDs[stored.sessionId] = chatUUID
            lock.unlock()
        } catch {
            return .failure(String(describing: error))
        }
        if control.isCancelled() {
            _ = driver.stopConversation(chatUUID: chatUUID)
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
        turnLog.begin(sessionId: stored.sessionId, chatUUID: chatUUID, prompt: text)

        let turnTag = "t\(stored.turnCount)-\(String(UUID().uuidString.prefix(8)).lowercased())"
        var thought = ThoughtStream(idPrefix: "thought-\(turnTag)")
        let answerMessageID = "msg-\(turnTag)"
        var answer = StreamingDiffEngine(tailHoldback: answerTailHoldback)
        var gate = TurnEndGate()
        var permissions = PermissionGate()
        var lastLog = Date.distantPast
        let environment = ProcessInfo.processInfo.environment
        let turnTimeout = RuntimeConfig.turnTimeout(environment: environment)
        let errorGrace = RuntimeConfig.errorGrace(environment: environment)
        let deadline = turnTimeout.map { Date().addingTimeInterval($0) }
        var errorSince: Date?
        while deadline.map({ Date() < $0 }) ?? true {
            if control.isCancelled() {
                _ = driver.stopConversation(chatUUID: chatUUID)
                turnLog.event("stopReason=cancelled because=client")
                return .stop("cancelled")
            }
            let sample = driver.observation(chatUUID: chatUUID)
            let now = Date().timeIntervalSince1970
            if Date().timeIntervalSince(lastLog) > 2 {
                lastLog = Date()
                StderrLog.write("observe thought=\(sample.thoughtText.count) answer=\(sample.markdown.count) copy=\(sample.hasCopyResponse) stop=\(sample.stopVisible) bytes=\(sample.byteSize) tool=\(sample.approval?.target ?? "-") error=\(sample.error ?? "-")")
            }
            if let error = sample.error {
                turnLog.event(observationLine(sample, emittedLen: answer.emitted.count, authLen: answer.authoritative.count))
                let since = errorSince ?? Date()
                if errorSince == nil { errorSince = since }
                if Date().timeIntervalSince(since) >= errorGrace {
                    _ = driver.stopConversation(chatUUID: chatUUID)
                    turnLog.event("stopReason=failure because=error error=\(error)")
                    return .failure(error)
                }
                driver.waitForNextPoll(timeout: driver.pollInterval)
                continue
            }
            errorSince = nil
            if let approval = sample.approval {
                let approvalUpdate = publish(sample, sessionId: stored.sessionId, answerMessageID: answerMessageID, thought: &thought, answer: &answer, now: now)
                turnLog.event(observationLine(sample, emittedLen: approvalUpdate.emitted.count, authLen: approvalUpdate.authoritative.count))
                turnLog.event("approval kind=\(approval.kind) title=\(approval.title)")
                if permissions.claim(approval) {
                    beginApproval()
                    defer { endApproval() }
                    switch requestPermission(sessionId: stored.sessionId, approval: approval) {
                    case .allow:
                        let clicked = driver.resolveToolCard(allow: true)
                        turnLog.event("click decision=allow result=\(clicked)")
                    case .reject:
                        let clicked = driver.resolveToolCard(allow: false)
                        turnLog.event("click decision=reject result=\(clicked)")
                    case .cancelled:
                        _ = driver.stopConversation(chatUUID: chatUUID)
                        turnLog.event("stopReason=cancelled because=permission")
                        return .stop("cancelled")
                    }
                    permissions.resolved(now: Date().timeIntervalSince1970, byteSize: sample.byteSize, answer: sample.markdown)
                }
                driver.waitForNextPoll(timeout: driver.pollInterval)
                continue
            }
            permissions.cardHidden()
            let update = publish(sample, sessionId: stored.sessionId, answerMessageID: answerMessageID, thought: &thought, answer: &answer, now: now)
            turnLog.event(observationLine(sample, emittedLen: update.emitted.count, authLen: update.authoritative.count))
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
                    commitReflow: true
                )
                turnLog.event(observationLine(finalSample, emittedLen: finalUpdate.emitted.count, authLen: finalUpdate.authoritative.count))
                if needsReconcile(finalUpdate) {
                    finalUpdate = publish(
                        finalSample,
                        sessionId: stored.sessionId,
                        answerMessageID: answerMessageID,
                        thought: &thought,
                        answer: &answer,
                        now: Date().timeIntervalSince1970,
                        commitReflow: true
                    )
                    turnLog.event(observationLine(finalSample, emittedLen: finalUpdate.emitted.count, authLen: finalUpdate.authoritative.count))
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
                        return .stop("cancelled")
                    }
                    return ended(&stored, prompt: text, because: "reflow", sample: finalSample, answer: answer)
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
                return ended(&stored, prompt: text, because: because, sample: finalSample, answer: answer)
            }
            driver.waitForNextPoll(timeout: pollTimeout(for: sample))
        }
        _ = driver.stopConversation(chatUUID: chatUUID)
        turnLog.event("stopReason=failure because=timeout")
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
        answer: StreamingDiffEngine
    ) -> TurnOutcome {
        stored.updatedAt = Date().timeIntervalSince1970
        sessions.upsert(stored)
        turnLog.event("stopReason=end_turn because=\(because) \(observationLine(sample, emittedLen: answer.emitted.count, authLen: answer.authoritative.count))")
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
    func requestPermission(sessionId: String, approval: ApprovalRequest) -> PermissionChoice {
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
        turnLog.event("session/request_permission kind=\(approval.acpKind) title=\(approval.title)")
        let response = transport.sendReverseRequest(
            method: "session/request_permission",
            params: params,
            timeout: 600
        )
        turnLog.event("outcome \(TurnLog.json(response))")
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
        commitReflow: Bool = false
    ) -> StreamUpdate {
        for chunk in thought.pushChunks(sample.thoughtText) {
            emit(sessionId: sessionId, kind: "agent_thought_chunk", text: chunk.text, messageId: chunk.messageId)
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
        if update.reflowed {
            turnLog.event("answer_reflow chars=\(update.authoritative.count) emittedLen=\(update.emitted.count)")
        } else if needsReconcile(update) {
            turnLog.event("answer_pending emittedLen=\(update.emitted.count) authLen=\(update.authoritative.count)")
        }
        if !update.delta.isEmpty {
            emit(sessionId: sessionId, kind: "agent_message_chunk", text: update.delta, messageId: answerMessageID)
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
    func observationLine(_ sample: TurnObservation, emittedLen: Int? = nil, authLen: Int? = nil) -> String {
        let tool = sample.approval.map { "\($0.kind):\($0.title)" } ?? "-"
        let error = sample.error.map { " error=\($0)" } ?? ""
        let source = sample.replyFromDB ? "db" : "ax"
        let diagnostic = sample.dbDiagnostic.map { " db=\($0)" } ?? ""
        var stream = ""
        if let emittedLen {
            stream += " emittedLen=\(emittedLen)"
            if let authLen, authLen != emittedLen {
                stream += " authLen=\(authLen)"
            }
        }
        return "thoughtLen=\(sample.thoughtText.count) answerLen=\(sample.markdown.count)\(stream) hasStop=\(sample.stopVisible) hasCopy=\(sample.hasCopyResponse) byteSize=\(sample.byteSize) waiting=\(sample.waitingForInput) stale=\(sample.blocksFinish) src=\(source) card=\(tool)\(diagnostic)\(error)"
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
}
