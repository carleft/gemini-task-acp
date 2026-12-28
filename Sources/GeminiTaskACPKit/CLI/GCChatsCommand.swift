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
                    let outcome = driver.deleteConversationDetailed(
                        chatUUID: chatUUID,
                        timeout: timeout,
                        deferRestore: deferRestore,
                        shouldProceed: shouldProceed
                    )
                    driver.releaseSession(chatUUID: chatUUID)
                    return outcome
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
        guard fd >= 0 else { return nil }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            close(fd)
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

        var attemptedIDs: Set<String> = []
        var deferredActive = false

        while true {
            let candidates = ((try? sessions.allFresh()) ?? sessions.all())
                .filter { $0.pendingDeleteAt != nil && !attemptedIDs.contains($0.sessionId) }
                .sorted { ($0.pendingDeleteAt ?? 0) < ($1.pendingDeleteAt ?? 0) }

            for (index, candidate) in candidates.enumerated() {
                if deferredActive && hasPendingHighPriority() {
                    finishBatch()
                    deferredActive = false
                }

                let sessionId = candidate.sessionId
                let chatUUID = candidate.chatUUID.trimmingCharacters(in: .whitespacesAndNewlines)

                switch SessionTurnLease.tryAcquire(directory: sessions.directory, sessionId: sessionId) {
                case .busy, .failed:
                    attemptedIDs.insert(sessionId)
                    continue
                case .acquired(let lease):
                    defer { lease.release() }

                    func isStillEligible() -> Bool {
                        guard let fresh = try? sessions.getFresh(sessionId),
                              fresh.pendingDeleteAt != nil else {
                            return false
                        }
                        let freshChat = fresh.chatUUID.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard freshChat == chatUUID else { return false }
                        if !freshChat.isEmpty {
                            let allFresh = (try? sessions.allFresh()) ?? []
                            let hasActiveSibling = allFresh.contains { other in
                                other.sessionId != sessionId
                                    && other.pendingDeleteAt == nil
                                    && ChatIDNormalizer.idsMatch(other.chatUUID, freshChat)
                            }
                            if hasActiveSibling { return false }
                        }
                        return true
                    }

                    guard isStillEligible() else {
                        attemptedIDs.insert(sessionId)
                        continue
                    }

                    if chatUUID.isEmpty {
                        if case .failed = sessions.remove(sessionId) {
                            attemptedIDs.insert(sessionId)
                        }
                        continue
                    }

                    let exists: Bool
                    do {
                        exists = try chatExists(chatUUID)
                    } catch {
                        StderrLog.write("gc-chats: drain-pending store unreadable; clearing pendingDeleteAt sessionId=\(sessionId)")
                        _ = sessions.mutate(sessionId) { $0.pendingDeleteAt = nil }
                        attemptedIDs.insert(sessionId)
                        continue
                    }

                    if !exists {
                        if case .failed = sessions.remove(sessionId) {
                            attemptedIDs.insert(sessionId)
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
                            attemptedIDs.insert(sessionId)
                        }
                    case .skipped:
                        attemptedIDs.insert(sessionId)
                    case .permanentFailure(let reason):
                        StderrLog.write(
                            "gc-chats: drain-pending permanent failure (\(reason)); clearing pendingDeleteAt sessionId=\(sessionId)"
                        )
                        _ = sessions.mutate(sessionId) { $0.pendingDeleteAt = nil }
                        attemptedIDs.insert(sessionId)
                    case .transientFailure(let reason):
                        StderrLog.write(
                            "gc-chats: drain-pending transient failure (\(reason)); retaining pendingDeleteAt sessionId=\(sessionId)"
                        )
                        attemptedIDs.insert(sessionId)
                    }
                }
            }

            if deferredActive {
                finishBatch()
                deferredActive = false
            }

            // Unlock first, then perform a lock-free re-check so a close that landed while
            // gc.lock was held is never lost.
            releaseGCLock(lockFD)
            let hasNewPending = ((try? sessions.allFresh()) ?? [])
                .contains { $0.pendingDeleteAt != nil && !attemptedIDs.contains($0.sessionId) }
            guard hasNewPending,
                  let reacquired = tryAcquireGCLock(directory: sessions.directory, timeout: 0) else {
                return 0
            }
            lockFD = reacquired
        }
    }
}
