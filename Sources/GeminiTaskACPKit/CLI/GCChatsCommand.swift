import Darwin
import Foundation

struct GCChatsOptions: Equatable {
    var apply = false
    var all = false
    var olderThan: TimeInterval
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

enum GCCandidateKind: String, Equatable {
    case emptyShell = "empty-shell"
    case staleRegistry = "stale-registry"
    case liveChat = "live-chat"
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
    var skippedRecentCount: Int = 0
    var skippedUntaggedCount: Int = 0
    var skippedNonDelegatedCount: Int = 0

    func jsonObject() -> [String: Any] {
        [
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

    private static func isRecordEligibleForGC(
        _ record: SessionRecord,
        options: GCChatsOptions,
        now: TimeInterval
    ) -> Bool {
        let chatUUID = record.chatUUID.trimmingCharacters(in: .whitespacesAndNewlines)
        if chatUUID.isEmpty {
            return now - record.updatedAt >= options.olderThan
        }
        if record.closedAt == nil && now - record.updatedAt < options.olderThan {
            return false
        }
        if !options.all {
            return record.isDelegated
        }
        return true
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
        if arguments.contains("--drain-pending") {
            guard arguments == ["--drain-pending"] else {
                StderrLog.write("gc-chats: --drain-pending cannot be combined with other arguments")
                return 2
            }
            let environment = ProcessInfo.processInfo.environment
            let sessions = SessionStore()
            let chatStore = PersistentChatStore()
            let driver = LiveGeminiAXDriver(sessions: sessions)
            let timeout = RuntimeConfig.deleteOnCloseTimeout(environment: environment)
            return drainPending(
                sessions: sessions,
                chatExists: { chatUUID in
                    guard let exists = try chatStore.withReader({ reader in
                        try reader.chatExists(chatUUID: chatUUID)
                    }) else {
                        throw DriverError(message: "cannot open ChatInfo2.store read-only")
                    }
                    return exists
                },
                deleteChatDetailed: { chatUUID, deferRestore, shouldProceed in
                    driver.deleteConversationDetailed(
                        chatUUID: chatUUID,
                        timeout: timeout,
                        deferRestore: deferRestore,
                        shouldProceed: shouldProceed
                    )
                },
                finishBatch: { driver.finishDeleteBatch() },
                hasPendingHighPriority: { driver.axProcessLock.hasPendingHighPriorityTicket() },
                coalesceDelay: defaultDrainCoalesceDelay,
                lockTimeout: timeout
            )
        }
        let environment = ProcessInfo.processInfo.environment
        let sessions = SessionStore()
        let chatStore = PersistentChatStore()
        let driver = LiveGeminiAXDriver(sessions: sessions)
        let timeout = RuntimeConfig.deleteOnCloseTimeout(environment: environment)
        let chatExists: (String) throws -> Bool = { chatUUID in
            guard let exists = try chatStore.withReader({ reader in
                try reader.chatExists(chatUUID: chatUUID)
            }) else {
                throw DriverError(message: "cannot open ChatInfo2.store read-only")
            }
            return exists
        }
        let deleteChatDetailed: (_ chatUUID: String, _ deferRestore: Bool, _ shouldProceed: @escaping () -> Bool) -> DeleteConversationOutcome = { chatUUID, deferRestore, shouldProceed in
            let outcome = driver.deleteConversationDetailed(
                chatUUID: chatUUID,
                timeout: timeout,
                deferRestore: deferRestore,
                shouldProceed: shouldProceed
            )
            if outcome.isSuccess {
                driver.releaseSession(chatUUID: chatUUID)
            }
            return outcome
        }
        if arguments.contains("--apply") {
            return runManualApplyWithLock(
                arguments: arguments,
                sessions: sessions,
                environment: environment,
                now: Date().timeIntervalSince1970,
                lockTimeout: timeout,
                chatExists: chatExists,
                deleteChatDetailed: deleteChatDetailed,
                finishBatch: { driver.finishDeleteBatch() },
                hasPendingHighPriority: { driver.axProcessLock.hasPendingHighPriorityTicket() },
                locale: locale,
                writeStdout: { FileHandle.standardOutput.write($0) }
            )
        }
        var ignored: Set<PendingDeleteKey> = []
        return run(
            arguments,
            sessions: sessions,
            environment: environment,
            now: Date().timeIntervalSince1970,
            chatExists: chatExists,
            deleteChatDetailed: deleteChatDetailed,
            attemptedPendingKeys: &ignored,
            locale: locale,
            writeStdout: { FileHandle.standardOutput.write($0) }
        )
    }

    @discardableResult
    static func runManualApplyWithLock(
        arguments: [String],
        sessions: SessionStore,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        now: TimeInterval = Date().timeIntervalSince1970,
        lockTimeout: TimeInterval,
        chatExists: (String) throws -> Bool,
        deleteChatDetailed: (_ chatUUID: String, _ deferRestore: Bool, _ shouldProceed: @escaping () -> Bool) -> DeleteConversationOutcome,
        finishBatch: () -> Void = {},
        hasPendingHighPriority: () -> Bool = { false },
        locale: AppLocale = L10n.current,
        writeStdout: (Data) -> Void
    ) -> Int32 {
        if case .failure(let error) = parseArguments(arguments, environment: environment, locale: locale) {
            StderrLog.write(error.description, prefixed: false)
            return 2
        }
        guard let fd = tryAcquireGCLock(directory: sessions.directory, timeout: lockTimeout) else {
            StderrLog.write("gc-chats: another cleanup process holds gc.lock; try again shortly")
            return 1
        }
        // Snapshot pre-existing pendingDeleteAt keys before manual GC runs so post-unlock
        // catch-up only compensates for NEW closes queued while gc.lock was held (never
        // sweeping pre-existing out-of-scope records such as a main chat under --delegated-only).
        let initialPendingSnapshot: Set<PendingDeleteKey>? = (try? sessions.allFreshStrict()).map { list in
            Set(list.compactMap { rec in
                rec.pendingDeleteAt.map { PendingDeleteKey(sessionId: rec.sessionId, pendingDeleteAt: $0) }
            })
        }
        var attemptedPending: Set<PendingDeleteKey> = []
        let manualCode = run(
            arguments,
            sessions: sessions,
            environment: environment,
            now: now,
            chatExists: chatExists,
            deleteChatDetailed: deleteChatDetailed,
            attemptedPendingKeys: &attemptedPending,
            locale: locale,
            writeStdout: writeStdout
        )
        releaseGCLock(fd)
        // A detached --drain-pending sweeper may have exited 0 while manual GC held gc.lock.
        // Re-check after unlocking and drain only newly queued pendingDeleteAt records.
        if let initialPendingKeys = initialPendingSnapshot {
            let skipKeys = initialPendingKeys.union(attemptedPending)
            let hasNewlyQueuedPending = (try? sessions.allFreshStrict())?.contains { rec in
                guard let ts = rec.pendingDeleteAt else { return false }
                return !skipKeys.contains(PendingDeleteKey(sessionId: rec.sessionId, pendingDeleteAt: ts))
            } ?? false
            if hasNewlyQueuedPending {
                _ = drainPending(
                    sessions: sessions,
                    chatExists: chatExists,
                    deleteChatDetailed: deleteChatDetailed,
                    finishBatch: finishBatch,
                    hasPendingHighPriority: hasPendingHighPriority,
                    coalesceDelay: 0,
                    skipping: skipKeys
                )
            }
        }
        return manualCode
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
                      seconds.isFinite,
                      seconds >= 0
                else {
                    return .failure(GCChatsParseError(L10n.gcChatsErrorOlderThan(locale: locale)))
                }
                options.olderThan = seconds
                index += 1
            default:
                if arg.hasPrefix("--older-than=") {
                    let raw = String(arg.dropFirst("--older-than=".count))
                    guard let seconds = Double(raw), seconds.isFinite, seconds >= 0 else {
                        return .failure(GCChatsParseError(L10n.gcChatsErrorOlderThan(locale: locale)))
                    }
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
        chatExists: ((String) throws -> Bool)? = nil
    ) -> SessionCleanupReport {
        let records = sessions.all()
        var emptyShells = 0
        var staleRegistry = 0
        var delegatedChats = 0
        var unverifiedDelegated = 0
        var dbReadable = chatExists != nil
        var existenceCache: [String: Bool] = [:]
        for record in records {
            let chatUUID = record.chatUUID.trimmingCharacters(in: .whitespacesAndNewlines)
            if chatUUID.isEmpty {
                guard now - record.updatedAt >= minAge else { continue }
                emptyShells += 1
                continue
            }
            guard record.closedAt != nil || now - record.updatedAt >= minAge else { continue }
            guard record.isDelegated else { continue }
            guard let chatExists, dbReadable else {
                unverifiedDelegated += 1
                continue
            }
            if let exists = existenceCache[chatUUID] {
                if exists { delegatedChats += 1 } else { staleRegistry += 1 }
                continue
            }
            do {
                let exists = try chatExists(chatUUID)
                existenceCache[chatUUID] = exists
                if exists { delegatedChats += 1 } else { staleRegistry += 1 }
            } catch {
                dbReadable = false
                unverifiedDelegated += 1
            }
        }
        return SessionCleanupReport(
            totalSessions: records.count,
            reclaimableEmptyShells: emptyShells,
            staleRegistryCount: staleRegistry,
            reclaimableDelegatedChats: delegatedChats,
            unverifiedDelegatedChats: unverifiedDelegated,
            dbReadable: dbReadable,
            minAgeSeconds: max(0, Int(minAge.rounded()))
        )
    }

    @discardableResult
    static func execute(
        options: GCChatsOptions,
        sessions: SessionStore,
        now: TimeInterval,
        chatExists: (String) throws -> Bool,
        deleteChat: (String) -> Bool
    ) -> GCChatsSummary {
        var ignored: Set<PendingDeleteKey> = []
        return execute(
            options: options,
            sessions: sessions,
            now: now,
            chatExists: chatExists,
            deleteChatDetailed: { chatUUID, _, shouldProceed in
                guard shouldProceed() else { return .skipped }
                return deleteChat(chatUUID) ? .deleted : .transientFailure(reason: "delete_failed")
            },
            attemptedPendingKeys: &ignored
        )
    }

    @discardableResult
    static func execute(
        options: GCChatsOptions,
        sessions: SessionStore,
        now: TimeInterval,
        chatExists: (String) throws -> Bool,
        deleteChatDetailed: (_ chatUUID: String, _ deferRestore: Bool, _ shouldProceed: @escaping () -> Bool) -> DeleteConversationOutcome,
        attemptedPendingKeys: inout Set<PendingDeleteKey>
    ) -> GCChatsSummary {
        let records = sessions.all()
        var summary = GCChatsSummary(
            apply: options.apply,
            scope: options.all ? "all" : "delegated-only",
            olderThanSeconds: max(0, Int(options.olderThan.rounded())),
            totalSessions: records.count
        )

        var existenceCache: [String: Result<Bool, Error>] = [:]
        var seenLiveChats: Set<String> = []
        var failedLiveChats: Set<String> = []
        var removedSessionIDs: Set<String> = []

        func recordAttemptedPending(_ record: SessionRecord) {
            if let ts = record.pendingDeleteAt {
                attemptedPendingKeys.insert(PendingDeleteKey(sessionId: record.sessionId, pendingDeleteAt: ts))
            }
        }

        func lookupExists(_ chatUUID: String) -> Result<Bool, Error> {
            if let cached = existenceCache[chatUUID] {
                return cached
            }
            let result: Result<Bool, Error>
            do {
                result = .success(try chatExists(chatUUID))
            } catch {
                result = .failure(error)
            }
            existenceCache[chatUUID] = result
            return result
        }

        for record in records {
            if removedSessionIDs.contains(record.sessionId) {
                continue
            }
            let chatUUID = record.chatUUID.trimmingCharacters(in: .whitespacesAndNewlines)
            if chatUUID.isEmpty {
                if now - record.updatedAt < options.olderThan {
                    summary.skippedRecentCount += 1
                    continue
                }
                summary.emptyShellCount += 1
                if options.apply {
                    let leaseResult = acquireSiblingLeases(directory: sessions.directory, sessionIDs: [record.sessionId])
                    guard case .acquired(let leases) = leaseResult else {
                        if case .failed = leaseResult {
                            summary.failedCount += 1
                            recordAttemptedPending(record)
                            StderrLog.write(
                                "gc-chats: failed to acquire lease for empty-shell sessionId=\(record.sessionId)"
                            )
                        } else {
                            StderrLog.write(
                                "gc-chats: skipping busy empty-shell sessionId=\(record.sessionId)"
                            )
                        }
                        continue
                    }
                    defer {
                        for lease in leases.reversed() {
                            lease.release()
                        }
                    }
                    guard let allFresh = try? sessions.allFreshStrict() else {
                        summary.failedCount += 1
                        recordAttemptedPending(record)
                        StderrLog.write(
                            "gc-chats: sessions store unreadable before removing empty-shell sessionId=\(record.sessionId)"
                        )
                        continue
                    }
                    guard let fresh = allFresh.first(where: { $0.sessionId == record.sessionId }),
                          fresh.chatUUID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          isRecordEligibleForGC(fresh, options: options, now: now) else {
                        StderrLog.write(
                            "gc-chats: skipping empty-shell that changed before removal sessionId=\(record.sessionId)"
                        )
                        continue
                    }
                    switch sessions.remove(record.sessionId) {
                    case .written, .unchanged, .notFound:
                        summary.deletedShellCount += 1
                        removedSessionIDs.insert(record.sessionId)
                    case .failed:
                        summary.failedCount += 1
                        recordAttemptedPending(fresh)
                        StderrLog.write(
                            "gc-chats: failed to remove empty-shell sessionId=\(record.sessionId)"
                        )
                    }
                }
                continue
            }

            if record.closedAt == nil && now - record.updatedAt < options.olderThan {
                summary.skippedRecentCount += 1
                continue
            }

            if !options.all {
                if record.isDelegated {
                    // Explicitly marked delegated sub-task: eligible.
                } else if record.clientKind == nil && record.threadId == nil {
                    summary.skippedUntaggedCount += 1
                    continue
                } else {
                    summary.skippedNonDelegatedCount += 1
                    continue
                }
            }

            switch lookupExists(chatUUID) {
            case .failure(let error):
                summary.failedCount += 1
                recordAttemptedPending(record)
                StderrLog.write(
                    "gc-chats: failed to read ChatInfo2.store; skipping delete sessionId=\(record.sessionId) chatUUID=\(chatUUID) err=\(error)"
                )
            case .success(false):
                summary.staleRegistryCount += 1
                if options.apply {
                    let leaseResult = acquireSiblingLeases(directory: sessions.directory, sessionIDs: [record.sessionId])
                    guard case .acquired(let leases) = leaseResult else {
                        if case .failed = leaseResult {
                            summary.failedCount += 1
                            recordAttemptedPending(record)
                            StderrLog.write(
                                "gc-chats: failed to acquire lease for stale-registry sessionId=\(record.sessionId)"
                            )
                        } else {
                            StderrLog.write(
                                "gc-chats: skipping busy stale-registry sessionId=\(record.sessionId)"
                            )
                        }
                        continue
                    }
                    defer {
                        for lease in leases.reversed() {
                            lease.release()
                        }
                    }
                    guard let allFresh = try? sessions.allFreshStrict() else {
                        summary.failedCount += 1
                        recordAttemptedPending(record)
                        StderrLog.write(
                            "gc-chats: sessions store unreadable before removing stale-registry sessionId=\(record.sessionId)"
                        )
                        continue
                    }
                    guard let fresh = allFresh.first(where: { $0.sessionId == record.sessionId }),
                          fresh.chatUUID.trimmingCharacters(in: .whitespacesAndNewlines) == chatUUID,
                          isRecordEligibleForGC(fresh, options: options, now: now) else {
                        StderrLog.write(
                            "gc-chats: skipping stale-registry that changed before removal sessionId=\(record.sessionId)"
                        )
                        continue
                    }
                    switch sessions.remove(record.sessionId) {
                    case .written, .unchanged, .notFound:
                        summary.deletedStaleRegistryCount += 1
                        removedSessionIDs.insert(record.sessionId)
                    case .failed:
                        summary.failedCount += 1
                        recordAttemptedPending(fresh)
                        StderrLog.write(
                            "gc-chats: failed to remove stale-registry sessionId=\(record.sessionId)"
                        )
                    }
                }
            case .success(true):
                let firstSeen = seenLiveChats.insert(chatUUID).inserted
                if firstSeen {
                    summary.liveChatCount += 1
                }
                if options.apply {
                    if failedLiveChats.contains(chatUUID) {
                        recordAttemptedPending(record)
                        continue
                    }
                    guard let allFreshBeforeLock = try? sessions.allFreshStrict() else {
                        summary.failedCount += 1
                        recordAttemptedPending(record)
                        StderrLog.write(
                            "gc-chats: sessions store unreadable before delete sessionId=\(record.sessionId) chatUUID=\(chatUUID)"
                        )
                        continue
                    }
                    guard let freshBeforeLock = allFreshBeforeLock.first(where: { $0.sessionId == record.sessionId }),
                          freshBeforeLock.chatUUID.trimmingCharacters(in: .whitespacesAndNewlines) == chatUUID,
                          isRecordEligibleForGC(freshBeforeLock, options: options, now: now) else {
                        StderrLog.write(
                            "gc-chats: skipping session that changed or became active before delete sessionId=\(record.sessionId) chatUUID=\(chatUUID)"
                        )
                        continue
                    }
                    let matchingSiblings = allFreshBeforeLock
                        .filter { ChatIDNormalizer.idsMatch($0.chatUUID, chatUUID) }
                    let siblingIDs = Array(Set(matchingSiblings.map(\.sessionId) + [record.sessionId])).sorted()
                    let leaseResult = acquireSiblingLeases(directory: sessions.directory, sessionIDs: siblingIDs)
                    guard case .acquired(let leases) = leaseResult else {
                        if case .failed = leaseResult {
                            summary.failedCount += 1
                            for sibling in matchingSiblings {
                                recordAttemptedPending(sibling)
                            }
                            StderrLog.write(
                                "gc-chats: failed to acquire lease for live-chat sessionId=\(record.sessionId) chatUUID=\(chatUUID)"
                            )
                        } else {
                            StderrLog.write(
                                "gc-chats: skipping busy live-chat sessionId=\(record.sessionId) chatUUID=\(chatUUID)"
                            )
                        }
                        continue
                    }
                    defer {
                        for lease in leases.reversed() {
                            lease.release()
                        }
                    }

                    let lockedSiblingSet = Set(siblingIDs)
                    var lockedSnapshots: [SessionRecord] = matchingSiblings
                    func isStillEligible() -> Bool {
                        guard let allFresh = try? sessions.allFreshStrict(),
                              let fresh = allFresh.first(where: { $0.sessionId == record.sessionId }) else {
                            return false
                        }
                        let freshChat = fresh.chatUUID.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard freshChat == chatUUID,
                              isRecordEligibleForGC(fresh, options: options, now: now) else {
                            return false
                        }
                        var currentSiblings: [SessionRecord] = []
                        for other in allFresh where ChatIDNormalizer.idsMatch(other.chatUUID, freshChat) {
                            if !lockedSiblingSet.contains(other.sessionId) {
                                return false
                            }
                            if other.sessionId != record.sessionId,
                               !isRecordEligibleForGC(other, options: options, now: now) {
                                return false
                            }
                            currentSiblings.append(other)
                        }
                        lockedSnapshots = currentSiblings
                        return true
                    }

                    guard isStillEligible() else {
                        StderrLog.write(
                            "gc-chats: skipping session that changed or became active under lease sessionId=\(record.sessionId) chatUUID=\(chatUUID)"
                        )
                        continue
                    }

                    let outcome = deleteChatDetailed(chatUUID, false, isStillEligible)
                    switch outcome {
                    case .deleted, .alreadyDeleted:
                        summary.deletedChatCount += 1
                        for siblingID in siblingIDs {
                            switch sessions.remove(siblingID) {
                            case .written, .unchanged, .notFound:
                                removedSessionIDs.insert(siblingID)
                            case .failed:
                                summary.failedCount += 1
                                if let snap = lockedSnapshots.first(where: { $0.sessionId == siblingID }) {
                                    recordAttemptedPending(snap)
                                }
                                StderrLog.write(
                                    "gc-chats: failed to remove deleted-chat sessionId=\(siblingID) chatUUID=\(chatUUID)"
                                )
                            }
                        }
                    case .skipped:
                        StderrLog.write(
                            "gc-chats: skipped delete after re-verification sessionId=\(record.sessionId) chatUUID=\(chatUUID)"
                        )
                    case .permanentFailure(let reason), .transientFailure(let reason):
                        failedLiveChats.insert(chatUUID)
                        summary.failedCount += 1
                        for snap in lockedSnapshots {
                            recordAttemptedPending(snap)
                        }
                        StderrLog.write(
                            "gc-chats: failed to delete conversation (\(reason)); keeping record for retry sessionId=\(record.sessionId) chatUUID=\(chatUUID)"
                        )
                    }
                }
            }
        }

        return summary
    }

    static func run(
        _ arguments: [String],
        sessions: SessionStore,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        now: TimeInterval = Date().timeIntervalSince1970,
        chatExists: (String) throws -> Bool,
        deleteChat: (String) -> Bool,
        locale: AppLocale = L10n.current,
        writeStdout: (Data) -> Void
    ) -> Int32 {
        var ignored: Set<PendingDeleteKey> = []
        return run(
            arguments,
            sessions: sessions,
            environment: environment,
            now: now,
            chatExists: chatExists,
            deleteChatDetailed: { chatUUID, _, shouldProceed in
                guard shouldProceed() else { return .skipped }
                return deleteChat(chatUUID) ? .deleted : .transientFailure(reason: "delete_failed")
            },
            attemptedPendingKeys: &ignored,
            locale: locale,
            writeStdout: writeStdout
        )
    }

    static func run(
        _ arguments: [String],
        sessions: SessionStore,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        now: TimeInterval = Date().timeIntervalSince1970,
        chatExists: (String) throws -> Bool,
        deleteChatDetailed: (_ chatUUID: String, _ deferRestore: Bool, _ shouldProceed: @escaping () -> Bool) -> DeleteConversationOutcome,
        attemptedPendingKeys: inout Set<PendingDeleteKey>,
        locale: AppLocale = L10n.current,
        writeStdout: (Data) -> Void
    ) -> Int32 {
        let options: GCChatsOptions
        switch parseArguments(arguments, environment: environment, locale: locale) {
        case .failure(let error):
            StderrLog.write(error.description, prefixed: false)
            return 2
        case .success(let parsed):
            options = parsed
        }

        if options.help {
            writeStdout(Data((helpText(locale: locale) + "\n").utf8))
            return 0
        }

        let summary = execute(
            options: options,
            sessions: sessions,
            now: now,
            chatExists: chatExists,
            deleteChatDetailed: deleteChatDetailed,
            attemptedPendingKeys: &attemptedPendingKeys
        )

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
    @discardableResult
    static func drainPending(
        sessions: SessionStore,
        chatExists: (String) throws -> Bool,
        deleteChatDetailed: (_ chatUUID: String, _ deferRestore: Bool, _ shouldProceed: @escaping () -> Bool) -> DeleteConversationOutcome,
        finishBatch: () -> Void = {},
        hasPendingHighPriority: () -> Bool = { false },
        coalesceDelay: TimeInterval = 0,
        skipping initialAttemptedKeys: Set<PendingDeleteKey> = [],
        lockTimeout: TimeInterval = 0
    ) -> Int32 {
        guard var lockFD = tryAcquireGCLock(directory: sessions.directory, timeout: lockTimeout) else {
            if lockTimeout > 0 {
                StderrLog.write("gc-chats: drain-pending timed out waiting for gc.lock after \(String(format: "%.1f", lockTimeout))s")
                return 1
            }
            return 0
        }
        if coalesceDelay > 0 {
            Thread.sleep(forTimeInterval: coalesceDelay)
        }

        var attemptedKeys = initialAttemptedKeys
        var deferredActive = false
        var busyRetriesRemaining = 3

        while true {
            guard let freshList = try? sessions.allFreshStrict() else {
                StderrLog.write("gc-chats: drain-pending sessions store unreadable; exiting")
                if deferredActive {
                    finishBatch()
                }
                releaseGCLock(lockFD)
                return 0
            }
            let candidates = freshList
                .filter { rec in
                    guard let ts = rec.pendingDeleteAt else { return false }
                    return !attemptedKeys.contains(PendingDeleteKey(sessionId: rec.sessionId, pendingDeleteAt: ts))
                }
                .sorted { ($0.pendingDeleteAt ?? 0) < ($1.pendingDeleteAt ?? 0) }
            var busyKeysThisPass: Set<PendingDeleteKey> = []

            for (index, candidate) in candidates.enumerated() {
                if deferredActive && hasPendingHighPriority() {
                    finishBatch()
                    deferredActive = false
                }

                let sessionId = candidate.sessionId
                let candidatePendingAt = candidate.pendingDeleteAt ?? 0
                let pendingKey = PendingDeleteKey(sessionId: sessionId, pendingDeleteAt: candidatePendingAt)
                let chatUUID = candidate.chatUUID.trimmingCharacters(in: .whitespacesAndNewlines)

                // Lock every known session referencing the same normalized chatUUID in sorted order
                // so a sibling cannot resume/prompt mid-delete and race deletion of a shared chat.
                let siblingIDs: [String]
                if chatUUID.isEmpty {
                    siblingIDs = [sessionId]
                } else {
                    let matching = freshList
                        .filter { ChatIDNormalizer.idsMatch($0.chatUUID, chatUUID) }
                        .map(\.sessionId)
                    siblingIDs = Array(Set(matching + [sessionId])).sorted()
                }
                let leaseResult = acquireSiblingLeases(directory: sessions.directory, sessionIDs: siblingIDs)
                guard case .acquired(let heldLeases) = leaseResult else {
                    if case .busy = leaseResult {
                        busyKeysThisPass.insert(pendingKey)
                    } else {
                        attemptedKeys.insert(pendingKey)
                    }
                    continue
                }
                defer {
                    for lease in heldLeases.reversed() {
                        lease.release()
                    }
                }

                let lockedSiblingSet = Set(siblingIDs)
                func isStillEligible() -> Bool {
                    guard let allFresh = try? sessions.allFreshStrict(),
                          let fresh = allFresh.first(where: { $0.sessionId == sessionId }),
                          fresh.pendingDeleteAt == candidatePendingAt else {
                        return false
                    }
                    let freshChat = fresh.chatUUID.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard freshChat == chatUUID else { return false }
                    if !freshChat.isEmpty {
                        for other in allFresh where ChatIDNormalizer.idsMatch(other.chatUUID, freshChat) {
                            if !lockedSiblingSet.contains(other.sessionId) {
                                return false
                            }
                            if other.sessionId != sessionId && other.pendingDeleteAt == nil {
                                return false
                            }
                        }
                    }
                    return true
                }

                guard isStillEligible() else {
                    attemptedKeys.insert(pendingKey)
                    continue
                }

                if chatUUID.isEmpty {
                    if case .failed = sessions.remove(sessionId) {
                        attemptedKeys.insert(pendingKey)
                    }
                    continue
                }

                let exists: Bool
                do {
                    exists = try chatExists(chatUUID)
                } catch {
                    StderrLog.write("gc-chats: drain-pending store unreadable; retaining pendingDeleteAt sessionId=\(sessionId)")
                    attemptedKeys.insert(pendingKey)
                    continue
                }

                if !exists {
                    if case .failed = sessions.remove(sessionId) {
                        attemptedKeys.insert(pendingKey)
                    }
                    continue
                }

                let hasMore = index + 1 < candidates.count
                let shouldDefer = hasMore && !hasPendingHighPriority()
                let outcome = deleteChatDetailed(chatUUID, shouldDefer, isStillEligible)
                if shouldDefer {
                    deferredActive = true
                }
                switch outcome {
                case .deleted, .alreadyDeleted:
                    if case .failed = sessions.remove(sessionId) {
                        attemptedKeys.insert(pendingKey)
                    }
                case .skipped:
                    attemptedKeys.insert(pendingKey)
                case .permanentFailure(let reason):
                    StderrLog.write(
                        "gc-chats: drain-pending permanent failure (\(reason)); clearing pendingDeleteAt sessionId=\(sessionId)"
                    )
                    _ = sessions.mutate(sessionId) { $0.pendingDeleteAt = nil }
                    attemptedKeys.insert(pendingKey)
                case .transientFailure(let reason):
                    StderrLog.write(
                        "gc-chats: drain-pending transient failure (\(reason)); retaining pendingDeleteAt sessionId=\(sessionId)"
                    )
                    attemptedKeys.insert(pendingKey)
                }
            }

            if deferredActive {
                finishBatch()
                deferredActive = false
            }

            // Unlock first, then perform a lock-free re-check so a close that landed while
            // gc.lock was held is never lost.
            releaseGCLock(lockFD)
            let pendingAfter = (try? sessions.allFreshStrict())?
                .filter { rec in
                    guard let ts = rec.pendingDeleteAt else { return false }
                    return !attemptedKeys.contains(PendingDeleteKey(sessionId: rec.sessionId, pendingDeleteAt: ts))
                } ?? []
            guard !pendingAfter.isEmpty else {
                return 0
            }
            let remainingKeys = Set(pendingAfter.compactMap { rec -> PendingDeleteKey? in
                guard let ts = rec.pendingDeleteAt else { return nil }
                return PendingDeleteKey(sessionId: rec.sessionId, pendingDeleteAt: ts)
            })
            let hasFreshKey = !remainingKeys.subtracting(busyKeysThisPass).isEmpty
            if !hasFreshKey && !busyKeysThisPass.isEmpty {
                guard busyRetriesRemaining > 0 else {
                    if deferredActive { finishBatch() }
                    return 0
                }
                busyRetriesRemaining -= 1
                usleep(50_000)
            }
            guard let reacquired = tryAcquireGCLock(directory: sessions.directory, timeout: 0) else {
                return 0
            }
            lockFD = reacquired
        }
    }
}
