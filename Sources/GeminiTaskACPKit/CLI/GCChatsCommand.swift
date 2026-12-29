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
                coalesceDelay: defaultDrainCoalesceDelay
            )
        }
        let environment = ProcessInfo.processInfo.environment
        let sessions = SessionStore()
        let chatStore = PersistentChatStore()
        let driver = LiveGeminiAXDriver(sessions: sessions)
        let timeout = RuntimeConfig.deleteOnCloseTimeout(environment: environment)
        let wantsApply = arguments.contains("--apply")
        let executeManual: () -> Int32 = {
            run(
                arguments,
                sessions: sessions,
                environment: environment,
                now: Date().timeIntervalSince1970,
                chatExists: { chatUUID in
                    guard let exists = try chatStore.withReader({ reader in
                        try reader.chatExists(chatUUID: chatUUID)
                    }) else {
                        throw DriverError(message: "cannot open ChatInfo2.store read-only")
                    }
                    return exists
                },
                deleteChat: { chatUUID in
                    let deleted = driver.deleteConversation(chatUUID: chatUUID, timeout: timeout)
                    driver.releaseSession(chatUUID: chatUUID)
                    return deleted
                },
                locale: locale,
                writeStdout: { FileHandle.standardOutput.write($0) }
            )
        }
        if wantsApply {
            if case .failure(let error) = parseArguments(arguments, environment: environment, locale: locale) {
                StderrLog.write(error.description, prefixed: false)
                return 2
            }
            guard let fd = tryAcquireGCLock(directory: sessions.directory, timeout: timeout) else {
                StderrLog.write("gc-chats: another cleanup process holds gc.lock; try again shortly")
                return 1
            }
            defer { releaseGCLock(fd) }
            return executeManual()
        }
        return executeManual()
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
        let records = sessions.all()
        var summary = GCChatsSummary(
            apply: options.apply,
            scope: options.all ? "all" : "delegated-only",
            olderThanSeconds: max(0, Int(options.olderThan.rounded())),
            totalSessions: records.count
        )

        var existenceCache: [String: Result<Bool, Error>] = [:]
        var seenLiveChats: Set<String> = []
        var deleteOutcomes: [String: Bool] = [:]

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
            let chatUUID = record.chatUUID.trimmingCharacters(in: .whitespacesAndNewlines)
            if chatUUID.isEmpty {
                if now - record.updatedAt < options.olderThan {
                    summary.skippedRecentCount += 1
                    continue
                }
                summary.emptyShellCount += 1
                if options.apply {
                    switch sessions.remove(record.sessionId) {
                    case .written, .unchanged, .notFound:
                        summary.deletedShellCount += 1
                    case .failed:
                        summary.failedCount += 1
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
                StderrLog.write(
                    "gc-chats: failed to read ChatInfo2.store; skipping delete sessionId=\(record.sessionId) chatUUID=\(chatUUID) err=\(error)"
                )
            case .success(false):
                summary.staleRegistryCount += 1
                if options.apply {
                    switch sessions.remove(record.sessionId) {
                    case .written, .unchanged, .notFound:
                        summary.deletedStaleRegistryCount += 1
                    case .failed:
                        summary.failedCount += 1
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
                    let deleted: Bool
                    if let cached = deleteOutcomes[chatUUID] {
                        deleted = cached
                    } else {
                        let outcome = deleteChat(chatUUID)
                        deleteOutcomes[chatUUID] = outcome
                        deleted = outcome
                        if outcome {
                            summary.deletedChatCount += 1
                        } else {
                            summary.failedCount += 1
                            StderrLog.write(
                                "gc-chats: failed to delete conversation; keeping record for retry sessionId=\(record.sessionId) chatUUID=\(chatUUID)"
                            )
                        }
                    }
                    if deleted {
                        switch sessions.remove(record.sessionId) {
                        case .written, .unchanged, .notFound:
                            break
                        case .failed:
                            summary.failedCount += 1
                            StderrLog.write(
                                "gc-chats: failed to remove deleted-chat sessionId=\(record.sessionId) chatUUID=\(chatUUID)"
                            )
                        }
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
            deleteChat: deleteChat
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
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lockPath = directory.appendingPathComponent(gcLockFileName).path
        let fd = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            let err = errno
            StderrLog.write("gc-chats: open gc.lock failed errno=\(err)")
            return nil
        }
        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == geteuid() else {
            let err = errno
            close(fd)
            StderrLog.write("gc-chats: invalid gc.lock file errno=\(err)")
            return nil
        }
        let deadline = CFAbsoluteTimeGetCurrent() + max(0, timeout)
        while true {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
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
        coalesceDelay: TimeInterval = 0
    ) -> Int32 {
        guard var lockFD = tryAcquireGCLock(directory: sessions.directory, timeout: 0) else {
            return 0
        }
        if coalesceDelay > 0 {
            Thread.sleep(forTimeInterval: coalesceDelay)
        }

        struct PendingKey: Hashable {
            let sessionId: String
            let pendingDeleteAt: Double
        }
        var attemptedKeys: Set<PendingKey> = []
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
                    return !attemptedKeys.contains(PendingKey(sessionId: rec.sessionId, pendingDeleteAt: ts))
                }
                .sorted { ($0.pendingDeleteAt ?? 0) < ($1.pendingDeleteAt ?? 0) }
            var busyKeysThisPass: Set<PendingKey> = []

            for (index, candidate) in candidates.enumerated() {
                if deferredActive && hasPendingHighPriority() {
                    finishBatch()
                    deferredActive = false
                }

                let sessionId = candidate.sessionId
                let candidatePendingAt = candidate.pendingDeleteAt ?? 0
                let pendingKey = PendingKey(sessionId: sessionId, pendingDeleteAt: candidatePendingAt)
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
                var heldLeases: [SessionTurnLease] = []
                var acquiredAll = true
                var busyEncountered = false
                for idToLock in siblingIDs {
                    switch SessionTurnLease.tryAcquire(directory: sessions.directory, sessionId: idToLock) {
                    case .acquired(let lease):
                        heldLeases.append(lease)
                    case .busy:
                        acquiredAll = false
                        busyEncountered = true
                    case .failed:
                        acquiredAll = false
                    }
                    if !acquiredAll { break }
                }
                defer {
                    for lease in heldLeases.reversed() {
                        lease.release()
                    }
                }
                guard acquiredAll else {
                    if busyEncountered {
                        busyKeysThisPass.insert(pendingKey)
                    } else {
                        attemptedKeys.insert(pendingKey)
                    }
                    continue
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
                    return !attemptedKeys.contains(PendingKey(sessionId: rec.sessionId, pendingDeleteAt: ts))
                } ?? []
            guard !pendingAfter.isEmpty else {
                return 0
            }
            let remainingKeys = Set(pendingAfter.compactMap { rec -> PendingKey? in
                guard let ts = rec.pendingDeleteAt else { return nil }
                return PendingKey(sessionId: rec.sessionId, pendingDeleteAt: ts)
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
