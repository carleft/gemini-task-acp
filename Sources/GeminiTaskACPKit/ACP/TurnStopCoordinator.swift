import Foundation

/// Single AX `stopConversation` per turn via `TurnControl.claimStopConversation()`.
enum TurnStopCoordinator {
    /// Issues at most one driver stop when `claimStopConversation` succeeds.
    @discardableResult
    static func stopIfNeeded(
        driver: AgentDriver,
        chatUUID: String,
        control: TurnControl,
        selectedOnly: Bool
    ) -> Bool {
        let trimmed = chatUUID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, control.claimStopConversation() else { return false }
        let ok = selectedOnly
            ? driver.stopSelectedConversation(chatUUID: trimmed)
            : driver.stopConversation(chatUUID: trimmed)
        if let evidence = driver.lastStopEvidence() {
            control.recordStopEvidence(evidence)
        } else {
            control.recordStopEvidence(StopTurnEvidence(
                outcome: ok ? .confirmedTerminal : .axPressFailed,
                stopConfirmed: ok,
                axPressed: ok
            ))
        }
        return ok
    }

    static func stopResultLogToken(control: TurnControl, requested: Bool) -> String {
        guard requested else { return "-" }
        guard let evidence = control.lastStopEvidence() else { return "0" }
        return evidence.stopConfirmed ? "1" : "0"
    }
}