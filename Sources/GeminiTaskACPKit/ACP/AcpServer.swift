import Foundation

enum AcpServer {
    static func run(mock: Bool) -> Int32 {
        let sessions = SessionStore()
        let driver: AgentDriver = mock ? MockAgentDriver() : LiveGeminiAXDriver(sessions: sessions)
        let sweepTrigger: (() -> Void)? = mock ? nil : {
            let launched = DetachedProcessLauncher.launchDetachedSelf(
                arguments: ["gc-chats", "--drain-pending"],
                extraEnvironment: [
                    "GEMINI_TASK_ACP_KEYCHAIN_INTERACTION": "0",
                    "GEMINI_TASK_ACP_STATE_DIR": sessions.directory.path,
                ]
            )
            if launched == nil {
                StderrLog.write("session/close: failed to spawn detached sweeper; run 'gemini-task-acp gc-chats --drain-pending' to drain pending deletes")
            }
        }
        let server = AcpSessionServer(
            driver: driver,
            sessions: sessions,
            mock: mock,
            deleteSweepTrigger: sweepTrigger
        )
        AccessibilityPromptCoordinator.startIfNeeded(mock: mock)
        return server.serve()
    }
}

final class AcpSessionServer {
    let driver: AgentDriver
    let sessions: SessionStore
    private let mock: Bool
    private let environmentOverride: [String: String]?
    let transport: AcpTransport
    private let lock = NSLock()
    /// Serializes turns across sessions so Gemini.app's single foreground window is never contended.
    private let turnQueue = DispatchQueue(label: "gemini-task-acp.turns")
    private var initialized = false
    private var adapterOverrideLocked = false
    private var clientTitle = ""
    private var clientName = ""
    private var active: [String: ActiveTurn] = [:]
    var runningSessionId: String?
    /// Chat ids learned during an in-flight turn, including a first submit that has not been stored yet.
    private var turnChatUUIDs: [String: String] = [:]
    /// Sessions whose `releaseSession` must wait until the active turn leaves `runTurn`.
    private var releaseAfterTurn: Set<String> = []
    /// Sessions with a queued `session/close` waiting for an active turn to exit.
    private var pendingCloseSessions: Set<String> = []
    /// `session/close` request ids waiting for one shared cleanup pass.
    private var pendingCloseResponseIDs: [String: [Any]] = [:]
    /// Leases acquired for idle `session/close` and released after finalize.
    private var closeHeldLeases: [String: SessionTurnLease] = [:]
    /// Sibling session leases held through close mutations for the alias group.
    private var closeHeldSiblingLeases: [String: [SessionTurnLease]] = [:]
    private var closeHeldGroupSnapshot: [String: [String]] = [:]
    /// Tracks queued and in-flight `session/close` cleanup work for bounded EOF draining.
    private let closeGroup = DispatchGroup()
    private var inFlightCloseCount = 0
    /// Last known chatUUID preserved across `deliver` for a pending close.
    private var closedTurnChatUUIDs: [String: String] = [:]
    /// Local chat bindings not yet confirmed in `sessions.json` after a post-send persistence failure.
    private var unresolvedLocalChatBindings: [String: String] = [:]
    /// In-process unsettled-turn markers when disk persistence fails (P0.6§6).
    private var unsettledTurnFallback: [String: UnsettledTurnMarker] = [:]
    /// Retains session leases for groups with memory-only unsettled markers across turns.
    private var isolationLeaseFallback: [String: [SessionTurnLease]] = [:]
    private var isolationLeaseFallbackSiblings: [String: [(sessionId: String, lease: SessionTurnLease)]] = [:]
    private var archivedIsolationBaselineBySession: [String: StopTurnBaseline] = [:]
    /// Unknown delete-on-close policy values already warned on this server instance.
    private var warnedUnknownDeletePolicies: Set<String> = []
    /// Whether the one-time stderr hint for pending gc-chats cleanup has been emitted.
    private var emittedPendingCleanupHint = false
    private var keychainNoticeSessionId: String?
    private var keychainNoticeMessageId: String?
    let turnLog: TurnLog
    private let turnExecutor: TurnExecutor
    private var adapter: ClientAdapter = GenericClientAdapter()
    private let promptInputImageStore: PromptInputImageStore
    private let deleteSweepTrigger: (() -> Void)?
    private let pendingIsolationRecovery: PendingTurnIsolationStore

    init(
        driver: AgentDriver,
        sessions: SessionStore,
        mock: Bool,
        transport: AcpTransport = JsonRpcTransport(),
        environment: [String: String]? = nil,
        deleteSweepTrigger: (() -> Void)? = nil
    ) {
        self.driver = driver
        self.sessions = sessions
        self.mock = mock
        self.transport = transport
        self.environmentOverride = environment
        self.deleteSweepTrigger = deleteSweepTrigger
        let turnLog = TurnLog(
            environment: environment ?? ProcessInfo.processInfo.environment,
            fallbackStateDirectory: sessions.directory.path
        )
        self.turnLog = turnLog
        let runtimeEnv: [String: String] = {
            guard var env = environment else { return ProcessInfo.processInfo.environment }
            if RuntimeConfig.cleaned(env["GEMINI_TASK_ACP_STATE_DIR"]) == nil {
                env["GEMINI_TASK_ACP_STATE_DIR"] = sessions.directory.path
            }
            return env
        }()
        self.promptInputImageStore = PromptInputImageStore(
            baseDirectory: PromptInputImageStore.defaultDirectory(environment: runtimeEnv)
        )
        self.turnExecutor = TurnExecutor(
            driver: driver,
            sessions: sessions,
            transport: transport,
            turnLog: turnLog,
            environmentOverride: environment,
            promptInputImageStore: promptInputImageStore
        )
        self.pendingIsolationRecovery = PendingTurnIsolationStore(directory: sessions.directory)
        driver.setKeychainInteractionHandler { [weak self] phase in
            self?.handleKeychainInteraction(phase)
        }
        (transport as? JsonRpcTransport)?.setOutputClosedHandler { [weak self] in
            self?.teardownTurnsOnEOF(deliveryClosed: true)
        }
    }

    var runtimeEnvironment: [String: String] {
        guard var env = environmentOverride else {
            return ProcessInfo.processInfo.environment
        }
        if RuntimeConfig.cleaned(env["GEMINI_TASK_ACP_STATE_DIR"]) == nil {
            env["GEMINI_TASK_ACP_STATE_DIR"] = sessions.directory.path
        }
        return env
    }

    private var locale: AppLocale {
        L10n.resolve(environment: runtimeEnvironment)
    }

    func serve() -> Int32 {
        SessionTurnLease.sweepStale(directory: sessions.directory)
        promptInputImageStore.sweepStaleTempFiles()
        replayPendingIsolationRecovery()
        let mode = mock ? " --mock" : ""
        StderrLog.write("\(Product.cliVersionLine) ACP v1\(mode)")
        while let message = transport.readMessage() {
            handle(message)
        }
        teardownTurnsOnEOF()
        drainPendingCloseSessionsOnEOF()
        return 0
    }

    private func teardownTurnsOnEOF(deliveryClosed: Bool = false) {
        lock.lock()
        var runningControls: [TurnControl] = []
        var runningSessionIDs: [String] = []
        var detachedQueuedKeys: [String] = []
        var detachedQueued: [(lease: SessionTurnLease, attachments: [PromptAttachment], closeOwnsLease: Bool)] = []
        for (sessionId, entry) in active {
            switch entry.phase {
            case .queued:
                detachedQueuedKeys.append(sessionId)
                detachedQueued.append((entry.lease, entry.promptAttachments, entry.closeOwnsLease))
            case .running:
                runningControls.append(entry.control)
                runningSessionIDs.append(sessionId)
            }
        }
        for key in detachedQueuedKeys {
            active.removeValue(forKey: key)
        }
        lock.unlock()
        for item in detachedQueued {
            promptInputImageStore.cleanup(item.attachments)
            if !item.closeOwnsLease {
                item.lease.release()
            }
        }
        for control in runningControls {
            if deliveryClosed {
                control.markOutputClosed()
            } else {
                control.cancel()
            }
        }
        transport.cancelPendingReverseRequests()
        if !deliveryClosed {
            waitForTurnQueueDrainOnEOF(activeSessionIDs: runningSessionIDs)
        }
    }

    private func waitForTurnQueueDrainOnEOF(activeSessionIDs: [String]) {
        let base = mock ? 2.0 : min(RuntimeConfig.axLockTimeout(environment: runtimeEnvironment), 8.0) + 2.0
        let timeout = DispatchTime.now() + base
        let group = DispatchGroup()
        group.enter()
        turnQueue.async {
            group.leave()
        }
        if group.wait(timeout: timeout) == .timedOut {
            StderrLog.write(
                "serve: EOF turn-queue drain timed out after \(String(format: "%.1f", base))s activeCount=\(activeSessionIDs.count)"
            )
            for sessionId in activeSessionIDs {
                lock.lock()
                var tracked = (turnChatUUIDs[sessionId] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let stored = sessions.get(sessionId)?.chatUUID.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                lock.unlock()
                if tracked.isEmpty { tracked = stored }
                guard !tracked.isEmpty else { continue }
                let stopOutcome = TurnExecutor.TurnOutcome.failure(
                    L10n.acpTurnFailed(locale: locale),
                    data: ["code": "STOP_UNCONFIRMED", "stopConfirmed": false]
                )
                _ = registerTurnIsolationOutcome(
                    sessionId: sessionId,
                    outcome: stopOutcome,
                    control: TurnControl(),
                    allowDriverQuery: false
                )
            }
        }
    }

    private enum SidecarPromoteResult {
        case promoted
        case clearedOrAbsent
        case failed
    }

    private func replayPendingIsolationRecovery() {
        switch pendingIsolationRecovery.loadResult() {
        case .missing:
            return
        case .unreadable(let reason):
            StderrLog.write("pending turn recovery sidecar unreadable reason=\(reason)")
            return
        case .loaded(let recovered):
            guard !recovered.isEmpty else { return }
            for entry in recovered {
                guard promoteSidecarMarkerToRegistry(
                    sessionId: entry.sessionId,
                    marker: entry.marker,
                    logReplay: true
                ) == .failed else {
                    continue
                }
                lock.lock()
                defer { lock.unlock() }
                let sessionId = entry.sessionId
                if let onDisk = sessions.get(sessionId)?.unsettledTurn, onDisk != entry.marker {
                    StderrLog.write("pending turn recovery refused conflicting registry marker sessionId=\(sessionId)")
                    continue
                }
                if let memory = unsettledTurnFallback[sessionId], memory != entry.marker {
                    StderrLog.write("pending turn recovery refused conflicting memory marker sessionId=\(sessionId)")
                    continue
                }
                if sessions.get(sessionId)?.unsettledTurn == nil {
                    unsettledTurnFallback[sessionId] = entry.marker
                    StderrLog.write(
                        "pending turn recovery replayed sessionId=\(sessionId) kind=\(entry.marker.kind.rawValue) chatLen=\(entry.marker.chatUUID.count)"
                    )
                }
            }
        }
    }

    @discardableResult
    private func promoteSidecarMarkerToRegistry(
        sessionId: String,
        marker: UnsettledTurnMarker,
        logReplay: Bool = false,
        alreadyHeldSessionID: String? = nil
    ) -> SidecarPromoteResult {
        if alreadyHeldSessionID == sessionId {
            let sidecarLoad = pendingIsolationRecovery.loadResult()
            switch sidecarLoad {
            case .unreadable:
                return .failed
            case .missing:
                return .clearedOrAbsent
            case .loaded(let entries):
                guard entries.contains(where: { $0.sessionId == sessionId && $0.marker == marker }) else {
                    return .clearedOrAbsent
                }
                return promoteSidecarMarkerToRegistryUnderLease(
                    sessionId: sessionId,
                    marker: marker,
                    logReplay: logReplay
                ) ? .promoted : .failed
            }
        }
        switch SessionTurnLease.tryAcquire(directory: sessions.directory, sessionId: sessionId) {
        case .busy, .failed:
            return .failed
        case .acquired(let lease):
            defer { lease.release() }
            let sidecarLoad = pendingIsolationRecovery.loadResult()
            switch sidecarLoad {
            case .unreadable:
                return .failed
            case .missing:
                return .clearedOrAbsent
            case .loaded(let entries):
                guard entries.contains(where: { $0.sessionId == sessionId && $0.marker == marker }) else {
                    return .clearedOrAbsent
                }
                return promoteSidecarMarkerToRegistryUnderLease(
                    sessionId: sessionId,
                    marker: marker,
                    logReplay: logReplay
                ) ? .promoted : .failed
            }
        }
    }

    @discardableResult
    private func promoteSidecarMarkerToRegistryUnderLease(
        sessionId: String,
        marker: UnsettledTurnMarker,
        logReplay: Bool = false
    ) -> Bool {
        if let onDisk = sessions.get(sessionId)?.unsettledTurn, onDisk != marker {
            return false
        }
        var matches = false
        let result = sessions.mutate(sessionId, requireActive: true) { row in
            guard row.chatUUID.isEmpty || row.chatUUID == marker.chatUUID,
                  row.unsettledTurn == nil || row.unsettledTurn == marker else { return }
            if row.chatUUID.isEmpty { row.chatUUID = marker.chatUUID }
            row.unsettledTurn = marker
            matches = true
        }
        guard matches, result == .written || result == .unchanged else { return false }
        if pendingIsolationRecovery.clear(sessionId: sessionId, matching: marker) != true {
            StderrLog.write("pending turn sidecar clearance failed after promote sessionId=\(sessionId)")
        }
        lock.lock()
        unsettledTurnFallback.removeValue(forKey: sessionId)
        isolationLeaseFallback.removeValue(forKey: sessionId)
        isolationLeaseFallbackSiblings.removeValue(forKey: sessionId)
        lock.unlock()
        if logReplay {
            StderrLog.write(
                "pending turn recovery promoted sessionId=\(sessionId) kind=\(marker.kind.rawValue) chatLen=\(marker.chatUUID.count)"
            )
        }
        return true
    }

    private func sidecarFallbackBySession() -> [String: UnsettledTurnMarker] {
        switch pendingIsolationRecovery.loadResult() {
        case .missing, .unreadable:
            return [:]
        case .loaded(let entries):
            var map: [String: UnsettledTurnMarker] = [:]
            for entry in entries {
                map[entry.sessionId] = entry.marker
            }
            return map
        }
    }

    private func mergedIsolationFallback(
        from sidecarLoad: PendingTurnIsolationStore.LoadResult
    ) -> [String: UnsettledTurnMarker]? {
        guard let disk = TurnIsolationCoordinator.fallbackMap(from: sidecarLoad) else { return nil }
        lock.lock()
        defer { lock.unlock() }
        var merged = unsettledTurnFallback
        for (sessionId, marker) in disk {
            if let existing = merged[sessionId], existing != marker {
                return nil
            }
            merged[sessionId] = marker
        }
        return merged
    }

    private func closeIsolationAliases(record: SessionRecord?, chatUUID: String) -> Set<String> {
        var aliases: Set<String>
        if let record {
            aliases = TurnIsolationCoordinator.aliasSet(for: record, driver: driver)
        } else {
            aliases = ChatIDNormalizer.seedCandidateIDs(chatUUID)
        }
        let tracked = chatUUID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tracked.isEmpty {
            for id in ChatIDNormalizer.seedCandidateIDs(tracked) {
                aliases.insert(id)
            }
        }
        return aliases
    }

    private enum CloseDestructiveCheck {
        case clear
        case blocked
        case unreadable
    }

    private func destructiveCloseCheck(
        sessionId: String,
        chatUUID: String,
        sidecarLoad: PendingTurnIsolationStore.LoadResult
    ) -> CloseDestructiveCheck {
        guard let fallback = mergedIsolationFallback(from: sidecarLoad) else { return .unreadable }
        guard let rows = try? sessions.allFreshStrict() else { return .unreadable }
        let record = rows.first { $0.sessionId == sessionId } ?? sessions.get(sessionId)
        let aliases = closeIsolationAliases(record: record, chatUUID: chatUUID)
        return TurnIsolationCoordinator.groupHasUnsettledMarker(
            rows: rows,
            sessionId: sessionId,
            aliases: aliases,
            fallbackBySession: fallback
        ) ? .blocked : .clear
    }

    private func closeGroupSessionIDs(
        sessionId: String,
        chatUUID: String,
        rows: [SessionRecord],
        sidecarLoad: PendingTurnIsolationStore.LoadResult
    ) -> [String]? {
        guard let fallback = mergedIsolationFallback(from: sidecarLoad) else { return nil }
        let record = rows.first { $0.sessionId == sessionId } ?? sessions.get(sessionId)
        let aliases = closeIsolationAliases(record: record, chatUUID: chatUUID)
        return TurnIsolationCoordinator.groupSessionIDsIncludingSidecar(
            rows: rows,
            sessionId: sessionId,
            aliases: aliases,
            fallbackBySession: fallback
        )
    }

    private enum CloseSiblingLeaseAcquireResult {
        case acquired
        case busy
        case unreadable
    }

    private func acquireCloseSiblingLeases(
        sessionId: String,
        chatUUID: String,
        sidecarLoad: PendingTurnIsolationStore.LoadResult
    ) -> CloseSiblingLeaseAcquireResult {
        let rows: [SessionRecord]
        do {
            rows = try sessions.allFreshStrict()
        } catch {
            return .unreadable
        }
        guard let groupIDs = closeGroupSessionIDs(
            sessionId: sessionId,
            chatUUID: chatUUID,
            rows: rows,
            sidecarLoad: sidecarLoad
        ) else {
            return .unreadable
        }
        lock.lock()
        let alreadyHeld = closeHeldSiblingLeases[sessionId] != nil
        let heldFallbackSiblings = isolationLeaseFallbackSiblings[sessionId]
        lock.unlock()
        if alreadyHeld { return .acquired }
        let siblingIDs = groupIDs.filter { $0 != sessionId }
        let fallbackHeldIDs = Set(heldFallbackSiblings?.map(\.sessionId) ?? [])
        let missingSiblingIDs = siblingIDs.filter { !fallbackHeldIDs.contains($0) }
        switch TurnIsolationCoordinator.acquireGroupLeases(
            directory: sessions.directory,
            sessionIDs: missingSiblingIDs
        ) {
        case .acquired(let leases):
            lock.lock()
            closeHeldSiblingLeases[sessionId] = leases
            closeHeldGroupSnapshot[sessionId] = groupIDs
            lock.unlock()
            return .acquired
        case .busy:
            return .busy
        }
    }

    private func closeGroupStillMatches(sessionId: String, chatUUID: String, sidecarLoad: PendingTurnIsolationStore.LoadResult) -> Bool {
        lock.lock()
        let expected = closeHeldGroupSnapshot[sessionId]
        lock.unlock()
        guard let expected else { return false }
        guard let rows = try? sessions.allFreshStrict(),
              let current = closeGroupSessionIDs(
                  sessionId: sessionId,
                  chatUUID: chatUUID,
                  rows: rows,
                  sidecarLoad: sidecarLoad
              ) else {
            return false
        }
        return current == expected
    }

    private func mergedIsolationFallback() -> [String: UnsettledTurnMarker]? {
        mergedIsolationFallback(from: pendingIsolationRecovery.loadResult())
    }

    private func drainPendingCloseSessionsOnEOF() {
        lock.lock()
        let hasPending = !pendingCloseSessions.isEmpty || inFlightCloseCount > 0
        lock.unlock()
        guard hasPending else { return }
        let timeout = RuntimeConfig.deleteOnCloseTimeout(environment: runtimeEnvironment)
        if closeGroup.wait(timeout: .now() + timeout) == .timedOut {
            StderrLog.write(
                "serve: EOF drain timed out waiting for session/close cleanup after \(String(format: "%.1f", timeout))s"
            )
        }
    }

    func handle(_ message: [String: Any]) {
        if transport.deliverIfResponse(message) { return }
        guard let method = message["method"] as? String else {
            if let id = message["id"] {
                respondOutOfTurnError(
                    method: "unknown",
                    id: id,
                    code: -32600,
                    reason: "invalid_request",
                    message: "Invalid Request"
                )
            }
            return
        }
        let params = message["params"] as? [String: Any] ?? [:]
        if method == "session/cancel" {
            cancel(params)
            return
        }
        if method == "session/close" {
            handleSessionClose(id: message["id"], params: params)
            return
        }
        guard let id = message["id"] else { return }
        dispatch(method: method, id: id, params: params)
    }

    private func dispatch(method: String, id: Any, params: [String: Any]) {
        switch method {
        case "initialize":
            initialized = true
            rememberClient(params)
            let requested = AcpCodec.intValue(params["protocolVersion"]) ?? 1
            transport.respond(id: id, result: AcpCodec.initializeResult(requestedVersion: requested))
        case "authenticate":
            respondOutOfTurnError(
                method: method,
                id: id,
                code: -32601,
                reason: "method_unsupported",
                message: L10n.acpAuthenticateUnsupported(locale: locale)
            )
        case "session/new":
            guard requireInitialized(method: method, id: id) else { return }
            createSession(id: id, params: params)
        case "session/prompt":
            guard requireInitialized(method: method, id: id) else { return }
            startPrompt(id: id, params: params)
        case "session/resume":
            guard requireInitialized(method: method, id: id) else { return }
            resumeSession(id: id, params: params)
        case "session/load":
            respondOutOfTurnError(
                method: method,
                id: id,
                code: -32601,
                reason: "method_unsupported",
                message: L10n.acpLoadSessionUnsupported(locale: locale)
            )
        case "session/list":
            guard requireInitialized(method: method, id: id) else { return }
            var records = self.sessions.all()
            if params.keys.contains("cwd") {
                guard let raw = params["cwd"] as? String else {
                    respondOutOfTurnError(
                        method: method,
                        id: id,
                        code: -32602,
                        reason: "invalid_cwd",
                        message: L10n.acpCwdMustBeAbsolute(locale: locale)
                    )
                    return
                }
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty,
                      trimmed.hasPrefix("/"),
                      !trimmed.contains("\0")
                else {
                    respondOutOfTurnError(
                        method: method,
                        id: id,
                        code: -32602,
                        reason: "invalid_cwd",
                        message: L10n.acpCwdMustBeAbsolute(locale: locale)
                    )
                    return
                }
                let filterCwd = FolderAuthResolver.canonical(trimmed)
                records = records.filter { $0.cwd == filterCwd }
            }
            let sessions = records
                .filter { !$0.deletionBlocked }
                .map { record -> [String: Any] in
                [
                    "sessionId": record.sessionId,
                    "cwd": record.cwd,
                    "title": record.title,
                    "updatedAt": Self.sessionListISO8601(record.updatedAt),
                ]
            }
            transport.respond(id: id, result: ["sessions": sessions])
        case "session/set_title":
            guard requireInitialized(method: method, id: id) else { return }
            setSessionTitle(id: id, params: params)
        case "session/set_mode":
            guard requireInitialized(method: method, id: id) else { return }
            StderrLog.write("Ignoring session/set_mode")
            var result: [String: Any] = [:]
            if let mode = params["mode"] { result["mode"] = mode }
            transport.respond(id: id, result: result)
        case "session/set_config_option":
            guard requireInitialized(method: method, id: id) else { return }
            setConfigOption(id: id, params: params)
        case "session/set_model", "unstable_setSessionModel":
            guard requireInitialized(method: method, id: id) else { return }
            setModel(id: id, params: params)
        default:
            respondOutOfTurnError(
                method: method,
                id: id,
                code: -32601,
                reason: "method_not_found",
                message: "Method not found: \(method)"
            )
        }
    }

    private func respondOutOfTurnError(
        method: String,
        id: Any,
        code: Int,
        reason: String,
        sessionId: String? = nil,
        message: String
    ) {
        if let sessionId, !sessionId.isEmpty {
            StderrLog.write("\(method) error code=\(code) reason=\(reason) sessionId=\(sessionId)")
        } else {
            StderrLog.write("\(method) error code=\(code) reason=\(reason)")
        }
        transport.respondError(id: id, code: code, message: message)
    }

    private func requireInitialized(method: String, id: Any) -> Bool {
        if initialized { return true }
        respondOutOfTurnError(
            method: method,
            id: id,
            code: -32600,
            reason: "not_initialized",
            message: L10n.acpRequireInitialized(locale: locale)
        )
        return false
    }

    private func handleKeychainInteraction(_ phase: KeychainInteractionPhase) {
        switch phase {
        case .waitingForUser:
            lock.lock()
            guard let sessionId = runningSessionId, !sessionId.isEmpty else {
                lock.unlock()
                return
            }
            let messageId = "keychain-\(UUID().uuidString.prefix(8).lowercased())"
            keychainNoticeSessionId = sessionId
            keychainNoticeMessageId = messageId
            lock.unlock()
            StderrLog.write("keychain_access wait sessionId=\(sessionId) messageId=\(messageId)")
            turnExecutor.emit(
                sessionId: sessionId,
                kind: "agent_message_chunk",
                text: L10n.acpKeychainWaiting(locale: locale),
                messageId: messageId
            )
        case .authorized, .denied:
            lock.lock()
            let sessionId = keychainNoticeSessionId
            let messageId = keychainNoticeMessageId
            keychainNoticeSessionId = nil
            keychainNoticeMessageId = nil
            lock.unlock()
            guard let sessionId, let messageId else { return }
            let granted = phase == .authorized
            StderrLog.write("keychain_access resolved=\(granted ? "authorized" : "denied") sessionId=\(sessionId) messageId=\(messageId)")
            turnExecutor.emit(
                sessionId: sessionId,
                kind: "agent_message_chunk",
                text: granted
                    ? L10n.acpKeychainAuthorized(locale: locale)
                    : L10n.acpKeychainDenied(locale: locale),
                messageId: messageId
            )
        }
    }

    private func createSession(id: Any, params: [String: Any]) {
        let raw = (params["cwd"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.hasPrefix("/") else {
            respondOutOfTurnError(
                method: "session/new",
                id: id,
                code: -32602,
                reason: "cwd_not_absolute",
                message: L10n.acpCwdMustBeAbsolute(locale: locale)
            )
            return
        }
        let cwd = FolderAuthResolver.canonical(raw)
        let threadId = RuntimeConfig.cleaned(ClientAdapterRegistry.threadID(environment: runtimeEnvironment, params: params))
        let sessionAdapter = adapterForSession(params: params, prompt: "")
        let clientKind = SessionClientKind.classify(threadId: threadId, adapterId: sessionAdapter.id)
        let explicitRaw = (params["model"] as? String) ?? (params["modelId"] as? String) ?? ""
        let explicit = ModelNameNormalizer.normalizeRaw(explicitRaw)
        let inputs = loadModelCatalogInputs()
        let validatedExplicit = (!explicit.isEmpty && ModelCatalog.shouldDriveModelPicker(explicit))
            ? inputs.candidates.first { $0.caseInsensitiveCompare(explicit) == .orderedSame }
            : nil
        let preferred = preferredModel(
            requested: validatedExplicit ?? explicit,
            liveCurrent: inputs.liveCurrent,
            candidates: inputs.candidates
        )
        let state = modelCatalogState(selected: preferred, inputs: inputs)
        let currentModel = (state.models["currentModelId"] as? String) ?? preferred
        let requestedModel = validatedExplicit
        let now = Date().timeIntervalSince1970
        let record = SessionRecord(
            sessionId: "sess_" + String(UUID().uuidString.prefix(12)).lowercased(),
            chatUUID: "",
            cwd: cwd,
            mountDir: nil,
            model: currentModel,
            requestedModel: requestedModel,
            title: "",
            createdAt: now,
            updatedAt: now,
            turnCount: 0,
            threadId: threadId,
            clientKind: clientKind,
            inferredAdapterId: ClientAdapterRegistry.persistedInferredAdapterId(for: sessionAdapter)
        )
        switch sessions.upsert(record) {
        case .written, .unchanged:
            transport.respond(id: id, result: sessionResult(record, includeID: true, state: state))
        case .notFound:
            respondOutOfTurnError(
                method: "session/new",
                id: id,
                code: -32603,
                reason: "session_persistence_failed",
                message: L10n.acpTurnFailed(locale: locale)
            )
        case .failed:
            respondOutOfTurnError(
                method: "session/new",
                id: id,
                code: -32603,
                reason: "session_persistence_failed",
                message: L10n.acpTurnFailed(locale: locale)
            )
        }
    }

    private func resumeSession(id: Any, params: [String: Any]) {
        guard let sessionId = params["sessionId"] as? String else {
            respondOutOfTurnError(
                method: "session/resume",
                id: id,
                code: -32002,
                reason: "unknown_session",
                message: L10n.acpUnknownSession(locale: locale)
            )
            return
        }

        lock.lock()
        let locallyBusy = active[sessionId] != nil || pendingCloseSessions.contains(sessionId)
        lock.unlock()
        if locallyBusy {
            respondTurnAlreadyInProgress(method: "session/resume", id: id, sessionId: sessionId)
            return
        }
        var resumeLease: SessionTurnLease?
        defer { resumeLease?.release() }
        switch SessionTurnLease.tryAcquire(directory: sessions.directory, sessionId: sessionId) {
        case .acquired(let lease):
            resumeLease = lease
        case .busy:
            respondTurnAlreadyInProgress(method: "session/resume", id: id, sessionId: sessionId)
            return
        case .failed(let err):
            respondSessionLeaseFailed(method: "session/resume", id: id, sessionId: sessionId, errno: err)
            return
        }

        var record: SessionRecord
        do {
            guard let fresh = try sessions.getFresh(sessionId) else {
                respondOutOfTurnError(
                    method: "session/resume",
                    id: id,
                    code: -32002,
                    reason: "unknown_session",
                    message: L10n.acpUnknownSession(locale: locale)
                )
                return
            }
            record = fresh
        } catch {
            respondOutOfTurnError(
                method: "session/resume",
                id: id,
                code: -32603,
                reason: "session_read_failed",
                sessionId: sessionId,
                message: L10n.acpTurnFailed(locale: locale)
            )
            return
        }
        if let raw = params["cwd"] as? String {
            let cwd = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard cwd.hasPrefix("/") else {
                respondOutOfTurnError(
                    method: "session/resume",
                    id: id,
                    code: -32602,
                    reason: "cwd_not_absolute",
                    sessionId: sessionId,
                    message: L10n.acpCwdMustBeAbsolute(locale: locale)
                )
                return
            }
            let canonical = FolderAuthResolver.canonical(cwd)
            guard canonical == record.cwd else {
                respondOutOfTurnError(
                    method: "session/resume",
                    id: id,
                    code: -32602,
                    reason: "cwd_mismatch",
                    sessionId: sessionId,
                    message: L10n.acpResumeCwdMismatch(locale: locale)
                )
                return
            }
        }
        let original = record
        let bound = RuntimeConfig.cleaned(record.chatUUID)
        var binding: ChatBinding?
        func rejectResume(_ reason: String) {
            respondOutOfTurnError(method: "session/resume", id: id, code: -32002,
                reason: reason, sessionId: sessionId, message: reason)
        }
        if record.deleteAttempt != nil { return rejectResume("delete_result_unknown") }
        if let bound, record.closedAt != nil || record.pendingDeleteAt != nil {
            guard let target = try? driver.chatBinding(bound) else { return rejectResume("chat_unverifiable") }
            guard target.uuid != nil else { return rejectResume("chat_missing") }
            binding = target
        }
        let aliases = binding?.aliases ?? ChatIDNormalizer.seedCandidateIDs(record.chatUUID)
        func soleBinding() -> Bool {
            guard let rows = try? sessions.allFreshStrict() else { return false }
            return SessionRecord.group(rows, id: sessionId, aliases: aliases) == [original]
        }
        if binding != nil && !soleBinding() { return rejectResume("chat_binding_conflict") }
        record = applyIdentityBackfill(record, params: params, promptText: "")
        record.requestedModel = nil
        let inputs = loadModelCatalogInputs()
        let resolved = resolveResumedObservedModel(
            record: record,
            liveCurrent: inputs.liveCurrent,
            candidates: inputs.candidates
        )
        let state = modelCatalogState(selected: resolved, inputs: inputs)
        let sanitizedModel = (state.models["currentModelId"] as? String) ?? resolved
        if let binding, let bound, (try? driver.chatBinding(bound)) != binding {
            return rejectResume("chat_binding_changed")
        }
        record.model = sanitizedModel
        record.updatedAt = Date().timeIntervalSince1970
        record.closedAt = nil
        record.pendingDeleteAt = nil
        if binding != nil {
            guard sessions.replaceGroup([original], aliases: aliases, with: [record]) else {
                return rejectResume("session_persistence_failed")
            }
        } else {
            var matched = false
            let result = sessions.mutate(sessionId) { row in
                guard row == original else { return }
                matched = true
                row = record
            }
            guard matched, result == .written || result == .unchanged else {
                return rejectResume("session_persistence_failed")
            }
        }
        guard let refreshed = sessions.get(sessionId) else {
            respondOutOfTurnError(
                method: "session/resume",
                id: id,
                code: -32002,
                reason: "unknown_session",
                message: L10n.acpUnknownSession(locale: locale)
            )
            return
        }
        transport.respond(id: id, result: sessionResult(refreshed, includeID: false, state: state))
    }

    private func setConfigOption(id: Any, params: [String: Any]) {
        let configID = ((params["configId"] as? String) ?? (params["id"] as? String) ?? "model")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard configID.isEmpty || configID == "model" else {
            respondOutOfTurnError(
                method: "session/set_config_option",
                id: id,
                code: -32602,
                reason: "unknown_config_option",
                message: L10n.acpUnknownConfigOption(configID, locale: locale)
            )
            return
        }
        guard let model = configValue(params) else {
            respondOutOfTurnError(
                method: "session/set_config_option",
                id: id,
                code: -32602,
                reason: "missing_model_value",
                message: L10n.acpConfigOptionRequiresModelValue(locale: locale)
            )
            return
        }
        guard let sessionId = params["sessionId"] as? String, (try? sessions.getFresh(sessionId))?.deletionBlocked == false else {
            respondOutOfTurnError(
                method: "session/set_config_option",
                id: id,
                code: -32002,
                reason: "unknown_session",
                message: L10n.acpUnknownSession(locale: locale)
            )
            return
        }
        let inputs = loadModelCatalogInputs()
        guard let canonicalModel = resolveSwitchableCandidate(model, candidates: inputs.candidates) else {
            respondOutOfTurnError(
                method: "session/set_config_option",
                id: id,
                code: -32602,
                reason: "model_not_switchable",
                sessionId: sessionId,
                message: L10n.acpModelNotSwitchable(model, locale: locale)
            )
            return
        }
        let now = Date().timeIntervalSince1970
        switch sessions.mutate(sessionId, requireActive: true, { record in
            record.model = canonicalModel
            record.requestedModel = canonicalModel
            record.updatedAt = now
        }) {
        case .written, .unchanged:
            break
        case .notFound:
            respondOutOfTurnError(
                method: "session/set_config_option",
                id: id,
                code: -32002,
                reason: "unknown_session",
                message: L10n.acpUnknownSession(locale: locale)
            )
            return
        case .failed:
            respondOutOfTurnError(
                method: "session/set_config_option",
                id: id,
                code: -32603,
                reason: "session_persistence_failed",
                sessionId: sessionId,
                message: L10n.acpTurnFailed(locale: locale)
            )
            return
        }
        let state = modelCatalogState(selected: canonicalModel, inputs: inputs)
        transport.respond(id: id, result: ["configOptions": state.configOptions, "models": state.models])
    }

    private func setModel(id: Any, params: [String: Any]) {
        guard let model = configValue(params) else {
            respondOutOfTurnError(
                method: "session/set_model",
                id: id,
                code: -32602,
                reason: "missing_model_id",
                message: L10n.acpModelIDRequired(locale: locale)
            )
            return
        }
        guard let sessionId = params["sessionId"] as? String, (try? sessions.getFresh(sessionId))?.deletionBlocked == false else {
            respondOutOfTurnError(
                method: "session/set_model",
                id: id,
                code: -32002,
                reason: "unknown_session",
                message: L10n.acpUnknownSession(locale: locale)
            )
            return
        }
        let inputs = loadModelCatalogInputs()
        guard let canonicalModel = resolveSwitchableCandidate(model, candidates: inputs.candidates) else {
            respondOutOfTurnError(
                method: "session/set_model",
                id: id,
                code: -32602,
                reason: "model_not_switchable",
                sessionId: sessionId,
                message: L10n.acpModelNotSwitchable(model, locale: locale)
            )
            return
        }
        let now = Date().timeIntervalSince1970
        switch sessions.mutate(sessionId, requireActive: true, { record in
            record.model = canonicalModel
            record.requestedModel = canonicalModel
            record.updatedAt = now
        }) {
        case .written, .unchanged:
            transport.respond(id: id, result: [:])
        case .notFound:
            respondOutOfTurnError(
                method: "session/set_model",
                id: id,
                code: -32002,
                reason: "unknown_session",
                message: L10n.acpUnknownSession(locale: locale)
            )
        case .failed:
            respondOutOfTurnError(
                method: "session/set_model",
                id: id,
                code: -32603,
                reason: "session_persistence_failed",
                sessionId: sessionId,
                message: L10n.acpTurnFailed(locale: locale)
            )
        }
    }

    private struct ModelCatalogInputs {
        let liveCurrent: String?
        let pickerModels: [String]
        let badgeModels: [String]
        let candidates: [String]
    }

    /// Single per-RPC snapshot of the live AX model and authoritative switchable catalog so one
    /// RPC does not re-read AX or re-probe the picker for each derived value.
    private func loadModelCatalogInputs(allowProbe: Bool = true) -> ModelCatalogInputs {
        let env = runtimeEnvironment
        let usesEnv = ModelCatalog.configuredModels(environment: env) != nil
        let pickerModels = usesEnv ? [] : availablePickerModels(allowProbe: allowProbe)
        let liveCurrent = driver.currentModelName().map(ModelNameNormalizer.normalizeRaw)
        let badgeModels = (usesEnv || !pickerModels.isEmpty) ? [] : ModelCatalog.badgeModelNames(environment: env)
        let candidates = ModelCatalog.availableNames(
            current: liveCurrent,
            pickerModels: pickerModels,
            badgeModels: badgeModels,
            environment: env
        )
        return ModelCatalogInputs(
            liveCurrent: liveCurrent,
            pickerModels: pickerModels,
            badgeModels: badgeModels,
            candidates: candidates
        )
    }

    private func resolveSwitchableCandidate(_ requested: String, candidates: [String]) -> String? {
        guard ModelCatalog.shouldDriveModelPicker(requested) else { return nil }
        return candidates.first { $0.caseInsensitiveCompare(requested) == .orderedSame }
    }

    private func availablePickerModels(allowProbe: Bool = true) -> [String] {
        guard allowProbe else {
            return driver.pickerModelNames(allowProbe: false)
        }
        lock.lock()
        let idle = (runningSessionId == nil)
        lock.unlock()
        return driver.pickerModelNames(allowProbe: idle)
    }

    private func configValue(_ params: [String: Any]) -> String? {
        let raw = (params["value"] as? String) ?? (params["modelId"] as? String) ?? (params["model"] as? String)
        let normalized = ModelNameNormalizer.normalizeRaw(raw ?? "")
        return normalized.isEmpty ? nil : normalized
    }

    private func preferredModel(requested: String, liveCurrent: String?, candidates: [String]) -> String {
        let trimmed = ModelNameNormalizer.normalizeRaw(requested)
        if !trimmed.isEmpty {
            if ModelNameNormalizer.isAuto(trimmed) { return trimmed }
            if let match = candidates.first(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                return match
            }
        }
        if let live = liveCurrent, ModelNameNormalizer.isObservedModel(live) {
            return live
        }
        if let firstAvailable = candidates.first {
            return firstAvailable
        }
        return ModelNameNormalizer.defaultPlaceholder
    }

    private func resolveResumedObservedModel(
        record: SessionRecord,
        liveCurrent: String?,
        candidates: [String]
    ) -> String {
        func isAcceptable(_ name: String) -> Bool {
            guard ModelNameNormalizer.isObservedModel(name) else { return false }
            if ModelNameNormalizer.isAuto(name) { return true }
            if let liveCurrent, liveCurrent.caseInsensitiveCompare(name) == .orderedSame { return true }
            return candidates.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
        }
        let chatUUID = record.chatUUID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !chatUUID.isEmpty,
           let chatLatest = driver.latestModelName(chatUUID: chatUUID).map(ModelNameNormalizer.normalizeRaw),
           isAcceptable(chatLatest)
        {
            return chatLatest
        }
        if let liveCurrent, isAcceptable(liveCurrent) {
            return liveCurrent
        }
        let stored = ModelNameNormalizer.normalizeRaw(record.model)
        if isAcceptable(stored) {
            return stored
        }
        if let firstAvailable = candidates.first {
            return firstAvailable
        }
        return ModelNameNormalizer.defaultPlaceholder
    }

    private func modelCatalogState(
        selected: String,
        inputs: ModelCatalogInputs
    ) -> (configOptions: [[String: Any]], models: [String: Any]) {
        return ModelCatalog.state(
            selected: selected,
            pickerModels: inputs.pickerModels,
            badgeModels: inputs.badgeModels,
            liveCurrent: inputs.liveCurrent,
            environment: runtimeEnvironment
        )
    }

    private func sessionResult(
        _ record: SessionRecord,
        includeID: Bool,
        state: (configOptions: [[String: Any]], models: [String: Any])
    ) -> [String: Any] {
        var result: [String: Any] = [
            "configOptions": state.configOptions,
            "models": state.models,
        ]
        if includeID {
            result["sessionId"] = record.sessionId
        }
        return result
    }

    private func respondTurnIsolationBlocked(method: String, id: Any, sessionId: String) {
        transport.respondError(id: id, code: -32603, message: L10n.acpTurnFailed(locale: locale),
                               data: ["code": "UNSETTLED_TURN", "stopConfirmed": false])
    }

    private func respondTurnIsolationSidecarUnreadable(method: String, id: Any, sessionId: String) {
        StderrLog.write("\(method) rejected reason=recovery_sidecar_unreadable sessionId=\(sessionId)")
        transport.respondError(
            id: id,
            code: -32603,
            message: L10n.acpTurnFailed(locale: locale),
            data: ["code": "RECOVERY_SIDECAR_UNREADABLE", "stopConfirmed": false]
        )
    }

    private func respondTurnAlreadyInProgress(method: String, id: Any, sessionId: String) {
        respondOutOfTurnError(
            method: method,
            id: id,
            code: -32603,
            reason: "turn_already_in_progress",
            sessionId: sessionId,
            message: L10n.acpTurnAlreadyInProgress(locale: locale)
        )
    }

    private static let sessionListISO8601Formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()

    private static func sessionListISO8601(_ unixSeconds: Double) -> String {
        sessionListISO8601Formatter.string(from: Date(timeIntervalSince1970: unixSeconds))
    }

    private func respondSessionLeaseFailed(method: String, id: Any, sessionId: String, errno err: Int32) {
        StderrLog.write("\(method) error code=-32603 reason=session_lease_failed sessionId=\(sessionId) errno=\(err)")
        transport.respondError(id: id, code: -32603, message: L10n.acpTurnFailed(locale: locale))
    }

    private func startPrompt(id: Any, params: [String: Any]) {
        guard let sessionId = params["sessionId"] as? String else {
            respondOutOfTurnError(
                method: "session/prompt",
                id: id,
                code: -32002,
                reason: "unknown_session",
                message: L10n.acpUnknownSession(locale: locale)
            )
            return
        }
        if transport.outputClosed {
            StderrLog.write("session/prompt rejected reason=transport_closed sessionId=\(sessionId)")
            return
        }

        lock.lock()
        let locallyBusy = active[sessionId] != nil || pendingCloseSessions.contains(sessionId)
        lock.unlock()
        if locallyBusy {
            respondTurnAlreadyInProgress(method: "session/prompt", id: id, sessionId: sessionId)
            return
        }

        // Reuse self-held fallback leases for persistence retry before acquiring a new flock fd.
        lock.lock()
        let hasSelfIsolationFallback = isolationLeaseFallback[sessionId] != nil
        lock.unlock()
        if hasSelfIsolationFallback {
            retryIsolationPersistence(sessionId)
            lock.lock()
            let stillHeld = isolationLeaseFallback[sessionId] != nil
            lock.unlock()
            if stillHeld {
                respondTurnIsolationBlocked(method: "session/prompt", id: id, sessionId: sessionId)
                return
            }
        }

        let leaseResult = SessionTurnLease.tryAcquire(directory: sessions.directory, sessionId: sessionId)
        var acquiredLease: SessionTurnLease?
        defer {
            if let acquiredLease { acquiredLease.release() }
        }
        switch leaseResult {
        case .acquired(let lease):
            acquiredLease = lease
        case .busy:
            respondTurnAlreadyInProgress(method: "session/prompt", id: id, sessionId: sessionId)
            return
        case .failed(let err):
            respondSessionLeaseFailed(method: "session/prompt", id: id, sessionId: sessionId, errno: err)
            return
        }

        var record: SessionRecord
        do {
            guard let fresh = try sessions.getFresh(sessionId) else {
                respondOutOfTurnError(
                    method: "session/prompt",
                    id: id,
                    code: -32002,
                    reason: "unknown_session",
                    message: L10n.acpUnknownSession(locale: locale)
                )
                return
            }
            guard !fresh.deletionBlocked else {
                respondOutOfTurnError(method: "session/prompt", id: id, code: -32002,
                    reason: "deletion_pending", sessionId: sessionId, message: "deletion_pending")
                return
            }
            switch recoverUnresolvedLocalChatBinding(sessionId: sessionId) {
            case .none:
                record = fresh
            case .reconciled:
                guard let reconciled = try sessions.getFresh(sessionId) else {
                    respondOutOfTurnError(
                        method: "session/prompt",
                        id: id,
                        code: -32002,
                        reason: "unknown_session",
                        message: L10n.acpUnknownSession(locale: locale)
                    )
                    return
                }
                record = reconciled
            case .conflictingBinding, .missingRow, .persistenceFailed:
                respondOutOfTurnError(
                    method: "session/prompt",
                    id: id,
                    code: -32603,
                    reason: "session_persistence_failed",
                    sessionId: sessionId,
                    message: L10n.acpTurnFailed(locale: locale)
                )
                return
            }
        } catch {
            respondSessionLeaseFailed(method: "session/prompt", id: id, sessionId: sessionId, errno: EIO)
            return
        }

        let promptSidecarLoad = pendingIsolationRecovery.loadResult()
        switch promptSidecarLoad {
        case .unreadable:
            respondTurnIsolationSidecarUnreadable(method: "session/prompt", id: id, sessionId: sessionId)
            return
        case .loaded(let sidecarEntries):
            for entry in sidecarEntries {
                _ = promoteSidecarMarkerToRegistry(
                    sessionId: entry.sessionId,
                    marker: entry.marker,
                    alreadyHeldSessionID: sessionId
                )
            }
        case .missing:
            break
        }

        var admissionGroupLeases: [(sessionId: String, lease: SessionTurnLease)] = []
        do {
            let rows = try sessions.allFreshStrict()
            let aliases = TurnIsolationCoordinator.aliasSet(for: record, driver: driver)
            let sidecarFallback = mergedIsolationFallback(from: promptSidecarLoad) ?? [:]
            let groupIDs = TurnIsolationCoordinator.groupSessionIDsIncludingSidecar(
                rows: rows,
                sessionId: sessionId,
                aliases: aliases,
                fallbackBySession: sidecarFallback
            )
            let siblingIDs = groupIDs.filter { $0 != sessionId }
            switch TurnIsolationCoordinator.acquireGroupLeases(
                directory: sessions.directory,
                sessionIDs: siblingIDs
            ) {
            case .acquired(let leases):
                admissionGroupLeases = []
                admissionGroupLeases.reserveCapacity(siblingIDs.count)
                for index in siblingIDs.indices {
                    admissionGroupLeases.append((sessionId: siblingIDs[index], lease: leases[index]))
                }
            case .busy:
                respondTurnAlreadyInProgress(method: "session/prompt", id: id, sessionId: sessionId)
                return
            }
        } catch {
            respondSessionLeaseFailed(method: "session/prompt", id: id, sessionId: sessionId, errno: EIO)
            return
        }
        retryIsolationPersistence(sessionId)
        if unsettledTurnFallbackMarkers()[sessionId] != nil {
            respondTurnIsolationBlocked(method: "session/prompt", id: id, sessionId: sessionId)
            return
        }
        // Local references release on early return. ActiveTurn owns them across queueing and delivery.
        // Terminal verification can wait for the driver or Keychain. Run it on
        // turnQueue only, after cancellation and close can find the queued entry.
        let parsed = AcpCodec.parsePrompt(params["prompt"], locale: locale)
        if !parsed.imageErrors.isEmpty {
            StderrLog.write("prompt_image_rejected count=\(parsed.imageErrors.count)")
            transport.respondError(id: id, code: -32602, message: parsed.imageErrors.joined(separator: L10n.acpListSeparator(locale: locale)))
            return
        }
        if parsed.text.isEmpty && parsed.images.isEmpty {
            if !parsed.unhandledBlocks.isEmpty {
                logUnhandledPromptBlocks(parsed.unhandledBlocks)
                let types = uniqueBlockTypes(parsed.unhandledBlocks).joined(separator: ", ")
                transport.respondError(
                    id: id,
                    code: -32602,
                    message: L10n.acpUnsupportedPromptBlockTypes(types, locale: locale)
                )
                return
            }
            respondOutOfTurnError(
                method: "session/prompt",
                id: id,
                code: -32602,
                reason: "empty_prompt",
                sessionId: sessionId,
                message: L10n.acpEmptyPrompt(locale: locale)
            )
            return
        }
        var text = parsed.text
        if !parsed.unhandledBlocks.isEmpty {
            let placeholder = PromptInputImageStore.unhandledPromptPlaceholder(for: parsed.unhandledBlocks)
            if !placeholder.isEmpty {
                text = text.isEmpty ? placeholder : "\(text)\n\n\(placeholder)"
            }
        }
        let ready: SessionRecord
        switch prepareSessionIdentityForPrompt(
            sessionId: sessionId,
            fallback: record,
            params: params,
            promptText: text
        ) {
        case .ready(let readyRecord):
            ready = readyRecord
        case .persistenceFailed:
            respondOutOfTurnError(
                method: "session/prompt",
                id: id,
                code: -32603,
                reason: "session_persistence_failed",
                sessionId: sessionId,
                message: L10n.acpTurnFailed(locale: locale)
            )
            return
        case .unknownSession:
            respondOutOfTurnError(
                method: "session/prompt",
                id: id,
                code: -32002,
                reason: "unknown_session",
                message: L10n.acpUnknownSession(locale: locale)
            )
            return
        }
        let turnAdapter = adapterForSession(params: params, prompt: text, record: ready)
        let control = TurnControl()
        let admission = ActiveTurn(control: control, lease: acquiredLease!)
        admission.siblings = admissionGroupLeases
        acquiredLease = nil

        lock.lock()
        if transport.outputClosed {
            lock.unlock()
            StderrLog.write("session/prompt rejected reason=transport_closed sessionId=\(sessionId)")
            return
        }
        if active[sessionId] != nil || pendingCloseSessions.contains(sessionId) {
            lock.unlock()
            respondTurnAlreadyInProgress(method: "session/prompt", id: id, sessionId: sessionId)
            return
        }
        active[sessionId] = admission
        lock.unlock()

        var dispatched = false
        var attachments: [PromptAttachment] = []
        defer {
            if !dispatched {
                promptInputImageStore.cleanup(attachments)
                lock.lock()
                if let entry = active[sessionId], entry.control === control {
                    if !entry.closeOwnsLease {
                        entry.lease.release()
                    }
                    active[sessionId] = nil
                }
                lock.unlock()
            }
        }
        if !parsed.images.isEmpty {
            do {
                attachments = try promptInputImageStore.materialize(parsed.images)
            } catch {
                respondOutOfTurnError(
                    method: "session/prompt",
                    id: id,
                    code: -32602,
                    reason: "image_materialize_failed",
                    sessionId: sessionId,
                    message: L10n.acpProcessInputImageFailed(L10n.Errors.render(error, locale: locale), locale: locale)
                )
                return
            }
        }
        lock.lock()
        guard let entry = active[sessionId],
              entry.control === control,
              entry.phase == .queued,
              !transport.outputClosed
        else {
            lock.unlock()
            return
        }
        entry.promptRPCId = id
        entry.promptText = text
        entry.promptAdapter = turnAdapter
        entry.promptAttachments = attachments
        entry.promptUnhandledBlocks = parsed.unhandledBlocks
        dispatched = true
        lock.unlock()
        turnQueue.async { [weak self] in
            guard let self else { return }
            var stagedAttachments: [PromptAttachment] = []
            defer { promptInputImageStore.cleanup(stagedAttachments) }
            self.lock.lock()
            guard let entry = self.active[sessionId],
                  entry.control === control,
                  entry.phase == .queued
            else {
                self.lock.unlock()
                return
            }
            entry.phase = .running
            let promptRPCId = entry.promptRPCId ?? id
            let turnText = entry.promptText
            let turnAdapterQueued = entry.promptAdapter ?? self.currentAdapter()
            stagedAttachments = entry.promptAttachments
            let unhandledBlocks = entry.promptUnhandledBlocks
            self.lock.unlock()
            let outcome = self.runTurn(
                record: ready,
                text: turnText,
                control: control,
                adapter: turnAdapterQueued,
                attachments: stagedAttachments,
                unhandledPromptBlocks: unhandledBlocks
            )
            let registered = self.registerTurnIsolationOutcome(
                sessionId: sessionId,
                outcome: outcome,
                control: control
            )
            self.deliver(registered, id: promptRPCId, sessionId: sessionId, control: control)
        }
    }

    private func uniqueBlockTypes(_ blocks: [UnhandledPromptBlock]) -> [String] {
        var seen: Set<String> = []
        var types: [String] = []
        for block in blocks {
            let safe = AcpCodec.sanitizeBlockType(block.type)
            if seen.insert(safe).inserted { types.append(safe) }
        }
        return types
    }

    private func logUnhandledPromptBlocks(_ blocks: [UnhandledPromptBlock]) {
        let types = uniqueBlockTypes(blocks).joined(separator: ",")
        let mimes = blocks.compactMap(\.mimeType).joined(separator: ",")
        let withData = blocks.filter(\.hasData).count
        let withURI = blocks.filter(\.hasURI).count
        let fields = "count=\(blocks.count) types=\(types) mimeTypes=\(mimes.isEmpty ? "-" : mimes) hasDataCount=\(withData) hasURICount=\(withURI)"
        let formatted = TurnLog.layerLine(layer: "acp", turnId: "-", obsSeq: 0, event: "unhandled_prompt_blocks", fields: fields)
        turnLog.event(formatted, dedupe: false)
        StderrLog.write(formatted)
    }

    private func deliver(_ outcome: TurnOutcome, id: Any, sessionId: String, control: TurnControl) {
        lock.lock()
        let trackedBeforeClear = (turnChatUUIDs[sessionId] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        lock.unlock()
        if !trackedBeforeClear.isEmpty,
           let existing = sessions.get(sessionId),
           existing.chatUUID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            let now = Date().timeIntervalSince1970
            switch sessions.mutate(sessionId, { record in
                if record.chatUUID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    record.chatUUID = trackedBeforeClear
                    record.updatedAt = now
                }
            }) {
            case .written, .unchanged, .notFound:
                break
            case .failed:
                StderrLog.write(
                    "deliver chatUUID backfill persistence failed sessionId=\(sessionId) trackedLen=\(trackedBeforeClear.count)"
                )
            }
        }
        lock.lock()
        let pendingRelease = releaseAfterTurn.remove(sessionId) != nil
        let hasPendingClose = pendingCloseSessions.contains(sessionId)
        let tracked = turnChatUUIDs.removeValue(forKey: sessionId) ?? ""
        if hasPendingClose, !tracked.isEmpty {
            closedTurnChatUUIDs[sessionId] = tracked
        }
        let maybeSent = outcome.errorData?["maybeSent"] as? Bool == true
        if maybeSent, !tracked.isEmpty {
            unresolvedLocalChatBindings[sessionId] = tracked
        }
        lock.unlock()
        if pendingRelease && !hasPendingClose {
            let chat = tracked.isEmpty ? (sessions.get(sessionId)?.chatUUID ?? "") : tracked
            if !chat.isEmpty {
                driver.releaseSession(chatUUID: chat)
            }
        }
        syncObservedModelAfterTurn(sessionId: sessionId, trackedChatUUID: tracked)
        lock.lock()
        var shouldFinalizeCloseInline = false
        if let entry = active[sessionId], entry.control === control {
            if isolationLeaseFallback[sessionId] != nil {
                shouldFinalizeCloseInline = entry.closeFinalizeInDeliver
            } else if entry.closeOwnsLease {
                closeHeldLeases[sessionId] = entry.lease
                if !entry.siblings.isEmpty {
                    closeHeldSiblingLeases[sessionId] = entry.siblings.map(\.lease)
                    let groupIDs = ([sessionId] + entry.siblings.map(\.sessionId)).sorted()
                    closeHeldGroupSnapshot[sessionId] = groupIDs
                }
                shouldFinalizeCloseInline = entry.closeFinalizeInDeliver
            } else {
                entry.lease.release()
            }
            active[sessionId] = nil
        }
        lock.unlock()
        let writeResult: FrameWriteResult
        if let reason = outcome.stopReason {
            writeResult = transport.respond(id: id, result: ["stopReason": reason])
        } else {
            writeResult = transport.respondError(
                id: id,
                code: -32603,
                message: outcome.failure ?? L10n.acpTurnFailed(locale: locale),
                data: outcome.errorData
            )
        }
        if writeResult != .complete {
            StderrLog.write("response_write_failed sessionId=\(sessionId) result=\(writeResult)")
            turnLog.layer("acp", turnId: "-", obsSeq: 0, event: "response_write_failed", fields: "sessionId=\(sessionId) result=\(writeResult)")
        }
        if shouldFinalizeCloseInline {
            defer {
                lock.lock()
                inFlightCloseCount -= 1
                lock.unlock()
                closeGroup.leave()
            }
            // Finalize the closed session immediately as its turn exits instead of queuing behind
            // unrelated prompts (e.g. a queued turn B waiting on user permission).
            let (closeOutcome, shouldTriggerSweep) = finalizeCloseSession(sessionId: sessionId)
            finishCloseResponses(sessionId: sessionId, cleanupOutcome: closeOutcome)
            if shouldTriggerSweep {
                deleteSweepTrigger?()
            }
        }
    }

    private func syncObservedModelAfterTurn(sessionId: String, trackedChatUUID: String) {
        let existing = sessions.get(sessionId)
        guard RuntimeConfig.cleaned(existing?.requestedModel) == nil else { return }
        let storedChat = existing?.chatUUID.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let chatUUID = storedChat.isEmpty ? trackedChatUUID.trimmingCharacters(in: .whitespacesAndNewlines) : storedChat
        guard !chatUUID.isEmpty else { return }
        guard let rawObserved = driver.latestModelName(chatUUID: chatUUID, allowFallback: false) else { return }
        let observed = ModelNameNormalizer.normalizeRaw(rawObserved)
        guard ModelNameNormalizer.isObservedModel(observed) else {
            return
        }
        if let existingModel = existing.map({ ModelNameNormalizer.normalizeRaw($0.model) }),
           !existingModel.isEmpty,
           existingModel.caseInsensitiveCompare(observed) == .orderedSame
        {
            return
        }
        let inputs = loadModelCatalogInputs(allowProbe: false)
        let allowedInCatalog = ModelNameNormalizer.isAuto(observed)
            || (inputs.liveCurrent.map { $0.caseInsensitiveCompare(observed) == .orderedSame } ?? false)
            || inputs.candidates.contains { $0.caseInsensitiveCompare(observed) == .orderedSame }
        guard allowedInCatalog else {
            return
        }
        let state = modelCatalogState(selected: observed, inputs: inputs)
        let sanitized = (state.models["currentModelId"] as? String) ?? observed
        var updated = false
        let now = Date().timeIntervalSince1970
        switch sessions.mutate(sessionId, { record in
            guard RuntimeConfig.cleaned(record.requestedModel) == nil else { return }
            let previous = ModelNameNormalizer.normalizeRaw(record.model)
            guard previous.caseInsensitiveCompare(sanitized) != .orderedSame else { return }
            record.model = sanitized
            record.updatedAt = now
            updated = true
        }) {
        case .written, .unchanged:
            break
        case .notFound, .failed:
            StderrLog.write("post-turn model sync persistence failed sessionId=\(sessionId)")
            return
        }
        guard updated else { return }
        transport.notify(
            method: "session/update",
            params: [
                "sessionId": sessionId,
                "update": [
                    "sessionUpdate": "config_option_update",
                    "configOptions": state.configOptions,
                ],
            ]
        )
    }

    private func setSessionTitle(id: Any, params: [String: Any]) {
        guard let sessionId = params["sessionId"] as? String, (try? sessions.getFresh(sessionId))?.deletionBlocked == false else {
            respondOutOfTurnError(
                method: "session/set_title",
                id: id,
                code: -32002,
                reason: "unknown_session",
                message: L10n.acpUnknownSession(locale: locale)
            )
            return
        }
        guard let raw = params["title"] as? String else {
            respondOutOfTurnError(
                method: "session/set_title",
                id: id,
                code: -32602,
                reason: "missing_title",
                sessionId: sessionId,
                message: L10n.acpSetTitleRequiresTitle(locale: locale)
            )
            return
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            respondOutOfTurnError(
                method: "session/set_title",
                id: id,
                code: -32602,
                reason: "empty_title",
                sessionId: sessionId,
                message: L10n.acpSetTitleRequiresTitle(locale: locale)
            )
            return
        }
        let previousTitle = sessions.get(sessionId)?.title
        switch sessions.mutate(sessionId, requireActive: true, { record in
            record.title = trimmed
            record.updatedAt = Date().timeIntervalSince1970
        }) {
        case .written, .unchanged:
            transport.respond(id: id, result: ["title": trimmed])
        case .notFound:
            respondOutOfTurnError(
                method: "session/set_title",
                id: id,
                code: -32002,
                reason: "unknown_session",
                message: L10n.acpUnknownSession(locale: locale)
            )
        case .failed:
            if let previousTitle {
                StderrLog.write(
                    "session/set_title persistence failed sessionId=\(sessionId) keeping title=\(previousTitle.count) chars"
                )
            } else {
                StderrLog.write("session/set_title persistence failed sessionId=\(sessionId)")
            }
            respondOutOfTurnError(
                method: "session/set_title",
                id: id,
                code: -32603,
                reason: "session_persistence_failed",
                sessionId: sessionId,
                message: L10n.acpTurnFailed(locale: locale)
            )
        }
    }

    private func rememberClient(_ params: [String: Any]) {
        let info = params["clientInfo"] as? [String: Any] ?? [:]
        let title = info["title"] as? String ?? ""
        let name = info["name"] as? String ?? ""
        let environment = runtimeEnvironment
        let forced = ClientAdapterRegistry.explicitOverride(environment: environment) != nil
        let pinned = ClientAdapterRegistry.isExplicitNonT3(title: title, name: name)
        let selected = ClientAdapterRegistry.select(
            clientTitle: title,
            clientName: name,
            environment: environment
        )
        lock.lock()
        clientTitle = title
        clientName = name
        adapterOverrideLocked = forced || pinned
        adapter = selected
        lock.unlock()
    }

    private func adapterForSession(
        params: [String: Any],
        prompt: String,
        record: SessionRecord? = nil
    ) -> ClientAdapter {
        let environment = runtimeEnvironment
        lock.lock()
        let processAdapter = adapter
        let overrideLocked = adapterOverrideLocked
        let title = clientTitle
        let name = clientName
        lock.unlock()
        if let restored = ClientAdapterRegistry.adapterForStoredInference(
            storedInferredId: record?.inferredAdapterId,
            processAdapter: processAdapter,
            overrideLocked: overrideLocked,
            environment: environment
        ) {
            return restored
        }
        if let scoped = ClientAdapterRegistry.sessionScopedAdapter(
            processAdapterID: processAdapter.id,
            environment: environment,
            params: params,
            prompt: prompt,
            overrideLocked: overrideLocked,
            clientTitle: title,
            clientName: name
        ) {
            return scoped
        }
        return processAdapter
    }

    private func applyIdentityBackfill(
        _ record: SessionRecord,
        params: [String: Any],
        promptText: String
    ) -> SessionRecord {
        var updated = record
        let detectedThreadId = RuntimeConfig.cleaned(
            ClientAdapterRegistry.threadID(environment: runtimeEnvironment, params: params)
        )
        guard record.threadId == nil, record.chatUUID.isEmpty, record.turnCount == 0,
              record.clientKind == nil || record.clientKind == .generic,
              let detectedThreadId else { return record }
        updated.threadId = detectedThreadId
        let inferred = adapterForSession(params: params, prompt: promptText, record: nil)
        updated.clientKind = SessionClientKind.classify(
            threadId: detectedThreadId,
            adapterId: inferred.id
        )
        updated.inferredAdapterId = inferred.id
        return updated
    }

    private enum PromptIdentityReadiness {
        case ready(SessionRecord)
        case unknownSession
        case persistenceFailed
    }

    private func prepareSessionIdentityForPrompt(
        sessionId: String,
        fallback: SessionRecord,
        params: [String: Any],
        promptText: String
    ) -> PromptIdentityReadiness {
        let current = sessions.get(sessionId) ?? fallback
        var updated = applyIdentityBackfill(current, params: params, promptText: promptText)
        lock.lock()
        let scoped = ClientAdapterRegistry.sessionScopedAdapter(
            processAdapterID: adapter.id,
            environment: runtimeEnvironment,
            params: params,
            prompt: promptText,
            overrideLocked: adapterOverrideLocked,
            clientTitle: clientTitle,
            clientName: clientName
        )
        lock.unlock()
        if let promoted = ClientAdapterRegistry.promoteInferredAdapterId(
            current: updated.inferredAdapterId,
            scoped: scoped
        ) {
            updated.inferredAdapterId = promoted
        }
        guard updated.threadId != current.threadId
            || updated.clientKind != current.clientKind
            || updated.inferredAdapterId != current.inferredAdapterId else {
            return .ready(current)
        }
        switch sessions.mutate(sessionId, requireActive: true, { record in
            guard record == current else { return }
            record = updated
        }) {
        case .written, .unchanged:
            do {
                guard let fresh = try sessions.getFresh(sessionId) else {
                    return .unknownSession
                }
                return .ready(fresh)
            } catch {
                StderrLog.write(
                    "prompt identity backfill reload failed sessionId=\(sessionId) reason=store_read"
                )
                return .persistenceFailed
            }
        case .notFound:
            return .unknownSession
        case .failed:
            StderrLog.write(
                "prompt identity backfill persistence failed sessionId=\(sessionId) reason=store_write"
            )
            return .persistenceFailed
        }
    }

    func currentAdapter() -> ClientAdapter {
        lock.lock()
        defer { lock.unlock() }
        return adapter
    }

    @discardableResult
    private func cancel(_ params: [String: Any]) -> Bool {
        guard let sessionId = params["sessionId"] as? String else { return false }
        lock.lock()
        if let entry = active[sessionId], entry.phase == .queued {
            let promptRPCId = entry.promptRPCId
            let lease = entry.lease
            let siblings = entry.siblings
            let attachments = entry.promptAttachments
            let closeOwnsLease = entry.closeOwnsLease
            let pendingClose = pendingCloseSessions.contains(sessionId)
            if closeOwnsLease {
                closeHeldLeases[sessionId] = lease
                if !siblings.isEmpty {
                    closeHeldSiblingLeases[sessionId] = siblings.map(\.lease)
                    let groupIDs = ([sessionId] + siblings.map(\.sessionId)).sorted()
                    closeHeldGroupSnapshot[sessionId] = groupIDs
                }
            }
            active.removeValue(forKey: sessionId)
            lock.unlock()
            promptInputImageStore.cleanup(attachments)
            if !closeOwnsLease {
                for sibling in siblings.reversed() {
                    sibling.lease.release()
                }
                lease.release()
            }
            if let promptRPCId {
                transport.respond(id: promptRPCId, result: ["stopReason": "cancelled"])
            }
            if pendingClose {
                reevaluateCloseAfterQueuedTurnRemoved(sessionId: sessionId)
            }
            return true
        }
        let control = active[sessionId]?.control
        lock.unlock()
        control?.cancel()
        return false
    }

    private func handleSessionClose(id: Any?, params: [String: Any]) {
        guard let sessionId = params["sessionId"] as? String,
              !sessionId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            if let id { transport.respond(id: id, result: [:]) }
            return
        }

        lock.lock()
        if let id {
            pendingCloseResponseIDs[sessionId, default: []].append(id)
        }
        if pendingCloseSessions.contains(sessionId) {
            lock.unlock()
            return
        }
        let activeEntry = active[sessionId]
        if activeEntry != nil {
            let finalizeInDeliver = (activeEntry?.phase == .running)
            activeEntry?.closeOwnsLease = true
            activeEntry?.closeFinalizeInDeliver = finalizeInDeliver
            if finalizeInDeliver {
                // Register in closeGroup immediately so EOF drain waits for inline close in deliver.
                closeGroup.enter()
                inFlightCloseCount += 1
            }
            releaseAfterTurn.insert(sessionId)
            pendingCloseSessions.insert(sessionId)
            let tracked = closedTurnChatUUIDs[sessionId] ?? turnChatUUIDs[sessionId] ?? ""
            if !tracked.isEmpty {
                closedTurnChatUUIDs[sessionId] = tracked
            }
            lock.unlock()
            let removedQueued = cancel(params)
            if !removedQueued && !finalizeInDeliver {
                enqueueCloseCleanup(sessionId: sessionId)
            }
            return
        }
        lock.unlock()

        cancel(params)
        retryIsolationPersistence(sessionId)

        let leaseResult = SessionTurnLease.tryAcquire(directory: sessions.directory, sessionId: sessionId)
        switch leaseResult {
        case .busy:
            if let id {
                respondTurnAlreadyInProgress(method: "session/close", id: id, sessionId: sessionId)
            } else {
                StderrLog.write("session/close skipped reason=turn_already_in_progress sessionId=\(sessionId)")
            }
            lock.lock()
            pendingCloseResponseIDs.removeValue(forKey: sessionId)
            lock.unlock()
            return
        case .failed(let err):
            if let id {
                respondSessionLeaseFailed(method: "session/close", id: id, sessionId: sessionId, errno: err)
            } else {
                StderrLog.write("session/close skipped reason=session_lease_failed sessionId=\(sessionId) errno=\(err)")
            }
            lock.lock()
            pendingCloseResponseIDs.removeValue(forKey: sessionId)
            lock.unlock()
            return
        case .acquired(let lease):
            lock.lock()
            closeHeldLeases[sessionId] = lease
            pendingCloseSessions.insert(sessionId)
            lock.unlock()
            let idleSidecarLoad = pendingIsolationRecovery.loadResult()
            if case .unreadable = idleSidecarLoad {
                finishCloseResponses(sessionId: sessionId, cleanupOutcome: .sessionReadFailed)
                return
            }
            if let blocked = closeRecoveryOutcome(sessionId: sessionId) {
                finishCloseResponses(sessionId: sessionId, cleanupOutcome: blocked)
                return
            }
            switch closeTarget(sessionId: sessionId) {
            case .failure(let outcome):
                finishCloseResponses(sessionId: sessionId, cleanupOutcome: outcome)
            case .success(let target):
                switch acquireCloseSiblingLeases(
                    sessionId: sessionId,
                    chatUUID: target.chatUUID,
                    sidecarLoad: idleSidecarLoad
                ) {
                case .acquired:
                    _ = performIdleCloseFastPath(sessionId: sessionId, target: target)
                case .unreadable:
                    finishCloseResponses(sessionId: sessionId, cleanupOutcome: .sessionReadFailed)
                case .busy:
                    finishCloseResponses(sessionId: sessionId, cleanupOutcome: .persistenceFailed)
                }
            }
            return
        }
    }

    private enum CloseCleanupOutcome {
        case success
        case sessionReadFailed
        case persistenceFailed
    }

    private enum CloseTargetResult {
        case success(CloseTargetSnapshot)
        case failure(CloseCleanupOutcome)
    }

    private struct CloseTargetSnapshot {
        var record: SessionRecord?
        var chatUUID: String
        var policy: DeleteOnClosePolicy
        var shouldDelete: Bool
    }

    private struct CloseDecision {
        var outcome: CloseCleanupOutcome
        var releaseChatUUID: String?
        var triggerSweep: Bool
        var markPendingDeleteFailedChatUUID: String?
    }

    private func reevaluateCloseAfterQueuedTurnRemoved(sessionId: String) {
        lock.lock()
        let hasPending = pendingCloseSessions.contains(sessionId)
        let stillActive = active[sessionId] != nil
        lock.unlock()
        guard hasPending, !stillActive else { return }

        let idleSidecarLoad = pendingIsolationRecovery.loadResult()
        if case .unreadable = idleSidecarLoad {
            finishCloseResponses(sessionId: sessionId, cleanupOutcome: .sessionReadFailed)
            return
        }
        if let blocked = closeRecoveryOutcome(sessionId: sessionId) {
            finishCloseResponses(sessionId: sessionId, cleanupOutcome: blocked)
            return
        }
        switch closeTarget(sessionId: sessionId) {
        case .failure(let outcome):
            finishCloseResponses(sessionId: sessionId, cleanupOutcome: outcome)
        case .success(let target):
            switch acquireCloseSiblingLeases(
                sessionId: sessionId,
                chatUUID: target.chatUUID,
                sidecarLoad: idleSidecarLoad
            ) {
            case .acquired:
                _ = performIdleCloseFastPath(sessionId: sessionId, target: target)
            case .unreadable:
                finishCloseResponses(sessionId: sessionId, cleanupOutcome: .sessionReadFailed)
            case .busy:
                finishCloseResponses(sessionId: sessionId, cleanupOutcome: .persistenceFailed)
            }
        }
    }

    private enum UnresolvedLocalChatBindingRecovery {
        case none
        case reconciled
        case conflictingBinding
        case missingRow
        case persistenceFailed
    }

    @discardableResult
    private func recoverUnresolvedLocalChatBinding(sessionId: String) -> UnresolvedLocalChatBindingRecovery {
        lock.lock()
        let local = (unresolvedLocalChatBindings[sessionId] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        lock.unlock()
        guard !local.isEmpty else { return .none }

        var conflict = false
        let writeResult = sessions.mutate(sessionId) { record in
            let stored = record.chatUUID.trimmingCharacters(in: .whitespacesAndNewlines)
            if stored.isEmpty {
                record.chatUUID = local
                record.updatedAt = Date().timeIntervalSince1970
            } else if !ChatIDNormalizer.idsMatch(stored, local) {
                conflict = true
            }
        }
        if conflict {
            StderrLog.write(
                "unresolved local chat binding conflicts with store sessionId=\(sessionId) localLen=\(local.count)"
            )
            return .conflictingBinding
        }
        switch writeResult {
        case .notFound:
            StderrLog.write("unresolved local chat binding row missing sessionId=\(sessionId)")
            return .missingRow
        case .failed:
            StderrLog.write("unresolved local chat binding persistence failed sessionId=\(sessionId)")
            return .persistenceFailed
        case .written, .unchanged:
            lock.lock()
            unresolvedLocalChatBindings.removeValue(forKey: sessionId)
            lock.unlock()
            return .reconciled
        }
    }

    private func closeRecoveryOutcome(sessionId: String) -> CloseCleanupOutcome? {
        switch recoverUnresolvedLocalChatBinding(sessionId: sessionId) {
        case .none, .reconciled:
            return nil
        case .conflictingBinding, .missingRow:
            return .sessionReadFailed
        case .persistenceFailed:
            return .persistenceFailed
        }
    }

    private func closeDecision(
        sessionId: String,
        target: CloseTargetSnapshot,
        sidecarLoad: PendingTurnIsolationStore.LoadResult,
        emptyShellRemoveLogLabel: String
    ) -> CloseDecision {
        if let blocked = closeRecoveryOutcome(sessionId: sessionId) {
            return CloseDecision(
                outcome: blocked, releaseChatUUID: nil, triggerSweep: false, markPendingDeleteFailedChatUUID: nil
            )
        }
        if case .unreadable = sidecarLoad {
            return CloseDecision(
                outcome: .sessionReadFailed, releaseChatUUID: nil, triggerSweep: false,
                markPendingDeleteFailedChatUUID: nil
            )
        }
        let chatUUID = target.chatUUID.trimmingCharacters(in: .whitespacesAndNewlines)
        let isolationChat = chatUUID
        guard closeGroupStillMatches(sessionId: sessionId, chatUUID: isolationChat, sidecarLoad: sidecarLoad) else {
            return CloseDecision(
                outcome: .persistenceFailed, releaseChatUUID: nil, triggerSweep: false,
                markPendingDeleteFailedChatUUID: nil
            )
        }
        switch destructiveCloseCheck(sessionId: sessionId, chatUUID: isolationChat, sidecarLoad: sidecarLoad) {
        case .unreadable:
            return CloseDecision(
                outcome: .sessionReadFailed, releaseChatUUID: nil, triggerSweep: false,
                markPendingDeleteFailedChatUUID: nil
            )
        case .blocked:
            return CloseDecision(outcome: .success, releaseChatUUID: nil, triggerSweep: false, markPendingDeleteFailedChatUUID: nil)
        case .clear:
            break
        }
        if chatUUID.isEmpty {
            switch sessions.remove(sessionId) {
            case .written, .unchanged, .notFound:
                return CloseDecision(
                    outcome: .success, releaseChatUUID: nil, triggerSweep: false, markPendingDeleteFailedChatUUID: nil
                )
            case .failed:
                StderrLog.write("\(emptyShellRemoveLogLabel) sessionId=\(sessionId)")
                return CloseDecision(
                    outcome: .persistenceFailed, releaseChatUUID: nil, triggerSweep: false,
                    markPendingDeleteFailedChatUUID: nil
                )
            }
        }
        var triggerSweep = false
        if target.shouldDelete {
            if target.record != nil {
                if case .persistenceFailed = markPendingDelete(
                    sessionId: sessionId,
                    chatUUID: chatUUID,
                    policy: target.policy,
                    sidecarLoad: sidecarLoad
                ) {
                    return CloseDecision(
                        outcome: .persistenceFailed, releaseChatUUID: nil, triggerSweep: false,
                        markPendingDeleteFailedChatUUID: chatUUID
                    )
                }
                triggerSweep = true
            }
        } else if target.policy == .off && target.record?.isDelegated == true {
            if case .persistenceFailed = markPendingCleanup(sessionId: sessionId, chatUUID: chatUUID) {
                return CloseDecision(
                    outcome: .persistenceFailed, releaseChatUUID: nil, triggerSweep: false,
                    markPendingDeleteFailedChatUUID: nil
                )
            }
        }
        return CloseDecision(
            outcome: .success, releaseChatUUID: chatUUID, triggerSweep: triggerSweep,
            markPendingDeleteFailedChatUUID: nil
        )
    }

    @discardableResult
    private func performIdleCloseFastPath(
        sessionId: String,
        target: CloseTargetSnapshot
    ) -> CloseCleanupOutcome {
        let closeSidecarLoad = pendingIsolationRecovery.loadResult()
        let decision = closeDecision(
            sessionId: sessionId,
            target: target,
            sidecarLoad: closeSidecarLoad,
            emptyShellRemoveLogLabel: "session/close idle fast-path remove failed"
        )
        guard decision.outcome == .success else {
            finishCloseResponses(sessionId: sessionId, cleanupOutcome: decision.outcome)
            return decision.outcome
        }
        if let chatUUID = decision.releaseChatUUID {
            turnQueue.async { [driver] in driver.releaseSession(chatUUID: chatUUID) }
        }
        finishCloseResponses(sessionId: sessionId, cleanupOutcome: .success)
        if decision.triggerSweep {
            // Trigger AFTER releasing closeHeldLeases so the detached sweeper can claim the session lease cleanly.
            deleteSweepTrigger?()
        }
        return .success
    }

    private func enqueueCloseCleanup(sessionId: String) {
        closeGroup.enter()
        lock.lock()
        inFlightCloseCount += 1
        lock.unlock()
        turnQueue.async {
            defer {
                self.lock.lock()
                self.inFlightCloseCount -= 1
                self.lock.unlock()
                self.closeGroup.leave()
            }
            let (outcome, shouldTriggerSweep) = self.finalizeCloseSession(sessionId: sessionId)
            self.finishCloseResponses(sessionId: sessionId, cleanupOutcome: outcome)
            if shouldTriggerSweep {
                self.deleteSweepTrigger?()
            }
        }
    }

    private func finishCloseResponses(sessionId: String, cleanupOutcome: CloseCleanupOutcome = .success) {
        lock.lock()
        pendingCloseSessions.remove(sessionId)
        releaseAfterTurn.remove(sessionId)
        closedTurnChatUUIDs.removeValue(forKey: sessionId)
        turnChatUUIDs.removeValue(forKey: sessionId)
        if cleanupOutcome == .success {
            unresolvedLocalChatBindings.removeValue(forKey: sessionId)
        }
        let lease = closeHeldLeases.removeValue(forKey: sessionId)
        let siblings = closeHeldSiblingLeases.removeValue(forKey: sessionId) ?? []
        closeHeldGroupSnapshot.removeValue(forKey: sessionId)
        let ids = pendingCloseResponseIDs.removeValue(forKey: sessionId) ?? []
        lease?.release()
        lock.unlock()
        for siblingLease in siblings.reversed() { siblingLease.release() }
        for responseID in ids {
            switch cleanupOutcome {
            case .success:
                transport.respond(id: responseID, result: [:])
            case .sessionReadFailed, .persistenceFailed:
                transport.respondError(
                    id: responseID,
                    code: -32603,
                    message: L10n.acpTurnFailed(locale: locale)
                )
            }
        }
    }

    private func closeTarget(sessionId: String) -> CloseTargetResult {
        lock.lock()
        let tracked = closedTurnChatUUIDs[sessionId] ?? turnChatUUIDs[sessionId] ?? ""
        let unresolved = unresolvedLocalChatBindings[sessionId] ?? ""
        lock.unlock()
        let record: SessionRecord?
        do {
            record = try sessions.getFresh(sessionId)
        } catch {
            StderrLog.write("session/close target read failed sessionId=\(sessionId)")
            return .failure(.sessionReadFailed)
        }
        let storedChatUUID = record?.chatUUID.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trackedClean = tracked.trimmingCharacters(in: .whitespacesAndNewlines)
        let unresolvedClean = unresolved.trimmingCharacters(in: .whitespacesAndNewlines)
        if !storedChatUUID.isEmpty,
           !unresolvedClean.isEmpty,
           !ChatIDNormalizer.idsMatch(storedChatUUID, unresolvedClean)
        {
            StderrLog.write("session/close unresolved chat binding conflicts with store sessionId=\(sessionId)")
            return .failure(.sessionReadFailed)
        }
        let chatUUID: String
        if !storedChatUUID.isEmpty {
            chatUUID = storedChatUUID
        } else if !trackedClean.isEmpty {
            chatUUID = trackedClean
        } else {
            chatUUID = unresolvedClean
        }
        let policy = deleteOnClosePolicy()
        let shouldDelete = record.map { policy.shouldDelete(record: $0) } ?? (policy == .all)
        return .success(CloseTargetSnapshot(
            record: record,
            chatUUID: chatUUID,
            policy: policy,
            shouldDelete: shouldDelete
        ))
    }

    private func deleteOnClosePolicy() -> DeleteOnClosePolicy {
        RuntimeConfig.deleteOnClosePolicy(environment: runtimeEnvironment) { [weak self] unknown in
            guard let self else { return }
            let key = unknown.lowercased()
            self.lock.lock()
            let shouldWarn = self.warnedUnknownDeletePolicies.insert(key).inserted
            self.lock.unlock()
            if shouldWarn {
                StderrLog.write(
                    "session/close: unknown GEMINI_TASK_ACP_DELETE_ON_CLOSE=\(unknown), falling back safely to off"
                )
            }
        }
    }

    @discardableResult
    private func markPendingCleanup(sessionId: String, chatUUID: String?) -> CloseCleanupOutcome {
        let now = Date().timeIntervalSince1970
        let cleanedChatUUID = chatUUID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var newlyMarked = false
        var isDelegated = false
        switch sessions.mutate(sessionId, { record in
            guard !record.deletionBlocked, record.isDelegated else { return }
            if record.chatUUID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               !cleanedChatUUID.isEmpty
            {
                record.chatUUID = cleanedChatUUID
            }
            if record.closedAt == nil {
                record.closedAt = now
                newlyMarked = true
            }
            isDelegated = record.isDelegated
        }) {
        case .written, .unchanged:
            break
        case .notFound:
            StderrLog.write("markPendingCleanup skipped missing sessionId=\(sessionId)")
            return .success
        case .failed:
            StderrLog.write("markPendingCleanup persistence failed sessionId=\(sessionId)")
            return .persistenceFailed
        }
        guard newlyMarked else { return .success }
        lock.lock()
        let shouldHint = !emittedPendingCleanupHint
        if shouldHint {
            emittedPendingCleanupHint = true
        }
        lock.unlock()
        if shouldHint {
            if isDelegated {
                StderrLog.write(
                    "session/close: delegated chat marked pending cleanup; run \(Product.name) gc-chats --apply to clean up"
                )
            } else {
                StderrLog.write(
                    "session/close: chat marked pending cleanup; run \(Product.name) gc-chats --all --apply to clean up"
                )
            }
        }
        return .success
    }

    private func markPendingDelete(
        sessionId: String,
        chatUUID: String?,
        policy: DeleteOnClosePolicy,
        sidecarLoad: PendingTurnIsolationStore.LoadResult
    ) -> CloseCleanupOutcome {
        let trimmedChat = chatUUID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard closeGroupStillMatches(sessionId: sessionId, chatUUID: trimmedChat, sidecarLoad: sidecarLoad) else {
            return .persistenceFailed
        }
        switch destructiveCloseCheck(sessionId: sessionId, chatUUID: trimmedChat, sidecarLoad: sidecarLoad) {
        case .unreadable:
            return .sessionReadFailed
        case .blocked:
            StderrLog.write("markPendingDelete blocked unsettled turn sessionId=\(sessionId)")
            return .persistenceFailed
        case .clear:
            break
        }
        let now = Date().timeIntervalSince1970
        let trimmed = chatUUID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let result = sessions.mutate(sessionId) { record in
            guard !record.deletionBlocked, policy.shouldDelete(record: record) else { return }
            if record.chatUUID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !trimmed.isEmpty {
                record.chatUUID = trimmed
            }
            if record.closedAt == nil {
                record.closedAt = now
            }
            record.pendingDeleteAt = now
            record.pendingDeleteAll = policy == .all ? true : nil
        }
        switch result {
        case .written, .unchanged:
            return .success
        case .notFound:
            StderrLog.write("markPendingDelete skipped missing sessionId=\(sessionId)")
            return .success
        case .failed:
            StderrLog.write("markPendingDelete persistence failed sessionId=\(sessionId)")
            return .persistenceFailed
        }
    }

    private func finalizeCloseSession(
        sessionId: String
    ) -> (outcome: CloseCleanupOutcome, triggerSweep: Bool) {
        lock.lock()
        let hadFallback = isolationLeaseFallback[sessionId] != nil
        lock.unlock()
        retryIsolationPersistence(sessionId)
        if hadFallback {
            lock.lock()
            let fallbackReleased = isolationLeaseFallback[sessionId] == nil
            let hasMainLease = closeHeldLeases[sessionId] != nil
            lock.unlock()
            if fallbackReleased && !hasMainLease {
                switch SessionTurnLease.tryAcquire(directory: sessions.directory, sessionId: sessionId) {
                case .acquired(let lease):
                    lock.lock()
                    closeHeldLeases[sessionId] = lease
                    lock.unlock()
                case .busy, .failed:
                    return (.persistenceFailed, false)
                }
            }
        }
        switch closeTarget(sessionId: sessionId) {
        case .failure(let outcome):
            return (outcome, false)
        case .success(let snapshot):
            if let blocked = closeRecoveryOutcome(sessionId: sessionId) {
                return (blocked, false)
            }
            let closeSidecarLoad = pendingIsolationRecovery.loadResult()
            if case .unreadable = closeSidecarLoad {
                return (.sessionReadFailed, false)
            }
            lock.lock()
            let hasSiblingLeases = closeHeldSiblingLeases[sessionId] != nil
            lock.unlock()
            if !hasSiblingLeases {
                let chatUUID = snapshot.chatUUID
                switch acquireCloseSiblingLeases(
                    sessionId: sessionId,
                    chatUUID: chatUUID,
                    sidecarLoad: closeSidecarLoad
                ) {
                case .acquired:
                    break
                case .unreadable:
                    return (.sessionReadFailed, false)
                case .busy:
                    return (.persistenceFailed, false)
                }
            }
            let decision = closeDecision(
                sessionId: sessionId,
                target: snapshot,
                sidecarLoad: closeSidecarLoad,
                emptyShellRemoveLogLabel: "session/close remove empty shell failed"
            )
            if let failedChat = decision.markPendingDeleteFailedChatUUID {
                StderrLog.write(
                    "session/close: markPendingDelete persistence failed sessionId=\(sessionId) chatUUID=\(failedChat)"
                )
            }
            guard decision.outcome == .success else {
                return (decision.outcome, false)
            }
            if let chatUUID = decision.releaseChatUUID {
                driver.releaseSession(chatUUID: chatUUID)
            }
            return (.success, decision.triggerSweep)
        }
    }
}

private enum TurnAdmissionPhase {
    case queued
    case running
}

private final class ActiveTurn {
    let control: TurnControl
    let lease: SessionTurnLease
    var siblings: [(sessionId: String, lease: SessionTurnLease)] = []
    var phase: TurnAdmissionPhase
    var closeOwnsLease = false
    var closeFinalizeInDeliver = false
    var promptRPCId: Any?
    var promptText = ""
    var promptAdapter: ClientAdapter?
    var promptAttachments: [PromptAttachment] = []
    var promptUnhandledBlocks: [UnhandledPromptBlock] = []

    init(control: TurnControl, lease: SessionTurnLease) {
        self.control = control
        self.lease = lease
        self.phase = .queued
    }
}

extension AcpSessionServer: TurnExecutionHost {
    typealias TurnOutcome = TurnExecutor.TurnOutcome

    // Keep the entire group leased until the failed write is durable.
    private func retryIsolationPersistence(_ sessionId: String) {
        lock.lock()
        let pending = active[sessionId] == nil ? unsettledTurnFallback[sessionId] : nil
        let leases = isolationLeaseFallback[sessionId]
        lock.unlock()
        guard let marker = pending, let leases else { return }
        defer { withExtendedLifetime(leases) {} }
        var matches = false
        let result = sessions.mutate(sessionId, requireActive: true) { row in
            guard row.chatUUID.isEmpty || row.chatUUID == marker.chatUUID,
                  row.unsettledTurn == nil || row.unsettledTurn == marker else { return }
            if row.chatUUID.isEmpty { row.chatUUID = marker.chatUUID }
            row.unsettledTurn = marker
            matches = true
        }
        guard matches, result == .written || result == .unchanged else { return }
        if pendingIsolationRecovery.clear(sessionId: sessionId, matching: marker) != true {
            StderrLog.write("pending turn sidecar clearance failed after retry sessionId=\(sessionId)")
        }
        lock.lock()
        if unsettledTurnFallback[sessionId] == marker {
            unsettledTurnFallback.removeValue(forKey: sessionId)
            isolationLeaseFallback.removeValue(forKey: sessionId)
            isolationLeaseFallbackSiblings.removeValue(forKey: sessionId)
        }
        lock.unlock()
    }

    func unsettledTurnFallbackMarkers() -> [String: UnsettledTurnMarker] {
        lock.lock()
        defer { lock.unlock() }
        return unsettledTurnFallback
    }

    func refreshUnsettledTurnClearance(sessionId: String, record: SessionRecord) {
        lock.lock()
        let leased = Set((active[sessionId]?.siblings.map(\.sessionId) ?? []) + [sessionId])
        lock.unlock()
        guard let rows = try? sessions.allFreshStrict() else { return }
        guard let fallback = mergedIsolationFallback() else { return }
        for member in rows where leased.contains(member.sessionId) {
            guard TurnIsolationCoordinator.effectiveMarker(on: member, fallback: fallback[member.sessionId]) != nil else {
                continue
            }
            let aliases = TurnIsolationCoordinator.aliasSet(for: member, driver: driver)
            let group = SessionRecord.group(rows, id: member.sessionId, aliases: aliases)
            guard group.allSatisfy({ leased.contains($0.sessionId) }) else { continue }
            TurnIsolationCoordinator.tryClearUnsettledIfTerminal(
                driver: driver,
                sessions: sessions,
                sessionId: member.sessionId,
                record: member,
                fallback: fallback[member.sessionId],
                recovery: pendingIsolationRecovery,
                clearFallback: { [weak self] marker in
                    self?.clearIsolationMemoryFallback(sessionId: member.sessionId, marker: marker)
                }
            )
        }
    }

    private func clearIsolationMemoryFallback(sessionId: String, marker: UnsettledTurnMarker) {
        lock.lock()
        defer { lock.unlock() }
        if unsettledTurnFallback[sessionId] == marker {
            unsettledTurnFallback.removeValue(forKey: sessionId)
            isolationLeaseFallback.removeValue(forKey: sessionId)
            isolationLeaseFallbackSiblings.removeValue(forKey: sessionId)
        }
    }

    func verifyTurnIsolationAdmission(record: SessionRecord) -> TurnIsolationAdmission {
        let sidecarLoad = pendingIsolationRecovery.loadResult()
        guard let fallback = mergedIsolationFallback(from: sidecarLoad) else {
            return .sidecarUnreadable
        }
        let rows: [SessionRecord]
        do {
            rows = try sessions.allFreshStrict()
        } catch {
            return .groupLeaseBusy
        }
        let aliases = TurnIsolationCoordinator.aliasSet(for: record, driver: driver)
        lock.lock()
        let held = active[record.sessionId]?.siblings.map(\.sessionId)
        lock.unlock()
        if let held {
            let expected = TurnIsolationCoordinator.groupSessionIDsIncludingSidecar(
                rows: rows,
                sessionId: record.sessionId,
                aliases: aliases,
                fallbackBySession: fallback
            )
            guard Set(expected) == Set(held + [record.sessionId]) else { return .groupLeaseBusy }
        }
        return TurnIsolationCoordinator.admissionStatus(
            sessionId: record.sessionId,
            record: record,
            rows: rows,
            fallbackBySession: fallback,
            aliases: aliases
        )
    }

    private func registerTurnIsolationOutcome(
        sessionId: String,
        outcome: TurnOutcome,
        control: TurnControl,
        allowDriverQuery: Bool = true
    ) -> TurnOutcome {
        lock.lock()
        let prefetchedBaseline = archivedIsolationBaselineBySession[sessionId]
        let tracked = (turnChatUUIDs[sessionId] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let storedChat = sessions.get(sessionId)?.chatUUID.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        lock.unlock()
        defer {
            lock.lock()
            archivedIsolationBaselineBySession.removeValue(forKey: sessionId)
            lock.unlock()
        }
        let chatUUID = tracked.isEmpty ? storedChat : tracked
        let sendAttempted = !chatUUID.isEmpty || outcome.errorData?["maybeSent"] as? Bool == true
        guard let kind = TurnIsolationCoordinator.registrationKind(
            outcome: outcome,
            evidence: control.lastStopEvidence(),
            sendAttempted: sendAttempted
        ) else { return outcome }
        let marker = TurnIsolationCoordinator.buildMarker(
            driver: driver,
            chatUUID: chatUUID,
            kind: kind,
            prefetchedBaseline: prefetchedBaseline,
            allowDriverQuery: allowDriverQuery
        )
        lock.lock()
        var fallback = unsettledTurnFallback
        lock.unlock()
        let persist = TurnIsolationCoordinator.persistUnsettled(
            sessions: sessions,
            sessionId: sessionId,
            marker: marker,
            memoryFallback: &fallback,
            recovery: pendingIsolationRecovery
        )
        lock.lock()
        unsettledTurnFallback[sessionId] = fallback[sessionId]
        if persist == .memoryOnly, let entry = active[sessionId] {
            isolationLeaseFallback[sessionId] = [entry.lease] + entry.siblings.map(\.lease)
            isolationLeaseFallbackSiblings[sessionId] = entry.siblings
        }
        lock.unlock()
        StderrLog.write(
            "unsettled_turn_registered sessionId=\(sessionId) kind=\(kind.rawValue) persist=\(persist == .written ? "disk" : "memory") chatLen=\(chatUUID.count)"
        )
        guard kind == .stopUnconfirmed || persist == .memoryOnly else { return outcome }
        var data = outcome.errorData ?? [:]
        if data["code"] == nil { data["code"] = "STOP_UNCONFIRMED" }
        data["stopConfirmed"] = false
        if persist == .memoryOnly { data["isolationPersisted"] = false }
        return .failure(outcome.failure ?? L10n.acpTurnFailed(locale: locale), data: data)
    }

    func beginTurnLifecycle(sessionId: String) {
        lock.lock()
        runningSessionId = sessionId
        lock.unlock()
    }

    func recordTurnChatUUID(sessionId: String, chatUUID: String) {
        lock.lock()
        turnChatUUIDs[sessionId] = chatUUID
        lock.unlock()
        snapshotIsolationBaseline(sessionId: sessionId, chatUUID: chatUUID)
    }

    func snapshotIsolationBaseline(sessionId: String, chatUUID: String) {
        let trimmed = chatUUID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let baseline = driver.unsettledTurnBaseline(chatUUID: trimmed) else { return }
        lock.lock()
        archivedIsolationBaselineBySession[sessionId] = baseline
        lock.unlock()
    }

    func completeTurnLifecycle(sessionId: String) -> (shouldRelease: Bool, trackedChatUUID: String) {
        lock.lock()
        if runningSessionId == sessionId {
            runningSessionId = nil
        }
        let pendingRelease = releaseAfterTurn.remove(sessionId) != nil
        let hasPendingClose = pendingCloseSessions.contains(sessionId)
        let tracked = turnChatUUIDs[sessionId] ?? ""
        if pendingRelease && !hasPendingClose {
            turnChatUUIDs[sessionId] = nil
        }
        lock.unlock()
        return (pendingRelease && !hasPendingClose, tracked)
    }

    func runTurn(
        record: SessionRecord,
        text: String,
        control: TurnControl,
        adapter: ClientAdapter? = nil,
        attachments: [PromptAttachment] = [],
        unhandledPromptBlocks: [UnhandledPromptBlock] = [],
        approvalClickRetryPolicy: ApprovalClickRetryPolicy? = nil
    ) -> TurnOutcome {
        turnExecutor.runTurn(
            host: self,
            record: record,
            text: text,
            control: control,
            adapter: adapter,
            attachments: attachments,
            unhandledPromptBlocks: unhandledPromptBlocks,
            approvalClickRetryPolicy: approvalClickRetryPolicy
        )
    }
}
