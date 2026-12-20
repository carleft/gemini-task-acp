import Foundation

struct DBReplySnapshot: Equatable {
    var markdown: String
    var pk: Int64
    var opt: Int
    var messageIndex: Int
    var byteSize: Int
    var rowCount: Int
    var hasTaskArtifacts: Bool
    var activityBlockCount: Int
    var thoughtField19Count: Int
    var thoughtField21Count: Int
    var topLevelVarints: [UInt64: UInt64]
    var keyVersion: UInt32
    var cipherBytes: Int
    var plainBytes: Int
    var thoughtText: String = ""
    var completionSignal: DBCompletionSignal = .unknown
    var completenessLabel: String = "unspecified"
    var segmentLabel: String = "unspecified"
    var wasStopped: Bool = false
    var abortReasonLabel: String = "unspecified"
    var deliveryStatusLabel: String = "unspecified"
    /// Numeric delivery-status oneof: `1` pending, `2` delivered, `3` failed.
    var deliveryStatusCode: Int? = nil
    var hasDeliveryFailure: Bool = false
    var deliveryFailureRetryable: Bool = false
    var hasNonUserAbort: Bool = false
    var waitingForUser: Bool = false
    var hasToolConsentBlock: Bool = false
    var hasElicitationsBlock: Bool = false
    var goalStatusLabel: String = "unspecified"
    var modelName: String = ""
    /// Concatenated `f31` status strings in row order. Verbatim; never UI-truncated.
    var remyStatusLines: [String] = []
    /// Merged `f31.f1` tool calls in insertion order.
    var remyToolCalls: [DecodedToolCall] = []
    /// Deduplicated generated images from `f19.f2` / `f19.f21`.
    var generatedImages: [DecodedGeneratedImage] = []
    var goalStatus: RemyGoalStatus = .unspecified
    var browserWaitingForUser: Bool = false
    var remyTaskComplete: Bool = false
    var chatUUID: String = ""
    var messageUUID: String = ""
    var actionCards: [DecodedActionCard] = []
    var followUpSuggestions: DecodedFollowUpSuggestions? = nil
    var documentArtifacts: [DecodedDocumentArtifact] = []
    var webSources: [DecodedWebSource] = []
    var unhandledMessageTreeFields: [UnhandledMessageTreeField] = []
    var protoTimestamp: UInt64? = nil
    var turnPairUserUUID: String = ""
    var remyDisplayTruncated: Bool = false
    var toolCallsDisplayTruncated: Bool = false
    var topLevelFieldsTruncated: Bool = false

    /// Non-nil only while the latest action card is waiting on a user decision.
    var pendingActionCard: DecodedActionCard? {
        guard !actionCards.isEmpty else { return nil }
        let blocked = goalStatus == .blocked || hasToolConsentBlock
        guard blocked, !remyTaskComplete, !wasStopped else { return nil }
        return actionCards.last
    }

    /// Character count of combined thought text. Metadata only.
    var thoughtChars: Int { thoughtText.count }
    /// Character count of concatenated `f31` status strings. Metadata only.
    var remyChars: Int { remyStatusLines.reduce(0) { $0 + $1.count } }

    var unhandledFieldToken: String {
        DecodedMediaSupport.unhandledFieldToken(unhandledMessageTreeFields)
    }

    /// Compact metadata-only summary. Never includes reply text, thought text, status text, or delivery error text.
    var diagnosticSummary: String {
        let varintsSummary: String
        if topLevelVarints.isEmpty {
            varintsSummary = "-"
        } else {
            varintsSummary = topLevelVarints.keys.sorted().map { key in
                "\(key):\(topLevelVarints[key] ?? 0)"
            }.joined(separator: ",")
        }
        return "pk=\(pk) opt=\(opt) idx=\(messageIndex) rows=\(rowCount) act=\(activityBlockCount) comp=\(completenessLabel) seg=\(segmentLabel) stopped=\(wasStopped ? 1 : 0) abort=\(abortReasonLabel) deliv=\(deliveryStatusLabel) wait=\(waitingForUser ? 1 : 0) consent=\(hasToolConsentBlock ? 1 : 0) elicit=\(hasElicitationsBlock ? 1 : 0) goal=\(goalStatusLabel) thChars=\(thoughtChars) remyLines=\(remyStatusLines.count) remyChars=\(remyChars) toolCalls=\(remyToolCalls.count) images=\(generatedImages.count) actionCards=\(actionCards.count) pendingCard=\(pendingActionCard == nil ? 0 : 1) taskComplete=\(remyTaskComplete ? 1 : 0) f52=\(followUpSuggestions?.items.count ?? 0) f61=\(documentArtifacts.count) sources=\(webSources.count) unkF19=\(unhandledFieldToken) truncR=\(remyDisplayTruncated ? 1 : 0) truncT=\(toolCallsDisplayTruncated ? 1 : 0) truncF=\(topLevelFieldsTruncated ? 1 : 0) v=\(varintsSummary)"
    }
}

enum DBReplyReadResult: Equatable {
    case noNewRow(userRowConfirmed: Bool = false)
    case decrypted(DBReplySnapshot)
    case transientError(String)
    case hardFailure(String)
}

enum RawProtoDecryptResult {
    case decrypted(row: EncryptedAssistantRow, keyVersion: UInt32, plaintext: Data)
    case notFound
    case failure(String)
}

struct DecryptCheckReport: Equatable {
    var ok: Bool
    var mode: String
    var alias: String?
    var storePath: String
    var keystoreState: String
    var loadedKeyVersions: [UInt32]
    var pk: Int64?
    var messageIndex: Int?
    var keyVersion: UInt32?
    var cipherBytes: Int?
    var plainBytes: Int?
    var textChars: Int?
    var activityBlockCount: Int?
    var topLevelVarints: [UInt64: UInt64]
    var error: String?
    var completionSignal: String? = nil
    var completenessState: String? = nil
    var segmentType: String? = nil
    var wasStopped: Bool? = nil
    var abortReason: String? = nil
    var deliveryStatus: String? = nil
    var thoughtChars: Int? = nil
    var waitingForUser: Bool? = nil
    var hasToolConsentBlock: Bool? = nil
    var hasElicitationsBlock: Bool? = nil
    var goalStatus: String? = nil
    var modelName: String? = nil

    func jsonObject() -> [String: Any] {
        var varints: [String: Any] = [:]
        for key in topLevelVarints.keys.sorted() {
            varints[String(key)] = NSNumber(value: topLevelVarints[key] ?? 0)
        }
        return [
            "ok": ok,
            "mode": mode,
            "alias": alias ?? NSNull(),
            "storePath": storePath,
            "keystoreState": keystoreState,
            "loadedKeyVersions": loadedKeyVersions.map { Int($0) },
            "pk": pk.map { NSNumber(value: $0) } ?? NSNull(),
            "messageIndex": messageIndex.map { NSNumber(value: $0) } ?? NSNull(),
            "keyVersion": keyVersion.map { NSNumber(value: $0) } ?? NSNull(),
            "cipherBytes": cipherBytes.map { NSNumber(value: $0) } ?? NSNull(),
            "plainBytes": plainBytes.map { NSNumber(value: $0) } ?? NSNull(),
            "textChars": textChars.map { NSNumber(value: $0) } ?? NSNull(),
            "activityBlockCount": activityBlockCount.map { NSNumber(value: $0) } ?? NSNull(),
            "topLevelVarints": varints,
            "completionSignal": completionSignal ?? NSNull(),
            "completenessState": completenessState ?? NSNull(),
            "segmentType": segmentType ?? NSNull(),
            "wasStopped": wasStopped.map { $0 as Any } ?? NSNull(),
            "abortReason": abortReason ?? NSNull(),
            "deliveryStatus": deliveryStatus ?? NSNull(),
            "thoughtChars": thoughtChars.map { NSNumber(value: $0) } ?? NSNull(),
            "waitingForUser": waitingForUser.map { $0 as Any } ?? NSNull(),
            "hasToolConsentBlock": hasToolConsentBlock.map { $0 as Any } ?? NSNull(),
            "hasElicitationsBlock": hasElicitationsBlock.map { $0 as Any } ?? NSNull(),
            "goalStatus": goalStatus ?? NSNull(),
            "modelName": modelName ?? NSNull(),
            "error": error ?? NSNull(),
        ]
    }

    func text() -> String {
        let varintsSummary: String
        if topLevelVarints.isEmpty {
            varintsSummary = "-"
        } else {
            varintsSummary = topLevelVarints.keys.sorted().map { key in
                "\(key):\(topLevelVarints[key] ?? 0)"
            }.joined(separator: ",")
        }
        var lines = [
            "decrypt-check: \(ok ? "ok" : "failed")",
            "mode: \(mode)",
            "alias: \(alias ?? "(未知)")",
            "store: \(storePath)",
            "keystore: \(keystoreState) versions=\(loadedKeyVersions.map(String.init).joined(separator: ","))",
            "row: pk=\(pk.map(String.init) ?? "-") idx=\(messageIndex.map(String.init) ?? "-") keyVersion=\(keyVersion.map(String.init) ?? "-")",
            "bytes: cipher=\(cipherBytes.map(String.init) ?? "-") plain=\(plainBytes.map(String.init) ?? "-") chars=\(textChars.map(String.init) ?? "-") act=\(activityBlockCount.map(String.init) ?? "-")",
            "varints: \(varintsSummary)",
            "phase2: comp=\(completenessState ?? "-") seg=\(segmentType ?? "-") signal=\(completionSignal ?? "-") stopped=\(flag(wasStopped)) abort=\(abortReason ?? "-") deliv=\(deliveryStatus ?? "-") wait=\(flag(waitingForUser)) consent=\(flag(hasToolConsentBlock)) elicit=\(flag(hasElicitationsBlock)) goal=\(goalStatus ?? "-") thChars=\(thoughtChars.map(String.init) ?? "-")",
        ]
        if let modelName, !modelName.isEmpty {
            lines.append("model: \(modelName)")
        }
        if let error, !error.isEmpty {
            lines.append("error: \(error)")
        }
        return lines.joined(separator: "\n")
    }

    private func flag(_ value: Bool?) -> String {
        guard let value else { return "-" }
        return value ? "1" : "0"
    }
}

/// Per-row decoded cache entry. Holds plaintext in memory only.
struct CachedDecodedRow {
    var chatUUID: String
    var pk: Int64
    var opt: Int
    var messageIndex: Int
    var byteSize: Int
    var hasTaskArtifacts: Bool
    var text: String
    /// Paragraph-normalized field-3 markdown; computed once per decode / cache entry.
    var normalizedText: String
    var activityBlockCount: Int
    var thoughtField19Count: Int
    var thoughtField21Count: Int
    var topLevelVarints: [UInt64: UInt64]
    var keyVersion: UInt32
    var cipherBytes: Int
    var plainBytes: Int
    var thoughtLines: [String]
    var completionSignal: DBCompletionSignal
    var completenessLabel: String
    var segmentLabel: String
    var wasStopped: Bool
    var abortReasonLabel: String
    var deliveryStatusLabel: String
    var deliveryStatusCode: Int?
    var hasDeliveryFailure: Bool
    var deliveryFailureRetryable: Bool
    var hasNonUserAbort: Bool
    var waitingForUser: Bool
    var hasToolConsentBlock: Bool
    var hasElicitationsBlock: Bool
    var goalStatusLabel: String
    var modelName: String
    var remyStatusLines: [String] = []
    var remyToolCalls: [DecodedToolCall] = []
    var generatedImages: [DecodedGeneratedImage] = []
    var goalStatus: RemyGoalStatus = .unspecified
    var browserWaitingForUser: Bool = false
    var remyTaskComplete: Bool = false
    var messageUUID: String = ""
    var actionCards: [DecodedActionCard] = []
    var followUpSuggestions: DecodedFollowUpSuggestions? = nil
    var documentArtifacts: [DecodedDocumentArtifact] = []
    var webSources: [DecodedWebSource] = []
    var webSourcesFromFallbackOnly: Bool = false
    var unhandledMessageTreeFields: [UnhandledMessageTreeField] = []
    var protoTimestamp: UInt64? = nil
    var turnPairUserUUID: String = ""
    var remyDisplayTruncated: Bool = false
    var toolCallsDisplayTruncated: Bool = false
    var topLevelFieldsTruncated: Bool = false
}

private struct CachedDecryptEntry {
    var opt: Int
    var row: CachedDecodedRow
}

/// Read-only DB reply reader. Reuses the injected store connection and keystore.
final class ChatMessageDecryptor {
    static let maxCachedRows = 128

    private let chatStore: PersistentChatStore
    private let keystore: KeyProviding
    private let aliasProvider: () -> String?
    private let lock = NSLock()
    private var cache: [Int64: CachedDecryptEntry] = [:]
    private var cacheOrder: [Int64] = []
    private var cachedStoreGeneration: UInt64 = 0
    private static let maxCombinedThoughtLines = 256
    private static let maxThoughtLineChars = ChatMessageProto.maxThoughtLineChars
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
    }

    func release(chatUUID: String) {
        guard !chatUUID.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        let stale = cacheOrder.filter { cache[$0]?.row.chatUUID == chatUUID }
        for key in stale {
            cache.removeValue(forKey: key)
        }
        cacheOrder.removeAll { stale.contains($0) }
    }

    func clearCache() {
        lock.lock()
        cache.removeAll()
        cacheOrder.removeAll()
        cachedStoreGeneration = 0
        lock.unlock()
    }

    func cachedRowCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return cache.count
    }

    func readLatestReply(
        chatUUID: String,
        afterIndex: Int?,
        excludingPK: Int64?,
        afterUserIndex: Int? = nil,
        excludingUserPK: Int64? = nil,
        requireNewUserRow: Bool = false,
        turnStartedAt: TimeInterval? = nil
    ) -> DBReplyReadResult {
        do {
            guard let batch = try chatStore.withReader({ reader -> (
                userMetas: [MessageMeta],
                userRows: [Int64: EncryptedAssistantRow],
                assistantMetas: [AssistantMessageMeta],
                assistantRows: [Int64: EncryptedAssistantRow]
            ) in
                let userMetas: [MessageMeta]
                var userRows: [Int64: EncryptedAssistantRow] = [:]
                if requireNewUserRow {
                    userMetas = try reader.userRowsMeta(
                        chatUUID: chatUUID,
                        afterIndex: afterUserIndex,
                        excludingPK: excludingUserPK
                    )
                    if userMetas.isEmpty {
                        return ([], [:], [], [:])
                    }
                    userRows.reserveCapacity(userMetas.count)
                    for meta in userMetas {
                        if let encrypted = try reader.encryptedRow(pk: meta.pk) {
                            userRows[meta.pk] = encrypted
                        }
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
                    return (userMetas, userRows, [], [:])
                }
                var rows: [Int64: EncryptedAssistantRow] = [:]
                rows.reserveCapacity(metas.count)
                for meta in metas {
                    if let encrypted = try reader.encryptedAssistantRow(pk: meta.pk) {
                        rows[meta.pk] = encrypted
                    }
                }
                return (userMetas, userRows, metas, rows)
            }) else {
                return .hardFailure("chat store unavailable")
            }
            invalidateCacheIfStoreChanged()
            let (userMetas, userRows, allAssistantMetas, encryptedRows) = batch

            var matchedUserMeta: MessageMeta?
            var matchedUserUUID: String?
            if requireNewUserRow {
                guard !userMetas.isEmpty else {
                    return .noNewRow()
                }
                for meta in userMetas.reversed() {
                    let decoded: CachedDecodedRow
                    if let cached = cachedRow(pk: meta.pk, opt: meta.opt) {
                        decoded = cached
                    } else if let encrypted = userRows[meta.pk] {
                        decoded = try decryptAndDecode(encrypted, chatUUID: chatUUID)
                        storeCache(decoded)
                    } else {
                        return .transientError("user row not yet readable")
                    }
                    if Self.isStaleBackfill(protoTimestamp: decoded.protoTimestamp, turnStartedAt: turnStartedAt) {
                        continue
                    }
                    matchedUserMeta = meta
                    let candidateUUID = !decoded.messageUUID.isEmpty ? decoded.messageUUID : meta.messageUUID
                    matchedUserUUID = candidateUUID.isEmpty ? nil : candidateUUID
                    break
                }
                guard matchedUserMeta != nil else {
                    return .noNewRow()
                }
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
                return .noNewRow(userRowConfirmed: matchedUserMeta != nil)
            }

            var decodedRows: [CachedDecodedRow] = []
            decodedRows.reserveCapacity(metas.count)
            for meta in metas {
                let decoded: CachedDecodedRow
                if let cached = cachedRow(pk: meta.pk, opt: meta.opt) {
                    decoded = cached
                } else {
                    guard let encrypted = encryptedRows[meta.pk] else {
                        return .transientError("assistant row not yet readable")
                    }
                    decoded = try decryptAndDecode(encrypted, chatUUID: chatUUID)
                    storeCache(decoded)
                }
                if let expectedUserUUID = matchedUserUUID,
                   !expectedUserUUID.isEmpty,
                   !decoded.turnPairUserUUID.isEmpty,
                   decoded.turnPairUserUUID != expectedUserUUID {
                    continue
                }
                if Self.isStaleBackfill(protoTimestamp: decoded.protoTimestamp, turnStartedAt: turnStartedAt) {
                    continue
                }
                decodedRows.append(decoded)
            }
            if decodedRows.isEmpty {
                return .noNewRow(userRowConfirmed: matchedUserMeta != nil)
            }
            return .decrypted(Self.combine(decodedRows))
        } catch {
            return classify(error)
        }
    }

    static func isStaleBackfill(protoTimestamp: UInt64?, turnStartedAt: TimeInterval?) -> Bool {
        guard let turnStartedAt, let ts = protoTimestamp, ts > 0 else {
            return false
        }
        return TimeInterval(ts) < turnStartedAt - staleBackfillToleranceSeconds
    }

    /// Latest assistant row for diagnostics. Does not join earlier turns.
    func readLatestAssistantSnapshot(chatUUID: String?) -> DBReplyReadResult {
        do {
            guard let wrapped = try chatStore.withReader({ reader in
                try reader.latestEncryptedAssistantRow(chatUUID: chatUUID)
            }) else {
                return .hardFailure("chat store unavailable")
            }
            guard let encrypted = wrapped else {
                return .noNewRow()
            }
            invalidateCacheIfStoreChanged()
            if let cached = cachedRow(pk: encrypted.pk, opt: encrypted.opt) {
                return .decrypted(Self.combine([cached]))
            }
            let decoded = try decryptAndDecode(encrypted, chatUUID: chatUUID ?? "")
            storeCache(decoded)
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
            report.keystoreState = keystore.status().state
            report.loadedKeyVersions = keystore.status().loadedVersions
            return report
        }
    }

    private func decryptAndDecode(_ row: EncryptedAssistantRow, chatUUID: String) throws -> CachedDecodedRow {
        let opened = try ArgoCrypt.decrypt(row.encryptedBytes) { keyID, version in
            try self.keystore.key(keyID: keyID, version: version, allowReload: true)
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
            completenessLabel: decoded.completenessState.label,
            segmentLabel: decoded.segmentType.label,
            wasStopped: decoded.wasStopped,
            abortReasonLabel: decoded.abortReason.label,
            deliveryStatusLabel: decoded.deliveryStatus.label,
            deliveryStatusCode: Self.deliveryStatusCode(decoded.deliveryStatus),
            hasDeliveryFailure: decoded.hasDeliveryFailure,
            deliveryFailureRetryable: decoded.deliveryFailureRetryable,
            hasNonUserAbort: decoded.hasNonUserAbort,
            waitingForUser: decoded.waitingForUserFromDB,
            hasToolConsentBlock: decoded.hasToolConsentBlock,
            hasElicitationsBlock: decoded.hasElicitationsBlock,
            goalStatusLabel: decoded.latestGoalStatus.label,
            modelName: decoded.modelName,
            remyStatusLines: decoded.remyStatusLines,
            remyToolCalls: decoded.remyToolCalls,
            generatedImages: preserveFirstSeenImageMetadata(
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
            unhandledMessageTreeFields: decoded.unhandledMessageTreeFields,
            protoTimestamp: decoded.timestamp,
            turnPairUserUUID: decoded.turnPairUserUUID,
            remyDisplayTruncated: decoded.remyDisplayTruncated,
            toolCallsDisplayTruncated: decoded.toolCallsDisplayTruncated,
            topLevelFieldsTruncated: decoded.topLevelFieldsTruncated
        )
    }

    static func combine(_ rows: [CachedDecodedRow]) -> DBReplySnapshot {
        let latest = rows[rows.count - 1]
        // Per-row normalization (cached on decode) prevents an unclosed fence in one row
        // from suppressing breaks in subsequent rows when rows are joined.
        let markdown = rows
            .map(\.normalizedText)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n\n")
        let thoughtText = combinedThoughtText(rows)
        var remyStatusLines: [String] = []
        var remyToolCalls: [DecodedToolCall] = []
        var generatedImages: [DecodedGeneratedImage] = []
        var followUpSuggestions: DecodedFollowUpSuggestions? = nil
        var documentArtifacts: [DecodedDocumentArtifact] = []
        var webSources: [DecodedWebSource] = []
        var unhandledMessageTreeFields: [UnhandledMessageTreeField] = []
        let anyAuthoritativeWebSources = rows.contains {
            !$0.webSourcesFromFallbackOnly && !$0.webSources.isEmpty
        }
        for row in rows {
            remyStatusLines.append(contentsOf: row.remyStatusLines)
            remyToolCalls = DecodedMediaSupport.mergeToolCalls(
                remyToolCalls,
                row.remyToolCalls,
                cap: DecodedMediaSupport.maxToolCallsPerRow
            )
            generatedImages = DecodedMediaSupport.mergeImages(generatedImages, row.generatedImages)
            if let suggestions = row.followUpSuggestions, !suggestions.isEmpty {
                followUpSuggestions = suggestions
            }
            documentArtifacts = DecodedMediaSupport.mergeDocumentArtifacts(
                documentArtifacts,
                row.documentArtifacts
            )
            if !row.webSources.isEmpty,
               !(anyAuthoritativeWebSources && row.webSourcesFromFallbackOnly) {
                webSources = DecodedMediaSupport.mergeWebSources(webSources, row.webSources)
            }
            unhandledMessageTreeFields = DecodedMediaSupport.mergeUnhandledFields(
                unhandledMessageTreeFields,
                row.unhandledMessageTreeFields
            )
        }
        var goalStatus: RemyGoalStatus = .unspecified
        for row in rows where row.goalStatus != .unspecified {
            goalStatus = row.goalStatus
        }
        let anyStreaming = rows.contains { $0.completionSignal == .streaming }
        let anyConsent = rows.contains(where: \.hasToolConsentBlock)
        let combinedWaiting = Self.combinedWaitingForUser(
            markdown: markdown,
            rows: rows,
            latest: latest,
            goalStatus: goalStatus
        )
        let completionSignal: DBCompletionSignal
        if anyStreaming || combinedWaiting || anyConsent {
            completionSignal = .streaming
        } else if latest.completionSignal == .complete {
            completionSignal = .complete
        } else if latest.completionSignal == .stopped {
            completionSignal = .stopped
        } else {
            completionSignal = latest.completionSignal
        }
        return DBReplySnapshot(
            markdown: markdown,
            pk: latest.pk,
            opt: latest.opt,
            messageIndex: latest.messageIndex,
            byteSize: latest.byteSize,
            rowCount: rows.count,
            hasTaskArtifacts: latest.hasTaskArtifacts,
            activityBlockCount: latest.activityBlockCount,
            thoughtField19Count: latest.thoughtField19Count,
            thoughtField21Count: latest.thoughtField21Count,
            topLevelVarints: latest.topLevelVarints,
            keyVersion: latest.keyVersion,
            cipherBytes: latest.cipherBytes,
            plainBytes: latest.plainBytes,
            thoughtText: thoughtText,
            completionSignal: completionSignal,
            completenessLabel: latest.completenessLabel,
            segmentLabel: latest.segmentLabel,
            wasStopped: latest.wasStopped,
            abortReasonLabel: latest.abortReasonLabel,
            deliveryStatusLabel: latest.deliveryStatusLabel,
            deliveryStatusCode: latest.deliveryStatusCode,
            hasDeliveryFailure: rows.contains(where: \.hasDeliveryFailure),
            deliveryFailureRetryable: rows.last(where: \.hasDeliveryFailure)?.deliveryFailureRetryable ?? false,
            hasNonUserAbort: rows.contains(where: \.hasNonUserAbort),
            waitingForUser: combinedWaiting,
            hasToolConsentBlock: rows.contains(where: \.hasToolConsentBlock),
            hasElicitationsBlock: rows.contains(where: \.hasElicitationsBlock),
            goalStatusLabel: goalStatus.label,
            modelName: latest.modelName,
            remyStatusLines: remyStatusLines,
            remyToolCalls: remyToolCalls,
            generatedImages: generatedImages,
            goalStatus: goalStatus,
            browserWaitingForUser: latest.browserWaitingForUser,
            remyTaskComplete: latest.remyTaskComplete,
            chatUUID: latest.chatUUID,
            messageUUID: latest.messageUUID,
            actionCards: latest.actionCards,
            followUpSuggestions: followUpSuggestions ?? latest.followUpSuggestions,
            documentArtifacts: documentArtifacts,
            webSources: webSources,
            unhandledMessageTreeFields: unhandledMessageTreeFields,
            protoTimestamp: latest.protoTimestamp,
            turnPairUserUUID: latest.turnPairUserUUID,
            remyDisplayTruncated: rows.contains(where: \.remyDisplayTruncated),
            toolCallsDisplayTruncated: rows.contains(where: \.toolCallsDisplayTruncated),
            topLevelFieldsTruncated: rows.contains(where: \.topLevelFieldsTruncated)
        )
    }

    private static func combinedWaitingForUser(
        markdown: String,
        rows: [CachedDecodedRow],
        latest: CachedDecodedRow,
        goalStatus: RemyGoalStatus
    ) -> Bool {
        if latest.browserWaitingForUser { return true }
        if rows.contains(where: \.hasToolConsentBlock) { return true }
        let hasElicit = rows.contains(where: \.hasElicitationsBlock)
        guard hasElicit, !latest.remyTaskComplete, !latest.wasStopped else { return false }
        if goalStatus == .blocked || latest.goalStatus == .blocked { return true }
        let unanswered = markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let incomplete = latest.completionSignal != .complete
        return unanswered && incomplete
    }

    /// Locates one generated image in conversation order using the `(pk, opt)` decode cache.
    /// Fails closed (`nil`) when any assistant row in the chat cannot be decrypted.
    func computeImageAddress(chatUUID: String, messagePK: Int64, imageSlotKey: String) -> DBImageAddress? {
        guard let layout = conversationImageLayout(chatUUID: chatUUID) else { return nil }
        guard let turn = layout.turns.first(where: { $0.pk == messagePK }) else { return nil }
        let needle = imageSlotKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return nil }
        guard let imageIndex = turn.images.firstIndex(where: { image in
            image.slotKey == needle || image.dedupKey == needle || image.localSlotKey == needle
        }) else {
            return nil
        }
        return DBImageAddress(
            chatUUID: chatUUID,
            messagePK: messagePK,
            messageUUID: turn.messageUUID,
            messageIndex: turn.messageIndex,
            assistantTurnOrdinal: turn.ordinal,
            totalAssistantTurnsInChat: layout.turns.count,
            imageIndexInMessage: imageIndex,
            messageImageCount: turn.images.count,
            conversationImageIndex: turn.conversationImageOffset + imageIndex,
            totalConversationImages: layout.totalImages
        )
    }

    /// Counts generated images on assistant rows in `chatUUID`.
    /// When `upToInclusivePK` is set, only rows with `Z_PK <= upToInclusivePK` are counted.
    /// Fails closed when any required assistant row cannot be decrypted.
    func conversationImageCount(chatUUID: String, upToInclusivePK: Int64?) -> Int? {
        guard let layout = conversationImageLayout(chatUUID: chatUUID) else { return nil }
        guard let upToInclusivePK else { return layout.totalImages }
        let baselineIndex = layout.turns.first(where: { $0.pk == upToInclusivePK })?.messageIndex
        return layout.turns
            .filter { turn in
                if let baselineIndex {
                    return turn.messageIndex < baselineIndex
                        || (turn.messageIndex == baselineIndex && turn.pk <= upToInclusivePK)
                }
                return turn.pk <= upToInclusivePK
            }
            .reduce(0) { $0 + $1.images.count }
    }

    private struct ConversationImageTurn {
        var pk: Int64
        var ordinal: Int
        var messageIndex: Int
        var messageUUID: String
        var images: [DecodedGeneratedImage]
        var conversationImageOffset: Int
    }

    private struct ConversationImageLayout {
        var turns: [ConversationImageTurn]
        var totalImages: Int
    }

    private func conversationImageLayout(chatUUID: String) -> ConversationImageLayout? {
        guard !chatUUID.isEmpty else { return nil }
        do {
            guard let metas = try chatStore.withReader({ reader in
                try reader.allMessageMetas(chatUUID: chatUUID)
            }) else {
                return nil
            }
            invalidateCacheIfStoreChanged()
            let assistant = collapsedAssistantMetas(metas.filter { !$0.isUser })
            var encryptedRows: [Int64: EncryptedAssistantRow]?
            do {
                try chatStore.withReader { reader in
                    var map: [Int64: EncryptedAssistantRow] = [:]
                    for meta in assistant {
                        guard let row = try reader.encryptedAssistantRow(pk: meta.pk) else {
                            encryptedRows = nil
                            return
                        }
                        map[meta.pk] = row
                    }
                    encryptedRows = map
                }
            } catch {
                return nil
            }
            guard let encryptedRows else { return nil }
            var turns: [ConversationImageTurn] = []
            var offset = 0
            for (ordinal, meta) in assistant.enumerated() {
                guard let encrypted = encryptedRows[meta.pk],
                      let row = decodedAssistantRow(
                          meta: meta,
                          chatUUID: chatUUID,
                          encrypted: encrypted
                      ) else {
                    return nil
                }
                turns.append(
                    ConversationImageTurn(
                        pk: meta.pk,
                        ordinal: ordinal,
                        messageIndex: meta.messageIndex,
                        messageUUID: row.messageUUID.isEmpty ? meta.messageUUID : row.messageUUID,
                        images: row.generatedImages,
                        conversationImageOffset: offset
                    )
                )
                offset += row.generatedImages.count
            }
            return ConversationImageLayout(turns: turns, totalImages: offset)
        } catch {
            return nil
        }
    }

    private func collapsedAssistantMetas(_ rows: [MessageMeta]) -> [MessageMeta] {
        var bestByKey: [String: MessageMeta] = [:]
        for meta in rows {
            let uuid = meta.messageUUID.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = uuid.isEmpty ? "idx:\(meta.messageIndex)" : "uuid:\(uuid)"
            if let existing = bestByKey[key] {
                if meta.pk > existing.pk || (meta.pk == existing.pk && meta.opt > existing.opt) {
                    bestByKey[key] = meta
                }
            } else {
                bestByKey[key] = meta
            }
        }
        return bestByKey.values.sorted {
            $0.messageIndex != $1.messageIndex
                ? $0.messageIndex < $1.messageIndex
                : $0.pk < $1.pk
        }
    }

    private func decodedAssistantRow(meta: MessageMeta, chatUUID: String) -> CachedDecodedRow? {
        if let cached = cachedRow(pk: meta.pk, opt: meta.opt) {
            return cached
        }
        do {
            guard let wrapped = try chatStore.withReader({ reader in
                try reader.encryptedAssistantRow(pk: meta.pk)
            }), let encrypted = wrapped else {
                return nil
            }
            return decodedAssistantRow(meta: meta, chatUUID: chatUUID, encrypted: encrypted)
        } catch {
            return nil
        }
    }

    private func decodedAssistantRow(
        meta: MessageMeta,
        chatUUID: String,
        encrypted: EncryptedAssistantRow
    ) -> CachedDecodedRow? {
        if let cached = cachedRow(pk: meta.pk, opt: meta.opt) {
            return cached
        }
        do {
            let decoded = try decryptAndDecode(encrypted, chatUUID: chatUUID)
            storeCache(decoded)
            return decoded
        } catch {
            return nil
        }
    }

    static func deliveryStatusCode(_ status: ChatMessageDeliveryStatus) -> Int? {
        switch status {
        case .unspecified:
            return nil
        case .pending:
            return 1
        case .delivered:
            return 2
        case .failed:
            return 3
        }
    }

    static func unknownVarintsSummary(_ varints: [UInt64: UInt64]) -> String? {
        if varints.isEmpty { return nil }
        return varints.keys.sorted().map { key in
            "\(key):\(varints[key] ?? 0)"
        }.joined(separator: ",")
    }

    private static func combinedThoughtText(_ rows: [CachedDecodedRow]) -> String {
        var lines: [String] = []
        var seen: Set<String> = []
        for row in rows {
            for candidate in row.thoughtLines {
                guard lines.count < Self.maxCombinedThoughtLines else {
                    return lines.joined(separator: "\n")
                }
                var trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                if trimmed.count > Self.maxThoughtLineChars {
                    trimmed = String(trimmed.prefix(Self.maxThoughtLineChars))
                }
                guard seen.insert(trimmed).inserted else { continue }
                lines.append(trimmed)
            }
        }
        return lines.joined(separator: "\n")
    }

    private func invalidateCacheIfStoreChanged() {
        let generation = chatStore.generation
        lock.lock()
        defer { lock.unlock() }
        guard generation != cachedStoreGeneration else { return }
        cache.removeAll()
        cacheOrder.removeAll()
        cachedStoreGeneration = generation
    }

    private func cachedRow(pk: Int64, opt: Int) -> CachedDecodedRow? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = cache[pk], entry.opt == opt else { return nil }
        return entry.row
    }

    /// Keep the first non-empty alt / inline bytes / dimensions for a slot across row re-flushes.
    private func preserveFirstSeenImageMetadata(
        pk: Int64,
        images: [DecodedGeneratedImage]
    ) -> [DecodedGeneratedImage] {
        lock.lock()
        let previous = cache[pk]?.row.generatedImages ?? []
        lock.unlock()
        guard !previous.isEmpty else { return images }
        var previousBySlot: [String: DecodedGeneratedImage] = [:]
        for image in previous {
            if let slot = image.slotKey, !slot.isEmpty {
                previousBySlot[slot] = image
            }
        }
        return images.map { image in
            guard let slot = image.slotKey, let earlier = previousBySlot[slot] else { return image }
            var merged = DecodedMediaSupport.mergeImageMetadata(earlier, image)
            merged.url = image.url ?? merged.url
            merged.urlKey = image.urlKey ?? merged.urlKey
            merged.dedupKey = image.dedupKey
            merged.slotKey = image.slotKey
            merged.localSlotKey = image.localSlotKey ?? merged.localSlotKey
            merged.blockOrdinal = image.blockOrdinal ?? merged.blockOrdinal
            merged.itemIndex = image.itemIndex ?? merged.itemIndex
            merged.blockSource = image.blockSource
            return merged
        }
    }

    private func storeCache(_ row: CachedDecodedRow) {
        lock.lock()
        defer { lock.unlock() }
        if cache[row.pk] == nil {
            cacheOrder.append(row.pk)
        }
        cache[row.pk] = CachedDecryptEntry(opt: row.opt, row: row)
        while cacheOrder.count > Self.maxCachedRows {
            let oldest = cacheOrder.removeFirst()
            cache.removeValue(forKey: oldest)
        }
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

/// What was already in `ChatInfo2.store` before this prompt was sent.
struct TurnBaseline: Equatable {
    /// Latest assistant `ZBYTESIZE` already in the store before this prompt.
    var assistantByteSize: Int
    /// Latest assistant `ZMESSAGEINDEX` already in the store before this prompt.
    var dbAssistantIndex: Int? = nil
    /// Latest assistant `Z_PK` already in the store before this prompt.
    var dbAssistantPK: Int64? = nil
    /// Latest user (`ZISUSERTURN=1`) `ZMESSAGEINDEX` already in the store before this prompt.
    var dbUserIndex: Int? = nil
    /// Latest user (`ZISUSERTURN=1`) `Z_PK` already in the store before this prompt.
    var dbUserPK: Int64? = nil
    /// When true, `readLatestReply` waits for a new user row after `(dbUserIndex, dbUserPK)`
    /// and binds assistant rows to that turn, ignoring historical server backfills.
    var requireNewUserRow: Bool = false
    /// Unix epoch seconds right before prompt submission, used to reject stale backfills (`f13.f1`).
    var turnStartedAt: TimeInterval? = nil
    /// When false, DB follow-up must not query with a nil / unknown cursor.
    var dbBaselineValid: Bool = true

    static let empty = TurnBaseline(
        assistantByteSize: 0
    )
}

struct TurnReplyState: Equatable {
    var emittedFromDB = false
    var lastDBSnapshot: DBReplySnapshot?
    var lastTransientLogAt: TimeInterval = 0
    var transientSince: TimeInterval?
    /// Stage-1 clock: first pending observation, or the turn start if provided.
    var noNewRowWaitStartedAt: TimeInterval?
    /// True once this turn's user row has been observed in the bound chat.
    var userRowConfirmed = false
    /// Stage-2 clock: when the user row was first confirmed.
    var userRowConfirmedAt: TimeInterval?
}

/// Pure-DB turn observation. Streaming, thoughts, waiting, and completion all
/// come from the decrypted chat-store row.
enum DBTurnCoordinator {
    static let defaultTransientGrace: TimeInterval = 3.0
    static let defaultNoUserRowTimeout: TimeInterval = 18.0
    static let defaultNoAssistantRowTimeout: TimeInterval = 120.0
    static let deliveryFailureError = "Gemini 消息发送/返回失败"
    static let noUserRowTimeoutError =
        "Timed out waiting for new user message in Gemini DB (no-user-row-timeout; chat may be misbound or send failed)"
    static let noAssistantRowTimeoutError =
        "Timed out waiting for first assistant response row in Gemini DB (no-assistant-row-timeout)"

    static func resolvedNoUserRowTimeout(
        override: TimeInterval? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> TimeInterval {
        if let override, override > 0 { return override }
        return envTimeout("GEMINI_TASK_ACP_NO_USER_ROW_TIMEOUT", environment: environment)
            ?? defaultNoUserRowTimeout
    }

    static func resolvedNoAssistantRowTimeout(
        override: TimeInterval? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> TimeInterval {
        if let override, override > 0 { return override }
        return envTimeout("GEMINI_TASK_ACP_NO_ASSISTANT_ROW_TIMEOUT", environment: environment)
            ?? defaultNoAssistantRowTimeout
    }

    private static func envTimeout(_ key: String, environment: [String: String]) -> TimeInterval? {
        guard let raw = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
              let seconds = TimeInterval(raw),
              seconds > 0 else { return nil }
        return seconds
    }

    static func observation(
        state: inout TurnReplyState,
        result: DBReplyReadResult,
        approval: ApprovalRequest? = nil,
        baselineByteSize: Int = 0,
        now: TimeInterval = CFAbsoluteTimeGetCurrent(),
        transientGrace: TimeInterval = defaultTransientGrace,
        userRowConfirmed: Bool = false,
        turnStartedAt: TimeInterval? = nil,
        noUserRowTimeout: TimeInterval? = nil,
        noAssistantRowTimeout: TimeInterval? = nil,
        log: (String) -> Void = { StderrLog.write($0) }
    ) -> TurnObservation {
        switch result {
        case .decrypted(let snapshot):
            state.transientSince = nil
            state.userRowConfirmed = true
            if state.userRowConfirmedAt == nil {
                state.userRowConfirmedAt = now
            }
            let markdownEmpty = snapshot.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if !markdownEmpty || !snapshot.generatedImages.isEmpty {
                state.emittedFromDB = true
            }
            state.lastDBSnapshot = snapshot
            let stopVisible = snapshot.completionSignal == .streaming
            let surfacedError: String?
            if snapshot.hasDeliveryFailure && snapshot.deliveryFailureRetryable {
                surfacedError = nil
            } else if ((snapshot.hasDeliveryFailure && !snapshot.deliveryFailureRetryable) || snapshot.hasNonUserAbort)
                && markdownEmpty
                && snapshot.generatedImages.isEmpty
                && !stopVisible {
                surfacedError = deliveryFailureError
            } else {
                surfacedError = nil
            }
            var resolvedApproval = approval
            if resolvedApproval == nil, let card = snapshot.pendingActionCard {
                resolvedApproval = ApprovalRequest.fromDBActionCard(
                    card,
                    pk: snapshot.pk,
                    toolCalls: snapshot.remyToolCalls
                )
            }
            return dbObservation(
                snapshot: snapshot,
                approval: resolvedApproval,
                blocksFinish: resolvedApproval != nil,
                error: surfacedError,
                diagnostic: snapshot.diagnosticSummary
            )

        case .noNewRow(let readUserConfirmed):
            state.transientSince = nil
            if state.emittedFromDB, let held = state.lastDBSnapshot {
                return dbObservation(
                    snapshot: held,
                    approval: holdPreservingApproval(approval, snapshot: held),
                    stopVisible: true,
                    blocksFinish: true,
                    error: nil,
                    diagnostic: held.diagnosticSummary
                )
            }
            if readUserConfirmed || userRowConfirmed {
                state.userRowConfirmed = true
                if state.userRowConfirmedAt == nil {
                    state.userRowConfirmedAt = now
                }
            }
            if state.noNewRowWaitStartedAt == nil {
                state.noNewRowWaitStartedAt = now
            }
            let userTimeout = resolvedNoUserRowTimeout(override: noUserRowTimeout)
            let assistantTimeout = resolvedNoAssistantRowTimeout(override: noAssistantRowTimeout)
            if state.userRowConfirmed {
                let confirmedAt = state.userRowConfirmedAt ?? now
                if now - confirmedAt >= assistantTimeout {
                    return timeoutObservation(
                        approval: approval,
                        byteSize: baselineByteSize,
                        error: noAssistantRowTimeoutError,
                        diagnostic: "no-assistant-row-timeout"
                    )
                }
                return pendingObservation(
                    approval: approval,
                    byteSize: baselineByteSize,
                    diagnostic: "awaiting-assistant-row"
                )
            }
            let startedAt = state.noNewRowWaitStartedAt ?? now
            if now - startedAt >= userTimeout {
                return timeoutObservation(
                    approval: approval,
                    byteSize: baselineByteSize,
                    error: noUserRowTimeoutError,
                    diagnostic: "no-user-row-timeout"
                )
            }
            return pendingObservation(
                approval: approval,
                byteSize: baselineByteSize,
                diagnostic: "no-user-row"
            )

        case .transientError(let reason):
            if state.transientSince == nil {
                state.transientSince = now
            }
            if let since = state.transientSince, now - since >= transientGrace {
                return heldOrPending(
                    snapshot: state.lastDBSnapshot,
                    approval: approval,
                    fallbackByteSize: baselineByteSize,
                    error: "DB 回复暂不可用: \(reason)",
                    diagnostic: "transient-timeout"
                )
            }
            if now - state.lastTransientLogAt >= 2 {
                state.lastTransientLogAt = now
                log("db reply transient error")
            }
            return heldOrPending(
                snapshot: state.lastDBSnapshot,
                approval: approval,
                fallbackByteSize: baselineByteSize,
                error: nil,
                diagnostic: "transient-error"
            )

        case .hardFailure(let reason):
            return heldOrPending(
                snapshot: state.lastDBSnapshot,
                approval: approval,
                fallbackByteSize: state.lastDBSnapshot?.byteSize ?? baselineByteSize,
                error: "DB 回复读取失败: \(reason)",
                diagnostic: "hard-failure"
            )
        }
    }

    private static func holdPreservingApproval(
        _ approval: ApprovalRequest?,
        snapshot: DBReplySnapshot
    ) -> ApprovalRequest? {
        if let approval { return approval }
        guard let card = snapshot.pendingActionCard else { return nil }
        return ApprovalRequest.fromDBActionCard(
            card,
            pk: snapshot.pk,
            toolCalls: snapshot.remyToolCalls
        )
    }

    private static func thoughtLines(_ text: String) -> [String] {
        text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private static func dbObservation(
        snapshot: DBReplySnapshot,
        approval: ApprovalRequest?,
        stopVisible: Bool? = nil,
        blocksFinish: Bool,
        error: String?,
        diagnostic: String
    ) -> TurnObservation {
        let streaming = stopVisible ?? (snapshot.completionSignal == .streaming)
        return TurnObservation(
            thoughtText: snapshot.thoughtText,
            markdown: snapshot.markdown,
            stopVisible: streaming,
            byteSize: snapshot.byteSize,
            approval: approval,
            waitingForInput: snapshot.waitingForUser,
            blocksFinish: blocksFinish,
            error: error,
            replyFromDB: true,
            dbDiagnostic: diagnostic,
            dbCompletion: snapshot.completionSignal,
            thoughts: thoughtLines(snapshot.thoughtText),
            deliveryStatus: snapshot.deliveryStatusCode,
            wasStopped: snapshot.wasStopped,
            abortReason: snapshot.abortReasonLabel == "unspecified" ? nil : snapshot.abortReasonLabel,
            activityBlockCount: snapshot.activityBlockCount,
            operationCount: snapshot.thoughtField19Count,
            hasToolConsentBlock: snapshot.hasToolConsentBlock,
            hasTaskArtifacts: snapshot.hasTaskArtifacts,
            rowCount: snapshot.rowCount,
            latestRowPK: snapshot.pk,
            unknownVarints: ChatMessageDecryptor.unknownVarintsSummary(snapshot.topLevelVarints),
            thoughtField21Count: snapshot.thoughtField21Count,
            remyStatusLines: snapshot.remyStatusLines,
            remyToolCalls: snapshot.remyToolCalls,
            generatedImages: snapshot.generatedImages,
            goalStatus: snapshot.goalStatus,
            hasElicitationsBlock: snapshot.hasElicitationsBlock,
            browserWaitingForUser: snapshot.browserWaitingForUser,
            remyTaskComplete: snapshot.remyTaskComplete,
            actionCards: snapshot.actionCards,
            pendingActionCard: snapshot.pendingActionCard,
            followUpSuggestions: snapshot.followUpSuggestions,
            documentArtifacts: snapshot.documentArtifacts,
            webSources: snapshot.webSources,
            unhandledMessageTreeFields: snapshot.unhandledMessageTreeFields
        )
    }

    private static func timeoutObservation(
        approval: ApprovalRequest?,
        byteSize: Int,
        error: String,
        diagnostic: String
    ) -> TurnObservation {
        TurnObservation(
            thoughtText: "",
            markdown: "",
            stopVisible: false,
            byteSize: byteSize,
            approval: approval,
            waitingForInput: false,
            blocksFinish: false,
            error: error,
            replyFromDB: true,
            dbDiagnostic: diagnostic,
            dbCompletion: .streaming
        )
    }

    private static func pendingObservation(
        approval: ApprovalRequest?,
        byteSize: Int,
        diagnostic: String
    ) -> TurnObservation {
        TurnObservation(
            thoughtText: "",
            markdown: "",
            stopVisible: true,
            byteSize: byteSize,
            approval: approval,
            waitingForInput: false,
            blocksFinish: true,
            error: nil,
            replyFromDB: true,
            dbDiagnostic: diagnostic,
            dbCompletion: .streaming
        )
    }

    private static func heldOrPending(
        snapshot: DBReplySnapshot?,
        approval: ApprovalRequest?,
        fallbackByteSize: Int,
        error: String?,
        diagnostic: String
    ) -> TurnObservation {
        if let snapshot {
            return dbObservation(
                snapshot: snapshot,
                approval: holdPreservingApproval(approval, snapshot: snapshot),
                stopVisible: true,
                blocksFinish: true,
                error: error,
                diagnostic: diagnostic
            )
        }
        var pending = pendingObservation(
            approval: approval,
            byteSize: fallbackByteSize,
            diagnostic: diagnostic
        )
        pending.error = error
        return pending
    }
}
