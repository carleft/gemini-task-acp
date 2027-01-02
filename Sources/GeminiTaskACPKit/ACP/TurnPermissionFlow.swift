import Foundation

enum TurnPermissionStepResult {
    case continueLoop(skipDriverPollWait: Bool)
    case finish(TurnExecutor.TurnOutcome)
}

private enum PermissionClickStep {
    case continueLoop(skipDriverPollWait: Bool)
    case finish(TurnExecutor.TurnOutcome)
}

/// Coordinates ACP permission reverse-requests and Gemini.app tool-card click retries during a turn.
struct TurnPermissionFlow {
    private let driver: AgentDriver
    private let transport: AcpTransport
    private let turnLog: TurnLog
    private let recorder: TurnTraceRecorder
    private let probePostClick: ((String, ApprovalRequest) -> PostClickAXProbe?)?
    private let probePostClickReadOnly: ((String, ApprovalRequest) -> PostClickAXProbe?)?
    private let screenLockedCheck: () -> Bool
    private let screenLockWaitCap: TimeInterval
    private let screenLockPollInterval: TimeInterval
    private let screenLockRevalidationTimeout: TimeInterval

    private static let permissionScreenLockFailureMessage =
        "macOS screen stayed locked while applying the permission decision; unlock your Mac and retry or handle it in Gemini.app"
    private static let permissionRevalidationTimeoutMessage =
        "permission request could not be revalidated from Gemini DB after screen unlock; please handle it manually in Gemini.app"
    private static let permissionContextChangedMessage =
        "permission request changed while screen was locked; please handle it manually in Gemini.app"
    private static let permissionContextChangedBeforeRetryMessage =
        "permission request changed before retrying the decision; please handle it manually in Gemini.app"

    static func isNonRetryableReason(_ reason: String) -> Bool {
        reason == "host-level-deny-blind-id-blocked"
            || reason == "host-level-allow-blocked"
            || reason == "permission-context-changed"
            || reason == "expanded-scope-allow-blocked"
            || reason.hasPrefix("ambiguous-card-match")
    }

    init(
        driver: AgentDriver,
        transport: AcpTransport,
        turnLog: TurnLog,
        recorder: TurnTraceRecorder,
        probePostClick: ((String, ApprovalRequest) -> PostClickAXProbe?)? = nil,
        probePostClickReadOnly: ((String, ApprovalRequest) -> PostClickAXProbe?)? = nil,
        screenLockedCheck: @escaping () -> Bool = isScreenLocked,
        screenLockWaitCap: TimeInterval = 180.0,
        screenLockPollInterval: TimeInterval = 2.0,
        screenLockRevalidationTimeout: TimeInterval = 15.0
    ) {
        self.driver = driver
        self.transport = transport
        self.turnLog = turnLog
        self.recorder = recorder
        self.probePostClick = probePostClick
        self.probePostClickReadOnly = probePostClickReadOnly
        self.screenLockedCheck = screenLockedCheck
        self.screenLockWaitCap = screenLockWaitCap
        self.screenLockPollInterval = screenLockPollInterval
        self.screenLockRevalidationTimeout = screenLockRevalidationTimeout
    }

    func requestPermission(
        sessionId: String,
        approval: ApprovalRequest,
        turnId: String,
        obsSeq: Int,
        trace: TurnTrace? = nil,
        control: TurnControl? = nil,
        turnDeadline: Date? = nil,
        onPermissionReverseWait: (() -> Void)? = nil
    ) -> TurnExecutor.PermissionChoice {
        let callID = "call-" + String(UUID().uuidString.prefix(8)).lowercased()
        var rawInput = approval.rawInput
        let body = approval.body.trimmingCharacters(in: .whitespacesAndNewlines)
        if !body.isEmpty,
           body != approval.title.trimmingCharacters(in: .whitespacesAndNewlines),
           body != approval.target.trimmingCharacters(in: .whitespacesAndNewlines) {
            rawInput["description"] = body
        }
        if let warning = approval.warningText?.trimmingCharacters(in: .whitespacesAndNewlines), !warning.isEmpty {
            rawInput["warning"] = warning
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
            "options": PermissionOfferedOption.acpPayload(),
        ]
        let optionCount = (params["options"] as? [Any])?.count ?? 0
        turnLog.layer(
            "acp",
            turnId: turnId,
            obsSeq: obsSeq,
            event: "permission_req",
            fields: "method=session/request_permission kind=\(approval.acpKind) optionCount=\(optionCount)"
        )
        let baseTimeout: TimeInterval = 600
        let effectiveTimeout: TimeInterval
        if let turnDeadline {
            effectiveTimeout = min(baseTimeout, max(0, turnDeadline.timeIntervalSinceNow))
        } else {
            effectiveTimeout = baseTimeout
        }
        let started = Date()
        onPermissionReverseWait?()
        let response = transport.sendReverseRequest(
            method: "session/request_permission",
            params: params,
            timeout: effectiveTimeout,
            control: control,
            onWritten: {
                self.turnLog.layer(
                    "acp",
                    turnId: turnId,
                    obsSeq: obsSeq,
                    event: "acp_send",
                    fields: "kind=permission_request messageId=- textLen=0 cumulativeLen=0 reflowed=0 source=-"
                )
                trace?.recordAcpSend(kind: "permission_request", text: "[\(approval.acpKind)]", obsSeq: obsSeq)
            }
        )
        if transport.outputClosed {
            return .cancelled(.transportClosed)
        }
        if control?.isCancelled() == true {
            return .cancelled(.userCancelled)
        }
        if turnDeadline.map({ Date() >= $0 }) == true {
            return .cancelled(.deadline)
        }
        let elapsedMs = max(0, Int((Date().timeIntervalSince(started) * 1000).rounded()))
        let decision: String
        let outcome: String
        let choice: TurnExecutor.PermissionChoice
        if response == nil {
            decision = "cancelled"
            outcome = "no_response_or_failed"
            if transport.outputClosed {
                choice = .cancelled(.transportClosed)
            } else if control?.isCancelled() == true {
                choice = .cancelled(.userCancelled)
            } else {
                choice = .cancelled(.deadline)
            }
        } else if response?["error"] != nil {
            decision = "cancelled"
            outcome = "error_reply"
            choice = .cancelled(.invalidResponse)
        } else if Self.explicitPermissionUserCancel(response) {
            decision = "cancelled"
            outcome = "cancelled"
            choice = .cancelled(.userCancelled)
        } else {
            let decoded = AcpCodec.permissionDecisionDetailed(
                response,
                offeredOptions: PermissionOfferedOption.standardRequest
            )
            switch decoded.choice {
            case .some(true):
                decision = "allow"
                outcome = "selected"
                choice = .allow
            case .some(false):
                decision = "reject"
                outcome = "selected"
                choice = .reject
            case .none:
                decision = "cancelled"
                outcome = "invalid_response"
                choice = .cancelled(.invalidResponse)
            }
        }
        turnLog.layer(
            "acp",
            turnId: turnId,
            obsSeq: obsSeq,
            event: "permission_res",
            fields: "outcome=\(outcome) decision=\(decision) kind=\(approval.acpKind) optionCount=\(optionCount) elapsedMs=\(elapsedMs)"
        )
        return choice
    }

    func handleApprovalPoll(
        approval: ApprovalRequest,
        sample: TurnObservation,
        sessionId: String,
        chatUUID: String,
        turnId: String,
        obsSeq: Int,
        turnDeadline: Date?,
        trace: TurnTrace,
        control: TurnControl,
        permissions: inout PermissionGate,
        approvalClick: inout ApprovalClickCoordinator,
        convergenceTimeout: TimeInterval = RuntimeConfig.defaultPermissionConvergenceTimeout,
        allowConvergenceTimeout: TimeInterval = RuntimeConfig.defaultAllowPermissionConvergenceTimeout,
        fastSettleCalmPeriod: TimeInterval = PostClickConvergence.defaultFastSettleCalmPeriod,
        locale: AppLocale = L10n.current,
        finishClientCancel: () -> TurnExecutor.TurnOutcome,
        finishPermissionCancel: () -> TurnExecutor.TurnOutcome,
        onClickFailureReason: ((String?) -> Void)? = nil,
        failPermissionClick: (String) -> TurnExecutor.TurnOutcome,
        finishResultEvidence: ((TurnObservation) -> TurnExecutor.TurnOutcome)? = nil,
        finishDeliveryClosed: (() -> TurnExecutor.TurnOutcome)? = nil,
        finishConvergenceTimeout: (PostClickConvergence) -> TurnExecutor.TurnOutcome = { _ in .stop("end_turn") },
        onPermissionReverseWait: (() -> Void)? = nil
    ) -> TurnPermissionStepResult {
        let pollNow = Date().timeIntervalSince1970
        var skipDriverPollWait = false
        let approvalRowPK = sample.approvalSourceRowPK ?? sample.latestRowPK
        if approvalClick.convergence?.matches(approval) != true,
           approvalClick.resumeAttemptedConvergenceIfFlicker(
            approval: approval,
            rowPK: approvalRowPK,
            now: pollNow,
            sample: sample,
            locale: locale
           ) {
            _ = permissions.claim(approval)
            turnLog.layer(
                "acp",
                turnId: turnId,
                obsSeq: obsSeq,
                event: "permission_flicker_reattached",
                fields: "kind=\(approval.acpKind) rowPK=\(approvalRowPK.map(String.init) ?? "-")"
            )
        }
        if permissions.claim(approval) {
            approvalClick.noteCardHidden()
            if approval.isHostLevelConsent {
                // Host-level consent (DB actionField 4/8/10): skip session/request_permission
                // so full-access clients never log a misleading allow-once, and deny inline directly.
                let actionFieldToken = approval.allowActionField.map(String.init) ?? "none"
                turnLog.layer(
                    "acp",
                    turnId: turnId,
                    obsSeq: obsSeq,
                    event: "permission_skip",
                    fields: "decision=deny-host-consent actionField=\(actionFieldToken) semantics=\(approval.actionSemantics.rawValue)"
                )
                trace.recordEngineEvent(
                    event: "permission_skip",
                    obsSeq: obsSeq,
                    reason: "deny-host-consent:\(approval.actionSemantics.rawValue)"
                )
                switch applyPermissionClick(
                    allow: false,
                    decisionOverride: "deny-host-consent",
                    approval: approval,
                    sample: sample,
                    chatUUID: chatUUID,
                    turnId: turnId,
                    obsSeq: obsSeq,
                    turnDeadline: turnDeadline,
                    control: control,
                    permissions: &permissions,
                    approvalClick: &approvalClick,
                    locale: locale,
                    finishClientCancel: finishClientCancel,
                    finishResultEvidence: finishResultEvidence,
                    finishDeliveryClosed: finishDeliveryClosed,
                    onClickFailureReason: onClickFailureReason,
                    failPermissionClick: failPermissionClick
                ) {
                case .finish(let outcome):
                    return .finish(outcome)
                case .continueLoop(let skip):
                    return .continueLoop(skipDriverPollWait: skip)
                }
            }
            switch requestPermission(
                sessionId: sessionId,
                approval: approval,
                turnId: turnId,
                obsSeq: obsSeq,
                trace: trace,
                control: control,
                turnDeadline: turnDeadline,
                onPermissionReverseWait: onPermissionReverseWait
            ) {
            case .allow:
                switch applyPermissionClick(
                    allow: true,
                    decisionOverride: nil,
                    approval: approval,
                    sample: sample,
                    chatUUID: chatUUID,
                    turnId: turnId,
                    obsSeq: obsSeq,
                    turnDeadline: turnDeadline,
                    control: control,
                    permissions: &permissions,
                    approvalClick: &approvalClick,
                    locale: locale,
                    finishClientCancel: finishClientCancel,
                    finishResultEvidence: finishResultEvidence,
                    finishDeliveryClosed: finishDeliveryClosed,
                    onClickFailureReason: onClickFailureReason,
                    failPermissionClick: failPermissionClick
                ) {
                case .finish(let outcome):
                    return .finish(outcome)
                case .continueLoop(let skip):
                    skipDriverPollWait = skip
                }
            case .reject:
                switch applyPermissionClick(
                    allow: false,
                    decisionOverride: nil,
                    approval: approval,
                    sample: sample,
                    chatUUID: chatUUID,
                    turnId: turnId,
                    obsSeq: obsSeq,
                    turnDeadline: turnDeadline,
                    control: control,
                    permissions: &permissions,
                    approvalClick: &approvalClick,
                    locale: locale,
                    finishClientCancel: finishClientCancel,
                    finishResultEvidence: finishResultEvidence,
                    finishDeliveryClosed: finishDeliveryClosed,
                    onClickFailureReason: onClickFailureReason,
                    failPermissionClick: failPermissionClick
                ) {
                case .finish(let outcome):
                    return .finish(outcome)
                case .continueLoop(let skip):
                    skipDriverPollWait = skip
                }
            case .cancelled(let cause):
                approvalClick.clearRetry()
                approvalClick.clearConvergence()
                switch cause {
                case .transportClosed:
                    if let finishDeliveryClosed {
                        return .finish(finishDeliveryClosed())
                    }
                    return .finish(finishClientCancel())
                case .userCancelled:
                    return .finish(finishClientCancel())
                case .deadline:
                    if control.isCancelled() {
                        return .finish(finishClientCancel())
                    }
                    return .finish(finishPermissionCancel())
                case .invalidResponse, .noResponse:
                    if control.isCancelled() {
                        return .finish(finishClientCancel())
                    }
                    return .finish(failPermissionClick(L10n.acpTurnFailed(locale: locale)))
                }
            }
        } else {
            if var convergence = approvalClick.convergence, convergence.matches(approval) {
                let effectiveTimeout = convergence.effectiveConvergenceTimeout(
                    convergenceTimeout: convergenceTimeout,
                    allowConvergenceTimeout: allowConvergenceTimeout
                )
                if convergence.hasNewReplyText(currentMarkdown: sample.markdown) {
                    // Never clear convergence while sample.approval is still active:
                    // Gemini may append a short hint on the same row and then stall.
                    // Refresh the progress timestamp so active streaming isn't cut short,
                    // while enforcing the hard total cap against endless per-poll jitter.
                    convergence.clickedAt = pollNow
                    convergence.baselineMarkdown = sample.markdown
                    convergence.hasObservedNewReply = true
                    convergence.declinedOrGoneSince = nil
                    convergence.updateActivityHighWater(sample: sample)
                    approvalClick.convergence = convergence
                    if convergence.isTotalCapExceeded(at: pollNow, timeout: effectiveTimeout) {
                        return finalizeNonHostConvergenceTimeout(
                            convergence: &convergence,
                            approval: approval,
                            sample: sample,
                            chatUUID: chatUUID,
                            turnId: turnId,
                            obsSeq: obsSeq,
                            pollNow: pollNow,
                            effectiveTimeout: effectiveTimeout,
                            turnDeadline: turnDeadline,
                            control: control,
                            approvalClick: &approvalClick,
                            finishClientCancel: finishClientCancel,
                            finishConvergenceTimeout: finishConvergenceTimeout,
                            finishResultEvidence: finishResultEvidence,
                            finishDeliveryClosed: finishDeliveryClosed,
                            onClickFailureReason: onClickFailureReason,
                            failPermissionClick: failPermissionClick
                        )
                    }
                    return .continueLoop(skipDriverPollWait: false)
                }
                if convergence.recordMaterialActivityProgress(sample: sample, at: pollNow) {
                    approvalClick.convergence = convergence
                    if convergence.isTotalCapExceeded(at: pollNow, timeout: effectiveTimeout) {
                        return finalizeNonHostConvergenceTimeout(
                            convergence: &convergence,
                            approval: approval,
                            sample: sample,
                            chatUUID: chatUUID,
                            turnId: turnId,
                            obsSeq: obsSeq,
                            pollNow: pollNow,
                            effectiveTimeout: effectiveTimeout,
                            turnDeadline: turnDeadline,
                            control: control,
                            approvalClick: &approvalClick,
                            finishClientCancel: finishClientCancel,
                            finishConvergenceTimeout: finishConvergenceTimeout,
                            finishResultEvidence: finishResultEvidence,
                            finishDeliveryClosed: finishDeliveryClosed,
                            onClickFailureReason: onClickFailureReason,
                            failPermissionClick: failPermissionClick
                        )
                    }
                    return .continueLoop(skipDriverPollWait: false)
                }
                if convergence.isHostLevelDeny {
                    if (transport.outputClosed || control.isOutputClosed()), let finishDeliveryClosed {
                        approvalClick.clearConvergence()
                        return .finish(finishDeliveryClosed())
                    }
                    if control.isCancelled() {
                        approvalClick.clearConvergence()
                        return .finish(finishClientCancel())
                    }
                    let probeResult = probePostClick?(chatUUID, approval)
                    if (transport.outputClosed || control.isOutputClosed()), let finishDeliveryClosed {
                        approvalClick.clearConvergence()
                        return .finish(finishDeliveryClosed())
                    }
                    if control.isCancelled() {
                        approvalClick.clearConvergence()
                        return .finish(finishClientCancel())
                    }
                    if turnDeadline.map({ Date() >= $0 }) == true {
                        return .continueLoop(skipDriverPollWait: true)
                    }
                    if let probe = probeResult {
                        let prevCard = convergence.lastPostClickCardState
                        let prevStop = convergence.lastPostClickStopAX
                        let prevObservedSecondary = convergence.lastObservedProbeSecondaryOutcome ?? .none
                        let fastSettled = convergence.recordPostClickProbe(
                            probe,
                            at: pollNow,
                            calmPeriod: fastSettleCalmPeriod,
                            locale: locale
                        )
                        approvalClick.convergence = convergence
                        if prevCard != probe.cardState || prevStop != probe.stopVisibleAX || prevObservedSecondary != probe.secondaryDialogOutcome {
                            recorder.logPostClickProbe(probe: probe, turnId: turnId, obsSeq: obsSeq)
                        }
                        if fastSettled {
                            approvalClick.clearConvergence()
                            return .finish(finishConvergenceTimeout(convergence))
                        }
                    } else {
                        convergence.declinedOrGoneSince = nil
                        convergence.fastSettled = false
                        approvalClick.convergence = convergence
                    }
                }
                if convergence.isTimedOut(at: pollNow, timeout: effectiveTimeout) {
                    if convergence.isHostLevelDeny {
                        convergence.resolvedSettleMode = convergence.settleModeToken(
                            at: pollNow,
                            timeout: effectiveTimeout
                        )
                        approvalClick.convergence = convergence
                        approvalClick.clearConvergence()
                        return .finish(finishConvergenceTimeout(convergence))
                    }
                    return finalizeNonHostConvergenceTimeout(
                        convergence: &convergence,
                        approval: approval,
                        sample: sample,
                        chatUUID: chatUUID,
                        turnId: turnId,
                        obsSeq: obsSeq,
                        pollNow: pollNow,
                        effectiveTimeout: effectiveTimeout,
                        turnDeadline: turnDeadline,
                        control: control,
                        approvalClick: &approvalClick,
                        finishClientCancel: finishClientCancel,
                        finishConvergenceTimeout: finishConvergenceTimeout,
                        finishResultEvidence: finishResultEvidence,
                        finishDeliveryClosed: finishDeliveryClosed,
                        onClickFailureReason: onClickFailureReason,
                        failPermissionClick: failPermissionClick
                    )
                }
                return .continueLoop(skipDriverPollWait: false)
            }
            if var active = approvalClick.retry, active.matches(approval) {
                if !active.matchesDecisionContext(approval) {
                    let wasScreenLock = active.requiresFreshObservation
                    approvalClick.clearRetry()
                    onClickFailureReason?(wasScreenLock ? "screen-locked" : "permission-context-changed")
                    return .finish(failPermissionClick(
                        wasScreenLock
                            ? Self.permissionContextChangedMessage
                            : Self.permissionContextChangedBeforeRetryMessage
                    ))
                }
                if active.requiresFreshObservation {
                    if sample.isFreshAssistantObservation {
                        active.requiresFreshObservation = false
                        active.revalidationDeadline = nil
                        active.nextAttemptAt = pollNow
                        approvalClick.retry = active
                    } else {
                        if let revalDeadline = active.revalidationDeadline, pollNow >= revalDeadline {
                            approvalClick.clearRetry()
                            onClickFailureReason?("screen-locked")
                            return .finish(failPermissionClick(Self.permissionRevalidationTimeoutMessage))
                        }
                        return .continueLoop(skipDriverPollWait: false)
                    }
                }
            }
            switch approvalClick.pollAction(approval: approval, now: pollNow) {
            case .idle:
                break
            case .waitUntil(let retryDeadline):
                let retryUptime = ProcessInfo.processInfo.systemUptime + max(0, retryDeadline - pollNow)
                waitForApprovalClickRetry(
                    until: retryUptime,
                    turnDeadline: turnDeadline,
                    control: control
                )
                if (transport.outputClosed || control.isOutputClosed()), let finishDeliveryClosed {
                    return .finish(finishDeliveryClosed())
                }
                if control.isCancelled() {
                    return .finish(finishClientCancel())
                }
                skipDriverPollWait = true
            case .retryClick(let allow):
                let clickOutcome = clickToolCard(
                    chatUUID: chatUUID,
                    allow: allow,
                    approval: approval,
                    control: control,
                    turnDeadline: turnDeadline,
                    policy: approvalClick.policy,
                    allowBackupAlertDismiss: approvalClick.backupAlertDismissals < ApprovalClickCoordinator.maxBackupAlertDismissals
                )
                if (transport.outputClosed || control.isOutputClosed()), let finishDeliveryClosed {
                    approvalClick.clearRetry()
                    approvalClick.clearConvergence()
                    return .finish(finishDeliveryClosed())
                }
                if control.isCancelled() {
                    return .finish(finishClientCancel())
                }
                let resolve: ToolCardResolveResult
                switch clickOutcome {
                case .resultEvidence(let refreshed):
                    if refreshed.resultEvidence == .retrying {
                        return .continueLoop(skipDriverPollWait: false)
                    }
                    approvalClick.clearRetry()
                    approvalClick.clearConvergence()
                    if let finishResultEvidence {
                        return .finish(finishResultEvidence(refreshed))
                    }
                    onClickFailureReason?("result-evidence-\(refreshed.resultEvidence)")
                    return .finish(failPermissionClick("result-evidence-\(refreshed.resultEvidence)"))
                case .resolved(let value):
                    resolve = value
                }
                if !resolve.ok, turnDeadline.map({ Date() >= $0 }) == true {
                    return .continueLoop(skipDriverPollWait: true)
                }
                recorder.logPermissionClick(
                    allow: allow,
                    resolve: resolve,
                    turnId: turnId,
                    obsSeq: obsSeq,
                    decisionOverride: approval.isHostLevelConsent && !allow ? "deny-host-consent" : nil
                )
                let nowAfterClick = Date().timeIntervalSince1970
                if resolve.ok {
                    approvalClick.recordSuccessfulClick()
                    permissions.resolved(
                        now: nowAfterClick,
                        byteSize: sample.byteSize,
                        answer: sample.markdown
                    )
                    maybeBeginConvergence(
                        approval: approval,
                        allow: allow,
                        resolve: resolve,
                        sample: sample,
                        now: nowAfterClick,
                        approvalClick: &approvalClick,
                        locale: locale
                    )
                    approvalClick.recordAttemptedApproval(
                        approval,
                        rowPK: sample.approvalSourceRowPK ?? sample.latestRowPK,
                        pressAttempted: true,
                        convergence: approvalClick.convergence
                    )
                } else if resolve.clickOutcome == .uncertain {
                    permissions.resolved(
                        now: nowAfterClick,
                        byteSize: sample.byteSize,
                        answer: sample.markdown
                    )
                    approvalClick.beginConvergence(
                        PostClickConvergence(
                            dedupKey: approval.dedupKey,
                            clickedAt: nowAfterClick,
                            reasonCode: "requires-user-consent",
                            failureDetail: L10n.acpPermissionNotConvergedDetail(locale: locale),
                            noticeText: L10n.acpPermissionNotConvergedNotice(locale: locale),
                            baselineMarkdown: sample.markdown,
                            allowActionField: approval.allowActionField,
                            semantics: approval.actionSemantics.rawValue,
                            lastActivityBlockCount: sample.activityBlockCount,
                            lastRemyStatusLineCount: sample.remyStatusLines.count,
                            lastToolCallCount: sample.remyToolCalls.count,
                            isUncertainClick: true,
                            uncertainClickReason: resolve.reason
                        )
                    )
                    approvalClick.recordAttemptedApproval(
                        approval,
                        rowPK: sample.approvalSourceRowPK ?? sample.latestRowPK,
                        pressAttempted: true,
                        convergence: approvalClick.convergence
                    )
                    skipDriverPollWait = false
                } else if resolve.clickOutcome == .definitivePressRejected {
                    approvalClick.recordNonRetryableFailure(reason: resolve.reason)
                    onClickFailureReason?(resolve.reason)
                    return .finish(failPermissionClick(
                        "permission click failed (\(resolve.reason)); please handle it manually in Gemini.app"
                    ))
                } else if resolve.reason == "screen-locked" {
                    return handleScreenLockedResolveFailure(
                        allow: allow,
                        approval: approval,
                        turnId: turnId,
                        obsSeq: obsSeq,
                        turnDeadline: turnDeadline,
                        control: control,
                        now: nowAfterClick,
                        approvalClick: &approvalClick,
                        finishClientCancel: finishClientCancel,
                        finishDeliveryClosed: finishDeliveryClosed,
                        onClickFailureReason: onClickFailureReason,
                        failPermissionClick: failPermissionClick
                    )
                } else if resolve.reason == "backup-alert-dismissed" {
                    let action = approvalClick.recordBackupAlertDismissed(
                        approval: approval,
                        allow: allow,
                        now: nowAfterClick
                    )
                    turnLog.layer(
                        "ax",
                        turnId: turnId,
                        obsSeq: obsSeq,
                        event: "backup_alert_dismissed",
                        fields: "allow=\(allow ? 1 : 0) count=\(approvalClick.backupAlertDismissals) max=\(ApprovalClickCoordinator.maxBackupAlertDismissals)"
                    )
                    StderrLog.write("ax: backup_alert_dismissed count=\(approvalClick.backupAlertDismissals)/\(ApprovalClickCoordinator.maxBackupAlertDismissals) kind=\(approval.kind)")
                    if case .failTurn(let message) = action {
                        onClickFailureReason?(approvalClick.lastFailureReason)
                        return .finish(failPermissionClick(message))
                    }
                    return .continueLoop(skipDriverPollWait: false)
                } else if Self.isNonRetryableReason(resolve.reason) {
                    approvalClick.recordNonRetryableFailure(reason: resolve.reason)
                    let message = "permission click blocked (\(resolve.reason)); please handle it manually in Gemini.app"
                    StderrLog.write("ax: resolveToolCard non-retryable reason=\(resolve.reason) kind=\(approval.kind)")
                    onClickFailureReason?(resolve.reason)
                    return .finish(failPermissionClick(message))
                } else {
                    let action = approvalClick.recordRetryClickFailure(now: nowAfterClick, reason: resolve.reason)
                    if case .failTurn(let message) = action {
                        onClickFailureReason?(approvalClick.lastFailureReason)
                        return .finish(failPermissionClick(message))
                    }
                }
            case .failTurn(let message):
                onClickFailureReason?(approvalClick.lastFailureReason)
                return .finish(failPermissionClick(message))
            }
        }
        return .continueLoop(skipDriverPollWait: skipDriverPollWait)
    }

    private func finalizeNonHostConvergenceTimeout(
        convergence: inout PostClickConvergence,
        approval: ApprovalRequest,
        sample: TurnObservation,
        chatUUID: String,
        turnId: String,
        obsSeq: Int,
        pollNow: TimeInterval,
        effectiveTimeout: TimeInterval,
        turnDeadline: Date?,
        control: TurnControl,
        approvalClick: inout ApprovalClickCoordinator,
        finishClientCancel: () -> TurnExecutor.TurnOutcome,
        finishConvergenceTimeout: (PostClickConvergence) -> TurnExecutor.TurnOutcome,
        finishResultEvidence: ((TurnObservation) -> TurnExecutor.TurnOutcome)? = nil,
        finishDeliveryClosed: (() -> TurnExecutor.TurnOutcome)? = nil,
        onClickFailureReason: ((String?) -> Void)? = nil,
        failPermissionClick: (String) -> TurnExecutor.TurnOutcome
    ) -> TurnPermissionStepResult {
        if convergence.isUncertainClick && !convergence.hasObservedNewReply {
            let detail = convergence.uncertainClickReason ?? "ax-press-failed"
            onClickFailureReason?(detail)
            approvalClick.clearConvergence()
            return .finish(failPermissionClick(
                "permission click timed out with uncertain outcome (\(detail)); stopped retrying to avoid duplicate action — check Gemini.app"
            ))
        }
        convergence.resolvedSettleMode = convergence.settleModeToken(at: pollNow, timeout: effectiveTimeout)
        approvalClick.convergence = convergence
        if (transport.outputClosed || control.isOutputClosed()), let finishDeliveryClosed {
            approvalClick.clearConvergence()
            return .finish(finishDeliveryClosed())
        }
        if control.isCancelled() {
            approvalClick.clearConvergence()
            return .finish(finishClientCancel())
        }
        let probeResult = probePostClickReadOnly?(chatUUID, approval)
        if (transport.outputClosed || control.isOutputClosed()), let finishDeliveryClosed {
            approvalClick.clearConvergence()
            return .finish(finishDeliveryClosed())
        }
        if control.isCancelled() {
            approvalClick.clearConvergence()
            return .finish(finishClientCancel())
        }
        if turnDeadline.map({ Date() >= $0 }) == true {
            return .continueLoop(skipDriverPollWait: true)
        }
        let refreshed = driver.observation(chatUUID: chatUUID)
        if (transport.outputClosed || control.isOutputClosed()), let finishDeliveryClosed {
            approvalClick.clearConvergence()
            return .finish(finishDeliveryClosed())
        }
        if control.isCancelled() {
            approvalClick.clearConvergence()
            return .finish(finishClientCancel())
        }
        if turnDeadline.map({ Date() >= $0 }) == true {
            return .continueLoop(skipDriverPollWait: true)
        }
        if refreshed.origin == .assistant,
           refreshed.dbDiagnostic != "transient-error",
           refreshed.dbDiagnostic != "transient-timeout",
           refreshed.dbDiagnostic != "hard-failure" {
            if (refreshed.resultEvidence == .failed || refreshed.resultEvidence == .unknown),
               let finishResultEvidence {
                approvalClick.clearConvergence()
                return .finish(finishResultEvidence(refreshed))
            }
            if refreshed.resultEvidence == .retrying {
                return .continueLoop(skipDriverPollWait: false)
            }
        }
        if refreshed.error == nil {
            if !convergence.rereadRecoveryDeferred,
               (refreshed.approval == nil || refreshed.approval?.dedupKey != approval.dedupKey) {
                // Keep convergence (and its original cap) alive until the executor observes
                // the cleared/changed card on an ordinary poll; defer at most once so a
                // one-read flicker (A -> nil/B -> A) never hangs or re-clicks A.
                convergence.rereadRecoveryDeferred = true
                convergence.resolvedSettleMode = nil
                approvalClick.convergence = convergence
                let recoveryReason = refreshed.approval == nil ? "approval_cleared" : "approval_changed"
                turnLog.layer(
                    "engine",
                    turnId: turnId,
                    obsSeq: obsSeq,
                    event: "consent_convergence_recovered_on_reread",
                    fields: "reason=\(recoveryReason) deferred=1"
                )
                return .continueLoop(skipDriverPollWait: true)
            }
            if refreshed.approval?.dedupKey == approval.dedupKey {
                let refreshedMarkdown = refreshed.markdown.trimmingCharacters(in: .whitespacesAndNewlines)
                let sampleMarkdown = sample.markdown.trimmingCharacters(in: .whitespacesAndNewlines)
                let hasNewText = refreshedMarkdown != sampleMarkdown
                    && convergence.hasNewReplyText(currentMarkdown: refreshed.markdown)
                let nowAfterReread = Date().timeIntervalSince1970
                let activityGrew = convergence.recordMaterialActivityProgress(sample: refreshed, at: nowAfterReread)
                if hasNewText {
                    convergence.updateActivityHighWater(sample: refreshed)
                }
                if (hasNewText || activityGrew),
                   !convergence.isTotalCapExceeded(at: pollNow, timeout: effectiveTimeout) {
                    convergence.clickedAt = nowAfterReread
                    if hasNewText {
                        convergence.baselineMarkdown = refreshed.markdown
                        convergence.hasObservedNewReply = true
                    }
                    convergence.declinedOrGoneSince = nil
                    convergence.resolvedSettleMode = nil
                    approvalClick.convergence = convergence
                    return .continueLoop(skipDriverPollWait: true)
                }
            }
        }
        if let probe = probeResult {
            let prevCard = convergence.lastPostClickCardState
            let prevStop = convergence.lastPostClickStopAX
            let prevObservedSecondary = convergence.lastObservedProbeSecondaryOutcome ?? .none
            convergence.lastPostClickCardState = probe.cardState
            convergence.lastPostClickStopAX = probe.stopVisibleAX
            convergence.lastObservedProbeSecondaryOutcome = probe.secondaryDialogOutcome
            approvalClick.convergence = convergence
            if prevCard != probe.cardState || prevStop != probe.stopVisibleAX || prevObservedSecondary != probe.secondaryDialogOutcome {
                recorder.logPostClickProbe(probe: probe, turnId: turnId, obsSeq: obsSeq)
            }
        } else if probePostClickReadOnly != nil {
            turnLog.layer(
                "ax",
                turnId: turnId,
                obsSeq: obsSeq,
                event: "post_click_probe",
                fields: "probe=unavailable"
            )
        }
        let finished = convergence
        approvalClick.clearConvergence()
        return .finish(finishConvergenceTimeout(finished))
    }

    private func applyPermissionClick(
        allow: Bool,
        decisionOverride: String?,
        approval: ApprovalRequest,
        sample: TurnObservation,
        chatUUID: String,
        turnId: String,
        obsSeq: Int,
        turnDeadline: Date?,
        control: TurnControl,
        permissions: inout PermissionGate,
        approvalClick: inout ApprovalClickCoordinator,
        locale: AppLocale = L10n.current,
        finishClientCancel: () -> TurnExecutor.TurnOutcome,
        finishResultEvidence: ((TurnObservation) -> TurnExecutor.TurnOutcome)? = nil,
        finishDeliveryClosed: (() -> TurnExecutor.TurnOutcome)? = nil,
        onClickFailureReason: ((String?) -> Void)? = nil,
        failPermissionClick: (String) -> TurnExecutor.TurnOutcome
    ) -> PermissionClickStep {
        let clickOutcome = clickToolCard(
            chatUUID: chatUUID,
            allow: allow,
            approval: approval,
            control: control,
            turnDeadline: turnDeadline,
            policy: approvalClick.policy,
            allowBackupAlertDismiss: approvalClick.backupAlertDismissals < ApprovalClickCoordinator.maxBackupAlertDismissals
        )
        if (transport.outputClosed || control.isOutputClosed()), let finishDeliveryClosed {
            approvalClick.clearRetry()
            approvalClick.clearConvergence()
            return .finish(finishDeliveryClosed())
        }
        if control.isCancelled() {
            return .finish(finishClientCancel())
        }
        let resolve: ToolCardResolveResult
        switch clickOutcome {
        case .resultEvidence(let refreshed):
            if refreshed.resultEvidence == .retrying {
                return .continueLoop(skipDriverPollWait: false)
            }
            approvalClick.clearRetry()
            approvalClick.clearConvergence()
            if let finishResultEvidence {
                return .finish(finishResultEvidence(refreshed))
            }
            onClickFailureReason?("result-evidence-\(refreshed.resultEvidence)")
            return .finish(failPermissionClick("result-evidence-\(refreshed.resultEvidence)"))
        case .resolved(let value):
            resolve = value
        }
        if !resolve.ok, turnDeadline.map({ Date() >= $0 }) == true {
            return .continueLoop(skipDriverPollWait: true)
        }
        recorder.logPermissionClick(
            allow: allow,
            resolve: resolve,
            turnId: turnId,
            obsSeq: obsSeq,
            decisionOverride: decisionOverride
        )
        let nowAfterClick = Date().timeIntervalSince1970
        if resolve.ok {
            approvalClick.recordSuccessfulClick()
            permissions.resolved(now: nowAfterClick, byteSize: sample.byteSize, answer: sample.markdown)
            maybeBeginConvergence(
                approval: approval,
                allow: allow,
                resolve: resolve,
                sample: sample,
                now: nowAfterClick,
                approvalClick: &approvalClick,
                locale: locale
            )
            approvalClick.recordAttemptedApproval(
                approval,
                rowPK: sample.approvalSourceRowPK ?? sample.latestRowPK,
                pressAttempted: true,
                convergence: approvalClick.convergence
            )
            return .continueLoop(skipDriverPollWait: false)
        }
        if resolve.clickOutcome == .uncertain {
            permissions.resolved(now: nowAfterClick, byteSize: sample.byteSize, answer: sample.markdown)
            approvalClick.beginConvergence(
                PostClickConvergence(
                    dedupKey: approval.dedupKey,
                    clickedAt: nowAfterClick,
                    reasonCode: "requires-user-consent",
                    failureDetail: L10n.acpPermissionNotConvergedDetail(locale: locale),
                    noticeText: L10n.acpPermissionNotConvergedNotice(locale: locale),
                    baselineMarkdown: sample.markdown,
                    allowActionField: approval.allowActionField,
                    semantics: approval.actionSemantics.rawValue,
                    lastActivityBlockCount: sample.activityBlockCount,
                    lastRemyStatusLineCount: sample.remyStatusLines.count,
                    lastToolCallCount: sample.remyToolCalls.count,
                    isUncertainClick: true,
                    uncertainClickReason: resolve.reason
                )
            )
            approvalClick.recordAttemptedApproval(
                approval,
                rowPK: sample.approvalSourceRowPK ?? sample.latestRowPK,
                pressAttempted: true,
                convergence: approvalClick.convergence
            )
            return .continueLoop(skipDriverPollWait: false)
        }
        if resolve.clickOutcome == .definitivePressRejected {
            approvalClick.recordNonRetryableFailure(reason: resolve.reason)
            onClickFailureReason?(resolve.reason)
            return .finish(failPermissionClick(
                "permission click failed (\(resolve.reason)); please handle it manually in Gemini.app"
            ))
        }
        if resolve.reason == "screen-locked" {
            let step = handleScreenLockedResolveFailure(
                    allow: allow,
                    approval: approval,
                    turnId: turnId,
                    obsSeq: obsSeq,
                    turnDeadline: turnDeadline,
                    control: control,
                    now: nowAfterClick,
                    approvalClick: &approvalClick,
                    finishClientCancel: finishClientCancel,
                    finishDeliveryClosed: finishDeliveryClosed,
                    onClickFailureReason: onClickFailureReason,
                    failPermissionClick: failPermissionClick
                )
            return mapScreenLockedStep(step)
        }
        if resolve.reason == "backup-alert-dismissed" {
            let action = approvalClick.recordBackupAlertDismissed(
                approval: approval,
                allow: allow,
                now: nowAfterClick
            )
            turnLog.layer(
                "ax",
                turnId: turnId,
                obsSeq: obsSeq,
                event: "backup_alert_dismissed",
                fields: "allow=\(allow ? 1 : 0) count=\(approvalClick.backupAlertDismissals) max=\(ApprovalClickCoordinator.maxBackupAlertDismissals)"
            )
            StderrLog.write("ax: backup_alert_dismissed count=\(approvalClick.backupAlertDismissals)/\(ApprovalClickCoordinator.maxBackupAlertDismissals) kind=\(approval.kind)")
            if case .failTurn(let message) = action {
                onClickFailureReason?(approvalClick.lastFailureReason)
                return .finish(failPermissionClick(message))
            }
            return .continueLoop(skipDriverPollWait: false)
        }
        if Self.isNonRetryableReason(resolve.reason) {
            approvalClick.recordNonRetryableFailure(reason: resolve.reason)
            let message = "permission click blocked (\(resolve.reason)); please handle it manually in Gemini.app"
            StderrLog.write("ax: resolveToolCard non-retryable reason=\(resolve.reason) kind=\(approval.kind)")
            onClickFailureReason?(resolve.reason)
            return .finish(failPermissionClick(message))
        }
        approvalClick.recordFirstClickFailure(approval: approval, allow: allow, now: nowAfterClick, reason: resolve.reason)
        if approvalClick.retry?.exhausted(policy: approvalClick.policy) == true {
            let decision = allow ? "allow" : "deny"
            let rounds = approvalClick.retry?.completedPollRounds ?? 1
            let message = "failed to click the \(decision) button in Gemini.app after \(rounds) attempt(s); try clicking it manually in Gemini.app"
            StderrLog.write("ax: resolveToolCard failed reason=\(resolve.reason) kind=\(approval.kind)")
            onClickFailureReason?(resolve.reason)
            return .finish(failPermissionClick(message))
        }
        StderrLog.write("ax: resolveToolCard will retry reason=\(resolve.reason) kind=\(approval.kind)")
        return .continueLoop(skipDriverPollWait: false)
    }

    private func mapScreenLockedStep(_ step: TurnPermissionStepResult) -> PermissionClickStep {
        switch step {
        case .finish(let outcome):
            return .finish(outcome)
        case .continueLoop(let skip):
            return .continueLoop(skipDriverPollWait: skip)
        }
    }

    private func maybeBeginConvergence(
        approval: ApprovalRequest,
        allow: Bool,
        resolve: ToolCardResolveResult,
        sample: TurnObservation,
        now: TimeInterval,
        approvalClick: inout ApprovalClickCoordinator,
        locale: AppLocale = L10n.current
    ) {
        let isHostDeny = approval.isHostLevelConsent && !allow
        let reasonCode: String
        let failureDetail: String
        let noticeText: String

        switch resolve.secondaryDialogOutcome {
        case .unexpectedDialogCancelNotFound:
            reasonCode = "requires-user-consent"
            failureDetail = L10n.acpSecondaryDialogCancelNotFoundDetail(locale: locale)
            noticeText = L10n.acpSecondaryDialogCancelNotFoundNotice(locale: locale)
        case .unexpectedDialogUntouched:
            reasonCode = "requires-user-consent"
            failureDetail = L10n.acpSecondaryDialogUntouchedDetail(locale: locale)
            noticeText = L10n.acpSecondaryDialogUntouchedNotice(locale: locale)
        case .defensiveCancelledUnexpectedDialog:
            reasonCode = "requires-user-consent"
            failureDetail = L10n.acpSecondaryDialogCancelledDetail(locale: locale)
            noticeText = L10n.acpSecondaryDialogCancelledNotice(locale: locale)
        case .pressedFolderSheet, .none:
            if isHostDeny {
                if approval.actionSemantics == .connectExternalApp {
                    reasonCode = "app-connection-required"
                    failureDetail = L10n.acpHostDenyConnectExternalAppDetail(locale: locale)
                    noticeText = L10n.acpHostDenyConnectExternalAppNotice(locale: locale)
                } else {
                    reasonCode = "requires-user-consent"
                    failureDetail = L10n.acpHostDenyUserConsentDetail(locale: locale)
                    noticeText = L10n.acpHostDenyUserConsentNotice(locale: locale)
                }
            } else {
                // Cover normal clicks returning .success where DB stays stuck on the same dedupKey + goal=blocked.
                reasonCode = "requires-user-consent"
                failureDetail = L10n.acpPermissionNotConvergedDetail(locale: locale)
                noticeText = L10n.acpPermissionNotConvergedNotice(locale: locale)
            }
        }
        approvalClick.beginConvergence(PostClickConvergence(
            dedupKey: approval.dedupKey,
            clickedAt: now,
            reasonCode: reasonCode,
            failureDetail: failureDetail,
            noticeText: noticeText,
            baselineMarkdown: sample.markdown,
            allowActionField: approval.allowActionField,
            semantics: approval.actionSemantics.rawValue,
            isHostLevelDeny: isHostDeny,
            lastSecondaryOutcome: resolve.secondaryDialogOutcome == .none ? nil : resolve.secondaryDialogOutcome,
            lastActivityBlockCount: sample.activityBlockCount,
            lastRemyStatusLineCount: sample.remyStatusLines.count,
            lastToolCallCount: sample.remyToolCalls.count
        ))
    }

    private func handleScreenLockedResolveFailure(
        allow: Bool,
        approval: ApprovalRequest,
        turnId: String,
        obsSeq: Int,
        turnDeadline: Date?,
        control: TurnControl,
        now: TimeInterval,
        approvalClick: inout ApprovalClickCoordinator,
        finishClientCancel: () -> TurnExecutor.TurnOutcome,
        finishDeliveryClosed: (() -> TurnExecutor.TurnOutcome)? = nil,
        onClickFailureReason: ((String?) -> Void)?,
        failPermissionClick: (String) -> TurnExecutor.TurnOutcome
    ) -> TurnPermissionStepResult {
        if (transport.outputClosed || control.isOutputClosed()), let finishDeliveryClosed {
            approvalClick.clearRetry()
            approvalClick.clearConvergence()
            return .finish(finishDeliveryClosed())
        }
        if control.isCancelled() {
            return .finish(finishClientCancel())
        }
        if turnDeadline.map({ Date() >= $0 }) == true {
            return .continueLoop(skipDriverPollWait: true)
        }
        if !screenLockedCheck() {
            if approvalClick.retry?.matches(approval) == true {
                let action = approvalClick.recordRetryClickFailure(now: now, reason: "screen-locked")
                if case .failTurn(let message) = action {
                    onClickFailureReason?("screen-locked")
                    return .finish(failPermissionClick(message))
                }
            } else {
                approvalClick.recordFirstClickFailure(approval: approval, allow: allow, now: now, reason: "screen-locked")
                if approvalClick.retry?.exhausted(policy: approvalClick.policy) == true {
                    let decision = allow ? "allow" : "deny"
                    let rounds = approvalClick.retry?.completedPollRounds ?? 1
                    let message = "failed to click the \(decision) button in Gemini.app after \(rounds) attempt(s); try clicking it manually in Gemini.app"
                    onClickFailureReason?("screen-locked")
                    return .finish(failPermissionClick(message))
                }
            }
            return .continueLoop(skipDriverPollWait: false)
        }
        return handleScreenLockedClickFailure(
            allow: allow,
            approval: approval,
            turnId: turnId,
            obsSeq: obsSeq,
            turnDeadline: turnDeadline,
            control: control,
            approvalClick: &approvalClick,
            finishClientCancel: finishClientCancel,
            finishDeliveryClosed: finishDeliveryClosed,
            onClickFailureReason: onClickFailureReason,
            failPermissionClick: failPermissionClick
        )
    }

    private func handleScreenLockedClickFailure(
        allow: Bool,
        approval: ApprovalRequest,
        turnId: String,
        obsSeq: Int,
        turnDeadline: Date?,
        control: TurnControl,
        approvalClick: inout ApprovalClickCoordinator,
        finishClientCancel: () -> TurnExecutor.TurnOutcome,
        finishDeliveryClosed: (() -> TurnExecutor.TurnOutcome)? = nil,
        onClickFailureReason: ((String?) -> Void)?,
        failPermissionClick: (String) -> TurnExecutor.TurnOutcome
    ) -> TurnPermissionStepResult {
        if (transport.outputClosed || control.isOutputClosed()), let finishDeliveryClosed {
            approvalClick.clearRetry()
            approvalClick.clearConvergence()
            return .finish(finishDeliveryClosed())
        }
        if control.isCancelled() {
            return .finish(finishClientCancel())
        }
        if turnDeadline.map({ Date() >= $0 }) == true {
            return .continueLoop(skipDriverPollWait: true)
        }
        let capRemaining = max(0, screenLockWaitCap - approvalClick.screenLockWaitedSeconds)
        let deadlineRemaining = turnDeadline.map { max(0, $0.timeIntervalSinceNow) } ?? .infinity
        let waitBudget = min(capRemaining, deadlineRemaining)
        if waitBudget <= 0 {
            onClickFailureReason?("screen-locked")
            return .finish(failPermissionClick(Self.permissionScreenLockFailureMessage))
        }
        turnLog.layer(
            "acp",
            turnId: turnId,
            obsSeq: obsSeq,
            event: "permission_wait_screen_locked",
            fields: "budgetSec=\(Int(waitBudget.rounded())) waitedSec=\(Int(approvalClick.screenLockWaitedSeconds.rounded()))"
        )
        StderrLog.write(
            "acp: permission_wait_screen_locked budgetSec=\(Int(waitBudget.rounded())) waitedSec=\(Int(approvalClick.screenLockWaitedSeconds.rounded()))"
        )
        let waitStarted = ProcessInfo.processInfo.systemUptime
        let waitEnd = waitStarted + waitBudget
        let semaphore = DispatchSemaphore(value: 0)
        let cancelToken = control.addCancelHandler { semaphore.signal() }
        defer { control.removeCancelHandler(cancelToken) }
        var waitOutcome = "timeout"
        loop: while true {
            if control.isCancelled() {
                waitOutcome = "cancelled"
                break loop
            }
            if !screenLockedCheck() {
                waitOutcome = "unlocked"
                break loop
            }
            let monotonicNow = ProcessInfo.processInfo.systemUptime
            if monotonicNow >= waitEnd {
                if turnDeadline.map({ Date() >= $0 }) == true {
                    waitOutcome = "deadline"
                } else {
                    waitOutcome = screenLockedCheck() ? "timeout" : "unlocked"
                }
                break loop
            }
            let slice = min(screenLockPollInterval, waitEnd - monotonicNow)
            _ = semaphore.wait(timeout: .now() + slice)
        }
        let elapsed = max(0, ProcessInfo.processInfo.systemUptime - waitStarted)
        approvalClick.screenLockWaitedSeconds += elapsed
        if waitOutcome == "timeout", turnDeadline.map({ Date() >= $0 }) == true {
            waitOutcome = "deadline"
        }
        let waitedMs = max(0, Int((elapsed * 1000).rounded()))
        turnLog.layer(
            "acp",
            turnId: turnId,
            obsSeq: obsSeq,
            event: "permission_wait_screen_unlocked",
            fields: "waitedMs=\(waitedMs) outcome=\(waitOutcome)"
        )
        StderrLog.write("acp: permission_wait_screen_unlocked waitedMs=\(waitedMs) outcome=\(waitOutcome)")
        switch waitOutcome {
        case "cancelled":
            if (transport.outputClosed || control.isOutputClosed()), let finishDeliveryClosed {
                approvalClick.clearRetry()
                approvalClick.clearConvergence()
                return .finish(finishDeliveryClosed())
            }
            return .finish(finishClientCancel())
        case "deadline":
            return .continueLoop(skipDriverPollWait: true)
        case "unlocked":
            approvalClick.armRetryAfterUnlock(
                approval: approval,
                allow: allow,
                now: Date().timeIntervalSince1970,
                revalidationTimeout: screenLockRevalidationTimeout
            )
            return .continueLoop(skipDriverPollWait: true)
        default:
            onClickFailureReason?("screen-locked")
            return .finish(failPermissionClick(Self.permissionScreenLockFailureMessage))
        }
    }

    private func waitForApprovalClickRetry(
        until retryUptime: TimeInterval,
        turnDeadline: Date?,
        control: TurnControl,
        deadlineUptime: TimeInterval? = nil
    ) {
        let effectiveUptime = deadlineUptime ?? turnDeadline.map {
            ProcessInfo.processInfo.systemUptime + $0.timeIntervalSinceNow
        }
        while ProcessInfo.processInfo.systemUptime < retryUptime {
            if let effectiveUptime, ProcessInfo.processInfo.systemUptime >= effectiveUptime { return }
            if control.isCancelled() { return }
            var remaining = retryUptime - ProcessInfo.processInfo.systemUptime
            if let effectiveUptime {
                remaining = min(remaining, effectiveUptime - ProcessInfo.processInfo.systemUptime)
            }
            if remaining <= 0 { return }
            driver.waitForNextPoll(timeout: min(0.1, max(0, remaining)))
            if control.isCancelled() { return }
        }
    }

    private enum ClickToolCardOutcome {
        case resolved(ToolCardResolveResult)
        case resultEvidence(TurnObservation)
    }

    private func clickToolCard(
        chatUUID: String,
        allow: Bool,
        approval: ApprovalRequest,
        control: TurnControl,
        turnDeadline: Date?,
        policy: ApprovalClickRetryPolicy,
        allowBackupAlertDismiss: Bool = true
    ) -> ClickToolCardOutcome {
        let attempts = max(1, policy.intraRoundAttempts)
        var last = ToolCardResolveResult.failure("card-not-found")
        let deadlineUptime = turnDeadline.map {
            ProcessInfo.processInfo.systemUptime + $0.timeIntervalSinceNow
        }
        func deadlineExceeded() -> Bool {
            if let turnDeadline, Date() >= turnDeadline { return true }
            guard let deadlineUptime else { return false }
            return ProcessInfo.processInfo.systemUptime >= deadlineUptime
        }
        let shouldCancel: () -> Bool = {
            if control.isCancelled() { return true }
            if deadlineExceeded() { return true }
            return false
        }
        for attempt in 0..<attempts {
            if control.isCancelled() { return .resolved(.failure("cancelled")) }
            if deadlineExceeded() { return .resolved(.failure("turn-deadline-exceeded")) }
            // Re-read the DB before EVERY click attempt (including attempt 0, because
            // session/request_permission waits for the user and the card may have changed meanwhile).
            let refreshed = driver.observation(chatUUID: chatUUID)
            if control.isCancelled() { return .resolved(.failure("cancelled")) }
            if deadlineExceeded() { return .resolved(.failure("turn-deadline-exceeded")) }
            // Only accept a fresh assistant DB observation before clicking so a cached/held
            // .noNewRow snapshot (for example after the next user message arrived with no
            // assistant row yet) can never authorize clicking an outdated card.
            if refreshed.origin == .assistant,
               refreshed.dbDiagnostic != "transient-error",
               refreshed.dbDiagnostic != "transient-timeout",
               refreshed.dbDiagnostic != "hard-failure",
               refreshed.resultEvidence != .none {
                return .resultEvidence(refreshed)
            }
            guard refreshed.isFreshAssistantObservation,
                  let currentApproval = refreshed.approval else {
                return .resolved(last)
            }
            guard currentApproval == approval else {
                if currentApproval.dedupKey == approval.dedupKey {
                    return .resolved(.failure("permission-context-changed"))
                }
                return .resolved(last)
            }
            let remainingLockTimeout = deadlineUptime.map {
                max(0, $0 - ProcessInfo.processInfo.systemUptime)
            }
            let resolve = driver.resolveToolCard(
                chatUUID: chatUUID,
                allow: allow,
                expected: approval,
                shouldCancel: shouldCancel,
                lockTimeout: remainingLockTimeout,
                allowBackupAlertDismiss: allowBackupAlertDismiss
            )
            if resolve.reason == "ax-lock-cancelled" {
                if control.isCancelled() { return .resolved(.failure("cancelled")) }
                if deadlineExceeded() { return .resolved(.failure("turn-deadline-exceeded")) }
                return .resolved(resolve)
            }
            if resolve.ok
                || resolve.clickOutcome != .notAttempted
                || Self.isNonRetryableReason(resolve.reason)
                || resolve.reason == "screen-locked"
                || resolve.reason == "backup-alert-dismissed" {
                return .resolved(resolve)
            }
            last = resolve
            if attempt + 1 < attempts, policy.intraRoundDelay > 0 {
                let retryUptime = ProcessInfo.processInfo.systemUptime + policy.intraRoundDelay
                waitForApprovalClickRetry(
                    until: retryUptime,
                    turnDeadline: turnDeadline,
                    control: control,
                    deadlineUptime: deadlineUptime
                )
                if control.isCancelled() { return .resolved(.failure("cancelled")) }
                if deadlineExceeded() { return .resolved(.failure("turn-deadline-exceeded")) }
            }
        }
        StderrLog.write("ax: resolveToolCard failed after \(attempts) intra-round attempts kind=\(approval.kind) reason=\(last.reason)")
        return .resolved(last)
    }

    private static func explicitPermissionUserCancel(_ message: [String: Any]?) -> Bool {
        guard let message, message["error"] == nil,
              let result = message["result"] as? [String: Any] else { return false }
        if let text = result["outcome"] as? String {
            return text == "cancelled"
        }
        guard let outcome = result["outcome"] as? [String: Any],
              outcome["outcome"] as? String == "cancelled" else { return false }
        return outcome["optionId"] == nil && !outcome.keys.contains("kind")
    }
}
