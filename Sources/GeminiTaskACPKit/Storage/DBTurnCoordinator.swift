import Foundation

/// What was already in `ChatInfo2.store` before this prompt was sent.
struct TurnBaseline: Equatable {
    /// Latest assistant `ZBYTESIZE` already in the store before this prompt.
    var assistantByteSize: Int
    /// Latest assistant `ZMESSAGEINDEX` already in the store before this prompt.
    var dbAssistantIndex: Int? = nil
    /// Latest assistant `Z_PK` already in the store before this prompt.
    var dbAssistantPK: Int64? = nil
    /// Latest user (`ZISUSERTURN=1`) `ZMESSAGEINDEX` already in the store before this prompt.
    var dbUserIndex: Int? = nil
    /// Latest user (`ZISUSERTURN=1`) `Z_PK` already in the store before this prompt.
    var dbUserPK: Int64? = nil
    /// When true, `readLatestReply` waits for a new user row after `(dbUserIndex, dbUserPK)`
    /// and binds assistant rows to that turn, ignoring historical server backfills.
    var requireNewUserRow: Bool = false
    /// Unix epoch seconds right before prompt submission, used to reject stale backfills (`f13.f1`).
    var turnStartedAt: TimeInterval? = nil
    /// When false, DB follow-up must not query with a nil / unknown cursor.
    var dbBaselineValid: Bool = true

    static let empty = TurnBaseline(
        assistantByteSize: 0
    )
}

struct TurnReplyState: Equatable {
    var emittedFromDB = false
    /// True once any assistant row for this turn has been decrypted, even if it
    /// only carries tool calls, activity, thoughts, or action cards.
    var assistantRowObserved = false
    var lastDBSnapshot: DBReplySnapshot?
    var lastTransientLogAt: TimeInterval = 0
    var transientSince: TimeInterval?
    /// Stage-1 clock: first pending observation, or the turn start if provided.
    var noNewRowWaitStartedAt: TimeInterval?
    /// True once this turn's user row has been observed in the bound chat.
    var userRowConfirmed = false
    /// Stage-2 clock: when the user row was first confirmed.
    var userRowConfirmedAt: TimeInterval?
}

/// Pure-DB turn observation. Streaming, thoughts, waiting, and completion all
/// come from the decrypted chat-store row.
enum DBTurnCoordinator {
    static let defaultTransientGrace: TimeInterval = 3.0
    static let defaultNoUserRowTimeout: TimeInterval = 18.0
    static let defaultNoAssistantRowTimeout: TimeInterval = 120.0
    static let deliveryFailureError = "Gemini message send/response failed"
    static let noUserRowTimeoutError =
        "Timed out waiting for new user message in Gemini DB (no-user-row-timeout; chat may be misbound or send failed)"
    static let noAssistantRowTimeoutError =
        "Timed out waiting for first assistant response row in Gemini DB (no-assistant-row-timeout)"

    static func resolvedNoUserRowTimeout(
        override: TimeInterval? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> TimeInterval {
        if let override, override > 0 { return override }
        return envTimeout("GEMINI_TASK_ACP_NO_USER_ROW_TIMEOUT", environment: environment)
            ?? defaultNoUserRowTimeout
    }

    static func resolvedNoAssistantRowTimeout(
        override: TimeInterval? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> TimeInterval {
        if let override, override > 0 { return override }
        return envTimeout("GEMINI_TASK_ACP_NO_ASSISTANT_ROW_TIMEOUT", environment: environment)
            ?? defaultNoAssistantRowTimeout
    }

    private static func envTimeout(_ key: String, environment: [String: String]) -> TimeInterval? {
        guard let raw = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
              let seconds = TimeInterval(raw),
              seconds > 0 else { return nil }
        return seconds
    }

    static func observation(
        state: inout TurnReplyState,
        result: DBReplyReadResult,
        approval: ApprovalRequest? = nil,
        baselineByteSize: Int = 0,
        now: TimeInterval = CFAbsoluteTimeGetCurrent(),
        transientGrace: TimeInterval = defaultTransientGrace,
        userRowConfirmed: Bool = false,
        turnStartedAt: TimeInterval? = nil,
        noUserRowTimeout: TimeInterval? = nil,
        noAssistantRowTimeout: TimeInterval? = nil,
        log: (String) -> Void = { StderrLog.write($0) }
    ) -> TurnObservation {
        switch result {
        case .decrypted(let snapshot):
            state.transientSince = nil
            state.assistantRowObserved = true
            state.userRowConfirmed = true
            if state.userRowConfirmedAt == nil {
                state.userRowConfirmedAt = now
            }
            let markdownEmpty = snapshot.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if !markdownEmpty || !snapshot.generatedImages.isEmpty {
                state.emittedFromDB = true
            }
            state.lastDBSnapshot = snapshot
            let stopVisible = snapshot.completionSignal == .streaming
            let surfacedError: String?
            if snapshot.hasDeliveryFailure && snapshot.deliveryFailureRetryable {
                surfacedError = nil
            } else if ((snapshot.hasDeliveryFailure && !snapshot.deliveryFailureRetryable) || snapshot.hasNonUserAbort)
                && markdownEmpty
                && snapshot.generatedImages.isEmpty
                && !stopVisible {
                surfacedError = deliveryFailureError
            } else {
                surfacedError = nil
            }
            var resolvedApproval = approval
            if resolvedApproval == nil, let card = snapshot.pendingActionCard {
                resolvedApproval = ApprovalRequest.fromDBActionCard(
                    card,
                    pk: snapshot.pk,
                    toolCalls: snapshot.remyToolCalls
                )
            }
            return dbObservation(
                snapshot: snapshot,
                approval: resolvedApproval,
                blocksFinish: resolvedApproval != nil,
                error: surfacedError,
                diagnostic: snapshot.diagnosticSummary
            )

        case .noNewRow(let readUserConfirmed):
            state.transientSince = nil
            if state.emittedFromDB || state.assistantRowObserved {
                if let held = state.lastDBSnapshot {
                    return dbObservation(
                        snapshot: held,
                        approval: holdPreservingApproval(approval, snapshot: held),
                        stopVisible: true,
                        blocksFinish: true,
                        error: nil,
                        diagnostic: held.diagnosticSummary
                    )
                }
                return pendingObservation(
                    approval: approval,
                    byteSize: baselineByteSize,
                    diagnostic: "awaiting-assistant-row"
                )
            }
            if readUserConfirmed || userRowConfirmed {
                state.userRowConfirmed = true
                if state.userRowConfirmedAt == nil {
                    state.userRowConfirmedAt = now
                }
            }
            if state.noNewRowWaitStartedAt == nil {
                state.noNewRowWaitStartedAt = now
            }
            let userTimeout = resolvedNoUserRowTimeout(override: noUserRowTimeout)
            let assistantTimeout = resolvedNoAssistantRowTimeout(override: noAssistantRowTimeout)
            if state.userRowConfirmed {
                let confirmedAt = state.userRowConfirmedAt ?? now
                if now - confirmedAt >= assistantTimeout {
                    return timeoutObservation(
                        approval: approval,
                        byteSize: baselineByteSize,
                        error: noAssistantRowTimeoutError,
                        diagnostic: "no-assistant-row-timeout"
                    )
                }
                return pendingObservation(
                    approval: approval,
                    byteSize: baselineByteSize,
                    diagnostic: "awaiting-assistant-row"
                )
            }
            let startedAt = state.noNewRowWaitStartedAt ?? now
            if now - startedAt >= userTimeout {
                return timeoutObservation(
                    approval: approval,
                    byteSize: baselineByteSize,
                    error: noUserRowTimeoutError,
                    diagnostic: "no-user-row-timeout"
                )
            }
            return pendingObservation(
                approval: approval,
                byteSize: baselineByteSize,
                diagnostic: "no-user-row"
            )

        case .transientError(let reason):
            if state.transientSince == nil {
                state.transientSince = now
            }
            if let since = state.transientSince, now - since >= transientGrace {
                return heldOrPending(
                    snapshot: state.lastDBSnapshot,
                    approval: approval,
                    fallbackByteSize: baselineByteSize,
                    error: "DB reply temporarily unavailable: \(reason)",
                    diagnostic: "transient-timeout"
                )
            }
            if now - state.lastTransientLogAt >= 2 {
                state.lastTransientLogAt = now
                log("db reply transient error")
            }
            return heldOrPending(
                snapshot: state.lastDBSnapshot,
                approval: approval,
                fallbackByteSize: baselineByteSize,
                error: nil,
                diagnostic: "transient-error"
            )

        case .hardFailure(let reason):
            return heldOrPending(
                snapshot: state.lastDBSnapshot,
                approval: approval,
                fallbackByteSize: state.lastDBSnapshot?.byteSize ?? baselineByteSize,
                error: "DB reply read failed: \(reason)",
                diagnostic: "hard-failure"
            )
        }
    }

    private static func holdPreservingApproval(
        _ approval: ApprovalRequest?,
        snapshot: DBReplySnapshot
    ) -> ApprovalRequest? {
        if let approval { return approval }
        guard let card = snapshot.pendingActionCard else { return nil }
        return ApprovalRequest.fromDBActionCard(
            card,
            pk: snapshot.pk,
            toolCalls: snapshot.remyToolCalls
        )
    }

    private static func thoughtLines(_ text: String) -> [String] {
        text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private static func dbObservation(
        snapshot: DBReplySnapshot,
        approval: ApprovalRequest?,
        stopVisible: Bool? = nil,
        blocksFinish: Bool,
        error: String?,
        diagnostic: String
    ) -> TurnObservation {
        let streaming = stopVisible ?? (snapshot.completionSignal == .streaming)
        return TurnObservation(
            thoughtText: snapshot.thoughtText,
            markdown: snapshot.markdown,
            stopVisible: streaming,
            byteSize: snapshot.byteSize,
            approval: approval,
            waitingForInput: snapshot.waitingForUser,
            blocksFinish: blocksFinish,
            error: error,
            replyFromDB: true,
            dbDiagnostic: diagnostic,
            dbCompletion: snapshot.completionSignal,
            thoughts: thoughtLines(snapshot.thoughtText),
            deliveryStatus: snapshot.deliveryStatusCode,
            wasStopped: snapshot.wasStopped,
            abortReason: snapshot.abortReasonLabel == "unspecified" ? nil : snapshot.abortReasonLabel,
            activityBlockCount: snapshot.activityBlockCount,
            operationCount: snapshot.thoughtField19Count,
            hasToolConsentBlock: snapshot.hasToolConsentBlock,
            hasTaskArtifacts: snapshot.hasTaskArtifacts,
            rowCount: snapshot.rowCount,
            latestRowPK: snapshot.pk,
            unknownVarints: ChatMessageDecryptor.unknownVarintsSummary(snapshot.topLevelVarints),
            thoughtField21Count: snapshot.thoughtField21Count,
            remyStatusLines: snapshot.remyStatusLines,
            remyToolCalls: snapshot.remyToolCalls,
            generatedImages: snapshot.generatedImages,
            goalStatus: snapshot.goalStatus,
            hasElicitationsBlock: snapshot.hasElicitationsBlock,
            browserWaitingForUser: snapshot.browserWaitingForUser,
            remyTaskComplete: snapshot.remyTaskComplete,
            actionCards: snapshot.actionCards,
            pendingActionCard: snapshot.pendingActionCard,
            followUpSuggestions: snapshot.followUpSuggestions,
            documentArtifacts: snapshot.documentArtifacts,
            webSources: snapshot.webSources,
            unhandledMessageTreeFields: snapshot.unhandledMessageTreeFields
        )
    }

    private static func timeoutObservation(
        approval: ApprovalRequest?,
        byteSize: Int,
        error: String,
        diagnostic: String
    ) -> TurnObservation {
        TurnObservation(
            thoughtText: "",
            markdown: "",
            stopVisible: false,
            byteSize: byteSize,
            approval: approval,
            waitingForInput: false,
            blocksFinish: false,
            error: error,
            replyFromDB: true,
            dbDiagnostic: diagnostic,
            dbCompletion: .streaming
        )
    }

    private static func pendingObservation(
        approval: ApprovalRequest?,
        byteSize: Int,
        diagnostic: String
    ) -> TurnObservation {
        TurnObservation(
            thoughtText: "",
            markdown: "",
            stopVisible: true,
            byteSize: byteSize,
            approval: approval,
            waitingForInput: false,
            blocksFinish: true,
            error: nil,
            replyFromDB: true,
            dbDiagnostic: diagnostic,
            dbCompletion: .streaming
        )
    }

    private static func heldOrPending(
        snapshot: DBReplySnapshot?,
        approval: ApprovalRequest?,
        fallbackByteSize: Int,
        error: String?,
        diagnostic: String
    ) -> TurnObservation {
        if let snapshot {
            return dbObservation(
                snapshot: snapshot,
                approval: holdPreservingApproval(approval, snapshot: snapshot),
                stopVisible: true,
                blocksFinish: true,
                error: error,
                diagnostic: diagnostic
            )
        }
        var pending = pendingObservation(
            approval: approval,
            byteSize: fallbackByteSize,
            diagnostic: diagnostic
        )
        pending.error = error
        return pending
    }
}
