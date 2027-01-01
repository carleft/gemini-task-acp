import Foundation

/// Single mapping from confirmation-read `because` to terminal phase, tool status, and ACP v1 `stopReason`.
struct TurnTerminalOutcome: Equatable {
    static let unresolvedConsentBlockReason = "unresolved-consent-block"
    static let outcomeUnknownCode = "GEMINI_TURN_OUTCOME_UNKNOWN"
    static let outcomeFailedCode = "GEMINI_TURN_FAILED"

    enum Kind: Equatable {
        case success
        case cancelled
        case controlledFailure
        case explicitFailure
        case unknown
    }

    var because: String
    var phase: TurnPhase
    var openToolStatus: String
    var acpStopReason: String
    var errorCode: String?
    var kind: Kind

    var isError: Bool {
        switch kind {
        case .explicitFailure, .unknown:
            return true
        case .success, .cancelled, .controlledFailure:
            return false
        }
    }

    static func failure(reason: String) -> TurnTerminalOutcome {
        TurnTerminalOutcome(
            because: reason,
            phase: .failed,
            openToolStatus: "failed",
            acpStopReason: "failure",
            errorCode: outcomeFailedCode,
            kind: .explicitFailure
        )
    }

    static func unknown(reason: String) -> TurnTerminalOutcome {
        TurnTerminalOutcome(
            because: reason,
            phase: .failed,
            openToolStatus: "failed",
            acpStopReason: "failure",
            errorCode: outcomeUnknownCode,
            kind: .unknown
        )
    }

    static func fromFinishBecause(_ because: String) -> TurnTerminalOutcome {
        switch because {
        case "db-stopped-empty", "db-stopped":
            return TurnTerminalOutcome(
                because: because,
                phase: .stopped,
                openToolStatus: "cancelled",
                acpStopReason: "cancelled",
                errorCode: nil,
                kind: .cancelled
            )
        case "db-complete", "db-settled", "empty-settled", "waitingForUser":
            return TurnTerminalOutcome(
                because: because,
                phase: .complete,
                openToolStatus: "completed",
                acpStopReason: "end_turn",
                errorCode: nil,
                kind: .success
            )
        case unresolvedConsentBlockReason,
             "requires-user-consent",
             "app-connection-required",
             "post-click-reply-settled":
            return TurnTerminalOutcome(
                because: because,
                phase: .complete,
                openToolStatus: "failed",
                acpStopReason: "end_turn",
                errorCode: nil,
                kind: .controlledFailure
            )
        default:
            return unknown(reason: because)
        }
    }
}