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

    func matches(_ approval: ApprovalRequest) -> Bool {
        dedupKey == approval.dedupKey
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
            nextAttemptAt: now + policy.pollBackoff
        )
    }
}

enum ApprovalClickPollAction: Equatable {
    case idle
    case waitUntil(TimeInterval)
    case retryClick(allow: Bool)
    case failTurn(message: String)
}

/// Pure decision logic for permission-click retries across poll cycles.
struct ApprovalClickCoordinator {
    var retry: ApprovalClickRetryTracker?
    let policy: ApprovalClickRetryPolicy

    mutating func clearRetry() {
        retry = nil
    }

    mutating func recordSuccessfulClick() {
        retry = nil
    }

    mutating func recordFirstClickFailure(
        approval: ApprovalRequest,
        allow: Bool,
        now: TimeInterval
    ) {
        retry = ApprovalClickRetryTracker.start(approval: approval, allow: allow, now: now, policy: policy)
    }

    /// When the same approval is still visible on a later poll and permission was already requested.
    mutating func pollAction(
        approval: ApprovalRequest,
        now: TimeInterval
    ) -> ApprovalClickPollAction {
        guard let active = retry, active.matches(approval) else {
            return .idle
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

    mutating func recordRetryClickFailure(now: TimeInterval) -> ApprovalClickPollAction {
        guard var active = retry else { return .idle }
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