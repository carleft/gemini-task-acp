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

    /// Character count of combined thought text. Metadata only.
    var thoughtChars: Int { thoughtText.count }

    /// Compact metadata-only summary. Never includes reply text, thought text, or delivery error text.
    var diagnosticSummary: String {
        let varintsSummary: String
        if topLevelVarints.isEmpty {
            varintsSummary = "-"
        } else {
            varintsSummary = topLevelVarints.keys.sorted().map { key in
                "\(key):\(topLevelVarints[key] ?? 0)"
            }.joined(separator: ",")
        }
        return "pk=\(pk) opt=\(opt) idx=\(messageIndex) rows=\(rowCount) act=\(activityBlockCount) comp=\(completenessLabel) seg=\(segmentLabel) stopped=\(wasStopped ? 1 : 0) abort=\(abortReasonLabel) deliv=\(deliveryStatusLabel) wait=\(waitingForUser ? 1 : 0) consent=\(hasToolConsentBlock ? 1 : 0) elicit=\(hasElicitationsBlock ? 1 : 0) goal=\(goalStatusLabel) thChars=\(thoughtChars) v=\(varintsSummary)"
    }
}

enum DBReplyReadResult: Equatable {
    case noNewRow
    case decrypted(DBReplySnapshot)
    case transientError(String)
    case hardFailure(String)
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
private struct CachedDecodedRow {
    var chatUUID: String
    var pk: Int64
    var opt: Int
    var messageIndex: Int
    var byteSize: Int
    var hasTaskArtifacts: Bool
    var text: String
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
    private let dbThoughtsEnabled: Bool
    private let lock = NSLock()
    private var cache: [Int64: CachedDecryptEntry] = [:]
    private var cacheOrder: [Int64] = []
    private var cachedStoreGeneration: UInt64 = 0
    private static let maxCombinedThoughtLines = 256
    private static let maxThoughtLineChars = ChatMessageProto.maxThoughtLineChars

    init(
        chatStore: PersistentChatStore,
        keystore: KeyProviding,
        aliasProvider: @escaping () -> String? = { nil },
        dbThoughtsEnabled: Bool = RuntimeConfig.dbThoughtsEnabled()
    ) {
        self.chatStore = chatStore
        self.keystore = keystore
        self.aliasProvider = aliasProvider
        self.dbThoughtsEnabled = dbThoughtsEnabled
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

    func readLatestReply(chatUUID: String, afterIndex: Int?, excludingPK: Int64?) -> DBReplyReadResult {
        do {
            guard let batch = try chatStore.withReader({ reader in
                let metas = try reader.assistantRowsMeta(
                    chatUUID: chatUUID,
                    afterIndex: afterIndex,
                    excludingPK: excludingPK
                )
                if metas.isEmpty {
                    return ([AssistantMessageMeta](), [Int64: EncryptedAssistantRow]())
                }
                var rows: [Int64: EncryptedAssistantRow] = [:]
                rows.reserveCapacity(metas.count)
                for meta in metas {
                    if let encrypted = try reader.encryptedAssistantRow(pk: meta.pk) {
                        rows[meta.pk] = encrypted
                    }
                }
                return (metas, rows)
            }) else {
                return .hardFailure("chat store unavailable")
            }
            invalidateCacheIfStoreChanged()
            let (metas, encryptedRows) = batch
            if metas.isEmpty {
                return .noNewRow
            }

            var decodedRows: [CachedDecodedRow] = []
            decodedRows.reserveCapacity(metas.count)
            for meta in metas {
                if let cached = cachedRow(pk: meta.pk, opt: meta.opt) {
                    decodedRows.append(cached)
                    continue
                }
                guard let encrypted = encryptedRows[meta.pk] else {
                    return .transientError("assistant row not yet readable")
                }
                let decoded = try decryptAndDecode(encrypted, chatUUID: chatUUID)
                storeCache(decoded)
                decodedRows.append(decoded)
            }
            return .decrypted(combine(decodedRows))
        } catch {
            return classify(error)
        }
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
                return .noNewRow
            }
            invalidateCacheIfStoreChanged()
            if let cached = cachedRow(pk: encrypted.pk, opt: encrypted.opt) {
                return .decrypted(combine([cached]))
            }
            let decoded = try decryptAndDecode(encrypted, chatUUID: chatUUID ?? "")
            storeCache(decoded)
            return .decrypted(combine([decoded]))
        } catch {
            return classify(error)
        }
    }

    func checkDecrypt(
        chatUUID: String? = nil,
        mode: ReplySourceMode,
        allowInteraction: Bool = true
    ) -> DecryptCheckReport {
        let storePath = chatStore.currentPath()
        var report = DecryptCheckReport(
            ok: false,
            mode: mode.rawValue,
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
            activityBlockCount: decoded.activityBlockCount,
            thoughtField19Count: decoded.thoughtField19Count,
            thoughtField21Count: decoded.thoughtField21Count,
            topLevelVarints: decoded.topLevelVarints,
            keyVersion: opened.preamble.keyVersion,
            cipherBytes: row.encryptedBytes.count,
            plainBytes: opened.plaintext.count,
            // ACP thoughts are f21 thinking only; f31 Remy status stays in remyStatusLines.
            thoughtLines: dbThoughtsEnabled ? decoded.thoughtLines : [],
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
            modelName: decoded.modelName
        )
    }

    private func combine(_ rows: [CachedDecodedRow]) -> DBReplySnapshot {
        let latest = rows[rows.count - 1]
        let markdown = rows
            .map(\.text)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n\n")
        let thoughtText = dbThoughtsEnabled ? combinedThoughtText(rows) : ""
        let anyStreaming = rows.contains { $0.completionSignal == .streaming }
        let anyWaiting = rows.contains(where: \.waitingForUser)
        let anyConsent = rows.contains(where: \.hasToolConsentBlock)
        let completionSignal: DBCompletionSignal
        if anyStreaming || anyWaiting || anyConsent {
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
            waitingForUser: rows.contains(where: \.waitingForUser),
            hasToolConsentBlock: rows.contains(where: \.hasToolConsentBlock),
            hasElicitationsBlock: rows.contains(where: \.hasElicitationsBlock),
            goalStatusLabel: latest.goalStatusLabel,
            modelName: latest.modelName
        )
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

    private func combinedThoughtText(_ rows: [CachedDecodedRow]) -> String {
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

struct TurnReplyState: Equatable {
    var emittedFromDB = false
    var lockedToAX = false
    var lastDBSnapshot: DBReplySnapshot?
    var lastTransientLogAt: TimeInterval = 0
    var loggedFallback = false
    var transientSince: TimeInterval?
    var noNewRowStoppedSince: TimeInterval?
}

/// Mid-turn source lock for DB replies. AX remains the approval/stop source.
enum DBTurnCoordinator {
    static let defaultTransientGrace: TimeInterval = 15
    static let defaultNoNewRowFallbackGrace: TimeInterval = 2.0
    static let deliveryFailureError = "Gemini 消息发送/返回失败"

    static func observation(
        mode: ReplySourceMode,
        state: inout TurnReplyState,
        result: DBReplyReadResult,
        thoughtText: String,
        stopVisible: Bool,
        approval: ApprovalRequest?,
        waitingForInput: Bool,
        metaByteSize: Int,
        baselineByteSize: Int,
        axFallback: TurnObservation,
        now: TimeInterval = CFAbsoluteTimeGetCurrent(),
        transientGrace: TimeInterval = defaultTransientGrace,
        noNewRowFallbackGrace: TimeInterval = defaultNoNewRowFallbackGrace,
        dbThoughtsEnabled: Bool = true,
        log: (String) -> Void = { StderrLog.write($0) }
    ) -> TurnObservation {
        if mode == .ax || state.lockedToAX {
            var ax = axFallback
            ax.replyFromDB = false
            ax.dbDiagnostic = nil
            ax.dbCompletion = .unknown
            return ax
        }

        let lightweightAX = axFallback.lightweightAX
        let waitingByteSize = baselineByteSize > 0 ? baselineByteSize : metaByteSize

        switch result {
        case .decrypted(let snapshot):
            state.transientSince = nil
            state.noNewRowStoppedSince = nil
            if !snapshot.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                state.emittedFromDB = true
            }
            state.lastDBSnapshot = snapshot
            let markdownEmpty = snapshot.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let surfacedError: String?
            if snapshot.hasDeliveryFailure && snapshot.deliveryFailureRetryable {
                surfacedError = nil
            } else if ((snapshot.hasDeliveryFailure && !snapshot.deliveryFailureRetryable) || snapshot.hasNonUserAbort)
                && markdownEmpty
                && !stopVisible {
                surfacedError = deliveryFailureError
            } else {
                surfacedError = nil
            }
            return dbObservation(
                snapshot: snapshot,
                axThoughtText: thoughtText,
                dbThoughtsEnabled: dbThoughtsEnabled,
                stopVisible: stopVisible,
                approval: approval,
                axWaitingForInput: waitingForInput,
                blocksFinish: false,
                error: surfacedError,
                diagnostic: snapshot.diagnosticSummary,
                lightweightAX: lightweightAX
            )

        case .noNewRow:
            state.transientSince = nil
            if state.emittedFromDB, let held = state.lastDBSnapshot {
                state.noNewRowStoppedSince = nil
                return dbObservation(
                    snapshot: held,
                    axThoughtText: thoughtText,
                    dbThoughtsEnabled: dbThoughtsEnabled,
                    stopVisible: stopVisible,
                    approval: approval,
                    axWaitingForInput: waitingForInput,
                    blocksFinish: true,
                    error: nil,
                    diagnostic: held.diagnosticSummary,
                    lightweightAX: lightweightAX
                )
            }
            if stopVisible {
                state.noNewRowStoppedSince = nil
                return pendingObservation(
                    thoughtText: pendingThoughtText(thoughtText, dbThoughtsEnabled: dbThoughtsEnabled),
                    stopVisible: stopVisible,
                    approval: approval,
                    waitingForInput: waitingForInput,
                    byteSize: waitingByteSize,
                    blocksFinish: true,
                    diagnostic: "no-new-row",
                    lightweightAX: lightweightAX
                )
            }
            if mode == .auto,
               !state.emittedFromDB,
               !axFallback.blocksFinish,
               !axFallback.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if state.noNewRowStoppedSince == nil {
                    state.noNewRowStoppedSince = now
                }
                if let since = state.noNewRowStoppedSince, now - since >= noNewRowFallbackGrace {
                    state.lockedToAX = true
                    if !state.loggedFallback {
                        state.loggedFallback = true
                        log("reply source falling back to ax: db no-new-row timeout")
                    }
                    var ax = axFallback
                    ax.replyFromDB = false
                    ax.dbDiagnostic = nil
                    ax.dbCompletion = .unknown
                    return ax
                }
            } else {
                state.noNewRowStoppedSince = nil
            }
            return pendingObservation(
                thoughtText: pendingThoughtText(thoughtText, dbThoughtsEnabled: dbThoughtsEnabled),
                stopVisible: stopVisible,
                approval: approval,
                waitingForInput: waitingForInput,
                byteSize: waitingByteSize,
                blocksFinish: stopVisible,
                diagnostic: "no-new-row",
                lightweightAX: lightweightAX
            )

        case .transientError(let reason):
            if state.transientSince == nil {
                state.transientSince = now
            }
            if let since = state.transientSince, now - since >= transientGrace {
                if mode == .auto && !state.emittedFromDB {
                    state.lockedToAX = true
                    if !state.loggedFallback {
                        state.loggedFallback = true
                        log("reply source falling back to ax: \(reason)")
                    }
                    var ax = axFallback
                    ax.replyFromDB = false
                    ax.dbDiagnostic = nil
                    ax.dbCompletion = .unknown
                    return ax
                }
                return heldOrPending(
                    snapshot: state.lastDBSnapshot,
                    axThoughtText: thoughtText,
                    dbThoughtsEnabled: dbThoughtsEnabled,
                    stopVisible: stopVisible,
                    approval: approval,
                    axWaitingForInput: waitingForInput,
                    fallbackByteSize: waitingByteSize,
                    error: "DB 回复暂不可用: \(reason)",
                    diagnostic: "transient-timeout",
                    lightweightAX: lightweightAX
                )
            }
            if now - state.lastTransientLogAt >= 2 {
                state.lastTransientLogAt = now
                log("db reply transient error")
            }
            return heldOrPending(
                snapshot: state.lastDBSnapshot,
                axThoughtText: thoughtText,
                dbThoughtsEnabled: dbThoughtsEnabled,
                stopVisible: stopVisible,
                approval: approval,
                axWaitingForInput: waitingForInput,
                fallbackByteSize: waitingByteSize,
                error: nil,
                diagnostic: "transient-error",
                lightweightAX: lightweightAX
            )

        case .hardFailure(let reason):
            if mode == .auto && !state.emittedFromDB {
                state.lockedToAX = true
                if !state.loggedFallback {
                    state.loggedFallback = true
                    log("reply source falling back to ax: \(reason)")
                }
                var ax = axFallback
                ax.replyFromDB = false
                ax.dbDiagnostic = nil
                ax.dbCompletion = .unknown
                return ax
            }
            let error = (mode == .auto && state.emittedFromDB)
                ? "DB 解密中断: \(reason)"
                : "DB 回复读取失败: \(reason)"
            return heldOrPending(
                snapshot: state.lastDBSnapshot,
                axThoughtText: thoughtText,
                dbThoughtsEnabled: dbThoughtsEnabled,
                stopVisible: stopVisible,
                approval: approval,
                axWaitingForInput: waitingForInput,
                fallbackByteSize: state.lastDBSnapshot?.byteSize ?? metaByteSize,
                error: error,
                diagnostic: "hard-failure",
                lightweightAX: lightweightAX
            )
        }
    }

    /// While DB thoughts are enabled and the new row has not arrived, AX still
    /// shows the previous turn. Those leftover lines must not enter this turn.
    private static func pendingThoughtText(_ thoughtText: String, dbThoughtsEnabled: Bool) -> String {
        dbThoughtsEnabled ? "" : thoughtText
    }

    private static func resolvedThoughtText(
        snapshot: DBReplySnapshot?,
        axThoughtText: String,
        dbThoughtsEnabled: Bool
    ) -> String {
        if dbThoughtsEnabled, let snapshot, !snapshot.thoughtText.isEmpty {
            return snapshot.thoughtText
        }
        return axThoughtText
    }

    private static func dbObservation(
        snapshot: DBReplySnapshot,
        axThoughtText: String,
        dbThoughtsEnabled: Bool,
        stopVisible: Bool,
        approval: ApprovalRequest?,
        axWaitingForInput: Bool,
        blocksFinish: Bool,
        error: String?,
        diagnostic: String,
        lightweightAX: Bool = false
    ) -> TurnObservation {
        TurnObservation(
            thoughtText: resolvedThoughtText(
                snapshot: snapshot,
                axThoughtText: axThoughtText,
                dbThoughtsEnabled: dbThoughtsEnabled
            ),
            markdown: snapshot.markdown,
            hasCopyResponse: false,
            stopVisible: stopVisible,
            byteSize: snapshot.byteSize,
            approval: approval,
            waitingForInput: axWaitingForInput || snapshot.waitingForUser,
            blocksFinish: blocksFinish,
            error: error,
            replyFromDB: true,
            dbDiagnostic: diagnostic,
            dbCompletion: snapshot.completionSignal,
            lightweightAX: lightweightAX,
            thoughts: resolvedThoughtText(
                snapshot: snapshot,
                axThoughtText: axThoughtText,
                dbThoughtsEnabled: dbThoughtsEnabled
            )
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty },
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
            thoughtField21Count: snapshot.thoughtField21Count
        )
    }

    private static func pendingObservation(
        thoughtText: String,
        stopVisible: Bool,
        approval: ApprovalRequest?,
        waitingForInput: Bool,
        byteSize: Int,
        blocksFinish: Bool,
        diagnostic: String,
        lightweightAX: Bool = false
    ) -> TurnObservation {
        TurnObservation(
            thoughtText: thoughtText,
            markdown: "",
            hasCopyResponse: false,
            stopVisible: stopVisible,
            byteSize: byteSize,
            approval: approval,
            waitingForInput: waitingForInput,
            blocksFinish: blocksFinish,
            error: nil,
            replyFromDB: true,
            dbDiagnostic: diagnostic,
            dbCompletion: .unknown,
            lightweightAX: lightweightAX
        )
    }

    private static func heldOrPending(
        snapshot: DBReplySnapshot?,
        axThoughtText: String,
        dbThoughtsEnabled: Bool,
        stopVisible: Bool,
        approval: ApprovalRequest?,
        axWaitingForInput: Bool,
        fallbackByteSize: Int,
        error: String?,
        diagnostic: String,
        lightweightAX: Bool = false
    ) -> TurnObservation {
        if let snapshot {
            return dbObservation(
                snapshot: snapshot,
                axThoughtText: axThoughtText,
                dbThoughtsEnabled: dbThoughtsEnabled,
                stopVisible: stopVisible,
                approval: approval,
                axWaitingForInput: axWaitingForInput,
                blocksFinish: true,
                error: error,
                diagnostic: diagnostic,
                lightweightAX: lightweightAX
            )
        }
        var pending = pendingObservation(
            thoughtText: pendingThoughtText(axThoughtText, dbThoughtsEnabled: dbThoughtsEnabled),
            stopVisible: stopVisible,
            approval: approval,
            waitingForInput: axWaitingForInput,
            byteSize: fallbackByteSize,
            blocksFinish: true,
            diagnostic: diagnostic,
            lightweightAX: lightweightAX
        )
        pending.error = error
        return pending
    }
}
