import ApplicationServices
import Foundation

extension LiveGeminiAXDriver {
    func snapshotStoreBeforeNewChat(binding: NewChatStoreSnapshot? = nil) throws -> StoreSnapshot {
        let maybeSnapshot: StoreSnapshot?
        do {
            maybeSnapshot = try chatStore.withReader({ reader -> StoreSnapshot in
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
                    storePath: reader.path
                )
            })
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
        let expectedPath = baseline.storePath
        let found: Bool = (try? chatStore.withReader(expectedPath: expectedPath) { reader in
            let rows = try reader.newUserMessageChats(
                afterMessagePK: afterPK,
                minCreatedTimestamp: minCreated
            )
            return rows.contains(where: { $0.chatUUID == chatUUID })
        }) ?? false
        return found
    }

    func hasNewEligibleUserRow(
        before: NewChatStoreSnapshot,
        minCreatedTimestamp: Double,
        expectedStorePath: String? = nil
    ) -> Bool {
        let found: Bool = (try? chatStore.withReader(expectedPath: expectedStorePath) { reader in
            let rows = try reader.newUserMessageChats(
                afterMessagePK: before.maxMessagePK,
                minCreatedTimestamp: minCreatedTimestamp
            )
            let eligible = NewChatBindingSupport.eligibleNewUserMessages(
                rows,
                before: before,
                prewarmedPlaceholderUUID: nil
            )
            return !eligible.isEmpty
        }) ?? false
        return found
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
        previousLatest: String?,
        turnStartedAt: Date,
        shouldCancel: (() -> Bool)? = nil,
        confirm: SubmitConfirmReason = .unknown,
        initialSelection: SidebarSelectionReadResult = .unreadable,
        allowFailedCardRetry: Bool = true,
        alreadyRetried: Bool = false,
        initialDeadlineSeconds: TimeInterval = 8.0,
        expectedStorePath: String? = nil
    ) throws -> (chatUUID: String, hasUserRow: Bool, failedTurnRetried: Bool) {
        let invocationStarted = CFAbsoluteTimeGetCurrent()
        var phaseStartedAt = invocationStarted
        var deadline = phaseStartedAt + initialDeadlineSeconds
        let wallDeadline = invocationStarted + FailedTurnRetryGuard.captureChatUUIDWallCapSeconds
        var lastSidebarCheck = phaseStartedAt
        var lastSignInCheck = -Double.infinity
        var lastFailedCardCheck = -Double.infinity
        var retryAttempted = alreadyRetried
        var failedTurnRetried = alreadyRetried
        var lastFailedCardPresent: Bool?
        let minCreated = NewChatBindingSupport.minCreatedTimestamp(turnStartedAt: turnStartedAt)

        func effectiveDeadline() -> CFAbsoluteTime {
            min(deadline, wallDeadline)
        }

        func throwIfCancelled() throws -> (chatUUID: String, hasUserRow: Bool, failedTurnRetried: Bool)? {
            guard shouldCancel?() == true else { return nil }
            if let chosen = selectCapturedChatUUID(
                before: before,
                minCreatedTimestamp: minCreated,
                allowPriority2: true,
                allowPriority2WithoutMessages: true,
                allowSidebarFallback: false,
                performSidebarAX: false,
                deadline: CFAbsoluteTimeGetCurrent(),
                expectedStorePath: expectedStorePath
            ) {
                return (chosen.chatUUID, chosen.hasUserRow, failedTurnRetried)
            }
            throw DriverError(
                message: L10n.Errors.renderKind(.axLockCancelled, locale: .en),
                kind: .axLockCancelled
            )
        }

        func maybeThrowSignedOut(at now: CFAbsoluteTime) throws {
            let elapsed = now - phaseStartedAt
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

        func acceptBinding(_ chosen: (chatUUID: String, hasUserRow: Bool), remaining: TimeInterval) -> (chatUUID: String, hasUserRow: Bool, failedTurnRetried: Bool)? {
            if chosen.hasUserRow {
                return (chosen.chatUUID, true, failedTurnRetried)
            }
            if retryAttempted {
                guard FailedTurnRetryGuard.permitsEmptyChatBindingAfterRetry(
                    retryAttempted: true,
                    remaining: remaining,
                    failedCardPresent: nil
                ) else {
                    return nil
                }
                guard let probe = probeFailedTurnRetryCandidateLocked(
                    before: before,
                    initialSelection: initialSelection,
                    minCreatedTimestamp: minCreated,
                    shouldCancel: shouldCancel
                ) else {
                    return nil
                }
                lastFailedCardPresent = probe.context.failedCard
                guard probe.context.failedCard == false else {
                    return nil
                }
                return (chosen.chatUUID, false, failedTurnRetried)
            }
            guard allowFailedCardRetry, confirm != .dbUser, confirm != .dbFallback else {
                return (chosen.chatUUID, false, failedTurnRetried)
            }
            if let probe = probeFailedTurnRetryCandidateLocked(
                before: before,
                initialSelection: initialSelection,
                minCreatedTimestamp: minCreated,
                shouldCancel: shouldCancel
            ) {
                lastFailedCardPresent = probe.context.failedCard
                if let clicked = clickFailedTurnRetryIfEligible(
                    using: probe,
                    before: before,
                    initialSelection: initialSelection,
                    minCreated: minCreated,
                    confirm: confirm,
                    retryAttempted: retryAttempted,
                    shouldCancel: shouldCancel,
                    phase: .captureChatUUIDFailedTurn,
                    elapsedBase: invocationStarted
                ) {
                    retryAttempted = true
                    failedTurnRetried = clicked
                    lastFailedCardPresent = nil
                    phaseStartedAt = CFAbsoluteTimeGetCurrent()
                    deadline = phaseStartedAt + FailedTurnRetryGuard.postRetryDeadlineSeconds
                    lastFailedCardCheck = -Double.infinity
                    return nil
                }
                if probe.context.failedCard == true {
                    return nil
                }
            }
            return (chosen.chatUUID, false, failedTurnRetried)
        }

        while CFAbsoluteTimeGetCurrent() < effectiveDeadline() {
            if let chosen = try throwIfCancelled() { return chosen }
            let gen = eventMonitor.currentGeneration()
            let now = CFAbsoluteTimeGetCurrent()
            let elapsed = now - phaseStartedAt
            let remaining = effectiveDeadline() - now
            try maybeThrowSignedOut(at: now)
            if allowFailedCardRetry,
               confirm != .dbUser,
               confirm != .dbFallback,
               !retryAttempted,
               elapsed >= 1.0,
               now - lastFailedCardCheck >= 1.0 {
                lastFailedCardCheck = now
                if let probe = probeFailedTurnRetryCandidateLocked(
                    before: before,
                    initialSelection: initialSelection,
                    minCreatedTimestamp: minCreated,
                    shouldCancel: shouldCancel
                ) {
                    lastFailedCardPresent = probe.context.failedCard
                    if let clicked = clickFailedTurnRetryIfEligible(
                        using: probe,
                        before: before,
                        initialSelection: initialSelection,
                        minCreated: minCreated,
                        confirm: confirm,
                        retryAttempted: retryAttempted,
                        shouldCancel: shouldCancel,
                        phase: .captureChatUUIDFailedTurn,
                        elapsedBase: invocationStarted
                    ) {
                        retryAttempted = true
                        failedTurnRetried = clicked
                        lastFailedCardPresent = nil
                        phaseStartedAt = CFAbsoluteTimeGetCurrent()
                        deadline = phaseStartedAt + FailedTurnRetryGuard.postRetryDeadlineSeconds
                        lastFailedCardCheck = -Double.infinity
                        continue
                    }
                }
            }
            var allowPriority2 = elapsed >= 0.45
            var allowPriority2WithoutMessages = remaining <= 0.6
            var allowSidebarFallback = elapsed >= 0.45 && now - lastSidebarCheck >= 0.25
            if retryAttempted {
                let permitsEmpty = FailedTurnRetryGuard.permitsEmptyChatBindingAfterRetry(
                    retryAttempted: true,
                    remaining: remaining,
                    failedCardPresent: lastFailedCardPresent
                )
                if !permitsEmpty {
                    allowPriority2 = false
                    allowPriority2WithoutMessages = false
                    allowSidebarFallback = false
                }
            }
            if allowSidebarFallback {
                lastSidebarCheck = now
            }
            if let chosen = selectCapturedChatUUID(
                before: before,
                minCreatedTimestamp: minCreated,
                allowPriority2: allowPriority2,
                allowPriority2WithoutMessages: allowPriority2WithoutMessages,
                allowSidebarFallback: allowSidebarFallback,
                performSidebarAX: true,
                deadline: effectiveDeadline(),
                expectedStorePath: expectedStorePath
            ) {
                if let accepted = acceptBinding(chosen, remaining: remaining) {
                    return accepted
                }
            }
            if remaining <= 0 { break }
            eventMonitor.wait(after: gen, timeout: min(0.05, remaining), coalesce: 0.005)
        }
        if let chosen = try throwIfCancelled() { return chosen }
        let finalNow = CFAbsoluteTimeGetCurrent()
        try maybeThrowSignedOut(at: finalNow)
        var cachedFinalProbe: (context: FailedTurnRetryProbeContext, button: AXUIElement?)?
        var ranFinalProbe = false
        if let chosen = selectCapturedChatUUID(
            before: before,
            minCreatedTimestamp: minCreated,
            allowPriority2: true,
            allowPriority2WithoutMessages: true,
            allowSidebarFallback: true,
            performSidebarAX: true,
            deadline: min(effectiveDeadline(), CFAbsoluteTimeGetCurrent() + 0.35),
            expectedStorePath: expectedStorePath
        ) {
            if chosen.hasUserRow {
                return (chosen.chatUUID, true, failedTurnRetried)
            }
            if lastFailedCardPresent == nil || retryAttempted {
                cachedFinalProbe = probeFailedTurnRetryCandidateLocked(
                    before: before,
                    initialSelection: initialSelection,
                    minCreatedTimestamp: minCreated,
                    shouldCancel: shouldCancel
                )
                ranFinalProbe = true
                lastFailedCardPresent = cachedFinalProbe?.context.failedCard
            }
            if lastFailedCardPresent != true,
               FailedTurnRetryGuard.permitsEmptyChatBindingAfterRetry(
                   retryAttempted: retryAttempted,
                   remaining: 0,
                   failedCardPresent: lastFailedCardPresent
               ),
               (!retryAttempted || lastFailedCardPresent == false) {
                return (chosen.chatUUID, false, failedTurnRetried)
            }
        }
        if let previousLatest,
           before.emptyChatUUIDs.contains(previousLatest) {
            let eligible: [NewUserMessageCandidate] = (try? chatStore.withReader(expectedPath: expectedStorePath) { reader in
                try reader.newUserMessageChats(
                    afterMessagePK: before.maxMessagePK,
                    minCreatedTimestamp: minCreated
                )
            }) ?? []
            let filtered = NewChatBindingSupport.eligibleNewUserMessages(
                eligible,
                before: before,
                prewarmedPlaceholderUUID: nil
            )
            if Set(filtered.map(\.chatUUID)) == [previousLatest] {
                return (previousLatest, true, failedTurnRetried)
            }
        }
        if !ranFinalProbe {
            cachedFinalProbe = probeFailedTurnRetryCandidateLocked(
                before: before,
                initialSelection: initialSelection,
                minCreatedTimestamp: minCreated,
                shouldCancel: shouldCancel
            )
        }
        try throwCaptureFailedTurnFinalOrMaybeSent(
            using: cachedFinalProbe,
            before: before,
            initialSelection: initialSelection,
            minCreated: minCreated,
            confirm: confirm,
            retryAttempted: retryAttempted,
            shouldCancel: shouldCancel,
            startedAt: invocationStarted,
            phase: .captureChatUUIDTimeout
        )
    }

    func clickFailedTurnRetryIfEligible(
        before: NewChatStoreSnapshot,
        initialSelection: SidebarSelectionReadResult,
        minCreated: Double,
        confirm: SubmitConfirmReason,
        retryAttempted: Bool,
        shouldCancel: (() -> Bool)?,
        phase: SubmitTimeoutPhase,
        elapsedBase: CFAbsoluteTime
    ) -> Bool? {
        if shouldCancel?() == true || isScreenLocked() || isDisplayAsleep() { return nil }
        guard let probe = probeFailedTurnRetryCandidateLocked(
            before: before,
            initialSelection: initialSelection,
            minCreatedTimestamp: minCreated,
            shouldCancel: shouldCancel
        ) else { return nil }
        return clickFailedTurnRetryIfEligible(
            using: probe,
            before: before,
            initialSelection: initialSelection,
            minCreated: minCreated,
            confirm: confirm,
            retryAttempted: retryAttempted,
            shouldCancel: shouldCancel,
            phase: phase,
            elapsedBase: elapsedBase
        )
    }

    func clickFailedTurnRetryIfEligible(
        using probe: (context: FailedTurnRetryProbeContext, button: AXUIElement?),
        before: NewChatStoreSnapshot,
        initialSelection: SidebarSelectionReadResult,
        minCreated: Double,
        confirm: SubmitConfirmReason,
        retryAttempted: Bool,
        shouldCancel: (() -> Bool)?,
        phase: SubmitTimeoutPhase,
        elapsedBase: CFAbsoluteTime
    ) -> Bool? {
        if shouldCancel?() == true || isScreenLocked() || isDisplayAsleep() { return nil }
        let ctx = probe.context
        let selectionSafe = FailedTurnRetryGuard.selectionSafe(
            before: before,
            initialSelection: initialSelection,
            liveSelection: ctx.liveSelection,
            selectedChatUUID: ctx.resolvedSelectedChatUUID,
            nonSpacerRowCount: ctx.nonSpacerRowCount
        )
        let eligible = FailedTurnRetryGuard.RetryEligibility(
            retryAttempted: retryAttempted,
            confirm: confirm,
            dbUserDelta: ctx.dbUserDelta,
            signInVisible: ctx.signInVisible,
            stopAX: ctx.stopAX,
            failedCard: ctx.failedCard,
            tryAgainEnabled: ctx.tryAgainEnabled,
            selectionSafe: selectionSafe,
            cancelledOrLocked: false
        )
        guard FailedTurnRetryGuard.shouldAttemptRetry(eligible), let button = probe.button else { return nil }
        var pressErr: Int32 = 0
        preservingFocus("retryFailedTurn", settleMs: 40) {
            pressErr = axPress(button, timeout: 0.75).rawValue
        }
        let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - elapsedBase) * 1000).rounded())
        StderrLog.write(
            "failed_turn_retry phase=\(phase.rawValue) clicked=1 axErr=\(pressErr) elapsedMs=\(elapsedMs) dbUserDelta=\(ctx.dbUserDelta ?? -1) failedCard=1"
        )
        return true
    }

    func throwCaptureFailedTurnFinalOrMaybeSent(
        before: NewChatStoreSnapshot,
        initialSelection: SidebarSelectionReadResult,
        minCreated: Double,
        confirm: SubmitConfirmReason,
        retryAttempted: Bool,
        shouldCancel: (() -> Bool)?,
        startedAt: CFAbsoluteTime,
        phase: SubmitTimeoutPhase
    ) throws -> Never {
        let probe = probeFailedTurnRetryCandidateLocked(
            before: before,
            initialSelection: initialSelection,
            minCreatedTimestamp: minCreated,
            shouldCancel: shouldCancel
        )
        try throwCaptureFailedTurnFinalOrMaybeSent(
            using: probe,
            before: before,
            initialSelection: initialSelection,
            minCreated: minCreated,
            confirm: confirm,
            retryAttempted: retryAttempted,
            shouldCancel: shouldCancel,
            startedAt: startedAt,
            phase: phase
        )
    }

    func throwCaptureFailedTurnFinalOrMaybeSent(
        using probe: (context: FailedTurnRetryProbeContext, button: AXUIElement?)?,
        before: NewChatStoreSnapshot,
        initialSelection: SidebarSelectionReadResult,
        minCreated: Double,
        confirm: SubmitConfirmReason,
        retryAttempted: Bool,
        shouldCancel: (() -> Bool)?,
        startedAt: CFAbsoluteTime,
        phase: SubmitTimeoutPhase
    ) throws -> Never {
        let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - startedAt) * 1000).rounded())
        let ctx = probe?.context
        let selectionSafe = ctx.map {
            FailedTurnRetryGuard.selectionSafe(
                before: before,
                initialSelection: initialSelection,
                liveSelection: $0.liveSelection,
                selectedChatUUID: $0.resolvedSelectedChatUUID,
                nonSpacerRowCount: $0.nonSpacerRowCount
            )
        } ?? false
        let definitive = FailedTurnRetryGuard.shouldFailDefinitive(
            dbUserDelta: ctx?.dbUserDelta,
            failedCard: ctx?.failedCard,
            stopAX: ctx?.stopAX,
            signInVisible: ctx?.signInVisible,
            selectionSafe: selectionSafe,
            retryAttempted: retryAttempted
        )
        let failedPhase: SubmitTimeoutPhase = phase == .writeSendMaybeSent ? .writeSendFailedTurn : .captureChatUUIDFailedTurn
        recordSubmitTimeoutSnapshot(captureSubmitTimeoutSnapshot(
            phase: definitive ? failedPhase : phase,
            confirm: confirm,
            elapsedMs: elapsedMs,
            before: before,
            includeDBDeltas: true,
            minCreatedTimestamp: minCreated,
            axErr: 0,
            shouldCancel: shouldCancel,
            sidebarCandidateIDs: Set(),
            retryClicked: retryAttempted ? true : false
        ))
        if definitive {
            throw DriverError(
                message: L10n.Errors.renderKind(.failedTurnError(retried: retryAttempted), locale: .en),
                maybeSent: false,
                kind: .failedTurnError(retried: retryAttempted)
            )
        }
        throw DriverError(
            message: "MAYBE_SENT: No new ZCHATUUID was observed after sending. To avoid duplicate sending, send was not clicked again.",
            maybeSent: true,
            kind: .maybeSent
        )
    }

    func selectCapturedChatUUID(
        before: NewChatStoreSnapshot,
        minCreatedTimestamp: Double,
        allowPriority2: Bool,
        allowPriority2WithoutMessages: Bool,
        allowSidebarFallback: Bool,
        performSidebarAX: Bool,
        deadline: CFAbsoluteTime,
        expectedStorePath: String? = nil
    ) -> (chatUUID: String, hasUserRow: Bool)? {
        let loaded: (
            messages: [NewUserMessageCandidate],
            rows: [NewChatRowCandidate]
        )? = try? chatStore.withReader(expectedPath: expectedStorePath) { reader in
            (
                try reader.newUserMessageChats(
                    afterMessagePK: before.maxMessagePK,
                    minCreatedTimestamp: minCreatedTimestamp
                ),
                try reader.chats(afterRowID: before.maxChatRowID)
            )
        }
        let messages = loaded?.messages ?? []
        let rows = loaded?.rows ?? []
        let messageChatUUIDs = Set(messages.map(\.chatUUID))
        let bindingCandidateUUIDs: Set<String> = {
            var ids = messageChatUUIDs
            for row in rows where row.chatRowID > before.maxChatRowID {
                ids.insert(row.chatUUID)
            }
            return ids
        }()
        let axPlan = NewChatBindingSupport.captureAXRequirement(
            before: before,
            newUserMessages: messages,
            newChatRows: rows,
            prewarmedPlaceholderUUID: nil,
            allowPriority2: allowPriority2,
            allowPriority2WithoutMessages: allowPriority2WithoutMessages,
            allowSidebarFallback: allowSidebarFallback
        )

        func bindingResult(_ chatUUID: String) -> (chatUUID: String, hasUserRow: Bool) {
            (chatUUID, messageChatUUIDs.contains(chatUUID))
        }

        func dbOnly(selectedSidebarUUID: String?) -> (chatUUID: String, hasUserRow: Bool)? {
            guard let chosen = NewChatBindingSupport.selectNewChatUUID(
                before: before,
                newUserMessages: messages,
                newChatRows: rows,
                sidebar: [],
                prewarmedPlaceholderUUID: nil,
                selectedSidebarUUID: selectedSidebarUUID,
                allowPriority2: allowPriority2,
                allowPriority2WithoutMessages: allowPriority2WithoutMessages,
                allowSidebarFallback: false
            ) else { return nil }
            return bindingResult(chosen)
        }

        if axPlan == .none {
            return dbOnly(selectedSidebarUUID: nil)
        }

        if !performSidebarAX {
            return dbOnly(selectedSidebarUUID: nil)
        }

        guard let app = GeminiAX.runningApplication(),
              let (_, window) = cachedWindow(for: app) else {
            return nil
        }
        let container = cachedSidebarContainer(in: window)

        switch axPlan {
        case .none:
            return dbOnly(selectedSidebarUUID: nil)

        case .selectedUUIDOnly:
            var selectedSidebarUUID = selectedSidebarChatUUID(
                in: window,
                sidebar: container,
                deadline: deadline
            )
            if let rawSelected = selectedSidebarUUID, !bindingCandidateUUIDs.contains(rawSelected),
               let map = try? chatStore.withReader(expectedPath: expectedStorePath, { try $0.sidebarChatMetas(matching: [rawSelected]) }),
               let resolved = map[rawSelected]?.chatUUID, !resolved.isEmpty {
                selectedSidebarUUID = resolved
            }
            return dbOnly(selectedSidebarUUID: selectedSidebarUUID)

        case .fullSidebarScan:
            guard allowSidebarFallback else { return nil }
            let snapshot = collectSidebarButtonSnapshot(in: window, sidebar: container, deadline: deadline)
            let identifiers = snapshot.conversationIDs
            let metas: [String: ChatStoreReader.SidebarChatMeta]
            do {
                guard let loaded = try chatStore.withReader(expectedPath: expectedStorePath, { try $0.sidebarChatMetas(matching: identifiers) })
                else { return nil }
                metas = loaded
            } catch {
                return nil
            }
            var bindingRows: [NewChatBindingSupport.SidebarBindingRow] = []
            bindingRows.reserveCapacity(snapshot.entries.count)
            for entry in snapshot.entries {
                let suffix = GeminiAX.sidebarSuffix(entry.identifier)
                guard !suffix.isEmpty else { continue }
                let meta = metas[suffix] ?? metas[entry.identifier]
                let chatUUID = meta?.chatUUID ?? suffix
                bindingRows.append(NewChatBindingSupport.SidebarBindingRow(
                    identifier: suffix,
                    chatUUID: chatUUID,
                    isSelected: entry.isSelected,
                    chatRowID: meta?.rowID,
                    messageCount: meta?.messageCount ?? 0,
                    hasRecentUserMessage: messageChatUUIDs.contains(chatUUID)
                ))
            }
            let built = NewChatBindingSupport.sidebarCandidates(from: bindingRows)
            guard let chosen = NewChatBindingSupport.selectNewChatUUID(
                before: before,
                newUserMessages: messages,
                newChatRows: rows,
                sidebar: built.candidates,
                prewarmedPlaceholderUUID: nil,
                selectedSidebarUUID: built.selectedChatUUID,
                allowPriority2: allowPriority2,
                allowPriority2WithoutMessages: allowPriority2WithoutMessages,
                allowSidebarFallback: true
            ) else { return nil }
            return bindingResult(chosen)
        }
    }
}
