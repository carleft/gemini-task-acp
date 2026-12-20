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

enum RemyGoalStatus: Equatable {
    case unspecified
    case done
    case blocked
    case failed
    case running
    case unknown(UInt64)

    init(raw: UInt64) {
        switch raw {
        case 0: self = .unspecified
        case 1: self = .done
        case 2: self = .blocked
        case 3: self = .failed
        case 4: self = .running
        default: self = .unknown(raw)
        }
    }

    var rawValue: UInt64 {
        switch self {
        case .unspecified: return 0
        case .done: return 1
        case .blocked: return 2
        case .failed: return 3
        case .running: return 4
        case .unknown(let raw): return raw
        }
    }

    var label: String {
        switch self {
        case .unspecified: return "unspecified"
        case .done: return "done"
        case .blocked: return "blocked"
        case .failed: return "failed"
        case .running: return "running"
        case .unknown(let raw): return "unknown(\(raw))"
        }
    }
}

enum DBCompletionSignal: String, Equatable {
    case unknown
    case streaming
    case complete
    case stopped

    var label: String { rawValue }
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

    var modelName: String {
        !modelDisplayName.isEmpty ? modelDisplayName : modelAttributionName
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
    var pendingActionCard: DecodedActionCard? {
        guard !actionCards.isEmpty else { return nil }
        let blocked = latestGoalStatus == .blocked || hasToolConsentBlock
        guard blocked, !remyTaskComplete, !wasStopped else { return nil }
        return actionCards.last
    }

    var thoughtText: String {
        thoughtLines.joined(separator: "\n")
    }

    var hasNonUserAbort: Bool {
        abortReason != .unspecified && abortReason != .userStopped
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

    var completionSignal: DBCompletionSignal {
        if wasStopped || abortReason == .userStopped {
            return .stopped
        }
        if completenessState == .partial || segmentType == .partial {
            return .streaming
        }
        if waitingForUserFromDB || hasToolConsentBlock {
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

    static let `default` = ChatMessageDecodeLimits()
}

enum ChatMessageProto {
    static let senderFrontendAgent: UInt64 = 2
    static let maxThoughtLineChars = 4096

    /// `f19.f1` fields this decoder materializes into structured output.
    public static let handledMessageTreeFields: Set<UInt64> = [2, 13, 21, 24, 52, 61, 62]
    /// Empirically observed `f19.f1` mirrors / non-output blocks from `ChatInfo2.store`.
    /// `1` status/progress line; `3` tool-call block; `4` markdown bullet list;
    /// `5` fenced code-block mirror (`{f1: code, f2: lang}`, 27/27 live rows);
    /// `6` nested result block; `10` one-off rich block; `31` nested sub-agent/activity;
    /// `33` thinking-summary mirror.
    public static let knownIgnoredMessageTreeFields: Set<UInt64> = [1, 3, 4, 5, 6, 10, 31, 33]

    private static let maxNestedDepth = 12
    private static let maxNestedFields = 16_384
    private static let maxBlocksPerTree = 4096
    private static let maxDecodedTreeInstances = 64
    private static let maxDecodedThinkingInstances = 256
    private static let maxThoughtSteps = 256
    /// Top-level fields that affect turn completion, delivery, or wait/block state.
    private static let controlPlaneTopLevelFields: Set<UInt64> = [9, 16, 19, 29, 31, 32, 41]
    private static let maxMilestones = 256
    private static let maxThoughtLines = 256
    private static let maxImages = DecodedMediaSupport.maxImagesPerMessage
    private static let browserWaitingStates: Set<UInt64> = [2, 7, 8, 9, 10]
    /// Robin / Hydrofoil `Images.Image.image_type` icon values.
    private static let iconImageTypes: Set<UInt64> = [5, 6]

    private enum NestingLimit: Error {
        case reached
    }

    private struct MessageTreeFlags {
        var hasToolConsentBlock = false
        var hasElicitationsBlock = false
        var images: [DecodedGeneratedImage] = []
        var actionCards: [DecodedActionCard] = []
        var followUpSuggestions: DecodedFollowUpSuggestions? = nil
        var documentArtifacts: [DecodedDocumentArtifact] = []
        var unhandledMessageTreeFields: [UnhandledMessageTreeField] = []
    }

    private struct ParsedThinkingState {
        var stepLines: [String] = []
        var liveStatusLines: [String] = []
        var searchSources: [DecodedWebSource] = []
    }

    private struct ParsedRemyState {
        var lines: [String] = []
        var toolCalls: [DecodedToolCall] = []
        var goalStatus: RemyGoalStatus?
        var browserActuationState: UInt64?
        var taskComplete = false
    }

    static func decode(
        _ data: Data,
        limits: ChatMessageDecodeLimits = .default
    ) throws -> DecodedChatMessage {
        let base = data.startIndex
        var messageUUID = ""
        var sender: UInt64 = 0
        var text = ""
        var chatUUID = ""
        var timestamp: UInt64?
        var thoughtField19Count = 0
        var thoughtField21Count = 0
        var activityBlockCount = 0
        var topLevelVarints: [UInt64: UInt64] = [:]
        var fieldNumbers: Set<UInt64> = []

        var role: ChatMessageRole = .unspecified
        var segmentType: ChatMessageSegmentType = .unspecified
        var completenessState: ChatMessageCompletenessState = .unspecified
        var abortReason: ChatMessageAbortReason = .unspecified
        var deliveryStatus: ChatMessageDeliveryStatus = .unspecified
        var wasStopped = false
        var hasToolConsentBlock = false
        var hasElicitationsBlock = false
        var browserWaitingForUser = false
        var latestBrowserActuationState: UInt64?
        var latestGoalStatus: RemyGoalStatus = .unspecified
        var remyTaskComplete = false
        var modelDisplayName = ""
        var modelAttributionName = ""
        var turnPairUserUUID = ""
        var turnPairAssistantUUID = ""
        var thinkingLines: [String] = []
        var remyStatusLines: [String] = []
        var toolCallAccumulator = DecodedMediaSupport.ToolCallMergeAccumulator(cap: limits.maxToolCalls)
        var generatedImages: [DecodedGeneratedImage] = []
        var actionCards: [DecodedActionCard] = []
        var followUpSuggestions: DecodedFollowUpSuggestions? = nil
        var documentArtifacts: [DecodedDocumentArtifact] = []
        var webSources: [DecodedWebSource] = []
        var fallbackSearchSources: [DecodedWebSource] = []
        var unhandledMessageTreeFields: [UnhandledMessageTreeField] = []
        var seenThinking: Set<String> = []
        var topLevelFieldCount = 0
        var decodedTreeInstances = 0
        var decodedThinkingInstances = 0
        var decodedRemyInstances = 0
        var imagesBlockOrdinal = 0
        var generationBlockOrdinal = 0
        var remyDisplayTruncated = false
        var topLevelFieldsTruncated = false

        do {
            try ProtobufWireReader.parse(data) { fieldNumber, value in
                topLevelFieldCount += 1
                if topLevelFieldCount > limits.maxTopLevelFields {
                    topLevelFieldsTruncated = true
                    if !controlPlaneTopLevelFields.contains(fieldNumber) {
                        return
                    }
                }
                fieldNumbers.insert(fieldNumber)
                if case .varint(let raw) = value {
                    topLevelVarints[fieldNumber] = raw
                }
                switch fieldNumber {
                case 1:
                    if case .bytes(let range) = value {
                        messageUUID = try utf8String(data, base: base, range: range, field: 1)
                    }
                case 2:
                    if case .varint(let raw) = value {
                        sender = raw
                    }
                case 3:
                    if case .bytes(let range) = value {
                        text = try utf8String(data, base: base, range: range, field: 3)
                    }
                case 5:
                    if case .bytes(let range) = value {
                        chatUUID = try utf8String(data, base: base, range: range, field: 5)
                    }
                case 9:
                    if case .bytes(let range) = value,
                       let statusData = nestedSlice(data, base: base, range: range),
                       let decodedStatus = decodeDeliveryStatus(statusData, depth: 1) {
                        deliveryStatus = decodedStatus
                    }
                case 10:
                    if case .varint(let raw) = value {
                        role = ChatMessageRole(raw: raw)
                    }
                case 13:
                    switch value {
                    case .varint(let raw):
                        timestamp = raw
                    case .bytes(let range):
                        guard let timestampData = nestedSlice(data, base: base, range: range) else {
                            return
                        }
                        var seconds: UInt64?
                        let parsed = parseNested(timestampData, depth: 1) { field, value in
                            if field == 1, case .varint(let raw) = value {
                                seconds = raw
                            }
                        }
                        if parsed {
                            timestamp = seconds
                        }
                    default:
                        break
                    }
                case 16:
                    if case .varint(let raw) = value {
                        segmentType = ChatMessageSegmentType(raw: raw)
                    }
                case 19:
                    thoughtField19Count += 1
                    if decodedTreeInstances < maxDecodedTreeInstances,
                       case .bytes(let range) = value,
                       let treeData = nestedSlice(data, base: base, range: range) {
                        decodedTreeInstances += 1
                        if let flags = decodeMessageTree(
                            treeData,
                            depth: 1,
                            imagesBlockOrdinal: &imagesBlockOrdinal,
                            generationBlockOrdinal: &generationBlockOrdinal
                        ) {
                            if flags.hasToolConsentBlock {
                                hasToolConsentBlock = true
                            }
                            if flags.hasElicitationsBlock {
                                hasElicitationsBlock = true
                            }
                            generatedImages = DecodedMediaSupport.mergeImages(generatedImages, flags.images)
                            actionCards.append(contentsOf: flags.actionCards)
                            if let suggestions = flags.followUpSuggestions, !suggestions.isEmpty {
                                followUpSuggestions = suggestions
                            }
                            documentArtifacts = DecodedMediaSupport.mergeDocumentArtifacts(
                                documentArtifacts,
                                flags.documentArtifacts
                            )
                            unhandledMessageTreeFields = DecodedMediaSupport.mergeUnhandledFields(
                                unhandledMessageTreeFields,
                                flags.unhandledMessageTreeFields
                            )
                        }
                    }
                case 21:
                    thoughtField21Count += 1
                    if decodedThinkingInstances < maxDecodedThinkingInstances,
                       case .bytes(let range) = value,
                       let stateData = nestedSlice(data, base: base, range: range) {
                        decodedThinkingInstances += 1
                        if let parsed = decodeThinkingState(stateData, depth: 1) {
                            mergeThoughtLines(parsed.stepLines, into: &thinkingLines, seen: &seenThinking)
                            fallbackSearchSources = DecodedMediaSupport.mergeWebSources(
                                fallbackSearchSources,
                                parsed.searchSources
                            )
                        }
                    }
                case 22:
                    if case .bytes(let range) = value,
                       let sourceData = nestedSlice(data, base: base, range: range),
                       let source = decodeWebSource(sourceData, depth: 1) {
                        webSources = DecodedMediaSupport.mergeWebSources(webSources, [source])
                    }
                case 26:
                    if case .bytes(let range) = value,
                       let pairData = nestedSlice(data, base: base, range: range) {
                        _ = parseNested(pairData, depth: 1) { field, nestedValue in
                            guard case .bytes(let nestedRange) = nestedValue,
                                  let str = bestEffortUTF8(pairData, base: pairData.startIndex, range: nestedRange) else {
                                return
                            }
                            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !trimmed.isEmpty else { return }
                            if field == 1 {
                                turnPairUserUUID = trimmed
                            } else if field == 2 {
                                turnPairAssistantUUID = trimmed
                            }
                        }
                    }
                case 28:
                    if case .bytes(let range) = value,
                       let string = bestEffortUTF8(data, base: base, range: range) {
                        modelAttributionName = sanitizeModelName(string)
                    }
                case 29:
                    if case .varint(let raw) = value {
                        wasStopped = raw != 0
                    }
                case 31:
                    activityBlockCount += 1
                    guard case .bytes(let range) = value,
                          let blockData = nestedSlice(data, base: base, range: range) else {
                        return
                    }
                    let decodeDisplay = decodedRemyInstances < limits.maxDecodedRemyInstances
                    if decodeDisplay {
                        decodedRemyInstances += 1
                    } else {
                        remyDisplayTruncated = true
                    }
                    if let parsed = decodeRemyProcessingState(
                        blockData,
                        depth: 1,
                        decodeDisplay: decodeDisplay
                    ) {
                        if decodeDisplay {
                            appendRemyStatusLines(parsed.lines, into: &remyStatusLines)
                        }
                        for call in parsed.toolCalls {
                            toolCallAccumulator.ingest(call, allowNew: decodeDisplay)
                        }
                        applyRemyControlPlane(
                            parsed,
                            latestGoalStatus: &latestGoalStatus,
                            latestBrowserActuationState: &latestBrowserActuationState,
                            browserWaitingForUser: &browserWaitingForUser,
                            remyTaskComplete: &remyTaskComplete
                        )
                    }
                case 32:
                    if case .varint(let raw) = value {
                        completenessState = ChatMessageCompletenessState(raw: raw)
                    }
                case 38:
                    if case .bytes(let range) = value,
                       let canvasData = nestedSlice(data, base: base, range: range),
                       let artifact = decodeCanvasArtifact(canvasData, depth: 1) {
                        documentArtifacts = DecodedMediaSupport.mergeDocumentArtifacts(
                            documentArtifacts,
                            [artifact]
                        )
                    }
                case 41:
                    if case .varint(let raw) = value {
                        abortReason = ChatMessageAbortReason(raw: raw)
                    }
                case 47:
                    if case .bytes(let range) = value,
                       let string = bestEffortUTF8(data, base: base, range: range) {
                        modelDisplayName = sanitizeModelName(string)
                    }
                default:
                    break
                }
            }
        } catch let error as ChatMessageProtoError {
            throw error
        } catch let error as ProtobufWireError {
            throw ChatMessageProtoError.malformedProtobuf(error)
        } catch {
            throw error
        }

        let decoded = DecodedChatMessage(
            messageUUID: messageUUID,
            sender: sender,
            text: text,
            chatUUID: chatUUID,
            timestamp: timestamp,
            thoughtField19Count: thoughtField19Count,
            thoughtField21Count: thoughtField21Count,
            activityBlockCount: activityBlockCount,
            topLevelVarints: topLevelVarints,
            topLevelFieldNumbers: fieldNumbers.sorted(),
            role: role,
            segmentType: segmentType,
            completenessState: completenessState,
            abortReason: abortReason,
            deliveryStatus: deliveryStatus,
            wasStopped: wasStopped,
            hasToolConsentBlock: hasToolConsentBlock,
            hasElicitationsBlock: hasElicitationsBlock,
            browserWaitingForUser: browserWaitingForUser,
            latestBrowserActuationState: latestBrowserActuationState,
            latestGoalStatus: latestGoalStatus,
            remyTaskComplete: remyTaskComplete,
            modelDisplayName: modelDisplayName,
            modelAttributionName: modelAttributionName,
            thinkingLines: thinkingLines,
            remyStatusLines: remyStatusLines,
            remyToolCalls: toolCallAccumulator.orderedCalls,
            generatedImages: generatedImages,
            actionCards: deduplicatedActionCards(actionCards),
            followUpSuggestions: followUpSuggestions,
            documentArtifacts: documentArtifacts,
            webSources: webSources.isEmpty ? fallbackSearchSources : webSources,
            webSourcesFromFallbackOnly: webSources.isEmpty && !fallbackSearchSources.isEmpty,
            unhandledMessageTreeFields: unhandledMessageTreeFields,
            thoughtLines: thinkingLines,
            turnPairUserUUID: turnPairUserUUID,
            turnPairAssistantUUID: turnPairAssistantUUID,
            remyDisplayTruncated: remyDisplayTruncated,
            toolCallsDisplayTruncated: toolCallAccumulator.truncated,
            topLevelFieldsTruncated: topLevelFieldsTruncated
        )
        return decoded
    }

    private static func applyRemyControlPlane(
        _ parsed: ParsedRemyState,
        latestGoalStatus: inout RemyGoalStatus,
        latestBrowserActuationState: inout UInt64?,
        browserWaitingForUser: inout Bool,
        remyTaskComplete: inout Bool
    ) {
        if let goalStatus = parsed.goalStatus {
            latestGoalStatus = goalStatus
        }
        if let actuationState = parsed.browserActuationState {
            latestBrowserActuationState = actuationState
            browserWaitingForUser = browserWaitingStates.contains(actuationState)
        }
        if parsed.taskComplete {
            remyTaskComplete = true
        }
    }

    private static func deduplicatedActionCards(_ cards: [DecodedActionCard]) -> [DecodedActionCard] {
        var output: [DecodedActionCard] = []
        var indexByID: [String: Int] = [:]
        for card in cards {
            let id = card.cardID.trimmingCharacters(in: .whitespacesAndNewlines)
            if id.isEmpty {
                output.append(card)
                continue
            }
            if let index = indexByID[id] {
                output[index] = card
            } else {
                indexByID[id] = output.count
                output.append(card)
            }
        }
        return output
    }

    private static func decodeDeliveryStatus(
        _ data: Data,
        depth: Int
    ) -> ChatMessageDeliveryStatus? {
        var status: ChatMessageDeliveryStatus = .unspecified
        let ok = parseNested(data, depth: depth) { field, value in
            guard case .bytes(let range) = value,
                  let payload = nestedSlice(data, range: range) else { return }
            switch field {
            case 1:
                var retryCount: UInt64 = 0
                let parsed = parseNested(payload, depth: depth + 1) { nestedField, nestedValue in
                    if nestedField == 1, case .varint(let raw) = nestedValue {
                        retryCount = raw
                    }
                }
                if parsed {
                    status = .pending(retryCount: Int(clamping: retryCount))
                }
            case 2:
                var messageIndex: UInt64 = 0
                let parsed = parseNested(payload, depth: depth + 1) { nestedField, nestedValue in
                    if nestedField == 1, case .varint(let raw) = nestedValue {
                        messageIndex = raw
                    }
                }
                if parsed {
                    status = .delivered(messageIndex: Int(clamping: messageIndex))
                }
            case 3:
                var message = ""
                var retryable = false
                var isAuthError = false
                let parsed = parseNested(payload, depth: depth + 1) { nestedField, nestedValue in
                    switch nestedField {
                    case 1:
                        if case .bytes(let stringRange) = nestedValue,
                           let string = bestEffortUTF8(payload, range: stringRange) {
                            message = string
                        }
                    case 2:
                        if case .varint(let raw) = nestedValue {
                            retryable = raw != 0
                        }
                    case 4:
                        if case .varint(let raw) = nestedValue {
                            isAuthError = raw != 0
                        }
                    default:
                        break
                    }
                }
                if parsed {
                    status = .failed(message: message, retryable: retryable, isAuthError: isAuthError)
                }
            default:
                break
            }
        }
        return ok ? status : nil
    }

    private static func decodeMessageTree(
        _ data: Data,
        depth: Int,
        imagesBlockOrdinal: inout Int,
        generationBlockOrdinal: inout Int
    ) -> MessageTreeFlags? {
        var flags = MessageTreeFlags()
        var blockCount = 0
        let ok = parseNested(data, depth: depth) { field, value in
            guard field == 1, case .bytes(let range) = value else { return }
            guard blockCount < maxBlocksPerTree,
                  let block = nestedSlice(data, range: range) else { return }
            blockCount += 1
            var blockFlags = MessageTreeFlags()
            let parsed = parseNested(block, depth: depth + 1) { blockField, blockValue in
                if blockField == 13 {
                    blockFlags.hasToolConsentBlock = true
                }
                if blockField == 52 {
                    blockFlags.hasElicitationsBlock = true
                }
                if !Self.handledMessageTreeFields.contains(blockField)
                    && !Self.knownIgnoredMessageTreeFields.contains(blockField) {
                    let meta = wireMeta(blockValue)
                    blockFlags.unhandledMessageTreeFields = DecodedMediaSupport.mergeUnhandledFields(
                        blockFlags.unhandledMessageTreeFields,
                        [UnhandledMessageTreeField(
                            fieldNumber: blockField,
                            wireType: meta.wireType,
                            byteSize: meta.byteSize
                        )]
                    )
                }
                guard case .bytes(let nestedRange) = blockValue,
                      let nested = nestedSlice(block, range: nestedRange) else { return }
                if blockField == 24 {
                    if let card = decodeActionCardBlock(nested, depth: depth + 2) {
                        blockFlags.actionCards.append(card)
                    }
                } else if blockField == 2 {
                    let decoded = decodeImagesBlock(
                        nested,
                        depth: depth + 2,
                        blockOrdinal: imagesBlockOrdinal
                    )
                    imagesBlockOrdinal += 1
                    blockFlags.images = DecodedMediaSupport.mergeImages(blockFlags.images, decoded)
                } else if blockField == 21 {
                    let decoded = decodeImageGenerationBlock(
                        nested,
                        depth: depth + 2,
                        blockOrdinal: generationBlockOrdinal
                    )
                    generationBlockOrdinal += 1
                    blockFlags.images = DecodedMediaSupport.mergeImages(blockFlags.images, decoded)
                } else if blockField == 52 {
                    if let suggestions = decodeFollowUpSuggestions(nested, depth: depth + 2) {
                        blockFlags.followUpSuggestions = suggestions
                    }
                } else if blockField == 61 {
                    if let artifact = decodeDocumentArtifact(nested, depth: depth + 2) {
                        blockFlags.documentArtifacts = DecodedMediaSupport.mergeDocumentArtifacts(
                            blockFlags.documentArtifacts,
                            [artifact]
                        )
                    }
                } else if blockField == 62 {
                    if let stub = decodeCanvasArtifactStub(nested, depth: depth + 2) {
                        blockFlags.documentArtifacts = DecodedMediaSupport.mergeDocumentArtifacts(
                            blockFlags.documentArtifacts,
                            [stub]
                        )
                    }
                }
            }
            if parsed {
                flags.hasToolConsentBlock = flags.hasToolConsentBlock || blockFlags.hasToolConsentBlock
                flags.hasElicitationsBlock = flags.hasElicitationsBlock || blockFlags.hasElicitationsBlock
                flags.images = DecodedMediaSupport.mergeImages(flags.images, blockFlags.images)
                flags.actionCards.append(contentsOf: blockFlags.actionCards)
                if let suggestions = blockFlags.followUpSuggestions, !suggestions.isEmpty {
                    flags.followUpSuggestions = suggestions
                }
                flags.documentArtifacts = DecodedMediaSupport.mergeDocumentArtifacts(
                    flags.documentArtifacts,
                    blockFlags.documentArtifacts
                )
                flags.unhandledMessageTreeFields = DecodedMediaSupport.mergeUnhandledFields(
                    flags.unhandledMessageTreeFields,
                    blockFlags.unhandledMessageTreeFields
                )
            }
        }
        return ok ? flags : nil
    }

    /// `BlockNode.f24` action_card_block: `f1` payload with card UI and optional metadata.
    private static func decodeActionCardBlock(_ data: Data, depth: Int) -> DecodedActionCard? {
        var payload: Data?
        let parsed = parseNested(data, depth: depth) { field, value in
            if field == 1, case .bytes(let range) = value {
                payload = nestedSlice(data, range: range)
            }
        }
        guard parsed, let payload else { return nil }
        return decodeActionCardPayload(payload, depth: depth + 1)
    }

    private static func decodeActionCardPayload(_ data: Data, depth: Int) -> DecodedActionCard? {
        var cardID = ""
        var title = ""
        var body = ""
        var allowLabel = ""
        var denyLabel = ""
        var warningText: String?
        var detailLabel: String?
        var detailText: String?
        var iconName: String?
        var actionKindCode: Int?
        var targetPath: String?
        let parsed = parseNested(data, depth: depth) { field, value in
            switch field {
            case 2:
                guard case .bytes(let range) = value,
                      let nested = nestedSlice(data, range: range) else { return }
                _ = parseNested(nested, depth: depth + 1) { nestedField, nestedValue in
                    if nestedField == 1, case .bytes(let stringRange) = nestedValue,
                       let string = bestEffortUTF8(nested, range: stringRange) {
                        cardID = string
                    }
                }
            case 154:
                guard case .bytes(let range) = value,
                      let ui = nestedSlice(data, range: range) else { return }
                decodeActionCardUI(
                    ui,
                    depth: depth + 1,
                    title: &title,
                    body: &body,
                    allowLabel: &allowLabel,
                    denyLabel: &denyLabel,
                    warningText: &warningText,
                    detailLabel: &detailLabel,
                    detailText: &detailText,
                    iconName: &iconName
                )
            case 166:
                guard case .bytes(let range) = value,
                      let metadata = nestedSlice(data, range: range) else { return }
                _ = parseNested(metadata, depth: depth + 1) { nestedField, nestedValue in
                    switch nestedField {
                    case 1:
                        if case .varint(let raw) = nestedValue {
                            actionKindCode = Int(clamping: raw)
                        }
                    case 2:
                        guard case .bytes(let pathRange) = nestedValue,
                              let pathMsg = nestedSlice(metadata, range: pathRange) else { return }
                        _ = parseNested(pathMsg, depth: depth + 2) { pathField, pathValue in
                            if pathField == 1, case .bytes(let stringRange) = pathValue,
                               let string = bestEffortUTF8(pathMsg, range: stringRange) {
                                targetPath = string
                            }
                        }
                    default:
                        break
                    }
                }
            default:
                break
            }
        }
        guard parsed else { return nil }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedID = cardID.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedID.isEmpty && trimmedTitle.isEmpty && trimmedBody.isEmpty {
            return nil
        }
        return DecodedActionCard(
            cardID: trimmedID,
            title: trimmedTitle,
            body: body,
            allowLabel: allowLabel.trimmingCharacters(in: .whitespacesAndNewlines),
            denyLabel: denyLabel.trimmingCharacters(in: .whitespacesAndNewlines),
            warningText: warningText,
            detailLabel: detailLabel,
            detailText: detailText,
            iconName: iconName,
            actionKindCode: actionKindCode,
            targetPath: targetPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    private static func decodeActionCardUI(
        _ data: Data,
        depth: Int,
        title: inout String,
        body: inout String,
        allowLabel: inout String,
        denyLabel: inout String,
        warningText: inout String?,
        detailLabel: inout String?,
        detailText: inout String?,
        iconName: inout String?
    ) {
        _ = parseNested(data, depth: depth) { field, value in
            switch field {
            case 2:
                if case .bytes(let range) = value, let string = bestEffortUTF8(data, range: range) {
                    title = string
                }
            case 3:
                if case .bytes(let range) = value, let string = bestEffortUTF8(data, range: range) {
                    body = string
                }
            case 7:
                guard case .bytes(let range) = value,
                      let button = nestedSlice(data, range: range) else { return }
                allowLabel = decodeActionCardButtonLabel(button, depth: depth + 1) ?? allowLabel
            case 9:
                guard case .bytes(let range) = value,
                      let button = nestedSlice(data, range: range) else { return }
                denyLabel = decodeActionCardButtonLabel(button, depth: depth + 1) ?? denyLabel
            case 11:
                if case .bytes(let range) = value, let string = bestEffortUTF8(data, range: range) {
                    let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
                    warningText = trimmed.isEmpty ? nil : string
                }
            case 12:
                guard case .bytes(let range) = value,
                      let box = nestedSlice(data, range: range) else { return }
                _ = parseNested(box, depth: depth + 1) { boxField, boxValue in
                    guard case .bytes(let stringRange) = boxValue,
                          let string = bestEffortUTF8(box, range: stringRange) else { return }
                    let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
                    if boxField == 2, !trimmed.isEmpty {
                        detailLabel = trimmed
                    } else if boxField == 3, !trimmed.isEmpty {
                        detailText = string
                    }
                }
            case 16:
                if case .bytes(let range) = value, let string = bestEffortUTF8(data, range: range) {
                    let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
                    iconName = trimmed.isEmpty ? nil : trimmed
                }
            default:
                break
            }
        }
    }

    private static func decodeActionCardButtonLabel(_ data: Data, depth: Int) -> String? {
        var primary = ""
        var fallback = ""
        _ = parseNested(data, depth: depth) { field, value in
            switch field {
            case 1:
                if case .bytes(let range) = value, let string = bestEffortUTF8(data, range: range) {
                    primary = string
                }
            case 2:
                guard case .bytes(let range) = value,
                      let nested = nestedSlice(data, range: range) else { return }
                _ = parseNested(nested, depth: depth + 1) { nestedField, nestedValue in
                    if nestedField == 4, case .bytes(let stringRange) = nestedValue,
                       let string = bestEffortUTF8(nested, range: stringRange) {
                        fallback = string
                    }
                }
            case 10:
                break
            default:
                break
            }
        }
        return firstNonEmpty([primary, fallback])
    }

    /// `BlockNode.f2` Images: `f1[]` Image.
    /// Image fields: 1 url, 2 description, 5 error_code, 7 image_type, 12 full_size_url, 13 width_px, 14 height_px.
    private static func decodeImagesBlock(
        _ data: Data,
        depth: Int,
        blockOrdinal: Int
    ) -> [DecodedGeneratedImage] {
        var images: [DecodedGeneratedImage] = []
        var itemIndex = 0
        _ = parseNested(data, depth: depth) { field, value in
            guard field == 1, case .bytes(let range) = value else { return }
            let currentIndex = itemIndex
            itemIndex += 1
            guard images.count < maxImages,
                  let imageData = nestedSlice(data, range: range) else { return }
            if let image = decodeImagesImage(
                imageData,
                depth: depth + 1,
                blockOrdinal: blockOrdinal,
                itemIndex: currentIndex
            ) {
                images = DecodedMediaSupport.mergeImages(images, [image])
            }
        }
        return images
    }

    private static func decodeImagesImage(
        _ data: Data,
        depth: Int,
        blockOrdinal: Int,
        itemIndex: Int
    ) -> DecodedGeneratedImage? {
        var url = ""
        var fullSizeURL = ""
        var description = ""
        var errorCode: UInt64 = 0
        var imageType: UInt64 = 0
        var widthPx: Int?
        var heightPx: Int?
        var inlineBytes: Data?
        let parsed = parseNested(data, depth: depth) { field, value in
            switch field {
            case 1:
                if case .bytes(let range) = value, let string = bestEffortUTF8(data, range: range) {
                    url = string
                }
            case 2:
                if case .bytes(let range) = value, let string = bestEffortUTF8(data, range: range) {
                    description = string
                }
            case 5:
                if case .varint(let raw) = value {
                    errorCode = raw
                }
            case 7:
                if case .varint(let raw) = value {
                    imageType = raw
                }
            case 12:
                if case .bytes(let range) = value, let string = bestEffortUTF8(data, range: range) {
                    fullSizeURL = string
                }
            case 13:
                if case .varint(let raw) = value {
                    widthPx = Int(clamping: raw)
                }
            case 14:
                if case .varint(let raw) = value {
                    heightPx = Int(clamping: raw)
                }
            default:
                if case .bytes(let range) = value,
                   let payload = nestedSlice(data, range: range),
                   inlineBytes == nil,
                   payload.count <= DecodedMediaSupport.maxImageBytes,
                   DecodedMediaSupport.sniffMIME(payload) != nil {
                    inlineBytes = payload
                }
            }
        }
        guard parsed else { return nil }
        if iconImageTypes.contains(imageType) { return nil }
        if errorCode != 0 { return nil }
        let validatedURL = DecodedMediaSupport.validatedHTTPURL(fullSizeURL)
            ?? DecodedMediaSupport.validatedHTTPURL(url)
        return DecodedMediaSupport.makeImage(
            url: validatedURL,
            data: inlineBytes,
            mimeType: nil,
            altText: description,
            widthPx: widthPx,
            heightPx: heightPx,
            blockSource: "f19.f2",
            blockOrdinal: blockOrdinal,
            itemIndex: itemIndex
        )
    }

    /// `BlockNode.f21` ImageGenerationBlock: `f1[]` GeneratedImage.
    /// GeneratedImage (Robin/Hydrofoil): 1 image_url, 2 download_url, 4 has_error, 5 is_pending,
    /// 12 image_metadata, 14 image_size. GeneratedImageMetadata.f2 = prompt. ImageSize: 1 width, 2 height.
    private static func decodeImageGenerationBlock(
        _ data: Data,
        depth: Int,
        blockOrdinal: Int
    ) -> [DecodedGeneratedImage] {
        var images: [DecodedGeneratedImage] = []
        var itemIndex = 0
        _ = parseNested(data, depth: depth) { field, value in
            guard field == 1, case .bytes(let range) = value else { return }
            let currentIndex = itemIndex
            itemIndex += 1
            guard images.count < maxImages,
                  let imageData = nestedSlice(data, range: range) else { return }
            if let image = decodeGeneratedImage(
                imageData,
                depth: depth + 1,
                blockOrdinal: blockOrdinal,
                itemIndex: currentIndex
            ) {
                images = DecodedMediaSupport.mergeImages(images, [image])
            }
        }
        return images
    }

    private static func decodeGeneratedImage(
        _ data: Data,
        depth: Int,
        blockOrdinal: Int,
        itemIndex: Int
    ) -> DecodedGeneratedImage? {
        var imageURL = ""
        var downloadURL = ""
        var hasError = false
        var isPending = false
        var prompt = ""
        var widthPx: Int?
        var heightPx: Int?
        var inlineBytes: Data?
        let parsed = parseNested(data, depth: depth) { field, value in
            switch field {
            case 1:
                if case .bytes(let range) = value, let string = bestEffortUTF8(data, range: range) {
                    imageURL = string
                }
            case 2:
                if case .bytes(let range) = value, let string = bestEffortUTF8(data, range: range) {
                    downloadURL = string
                }
            case 4:
                if case .varint(let raw) = value {
                    hasError = raw != 0
                }
            case 5:
                if case .varint(let raw) = value {
                    isPending = raw != 0
                }
            case 12:
                if case .bytes(let range) = value,
                   let metadata = nestedSlice(data, range: range) {
                    prompt = decodeGeneratedImagePrompt(metadata, depth: depth + 1) ?? prompt
                }
            case 14:
                if case .bytes(let range) = value,
                   let size = nestedSlice(data, range: range) {
                    let dims = decodeImageSize(size, depth: depth + 1)
                    widthPx = dims.width ?? widthPx
                    heightPx = dims.height ?? heightPx
                }
            default:
                if case .bytes(let range) = value,
                   let payload = nestedSlice(data, range: range),
                   inlineBytes == nil,
                   payload.count <= DecodedMediaSupport.maxImageBytes,
                   DecodedMediaSupport.sniffMIME(payload) != nil {
                    inlineBytes = payload
                }
            }
        }
        guard parsed else { return nil }
        if isPending || hasError { return nil }
        let validatedURL = DecodedMediaSupport.validatedHTTPURL(downloadURL)
            ?? DecodedMediaSupport.validatedHTTPURL(imageURL)
        return DecodedMediaSupport.makeImage(
            url: validatedURL,
            data: inlineBytes,
            mimeType: nil,
            altText: prompt,
            widthPx: widthPx,
            heightPx: heightPx,
            blockSource: "f19.f21",
            blockOrdinal: blockOrdinal,
            itemIndex: itemIndex
        )
    }

    private static func decodeGeneratedImagePrompt(_ data: Data, depth: Int) -> String? {
        var prompt = ""
        let parsed = parseNested(data, depth: depth) { field, value in
            if field == 2, case .bytes(let range) = value, let string = bestEffortUTF8(data, range: range) {
                prompt = string
            }
        }
        guard parsed else { return nil }
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func decodeImageSize(_ data: Data, depth: Int) -> (width: Int?, height: Int?) {
        var width: Int?
        var height: Int?
        _ = parseNested(data, depth: depth) { field, value in
            if field == 1, case .varint(let raw) = value {
                width = Int(clamping: raw)
            }
            if field == 2, case .varint(let raw) = value {
                height = Int(clamping: raw)
            }
        }
        return (width, height)
    }

    private static func decodeThinkingState(_ data: Data, depth: Int) -> ParsedThinkingState? {
        var result = ParsedThinkingState()
        var stepCount = 0
        let ok = parseNested(data, depth: depth) { field, value in
            guard case .bytes(let range) = value else { return }
            switch field {
            case 1, 2, 4:
                if let line = bestEffortUTF8(data, range: range),
                   result.liveStatusLines.count < maxThoughtLines {
                    result.liveStatusLines.append(cappedThoughtLine(line))
                }
            case 7:
                guard let thoughts = nestedSlice(data, range: range) else { return }
                var stepLines: [String] = []
                let parsedThoughts = parseNested(thoughts, depth: depth + 1) { stepField, stepValue in
                    guard stepField == 3, case .bytes(let stepRange) = stepValue else { return }
                    guard stepCount < maxThoughtSteps,
                          let step = nestedSlice(thoughts, range: stepRange) else { return }
                    stepCount += 1
                    var header = ""
                    var body = ""
                    var toolHeader = ""
                    var toolName = ""
                    let parsedStep = parseNested(step, depth: depth + 2) { field, value in
                        if field == 6, case .bytes(let range) = value,
                           let detail = nestedSlice(step, range: range) {
                            result.searchSources = DecodedMediaSupport.mergeWebSources(
                                result.searchSources,
                                decodeSearchStepSources(detail, depth: depth + 3)
                            )
                            return
                        }
                        guard case .bytes(let range) = value,
                              let string = bestEffortUTF8(step, range: range) else { return }
                        switch field {
                        case 1: header = string
                        case 2: body = string
                        case 3: toolHeader = string
                        case 4: toolName = string
                        default: break
                        }
                    }
                    if parsedStep {
                        for candidate in [header, toolHeader, toolName, body]
                            where !candidate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            stepLines.append(cappedThoughtLine(candidate))
                        }
                    }
                }
                if parsedThoughts {
                    for line in stepLines where result.stepLines.count < maxThoughtLines {
                        result.stepLines.append(line)
                    }
                }
            default:
                break
            }
        }
        return ok ? result : nil
    }

    private static func decodeRemyProcessingState(
        _ data: Data,
        depth: Int,
        decodeDisplay: Bool
    ) -> ParsedRemyState? {
        var result = ParsedRemyState()
        let ok = parseNested(data, depth: depth) { field, value in
            switch field {
            case 1:
                // Always decode f1 so an existing `callID` update is not dropped past
                // the display cap. The row-level accumulator decides whether to add
                // new identities or only merge updates into tracked ones.
                guard case .bytes(let range) = value,
                      let call = nestedSlice(data, range: range) else { return }
                if let decoded = decodeRemyToolCall(call, depth: depth + 1) {
                    result.toolCalls.append(decoded)
                }
            case 4:
                guard decodeDisplay else { return }
                guard case .bytes(let range) = value,
                      let line = bestEffortUTF8(data, range: range) else { return }
                if result.lines.count < maxThoughtLines {
                    result.lines.append(line)
                }
            case 5:
                guard case .bytes(let range) = value,
                      let goal = nestedSlice(data, range: range) else { return }
                var status: RemyGoalStatus?
                let parsed = parseNested(goal, depth: depth + 1) { field, value in
                    if field == 1, case .varint(let raw) = value {
                        status = RemyGoalStatus(raw: raw)
                    }
                }
                if parsed, let status {
                    result.goalStatus = status
                }
            case 6:
                guard decodeDisplay else { return }
                guard case .bytes(let range) = value,
                      let summary = nestedSlice(data, range: range) else { return }
                var text = ""
                var milestones: [String] = []
                let parsed = parseNested(summary, depth: depth + 1) { field, value in
                    guard case .bytes(let range) = value else { return }
                    switch field {
                    case 1:
                        if let string = bestEffortUTF8(summary, range: range) {
                            text = string
                        }
                    case 5:
                        guard milestones.count < maxMilestones,
                              let milestone = nestedSlice(summary, range: range) else { return }
                        var milestoneSummary = ""
                        let parsedMilestone = parseNested(milestone, depth: depth + 2) { field, value in
                            if field == 3, case .bytes(let range) = value,
                               let string = bestEffortUTF8(milestone, range: range) {
                                milestoneSummary = string
                            }
                        }
                        if parsedMilestone {
                            milestones.append(milestoneSummary)
                        }
                    default:
                        break
                    }
                }
                if parsed {
                    let nonEmptyMilestones = milestones.filter {
                        !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    }
                    if !nonEmptyMilestones.isEmpty {
                        for line in nonEmptyMilestones where result.lines.count < maxThoughtLines {
                            result.lines.append(line)
                        }
                    } else if !text.isEmpty,
                              result.lines.count < maxThoughtLines {
                        result.lines.append(text)
                    }
                }
            case 10:
                guard decodeDisplay else { return }
                guard case .bytes(let range) = value,
                      let line = bestEffortUTF8(data, range: range) else { return }
                if result.lines.count < maxThoughtLines {
                    result.lines.append(line)
                }
            case 12:
                guard case .bytes(let range) = value,
                      let update = nestedSlice(data, range: range) else { return }
                var state: UInt64?
                let parsedUpdate = parseNested(update, depth: depth + 1) { field, value in
                    guard field == 2, case .bytes(let range) = value,
                          let actuation = nestedSlice(update, range: range) else { return }
                    var candidate: UInt64?
                    let parsedActuation = parseNested(actuation, depth: depth + 2) { field, value in
                        if field == 1, case .varint(let raw) = value {
                            candidate = raw
                        }
                    }
                    if parsedActuation, let candidate {
                        state = candidate
                    }
                }
                if parsedUpdate, let state {
                    result.browserActuationState = state
                }
            case 14:
                if case .varint(let raw) = value, raw != 0 {
                    result.taskComplete = true
                }
            default:
                break
            }
        }
        return ok ? result : nil
    }

    /// RemyToolCall: 1 explanation, 2 summary, 3 action, 4 tool_call_type, 5 name,
    /// 9 tool_execution_id, 10 tool_call_id, 11 source_urls, 12 phase_id.
    private static func decodeRemyToolCall(_ data: Data, depth: Int) -> DecodedToolCall? {
        var explanation = ""
        var summary = ""
        var action = ""
        var toolCallType = 0
        var name = ""
        var toolExecutionId = ""
        var toolCallId = ""
        var sourceURLs: [String] = []
        var phaseId = ""
        var permissionNamespace: String?
        var permissionName: String?
        let parsed = parseNested(data, depth: depth) { field, value in
            switch field {
            case 1:
                if case .bytes(let range) = value, let string = bestEffortUTF8(data, range: range) {
                    explanation = string
                }
            case 2:
                if case .bytes(let range) = value, let string = bestEffortUTF8(data, range: range) {
                    summary = string
                }
            case 3:
                if case .bytes(let range) = value, let string = bestEffortUTF8(data, range: range) {
                    action = string
                }
            case 4:
                if case .varint(let raw) = value {
                    toolCallType = Int(clamping: raw)
                }
            case 5:
                if case .bytes(let range) = value, let string = bestEffortUTF8(data, range: range) {
                    name = string
                }
            case 9:
                if case .bytes(let range) = value, let string = bestEffortUTF8(data, range: range) {
                    toolExecutionId = string
                }
            case 10:
                if case .bytes(let range) = value, let string = bestEffortUTF8(data, range: range) {
                    toolCallId = string
                }
            case 11:
                if case .bytes(let range) = value, let string = bestEffortUTF8(data, range: range) {
                    let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { sourceURLs.append(trimmed) }
                }
            case 8:
                guard case .bytes(let range) = value,
                      let permission = nestedSlice(data, range: range) else { return }
                _ = parseNested(permission, depth: depth + 1) { permField, permValue in
                    guard permField == 1, case .bytes(let innerRange) = permValue,
                          let inner = nestedSlice(permission, range: innerRange) else { return }
                    _ = parseNested(inner, depth: depth + 2) { innerField, innerValue in
                        guard case .bytes(let stringRange) = innerValue,
                              let string = bestEffortUTF8(inner, range: stringRange) else { return }
                        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        if innerField == 1 {
                            permissionNamespace = trimmed
                        } else if innerField == 2 {
                            permissionName = trimmed
                        }
                    }
                }
            case 12:
                if case .bytes(let range) = value, let string = bestEffortUTF8(data, range: range) {
                    phaseId = string
                }
            default:
                break
            }
        }
        guard parsed else { return nil }
        let call = DecodedToolCall(
            toolCallId: toolCallId.trimmingCharacters(in: .whitespacesAndNewlines),
            toolExecutionId: toolExecutionId.trimmingCharacters(in: .whitespacesAndNewlines),
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            summary: summary.trimmingCharacters(in: .whitespacesAndNewlines),
            explanation: explanation.trimmingCharacters(in: .whitespacesAndNewlines),
            action: action.trimmingCharacters(in: .whitespacesAndNewlines),
            toolCallType: toolCallType,
            sourceURLs: sourceURLs,
            phaseId: phaseId.trimmingCharacters(in: .whitespacesAndNewlines),
            permissionNamespace: permissionNamespace,
            permissionName: permissionName
        )
        if call.toolCallId.isEmpty && call.toolExecutionId.isEmpty
            && call.name.isEmpty && call.summary.isEmpty
            && call.explanation.isEmpty && call.action.isEmpty
            && (call.permissionNamespace ?? "").isEmpty && (call.permissionName ?? "").isEmpty {
            return nil
        }
        return call
    }

    private static func wireMeta(_ value: ProtobufWireValue) -> (wireType: UInt64, byteSize: Int) {
        switch value {
        case .varint:
            return (0, 0)
        case .fixed64:
            return (1, 8)
        case .bytes(let range):
            return (2, range.count)
        case .fixed32:
            return (5, 4)
        }
    }

    /// `BlockNode.f52` follow-up suggestion chips.
    private static func decodeFollowUpSuggestions(_ data: Data, depth: Int) -> DecodedFollowUpSuggestions? {
        var items: [DecodedSuggestionItem] = []
        var question = ""
        var header = ""
        var isMultiSelect = false
        let parsed = parseNested(data, depth: depth) { field, value in
            switch field {
            case 1:
                guard items.count < DecodedMediaSupport.maxFollowUpItems else { return }
                guard case .bytes(let range) = value else { return }
                if let nested = nestedSlice(data, range: range),
                   let item = decodeSuggestionItem(nested, depth: depth + 1) {
                    items.append(item)
                } else if let string = bestEffortUTF8(data, range: range) {
                    let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        items.append(DecodedSuggestionItem(label: trimmed, prompt: trimmed, description: ""))
                    }
                }
            case 2:
                if case .bytes(let range) = value, let string = bestEffortUTF8(data, range: range) {
                    question = string
                }
            case 3:
                if case .bytes(let range) = value, let nested = nestedSlice(data, range: range) {
                    _ = parseNested(nested, depth: depth + 1) { nestedField, nestedValue in
                        if nestedField == 1, case .bytes(let stringRange) = nestedValue,
                           let string = bestEffortUTF8(nested, range: stringRange) {
                            header = string
                        }
                    }
                    if header.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       let string = bestEffortUTF8(data, range: range) {
                        header = string
                    }
                }
            case 4:
                if case .varint(let raw) = value {
                    isMultiSelect = raw != 0
                }
            default:
                break
            }
        }
        guard parsed else { return nil }
        let trimmedHeader = firstNonEmpty([header, question]) ?? ""
        let suggestions = DecodedFollowUpSuggestions(
            header: trimmedHeader.trimmingCharacters(in: .whitespacesAndNewlines),
            items: items,
            isMultiSelect: isMultiSelect,
            dedupKey: ""
        )
        guard !suggestions.isEmpty else { return nil }
        var keyed = suggestions
        keyed.dedupKey = DecodedMediaSupport.followUpDedupKey(keyed)
        return keyed
    }

    private static func decodeSuggestionItem(_ data: Data, depth: Int) -> DecodedSuggestionItem? {
        var label = ""
        var prompt = ""
        var description = ""
        let parsed = parseNested(data, depth: depth) { field, value in
            switch field {
            case 1:
                if case .bytes(let range) = value, let nested = nestedSlice(data, range: range) {
                    _ = parseNested(nested, depth: depth + 1) { nestedField, nestedValue in
                        if nestedField == 1, case .bytes(let stringRange) = nestedValue,
                           let string = bestEffortUTF8(nested, range: stringRange) {
                            label = string
                        }
                    }
                    if label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       let string = bestEffortUTF8(data, range: range) {
                        label = string
                    }
                }
            case 2:
                if case .bytes(let range) = value, let string = bestEffortUTF8(data, range: range) {
                    prompt = string
                }
            case 3:
                if case .bytes(let range) = value, let string = bestEffortUTF8(data, range: range) {
                    description = string
                }
            default:
                break
            }
        }
        guard parsed else { return nil }
        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedDescription = description.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedLabel.isEmpty && trimmedPrompt.isEmpty && trimmedDescription.isEmpty {
            return nil
        }
        return DecodedSuggestionItem(
            label: trimmedLabel.isEmpty ? trimmedPrompt : trimmedLabel,
            prompt: trimmedPrompt,
            description: trimmedDescription
        )
    }

    /// `BlockNode.f61` canvas / document artifact.
    private static func decodeDocumentArtifact(_ data: Data, depth: Int) -> DecodedDocumentArtifact? {
        var title = ""
        var inlineContent = ""
        var statusCode: UInt64?
        var artifactID = ""
        var jsonData = ""
        var category = ""
        let parsed = parseNested(data, depth: depth) { field, value in
            switch field {
            case 1:
                if case .bytes(let range) = value, let string = bestEffortUTF8(data, range: range) {
                    title = string
                }
            case 2:
                guard case .bytes(let range) = value,
                      let nested = nestedSlice(data, range: range) else { return }
                _ = parseNested(nested, depth: depth + 1) { nestedField, nestedValue in
                    switch nestedField {
                    case 1:
                        if case .bytes(let stringRange) = nestedValue,
                           let string = bestEffortUTF8(nested, range: stringRange) {
                            inlineContent = string
                        }
                    case 3:
                        if case .varint(let raw) = nestedValue {
                            statusCode = raw
                        }
                    case 8:
                        if case .bytes(let stringRange) = nestedValue,
                           let string = bestEffortUTF8(nested, range: stringRange) {
                            artifactID = string
                        }
                    default:
                        break
                    }
                }
            case 3:
                if case .bytes(let range) = value, let string = bestEffortUTF8(data, range: range) {
                    jsonData = string
                }
            case 4:
                guard case .bytes(let range) = value,
                      let nested = nestedSlice(data, range: range) else { return }
                _ = parseNested(nested, depth: depth + 1) { nestedField, nestedValue in
                    if nestedField == 1, case .bytes(let stringRange) = nestedValue,
                       let string = bestEffortUTF8(nested, range: stringRange) {
                        category = string
                    }
                }
            default:
                break
            }
        }
        guard parsed else { return nil }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedID = artifactID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCategory = category.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedTitle.isEmpty && trimmedID.isEmpty && inlineContent.isEmpty {
            return nil
        }
        let byteCount = inlineContent.utf8.count
        return DecodedDocumentArtifact(
            artifactID: trimmedID,
            title: trimmedTitle,
            category: trimmedCategory,
            inlineContent: inlineContent,
            contentByteCount: byteCount,
            isHTML: DecodedMediaSupport.looksLikeHTML(inlineContent),
            statusCode: statusCode,
            hasJSONData: !jsonData.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            dedupKey: DecodedMediaSupport.documentArtifactDedupKey(
                artifactID: trimmedID,
                title: trimmedTitle,
                inlineContent: inlineContent
            )
        )
    }

    /// `BlockNode.f62` Canvas artifact stub (paired with top-level `f38` payload when present).
    /// Empirical shape (`pk=508`): `f1` artifact ID/filename, `f2` title, `f3` varint status.
    private static func decodeCanvasArtifactStub(_ data: Data, depth: Int) -> DecodedDocumentArtifact? {
        var artifactID = ""
        var title = ""
        var statusCode: UInt64?
        let parsed = parseNested(data, depth: depth) { field, value in
            switch field {
            case 1:
                if case .bytes(let range) = value, let string = bestEffortUTF8(data, range: range) {
                    artifactID = string
                }
            case 2:
                if case .bytes(let range) = value, let string = bestEffortUTF8(data, range: range) {
                    title = string
                }
            case 3:
                if case .varint(let raw) = value {
                    statusCode = raw
                }
            default:
                break
            }
        }
        guard parsed else { return nil }
        let trimmedID = artifactID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedID.isEmpty && trimmedTitle.isEmpty {
            return nil
        }
        let extHint = DecodedMediaSupport.extensionFromFilename(trimmedID)
        let loweredExt = extHint?.lowercased()
        return DecodedDocumentArtifact(
            artifactID: trimmedID,
            title: trimmedTitle,
            category: "",
            inlineContent: "",
            contentByteCount: 0,
            isHTML: loweredExt == "html" || loweredExt == "htm",
            statusCode: statusCode,
            hasJSONData: false,
            dedupKey: DecodedMediaSupport.documentArtifactDedupKey(
                artifactID: trimmedID,
                title: trimmedTitle,
                inlineContent: ""
            ),
            fileExtension: extHint,
            externalURL: nil
        )
    }

    /// Top-level `f38` Canvas artifact (repeated; empirical shape from `pk=508`):
    /// `f1.f1` artifact ID/filename, `f1.f2` status varint, `f1.f13` language/extension hint,
    /// `f3.f1.f5.f1` raw source payload (preferred over fenced markdown `f4`/`f15`),
    /// `f3.f1.f5.f2` raw language hint, `f6` title, `f7` external Canvas URL.
    private static func decodeCanvasArtifact(_ data: Data, depth: Int) -> DecodedDocumentArtifact? {
        var artifactID = ""
        var metaStatus: UInt64?
        var topStatus: UInt64?
        var metaLang = ""
        var rawSource = ""
        var rawLang = ""
        var fencedF4 = ""
        var fencedF15 = ""
        var title = ""
        var externalURL = ""

        let parsed = parseNested(data, depth: depth) { field, value in
            switch field {
            case 1:
                guard case .bytes(let range) = value,
                      let meta = nestedSlice(data, range: range) else { return }
                _ = parseNested(meta, depth: depth + 1) { metaField, metaValue in
                    switch metaField {
                    case 1:
                        if case .bytes(let stringRange) = metaValue,
                           let string = bestEffortUTF8(meta, range: stringRange) {
                            artifactID = string
                        }
                    case 2:
                        if case .varint(let raw) = metaValue {
                            metaStatus = raw
                        }
                    case 13:
                        if case .bytes(let stringRange) = metaValue,
                           let string = bestEffortUTF8(meta, range: stringRange) {
                            metaLang = string
                        }
                    default:
                        break
                    }
                }
            case 2:
                if case .varint(let raw) = value {
                    topStatus = raw
                }
            case 3:
                guard case .bytes(let range) = value,
                      let f3 = nestedSlice(data, range: range) else { return }
                _ = parseNested(f3, depth: depth + 1) { f3Field, f3Value in
                    guard f3Field == 1, case .bytes(let innerRange) = f3Value,
                          let f3f1 = nestedSlice(f3, range: innerRange) else { return }
                    _ = parseNested(f3f1, depth: depth + 2) { innerField, innerValue in
                        guard innerField == 5, case .bytes(let payloadRange) = innerValue,
                              let f3f1f5 = nestedSlice(f3f1, range: payloadRange) else { return }
                        _ = parseNested(f3f1f5, depth: depth + 3) { pField, pValue in
                            guard case .bytes(let stringRange) = pValue,
                                  let string = bestEffortUTF8(f3f1f5, range: stringRange) else { return }
                            if pField == 1 {
                                rawSource = string
                            } else if pField == 2 {
                                rawLang = string
                            }
                        }
                    }
                }
            case 4:
                if case .bytes(let range) = value, let string = bestEffortUTF8(data, range: range) {
                    fencedF4 = string
                }
            case 6:
                if case .bytes(let range) = value, let string = bestEffortUTF8(data, range: range) {
                    title = string
                }
            case 7:
                if case .bytes(let range) = value, let string = bestEffortUTF8(data, range: range) {
                    externalURL = string
                }
            case 15:
                if case .bytes(let range) = value, let string = bestEffortUTF8(data, range: range) {
                    fencedF15 = string
                }
            default:
                break
            }
        }
        guard parsed else { return nil }
        rawSource = rawSource.trimmingCharacters(in: .whitespacesAndNewlines)

        // Prefer raw source from f3.f1.f5.f1. Only fall back to f4/f15 with outer code fences stripped.
        let content: String
        var fenceLang: String? = nil
        if !rawSource.isEmpty {
            content = rawSource
        } else if !fencedF4.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let stripped = DecodedMediaSupport.stripOuterCodeFence(fencedF4)
            content = stripped.content
            fenceLang = stripped.language
        } else if !fencedF15.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let stripped = DecodedMediaSupport.stripOuterCodeFence(fencedF15)
            content = stripped.content
            fenceLang = stripped.language
        } else {
            content = ""
        }

        let trimmedID = artifactID.trimmingCharacters(in: .whitespacesAndNewlines)
        let validatedURL = DecodedMediaSupport.validatedHTTPURL(externalURL)
        let extHint = DecodedMediaSupport.firstNonEmpty([
            metaLang,
            rawLang,
            fenceLang ?? "",
            DecodedMediaSupport.extensionFromFilename(trimmedID) ?? "",
        ])
        let trimmedTitle = DecodedMediaSupport.firstNonEmpty([title, trimmedID]) ?? ""
        if trimmedID.isEmpty && trimmedTitle.isEmpty && content.isEmpty && validatedURL == nil {
            return nil
        }
        let loweredExt = extHint?.lowercased()
        let isHTML = DecodedMediaSupport.looksLikeHTML(content)
            || loweredExt == "html"
            || loweredExt == "htm"
        return DecodedDocumentArtifact(
            artifactID: trimmedID,
            title: trimmedTitle,
            category: "",
            inlineContent: content,
            contentByteCount: content.utf8.count,
            isHTML: isHTML,
            statusCode: metaStatus ?? topStatus,
            hasJSONData: false,
            dedupKey: DecodedMediaSupport.documentArtifactDedupKey(
                artifactID: trimmedID,
                title: trimmedTitle,
                inlineContent: content
            ),
            fileExtension: extHint,
            externalURL: validatedURL
        )
    }

    /// Top-level `f22` web / source citation.
    private static func decodeWebSource(_ data: Data, depth: Int) -> DecodedWebSource? {
        var sourceID = ""
        var siteName = ""
        var title = ""
        var url = ""
        var hasAttachment = false
        var domain = ""
        var dedupeID = ""
        let parsed = parseNested(data, depth: depth) { field, value in
            switch field {
            case 1:
                if case .bytes(let range) = value, let string = bestEffortUTF8(data, range: range) {
                    sourceID = string
                }
            case 3:
                if case .bytes(let range) = value, let string = bestEffortUTF8(data, range: range) {
                    siteName = string
                }
            case 5:
                if case .bytes(let range) = value, let string = bestEffortUTF8(data, range: range) {
                    title = string
                }
            case 8:
                guard case .bytes(let range) = value,
                      let nested = nestedSlice(data, range: range) else { return }
                _ = parseNested(nested, depth: depth + 1) { nestedField, nestedValue in
                    if nestedField == 1, case .bytes(let stringRange) = nestedValue,
                       let string = bestEffortUTF8(nested, range: stringRange) {
                        url = string
                    }
                }
            case 10:
                hasAttachment = true
            case 14:
                guard case .bytes(let range) = value,
                      let nested = nestedSlice(data, range: range) else { return }
                _ = parseNested(nested, depth: depth + 1) { nestedField, nestedValue in
                    if nestedField == 1, case .bytes(let stringRange) = nestedValue,
                       let string = bestEffortUTF8(nested, range: stringRange) {
                        domain = string
                    }
                }
            case 21:
                if case .bytes(let range) = value, let string = bestEffortUTF8(data, range: range) {
                    dedupeID = string
                }
            default:
                break
            }
        }
        guard parsed else { return nil }
        let cleaned = DecodedMediaSupport.validatedWebURL(url)
        if hasAttachment && (cleaned == nil || cleaned?.isEmpty == true) {
            return nil
        }
        guard let cleaned else { return nil }
        let trimmedDedupe = dedupeID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSourceID = sourceID.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = !trimmedDedupe.isEmpty
            ? trimmedDedupe
            : (!trimmedSourceID.isEmpty ? trimmedSourceID : DecodedMediaSupport.normalizedWebURL(cleaned))
        return DecodedWebSource(
            title: title.trimmingCharacters(in: .whitespacesAndNewlines),
            url: cleaned,
            siteName: siteName.trimmingCharacters(in: .whitespacesAndNewlines),
            domain: domain.trimmingCharacters(in: .whitespacesAndNewlines),
            dedupKey: key
        )
    }

    /// `f21.f7.f3.f6` Google Search step entries: `f2` URL, `f3` title.
    private static func decodeSearchStepSources(_ data: Data, depth: Int) -> [DecodedWebSource] {
        var url = ""
        var title = ""
        var nestedHits: [DecodedWebSource] = []
        let parsed = parseNested(data, depth: depth) { field, value in
            switch field {
            case 2:
                if case .bytes(let range) = value, let string = bestEffortUTF8(data, range: range) {
                    url = string
                }
            case 3:
                if case .bytes(let range) = value, let string = bestEffortUTF8(data, range: range) {
                    title = string
                }
            case 1:
                guard case .bytes(let range) = value,
                      let nested = nestedSlice(data, range: range) else { return }
                nestedHits.append(contentsOf: decodeSearchStepSources(nested, depth: depth + 1))
            default:
                break
            }
        }
        guard parsed else { return [] }
        if let cleaned = DecodedMediaSupport.validatedWebURL(url) {
            return [
                DecodedWebSource(
                    title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                    url: cleaned,
                    siteName: "",
                    domain: "",
                    dedupKey: DecodedMediaSupport.normalizedWebURL(cleaned)
                )
            ]
        }
        return nestedHits
    }

    @discardableResult
    private static func parseNested(
        _ slice: Data,
        depth: Int,
        maxFields: Int = maxNestedFields,
        _ visitor: (_ fieldNumber: UInt64, _ value: ProtobufWireValue) -> Void
    ) -> Bool {
        guard depth <= maxNestedDepth else { return false }
        var seen = 0
        do {
            try ProtobufWireReader.parse(slice) { fieldNumber, value in
                seen += 1
                if seen > maxFields {
                    throw NestingLimit.reached
                }
                visitor(fieldNumber, value)
            }
            return true
        } catch NestingLimit.reached {
            return true
        } catch {
            return false
        }
    }

    private static func mergeThoughtLines(
        _ candidates: [String],
        into lines: inout [String],
        seen: inout Set<String>
    ) {
        for candidate in candidates {
            guard lines.count < maxThoughtLines else { return }
            let trimmed = cappedThoughtLine(candidate)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            lines.append(trimmed)
        }
    }

    /// Preserve `f31` status strings verbatim and in order. Structural bounds only.
    private static func appendRemyStatusLines(_ candidates: [String], into lines: inout [String]) {
        for candidate in candidates {
            guard lines.count < maxThoughtLines else { return }
            lines.append(candidate)
        }
    }

    private static func cappedThoughtLine(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxThoughtLineChars else { return trimmed }
        return String(trimmed.prefix(maxThoughtLineChars))
    }

    private static func sanitizeModelName(_ raw: String) -> String {
        var cleaned = ""
        cleaned.reserveCapacity(min(raw.count, 128))
        for scalar in raw.unicodeScalars {
            if scalar == "\n" || scalar == "\r" || CharacterSet.controlCharacters.contains(scalar) {
                continue
            }
            cleaned.unicodeScalars.append(scalar)
            if cleaned.count >= 128 {
                break
            }
        }
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func firstNonEmpty(_ candidates: [String]) -> String? {
        for candidate in candidates
            where !candidate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return candidate
        }
        return nil
    }

    private static func nestedSlice(
        _ data: Data,
        base: Data.Index,
        range: Range<Int>
    ) -> Data? {
        let lower = base + range.lowerBound
        let upper = base + range.upperBound
        guard lower >= data.startIndex, upper <= data.endIndex, lower <= upper else {
            return nil
        }
        return data[lower..<upper]
    }

    private static func nestedSlice(_ slice: Data, range: Range<Int>) -> Data? {
        let lower = slice.startIndex + range.lowerBound
        let upper = slice.startIndex + range.upperBound
        guard lower >= slice.startIndex, upper <= slice.endIndex, lower <= upper else {
            return nil
        }
        return slice[lower..<upper]
    }

    private static func bestEffortUTF8(
        _ data: Data,
        base: Data.Index,
        range: Range<Int>
    ) -> String? {
        let lower = base + range.lowerBound
        let upper = base + range.upperBound
        guard lower >= data.startIndex, upper <= data.endIndex, lower <= upper else {
            return nil
        }
        return String(data: data[lower..<upper], encoding: .utf8)
    }

    private static func bestEffortUTF8(_ slice: Data, range: Range<Int>) -> String? {
        bestEffortUTF8(slice, base: slice.startIndex, range: range)
    }

    static func encodeForTesting(
        messageUUID: String,
        sender: UInt64 = 2,
        text: String,
        chatUUID: String,
        extraVarints: [UInt64: UInt64] = [:],
        activityBlocks: Int = 0,
        timestamp: UInt64? = nil,
        role: ChatMessageRole? = nil,
        segmentType: ChatMessageSegmentType? = nil,
        completenessState: ChatMessageCompletenessState? = nil,
        abortReason: ChatMessageAbortReason? = nil,
        wasStopped: Bool? = nil,
        deliveryStatus: ChatMessageDeliveryStatus? = nil,
        messageTree: Data? = nil,
        thinkingStates: [Data] = [],
        remyProcessingStates: [Data] = [],
        webSources: [Data] = [],
        modelAttributionName: String? = nil,
        modelDisplayName: String? = nil,
        turnPairUserUUID: String? = nil,
        turnPairAssistantUUID: String? = nil,
        canvasArtifacts: [Data] = []
    ) -> Data {
        var data = Data()
        ProtobufWireWriter.appendString(1, messageUUID, to: &data)
        ProtobufWireWriter.appendVarintField(2, sender, to: &data)
        ProtobufWireWriter.appendString(3, text, to: &data)
        ProtobufWireWriter.appendString(5, chatUUID, to: &data)
        if let deliveryStatus {
            ProtobufWireWriter.appendBytes(9, encodeDeliveryStatusForTesting(deliveryStatus), to: &data)
        }
        if let role {
            ProtobufWireWriter.appendVarintField(10, role.rawValue, to: &data)
        }
        if let timestamp {
            ProtobufWireWriter.appendVarintField(13, timestamp, to: &data)
        }
        if let segmentType {
            ProtobufWireWriter.appendVarintField(16, segmentType.rawValue, to: &data)
        }
        if let messageTree {
            ProtobufWireWriter.appendBytes(19, messageTree, to: &data)
        }
        for state in thinkingStates {
            ProtobufWireWriter.appendBytes(21, state, to: &data)
        }
        for source in webSources {
            ProtobufWireWriter.appendBytes(22, source, to: &data)
        }
        if turnPairUserUUID != nil || turnPairAssistantUUID != nil {
            var pair = Data()
            if let turnPairUserUUID {
                ProtobufWireWriter.appendString(1, turnPairUserUUID, to: &pair)
            }
            if let turnPairAssistantUUID {
                ProtobufWireWriter.appendString(2, turnPairAssistantUUID, to: &pair)
            }
            ProtobufWireWriter.appendBytes(26, pair, to: &data)
        }
        if let modelAttributionName {
            ProtobufWireWriter.appendString(28, modelAttributionName, to: &data)
        }
        if let wasStopped {
            ProtobufWireWriter.appendVarintField(29, wasStopped ? 1 : 0, to: &data)
        }
        for state in remyProcessingStates {
            ProtobufWireWriter.appendBytes(31, state, to: &data)
        }
        if let completenessState {
            ProtobufWireWriter.appendVarintField(32, completenessState.rawValue, to: &data)
        }
        for canvas in canvasArtifacts {
            ProtobufWireWriter.appendBytes(38, canvas, to: &data)
        }
        if let abortReason {
            ProtobufWireWriter.appendVarintField(41, abortReason.rawValue, to: &data)
        }
        if let modelDisplayName {
            ProtobufWireWriter.appendString(47, modelDisplayName, to: &data)
        }
        for fieldNumber in extraVarints.keys.sorted() {
            ProtobufWireWriter.appendVarintField(fieldNumber, extraVarints[fieldNumber] ?? 0, to: &data)
        }
        for _ in 0..<max(0, activityBlocks) {
            ProtobufWireWriter.appendBytes(31, Data(), to: &data)
        }
        return data
    }

    static func encodeDeliveryStatusForTesting(_ status: ChatMessageDeliveryStatus) -> Data {
        var data = Data()
        switch status {
        case .unspecified:
            break
        case .pending(let retryCount):
            var pending = Data()
            ProtobufWireWriter.appendVarintField(1, UInt64(max(0, retryCount)), to: &pending)
            ProtobufWireWriter.appendBytes(1, pending, to: &data)
        case .delivered(let messageIndex):
            var delivered = Data()
            ProtobufWireWriter.appendVarintField(1, UInt64(max(0, messageIndex)), to: &delivered)
            ProtobufWireWriter.appendBytes(2, delivered, to: &data)
        case .failed(let message, let retryable, let isAuthError):
            var failed = Data()
            ProtobufWireWriter.appendString(1, message, to: &failed)
            ProtobufWireWriter.appendVarintField(2, retryable ? 1 : 0, to: &failed)
            ProtobufWireWriter.appendVarintField(4, isAuthError ? 1 : 0, to: &failed)
            ProtobufWireWriter.appendBytes(3, failed, to: &data)
        }
        return data
    }

    static func encodeMessageTreeBlocksForTesting(blockCount: Int, consentAtIndex: Int? = nil) -> Data {
        var tree = Data()
        for index in 0..<max(0, blockCount) {
            var block = Data()
            if consentAtIndex == index {
                ProtobufWireWriter.appendBytes(13, Data(), to: &block)
            }
            ProtobufWireWriter.appendBytes(1, block, to: &tree)
        }
        return tree
    }

    static func encodeMessageTreeForTesting(
        hasToolConsentBlock: Bool = false,
        hasElicitationsBlock: Bool = false
    ) -> Data {
        var tree = Data()
        if hasToolConsentBlock {
            var block = Data()
            ProtobufWireWriter.appendBytes(13, Data(), to: &block)
            ProtobufWireWriter.appendBytes(1, block, to: &tree)
        }
        if hasElicitationsBlock {
            var block = Data()
            ProtobufWireWriter.appendBytes(52, Data(), to: &block)
            ProtobufWireWriter.appendBytes(1, block, to: &tree)
        }
        return tree
    }

    static func encodeThinkingStateForTesting(
        header: String? = nil,
        body: String? = nil,
        snippet: String? = nil,
        steps: [Data] = []
    ) -> Data {
        var data = Data()
        if let header {
            ProtobufWireWriter.appendString(1, header, to: &data)
        }
        if let body {
            ProtobufWireWriter.appendString(2, body, to: &data)
        }
        if let snippet {
            ProtobufWireWriter.appendString(4, snippet, to: &data)
        }
        if !steps.isEmpty {
            var thoughts = Data()
            for step in steps {
                ProtobufWireWriter.appendBytes(3, step, to: &thoughts)
            }
            ProtobufWireWriter.appendBytes(7, thoughts, to: &data)
        }
        return data
    }

    static func encodeThoughtStepForTesting(
        header: String? = nil,
        toolHeader: String? = nil,
        toolName: String? = nil,
        body: String? = nil
    ) -> Data {
        var data = Data()
        if let header {
            ProtobufWireWriter.appendString(1, header, to: &data)
        }
        if let body {
            ProtobufWireWriter.appendString(2, body, to: &data)
        }
        if let toolHeader {
            ProtobufWireWriter.appendString(3, toolHeader, to: &data)
        }
        if let toolName {
            ProtobufWireWriter.appendString(4, toolName, to: &data)
        }
        return data
    }

    static func encodeRemyProcessingStateForTesting(
        toolCalls: [(summary: String?, explanation: String?, name: String?)] = [],
        detailedToolCalls: [DecodedToolCall] = [],
        modelThoughtSummary: String? = nil,
        goalStatus: RemyGoalStatus? = nil,
        modelThoughtText: String? = nil,
        milestoneSummaries: [String] = [],
        summary: String? = nil,
        browserActuationState: UInt64? = nil,
        isTaskComplete: Bool = false
    ) -> Data {
        var data = Data()
        for call in toolCalls {
            var callData = Data()
            if let explanation = call.explanation {
                ProtobufWireWriter.appendString(1, explanation, to: &callData)
            }
            if let summary = call.summary {
                ProtobufWireWriter.appendString(2, summary, to: &callData)
            }
            if let name = call.name {
                ProtobufWireWriter.appendString(5, name, to: &callData)
            }
            ProtobufWireWriter.appendBytes(1, callData, to: &data)
        }
        for call in detailedToolCalls {
            ProtobufWireWriter.appendBytes(1, encodeRemyToolCallForTesting(call), to: &data)
        }
        if let modelThoughtSummary {
            ProtobufWireWriter.appendString(4, modelThoughtSummary, to: &data)
        }
        if let goalStatus {
            var goalData = Data()
            ProtobufWireWriter.appendVarintField(1, goalStatus.rawValue, to: &goalData)
            ProtobufWireWriter.appendBytes(5, goalData, to: &data)
        }
        if modelThoughtText != nil || !milestoneSummaries.isEmpty {
            var summaryData = Data()
            if let modelThoughtText {
                ProtobufWireWriter.appendString(1, modelThoughtText, to: &summaryData)
            }
            for milestone in milestoneSummaries {
                var milestoneData = Data()
                ProtobufWireWriter.appendString(3, milestone, to: &milestoneData)
                ProtobufWireWriter.appendBytes(5, milestoneData, to: &summaryData)
            }
            ProtobufWireWriter.appendBytes(6, summaryData, to: &data)
        }
        if let summary {
            ProtobufWireWriter.appendString(10, summary, to: &data)
        }
        if let browserActuationState {
            var actuationState = Data()
            ProtobufWireWriter.appendVarintField(1, browserActuationState, to: &actuationState)
            var update = Data()
            ProtobufWireWriter.appendBytes(2, actuationState, to: &update)
            ProtobufWireWriter.appendBytes(12, update, to: &data)
        }
        if isTaskComplete {
            ProtobufWireWriter.appendVarintField(14, 1, to: &data)
        }
        return data
    }

    static func encodeRemyToolCallForTesting(_ call: DecodedToolCall) -> Data {
        var data = Data()
        if !call.explanation.isEmpty {
            ProtobufWireWriter.appendString(1, call.explanation, to: &data)
        }
        if !call.summary.isEmpty {
            ProtobufWireWriter.appendString(2, call.summary, to: &data)
        }
        if !call.action.isEmpty {
            ProtobufWireWriter.appendString(3, call.action, to: &data)
        }
        if call.toolCallType != 0 {
            ProtobufWireWriter.appendVarintField(4, UInt64(max(0, call.toolCallType)), to: &data)
        }
        if !call.name.isEmpty {
            ProtobufWireWriter.appendString(5, call.name, to: &data)
        }
        if !call.toolExecutionId.isEmpty {
            ProtobufWireWriter.appendString(9, call.toolExecutionId, to: &data)
        }
        if !call.toolCallId.isEmpty {
            ProtobufWireWriter.appendString(10, call.toolCallId, to: &data)
        }
        for url in call.sourceURLs {
            ProtobufWireWriter.appendString(11, url, to: &data)
        }
        if !call.phaseId.isEmpty {
            ProtobufWireWriter.appendString(12, call.phaseId, to: &data)
        }
        let permissionNamespace = call.permissionNamespace ?? ""
        let permissionName = call.permissionName ?? ""
        if !permissionNamespace.isEmpty || !permissionName.isEmpty {
            var inner = Data()
            if let namespace = call.permissionNamespace, !namespace.isEmpty {
                ProtobufWireWriter.appendString(1, namespace, to: &inner)
            }
            if let name = call.permissionName, !name.isEmpty {
                ProtobufWireWriter.appendString(2, name, to: &inner)
            }
            var permission = Data()
            ProtobufWireWriter.appendBytes(1, inner, to: &permission)
            ProtobufWireWriter.appendBytes(8, permission, to: &data)
        }
        return data
    }

    static func encodeActionCardBlockForTesting(
        cardID: String,
        title: String,
        body: String,
        allowLabel: String,
        denyLabel: String,
        warningText: String? = nil,
        detailIcon: String? = nil,
        detailLabel: String? = nil,
        detailText: String? = nil,
        iconName: String? = nil,
        stateFlag: UInt64? = nil,
        actionKindCode: UInt64? = nil,
        targetPath: String? = nil,
        allowResolved: String? = nil,
        denyResolved: String? = nil
    ) -> Data {
        var cardIDMsg = Data()
        ProtobufWireWriter.appendString(1, cardID, to: &cardIDMsg)

        var allow = Data()
        ProtobufWireWriter.appendString(1, allowLabel, to: &allow)
        if let allowResolved {
            ProtobufWireWriter.appendString(10, allowResolved, to: &allow)
        }
        var deny = Data()
        ProtobufWireWriter.appendString(1, denyLabel, to: &deny)
        if let denyResolved {
            ProtobufWireWriter.appendString(10, denyResolved, to: &deny)
        }

        var ui = Data()
        ProtobufWireWriter.appendString(2, title, to: &ui)
        ProtobufWireWriter.appendString(3, body, to: &ui)
        ProtobufWireWriter.appendBytes(7, allow, to: &ui)
        ProtobufWireWriter.appendBytes(9, deny, to: &ui)
        if let stateFlag {
            ProtobufWireWriter.appendVarintField(10, stateFlag, to: &ui)
        }
        if let warningText {
            ProtobufWireWriter.appendString(11, warningText, to: &ui)
        }
        if detailIcon != nil || detailLabel != nil || detailText != nil {
            var box = Data()
            if let detailIcon {
                ProtobufWireWriter.appendString(1, detailIcon, to: &box)
            }
            if let detailLabel {
                ProtobufWireWriter.appendString(2, detailLabel, to: &box)
            }
            if let detailText {
                ProtobufWireWriter.appendString(3, detailText, to: &box)
            }
            ProtobufWireWriter.appendBytes(12, box, to: &ui)
        }
        if let iconName {
            ProtobufWireWriter.appendString(16, iconName, to: &ui)
        }

        var payload = Data()
        ProtobufWireWriter.appendBytes(2, cardIDMsg, to: &payload)
        ProtobufWireWriter.appendBytes(154, ui, to: &payload)
        if actionKindCode != nil || targetPath != nil {
            var metadata = Data()
            if let actionKindCode {
                ProtobufWireWriter.appendVarintField(1, actionKindCode, to: &metadata)
            }
            if let targetPath {
                var pathMsg = Data()
                ProtobufWireWriter.appendString(1, targetPath, to: &pathMsg)
                ProtobufWireWriter.appendBytes(2, pathMsg, to: &metadata)
            }
            ProtobufWireWriter.appendBytes(166, metadata, to: &payload)
        }

        var block = Data()
        ProtobufWireWriter.appendBytes(1, payload, to: &block)
        var treeBlock = Data()
        ProtobufWireWriter.appendBytes(24, block, to: &treeBlock)
        var tree = Data()
        ProtobufWireWriter.appendBytes(1, treeBlock, to: &tree)
        return tree
    }

    static func encodeImagesBlockForTesting(
        images: [(
            url: String?,
            fullSizeURL: String?,
            description: String?,
            imageType: UInt64,
            errorCode: UInt64,
            widthPx: Int?,
            heightPx: Int?,
            inlineBytes: Data?
        )]
    ) -> Data {
        var block = Data()
        var imagesMsg = Data()
        for image in images {
            var item = Data()
            if let url = image.url {
                ProtobufWireWriter.appendString(1, url, to: &item)
            }
            if let description = image.description {
                ProtobufWireWriter.appendString(2, description, to: &item)
            }
            if image.errorCode != 0 {
                ProtobufWireWriter.appendVarintField(5, image.errorCode, to: &item)
            }
            if image.imageType != 0 {
                ProtobufWireWriter.appendVarintField(7, image.imageType, to: &item)
            }
            if let fullSizeURL = image.fullSizeURL {
                ProtobufWireWriter.appendString(12, fullSizeURL, to: &item)
            }
            if let widthPx = image.widthPx {
                ProtobufWireWriter.appendVarintField(13, UInt64(max(0, widthPx)), to: &item)
            }
            if let heightPx = image.heightPx {
                ProtobufWireWriter.appendVarintField(14, UInt64(max(0, heightPx)), to: &item)
            }
            if let inlineBytes = image.inlineBytes {
                ProtobufWireWriter.appendBytes(15, inlineBytes, to: &item)
            }
            ProtobufWireWriter.appendBytes(1, item, to: &imagesMsg)
        }
        ProtobufWireWriter.appendBytes(2, imagesMsg, to: &block)
        var tree = Data()
        ProtobufWireWriter.appendBytes(1, block, to: &tree)
        return tree
    }

    static func encodeImageGenerationBlockForTesting(
        images: [(
            imageURL: String?,
            downloadURL: String?,
            hasError: Bool,
            isPending: Bool,
            prompt: String?,
            widthPx: Int?,
            heightPx: Int?,
            inlineBytes: Data?
        )]
    ) -> Data {
        var block = Data()
        var generation = Data()
        for image in images {
            var item = Data()
            if let imageURL = image.imageURL {
                ProtobufWireWriter.appendString(1, imageURL, to: &item)
            }
            if let downloadURL = image.downloadURL {
                ProtobufWireWriter.appendString(2, downloadURL, to: &item)
            }
            if image.hasError {
                ProtobufWireWriter.appendVarintField(4, 1, to: &item)
            }
            if image.isPending {
                ProtobufWireWriter.appendVarintField(5, 1, to: &item)
            }
            if let prompt = image.prompt {
                var metadata = Data()
                ProtobufWireWriter.appendString(2, prompt, to: &metadata)
                ProtobufWireWriter.appendBytes(12, metadata, to: &item)
            }
            if image.widthPx != nil || image.heightPx != nil {
                var size = Data()
                if let widthPx = image.widthPx {
                    ProtobufWireWriter.appendVarintField(1, UInt64(max(0, widthPx)), to: &size)
                }
                if let heightPx = image.heightPx {
                    ProtobufWireWriter.appendVarintField(2, UInt64(max(0, heightPx)), to: &size)
                }
                ProtobufWireWriter.appendBytes(14, size, to: &item)
            }
            if let inlineBytes = image.inlineBytes {
                ProtobufWireWriter.appendBytes(8, inlineBytes, to: &item)
            }
            ProtobufWireWriter.appendBytes(1, item, to: &generation)
        }
        ProtobufWireWriter.appendBytes(21, generation, to: &block)
        var tree = Data()
        ProtobufWireWriter.appendBytes(1, block, to: &tree)
        return tree
    }

    static func encodeFollowUpSuggestionsForTesting(
        header: String,
        items: [(label: String, prompt: String, description: String?)],
        question: String? = nil,
        isMultiSelect: Bool = false,
        directStringLabels: Bool = false
    ) -> Data {
        var block = Data()
        var payload = Data()
        for item in items {
            var entry = Data()
            if directStringLabels {
                ProtobufWireWriter.appendString(1, item.label, to: &entry)
            } else {
                var labelMsg = Data()
                ProtobufWireWriter.appendString(1, item.label, to: &labelMsg)
                ProtobufWireWriter.appendBytes(1, labelMsg, to: &entry)
            }
            ProtobufWireWriter.appendString(2, item.prompt, to: &entry)
            if let description = item.description {
                ProtobufWireWriter.appendString(3, description, to: &entry)
            }
            ProtobufWireWriter.appendBytes(1, entry, to: &payload)
        }
        if let question {
            ProtobufWireWriter.appendString(2, question, to: &payload)
        }
        if !header.isEmpty {
            var headerMsg = Data()
            ProtobufWireWriter.appendString(1, header, to: &headerMsg)
            ProtobufWireWriter.appendBytes(3, headerMsg, to: &payload)
        }
        if isMultiSelect {
            ProtobufWireWriter.appendVarintField(4, 1, to: &payload)
        }
        ProtobufWireWriter.appendBytes(52, payload, to: &block)
        var tree = Data()
        ProtobufWireWriter.appendBytes(1, block, to: &tree)
        return tree
    }

    static func encodeDocumentArtifactForTesting(
        title: String,
        content: String,
        artifactID: String = "",
        category: String = "",
        jsonData: String? = nil,
        statusCode: UInt64? = 200
    ) -> Data {
        var inner = Data()
        if !content.isEmpty {
            ProtobufWireWriter.appendString(1, content, to: &inner)
        }
        if let statusCode {
            ProtobufWireWriter.appendVarintField(3, statusCode, to: &inner)
        }
        if !artifactID.isEmpty {
            ProtobufWireWriter.appendString(8, artifactID, to: &inner)
        }
        var payload = Data()
        if !title.isEmpty {
            ProtobufWireWriter.appendString(1, title, to: &payload)
        }
        ProtobufWireWriter.appendBytes(2, inner, to: &payload)
        if let jsonData {
            ProtobufWireWriter.appendString(3, jsonData, to: &payload)
        }
        if !category.isEmpty {
            var categoryMsg = Data()
            ProtobufWireWriter.appendString(1, category, to: &categoryMsg)
            ProtobufWireWriter.appendBytes(4, categoryMsg, to: &payload)
        }
        var block = Data()
        ProtobufWireWriter.appendBytes(61, payload, to: &block)
        var tree = Data()
        ProtobufWireWriter.appendBytes(1, block, to: &tree)
        return tree
    }

    static func encodeCanvasStubBlockForTesting(
        artifactID: String,
        title: String = "",
        status: UInt64? = 1
    ) -> Data {
        var payload = Data()
        if !artifactID.isEmpty {
            ProtobufWireWriter.appendString(1, artifactID, to: &payload)
        }
        if !title.isEmpty {
            ProtobufWireWriter.appendString(2, title, to: &payload)
        }
        if let status {
            ProtobufWireWriter.appendVarintField(3, status, to: &payload)
        }
        var block = Data()
        ProtobufWireWriter.appendBytes(62, payload, to: &block)
        var tree = Data()
        ProtobufWireWriter.appendBytes(1, block, to: &tree)
        return tree
    }

    static func encodeCanvasArtifactForTesting(
        artifactID: String,
        language: String? = nil,
        rawSource: String? = nil,
        rawLanguage: String? = nil,
        fencedF4: String? = nil,
        title: String? = nil,
        externalURL: String? = nil,
        fencedF15: String? = nil,
        status: UInt64? = 1
    ) -> Data {
        var meta = Data()
        if !artifactID.isEmpty {
            ProtobufWireWriter.appendString(1, artifactID, to: &meta)
        }
        if let status {
            ProtobufWireWriter.appendVarintField(2, status, to: &meta)
        }
        if let language {
            ProtobufWireWriter.appendString(13, language, to: &meta)
        }
        var canvas = Data()
        ProtobufWireWriter.appendBytes(1, meta, to: &canvas)
        if let status {
            ProtobufWireWriter.appendVarintField(2, status, to: &canvas)
        }
        if rawSource != nil || rawLanguage != nil {
            var f5 = Data()
            if let rawSource {
                ProtobufWireWriter.appendString(1, rawSource, to: &f5)
            }
            if let rawLanguage {
                ProtobufWireWriter.appendString(2, rawLanguage, to: &f5)
            }
            var f1 = Data()
            ProtobufWireWriter.appendBytes(5, f5, to: &f1)
            var f3 = Data()
            ProtobufWireWriter.appendBytes(1, f1, to: &f3)
            ProtobufWireWriter.appendBytes(3, f3, to: &canvas)
        }
        if let fencedF4 {
            ProtobufWireWriter.appendString(4, fencedF4, to: &canvas)
        }
        if let title {
            ProtobufWireWriter.appendString(6, title, to: &canvas)
        }
        if let externalURL {
            ProtobufWireWriter.appendString(7, externalURL, to: &canvas)
        }
        if let fencedF15 {
            ProtobufWireWriter.appendString(15, fencedF15, to: &canvas)
        }
        return canvas
    }

    static func encodeUnknownMessageTreeFieldForTesting(fieldNumber: UInt64, payload: Data = Data()) -> Data {
        var block = Data()
        ProtobufWireWriter.appendBytes(fieldNumber, payload, to: &block)
        var tree = Data()
        ProtobufWireWriter.appendBytes(1, block, to: &tree)
        return tree
    }

    static func encodeWebSourceForTesting(
        sourceID: String = "",
        siteName: String = "",
        title: String = "",
        url: String = "",
        domain: String = "",
        dedupeID: String = "",
        attachment: Bool = false
    ) -> Data {
        var data = Data()
        if !sourceID.isEmpty {
            ProtobufWireWriter.appendString(1, sourceID, to: &data)
        }
        if !siteName.isEmpty {
            ProtobufWireWriter.appendString(3, siteName, to: &data)
        }
        if !title.isEmpty {
            ProtobufWireWriter.appendString(5, title, to: &data)
        }
        if !url.isEmpty {
            var urlMsg = Data()
            ProtobufWireWriter.appendString(1, url, to: &urlMsg)
            ProtobufWireWriter.appendBytes(8, urlMsg, to: &data)
        }
        if attachment {
            ProtobufWireWriter.appendBytes(10, Data(), to: &data)
        }
        if !domain.isEmpty {
            var domainMsg = Data()
            ProtobufWireWriter.appendString(1, domain, to: &domainMsg)
            ProtobufWireWriter.appendBytes(14, domainMsg, to: &data)
        }
        if !dedupeID.isEmpty {
            ProtobufWireWriter.appendString(21, dedupeID, to: &data)
        }
        return data
    }

    static func encodeSearchThoughtStepForTesting(url: String, title: String) -> Data {
        var detail = Data()
        ProtobufWireWriter.appendString(2, url, to: &detail)
        ProtobufWireWriter.appendString(3, title, to: &detail)
        var step = Data()
        ProtobufWireWriter.appendBytes(6, detail, to: &step)
        return step
    }

    static func encodeTimestampForTesting(seconds: UInt64, nanos: UInt64 = 0) -> Data {
        var data = Data()
        ProtobufWireWriter.appendVarintField(1, seconds, to: &data)
        ProtobufWireWriter.appendVarintField(2, nanos, to: &data)
        return data
    }

    private static func utf8String(
        _ data: Data,
        base: Data.Index,
        range: Range<Int>,
        field: UInt64
    ) throws -> String {
        let slice = data[(base + range.lowerBound)..<(base + range.upperBound)]
        guard let string = String(data: slice, encoding: .utf8) else {
            throw ChatMessageProtoError.invalidUTF8(field: field)
        }
        return string
    }
}
