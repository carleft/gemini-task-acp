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
        var stored = record
        let firstTurn = stored.chatUUID.isEmpty
        let selected = adapter ?? host.currentAdapter()
        let scratchFirstTurn = firstTurn && selected.isFolderlessSession(
            cwd: stored.cwd,
            environment: environment,
            home: NSHomeDirectory()
        )
        let preparedText = selected.preparePrompt(text)
        let prompt = firstTurn && !scratchFirstTurn ? "[Working Directory: \(stored.cwd)]\n\n\(preparedText)" : preparedText
        let turnId = String(UUID().uuidString.prefix(8)).lowercased()
        let replySource = "db"
        let trace = TurnTrace()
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
        recorder.logPromptIngress(
            turnId: turnId,
            attachments: attachments,
            unhandledPromptBlocks: unhandledPromptBlocks,
            trace: nil
        )
        let chatUUID: String
        let sendStarted = Date()
        do {
            chatUUID = try driver.submit(
                existingChatUUID: stored.chatUUID,
                mountDir: scratchFirstTurn ? "" : (firstTurn ? (stored.mountDir ?? "") : ""),
                model: stored.model,
                prompt: prompt,
                attachments: attachments
            )
            let sendMs = max(0, Int((Date().timeIntervalSince(sendStarted) * 1000).rounded()))
            turnLog.layer("acp", turnId: turnId, obsSeq: 0, event: "send_prompt", fields: "elapsedMs=\(sendMs) ok=1")
            host.recordTurnChatUUID(sessionId: stored.sessionId, chatUUID: chatUUID)
        } catch {
            let sendMs = max(0, Int((Date().timeIntervalSince(sendStarted) * 1000).rounded()))
            let isMaybeSent = (error as? DriverError)?.maybeSent == true
            let maybeSent = isMaybeSent ? 1 : 0
            let errorData: [String: Any]? = isMaybeSent
                ? ["code": "MAYBE_SENT", "maybeSent": true]
                : nil
            turnLog.layer("acp", turnId: turnId, obsSeq: 0, event: "send_prompt", fields: "elapsedMs=\(sendMs) ok=0 err=1 maybeSent=\(maybeSent)")
            trace.begin(
                sessionId: stored.sessionId,
                chatUUID: stored.chatUUID,
                prompt: text,
                turnId: turnId,
                startedAt: turnStart,
                clientAdapter: selected.id
            )
            recorder.logPromptIngress(
                turnId: turnId,
                attachments: attachments,
                unhandledPromptBlocks: unhandledPromptBlocks,
                trace: trace,
                writeTurnLog: false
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
            return .finished(.failure(String(describing: error), data: errorData))
        }
        trace.begin(
            sessionId: stored.sessionId,
            chatUUID: chatUUID,
            prompt: text,
            turnId: turnId,
            startedAt: turnStart,
            clientAdapter: selected.id
        )
        recorder.logPromptIngress(
            turnId: turnId,
            attachments: attachments,
            unhandledPromptBlocks: unhandledPromptBlocks,
            trace: trace,
            writeTurnLog: false
        )
        if control.isCancelled() {
            let persistedChatUUID = chatUUID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !persistedChatUUID.isEmpty {
                let now = Date().timeIntervalSince1970
                sessions.mutate(stored.sessionId) { record in
                    record.chatUUID = persistedChatUUID
                    record.updatedAt = now
                    record.closedAt = nil
                }
            }
            _ = driver.stopConversation(chatUUID: chatUUID)
            turnLog.layer("engine", turnId: turnId, obsSeq: 0, event: "cancel", fields: "because=client")
            trace.recordEngineEvent(event: "cancel", obsSeq: 0, reason: "client")
            recorder.logEnd(
                trace: trace, turnId: turnId, obsSeq: 0, stopReason: "cancelled", because: "client",
                sample: nil, engine: nil, polls: 0, counters: TurnDispatchCounters()
            )
            return .finished(.stop("cancelled"))
        }
        let now = Date().timeIntervalSince1970
        stored.chatUUID = chatUUID
        stored.turnCount += 1
        stored.updatedAt = now
        stored.closedAt = nil
        if stored.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            stored.title = selected.extractPromptSummary(text, limit: 24)
        }
        sessions.upsert(stored)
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
}
