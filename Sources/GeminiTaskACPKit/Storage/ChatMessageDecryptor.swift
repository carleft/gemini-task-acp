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

    /// Compact metadata-only summary. Never includes reply text.
    var diagnosticSummary: String {
        let varintsSummary: String
        if topLevelVarints.isEmpty {
            varintsSummary = "-"
        } else {
            varintsSummary = topLevelVarints.keys.sorted().map { key in
                "\(key):\(topLevelVarints[key] ?? 0)"
            }.joined(separator: ",")
        }
        return "pk=\(pk) opt=\(opt) idx=\(messageIndex) rows=\(rowCount) act=\(activityBlockCount) v=\(varintsSummary)"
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
        ]
        if let error, !error.isEmpty {
            lines.append("error: \(error)")
        }
        return lines.joined(separator: "\n")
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
            plainBytes: opened.plaintext.count
        )
    }

    private func combine(_ rows: [CachedDecodedRow]) -> DBReplySnapshot {
        let latest = rows[rows.count - 1]
        let markdown = rows
            .map(\.text)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n\n")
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
            plainBytes: latest.plainBytes
        )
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

/// Mid-turn source lock for DB replies. AX remains the thought/approval/stop source.
enum DBTurnCoordinator {
    static let defaultTransientGrace: TimeInterval = 15
    static let defaultNoNewRowFallbackGrace: TimeInterval = 2.0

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
        log: (String) -> Void = { StderrLog.write($0) }
    ) -> TurnObservation {
        if mode == .ax || state.lockedToAX {
            var ax = axFallback
            ax.replyFromDB = false
            ax.dbDiagnostic = nil
            return ax
        }

        let waitingByteSize = baselineByteSize > 0 ? baselineByteSize : metaByteSize

        switch result {
        case .decrypted(let snapshot):
            state.transientSince = nil
            state.noNewRowStoppedSince = nil
            if !snapshot.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                state.emittedFromDB = true
            }
            state.lastDBSnapshot = snapshot
            return TurnObservation(
                thoughtText: thoughtText,
                markdown: snapshot.markdown,
                hasCopyResponse: false,
                stopVisible: stopVisible,
                byteSize: snapshot.byteSize,
                approval: approval,
                waitingForInput: waitingForInput,
                blocksFinish: false,
                error: nil,
                replyFromDB: true,
                dbDiagnostic: snapshot.diagnosticSummary
            )

        case .noNewRow:
            state.transientSince = nil
            if state.emittedFromDB, let held = state.lastDBSnapshot {
                state.noNewRowStoppedSince = nil
                return TurnObservation(
                    thoughtText: thoughtText,
                    markdown: held.markdown,
                    hasCopyResponse: false,
                    stopVisible: stopVisible,
                    byteSize: held.byteSize,
                    approval: approval,
                    waitingForInput: waitingForInput,
                    blocksFinish: true,
                    error: nil,
                    replyFromDB: true,
                    dbDiagnostic: held.diagnosticSummary
                )
            }
            if stopVisible {
                state.noNewRowStoppedSince = nil
                return TurnObservation(
                    thoughtText: thoughtText,
                    markdown: "",
                    hasCopyResponse: false,
                    stopVisible: stopVisible,
                    byteSize: waitingByteSize,
                    approval: approval,
                    waitingForInput: waitingForInput,
                    blocksFinish: true,
                    error: nil,
                    replyFromDB: true,
                    dbDiagnostic: "no-new-row"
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
                    return ax
                }
            } else {
                state.noNewRowStoppedSince = nil
            }
            return TurnObservation(
                thoughtText: thoughtText,
                markdown: "",
                hasCopyResponse: false,
                stopVisible: stopVisible,
                byteSize: waitingByteSize,
                approval: approval,
                waitingForInput: waitingForInput,
                blocksFinish: stopVisible,
                error: nil,
                replyFromDB: true,
                dbDiagnostic: "no-new-row"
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
                    return ax
                }
                return TurnObservation(
                    thoughtText: thoughtText,
                    markdown: state.lastDBSnapshot?.markdown ?? "",
                    hasCopyResponse: false,
                    stopVisible: stopVisible,
                    byteSize: state.lastDBSnapshot?.byteSize ?? waitingByteSize,
                    approval: approval,
                    waitingForInput: waitingForInput,
                    blocksFinish: true,
                    error: "DB 回复暂不可用: \(reason)",
                    replyFromDB: true,
                    dbDiagnostic: "transient-timeout"
                )
            }
            if now - state.lastTransientLogAt >= 2 {
                state.lastTransientLogAt = now
                log("db reply transient error")
            }
            let held = state.lastDBSnapshot
            return TurnObservation(
                thoughtText: thoughtText,
                markdown: held?.markdown ?? "",
                hasCopyResponse: false,
                stopVisible: stopVisible,
                byteSize: held?.byteSize ?? waitingByteSize,
                approval: approval,
                waitingForInput: waitingForInput,
                blocksFinish: true,
                error: nil,
                replyFromDB: true,
                dbDiagnostic: "transient-error"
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
                return ax
            }
            if mode == .auto && state.emittedFromDB {
                return TurnObservation(
                    thoughtText: thoughtText,
                    markdown: state.lastDBSnapshot?.markdown ?? "",
                    hasCopyResponse: false,
                    stopVisible: stopVisible,
                    byteSize: state.lastDBSnapshot?.byteSize ?? metaByteSize,
                    approval: approval,
                    waitingForInput: waitingForInput,
                    blocksFinish: true,
                    error: "DB 解密中断: \(reason)",
                    replyFromDB: true,
                    dbDiagnostic: "hard-failure"
                )
            }
            return TurnObservation(
                thoughtText: thoughtText,
                markdown: state.lastDBSnapshot?.markdown ?? "",
                hasCopyResponse: false,
                stopVisible: stopVisible,
                byteSize: state.lastDBSnapshot?.byteSize ?? metaByteSize,
                approval: approval,
                waitingForInput: waitingForInput,
                blocksFinish: true,
                error: "DB 回复读取失败: \(reason)",
                replyFromDB: true,
                dbDiagnostic: "hard-failure"
            )
        }
    }
}
