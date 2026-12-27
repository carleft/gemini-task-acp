import Foundation

/// Single mapping from confirmation-read `because` to terminal phase, tool status, and ACP v1 `stopReason`.
struct TurnTerminalOutcome: Equatable {
    static let unresolvedConsentBlockReason = "unresolved-consent-block"

    var because: String
    var phase: TurnPhase
    var openToolStatus: String
    var acpStopReason: String

    static func fromFinishBecause(_ because: String) -> TurnTerminalOutcome {
        switch because {
        case "db-stopped-empty", "db-stopped":
            return TurnTerminalOutcome(
                because: because,
                phase: .stopped,
                openToolStatus: "cancelled",
                acpStopReason: "cancelled"
            )
        case unresolvedConsentBlockReason:
            return TurnTerminalOutcome(
                because: because,
                phase: .complete,
                openToolStatus: "failed",
                acpStopReason: "end_turn"
            )
        default:
            return TurnTerminalOutcome(
                because: because,
                phase: .complete,
                openToolStatus: "completed",
                acpStopReason: "end_turn"
            )
        }
    }
}