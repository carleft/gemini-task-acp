import Foundation

enum RuntimeErrorKind: Equatable {
    case notSignedIn
    case accessibilityDenied
    case appNotRunning
    case noMainWindow
    case screenLocked
    case displayAsleep
    case newChatNotFound
    case modelUnavailable(requested: String, current: String)
    case maybeSent
    case dbSendFailed
    case dbReplyUnavailable(reason: String)
    case dbReplyReadFailed(reason: String)
    case dbBaselineInvalid
    case imageInputInvalid(detail: String)
    case axLockTimeout(seconds: Int)
    case axLockCancelled
}
