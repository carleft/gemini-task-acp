import Foundation
import SQLite3

final class AcpServerTests {
    func runAll() throws {
        try testTurnTimeoutIsOptionalAndConfigurable()
        try testPersistentObservationErrorEndsTurnAfterGrace()
        try testTransientObservationErrorDoesNotEndTurn()
        try testKeychainWaitEmitsAcpMessage()
        try testStoreQueries()
        testNewEnvPrefixWins()
        testTurnTimeoutAndErrorGraceConfiguration()
        testModelCatalogOrderAndOverride()
        try testNewAndResumeReturnStaticCatalogWithoutPrewarm()
        testAcpNegotiationAndPromptText()
        testPermissionDecision()
        testDoctorReportsSignedOutState()
        try testTurnLogRollsAndReplaces()
        try testTurnLogSerializesConcurrentWrites()
        try testStoreMaxRowIDAndAfterRowID()
        try testEventMonitorAndWALWatcherWakeup()
        try testWALWatcherReentrantDeinitDoesNotDeadlock()
        try testSessionCloseReleasesDriver()
        try testCloseDuringTurnDefersRelease()
        try testLocalSetTitleUpdatesSessionRecord()
    }

    func testTurnTimeoutIsOptionalAndConfigurable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-timeout-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cwd = root.appendingPathComponent("t3home/scratch/2026-12-18-timeout")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        withEnvironment([
            "T3CODE_HOME": root.appendingPathComponent("t3home").path,
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
            "GEMINI_TASK_ACP_TURN_TIMEOUT": "0.3",
        ]) {
            let driver = MockAgentDriver()
            let transport = RecordingTransport()
            let server = AcpSessionServer(
                driver: driver,
                sessions: SessionStore(directory: root.appendingPathComponent("state"), environment: [:]),
                mock: false,
                transport: transport
            )
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
            server.handle([
                "jsonrpc": "2.0",
                "id": 2,
                "method": "session/new",
                "params": ["cwd": cwd.path, "mcpServers": []],
            ])
            let sessionId = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
            XCTAssertFalse(sessionId.isEmpty)
            server.handle([
                "jsonrpc": "2.0",
                "id": 3,
                "method": "session/prompt",
                "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "[mock-stall]"]]],
            ])
            let finished = transport.waitForResponse(id: 3, timeout: 5)
            let message = (finished?["error"] as? [String: Any])?["message"] as? String ?? ""
            XCTAssertTrue(message.contains("0.3 秒"), message)
        }
    }

    func testPersistentObservationErrorEndsTurnAfterGrace() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-error-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cwd = root.appendingPathComponent("t3home/scratch/2026-12-18-error")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        withEnvironment([
            "T3CODE_HOME": root.appendingPathComponent("t3home").path,
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
            "GEMINI_TASK_ACP_ERROR_GRACE": "0.2",
        ]) {
            let driver = MockAgentDriver()
            driver.setObservationError("Gemini 不可用")
            let transport = RecordingTransport()
            let server = AcpSessionServer(
                driver: driver,
                sessions: SessionStore(directory: root.appendingPathComponent("state"), environment: [:]),
                mock: false,
                transport: transport
            )
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
            server.handle([
                "jsonrpc": "2.0",
                "id": 2,
                "method": "session/new",
                "params": ["cwd": cwd.path, "mcpServers": []],
            ])
            let sessionId = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
            server.handle([
                "jsonrpc": "2.0",
                "id": 3,
                "method": "session/prompt",
                "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "hello"]]],
            ])
            let finished = transport.waitForResponse(id: 3, timeout: 5)
            let message = (finished?["error"] as? [String: Any])?["message"] as? String ?? ""
            XCTAssertEqual(message, "Gemini 不可用")
        }
    }

    func testTransientObservationErrorDoesNotEndTurn() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-transient-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cwd = root.appendingPathComponent("t3home/scratch/2026-12-18-transient")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        withEnvironment([
            "T3CODE_HOME": root.appendingPathComponent("t3home").path,
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
            "GEMINI_TASK_ACP_ERROR_GRACE": "5.0",
        ]) {
            let driver = MockAgentDriver()
            driver.setObservationError("没有主窗口")
            let transport = RecordingTransport()
            let server = AcpSessionServer(
                driver: driver,
                sessions: SessionStore(directory: root.appendingPathComponent("state"), environment: [:]),
                mock: false,
                transport: transport
            )
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
            server.handle([
                "jsonrpc": "2.0",
                "id": 2,
                "method": "session/new",
                "params": ["cwd": cwd.path, "mcpServers": []],
            ])
            let sessionId = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
            server.handle([
                "jsonrpc": "2.0",
                "id": 3,
                "method": "session/prompt",
                "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "hello"]]],
            ])
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.1) {
                driver.setObservationError(nil)
            }
            let finished = transport.waitForResponse(id: 3, timeout: 5)
            let stopReason = (finished?["result"] as? [String: Any])?["stopReason"] as? String
            XCTAssertEqual(stopReason, "end_turn")
        }
    }

    func testKeychainWaitEmitsAcpMessage() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-keychain-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cwd = root.appendingPathComponent("t3home/scratch/2026-12-21-keychain")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        withEnvironment([
            "T3CODE_HOME": root.appendingPathComponent("t3home").path,
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
            "GEMINI_TASK_ACP_TURN_TIMEOUT": "5",
        ]) {
            let driver = MockAgentDriver()
            let transport = RecordingTransport()
            let server = AcpSessionServer(
                driver: driver,
                sessions: SessionStore(directory: root.appendingPathComponent("state"), environment: [:]),
                mock: false,
                transport: transport
            )
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
            server.handle([
                "jsonrpc": "2.0",
                "id": 2,
                "method": "session/new",
                "params": ["cwd": cwd.path, "mcpServers": []],
            ])
            let sessionId = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
            XCTAssertFalse(sessionId.isEmpty)
            server.handle([
                "jsonrpc": "2.0",
                "id": 3,
                "method": "session/prompt",
                "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "[mock-stall]"]]],
            ])
            let startDeadline = Date().addingTimeInterval(2)
            while server.runningSessionId != sessionId && Date() < startDeadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
            XCTAssertEqual(server.runningSessionId, sessionId)

            driver.simulateKeychainInteraction(.waitingForUser)
            XCTAssertTrue(waitForMessage(transport, containing: "Keychain", timeout: 2))
            driver.simulateKeychainInteraction(.authorized)
            XCTAssertTrue(waitForMessage(transport, containing: "已获得 Keychain", timeout: 2))

            server.handle(["jsonrpc": "2.0", "method": "session/cancel", "params": ["sessionId": sessionId]])
            _ = transport.waitForResponse(id: 3, timeout: 3)

            let keychainChunks: [(messageId: String, sessionId: String, text: String)] =
                transport.recordedUpdates().compactMap { item in
                    guard let params = item["params"] as? [String: Any],
                          let update = params["update"] as? [String: Any],
                          update["sessionUpdate"] as? String == "agent_message_chunk",
                          let messageId = update["messageId"] as? String,
                          messageId.hasPrefix("keychain-"),
                          let content = update["content"] as? [String: Any],
                          let text = content["text"] as? String,
                          let updateSessionId = params["sessionId"] as? String else {
                        return nil
                    }
                    return (messageId, updateSessionId, text)
                }
            XCTAssertEqual(Set(keychainChunks.map(\.messageId)).count, 1)
            XCTAssertEqual(Set(keychainChunks.map(\.sessionId)), [sessionId])
            let text = keychainChunks.map(\.text).joined()
            XCTAssertTrue(text.contains("等待"))
            XCTAssertTrue(text.contains("已获得 Keychain 访问权限"))
        }
    }

    private func waitForMessage(
        _ transport: RecordingTransport,
        containing needle: String,
        timeout: TimeInterval
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if transport.recordedMessageText().contains(needle) { return true }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return transport.recordedMessageText().contains(needle)
    }

    func testStoreQueries() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-\(UUID().uuidString).store")
        defer { try? FileManager.default.removeItem(at: url) }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
        CREATE TABLE ZCHATINFOSTOREDMODEL (ZCHATUUID TEXT, ZROBINCONVERSATIONID TEXT, ZENCRYPTEDPROTOBYTES BLOB);
        CREATE TABLE ZCHATMESSAGESTOREDMODEL (
          ZCHATUUID TEXT, ZISUSERTURN INTEGER, ZMESSAGEINDEX INTEGER, ZBYTESIZE INTEGER, ZENCRYPTEDPROTOBYTES BLOB
        );
        INSERT INTO ZCHATINFOSTOREDMODEL VALUES ('c_old', '', NULL);
        INSERT INTO ZCHATINFOSTOREDMODEL VALUES ('c_new', 'c_robin', NULL);
        INSERT INTO ZCHATMESSAGESTOREDMODEL VALUES ('c_new', 1, 1, 10, NULL);
        INSERT INTO ZCHATMESSAGESTOREDMODEL VALUES ('c_new', 0, 2, 20, NULL);
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        let reader = try ChatStoreReader(path: url.path)
        XCTAssertEqual(try reader.latestChatUUID(), Optional("c_new"))
        XCTAssertEqual(try reader.messageCount(chatUUID: "c_new"), 2)
        XCTAssertEqual(try reader.messageCount(chatUUID: "missing"), 0)
        let recent = try reader.recentChats(limit: 1)
        XCTAssertEqual(recent, [ChatIDRow(chatUUID: "c_new", robinConversationID: "c_robin")])
    }

    func testNewEnvPrefixWins() {
        let resolved = AccountResolver.resolveStore(
            home: "/tmp/unused-home",
            environment: [
                "GEMINI_TASK_ACP_CHAT_STORE": "/tmp/new.store",
                "GEMDEX_CHAT_STORE": "/tmp/old.store",
                "GEMINI_TASK_ACP_USER_ALIAS": "user-new",
                "GEMDEX_USER_ALIAS": "user-old",
            ]
        )
        XCTAssertEqual(resolved.path, "/tmp/new.store")
        XCTAssertEqual(resolved.alias, "user-new")
        XCTAssertEqual(resolved.aliasSource, "GEMINI_TASK_ACP_USER_ALIAS")
    }

    func testTurnTimeoutAndErrorGraceConfiguration() {
        XCTAssertNil(RuntimeConfig.turnTimeout(environment: [:]))
        XCTAssertNil(RuntimeConfig.turnTimeout(environment: ["GEMINI_TASK_ACP_TURN_TIMEOUT": "0"]))
        XCTAssertNil(RuntimeConfig.turnTimeout(environment: ["GEMINI_TASK_ACP_TURN_TIMEOUT": "-5"]))
        XCTAssertEqual(RuntimeConfig.turnTimeout(environment: ["GEMINI_TASK_ACP_TURN_TIMEOUT": "600"]), 600)
        XCTAssertEqual(RuntimeConfig.turnTimeout(environment: ["GEMDEX_TURN_TIMEOUT": "30"]), 30)
        XCTAssertEqual(RuntimeConfig.errorGrace(environment: [:]), 15)
        XCTAssertEqual(RuntimeConfig.errorGrace(environment: ["GEMINI_TASK_ACP_ERROR_GRACE": "2.5"]), 2.5)
        XCTAssertEqual(RuntimeConfig.errorGrace(environment: ["GEMINI_TASK_ACP_ERROR_GRACE": "0"]), 0)
        XCTAssertEqual(RuntimeConfig.errorGrace(environment: ["GEMINI_TASK_ACP_ERROR_GRACE": "-1"]), 15)
        XCTAssertEqual(RuntimeConfig.errorGrace(environment: ["GEMINI_TASK_ACP_ERROR_GRACE": "abc"]), 15)
    }

    func testModelCatalogOrderAndOverride() {
        XCTAssertEqual(ModelCatalog.names(current: "Neon", environment: [:]), ["Neon", "Hydrogen"])
        XCTAssertEqual(ModelCatalog.names(current: "Hydrogen", environment: [:]), ["Hydrogen", "Neon"])
        XCTAssertEqual(ModelCatalog.names(current: "Fast", environment: [:]), ["Fast", "Neon", "Hydrogen"])
        XCTAssertEqual(
            ModelCatalog.names(current: "Neon", environment: ["GEMINI_TASK_ACP_MODELS": "Flash, Neon, flash"]),
            ["Neon", "Flash"]
        )
        XCTAssertEqual(
            ModelCatalog.names(current: nil, environment: ["GEMINI_TASK_ACP_MODELS": "Pro"]),
            ["Pro"]
        )
        let state = ModelCatalog.state(selected: "Hydrogen", environment: [:])
        let option = state.configOptions[0]
        XCTAssertEqual(option["id"] as? String, "model")
        XCTAssertEqual(option["category"] as? String, "model")
        XCTAssertEqual(option["type"] as? String, "select")
        XCTAssertEqual(option["currentValue"] as? String, "Hydrogen")
        XCTAssertEqual(state.models["currentModelId"] as? String, "Hydrogen")
    }

    func testNewAndResumeReturnStaticCatalogWithoutPrewarm() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-prepare-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let t3Home = root.appendingPathComponent("t3home")
        let scratchCwd = t3Home.appendingPathComponent("scratch/2026-12-19-prep")
        let workspaceCwd = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: scratchCwd, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workspaceCwd, withIntermediateDirectories: true)
        let plist = root.appendingPathComponent("empty.plist")
        XCTAssertTrue(NSDictionary().write(toFile: plist.path, atomically: true))

        withEnvironment([
            "T3CODE_HOME": t3Home.path,
            "GEMINI_TASK_ACP_PLIST": plist.path,
            "GEMINI_TASK_ACP_USER_ALIAS": "user9",
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
        ]) {
            let driver = MockAgentDriver()
            driver.setMockCurrentModel("Neon")
            let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
            let transport = RecordingTransport()
            let server = AcpSessionServer(driver: driver, sessions: store, mock: false, transport: transport)
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])

            // 1. session/new returns static catalog immediately with zero AX/prewarm.
            server.handle([
                "jsonrpc": "2.0",
                "id": 2,
                "method": "session/new",
                "params": ["cwd": scratchCwd.path, "mcpServers": []],
            ])
            let created = transport.response(id: 2)
            let createdResult = created?["result"] as? [String: Any]
            let newSessionId = createdResult?["sessionId"] as? String ?? ""
            XCTAssertFalse(newSessionId.isEmpty)
            let createdModels = (createdResult?["models"] as? [String: Any])?["availableModels"] as? [[String: Any]] ?? []
            XCTAssertEqual(createdModels.compactMap { $0["modelId"] as? String }, ["Neon", "Hydrogen"])
            XCTAssertEqual((createdResult?["models"] as? [String: Any])?["currentModelId"] as? String, "Neon")
            XCTAssertEqual(driver.recordedSubmissions().count, 0)

            // 2. session/resume on an existing chat returns static catalog with zero AX/prewarm.
            let existing = SessionRecord(
                sessionId: "sess_existing",
                chatUUID: "chat-abc-123",
                cwd: FolderAuthResolver.canonical(workspaceCwd.path),
                mountDir: nil,
                model: "Neon",
                title: "Existing",
                createdAt: 1,
                updatedAt: 1,
                turnCount: 2
            )
            store.upsert(existing)
            server.handle([
                "jsonrpc": "2.0",
                "id": 4,
                "method": "session/resume",
                "params": ["sessionId": "sess_existing"],
            ])
            let resumed = transport.response(id: 4)
            let resumedResult = resumed?["result"] as? [String: Any]
            let resumedModels = (resumedResult?["models"] as? [String: Any])?["availableModels"] as? [[String: Any]] ?? []
            XCTAssertEqual(resumedModels.compactMap { $0["modelId"] as? String }, ["Neon", "Hydrogen"])
            XCTAssertEqual(driver.recordedSubmissions().count, 0)

            // 3. session/set_config_option switches active model cleanly.
            server.handle([
                "jsonrpc": "2.0",
                "id": 5,
                "method": "session/set_config_option",
                "params": ["sessionId": "sess_existing", "configId": "model", "value": "Hydrogen"],
            ])
            let switched = transport.response(id: 5)
            let switchedModels = ((switched?["result"] as? [String: Any])?["models"] as? [String: Any])?["availableModels"] as? [[String: Any]] ?? []
            XCTAssertEqual(switchedModels.compactMap { $0["modelId"] as? String }, ["Hydrogen", "Neon"])
        }
    }

    func testAcpNegotiationAndPromptText() {
        XCTAssertEqual(AcpCodec.negotiatedVersion(2), 1)
        XCTAssertEqual(AcpCodec.negotiatedVersion(1), 1)
        XCTAssertEqual(AcpCodec.negotiatedVersion(0), 1)
        let result = AcpCodec.initializeResult(requestedVersion: 2)
        XCTAssertEqual(result["protocolVersion"] as? Int, 1)
        let info = result["agentInfo"] as? [String: Any]
        XCTAssertEqual(info?["name"] as? String, "gemini-task-acp")
        XCTAssertEqual(info?["version"] as? String, "0.1.0")
        let capabilities = result["agentCapabilities"] as? [String: Any]
        XCTAssertEqual(capabilities?["loadSession"] as? Bool, false)
        let prompt = capabilities?["promptCapabilities"] as? [String: Any]
        let sessionCaps = capabilities?["sessionCapabilities"] as? [String: Any]
        let titleCap = sessionCaps?["title"] as? [String: Any]
        XCTAssertEqual(titleCap?.isEmpty, true)
        XCTAssertEqual(prompt?["image"] as? Bool, true)
        XCTAssertEqual(prompt?["audio"] as? Bool, false)
        XCTAssertEqual(prompt?["embeddedContext"] as? Bool, true)
        let methods = result["authMethods"] as? [Any]
        XCTAssertEqual(methods?.count, 0)
        let blocks: [Any] = [
            ["type": "text", "text": "hello"],
            ["type": "resource", "resource": ["uri": "file:///tmp/a.py", "text": "print(1)"]],
            ["type": "resource_link", "uri": "file:///tmp/b.py", "name": "b.py"],
        ]
        XCTAssertEqual(AcpCodec.promptText(blocks), "hello\n\nprint(1)\n\nb.py file:///tmp/b.py")
    }

    func testPermissionDecision() {
        let allow = AcpCodec.permissionDecision([
            "result": ["outcome": ["outcome": "selected", "optionId": "allow-once"]],
        ])
        XCTAssertTrue(allow == true)
        let allowKind = AcpCodec.permissionDecision([
            "result": ["outcome": "allow_once"],
        ])
        XCTAssertTrue(allowKind == true)
        let reject = AcpCodec.permissionDecision([
            "result": ["outcome": ["outcome": "selected", "optionId": "reject-once"]],
        ])
        XCTAssertTrue(reject == false)
        XCTAssertNil(AcpCodec.permissionDecision([
            "result": ["outcome": ["outcome": "cancelled"]],
        ]))
        XCTAssertNil(AcpCodec.permissionDecision(nil))
    }

    func testDoctorReportsSignedOutState() {
        var report = EnvironmentReport()
        report.accessibilityTrusted = true
        report.geminiInstalled = true
        report.geminiRunning = true
        report.mainWindow = true
        report.storeReadable = true
        XCTAssertTrue(report.ready)
        report.geminiSignedIn = false
        XCTAssertFalse(report.ready)
        XCTAssertEqual(report.jsonObject()["geminiSignedIn"] as? Bool, false)
        XCTAssertTrue(report.text().contains("登录: 未登录"))
        report.geminiSignedIn = true
        XCTAssertTrue(report.ready)
        XCTAssertTrue(report.text().contains("登录: 已登录"))
    }

    func testTurnLogRollsAndReplaces() throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("gemini-task-acp-log-\(UUID().uuidString).log").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let log = TurnLog(environment: ["GEMINI_TASK_ACP_LOG": path])
        log.begin(sessionId: "sess", chatUUID: "c_1", prompt: "first\nline")
        log.event("approval kind=folder title=Allow access to AI")
        log.event("approval kind=folder title=Allow access to AI")
        var text = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertEqual(text.components(separatedBy: "\n").filter { !$0.isEmpty }.count, 2)
        log.begin(sessionId: "sess", chatUUID: "c_7a79c3593fb987dd", prompt: "看下我电脑上的ai项目")
        text = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertTrue(text.contains("c_7a79c3593fb987dd"))
        XCTAssertFalse(text.contains("first line"))
        for index in 0..<210 {
            log.event("thoughtLen=\(index) answerLen=0 hasStop=true hasCopy=false byteSize=1")
        }
        text = try String(contentsOfFile: path, encoding: .utf8)
        let lines = text.components(separatedBy: "\n").filter { !$0.isEmpty }
        XCTAssertEqual(lines.count, 200)
        XCTAssertTrue(text.contains("thoughtLen=209"))
    }

    func testTurnLogSerializesConcurrentWrites() throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("gemini-task-acp-log-\(UUID().uuidString).log").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let log = TurnLog(environment: ["GEMINI_TASK_ACP_LOG": path])
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "turn-log-race", attributes: .concurrent)
        for index in 0..<48 {
            group.enter()
            queue.async {
                if index % 8 == 0 {
                    log.begin(sessionId: "sess", chatUUID: "c_\(index)", prompt: "prompt \(index)")
                }
                log.event("event \(index) answerLen=\(index)")
                group.leave()
            }
        }
        group.wait()
        let text = try String(contentsOfFile: path, encoding: .utf8)
        let lines = text.components(separatedBy: "\n").filter { !$0.isEmpty }
        XCTAssertFalse(lines.isEmpty)
        XCTAssertTrue(lines.count <= 200)
    }

    func testStoreMaxRowIDAndAfterRowID() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-rowid-\(UUID().uuidString).store")
        defer { try? FileManager.default.removeItem(at: url) }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
        CREATE TABLE ZCHATINFOSTOREDMODEL (ZCHATUUID TEXT, ZROBINCONVERSATIONID TEXT, ZENCRYPTEDPROTOBYTES BLOB);
        INSERT INTO ZCHATINFOSTOREDMODEL VALUES ('c_1', '', NULL);
        INSERT INTO ZCHATINFOSTOREDMODEL VALUES ('c_2', '', NULL);
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        let reader = try ChatStoreReader(path: url.path)
        let before = try reader.maxChatRowID()
        XCTAssertEqual(before, 2)
        XCTAssertNil(try reader.latestChatUUID(afterRowID: before))
        XCTAssertEqual(sqlite3_exec(db, "INSERT INTO ZCHATINFOSTOREDMODEL VALUES ('c_3', '', NULL);", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(try reader.latestChatUUID(afterRowID: before), Optional("c_3"))
    }

    func testEventMonitorAndWALWatcherWakeup() throws {
        let monitor = WALEventSignal()
        defer { monitor.stop() }
        let gen = monitor.currentGeneration()
        let started = CFAbsoluteTimeGetCurrent()
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.04) {
            monitor.signal()
        }
        let woke = monitor.wait(after: gen, timeout: 1.5, coalesce: 0.005)
        let elapsed = CFAbsoluteTimeGetCurrent() - started
        XCTAssertTrue(woke)
        XCTAssertTrue(elapsed < 0.6, "expected fast wakeup, took \(elapsed)s")

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-wal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let storePath = dir.appendingPathComponent("ChatInfo2.store").path
        let walPath = storePath + "-wal"
        FileManager.default.createFile(atPath: storePath, contents: Data())
        FileManager.default.createFile(atPath: walPath, contents: Data())
        let walSignal = DispatchSemaphore(value: 0)
        let watcher = WALWatcher {
            walSignal.signal()
        }
        defer { watcher.stop() }
        watcher.watch(storePath: storePath)
        usleep(40_000)
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: walPath))
        handle.seekToEndOfFile()
        handle.write(Data("wal-frame".utf8))
        try handle.close()
        XCTAssertEqual(walSignal.wait(timeout: .now() + 1.0), .success)
    }

    func testWALWatcherReentrantDeinitDoesNotDeadlock() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-wal-deinit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let storePath = dir.appendingPathComponent("ChatInfo2.store").path
        let walPath = storePath + "-wal"
        FileManager.default.createFile(atPath: storePath, contents: Data())
        FileManager.default.createFile(atPath: walPath, contents: Data())

        let done = DispatchSemaphore(value: 0)
        var holder: WALWatcher?
        holder = WALWatcher {
            // Releasing the last reference inside the watcher's own queue must not deadlock in deinit -> stop().
            holder = nil
            done.signal()
        }
        holder?.watch(storePath: storePath)
        usleep(40_000)
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: walPath))
        handle.seekToEndOfFile()
        handle.write(Data("trigger".utf8))
        try handle.close()
        XCTAssertEqual(done.wait(timeout: .now() + 1.5), .success)
    }

    func testSessionCloseReleasesDriver() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("close-release-\(UUID().uuidString)")
        let t3Home = root.appendingPathComponent("t3home")
        let scratchCwd = t3Home.appendingPathComponent("scratch/2026-12-20-close")
        try FileManager.default.createDirectory(at: scratchCwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plist = root.appendingPathComponent("empty.plist")
        XCTAssertTrue(NSDictionary().write(toFile: plist.path, atomically: true))

        final class CloseTrackingDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.02
            private let lock = NSLock()
            private var released: [String] = []

            func releasedSessions() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return released
            }

            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                existingChatUUID.isEmpty ? "chat-close-1" : existingChatUUID
            }
            func observation(chatUUID: String) -> TurnObservation {
                TurnObservation(markdown: "done", stopVisible: false, byteSize: 4, replyFromDB: true, dbCompletion: .complete)
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult { .success }
            func stopConversation(chatUUID: String) -> Bool { true }
            func releaseSession(chatUUID: String) {
                lock.lock()
                released.append(chatUUID)
                lock.unlock()
            }
        }

        withEnvironment([
            "T3CODE_HOME": t3Home.path,
            "GEMINI_TASK_ACP_PLIST": plist.path,
            "GEMINI_TASK_ACP_USER_ALIAS": "user9",
        ]) {
            let driver = CloseTrackingDriver()
            let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
            let transport = RecordingTransport()
            let server = AcpSessionServer(driver: driver, sessions: store, mock: false, transport: transport)
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1, "clientInfo": ["name": "T3 Code"]]])
            server.handle([
                "jsonrpc": "2.0",
                "id": 2,
                "method": "session/new",
                "params": ["cwd": scratchCwd.path, "mcpServers": []],
            ])
            let sessionId = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
            XCTAssertFalse(sessionId.isEmpty)
            server.handle([
                "jsonrpc": "2.0",
                "id": 3,
                "method": "session/prompt",
                "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "hello"]]],
            ])
            let finished = transport.waitForResponse(id: 3, timeout: 3.0)
            XCTAssertEqual((finished?["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")
            server.handle([
                "jsonrpc": "2.0",
                "id": 4,
                "method": "session/close",
                "params": ["sessionId": sessionId],
            ])
            let closeResp = transport.waitForResponse(id: 4, timeout: 3)
            XCTAssertNotNil(closeResp)
            XCTAssertNil(closeResp?["error"])
            XCTAssertEqual(driver.releasedSessions(), ["chat-close-1"])
        }
    }

    func testCloseDuringTurnDefersRelease() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("close-during-turn-\(UUID().uuidString)")
        let t3Home = root.appendingPathComponent("t3home")
        let scratchCwd = t3Home.appendingPathComponent("scratch/2026-12-20-hold")
        try FileManager.default.createDirectory(at: scratchCwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plist = root.appendingPathComponent("empty.plist")
        XCTAssertTrue(NSDictionary().write(toFile: plist.path, atomically: true))

        final class HoldDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.02
            private let lock = NSLock()
            private var observed = false
            private var released: [String] = []
            let sawObservation = DispatchSemaphore(value: 0)
            let releaseObservation = DispatchSemaphore(value: 0)

            func releasedSessions() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return released
            }

            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                existingChatUUID.isEmpty ? "chat-hold-1" : existingChatUUID
            }
            func observation(chatUUID: String) -> TurnObservation {
                lock.lock()
                let first = !observed
                observed = true
                lock.unlock()
                if first {
                    sawObservation.signal()
                    _ = releaseObservation.wait(timeout: .now() + 5)
                }
                return TurnObservation(markdown: "partial", stopVisible: true, byteSize: 7, replyFromDB: true, dbCompletion: .streaming)
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult { .success }
            func stopConversation(chatUUID: String) -> Bool { true }
            func releaseSession(chatUUID: String) {
                lock.lock()
                released.append(chatUUID)
                lock.unlock()
            }
        }

        withEnvironment([
            "T3CODE_HOME": t3Home.path,
            "GEMINI_TASK_ACP_PLIST": plist.path,
            "GEMINI_TASK_ACP_USER_ALIAS": "user9",
        ]) {
            let driver = HoldDriver()
            let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
            let transport = RecordingTransport()
            let server = AcpSessionServer(driver: driver, sessions: store, mock: false, transport: transport)
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1, "clientInfo": ["name": "T3 Code"]]])
            server.handle([
                "jsonrpc": "2.0",
                "id": 2,
                "method": "session/new",
                "params": ["cwd": scratchCwd.path, "mcpServers": []],
            ])
            let sessionId = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
            XCTAssertFalse(sessionId.isEmpty)
            server.handle([
                "jsonrpc": "2.0",
                "id": 3,
                "method": "session/prompt",
                "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "hello"]]],
            ])
            XCTAssertEqual(driver.sawObservation.wait(timeout: .now() + 3), .success)
            server.handle(["jsonrpc": "2.0", "id": 4, "method": "session/close", "params": ["sessionId": sessionId]])
            XCTAssertEqual(driver.releasedSessions(), [])
            driver.releaseObservation.signal()
            let promptResp = transport.waitForResponse(id: 3, timeout: 3)
            XCTAssertEqual((promptResp?["result"] as? [String: Any])?["stopReason"] as? String, "cancelled")
            let closeResp = transport.waitForResponse(id: 4, timeout: 3)
            XCTAssertNotNil(closeResp, "session/close must deliver a response after the turn exits")
            XCTAssertNil(closeResp?["error"])
            XCTAssertNotNil(closeResp?["result"])
            XCTAssertEqual(driver.releasedSessions(), ["chat-hold-1"])
        }
    }

    func testLocalSetTitleUpdatesSessionRecord() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("local-set-title-\(UUID().uuidString)")
        let t3Home = root.appendingPathComponent("t3home")
        let scratchCwd = t3Home.appendingPathComponent("scratch/2026-12-20-title")
        try FileManager.default.createDirectory(at: scratchCwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plist = root.appendingPathComponent("empty.plist")
        XCTAssertTrue(NSDictionary().write(toFile: plist.path, atomically: true))

        final class HoldDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.02
            private let lock = NSLock()
            private var observed = false
            let sawObservation = DispatchSemaphore(value: 0)
            let releaseObservation = DispatchSemaphore(value: 0)

            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                existingChatUUID.isEmpty ? "chat-title-1" : existingChatUUID
            }
            func observation(chatUUID: String) -> TurnObservation {
                lock.lock()
                let first = !observed
                observed = true
                lock.unlock()
                if first {
                    sawObservation.signal()
                    _ = releaseObservation.wait(timeout: .now() + 5)
                    return TurnObservation(markdown: "partial", stopVisible: true, byteSize: 7, replyFromDB: true, dbCompletion: .streaming)
                }
                return TurnObservation(markdown: "done", stopVisible: false, byteSize: 4, replyFromDB: true, dbCompletion: .complete)
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult { .success }
            func stopConversation(chatUUID: String) -> Bool { true }
        }

        withEnvironment([
            "T3CODE_HOME": t3Home.path,
            "GEMINI_TASK_ACP_PLIST": plist.path,
            "GEMINI_TASK_ACP_USER_ALIAS": "user9",
        ]) {
            let driver = HoldDriver()
            let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
            let transport = RecordingTransport()
            let server = AcpSessionServer(driver: driver, sessions: store, mock: false, transport: transport)
            server.handle([
                "jsonrpc": "2.0", "id": 1, "method": "initialize",
                "params": ["protocolVersion": 1, "clientInfo": ["name": "T3 Code"]],
            ])
            server.handle([
                "jsonrpc": "2.0", "id": 2, "method": "session/new",
                "params": ["cwd": scratchCwd.path, "mcpServers": []],
            ])
            let sessionId = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
            XCTAssertFalse(sessionId.isEmpty)

            server.handle([
                "jsonrpc": "2.0", "id": 3, "method": "session/set_title",
                "params": ["sessionId": "missing", "title": "x"],
            ])
            XCTAssertEqual((transport.response(id: 3)?["error"] as? [String: Any])?["code"] as? Int, -32002)

            server.handle([
                "jsonrpc": "2.0", "id": 4, "method": "session/set_title",
                "params": ["sessionId": sessionId, "title": "   "],
            ])
            XCTAssertEqual((transport.response(id: 4)?["error"] as? [String: Any])?["code"] as? Int, -32602)

            server.handle([
                "jsonrpc": "2.0", "id": 5, "method": "session/set_title",
                "params": ["sessionId": sessionId, "title": "  本地标题  "],
            ])
            XCTAssertEqual((transport.response(id: 5)?["result"] as? [String: Any])?["title"] as? String, "本地标题")
            XCTAssertEqual(store.get(sessionId)?.title, "本地标题")

            server.handle([
                "jsonrpc": "2.0", "id": 6, "method": "session/prompt",
                "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "hello"]]],
            ])
            XCTAssertEqual(driver.sawObservation.wait(timeout: .now() + 3), .success)
            server.handle([
                "jsonrpc": "2.0", "id": 7, "method": "session/set_title",
                "params": ["sessionId": sessionId, "title": "回合中标题"],
            ])
            XCTAssertEqual((transport.response(id: 7)?["result"] as? [String: Any])?["title"] as? String, "回合中标题")
            driver.releaseObservation.signal()
            let finished = transport.waitForResponse(id: 6, timeout: 3)
            XCTAssertEqual((finished?["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")
            XCTAssertEqual(store.get(sessionId)?.title, "回合中标题")

            server.handle(["jsonrpc": "2.0", "id": 8, "method": "session/list", "params": [:]])
            let sessions = (transport.response(id: 8)?["result"] as? [String: Any])?["sessions"] as? [[String: Any]] ?? []
            XCTAssertEqual(sessions.first?["title"] as? String, "回合中标题")
        }
    }
}
