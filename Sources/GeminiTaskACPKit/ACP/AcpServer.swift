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
    let transport: AcpTransport
    let lock = NSLock()
    /// Serializes turns across sessions so Gemini.app's single foreground window is never contended.
    private let turnQueue = DispatchQueue(label: "gemini-task-acp.turns")
    private var initialized = false
    private var adapterOverrideLocked = false
    private var clientTitle = ""
    private var clientName = ""
    private var active: [String: TurnControl] = [:]
    private var activeTurnCount = 0
    var submitInFlightCount = 0
    var approvalActiveCount = 0
    var runningSessionId: String?
    /// Chat ids learned during an in-flight turn, including a first submit that has not been stored yet.
    var turnChatUUIDs: [String: String] = [:]
    /// Sessions whose `releaseSession` must wait until the active turn leaves `runTurn`.
    var releaseAfterTurn: Set<String> = []
    let titles: TitleCoordinator
    var turnLog = TurnLog()
    var adapter: ClientAdapter = GenericClientAdapter()

    init(driver: AgentDriver, sessions: SessionStore, mock: Bool, transport: AcpTransport = JsonRpcTransport()) {
        self.driver = driver
        self.sessions = sessions
        self.mock = mock
        self.transport = transport
        self.titles = TitleCoordinator(sessions: sessions, driver: driver, mock: mock)
        self.titles.bind(
            isRenameBlocked: { [weak self] in self?.isRenameBlocked() ?? false },
            note: { [weak self] line in self?.note(line) }
        )
    }

    deinit {
        titles.stop()
    }

    func serve() -> Int32 {
        defer { titles.stop() }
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
        case "session/close":
            closeSession(params)
            transport.respond(id: id, result: [:])
        default:
            transport.respondError(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    private func requireInitialized(_ id: Any) -> Bool {
        if initialized { return true }
        transport.respondError(id: id, code: -32600, message: "请先调用 initialize")
        return false
    }

    private func createSession(id: Any, params: [String: Any]) {
        let raw = (params["cwd"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.hasPrefix("/") else {
            transport.respondError(id: id, code: -32602, message: "cwd 必须是绝对路径")
            return
        }
        let cwd = FolderAuthResolver.canonical(raw)
        maybeUpgradeAdapter(params: params, prompt: "")
        let folderless = titles.isFolderlessSession(cwd)
        let mount = folderless ? nil : FolderAuthResolver.bestMount(cwd: cwd, folders: FolderAuthResolver.connectedFolders())
        let requested = (params["model"] as? String) ?? (params["modelId"] as? String) ?? ""
        let prepared = prepareSessionIfIdle(
            existingChatUUID: "",
            mountDir: folderless ? "" : (mount ?? ""),
            model: requested
        )
        let model = preferredModel(
            requested: requested,
            probedCurrent: prepared.currentModel,
            discovered: prepared.availableModels
        )
        let now = Date().timeIntervalSince1970
        let record = SessionRecord(
            sessionId: "sess_" + String(UUID().uuidString.prefix(12)).lowercased(),
            chatUUID: "",
            cwd: cwd,
            mountDir: mount,
            model: model,
            title: "",
            createdAt: now,
            updatedAt: now,
            turnCount: 0,
            clientMetadata: titles.captureMetadata(
                environment: ProcessInfo.processInfo.environment,
                params: params
            )
        )
        sessions.upsert(record)
        transport.respond(id: id, result: sessionResult(record, includeID: true, discovered: prepared.availableModels))
    }

    private func prewarmEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard let raw = RuntimeConfig.cleaned(environment["GEMINI_TASK_ACP_PREWARM"]) else {
            return true
        }
        let folded = raw.lowercased()
        return folded != "0" && folded != "false" && folded != "off" && folded != "no"
    }

    private func prepareSessionIfIdle(
        existingChatUUID: String,
        mountDir: String,
        model: String
    ) -> SessionPreparationResult {
        guard !mock, prewarmEnabled(), !hasActiveTurns() else {
            return SessionPreparationResult(availableModels: driver.availableModels(), currentModel: nil)
        }
        return driver.prepareSession(existingChatUUID: existingChatUUID, mountDir: mountDir, model: model)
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
        record.updatedAt = Date().timeIntervalSince1970
        mergeCapturedMetadata(&record, params: params, allowEnvironmentThreadID: false)
        let resumeMount = record.chatUUID.isEmpty ? (record.mountDir ?? "") : ""
        let prepared = prepareSessionIfIdle(
            existingChatUUID: record.chatUUID,
            mountDir: resumeMount,
            model: record.model
        )
        if record.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            record.model = preferredModel(
                requested: "",
                probedCurrent: prepared.currentModel,
                discovered: prepared.availableModels
            )
        }
        sessions.upsert(record)
        titles.sessionResumed(sessionId)
        transport.respond(id: id, result: sessionResult(record, includeID: false, discovered: prepared.availableModels))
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
        let state = ModelCatalog.state(selected: model, discovered: driver.availableModels())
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

    private func preferredModel(
        requested: String,
        probedCurrent: String? = nil,
        discovered: [String] = []
    ) -> String {
        let trimmed = requested.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if let probed = probedCurrent?.trimmingCharacters(in: .whitespacesAndNewlines), !probed.isEmpty {
            return probed
        }
        if let live = driver.currentModelName()?.trimmingCharacters(in: .whitespacesAndNewlines), !live.isEmpty {
            return live
        }
        return ModelCatalog.names(current: nil, discovered: discovered).first ?? ModelCatalog.builtInTiers[0]
    }

    private func sessionResult(_ record: SessionRecord, includeID: Bool, discovered: [String]) -> [String: Any] {
        let state = ModelCatalog.state(selected: record.model, discovered: discovered)
        var result: [String: Any] = [
            "configOptions": state.configOptions,
            "models": state.models,
        ]
        if includeID {
            result["sessionId"] = record.sessionId
        }
        return result
    }

    private func unauthorizedMessage(cwd: String) -> String {
        let folders = FolderAuthResolver.connectedFolders()
        let known = folders.isEmpty ? "无" : folders.joined(separator: ", ")
        return "目录 \(cwd) 不在 Gemini 已授权的父目录里。请打开 Gemini 设置 → 任务 → 关联的文件夹，添加这个目录或其父目录后再派发任务。当前已授权：\(known)"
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
        let turnAdapter = adapter
        var ready = record
        if ready.chatUUID.isEmpty {
            if titles.isFolderlessSession(ready.cwd) {
                ready.mountDir = nil
            } else {
                guard let mount = FolderAuthResolver.bestMount(cwd: ready.cwd, folders: FolderAuthResolver.connectedFolders()) else {
                    transport.respondError(id: id, code: -32602, message: unauthorizedMessage(cwd: ready.cwd))
                    return
                }
                ready.mountDir = mount
            }
            sessions.upsert(ready)
        }
        let control = TurnControl()
        lock.lock()
        if active[sessionId] != nil {
            lock.unlock()
            transport.respondError(id: id, code: -32603, message: "这个会话已有正在进行的回合")
            return
        }
        active[sessionId] = control
        activeTurnCount += 1
        lock.unlock()

        var dispatched = false
        var attachments: [PromptAttachment] = []
        defer {
            if !dispatched {
                PromptInputImageStore.shared.cleanup(attachments)
                lock.lock()
                active[sessionId] = nil
                activeTurnCount = max(0, activeTurnCount - 1)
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
        activeTurnCount = max(0, activeTurnCount - 1)
        let pendingRelease = releaseAfterTurn.remove(sessionId) != nil
        let tracked = turnChatUUIDs.removeValue(forKey: sessionId) ?? ""
        lock.unlock()
        if pendingRelease {
            let chat = tracked.isEmpty ? (sessions.get(sessionId)?.chatUUID ?? "") : tracked
            if !chat.isEmpty {
                driver.releaseSession(chatUUID: chat)
            }
        }
        if let reason = outcome.stopReason {
            transport.respond(id: id, result: ["stopReason": reason])
        } else {
            transport.respondError(id: id, code: -32603, message: outcome.failure ?? "回合失败")
        }
        if titles.isClosed(sessionId) { return }
        guard let record = sessions.get(sessionId), !record.chatUUID.isEmpty else { return }
        let prompt = outcome.renamePrompt ?? record.titleSeed
        titles.schedulePostTurnSync(sessionId: sessionId, prompt: prompt)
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
        switch titles.handleExplicitTitle(sessionId: sessionId, rawTitle: raw) {
        case .rename(let title):
            transport.respond(id: id, result: ["title": title])
        case .skip(let current):
            transport.respond(id: id, result: ["title": current])
        }
    }

    private func hasActiveTurns() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeTurnCount > 0
    }

    private func isRenameBlocked() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return submitInFlightCount > 0 || approvalActiveCount > 0
    }

    private func rememberClient(_ params: [String: Any]) {
        let info = params["clientInfo"] as? [String: Any] ?? [:]
        let title = info["title"] as? String ?? ""
        let name = info["name"] as? String ?? ""
        clientTitle = title
        clientName = name
        titles.updateClient(title: title, name: name)
        let environment = ProcessInfo.processInfo.environment
        let forced = ClientAdapterRegistry.explicitOverride(environment: environment) != nil
        let pinned = ClientAdapterRegistry.isExplicitNonT3(title: title, name: name)
        adapterOverrideLocked = forced || pinned
        applyAdapter(
            ClientAdapterRegistry.select(clientTitle: title, clientName: name, environment: environment)
        )
    }

    private func maybeUpgradeAdapter(params: [String: Any], prompt: String) {
        let environment = ProcessInfo.processInfo.environment
        guard let upgraded = ClientAdapterRegistry.upgradeIfNeeded(
            currentID: titles.adapterID,
            environment: environment,
            params: params,
            prompt: prompt,
            overrideLocked: adapterOverrideLocked,
            clientTitle: clientTitle,
            clientName: clientName
        ) else { return }
        applyAdapter(upgraded)
    }

    /// Fills client ids captured for this process. Never replaces an id the session already has.
    /// Resume passes `allowEnvironmentThreadID: false` so a historical session is not
    /// bound to whatever `T3CODE_THREAD_ID` this process inherited.
    private func mergeCapturedMetadata(
        _ record: inout SessionRecord,
        params: [String: Any],
        allowEnvironmentThreadID: Bool = true
    ) {
        var environment = ProcessInfo.processInfo.environment
        if !allowEnvironmentThreadID {
            environment.removeValue(forKey: TitleSync.threadEnvironmentKey)
        }
        let captured = titles.captureMetadata(
            environment: environment,
            params: params
        )
        for (key, value) in captured where !value.isEmpty {
            if (record.clientMetadata[key] ?? "").isEmpty {
                record.clientMetadata[key] = value
            }
        }
    }

    private func applyAdapter(_ adapter: ClientAdapter) {
        self.adapter = adapter
        titles.configure(adapter: adapter)
    }

    private func note(_ line: String) {
        let formatted = TurnLog.layerLine(layer: "ax", turnId: "-", obsSeq: 0, event: line, fields: "")
        turnLog.event(formatted, dedupe: false)
        StderrLog.write(formatted)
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

    private func closeSession(_ params: [String: Any]) {
        guard let sessionId = params["sessionId"] as? String else { return }
        cancel(params)
        titles.sessionClosed(sessionId)
        lock.lock()
        let turnActive = active[sessionId] != nil
        if turnActive {
            releaseAfterTurn.insert(sessionId)
        }
        let tracked = turnChatUUIDs[sessionId] ?? ""
        lock.unlock()
        if !turnActive {
            let stored = sessions.get(sessionId)?.chatUUID ?? ""
            let chatUUID = stored.isEmpty ? tracked : stored
            if !chatUUID.isEmpty {
                driver.releaseSession(chatUUID: chatUUID)
            }
        }
    }

    /// Test hook: whether title-sync bookkeeping remains for `sessionId`.
    func hasTitleSyncState(_ sessionId: String) -> Bool {
        titles.hasTitleSyncState(sessionId)
    }
}
