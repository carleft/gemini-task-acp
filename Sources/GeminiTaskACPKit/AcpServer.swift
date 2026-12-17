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

private final class AcpSessionServer {
    private let driver: AgentDriver
    private let sessions: SessionStore
    private let mock: Bool
    private let transport = JsonRpcTransport()
    private let lock = NSLock()
    private var initialized = false
    private var active: [String: TurnControl] = [:]

    init(driver: AgentDriver, sessions: SessionStore, mock: Bool) {
        self.driver = driver
        self.sessions = sessions
        self.mock = mock
    }

    func serve() -> Int32 {
        let mode = mock ? " --mock" : ""
        log("\(Product.cliVersionLine) ACP v1\(mode)")
        while let message = transport.readMessage() {
            if transport.deliverIfResponse(message) { continue }
            guard let method = message["method"] as? String else {
                if let id = message["id"] {
                    transport.respondError(id: id, code: -32600, message: "Invalid Request")
                }
                continue
            }
            let params = message["params"] as? [String: Any] ?? [:]
            if method == "session/cancel" {
                cancel(params)
                continue
            }
            guard let id = message["id"] else { continue }
            dispatch(method: method, id: id, params: params)
        }
        return 0
    }

    private func dispatch(method: String, id: Any, params: [String: Any]) {
        switch method {
        case "initialize":
            initialized = true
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
        case "session/set_mode":
            log("忽略 session/set_mode")
            var result: [String: Any] = [:]
            if let mode = params["mode"] { result["mode"] = mode }
            transport.respond(id: id, result: result)
        case "session/set_config_option":
            log("忽略 session/set_config_option")
            var result: [String: Any] = [:]
            if let configId = params["configId"] ?? params["id"] { result["configId"] = configId }
            if let value = params["value"] { result["value"] = value }
            transport.respond(id: id, result: result)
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
        let folders = FolderAuthResolver.connectedFolders()
        let mount: String
        if let found = FolderAuthResolver.bestMount(cwd: cwd, folders: folders) {
            mount = found
        } else if mock {
            mount = cwd
        } else {
            let known = folders.isEmpty ? "无" : folders.joined(separator: ", ")
            transport.respondError(
                id: id,
                code: -32602,
                message: "目录 \(cwd) 不在 Gemini 已授权的父目录里。请打开 Gemini 设置 → 任务 → 关联的文件夹，添加这个目录或其父目录后再创建会话。当前已授权：\(known)"
            )
            return
        }
        let now = Date().timeIntervalSince1970
        let model = (params["model"] as? String) ?? (params["modelId"] as? String) ?? ""
        let record = SessionRecord(
            sessionId: "sess_" + String(UUID().uuidString.prefix(12)).lowercased(),
            chatUUID: "",
            cwd: cwd,
            mountDir: mount,
            model: model.trimmingCharacters(in: .whitespacesAndNewlines),
            title: "",
            createdAt: now,
            updatedAt: now,
            turnCount: 0
        )
        sessions.upsert(record)
        var result: [String: Any] = ["sessionId": record.sessionId]
        if !record.model.isEmpty {
            result["models"] = [
                "currentModelId": record.model,
                "availableModels": [["modelId": record.model, "name": record.model]],
            ]
        } else if let current = driver.health().model, !current.isEmpty {
            result["models"] = [
                "currentModelId": current,
                "availableModels": [["modelId": current, "name": current]],
            ]
        }
        transport.respond(id: id, result: result)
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
        sessions.upsert(record)
        transport.respond(id: id, result: [:])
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
        let control = TurnControl()
        lock.lock()
        if active[sessionId] != nil {
            lock.unlock()
            transport.respondError(id: id, code: -32603, message: "这个会话已有正在进行的回合")
            return
        }
        active[sessionId] = control
        lock.unlock()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let outcome = self.runTurn(record: record, text: text, control: control)
            self.lock.lock()
            self.active[sessionId] = nil
            self.lock.unlock()
            switch outcome {
            case .stop(let reason):
                self.transport.respond(id: id, result: ["stopReason": reason])
            case .failure(let message):
                self.transport.respondError(id: id, code: -32603, message: message)
            }
        }
    }

    private enum TurnOutcome {
        case stop(String)
        case failure(String)
    }

    private func runTurn(record: SessionRecord, text: String, control: TurnControl) -> TurnOutcome {
        if control.isCancelled() { return .stop("cancelled") }
        var stored = record
        let firstTurn = stored.chatUUID.isEmpty
        let prompt = firstTurn ? "[Working Directory: \(stored.cwd)]\n\n\(text)" : text
        let chatUUID: String
        do {
            chatUUID = try driver.submit(
                existingChatUUID: stored.chatUUID,
                mountDir: firstTurn ? stored.mountDir : "",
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
        if stored.title.isEmpty {
            stored.title = String(text.replacingOccurrences(of: "\n", with: " ").prefix(80))
        }
        sessions.upsert(stored)

        var engine = StreamingDiffEngine()
        var asked: String?
        var lastLog = Date.distantPast
        let deadline = Date().addingTimeInterval(180)
        while Date() < deadline {
            if control.isCancelled() {
                _ = driver.stopConversation(chatUUID: chatUUID)
                return .stop("cancelled")
            }
            let sample = driver.observation(chatUUID: chatUUID)
            if Date().timeIntervalSince(lastLog) > 2 {
                lastLog = Date()
                log("observe chars=\(sample.markdown.count) stop=\(sample.stopVisible) bytes=\(sample.byteSize) tool=\(sample.toolCommand ?? "-")")
            }
            if let command = sample.toolCommand {
                if asked != command {
                    asked = command
                    switch requestPermission(sessionId: stored.sessionId, command: command) {
                    case .allow:
                        _ = driver.resolveToolCard(allow: true)
                    case .reject:
                        _ = driver.resolveToolCard(allow: false)
                    case .cancelled:
                        _ = driver.stopConversation(chatUUID: chatUUID)
                        return .stop("cancelled")
                    }
                }
                Thread.sleep(forTimeInterval: driver.pollInterval)
                continue
            }
            asked = nil
            let update = engine.push(StreamSample(
                text: sample.markdown,
                stopVisible: sample.stopVisible,
                byteSize: sample.byteSize,
                now: Date().timeIntervalSince1970
            ))
            if !update.delta.isEmpty {
                emitChunk(sessionId: stored.sessionId, text: update.delta)
            }
            if update.finished {
                if control.isCancelled() {
                    _ = driver.stopConversation(chatUUID: chatUUID)
                    return .stop("cancelled")
                }
                stored.updatedAt = Date().timeIntervalSince1970
                sessions.upsert(stored)
                return .stop("end_turn")
            }
            Thread.sleep(forTimeInterval: driver.pollInterval)
        }
        _ = driver.stopConversation(chatUUID: chatUUID)
        return .failure("回合在 180 秒内没有结束")
    }

    private enum PermissionChoice {
        case allow
        case reject
        case cancelled
    }

    private func requestPermission(sessionId: String, command: String) -> PermissionChoice {
        let callID = "call-" + String(UUID().uuidString.prefix(8)).lowercased()
        let params: [String: Any] = [
            "sessionId": sessionId,
            "toolCall": [
                "toolCallId": callID,
                "title": "要运行 \"\(command)\" 吗？",
                "kind": "execute",
                "status": "pending",
                "rawInput": ["command": command],
            ],
            "options": [
                ["optionId": "allow-once", "name": "Allow once", "kind": "allow_once"],
                ["optionId": "reject-once", "name": "Reject once", "kind": "reject_once"],
            ],
        ]
        let response = transport.sendReverseRequest(
            method: "session/request_permission",
            params: params,
            timeout: 600
        )
        switch AcpCodec.permissionDecision(response) {
        case true:
            return .allow
        case false:
            return .reject
        case nil:
            return .cancelled
        }
    }

    private func emitChunk(sessionId: String, text: String) {
        transport.notify(method: "session/update", params: [
            "sessionId": sessionId,
            "update": [
                "sessionUpdate": "agent_message_chunk",
                "content": [
                    "type": "text",
                    "text": text,
                ],
            ],
        ])
    }

    private func cancel(_ params: [String: Any]) {
        guard let sessionId = params["sessionId"] as? String else { return }
        lock.lock()
        let control = active[sessionId]
        lock.unlock()
        control?.cancel()
        let chatUUID = sessions.get(sessionId)?.chatUUID ?? ""
        _ = driver.stopConversation(chatUUID: chatUUID)
    }

    private func log(_ message: String) {
        FileHandle.standardError.write(Data(("\(Product.name): " + message + "\n").utf8))
    }
}
