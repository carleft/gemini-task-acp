import Foundation

struct ApprovalClickRetryPolicy: Equatable {
    var maxPollRounds: Int
    var pollBackoff: TimeInterval
    var intraRoundAttempts: Int
    var intraRoundDelay: TimeInterval

    static let `default` = production

    static let production = ApprovalClickRetryPolicy(
        maxPollRounds: 4,
        pollBackoff: 1.75,
        intraRoundAttempts: 3,
        intraRoundDelay: 0.3
    )

    static let instant = ApprovalClickRetryPolicy(
        maxPollRounds: 4,
        pollBackoff: 0,
        intraRoundAttempts: 1,
        intraRoundDelay: 0
    )

    static func from(environment: [String: String] = ProcessInfo.processInfo.environment) -> ApprovalClickRetryPolicy {
        if environment["GEMINI_ACP_TEST_MODE"] == "1" {
            return .instant
        }
        return .production
    }
}

struct ApprovalClickRetryTracker: Equatable {
    var dedupKey: String
    var allow: Bool
    /// Completed poll-level click rounds (including the first failed attempt).
    var completedPollRounds: Int
    var nextAttemptAt: TimeInterval
    /// Set after waking from a screen lock so a stale/held/transient observation
    /// cannot replay the previous decision onto a different card.
    var requiresFreshObservation: Bool = false
    var revalidationDeadline: TimeInterval? = nil
    var allowActionField: UInt64? = nil
    var isHostLevelConsent: Bool = false
    var semantics: String = ""
    /// Full snapshot of the approved request so a reused `dedupKey` (e.g. empty cardID
    /// falling back to `pk:title`) cannot replay an earlier decision onto a different target.
    var expectedApproval: ApprovalRequest? = nil

    func matches(_ approval: ApprovalRequest) -> Bool {
        dedupKey == approval.dedupKey
    }

    func matchesDecisionContext(_ approval: ApprovalRequest) -> Bool {
        guard dedupKey == approval.dedupKey,
              allowActionField == approval.allowActionField,
              isHostLevelConsent == approval.isHostLevelConsent,
              semantics == approval.actionSemantics.rawValue else {
            return false
        }
        guard let expectedApproval else {
            return false
        }
        return expectedApproval == approval
    }

    mutating func beginRoundFailure(at now: TimeInterval, policy: ApprovalClickRetryPolicy) {
        completedPollRounds += 1
        nextAttemptAt = now + policy.pollBackoff
    }

    func exhausted(policy: ApprovalClickRetryPolicy) -> Bool {
        completedPollRounds >= policy.maxPollRounds
    }

    static func start(approval: ApprovalRequest, allow: Bool, now: TimeInterval, policy: ApprovalClickRetryPolicy) -> ApprovalClickRetryTracker {
        ApprovalClickRetryTracker(
            dedupKey: approval.dedupKey,
            allow: allow,
            completedPollRounds: 1,
            nextAttemptAt: now + policy.pollBackoff,
            allowActionField: approval.allowActionField,
            isHostLevelConsent: approval.isHostLevelConsent,
            semantics: approval.actionSemantics.rawValue,
            expectedApproval: approval
        )
    }
}

enum ApprovalClickPollAction: Equatable {
    case idle
    case waitUntil(TimeInterval)
    case retryClick(allow: Bool)
    case failTurn(message: String)
}

/// Tracks post-click DB convergence for permission clicks (host-level inline denies,
/// unexpected secondary dialogs, and normal clicks whose approval stays stuck).
/// While active, inline buttons MUST NOT be retried.
struct PostClickConvergence: Equatable {
    static let defaultFastSettleCalmPeriod: TimeInterval = 1.5

    var dedupKey: String
    var clickedAt: TimeInterval
    var startedAt: TimeInterval
    var reasonCode: String
    var failureDetail: String
    var noticeText: String
    var baselineMarkdown: String
    var allowActionField: UInt64?
    var semantics: String
    var hasObservedNewReply: Bool = false
    var isHostLevelDeny: Bool = false
    var declinedOrGoneSince: TimeInterval? = nil
    var lastPostClickCardState: PostClickCardState? = nil
    var lastPostClickStopAX: Bool? = nil
    var lastSecondaryOutcome: SecondaryDialogOutcome? = nil
    /// Latest observed probe outcome (sticky audit field above is kept separately).
    var lastObservedProbeSecondaryOutcome: SecondaryDialogOutcome? = nil
    var fastSettled: Bool = false
    /// Frozen at timeout finish so a slow probe cannot relabel settle mode across the cap boundary.
    var resolvedSettleMode: String? = nil
    var lastActivityBlockCount: Int = 0
    var lastRemyStatusLineCount: Int = 0
    var lastToolCallCount: Int = 0
    /// Allows at most one deferred timeout when a final DB reread sees the card
    /// cleared or replaced, preventing unbounded loops on a one-read flicker.
    var rereadRecoveryDeferred: Bool = false
    var isUncertainClick: Bool = false
    var uncertainClickReason: String? = nil

    init(
        dedupKey: String,
        clickedAt: TimeInterval,
        startedAt: TimeInterval? = nil,
        reasonCode: String,
        failureDetail: String,
        noticeText: String,
        baselineMarkdown: String,
        allowActionField: UInt64?,
        semantics: String,
        hasObservedNewReply: Bool = false,
        isHostLevelDeny: Bool = false,
        declinedOrGoneSince: TimeInterval? = nil,
        lastPostClickCardState: PostClickCardState? = nil,
        lastPostClickStopAX: Bool? = nil,
        lastSecondaryOutcome: SecondaryDialogOutcome? = nil,
        lastObservedProbeSecondaryOutcome: SecondaryDialogOutcome? = nil,
        fastSettled: Bool = false,
        resolvedSettleMode: String? = nil,
        lastActivityBlockCount: Int = 0,
        lastRemyStatusLineCount: Int = 0,
        lastToolCallCount: Int = 0,
        isUncertainClick: Bool = false,
        uncertainClickReason: String? = nil
    ) {
        self.dedupKey = dedupKey
        self.clickedAt = clickedAt
        self.startedAt = startedAt ?? clickedAt
        self.reasonCode = reasonCode
        self.failureDetail = failureDetail
        self.noticeText = noticeText
        self.baselineMarkdown = baselineMarkdown
        self.allowActionField = allowActionField
        self.semantics = semantics
        self.hasObservedNewReply = hasObservedNewReply
        self.isHostLevelDeny = isHostLevelDeny
        self.declinedOrGoneSince = declinedOrGoneSince
        self.lastPostClickCardState = lastPostClickCardState
        self.lastPostClickStopAX = lastPostClickStopAX
        self.lastSecondaryOutcome = lastSecondaryOutcome
        self.lastObservedProbeSecondaryOutcome = lastObservedProbeSecondaryOutcome
        self.fastSettled = fastSettled
        self.resolvedSettleMode = resolvedSettleMode
        self.lastActivityBlockCount = lastActivityBlockCount
        self.lastRemyStatusLineCount = lastRemyStatusLineCount
        self.lastToolCallCount = lastToolCallCount
        self.isUncertainClick = isUncertainClick
        self.uncertainClickReason = uncertainClickReason
    }

    mutating func updateActivityHighWater(sample: TurnObservation) {
        lastActivityBlockCount = max(lastActivityBlockCount, sample.activityBlockCount)
        lastRemyStatusLineCount = max(lastRemyStatusLineCount, sample.remyStatusLines.count)
        lastToolCallCount = max(lastToolCallCount, sample.remyToolCalls.count)
    }

    mutating func recordMaterialActivityProgress(sample: TurnObservation, at now: TimeInterval) -> Bool {
        if isHostLevelDeny && !isUncertainClick { return false }
        if let outcome = lastSecondaryOutcome {
            switch outcome {
            case .pressedFolderSheet, .none:
                break
            default:
                return false
            }
        }
        let activityGrew = sample.activityBlockCount > lastActivityBlockCount
            || sample.remyStatusLines.count > lastRemyStatusLineCount
            || sample.remyToolCalls.count > lastToolCallCount
        guard activityGrew else { return false }
        updateActivityHighWater(sample: sample)
        clickedAt = now
        declinedOrGoneSince = nil
        return true
    }

    func matches(_ approval: ApprovalRequest) -> Bool {
        dedupKey == approval.dedupKey
    }

    func hasNewReplyText(currentMarkdown: String) -> Bool {
        let current = currentMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseline = baselineMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !current.isEmpty else { return false }
        return current != baseline
    }

    func settleModeToken(at now: TimeInterval, timeout: TimeInterval) -> String {
        if fastSettled {
            return "ax-fast"
        }
        if isTotalCapExceeded(at: now, timeout: timeout) {
            return "total-cap"
        }
        return "timeout"
    }

    /// Updates post-click AX state and returns `true` once card is declined/gone and AX stop is hidden
    /// for at least `calmPeriod` seconds without intervening reply progress.
    mutating func recordPostClickProbe(
        _ probe: PostClickAXProbe,
        at now: TimeInterval,
        calmPeriod: TimeInterval = Self.defaultFastSettleCalmPeriod,
        locale: AppLocale = L10n.current
    ) -> Bool {
        lastPostClickCardState = probe.cardState
        lastPostClickStopAX = probe.stopVisibleAX
        lastObservedProbeSecondaryOutcome = probe.secondaryDialogOutcome
        if probe.secondaryDialogOutcome != .none {
            lastSecondaryOutcome = probe.secondaryDialogOutcome
            switch probe.secondaryDialogOutcome {
            case .defensiveCancelledUnexpectedDialog:
                reasonCode = "requires-user-consent"
                failureDetail = L10n.acpSecondaryDialogCancelledDetail(locale: locale)
                noticeText = L10n.acpSecondaryDialogCancelledNotice(locale: locale)
                // Give Gemini a fresh calm period after pressing Cancel on the delayed dialog.
                declinedOrGoneSince = now
                fastSettled = false
                return false
            case .unexpectedDialogCancelNotFound:
                reasonCode = "requires-user-consent"
                failureDetail = L10n.acpSecondaryDialogCancelNotFoundDetail(locale: locale)
                noticeText = L10n.acpSecondaryDialogCancelNotFoundNotice(locale: locale)
            case .unexpectedDialogUntouched:
                reasonCode = "requires-user-consent"
                failureDetail = L10n.acpSecondaryDialogUntouchedDetail(locale: locale)
                noticeText = L10n.acpSecondaryDialogUntouchedNotice(locale: locale)
            case .none, .pressedFolderSheet:
                break
            }
        }
        guard !probe.stopVisibleAX, probe.cardState == .declined || probe.cardState == .gone else {
            declinedOrGoneSince = nil
            fastSettled = false
            return false
        }
        if let since = declinedOrGoneSince {
            if (now - since) >= calmPeriod {
                fastSettled = true
                return true
            }
            return false
        }
        declinedOrGoneSince = now
        if calmPeriod <= 0 {
            fastSettled = true
            return true
        }
        return false
    }

    func isTotalCapExceeded(at now: TimeInterval, timeout: TimeInterval) -> Bool {
        let totalCap = max(timeout * 4, 60.0)
        return now - startedAt >= totalCap
    }

    func isTimedOut(at now: TimeInterval, timeout: TimeInterval) -> Bool {
        (now - clickedAt >= timeout) || isTotalCapExceeded(at: now, timeout: timeout)
    }

    func effectiveConvergenceTimeout(
        convergenceTimeout: TimeInterval,
        allowConvergenceTimeout: TimeInterval
    ) -> TimeInterval {
        if isUncertainClick { return convergenceTimeout }
        if isHostLevelDeny { return convergenceTimeout }
        guard let lastSecondaryOutcome else {
            return allowConvergenceTimeout
        }
        switch lastSecondaryOutcome {
        case .defensiveCancelledUnexpectedDialog,
             .unexpectedDialogCancelNotFound,
             .unexpectedDialogUntouched:
            return convergenceTimeout
        case .pressedFolderSheet, .none:
            return allowConvergenceTimeout
        }
    }
}

struct AttemptedApprovalRecord: Equatable {
    var approval: ApprovalRequest
    var rowPK: Int64?
    var pressAttempted: Bool
    var convergence: PostClickConvergence?
}

/// Pure decision logic for permission-click retries and post-click convergence across poll cycles.
struct ApprovalClickCoordinator {
    static let maxBackupAlertDismissals = 3
    static let backupAlertRetryDelay: TimeInterval = 0.8

    var retry: ApprovalClickRetryTracker?
    var convergence: PostClickConvergence?
    var lastFailureReason: String?
    var screenLockWaitedSeconds: TimeInterval = 0
    var backupAlertDismissals: Int = 0
    var attemptedApprovals: [String: AttemptedApprovalRecord] = [:]
    let policy: ApprovalClickRetryPolicy

    init(
        retry: ApprovalClickRetryTracker? = nil,
        convergence: PostClickConvergence? = nil,
        lastFailureReason: String? = nil,
        policy: ApprovalClickRetryPolicy
    ) {
        self.retry = retry
        self.convergence = convergence
        self.lastFailureReason = lastFailureReason
        self.policy = policy
    }

    mutating func clearRetry() {
        retry = nil
        lastFailureReason = nil
        screenLockWaitedSeconds = 0
        backupAlertDismissals = 0
    }

    mutating func clearConvergence() {
        convergence = nil
    }

    mutating func noteCardHidden() {
        if let active = convergence {
            attemptedApprovals[active.dedupKey]?.convergence = active
        }
        retry = nil
        lastFailureReason = nil
        screenLockWaitedSeconds = 0
        backupAlertDismissals = 0
        convergence = nil
    }

    mutating func recordAttemptedApproval(
        _ approval: ApprovalRequest,
        rowPK: Int64?,
        pressAttempted: Bool,
        convergence: PostClickConvergence?
    ) {
        attemptedApprovals[approval.dedupKey] = AttemptedApprovalRecord(
            approval: approval,
            rowPK: rowPK,
            pressAttempted: pressAttempted,
            convergence: convergence
        )
    }

    mutating func resumeAttemptedConvergenceIfFlicker(
        approval: ApprovalRequest,
        rowPK: Int64?,
        now: TimeInterval,
        sample: TurnObservation,
        locale: AppLocale
    ) -> Bool {
        _ = now
        _ = sample
        _ = locale
        guard convergence?.matches(approval) != true else { return false }
        if let active = convergence {
            if var prior = attemptedApprovals[active.dedupKey] {
                prior.convergence = active
                attemptedApprovals[active.dedupKey] = prior
            }
        }
        guard let record = attemptedApprovals[approval.dedupKey] else { return false }
        guard record.pressAttempted, record.approval == approval else { return false }
        if let storedPK = record.rowPK, let rowPK, storedPK != rowPK { return false }
        guard let restored = record.convergence else { return false }
        convergence = restored
        retry = nil
        lastFailureReason = nil
        return true
    }

    mutating func beginConvergence(_ state: PostClickConvergence) {
        retry = nil
        lastFailureReason = nil
        screenLockWaitedSeconds = 0
        backupAlertDismissals = 0
        convergence = state
    }

    mutating func recordSuccessfulClick() {
        retry = nil
        lastFailureReason = nil
        screenLockWaitedSeconds = 0
        backupAlertDismissals = 0
    }

    mutating func recordNonRetryableFailure(reason: String) {
        retry = nil
        convergence = nil
        lastFailureReason = reason
        screenLockWaitedSeconds = 0
        backupAlertDismissals = 0
    }

    /// Records a dismissed mid-turn backup-failure alert (`Continue` clicked).
    /// Arms/preserves retry for the underlying approval without consuming `completedPollRounds`,
    /// bounded by `maxBackupAlertDismissals` so a stuck alert cannot loop indefinitely.
    mutating func recordBackupAlertDismissed(
        approval: ApprovalRequest,
        allow: Bool,
        now: TimeInterval
    ) -> ApprovalClickPollAction {
        if backupAlertDismissals >= Self.maxBackupAlertDismissals {
            lastFailureReason = "backup-alert-stuck"
            retry = nil
            return .failTurn(
                message: "backup failure alert kept reappearing in Gemini.app after \(Self.maxBackupAlertDismissals) continue attempt(s); try handling it manually in Gemini.app"
            )
        }
        backupAlertDismissals += 1
        let delay = policy.pollBackoff == 0 ? 0 : Self.backupAlertRetryDelay
        let nextAt = now + delay
        lastFailureReason = "backup-alert-dismissed"
        if var active = retry, active.matches(approval), active.allow == allow, active.matchesDecisionContext(approval) {
            active.nextAttemptAt = nextAt
            retry = active
        } else {
            retry = ApprovalClickRetryTracker(
                dedupKey: approval.dedupKey,
                allow: allow,
                completedPollRounds: 0,
                nextAttemptAt: nextAt,
                allowActionField: approval.allowActionField,
                isHostLevelConsent: approval.isHostLevelConsent,
                semantics: approval.actionSemantics.rawValue,
                expectedApproval: approval
            )
        }
        return .waitUntil(nextAt)
    }

    mutating func recordFirstClickFailure(
        approval: ApprovalRequest,
        allow: Bool,
        now: TimeInterval,
        reason: String? = nil
    ) {
        lastFailureReason = reason
        retry = ApprovalClickRetryTracker.start(approval: approval, allow: allow, now: now, policy: policy)
    }

    mutating func armRetryAfterUnlock(
        approval: ApprovalRequest,
        allow: Bool,
        now: TimeInterval,
        revalidationTimeout: TimeInterval
    ) {
        let deadline = now + max(0, revalidationTimeout)
        if var active = retry, active.matches(approval), active.allow == allow, active.matchesDecisionContext(approval) {
            active.nextAttemptAt = now
            active.requiresFreshObservation = true
            active.revalidationDeadline = deadline
            retry = active
        } else {
            retry = ApprovalClickRetryTracker(
                dedupKey: approval.dedupKey,
                allow: allow,
                completedPollRounds: 0,
                nextAttemptAt: now,
                requiresFreshObservation: true,
                revalidationDeadline: deadline,
                allowActionField: approval.allowActionField,
                isHostLevelConsent: approval.isHostLevelConsent,
                semantics: approval.actionSemantics.rawValue,
                expectedApproval: approval
            )
        }
    }

    /// When the same approval is still visible on a later poll and permission was already requested.
    mutating func pollAction(
        approval: ApprovalRequest,
        now: TimeInterval
    ) -> ApprovalClickPollAction {
        if let convergence, convergence.matches(approval) {
            return .idle
        }
        guard let active = retry, active.matches(approval) else {
            return .idle
        }
        guard active.matchesDecisionContext(approval) else {
            return .failTurn(
                message: "permission request changed before retrying the decision; please handle it manually in Gemini.app"
            )
        }
        if now < active.nextAttemptAt {
            return .waitUntil(active.nextAttemptAt)
        }
        if active.exhausted(policy: policy) {
            let decision = active.allow ? "allow" : "deny"
            return .failTurn(
                message: "failed to click the \(decision) button in Gemini.app after \(active.completedPollRounds) attempt(s); try clicking it manually in Gemini.app"
            )
        }
        return .retryClick(allow: active.allow)
    }

    mutating func recordRetryClickFailure(now: TimeInterval, reason: String? = nil) -> ApprovalClickPollAction {
        guard var active = retry else { return .idle }
        if let reason {
            lastFailureReason = reason
        }
        active.beginRoundFailure(at: now, policy: policy)
        retry = active
        if active.exhausted(policy: policy) {
            let decision = active.allow ? "allow" : "deny"
            return .failTurn(
                message: "failed to click the \(decision) button in Gemini.app after \(active.completedPollRounds) attempt(s); try clicking it manually in Gemini.app"
            )
        }
        return .waitUntil(active.nextAttemptAt)
    }
}
