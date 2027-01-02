import Foundation
import SQLite3

final class AcpServerTests {
    func runAll() throws {
        for freeze in FrozenDriver.Freeze.allCases {
            try testFrozenAssistantReleasesQueuedTurn(freeze)
        }
        try testCancelAndDeadlineDuringExpiringRead()
        try testTurnTimeoutIsOptionalAndConfigurable()
        try testPersistentObservationErrorEndsTurnAfterGrace()
        try testTransientObservationErrorDoesNotEndTurn()
        try testKeychainWaitEmitsAcpMessage()
        try testStoreQueries()
        testAccountResolverEnvOverrides()
        testTurnTimeoutAndErrorGraceConfiguration()
        testModelCatalogOrderAndOverride()
        try testNewAndResumeDynamicDiscoveryWithoutPrewarm()
        try testSessionServerPropagatesRuntimeEnvironmentToModelCatalog()
        try testSessionNewAndResumeObservedModelFallbackChain()
        try testRequestedModelVsObservedModelAndTurnSubmission()
        try testPostTurnDBModelSyncEmitsConfigOptionUpdate()
        try testPostTurnSyncDoesNotFallBackToEarlierRowWhileResumeDoes()
        try testSessionNewRejectsPlaceholderAndExternalModelParams()
        try testSessionResumeFullFallbackChain()
        try testModelSwitchDuringActiveTurnPreservedForNextTurn()
        try testConcurrentModelSwitchForQueuedCrossSessionTurnUsesFreshStore()
        try testSetModelRejectsUnknownAndClearsUnavailableModelOnFailure()
        try testFailedTurnSyncsObservedModelAndEmptyRecentDBNotCached()
        try testNanoBananaDBModelExcludedAndLegacySessionSanitized()
        try testSessionNewStoresSanitizedModelMatchingClient()
        testAcpNegotiationAndPromptText()
        testPermissionDecision()
        testDoctorReportsSignedOutState()
        testDoctorNextStepPriority()
        testDoctorSummaryLineCounts()
        testDoctorDecryptCheckEmptyKeyVersionsDetail()
        try testTurnLogRollsAndReplaces()
        try testTurnLogSerializesConcurrentWrites()
        try testStoreMaxRowIDAndAfterRowID()
        try testEventMonitorAndWALWatcherWakeup()
        try testWALWatcherReentrantDeinitDoesNotDeadlock()
        try testSessionCloseReleasesDriver()
        try testCloseDuringTurnDefersRelease()
        try testLocalSetTitleUpdatesSessionRecord()
        try testUnresolvedConsentBlockEndsTurnWithoutPermissionRequest()
        testUnresolvedConsentGraceConfiguration()
        try testF13PermissionFlowPassesButtonIDsAndHandlesAllowAndReject()
        try testF13PermissionFlowClickFailureDoesNotHang()
        try testServerEnvironmentOverrideIsolatesTurnLogTraceAndSkipsUnchangedPostTurnModelSync()
        try testInitializeAdvertisesSessionListCapability()
        try testSessionListFiltersByCanonicalCwdAndISO8601UpdatedAt()
        try testSessionListRejectsInvalidCwdFilter()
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
            XCTAssertTrue(message.contains("0.3 seconds"), message)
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
            XCTAssertTrue(waitForMessage(transport, containing: "Keychain access granted", timeout: 2))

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
            XCTAssertTrue(text.contains("Waiting for you to grant Keychain access"))
            XCTAssertTrue(text.contains("Keychain access granted"))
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

    func testAccountResolverEnvOverrides() {
        let resolved = AccountResolver.resolveStore(
            home: "/tmp/unused-home",
            environment: [
                "GEMINI_TASK_ACP_CHAT_STORE": "/tmp/new.store",
                "GEMINI_TASK_ACP_USER_ALIAS": "user-new",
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
        XCTAssertEqual(RuntimeConfig.errorGrace(environment: [:]), 15)
        XCTAssertEqual(RuntimeConfig.errorGrace(environment: ["GEMINI_TASK_ACP_ERROR_GRACE": "2.5"]), 2.5)
        XCTAssertEqual(RuntimeConfig.errorGrace(environment: ["GEMINI_TASK_ACP_ERROR_GRACE": "0"]), 0)
        XCTAssertEqual(RuntimeConfig.errorGrace(environment: ["GEMINI_TASK_ACP_ERROR_GRACE": "-1"]), 15)
        XCTAssertEqual(RuntimeConfig.errorGrace(environment: ["GEMINI_TASK_ACP_ERROR_GRACE": "abc"]), 15)
    }

    func testModelCatalogOrderAndOverride() {
        // Zero hardcoded built-in models when no dynamic sources or env override are provided.
        XCTAssertEqual(ModelCatalog.availableNames(current: nil, environment: [:]), [])
        XCTAssertEqual(ModelCatalog.availableNames(current: "default", environment: [:]), [])
        XCTAssertEqual(ModelCatalog.availableNames(current: "Auto", environment: [:]), [])
        // Picker models are authoritative and preserve picker order (ignoring badge fallback and non-switchable entries).
        XCTAssertEqual(
            ModelCatalog.availableNames(
                current: "Neon",
                pickerModels: ["Helium", "Auto", "neon", "Neon", "gpt-5", "Carbon"],
                badgeModels: ["Argon", "Helium"],
                environment: [:]
            ),
            ["Helium", "neon", "Carbon"]
        )
        // Cold fallback when pickerModels is empty: live current + badgeModels.
        XCTAssertEqual(
            ModelCatalog.availableNames(
                current: "Neon",
                pickerModels: [],
                badgeModels: ["Argon", "Helium"],
                environment: [:]
            ),
            ["Neon", "Argon", "Helium"]
        )
        // Explicit GEMINI_TASK_ACP_MODELS overrides picker/badge discovery.
        XCTAssertEqual(
            ModelCatalog.availableNames(
                current: "Neon",
                pickerModels: ["IgnoredPicker"],
                badgeModels: ["IgnoredBadge"],
                environment: ["GEMINI_TASK_ACP_MODELS": "Flash, Neon, flash, Auto, gpt-5"]
            ),
            ["Neon", "Flash"]
        )
        // Current is excluded from env override when not listed in GEMINI_TASK_ACP_MODELS.
        XCTAssertEqual(
            ModelCatalog.availableNames(
                current: "OtherModel",
                pickerModels: ["IgnoredPicker"],
                environment: ["GEMINI_TASK_ACP_MODELS": "Flash, Neon"]
            ),
            ["Flash", "Neon"]
        )
        XCTAssertEqual(
            ModelCatalog.availableNames(current: nil, environment: ["GEMINI_TASK_ACP_MODELS": "Pro"]),
            ["Pro"]
        )
        // Auto is displayed as currentValue / currentModelId but excluded from switchable options.
        let autoState = ModelCatalog.state(
            selected: "Auto",
            pickerModels: ["Neon", "Helium"],
            environment: [:]
        )
        let autoOption = autoState.configOptions[0]
        XCTAssertEqual(autoOption["id"] as? String, "model")
        XCTAssertEqual(autoOption["category"] as? String, "model")
        XCTAssertEqual(autoOption["type"] as? String, "select")
        XCTAssertEqual(autoOption["currentValue"] as? String, "Auto")
        XCTAssertEqual(autoState.models["currentModelId"] as? String, "Auto")
        let autoAvailable = (autoState.models["availableModels"] as? [[String: Any]] ?? []).compactMap { $0["modelId"] as? String }
        XCTAssertEqual(autoAvailable, ["Neon", "Helium"])
        // Stale non-picker selected value is sanitized and never re-enters availableModels/currentModelId.
        let sanitizedState = ModelCatalog.state(
            selected: "Nano Banana 3",
            pickerModels: ["Helium", "Neon", "Carbon"],
            environment: [:]
        )
        XCTAssertEqual(sanitizedState.models["currentModelId"] as? String, "Helium")
        let sanitizedAvailable = (sanitizedState.models["availableModels"] as? [[String: Any]] ?? []).compactMap { $0["modelId"] as? String }
        XCTAssertEqual(sanitizedAvailable, ["Helium", "Neon", "Carbon"])
    }

    func testNewAndResumeDynamicDiscoveryWithoutPrewarm() throws {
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
            driver.setMockPickerModels(["Neon", "Helium"])
            let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
            let transport = RecordingTransport()
            let server = AcpSessionServer(
                driver: driver,
                sessions: store,
                mock: false,
                transport: transport,
                environment: [
                    "GEMINI_TASK_ACP_PLIST": plist.path,
                    "GEMINI_TASK_ACP_USER_ALIAS": "user9",
                ]
            )
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])

            // 1. session/new returns dynamically discovered catalog immediately with zero AX submit/prewarm.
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
            XCTAssertEqual(createdModels.compactMap { $0["modelId"] as? String }, ["Neon", "Helium"])
            XCTAssertEqual((createdResult?["models"] as? [String: Any])?["currentModelId"] as? String, "Neon")
            XCTAssertNil(store.get(newSessionId)?.requestedModel)
            XCTAssertEqual(driver.recordedSubmissions().count, 0)

            // 2. session/resume returns dynamic catalog with zero AX submit/prewarm.
            let existing = SessionRecord(
                sessionId: "sess_existing",
                chatUUID: "chat-abc-123",
                cwd: FolderAuthResolver.canonical(workspaceCwd.path),
                mountDir: nil,
                model: "Neon",
                requestedModel: "Helium",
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
            XCTAssertEqual(resumedModels.compactMap { $0["modelId"] as? String }, ["Neon", "Helium"])
            XCTAssertNil(store.get("sess_existing")?.requestedModel)
            XCTAssertEqual(driver.recordedSubmissions().count, 0)

            // 3. session/set_config_option switches active model cleanly while preserving picker order.
            server.handle([
                "jsonrpc": "2.0",
                "id": 5,
                "method": "session/set_config_option",
                "params": ["sessionId": "sess_existing", "configId": "model", "value": "Helium"],
            ])
            let switched = transport.response(id: 5)
            let switchedModelsObj = (switched?["result"] as? [String: Any])?["models"] as? [String: Any]
            XCTAssertEqual(switchedModelsObj?["currentModelId"] as? String, "Helium")
            let switchedModels = switchedModelsObj?["availableModels"] as? [[String: Any]] ?? []
            XCTAssertEqual(switchedModels.compactMap { $0["modelId"] as? String }, ["Neon", "Helium"])
            XCTAssertEqual(store.get("sess_existing")?.requestedModel, "Helium")
        }
    }

    func testSessionServerPropagatesRuntimeEnvironmentToModelCatalog() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-model-env-\(UUID().uuidString)")
        let cwd = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        withEnvironment(["GEMINI_TASK_ACP_MODELS": "ProcessEnvOnly"]) {
            let driver = MockAgentDriver()
            driver.setMockCurrentModel("Helium")
            let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
            let transport = RecordingTransport()
            let server = AcpSessionServer(
                driver: driver,
                sessions: store,
                mock: false,
                transport: transport,
                environment: ["GEMINI_TASK_ACP_MODELS": "Argon,Helium"]
            )
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])

            // 1. session/new with no explicit model resolves Helium from live AX
            // and uses the injected runtimeEnvironment instead of ProcessInfo.processInfo.environment.
            server.handle([
                "jsonrpc": "2.0",
                "id": 2,
                "method": "session/new",
                "params": ["cwd": cwd.path, "mcpServers": []],
            ])
            let createdResult = transport.response(id: 2)?["result"] as? [String: Any]
            let sessionId = createdResult?["sessionId"] as? String ?? ""
            XCTAssertFalse(sessionId.isEmpty)
            let createdModels = createdResult?["models"] as? [String: Any]
            XCTAssertEqual(createdModels?["currentModelId"] as? String, "Helium")
            let createdAvailable = (createdModels?["availableModels"] as? [[String: Any]] ?? []).compactMap { $0["modelId"] as? String }
            XCTAssertEqual(createdAvailable, ["Helium", "Argon"])

            // 2. session/set_config_option propagates runtimeEnvironment to ModelCatalog.state.
            server.handle([
                "jsonrpc": "2.0",
                "id": 3,
                "method": "session/set_config_option",
                "params": ["sessionId": sessionId, "configId": "model", "value": "Argon"],
            ])
            let switchedResult = transport.response(id: 3)?["result"] as? [String: Any]
            let switchedModels = switchedResult?["models"] as? [String: Any]
            XCTAssertEqual(switchedModels?["currentModelId"] as? String, "Argon")
            let switchedAvailable = (switchedModels?["availableModels"] as? [[String: Any]] ?? []).compactMap { $0["modelId"] as? String }
            XCTAssertEqual(switchedAvailable, ["Helium", "Argon"])

            // 3. session/resume prefers live AX over record.model, and falls back to record.model when AX is nil.
            driver.setMockCurrentModel(nil)
            server.handle([
                "jsonrpc": "2.0",
                "id": 4,
                "method": "session/resume",
                "params": ["sessionId": sessionId],
            ])
            let resumedResult = transport.response(id: 4)?["result"] as? [String: Any]
            let resumedModels = resumedResult?["models"] as? [String: Any]
            XCTAssertEqual(resumedModels?["currentModelId"] as? String, "Argon")
            let resumedAvailable = (resumedModels?["availableModels"] as? [[String: Any]] ?? []).compactMap { $0["modelId"] as? String }
            XCTAssertEqual(resumedAvailable, ["Argon", "Helium"])

            // 4. preferredModel falls back to runtimeEnvironment when driver.currentModelName() and DB are nil.
            server.handle([
                "jsonrpc": "2.0",
                "id": 5,
                "method": "session/new",
                "params": ["cwd": cwd.path, "mcpServers": []],
            ])
            let fallbackResult = transport.response(id: 5)?["result"] as? [String: Any]
            let fallbackModels = fallbackResult?["models"] as? [String: Any]
            XCTAssertEqual(fallbackModels?["currentModelId"] as? String, "Argon")
            let fallbackAvailable = (fallbackModels?["availableModels"] as? [[String: Any]] ?? []).compactMap { $0["modelId"] as? String }
            XCTAssertEqual(fallbackAvailable, ["Argon", "Helium"])
        }
    }

    func testSessionNewAndResumeObservedModelFallbackChain() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-fallback-\(UUID().uuidString)")
        let cwd = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plist = root.appendingPathComponent("empty.plist")
        XCTAssertTrue(NSDictionary().write(toFile: plist.path, atomically: true))

        let env = [
            "GEMINI_TASK_ACP_PLIST": plist.path,
            "GEMINI_TASK_ACP_USER_ALIAS": "user9",
        ]
        let driver = MockAgentDriver()
        driver.setMockCurrentModel(nil)
        let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
        // Pre-seed an unrelated session in sessions.json to prove availableModels never aggregates from sessions.json.
        store.upsert(SessionRecord(
            sessionId: "sess_other",
            chatUUID: "chat_other",
            cwd: FolderAuthResolver.canonical(cwd.path),
            mountDir: nil,
            model: "StaleSessionOnlyModel",
            title: "Other",
            createdAt: 1,
            updatedAt: 1,
            turnCount: 1
        ))
        let transport = RecordingTransport()
        let server = AcpSessionServer(driver: driver, sessions: store, mock: false, transport: transport, environment: env)
        server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])

        // 1. session/new with no AX, no DB, no env -> "default" placeholder and empty availableModels.
        server.handle(["jsonrpc": "2.0", "id": 2, "method": "session/new", "params": ["cwd": cwd.path, "mcpServers": []]])
        let r2 = transport.response(id: 2)?["result"] as? [String: Any]
        XCTAssertEqual((r2?["models"] as? [String: Any])?["currentModelId"] as? String, "default")
        let avail2 = ((r2?["models"] as? [String: Any])?["availableModels"] as? [[String: Any]] ?? []).compactMap { $0["modelId"] as? String }
        XCTAssertEqual(avail2, [])
        XCTAssertFalse(avail2.contains("StaleSessionOnlyModel"))

        // 2. Global DB latest is NOT used as fallback when AX/picker/badge/env are empty -> stays "default".
        driver.setMockLatestModel("Helium", forChatUUID: nil)
        server.handle(["jsonrpc": "2.0", "id": 3, "method": "session/new", "params": ["cwd": cwd.path, "mcpServers": []]])
        let r3 = transport.response(id: 3)?["result"] as? [String: Any]
        XCTAssertEqual((r3?["models"] as? [String: Any])?["currentModelId"] as? String, "default")

        // 3. session/new prefers read-only AX over DB global latest.
        driver.setMockCurrentModel("Neon")
        driver.setMockPickerModels(["Neon", "Helium", "Argon"])
        server.handle(["jsonrpc": "2.0", "id": 4, "method": "session/new", "params": ["cwd": cwd.path, "mcpServers": []]])
        let r4 = transport.response(id: 4)?["result"] as? [String: Any]
        XCTAssertEqual((r4?["models"] as? [String: Any])?["currentModelId"] as? String, "Neon")

        // 4. session/new prefers explicit model param (in picker catalog) over AX and sets requestedModel.
        server.handle(["jsonrpc": "2.0", "id": 5, "method": "session/new", "params": ["cwd": cwd.path, "model": "Argon", "mcpServers": []]])
        let r5 = transport.response(id: 5)?["result"] as? [String: Any]
        let s5 = r5?["sessionId"] as? String ?? ""
        XCTAssertEqual((r5?["models"] as? [String: Any])?["currentModelId"] as? String, "Argon")
        XCTAssertEqual(store.get(s5)?.requestedModel, "Argon")

        // 5. session/resume prioritizes DB chatUUID > AX > record.model.
        store.upsert(SessionRecord(
            sessionId: "sess_legacy",
            chatUUID: "chat_legacy",
            cwd: FolderAuthResolver.canonical(cwd.path),
            mountDir: nil,
            model: "LegacyModel",
            title: "Legacy",
            createdAt: 1,
            updatedAt: 1,
            turnCount: 1
        ))
        driver.setMockLatestModel("Auto", forChatUUID: "chat_legacy")
        server.handle(["jsonrpc": "2.0", "id": 6, "method": "session/resume", "params": ["sessionId": "sess_legacy"]])
        let r6 = transport.response(id: 6)?["result"] as? [String: Any]
        XCTAssertEqual((r6?["models"] as? [String: Any])?["currentModelId"] as? String, "Auto")

        // When chat DB has no model and AX is nil, stale record.model not in picker sanitizes to first picker model.
        driver.setMockLatestModel(nil, forChatUUID: "chat_legacy")
        driver.setMockCurrentModel(nil)
        store.mutate("sess_legacy") { $0.model = "LegacyModel" }
        server.handle(["jsonrpc": "2.0", "id": 7, "method": "session/resume", "params": ["sessionId": "sess_legacy"]])
        let r7 = transport.response(id: 7)?["result"] as? [String: Any]
        XCTAssertEqual((r7?["models"] as? [String: Any])?["currentModelId"] as? String, "Neon")
        XCTAssertNil(store.get("sess_legacy")?.requestedModel)
    }

    func testRequestedModelVsObservedModelAndTurnSubmission() throws {
        // 1. SessionRecord Codable backward compatibility (legacy JSON without requestedModel).
        let legacyJSON = """
        {"sessionId":"s1","chatUUID":"c1","cwd":"/tmp","model":"LegacyModel","title":"","createdAt":1,"updatedAt":1,"turnCount":1}
        """
        let decoded = try JSONDecoder().decode(SessionRecord.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.model, "LegacyModel")
        XCTAssertNil(decoded.requestedModel)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-req-model-\(UUID().uuidString)")
        let cwd = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plist = root.appendingPathComponent("empty.plist")
        XCTAssertTrue(NSDictionary().write(toFile: plist.path, atomically: true))

        let env = [
            "GEMINI_TASK_ACP_PLIST": plist.path,
            "GEMINI_TASK_ACP_USER_ALIAS": "user9",
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
        ]
        let driver = MockAgentDriver()
        driver.setMockCurrentModel("Neon")
        driver.setMockPickerModels(["Neon", "Helium"])
        let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
        let transport = RecordingTransport()
        let server = AcpSessionServer(driver: driver, sessions: store, mock: false, transport: transport, environment: env)
        server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])

        // 2. session/new without explicit model does NOT pass observedModel to driver.submit.
        server.handle(["jsonrpc": "2.0", "id": 2, "method": "session/new", "params": ["cwd": cwd.path, "mcpServers": []]])
        let sessionId = (transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String ?? ""
        server.handle([
            "jsonrpc": "2.0", "id": 3, "method": "session/prompt",
            "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "turn 1"]]],
        ])
        XCTAssertEqual((transport.waitForResponse(id: 3, timeout: 5)?["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")
        XCTAssertEqual(driver.recordedSubmittedModels(), [""])

        // 3. session/set_model sets requestedModel; next turn passes it and clears requestedModel on success.
        server.handle(["jsonrpc": "2.0", "id": 4, "method": "session/set_model", "params": ["sessionId": sessionId, "modelId": "Helium"]])
        XCTAssertEqual(store.get(sessionId)?.requestedModel, "Helium")
        server.handle([
            "jsonrpc": "2.0", "id": 5, "method": "session/prompt",
            "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "turn 2"]]],
        ])
        XCTAssertEqual((transport.waitForResponse(id: 5, timeout: 5)?["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")
        XCTAssertEqual(driver.recordedSubmittedModels(), ["", "Helium"])
        XCTAssertNil(store.get(sessionId)?.requestedModel)

        // 4. Subsequent turn without set_model passes "" again.
        server.handle([
            "jsonrpc": "2.0", "id": 6, "method": "session/prompt",
            "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "turn 3"]]],
        ])
        XCTAssertEqual((transport.waitForResponse(id: 6, timeout: 5)?["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")
        XCTAssertEqual(driver.recordedSubmittedModels(), ["", "Helium", ""])

        // 5. Failed submit preserves requestedModel for retry.
        final class FailingSubmitDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.02
            var submittedModels: [String] = []
            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }
            func pickerModelNames(allowProbe: Bool) -> [String] { ["Neon", "Helium"] }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                submittedModels.append(model)
                throw DriverError(message: "submit failed")
            }
            func observation(chatUUID: String) -> TurnObservation {
                TurnObservation(markdown: "", stopVisible: false, byteSize: 0)
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult { .success }
            func stopConversation(chatUUID: String) -> Bool { true }
        }
        let failDriver = FailingSubmitDriver()
        let failStore = SessionStore(directory: root.appendingPathComponent("fail-state"), environment: [:])
        let failTransport = RecordingTransport()
        let failServer = AcpSessionServer(driver: failDriver, sessions: failStore, mock: false, transport: failTransport, environment: env)
        failServer.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
        failServer.handle(["jsonrpc": "2.0", "id": 2, "method": "session/new", "params": ["cwd": cwd.path, "mcpServers": []]])
        let failSid = (failTransport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String ?? ""
        failServer.handle(["jsonrpc": "2.0", "id": 3, "method": "session/set_config_option", "params": ["sessionId": failSid, "configId": "model", "value": "Helium"]])
        failServer.handle(["jsonrpc": "2.0", "id": 4, "method": "session/prompt", "params": ["sessionId": failSid, "prompt": [["type": "text", "text": "hi"]]]])
        let failedResp = failTransport.waitForResponse(id: 4, timeout: 5)
        XCTAssertNotNil(failedResp?["error"])
        XCTAssertEqual(failDriver.submittedModels, ["Helium"])
        XCTAssertEqual(failStore.get(failSid)?.requestedModel, "Helium")
    }

    func testPostTurnDBModelSyncEmitsConfigOptionUpdate() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-sync-model-\(UUID().uuidString)")
        let cwd = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plist = root.appendingPathComponent("empty.plist")
        XCTAssertTrue(NSDictionary().write(toFile: plist.path, atomically: true))

        final class SyncModelDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.02
            var dbModel: String?
            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }
            func latestModelName(chatUUID: String?, allowFallback: Bool) -> String? { dbModel }
            func pickerModelNames(allowProbe: Bool) -> [String] { ["Neon", "Helium"] }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                existingChatUUID.isEmpty ? "chat-sync-1" : existingChatUUID
            }
            func observation(chatUUID: String) -> TurnObservation {
                TurnObservation(markdown: "done", stopVisible: false, byteSize: 4, replyFromDB: true, dbCompletion: .complete)
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult { .success }
            func stopConversation(chatUUID: String) -> Bool { true }
        }

        let env = [
            "GEMINI_TASK_ACP_PLIST": plist.path,
            "GEMINI_TASK_ACP_USER_ALIAS": "user9",
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
        ]
        let driver = SyncModelDriver()
        driver.dbModel = "Helium"
        let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
        let transport = RecordingTransport()
        let server = AcpSessionServer(driver: driver, sessions: store, mock: false, transport: transport, environment: env)
        server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
        server.handle(["jsonrpc": "2.0", "id": 2, "method": "session/new", "params": ["cwd": cwd.path, "mcpServers": []]])
        let sessionId = (transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String ?? ""
        XCTAssertEqual(store.get(sessionId)?.model, "Neon")

        // Turn 1: DB reports "Helium" != "Neon" -> updates SessionRecord.model and emits config_option_update.
        server.handle([
            "jsonrpc": "2.0", "id": 3, "method": "session/prompt",
            "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "hello"]]],
        ])
        XCTAssertEqual((transport.waitForResponse(id: 3, timeout: 5)?["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")
        XCTAssertEqual(store.get(sessionId)?.model, "Helium")
        let configUpdates1 = transport.recordedUpdates().filter { item in
            let update = (item["params"] as? [String: Any])?["update"] as? [String: Any]
            return update?["sessionUpdate"] as? String == "config_option_update"
        }
        XCTAssertEqual(configUpdates1.count, 1)
        let opts = ((configUpdates1[0]["params"] as? [String: Any])?["update"] as? [String: Any])?["configOptions"] as? [[String: Any]] ?? []
        XCTAssertEqual(opts.first?["currentValue"] as? String, "Helium")

        // Turn 2: DB still reports "Helium" -> no duplicate config_option_update emitted.
        server.handle([
            "jsonrpc": "2.0", "id": 4, "method": "session/prompt",
            "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "second"]]],
        ])
        XCTAssertEqual((transport.waitForResponse(id: 4, timeout: 5)?["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")
        let configUpdates2 = transport.recordedUpdates().filter { item in
            let update = (item["params"] as? [String: Any])?["update"] as? [String: Any]
            return update?["sessionUpdate"] as? String == "config_option_update"
        }
        XCTAssertEqual(configUpdates2.count, 1)
    }

    func testPostTurnSyncDoesNotFallBackToEarlierRowWhileResumeDoes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-strict-sync-\(UUID().uuidString)")
        let cwd = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plist = root.appendingPathComponent("empty.plist")
        XCTAssertTrue(NSDictionary().write(toFile: plist.path, atomically: true))

        final class StrictVsFallbackModelDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.02
            private let lock = NSLock()
            var liveModel: String? = "Helium"
            private var queries: [(chatUUID: String?, allowFallback: Bool)] = []

            func recordedQueries() -> [(chatUUID: String?, allowFallback: Bool)] {
                lock.lock()
                defer { lock.unlock() }
                return queries
            }

            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { liveModel }
            func latestModelName(chatUUID: String?, allowFallback: Bool) -> String? {
                lock.lock()
                queries.append((chatUUID: chatUUID, allowFallback: allowFallback))
                lock.unlock()
                guard chatUUID == "chat-strict-1" else { return nil }
                // Earlier assistant row has valid Neon, but the newest row has no valid model.
                return allowFallback ? "Neon" : nil
            }
            func pickerModelNames(allowProbe: Bool) -> [String] { ["Helium", "Neon"] }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                existingChatUUID.isEmpty ? "chat-strict-1" : existingChatUUID
            }
            func observation(chatUUID: String) -> TurnObservation {
                TurnObservation(markdown: "done", stopVisible: false, byteSize: 4, replyFromDB: true, dbCompletion: .complete)
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult { .success }
            func stopConversation(chatUUID: String) -> Bool { true }
        }

        let env = [
            "GEMINI_TASK_ACP_PLIST": plist.path,
            "GEMINI_TASK_ACP_USER_ALIAS": "user9",
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
        ]
        let driver = StrictVsFallbackModelDriver()
        let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
        store.upsert(SessionRecord(
            sessionId: "sess_strict",
            chatUUID: "chat-strict-1",
            cwd: FolderAuthResolver.canonical(cwd.path),
            mountDir: nil,
            model: "Helium",
            requestedModel: nil,
            title: "Strict",
            createdAt: 1,
            updatedAt: 1,
            turnCount: 1
        ))
        let transport = RecordingTransport()
        let server = AcpSessionServer(driver: driver, sessions: store, mock: false, transport: transport, environment: env)
        server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])

        // Post-turn sync uses strict lookup (allowFallback: false): latest row is invalid, so it must
        // NOT fall back to the earlier Neon row, must keep record.model == Helium, and must not emit config_option_update.
        server.handle([
            "jsonrpc": "2.0", "id": 2, "method": "session/prompt",
            "params": ["sessionId": "sess_strict", "prompt": [["type": "text", "text": "hello"]]],
        ])
        XCTAssertEqual((transport.waitForResponse(id: 2, timeout: 5)?["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")
        XCTAssertEqual(store.get("sess_strict")?.model, "Helium")
        XCTAssertNil(store.get("sess_strict")?.requestedModel)
        let configUpdates = transport.recordedUpdates().filter { item in
            let update = (item["params"] as? [String: Any])?["update"] as? [String: Any]
            return update?["sessionUpdate"] as? String == "config_option_update"
        }
        XCTAssertEqual(configUpdates.count, 0)
        let postTurnQueries = driver.recordedQueries()
        XCTAssertEqual(postTurnQueries.count, 1)
        XCTAssertEqual(postTurnQueries[0].chatUUID, "chat-strict-1")
        XCTAssertEqual(postTurnQueries[0].allowFallback, false)

        // session/resume retains multi-row fallback (allowFallback: true) and recovers Neon from the earlier row.
        driver.liveModel = nil
        server.handle(["jsonrpc": "2.0", "id": 3, "method": "session/resume", "params": ["sessionId": "sess_strict"]])
        let resumed = transport.response(id: 3)?["result"] as? [String: Any]
        XCTAssertEqual((resumed?["models"] as? [String: Any])?["currentModelId"] as? String, "Neon")
        XCTAssertEqual(store.get("sess_strict")?.model, "Neon")
        let allQueries = driver.recordedQueries()
        XCTAssertEqual(allQueries.count, 2)
        XCTAssertEqual(allQueries[1].chatUUID, "chat-strict-1")
        XCTAssertEqual(allQueries[1].allowFallback, true)
    }

    func testSessionNewRejectsPlaceholderAndExternalModelParams() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-new-reject-\(UUID().uuidString)")
        let cwd = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plist = root.appendingPathComponent("empty.plist")
        XCTAssertTrue(NSDictionary().write(toFile: plist.path, atomically: true))

        let env = [
            "GEMINI_TASK_ACP_PLIST": plist.path,
            "GEMINI_TASK_ACP_USER_ALIAS": "user9",
        ]
        let driver = MockAgentDriver()
        driver.setMockCurrentModel("Neon")
        driver.setMockLatestModel("Helium", forChatUUID: nil)
        let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
        let transport = RecordingTransport()
        let server = AcpSessionServer(driver: driver, sessions: store, mock: false, transport: transport, environment: env)
        server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])

        for (offset, badModel) in ["default", "gpt-5", "openai/gpt-4o"].enumerated() {
            let reqId = 10 + offset
            server.handle([
                "jsonrpc": "2.0",
                "id": reqId,
                "method": "session/new",
                "params": ["cwd": cwd.path, "model": badModel, "mcpServers": []],
            ])
            let result = transport.response(id: reqId)?["result"] as? [String: Any]
            let sid = result?["sessionId"] as? String ?? ""
            XCTAssertEqual((result?["models"] as? [String: Any])?["currentModelId"] as? String, "Neon")
            XCTAssertEqual(store.get(sid)?.model, "Neon")
            XCTAssertNil(store.get(sid)?.requestedModel)
        }

        // When AX is nil, external ID does NOT fall back to global DB latest; falls back to "default".
        driver.setMockCurrentModel(nil)
        server.handle([
            "jsonrpc": "2.0",
            "id": 20,
            "method": "session/new",
            "params": ["cwd": cwd.path, "model": "gpt-5", "mcpServers": []],
        ])
        let dbResult = transport.response(id: 20)?["result"] as? [String: Any]
        let dbSid = dbResult?["sessionId"] as? String ?? ""
        XCTAssertEqual((dbResult?["models"] as? [String: Any])?["currentModelId"] as? String, "default")
        XCTAssertNil(store.get(dbSid)?.requestedModel)
    }

    func testSessionResumeFullFallbackChain() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-resume-chain-\(UUID().uuidString)")
        let cwd = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plist = root.appendingPathComponent("empty.plist")
        XCTAssertTrue(NSDictionary().write(toFile: plist.path, atomically: true))

        let driver = MockAgentDriver()
        driver.setMockCurrentModel(nil)
        driver.setMockLatestModel(nil, forChatUUID: "chat_chain")
        let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
        store.upsert(SessionRecord(
            sessionId: "sess_chain",
            chatUUID: "chat_chain",
            cwd: FolderAuthResolver.canonical(cwd.path),
            mountDir: nil,
            model: "default",
            requestedModel: "StaleIntent",
            title: "Chain",
            createdAt: 1,
            updatedAt: 1,
            turnCount: 1
        ))

        // 1. chat DB, AX, record.model all unavailable -> global DB latest is NOT used; falls back to "default".
        driver.setMockLatestModel("Helium", forChatUUID: nil)
        let baseEnv = [
            "GEMINI_TASK_ACP_PLIST": plist.path,
            "GEMINI_TASK_ACP_USER_ALIAS": "user9",
        ]
        let t1 = RecordingTransport()
        let s1 = AcpSessionServer(driver: driver, sessions: store, mock: false, transport: t1, environment: baseEnv)
        s1.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
        s1.handle(["jsonrpc": "2.0", "id": 2, "method": "session/resume", "params": ["sessionId": "sess_chain"]])
        let r1 = t1.response(id: 2)?["result"] as? [String: Any]
        XCTAssertEqual((r1?["models"] as? [String: Any])?["currentModelId"] as? String, "default")
        XCTAssertNil(store.get("sess_chain")?.requestedModel)

        // 2. Global DB also unavailable and record.model invalid -> falls back to GEMINI_TASK_ACP_MODELS first entry.
        driver.setMockLatestModel(nil, forChatUUID: nil)
        store.mutate("sess_chain") { $0.model = "gpt-5" }
        var envWithModels = baseEnv
        envWithModels["GEMINI_TASK_ACP_MODELS"] = "Argon,Neon"
        let t2 = RecordingTransport()
        let s2 = AcpSessionServer(driver: driver, sessions: store, mock: false, transport: t2, environment: envWithModels)
        s2.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
        s2.handle(["jsonrpc": "2.0", "id": 2, "method": "session/resume", "params": ["sessionId": "sess_chain"]])
        let r2 = t2.response(id: 2)?["result"] as? [String: Any]
        XCTAssertEqual((r2?["models"] as? [String: Any])?["currentModelId"] as? String, "Argon")

        // 3. Env also absent and record.model placeholder -> falls back to "default".
        store.mutate("sess_chain") { $0.model = "default" }
        let t3 = RecordingTransport()
        let s3 = AcpSessionServer(driver: driver, sessions: store, mock: false, transport: t3, environment: baseEnv)
        s3.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
        s3.handle(["jsonrpc": "2.0", "id": 2, "method": "session/resume", "params": ["sessionId": "sess_chain"]])
        let r3 = t3.response(id: 2)?["result"] as? [String: Any]
        XCTAssertEqual((r3?["models"] as? [String: Any])?["currentModelId"] as? String, "default")
    }

    func testModelSwitchDuringActiveTurnPreservedForNextTurn() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-active-switch-\(UUID().uuidString)")
        let cwd = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plist = root.appendingPathComponent("empty.plist")
        XCTAssertTrue(NSDictionary().write(toFile: plist.path, atomically: true))

        final class ActiveTurnSwitchDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.02
            private let lock = NSLock()
            private var submitted: [String] = []
            private var blockedFirst = false
            let sawTurn1Observation = DispatchSemaphore(value: 0)
            let releaseTurn1Observation = DispatchSemaphore(value: 0)

            func submittedModels() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return submitted
            }

            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }
            func latestModelName(chatUUID: String?, allowFallback: Bool) -> String? { "Neon" }
            func pickerModelNames(allowProbe: Bool) -> [String] { ["Neon", "Helium", "Argon"] }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                lock.lock()
                submitted.append(model)
                lock.unlock()
                return existingChatUUID.isEmpty ? "chat-active-1" : existingChatUUID
            }
            func observation(chatUUID: String) -> TurnObservation {
                lock.lock()
                let shouldBlock = !blockedFirst
                blockedFirst = true
                lock.unlock()
                if shouldBlock {
                    sawTurn1Observation.signal()
                    _ = releaseTurn1Observation.wait(timeout: .now() + 5)
                }
                return TurnObservation(markdown: "done", stopVisible: false, byteSize: 4, replyFromDB: true, dbCompletion: .complete)
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult { .success }
            func stopConversation(chatUUID: String) -> Bool { true }
        }

        let env = [
            "GEMINI_TASK_ACP_PLIST": plist.path,
            "GEMINI_TASK_ACP_USER_ALIAS": "user9",
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
        ]
        let driver = ActiveTurnSwitchDriver()
        let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
        let transport = RecordingTransport()
        let server = AcpSessionServer(driver: driver, sessions: store, mock: false, transport: transport, environment: env)
        server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
        server.handle(["jsonrpc": "2.0", "id": 2, "method": "session/new", "params": ["cwd": cwd.path, "mcpServers": []]])
        let sessionId = (transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String ?? ""

        // Select Helium for turn 1 and launch turn 1.
        server.handle(["jsonrpc": "2.0", "id": 3, "method": "session/set_model", "params": ["sessionId": sessionId, "modelId": "Helium"]])
        server.handle([
            "jsonrpc": "2.0", "id": 4, "method": "session/prompt",
            "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "turn 1"]]],
        ])
        XCTAssertEqual(driver.sawTurn1Observation.wait(timeout: .now() + 3), .success)

        // While turn 1 is blocked in observation, switch model to Argon.
        server.handle(["jsonrpc": "2.0", "id": 5, "method": "session/set_model", "params": ["sessionId": sessionId, "modelId": "Argon"]])
        XCTAssertNil(transport.response(id: 5)?["error"])
        XCTAssertEqual(store.get(sessionId)?.model, "Argon")
        XCTAssertEqual(store.get(sessionId)?.requestedModel, "Argon")

        // Release turn 1: syncObservedModelAfterTurn must NOT revert model to Neon because requestedModel == "Argon".
        driver.releaseTurn1Observation.signal()
        XCTAssertEqual((transport.waitForResponse(id: 4, timeout: 5)?["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")
        XCTAssertEqual(store.get(sessionId)?.model, "Argon")
        XCTAssertEqual(store.get(sessionId)?.requestedModel, "Argon")
        let updatesAfterTurn1 = transport.recordedUpdates().filter { item in
            let update = (item["params"] as? [String: Any])?["update"] as? [String: Any]
            return update?["sessionUpdate"] as? String == "config_option_update"
        }
        XCTAssertEqual(updatesAfterTurn1.count, 0)

        // After turn 1 completes, send turn 2 and verify it submits Argon and clears requestedModel on success.
        server.handle([
            "jsonrpc": "2.0", "id": 6, "method": "session/prompt",
            "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "turn 2"]]],
        ])
        XCTAssertEqual((transport.waitForResponse(id: 6, timeout: 5)?["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")
        XCTAssertEqual(driver.submittedModels(), ["Helium", "Argon"])
        XCTAssertNil(store.get(sessionId)?.requestedModel)
    }

    func testConcurrentModelSwitchForQueuedCrossSessionTurnUsesFreshStore() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-queued-cross-switch-\(UUID().uuidString)")
        let cwd = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plist = root.appendingPathComponent("empty.plist")
        XCTAssertTrue(NSDictionary().write(toFile: plist.path, atomically: true))

        final class CrossSessionQueuedSwitchDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.02
            private let lock = NSLock()
            private var nextChatSeq = 0
            private var chatAToBlock: String?
            private var blockedChatA = false
            private var submissions: [(chatUUID: String, model: String)] = []
            let sawSessionAObservation = DispatchSemaphore(value: 0)
            let releaseSessionAObservation = DispatchSemaphore(value: 0)

            func recordedSubmissions() -> [(chatUUID: String, model: String)] {
                lock.lock()
                defer { lock.unlock() }
                return submissions
            }

            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }
            func latestModelName(chatUUID: String?, allowFallback: Bool) -> String? { nil }
            func pickerModelNames(allowProbe: Bool) -> [String] { ["Neon", "Helium", "Argon"] }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                lock.lock()
                let assignedChat: String
                if existingChatUUID.isEmpty {
                    nextChatSeq += 1
                    assignedChat = "chat-cross-\(nextChatSeq)"
                } else {
                    assignedChat = existingChatUUID
                }
                if chatAToBlock == nil {
                    chatAToBlock = assignedChat
                }
                submissions.append((chatUUID: assignedChat, model: model))
                lock.unlock()
                return assignedChat
            }
            func observation(chatUUID: String) -> TurnObservation {
                lock.lock()
                let shouldBlock = (chatUUID == chatAToBlock && !blockedChatA)
                if shouldBlock {
                    blockedChatA = true
                }
                lock.unlock()
                if shouldBlock {
                    sawSessionAObservation.signal()
                    _ = releaseSessionAObservation.wait(timeout: .now() + 5)
                }
                return TurnObservation(markdown: "done-\(chatUUID)", stopVisible: false, byteSize: 8, replyFromDB: true, dbCompletion: .complete)
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult { .success }
            func stopConversation(chatUUID: String) -> Bool { true }
        }

        let env = [
            "GEMINI_TASK_ACP_PLIST": plist.path,
            "GEMINI_TASK_ACP_USER_ALIAS": "user9",
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
        ]
        let driver = CrossSessionQueuedSwitchDriver()
        let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
        let transport = RecordingTransport()
        let server = AcpSessionServer(driver: driver, sessions: store, mock: false, transport: transport, environment: env)
        server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
        server.handle(["jsonrpc": "2.0", "id": 2, "method": "session/new", "params": ["cwd": cwd.path, "mcpServers": []]])
        server.handle(["jsonrpc": "2.0", "id": 3, "method": "session/new", "params": ["cwd": cwd.path, "mcpServers": []]])
        let sessionA = (transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String ?? ""
        let sessionB = (transport.response(id: 3)?["result"] as? [String: Any])?["sessionId"] as? String ?? ""
        XCTAssertFalse(sessionA.isEmpty)
        XCTAssertFalse(sessionB.isEmpty)
        XCTAssertTrue(sessionA != sessionB)
        XCTAssertNil(store.get(sessionB)?.requestedModel)

        // Session A occupies turnQueue and blocks inside observation.
        server.handle([
            "jsonrpc": "2.0", "id": 4, "method": "session/prompt",
            "params": ["sessionId": sessionA, "prompt": [["type": "text", "text": "turn A"]]],
        ])
        XCTAssertEqual(driver.sawSessionAObservation.wait(timeout: .now() + 3), .success)

        // Session B enqueues a prompt behind session A (captured snapshot has requestedModel == nil),
        // then concurrently switches session B's model to Argon while queued.
        server.handle([
            "jsonrpc": "2.0", "id": 5, "method": "session/prompt",
            "params": ["sessionId": sessionB, "prompt": [["type": "text", "text": "turn B"]]],
        ])
        XCTAssertNil(transport.response(id: 5))
        server.handle(["jsonrpc": "2.0", "id": 6, "method": "session/set_model", "params": ["sessionId": sessionB, "modelId": "Argon"]])
        XCTAssertNil(transport.response(id: 6)?["error"])
        XCTAssertEqual(store.get(sessionB)?.requestedModel, "Argon")

        // Release session A: session B must re-read SessionStore in TurnSubmissionCoordinator
        // and submit Argon instead of the stale empty requestedModel snapshot from enqueue time.
        driver.releaseSessionAObservation.signal()
        XCTAssertEqual((transport.waitForResponse(id: 4, timeout: 5)?["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")
        XCTAssertEqual((transport.waitForResponse(id: 5, timeout: 5)?["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")
        let submissions = driver.recordedSubmissions()
        XCTAssertEqual(submissions.count, 2)
        XCTAssertEqual(submissions[0].model, "")
        XCTAssertEqual(submissions[1].model, "Argon")
        XCTAssertTrue(submissions[0].chatUUID != submissions[1].chatUUID)
        XCTAssertNil(store.get(sessionB)?.requestedModel)
    }

    func testSetModelRejectsUnknownAndClearsUnavailableModelOnFailure() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-unavail-model-\(UUID().uuidString)")
        let cwd = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plist = root.appendingPathComponent("empty.plist")
        XCTAssertTrue(NSDictionary().write(toFile: plist.path, atomically: true))

        let env = [
            "GEMINI_TASK_ACP_PLIST": plist.path,
            "GEMINI_TASK_ACP_USER_ALIAS": "user9",
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
        ]

        // 1. set_config_option / set_model reject models outside switchable candidates.
        let mockDriver = MockAgentDriver()
        mockDriver.setMockCurrentModel("Neon")
        mockDriver.setMockPickerModels(["Neon", "Helium"])
        let store1 = SessionStore(directory: root.appendingPathComponent("state1"), environment: [:])
        let transport1 = RecordingTransport()
        let server1 = AcpSessionServer(driver: mockDriver, sessions: store1, mock: false, transport: transport1, environment: env)
        server1.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
        server1.handle(["jsonrpc": "2.0", "id": 2, "method": "session/new", "params": ["cwd": cwd.path, "mcpServers": []]])
        let sid1 = (transport1.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String ?? ""

        for (idx, rejected) in ["RetiredModel", "Auto", "default", "gpt-5"].enumerated() {
            let id = 10 + idx
            server1.handle([
                "jsonrpc": "2.0", "id": id, "method": "session/set_config_option",
                "params": ["sessionId": sid1, "configId": "model", "value": rejected],
            ])
            XCTAssertEqual((transport1.response(id: id)?["error"] as? [String: Any])?["code"] as? Int, -32602)
        }
        server1.handle(["jsonrpc": "2.0", "id": 20, "method": "session/set_model", "params": ["sessionId": sid1, "modelId": "RetiredModel"]])
        XCTAssertEqual((transport1.response(id: 20)?["error"] as? [String: Any])?["code"] as? Int, -32602)
        XCTAssertNil(store1.get(sid1)?.requestedModel)

        // Case-insensitive match canonicalizes to catalog entry.
        server1.handle(["jsonrpc": "2.0", "id": 21, "method": "session/set_model", "params": ["sessionId": sid1, "modelId": "helium"]])
        XCTAssertNil(transport1.response(id: 21)?["error"])
        XCTAssertEqual(store1.get(sid1)?.requestedModel, "Helium")

        // 2. Execution-time unavailable model clears requestedModel if unchanged, but preserves concurrent new choice.
        final class UnavailableModelDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.02
            var onSubmit: (() -> Void)?
            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }
            func pickerModelNames(allowProbe: Bool) -> [String] { ["Neon", "RetiredX", "Helium"] }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                onSubmit?()
                throw DriverError(message: "找不到模型选项 \(model)", unavailableModel: true)
            }
            func observation(chatUUID: String) -> TurnObservation {
                TurnObservation(markdown: "", stopVisible: false, byteSize: 0)
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult { .success }
            func stopConversation(chatUUID: String) -> Bool { true }
        }

        let unavailDriver = UnavailableModelDriver()
        let store2 = SessionStore(directory: root.appendingPathComponent("state2"), environment: [:])
        let transport2 = RecordingTransport()
        let server2 = AcpSessionServer(driver: unavailDriver, sessions: store2, mock: false, transport: transport2, environment: env)
        server2.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
        server2.handle(["jsonrpc": "2.0", "id": 2, "method": "session/new", "params": ["cwd": cwd.path, "mcpServers": []]])
        let sid2 = (transport2.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String ?? ""

        // Case A: no concurrent switch -> requestedModel cleared so session isn't stuck.
        server2.handle(["jsonrpc": "2.0", "id": 3, "method": "session/set_model", "params": ["sessionId": sid2, "modelId": "RetiredX"]])
        XCTAssertEqual(store2.get(sid2)?.requestedModel, "RetiredX")
        server2.handle([
            "jsonrpc": "2.0", "id": 4, "method": "session/prompt",
            "params": ["sessionId": sid2, "prompt": [["type": "text", "text": "try retired"]]],
        ])
        let respA = transport2.waitForResponse(id: 4, timeout: 5)
        let errA = respA?["error"] as? [String: Any]
        XCTAssertEqual((errA?["data"] as? [String: Any])?["code"] as? String, "MODEL_UNAVAILABLE")
        XCTAssertNil(store2.get(sid2)?.requestedModel)

        // Case B: concurrent switch to Helium during failing submit -> requestedModel preserves Helium.
        server2.handle(["jsonrpc": "2.0", "id": 5, "method": "session/set_model", "params": ["sessionId": sid2, "modelId": "RetiredX"]])
        unavailDriver.onSubmit = {
            server2.handle(["jsonrpc": "2.0", "id": 7, "method": "session/set_model", "params": ["sessionId": sid2, "modelId": "Helium"]])
        }
        server2.handle([
            "jsonrpc": "2.0", "id": 6, "method": "session/prompt",
            "params": ["sessionId": sid2, "prompt": [["type": "text", "text": "try retired concurrently"]]],
        ])
        _ = transport2.waitForResponse(id: 6, timeout: 5)
        XCTAssertEqual(store2.get(sid2)?.requestedModel, "Helium")
    }

    func testFailedTurnSyncsObservedModelAndEmptyRecentDBNotCached() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-fail-sync-cache-\(UUID().uuidString)")
        let cwd = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plist = root.appendingPathComponent("empty.plist")
        XCTAssertTrue(NSDictionary().write(toFile: plist.path, atomically: true))

        final class DynamicDBDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.02
            var pickerModels: [String] = []
            var observedDBModel: String? = "Helium"
            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }
            func latestModelName(chatUUID: String?, allowFallback: Bool) -> String? {
                chatUUID == "chat-fail-sync" ? observedDBModel : nil
            }
            func pickerModelNames(allowProbe: Bool) -> [String] { pickerModels }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                "chat-fail-sync"
            }
            func observation(chatUUID: String) -> TurnObservation {
                TurnObservation(markdown: "", stopVisible: false, byteSize: 0, error: "Gemini 异常")
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult { .success }
            func stopConversation(chatUUID: String) -> Bool { true }
        }

        let env = [
            "GEMINI_TASK_ACP_PLIST": plist.path,
            "GEMINI_TASK_ACP_USER_ALIAS": "user9",
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
            "GEMINI_TASK_ACP_ERROR_GRACE": "0.05",
        ]
        let driver = DynamicDBDriver()
        let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
        let transport = RecordingTransport()
        let server = AcpSessionServer(driver: driver, sessions: store, mock: false, transport: transport, environment: env)
        server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])

        // 1. Empty picker models fall back to live current; once populated, picker models are authoritative.
        server.handle(["jsonrpc": "2.0", "id": 2, "method": "session/new", "params": ["cwd": cwd.path, "mcpServers": []]])
        let r2 = transport.response(id: 2)?["result"] as? [String: Any]
        let sid = r2?["sessionId"] as? String ?? ""
        let availLocked = ((r2?["models"] as? [String: Any])?["availableModels"] as? [[String: Any]] ?? []).compactMap { $0["modelId"] as? String }
        XCTAssertEqual(availLocked, ["Neon"])

        driver.pickerModels = ["Helium", "Argon"]
        server.handle(["jsonrpc": "2.0", "id": 3, "method": "session/new", "params": ["cwd": cwd.path, "mcpServers": []]])
        let r3 = transport.response(id: 3)?["result"] as? [String: Any]
        let availUnlocked = ((r3?["models"] as? [String: Any])?["availableModels"] as? [[String: Any]] ?? []).compactMap { $0["modelId"] as? String }
        XCTAssertEqual(availUnlocked, ["Helium", "Argon"])

        // 2. Failed turn with known chatUUID still syncs valid observed DB model and emits config_option_update.
        server.handle([
            "jsonrpc": "2.0", "id": 4, "method": "session/prompt",
            "params": ["sessionId": sid, "prompt": [["type": "text", "text": "fail turn"]]],
        ])
        let failedResp = transport.waitForResponse(id: 4, timeout: 5)
        XCTAssertNotNil(failedResp?["error"])
        XCTAssertEqual(store.get(sid)?.model, "Helium")
        let configUpdates = transport.recordedUpdates().filter { item in
            let update = (item["params"] as? [String: Any])?["update"] as? [String: Any]
            return update?["sessionUpdate"] as? String == "config_option_update"
        }
        XCTAssertEqual(configUpdates.count, 1)
    }

    func testNanoBananaDBModelExcludedAndLegacySessionSanitized() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-nano-banana-\(UUID().uuidString)")
        let cwd = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plist = root.appendingPathComponent("empty.plist")
        XCTAssertTrue(NSDictionary().write(toFile: plist.path, atomically: true))

        let env = [
            "GEMINI_TASK_ACP_PLIST": plist.path,
            "GEMINI_TASK_ACP_USER_ALIAS": "user9",
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
        ]
        let driver = MockAgentDriver()
        driver.setMockCurrentModel("Helium")
        driver.setMockPickerModels(["Helium", "Neon", "Carbon"])
        driver.setMockLatestModel("Nano Banana 3", forChatUUID: nil)
        driver.setMockLatestModel("Nano Banana 3", forChatUUID: "chat_legacy_nb")

        let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
        let transport = RecordingTransport()
        let server = AcpSessionServer(driver: driver, sessions: store, mock: false, transport: transport, environment: env)
        server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])

        // 1. session/new excludes DB-observed "Nano Banana 3" and preserves picker order.
        server.handle([
            "jsonrpc": "2.0",
            "id": 2,
            "method": "session/new",
            "params": ["cwd": cwd.path, "model": "Nano Banana 3", "mcpServers": []],
        ])
        let r2 = transport.response(id: 2)?["result"] as? [String: Any]
        let sid = r2?["sessionId"] as? String ?? ""
        let avail2 = ((r2?["models"] as? [String: Any])?["availableModels"] as? [[String: Any]] ?? []).compactMap { $0["modelId"] as? String }
        XCTAssertEqual(avail2, ["Helium", "Neon", "Carbon"])
        XCTAssertFalse(avail2.contains("Nano Banana 3"))
        XCTAssertEqual((r2?["models"] as? [String: Any])?["currentModelId"] as? String, "Helium")
        XCTAssertEqual(store.get(sid)?.model, "Helium")
        XCTAssertNil(store.get(sid)?.requestedModel)

        // 2. set_model / set_config_option reject "Nano Banana 3".
        server.handle([
            "jsonrpc": "2.0", "id": 3, "method": "session/set_model",
            "params": ["sessionId": sid, "modelId": "Nano Banana 3"],
        ])
        XCTAssertEqual((transport.response(id: 3)?["error"] as? [String: Any])?["code"] as? Int, -32602)
        server.handle([
            "jsonrpc": "2.0", "id": 4, "method": "session/set_config_option",
            "params": ["sessionId": sid, "configId": "model", "value": "Nano Banana 3"],
        ])
        XCTAssertEqual((transport.response(id: 4)?["error"] as? [String: Any])?["code"] as? Int, -32602)

        // 3. Legacy persisted session with model "Nano Banana 3" is sanitized on session/resume.
        store.upsert(SessionRecord(
            sessionId: "sess_legacy_nb",
            chatUUID: "chat_legacy_nb",
            cwd: FolderAuthResolver.canonical(cwd.path),
            mountDir: nil,
            model: "Nano Banana 3",
            requestedModel: "Nano Banana 3",
            title: "Legacy NB",
            createdAt: 1,
            updatedAt: 1,
            turnCount: 1
        ))
        driver.setMockCurrentModel(nil)
        server.handle([
            "jsonrpc": "2.0", "id": 5, "method": "session/resume",
            "params": ["sessionId": "sess_legacy_nb"],
        ])
        let r5 = transport.response(id: 5)?["result"] as? [String: Any]
        let avail5 = ((r5?["models"] as? [String: Any])?["availableModels"] as? [[String: Any]] ?? []).compactMap { $0["modelId"] as? String }
        XCTAssertEqual(avail5, ["Helium", "Neon", "Carbon"])
        XCTAssertEqual((r5?["models"] as? [String: Any])?["currentModelId"] as? String, "Helium")
        XCTAssertEqual(store.get("sess_legacy_nb")?.model, "Helium")
        XCTAssertNil(store.get("sess_legacy_nb")?.requestedModel)

        // 4. Post-turn DB sync returning "Nano Banana 3" is ignored (no store overwrite, no config_option_update).
        server.handle([
            "jsonrpc": "2.0", "id": 6, "method": "session/prompt",
            "params": ["sessionId": "sess_legacy_nb", "prompt": [["type": "text", "text": "hello"]]],
        ])
        XCTAssertEqual((transport.waitForResponse(id: 6, timeout: 5)?["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")
        XCTAssertEqual(store.get("sess_legacy_nb")?.model, "Helium")
        let nbUpdates = transport.recordedUpdates().filter { item in
            let update = (item["params"] as? [String: Any])?["update"] as? [String: Any]
            return update?["sessionUpdate"] as? String == "config_option_update"
        }
        XCTAssertEqual(nbUpdates.count, 0)
    }

    func testSessionNewStoresSanitizedModelMatchingClient() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-sanitize-new-\(UUID().uuidString)")
        let cwd = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plist = root.appendingPathComponent("empty.plist")
        XCTAssertTrue(NSDictionary().write(toFile: plist.path, atomically: true))

        let env = [
            "GEMINI_TASK_ACP_PLIST": plist.path,
            "GEMINI_TASK_ACP_USER_ALIAS": "user9",
        ]
        let driver = MockAgentDriver()
        // Live AX model is not yet in the picker list (fresh process, stale disk cache), and the
        // explicit model is unknown to the picker. The persisted record.model must equal the
        // sanitized value returned to the client as currentModelId.
        driver.setMockCurrentModel("Carbon")
        driver.setMockPickerModels(["Helium", "Neon"])
        let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
        let transport = RecordingTransport()
        let server = AcpSessionServer(driver: driver, sessions: store, mock: false, transport: transport, environment: env)
        server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
        server.handle([
            "jsonrpc": "2.0",
            "id": 2,
            "method": "session/new",
            "params": ["cwd": cwd.path, "model": "Nano Banana 3", "mcpServers": []],
        ])
        let r2 = transport.response(id: 2)?["result"] as? [String: Any]
        let sid = r2?["sessionId"] as? String ?? ""
        let currentModelId = (r2?["models"] as? [String: Any])?["currentModelId"] as? String
        XCTAssertEqual(currentModelId, "Helium")
        XCTAssertEqual(store.get(sid)?.model, currentModelId)
        XCTAssertNil(store.get(sid)?.requestedModel)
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
        let listCap = sessionCaps?["list"] as? [String: Any]
        XCTAssertEqual(listCap?.isEmpty, true)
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
        let offered = PermissionOfferedOption.standardRequest
        let allow = AcpCodec.permissionDecision([
            "result": ["outcome": ["outcome": "selected", "optionId": "allow-once"]],
        ], offeredOptions: offered)
        XCTAssertTrue(allow == true)
        let allowKind = AcpCodec.permissionDecision([
            "result": ["outcome": "allow_once"],
        ], offeredOptions: offered)
        XCTAssertTrue(allowKind == true)
        let reject = AcpCodec.permissionDecision([
            "result": ["outcome": ["outcome": "selected", "optionId": "reject-once"]],
        ], offeredOptions: offered)
        XCTAssertTrue(reject == false)
        XCTAssertNil(AcpCodec.permissionDecision([
            "result": ["outcome": ["outcome": "cancelled"]],
        ], offeredOptions: offered))
        XCTAssertNil(AcpCodec.permissionDecision(nil, offeredOptions: offered))

        for badId in ["allow-always", "allow-session", "custom-allow", "allow-anything"] {
            XCTAssertNil(
                AcpCodec.permissionDecision([
                    "result": ["outcome": ["outcome": "selected", "optionId": badId]],
                ], offeredOptions: offered),
                "unoffered \(badId) must cancel"
            )
        }
        XCTAssertNil(AcpCodec.permissionDecision([
            "result": ["outcome": ["outcome": "cancelled", "optionId": "allow-once"]],
        ], offeredOptions: offered))
        XCTAssertNil(AcpCodec.permissionDecision([
            "result": ["outcome": [
                "outcome": "selected",
                "optionId": "allow-once",
                "kind": "reject_once",
            ]],
        ], offeredOptions: offered))
        XCTAssertNil(AcpCodec.permissionDecision(["error": ["code": -1]], offeredOptions: offered))
        XCTAssertNil(AcpCodec.permissionDecision([
            "result": ["outcome": ["outcome": "mystery"]],
        ], offeredOptions: offered))
        XCTAssertNil(AcpCodec.permissionDecision([
            "result": ["outcome": "allow-anything"],
        ], offeredOptions: offered))

        let detailed = AcpCodec.permissionDecisionDetailed([
            "result": ["outcome": ["outcome": "selected", "optionId": "reject-once"]],
        ], offeredOptions: offered)
        XCTAssertEqual(detailed.matchedOptionId, "reject-once")
        XCTAssertEqual(detailed.choice, false)
    }

    func testDoctorReportsSignedOutState() {
        var report = EnvironmentReport()
        report.accessibilityTrusted = true
        report.geminiInstalled = true
        report.geminiRunning = true
        report.mainWindow = true
        report.storeReadable = true
        report.keychain = KeychainReadinessReport(state: "authorized")
        XCTAssertTrue(report.ready)
        report.geminiSignedIn = false
        XCTAssertFalse(report.ready)
        XCTAssertEqual(report.jsonObject()["geminiSignedIn"] as? Bool, false)
        let signedOutText = report.text()
        XCTAssertTrue(signedOutText.contains("not signed in"))
        XCTAssertTrue(signedOutText.contains("Summary: not ready"))
        XCTAssertFalse(signedOutText.contains("\u{1B}"))
        report.geminiSignedIn = true
        XCTAssertTrue(report.ready)
        let signedInText = report.text()
        XCTAssertTrue(signedInText.contains("signed in"))
        XCTAssertFalse(signedInText.contains("not signed in"))
        XCTAssertTrue(signedInText.contains("Summary: ready"))
        XCTAssertFalse(DoctorCommand.shouldUseColor(isTTY: false, environment: [:]))
        XCTAssertTrue(DoctorCommand.shouldUseColor(isTTY: true, environment: ["TERM": "xterm-256color"]))
        XCTAssertFalse(DoctorCommand.shouldUseColor(isTTY: true, environment: ["NO_COLOR": "1"]))
        XCTAssertTrue(DoctorCommand.shouldUseColor(isTTY: true, environment: ["NO_COLOR": ""]))
        XCTAssertFalse(DoctorCommand.shouldUseColor(isTTY: true, environment: ["TERM": "dumb"]))
    }

    func testDoctorNextStepPriority() {
        func healthyReport() -> EnvironmentReport {
            EnvironmentReport(
                accessibilityTrusted: true,
                geminiInstalled: true,
                geminiRunning: true,
                mainWindow: true,
                geminiSignedIn: true,
                storePath: "/tmp/hermetic-doctor.store",
                storeReadable: true,
                keychain: KeychainReadinessReport(state: "authorized")
            )
        }

        var report = healthyReport()
        XCTAssertEqual(report.nextStep(), "none.")

        report.geminiSignedIn = false
        report.mainWindow = false
        XCTAssertEqual(report.nextStep(), "sign in to Gemini.app.")

        report.screenLocked = true
        XCTAssertEqual(report.nextStep(), "unlock the screen and re-run `\(Product.name) doctor`.")

        report = healthyReport()
        report.mainWindow = false
        XCTAssertEqual(
            report.nextStep(),
            "open or focus a readable Gemini main window and re-run `\(Product.name) doctor`."
        )

        report.geminiSignedIn = nil
        XCTAssertEqual(
            report.nextStep(),
            "open or focus a readable Gemini main window and re-run `\(Product.name) doctor`."
        )

        report = healthyReport()
        report.decryptCheck = DecryptCheckReport(
            ok: false,
            mode: "auto",
            alias: nil,
            storePath: "/tmp/hermetic-doctor.store",
            keystoreState: "unloaded",
            loadedKeyVersions: [],
            topLevelVarints: [:],
            error: "keystore unavailable"
        )
        XCTAssertEqual(report.nextStep(), "inspect the decrypt check error above.")

        report = healthyReport()
        report.taskMode = false
        report.sessionCleanup = SessionCleanupReport(
            totalSessions: 3,
            reclaimableEmptyShells: 1,
            staleRegistryCount: 0,
            reclaimableDelegatedChats: 0,
            unverifiedDelegatedChats: 0,
            dbReadable: true,
            minAgeSeconds: 60
        )
        XCTAssertEqual(report.nextStep(locale: .en), "switch Gemini.app to Task mode.")
        XCTAssertEqual(report.nextStep(locale: .zhHans), "请在 Gemini.app 切换到任务模式。")

        report = healthyReport()
        report.sessionCleanup = SessionCleanupReport(
            totalSessions: 3,
            reclaimableEmptyShells: 1,
            staleRegistryCount: 0,
            reclaimableDelegatedChats: 0,
            unverifiedDelegatedChats: 0,
            dbReadable: true,
            minAgeSeconds: 60
        )
        XCTAssertEqual(report.nextStep(), "run `\(Product.name) gc-chats` to preview session cleanup.")
    }

    func testDoctorSummaryLineCounts() {
        func healthyReport() -> EnvironmentReport {
            EnvironmentReport(
                accessibilityTrusted: true,
                geminiInstalled: true,
                geminiRunning: true,
                mainWindow: true,
                geminiSignedIn: true,
                storePath: "/tmp/hermetic-doctor.store",
                storeReadable: true,
                keychain: KeychainReadinessReport(state: "authorized")
            )
        }

        var report = healthyReport()
        XCTAssertEqual(report.statusLineRow().status, "PASS")
        XCTAssertEqual(report.summaryLine(), "ready (9 passed, 5 info)")

        report.sessionCleanup = SessionCleanupReport(
            totalSessions: 2,
            reclaimableEmptyShells: 0,
            staleRegistryCount: 0,
            reclaimableDelegatedChats: 0,
            unverifiedDelegatedChats: 1,
            dbReadable: false,
            minAgeSeconds: 60
        )
        XCTAssertEqual(report.summaryLine(), "ready (1 warning, 9 passed, 5 info)")
        XCTAssertFalse(report.summaryLine().contains("warnings"))

        report = healthyReport()
        report.storeReadable = false
        report.storeError = "ChatInfo2.store does not exist or is not readable"
        XCTAssertEqual(report.summaryLine(), "not ready (1 failed, 8 passed, 6 info)")
    }

    func testDoctorDecryptCheckEmptyKeyVersionsDetail() {
        let decrypt = DecryptCheckReport(
            ok: false,
            mode: "auto",
            alias: nil,
            storePath: "/tmp/hermetic-doctor.store",
            keystoreState: "unloaded",
            loadedKeyVersions: [],
            topLevelVarints: [:],
            error: "keystore unavailable"
        )
        guard let keystore = decrypt.rows().first(where: { $0.label == "keystore" }) else {
            XCTFail("missing keystore row")
            return
        }
        XCTAssertEqual(keystore.detail, "unloaded versions=-")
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

    func testUnresolvedConsentBlockEndsTurnWithoutPermissionRequest() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("unresolved-consent-\(UUID().uuidString)")
        let t3Home = root.appendingPathComponent("t3home")
        let scratchCwd = t3Home.appendingPathComponent("scratch/2026-12-21-consent")
        try FileManager.default.createDirectory(at: scratchCwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plist = root.appendingPathComponent("empty.plist")
        XCTAssertTrue(NSDictionary().write(toFile: plist.path, atomically: true))

        final class CardlessBlockedDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.02
            private let lock = NSLock()
            private var resolveCalls = 0

            func resolveCallCount() -> Int {
                lock.lock()
                defer { lock.unlock() }
                return resolveCalls
            }

            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                existingChatUUID.isEmpty ? "chat-git-blocked" : existingChatUUID
            }
            func observation(chatUUID: String) -> TurnObservation {
                _ = chatUUID
                return TurnObservation(
                    thoughtText: "Checking repository via Git app",
                    markdown: "请先在 Gemini 中手动开启 Git app。",
                    stopVisible: true,
                    byteSize: 42,
                    approval: nil,
                    waitingForInput: true,
                    blocksFinish: false,
                    replyFromDB: true,
                    dbCompletion: .streaming,
                    hasToolConsentBlock: true,
                    remyToolCalls: [
                        DecodedToolCall(
                            toolCallId: "tc-git-blocked",
                            name: "git_status",
                            summary: "Check git status"
                        ),
                    ],
                    goalStatus: .blocked,
                    actionCards: [],
                    pendingActionCard: nil
                )
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
                lock.lock()
                resolveCalls += 1
                lock.unlock()
                return .success
            }
            func stopConversation(chatUUID: String) -> Bool { true }
        }

        final class SpyPermissionTransport: AcpTransport {
            var outputClosed: Bool { false }
            private let lock = NSLock()
            private var responses: [String: [String: Any]] = [:]
            private var updates: [[String: Any]] = []
            private var permissionRequests = 0
            private let signal = DispatchSemaphore(value: 0)

            func readMessage() -> [String: Any]? { nil }
            func deliverIfResponse(_ message: [String: Any]) -> Bool { false }
            @discardableResult func respond(id: Any, result: Any) -> FrameWriteResult {
                lock.lock()
                responses[JsonRpcTransport.idKey(id)] = ["id": id, "result": result]
                lock.unlock()
                signal.signal()
                return .complete
            }
            @discardableResult func respondError(id: Any, code: Int, message: String) -> FrameWriteResult {
                lock.lock()
                responses[JsonRpcTransport.idKey(id)] = ["id": id, "error": ["code": code, "message": message]]
                lock.unlock()
                signal.signal()
                return .complete
            }
            @discardableResult func notify(method: String, params: [String: Any]) -> FrameWriteResult {
                lock.lock()
                updates.append(["method": method, "params": params])
                lock.unlock()
                return .complete
            }
            func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval) -> [String: Any]? {
                if method == "session/request_permission" {
                    lock.lock()
                    permissionRequests += 1
                    lock.unlock()
                }
                return nil
            }
            func permissionRequestCount() -> Int {
                lock.lock()
                defer { lock.unlock() }
                return permissionRequests
            }
            func recordedUpdates() -> [[String: Any]] {
                lock.lock()
                defer { lock.unlock() }
                return updates
            }
            func response(id: Any) -> [String: Any]? {
                lock.lock()
                defer { lock.unlock() }
                return responses[JsonRpcTransport.idKey(id)]
            }
            func waitForResponse(id: Any, timeout: TimeInterval) -> [String: Any]? {
                let deadline = Date().addingTimeInterval(timeout)
                while Date() < deadline {
                    if let found = response(id: id) { return found }
                    _ = signal.wait(timeout: .now() + 0.05)
                }
                return response(id: id)
            }

            @discardableResult func respondError(id: Any, code: Int, message: String, data: [String: Any]?) -> FrameWriteResult { respondError(id: id, code: code, message: message) }

            func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval, control: TurnControl?, onWritten: (() -> Void)?) -> [String: Any]? { onWritten?(); return sendReverseRequest(method: method, params: params, timeout: timeout) }
}

        withEnvironment([
            "T3CODE_HOME": t3Home.path,
            "GEMINI_TASK_ACP_PLIST": plist.path,
            "GEMINI_TASK_ACP_USER_ALIAS": "user9",
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
            "GEMINI_TASK_ACP_DB_SETTLE": "0",
            "GEMINI_TASK_ACP_DB_COMPLETE_SETTLE": "0",
            "GEMINI_TASK_ACP_UNRESOLVED_CONSENT_GRACE": "0.15",
            "GEMINI_TASK_ACP_TURN_TIMEOUT": "5",
        ]) {
            let driver = CardlessBlockedDriver()
            let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
            let transport = SpyPermissionTransport()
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
                "jsonrpc": "2.0", "id": 3, "method": "session/prompt",
                "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "check git status"]]],
            ])
            let finished = transport.waitForResponse(id: 3, timeout: 5.0)
            XCTAssertNotNil(finished, "cardless blocked turn must finish instead of hanging")
            XCTAssertEqual((finished?["error"] as? [String: Any])?["code"] as? Int, -32603)
            XCTAssertEqual(store.get(sessionId)?.unsettledTurn?.kind, .stopUnconfirmed)
            XCTAssertEqual(transport.permissionRequestCount(), 0)
            XCTAssertEqual(driver.resolveCallCount(), 0)

            let updates = transport.recordedUpdates()
            let toolUpdates = updates.compactMap { item -> [String: Any]? in
                let update = (item["params"] as? [String: Any])?["update"] as? [String: Any]
                guard update?["sessionUpdate"] as? String == "tool_call_update" else { return nil }
                return update
            }
            XCTAssertTrue(toolUpdates.contains {
                let rawInput = $0["rawInput"] as? [String: Any]
                return ($0["toolCallId"] as? String) == "tc-git-blocked"
                    && ($0["status"] as? String) == "failed"
                    && (rawInput?["failureReason"] as? String) == TurnEngine.unresolvedConsentToolFailureReason
            }, "blocked tool call must be marked failed with failureReason on convergence")
            XCTAssertFalse(toolUpdates.contains {
                ($0["toolCallId"] as? String) == "tc-git-blocked"
                    && ($0["status"] as? String) == "completed"
            }, "blocked tool call must not be mis-marked completed")

            let messageText = updates.compactMap { item -> String? in
                let update = (item["params"] as? [String: Any])?["update"] as? [String: Any]
                guard update?["sessionUpdate"] as? String == "agent_message_chunk" else { return nil }
                return (update?["content"] as? [String: Any])?["text"] as? String
            }.joined()
            XCTAssertTrue(messageText.contains(TurnEngine.unresolvedConsentNotice), messageText)
        }
    }

    func testUnresolvedConsentGraceConfiguration() {
        XCTAssertEqual(RuntimeConfig.unresolvedConsentGrace(environment: [:]), 4.0)
        XCTAssertEqual(RuntimeConfig.unresolvedConsentGrace(environment: ["GEMINI_TASK_ACP_UNRESOLVED_CONSENT_GRACE": "3.5"]), 3.5)
        XCTAssertEqual(RuntimeConfig.unresolvedConsentGrace(environment: ["GEMINI_TASK_ACP_UNRESOLVED_CONSENT_GRACE": "0"]), 0)
        XCTAssertEqual(RuntimeConfig.unresolvedConsentGrace(environment: ["GEMINI_TASK_ACP_UNRESOLVED_CONSENT_GRACE": "-1"]), 4.0)
        XCTAssertEqual(RuntimeConfig.unresolvedConsentGrace(environment: ["GEMINI_TASK_ACP_UNRESOLVED_CONSENT_GRACE": "abc"]), 4.0)
        XCTAssertEqual(RuntimeConfig.unresolvedConsentGrace(environment: ["GEMINI_TASK_ACP_UNRESOLVED_CONSENT_GRACE": "inf"]), 4.0)
        XCTAssertEqual(RuntimeConfig.unresolvedConsentGrace(environment: ["GEMINI_TASK_ACP_UNRESOLVED_CONSENT_GRACE": "nan"]), 4.0)
    }

    func testF13PermissionFlowPassesButtonIDsAndHandlesAllowAndReject() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("f13-perm-flow-\(UUID().uuidString)")
        let t3Home = root.appendingPathComponent("t3home")
        let scratchCwd = t3Home.appendingPathComponent("scratch/2026-12-22-f13")
        try FileManager.default.createDirectory(at: scratchCwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plist = root.appendingPathComponent("empty.plist")
        XCTAssertTrue(NSDictionary().write(toFile: plist.path, atomically: true))

        final class F13MockDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.02
            private let lock = NSLock()
            private var resolved = false
            private var captured: [(allow: Bool, expected: ApprovalRequest?)] = []
            private let approval: ApprovalRequest

            init(approval: ApprovalRequest) {
                self.approval = approval
            }

            func recordedResolutions() -> [(allow: Bool, expected: ApprovalRequest?)] {
                lock.lock()
                defer { lock.unlock() }
                return captured
            }

            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                existingChatUUID.isEmpty ? "chat-f13-1" : existingChatUUID
            }
            func observation(chatUUID: String) -> TurnObservation {
                _ = chatUUID
                lock.lock()
                let isResolved = resolved
                lock.unlock()
                if isResolved {
                    return TurnObservation(
                        markdown: "done after consent",
                        stopVisible: false,
                        byteSize: 18,
                        replyFromDB: true,
                        dbCompletion: .complete,
                        goalStatus: .done
                    )
                }
                return TurnObservation(
                    markdown: "",
                    stopVisible: true,
                    byteSize: 10,
                    approval: approval,
                    waitingForInput: true,
                    blocksFinish: true,
                    replyFromDB: true,
                    origin: .assistant,
                    dbCompletion: .streaming,
                    hasToolConsentBlock: true,
                    goalStatus: .blocked
                )
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
                _ = chatUUID
                lock.lock()
                captured.append((allow: allow, expected: expected))
                resolved = true
                lock.unlock()
                return .success
            }
            func stopConversation(chatUUID: String) -> Bool { true }
        }

        final class PermissionDecisionTransport: AcpTransport {
            var outputClosed: Bool { false }
            private let lock = NSLock()
            private var responses: [String: [String: Any]] = [:]
            private var updates: [[String: Any]] = []
            private var permissionParams: [[String: Any]] = []
            private let optionId: String
            private let signal = DispatchSemaphore(value: 0)

            init(optionId: String) {
                self.optionId = optionId
            }

            func readMessage() -> [String: Any]? { nil }
            func deliverIfResponse(_ message: [String: Any]) -> Bool { false }
            @discardableResult func respond(id: Any, result: Any) -> FrameWriteResult {
                lock.lock()
                responses[JsonRpcTransport.idKey(id)] = ["id": id, "result": result]
                lock.unlock()
                signal.signal()
                return .complete
            }
            @discardableResult func respondError(id: Any, code: Int, message: String) -> FrameWriteResult {
                lock.lock()
                responses[JsonRpcTransport.idKey(id)] = ["id": id, "error": ["code": code, "message": message]]
                lock.unlock()
                signal.signal()
                return .complete
            }
            @discardableResult func notify(method: String, params: [String: Any]) -> FrameWriteResult {
                lock.lock()
                updates.append(["method": method, "params": params])
                lock.unlock()
                return .complete
            }
            func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval) -> [String: Any]? {
                _ = timeout
                guard method == "session/request_permission" else { return nil }
                lock.lock()
                permissionParams.append(params)
                lock.unlock()
                return ["result": ["outcome": ["outcome": "selected", "optionId": optionId]]]
            }
            func recordedPermissionParams() -> [[String: Any]] {
                lock.lock()
                defer { lock.unlock() }
                return permissionParams
            }
            func recordedUpdates() -> [[String: Any]] {
                lock.lock()
                defer { lock.unlock() }
                return updates
            }
            func response(id: Any) -> [String: Any]? {
                lock.lock()
                defer { lock.unlock() }
                return responses[JsonRpcTransport.idKey(id)]
            }
            func waitForResponse(id: Any, timeout: TimeInterval) -> [String: Any]? {
                let deadline = Date().addingTimeInterval(timeout)
                while Date() < deadline {
                    if let found = response(id: id) { return found }
                    _ = signal.wait(timeout: .now() + 0.05)
                }
                return response(id: id)
            }

            @discardableResult func respondError(id: Any, code: Int, message: String, data: [String: Any]?) -> FrameWriteResult { respondError(id: id, code: code, message: message) }

            func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval, control: TurnControl?, onWritten: (() -> Void)?) -> [String: Any]? { onWritten?(); return sendReverseRequest(method: method, params: params, timeout: timeout) }
}

        let approval = ApprovalRequest(
            kind: "tool",
            title: "Connect Git (desktop)",
            target: "Git (desktop)",
            identity: "db-action-card:f13:git_desktop",
            stableIdentity: "db-action-card:f13:git_desktop",
            allowLabel: "Continue",
            denyLabel: "Not now",
            allowButtonID: "ToolConsentActionButton_1",
            denyButtonID: "ToolConsentActionButton_0",
            body: "Allow Gemini to connect to Git (desktop)?"
        )

        for (optionId, expectedAllow) in [("allow-once", true), ("reject-once", false)] {
            withEnvironment([
                "T3CODE_HOME": t3Home.path,
                "GEMINI_TASK_ACP_PLIST": plist.path,
                "GEMINI_TASK_ACP_USER_ALIAS": "user9",
                "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn-\(optionId).log").path,
                "GEMINI_TASK_ACP_DB_SETTLE": "0",
                "GEMINI_TASK_ACP_DB_COMPLETE_SETTLE": "0",
                "GEMINI_TASK_ACP_UNRESOLVED_CONSENT_GRACE": "0.05",
                "GEMINI_TASK_ACP_TURN_TIMEOUT": "5",
            ]) {
                let driver = F13MockDriver(approval: approval)
                let store = SessionStore(directory: root.appendingPathComponent("state-\(optionId)"), environment: [:])
                let transport = PermissionDecisionTransport(optionId: optionId)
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
                    "jsonrpc": "2.0", "id": 3, "method": "session/prompt",
                    "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "check git status"]]],
                ])
                let finished = transport.waitForResponse(id: 3, timeout: 5.0)
                XCTAssertEqual((finished?["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")

                let perms = transport.recordedPermissionParams()
                XCTAssertEqual(perms.count, 1)
                let toolCall = perms[0]["toolCall"] as? [String: Any]
                XCTAssertEqual(toolCall?["kind"] as? String, "other")
                XCTAssertEqual(toolCall?["title"] as? String, "Connect Git (desktop)")
                let optionIDs = (perms[0]["options"] as? [[String: Any]] ?? []).compactMap { $0["optionId"] as? String }
                XCTAssertEqual(optionIDs, ["allow-once", "reject-once"])

                let resolutions = driver.recordedResolutions()
                XCTAssertEqual(resolutions.count, 1)
                XCTAssertEqual(resolutions[0].allow, expectedAllow)
                XCTAssertEqual(resolutions[0].expected?.allowButtonID, "ToolConsentActionButton_1")
                XCTAssertEqual(resolutions[0].expected?.denyButtonID, "ToolConsentActionButton_0")

                let messageText = transport.recordedUpdates().compactMap { item -> String? in
                    let update = (item["params"] as? [String: Any])?["update"] as? [String: Any]
                    guard update?["sessionUpdate"] as? String == "agent_message_chunk" else { return nil }
                    return (update?["content"] as? [String: Any])?["text"] as? String
                }.joined()
                XCTAssertFalse(messageText.contains(TurnEngine.unresolvedConsentNotice), "f13 approval must not trigger 4s fallback")
            }
        }
    }

    func testF13PermissionFlowClickFailureDoesNotHang() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("f13-click-fail-\(UUID().uuidString)")
        let t3Home = root.appendingPathComponent("t3home")
        let scratchCwd = t3Home.appendingPathComponent("scratch/2026-12-22-f13-fail")
        try FileManager.default.createDirectory(at: scratchCwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plist = root.appendingPathComponent("empty.plist")
        XCTAssertTrue(NSDictionary().write(toFile: plist.path, atomically: true))

        final class FailingClickDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.02
            private let approval = ApprovalRequest(
                kind: "tool",
                title: "Connect Git (desktop)",
                target: "Git (desktop)",
                identity: "db-action-card:f13:git_desktop",
                stableIdentity: "db-action-card:f13:git_desktop",
                allowLabel: "Continue",
                denyLabel: "Not now",
                allowButtonID: "ToolConsentActionButton_1",
                denyButtonID: "ToolConsentActionButton_0"
            )
            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                existingChatUUID.isEmpty ? "chat-f13-fail" : existingChatUUID
            }
            func observation(chatUUID: String) -> TurnObservation {
                _ = chatUUID
                return TurnObservation(
                    markdown: "",
                    stopVisible: true,
                    byteSize: 10,
                    approval: approval,
                    waitingForInput: true,
                    blocksFinish: true,
                    replyFromDB: true,
                    origin: .assistant,
                    dbCompletion: .streaming,
                    hasToolConsentBlock: true,
                    goalStatus: .blocked
                )
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
                _ = chatUUID; _ = allow; _ = expected
                return .failure("button-disabled")
            }
            func stopConversation(chatUUID: String) -> Bool { true }
        }

        final class AllowOnceTransport: AcpTransport {
            var outputClosed: Bool { false }
            private let lock = NSLock()
            private var responses: [String: [String: Any]] = [:]
            private let signal = DispatchSemaphore(value: 0)
            func readMessage() -> [String: Any]? { nil }
            func deliverIfResponse(_ message: [String: Any]) -> Bool { false }
            @discardableResult func respond(id: Any, result: Any) -> FrameWriteResult {
                lock.lock()
                responses[JsonRpcTransport.idKey(id)] = ["id": id, "result": result]
                lock.unlock()
                signal.signal()
                return .complete
            }
            @discardableResult func respondError(id: Any, code: Int, message: String) -> FrameWriteResult {
                lock.lock()
                responses[JsonRpcTransport.idKey(id)] = ["id": id, "error": ["code": code, "message": message]]
                lock.unlock()
                signal.signal()
                return .complete
            }
            @discardableResult func notify(method: String, params: [String: Any]) -> FrameWriteResult { .complete }
            func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval) -> [String: Any]? {
                _ = timeout
                guard method == "session/request_permission" else { return nil }
                return ["result": ["outcome": ["outcome": "selected", "optionId": "allow-once"]]]
            }
            func response(id: Any) -> [String: Any]? {
                lock.lock()
                defer { lock.unlock() }
                return responses[JsonRpcTransport.idKey(id)]
            }
            func waitForResponse(id: Any, timeout: TimeInterval) -> [String: Any]? {
                let deadline = Date().addingTimeInterval(timeout)
                while Date() < deadline {
                    if let found = response(id: id) { return found }
                    _ = signal.wait(timeout: .now() + 0.05)
                }
                return response(id: id)
            }

            @discardableResult func respondError(id: Any, code: Int, message: String, data: [String: Any]?) -> FrameWriteResult { respondError(id: id, code: code, message: message) }

            func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval, control: TurnControl?, onWritten: (() -> Void)?) -> [String: Any]? { onWritten?(); return sendReverseRequest(method: method, params: params, timeout: timeout) }
}

        withEnvironment([
            "T3CODE_HOME": t3Home.path,
            "GEMINI_TASK_ACP_PLIST": plist.path,
            "GEMINI_TASK_ACP_USER_ALIAS": "user9",
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn-fail.log").path,
            "GEMINI_ACP_TEST_MODE": "1",
            "GEMINI_TASK_ACP_TURN_TIMEOUT": "5",
        ]) {
            let driver = FailingClickDriver()
            let store = SessionStore(directory: root.appendingPathComponent("state-fail"), environment: [:])
            let transport = AllowOnceTransport()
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
                "jsonrpc": "2.0", "id": 3, "method": "session/prompt",
                "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "check git status"]]],
            ])
            let finished = transport.waitForResponse(id: 3, timeout: 4.0)
            XCTAssertNotNil(finished, "failed f13 click must exit cleanly instead of hanging")
            let errorMessage = (finished?["error"] as? [String: Any])?["message"] as? String ?? ""
            XCTAssertTrue(
                errorMessage.contains("failed to click the allow button"),
                "expected click retry exhaustion error, got: \(errorMessage)"
            )
        }
    }

    func testServerEnvironmentOverrideIsolatesTurnLogTraceAndSkipsUnchangedPostTurnModelSync() throws {
        let outerRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("gemdex-env-outer-\(UUID().uuidString)")
        let innerRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("gemdex-env-inner-\(UUID().uuidString)")
        let cwd = innerRoot.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: outerRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: outerRoot)
            try? FileManager.default.removeItem(at: innerRoot)
        }
        let plist = innerRoot.appendingPathComponent("empty.plist")
        XCTAssertTrue(NSDictionary().write(toFile: plist.path, atomically: true))

        final class SyncProbeSpyDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.01
            var liveCurrent: String? = "Auto"
            var dbObservedModel: String? = "Neon"
            var pickerCalls: [Bool] = []
            var currentModelReads = 0
            var probeMutatesLiveModelTo: String? = "Neon"

            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? {
                currentModelReads += 1
                return liveCurrent
            }
            func latestModelName(chatUUID: String?, allowFallback: Bool) -> String? {
                chatUUID == "chat-sync-spy" ? dbObservedModel : nil
            }
            func pickerModelNames(allowProbe: Bool) -> [String] {
                pickerCalls.append(allowProbe)
                if allowProbe, let mutated = probeMutatesLiveModelTo {
                    liveCurrent = mutated
                }
                return ["Neon", "Helium"]
            }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                "chat-sync-spy"
            }
            func observation(chatUUID: String) -> TurnObservation {
                TurnObservation(markdown: "ok", stopVisible: false, byteSize: 2, replyFromDB: true, dbCompletion: .complete)
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult { .success }
            func stopConversation(chatUUID: String) -> Bool { true }
        }

        // Process env points at outerRoot, while AcpSessionServer receives innerRoot via environment override.
        withEnvironment([
            "GEMINI_TASK_ACP_STATE_DIR": outerRoot.path,
            "GEMINI_TASK_ACP_LOG_DIR": outerRoot.path,
        ]) {
            let spy = SyncProbeSpyDriver()
            let overrideEnv: [String: String] = [
                "GEMINI_TASK_ACP_STATE_DIR": innerRoot.appendingPathComponent("state").path,
                "GEMINI_TASK_ACP_LOG_DIR": innerRoot.appendingPathComponent("logs").path,
                "GEMINI_TASK_ACP_TRACE_CONTENT": "1",
                "GEMINI_TASK_ACP_PLIST": plist.path,
                "GEMINI_TASK_ACP_USER_ALIAS": "user9",
            ]
            let store = SessionStore(directory: innerRoot.appendingPathComponent("state"), environment: overrideEnv)
            let transport = RecordingTransport()
            let server = AcpSessionServer(driver: spy, sessions: store, mock: false, transport: transport, environment: overrideEnv)
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])

            // 1. session/new reads currentModelName AFTER pickerModelNames so post-probe liveCurrent ("Neon") is reflected.
            server.handle(["jsonrpc": "2.0", "id": 2, "method": "session/new", "params": ["cwd": cwd.path, "mcpServers": []]])
            let r2 = transport.response(id: 2)?["result"] as? [String: Any]
            let sid = r2?["sessionId"] as? String ?? ""
            XCTAssertEqual((r2?["models"] as? [String: Any])?["currentModelId"] as? String, "Neon")
            XCTAssertEqual(spy.pickerCalls, [true])
            let readsAfterNew = spy.currentModelReads

            // 2. Turn 1: DB observes "Neon" == record.model ("Neon") -> post-turn sync skips picker & AX reads completely.
            server.handle([
                "jsonrpc": "2.0", "id": 3, "method": "session/prompt",
                "params": ["sessionId": sid, "prompt": [["type": "text", "text": "hello"]]],
            ])
            XCTAssertEqual((transport.waitForResponse(id: 3, timeout: 5)?["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")
            XCTAssertEqual(spy.pickerCalls, [true], "unchanged post-turn model must not call pickerModelNames")
            XCTAssertEqual(spy.currentModelReads, readsAfterNew, "unchanged post-turn model must not read AX currentModelName")

            // 3. Turn 2: DB observes "Helium" != "Neon" -> post-turn sync passes allowProbe=false (never probes on deliver).
            spy.dbObservedModel = "Helium"
            server.handle([
                "jsonrpc": "2.0", "id": 4, "method": "session/prompt",
                "params": ["sessionId": sid, "prompt": [["type": "text", "text": "second"]]],
            ])
            XCTAssertEqual((transport.waitForResponse(id: 4, timeout: 5)?["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")
            XCTAssertEqual(spy.pickerCalls, [true, false], "changed post-turn model sync must call pickerModelNames(allowProbe: false)")
            XCTAssertEqual(store.get(sid)?.model, "Helium")

            // 4. TurnLog and TurnTrace landed in innerRoot/logs and left outerRoot untouched.
            let outerEntries = (try? FileManager.default.contentsOfDirectory(atPath: outerRoot.path)) ?? []
            XCTAssertTrue(outerEntries.isEmpty, "outer process env dir must remain untouched, got: \(outerEntries)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: innerRoot.appendingPathComponent("logs/last-turn.log").path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: innerRoot.appendingPathComponent("logs/last-trace.jsonl").path))
        }
    }
}

private extension AcpServerTests {
    final class FrozenDriver: AgentDriver {
        enum Freeze: CaseIterable {
            case repeatedStreaming, permanentHold, confirmationHold
            case consentHold, consentConfirmationHold, consentNoise, consentReady
            case truncatedComplete, terminalNoise, completeAtExpiry, shortSettle
            case confirmationHardFailure, confirmationBusy, confirmationBusyOnce, busyThenProgress
        }
        let pollInterval: TimeInterval = 0.01
        let firstSample = DispatchSemaphore(value: 0)
        let freeze: Freeze
        private var turn = 0
        private var state = TurnReplyState()
        var onSecondRead: (() -> Void)?
        private var confirming = false
        private(set) var confirmations = 0
        private var advanced = false
        private(set) var selectedStops: [String] = []
        private var reads = 0
        private(set) var holds = 0
        private(set) var stops: [String] = []
        private(set) var bindings: [String] = []

        init(_ freeze: Freeze) { self.freeze = freeze }
        func health() -> EnvironmentReport { EnvironmentReport() }
        func currentModelName() -> String? { "Neon" }
        func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
            turn += 1
            bindings.append(existingChatUUID)
            return existingChatUUID.isEmpty ? "chat-\(turn)" : existingChatUUID
        }
        func observation(chatUUID: String) -> TurnObservation {
            guard turn == 1 else {
                return TurnObservation(markdown: "done", stopVisible: false, byteSize: 4, replyFromDB: true, dbCompletion: .complete)
            }
            reads += 1
            if reads == 2 { onSecondRead?() }
            if confirming { confirmations += 1 }
            var snapshot = DBReplySnapshot(
                markdown: "partial", pk: 7, opt: 1, messageIndex: 1, byteSize: 7, rowCount: 1,
                hasTaskArtifacts: false, activityBlockCount: 0, thoughtField19Count: 0, thoughtField21Count: 0,
                topLevelVarints: [:], keyVersion: 1, cipherBytes: 8, plainBytes: 7,
                completionSignal: .complete
            )
            var result: DBReplyReadResult?
            switch freeze {
            case .permanentHold, .repeatedStreaming:
                snapshot.completionSignal = .streaming
                if freeze == .permanentHold && reads > 1 { result = .noNewRow() }
            case .confirmationHold:
                if confirming { result = .noNewRow() }
            case .consentHold, .consentConfirmationHold, .consentNoise, .consentReady:
                snapshot.completionSignal = .streaming
                if freeze == .consentHold {
                    snapshot.remyToolCalls = [DecodedToolCall(name: "read_file", summary: "synthetic-private-summary")]
                }
                snapshot.hasToolConsentBlock = true
                snapshot.goalStatus = .blocked
                snapshot.waitingForUser = true
                if (freeze == .consentHold && reads > 1) || (freeze == .consentConfirmationHold && confirming) {
                    result = .noNewRow()
                }
                if freeze == .consentNoise {
                    snapshot.unhandledMessageTreeFields = [
                        UnhandledMessageTreeField(fieldNumber: 91, wireType: 2, byteSize: 10 + reads % 2)
                    ]
                }
            case .truncatedComplete:
                snapshot.completionSignal = reads == 1 ? .streaming : .complete
                snapshot.markdown = reads == 1 ? "partial line\nheld tail" : "part"
            case .terminalNoise:
                snapshot.byteSize += reads % 2
            case .shortSettle:
                break
            case .busyThenProgress:
                if confirmations == 1 && !confirming && !advanced {
                    Thread.sleep(forTimeInterval: 0.3)
                    advanced = true
                }
                if advanced { snapshot.markdown = "advanced" }
                if confirming && confirmations <= 2 { result = .transientError("busy") }
            case .completeAtExpiry:
                // Let calmSince form on read 2, then cross the deadline on the ready read.
                if reads == 3 { Thread.sleep(forTimeInterval: 0.3) }
            case .confirmationHardFailure:
                if confirming { result = .hardFailure("fixture") }
            case .confirmationBusy, .confirmationBusyOnce:
                if confirming && (freeze == .confirmationBusy || confirmations == 1) {
                    result = .transientError("busy")
                }
            }
            if case .noNewRow = result { holds += 1 }
            confirming = true
            let sample = DBTurnCoordinator.observation(
                state: &state, result: result ?? .decrypted(snapshot), now: Double(reads * 200)
            )
            if reads == 1 { firstSample.signal() }
            return sample
        }
        func waitForNextPoll(timeout: TimeInterval) {
            confirming = false
            Thread.sleep(forTimeInterval: timeout)
        }
        func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult { .success }
        var lateTerminal = false
        func confirmUnsettledTurnTerminal(chatUUID: String, marker: UnsettledTurnMarker) -> Bool {
            lateTerminal && chatUUID == "chat-1" && marker.chatUUID == chatUUID
        }
        func stopSelectedConversation(chatUUID: String) -> Bool {
            selectedStops.append(chatUUID)
            return stopConversation(chatUUID: chatUUID)
        }
        func stopConversation(chatUUID: String) -> Bool {
            stops.append(chatUUID)
            return false
        }
    }

    func testCancelAndDeadlineDuringExpiringRead() throws {
        for cancel in [true, false] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let driver = FrozenDriver(.repeatedStreaming)
            let control = TurnControl()
            driver.onSecondRead = {
                if cancel {
                    control.cancel()
                } else {
                    Thread.sleep(forTimeInterval: 0.2)
                }
            }
            let store = SessionStore(directory: root, environment: [:])
            let server = AcpSessionServer(
                driver: driver, sessions: store, mock: true, transport: RecordingTransport(),
                environment: ["GEMINI_TASK_ACP_MODELS": "Neon", "GEMINI_TASK_ACP_STALL_TIMEOUT": "0.001",
                              "GEMINI_TASK_ACP_TURN_TIMEOUT": "0.15", "LC_ALL": "C"]
            )
            let record = SessionRecord(sessionId: "a", chatUUID: "", cwd: root.path, model: "Neon",
                                       title: "", createdAt: 1, updatedAt: 1, turnCount: 0)
            store.upsert(record)
            let outcome = server.runTurn(record: record, text: "test", control: control)
            if cancel {
                XCTAssertEqual(outcome.stopReason, "cancelled")
                XCTAssertNil(outcome.failure)
            } else {
                XCTAssertEqual(outcome.failure, L10n.acpTurnTimeout(seconds: "0.15", locale: .en))
            }
            if cancel {
                XCTAssertNil(outcome.errorData)
            } else {
                XCTAssertEqual(outcome.errorData?["code"] as? String, "GEMINI_TURN_FAILED")
                XCTAssertEqual(outcome.errorData?["reason"] as? String, "turn-timeout")
                XCTAssertEqual(outcome.errorData?["stopConfirmed"] as? Bool, false)
            }
            XCTAssertEqual(driver.stops, ["chat-1"])
        }
    }

    func testFrozenAssistantReleasesQueuedTurn(_ freeze: FrozenDriver.Freeze) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let driver = FrozenDriver(freeze)
        let resume = DispatchSemaphore(value: 0)
        driver.onSecondRead = { _ = resume.wait(timeout: .now() + 2) }
        let stallTimeout: String = {
            switch freeze {
            case .shortSettle, .consentReady: return "0.001"
            case .truncatedComplete: return "1.0"
            case .completeAtExpiry, .busyThenProgress: return "0.25"
            case .confirmationBusyOnce: return "0.25"
            default: return "0.25"
            }
        }()
        let harness = try PipeServerHarness(stateDir: root, environment: [
            "GEMINI_TASK_ACP_MODELS": "Neon", "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("turn.log").path,
            "GEMINI_TASK_ACP_STALL_TIMEOUT": stallTimeout,
            "GEMINI_TASK_ACP_UNRESOLVED_CONSENT_GRACE": "0.1", "GEMINI_TASK_ACP_DB_COMPLETE_SETTLE": "0.01",
        ], driver: driver)
        defer { harness.shutdown() }
        harness.send(["id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
        XCTAssertNotNil(harness.waitForResponse(id: 1, timeout: 2))
        func session(_ id: Int) -> String {
            harness.send(["id": id, "method": "session/new", "params": ["cwd": root.path, "mcpServers": []]])
            let result = harness.waitForResponse(id: id, timeout: 2)?["result"] as? [String: Any]
            return result?["sessionId"] as? String ?? ""
        }
        func prompt(_ id: Int, _ sessionID: String) {
            harness.send(["id": id, "method": "session/prompt",
                          "params": ["sessionId": sessionID, "prompt": [["type": "text", "text": "test"]]]])
        }
        let a = session(2), b = session(3)
        XCTAssertNotEqual(a, b)
        prompt(4, a)
        XCTAssertEqual(driver.firstSample.wait(timeout: .now() + 2), .success)
        prompt(5, a)
        prompt(6, b)
        let busy = harness.waitForResponse(id: 5, timeout: 1)?["error"] as? [String: Any]
        XCTAssertEqual(busy?["code"] as? Int, -32603)
        XCTAssertEqual(busy?["message"] as? String, L10n.acpTurnAlreadyInProgress(locale: .en))
        XCTAssertNil(harness.waitForResponse(id: 6, timeout: 0.05))
        resume.signal()
        guard let response = harness.waitForResponse(id: 4, timeout: 2) else {
            XCTFail("testFrozenAssistantReleasesQueuedTurn(\(freeze)) A still busy after 2s")
            XCTAssertNil(harness.waitForResponse(id: 6, timeout: 0))
            harness.send(["method": "session/cancel", "params": ["sessionId": a]])
            XCTAssertNotNil(harness.waitForResponse(id: 4, timeout: 2))
            XCTAssertNotNil(harness.waitForResponse(id: 6, timeout: 2))
            return
        }
        let error = response["error"] as? [String: Any]
        let succeeds = [
            .completeAtExpiry,
            .shortSettle,
            .confirmationBusyOnce,
            .busyThenProgress,
            .truncatedComplete,
        ].contains(freeze)
        if succeeds {
            XCTAssertEqual((response["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")
        } else {
            XCTAssertEqual(error?["code"] as? Int, -32603)
            switch freeze {
            case .consentReady:
                XCTAssertEqual((error?["data"] as? [String: Any])?["code"] as? String, "STOP_UNCONFIRMED")
            case .confirmationHardFailure:
                XCTAssertEqual(error?["message"] as? String, "DB reply read failed: fixture")
            case .confirmationBusy:
                XCTAssertEqual(error?["message"] as? String, "DB reply temporarily unavailable: confirmation timeout")
            default:
                XCTAssertEqual((error?["data"] as? [String: Any])?["reason"] as? String, "post_assistant_stall")
            }
        }
        func expectSuccess(_ id: Int) {
            let result = harness.waitForResponse(id: id, timeout: 2)?["result"] as? [String: Any]
            XCTAssertEqual(result?["stopReason"] as? String, "end_turn")
        }
        expectSuccess(6)
        prompt(7, a)
        if succeeds {
            expectSuccess(7)
        } else {
            let blocked = harness.waitForResponse(id: 7, timeout: 2)?["error"] as? [String: Any]
            XCTAssertEqual((blocked?["data"] as? [String: Any])?["code"] as? String, "UNSETTLED_TURN")
            driver.lateTerminal = true
            prompt(8, a)
            expectSuccess(8)
        }
        switch freeze {
        case .permanentHold, .confirmationHold, .consentHold, .consentConfirmationHold:
            XCTAssertGreaterThan(driver.holds, 1)
        case .confirmationHardFailure, .completeAtExpiry, .shortSettle, .consentReady, .truncatedComplete:
            XCTAssertEqual(driver.confirmations, 1)
        case .confirmationBusy:
            XCTAssertGreaterThan(driver.confirmations, 1)
        case .confirmationBusyOnce:
            XCTAssertEqual(driver.confirmations, 2)
        case .busyThenProgress:
            XCTAssertEqual(driver.confirmations, 3)
        default:
            XCTAssertEqual(driver.confirmations, 0)
        }
        XCTAssertEqual(driver.stops, succeeds || freeze == .consentReady ? [] : ["chat-1"])
        XCTAssertEqual(driver.selectedStops, driver.stops)
        XCTAssertEqual(harness.responseCount(id: 4), 1)
        if freeze == .consentHold {
            let dir = root.appendingPathComponent("turns")
            let archives = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            let logs = try archives.map { try String(contentsOf: $0, encoding: .utf8) }.joined()
            XCTAssertTrue(logs.contains("tool_call_update"))
            XCTAssertFalse(logs.contains("toolCallIdSuffix"))
            XCTAssertFalse(logs.contains("synthetic-private-summary"))
            XCTAssertFalse(logs.contains(root.path))
        }
        XCTAssertEqual(driver.bindings, ["", "", "chat-1"])
    }

    func testInitializeAdvertisesSessionListCapability() {
        let sessionCaps = (AcpCodec.initializeResult(requestedVersion: 1)["agentCapabilities"] as? [String: Any])?[
            "sessionCapabilities"
        ] as? [String: Any]
        XCTAssertNotNil(sessionCaps?["list"] as? [String: Any])
    }

    func testSessionListFiltersByCanonicalCwdAndISO8601UpdatedAt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("session-list-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cwdA = root.appendingPathComponent("projA")
        let cwdB = root.appendingPathComponent("projB")
        try FileManager.default.createDirectory(at: cwdA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cwdB, withIntermediateDirectories: true)
        let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
        let now = Date().timeIntervalSince1970
        let canonicalA = FolderAuthResolver.canonical(cwdA.path)
        _ = store.upsert(SessionRecord(
            sessionId: "sess_a",
            chatUUID: "",
            cwd: canonicalA,
            model: "Neon",
            title: "A",
            createdAt: now,
            updatedAt: now + 10,
            turnCount: 0
        ))
        _ = store.upsert(SessionRecord(
            sessionId: "sess_b",
            chatUUID: "",
            cwd: FolderAuthResolver.canonical(cwdB.path),
            model: "Neon",
            title: "B",
            createdAt: now,
            updatedAt: now + 5,
            turnCount: 0
        ))
        let transport = RecordingTransport()
        let server = AcpSessionServer(
            driver: MockAgentDriver(),
            sessions: store,
            mock: true,
            transport: transport
        )
        server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
        server.handle(["jsonrpc": "2.0", "id": 2, "method": "session/list", "params": [:]])
        let allRows = (transport.response(id: 2)?["result"] as? [String: Any])?["sessions"] as? [[String: Any]] ?? []
        XCTAssertEqual(allRows.count, 2)
        for row in allRows {
            XCTAssertTrue(row["updatedAt"] is String, "updatedAt must be ISO-8601 string")
            XCTAssertNil(row["updatedAt"] as? Double)
        }
        let filterCwd = cwdA.path + "/"
        server.handle([
            "jsonrpc": "2.0",
            "id": 3,
            "method": "session/list",
            "params": ["cwd": filterCwd],
        ])
        let filtered = (transport.response(id: 3)?["result"] as? [String: Any])?["sessions"] as? [[String: Any]] ?? []
        XCTAssertEqual(filtered.map { $0["sessionId"] as? String }, ["sess_a"])
    }

    func testSessionListRejectsInvalidCwdFilter() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("session-list-invalid-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
        let transport = RecordingTransport()
        let server = AcpSessionServer(
            driver: MockAgentDriver(),
            sessions: store,
            mock: true,
            transport: transport
        )
        server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
        server.handle([
            "jsonrpc": "2.0",
            "id": 2,
            "method": "session/list",
            "params": ["cwd": ""],
        ])
        XCTAssertEqual((transport.response(id: 2)?["error"] as? [String: Any])?["code"] as? Int, -32602)
        server.handle([
            "jsonrpc": "2.0",
            "id": 3,
            "method": "session/list",
            "params": ["cwd": false],
        ])
        XCTAssertEqual((transport.response(id: 3)?["error"] as? [String: Any])?["code"] as? Int, -32602)
    }
}
