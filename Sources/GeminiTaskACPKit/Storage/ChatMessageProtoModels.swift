import Foundation

enum ChatMessageRole: Equatable {
    case unspecified
    case user
    case agent
    case system
    case pcontext
    case sianProfile
    case error
    case unknown(UInt64)

    init(raw: UInt64) {
        switch raw {
        case 0: self = .unspecified
        case 1: self = .user
        case 2: self = .agent
        case 3: self = .system
        case 6: self = .pcontext
        case 7: self = .sianProfile
        case 9: self = .error
        default: self = .unknown(raw)
        }
    }

    var rawValue: UInt64 {
        switch self {
        case .unspecified: return 0
        case .user: return 1
        case .agent: return 2
        case .system: return 3
        case .pcontext: return 6
        case .sianProfile: return 7
        case .error: return 9
        case .unknown(let raw): return raw
        }
    }

    var label: String {
        switch self {
        case .unspecified: return "unspecified"
        case .user: return "user"
        case .agent: return "agent"
        case .system: return "system"
        case .pcontext: return "pcontext"
        case .sianProfile: return "sian_profile"
        case .error: return "error"
        case .unknown(let raw): return "unknown(\(raw))"
        }
    }
}

enum ChatMessageSegmentType: Equatable {
    case unspecified
    case partial
    case final
    case unknown(UInt64)

    init(raw: UInt64) {
        switch raw {
        case 0: self = .unspecified
        case 1: self = .partial
        case 2: self = .final
        default: self = .unknown(raw)
        }
    }

    var rawValue: UInt64 {
        switch self {
        case .unspecified: return 0
        case .partial: return 1
        case .final: return 2
        case .unknown(let raw): return raw
        }
    }

    var label: String {
        switch self {
        case .unspecified: return "unspecified"
        case .partial: return "partial"
        case .final: return "final"
        case .unknown(let raw): return "unknown(\(raw))"
        }
    }
}

enum ChatMessageCompletenessState: Equatable {
    case unspecified
    case partial
    case complete
    case unknown(UInt64)

    init(raw: UInt64) {
        switch raw {
        case 0: self = .unspecified
        case 1: self = .partial
        case 2: self = .complete
        default: self = .unknown(raw)
        }
    }

    var rawValue: UInt64 {
        switch self {
        case .unspecified: return 0
        case .partial: return 1
        case .complete: return 2
        case .unknown(let raw): return raw
        }
    }

    var label: String {
        switch self {
        case .unspecified: return "unspecified"
        case .partial: return "partial"
        case .complete: return "complete"
        case .unknown(let raw): return "unknown(\(raw))"
        }
    }
}

enum ChatMessageAbortReason: Equatable {
    case unspecified
    case userStopped
    case remoteToolSessionFailed
    case responseFailed
    case cancelledOnTeardown
    case serverResponseAborted
    case unknown(UInt64)

    init(raw: UInt64) {
        switch raw {
        case 0: self = .unspecified
        case 1: self = .userStopped
        case 2: self = .remoteToolSessionFailed
        case 3: self = .responseFailed
        case 4: self = .cancelledOnTeardown
        case 5: self = .serverResponseAborted
        default: self = .unknown(raw)
        }
    }

    var rawValue: UInt64 {
        switch self {
        case .unspecified: return 0
        case .userStopped: return 1
        case .remoteToolSessionFailed: return 2
        case .responseFailed: return 3
        case .cancelledOnTeardown: return 4
        case .serverResponseAborted: return 5
        case .unknown(let raw): return raw
        }
    }

    var label: String {
        switch self {
        case .unspecified: return "unspecified"
        case .userStopped: return "user_stopped"
        case .remoteToolSessionFailed: return "remote_tool_session_failed"
        case .responseFailed: return "response_failed"
        case .cancelledOnTeardown: return "cancelled_on_teardown"
        case .serverResponseAborted: return "server_response_aborted"
        case .unknown(let raw): return "unknown(\(raw))"
        }
    }
}

enum ChatMessageDeliveryStatus: Equatable {
    case unspecified
    case pending(retryCount: Int)
    case delivered(messageIndex: Int)
    case failed(message: String, retryable: Bool, isAuthError: Bool)

    var label: String {
        switch self {
        case .unspecified:
            return "unspecified"
        case .pending(let retryCount):
            return "pending(retry:\(retryCount))"
        case .delivered(let messageIndex):
            return "delivered(index:\(messageIndex))"
        case .failed(_, let retryable, let isAuthError):
            return "failed(retryable:\(retryable),auth:\(isAuthError))"
        }
    }
}

struct DecodedChatMessage: Equatable {
    var messageUUID: String
    var sender: UInt64
    var text: String
    var chatUUID: String
    var timestamp: UInt64?
    var thoughtField19Count: Int
    var thoughtField21Count: Int
    var activityBlockCount: Int
    var topLevelVarints: [UInt64: UInt64]
    var topLevelFieldNumbers: [UInt64]

    var role: ChatMessageRole = .unspecified
    var segmentType: ChatMessageSegmentType = .unspecified
    var completenessState: ChatMessageCompletenessState = .unspecified
    var abortReason: ChatMessageAbortReason = .unspecified
    var deliveryStatus: ChatMessageDeliveryStatus = .unspecified
    var wasStopped: Bool = false
    var hasToolConsentBlock: Bool = false
    var hasElicitationsBlock: Bool = false
    var browserWaitingForUser: Bool = false
    var latestBrowserActuationState: UInt64? = nil
    var latestGoalStatus: RemyGoalStatus = .unspecified
    var remyTaskComplete: Bool = false
    var modelDisplayName: String = ""
    var modelAttributionName: String = ""
    /// `f21` ThinkingState lines only. ACP `agent_thought_chunk` uses this list.
    var thinkingLines: [String] = []
    /// `f31` RemyProcessingState status/completion strings (`f4`/`f6`/`f10` only). Never mixed into thoughts.
    var remyStatusLines: [String] = []
    /// `f31.f1` Remy tool calls. Never mixed into `remyStatusLines`.
    var remyToolCalls: [DecodedToolCall] = []
    /// Generated / referenced images from `f19.f2` and `f19.f21`.
    var generatedImages: [DecodedGeneratedImage] = []
    /// Action / consent cards from `f19.f1.f24`.
    var actionCards: [DecodedActionCard] = []
    /// Follow-up suggestion chips from `f19.f1.f52`.
    var followUpSuggestions: DecodedFollowUpSuggestions? = nil
    /// Canvas / document artifacts from `f19.f1.f61`, `f19.f1.f62`, and top-level `f38`.
    var documentArtifacts: [DecodedDocumentArtifact] = []
    /// Web / source citations from top-level `f22`, or `f21.f7.f3.f6` fallback.
    var webSources: [DecodedWebSource] = []
    /// True when `webSources` were taken from `f21` search fallback rather than top-level `f22`.
    var webSourcesFromFallbackOnly: Bool = false
    /// Unhandled `f19.f1` fields. Metadata only: field number, wire type, byte size.
    var unhandledMessageTreeFields: [UnhandledMessageTreeField] = []
    var thoughtLines: [String] = []
    /// `f26.f1`: paired user request UUID (`r_...`). Matches user row `ZMESSAGEUUID`.
    var turnPairUserUUID: String = ""
    /// `f26.f2`: paired assistant response UUID (`rc_...`), when present.
    var turnPairAssistantUUID: String = ""
    /// True when `f31` display decode stopped at the instance cap; control-plane fields still scanned.
    var remyDisplayTruncated: Bool = false
    /// True when new `f31.f1` tool calls were dropped at `maxToolCallsPerRow`; existing `callID` updates still applied.
    var toolCallsDisplayTruncated: Bool = false
    /// True when top-level field walking hit `maxTopLevelFields`; control-plane fields still scanned.
    var topLevelFieldsTruncated: Bool = false
    /// Consent / completion control metadata was truncated past tree/block/nested limits.
    var controlPlaneTruncated: Bool = false
    /// A newer unparseable `f13`/`f24` block cleared prior action cards in wire order.
    var unparsedConsentAfterLastCard: Bool = false
    /// True when `f9` had malformed wire type, nested decode failure, truncation, conflicting branches, or invalid bool varints.
    var deliveryStatusCorrupt: Bool = false
    /// True when `f9` was present with an unknown oneof field number outside `{1, 2, 3}`.
    var deliveryStatusUnknownBranch: Bool = false
    /// True when `f41` had a non-varint wire type or contradictory non-zero values in the same row.
    var abortReasonCorrupt: Bool = false
    /// True when `f19.f1.f21` explicitly reported a missing/errored generated image (`has_error == true`).
    /// Pending images (`is_pending == true`) do not set this flag.
    var missingGeneratedImage: Bool = false

    var modelName: String {
        ModelNameNormalizer.normalize(
            displayName: modelDisplayName,
            attributionName: modelAttributionName
        )
    }

    /// `f52` needs a user reply only when the turn is still blocked or unanswered.
    /// Completed post-answer follow-up chips must not hang the turn.
    var f52NeedsUserReply: Bool {
        guard hasElicitationsBlock, !remyTaskComplete, !wasStopped else { return false }
        if latestGoalStatus == .blocked { return true }
        let unanswered = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let incomplete = completenessState != .complete
        return unanswered && incomplete
    }

    var waitingForUserFromDB: Bool {
        browserWaitingForUser || f52NeedsUserReply
    }

    /// Non-nil only while this row is blocked on a user decision for the latest action card.
    var activeToolConsentBlock: Bool {
        ToolConsentBlockState.isActive(
            hasToolConsentBlock: hasToolConsentBlock,
            goalStatus: latestGoalStatus,
            remyTaskComplete: remyTaskComplete,
            wasStopped: wasStopped,
            isComplete: completenessState == .complete
        )
    }

    var pendingActionCard: DecodedActionCard? {
        guard !controlPlaneTruncated else { return nil }
        guard !actionCards.isEmpty else { return nil }
        let blocked = latestGoalStatus == .blocked || activeToolConsentBlock
        guard blocked, !remyTaskComplete, !wasStopped else { return nil }
        return actionCards.last
    }

    var thoughtText: String {
        thoughtLines.joined(separator: "\n")
    }

    /// Preserved for existing unit assertions; prefer `hasKnownNonUserAbort` / `hasUnknownAbortReason`
    /// and `resultEvidence` in Storage adjudication so unknown `f41` is never folded into failure.
    var hasNonUserAbort: Bool {
        abortReason != .unspecified && abortReason != .userStopped
    }

    var hasKnownNonUserAbort: Bool {
        switch abortReason {
        case .remoteToolSessionFailed, .responseFailed, .cancelledOnTeardown, .serverResponseAborted:
            return true
        case .unspecified, .userStopped, .unknown:
            return false
        }
    }

    var hasUnknownAbortReason: Bool {
        if case .unknown = abortReason { return true }
        return false
    }

    var hasDeliveryFailure: Bool {
        if case .failed = deliveryStatus { return true }
        return false
    }

    var deliveryFailureRetryable: Bool {
        if case .failed(_, let retryable, _) = deliveryStatus { return retryable }
        return false
    }

    var isNonRetryableDeliveryFailure: Bool {
        hasDeliveryFailure && !deliveryFailureRetryable
    }

    var isRetryableDeliveryFailure: Bool {
        hasDeliveryFailure && deliveryFailureRetryable
    }

    var resultEvidence: TurnResultEvidence {
        let hasCorruptFailure = deliveryStatusCorrupt || abortReasonCorrupt
        let hasUnknownControl = deliveryStatusUnknownBranch || hasUnknownAbortReason
        let hasHardFailure = isNonRetryableDeliveryFailure || hasKnownNonUserAbort || latestGoalStatus == .failed
        let hasRetryableFailure = isRetryableDeliveryFailure
        let hasExplicitSuccess = remyTaskComplete || latestGoalStatus == .done
        let hasUserStop = abortReason == .userStopped

        if hasCorruptFailure || hasUnknownControl {
            return .unknown
        }
        if hasUserStop && (hasHardFailure || hasRetryableFailure || hasExplicitSuccess) {
            return .unknown
        }
        if hasHardFailure && hasExplicitSuccess {
            return .unknown
        }
        if hasRetryableFailure && !hasKnownNonUserAbort && (hasExplicitSuccess || wasStopped) {
            return .unknown
        }
        if hasHardFailure {
            return .failed
        }
        if hasRetryableFailure {
            return .retrying
        }
        if controlPlaneTruncated && !hasUserStop && !wasStopped && (completenessState == .complete || hasExplicitSuccess) {
            return .unknown
        }
        return .none
    }

    /// Completion evidence before `resultEvidence` / `controlPlaneTruncated` presentation overrides.
    var rawCompletionSignal: DBCompletionSignal {
        if wasStopped || abortReason == .userStopped {
            return .stopped
        }
        if completenessState == .partial || segmentType == .partial {
            return .streaming
        }
        if waitingForUserFromDB || activeToolConsentBlock {
            return .streaming
        }
        if latestGoalStatus == .running || latestGoalStatus == .blocked {
            return .streaming
        }
        if case .pending = deliveryStatus {
            return .streaming
        }
        if completenessState == .complete || segmentType == .final {
            return .complete
        }
        return .unknown
    }

    var completionSignal: DBCompletionSignal {
        let evidence = resultEvidence
        if evidence == .failed || evidence == .unknown {
            return .unknown
        }
        if evidence == .retrying {
            return .streaming
        }
        if controlPlaneTruncated && !wasStopped && abortReason != .userStopped {
            return .streaming
        }
        return rawCompletionSignal
    }

    var deliveryFailureMessage: String? {
        if case .failed(let message, _, _) = deliveryStatus {
            return message.isEmpty ? "delivery failed" : message
        }
        return nil
    }
}

enum ChatMessageProtoError: Error, Equatable, CustomStringConvertible {
    case malformedProtobuf(ProtobufWireError)
    case invalidUTF8(field: UInt64)

    var description: String {
        switch self {
        case .malformedProtobuf(let error):
            return "malformed protobuf: \(error)"
        case .invalidUTF8(let field):
            return "invalid UTF-8 in field \(field)"
        }
    }
}

/// Decode caps for display materialization. Control-plane `f31` fields are scanned past these caps.
struct ChatMessageDecodeLimits: Equatable {
    var maxTopLevelFields: Int = 65_536
    var maxDecodedRemyInstances: Int = 8_192
    var maxToolCalls: Int = DecodedMediaSupport.maxToolCallsPerRow
    var maxDecodedTreeInstances: Int = 64
    var maxBlocksPerTree: Int = 4_096
    var maxNestedFields: Int = ChatMessageProtoWire.maxNestedFields
    var decodeF13Consent: Bool = RuntimeConfig.decodeF13Consent()

    static var `default`: ChatMessageDecodeLimits { ChatMessageDecodeLimits() }
}

/// Shared active-state rule for `BlockNode.f13` (`ToolConsentBlock`).
/// Historical `f13` blocks stay persisted in DB rows after Allow/Reject/completion/stop,
/// so running, done, stopped, or task-complete states release it.
enum ToolConsentBlockState {
    static func isActive(
        hasToolConsentBlock: Bool,
        goalStatus: RemyGoalStatus,
        remyTaskComplete: Bool,
        wasStopped: Bool,
        isComplete: Bool
    ) -> Bool {
        _ = isComplete
        guard hasToolConsentBlock, !remyTaskComplete, !wasStopped else { return false }
        if goalStatus == .running || goalStatus == .done { return false }
        return true
    }
}
