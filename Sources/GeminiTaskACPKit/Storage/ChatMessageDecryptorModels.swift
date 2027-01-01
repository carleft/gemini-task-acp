import Foundation

struct DBReplySnapshot: Equatable {
    var markdown: String
    var pk: Int64
    var opt: Int
    var messageIndex: Int
    var byteSize: Int
    var rowCount: Int
    var hasTaskArtifacts: Bool
    var activityBlockCount: Int
    var thoughtField19Count: Int
    var thoughtField21Count: Int
    var topLevelVarints: [UInt64: UInt64]
    var keyVersion: UInt32
    var cipherBytes: Int
    var plainBytes: Int
    var thoughtText: String = ""
    var completionSignal: DBCompletionSignal = .unknown
    /// Row-local completion before `DBReplySnapshotCombiner` evidence overrides.
    var rawCompletionSignal: DBCompletionSignal = .unknown
    var completenessLabel: String = "unspecified"
    var segmentLabel: String = "unspecified"
    var wasStopped: Bool = false
    var abortReasonLabel: String = "unspecified"
    var deliveryStatusLabel: String = "unspecified"
    /// Numeric delivery-status oneof: `1` pending, `2` delivered, `3` failed.
    var deliveryStatusCode: Int? = nil
    var hasDeliveryFailure: Bool = false
    var deliveryFailureRetryable: Bool = false
    var hasNonUserAbort: Bool = false
    var waitingForUser: Bool = false
    var hasToolConsentBlock: Bool = false
    var hasElicitationsBlock: Bool = false
    var goalStatusLabel: String = "unspecified"
    var modelName: String = ""
    /// Concatenated `f31` status strings in row order. Verbatim; never UI-truncated.
    var remyStatusLines: [String] = []
    /// Merged `f31.f1` tool calls in insertion order.
    var remyToolCalls: [DecodedToolCall] = []
    /// Deduplicated generated images from `f19.f2` / `f19.f21`.
    var generatedImages: [DecodedGeneratedImage] = []
    var goalStatus: RemyGoalStatus = .unspecified
    var browserWaitingForUser: Bool = false
    var remyTaskComplete: Bool = false
    var chatUUID: String = ""
    var messageUUID: String = ""
    var actionCards: [DecodedActionCard] = []
    /// Source row PK that originated `actionCards` when inherited past a trailing incomplete row.
    var actionCardSourceRowPK: Int64? = nil
    var followUpSuggestions: DecodedFollowUpSuggestions? = nil
    var documentArtifacts: [DecodedDocumentArtifact] = []
    var webSources: [DecodedWebSource] = []
    var topLevelFieldNumbers: [UInt64] = []
    var unknownTopLevelFields: [UInt64] = []
    var unhandledMessageTreeFields: [UnhandledMessageTreeField] = []
    var protoTimestamp: UInt64? = nil
    var turnPairUserUUID: String = ""
    var remyDisplayTruncated: Bool = false
    var toolCallsDisplayTruncated: Bool = false
    var topLevelFieldsTruncated: Bool = false
    var controlPlaneTruncated: Bool = false
    var unparsedConsentAfterLastCard: Bool = false
    /// Content-independent turn execution result evidence (`none`, `retrying`, `failed`, `unknown`).
    var resultEvidence: TurnResultEvidence = .none
    /// True when `f19.f1.f21` explicitly reports an errored/missing generated image (`has_error == true`).
    var missingGeneratedImage: Bool = false

    var activeToolConsentBlock: Bool {
        ToolConsentBlockState.isActive(
            hasToolConsentBlock: hasToolConsentBlock,
            goalStatus: goalStatus,
            remyTaskComplete: remyTaskComplete,
            wasStopped: wasStopped,
            isComplete: completenessLabel == "complete"
        )
    }

    /// Non-nil only while the latest action card is waiting on a user decision.
    var pendingActionCard: DecodedActionCard? {
        guard !controlPlaneTruncated else { return nil }
        guard resultEvidence == .none else { return nil }
        guard !actionCards.isEmpty else { return nil }
        let blocked = goalStatus == .blocked || activeToolConsentBlock
        guard blocked, !remyTaskComplete, !wasStopped else { return nil }
        return actionCards.last
    }

    /// Character count of combined thought text. Metadata only.
    var thoughtChars: Int { thoughtText.count }
    /// Character count of concatenated `f31` status strings. Metadata only.
    var remyChars: Int { remyStatusLines.reduce(0) { $0 + $1.count } }

    var unhandledFieldToken: String {
        DecodedMediaSupport.unhandledFieldToken(unhandledMessageTreeFields)
    }

    /// Compact metadata-only summary. Never includes reply text, thought text, status text, or delivery error text.
    var diagnosticSummary: String {
        let varintsSummary: String
        if topLevelVarints.isEmpty {
            varintsSummary = "-"
        } else {
            varintsSummary = topLevelVarints.keys.sorted().map { key in
                "\(key):\(topLevelVarints[key] ?? 0)"
            }.joined(separator: ",")
        }
        return "pk=\(pk) opt=\(opt) idx=\(messageIndex) rows=\(rowCount) act=\(activityBlockCount) comp=\(completenessLabel) seg=\(segmentLabel) stopped=\(wasStopped ? 1 : 0) abort=\(abortReasonLabel) deliv=\(deliveryStatusLabel) res=\(resultEvidence.label) missImg=\(missingGeneratedImage ? 1 : 0) wait=\(waitingForUser ? 1 : 0) consent=\(hasToolConsentBlock ? 1 : 0) elicit=\(hasElicitationsBlock ? 1 : 0) goal=\(goalStatusLabel) thChars=\(thoughtChars) remyLines=\(remyStatusLines.count) remyChars=\(remyChars) toolCalls=\(remyToolCalls.count) images=\(generatedImages.count) actionCards=\(actionCards.count) pendingCard=\(pendingActionCard == nil ? 0 : 1) taskComplete=\(remyTaskComplete ? 1 : 0) f52=\(followUpSuggestions?.items.count ?? 0) f61=\(documentArtifacts.count) sources=\(webSources.count) unkF19=\(unhandledFieldToken) truncR=\(remyDisplayTruncated ? 1 : 0) truncT=\(toolCallsDisplayTruncated ? 1 : 0) truncF=\(topLevelFieldsTruncated ? 1 : 0) truncC=\(controlPlaneTruncated ? 1 : 0) v=\(varintsSummary)"
    }
}

enum DBReplyReadResult: Equatable {
    case noNewRow(userRowConfirmed: Bool = false)
    case decrypted(DBReplySnapshot)
    case transientError(String)
    case hardFailure(String)
}

enum RawProtoDecryptResult {
    case decrypted(row: EncryptedAssistantRow, keyVersion: UInt32, plaintext: Data)
    case notFound
    case failure(String)
}

/// Per-row decoded cache entry. Holds plaintext in memory only.
struct CachedDecodedRow {
    var chatUUID: String
    var pk: Int64
    var opt: Int
    var messageIndex: Int
    var byteSize: Int
    var hasTaskArtifacts: Bool
    var text: String
    /// Paragraph-normalized field-3 markdown; computed once per decode / cache entry.
    var normalizedText: String
    var activityBlockCount: Int
    var thoughtField19Count: Int
    var thoughtField21Count: Int
    var topLevelVarints: [UInt64: UInt64]
    var keyVersion: UInt32
    var cipherBytes: Int
    var plainBytes: Int
    var thoughtLines: [String]
    var completionSignal: DBCompletionSignal
    var rawCompletionSignal: DBCompletionSignal = .unknown
    var completenessLabel: String
    var segmentLabel: String
    var wasStopped: Bool
    var abortReasonLabel: String
    var deliveryStatusLabel: String
    var deliveryStatusCode: Int?
    var hasDeliveryFailure: Bool
    var deliveryFailureRetryable: Bool
    var hasNonUserAbort: Bool
    var waitingForUser: Bool
    var hasToolConsentBlock: Bool
    var hasElicitationsBlock: Bool
    var goalStatusLabel: String
    var modelName: String
    var remyStatusLines: [String] = []
    var remyToolCalls: [DecodedToolCall] = []
    var generatedImages: [DecodedGeneratedImage] = []
    var goalStatus: RemyGoalStatus = .unspecified
    var browserWaitingForUser: Bool = false
    var remyTaskComplete: Bool = false
    var messageUUID: String = ""
    var actionCards: [DecodedActionCard] = []
    var followUpSuggestions: DecodedFollowUpSuggestions? = nil
    var documentArtifacts: [DecodedDocumentArtifact] = []
    var webSources: [DecodedWebSource] = []
    var webSourcesFromFallbackOnly: Bool = false
    var topLevelFieldNumbers: [UInt64] = []
    var unhandledMessageTreeFields: [UnhandledMessageTreeField] = []
    var protoTimestamp: UInt64? = nil
    var turnPairUserUUID: String = ""
    var remyDisplayTruncated: Bool = false
    var toolCallsDisplayTruncated: Bool = false
    var topLevelFieldsTruncated: Bool = false
    var controlPlaneTruncated: Bool = false
    var unparsedConsentAfterLastCard: Bool = false
    var deliveryStatusCorrupt: Bool = false
    var deliveryStatusUnknownBranch: Bool = false
    var hasUnknownAbortReason: Bool = false
    var abortReasonCorrupt: Bool = false
    var missingGeneratedImage: Bool = false
    var resultEvidence: TurnResultEvidence = .none
}
