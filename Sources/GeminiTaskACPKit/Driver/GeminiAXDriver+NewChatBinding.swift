import ApplicationServices
import Foundation

extension LiveGeminiAXDriver {
    func snapshotStoreBeforeNewChat(binding: NewChatStoreSnapshot? = nil) throws -> StoreSnapshot {
        let maybeSnapshot: StoreSnapshot?
        do {
            let (snapshot, database) = try chatStore.verifiedSnapshot { reader -> StoreSnapshot in
                let captured = try binding ?? reader.newChatStoreSnapshot()
                let latest = try? reader.latestChatUUID()
                let count = latest.flatMap { id in try? reader.messageCount(chatUUID: id) } ?? 0
                var assistantMeta: AssistantMessageMeta?
                var assistantMetaValid = true
                var userMeta: MessageMeta?
                var userMetaValid = true
                if let latest, !latest.isEmpty {
                    do {
                        assistantMeta = try reader.latestAssistantMeta(chatUUID: latest)
                        assistantMetaValid = true
                    } catch {
                        assistantMetaValid = false
                    }
                    do {
                        userMeta = try reader.latestUserMeta(chatUUID: latest)
                        userMetaValid = true
                    } catch {
                        userMetaValid = false
                    }
                }
                return StoreSnapshot(
                    maxRowID: captured.maxChatRowID,
                    recentIDs: captured.allChatUUIDs,
                    latestUUID: latest,
                    latestCount: count,
                    latestAssistantMeta: assistantMeta,
                    latestAssistantMetaValid: assistantMetaValid,
                    latestUserMeta: userMeta,
                    latestUserMetaValid: userMetaValid,
                    maxMessagePK: captured.maxMessagePK,
                    emptyChatUUIDs: captured.emptyChatUUIDs,
                    zeroMessageChatUUIDs: captured.zeroMessageChatUUIDs,
                    storePath: reader.path
                )
            }
            var pinned = snapshot
            pinned.database = database
            maybeSnapshot = pinned
        } catch let error as DriverError {
            throw error
        } catch {
            throw DriverError(message: "Unable to read Gemini session database snapshot.", stage: .dbSnapshotFailed)
        }
        guard let snapshot = maybeSnapshot else {
            throw DriverError(message: "Unable to read Gemini session database snapshot.", stage: .dbSnapshotFailed)
        }
        return snapshot
    }

    func confirmedUserRow(chatUUID: String, baseline: TurnBaseline) -> Bool {
        guard !chatUUID.isEmpty, baseline.dbBaselineValid else { return false }
        guard baseline.dbUserPK != nil || baseline.turnStartedAt != nil else { return false }
        let afterPK = baseline.dbUserPK ?? 0
        let minCreated: Double?
        if let started = baseline.turnStartedAt {
            let startedRef = Date(timeIntervalSince1970: started).timeIntervalSinceReferenceDate
            if baseline.dbUserPK != nil {
                minCreated = startedRef - NewChatBindingSupport.backfillToleranceSeconds
            } else {
                // Without a dbUserPK lower bound, do not apply the 60s backfill window so
                // recent historical user rows cannot be mistaken for a newly sent turn.
                minCreated = startedRef
            }
        } else {
            minCreated = nil
        }
        guard let (found, database) = try? chatStore.verifiedSnapshot({ reader in
            let raw = try reader.rawUserPKs(chatUUID: chatUUID, afterPK: afterPK)
            guard raw.count == 1 else { return false }
            let rows = try reader.newUserMessageChats(afterMessagePK: afterPK, minCreatedTimestamp: minCreated)
            let matching = rows.filter { $0.chatUUID == chatUUID }
            return matching.count == 1 && matching.first?.messagePK == raw.first
        }) else { return false }
        return found && matchesSendDatabase(database, baseline: baseline)
    }

    private func matchesSendDatabase(_ database: ChatDatabase, baseline: TurnBaseline) -> Bool {
        StopConversationCoordinator.matchesPinnedStore(
            baseline: pinnedStopBaseline(from: baseline), generation: database.generation,
            path: database.path, device: database.device, inode: database.inode
        )
    }

    func verifyFollowupPress(chatUUID: String, baseline: TurnBaseline) throws {
        let (_, database) = try chatStore.verifiedSnapshot { reader in
            guard try reader.verifiedBindingInSnapshot(chatUUID).0 == chatUUID,
                  try reader.rawUserPKs(chatUUID: chatUUID, afterPK: baseline.dbUserPK ?? 0).isEmpty,
                  try reader.latestUserMeta(chatUUID: chatUUID)?.pk == baseline.dbUserPK,
                  try reader.latestAssistantMeta(chatUUID: chatUUID)?.pk == baseline.dbAssistantPK
            else { throw BindingError.ambiguous }
        }
        guard baseline.dbBaselineValid, matchesSendDatabase(database, baseline: baseline) else {
            throw BindingError.unavailable
        }
    }

    func prepareNewChatPress(before: NewChatStoreSnapshot, target: String?, minCreated: Double) throws -> Int64 {
        let (pk, database) = try chatStore.verifiedSnapshot { reader in
            if let target {
                guard try reader.verifiedBindingInSnapshot(target).0 == target,
                      try reader.messageCount(chatUUID: target) == 0 else { throw BindingError.ambiguous }
            }
            return try reader.maxMessagePK() ?? 0
        }
        guard let armedBaseline, matchesSendDatabase(database, baseline: armedBaseline),
              pk >= before.maxMessagePK else { throw BindingError.unavailable }
        var pinned = before
        pinned.maxMessagePK = pk
        newChatPress = (pinned, target, minCreated)
        return pk
    }

    // Called inside the original submit lock. Never switch chats or perform AX work here.
    func recoverCancelledSend(existingChatUUID: String) -> String? {
        guard submitSendPressAttempted, let baseline = armedBaseline, verifyArmedStore() else { return nil }
        let chat: String
        if existingChatUUID.isEmpty {
            guard let press = newChatPress, let captured = selectCapturedChatUUID(
                before: press.before, minCreatedTimestamp: press.minCreated,
                expectedStorePath: baseline.storePath, verifiedTargetUUID: press.target
            ) else { return nil }
            chat = captured
        } else {
            guard confirmedUserRow(chatUUID: existingChatUUID, baseline: baseline) else { return nil }
            chat = existingChatUUID
        }
        guard verifySubmitTarget(chat, creating: existingChatUUID.isEmpty, expectedPath: baseline.storePath) else {
            return nil
        }
        inFlightSubmittedBaselineChat = chat
        let stop = pinnedStopBaseline(from: baseline)
        inFlightSubmittedBaseline = stop
        commitBaseline(chatUUID: chat, stopBaseline: stop)
        return chat
    }

    func hasNewEligibleUserRow(
        before: NewChatStoreSnapshot,
        minCreatedTimestamp: Double,
        expectedStorePath: String? = nil,
        verifiedTargetUUID: String? = nil
    ) -> Bool {
        selectCapturedChatUUID(before: before, minCreatedTimestamp: minCreatedTimestamp,
                               expectedStorePath: expectedStorePath, verifiedTargetUUID: verifiedTargetUUID) != nil
    }

    func assistantMeta(_ chatUUID: String) -> (index: Int, byteSize: Int) {
        guard !chatUUID.isEmpty else { return (0, 0) }
        let meta: (Int, Int)? = try? chatStore.withReader { reader in
            guard let assistant = try reader.latestTurns(chatUUID: chatUUID).assistant else {
                return (0, 0)
            }
            return (assistant.index, assistant.byteSize)
        }
        return meta ?? (0, 0)
    }

    func captureChatUUID(
        before: NewChatStoreSnapshot,
        turnStartedAt: Date,
        shouldCancel: (() -> Bool)? = nil,
        confirm: SubmitConfirmReason = .unknown,
        initialDeadlineSeconds: TimeInterval = 8.0,
        expectedStorePath: String? = nil,
        verifiedTargetUUID: String? = nil
    ) throws -> (chatUUID: String, hasUserRow: Bool, failedTurnRetried: Bool) {
        let pinTarget = verifiedTargetUUID?.isEmpty == false ? verifiedTargetUUID : nil
        let invocationStarted = CFAbsoluteTimeGetCurrent()
        let deadline = invocationStarted + min(initialDeadlineSeconds, FailedTurnRetryGuard.captureChatUUIDWallCapSeconds)
        var lastSignInCheck = -Double.infinity
        let minCreated = NewChatBindingSupport.minCreatedTimestamp(turnStartedAt: turnStartedAt)

        func maybeThrowSignedOut(at now: CFAbsoluteTime) throws {
            let elapsed = now - invocationStarted
            guard elapsed >= 2.0, now - lastSignInCheck >= 2.0 else { return }
            lastSignInCheck = now
            guard let signInVisible = boundedSignInVisibleForCaptureTimeout(shouldCancel: shouldCancel),
                  signInVisible else {
                return
            }
            let deltas = computeSubmitTimeoutDBDeltas(before: before, minCreatedTimestamp: minCreated)
            guard SubmitTimeoutSignInGuard.shouldFailSignedOut(
                signInVisible: true,
                dbChatDelta: deltas.0,
                dbUserDelta: deltas.1
            ) else {
                return
            }
            let elapsedMs = Int((elapsed * 1000).rounded())
            recordSubmitTimeoutSnapshot(captureSubmitTimeoutSnapshot(
                phase: .captureChatUUIDSignIn,
                confirm: confirm,
                elapsedMs: elapsedMs,
                before: before,
                includeDBDeltas: true,
                minCreatedTimestamp: minCreated,
                axErr: 0,
                shouldCancel: shouldCancel,
                sidebarCandidateIDs: Set()
            ))
            throw DriverError(message: Self.signInMessage, kind: .notSignedIn)
        }

        // An empty chat or a failure card cannot establish ownership of Send.
        // On cancellation, allow only the final read-only database check.
        while true {
            let gen = eventMonitor.currentGeneration()
            let now = CFAbsoluteTimeGetCurrent()
            let cancelled = shouldCancel?() == true
            if let chosen = selectCapturedChatUUID(
                before: before, minCreatedTimestamp: minCreated,
                expectedStorePath: expectedStorePath, verifiedTargetUUID: pinTarget
            ) {
                return (chosen, true, false)
            }
            if cancelled || shouldCancel?() == true {
                throw DriverError(message: L10n.Errors.renderKind(.axLockCancelled, locale: .en),
                                  kind: .axLockCancelled)
            }
            if now >= deadline { break }
            try maybeThrowSignedOut(at: now)
            eventMonitor.wait(after: gen, timeout: min(0.05, deadline - now), coalesce: 0.005)
        }
        recordSubmitTimeoutSnapshot(captureSubmitTimeoutSnapshot(
            phase: .captureChatUUIDTimeout, confirm: confirm,
            elapsedMs: Int((CFAbsoluteTimeGetCurrent() - invocationStarted) * 1000),
            before: before, includeDBDeltas: true, minCreatedTimestamp: minCreated,
            axErr: 0, shouldCancel: shouldCancel, sidebarCandidateIDs: Set(), retryClicked: false
        ))
        throw DriverError(
            message: "MAYBE_SENT: No new ZCHATUUID was observed after sending. To avoid duplicate sending, send was not clicked again.",
            maybeSent: true,
            kind: .maybeSent
        )
    }

    private func selectCapturedChatUUID(
        before: NewChatStoreSnapshot,
        minCreatedTimestamp: Double,
        expectedStorePath: String?,
        verifiedTargetUUID: String?
    ) -> String? {
        try? chatStore.withReader(expectedPath: expectedStorePath) { reader -> String in
            try reader.withReadSnapshot {
                let raw = try reader.newUserMessageChats(
                    afterMessagePK: before.maxMessagePK, minCreatedTimestamp: nil, requireCiphertext: false
                )
                if verifiedTargetUUID == nil,
                   NewChatBindingSupport.hasConflictingZeroMessageUserRow(
                       raw, before: before, minCreatedTimestamp: minCreatedTimestamp
                   ) {
                    throw BindingError.ambiguous
                }
                let candidates = NewChatBindingSupport.eligibleNewUserMessages(
                    raw, before: before, prewarmedPlaceholderUUID: verifiedTargetUUID
                ).filter { verifiedTargetUUID == nil || $0.chatUUID == verifiedTargetUUID }
                guard candidates.count == 1, let chosen = candidates.first,
                      try reader.newUserMessageChats(
                          afterMessagePK: before.maxMessagePK, minCreatedTimestamp: minCreatedTimestamp
                      ).contains(chosen)
                else { throw BindingError.ambiguous }
                return chosen.chatUUID
            }
        }
    }
}
