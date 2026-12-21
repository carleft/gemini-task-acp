import Foundation

enum PresenterSource: String, Equatable {
    case f21
    case f31
    case f31Tool = "f31_tool"
    case image
    case f52
    case f61
    case sources
    case unknownF19
    case richMedia
}

enum PresenterAction: String, Equatable {
    case emit
    case drop
}

enum PresenterStream: String, Equatable {
    case thought
    case status
    case answer
    case toolCall
    case image
}

enum AcpPresentedEvent: Equatable {
    case thought(text: String, messageId: String, source: PresenterSource, cumulativeLen: Int)
    case answer(text: String, messageId: String, reflowed: Bool, cumulativeLen: Int)
    case toolCall(
        toolCallId: String,
        title: String,
        kind: String,
        status: String,
        isUpdate: Bool,
        rawInput: [String: String],
        contentText: String?,
        obsSeq: Int
    )
    case image(
        markdownText: String?,
        imageDataBase64: String?,
        mimeType: String?,
        renderMode: String,
        imageKey: String,
        byteSize: Int,
        messageId: String,
        obsSeq: Int
    )
    case richMedia(text: String, messageId: String, source: PresenterSource, cumulativeLen: Int)
    case permissionRequest(ApprovalRequest)
}

struct PresenterDecision: Equatable {
    var action: PresenterAction
    var stream: PresenterStream
    var source: PresenterSource?
    var reason: String
    var messageId: String
    var text: String
    var textLen: Int
    var cumulativeLen: Int
    var reflowed: Bool
    var obsSeq: Int
    var imageKey: String = ""
}

struct PresenterOutput: Equatable {
    var events: [AcpPresentedEvent]
    var decisions: [PresenterDecision]
}

protocol TurnPresenter: AnyObject {
    var clientID: String { get }
    func present(_ events: [TurnEvent], obsSeq: Int) -> PresenterOutput
}
