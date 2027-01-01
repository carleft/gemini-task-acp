import Foundation

extension LiveGeminiAXDriver {
    func observationImpl(chatUUID: String) -> TurnObservation {
        lastObservedGeneration = eventMonitor.currentGeneration()
        ensureWALWatch()
        guard GeminiAX.runningApplication() != nil else {
            return TurnObservation(markdown: "", stopVisible: false, byteSize: 0, error: "Gemini.app is not running")
        }
        let observation = dbAwareObservation(chatUUID: chatUUID)
        if !chatUUID.isEmpty {
            touchSession(chatUUID)
        }
        return observation
    }

    func checkDecrypt(
        chatUUID: String? = nil,
        allowInteraction: Bool = RuntimeConfig.keychainInteractionAllowed()
    ) -> DecryptCheckReport {
        decryptor.checkDecrypt(chatUUID: chatUUID, allowInteraction: allowInteraction)
    }

    func ensureWALWatch() {
        let path = chatStore.currentPath()
        if path != watchedStorePath {
            watchedStorePath = path
            walWatcher.watch(storePath: path)
        }
    }

    func dbAwareObservation(chatUUID: String) -> TurnObservation {
        var state = turnReplyStates[chatUUID] ?? TurnReplyState()
        let baseline = baselines[chatUUID] ?? .empty
        if !baseline.dbBaselineValid {
            let err = TurnObservation(
                markdown: "",
                stopVisible: true,
                byteSize: baseline.assistantByteSize,
                blocksFinish: true,
                error: "DB baseline is invalid; cannot safely read conversation history",
                replyFromDB: true,
                dbDiagnostic: "invalid-baseline",
                dbCompletion: .streaming
            )
            if !chatUUID.isEmpty {
                turnReplyStates[chatUUID] = state
            }
            return err
        }
        let storePin = TurnStoreReadPin(
            generation: baseline.storeGeneration,
            device: baseline.storeDevice,
            inode: baseline.storeInode
        )
        let pinActive = baseline.storeGeneration != nil
            || baseline.storeDevice != 0
            || baseline.storeInode != 0
        let read = decryptor.readLatestReplyWithClaim(
            chatUUID: chatUUID,
            afterIndex: baseline.dbAssistantIndex,
            excludingPK: baseline.dbAssistantPK,
            afterUserIndex: baseline.dbUserIndex,
            excludingUserPK: baseline.dbUserPK,
            requireNewUserRow: baseline.requireNewUserRow,
            turnStartedAt: baseline.turnStartedAt,
            strictBackfillWithoutTurnClock: baseline.turnStartedAt == nil,
            expectedStorePath: baseline.storePath,
            expectedStorePin: pinActive ? storePin : nil,
            requiredUser: state.claimedUserMeta,
            enforceUniqueNewUser: baseline.requireNewUserRow
        )
        let result = read.result
        if let claimed = read.claimedUser {
            if state.claimedUserMeta == nil {
                state.claimedUserMeta = claimed
                if !claimed.messageUUID.isEmpty {
                    state.claimedUserUUID = claimed.messageUUID
                }
            } else if state.claimedUserMeta?.pk == claimed.pk,
                      state.claimedUserUUID == nil,
                      !claimed.messageUUID.isEmpty {
                state.claimedUserMeta = claimed
                state.claimedUserUUID = claimed.messageUUID
            }
        }
        let readUserRowConfirmed: Bool
        if case .noNewRow(let confirmed) = result {
            readUserRowConfirmed = confirmed
        } else {
            readUserRowConfirmed = false
        }
        let userRowConfirmed: Bool
        if case .hardFailure(let message) = result, message == ChatMessageDecryptor.ambiguousUserRowError {
            userRowConfirmed = false
        } else {
            userRowConfirmed = state.userRowConfirmed
                || readUserRowConfirmed
                || confirmedUserRow(chatUUID: chatUUID, baseline: baseline)
        }
        let turnStartedAtAbsolute = baseline.turnStartedAt.map {
            $0 - Date.timeIntervalBetween1970AndReferenceDate
        }
        let observation = DBTurnCoordinator.observation(
            state: &state,
            result: result,
            baselineByteSize: baseline.assistantByteSize,
            userRowConfirmed: userRowConfirmed,
            turnStartedAt: turnStartedAtAbsolute
        )
        if !chatUUID.isEmpty {
            turnReplyStates[chatUUID] = state
        }
        return observation
    }

    /// Record the last assistant and user store cursors. Zero AX calls and zero scrolling.
    /// Returns the fresh pre-send DB cursors (invalid when the DB read failed).
    @discardableResult
    func armBaseline(chatUUID: String) -> StopTurnBaseline {
        let meta = assistantMeta(chatUUID)
        let prior = baselines[chatUUID]
        var dbIndex: Int?
        var dbPK: Int64?
        var dbUserIndex: Int?
        var dbUserPK: Int64?
        var dbValid = true
        var submittedBaseline = StopTurnBaseline(userPK: 0, assistantPK: 0, valid: false)
        var pinnedStorePath: String?
        var pinnedGeneration: UInt64?
        var pinnedDevice: UInt64 = 0
        var pinnedInode: UInt64 = 0
        switch latestTurnDBMetas(chatUUID) {
        case .success(let pair):
            dbIndex = pair.assistant?.messageIndex
            dbPK = pair.assistant?.pk
            dbUserIndex = pair.user?.messageIndex
            dbUserPK = pair.user?.pk
            pinnedStorePath = pair.storePath
            pinnedGeneration = pair.generation
            pinnedDevice = pair.storeDevice
            pinnedInode = pair.storeInode
            submittedBaseline = StopTurnBaseline(
                userPK: pair.user?.pk ?? 0,
                assistantPK: pair.assistant?.pk ?? 0,
                generation: pair.generation,
                storePath: pair.storePath,
                storeDevice: pair.storeDevice,
                storeInode: pair.storeInode,
                turnStartedAt: Date().timeIntervalSince1970
            )
        case .failure:
            dbValid = false
        }
        let baseline = TurnBaseline(
            assistantByteSize: meta.byteSize,
            dbAssistantIndex: dbIndex,
            dbAssistantPK: dbPK,
            dbUserIndex: dbUserIndex,
            dbUserPK: dbUserPK,
            requireNewUserRow: true,
            turnStartedAt: Date().timeIntervalSince1970,
            dbBaselineValid: dbValid,
            storePath: pinnedStorePath ?? prior?.storePath,
            storeGeneration: pinnedGeneration,
            storeDevice: pinnedDevice,
            storeInode: pinnedInode
        )
        armedBaseline = baseline
        StderrLog.write("baseline bytes=\(baseline.assistantByteSize) dbIndex=\(baseline.dbAssistantIndex.map(String.init) ?? "-") dbPK=\(baseline.dbAssistantPK.map(String.init) ?? "-") userIndex=\(baseline.dbUserIndex.map(String.init) ?? "-") userPK=\(baseline.dbUserPK.map(String.init) ?? "-")")
        return submittedBaseline
    }

    struct TurnDBMetaSnapshot: Equatable {
        var assistant: AssistantMessageMeta?
        var user: MessageMeta?
        var storePath: String?
        var generation: UInt64
        var storeDevice: UInt64
        var storeInode: UInt64
    }

    func latestTurnDBMetas(
        _ chatUUID: String
    ) -> Result<TurnDBMetaSnapshot, Error> {
        guard !chatUUID.isEmpty else {
            return .success(TurnDBMetaSnapshot(assistant: nil, user: nil, storePath: nil, generation: 0, storeDevice: 0, storeInode: 0))
        }
        do {
            guard let fetched = try chatStore.withReaderWithGeneration({ reader in
                let metas = try reader.latestTurnDBMetasVerified(chatUUID: chatUUID)
                return (metas.assistant, metas.user, reader.path)
            }) else {
                return .failure(StoreError.open("chat store unavailable"))
            }
            return .success(TurnDBMetaSnapshot(
                assistant: fetched.value.0,
                user: fetched.value.1,
                storePath: fetched.path,
                generation: fetched.generation,
                storeDevice: fetched.device,
                storeInode: fetched.inode
            ))
        } catch {
            return .failure(error)
        }
    }

    func latestAssistantDBMeta(_ chatUUID: String) -> Result<AssistantMessageMeta?, Error> {
        latestTurnDBMetas(chatUUID).map(\.assistant)
    }

    func applyReusedExistingChatBaseline(chatUUID: String, preSend: StoreSnapshot) {
        var baseline = armedBaseline ?? .empty
        guard preSend.latestAssistantMetaValid, preSend.latestUserMetaValid, preSend.latestUUID == chatUUID else {
            baseline.dbBaselineValid = false
            armedBaseline = baseline
            return
        }
        baseline.dbAssistantIndex = preSend.latestAssistantMeta?.messageIndex
        baseline.dbAssistantPK = preSend.latestAssistantMeta?.pk
        baseline.dbUserIndex = preSend.latestUserMeta?.messageIndex
        baseline.dbUserPK = preSend.latestUserMeta?.pk
        baseline.requireNewUserRow = true
        baseline.turnStartedAt = baseline.turnStartedAt ?? Date().timeIntervalSince1970
        baseline.dbBaselineValid = true
        baseline.storePath = preSend.storePath ?? baseline.storePath
        armedBaseline = baseline
    }

    func pinnedStopBaseline(from armed: TurnBaseline) -> StopTurnBaseline {
        StopTurnBaseline(
            userPK: armed.dbUserPK ?? 0,
            assistantPK: armed.dbAssistantPK ?? 0,
            valid: armed.dbBaselineValid,
            generation: armed.storeGeneration,
            storePath: armed.storePath,
            storeDevice: armed.storeDevice,
            storeInode: armed.storeInode,
            turnStartedAt: armed.turnStartedAt
        )
    }

    func commitBaseline(chatUUID: String, stopBaseline: StopTurnBaseline? = nil) {
        decryptor.release(chatUUID: chatUUID)
        baselines[chatUUID] = armedBaseline ?? .empty
        if let stopBaseline, stopBaseline.valid {
            lastSubmittedBaselineByChat[chatUUID] = stopBaseline
        }
        if let pressedAt = armedSendPressedAt {
            sendPressedAtByChat[chatUUID] = pressedAt
        } else {
            sendPressedAtByChat.removeValue(forKey: chatUUID)
        }
        var replyState = TurnReplyState()
        replyState.noNewRowWaitStartedAt = CFAbsoluteTimeGetCurrent()
        turnReplyStates[chatUUID] = replyState
        touchSession(chatUUID)
        armedBaseline = nil
        armedSendPressedAt = nil
    }

    /// Keeps per-conversation caches bounded so long-running processes never retain
    /// unbounded decrypt/baseline state.
    func touchSession(_ chatUUID: String) {
        guard !chatUUID.isEmpty else { return }
        sessionRecency.removeAll { $0 == chatUUID }
        sessionRecency.append(chatUUID)
        let overflow = sessionRecency.count - Self.maxCachedSessions
        guard overflow > 0 else { return }
        for key in sessionRecency.prefix(overflow) {
            baselines.removeValue(forKey: key)
            sendPressedAtByChat.removeValue(forKey: key)
            lastSubmittedBaselineByChat.removeValue(forKey: key)
            turnReplyStates.removeValue(forKey: key)
            removePreClickDialogs(for: key)
            decryptor.release(chatUUID: key)
        }
        sessionRecency.removeFirst(overflow)
    }
}
