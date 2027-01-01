import Foundation

/// Pre-submit DB row cursors for one chat. Used by cancel decisions so the previous
/// turn's completed assistant row cannot be mistaken for the new turn's terminal row.
struct StopTurnBaseline: Equatable {
    var userPK: Int64
    var assistantPK: Int64
    var valid: Bool = true
    var generation: UInt64? = nil
    var storePath: String? = nil
    var storeDevice: UInt64 = 0
    var storeInode: UInt64 = 0
    /// Unix epoch seconds pinned when the prompt was armed (R2 backfill / pairing guards).
    var turnStartedAt: TimeInterval? = nil
    /// Marker registration epoch when replaying unsettled clearance without a pinned send clock.
    var registeredAt: TimeInterval? = nil

    var strictLegacyWithoutSendClock: Bool {
        turnStartedAt == nil
    }

    func effectiveTurnStartedAt() -> TimeInterval? {
        turnStartedAt ?? registeredAt
    }
}

struct StopTurnExecutionResult: Equatable {
    var evidence: StopTurnEvidence
    /// Legacy `stopConversation` success: terminal confirmed or safe skip (already ended).
    var legacySuccess: Bool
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
        guard snapshot.pk == assistant.pk, snapshot.opt == assistant.opt, !snapshot.controlPlaneTruncated else { return false }
        if snapshot.resultEvidence == .unknown || snapshot.resultEvidence == .retrying {
            return false
        }
        let terminalSignal = snapshot.resultEvidence == .failed
            || snapshot.completionSignal == .complete
            || snapshot.completionSignal == .stopped
            || snapshot.wasStopped
        return terminalSignal
            && snapshot.pendingActionCard == nil
            && !snapshot.waitingForUser
            && !snapshot.hasToolConsentBlock
    }

    /// Clearance for persisted `unsettledTurn` markers. Unlike `isDBTerminal`, finished rows with
    /// `.unknown` evidence (or truncated control data showing a settled stop/complete/abort) may clear.
    static func isDBSettledForClearance(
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
        guard case .decrypted(let snapshot) = latestAssistantResult else { return false }
        guard snapshot.pk == assistant.pk, snapshot.opt == assistant.opt else { return false }
        return showsSettledFinish(snapshot)
    }

    private static func showsSettledFinish(_ snapshot: DBReplySnapshot) -> Bool {
        guard snapshot.resultEvidence != .retrying else { return false }
        let settledSignal = snapshot.resultEvidence == .failed
            || snapshot.completionSignal == .complete
            || snapshot.completionSignal == .stopped
            || snapshot.rawCompletionSignal == .complete
            || snapshot.rawCompletionSignal == .stopped
            || snapshot.wasStopped
            || (snapshot.resultEvidence == .unknown
                && snapshot.completenessLabel == "complete"
                && !snapshot.controlPlaneTruncated)
        guard settledSignal else { return false }
        let activeConsent = snapshot.wasStopped ? false : snapshot.activeToolConsentBlock
        return snapshot.pendingActionCard == nil
            && !snapshot.waitingForUser
            && !activeConsent
    }

    /// Read-only DB check for clearing an `unsettledTurn` marker (double-read stability included).
    static func confirmUnsettledCleared(
        chatUUID: String,
        chatStore: PersistentChatStore,
        decryptor: ChatMessageDecryptor,
        baseline: StopTurnBaseline?
    ) -> Bool {
        guard !chatUUID.isEmpty else { return false }
        typealias Pair = (assistant: AssistantMessageMeta?, user: MessageMeta?)
        func read() throws -> (value: Pair, generation: UInt64, path: String, device: UInt64, inode: UInt64)? {
            try chatStore.withReaderWithGeneration(expectedPath: baseline?.storePath) { reader in
                try reader.withReadSnapshot {
                    if let baseline {
                        let rows = try reader.userRowsMeta(chatUUID: chatUUID, afterIndex: nil, limit: 2)
                        guard uniqueUser(rows, baseline: baseline) else { throw BindingError.ambiguous }
                        guard try userProgressIsVerifiable(reader: reader, chatUUID: chatUUID, baseline: baseline) else {
                            throw BindingError.ambiguous
                        }
                    }
                    return (try reader.latestAssistantMeta(chatUUID: chatUUID), try reader.latestUserMeta(chatUUID: chatUUID))
                }
            }
        }
        guard let pair = try? read(),
              matchesPinnedStore(
                baseline: baseline,
                generation: pair.generation,
                path: pair.path,
                device: pair.device,
                inode: pair.inode
              ) else { return false }
        guard let user = pair.value.user else { return false }
        let turnStarted = baseline?.effectiveTurnStartedAt()
        let strictBackfill = baseline?.strictLegacyWithoutSendClock == true
        let storePin = baseline.map {
            TurnStoreReadPin(generation: $0.generation, device: $0.storeDevice, inode: $0.storeInode)
        }
        let result = decryptor.readLatestReply(
            chatUUID: chatUUID,
            afterIndex: nil,
            excludingPK: baseline?.assistantPK,
            afterUserIndex: nil,
            excludingUserPK: baseline?.userPK,
            requireNewUserRow: baseline != nil,
            turnStartedAt: turnStarted,
            strictBackfillWithoutTurnClock: strictBackfill,
            expectedStorePath: pair.path,
            expectedStorePin: storePin,
            requiredUser: user
        )
        guard let fresh = try? read(), fresh.generation == pair.generation,
              fresh.value.user == user, fresh.value.assistant == pair.value.assistant else { return false }
        if pair.value.assistant == nil || (pair.value.assistant?.pk ?? 0) <= (baseline?.assistantPK ?? 0) {
            return false
        }
        guard let assistant = pair.value.assistant, assistant.pk > user.pk,
              assistant.messageIndex >= user.messageIndex,
              case .decrypted(let snapshot) = result, snapshot.pk == assistant.pk,
              snapshot.opt == assistant.opt else { return false }
        if snapshot.controlPlaneTruncated {
            guard showsSettledFinish(snapshot) else { return false }
            usleep(100_000)
            guard let stable = try? read(),
                  stable.generation == pair.generation,
                  stable.value.assistant?.pk == assistant.pk,
                  stable.value.assistant?.opt == assistant.opt else { return false }
        }
        return isDBSettledForClearance(
            latestUserMeta: user,
            latestAssistantMeta: assistant,
            latestAssistantResult: result,
            baseline: baseline
        )
    }

    static func shouldSkipAXStop(
        chatUUID: String,
        chatStore: PersistentChatStore,
        decryptor: ChatMessageDecryptor,
        baseline: StopTurnBaseline? = nil
    ) -> Bool {
        turnState(chatUUID: chatUUID, chatStore: chatStore, decryptor: decryptor, baseline: baseline) == .terminal
    }

    enum TurnState { case unknown, active, terminal }

    static func uniqueUser(_ rows: [MessageMeta], baseline: StopTurnBaseline) -> Bool {
        guard baseline.valid, let user = rows.last, user.pk > baseline.userPK else { return false }
        // Message indices include assistant rows. Compare the predecessor, not index + 1.
        return baseline.userPK == 0 ? rows.count == 1 :
            rows.count == 2 && rows.first?.pk == baseline.userPK
    }

    /// Fails closed when a newer user row exists but filtered queries cannot verify it (null/empty ciphertext).
    static func userProgressIsVerifiable(
        reader: ChatStoreReader,
        chatUUID: String,
        baseline: StopTurnBaseline
    ) throws -> Bool {
        guard baseline.valid else { return false }
        let raw = try reader.rawUserPKs(chatUUID: chatUUID, afterPK: baseline.userPK)
        guard raw.count == 1, let filtered = try reader.latestUserMeta(chatUUID: chatUUID) else { return false }
        return raw.first == filtered.pk
    }

    static func matchesPinnedStore(
        baseline: StopTurnBaseline?,
        generation: UInt64,
        path: String,
        device: UInt64,
        inode: UInt64
    ) -> Bool {
        guard let baseline else { return true }
        if let pinnedGen = baseline.generation, pinnedGen != generation { return false }
        if let pinnedPath = baseline.storePath, !pinnedPath.isEmpty, pinnedPath != path { return false }
        if baseline.storeDevice != 0 || baseline.storeInode != 0 {
            guard baseline.storeDevice == device, baseline.storeInode == inode else { return false }
        }
        return true
    }

    static func turnState(chatUUID: String, chatStore: PersistentChatStore,
                          decryptor: ChatMessageDecryptor, baseline: StopTurnBaseline?) -> TurnState {
        guard !chatUUID.isEmpty else { return .unknown }
        typealias Pair = (assistant: AssistantMessageMeta?, user: MessageMeta?)
        func read() throws -> (value: Pair, generation: UInt64, path: String, device: UInt64, inode: UInt64)? {
            try chatStore.withReaderWithGeneration(expectedPath: baseline?.storePath) { reader in
                try reader.withReadSnapshot {
                    if let baseline {
                        let rows = try reader.userRowsMeta(chatUUID: chatUUID, afterIndex: nil, limit: 2)
                        guard uniqueUser(rows, baseline: baseline) else { throw BindingError.ambiguous }
                        guard try userProgressIsVerifiable(reader: reader, chatUUID: chatUUID, baseline: baseline) else {
                            throw BindingError.ambiguous
                        }
                    }
                    return (try reader.latestAssistantMeta(chatUUID: chatUUID), try reader.latestUserMeta(chatUUID: chatUUID))
                }
            }
        }
        guard let pair = try? read(),
              matchesPinnedStore(
                baseline: baseline,
                generation: pair.generation,
                path: pair.path,
                device: pair.device,
                inode: pair.inode
              ) else { return .unknown }
        guard let user = pair.value.user else { return .unknown }
        let turnStarted = baseline?.effectiveTurnStartedAt()
        let strictBackfill = baseline?.strictLegacyWithoutSendClock == true
        let storePin = baseline.map {
            TurnStoreReadPin(generation: $0.generation, device: $0.storeDevice, inode: $0.storeInode)
        }
        let result = decryptor.readLatestReply(
            chatUUID: chatUUID,
            afterIndex: nil,
            excludingPK: baseline?.assistantPK,
            afterUserIndex: nil,
            excludingUserPK: baseline?.userPK,
            requireNewUserRow: baseline != nil,
            turnStartedAt: turnStarted,
            strictBackfillWithoutTurnClock: strictBackfill,
            expectedStorePath: pair.path,
            expectedStorePin: storePin,
            requiredUser: user
        )
        guard let fresh = try? read(), fresh.generation == pair.generation,
              fresh.value.user == user, fresh.value.assistant == pair.value.assistant else { return .unknown }
        if pair.value.assistant == nil || (pair.value.assistant?.pk ?? 0) <= (baseline?.assistantPK ?? 0) {
            guard case .noNewRow(userRowConfirmed: true) = result else { return .unknown }
            return .active
        }
        guard let assistant = pair.value.assistant, assistant.pk > user.pk,
              assistant.messageIndex >= user.messageIndex,
              case .decrypted(let snapshot) = result, snapshot.pk == assistant.pk,
              snapshot.opt == assistant.opt, !snapshot.controlPlaneTruncated else { return .unknown }
        return isDBTerminal(latestUserMeta: user, latestAssistantMeta: assistant,
                            latestAssistantResult: result, baseline: baseline) ? .terminal : .active
    }

    /// True when the store shows a user row for this turn (after pre-submit baseline).
    static func hasEligibleUserRow(latestUser: MessageMeta?, baseline: StopTurnBaseline?) -> Bool {
        guard let user = latestUser else { return false }
        guard let baseline, baseline.valid else { return false }
        return user.pk > baseline.userPK
    }

    static func evidence(
        for terminal: Bool,
        outcome: StopConversationOutcome,
        axPressed: Bool
    ) -> StopTurnEvidence {
        StopTurnEvidence(
            outcome: outcome,
            stopConfirmed: terminal,
            axPressed: axPressed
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

    /// Full stop path: optional pre-terminal skip, AX press, then bounded read-only DB confirmation.
    static func stopTurn(
        chatUUID: String,
        preflight: () -> StopTurnEvidence?,
        performAXStop: () -> Bool,
        confirmAfterAX: () -> Bool,
        postTerminalCheck: () -> Bool
    ) -> StopTurnExecutionResult {
        if let early = preflight() {
            return StopTurnExecutionResult(evidence: early, legacySuccess: early.stopConfirmed)
        }
        let axPressed = performAXStop()
        if !axPressed {
            let evidence = evidence(for: false, outcome: .axPressFailed, axPressed: false)
            return StopTurnExecutionResult(evidence: evidence, legacySuccess: false)
        }
        let confirmed = confirmAfterAX()
        if confirmed {
            let evidence = evidence(for: true, outcome: .confirmedTerminal, axPressed: true)
            return StopTurnExecutionResult(evidence: evidence, legacySuccess: true)
        }
        if postTerminalCheck() {
            let evidence = evidence(for: true, outcome: .skippedAlreadyTerminal, axPressed: true)
            return StopTurnExecutionResult(evidence: evidence, legacySuccess: true)
        }
        let evidence = evidence(for: false, outcome: .axPressedUnconfirmed, axPressed: true)
        return StopTurnExecutionResult(evidence: evidence, legacySuccess: false)
    }

    /// Polls read-only DB until `shouldSkipAXStop` or budget elapses.
    static func waitForDBTerminalConfirmation(
        chatUUID: String,
        chatStore: PersistentChatStore,
        decryptor: ChatMessageDecryptor,
        baseline: StopTurnBaseline?,
        timeout: TimeInterval,
        interval: TimeInterval = 0.025
    ) -> Bool {
        let deadline = Date().timeIntervalSince1970 + timeout
        while Date().timeIntervalSince1970 < deadline {
            if shouldSkipAXStop(
                chatUUID: chatUUID,
                chatStore: chatStore,
                decryptor: decryptor,
                baseline: baseline
            ) {
                return true
            }
            Thread.sleep(forTimeInterval: interval)
        }
        return shouldSkipAXStop(
            chatUUID: chatUUID,
            chatStore: chatStore,
            decryptor: decryptor,
            baseline: baseline
        )
    }
}