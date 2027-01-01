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
    /// `ChatInfo2.store` path pinned when this baseline was armed (mid-turn DB switch detection).
    var storePath: String? = nil
    /// Store open generation pinned with the baseline snapshot (P0.6§3).
    var storeGeneration: UInt64? = nil
    var storeDevice: UInt64 = 0
    var storeInode: UInt64 = 0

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
    /// Unique post-baseline user row claimed for this turn (P0-1: rejects competing rows).
    var claimedUserMeta: MessageMeta? = nil
    var claimedUserUUID: String? = nil
}

/// Pure-DB turn observation. Streaming, thoughts, waiting, and completion all
/// come from the decrypted chat-store row.
enum DBTurnCoordinator {
    static let defaultTransientGrace: TimeInterval = 3.0
    static let defaultNoUserRowTimeout: TimeInterval = RuntimeConfig.defaultNoUserRowTimeout
    static let defaultNoAssistantRowTimeout: TimeInterval = 120.0
    static let deliveryFailureError = "Gemini message send/response failed"
    static let unknownOutcomeError = "Gemini turn outcome is unknown or contradictory"
    static let truncatedControlError =
        "DB reply control metadata truncated; cannot verify approval or completion state"
    static let noUserRowTimeoutError =
        "Timed out waiting for new user message in Gemini DB (no-user-row-timeout; chat may be misbound or send failed)"
    static let noAssistantRowTimeoutError =
        "Timed out waiting for first assistant response row in Gemini DB (no-assistant-row-timeout)"

    static func resolvedNoUserRowTimeout(
        override: TimeInterval? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> TimeInterval {
        if let override, override.isFinite, override > 0 { return override }
        return RuntimeConfig.noUserRowTimeout(environment: environment)
    }

    static func resolvedNoAssistantRowTimeout(
        override: TimeInterval? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> TimeInterval {
        _ = environment
        if let override, override.isFinite, override > 0 { return override }
        return defaultNoAssistantRowTimeout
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
            var resolvedApproval = approval
            var blocksFinish = false
            var resolvedStopVisible = snapshot.completionSignal == .streaming
            var observationError: String? = nil

            switch snapshot.resultEvidence {
            case .failed:
                // Content-independent: markdown, images, stopVisible, and wasStopped cannot suppress explicit failure.
                observationError = deliveryFailureError
                resolvedApproval = nil
                blocksFinish = true
                resolvedStopVisible = false
            case .unknown:
                observationError = snapshot.controlPlaneTruncated
                    ? truncatedControlError
                    : unknownOutcomeError
                resolvedApproval = nil
                blocksFinish = true
                resolvedStopVisible = false
            case .retrying:
                // Wait for update on this turn; never authorize or settle as success while retrying.
                observationError = nil
                resolvedApproval = nil
                blocksFinish = true
                resolvedStopVisible = true
            case .none:
                if !snapshot.controlPlaneTruncated,
                   resolvedApproval == nil,
                   let card = snapshot.pendingActionCard {
                    resolvedApproval = ApprovalRequest.fromDBActionCard(
                        card,
                        pk: snapshot.actionCardSourceRowPK ?? snapshot.pk,
                        toolCalls: snapshot.remyToolCalls
                    )
                }
                blocksFinish = resolvedApproval != nil
                if snapshot.controlPlaneTruncated {
                    let userStopped = snapshot.wasStopped || snapshot.completionSignal == .stopped
                    if !userStopped {
                        blocksFinish = true
                        resolvedStopVisible = true
                        resolvedApproval = nil
                    }
                    if snapshot.completenessLabel == "complete" || snapshot.remyTaskComplete {
                        observationError = truncatedControlError
                    }
                }
            }
            return dbObservation(
                snapshot: snapshot,
                origin: .assistant,
                approval: resolvedApproval,
                stopVisible: resolvedStopVisible,
                blocksFinish: blocksFinish,
                error: observationError,
                diagnostic: snapshot.diagnosticSummary,
                controlPlaneTruncated: snapshot.controlPlaneTruncated
            )

        case .noNewRow(let readUserConfirmed):
            state.transientSince = nil
            if state.emittedFromDB || state.assistantRowObserved {
                if let held = state.lastDBSnapshot {
                    return dbObservation(
                        snapshot: held,
                        origin: .heldAfterAssistant,
                        approval: holdPreservingApproval(approval, snapshot: held),
                        stopVisible: true,
                        blocksFinish: true,
                        error: nil,
                        diagnostic: held.diagnosticSummary,
                        controlPlaneTruncated: held.controlPlaneTruncated
                    )
                }
                return pendingObservation(
                    origin: .heldAfterAssistant,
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
            let diagnostic: String
            let surfacedError: String
            if reason == TurnDBDiagnostics.storeIdentityMismatch {
                diagnostic = reason
                surfacedError = "Pinned chat store identity changed; refusing DB reply delivery"
            } else if reason == TurnDBDiagnostics.ambiguousUserRow {
                diagnostic = reason
                surfacedError = "Competing user message detected in Gemini DB; cannot safely attribute reply"
            } else {
                diagnostic = "hard-failure"
                surfacedError = "DB reply read failed: \(reason)"
            }
            return heldOrPending(
                snapshot: state.lastDBSnapshot,
                approval: approval,
                fallbackByteSize: state.lastDBSnapshot?.byteSize ?? baselineByteSize,
                error: surfacedError,
                diagnostic: diagnostic
            )
        }
    }

    private static func holdPreservingApproval(
        _ approval: ApprovalRequest?,
        snapshot: DBReplySnapshot
    ) -> ApprovalRequest? {
        guard snapshot.resultEvidence == .none, !snapshot.controlPlaneTruncated else { return nil }
        if let approval { return approval }
        guard let card = snapshot.pendingActionCard else { return nil }
        return ApprovalRequest.fromDBActionCard(
            card,
            pk: snapshot.actionCardSourceRowPK ?? snapshot.pk,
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
        origin: TurnObservationOrigin = .none,
        approval: ApprovalRequest?,
        stopVisible: Bool? = nil,
        blocksFinish: Bool,
        error: String?,
        diagnostic: String,
        controlPlaneTruncated: Bool = false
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
            origin: origin,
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
            approvalSourceRowPK: snapshot.actionCardSourceRowPK,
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
            unhandledMessageTreeFields: snapshot.unhandledMessageTreeFields,
            controlPlaneTruncated: controlPlaneTruncated,
            resultEvidence: snapshot.resultEvidence,
            missingGeneratedImage: snapshot.missingGeneratedImage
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
        origin: TurnObservationOrigin = .none,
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
            origin: origin,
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
            let heldApproval = error == nil ? holdPreservingApproval(approval, snapshot: snapshot) : nil
            return dbObservation(
                snapshot: snapshot,
                origin: .heldAfterAssistant,
                approval: heldApproval,
                stopVisible: true,
                blocksFinish: true,
                error: error,
                diagnostic: diagnostic,
                controlPlaneTruncated: snapshot.controlPlaneTruncated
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
