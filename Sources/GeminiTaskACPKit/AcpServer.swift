import Foundation

enum AcpCodec {
    /// Agents that only speak v1 answer a higher request with 1.
    /// A non-positive request still gets v1, the only version this agent implements.
    static func negotiatedVersion(_ requested: Int) -> Int {
        let capped = min(requested, 1)
        return capped < 1 ? 1 : capped
    }

    static func intValue(_ value: Any?) -> Int? {
        if let number = value as? Int { return number }
        if let number = value as? NSNumber { return number.intValue }
        if let text = value as? String, let number = Int(text) { return number }
        return nil
    }

    static func initializeResult(requestedVersion: Int) -> [String: Any] {
        [
            "protocolVersion": negotiatedVersion(requestedVersion),
            "agentInfo": [
                "name": Product.name,
                "title": Product.title,
                "version": Product.version,
            ],
            "agentCapabilities": [
                "loadSession": false,
                "promptCapabilities": [
                    "image": false,
                    "audio": false,
                    "embeddedContext": true,
                ],
                "sessionCapabilities": [
                    "resume": [:] as [String: Any],
                    "title": [:] as [String: Any],
                ],
            ],
            "authMethods": [] as [Any],
        ]
    }

    static func promptText(_ value: Any?) -> String {
        let blocks: [Any]
        if let array = value as? [Any] {
            blocks = array
        } else if let array = value as? NSArray {
            blocks = Array(array)
        } else {
            return ""
        }
        var parts: [String] = []
        for block in blocks {
            guard let object = block as? [String: Any] else { continue }
            let type = object["type"] as? String ?? ""
            switch type {
            case "text":
                append(object["text"] as? String, to: &parts)
            case "resource":
                guard let resource = object["resource"] as? [String: Any] else { continue }
                if let text = resource["text"] as? String, !text.isEmpty {
                    parts.append(text)
                } else {
                    append(resource["uri"] as? String, to: &parts)
                }
            case "resource_link":
                let name = (object["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let uri = (object["uri"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let line = [name, uri].filter { !$0.isEmpty }.joined(separator: " ")
                if !line.isEmpty { parts.append(line) }
            default:
                append(object["text"] as? String, to: &parts)
            }
        }
        return parts.joined(separator: "\n\n")
    }

    /// `true` allows once, `false` rejects once, `nil` means cancelled, unrecognized, or timed out.
    static func permissionDecision(_ message: [String: Any]?) -> Bool? {
        guard let message, message["error"] == nil else { return nil }
        guard let result = message["result"] as? [String: Any] else { return nil }
        if let text = result["outcome"] as? String {
            return allowToken(text)
        }
        guard let outcome = result["outcome"] as? [String: Any] else { return nil }
        let kind = (outcome["outcome"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if kind == "cancelled" { return nil }
        let option = (outcome["optionId"] as? String) ?? (outcome["kind"] as? String) ?? ""
        if option.isEmpty { return nil }
        return allowToken(option)
    }

    static func allowToken(_ raw: String) -> Bool? {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "-", with: "_")
        if token.contains("reject") || token.contains("deny") { return false }
        if token.contains("allow") { return true }
        return nil
    }

    private static func append(_ text: String?, to parts: inout [String]) {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return }
        parts.append(text)
    }
}

private final class TurnControl {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    func isCancelled() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

enum AcpServer {
    static func run(mock: Bool) -> Int32 {
        let driver: AgentDriver = mock ? MockAgentDriver() : LiveGeminiAXDriver()
        let server = AcpSessionServer(driver: driver, sessions: SessionStore(), mock: mock)
        return server.serve()
    }
}

final class AcpSessionServer {
    private let driver: AgentDriver
    private let sessions: SessionStore
    private let mock: Bool
    private let transport: AcpTransport
    private let lock = NSLock()
    /// Serializes turns across sessions so Gemini.app's single foreground window is never contended.
    private let turnQueue = DispatchQueue(label: "gemini-task-acp.turns")
    private var initialized = false
    private var clientTitle = ""
    private var clientName = ""
    private var active: [String: TurnControl] = [:]
    private var activeTurnCount = 0
    private var runningSessionId: String?
    private var syncEpoch: [String: Int] = [:]
    private var turnLog = TurnLog()

    init(driver: AgentDriver, sessions: SessionStore, mock: Bool, transport: AcpTransport = JsonRpcTransport()) {
        self.driver = driver
        self.sessions = sessions
        self.mock = mock
        self.transport = transport
    }

    func serve() -> Int32 {
        let mode = mock ? " --mock" : ""
        log("\(Product.cliVersionLine) ACP v1\(mode)")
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
            log("忽略 session/set_mode")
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
            cancel(params)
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
        let scratch = FolderAuthResolver.isT3ScratchDirectory(cwd)
        let mount = scratch ? nil : FolderAuthResolver.bestMount(cwd: cwd, folders: FolderAuthResolver.connectedFolders())
        let requested = (params["model"] as? String) ?? (params["modelId"] as? String) ?? ""
        let prepared = prepareSessionIfIdle(
            existingChatUUID: "",
            mountDir: scratch ? "" : (mount ?? ""),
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
            t3ThreadID: TitleSync.threadID(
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
        record.updatedAt = Date().timeIntervalSince1970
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
        let text = AcpCodec.promptText(params["prompt"])
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            transport.respondError(id: id, code: -32602, message: "prompt 里没有可用的 text、resource 或 resource_link")
            return
        }
        var ready = record
        if ready.chatUUID.isEmpty {
            if FolderAuthResolver.isT3ScratchDirectory(ready.cwd) {
                // T3 scratch sessions have no project folder to connect.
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
        turnQueue.async { [weak self] in
            guard let self else { return }
            let outcome = self.runTurn(record: ready, text: text, control: control)
            self.deliver(outcome, id: id, sessionId: sessionId)
        }
    }

    private struct TurnOutcome {
        var stopReason: String?
        var failure: String?
        var renamePrompt: String?

        static func stop(_ reason: String, renamePrompt: String? = nil) -> TurnOutcome {
            TurnOutcome(stopReason: reason, failure: nil, renamePrompt: renamePrompt)
        }

        static func failure(_ message: String) -> TurnOutcome {
            TurnOutcome(stopReason: nil, failure: message, renamePrompt: nil)
        }
    }

    private func runTurn(record: SessionRecord, text: String, control: TurnControl) -> TurnOutcome {
        lock.lock()
        runningSessionId = record.sessionId
        lock.unlock()
        defer {
            lock.lock()
            if runningSessionId == record.sessionId {
                runningSessionId = nil
            }
            lock.unlock()
            driver.endObservation()
        }
        if control.isCancelled() { return .stop("cancelled") }
        var stored = record
        let firstTurn = stored.chatUUID.isEmpty
        let scratchFirstTurn = firstTurn && FolderAuthResolver.isT3ScratchDirectory(stored.cwd)
        let prompt = firstTurn && !scratchFirstTurn ? "[Working Directory: \(stored.cwd)]\n\n\(text)" : text
        let chatUUID: String
        do {
            chatUUID = try driver.submit(
                existingChatUUID: stored.chatUUID,
                mountDir: scratchFirstTurn ? "" : (firstTurn ? (stored.mountDir ?? "") : ""),
                model: stored.model,
                prompt: prompt
            )
        } catch {
            return .failure(String(describing: error))
        }
        if control.isCancelled() {
            _ = driver.stopConversation(chatUUID: chatUUID)
            return .stop("cancelled")
        }
        let now = Date().timeIntervalSince1970
        stored.chatUUID = chatUUID
        stored.turnCount += 1
        stored.updatedAt = now
        if stored.titleSeed.isEmpty {
            stored.titleSeed = TitleSync.userRequestBody(text)
        }
        if stored.title.isEmpty {
            stored.title = stored.titleSeed
        }
        if stored.titlePrefix.isEmpty {
            let (clientTitle, clientName) = clientSnapshot()
            let sticky = TitlePrefix.sticky(
                environment: ProcessInfo.processInfo.environment,
                stored: "",
                clientTitle: clientTitle,
                clientName: clientName,
                prompt: text
            )
            if !sticky.remember.isEmpty {
                stored.titlePrefix = sticky.remember
            }
        }
        sessions.upsert(stored)
        turnLog.begin(sessionId: stored.sessionId, chatUUID: chatUUID, prompt: text)

        let turnTag = "t\(stored.turnCount)-\(String(UUID().uuidString.prefix(8)).lowercased())"
        var thought = ThoughtStream(idPrefix: "thought-\(turnTag)")
        let answerMessageID = "msg-\(turnTag)"
        var answer = StreamingDiffEngine()
        var gate = TurnEndGate()
        var permissions = PermissionGate()
        var lastLog = Date.distantPast
        let environment = ProcessInfo.processInfo.environment
        let turnTimeout = RuntimeConfig.turnTimeout(environment: environment)
        let errorGrace = RuntimeConfig.errorGrace(environment: environment)
        let deadline = turnTimeout.map { Date().addingTimeInterval($0) }
        var errorSince: Date?
        while deadline.map({ Date() < $0 }) ?? true {
            if control.isCancelled() {
                _ = driver.stopConversation(chatUUID: chatUUID)
                turnLog.event("stopReason=cancelled because=client")
                return .stop("cancelled")
            }
            let sample = driver.observation(chatUUID: chatUUID)
            let now = Date().timeIntervalSince1970
            turnLog.event(observationLine(sample))
            if Date().timeIntervalSince(lastLog) > 2 {
                lastLog = Date()
                log("observe thought=\(sample.thoughtText.count) answer=\(sample.markdown.count) copy=\(sample.hasCopyResponse) stop=\(sample.stopVisible) bytes=\(sample.byteSize) tool=\(sample.approval?.target ?? "-") error=\(sample.error ?? "-")")
            }
            if let error = sample.error {
                let since = errorSince ?? Date()
                if errorSince == nil { errorSince = since }
                if Date().timeIntervalSince(since) >= errorGrace {
                    _ = driver.stopConversation(chatUUID: chatUUID)
                    turnLog.event("stopReason=failure because=error error=\(error)")
                    return .failure(error)
                }
                driver.waitForNextPoll(timeout: driver.pollInterval)
                continue
            }
            errorSince = nil
            if let approval = sample.approval {
                _ = publish(sample, sessionId: stored.sessionId, answerMessageID: answerMessageID, thought: &thought, answer: &answer, now: now)
                turnLog.event("approval kind=\(approval.kind) title=\(approval.title)")
                if permissions.claim(approval) {
                    switch requestPermission(sessionId: stored.sessionId, approval: approval) {
                    case .allow:
                        let clicked = driver.resolveToolCard(allow: true)
                        turnLog.event("click decision=allow result=\(clicked)")
                    case .reject:
                        let clicked = driver.resolveToolCard(allow: false)
                        turnLog.event("click decision=reject result=\(clicked)")
                    case .cancelled:
                        _ = driver.stopConversation(chatUUID: chatUUID)
                        turnLog.event("stopReason=cancelled because=permission")
                        return .stop("cancelled")
                    }
                    permissions.resolved(now: Date().timeIntervalSince1970, byteSize: sample.byteSize, answer: sample.markdown)
                }
                driver.waitForNextPoll(timeout: driver.pollInterval)
                continue
            }
            permissions.cardHidden()
            let update = publish(sample, sessionId: stored.sessionId, answerMessageID: answerMessageID, thought: &thought, answer: &answer, now: now)
            if sample.blocksFinish {
                driver.waitForNextPoll(timeout: pollTimeout(for: sample))
                continue
            }
            if permissions.blocksFinish(
                cardVisible: false,
                stopVisible: sample.stopVisible,
                answer: sample.markdown,
                byteSize: sample.byteSize,
                now: now
            ) {
                driver.waitForNextPoll(timeout: pollTimeout(for: sample))
                continue
            }
            if readyToFinish(sample, update: update, gate: &gate, now: now) {
                let finalSample = driver.observation(chatUUID: chatUUID)
                let finalNow = Date().timeIntervalSince1970
                if finalSample.blocksFinish || finalSample.approval != nil || finalSample.waitingForInput || permissions.blocksFinish(
                    cardVisible: finalSample.approval != nil,
                    stopVisible: finalSample.stopVisible,
                    answer: finalSample.markdown,
                    byteSize: finalSample.byteSize,
                    now: finalNow
                ) {
                    driver.waitForNextPoll(timeout: pollTimeout(for: finalSample))
                    continue
                }
                let finalUpdate = publish(
                    finalSample,
                    sessionId: stored.sessionId,
                    answerMessageID: answerMessageID,
                    thought: &thought,
                    answer: &answer,
                    now: finalNow,
                    commitReflow: true
                )
                if finalUpdate.reflowed
                    && !finalSample.stopVisible
                    && !finalSample.blocksFinish
                    && finalSample.approval == nil
                    && !finalSample.waitingForInput
                    && !permissions.blocksFinish(
                        cardVisible: false,
                        stopVisible: finalSample.stopVisible,
                        answer: finalSample.markdown,
                        byteSize: finalSample.byteSize,
                        now: finalNow
                    ) {
                    if control.isCancelled() {
                        _ = driver.stopConversation(chatUUID: chatUUID)
                        return .stop("cancelled")
                    }
                    return ended(&stored, prompt: text, because: "reflow", sample: finalSample)
                }
                let changed = finalSample.markdown != sample.markdown || finalSample.thoughtText != sample.thoughtText
                if changed || !readyToFinish(finalSample, update: finalUpdate, gate: &gate, now: finalNow) {
                    driver.waitForNextPoll(timeout: pollTimeout(for: finalSample))
                    continue
                }
                if control.isCancelled() {
                    _ = driver.stopConversation(chatUUID: chatUUID)
                    return .stop("cancelled")
                }
                let because = finalSample.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "empty-settled"
                    : (finalSample.hasCopyResponse ? "copy-settled" : "settled")
                return ended(&stored, prompt: text, because: because, sample: finalSample)
            }
            driver.waitForNextPoll(timeout: pollTimeout(for: sample))
        }
        _ = driver.stopConversation(chatUUID: chatUUID)
        turnLog.event("stopReason=failure because=timeout")
        return .failure("回合在 \(Self.timeoutLabel(turnTimeout ?? 0)) 秒内没有结束")
    }

    private static func timeoutLabel(_ seconds: TimeInterval) -> String {
        if seconds == seconds.rounded() { return String(Int(seconds)) }
        return String(format: "%g", seconds)
    }

    private func ended(
        _ stored: inout SessionRecord,
        prompt: String,
        because: String,
        sample: TurnObservation
    ) -> TurnOutcome {
        stored.updatedAt = Date().timeIntervalSince1970
        sessions.upsert(stored)
        turnLog.event("stopReason=end_turn because=\(because) \(observationLine(sample))")
        return .stop("end_turn", renamePrompt: prompt)
    }

    private func pollTimeout(for sample: TurnObservation) -> TimeInterval {
        if sample.stopVisible || sample.hasCopyResponse || !sample.markdown.isEmpty {
            return driver.fastPollInterval
        }
        return driver.pollInterval
    }

    private func deliver(_ outcome: TurnOutcome, id: Any, sessionId: String) {
        lock.lock()
        active[sessionId] = nil
        activeTurnCount = max(0, activeTurnCount - 1)
        lock.unlock()
        if let reason = outcome.stopReason {
            transport.respond(id: id, result: ["stopReason": reason])
        } else {
            transport.respondError(id: id, code: -32603, message: outcome.failure ?? "回合失败")
        }
        guard outcome.stopReason == "end_turn", let prompt = outcome.renamePrompt else { return }
        let epoch = bumpEpoch(sessionId)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.syncTitle(sessionId: sessionId, prompt: prompt, pushed: nil, rechecksLeft: TitleSync.maxPlaceholderRechecks, epoch: epoch)
        }
    }

    private func setSessionTitle(id: Any, params: [String: Any]) {
        guard let sessionId = params["sessionId"] as? String, let record = sessions.get(sessionId) else {
            transport.respondError(id: id, code: -32002, message: "未知会话")
            return
        }
        guard let raw = params["title"] as? String else {
            transport.respondError(id: id, code: -32602, message: "session/set_title 需要 title")
            return
        }
        let decision = TitleSync.step(
            prefix: prefixChoice(record: record, prompt: raw, remember: false),
            pushed: raw,
            read: .unavailable,
            prompt: record.titleSeed,
            lastSyncedTitle: record.lastSyncedTitle,
            rechecksLeft: 0
        )
        switch decision {
        case .rename(let title, _):
            transport.respond(id: id, result: ["title": title])
            let epoch = bumpEpoch(sessionId)
            DispatchQueue.global(qos: .utility).async { [weak self] in
                self?.syncTitle(
                    sessionId: sessionId,
                    prompt: record.titleSeed,
                    pushed: raw,
                    rechecksLeft: 0,
                    epoch: epoch
                )
            }
        case .skip(let reason):
            let current = record.lastSyncedTitle.isEmpty ? record.title : record.lastSyncedTitle
            transport.respond(id: id, result: ["title": current.isEmpty ? raw : current])
            note("rename skipped reason=\(reason)")
        case .recheck:
            transport.respond(id: id, result: ["title": record.title])
        }
    }

    private func syncTitle(
        sessionId: String,
        prompt: String,
        pushed: String?,
        rechecksLeft: Int,
        epoch: Int
    ) {
        guard epochCurrent(sessionId, epoch) else { return }
        guard let record = sessions.get(sessionId), !record.chatUUID.isEmpty else {
            note("rename skipped reason=no-chat")
            return
        }
        let bodyPrompt = record.titleSeed.isEmpty ? prompt : record.titleSeed
        let read = pushed == nil ? threadTitle(record) : TitleSync.Read.unavailable
        let decision = TitleSync.step(
            prefix: prefixChoice(record: record, prompt: prompt, remember: true),
            pushed: pushed,
            read: read,
            prompt: bodyPrompt,
            lastSyncedTitle: record.lastSyncedTitle,
            rechecksLeft: rechecksLeft
        )
        switch decision {
        case .recheck:
            let reason = read == .busy ? "busy" : "placeholder"
            note("rename recheck reason=\(reason) thread=\(record.t3ThreadID)")
            let delay = TitleSync.placeholderRetryDelay
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.syncTitle(
                    sessionId: sessionId,
                    prompt: prompt,
                    pushed: nil,
                    rechecksLeft: rechecksLeft - 1,
                    epoch: epoch
                )
            }
        case .skip(let reason):
            note("rename skipped reason=\(reason)")
        case .rename(let title, let source):
            guard sessions.get(sessionId)?.lastSyncedTitle != title else {
                note("rename skipped reason=unchanged")
                return
            }
            guard epochCurrent(sessionId, epoch) else { return }
            if !mock && hasActiveTurns() {
                note("rename deferred reason=turn-active")
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    self?.syncTitle(
                        sessionId: sessionId,
                        prompt: prompt,
                        pushed: pushed,
                        rechecksLeft: rechecksLeft,
                        epoch: epoch
                    )
                }
                return
            }
            let ok = driver.renameConversation(chatUUID: record.chatUUID, title: title)
            guard epochCurrent(sessionId, epoch) else {
                note("rename skipped reason=stale")
                return
            }
            if ok {
                sessions.mutate(sessionId) { stored in
                    stored.title = title
                    stored.lastSyncedTitle = title
                    stored.renamed = true
                    stored.updatedAt = Date().timeIntervalSince1970
                }
                note("rename applied chat=\(record.chatUUID) title=\(title) source=\(source)")
            } else {
                let detail = driver.renameFailure()
                note("rename failed reason=\(detail.isEmpty ? "unknown" : detail)")
            }
        }
    }

    private func threadTitle(_ record: SessionRecord) -> TitleSync.Read {
        let environment = ProcessInfo.processInfo.environment
        let threadID = record.t3ThreadID.isEmpty
            ? TitleSync.threadID(environment: environment, params: nil)
            : record.t3ThreadID
        guard !threadID.isEmpty else { return .unavailable }
        let path = TitleSync.databasePath(environment: environment, homeDirectory: NSHomeDirectory())
        return T3ThreadTitleStore.read(threadID: threadID, databasePath: path)
    }

    /// Env override wins. Otherwise the prefix saved on the session is reused,
    /// so a later turn or `session/set_title` does not fall back to `[ACP] `.
    private func prefixChoice(record: SessionRecord, prompt: String, remember: Bool) -> TitlePrefix.Choice {
        let (clientTitle, clientName) = clientSnapshot()
        let sticky = TitlePrefix.sticky(
            environment: ProcessInfo.processInfo.environment,
            stored: record.titlePrefix,
            clientTitle: clientTitle,
            clientName: clientName,
            prompt: prompt
        )
        if remember, !sticky.remember.isEmpty {
            sessions.mutate(record.sessionId) { stored in
                if stored.titlePrefix.isEmpty {
                    stored.titlePrefix = sticky.remember
                }
            }
        }
        return sticky.choice
    }

    private func bumpEpoch(_ sessionId: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let next = (syncEpoch[sessionId] ?? 0) + 1
        syncEpoch[sessionId] = next
        return next
    }

    private func epochCurrent(_ sessionId: String, _ epoch: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return syncEpoch[sessionId] == epoch
    }

    private func hasActiveTurns() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeTurnCount > 0
    }

    private func rememberClient(_ params: [String: Any]) {
        let info = params["clientInfo"] as? [String: Any] ?? [:]
        let title = info["title"] as? String ?? ""
        let name = info["name"] as? String ?? ""
        lock.lock()
        clientTitle = title
        clientName = name
        lock.unlock()
    }

    private func clientSnapshot() -> (String, String) {
        lock.lock()
        defer { lock.unlock() }
        return (clientTitle, clientName)
    }

    private func note(_ line: String) {
        turnLog.event(line)
        log(line)
    }

    private enum PermissionChoice {
        case allow
        case reject
        case cancelled
    }

    private func requestPermission(sessionId: String, approval: ApprovalRequest) -> PermissionChoice {
        let callID = "call-" + String(UUID().uuidString.prefix(8)).lowercased()
        let params: [String: Any] = [
            "sessionId": sessionId,
            "toolCall": [
                "toolCallId": callID,
                "title": approval.title,
                "kind": approval.acpKind,
                "status": "pending",
                "rawInput": approval.rawInput,
            ],
            "options": [
                ["optionId": "allow-once", "name": "Allow once", "kind": "allow_once"],
                ["optionId": "reject-once", "name": "Reject once", "kind": "reject_once"],
            ],
        ]
        turnLog.event("session/request_permission kind=\(approval.acpKind) title=\(approval.title)")
        let response = transport.sendReverseRequest(
            method: "session/request_permission",
            params: params,
            timeout: 600
        )
        turnLog.event("outcome \(TurnLog.json(response))")
        switch AcpCodec.permissionDecision(response) {
        case true:
            return .allow
        case false:
            return .reject
        case nil:
            return .cancelled
        }
    }

    private func publish(
        _ sample: TurnObservation,
        sessionId: String,
        answerMessageID: String,
        thought: inout ThoughtStream,
        answer: inout StreamingDiffEngine,
        now: TimeInterval,
        commitReflow: Bool = false
    ) -> StreamUpdate {
        for chunk in thought.pushChunks(sample.thoughtText) {
            emit(sessionId: sessionId, kind: "agent_thought_chunk", text: chunk.text, messageId: chunk.messageId)
        }
        let answerEmpty = sample.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let fastCopy = sample.hasCopyResponse
            && !sample.blocksFinish
            && !sample.stopVisible
            && !answerEmpty
            && sample.approval == nil
            && !sample.waitingForInput
        let update = answer.push(StreamSample(
            text: sample.markdown,
            stopVisible: sample.stopVisible || answerEmpty || sample.approval != nil,
            byteSize: sample.byteSize,
            now: now,
            hasCopyResponse: fastCopy
        ), commitReflow: commitReflow)
        if update.reflowed {
            turnLog.event("answer_reflow chars=\(update.authoritative.count)")
        }
        if !update.delta.isEmpty {
            emit(sessionId: sessionId, kind: "agent_message_chunk", text: update.delta, messageId: answerMessageID)
        }
        return update
    }

    private func readyToFinish(
        _ sample: TurnObservation,
        update: StreamUpdate,
        gate: inout TurnEndGate,
        now: TimeInterval
    ) -> Bool {
        let empty = sample.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return gate.ready(
            stopVisible: sample.stopVisible,
            answerEmpty: empty,
            waiting: sample.waitingForInput,
            approving: sample.approval != nil,
            updateFinished: update.finished,
            now: now
        )
    }

    private func observationLine(_ sample: TurnObservation) -> String {
        let tool = sample.approval.map { "\($0.kind):\($0.title)" } ?? "-"
        let error = sample.error.map { " error=\($0)" } ?? ""
        return "thoughtLen=\(sample.thoughtText.count) answerLen=\(sample.markdown.count) hasStop=\(sample.stopVisible) hasCopy=\(sample.hasCopyResponse) byteSize=\(sample.byteSize) waiting=\(sample.waitingForInput) stale=\(sample.blocksFinish) card=\(tool)\(error)"
    }

    private func emit(sessionId: String, kind: String, text: String, messageId: String? = nil) {
        var update: [String: Any] = [
            "sessionUpdate": kind,
            "content": [
                "type": "text",
                "text": text,
            ],
        ]
        if let messageId, !messageId.isEmpty {
            update["messageId"] = messageId
        }
        transport.notify(method: "session/update", params: [
            "sessionId": sessionId,
            "update": update,
        ])
    }

    private func cancel(_ params: [String: Any]) {
        guard let sessionId = params["sessionId"] as? String else { return }
        lock.lock()
        let control = active[sessionId]
        let isRunning = runningSessionId == sessionId
        lock.unlock()
        control?.cancel()
        if isRunning {
            let chatUUID = sessions.get(sessionId)?.chatUUID ?? ""
            _ = driver.stopConversation(chatUUID: chatUUID)
        }
    }

    private func log(_ message: String) {
        FileHandle.standardError.write(Data(("\(Product.name): " + message + "\n").utf8))
    }
}
