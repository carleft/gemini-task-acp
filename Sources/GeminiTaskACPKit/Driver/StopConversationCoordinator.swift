import Foundation

/// Pre-submit DB row cursors for one chat. Used by cancel decisions so the previous
/// turn's completed assistant row cannot be mistaken for the new turn's terminal row.
struct StopTurnBaseline: Equatable {
    var userPK: Int64
    var assistantPK: Int64
    var valid: Bool = true
}

enum StopConversationCoordinator {
    static func pressIfSelected(
        candidateIDs: Set<String>,
        selection: SidebarSelectionReadResult,
        press: () -> Bool
    ) -> Bool {
        guard case .selected(let id) = selection,
              SidebarLocate.matchesAny(id, candidateIDs: candidateIDs) else { return false }
        return press()
    }

    /// P2.1: Pure decision helper for whether a conversation is already in a DB-confirmed
    /// terminal state so `stopConversation` can skip AX focus + stop.
    ///
    /// When `baseline` is present (this process submitted the current turn), the DB must
    /// show progress past that baseline: a newer user row landed and a newer assistant row
    /// reached a terminal state. Otherwise the previous turn's completed assistant row
    /// would look terminal while the new user row is still waiting to flush.
    static func isDBTerminal(
        latestUserMeta: MessageMeta?,
        latestAssistantMeta: AssistantMessageMeta?,
        latestAssistantResult: DBReplyReadResult,
        baseline: StopTurnBaseline? = nil
    ) -> Bool {
        guard let assistant = latestAssistantMeta else { return false }
        if let baseline {
            guard baseline.valid else { return false }
            guard let user = latestUserMeta, user.pk > baseline.userPK else { return false }
            guard assistant.pk > baseline.assistantPK, assistant.pk > user.pk else { return false }
        }
        if let user = latestUserMeta {
            if user.messageIndex > assistant.messageIndex
                || (user.messageIndex == assistant.messageIndex && user.pk > assistant.pk) {
                return false
            }
        }
        guard case .decrypted(let snapshot) = latestAssistantResult else {
            return false
        }
        guard snapshot.pk == assistant.pk else { return false }
        let terminalSignal = snapshot.completionSignal == .complete
            || snapshot.completionSignal == .stopped
            || snapshot.wasStopped
        return terminalSignal
            && snapshot.pendingActionCard == nil
            && !snapshot.waitingForUser
            && !snapshot.hasToolConsentBlock
    }

    static func shouldSkipAXStop(
        chatUUID: String,
        chatStore: PersistentChatStore,
        decryptor: ChatMessageDecryptor,
        baseline: StopTurnBaseline? = nil
    ) -> Bool {
        guard !chatUUID.isEmpty else { return false }
        guard let pair = try? chatStore.withReader({ reader -> (assistant: AssistantMessageMeta?, user: MessageMeta?) in
            let assistant = try reader.latestAssistantMeta(chatUUID: chatUUID)
            let user = try reader.latestUserMeta(chatUUID: chatUUID)
            return (assistant, user)
        }) else {
            return false
        }
        guard let assistant = pair.assistant else { return false }
        let result = decryptor.readLatestAssistantSnapshot(chatUUID: chatUUID)
        return isDBTerminal(
            latestUserMeta: pair.user,
            latestAssistantMeta: assistant,
            latestAssistantResult: result,
            baseline: baseline
        )
    }

    static func stop(
        chatUUID: String,
        isAlreadyTerminal: () -> Bool,
        performAXStop: () -> Bool
    ) -> Bool {
        if !chatUUID.isEmpty && isAlreadyTerminal() {
            return true
        }
        return performAXStop()
    }
}
