import CryptoKit
import Foundation
import Security
import SQLite3

final class ReduceAXOperationsTests {
    func runAll() throws {
        try testP0UnauthorizedWorkspacePassesAndInjectsWorkingDirectory()
        try testP0SessionNewAndResumePerformZeroPrewarmOrAXBeforePrompt()
        try testP1BadgePlistModelDiscoveryAndParsing()
        try testP1ReadOnlyAXCacheAndNonInteractiveDBModelLookup()
        testP1ShouldDriveModelPickerFiltersNonSwitchableModels()
        testP1ParsePickerOptionName()
        try testP21StopConversationDBTerminalPrecheckSkipsAXAndFallsBackConservatively()
        try testP21FollowUpCancelRequiresNewUserAndTerminalAssistantBeyondBaseline()
        testP22SendConfirmCoordinatorOnlyDismissesBackupOnTimeout()
        try testP23AccountResolverAuthStatusAndSignedOutDetectorFastPath()
        try testP24DeadCodeAndRemovedPathsStayAbsent()
    }

    // MARK: - P0

    func testP0UnauthorizedWorkspacePassesAndInjectsWorkingDirectory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("reduce-ax-p0-unauth-\(UUID().uuidString)")
        let cwd = root.appendingPathComponent("unlisted-project")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plist = root.appendingPathComponent("empty.plist")
        XCTAssertTrue(NSDictionary().write(toFile: plist.path, atomically: true))

        withEnvironment(
            [
                "GEMINI_TASK_ACP_PLIST": plist.path,
                "GEMINI_TASK_ACP_USER_ALIAS": "user9",
                "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
            ],
            clearing: ["T3CODE_HOME", "T3CODE_THREAD_ID", "GEMINI_TASK_ACP_SCRATCH_DIRS"]
        ) {
            let driver = MockAgentDriver()
            let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
            let transport = RecordingTransport()
            let server = AcpSessionServer(driver: driver, sessions: store, mock: false, transport: transport)
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
            server.handle([
                "jsonrpc": "2.0",
                "id": 2,
                "method": "session/new",
                "params": ["cwd": cwd.path, "mcpServers": []],
            ])
            let sessionId = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
            XCTAssertFalse(sessionId.isEmpty)
            XCTAssertTrue(driver.recordedSubmissions().isEmpty, "session/new must not submit a prompt")

            server.handle([
                "jsonrpc": "2.0",
                "id": 3,
                "method": "session/prompt",
                "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "inspect repo"]]],
            ])
            let finished = transport.waitForResponse(id: 3, timeout: 5)
            XCTAssertNil(finished?["error"])
            XCTAssertEqual((finished?["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")

            let submissions = driver.recordedSubmissions()
            XCTAssertEqual(submissions.count, 1)
            XCTAssertEqual(submissions[0].mountDir, "")
            XCTAssertTrue(submissions[0].prompt.contains("[Working Directory: \(FolderAuthResolver.canonical(cwd.path))]"))
            XCTAssertTrue(submissions[0].prompt.hasSuffix("inspect repo"))
        }
    }

    func testP0SessionNewAndResumePerformZeroPrewarmOrAXBeforePrompt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("reduce-ax-p0-noprewarm-\(UUID().uuidString)")
        let cwd = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        final class CountingDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.02
            var submitCount = 0
            var stopCount = 0
            var resolveCount = 0
            var observationCount = 0

            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                submitCount += 1
                return existingChatUUID.isEmpty ? "c_new" : existingChatUUID
            }
            func observation(chatUUID: String) -> TurnObservation {
                observationCount += 1
                return TurnObservation(markdown: "ok", stopVisible: false, byteSize: 2, replyFromDB: true, dbCompletion: .complete)
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
                resolveCount += 1
                return .success
            }
            func stopConversation(chatUUID: String) -> Bool {
                stopCount += 1
                return true
            }
        }

        let driver = CountingDriver()
        let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
        let transport = RecordingTransport()
        let server = AcpSessionServer(driver: driver, sessions: store, mock: false, transport: transport)
        server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
        server.handle([
            "jsonrpc": "2.0",
            "id": 2,
            "method": "session/new",
            "params": ["cwd": cwd.path, "mcpServers": []],
        ])
        let sid = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
        XCTAssertFalse(sid.isEmpty)
        XCTAssertEqual(driver.submitCount, 0)
        XCTAssertEqual(driver.stopCount, 0)
        XCTAssertEqual(driver.resolveCount, 0)
        XCTAssertEqual(driver.observationCount, 0)

        store.upsert(SessionRecord(
            sessionId: "sess_resumed",
            chatUUID: "chat_old",
            cwd: FolderAuthResolver.canonical(cwd.path),
            mountDir: nil,
            model: "Helium",
            title: "Old",
            createdAt: 1,
            updatedAt: 1,
            turnCount: 1
        ))
        server.handle([
            "jsonrpc": "2.0",
            "id": 3,
            "method": "session/resume",
            "params": ["sessionId": "sess_resumed"],
        ])
        XCTAssertNil(transport.response(id: 3)?["error"])
        XCTAssertEqual(driver.submitCount, 0)
        XCTAssertEqual(driver.stopCount, 0)
        XCTAssertEqual(driver.resolveCount, 0)
        XCTAssertEqual(driver.observationCount, 0)

        server.handle([
            "jsonrpc": "2.0",
            "id": 4,
            "method": "session/prompt",
            "params": ["sessionId": "sess_resumed", "prompt": [["type": "text", "text": "hello"]]],
        ])
        let finished = transport.waitForResponse(id: 4, timeout: 5)
        XCTAssertNil(finished?["error"])
        XCTAssertEqual(driver.submitCount, 1)
        XCTAssertEqual(driver.stopCount, 0)
        XCTAssertEqual(driver.resolveCount, 0)
    }

    // MARK: - P1

    func testP1BadgePlistModelDiscoveryAndParsing() throws {
        XCTAssertEqual(ModelCatalog.parseBadgeModelName("Neon4p0"), "Neon")
        XCTAssertEqual(ModelCatalog.parseBadgeModelName("Helium4p0"), "Helium")
        XCTAssertEqual(ModelCatalog.parseBadgeModelName("Argon3P5"), "Argon")
        XCTAssertEqual(ModelCatalog.parseBadgeModelName("Pro"), "Pro")
        XCTAssertNil(ModelCatalog.parseBadgeModelName("e6fa609c3fa255c0"))
        XCTAssertNil(ModelCatalog.parseBadgeModelName("Auto"))
        XCTAssertNil(ModelCatalog.parseBadgeModelName("default"))
        XCTAssertNil(ModelCatalog.parseBadgeModelName("gpt-5"))
        XCTAssertNil(ModelCatalog.parseBadgeModelName("12345"))
        XCTAssertNil(ModelCatalog.parseBadgeModelName(""))

        let dict: [String: Any] = [
            "user1_com.google.Gemini.seenNewModelBadgeIDs": [
                "Neon4p0",
                "Helium4p0",
                "neon4p1",
                "e6fa609c3fa255c0",
                "Auto",
                "gpt-5",
            ],
        ]
        XCTAssertEqual(
            ModelCatalog.badgeModelNames(fromPlistDictionary: dict, alias: "user1"),
            ["Neon", "Helium"]
        )
        XCTAssertEqual(ModelCatalog.badgeModelNames(fromPlistDictionary: dict, alias: "user2"), [])

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("reduce-ax-p1-badge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plistURL = root.appendingPathComponent("com.google.GeminiMacOS.plist")
        XCTAssertTrue((dict as NSDictionary).write(toFile: plistURL.path, atomically: true))
        XCTAssertEqual(
            ModelCatalog.badgeModelNames(
                environment: ["GEMINI_TASK_ACP_PLIST": plistURL.path, "GEMINI_TASK_ACP_USER_ALIAS": "user1"],
                alias: "user1",
                plistPath: plistURL.path
            ),
            ["Neon", "Helium"]
        )
        XCTAssertEqual(
            ModelCatalog.badgeModelNames(
                environment: [:],
                alias: "user1",
                plistPath: root.appendingPathComponent("missing.plist").path
            ),
            []
        )
    }

    func testP1ReadOnlyAXCacheAndNonInteractiveDBModelLookup() throws {
        // Driver currentModelName() returns the short AX cache without consulting plist.
        let driver = LiveGeminiAXDriver()
        driver.cache.cachedModelName = "Helium"
        driver.cache.cachedModelAt = CFAbsoluteTimeGetCurrent()
        XCTAssertEqual(driver.currentModelName(), "Helium")

        // Non-interactive DB model lookup reads normalized models when keystore is unlocked
        // and silently degrades when keystore denies non-interactive access.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("reduce-ax-p1-db-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let storePath = dir.appendingPathComponent("ChatInfo2.store").path
        let key = SymmetricKey(size: .bits256)
        try createStopTestStore(at: storePath)
        try insertModelTestAssistant(path: storePath, pk: 1, chatUUID: "c_done", index: 0, key: key, modelAttribution: "Used Helium model")
        try insertModelTestAssistant(path: storePath, pk: 2, chatUUID: "c_done", index: 1, key: key, modelAttribution: "Used auto model selection")
        try insertModelTestAssistant(path: storePath, pk: 3, chatUUID: "c_stopped", index: 0, key: key, modelDisplay: "Neon")
        // Chat-scoped backward scan: latest rows are corrupt / empty / unrecognized, must fall back to earlier valid row.
        try insertModelTestAssistant(path: storePath, pk: 10, chatUUID: "c_scan", index: 0, key: key, modelDisplay: "Helium")
        try insertModelTestAssistant(path: storePath, pk: 11, chatUUID: "c_scan", index: 1, key: key, modelAttribution: "Used some unknown custom routing")
        try insertModelTestAssistant(path: storePath, pk: 12, chatUUID: "c_scan", index: 2, key: key)
        try insertCorruptTestAssistant(path: storePath, pk: 13, chatUUID: "c_scan", index: 3)
        // Strict single-row lookup: earlier row is valid Neon, latest row has empty model or NULL encrypted blob.
        try insertModelTestAssistant(path: storePath, pk: 20, chatUUID: "c_strict_empty", index: 0, key: key, modelDisplay: "Neon")
        try insertModelTestAssistant(path: storePath, pk: 21, chatUUID: "c_strict_empty", index: 1, key: key)
        try insertModelTestAssistant(path: storePath, pk: 30, chatUUID: "c_strict_null", index: 0, key: key, modelDisplay: "Neon")
        try insertNullBlobTestAssistant(path: storePath, pk: 31, chatUUID: "c_strict_null", index: 1)

        let chatStore = PersistentChatStore(pathProvider: { storePath }, pathRefreshInterval: 60)
        let decryptor = ChatMessageDecryptor(chatStore: chatStore, keystore: StaticTestKeystore(key: key))
        XCTAssertEqual(decryptor.latestModelName(chatUUID: "c_done", allowInteraction: false), "Auto")
        XCTAssertEqual(decryptor.latestModelName(chatUUID: "c_stopped", allowInteraction: false), "Neon")
        XCTAssertEqual(decryptor.latestModelName(chatUUID: "c_stopped", allowFallback: false, allowInteraction: false), "Neon")
        XCTAssertEqual(decryptor.latestModelName(chatUUID: "c_scan", allowInteraction: false), "Helium")
        XCTAssertNil(decryptor.latestModelName(chatUUID: "c_scan", allowFallback: false, allowInteraction: false))
        XCTAssertEqual(decryptor.latestModelName(chatUUID: "c_strict_empty", allowFallback: true, allowInteraction: false), "Neon")
        XCTAssertNil(decryptor.latestModelName(chatUUID: "c_strict_empty", allowFallback: false, allowInteraction: false))
        XCTAssertEqual(decryptor.latestModelName(chatUUID: "c_strict_null", allowFallback: true, allowInteraction: false), "Neon")
        XCTAssertNil(decryptor.latestModelName(chatUUID: "c_strict_null", allowFallback: false, allowInteraction: false))
        XCTAssertEqual(decryptor.latestModelName(chatUUID: nil, allowInteraction: false), "Neon")

        final class LockedTestKeystore: KeyProviding {
            var probeCalls: [Bool] = []
            var nonInteractiveLoadCalls = 0
            func key(keyID: UInt32, version: UInt32, allowReload: Bool) throws -> SymmetricKey {
                throw KeystoreError.keychainDenied(errSecAuthFailed)
            }
            func status() -> KeystoreStatus {
                KeystoreStatus(state: "denied", loadedVersions: [], failureReason: "locked")
            }
            func probeLoad(allowInteraction: Bool) -> Result<[UInt32], KeystoreError> {
                probeCalls.append(allowInteraction)
                return .failure(.keychainDenied(errSecAuthFailed))
            }
            func loadNonInteractiveIfNeeded() -> Result<[UInt32], KeystoreError> {
                nonInteractiveLoadCalls += 1
                return .failure(.interactionNotAllowed(errSecInteractionNotAllowed))
            }
        }
        let locked = LockedTestKeystore()
        let lockedDecryptor = ChatMessageDecryptor(chatStore: chatStore, keystore: locked)
        XCTAssertNil(lockedDecryptor.latestModelName(chatUUID: "c_done", allowInteraction: false))
        XCTAssertEqual(locked.probeCalls, [])
        XCTAssertEqual(locked.nonInteractiveLoadCalls, 1)
    }

    func testP1ShouldDriveModelPickerFiltersNonSwitchableModels() {
        XCTAssertFalse(ModelCatalog.shouldDriveModelPicker(""))
        XCTAssertFalse(ModelCatalog.shouldDriveModelPicker("   "))
        XCTAssertFalse(ModelCatalog.shouldDriveModelPicker("default"))
        XCTAssertFalse(ModelCatalog.shouldDriveModelPicker("Auto"))
        XCTAssertFalse(ModelCatalog.shouldDriveModelPicker("auto"))
        XCTAssertFalse(ModelCatalog.shouldDriveModelPicker("gpt-5"))
        XCTAssertFalse(ModelCatalog.shouldDriveModelPicker("claude-sonnet"))
        XCTAssertFalse(ModelCatalog.shouldDriveModelPicker("openai/gpt-4o"))
        XCTAssertFalse(ModelCatalog.shouldDriveModelPicker("group"))

        // Arbitrary non-external Gemini model names are accepted dynamically without a static whitelist.
        XCTAssertTrue(ModelCatalog.shouldDriveModelPicker("Neon"))
        XCTAssertTrue(ModelCatalog.shouldDriveModelPicker("Helium"))
        XCTAssertTrue(ModelCatalog.shouldDriveModelPicker("Argon"))
        XCTAssertTrue(ModelCatalog.shouldDriveModelPicker("Gemini 3 Pro"))
    }

    func testP1ParsePickerOptionName() {
        XCTAssertEqual(ModelNameNormalizer.parsePickerOptionName(description: "Everyday help, Helium", title: ""), "Helium")
        XCTAssertEqual(ModelNameNormalizer.parsePickerOptionName(description: "Code & complex work, Carbon", title: ""), "Carbon")
        XCTAssertEqual(ModelNameNormalizer.parsePickerOptionName(description: "日常助手，Neon", title: ""), "Neon")
        XCTAssertEqual(ModelNameNormalizer.parsePickerOptionName(description: "Fast, everyday help, Helium", title: ""), "Helium")
        XCTAssertEqual(ModelNameNormalizer.parsePickerOptionName(description: "", title: "Everyday help, Helium"), "Helium")
        // Title is only consulted when description is empty; a no-comma label is never a model option.
        XCTAssertNil(ModelNameNormalizer.parsePickerOptionName(description: "No comma", title: "Carbon"))
        XCTAssertNil(ModelNameNormalizer.parsePickerOptionName(description: "No comma", title: "Carbon, Helium"))
        XCTAssertNil(ModelNameNormalizer.parsePickerOptionName(description: "", title: "Helium"))
        XCTAssertNil(ModelNameNormalizer.parsePickerOptionName(description: "Sub, gpt-5", title: ""))
        XCTAssertNil(ModelNameNormalizer.parsePickerOptionName(description: "Fastest answers, Auto", title: ""))
        XCTAssertNil(ModelNameNormalizer.parsePickerOptionName(description: "Auto", title: ""))
        XCTAssertNil(ModelNameNormalizer.parsePickerOptionName(description: "Thinking level", title: ""))
        XCTAssertNil(ModelNameNormalizer.parsePickerOptionName(description: "Thinking level", title: "Thinking level"))
        XCTAssertNil(ModelNameNormalizer.parsePickerOptionName(description: "", title: "Thinking level"))
        XCTAssertNil(ModelNameNormalizer.parsePickerOptionName(description: "No comma control", title: ""))
        XCTAssertNil(ModelNameNormalizer.parsePickerOptionName(description: "", title: ""))
    }

    // MARK: - P2.1

    func testP21StopConversationDBTerminalPrecheckSkipsAXAndFallsBackConservatively() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("reduce-ax-p21-stop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let storePath = dir.appendingPathComponent("ChatInfo2.store").path
        let key = SymmetricKey(size: .bits256)
        try createStopTestStore(at: storePath)

        let chatStore = PersistentChatStore(pathProvider: { storePath }, pathRefreshInterval: 60)
        let decryptor = ChatMessageDecryptor(chatStore: chatStore, keystore: StaticTestKeystore(key: key))

        // Case 1: Completed assistant row -> skip AX stop.
        try insertStopTestUser(path: storePath, pk: 1, chatUUID: "c_done", index: 0, key: key)
        try insertStopTestAssistant(
            path: storePath,
            pk: 2,
            chatUUID: "c_done",
            index: 1,
            key: key,
            completeness: .complete
        )
        XCTAssertTrue(StopConversationCoordinator.shouldSkipAXStop(chatUUID: "c_done", chatStore: chatStore, decryptor: decryptor))
        var axCalled = 0
        let doneResult = StopConversationCoordinator.stop(
            chatUUID: "c_done",
            isAlreadyTerminal: {
                StopConversationCoordinator.shouldSkipAXStop(chatUUID: "c_done", chatStore: chatStore, decryptor: decryptor)
            },
            performAXStop: {
                axCalled += 1
                return true
            }
        )
        XCTAssertTrue(doneResult)
        XCTAssertEqual(axCalled, 0)

        // Case 2: Stopped assistant row (`wasStopped = true`) -> skip AX stop.
        try insertStopTestUser(path: storePath, pk: 3, chatUUID: "c_stopped", index: 0, key: key)
        try insertStopTestAssistant(
            path: storePath,
            pk: 4,
            chatUUID: "c_stopped",
            index: 1,
            key: key,
            completeness: .partial,
            wasStopped: true
        )
        XCTAssertTrue(StopConversationCoordinator.shouldSkipAXStop(chatUUID: "c_stopped", chatStore: chatStore, decryptor: decryptor))

        // Case 3: Streaming assistant row -> conservative fallback to AX.
        try insertStopTestUser(path: storePath, pk: 5, chatUUID: "c_streaming", index: 0, key: key)
        try insertStopTestAssistant(
            path: storePath,
            pk: 6,
            chatUUID: "c_streaming",
            index: 1,
            key: key,
            completeness: .partial
        )
        XCTAssertFalse(StopConversationCoordinator.shouldSkipAXStop(chatUUID: "c_streaming", chatStore: chatStore, decryptor: decryptor))
        let streamResult = StopConversationCoordinator.stop(
            chatUUID: "c_streaming",
            isAlreadyTerminal: {
                StopConversationCoordinator.shouldSkipAXStop(chatUUID: "c_streaming", chatStore: chatStore, decryptor: decryptor)
            },
            performAXStop: {
                axCalled += 1
                return true
            }
        )
        XCTAssertTrue(streamResult)
        XCTAssertEqual(axCalled, 1)

        // Case 4: Pending approval / action card / tool consent block -> conservative fallback to AX.
        try insertStopTestUser(path: storePath, pk: 7, chatUUID: "c_consent", index: 0, key: key)
        try insertStopTestAssistant(
            path: storePath,
            pk: 8,
            chatUUID: "c_consent",
            index: 1,
            key: key,
            completeness: .complete,
            messageTree: ChatMessageProto.encodeActionCardBlockForTesting(
                cardID: "card_1",
                title: "Allow folder access",
                body: "Grant access to /tmp/proj",
                allowLabel: "Allow",
                denyLabel: "Deny",
                targetPath: "/tmp/proj"
            ),
            remyProcessingStates: [
                ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .blocked),
            ]
        )
        XCTAssertFalse(StopConversationCoordinator.shouldSkipAXStop(chatUUID: "c_consent", chatStore: chatStore, decryptor: decryptor))

        // Case 5: waitingForUser == true (browser actuation waiting state) -> conservative fallback to AX.
        try insertStopTestUser(path: storePath, pk: 10, chatUUID: "c_waiting", index: 0, key: key)
        try insertStopTestAssistant(
            path: storePath,
            pk: 11,
            chatUUID: "c_waiting",
            index: 1,
            key: key,
            completeness: .complete,
            remyProcessingStates: [
                ChatMessageProto.encodeRemyProcessingStateForTesting(browserActuationState: 2),
            ]
        )
        XCTAssertFalse(StopConversationCoordinator.shouldSkipAXStop(chatUUID: "c_waiting", chatStore: chatStore, decryptor: decryptor))

        // Case 6: Latest message is a user turn (newer than last completed assistant) -> conservative fallback to AX.
        try insertStopTestUser(path: storePath, pk: 9, chatUUID: "c_done", index: 2, key: key)
        XCTAssertFalse(StopConversationCoordinator.shouldSkipAXStop(chatUUID: "c_done", chatStore: chatStore, decryptor: decryptor))

        // Case 7: Missing chat / empty chatUUID / unavailable DB -> conservative fallback to AX.
        XCTAssertFalse(StopConversationCoordinator.shouldSkipAXStop(chatUUID: "c_missing", chatStore: chatStore, decryptor: decryptor))
        XCTAssertFalse(StopConversationCoordinator.shouldSkipAXStop(chatUUID: "", chatStore: chatStore, decryptor: decryptor))
        let missingStore = PersistentChatStore(pathProvider: { dir.appendingPathComponent("missing.store").path }, pathRefreshInterval: 60)
        let missingDecryptor = ChatMessageDecryptor(chatStore: missingStore, keystore: StaticTestKeystore(key: key))
        XCTAssertFalse(StopConversationCoordinator.shouldSkipAXStop(chatUUID: "c_done", chatStore: missingStore, decryptor: missingDecryptor))
    }

    func testP21FollowUpCancelRequiresNewUserAndTerminalAssistantBeyondBaseline() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("reduce-ax-p21-followup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let storePath = dir.appendingPathComponent("ChatInfo2.store").path
        let key = SymmetricKey(size: .bits256)
        try createStopTestStore(at: storePath)

        let chatStore = PersistentChatStore(pathProvider: { storePath }, pathRefreshInterval: 60)
        let decryptor = ChatMessageDecryptor(chatStore: chatStore, keystore: StaticTestKeystore(key: key))

        let followUpChats = [
            "c_followup_old",
            "c_followup_user_only",
            "c_followup_streaming",
            "c_followup_terminal",
        ]
        for (offset, chat) in followUpChats.enumerated() {
            let base = Int64(100 + offset * 10)
            try insertStopTestUser(path: storePath, pk: base, chatUUID: chat, index: 0, key: key)
            try insertStopTestAssistant(
                path: storePath,
                pk: base + 1,
                chatUUID: chat,
                index: 1,
                key: key,
                completeness: .complete
            )
        }

        // Case A: follow-up sent, new user row not flushed yet; DB still shows the
        // previous complete assistant. Must NOT skip AX stop.
        let oldBaseline = StopTurnBaseline(userPK: 100, assistantPK: 101)
        XCTAssertFalse(StopConversationCoordinator.shouldSkipAXStop(
            chatUUID: "c_followup_old",
            chatStore: chatStore,
            decryptor: decryptor,
            baseline: oldBaseline
        ))
        var axCalls = 0
        _ = StopConversationCoordinator.stop(
            chatUUID: "c_followup_old",
            isAlreadyTerminal: {
                StopConversationCoordinator.shouldSkipAXStop(
                    chatUUID: "c_followup_old",
                    chatStore: chatStore,
                    decryptor: decryptor,
                    baseline: oldBaseline
                )
            },
            performAXStop: {
                axCalls += 1
                return true
            }
        )
        XCTAssertEqual(axCalls, 1, "stale previous turn must fall back to AX stop")

        // Case B1: new user row flushed, but no new assistant row yet.
        try insertStopTestUser(path: storePath, pk: 112, chatUUID: "c_followup_user_only", index: 2, key: key)
        let userOnlyBaseline = StopTurnBaseline(userPK: 110, assistantPK: 111)
        XCTAssertFalse(StopConversationCoordinator.shouldSkipAXStop(
            chatUUID: "c_followup_user_only",
            chatStore: chatStore,
            decryptor: decryptor,
            baseline: userOnlyBaseline
        ))

        // Case B2: new user row flushed and new assistant still streaming.
        try insertStopTestUser(path: storePath, pk: 122, chatUUID: "c_followup_streaming", index: 2, key: key)
        try insertStopTestAssistant(
            path: storePath,
            pk: 123,
            chatUUID: "c_followup_streaming",
            index: 3,
            key: key,
            completeness: .partial
        )
        let streamingBaseline = StopTurnBaseline(userPK: 120, assistantPK: 121)
        XCTAssertFalse(StopConversationCoordinator.shouldSkipAXStop(
            chatUUID: "c_followup_streaming",
            chatStore: chatStore,
            decryptor: decryptor,
            baseline: streamingBaseline
        ))

        // Case C: new user row and terminal assistant beyond baseline -> skip AX stop.
        try insertStopTestUser(path: storePath, pk: 132, chatUUID: "c_followup_terminal", index: 2, key: key)
        try insertStopTestAssistant(
            path: storePath,
            pk: 133,
            chatUUID: "c_followup_terminal",
            index: 3,
            key: key,
            completeness: .complete
        )
        let terminalBaseline = StopTurnBaseline(userPK: 130, assistantPK: 131)
        XCTAssertTrue(StopConversationCoordinator.shouldSkipAXStop(
            chatUUID: "c_followup_terminal",
            chatStore: chatStore,
            decryptor: decryptor,
            baseline: terminalBaseline
        ))

        // Case D: brand-new chat baseline (0, 0) requires a new user row first.
        let newBaseline = StopTurnBaseline(userPK: 0, assistantPK: 0)
        XCTAssertFalse(StopConversationCoordinator.shouldSkipAXStop(
            chatUUID: "c_followup_new",
            chatStore: chatStore,
            decryptor: decryptor,
            baseline: newBaseline
        ))
        try insertStopTestUser(path: storePath, pk: 140, chatUUID: "c_followup_new", index: 0, key: key)
        XCTAssertFalse(StopConversationCoordinator.shouldSkipAXStop(
            chatUUID: "c_followup_new",
            chatStore: chatStore,
            decryptor: decryptor,
            baseline: newBaseline
        ))
        try insertStopTestAssistant(
            path: storePath,
            pk: 141,
            chatUUID: "c_followup_new",
            index: 1,
            key: key,
            completeness: .complete
        )
        XCTAssertTrue(StopConversationCoordinator.shouldSkipAXStop(
            chatUUID: "c_followup_new",
            chatStore: chatStore,
            decryptor: decryptor,
            baseline: newBaseline
        ))

        // Case E: invalid baseline (DB read failed before submit) always falls back to AX.
        XCTAssertFalse(StopConversationCoordinator.shouldSkipAXStop(
            chatUUID: "c_followup_terminal",
            chatStore: chatStore,
            decryptor: decryptor,
            baseline: StopTurnBaseline(userPK: 0, assistantPK: 0, valid: false)
        ))
    }

    // MARK: - P2.2

    func testP22SendConfirmCoordinatorOnlyDismissesBackupOnTimeout() {
        // 1. Happy path: primary wait confirms send -> dismissBackup is NEVER called.
        var dismissCalls = 0
        var afterDismissCalls = 0
        let fast = SendConfirmCoordinator.confirmSend(
            waitPrimary: { true },
            dismissBackup: {
                dismissCalls += 1
                return true
            },
            waitAfterDismiss: {
                afterDismissCalls += 1
                return true
            }
        )
        XCTAssertTrue(fast)
        XCTAssertEqual(dismissCalls, 0)
        XCTAssertEqual(afterDismissCalls, 0)

        // 2. Timeout + backup popup dismissed -> dismissBackup called once, then post-dismiss wait runs once.
        dismissCalls = 0
        afterDismissCalls = 0
        let recovered = SendConfirmCoordinator.confirmSend(
            waitPrimary: { false },
            dismissBackup: {
                dismissCalls += 1
                return true
            },
            waitAfterDismiss: {
                afterDismissCalls += 1
                return true
            }
        )
        XCTAssertTrue(recovered)
        XCTAssertEqual(dismissCalls, 1)
        XCTAssertEqual(afterDismissCalls, 1)

        // 3. Timeout + no backup popup -> dismissBackup called once, no extra wait.
        dismissCalls = 0
        afterDismissCalls = 0
        let unconfirmed = SendConfirmCoordinator.confirmSend(
            waitPrimary: { false },
            dismissBackup: {
                dismissCalls += 1
                return false
            },
            waitAfterDismiss: {
                afterDismissCalls += 1
                return true
            }
        )
        XCTAssertFalse(unconfirmed)
        XCTAssertEqual(dismissCalls, 1)
        XCTAssertEqual(afterDismissCalls, 0)
    }

    // MARK: - P2.3

    func testP23AccountResolverAuthStatusAndSignedOutDetectorFastPath() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("reduce-ax-p23-auth-\(UUID().uuidString)")
        let accountDir = home.appendingPathComponent("Library/Application Support/com.google.GeminiMacOS")
        try FileManager.default.createDirectory(at: accountDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let configURL = accountDir.appendingPathComponent("account_config")

        // 1. Missing account_config -> .unknown (fall back to AX; never misclassify a signed-in user)
        XCTAssertEqual(AccountResolver.authStatus(home: home.path, environment: [:]), .unknown)

        // 2. Empty file -> .unknown
        try Data().write(to: configURL)
        XCTAssertEqual(AccountResolver.authStatus(home: home.path, environment: [:]), .unknown)

        // 3. Existing non-empty file that cannot be read -> .unknown
        var noField4 = Data()
        ProtobufWireWriter.appendString(1, "meta", to: &noField4)
        try noField4.write(to: configURL)
        XCTAssertEqual(
            AccountResolver.authStatus(home: home.path, environment: [:], readData: { _ in nil }),
            .unknown
        )

        // 4. Valid non-empty protobuf without field 4 -> .signedOut
        XCTAssertEqual(AccountResolver.authStatus(home: home.path, environment: [:]), .signedOut)

        // 5. Valid protobuf with empty field 4 -> .signedOut
        var emptyField4 = Data()
        ProtobufWireWriter.appendString(4, "   ", to: &emptyField4)
        try emptyField4.write(to: configURL)
        XCTAssertEqual(AccountResolver.authStatus(home: home.path, environment: [:]), .signedOut)

        // 6. Valid protobuf with active alias in field 4 -> .signedIn
        var signedInData = Data()
        ProtobufWireWriter.appendString(4, "user_active_9", to: &signedInData)
        try signedInData.write(to: configURL)
        XCTAssertEqual(
            AccountResolver.authStatus(home: home.path, environment: [:]),
            .signedIn(alias: "user_active_9", source: "account_config")
        )

        // 7. Corrupt protobuf bytes -> .unknown (does not falsely claim signedOut)
        try Data([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]).write(to: configURL)
        XCTAssertEqual(AccountResolver.authStatus(home: home.path, environment: [:]), .unknown)

        // 8. SignedOutDetector matrix: a visible composer always wins over static status.
        var axChecks = 0
        XCTAssertTrue(SignedOutDetector.isSignedOut(authStatus: .signedOut, hasComposer: false) {
            axChecks += 1
            return false
        })
        XCTAssertEqual(axChecks, 0)

        XCTAssertFalse(SignedOutDetector.isSignedOut(authStatus: .signedOut, hasComposer: true) {
            axChecks += 1
            return true
        })
        XCTAssertEqual(axChecks, 0)

        XCTAssertFalse(SignedOutDetector.isSignedOut(
            authStatus: .signedIn(alias: "user_active_9", source: "account_config"),
            hasComposer: true
        ) {
            axChecks += 1
            return true
        })
        XCTAssertEqual(axChecks, 0)

        XCTAssertTrue(SignedOutDetector.isSignedOut(
            authStatus: .signedIn(alias: "user_active_9", source: "account_config"),
            hasComposer: false
        ) {
            axChecks += 1
            return true
        })
        XCTAssertEqual(axChecks, 1)

        XCTAssertFalse(SignedOutDetector.isSignedOut(authStatus: .unknown, hasComposer: true) {
            axChecks += 1
            return true
        })
        XCTAssertEqual(axChecks, 1)

        XCTAssertTrue(SignedOutDetector.isSignedOut(authStatus: .unknown, hasComposer: false) {
            axChecks += 1
            return true
        })
        XCTAssertEqual(axChecks, 2)
    }

    // MARK: - P2.4

    func testP24DeadCodeAndRemovedPathsStayAbsent() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let axPrimitives = try String(
            contentsOf: root.appendingPathComponent("Sources/GeminiTaskACPKit/Driver/AXPrimitives.swift"),
            encoding: .utf8
        )
        for dead in ["axForegroundAlpha", "sidebarHits", "sidebarConversationIDs", "chosenSidebar"] {
            XCTAssertFalse(
                containsFuncDeclaration(axPrimitives, name: dead),
                "AXPrimitives still declares func \(dead)"
            )
        }
        let toolCard = try String(
            contentsOf: root.appendingPathComponent("Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+ToolCard.swift"),
            encoding: .utf8
        )
        for dead in ["findSheetToolCard", "findToolCard"] {
            XCTAssertFalse(
                containsFuncDeclaration(toolCard, name: dead),
                "GeminiAXDriver+ToolCard still declares func \(dead)"
            )
        }
        let folder = try String(
            contentsOf: root.appendingPathComponent("Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+Folder.swift"),
            encoding: .utf8
        )
        for removed in ["connectFolder", "connectFolderMenu", "acceptFolderSheet", "captureDesktop", "restoreDesktop"] {
            XCTAssertFalse(
                containsFuncDeclaration(folder, name: removed),
                "GeminiAXDriver+Folder still declares func \(removed)"
            )
        }
        XCTAssertTrue(
            containsFuncDeclaration(folder, name: "removeFolderButton"),
            "removeFolderButton declaration must be preserved"
        )
        let session = try String(
            contentsOf: root.appendingPathComponent("Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+Session.swift"),
            encoding: .utf8
        )
        for removed in ["prepareSessionImpl", "probeModelsImpl", "ensureTaskFolderMatch"] {
            XCTAssertFalse(
                containsFuncDeclaration(session, name: removed),
                "GeminiAXDriver+Session still declares func \(removed)"
            )
        }
        let agentDriver = try String(
            contentsOf: root.appendingPathComponent("Sources/GeminiTaskACPKit/Driver/AgentDriver.swift"),
            encoding: .utf8
        )
        let decryptorSource = try String(
            contentsOf: root.appendingPathComponent("Sources/GeminiTaskACPKit/Storage/ChatMessageDecryptor.swift"),
            encoding: .utf8
        )
        XCTAssertFalse(containsFuncDeclaration(agentDriver, name: "recentModelNames"), "AgentDriver still declares dead func recentModelNames")
        XCTAssertFalse(containsFuncDeclaration(decryptorSource, name: "recentModelNames"), "ChatMessageDecryptor still declares dead func recentModelNames")
        XCTAssertFalse(session.contains("decryptor."), "GeminiAXDriver+Session (healthImpl) must never call decryptor")
        XCTAssertTrue(
            session.contains("keystore.probeLoad(allowInteraction: false)"),
            "GeminiAXDriver+Session (healthImpl) should only run non-interactive keystore probe"
        )
        XCTAssertFalse(
            session.contains("allowInteraction: true"),
            "GeminiAXDriver+Session (healthImpl) must never trigger interactive keystore prompts"
        )
        XCTAssertTrue(
            containsFuncDeclaration(session, name: "startNewTaskImpl"),
            "startNewTaskImpl declaration must be preserved"
        )
        XCTAssertTrue(session.contains("removeFolderButton("), "startNewTaskImpl must keep removeFolderButton cleanup")
    }
}

private func containsFuncDeclaration(_ source: String, name: String) -> Bool {
    let escaped = NSRegularExpression.escapedPattern(for: name)
    let pattern = #"(?m)^[ \t]*(?:(?:public|private|internal|fileprivate|static|override|final)[ \t]+)*func[ \t]+"#
        + escaped
        + #"[ \t]*[(<]"#
    return source.range(of: pattern, options: .regularExpression) != nil
}

private final class StaticTestKeystore: KeyProviding {
    let key: SymmetricKey
    init(key: SymmetricKey) { self.key = key }
    func key(keyID: UInt32, version: UInt32, allowReload: Bool) throws -> SymmetricKey {
        _ = allowReload
        guard keyID == 2 else { throw KeystoreError.disallowedKeyID(keyID) }
        guard version == 1 else { throw KeystoreError.missingKeyVersion(version) }
        return key
    }
    func status() -> KeystoreStatus {
        KeystoreStatus(state: "loaded", loadedVersions: [1], failureReason: nil)
    }
    func probeLoad(allowInteraction: Bool) -> Result<[UInt32], KeystoreError> {
        _ = allowInteraction
        return .success([1])
    }
}

private func createStopTestStore(at path: String) throws {
    var db: OpaquePointer?
    guard sqlite3_open(path, &db) == SQLITE_OK, let db else {
        if let db { sqlite3_close(db) }
        throw NSError(domain: "ReduceAXOperationsTests", code: 1)
    }
    defer { sqlite3_close(db) }
    let sql = """
    PRAGMA journal_mode=WAL;
    CREATE TABLE ZCHATINFOSTOREDMODEL (
      ZCHATUUID TEXT,
      ZROBINCONVERSATIONID TEXT,
      ZENCRYPTEDPROTOBYTES BLOB
    );
    CREATE TABLE ZCHATMESSAGESTOREDMODEL (
      Z_PK INTEGER PRIMARY KEY,
      Z_OPT INTEGER,
      ZCHATUUID TEXT,
      ZISUSERTURN INTEGER,
      ZMESSAGEINDEX INTEGER,
      ZBYTESIZE INTEGER,
      ZMESSAGEUUID TEXT,
      ZHASTASKARTIFACTS INTEGER,
      ZENCRYPTEDPROTOBYTES BLOB
    );
    INSERT INTO ZCHATINFOSTOREDMODEL (ZCHATUUID, ZROBINCONVERSATIONID) VALUES ('c_done', '');
    INSERT INTO ZCHATINFOSTOREDMODEL (ZCHATUUID, ZROBINCONVERSATIONID) VALUES ('c_stopped', '');
    INSERT INTO ZCHATINFOSTOREDMODEL (ZCHATUUID, ZROBINCONVERSATIONID) VALUES ('c_streaming', '');
    INSERT INTO ZCHATINFOSTOREDMODEL (ZCHATUUID, ZROBINCONVERSATIONID) VALUES ('c_consent', '');
    INSERT INTO ZCHATINFOSTOREDMODEL (ZCHATUUID, ZROBINCONVERSATIONID) VALUES ('c_waiting', '');
    INSERT INTO ZCHATINFOSTOREDMODEL (ZCHATUUID, ZROBINCONVERSATIONID) VALUES ('c_followup_old', '');
    INSERT INTO ZCHATINFOSTOREDMODEL (ZCHATUUID, ZROBINCONVERSATIONID) VALUES ('c_followup_user_only', '');
    INSERT INTO ZCHATINFOSTOREDMODEL (ZCHATUUID, ZROBINCONVERSATIONID) VALUES ('c_followup_streaming', '');
    INSERT INTO ZCHATINFOSTOREDMODEL (ZCHATUUID, ZROBINCONVERSATIONID) VALUES ('c_followup_terminal', '');
    INSERT INTO ZCHATINFOSTOREDMODEL (ZCHATUUID, ZROBINCONVERSATIONID) VALUES ('c_followup_new', '');
    """
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
        throw NSError(domain: "ReduceAXOperationsTests", code: 2)
    }
}

private func insertStopTestUser(path: String, pk: Int64, chatUUID: String, index: Int, key: SymmetricKey) throws {
    let proto = ChatMessageProto.encodeForTesting(messageUUID: "u\(pk)", sender: 1, text: "test", chatUUID: chatUUID)
    var nonce = Data(repeating: 0, count: 12)
    nonce[0] = UInt8(truncatingIfNeeded: pk)
    nonce[1] = 1
    let blob = try ArgoCrypt.encryptForTesting(plaintext: proto, key: key, nonce: nonce)
    let hex = "X'" + blob.map { String(format: "%02X", $0) }.joined() + "'"
    var db: OpaquePointer?
    guard sqlite3_open(path, &db) == SQLITE_OK, let db else {
        if let db { sqlite3_close(db) }
        throw NSError(domain: "ReduceAXOperationsTests", code: 3)
    }
    defer { sqlite3_close(db) }
    let sql = """
    INSERT INTO ZCHATMESSAGESTOREDMODEL
      (Z_PK, Z_OPT, ZCHATUUID, ZISUSERTURN, ZMESSAGEINDEX, ZBYTESIZE, ZMESSAGEUUID, ZHASTASKARTIFACTS, ZENCRYPTEDPROTOBYTES)
    VALUES (\(pk), 1, '\(chatUUID)', 1, \(index), \(blob.count), 'u\(pk)', 0, \(hex));
    """
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
        throw NSError(domain: "ReduceAXOperationsTests", code: 4)
    }
}

private func insertStopTestAssistant(
    path: String,
    pk: Int64,
    chatUUID: String,
    index: Int,
    key: SymmetricKey,
    completeness: ChatMessageCompletenessState,
    wasStopped: Bool = false,
    messageTree: Data? = nil,
    remyProcessingStates: [Data] = []
) throws {
    let proto = ChatMessageProto.encodeForTesting(
        messageUUID: "m\(pk)",
        text: "reply \(pk)",
        chatUUID: chatUUID,
        completenessState: completeness,
        wasStopped: wasStopped,
        messageTree: messageTree,
        remyProcessingStates: remyProcessingStates
    )
    var nonce = Data(repeating: 0, count: 12)
    nonce[0] = UInt8(truncatingIfNeeded: pk)
    let blob = try ArgoCrypt.encryptForTesting(plaintext: proto, key: key, nonce: nonce)
    let hex = "X'" + blob.map { String(format: "%02X", $0) }.joined() + "'"
    var db: OpaquePointer?
    guard sqlite3_open(path, &db) == SQLITE_OK, let db else {
        if let db { sqlite3_close(db) }
        throw NSError(domain: "ReduceAXOperationsTests", code: 5)
    }
    defer { sqlite3_close(db) }
    let sql = """
    INSERT INTO ZCHATMESSAGESTOREDMODEL
      (Z_PK, Z_OPT, ZCHATUUID, ZISUSERTURN, ZMESSAGEINDEX, ZBYTESIZE, ZMESSAGEUUID, ZHASTASKARTIFACTS, ZENCRYPTEDPROTOBYTES)
    VALUES (\(pk), 1, '\(chatUUID)', 0, \(index), \(blob.count), 'm\(pk)', 0, \(hex));
    """
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
        throw NSError(domain: "ReduceAXOperationsTests", code: 6)
    }
}

private func insertModelTestAssistant(
    path: String,
    pk: Int64,
    chatUUID: String,
    index: Int,
    key: SymmetricKey,
    modelAttribution: String? = nil,
    modelDisplay: String? = nil
) throws {
    let proto = ChatMessageProto.encodeForTesting(
        messageUUID: "mm\(pk)",
        text: "reply \(pk)",
        chatUUID: chatUUID,
        completenessState: .complete,
        modelAttributionName: modelAttribution,
        modelDisplayName: modelDisplay
    )
    var nonce = Data(repeating: 0, count: 12)
    nonce[0] = UInt8(truncatingIfNeeded: pk &+ 100)
    let blob = try ArgoCrypt.encryptForTesting(plaintext: proto, key: key, nonce: nonce)
    let hex = "X'" + blob.map { String(format: "%02X", $0) }.joined() + "'"
    var db: OpaquePointer?
    guard sqlite3_open(path, &db) == SQLITE_OK, let db else {
        if let db { sqlite3_close(db) }
        throw NSError(domain: "ReduceAXOperationsTests", code: 7)
    }
    defer { sqlite3_close(db) }
    let sql = """
    INSERT INTO ZCHATMESSAGESTOREDMODEL
      (Z_PK, Z_OPT, ZCHATUUID, ZISUSERTURN, ZMESSAGEINDEX, ZBYTESIZE, ZMESSAGEUUID, ZHASTASKARTIFACTS, ZENCRYPTEDPROTOBYTES)
    VALUES (\(pk), 1, '\(chatUUID)', 0, \(index), \(blob.count), 'mm\(pk)', 0, \(hex));
    """
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
        throw NSError(domain: "ReduceAXOperationsTests", code: 8)
    }
}

private func insertCorruptTestAssistant(
    path: String,
    pk: Int64,
    chatUUID: String,
    index: Int
) throws {
    var db: OpaquePointer?
    guard sqlite3_open(path, &db) == SQLITE_OK, let db else {
        if let db { sqlite3_close(db) }
        throw NSError(domain: "ReduceAXOperationsTests", code: 9)
    }
    defer { sqlite3_close(db) }
    let sql = """
    INSERT INTO ZCHATMESSAGESTOREDMODEL
      (Z_PK, Z_OPT, ZCHATUUID, ZISUSERTURN, ZMESSAGEINDEX, ZBYTESIZE, ZMESSAGEUUID, ZHASTASKARTIFACTS, ZENCRYPTEDPROTOBYTES)
    VALUES (\(pk), 1, '\(chatUUID)', 0, \(index), 4, 'corrupt\(pk)', 0, X'DEADBEEF');
    """
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
        throw NSError(domain: "ReduceAXOperationsTests", code: 10)
    }
}

private func insertNullBlobTestAssistant(
    path: String,
    pk: Int64,
    chatUUID: String,
    index: Int
) throws {
    var db: OpaquePointer?
    guard sqlite3_open(path, &db) == SQLITE_OK, let db else {
        if let db { sqlite3_close(db) }
        throw NSError(domain: "ReduceAXOperationsTests", code: 11)
    }
    defer { sqlite3_close(db) }
    let sql = """
    INSERT INTO ZCHATMESSAGESTOREDMODEL
      (Z_PK, Z_OPT, ZCHATUUID, ZISUSERTURN, ZMESSAGEINDEX, ZBYTESIZE, ZMESSAGEUUID, ZHASTASKARTIFACTS, ZENCRYPTEDPROTOBYTES)
    VALUES (\(pk), 1, '\(chatUUID)', 0, \(index), 0, 'null\(pk)', 0, NULL);
    """
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
        throw NSError(domain: "ReduceAXOperationsTests", code: 12)
    }
}
