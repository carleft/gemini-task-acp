import Foundation

/// Read-only DB reply reader. Reuses the injected store connection and keystore.
final class ChatMessageDecryptor {
    static let maxCachedRows = 128

    private let chatStore: PersistentChatStore
    private let keystore: KeyProviding
    private let aliasProvider: () -> String?
    private let rowCache: ChatDecryptRowCache
    private let imageIndex: ConversationImageIndex
    /// Rows whose proto creation timestamp (`f13.f1`) is older than `turnStartedAt` by more than
    /// this tolerance are historical server backfills (e.g. a prior cancelled turn syncing in when
    /// switching chats), never the response to a prompt just submitted.
    static let staleBackfillToleranceSeconds: TimeInterval = 60

    init(
        chatStore: PersistentChatStore,
        keystore: KeyProviding,
        aliasProvider: @escaping () -> String? = { nil }
    ) {
        self.chatStore = chatStore
        self.keystore = keystore
        self.aliasProvider = aliasProvider
        self.rowCache = ChatDecryptRowCache(maxCachedRows: Self.maxCachedRows)
        self.imageIndex = ConversationImageIndex(chatStore: chatStore)
    }

    func release(chatUUID: String) {
        rowCache.release(chatUUID: chatUUID)
    }

    func clearCache() {
        rowCache.clear()
    }

    func cachedRowCount() -> Int {
        rowCache.count()
    }

    static let ambiguousUserRowError = TurnDBDiagnostics.ambiguousUserRow

    func readLatestReply(
        chatUUID: String,
        afterIndex: Int?,
        excludingPK: Int64?,
        afterUserIndex: Int? = nil,
        excludingUserPK: Int64? = nil,
        requireNewUserRow: Bool = false,
        turnStartedAt: TimeInterval? = nil,
        strictBackfillWithoutTurnClock: Bool = false,
        expectedStorePath: String? = nil,
        expectedStorePin: TurnStoreReadPin? = nil,
        requiredUser: MessageMeta? = nil,
        enforceUniqueNewUser: Bool = false
    ) -> DBReplyReadResult {
        readLatestReplyWithClaim(
            chatUUID: chatUUID,
            afterIndex: afterIndex,
            excludingPK: excludingPK,
            afterUserIndex: afterUserIndex,
            excludingUserPK: excludingUserPK,
            requireNewUserRow: requireNewUserRow,
            turnStartedAt: turnStartedAt,
            strictBackfillWithoutTurnClock: strictBackfillWithoutTurnClock,
            expectedStorePath: expectedStorePath,
            expectedStorePin: expectedStorePin,
            requiredUser: requiredUser,
            enforceUniqueNewUser: enforceUniqueNewUser
        ).result
    }

    func readLatestReplyWithClaim(
        chatUUID: String,
        afterIndex: Int?,
        excludingPK: Int64?,
        afterUserIndex: Int? = nil,
        excludingUserPK: Int64? = nil,
        requireNewUserRow: Bool = false,
        turnStartedAt: TimeInterval? = nil,
        strictBackfillWithoutTurnClock: Bool = false,
        expectedStorePath: String? = nil,
        expectedStorePin: TurnStoreReadPin? = nil,
        requiredUser: MessageMeta? = nil,
        enforceUniqueNewUser: Bool = false
    ) -> (result: DBReplyReadResult, claimedUser: MessageMeta?) {
        do {
            struct ReadBatch {
                var userMetas: [MessageMeta]
                var userRows: [Int64: EncryptedAssistantRow]
                var assistantMetas: [AssistantMessageMeta]
                var assistantRows: [Int64: EncryptedAssistantRow]
            }
            guard let fetched = try chatStore.withReaderWithGeneration(
                expectedPath: expectedStorePath,
                expectedStorePin: expectedStorePin,
                { reader in
                try reader.withReadSnapshot {
                    let userMetas: [MessageMeta]
                    var userRows: [Int64: EncryptedAssistantRow] = [:]
                    if requireNewUserRow {
                        let candidates = try reader.userRowsMeta(
                            chatUUID: chatUUID,
                            afterIndex: afterUserIndex,
                            excludingPK: excludingUserPK
                        )
                        // A Stop decision or pinned turn observation is about exactly the user
                        // row already verified. Reject competing raw user rows (including rows
                        // whose ciphertext has not landed yet).
                        if let requiredUser {
                            let afterPK = excludingUserPK ?? 0
                            let filtered = candidates.filter { $0.pk > afterPK }
                            let rawPKs = try reader.rawUserPKs(chatUUID: chatUUID, afterPK: afterPK)
                            guard rawPKs.count == 1, rawPKs[0] == requiredUser.pk,
                                  filtered.count == 1, filtered[0].pk == requiredUser.pk,
                                  filtered[0].messageUUID.isEmpty
                                   || requiredUser.messageUUID.isEmpty
                                   || filtered[0].messageUUID == requiredUser.messageUUID else {
                                throw BindingError.ambiguous
                            }
                            userMetas = [filtered[0]]
                        } else if enforceUniqueNewUser {
                            let afterPK = excludingUserPK ?? 0
                            let filtered = candidates.filter { $0.pk > afterPK }
                            let rawPKs = try reader.rawUserPKs(chatUUID: chatUUID, afterPK: afterPK)
                            if rawPKs.isEmpty {
                                return ReadBatch(userMetas: [], userRows: [:], assistantMetas: [], assistantRows: [:])
                            }
                            guard rawPKs.count == 1 else {
                                throw BindingError.ambiguous
                            }
                            if filtered.isEmpty {
                                return ReadBatch(userMetas: [], userRows: [:], assistantMetas: [], assistantRows: [:])
                            }
                            guard filtered.count == 1, filtered[0].pk == rawPKs[0] else {
                                throw BindingError.ambiguous
                            }
                            userMetas = [filtered[0]]
                        } else {
                            userMetas = candidates
                        }
                        if userMetas.isEmpty {
                            return ReadBatch(userMetas: [], userRows: [:], assistantMetas: [], assistantRows: [:])
                        }
                        userRows.reserveCapacity(userMetas.count)
                        for meta in userMetas {
                            guard let encrypted = try reader.encryptedRow(pk: meta.pk) else {
                                throw StoreError.query("snapshot mismatch", code: 0)
                            }
                            guard encrypted.opt == meta.opt,
                                  encrypted.chatUUID.isEmpty || encrypted.chatUUID == chatUUID else {
                                throw StoreError.query("snapshot mismatch", code: 0)
                            }
                            userRows[meta.pk] = encrypted
                        }
                    } else {
                        userMetas = []
                    }

                    let metas = try reader.assistantRowsMeta(
                        chatUUID: chatUUID,
                        afterIndex: afterIndex,
                        excludingPK: excludingPK
                    )
                    if metas.isEmpty {
                        return ReadBatch(userMetas: userMetas, userRows: userRows, assistantMetas: [], assistantRows: [:])
                    }
                    var rows: [Int64: EncryptedAssistantRow] = [:]
                    rows.reserveCapacity(metas.count)
                    for meta in metas {
                        guard let encrypted = try reader.encryptedAssistantRow(pk: meta.pk) else {
                            throw StoreError.query("snapshot mismatch", code: 0)
                        }
                        guard encrypted.opt == meta.opt,
                              encrypted.chatUUID.isEmpty || encrypted.chatUUID == chatUUID else {
                            throw StoreError.query("snapshot mismatch", code: 0)
                        }
                        rows[meta.pk] = encrypted
                    }
                    return ReadBatch(
                        userMetas: userMetas,
                        userRows: userRows,
                        assistantMetas: metas,
                        assistantRows: rows
                    )
                }
            }) else {
                return (.hardFailure("chat store unavailable"), nil)
            }
            let generation = fetched.generation
            if chatStore.generation != generation {
                return (.transientError("chat store generation changed during read"), nil)
            }
            if let expectedStorePin,
               !expectedStorePin.accepts(
                actualGeneration: generation,
                device: fetched.device,
                inode: fetched.inode
               ) {
                return (.hardFailure(TurnDBDiagnostics.storeIdentityMismatch), nil)
            }
            rowCache.invalidateIfStoreChanged(generation: generation)
            let batch = fetched.value
            let (userMetas, userRows, allAssistantMetas, encryptedRows) = (
                batch.userMetas,
                batch.userRows,
                batch.assistantMetas,
                batch.assistantRows
            )

            var matchedUserMeta: MessageMeta?
            var matchedUserUUID: String?
            if requireNewUserRow {
                guard !userMetas.isEmpty else {
                    return (.noNewRow(), nil)
                }
                for meta in userMetas.reversed() {
                    let decoded: CachedDecodedRow
                    if let cached = rowCache.row(pk: meta.pk, opt: meta.opt, expectedGeneration: generation) {
                        decoded = cached
                    } else if let encrypted = userRows[meta.pk] {
                        decoded = try decryptAndDecode(encrypted, chatUUID: chatUUID)
                        rowCache.store(decoded, generation: generation)
                    } else {
                        return (.transientError("user row not yet readable"), nil)
                    }
                    if Self.isStaleBackfill(
                        protoTimestamp: decoded.protoTimestamp,
                        turnStartedAt: turnStartedAt,
                        strictWithoutTurnClock: strictBackfillWithoutTurnClock
                    ) {
                        continue
                    }
                    matchedUserMeta = meta
                    let candidateUUID = !decoded.messageUUID.isEmpty ? decoded.messageUUID : meta.messageUUID
                    if let requiredUser, !requiredUser.messageUUID.isEmpty {
                        if !candidateUUID.isEmpty, candidateUUID != requiredUser.messageUUID {
                            return (.hardFailure(Self.ambiguousUserRowError), nil)
                        }
                        matchedUserUUID = requiredUser.messageUUID
                    } else {
                        matchedUserUUID = candidateUUID.isEmpty ? nil : candidateUUID
                    }
                    break
                }
                guard let claimed = matchedUserMeta else {
                    return (.noNewRow(), nil)
                }
                var updated = claimed
                if updated.messageUUID.isEmpty, let matchedUserUUID, !matchedUserUUID.isEmpty {
                    updated.messageUUID = matchedUserUUID
                }
                matchedUserMeta = updated
            }

            let metas: [AssistantMessageMeta]
            if let userMeta = matchedUserMeta {
                metas = allAssistantMetas.filter { meta in
                    meta.messageIndex > userMeta.messageIndex
                        || (meta.messageIndex == userMeta.messageIndex && meta.pk > userMeta.pk)
                }
            } else {
                metas = allAssistantMetas
            }
            if metas.isEmpty {
                return (.noNewRow(userRowConfirmed: matchedUserMeta != nil), matchedUserMeta)
            }

            var decodedRows: [CachedDecodedRow] = []
            decodedRows.reserveCapacity(metas.count)
            for meta in metas {
                let decoded: CachedDecodedRow
                if let cached = rowCache.row(pk: meta.pk, opt: meta.opt, expectedGeneration: generation) {
                    decoded = cached
                } else {
                    guard let encrypted = encryptedRows[meta.pk] else {
                        return (.transientError("assistant row not yet readable"), nil)
                    }
                    decoded = try decryptAndDecode(encrypted, chatUUID: chatUUID)
                    rowCache.store(decoded, generation: generation)
                }
                if let expectedUserUUID = matchedUserUUID,
                   !expectedUserUUID.isEmpty,
                   !decoded.turnPairUserUUID.isEmpty,
                   decoded.turnPairUserUUID != expectedUserUUID {
                    continue
                }
                if Self.isStaleBackfill(
                    protoTimestamp: decoded.protoTimestamp,
                    turnStartedAt: turnStartedAt,
                    strictWithoutTurnClock: strictBackfillWithoutTurnClock
                ) {
                    continue
                }
                decodedRows.append(decoded)
            }
            if decodedRows.isEmpty {
                return (.noNewRow(userRowConfirmed: matchedUserMeta != nil), matchedUserMeta)
            }
            let combined = Self.combine(decodedRows)
            if let pin = expectedStorePin {
                guard let (_, current) = try? chatStore.verifiedSnapshot({ _ in () }),
                      current.path == fetched.path, current.generation == generation,
                      pin.accepts(actualGeneration: current.generation, device: current.device, inode: current.inode)
                else { return (.hardFailure(TurnDBDiagnostics.storeIdentityMismatch), nil) }
            }
            return (.decrypted(combined), matchedUserMeta)
        } catch BindingError.ambiguous {
            return (.hardFailure(Self.ambiguousUserRowError), nil)
        } catch {
            return (classify(error), nil)
        }
    }

    static func isStaleBackfill(
        protoTimestamp: UInt64?,
        turnStartedAt: TimeInterval?,
        strictWithoutTurnClock: Bool = false
    ) -> Bool {
        guard let ts = protoTimestamp, ts > 0 else { return false }
        guard let turnStartedAt else {
            return strictWithoutTurnClock
        }
        return TimeInterval(ts) < turnStartedAt - staleBackfillToleranceSeconds
    }

    /// Latest assistant row for diagnostics. Does not join earlier turns.
    func readLatestAssistantSnapshot(
        chatUUID: String?,
        expectedStorePath: String? = nil
    ) -> DBReplyReadResult {
        let cleanChat = RuntimeConfig.cleaned(chatUUID) ?? ""
        do {
            guard let fetched = try chatStore.withReaderWithGeneration(expectedPath: expectedStorePath, { reader in
                try reader.withReadSnapshot {
                    guard let encrypted = try reader.latestEncryptedAssistantRow(
                        chatUUID: cleanChat.isEmpty ? nil : cleanChat
                    ) else {
                        return nil as EncryptedAssistantRow?
                    }
                    if !cleanChat.isEmpty,
                       !encrypted.chatUUID.isEmpty,
                       encrypted.chatUUID != cleanChat {
                        throw StoreError.query("snapshot mismatch", code: 0)
                    }
                    return encrypted
                }
            }) else {
                return .hardFailure("chat store unavailable")
            }
            let generation = fetched.generation
            if chatStore.generation != generation {
                return .transientError("chat store generation changed during read")
            }
            rowCache.invalidateIfStoreChanged(generation: generation)
            guard let encrypted = fetched.value else {
                return .noNewRow()
            }
            let decoded: CachedDecodedRow
            if let cached = rowCache.row(pk: encrypted.pk, opt: encrypted.opt, expectedGeneration: generation) {
                decoded = cached
            } else {
                decoded = try decryptAndDecode(encrypted, chatUUID: cleanChat)
                rowCache.store(decoded, generation: generation)
            }
            return .decrypted(Self.combine([decoded]))
        } catch {
            return classify(error)
        }
    }

    /// Decrypt a single row by `Z_PK` (user or assistant) without mutating the row cache.
    func decryptRawProto(pk: Int64) -> RawProtoDecryptResult {
        do {
            guard let wrapped = try chatStore.withReader({ reader in
                try reader.encryptedRow(pk: pk)
            }) else {
                return .failure("chat store unavailable")
            }
            guard let row = wrapped else {
                return .notFound
            }
            let opened = try ArgoCrypt.decrypt(row.encryptedBytes) { keyID, version in
                try self.keystore.key(keyID: keyID, version: version, allowReload: true)
            }
            return .decrypted(row: row, keyVersion: opened.preamble.keyVersion, plaintext: opened.plaintext)
        } catch {
            switch classify(error) {
            case .transientError(let reason), .hardFailure(let reason):
                return .failure(reason)
            case .noNewRow:
                return .notFound
            case .decrypted:
                return .failure("unexpected state")
            }
        }
    }

    func checkDecrypt(
        chatUUID: String? = nil,
        allowInteraction: Bool = true
    ) -> DecryptCheckReport {
        let storePath = chatStore.currentPath()
        var report = DecryptCheckReport(
            ok: false,
            mode: "db",
            alias: aliasProvider(),
            storePath: storePath,
            keystoreState: keystore.status().state,
            loadedKeyVersions: keystore.status().loadedVersions,
            pk: nil,
            messageIndex: nil,
            keyVersion: nil,
            cipherBytes: nil,
            plainBytes: nil,
            textChars: nil,
            activityBlockCount: nil,
            topLevelVarints: [:],
            error: nil
        )

        switch keystore.probeLoad(allowInteraction: allowInteraction) {
        case .success(let versions):
            report.loadedKeyVersions = versions
            report.keystoreState = keystore.status().state
        case .failure(let error):
            report.keystoreState = keystore.status().state
            report.loadedKeyVersions = keystore.status().loadedVersions
            report.error = error.description
            return report
        }

        switch readLatestAssistantSnapshot(chatUUID: chatUUID) {
        case .noNewRow:
            report.error = "no assistant row"
            return report
        case .transientError(let reason), .hardFailure(let reason):
            report.error = reason
            return report
        case .decrypted(let snapshot):
            report.ok = true
            report.pk = snapshot.pk
            report.messageIndex = snapshot.messageIndex
            report.keyVersion = snapshot.keyVersion
            report.cipherBytes = snapshot.cipherBytes
            report.plainBytes = snapshot.plainBytes
            report.textChars = snapshot.markdown.count
            report.activityBlockCount = snapshot.activityBlockCount
            report.topLevelVarints = snapshot.topLevelVarints
            report.completionSignal = snapshot.completionSignal.label
            report.completenessState = snapshot.completenessLabel
            report.segmentType = snapshot.segmentLabel
            report.wasStopped = snapshot.wasStopped
            report.abortReason = snapshot.abortReasonLabel
            report.deliveryStatus = snapshot.deliveryStatusLabel
            report.thoughtChars = snapshot.thoughtChars
            report.waitingForUser = snapshot.waitingForUser
            report.hasToolConsentBlock = snapshot.hasToolConsentBlock
            report.hasElicitationsBlock = snapshot.hasElicitationsBlock
            report.goalStatus = snapshot.goalStatusLabel
            report.modelName = snapshot.modelName
            report.topLevelFieldNumbers = snapshot.topLevelFieldNumbers
            report.unknownTopLevelFields = snapshot.unknownTopLevelFields
            report.unhandledMessageTreeFields = snapshot.unhandledMessageTreeFields.map {
                "f\($0.fieldNumber):w\($0.wireType):\($0.byteSize)B"
            }
            report.keystoreState = keystore.status().state
            report.loadedKeyVersions = keystore.status().loadedVersions
            return report
        }
    }

    /// Non-interactive DB lookup for the latest valid observed model name (for a specific
    /// `chatUUID` or globally across recent assistant rows when `chatUUID` is nil/empty).
    /// When `allowFallback` is `false`, only the newest assistant row is inspected (returning `nil`
    /// if that row is missing encrypted bytes, corrupt, or has no valid observed model, without
    /// scanning earlier rows).
    /// Uses a non-latching, short-circuiting keystore load and degrades silently when keys are unavailable.
    func latestModelName(
        chatUUID: String?,
        allowFallback: Bool = true,
        allowInteraction: Bool = false
    ) -> String? {
        let loadResult = allowInteraction
            ? keystore.probeLoad(allowInteraction: true)
            : keystore.loadNonInteractiveIfNeeded()
        guard case .success = loadResult else {
            return nil
        }
        let cleanChat = RuntimeConfig.cleaned(chatUUID)
        let rows: [EncryptedAssistantRow]
        let generation: UInt64
        do {
            guard let fetched = try chatStore.withReaderWithGeneration({ reader in
                try reader.withReadSnapshot {
                    if !allowFallback, let cleanChat {
                        guard let latestMeta = try reader.latestAssistantMeta(chatUUID: cleanChat),
                              let row = try reader.encryptedAssistantRow(pk: latestMeta.pk) else {
                            return [] as [EncryptedAssistantRow]
                        }
                        guard row.pk == latestMeta.pk, row.opt == latestMeta.opt else {
                            throw StoreError.query("snapshot mismatch", code: 0)
                        }
                        return [row]
                    }
                    return try reader.recentEncryptedAssistantRows(
                        chatUUID: cleanChat,
                        limit: allowFallback ? 20 : 1
                    )
                }
            }) else {
                return nil
            }
            generation = fetched.generation
            if chatStore.generation != generation {
                return nil
            }
            rows = fetched.value
        } catch {
            return nil
        }
        rowCache.invalidateIfStoreChanged(generation: generation)
        for row in rows {
            let decoded: CachedDecodedRow
            if let cached = rowCache.row(pk: row.pk, opt: row.opt, expectedGeneration: generation) {
                decoded = cached
            } else {
                let targetChat = cleanChat ?? row.chatUUID
                guard let fresh = try? decryptAndDecode(row, chatUUID: targetChat, allowReload: false) else {
                    continue
                }
                rowCache.store(fresh, generation: generation)
                decoded = fresh
            }
            let normalized = ModelNameNormalizer.normalizeRaw(decoded.modelName)
            if ModelNameNormalizer.isObservedModel(normalized) {
                return normalized
            }
        }
        return nil
    }

    static func combine(_ rows: [CachedDecodedRow]) -> DBReplySnapshot {
        DBReplySnapshotCombiner.combine(rows)
    }

    /// Locates one generated image in conversation order using the `(pk, opt)` decode cache.
    /// Fails closed (`nil`) when any assistant row in the chat cannot be decrypted.
    func computeImageAddress(
        chatUUID: String,
        messagePK: Int64,
        imageSlotKey: String,
        expectedStorePath: String? = nil,
        expectedStorePin: TurnStoreReadPin? = nil,
        afterAssistantPK: Int64? = nil
    ) -> DBImageAddress? {
        imageIndex.computeImageAddress(
            chatUUID: chatUUID,
            messagePK: messagePK,
            imageSlotKey: imageSlotKey,
            expectedStorePath: expectedStorePath,
            expectedStorePin: expectedStorePin,
            afterAssistantPK: afterAssistantPK,
            onBeforeDecode: { generation in self.rowCache.invalidateIfStoreChanged(generation: generation) },
            decodeRow: { meta, uuid, encrypted, generation in
                self.decodedAssistantRow(meta: meta, chatUUID: uuid, encrypted: encrypted, generation: generation)
            }
        )
    }

    /// Counts generated images on assistant rows in `chatUUID`.
    /// When `upToInclusivePK` is set, count through that exact row in conversation order.
    /// Fails closed when any required assistant row cannot be decrypted.
    func conversationImageCount(
        chatUUID: String,
        upToInclusivePK: Int64?,
        expectedStorePath: String? = nil,
        expectedStorePin: TurnStoreReadPin? = nil
    ) -> Int? {
        imageIndex.conversationImageCount(
            chatUUID: chatUUID,
            upToInclusivePK: upToInclusivePK,
            expectedStorePath: expectedStorePath,
            expectedStorePin: expectedStorePin,
            onBeforeDecode: { generation in self.rowCache.invalidateIfStoreChanged(generation: generation) },
            decodeRow: { meta, uuid, encrypted, generation in
                self.decodedAssistantRow(meta: meta, chatUUID: uuid, encrypted: encrypted, generation: generation)
            }
        )
    }

    static func deliveryStatusCode(_ status: ChatMessageDeliveryStatus) -> Int? {
        DBReplySnapshotCombiner.deliveryStatusCode(status)
    }

    static func unknownVarintsSummary(_ varints: [UInt64: UInt64]) -> String? {
        DBReplySnapshotCombiner.unknownVarintsSummary(varints)
    }

    private func decryptAndDecode(
        _ row: EncryptedAssistantRow,
        chatUUID: String,
        allowReload: Bool = true
    ) throws -> CachedDecodedRow {
        let opened = try ArgoCrypt.decrypt(row.encryptedBytes) { keyID, version in
            try self.keystore.key(keyID: keyID, version: version, allowReload: allowReload)
        }
        let decoded = try ChatMessageProto.decode(opened.plaintext)
        if !chatUUID.isEmpty && !decoded.chatUUID.isEmpty && decoded.chatUUID != chatUUID {
            throw DecryptUUIDMismatch.chat
        }
        if !row.messageUUID.isEmpty && !decoded.messageUUID.isEmpty && decoded.messageUUID != row.messageUUID {
            throw DecryptUUIDMismatch.message
        }
        return CachedDecodedRow(
            chatUUID: chatUUID.isEmpty ? decoded.chatUUID : chatUUID,
            pk: row.pk,
            opt: row.opt,
            messageIndex: row.messageIndex,
            byteSize: row.byteSize,
            hasTaskArtifacts: row.hasTaskArtifacts,
            text: decoded.text,
            normalizedText: MarkdownParagraphNormalizer.normalize(decoded.text),
            activityBlockCount: decoded.activityBlockCount,
            thoughtField19Count: decoded.thoughtField19Count,
            thoughtField21Count: decoded.thoughtField21Count,
            topLevelVarints: decoded.topLevelVarints,
            keyVersion: opened.preamble.keyVersion,
            cipherBytes: row.encryptedBytes.count,
            plainBytes: opened.plaintext.count,
            // ACP thoughts are f21 thinking only; f31 Remy status stays in remyStatusLines.
            thoughtLines: decoded.thoughtLines,
            completionSignal: decoded.completionSignal,
            rawCompletionSignal: decoded.rawCompletionSignal,
            completenessLabel: decoded.completenessState.label,
            segmentLabel: decoded.segmentType.label,
            wasStopped: decoded.wasStopped,
            abortReasonLabel: decoded.abortReason.label,
            deliveryStatusLabel: decoded.deliveryStatus.label,
            deliveryStatusCode: Self.deliveryStatusCode(decoded.deliveryStatus),
            hasDeliveryFailure: decoded.hasDeliveryFailure,
            deliveryFailureRetryable: decoded.deliveryFailureRetryable,
            hasNonUserAbort: decoded.hasKnownNonUserAbort,
            waitingForUser: decoded.waitingForUserFromDB,
            hasToolConsentBlock: decoded.hasToolConsentBlock,
            hasElicitationsBlock: decoded.hasElicitationsBlock,
            goalStatusLabel: decoded.latestGoalStatus.label,
            modelName: decoded.modelName,
            remyStatusLines: decoded.remyStatusLines,
            remyToolCalls: decoded.remyToolCalls,
            generatedImages: rowCache.preserveFirstSeenImageMetadata(
                pk: row.pk,
                images: DecodedMediaSupport.stampSlotKeys(decoded.generatedImages, pk: row.pk)
            ),
            goalStatus: decoded.latestGoalStatus,
            browserWaitingForUser: decoded.browserWaitingForUser,
            remyTaskComplete: decoded.remyTaskComplete,
            messageUUID: decoded.messageUUID.isEmpty ? row.messageUUID : decoded.messageUUID,
            actionCards: decoded.actionCards,
            followUpSuggestions: decoded.followUpSuggestions,
            documentArtifacts: decoded.documentArtifacts,
            webSources: decoded.webSources,
            webSourcesFromFallbackOnly: decoded.webSourcesFromFallbackOnly,
            topLevelFieldNumbers: decoded.topLevelFieldNumbers,
            unhandledMessageTreeFields: decoded.unhandledMessageTreeFields,
            protoTimestamp: decoded.timestamp,
            turnPairUserUUID: decoded.turnPairUserUUID,
            remyDisplayTruncated: decoded.remyDisplayTruncated,
            toolCallsDisplayTruncated: decoded.toolCallsDisplayTruncated,
            topLevelFieldsTruncated: decoded.topLevelFieldsTruncated,
            controlPlaneTruncated: decoded.controlPlaneTruncated,
            unparsedConsentAfterLastCard: decoded.unparsedConsentAfterLastCard,
            deliveryStatusCorrupt: decoded.deliveryStatusCorrupt,
            deliveryStatusUnknownBranch: decoded.deliveryStatusUnknownBranch,
            hasUnknownAbortReason: decoded.hasUnknownAbortReason,
            abortReasonCorrupt: decoded.abortReasonCorrupt,
            missingGeneratedImage: decoded.missingGeneratedImage,
            resultEvidence: decoded.resultEvidence
        )
    }

    private func decodedAssistantRow(
        meta: MessageMeta,
        chatUUID: String,
        encrypted: EncryptedAssistantRow,
        generation: UInt64
    ) -> CachedDecodedRow? {
        if let cached = rowCache.row(pk: meta.pk, opt: meta.opt, expectedGeneration: generation) {
            return cached
        }
        do {
            let decoded = try decryptAndDecode(encrypted, chatUUID: chatUUID)
            rowCache.store(decoded, generation: generation)
            return decoded
        } catch {
            return nil
        }
    }

    private func invalidateCacheIfStoreChanged() {
        rowCache.invalidateIfStoreChanged(generation: chatStore.generation)
    }

    private enum DecryptUUIDMismatch: Error {
        case chat
        case message
    }

    private func classify(_ error: Error) -> DBReplyReadResult {
        if error is DecryptUUIDMismatch {
            return .hardFailure("decrypted message UUID mismatch")
        }
        if let store = error as? StoreError {
            if case .query(let message, _) = store, message == "snapshot mismatch" {
                return .transientError(store.description)
            }
            if case .storeChanged(let message) = store,
               message == TurnDBDiagnostics.storeIdentityMismatch {
                return .hardFailure(message)
            }
            return store.isTransient ? .transientError(store.description) : .hardFailure(store.description)
        }
        if let sqlite = error as? SQLiteFailure {
            return sqlite.isTransient ? .transientError(sqlite.description) : .hardFailure(sqlite.description)
        }
        if let keystore = error as? KeystoreError {
            return .hardFailure(keystore.description)
        }
        if let crypt = error as? ArgoCryptError {
            return .hardFailure(crypt.description)
        }
        if let proto = error as? ChatMessageProtoError {
            return .hardFailure(proto.description)
        }
        return .hardFailure("decrypt failed")
    }
}
