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
                    emptyChatUUIDs: captured.emptyChatUUIDs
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
        let found: Bool = (try? chatStore.withReader { reader in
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
        minCreatedTimestamp: Double
    ) -> Bool {
        let found: Bool = (try? chatStore.withReader { reader in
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
        confirm: SubmitConfirmReason = .unknown
    ) throws -> (chatUUID: String, hasUserRow: Bool) {
        let startedAt = CFAbsoluteTimeGetCurrent()
        let deadline = startedAt + 8
        var lastSidebarCheck = startedAt
        var lastSignInCheck = -Double.infinity
        let minCreated = NewChatBindingSupport.minCreatedTimestamp(turnStartedAt: turnStartedAt)

        func throwIfCancelled() throws -> (chatUUID: String, hasUserRow: Bool)? {
            guard shouldCancel?() == true else { return nil }
            if let chosen = selectCapturedChatUUID(
                before: before,
                minCreatedTimestamp: minCreated,
                allowPriority2: true,
                allowPriority2WithoutMessages: true,
                allowSidebarFallback: false,
                allowAmbiguousFallback: false,
                performSidebarAX: false,
                deadline: CFAbsoluteTimeGetCurrent()
            ) {
                return chosen
            }
            throw DriverError(
                message: L10n.Errors.renderKind(.axLockCancelled, locale: .en),
                kind: .axLockCancelled
            )
        }

        func maybeThrowSignedOut(at now: CFAbsoluteTime) throws {
            let elapsed = now - startedAt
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

        while CFAbsoluteTimeGetCurrent() < deadline {
            if let chosen = try throwIfCancelled() { return chosen }
            let gen = eventMonitor.currentGeneration()
            let now = CFAbsoluteTimeGetCurrent()
            let elapsed = now - startedAt
            let remaining = deadline - now
            try maybeThrowSignedOut(at: now)
            let allowPriority2 = elapsed >= 0.45
            let allowPriority2WithoutMessages = remaining <= 0.6
            let allowSidebarFallback = elapsed >= 0.45 && now - lastSidebarCheck >= 0.25
            if allowSidebarFallback {
                lastSidebarCheck = now
            }
            if let chosen = selectCapturedChatUUID(
                before: before,
                minCreatedTimestamp: minCreated,
                allowPriority2: allowPriority2,
                allowPriority2WithoutMessages: allowPriority2WithoutMessages,
                allowSidebarFallback: allowSidebarFallback,
                allowAmbiguousFallback: false,
                performSidebarAX: true,
                deadline: deadline
            ) {
                return chosen
            }
            if remaining <= 0 { break }
            eventMonitor.wait(after: gen, timeout: min(0.05, remaining), coalesce: 0.005)
        }
        if let chosen = try throwIfCancelled() { return chosen }
        let finalNow = CFAbsoluteTimeGetCurrent()
        try maybeThrowSignedOut(at: finalNow)
        if let chosen = selectCapturedChatUUID(
            before: before,
            minCreatedTimestamp: minCreated,
            allowPriority2: true,
            allowPriority2WithoutMessages: true,
            allowSidebarFallback: true,
            allowAmbiguousFallback: true,
            performSidebarAX: false,
            deadline: deadline
        ) {
            return chosen
        }
        if let previousLatest,
           before.emptyChatUUIDs.contains(previousLatest) {
            let recentUser: Bool = (try? chatStore.withReader { reader in
                try reader.newUserMessageChats(
                    afterMessagePK: before.maxMessagePK,
                    minCreatedTimestamp: minCreated
                ).contains(where: { $0.chatUUID == previousLatest })
            }) ?? false
            if recentUser {
                return (previousLatest, true)
            }
        }
        let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - startedAt) * 1000).rounded())
        recordSubmitTimeoutSnapshot(captureSubmitTimeoutSnapshot(
            phase: .captureChatUUIDTimeout,
            confirm: confirm,
            elapsedMs: elapsedMs,
            before: before,
            includeDBDeltas: true,
            minCreatedTimestamp: minCreated,
            axErr: 0,
            shouldCancel: shouldCancel,
            sidebarCandidateIDs: Set()
        ))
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
        allowAmbiguousFallback: Bool,
        performSidebarAX: Bool,
        deadline: CFAbsoluteTime
    ) -> (chatUUID: String, hasUserRow: Bool)? {
        let loaded: (
            messages: [NewUserMessageCandidate],
            rows: [NewChatRowCandidate]
        )? = try? chatStore.withReader { reader in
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
                allowSidebarFallback: false,
                allowAmbiguousFallback: allowAmbiguousFallback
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
               let map = try? chatStore.withReader({ try $0.sidebarChatMetas(matching: [rawSelected]) }),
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
                guard let loaded = try chatStore.withReader({ try $0.sidebarChatMetas(matching: identifiers) })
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
                allowSidebarFallback: true,
                allowAmbiguousFallback: allowAmbiguousFallback
            ) else { return nil }
            return bindingResult(chosen)
        }
    }
}
