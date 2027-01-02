import Darwin
import Foundation

struct GCChatsOptions: Equatable {
    var apply = false
    var all = false
    var olderThan: TimeInterval
    var explicitAge = false
    var json = false
    var help = false
    var drainPending = false
}

struct GCChatsParseError: Error, CustomStringConvertible, Equatable {
    var description: String
    init(_ description: String) {
        self.description = description
    }
}

struct GCChatsSummary: Equatable {
    var apply: Bool
    var scope: String
    var olderThanSeconds: Int
    var totalSessions: Int = 0
    var emptyShellCount: Int = 0
    var staleRegistryCount: Int = 0
    var liveChatCount: Int = 0
    var deletedShellCount: Int = 0
    var deletedStaleRegistryCount: Int = 0
    var deletedChatCount: Int = 0
    var failedCount: Int = 0
    var databaseReadFailed = false
    var skippedRecentCount: Int = 0
    var skippedUntaggedCount: Int = 0
    var skippedNonDelegatedCount: Int = 0
    var registryStatus: SessionRegistryLoadStatus? = nil

    func jsonObject() -> [String: Any] {
        var object: [String: Any] = [
            "ok": failedCount == 0,
            "mode": apply ? "apply" : "dry-run",
            "scope": scope,
            "olderThanSeconds": olderThanSeconds,
            "totalSessions": totalSessions,
            "emptyShellCount": emptyShellCount,
            "staleRegistryCount": staleRegistryCount,
            "liveChatCount": liveChatCount,
            "deletedShellCount": deletedShellCount,
            "deletedStaleRegistryCount": deletedStaleRegistryCount,
            "deletedChatCount": deletedChatCount,
            "failedCount": failedCount,
            "skippedRecentCount": skippedRecentCount,
            "skippedUntaggedCount": skippedUntaggedCount,
            "skippedNonDelegatedCount": skippedNonDelegatedCount,
        ]
        if let registryStatus {
            object["registry"] = registryStatus.jsonObject()
        }
        return object
    }

    func text(locale: AppLocale = L10n.current) -> String {
        L10n.gcChatsSummaryText(
            productName: Product.name,
            apply: apply,
            scope: scope,
            olderThanSeconds: olderThanSeconds,
            totalSessions: totalSessions,
            emptyShellCount: emptyShellCount,
            staleRegistryCount: staleRegistryCount,
            liveChatCount: liveChatCount,
            deletedShellCount: deletedShellCount,
            deletedStaleRegistryCount: deletedStaleRegistryCount,
            deletedChatCount: deletedChatCount,
            failedCount: failedCount,
            skippedRecentCount: skippedRecentCount,
            skippedUntaggedCount: skippedUntaggedCount,
            skippedNonDelegatedCount: skippedNonDelegatedCount,
            registryStatusLabel: registryStatus?.label,
            locale: locale
        )
    }
}

enum GCChatsCommand {
    static let gcLockFileName = "gc.lock"
    static let defaultDrainCoalesceDelay: TimeInterval = 0.15

    struct PendingDeleteKey: Hashable {
        let sessionId: String
        let pendingDeleteAt: Double
    }

    private enum SiblingLeaseResult {
        case acquired([SessionTurnLease])
        case busy
        case failed
    }

    typealias Lookup = (String) throws -> ChatBinding
    typealias Delete = (String, Bool, DeleteGate) -> DeleteConversationOutcome

    private enum Skip { case recent, untagged, protected, sidecarUnreadable }
    private static func skip(
        _ row: SessionRecord,
        _ options: GCChatsOptions,
        _ now: Double,
        sidecar: [String: UnsettledTurnMarker]?,
        aliases: Set<String> = []
    ) -> Skip? {
        guard let sidecar else { return .sidecarUnreadable }
        if row.hasUnsettledTurn { return .protected }
        if sidecar[row.sessionId] != nil { return .protected }
        let rowAliases = aliases.isEmpty ? ChatIDNormalizer.seedCandidateIDs(row.chatUUID) : aliases
        for marker in sidecar.values where !marker.chatUUID.isEmpty {
            if ChatIDNormalizer.matchesAny(marker.chatUUID, candidateIDs: rowAliases) {
                return .protected
            }
        }
        if options.drainPending {
            return row.pendingDeleteAt == nil || (row.conflictingIdentity && row.pendingDeleteAll != true) ? .protected : nil
        }
        let shell = RuntimeConfig.cleaned(row.chatUUID) == nil
        if options.explicitAge || shell || row.closedAt == nil {
            let latest = options.explicitAge ? max(row.updatedAt, row.closedAt ?? row.updatedAt) : row.updatedAt
            if now - latest < options.olderThan { return .recent }
        }
        if !shell && !options.all && !row.isDelegated {
            return row.clientKind == nil ? .untagged : .protected
        }
        return nil
    }

    private static func acquireSiblingLeases(
        directory: URL,
        sessionIDs: [String]
    ) -> SiblingLeaseResult {
        var heldLeases: [SessionTurnLease] = []
        for idToLock in sessionIDs {
            switch SessionTurnLease.tryAcquire(directory: directory, sessionId: idToLock) {
            case .acquired(let lease):
                heldLeases.append(lease)
            case .busy:
                for lease in heldLeases.reversed() {
                    lease.release()
                }
                return .busy
            case .failed:
                for lease in heldLeases.reversed() {
                    lease.release()
                }
                return .failed
            }
        }
        return .acquired(heldLeases)
    }

    static func helpText(locale: AppLocale = L10n.current) -> String {
        L10n.gcChatsHelpText(productName: Product.name, locale: locale)
    }

    static var helpText: String {
        helpText(locale: L10n.current)
    }

    static func run(_ arguments: [String]) -> Int32 {
        let locale = L10n.current
        if arguments.contains("--help") || arguments.contains("-h") {
            FileHandle.standardOutput.write(Data((helpText(locale: locale) + "\n").utf8))
            return 0
        }
        let environment = ProcessInfo.processInfo.environment
        switch parseArguments(arguments, environment: environment, locale: locale) {
        case .failure(let error):
            StderrLog.write(error.description, prefixed: false)
            return 2
        case .success(let options):
            if options.help {
                FileHandle.standardOutput.write(Data((helpText(locale: locale) + "\n").utf8))
                return 0
            }
            if options.drainPending {
                guard arguments == ["--drain-pending"] else { return 2 }
                let sessions = SessionStore()
                let chatStore = PersistentChatStore()
                let driver = LiveGeminiAXDriver(chatStore: chatStore, sessions: sessions)
                let timeout = RuntimeConfig.deleteOnCloseTimeout()
                let delete: Delete = { id, deferred, gate in
                    driver.deleteConversationDetailed(
                        chatUUID: id,
                        timeout: timeout,
                        deferRestore: deferred,
                        gate: gate
                    )
                }
                return drainPending(
                    sessions: sessions,
                    lookup: chatStore.binding,
                    deleteChatDetailed: delete,
                    finishBatch: driver.finishDeleteBatch,
                    hasPendingHighPriority: { driver.axProcessLock.hasPendingHighPriorityTicket() },
                    coalesceDelay: defaultDrainCoalesceDelay,
                    lockTimeout: timeout
                )
            }
            let sessions = SessionStore()
            let chatStore = PersistentChatStore()
            let driver = LiveGeminiAXDriver(chatStore: chatStore, sessions: sessions)
            let timeout = RuntimeConfig.deleteOnCloseTimeout()
            let delete: Delete = { id, deferred, gate in
                driver.deleteConversationDetailed(
                    chatUUID: id,
                    timeout: timeout,
                    deferRestore: deferred,
                    gate: gate
                )
            }
            return runManualApplyWithLock(
                arguments: arguments,
                sessions: sessions,
                lockTimeout: timeout,
                lookup: chatStore.binding,
                deleteChatDetailed: delete,
                finishBatch: driver.finishDeleteBatch,
                hasPendingHighPriority: { driver.axProcessLock.hasPendingHighPriorityTicket() },
                writeStdout: { FileHandle.standardOutput.write($0) }
            )
        }
    }

    static func runManualApplyWithLock(
        arguments: [String], sessions: SessionStore,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        now: TimeInterval = Date().timeIntervalSince1970,
        lockTimeout: TimeInterval, lookup: Lookup, deleteChatDetailed: Delete,
        finishBatch: () -> Void = {}, hasPendingHighPriority: () -> Bool = { false },
        locale: AppLocale = L10n.current, writeStdout: (Data) -> Void
    ) -> Int32 {
        let options: GCChatsOptions
        switch parseArguments(arguments, environment: environment, locale: locale) {
        case .failure(let error):
            StderrLog.write(error.description, prefixed: false)
            return 2
        case .success(let parsed): options = parsed
        }
        if options.help {
            writeStdout(Data((helpText(locale: locale) + "\n").utf8))
            return 0
        }
        let fd = options.apply ? tryAcquireGCLock(directory: sessions.directory, timeout: lockTimeout) : nil
        var summary = initialSummary(options)
        var attempted = Set<PendingDeleteKey>()
        if !options.apply || fd != nil {
            do {
                let rows = try sessions.allFreshStrict()
                attempted = Set(rows.compactMap(pendingKey))
                summary = sweep(rows, options: options, sessions: sessions, now: now, lookup: lookup,
                                delete: deleteChatDetailed, attempted: &attempted)
                summary.registryStatus = sessions.registryLoadStatus()
            } catch {
                summary.failedCount += 1
                summary.registryStatus = sessions.registryLoadStatus()
                let detail = summary.registryStatus?.label ?? "unreadable"
                StderrLog.write("gc-chats: registry unavailable (\(detail))")
            }
        } else {
            summary.failedCount += 1
            sessions.refreshRegistryFromDisk()
            summary.registryStatus = sessions.registryLoadStatus()
            StderrLog.write("gc-chats: registry or cleanup lock unavailable")
        }
        if let fd {
            releaseGCLock(fd)
            do {
                let after = try sessions.allFreshStrict()
                if summary.totalSessions > 0 || summary.failedCount == 0,
                   after.compactMap(pendingKey).contains(where: { !attempted.contains($0) }),
                   drainPending(sessions: sessions, lookup: lookup, deleteChatDetailed: deleteChatDetailed,
                       finishBatch: finishBatch, hasPendingHighPriority: hasPendingHighPriority, skipping: attempted) != 0 {
                    summary.failedCount += 1
                }
            } catch { summary.failedCount += 1 }
        }
        return report(summary, options: options, locale: locale, writeStdout: writeStdout)
    }

    static func parseArguments(
        _ arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        locale: AppLocale = L10n.current
    ) -> Result<GCChatsOptions, GCChatsParseError> {
        var options = GCChatsOptions(olderThan: RuntimeConfig.gcMinAge(environment: environment))
        var sawDelegatedOnly = false
        var sawAll = false
        var index = 0
        while index < arguments.count {
            let arg = arguments[index]
            switch arg {
            case "--help", "-h":
                options.help = true
                return .success(options)
            case "--apply":
                options.apply = true
            case "--delegated-only":
                sawDelegatedOnly = true
                options.all = false
            case "--all":
                sawAll = true
                options.all = true
            case "--json":
                options.json = true
            case "--drain-pending":
                options.drainPending = true
            case "--older-than":
                guard index + 1 < arguments.count,
                      let seconds = Double(arguments[index + 1]),
                      seconds.isFinite, Int(exactly: seconds.rounded()) != nil,
                      seconds >= 0
                else {
                    return .failure(GCChatsParseError(L10n.gcChatsErrorOlderThan(locale: locale)))
                }
                options.explicitAge = true
                options.olderThan = seconds
                index += 1
            default:
                if arg.hasPrefix("--older-than=") {
                    let raw = String(arg.dropFirst("--older-than=".count))
                    guard let seconds = Double(raw), seconds.isFinite, Int(exactly: seconds.rounded()) != nil, seconds >= 0 else {
                        return .failure(GCChatsParseError(L10n.gcChatsErrorOlderThan(locale: locale)))
                    }
                    options.explicitAge = true
                    options.olderThan = seconds
                } else {
                    return .failure(GCChatsParseError(L10n.gcChatsErrorUnknownArg(arg, locale: locale)))
                }
            }
            index += 1
        }
        if sawDelegatedOnly && sawAll {
            return .failure(GCChatsParseError(L10n.gcChatsErrorScopeConflict(locale: locale)))
        }
        return .success(options)
    }

    static func inspectReclaimable(
        sessions: SessionStore,
        now: TimeInterval = Date().timeIntervalSince1970,
        minAge: TimeInterval = RuntimeConfig.gcMinAge(),
        lookup: Lookup? = nil,
        chatExists: ((String) throws -> Bool)? = nil
    ) -> SessionCleanupReport {
        let options = GCChatsOptions(olderThan: minAge)
        var attempted = Set<PendingDeleteKey>()
        let rows = try? sessions.allFreshStrict()
        let summary = sweep(rows ?? [], options: options, sessions: sessions, now: now,
            lookup: { id in
                if let lookup { return try lookup(id) }
                guard let chatExists else { throw BindingError.unavailable }
                return .synthetic(id, exists: try chatExists(id))
            }, delete: { _, _, _ in .skipped }, attempted: &attempted)
        return SessionCleanupReport(totalSessions: summary.totalSessions,
            reclaimableEmptyShells: summary.emptyShellCount, staleRegistryCount: summary.staleRegistryCount,
            reclaimableDelegatedChats: summary.liveChatCount, unverifiedDelegatedChats: summary.failedCount,
            dbReadable: rows != nil && (lookup != nil || chatExists != nil) && !summary.databaseReadFailed,
            minAgeSeconds: summary.olderThanSeconds, registryReadable: rows != nil)
    }

    static func execute(options: GCChatsOptions, sessions: SessionStore, now: TimeInterval,
                        chatExists: (String) throws -> Bool, deleteChat: (String) -> Bool) -> GCChatsSummary {
        var attempted = Set<PendingDeleteKey>()
        return execute(options: options, sessions: sessions, now: now,
            lookup: { .synthetic($0, exists: try chatExists($0)) },
            deleteChatDetailed: { id, _, gate in
                guard gate.check() else { return .skipped }
                return deleteChat(id) ? .deleted : .transientFailure(reason: "delete_failed")
            }, attemptedPendingKeys: &attempted)
    }

    static func execute(options: GCChatsOptions, sessions: SessionStore, now: TimeInterval,
                        lookup: Lookup, deleteChatDetailed: Delete,
                        attemptedPendingKeys: inout Set<PendingDeleteKey>) -> GCChatsSummary {
        guard let rows = try? sessions.allFreshStrict() else {
            var summary = initialSummary(options)
            summary.failedCount = 1
            summary.registryStatus = sessions.registryLoadStatus()
            return summary
        }
        return sweep(rows, options: options, sessions: sessions, now: now, lookup: lookup,
                     delete: deleteChatDetailed, attempted: &attemptedPendingKeys)
    }

    static func run(_ arguments: [String], sessions: SessionStore,
                    environment: [String: String] = ProcessInfo.processInfo.environment,
                    now: TimeInterval = Date().timeIntervalSince1970,
                    chatExists: (String) throws -> Bool, deleteChat: (String) -> Bool,
                    locale: AppLocale = L10n.current, writeStdout: (Data) -> Void) -> Int32 {
        runManualApplyWithLock(arguments: arguments, sessions: sessions, environment: environment,
            now: now, lockTimeout: 0, lookup: { .synthetic($0, exists: try chatExists($0)) },
            deleteChatDetailed: { id, _, gate in
                guard gate.check() else { return .skipped }
                return deleteChat(id) ? .deleted : .transientFailure(reason: "delete_failed")
            }, locale: locale, writeStdout: writeStdout)
    }

    private static func report(_ summary: GCChatsSummary, options: GCChatsOptions,
                               locale: AppLocale, writeStdout: (Data) -> Void) -> Int32 {
        if options.json {
            guard let data = try? JSONSerialization.data(
                withJSONObject: summary.jsonObject(),
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            ) else {
                StderrLog.write("gc-chats failed to encode summary")
                return 1
            }
            writeStdout(data)
            writeStdout(Data("\n".utf8))
        } else {
            writeStdout(Data((summary.text(locale: locale) + "\n").utf8))
        }

        return summary.failedCount == 0 ? 0 : 1
    }

    static func tryAcquireGCLock(directory: URL, timeout: TimeInterval = 0) -> Int32? {
        guard let dirFD = BridgeLogStore.openSecureDirectoryFD(directory.path, enforceLeafMode0700: false) else {
            StderrLog.write("gc-chats: open state directory failed errno=\(errno)")
            return nil
        }
        var dirSt = stat()
        guard fstat(dirFD, &dirSt) == 0,
              (dirSt.st_mode & S_IFMT) == S_IFDIR,
              dirSt.st_uid == geteuid() else {
            close(dirFD)
            StderrLog.write("gc-chats: invalid state directory errno=\(errno)")
            return nil
        }
        let openResult = SecureFileSupport.openSingleLinkRegularFile(
            dirFD: dirFD,
            name: gcLockFileName,
            flags: O_CREAT | O_RDWR,
            enforceMode0600: true
        )
        guard openResult.fd >= 0 else {
            close(dirFD)
            StderrLog.write("gc-chats: open gc.lock failed errno=\(openResult.errno)")
            return nil
        }
        let fd = openResult.fd
        let deadline = CFAbsoluteTimeGetCurrent() + max(0, timeout)
        while true {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                guard SessionTurnLease.matchingIdentity(fd: fd, dirfd: dirFD, name: gcLockFileName) != nil else {
                    _ = flock(fd, LOCK_UN)
                    close(fd)
                    close(dirFD)
                    StderrLog.write("gc-chats: gc.lock inode identity mismatch")
                    return nil
                }
                close(dirFD)
                return fd
            }
            let err = errno
            if err == EINTR { continue }
            if (err == EWOULDBLOCK || err == EAGAIN), CFAbsoluteTimeGetCurrent() < deadline {
                usleep(25_000)
                continue
            }
            if err != EWOULDBLOCK && err != EAGAIN {
                StderrLog.write("gc-chats: flock gc.lock failed errno=\(err)")
            }
            close(fd)
            close(dirFD)
            return nil
        }
    }

    static func releaseGCLock(_ fd: Int32) {
        _ = flock(fd, LOCK_UN)
        close(fd)
    }

    /// Single-instance background sweeper for records explicitly marked `pendingDeleteAt != nil`
    /// by `session/close`. Uses an unlock-then-recheck loop on `gc.lock` so concurrent closes that
    /// race the sweeper's exit are never missed.
    private static func pendingKey(_ row: SessionRecord) -> PendingDeleteKey? {
        row.pendingDeleteAt.map { PendingDeleteKey(sessionId: row.sessionId, pendingDeleteAt: $0) }
    }

    private static func initialSummary(_ options: GCChatsOptions) -> GCChatsSummary {
        GCChatsSummary(apply: options.apply, scope: options.all ? "all" : "delegated-only",
                       olderThanSeconds: max(0, Int(exactly: options.olderThan.rounded()) ?? Int.max))
    }

    private static func sweep(
        _ rows: [SessionRecord], options: GCChatsOptions, sessions: SessionStore, now: TimeInterval,
        lookup: Lookup, delete: Delete, attempted: inout Set<PendingDeleteKey>,
        finishBatch: () -> Void = {}, highPriority: () -> Bool = { false }
    ) -> GCChatsSummary {
        var summary = initialSummary(options)
        summary.totalSessions = rows.count
        let background = options.drainPending
        let candidates = background ? rows.filter { $0.pendingDeleteAt != nil }
            .sorted { ($0.pendingDeleteAt ?? 0) < ($1.pendingDeleteAt ?? 0) } : rows
        var processed = Set<String>()
        var busyRetries = 3
        var deferred = false
        defer { if deferred { finishBatch() } }

        for (index, row) in candidates.enumerated() {
            if deferred && highPriority() { finishBatch(); deferred = false }
            let recoveryStore = PendingTurnIsolationStore(directory: sessions.directory)
            let sidecarMap = TurnIsolationCoordinator.fallbackMap(from: recoveryStore.loadResult())
            if let reason = skip(row, options, now, sidecar: sidecarMap) {
                switch reason {
                case .recent: summary.skippedRecentCount += 1
                case .untagged: summary.skippedUntaggedCount += 1
                case .protected, .sidecarUnreadable: summary.skippedNonDelegatedCount += 1
                }
                if let key = pendingKey(row) { attempted.insert(key) }
                continue
            }
            guard !processed.contains(row.sessionId) else { continue }
            if background, let key = pendingKey(row), attempted.contains(key) { continue }
            let id = ChatIDNormalizer.trimmedID(row.chatUUID)
            let target: ChatBinding
            do {
                target = id.isEmpty ? .synthetic("", exists: false) : try lookup(id)
            } catch {
                if case BindingError.ambiguous = error {} else { summary.databaseReadFailed = true }
                summary.failedCount += 1
                if let key = pendingKey(row) { attempted.insert(key) }
                continue
            }
            let aliases = target.aliases.union(row.deleteAttempt?.aliases ?? [])
            let group = SessionRecord.group(rows, id: row.sessionId, aliases: aliases)
            let keys = Set(group.compactMap(pendingKey))
            // A re-close changes its timestamp. It cannot become a new baseline during
            // this sweep or carry another member of a previously excluded group.
            let groupIDs = Set(group.map(\.sessionId))
            let alreadyAttempted = background && attempted.contains { groupIDs.contains($0.sessionId) }
            processed.formUnion(group.map(\.sessionId))
            attempted.formUnion(keys)
            guard let sidecarMap else {
                summary.skippedNonDelegatedCount += 1
                continue
            }
            if TurnIsolationCoordinator.groupHasUnsettledMarker(
                rows: rows, sessionId: row.sessionId, aliases: aliases, fallbackBySession: sidecarMap
            ) {
                summary.skippedNonDelegatedCount += 1
                continue
            }
            guard !alreadyAttempted,
                  group.allSatisfy({ skip($0, options, now, sidecar: sidecarMap, aliases: aliases) == nil }) else { continue }
            if let uuid = target.uuid, !group.allSatisfy({ ChatIDNormalizer.idsMatch($0.chatUUID, uuid) }) {
                summary.failedCount += 1
                continue
            }
            let attempt = group.compactMap(\.deleteAttempt).first
            func confirmedAbsent() -> Bool {
                do {
                    if let store = target.database.store {
                        return try store.confirmedAbsent(aliases, database: target.database)
                    }
                    // In-memory fixtures have only one normalized key.
                    guard target.database.path.isEmpty, aliases == ChatIDNormalizer.seedCandidateIDs(id) else { return false }
                    return try lookup(id) == target && target.uuid == nil
                } catch {
                    summary.databaseReadFailed = true
                    return false
                }
            }
            if let attempt {
                guard !id.isEmpty, target.uuid == nil, attempt.device == target.database.device,
                      attempt.inode == target.database.inode, attempt.aliases == aliases,
                      ChatIDNormalizer.idsMatch(attempt.uuid, id),
                      group.allSatisfy({ $0.deleteAttempt == attempt }), confirmedAbsent() else {
                    StderrLog.write("gc-chats: deletion result unknown; keeping original binding")
                    summary.failedCount += 1
                    continue
                }
            }
            if id.isEmpty { summary.emptyShellCount += 1 }
            else if target.uuid == nil { summary.staleRegistryCount += group.count }
            else { summary.liveChatCount += 1 }
            guard options.apply else { continue }

            let ids = group.map(\.sessionId)
            var result = acquireSiblingLeases(directory: sessions.directory, sessionIDs: ids)
            // Each unsuccessful acquisition releases every partial lease. Retry the
            // same plan only, never a newly read group after resume or re-close.
            while case .busy = result, background, busyRetries > 0 {
                busyRetries -= 1
                usleep(50_000)
                result = acquireSiblingLeases(directory: sessions.directory, sessionIDs: ids)
            }
            guard case .acquired(let leases) = result else {
                if case .failed = result { summary.failedCount += 1 }
                continue
            }
            defer { for lease in leases.reversed() { lease.release() } }

            var expected = group
            var readFailed = false
            func sidecarAllowsDestructive() -> Bool {
                let load = PendingTurnIsolationStore(directory: sessions.directory).loadResult()
                guard let map = TurnIsolationCoordinator.fallbackMap(from: load) else { return false }
                guard let fresh = try? sessions.allFreshStrict() else { readFailed = true; return false }
                return !TurnIsolationCoordinator.groupHasUnsettledMarker(
                    rows: fresh, sessionId: row.sessionId, aliases: aliases, fallbackBySession: map
                )
            }
            func unchanged() -> Bool {
                guard let fresh = try? sessions.allFreshStrict() else { readFailed = true; return false }
                guard SessionRecord.group(fresh, id: row.sessionId, aliases: aliases) == expected else { return false }
                return sidecarAllowsDestructive()
            }
            guard unchanged() else {
                if readFailed { summary.failedCount += 1 }
                continue
            }
            guard let uuid = target.uuid else {
                guard id.isEmpty || confirmedAbsent() else {
                    summary.failedCount += 1
                    continue
                }
                guard sidecarAllowsDestructive() else {
                    if readFailed { summary.failedCount += 1 }
                    continue
                }
                guard sessions.replaceGroup(group, aliases: aliases, with: []) else {
                    summary.failedCount += 1
                    continue
                }
                if id.isEmpty { summary.deletedShellCount += 1 }
                else { summary.deletedStaleRegistryCount += group.count }
                continue
            }
            guard (try? lookup(id)) == target else { summary.failedCount += 1; continue }
            let gate = DeleteGate(target: target, check: unchanged, begin: {
                guard expected == group else { return false }
                let stamp = DeleteAttempt(startedAt: Date().timeIntervalSince1970, uuid: uuid, aliases: aliases,
                                          device: target.database.device, inode: target.database.inode)
                var marked = group
                for i in marked.indices { marked[i].deleteAttempt = stamp }
                guard sessions.replaceGroup(group, aliases: aliases, with: marked) else {
                    readFailed = true
                    return false
                }
                expected = marked
                return true
            }, rollback: {
                guard expected != group, sessions.replaceGroup(expected, aliases: aliases, with: group) else {
                    readFailed = true
                    return false
                }
                expected = group
                return true
            })
            let batch = background && index + 1 < candidates.count && !highPriority()
            let outcome = delete(uuid, batch, gate)
            deferred = deferred || batch
            if outcome.isSuccess {
                guard target.database.path.isEmpty || (expected != group && confirmedAbsent()) else {
                    summary.failedCount += 1
                    continue
                }
                guard sidecarAllowsDestructive() else {
                    summary.failedCount += 1
                    continue
                }
                guard sessions.replaceGroup(expected, aliases: aliases, with: []) else {
                    summary.failedCount += 1
                    continue
                }
                summary.deletedChatCount += 1
            } else if outcome != .skipped || readFailed || expected != group {
                summary.failedCount += 1
                if background, outcome == .permanentFailure(reason: "sidebar_row_not_found"), expected == group {
                    var cleared = group
                    for i in cleared.indices { cleared[i].pendingDeleteAt = nil }
                    if !sessions.replaceGroup(group, aliases: aliases, with: cleared) {
                        StderrLog.write("gc-chats: failed to clear pending deletion")
                    }
                }
            }
        }
        return summary
    }

    @discardableResult
    static func drainPending(
        sessions: SessionStore, lookup: Lookup, deleteChatDetailed: Delete,
        finishBatch: () -> Void = {}, hasPendingHighPriority: () -> Bool = { false },
        coalesceDelay: TimeInterval = 0, skipping initial: Set<PendingDeleteKey> = [],
        lockTimeout: TimeInterval = 0
    ) -> Int32 {
        guard var fd = tryAcquireGCLock(directory: sessions.directory, timeout: lockTimeout) else {
            return lockTimeout > 0 || (try? sessions.allFreshStrict()) == nil ? 1 : 0
        }
        if coalesceDelay > 0 { Thread.sleep(forTimeInterval: coalesceDelay) }
        var attempted = initial
        var code: Int32 = 0
        let options = GCChatsOptions(apply: true, olderThan: 0, drainPending: true)
        while true {
            guard let rows = try? sessions.allFreshStrict() else { releaseGCLock(fd); return 1 }
            let summary = sweep(rows, options: options, sessions: sessions, now: 0, lookup: lookup,
                                delete: deleteChatDetailed, attempted: &attempted,
                                finishBatch: finishBatch, highPriority: hasPendingHighPriority)
            if summary.failedCount > 0 { code = 1 }
            releaseGCLock(fd)
            guard let after = try? sessions.allFreshStrict() else { return 1 }
            let remaining = Set(after.compactMap(pendingKey)).subtracting(attempted)
            guard !remaining.isEmpty else { return code }
            guard let next = tryAcquireGCLock(directory: sessions.directory) else { return code }
            fd = next
        }
    }
}
