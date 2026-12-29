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
    case failedTurnError(retried: Bool)
}

extension RuntimeErrorKind {
    /// Fixed tokens for logs/diagnostics. Never embed associated values (paths, models, prompts).
    var logToken: String {
        switch self {
        case .notSignedIn: return "notSignedIn"
        case .accessibilityDenied: return "accessibilityDenied"
        case .appNotRunning: return "appNotRunning"
        case .noMainWindow: return "noMainWindow"
        case .screenLocked: return "screenLocked"
        case .displayAsleep: return "displayAsleep"
        case .newChatNotFound: return "newChatNotFound"
        case .modelUnavailable: return "modelUnavailable"
        case .maybeSent: return "maybeSent"
        case .dbSendFailed: return "dbSendFailed"
        case .dbReplyUnavailable: return "dbReplyUnavailable"
        case .dbReplyReadFailed: return "dbReplyReadFailed"
        case .dbBaselineInvalid: return "dbBaselineInvalid"
        case .imageInputInvalid: return "imageInputInvalid"
        case .axLockTimeout: return "axLockTimeout"
        case .axLockCancelled: return "axLockCancelled"
        case .failedTurnError: return "failedTurnError"
        }
    }
}
