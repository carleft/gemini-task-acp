import Foundation

enum AcpServer {
    static func run(mock: Bool) -> Int32 {
        let sessions = SessionStore()
        let driver: AgentDriver = mock ? MockAgentDriver() : LiveGeminiAXDriver(sessions: sessions)
        let server = AcpSessionServer(driver: driver, sessions: sessions, mock: mock)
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
    private var active: [String: TurnControl] = [:]
    var runningSessionId: String?
    /// Chat ids learned during an in-flight turn, including a first submit that has not been stored yet.
    private var turnChatUUIDs: [String: String] = [:]
    /// Sessions whose `releaseSession` must wait until the active turn leaves `runTurn`.
    private var releaseAfterTurn: Set<String> = []
    /// Sessions with a queued `session/close` waiting for an active turn to exit.
    private var pendingCloseSessions: Set<String> = []
    /// Last known chatUUID preserved across `deliver` for a pending close.
    private var closedTurnChatUUIDs: [String: String] = [:]
    /// Unknown delete-on-close policy values already warned on this server instance.
    private var warnedUnknownDeletePolicies: Set<String> = []
    private var keychainNoticeSessionId: String?
    private var keychainNoticeMessageId: String?
    let turnLog: TurnLog
    private let turnExecutor: TurnExecutor
    private var adapter: ClientAdapter = GenericClientAdapter()

    init(
        driver: AgentDriver,
        sessions: SessionStore,
        mock: Bool,
        transport: AcpTransport = JsonRpcTransport(),
        environment: [String: String]? = nil
    ) {
        self.driver = driver
        self.sessions = sessions
        self.mock = mock
        self.transport = transport
        self.environmentOverride = environment
        let turnLog = TurnLog()
        self.turnLog = turnLog
        self.turnExecutor = TurnExecutor(
            driver: driver,
            sessions: sessions,
            transport: transport,
            turnLog: turnLog,
            environmentOverride: environment
        )
        driver.setKeychainInteractionHandler { [weak self] phase in
            self?.handleKeychainInteraction(phase)
        }
    }

    var runtimeEnvironment: [String: String] {
        environmentOverride ?? ProcessInfo.processInfo.environment
    }

    func serve() -> Int32 {
        PromptInputImageStore.shared.sweepStaleTempFiles()
        let mode = mock ? " --mock" : ""
        StderrLog.write("\(Product.cliVersionLine) ACP v1\(mode)")
        while let message = transport.readMessage() {
            handle(message)
        }
        return 0
    }

    func handle(_ message: [String: Any]) {
        if transport.deliverIfResponse(message) { return }
        guard let method = message["method"] as? String else {
            if let id = message["id"] {
                transport.respondError(id: id, code: -32600, message: "Invalid Request")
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
            transport.respondError(
                id: id,
                code: -32601,
                message: "authMethods 为空。\(Product.title) 复用本机已经登录的 Gemini.app，不另做 ACP 登录。"
            )
        case "session/new":
            guard requireInitialized(id) else { return }
            createSession(id: id, params: params)
        case "session/prompt":
            guard requireInitialized(id) else { return }
            startPrompt(id: id, params: params)
        case "session/resume":
            guard requireInitialized(id) else { return }
            resumeSession(id: id, params: params)
        case "session/load":
            transport.respondError(
                id: id,
                code: -32601,
                message: "loadSession 为 false，不会重放历史。已有会话请用 session/resume。"
            )
        case "session/list":
            guard requireInitialized(id) else { return }
            let sessions = self.sessions.all().map { record -> [String: Any] in
                [
                    "sessionId": record.sessionId,
                    "cwd": record.cwd,
                    "title": record.title,
                    "updatedAt": record.updatedAt,
                ]
            }
            transport.respond(id: id, result: ["sessions": sessions])
        case "session/set_title":
            guard requireInitialized(id) else { return }
            setSessionTitle(id: id, params: params)
        case "session/set_mode":
            StderrLog.write("忽略 session/set_mode")
            var result: [String: Any] = [:]
            if let mode = params["mode"] { result["mode"] = mode }
            transport.respond(id: id, result: result)
        case "session/set_config_option":
            guard requireInitialized(id) else { return }
            setConfigOption(id: id, params: params)
        case "session/set_model", "unstable_setSessionModel":
            guard requireInitialized(id) else { return }
            setModel(id: id, params: params)
        default:
            transport.respondError(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    private func requireInitialized(_ id: Any) -> Bool {
        if initialized { return true }
        transport.respondError(id: id, code: -32600, message: "请先调用 initialize")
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
            emit(
                sessionId: sessionId,
                kind: "agent_message_chunk",
                text: "正在等待你授予 Keychain 访问权限（Gemini Safe Storage）。请在系统弹窗中选择“始终允许”，授权后会自动继续。",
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
            emit(
                sessionId: sessionId,
                kind: "agent_message_chunk",
                text: granted
                    ? "\n\n已获得 Keychain 访问权限，继续处理。"
                    : "\n\nKeychain 访问未授权，无法读取 Gemini 会话密钥。",
                messageId: messageId
            )
        }
    }

    private func createSession(id: Any, params: [String: Any]) {
        let raw = (params["cwd"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.hasPrefix("/") else {
            transport.respondError(id: id, code: -32602, message: "cwd 必须是绝对路径")
            return
        }
        let cwd = FolderAuthResolver.canonical(raw)
        maybeUpgradeAdapter(params: params, prompt: "")
        let threadId = RuntimeConfig.cleaned(ClientAdapterRegistry.threadID(environment: runtimeEnvironment, params: params))
        let clientKind = SessionClientKind.classify(threadId: threadId, adapterId: currentAdapter().id)
        let requested = (params["model"] as? String) ?? (params["modelId"] as? String) ?? ""
        let model = preferredModel(requested: requested)
        let now = Date().timeIntervalSince1970
        let record = SessionRecord(
            sessionId: "sess_" + String(UUID().uuidString.prefix(12)).lowercased(),
            chatUUID: "",
            cwd: cwd,
            mountDir: nil,
            model: model,
            title: "",
            createdAt: now,
            updatedAt: now,
            turnCount: 0,
            threadId: threadId,
            clientKind: clientKind
        )
        sessions.upsert(record)
        transport.respond(id: id, result: sessionResult(record, includeID: true))
    }

    private func resumeSession(id: Any, params: [String: Any]) {
        guard let sessionId = params["sessionId"] as? String, var record = sessions.get(sessionId) else {
            transport.respondError(id: id, code: -32002, message: "未知会话")
            return
        }
        if let raw = params["cwd"] as? String {
            let cwd = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard cwd.hasPrefix("/") else {
                transport.respondError(id: id, code: -32602, message: "cwd 必须是绝对路径")
                return
            }
            let canonical = FolderAuthResolver.canonical(cwd)
            guard canonical == record.cwd else {
                transport.respondError(id: id, code: -32602, message: "session/resume 的 cwd 必须和创建会话时相同")
                return
            }
        }
        maybeUpgradeAdapter(params: params, prompt: "")
        record = applyIdentityBackfill(record, params: params)
        record.updatedAt = Date().timeIntervalSince1970
        if record.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            record.model = preferredModel(requested: "")
        }
        sessions.upsert(record)
        transport.respond(id: id, result: sessionResult(record, includeID: false))
    }

    private func setConfigOption(id: Any, params: [String: Any]) {
        let configID = ((params["configId"] as? String) ?? (params["id"] as? String) ?? "model")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard configID.isEmpty || configID == "model" else {
            transport.respondError(id: id, code: -32602, message: "未知配置项 \(configID)")
            return
        }
        guard let model = configValue(params) else {
            transport.respondError(id: id, code: -32602, message: "session/set_config_option 需要模型 value")
            return
        }
        guard var record = storedSession(params) else {
            transport.respondError(id: id, code: -32002, message: "未知会话")
            return
        }
        record.model = model
        record.updatedAt = Date().timeIntervalSince1970
        sessions.upsert(record)
        let state = ModelCatalog.state(selected: model)
        transport.respond(id: id, result: ["configOptions": state.configOptions, "models": state.models])
    }

    private func setModel(id: Any, params: [String: Any]) {
        guard let model = configValue(params) else {
            transport.respondError(id: id, code: -32602, message: "需要 modelId")
            return
        }
        guard var record = storedSession(params) else {
            transport.respondError(id: id, code: -32002, message: "未知会话")
            return
        }
        record.model = model
        record.updatedAt = Date().timeIntervalSince1970
        sessions.upsert(record)
        transport.respond(id: id, result: [:])
    }

    private func storedSession(_ params: [String: Any]) -> SessionRecord? {
        guard let sessionId = params["sessionId"] as? String else { return nil }
        return sessions.get(sessionId)
    }

    private func configValue(_ params: [String: Any]) -> String? {
        let raw = (params["value"] as? String) ?? (params["modelId"] as? String) ?? (params["model"] as? String)
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    private func preferredModel(requested: String) -> String {
        let trimmed = requested.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if let live = driver.currentModelName()?.trimmingCharacters(in: .whitespacesAndNewlines), !live.isEmpty {
            return live
        }
        return ModelCatalog.names(current: nil).first ?? ModelCatalog.builtInTiers[0]
    }

    private func sessionResult(_ record: SessionRecord, includeID: Bool) -> [String: Any] {
        let state = ModelCatalog.state(selected: record.model)
        var result: [String: Any] = [
            "configOptions": state.configOptions,
            "models": state.models,
        ]
        if includeID {
            result["sessionId"] = record.sessionId
        }
        return result
    }

    private func startPrompt(id: Any, params: [String: Any]) {
        guard let sessionId = params["sessionId"] as? String, let record = sessions.get(sessionId) else {
            transport.respondError(id: id, code: -32002, message: "未知会话")
            return
        }
        let parsed = AcpCodec.parsePrompt(params["prompt"])
        if !parsed.imageErrors.isEmpty {
            StderrLog.write("prompt_image_rejected count=\(parsed.imageErrors.count)")
            transport.respondError(id: id, code: -32602, message: parsed.imageErrors.joined(separator: "；"))
            return
        }
        if parsed.text.isEmpty && parsed.images.isEmpty {
            if !parsed.unhandledBlocks.isEmpty {
                logUnhandledPromptBlocks(parsed.unhandledBlocks)
                let types = uniqueBlockTypes(parsed.unhandledBlocks).joined(separator: ", ")
                transport.respondError(
                    id: id,
                    code: -32602,
                    message: "不支持的 prompt 内容块类型：\(types)（当前仅支持 text、image、resource、resource_link）"
                )
                return
            }
            transport.respondError(id: id, code: -32602, message: "prompt 里没有可用的 text、image、resource 或 resource_link")
            return
        }
        var text = parsed.text
        if !parsed.unhandledBlocks.isEmpty {
            let placeholder = PromptInputImageStore.unhandledPromptPlaceholder(for: parsed.unhandledBlocks)
            if !placeholder.isEmpty {
                text = text.isEmpty ? placeholder : "\(text)\n\n\(placeholder)"
            }
        }
        maybeUpgradeAdapter(params: params, prompt: text)
        let turnAdapter = currentAdapter()
        let ready = backfillSessionIdentity(sessionId: sessionId, fallback: record, params: params)
        let control = TurnControl()
        lock.lock()
        if active[sessionId] != nil {
            lock.unlock()
            transport.respondError(id: id, code: -32603, message: "这个会话已有正在进行的回合")
            return
        }
        active[sessionId] = control
        lock.unlock()

        var dispatched = false
        var attachments: [PromptAttachment] = []
        defer {
            if !dispatched {
                PromptInputImageStore.shared.cleanup(attachments)
                lock.lock()
                active[sessionId] = nil
                lock.unlock()
            }
        }
        if !parsed.images.isEmpty {
            do {
                attachments = try PromptInputImageStore.shared.materialize(parsed.images)
            } catch {
                transport.respondError(id: id, code: -32602, message: "处理输入图片失败：\((error as? DriverError)?.message ?? "未知错误")")
                return
            }
        }
        let turnAttachments = attachments
        let unhandledBlocks = parsed.unhandledBlocks
        dispatched = true
        turnQueue.async { [weak self] in
            defer { PromptInputImageStore.shared.cleanup(turnAttachments) }
            guard let self else { return }
            let outcome = self.runTurn(
                record: ready,
                text: text,
                control: control,
                adapter: turnAdapter,
                attachments: turnAttachments,
                unhandledPromptBlocks: unhandledBlocks
            )
            self.deliver(outcome, id: id, sessionId: sessionId)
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

    private func deliver(_ outcome: TurnOutcome, id: Any, sessionId: String) {
        lock.lock()
        active[sessionId] = nil
        let pendingRelease = releaseAfterTurn.remove(sessionId) != nil
        let hasPendingClose = pendingCloseSessions.contains(sessionId)
        let tracked = turnChatUUIDs.removeValue(forKey: sessionId) ?? ""
        if hasPendingClose, !tracked.isEmpty {
            closedTurnChatUUIDs[sessionId] = tracked
        }
        lock.unlock()
        if pendingRelease && !hasPendingClose {
            let chat = tracked.isEmpty ? (sessions.get(sessionId)?.chatUUID ?? "") : tracked
            if !chat.isEmpty {
                driver.releaseSession(chatUUID: chat)
            }
        }
        if let reason = outcome.stopReason {
            transport.respond(id: id, result: ["stopReason": reason])
        } else {
            transport.respondError(
                id: id,
                code: -32603,
                message: outcome.failure ?? "回合失败",
                data: outcome.errorData
            )
        }
    }

    private func setSessionTitle(id: Any, params: [String: Any]) {
        guard let sessionId = params["sessionId"] as? String, sessions.get(sessionId) != nil else {
            transport.respondError(id: id, code: -32002, message: "未知会话")
            return
        }
        guard let raw = params["title"] as? String else {
            transport.respondError(id: id, code: -32602, message: "session/set_title 需要 title")
            return
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            transport.respondError(id: id, code: -32602, message: "session/set_title 需要 title")
            return
        }
        sessions.mutate(sessionId) { record in
            record.title = trimmed
            record.updatedAt = Date().timeIntervalSince1970
        }
        transport.respond(id: id, result: ["title": trimmed])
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

    private func maybeUpgradeAdapter(params: [String: Any], prompt: String) {
        let environment = runtimeEnvironment
        lock.lock()
        let currentID = adapter.id
        let overrideLocked = adapterOverrideLocked
        let title = clientTitle
        let name = clientName
        lock.unlock()
        guard let upgraded = ClientAdapterRegistry.upgradeIfNeeded(
            currentID: currentID,
            environment: environment,
            params: params,
            prompt: prompt,
            overrideLocked: overrideLocked,
            clientTitle: title,
            clientName: name
        ) else { return }
        applyAdapter(upgraded)
    }

    private func applyIdentityBackfill(_ record: SessionRecord, params: [String: Any]) -> SessionRecord {
        var updated = record
        let detectedThreadId = RuntimeConfig.cleaned(
            ClientAdapterRegistry.threadID(environment: runtimeEnvironment, params: params)
        )
        if updated.threadId == nil, let detectedThreadId {
            updated.threadId = detectedThreadId
        }
        let adapterId = currentAdapter().id
        let classified = SessionClientKind.classify(threadId: updated.threadId, adapterId: adapterId)
        if updated.clientKind == nil
            || (updated.clientKind == .generic && classified != .generic)
            || (classified == .t3Delegated && updated.clientKind != .t3Delegated)
        {
            updated.clientKind = classified
        }
        return updated
    }

    private func backfillSessionIdentity(sessionId: String, fallback: SessionRecord, params: [String: Any]) -> SessionRecord {
        let current = sessions.get(sessionId) ?? fallback
        let updated = applyIdentityBackfill(current, params: params)
        if updated.threadId != current.threadId || updated.clientKind != current.clientKind {
            sessions.mutate(sessionId) { record in
                if record.threadId == nil {
                    record.threadId = updated.threadId
                }
                if record.clientKind == nil
                    || (record.clientKind == .generic && updated.clientKind != .generic)
                    || (updated.clientKind == .t3Delegated && record.clientKind != .t3Delegated)
                {
                    record.clientKind = updated.clientKind
                }
            }
            return sessions.get(sessionId) ?? updated
        }
        return current
    }

    private func applyAdapter(_ adapter: ClientAdapter) {
        lock.lock()
        self.adapter = adapter
        lock.unlock()
    }

    func currentAdapter() -> ClientAdapter {
        lock.lock()
        defer { lock.unlock() }
        return adapter
    }

    func isFolderlessSession(_ cwd: String) -> Bool {
        currentAdapter().isFolderlessSession(
            cwd: cwd,
            environment: runtimeEnvironment,
            home: NSHomeDirectory()
        )
    }

    private func cancel(_ params: [String: Any]) {
        guard let sessionId = params["sessionId"] as? String else { return }
        lock.lock()
        let control = active[sessionId]
        let isRunning = runningSessionId == sessionId
        lock.unlock()
        control?.cancel()
        if isRunning {
            lock.lock()
            let tracked = turnChatUUIDs[sessionId] ?? ""
            lock.unlock()
            let stored = sessions.get(sessionId)?.chatUUID ?? ""
            let chatUUID = stored.isEmpty ? tracked : stored
            _ = driver.stopConversation(chatUUID: chatUUID)
        }
    }

    private func handleSessionClose(id: Any?, params: [String: Any]) {
        guard let sessionId = params["sessionId"] as? String,
              !sessionId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            if let id { transport.respond(id: id, result: [:]) }
            return
        }
        cancel(params)

        lock.lock()
        let targetActive = active[sessionId] != nil
        lock.unlock()

        let target = closeTarget(sessionId: sessionId)
        let needsAXDelete = target.shouldDelete && !target.chatUUID.isEmpty

        // Fast path: the target has no in-flight turn and needs no AX deletion. Complete
        // immediately instead of queueing behind unrelated turns (keeps stdin responsive).
        if !targetActive && !needsAXDelete {
            if target.chatUUID.isEmpty {
                sessions.remove(sessionId)
            } else {
                driver.releaseSession(chatUUID: target.chatUUID)
            }
            if let id {
                transport.respond(id: id, result: [:])
            }
            return
        }

        let timeout = RuntimeConfig.deleteOnCloseTimeout(environment: runtimeEnvironment)
        let closeDeadline = CFAbsoluteTimeGetCurrent() + timeout

        lock.lock()
        if targetActive {
            releaseAfterTurn.insert(sessionId)
        }
        pendingCloseSessions.insert(sessionId)
        if !target.tracked.isEmpty {
            closedTurnChatUUIDs[sessionId] = target.tracked
        }
        lock.unlock()

        // Strong capture: the response and cleanup must never be dropped with `self`.
        turnQueue.async {
            self.finalizeCloseSession(sessionId: sessionId, closeDeadline: closeDeadline)
            if let id {
                self.transport.respond(id: id, result: [:])
            }
        }
    }

    private func closeTarget(
        sessionId: String
    ) -> (record: SessionRecord?, chatUUID: String, tracked: String, shouldDelete: Bool) {
        lock.lock()
        let tracked = closedTurnChatUUIDs[sessionId] ?? turnChatUUIDs[sessionId] ?? ""
        lock.unlock()
        let record = sessions.get(sessionId)
        let storedChatUUID = record?.chatUUID.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let chatUUID = storedChatUUID.isEmpty ? tracked.trimmingCharacters(in: .whitespacesAndNewlines) : storedChatUUID
        let policy = deleteOnClosePolicy()
        let shouldDelete = record.map { policy.shouldDelete(record: $0) } ?? (policy == .all)
        return (record, chatUUID, tracked, shouldDelete)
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
                    "session/close: 未知的 GEMINI_TASK_ACP_DELETE_ON_CLOSE=\(unknown)，已安全回退为 delegated"
                )
            }
        }
    }

    private func finalizeCloseSession(sessionId: String, closeDeadline: CFAbsoluteTime) {
        lock.lock()
        pendingCloseSessions.remove(sessionId)
        releaseAfterTurn.remove(sessionId)
        let tracked = closedTurnChatUUIDs.removeValue(forKey: sessionId)
            ?? turnChatUUIDs.removeValue(forKey: sessionId)
            ?? ""
        lock.unlock()

        let record = sessions.get(sessionId)
        let storedChatUUID = record?.chatUUID.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let chatUUID = storedChatUUID.isEmpty ? tracked.trimmingCharacters(in: .whitespacesAndNewlines) : storedChatUUID

        // 1. Empty chatUUID shell: remove from sessions.json directly without touching Gemini AX.
        if chatUUID.isEmpty {
            sessions.remove(sessionId)
            return
        }

        let policy = deleteOnClosePolicy()

        let shouldDelete: Bool
        if let record {
            shouldDelete = policy.shouldDelete(record: record)
        } else {
            shouldDelete = (policy == .all)
        }

        // 2. Policy requests deletion: delete via driver, release session, and remove record only on success.
        if shouldDelete {
            let remaining = closeDeadline - CFAbsoluteTimeGetCurrent()
            if remaining <= 0.5 {
                driver.releaseSession(chatUUID: chatUUID)
                StderrLog.write(
                    "session/close: close_delete_budget_exhausted sessionId=\(sessionId) chatUUID=\(chatUUID) remaining=\(String(format: "%.2f", remaining))s"
                )
                return
            }
            let deleted = driver.deleteConversation(chatUUID: chatUUID, timeout: remaining)
            driver.releaseSession(chatUUID: chatUUID)
            if deleted {
                sessions.remove(sessionId)
            } else {
                StderrLog.write(
                    "session/close: 删除对话失败或超时，保留记录供 gc-chats 清理 sessionId=\(sessionId) chatUUID=\(chatUUID)"
                )
            }
            return
        }

        // 3. Policy preserves chat (e.g. t3-main under default delegated): release driver and keep record for session/resume.
        driver.releaseSession(chatUUID: chatUUID)
    }
}

extension AcpSessionServer: TurnExecutionHost {
    typealias TurnOutcome = TurnExecutor.TurnOutcome
    typealias PermissionChoice = TurnExecutor.PermissionChoice

    func beginTurnLifecycle(sessionId: String) {
        lock.lock()
        runningSessionId = sessionId
        lock.unlock()
    }

    func recordTurnChatUUID(sessionId: String, chatUUID: String) {
        lock.lock()
        turnChatUUIDs[sessionId] = chatUUID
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

    static func timeoutLabel(_ seconds: TimeInterval) -> String {
        TurnExecutor.timeoutLabel(seconds)
    }

    func pollTimeout(for sample: TurnObservation) -> TimeInterval {
        turnExecutor.pollTimeout(for: sample)
    }

    func requestPermission(
        sessionId: String,
        approval: ApprovalRequest,
        turnId: String,
        obsSeq: Int,
        trace: TurnTrace? = nil
    ) -> PermissionChoice {
        turnExecutor.requestPermission(
            sessionId: sessionId,
            approval: approval,
            turnId: turnId,
            obsSeq: obsSeq,
            trace: trace
        )
    }

    func needsReconcile(_ update: StreamUpdate) -> Bool {
        turnExecutor.needsReconcile(update)
    }

    func emit(sessionId: String, kind: String, text: String, messageId: String? = nil) {
        turnExecutor.emit(sessionId: sessionId, kind: kind, text: text, messageId: messageId)
    }

    func emitToolCall(
        sessionId: String,
        toolCallId: String,
        title: String,
        kind: String,
        status: String,
        isUpdate: Bool,
        rawInput: [String: String],
        contentText: String?
    ) {
        turnExecutor.emitToolCall(
            sessionId: sessionId,
            toolCallId: toolCallId,
            title: title,
            kind: kind,
            status: status,
            isUpdate: isUpdate,
            rawInput: rawInput,
            contentText: contentText
        )
    }

    func emitImageBlock(sessionId: String, dataBase64: String, mimeType: String, messageId: String?) {
        turnExecutor.emitImageBlock(
            sessionId: sessionId,
            dataBase64: dataBase64,
            mimeType: mimeType,
            messageId: messageId
        )
    }
}
