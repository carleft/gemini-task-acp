import Foundation

enum TurnPhase: String, Equatable {
    case pending
    case thinking
    case streaming
    case waitingPermission
    case waitingUser
    case settling
    case complete
    case stopped
    case failed
}

enum TurnEvent: Equatable {
    case phaseChanged(from: TurnPhase, to: TurnPhase, reason: String)
    case thoughtDelta(line: String, isAppend: Bool)
    case activityStatus(lines: [String], goalStatus: RemyGoalStatus)
    case toolCall(call: DecodedToolCall, isUpdate: Bool, status: String, obsSeq: Int, failureReason: String? = nil)
    case imageGenerated(image: DecodedGeneratedImage, obsSeq: Int)
    case followUpSuggestions(DecodedFollowUpSuggestions)
    case documentArtifacts([DecodedDocumentArtifact])
    case webSources(sources: [DecodedWebSource], answerMarkdown: String)
    case unknownF19Note(fields: [UnhandledMessageTreeField])
    case answerDelta(text: String, reflowed: Bool, update: StreamUpdate)
    case diffDecision(StreamUpdate)
    case permissionRequired(ApprovalRequest)
    case turnEnded(reason: String)
}
