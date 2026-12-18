import Foundation
import SQLite3

final class MVPTests {
    func runAll() throws {
        try testFolderBookmarkPicksDeepestParent()
        testFolderTestArrayRequiresCustomPlist()
        try testT3ScratchDirectoryDetection()
        try testScratchSessionCompletesFirstPromptWithoutFolderAuth()
        try testTurnTimeoutIsOptionalAndConfigurable()
        try testPersistentObservationErrorEndsTurnAfterGrace()
        try testTransientObservationErrorDoesNotEndTurn()
        try testStoreQueries()
        testMessageFencesPreferClosedDescription()
        testDiffPrefixGlitchAndFinish()
        testPlaceholderWaitsForAnswer()
        testThoughtReplacementKeepsSteps()
        testFoldHeaderAndEndGate()
        try testSessionStoreRoundTrip()
        testStateDirPrefersNewPrefix()
        testNewEnvPrefixWins()
        testTurnTimeoutAndErrorGraceConfiguration()
        testModelCatalogOrderAndOverride()
        testAcpNegotiationAndPromptText()
        testPermissionDecision()
        testToolCardLabels()
        testFolderCardsAndPermissionGate()
        testRunningStepsStayOutOfAnswer()
        testCatalogCardsWaitingAndNoise()
        testSignedOutScreenDetection()
        testDoctorReportsSignedOutState()
        testStaticAnswerAndCodeWidget()
        testAppearanceSeparatesThoughtsFromMarkdown()
        testCollapsedFoldLeavesFollowingBody()
        testContentColumnAnchorsIndent()
        testInfoChromeNeverBecomesThoughtOrAnswer()
        testSolidBodyInsideExpandedFoldStaysAnswer()
        try testTurnLogRollsAndReplaces()
        try testTurnLogSerializesConcurrentWrites()
        testFollowUpKeepsThePreviousAnswerOut()
        testObjectReplacementIsStripped()
        testTitlePrefixDetectsClientAndEnv()
        testTitlePrefixSticksAcrossTurns()
        testTitleCleaningAndIdempotentPrefix()
        testMockRenameRecordsTheTitle()
        testTitleSyncDetectsChanges()
        testTitleSyncSkipsARepeatedPrefix()
        testTitleSyncRetriesABusyRead()
        try testT3ThreadTitleStoreReadsFixture()
        try testT3ThreadTitleStoreReportsABusyDatabase()
        testTailIndicesAndNodeApprovalExtraction()
        testUniqueAuthorizedMountValidation()
        testCopyResponseFastFinishAndByteLag()
        testFollowUpGateNewRowIdentity()
        try testStoreMaxRowIDAndAfterRowID()
        try testEventMonitorAndWALWatcherWakeup()
        try testWALWatcherReentrantDeinitDoesNotDeadlock()
        testUserPromptRowsAreExcludedFromLatestAssistant()
        try testPrepareSessionOnNewAndResumeReturnsLiveModels()
    }

    func testFolderBookmarkPicksDeepestParent() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-auth-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let projects = root.appendingPathComponent("Projects")
        let ai = projects.appendingPathComponent("AI")
        try FileManager.default.createDirectory(at: ai, withIntermediateDirectories: true)
        let plist = root.appendingPathComponent("Gemini.plist")
        let bookmark = try projects.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        let dict: NSDictionary = ["user9_connected_folders_bookmarks": ["projects": bookmark]]
        XCTAssertTrue(dict.write(toFile: plist.path, atomically: true))
        let folders = FolderAuthResolver.connectedFolders(
            environment: ["GEMDEX_PLIST": plist.path, "GEMDEX_USER_ALIAS": "user9"],
            alias: "user9",
            plist: plist.path
        )
        XCTAssertEqual(folders, [FolderAuthResolver.canonical(projects.path)])
        let mount = FolderAuthResolver.bestMount(cwd: ai.path, folders: folders)
        XCTAssertEqual(mount, FolderAuthResolver.canonical(projects.path))
        XCTAssertNil(FolderAuthResolver.bestMount(cwd: "/Users", folders: folders))
    }

    func testFolderTestArrayRequiresCustomPlist() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-auth-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Work")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let plist = root.appendingPathComponent("Gemini.plist")
        let dict: NSDictionary = ["test_connected_folders": [folder.path]]
        XCTAssertTrue(dict.write(toFile: plist.path, atomically: true))
        let ignored = FolderAuthResolver.connectedFolders(environment: [:], alias: "user9", plist: plist.path)
        XCTAssertEqual(ignored, [])
        let used = FolderAuthResolver.connectedFolders(
            environment: ["GEMDEX_PLIST": plist.path],
            alias: "user9",
            plist: plist.path
        )
        XCTAssertEqual(used, [FolderAuthResolver.canonical(folder.path)])
    }

    func testT3ScratchDirectoryDetection() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-scratch-\(UUID().uuidString)")
        let scratch = home.appendingPathComponent(".t3/scratch")
        let dated = scratch.appendingPathComponent("2026-12-18-abc")
        let custom = home.appendingPathComponent("custom-t3")
        let customDated = custom.appendingPathComponent("scratch/2026-12-18-abc")
        try FileManager.default.createDirectory(at: dated, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: customDated, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        XCTAssertTrue(FolderAuthResolver.isT3ScratchDirectory(dated.path, home: home.path, environment: [:]))
        XCTAssertTrue(FolderAuthResolver.isT3ScratchDirectory(scratch.path, home: home.path, environment: [:]))
        XCTAssertTrue(FolderAuthResolver.isT3ScratchDirectory(scratch.path + "/", home: home.path, environment: [:]))
        XCTAssertTrue(FolderAuthResolver.isT3ScratchDirectory(
            scratch.appendingPathComponent("2026-12-18-abc/sub").path,
            home: home.path,
            environment: [:]
        ))
        XCTAssertTrue(FolderAuthResolver.isT3ScratchDirectory(
            dated.path,
            home: home.path,
            environment: ["T3CODE_HOME": "   "]
        ))

        XCTAssertFalse(FolderAuthResolver.isT3ScratchDirectory(home.appendingPathComponent(".t3").path, home: home.path, environment: [:]))
        XCTAssertFalse(FolderAuthResolver.isT3ScratchDirectory(
            home.appendingPathComponent(".t3/real-workspace").path,
            home: home.path,
            environment: [:]
        ))
        XCTAssertFalse(FolderAuthResolver.isT3ScratchDirectory(
            home.appendingPathComponent(".t3/scratch2").path,
            home: home.path,
            environment: [:]
        ))
        XCTAssertFalse(FolderAuthResolver.isT3ScratchDirectory(home.path, home: home.path, environment: [:]))
        XCTAssertFalse(FolderAuthResolver.isT3ScratchDirectory("", home: home.path, environment: [:]))
        XCTAssertFalse(FolderAuthResolver.isT3ScratchDirectory("   ", home: home.path, environment: [:]))

        XCTAssertTrue(FolderAuthResolver.isT3ScratchDirectory(
            customDated.path,
            home: home.path,
            environment: ["T3CODE_HOME": custom.path]
        ))
        XCTAssertTrue(FolderAuthResolver.isT3ScratchDirectory(
            custom.path + "/scratch",
            home: home.path,
            environment: ["T3CODE_HOME": custom.path]
        ))
        XCTAssertFalse(FolderAuthResolver.isT3ScratchDirectory(
            dated.path,
            home: home.path,
            environment: ["T3CODE_HOME": custom.path]
        ))
        XCTAssertFalse(FolderAuthResolver.isT3ScratchDirectory(
            custom.path + "/scratch-other",
            home: home.path,
            environment: ["T3CODE_HOME": custom.path]
        ))
        XCTAssertFalse(FolderAuthResolver.isT3ScratchDirectory(
            custom.path,
            home: home.path,
            environment: ["T3CODE_HOME": custom.path]
        ))
    }

    func testScratchSessionCompletesFirstPromptWithoutFolderAuth() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-scratch-flow-\(UUID().uuidString)")
        let t3Home = root.appendingPathComponent("t3home")
        let scratchCwd = t3Home.appendingPathComponent("scratch/2026-12-18-abc")
        let workspaceCwd = t3Home.appendingPathComponent("real-workspace")
        let authorized = root.appendingPathComponent("authorized")
        for dir in [scratchCwd, workspaceCwd, authorized] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let plist = root.appendingPathComponent("Gemini.plist")
        let dict: NSDictionary = ["test_connected_folders": [authorized.path]]
        XCTAssertTrue(dict.write(toFile: plist.path, atomically: true))

        withEnvironment([
            "T3CODE_HOME": t3Home.path,
            "GEMINI_TASK_ACP_PLIST": plist.path,
            "GEMINI_TASK_ACP_USER_ALIAS": "user9",
            "GEMINI_TASK_ACP_TITLE_PREFIX": "",
            "GEMINI_TASK_ACP_PREWARM": "1",
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
        ]) {
            let driver = MockAgentDriver()
            let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
            let transport = RecordingTransport()
            let server = AcpSessionServer(driver: driver, sessions: store, mock: false, transport: transport)
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])

            server.handle([
                "jsonrpc": "2.0",
                "id": 2,
                "method": "session/new",
                "params": ["cwd": scratchCwd.path, "mcpServers": []],
            ])
            let created = transport.response(id: 2)
            let sessionId = (created?["result"] as? [String: Any])?["sessionId"] as? String ?? ""
            XCTAssertFalse(sessionId.isEmpty)
            XCTAssertNil(store.get(sessionId)?.mountDir)

            let prewarmDeadline = Date().addingTimeInterval(2)
            while Date() < prewarmDeadline && driver.recordedPrewarms().isEmpty {
                Thread.sleep(forTimeInterval: 0.02)
            }
            let prewarms = driver.recordedPrewarms()
            XCTAssertEqual(prewarms.count, 1)
            XCTAssertEqual(prewarms.first?.mountDir, "")

            server.handle([
                "jsonrpc": "2.0",
                "id": 3,
                "method": "session/prompt",
                "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "hello"]]],
            ])
            let finished = transport.waitForResponse(id: 3, timeout: 10)
            let stopReason = (finished?["result"] as? [String: Any])?["stopReason"] as? String
            XCTAssertEqual(stopReason, "end_turn")
            let submissions = driver.recordedSubmissions()
            XCTAssertEqual(submissions.count, 1)
            XCTAssertEqual(submissions.first?.mountDir, "")
            XCTAssertEqual(submissions.first?.prompt, "hello")
            XCTAssertFalse(submissions.first?.prompt.contains("[Working Directory:") ?? true)
            XCTAssertNil(store.get(sessionId)?.mountDir)

            server.handle([
                "jsonrpc": "2.0",
                "id": 4,
                "method": "session/new",
                "params": ["cwd": workspaceCwd.path, "mcpServers": []],
            ])
            let workspace = transport.response(id: 4)
            let workspaceId = (workspace?["result"] as? [String: Any])?["sessionId"] as? String ?? ""
            XCTAssertFalse(workspaceId.isEmpty)
            XCTAssertNil(store.get(workspaceId)?.mountDir)
            server.handle([
                "jsonrpc": "2.0",
                "id": 5,
                "method": "session/prompt",
                "params": ["sessionId": workspaceId, "prompt": [["type": "text", "text": "hello"]]],
            ])
            let denied = transport.response(id: 5)
            let deniedMessage = (denied?["error"] as? [String: Any])?["message"] as? String ?? ""
            XCTAssertTrue(deniedMessage.contains("关联的文件夹"), deniedMessage)
        }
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

    private func withEnvironment(_ values: [String: String], _ body: () throws -> Void) rethrows {
        var saved: [String: String] = [:]
        for key in values.keys {
            if let existing = getenv(key) {
                saved[key] = String(cString: existing)
            }
        }
        for (key, value) in values {
            setenv(key, value, 1)
        }
        defer {
            for key in values.keys {
                if let previous = saved[key] {
                    setenv(key, previous, 1)
                } else {
                    unsetenv(key)
                }
            }
        }
        try body()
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

    func testMessageFencesPreferClosedDescription() {
        let closed = MessageExtractor.fence(
            description: "```swift\nlet value = 1\n```",
            language: "swift",
            body: "let value = 1"
        )
        XCTAssertEqual(closed, "```swift\nlet value = 1\n```")
        let rebuilt = MessageExtractor.fence(description: "```swift", language: "swift", body: "let value = 1")
        XCTAssertEqual(rebuilt, "```swift\nlet value = 1\n```")
        let rendered = MessageExtractor.render([
            .text("标题"),
            .code(description: "", language: "py", body: "print(1)"),
        ])
        XCTAssertEqual(rendered, "标题\n\n```py\nprint(1)\n```")
        XCTAssertTrue(MessageExtractor.fenceClosed("```\ncode\n```"))
        XCTAssertFalse(MessageExtractor.fenceClosed("```swift"))
    }

    func testDiffPrefixGlitchAndFinish() {
        var engine = StreamingDiffEngine()
        let first = engine.push(StreamSample(text: "hel", stopVisible: true, byteSize: 3, now: 0))
        XCTAssertEqual(first.delta, "hel")
        XCTAssertFalse(first.finished)
        let grown = engine.push(StreamSample(text: "hello", stopVisible: true, byteSize: 5, now: 0.2))
        XCTAssertEqual(grown.delta, "lo")
        let blank = engine.push(StreamSample(text: "", stopVisible: true, byteSize: 5, now: 0.3))
        XCTAssertEqual(blank.delta, "")
        XCTAssertTrue(blank.ignoredGlitch)
        XCTAssertEqual(blank.authoritative, "hello")
        let truncated = engine.push(StreamSample(text: "hell", stopVisible: false, byteSize: 5, now: 0.4))
        XCTAssertTrue(truncated.ignoredGlitch)
        XCTAssertEqual(truncated.authoritative, "hello")
        let seeded = engine.push(StreamSample(text: "hello world!!", stopVisible: false, byteSize: 8, now: 0.5))
        XCTAssertEqual(seeded.delta, " world!!")
        let mild = engine.push(StreamSample(text: "hello worldXY", stopVisible: false, byteSize: 8, now: 1.0))
        XCTAssertEqual(mild.delta, "")
        XCTAssertEqual(mild.authoritative, "hello worldXY")
        XCTAssertFalse(mild.finished)
        let calming = engine.push(StreamSample(text: "hello worldXY", stopVisible: false, byteSize: 8, now: 1.6))
        XCTAssertFalse(calming.finished)
        let settled = engine.push(StreamSample(text: "hello worldXY", stopVisible: false, byteSize: 8, now: 2.2))
        XCTAssertTrue(settled.finished)
        var held = StreamingDiffEngine()
        _ = held.push(StreamSample(text: "pong", stopVisible: true, byteSize: 4, now: 0))
        let still = held.push(StreamSample(text: "pong", stopVisible: true, byteSize: 4, now: 2))
        XCTAssertFalse(still.finished)
    }

    func testPlaceholderWaitsForAnswer() {
        var engine = StreamingDiffEngine()
        let thinking = engine.push(StreamSample(text: "Thinking it through", stopVisible: true, byteSize: 10, now: 0))
        XCTAssertEqual(thinking.delta, "")
        XCTAssertFalse(thinking.finished)
        let answer = engine.push(StreamSample(
            text: "responded with ping-pong signal.\n\npong",
            stopVisible: false,
            byteSize: 20,
            now: 1
        ))
        XCTAssertEqual(answer.delta, "responded with ping-pong signal.\n\npong")
        XCTAssertFalse(answer.finished)
        let arming = engine.push(StreamSample(
            text: "responded with ping-pong signal.\n\npong",
            stopVisible: false,
            byteSize: 20,
            now: 1.2
        ))
        XCTAssertEqual(arming.delta, "")
        XCTAssertFalse(arming.finished)
        let settled = engine.push(StreamSample(
            text: "responded with ping-pong signal.\n\npong",
            stopVisible: false,
            byteSize: 20,
            now: 1.8
        ))
        XCTAssertTrue(settled.finished)
        XCTAssertTrue(StreamingDiffEngine.isPlaceholder("Thinking it through…"))
        XCTAssertFalse(StreamingDiffEngine.isPlaceholder("pong"))
    }

    func testThoughtReplacementKeepsSteps() {
        var stream = ThoughtStream()
        XCTAssertEqual(stream.push("Thinking it through"), "Thinking it through")
        XCTAssertEqual(stream.push("Thinking it through"), "")
        XCTAssertEqual(stream.push("Listing your T3 files..."), "\n\nListing your T3 files...")
        XCTAssertEqual(stream.push("Listing your T3 files... done"), " done")
        XCTAssertEqual(stream.push("列出 .t3 目录下的配置文件"), "\n\n列出 .t3 目录下的配置文件")
        XCTAssertTrue(stream.history.contains("Thinking it through"))
        XCTAssertTrue(stream.history.contains("列出 .t3 目录下的配置文件"))

        var glued = ThoughtStream()
        XCTAssertEqual(
            glued.push("Checking project folders in the AI directory\nThinking it through\n尝试列出 AI 项目目录的内容"),
            "Checking project folders in the AI directory\n\n尝试列出 AI 项目目录的内容"
        )

        // A fold header swap re-sends earlier steps; they must not stack again.
        var stable = ThoughtStream()
        XCTAssertEqual(
            stable.push("Inspecting your codebase\n列出项目文件\n查看 AcpServer.swift"),
            "Inspecting your codebase\n\n列出项目文件\n\n查看 AcpServer.swift"
        )
        XCTAssertEqual(
            stable.push("Thinking it through\n列出项目文件\n查看 AcpServer.swift\n搜索超时设置"),
            "\n\n搜索超时设置"
        )
        XCTAssertEqual(
            stable.push("Scanning your codebase\n列出项目文件\n查看 AcpServer.swift\n搜索超时设置"),
            "\n\nScanning your codebase"
        )
        XCTAssertEqual(stable.push("正在深入思考"), "")
        XCTAssertEqual(stable.history.components(separatedBy: "列出项目文件").count - 1, 1)
        XCTAssertEqual(stable.history.components(separatedBy: "查看 AcpServer.swift").count - 1, 1)

        // A step that grows in place is a suffix only when the old line is gone.
        var split = ThoughtStream()
        XCTAssertEqual(split.push("Read"), "Read")
        XCTAssertEqual(split.push("Read\nReading logs"), "\n\nReading logs")
        XCTAssertEqual(split.history, "Read\n\nReading logs")

        // The same step text appearing again later is a new step, not a replay.
        var repeated = ThoughtStream()
        XCTAssertEqual(repeated.push("查看文件"), "查看文件")
        XCTAssertEqual(repeated.push("查看文件\n修改代码"), "\n\n修改代码")
        XCTAssertEqual(repeated.push("查看文件\n修改代码\n查看文件"), "\n\n查看文件")
        XCTAssertEqual(repeated.push("查看文件\n修改代码\n查看文件"), "")

        // A single-step snapshot may repeat an earlier line after another step.
        var single = ThoughtStream()
        XCTAssertEqual(single.push("查看文件"), "查看文件")
        XCTAssertEqual(single.push("修改代码"), "\n\n修改代码")
        XCTAssertEqual(single.push("查看文件"), "\n\n查看文件")

        // Extract must keep a later repeat of the same step for ThoughtStream.
        let steps = ["查看文件", "修改代码", "查看文件"]
        let row = MessageExtractor.extract(MessageNode(role: "AXGroup", children: steps.map {
            MessageNode(role: "AXStaticText", description: "", value: $0, foregroundAlpha: 0.55)
        }), stopVisible: true)
        XCTAssertEqual(row.thoughtText, steps.joined(separator: "\n"))

        // Distinct steps emit separate messageIds so ACP clients do not collapse them into one block.
        var chunked = ThoughtStream(idPrefix: "thought-t1")
        XCTAssertEqual(
            chunked.pushChunks("Browsing online to check current Mac mini M6 prices in China"),
            [ThoughtChunk(messageId: "thought-t1-1", text: "Browsing online to check current Mac mini M6 prices in China")]
        )
        XCTAssertEqual(
            chunked.pushChunks(
                "Browsing online to check current Mac mini M6 prices in China\nGoogle Search"
            ),
            [ThoughtChunk(messageId: "thought-t1-2", text: "Google Search")]
        )
        XCTAssertEqual(
            chunked.pushChunks(
                "Browsing online to find current Mac mini M6 pricing in China\nGoogle Search"
            ),
            [ThoughtChunk(messageId: "thought-t1-3", text: "Browsing online to find current Mac mini M6 pricing in China")]
        )
        // Multiple new lines in one snapshot split into separate chunks with clean text.
        XCTAssertEqual(
            chunked.pushChunks(
                "Searching online for December pricing details\nBrowsing JD online"
            ),
            [
                ThoughtChunk(messageId: "thought-t1-4", text: "Searching online for December pricing details"),
                ThoughtChunk(messageId: "thought-t1-5", text: "Browsing JD online"),
            ]
        )
        // In-place suffix growth reuses the previous step's messageId.
        XCTAssertEqual(
            chunked.pushChunks("Browsing JD online to check December prices"),
            [ThoughtChunk(messageId: "thought-t1-5", text: " to check December prices")]
        )
        // Simultaneous fold-header swap and tail-line suffix growth in one frame
        // must still reuse the tail line's messageId instead of duplicating it.
        XCTAssertEqual(
            chunked.pushChunks("Checking official Apple stores\nBrowsing JD online to check December prices in China"),
            [
                ThoughtChunk(messageId: "thought-t1-6", text: "Checking official Apple stores"),
                ThoughtChunk(messageId: "thought-t1-5", text: " in China"),
            ]
        )
        // Repeated step later gets a fresh messageId.
        XCTAssertEqual(
            chunked.pushChunks("Google Search"),
            [ThoughtChunk(messageId: "thought-t1-7", text: "Google Search")]
        )
    }

    func testFoldHeaderAndEndGate() {
        let split = MessageExtractor.splitFoldHeader("Sent the requested pong character.\n\npong")
        XCTAssertEqual(split.header, "Sent the requested pong character.")
        XCTAssertEqual(split.body, "pong")
        XCTAssertTrue(MessageExtractor.isProgressLine("Listing directories for your configuration files"))
        XCTAssertTrue(MessageExtractor.isProgressLine("列出 .t3 目录下的配置文件"))
        XCTAssertTrue(MessageExtractor.isProgressLine("Locating your ai folder to list your local engineering projects"))
        XCTAssertTrue(MessageExtractor.isProgressLine("查找电脑上名为 ai 的文件夹"))
        XCTAssertTrue(MessageExtractor.isProgressLine("Checking project folders in the AI directory"))
        XCTAssertFalse(MessageExtractor.isProgressLine("当前 ~/.t3 目录下的配置主要分布在核心设置"))
        var gate = TurnEndGate(emptyWait: 4)
        XCTAssertTrue(gate.holdingForAnswer(stopVisible: false, answerEmpty: true, now: 10))
        XCTAssertTrue(gate.holdingForAnswer(stopVisible: false, answerEmpty: true, now: 13))
        XCTAssertFalse(gate.holdingForAnswer(stopVisible: false, answerEmpty: true, now: 14.1))
        XCTAssertFalse(gate.holdingForAnswer(stopVisible: false, answerEmpty: false, now: 20))
    }

    func testSessionStoreRoundTrip() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-state-\(UUID().uuidString)")
        let store = SessionStore(directory: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let record = SessionRecord(
            sessionId: "sess_1",
            chatUUID: "c_1",
            cwd: "/tmp/proj",
            mountDir: "/tmp",
            model: "flash",
            title: "probe",
            createdAt: 10,
            updatedAt: 11,
            turnCount: 2
        )
        store.upsert(record)
        let reloaded = SessionStore(directory: directory)
        XCTAssertEqual(reloaded.get("sess_1"), record)
        XCTAssertEqual(reloaded.all().count, 1)
        var renamed = record
        renamed.renamed = true
        renamed.title = "[T3] kept"
        store.upsert(renamed)
        renamed.turnCount = 3
        renamed.title = "wiped"
        store.upsert(renamed)
        let kept = store.get("sess_1")
        XCTAssertEqual(kept?.title, "[T3] kept" as String?)
        XCTAssertEqual(kept?.turnCount, 3 as Int?)
        XCTAssertEqual(kept?.renamed, true as Bool?)
        let legacy = directory.appendingPathComponent("sessions.json")
        let old = """
        [{"sessionId":"sess_old","chatUUID":"c_old","cwd":"/tmp","model":"flash","title":"old","createdAt":1,"updatedAt":2,"turnCount":1}]
        """
        try old.write(to: legacy, atomically: true, encoding: .utf8)
        let legacyStore = SessionStore(directory: directory)
        XCTAssertEqual(legacyStore.get("sess_old")?.renamed, false as Bool?)
        XCTAssertEqual(legacyStore.get("sess_old")?.title, "old" as String?)
        XCTAssertEqual(legacyStore.get("sess_old")?.lastSyncedTitle, "" as String?)
        XCTAssertEqual(legacyStore.get("sess_old")?.t3ThreadID, "" as String?)
        XCTAssertEqual(legacyStore.get("sess_old")?.titleSeed, "" as String?)
        XCTAssertEqual(legacyStore.get("sess_old")?.titlePrefix, "" as String?)
        XCTAssertNil(legacyStore.get("sess_old")?.mountDir)
        store.mutate("sess_1") { record in
            record.title = "[T3] 查询当前模型身份"
            record.lastSyncedTitle = "[T3] 查询当前模型身份"
            record.renamed = true
        }
        var second = store.get("sess_1")!
        second.turnCount = 2
        second.title = "wiped"
        second.lastSyncedTitle = ""
        store.upsert(second)
        XCTAssertEqual(store.get("sess_1")?.lastSyncedTitle, "[T3] 查询当前模型身份" as String?)
        XCTAssertEqual(store.get("sess_1")?.title, "[T3] 查询当前模型身份" as String?)
        store.mutate("sess_1") { record in
            record.title = "[T3] 用户改名"
            record.lastSyncedTitle = "[T3] 用户改名"
        }
        var third = store.get("sess_1")!
        third.turnCount = 3
        third.title = "wiped again"
        third.lastSyncedTitle = "[T3] 查询当前模型身份"
        store.upsert(third)
        XCTAssertEqual(store.get("sess_1")?.turnCount, 3 as Int?)
        XCTAssertEqual(store.get("sess_1")?.lastSyncedTitle, "[T3] 用户改名" as String?)
        XCTAssertEqual(store.get("sess_1")?.title, "[T3] 用户改名" as String?)
        store.mutate("sess_1") { record in
            record.titlePrefix = "[T3] "
        }
        let keptPrefix = SessionStore(directory: directory)
        XCTAssertEqual(keptPrefix.get("sess_1")?.titlePrefix, "[T3] " as String?)
        var cleared = keptPrefix.get("sess_1")!
        cleared.turnCount = 4
        cleared.titlePrefix = ""
        keptPrefix.upsert(cleared)
        XCTAssertEqual(keptPrefix.get("sess_1")?.turnCount, 4 as Int?)
        XCTAssertEqual(keptPrefix.get("sess_1")?.titlePrefix, "[T3] " as String?)
    }

    func testStateDirPrefersNewPrefix() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemini-task-acp-state-\(UUID().uuidString)")
        let preferred = root.appendingPathComponent("new")
        let legacy = root.appendingPathComponent("old")
        let preferredStore = SessionStore(environment: [
            "GEMINI_TASK_ACP_STATE_DIR": preferred.path,
            "GEMDEX_STATE_DIR": legacy.path,
        ])
        XCTAssertEqual(preferredStore.directory.standardizedFileURL.path, preferred.standardizedFileURL.path)
        let legacyStore = SessionStore(environment: ["GEMDEX_STATE_DIR": legacy.path])
        XCTAssertEqual(legacyStore.directory.standardizedFileURL.path, legacy.standardizedFileURL.path)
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
        XCTAssertEqual(
            ModelCatalog.names(current: "Neon", discovered: ["Neon", "Helium"], environment: [:]),
            ["Neon", "Helium"]
        )
        XCTAssertEqual(
            ModelCatalog.names(current: "Helium", discovered: ["Neon", "Helium"], environment: [:]),
            ["Helium", "Neon"]
        )
        XCTAssertEqual(
            ModelCatalog.names(current: "Neon", discovered: ["Neon", "Helium"], environment: ["GEMINI_TASK_ACP_MODELS": "Flash"]),
            ["Neon", "Flash"]
        )
        let state = ModelCatalog.state(selected: "Hydrogen", environment: [:])
        let option = state.configOptions[0]
        XCTAssertEqual(option["id"] as? String, "model")
        XCTAssertEqual(option["category"] as? String, "model")
        XCTAssertEqual(option["type"] as? String, "select")
        XCTAssertEqual(option["currentValue"] as? String, "Hydrogen")
        XCTAssertEqual(state.models["currentModelId"] as? String, "Hydrogen")
    }

    func testPrepareSessionOnNewAndResumeReturnsLiveModels() throws {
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
            "GEMINI_TASK_ACP_PREWARM": "1",
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
        ]) {
            let driver = MockAgentDriver()
            driver.setMockModels(available: ["Neon", "Helium"], current: "Neon")
            let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
            let transport = RecordingTransport()
            let server = AcpSessionServer(driver: driver, sessions: store, mock: false, transport: transport)
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])

            // 1. session/new prepares New Chat + Task mode and returns live probed models immediately.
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
            XCTAssertEqual(driver.recordedSessionPreparations().count, 1)
            XCTAssertEqual(driver.recordedSessionPreparations()[0].existingChatUUID, "")
            XCTAssertEqual(driver.recordedSessionPreparations()[0].mountDir, "")

            // 2. Unauthorized non-scratch session/new still prepares empty New Chat + Task mode to probe models.
            server.handle([
                "jsonrpc": "2.0",
                "id": 3,
                "method": "session/new",
                "params": ["cwd": workspaceCwd.path, "mcpServers": []],
            ])
            XCTAssertEqual(driver.recordedSessionPreparations().count, 2)
            XCTAssertEqual(driver.recordedSessionPreparations()[1].existingChatUUID, "")
            XCTAssertEqual(driver.recordedSessionPreparations()[1].mountDir, "")

            // 3. session/resume on an existing chat focuses that chatUUID and returns live probed models.
            let existing = SessionRecord(
                sessionId: "sess_existing",
                chatUUID: "chat-abc-123",
                cwd: FolderAuthResolver.canonical(scratchCwd.path),
                mountDir: nil,
                model: "Neon",
                title: "Existing",
                createdAt: 1,
                updatedAt: 1,
                turnCount: 2
            )
            store.upsert(existing)
            driver.setMockModels(available: ["Helium", "Neon"], current: "Helium")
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
            XCTAssertEqual(driver.recordedSessionPreparations().count, 3)
            XCTAssertEqual(driver.recordedSessionPreparations()[2].existingChatUUID, "chat-abc-123")
            XCTAssertEqual(driver.recordedSessionPreparations()[2].mountDir, "")
            XCTAssertEqual(driver.recordedSessionPreparations()[2].model, "Neon")
            // Confirm prewarmed new-task list does not record existing-chat resumes.
            XCTAssertEqual(driver.recordedPrewarms().count, 2)

            // 4. session/set_config_option keeps the live probed model list instead of reverting to builtInTiers.
            server.handle([
                "jsonrpc": "2.0",
                "id": 5,
                "method": "session/set_config_option",
                "params": ["sessionId": "sess_existing", "configId": "model", "value": "Helium"],
            ])
            let switched = transport.response(id: 5)
            let switchedModels = ((switched?["result"] as? [String: Any])?["models"] as? [String: Any])?["availableModels"] as? [[String: Any]] ?? []
            XCTAssertEqual(switchedModels.compactMap { $0["modelId"] as? String }, ["Helium", "Neon"])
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
        XCTAssertEqual(prompt?["image"] as? Bool, false)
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

    func testToolCardLabels() {
        XCTAssertEqual(ToolConfirmation.commandName("要运行 \"echo hi\" 吗？"), "echo hi")
        XCTAssertEqual(ToolConfirmation.commandName("Do you want to run \"ls\"?"), "ls")
        XCTAssertNil(ToolConfirmation.commandName("允许"))
        XCTAssertTrue(ToolConfirmation.isAllow(id: "tab_stop_允许", title: "", description: ""))
        XCTAssertTrue(ToolConfirmation.isDeny(id: "", title: "拒绝", description: ""))
        XCTAssertTrue(ToolConfirmation.isDeny(id: "", title: "", description: "Cancel"))
        XCTAssertTrue(ToolConfirmation.isDeny(id: "tab_stop_Skip", title: "", description: "Skip"))
        XCTAssertTrue(ToolConfirmation.isDeny(id: "", title: "跳过", description: ""))
        XCTAssertTrue(ToolConfirmation.isAllow(id: "tab_stop_Allow", title: "", description: "Allow"))
        XCTAssertFalse(ToolConfirmation.isAllow(id: "send_button", title: "发送", description: ""))
        XCTAssertFalse(ToolConfirmation.isAllow(id: "", title: "Allow access to AI?", description: ""))
    }

    func testFolderCardsAndPermissionGate() {
        let english = ToolConfirmation.parseApproval("""
        Connect Folders
        Allow access to the following folder(s):
        • /Users/carlzuo/Projects/AI
        """)
        XCTAssertEqual(english?.kind, "folder")
        XCTAssertEqual(english?.target, "/Users/carlzuo/Projects/AI")
        XCTAssertEqual(english?.title, "Allow access to /Users/carlzuo/Projects/AI")
        let chinese = ToolConfirmation.parseApproval("""
        连接文件夹
        允许访问以下文件夹：
        • /Users/carlzuo/Projects/AI
        """)
        XCTAssertEqual(chinese?.kind, "folder")
        XCTAssertEqual(chinese?.target, "/Users/carlzuo/Projects/AI")
        XCTAssertEqual(chinese?.title, "允许访问 /Users/carlzuo/Projects/AI")
        let live = ToolConfirmation.parseApproval("""
        Allow access to AI?
        Allow Gemini to see and control AI to complete your task? Learn more
        """)
        XCTAssertEqual(live?.kind, "folder")
        XCTAssertEqual(live?.target, "AI")
        XCTAssertEqual(live?.identity, "folder:AI")
        let command = ToolConfirmation.parseApproval("Do you want to run \"ls\"?")
        XCTAssertEqual(command?.kind, "execute")
        XCTAssertEqual(command?.target, "ls")

        var gate = PermissionGate()
        let card = english!
        XCTAssertTrue(gate.claim(card))
        XCTAssertFalse(gate.claim(card))
        XCTAssertTrue(gate.claim(live!))
        XCTAssertTrue(gate.blocksFinish(
            cardVisible: true,
            stopVisible: false,
            answer: "Locating your ai folder to list your local engineering projects",
            byteSize: 20,
            now: 10
        ))
        gate.resolved(now: 10, byteSize: 20, answer: "")
        gate.cardHidden()
        XCTAssertTrue(gate.blocksFinish(cardVisible: false, stopVisible: false, answer: "", byteSize: 20, now: 12))
        XCTAssertFalse(gate.blocksFinish(cardVisible: false, stopVisible: true, answer: "", byteSize: 20, now: 12.2))
        gate.resolved(now: 20, byteSize: 4, answer: "")
        XCTAssertFalse(gate.blocksFinish(
            cardVisible: false,
            stopVisible: false,
            answer: "AI projects: gemini-task-acp",
            byteSize: 30,
            now: 21
        ))
    }

    func testRunningStepsStayOutOfAnswer() {
        let steps = MessageNode(role: "AXGroup", children: [
            MessageNode(role: "AXStaticText", value: "Locating your ai folder to list your local engineering projects"),
            MessageNode(role: "AXStaticText", value: "查找电脑上名为 ai 的文件夹"),
            MessageNode(role: "AXStaticText", value: "查找名称包含 ai 和 project 的文件夹"),
        ])
        let card = MessageNode(role: "AXGroup", description: "Allow access to AI?", children: [
            MessageNode(role: "AXHeading", description: "Allow access to AI?"),
            MessageNode(role: "AXStaticText", value: "Allow Gemini to see and control AI to complete your task? Learn more"),
            MessageNode(role: "AXButton", identifier: "tab_stop_Cancel", description: "Cancel"),
            MessageNode(role: "AXButton", identifier: "tab_stop_Allow", description: "Allow"),
        ])
        let running = MessageNode(role: "AXGroup", children: [
            MessageNode(role: "AXButton", description: "Checking project folders in the AI directory", value: "Expanded"),
            steps,
            card,
            MessageNode(role: "AXStaticText", value: "Waiting for input"),
            MessageNode(role: "AXButton", identifier: "copy-button", description: "Copy response"),
        ])
        let leaked = MessageExtractor.extract(running, stopVisible: true)
        XCTAssertEqual(leaked.answerText, "")
        XCTAssertTrue(leaked.hasCopyResponse)
        XCTAssertTrue(leaked.thoughtText.contains("Locating your ai folder to list your local engineering projects"))
        XCTAssertTrue(leaked.thoughtText.contains("查找电脑上名为 ai 的文件夹"))
        XCTAssertTrue(leaked.thoughtText.contains("查找名称包含 ai 和 project 的文件夹"))
        XCTAssertTrue(leaked.thoughtText.contains("Allow access to AI?"))
        XCTAssertFalse(leaked.answerText.contains("Allow access"))
        XCTAssertFalse(leaked.thoughtText.contains("Waiting for input"))
        XCTAssertTrue(leaked.waitingForInput)

        let connect = MessageNode(role: "AXGroup", description: "Connect Folders", children: [
            MessageNode(role: "AXStaticText", value: "Allow access to the following folder(s):\n• /Users/carlzuo/Projects/AI"),
            MessageNode(role: "AXButton", identifier: "tab_stop_Skip", description: "Skip"),
            MessageNode(role: "AXButton", identifier: "tab_stop_Allow", description: "Allow"),
        ])
        let connectTurn = MessageExtractor.extract(
            MessageNode(role: "AXGroup", children: [steps, connect]),
            stopVisible: false
        )
        XCTAssertEqual(connectTurn.answerText, "")
        XCTAssertTrue(connectTurn.thoughtText.contains("/Users/carlzuo/Projects/AI"))
        XCTAssertFalse(connectTurn.answerText.contains("Connect Folders"))

        let answered = MessageNode(role: "AXGroup", children: [
            MessageNode(role: "AXButton", description: "Checking project folders in the AI directory", value: ""),
            steps,
            MessageNode(role: "AXGroup", description: "Projects under AI.\n\n- gemini-task-acp"),
        ])
        let done = MessageExtractor.extract(answered, stopVisible: false)
        XCTAssertEqual(done.answerText, "Projects under AI.\n\n- gemini-task-acp")
        XCTAssertFalse(done.answerText.contains("Locating"))
        XCTAssertFalse(done.answerText.contains("查找"))
        XCTAssertTrue(done.thoughtText.contains("查找名称包含 ai 和 project 的文件夹"))
    }

    func testCatalogCardsWaitingAndNoise() {
        let granted = GeminiUICatalog.parse("要授予对“AI”的访问权限吗？")
        XCTAssertEqual(granted?.kind, "folder")
        XCTAssertEqual(granted?.target, "AI")
        XCTAssertEqual(granted?.acpKind, "read")
        let files = GeminiUICatalog.parse("Allow Gemini to access files in /Users/carlzuo/Projects/AI?")
        XCTAssertEqual(files?.kind, "folder")
        XCTAssertEqual(files?.target, "/Users/carlzuo/Projects/AI")
        let run = GeminiUICatalog.parse("Run ls?")
        XCTAssertEqual(run?.kind, "execute")
        XCTAssertEqual(run?.target, "ls")
        let network = GeminiUICatalog.parse("Always allow Gemini to use network access?")
        XCTAssertEqual(network?.kind, "network")
        XCTAssertEqual(network?.acpKind, "execute")
        let browser = GeminiUICatalog.parse("Confirm this action\nGemini wants to click “OK” on example.com.")
        XCTAssertEqual(browser?.kind, "browser")
        let chineseNet = GeminiUICatalog.parse("允许 Gemini 在此对话中访问网络吗？")
        XCTAssertEqual(chineseNet?.kind, "network")
        XCTAssertTrue(GeminiUICatalog.isAllow(id: "", title: "Continue", description: ""))
        XCTAssertTrue(GeminiUICatalog.isAllow(id: "", title: "确认", description: ""))
        XCTAssertTrue(GeminiUICatalog.isDeny(id: "", title: "Not now", description: ""))
        XCTAssertTrue(GeminiUICatalog.isDeny(id: "", title: "Don’t allow", description: ""))
        XCTAssertFalse(GeminiUICatalog.isAllow(id: "", title: "Don’t allow", description: ""))
        XCTAssertTrue(GeminiUICatalog.isWaiting("Waiting for input"))
        XCTAssertTrue(GeminiUICatalog.isWaiting("正在等待输入"))
        XCTAssertTrue(GeminiUICatalog.isWaiting("需要注意"))
        XCTAssertTrue(GeminiUICatalog.isNoise("Gemini is AI and can make mistakes."))
        XCTAssertTrue(GeminiUICatalog.isNoise(
            "Files in your connected folders are backed up for this task. Backups are available for up to 24 hours."
        ))
        XCTAssertFalse(GeminiUICatalog.isNoise("AI 目录下的工程：\n\n- gemini-task-acp"))
        let quoted = "直接复制下面这段发给 Agent 即可：\n```markdown\n" + String(repeating: "正文 ", count: 80) + "\nGemini is AI and can make mistakes.\n```"
        XCTAssertFalse(GeminiUICatalog.isNoise(quoted))
        var gate = PermissionGate()
        gate.resolved(now: 0, byteSize: 1, answer: "")
        XCTAssertTrue(gate.blocksFinish(cardVisible: false, stopVisible: false, answer: "", byteSize: 1, now: 7))
        XCTAssertFalse(gate.blocksFinish(cardVisible: false, stopVisible: false, answer: "", byteSize: 1, now: 8.1))
        var end = TurnEndGate(emptyWait: 6)
        XCTAssertFalse(end.ready(
            stopVisible: false,
            answerEmpty: true,
            waiting: true,
            approving: false,
            updateFinished: true,
            now: 30
        ))
        XCTAssertFalse(end.ready(
            stopVisible: false,
            answerEmpty: false,
            waiting: false,
            approving: true,
            updateFinished: true,
            now: 31
        ))
    }

    func testSignedOutScreenDetection() {
        XCTAssertTrue(GeminiUICatalog.isSignInScreen(
            windowTitle: "Gemini Sign In",
            texts: ["Welcome to Gemini"],
            buttons: ["Sign in", "Create account"],
            hasComposer: false
        ))
        XCTAssertTrue(GeminiUICatalog.isSignInScreen(
            windowTitle: "登录 Gemini",
            texts: ["欢迎使用 Gemini"],
            buttons: ["登录", "创建账号"],
            hasComposer: false
        ))
        XCTAssertTrue(GeminiUICatalog.isSignInScreen(
            windowTitle: "Gemini",
            texts: ["Welcome to Gemini"],
            buttons: ["Sign in"],
            hasComposer: false
        ))
        XCTAssertFalse(GeminiUICatalog.isSignInScreen(
            windowTitle: "Gemini Sign In",
            texts: ["Welcome to Gemini"],
            buttons: ["Sign in", "Create account"],
            hasComposer: true
        ))
        XCTAssertFalse(GeminiUICatalog.isSignInScreen(
            windowTitle: "Gemini",
            texts: ["Welcome to Gemini", "A chat about sign-in buttons"],
            buttons: ["Sign in"],
            hasComposer: true
        ))
        XCTAssertFalse(GeminiUICatalog.isSignInScreen(
            windowTitle: "Gemini",
            texts: ["Welcome to Gemini"],
            buttons: ["Copy response"],
            hasComposer: false
        ))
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

    func testStaticAnswerAndCodeWidget() {
        let steps = MessageNode(role: "AXGroup", children: [
            MessageNode(role: "AXStaticText", value: "Checking project folders in the AI directory"),
            MessageNode(role: "AXStaticText", value: "Thinking it through"),
            MessageNode(role: "AXStaticText", value: "尝试列出 AI 项目目录的内容"),
        ])
        let answered = MessageNode(role: "AXGroup", children: [
            MessageNode(role: "AXButton", description: "Checking project folders in the AI directory", value: "Collapsed"),
            steps,
            MessageNode(role: "AXStaticText", value: "AI 目录下的工程：\n\n- gemini-task-acp\n- geminidock"),
            MessageNode(
                role: "AXTextArea",
                value: "Files in your connected folders are backed up for this task. Backups are available for up to 24 hours or until you send your next prompt."
            ),
            MessageNode(role: "AXStaticText", value: "Gemini is AI and can make mistakes."),
            MessageNode(role: "AXButton", identifier: "copy-button", description: "Copy response"),
        ])
        let turn = MessageExtractor.extract(answered, stopVisible: false)
        XCTAssertEqual(turn.answerText, "AI 目录下的工程：\n\n- gemini-task-acp\n- geminidock")
        XCTAssertTrue(turn.thoughtText.contains("尝试列出 AI 项目目录的内容"))
        XCTAssertFalse(turn.answerText.contains("Thinking it through"))
        XCTAssertFalse(turn.answerText.contains("backed up"))
        XCTAssertFalse(turn.answerText.contains("can make mistakes"))
        XCTAssertTrue(turn.hasCopyResponse)

        let names = MessageExtractor.extract(MessageNode(role: "AXGroup", children: [
            MessageNode(role: "AXStaticText", value: "gemini-task-acp"),
            MessageNode(role: "AXStaticText", value: "geminidock"),
        ]), stopVisible: false)
        XCTAssertEqual(names.answerText, "gemini-task-acp\n\ngeminidock")

        let code = MessageExtractor.extract(MessageNode(role: "AXGroup", children: [
            MessageNode(role: "AXButton", description: "Generated the prompt.", value: "Collapsed"),
            MessageNode(
                role: "AXButton",
                identifier: "code-widget-copy-button",
                description: "直接复制下面这段发给 Agent 即可：\n```markdown\nhello\nGemini is AI and can make mistakes.\n```",
                value: "直接复制"
            ),
            MessageNode(role: "AXButton", identifier: "copy-button", description: "Copy response"),
        ]), stopVisible: false)
        XCTAssertTrue(code.answerText.contains("```markdown"))
        XCTAssertTrue(code.answerText.contains("hello"))
        XCTAssertTrue(code.answerText.contains("can make mistakes"))
        XCTAssertFalse(code.answerText.contains("Generated the prompt"))
        XCTAssertTrue(code.thoughtText.contains("Generated the prompt."))
    }

    func testAppearanceSeparatesThoughtsFromMarkdown() {
        let steps = [
            "查询 Gemini 4 Neon 和 Hydrogen 的区别",
            "Google Search",
            "Translating ...",
            "Contrasting ...",
        ]
        let aligned = "两者都是 Gemini 4 的型号，定位不同"
        let markdown = "Gemini 4 **Neon** 和 **Hydrogen** 的区别如下。\n\n- Neon\n- Hydrogen"
        let plain = "Gemini 4 Neon 和 Hydrogen 的区别如下。\n\n- Neon\n- Hydrogen"
        // Collapsed folds do not absorb the next group; that case is separate.
        let folds = ["Expanded", "已展开", "Expanded", "已展开"]
        let widths: [CGFloat] = [200, 720, 1400, 2200]
        for (width, fold) in zip(widths, folds) {
            let turn = Self.finishedReply(
                width: width,
                fold: fold,
                steps: steps,
                aligned: aligned,
                markdown: markdown,
                plain: plain
            )
            XCTAssertEqual(turn.answerText, markdown, "width \(width) fold \(fold)")
            XCTAssertTrue(turn.answerText.contains("**Neon**"), "width \(width)")
            XCTAssertTrue(turn.answerText.contains("**Hydrogen**"), "width \(width)")
            XCTAssertFalse(turn.answerText.contains(plain), "width \(width)")
            for step in steps {
                XCTAssertTrue(turn.thoughtText.contains(step), "missing \(step) width \(width): \(turn.thoughtText)")
                XCTAssertFalse(turn.answerText.contains(step), "leaked \(step) width \(width): \(turn.answerText)")
            }
            XCTAssertTrue(turn.thoughtText.contains(aligned), "width \(width): \(turn.thoughtText)")
            XCTAssertFalse(turn.answerText.contains(aligned), "width \(width)")
            XCTAssertFalse(turn.thoughtText.contains("Complete"), turn.thoughtText)
            XCTAssertFalse(turn.thoughtText.contains("完成"), turn.thoughtText)
            XCTAssertFalse(turn.answerText.contains("Complete"), turn.answerText)
            XCTAssertFalse(turn.answerText.contains("完成"), turn.answerText)
            XCTAssertTrue(turn.hasCopyResponse)
        }

        let alphaOnly = MessageExtractor.extract(MessageNode(role: "AXGroup", children: steps.map { step in
            MessageNode(role: "AXStaticText", description: "", value: step, foregroundAlpha: 0.55)
        } + [
            MessageNode(role: "AXStaticText", description: "", value: "Complete", foregroundAlpha: 0.9),
            MessageNode(role: "AXStaticText", description: "", value: "完成", foregroundAlpha: 0.9),
        ]), stopVisible: true)
        XCTAssertEqual(alphaOnly.answerText, "")
        for step in steps {
            XCTAssertTrue(alphaOnly.thoughtText.contains(step), alphaOnly.thoughtText)
        }
        XCTAssertFalse(alphaOnly.thoughtText.contains("Complete"))
        XCTAssertFalse(alphaOnly.thoughtText.contains("完成"))

        for width in widths {
            let indented = MessageExtractor.extract(
                Self.anchoredSteps(width: width, indent: max(width * 0.04, 12), lines: steps),
                stopVisible: true
            )
            XCTAssertEqual(indented.answerText, "", "width \(width) thought \(indented.thoughtText)")
            for step in steps {
                XCTAssertTrue(indented.thoughtText.contains(step), "width \(width): \(indented.thoughtText)")
            }
        }

        // 10pt is past the 6pt floor on a narrow row, and short of 1.5% on a wide row.
        let narrow = MessageExtractor.extract(
            Self.anchoredSteps(width: 400, indent: 10, lines: steps),
            stopVisible: true
        )
        XCTAssertEqual(narrow.answerText, "")
        XCTAssertTrue(narrow.thoughtText.contains("Google Search"), narrow.thoughtText)

        let wide = MessageExtractor.extract(
            Self.anchoredSteps(width: 2000, indent: 20, lines: ["Google Search"]),
            stopVisible: false
        )
        XCTAssertEqual(wide.answerText, "Google Search")
        XCTAssertEqual(wide.thoughtText, "")

        let streaming = MessageExtractor.extract(
            Self.finishedReplyNode(width: 960, fold: "Expanded", steps: steps, aligned: aligned, markdown: markdown, plain: plain, includeBody: false),
            stopVisible: true
        )
        XCTAssertEqual(streaming.answerText, "")
        for step in steps {
            XCTAssertTrue(streaming.thoughtText.contains(step), streaming.thoughtText)
            XCTAssertFalse(streaming.answerText.contains(step))
        }
        XCTAssertTrue(streaming.thoughtText.contains(aligned), streaming.thoughtText)
        XCTAssertFalse(streaming.thoughtText.contains("Complete"))
        XCTAssertFalse(streaming.answerText.contains("Complete"))
    }

    /// A collapsed fold has no step list. The anonymous group after it is the reply,
    /// and the copy button sits on a later sibling, so copy-detection cannot save it.
    func testCollapsedFoldLeavesFollowingBody() {
        let body = "这是已经写完的正文，包含 **重点**。"
        let plain = "这是已经写完的正文，包含 重点。"
        for fold in ["Collapsed", "已折叠"] {
            let turn = MessageExtractor.extract(MessageNode(role: "AXGroup", children: [
                MessageNode(role: "AXButton", value: fold),
                MessageNode(role: "AXGroup", description: "", children: [
                    MessageNode(
                        role: "AXStaticText",
                        description: body,
                        value: plain,
                        foregroundAlpha: 0.85
                    ),
                ]),
                MessageNode(role: "AXGroup", children: [
                    MessageNode(role: "AXButton", identifier: "copy-button", description: "Copy response"),
                ]),
            ]), stopVisible: false)
            XCTAssertEqual(turn.answerText, body, fold)
            XCTAssertFalse(turn.thoughtText.contains(body), "\(fold) \(turn.thoughtText)")
            XCTAssertFalse(turn.thoughtText.contains(plain), "\(fold) \(turn.thoughtText)")
            XCTAssertTrue(turn.hasCopyResponse, fold)
        }
    }

    /// The row and cell sit at 496. Text starts at 551. Using the cell edge would
    /// indent the body past the thought threshold and swallow it.
    func testContentColumnAnchorsIndent() {
        let width: CGFloat = 720
        let rowX: CGFloat = 496
        let columnX: CGFloat = 551
        let turn = MessageExtractor.extract(MessageNode(
            role: "AXRow",
            minX: rowX,
            width: width,
            children: [
                MessageNode(role: "AXCell", minX: rowX, width: width, children: [
                    MessageNode(role: "AXGroup", minX: rowX, width: width, children: [
                        MessageNode(
                            role: "AXStaticText",
                            description: "",
                            value: "普通正文",
                            minX: columnX,
                            width: 400,
                            foregroundAlpha: 0.85
                        ),
                        MessageNode(
                            role: "AXStaticText",
                            description: "",
                            value: "某个步骤",
                            minX: 583,
                            width: 360,
                            foregroundAlpha: 0.85
                        ),
                    ]),
                ]),
            ]
        ), stopVisible: false)
        XCTAssertEqual(turn.answerText, "普通正文")
        XCTAssertFalse(turn.thoughtText.contains("普通正文"), turn.thoughtText)
        XCTAssertTrue(turn.thoughtText.contains("某个步骤"), turn.thoughtText)
        XCTAssertFalse(turn.answerText.contains("某个步骤"), turn.answerText)
    }

    func testInfoChromeNeverBecomesThoughtOrAnswer() {
        let body = "修改已经完成，测试通过。"
        let turn = MessageExtractor.extract(MessageNode(role: "AXGroup", children: [
            MessageNode(role: "AXButton", description: "info"),
            MessageNode(role: "AXButton", description: "info_outline"),
            MessageNode(role: "AXStaticText", description: body, value: body, foregroundAlpha: 0.85),
            MessageNode(role: "AXButton", identifier: "copy-button", description: "Copy response"),
        ]), stopVisible: false)
        XCTAssertEqual(turn.answerText, body)
        XCTAssertFalse(turn.thoughtText.contains("info"), turn.thoughtText)
        XCTAssertTrue(GeminiUICatalog.isNoise("info"))
        XCTAssertTrue(GeminiUICatalog.isNoise("info_outline"))

        let buttonOnly = MessageExtractor.extract(MessageNode(role: "AXGroup", children: [
            MessageNode(role: "AXButton", description: "info"),
        ]), stopVisible: true)
        XCTAssertEqual(buttonOnly.thoughtText, "")
        XCTAssertEqual(buttonOnly.answerText, "")
    }

    func testSolidBodyInsideExpandedFoldStaysAnswer() {
        let body = "已完成修改，并补上了单元测试。"
        let step = "查看 AcpServer.swift"
        let turn = MessageExtractor.extract(MessageNode(role: "AXGroup", children: [
            MessageNode(role: "AXButton", description: "思考过程", value: "Expanded"),
            MessageNode(role: "AXGroup", children: [
                MessageNode(role: "AXStaticText", description: "", value: step, foregroundAlpha: 0.55),
                MessageNode(role: "AXStaticText", description: body, value: body, foregroundAlpha: 0.85),
            ]),
        ]), stopVisible: false)
        XCTAssertEqual(turn.answerText, body)
        XCTAssertFalse(turn.thoughtText.contains(body), turn.thoughtText)
        XCTAssertTrue(turn.thoughtText.contains(step), turn.thoughtText)

        let heading = MessageExtractor.extract(MessageNode(role: "AXGroup", children: [
            MessageNode(role: "AXButton", description: "思考过程", value: "已展开"),
            MessageNode(role: "AXGroup", children: [
                MessageNode(role: "AXStaticText", description: "", value: step, foregroundAlpha: 0.55),
                MessageNode(role: "AXHeading", description: body, value: body, foregroundAlpha: 0.85),
            ]),
        ]), stopVisible: false)
        XCTAssertEqual(heading.answerText, body)
        XCTAssertFalse(heading.thoughtText.contains(body), heading.thoughtText)
        XCTAssertTrue(heading.thoughtText.contains(step), heading.thoughtText)

        // A progress-shaped heading at body opacity is still the answer.
        let progressHeading = "查看 AcpServer.swift，超时已经去掉。"
        let progress = MessageExtractor.extract(MessageNode(role: "AXGroup", children: [
            MessageNode(role: "AXButton", description: "思考过程", value: "Expanded"),
            MessageNode(role: "AXGroup", children: [
                MessageNode(role: "AXStaticText", description: "", value: step, foregroundAlpha: 0.55),
                MessageNode(
                    role: "AXHeading",
                    description: progressHeading,
                    value: progressHeading,
                    foregroundAlpha: 0.85
                ),
            ]),
        ]), stopVisible: false)
        XCTAssertEqual(progress.answerText, progressHeading)
        XCTAssertFalse(progress.thoughtText.contains(progressHeading), progress.thoughtText)
        XCTAssertTrue(progress.thoughtText.contains(step), progress.thoughtText)

        // A value-only heading is body structure even when indented.
        let indentedHeading = "正文标题"
        let indented = MessageExtractor.extract(MessageNode(role: "AXGroup", minX: 10, width: 800, children: [
            MessageNode(
                role: "AXHeading",
                description: "",
                value: indentedHeading,
                minX: 40,
                width: 600,
                foregroundAlpha: 0.85
            ),
        ]), stopVisible: false)
        XCTAssertEqual(indented.answerText, indentedHeading)
        XCTAssertEqual(indented.thoughtText, "")
    }

    private static func finishedReply(
        width: CGFloat,
        fold: String,
        steps: [String],
        aligned: String,
        markdown: String,
        plain: String
    ) -> ExtractedTurn {
        MessageExtractor.extract(
            finishedReplyNode(
                width: width,
                fold: fold,
                steps: steps,
                aligned: aligned,
                markdown: markdown,
                plain: plain,
                includeBody: true
            ),
            stopVisible: false
        )
    }

    private static func finishedReplyNode(
        width: CGFloat,
        fold: String,
        steps: [String],
        aligned: String,
        markdown: String,
        plain: String,
        includeBody: Bool
    ) -> MessageNode {
        let baseX = width * 0.02
        let indent = max(width * 0.04, 12)
        func line(_ text: String, alpha: Double, x: CGFloat) -> MessageNode {
            MessageNode(
                role: "AXStaticText",
                description: "",
                value: text,
                minX: x,
                width: width * 0.8,
                foregroundAlpha: alpha
            )
        }
        let thought = MessageNode(role: "AXGroup", minX: baseX, width: width, children: [
            MessageNode(role: "AXGroup", minX: baseX, width: width, children: [
                MessageNode(role: "AXGroup", minX: baseX + indent, width: width * 0.8, children: [
                    line(steps[0], alpha: 0.55, x: baseX + indent),
                ]),
            ]),
            MessageNode(role: "AXGroup", minX: baseX, width: width, children: [
                MessageNode(role: "AXGroup", minX: baseX + indent, width: width * 0.8, children: [
                    line(steps[1], alpha: 0.55, x: baseX + indent),
                ]),
            ]),
            MessageNode(role: "AXGroup", minX: baseX + indent, width: width * 0.8, children: [
                line(steps[2], alpha: 0.55, x: baseX + indent),
            ]),
            MessageNode(role: "AXGroup", minX: baseX + indent, width: width * 0.8, children: [
                line(steps[3], alpha: 0.55, x: baseX + indent),
            ]),
            line(aligned, alpha: 0.85, x: baseX),
            line("Complete", alpha: 0.92, x: baseX + indent),
            line("完成", alpha: 0.92, x: baseX),
        ])
        var children = [
            MessageNode(
                role: "AXButton",
                description: "思考摘要：对比两个模型",
                value: fold,
                minX: baseX,
                width: max(width * 0.4, 80)
            ),
            thought,
        ]
        if includeBody {
            children.append(MessageNode(
                role: "AXStaticText",
                description: markdown,
                value: plain,
                minX: baseX,
                width: width * 0.9,
                foregroundAlpha: 0.85
            ))
        }
        children.append(MessageNode(role: "AXGroup", minX: baseX, width: width, children: [
            MessageNode(role: "AXButton", identifier: "copy-button", description: "Copy response", minX: baseX),
        ]))
        return MessageNode(role: "AXGroup", minX: baseX, width: width, children: children)
    }

    private static func anchoredSteps(width: CGFloat, indent: CGFloat, lines: [String]) -> MessageNode {
        let baseX: CGFloat = 10
        let texts = lines.map { text in
            MessageNode(
                role: "AXStaticText",
                description: "",
                value: text,
                minX: baseX + indent,
                width: width * 0.6
            )
        }
        return MessageNode(role: "AXGroup", minX: baseX, width: width, children: [
            MessageNode(role: "AXGroup", minX: baseX, width: width, children: texts + [
                MessageNode(role: "AXStaticText", description: "", value: "Complete", minX: baseX, width: width * 0.4),
            ]),
        ])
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

    func testFollowUpKeepsThePreviousAnswerOut() {
        let denial = "当前会话只连接了 `.t3`，没有权限读取 /Users/carlzuo/Projects/AI"
        let table = """
        /Users/carlzuo/Projects/AI 目录下共有 **12** 个工程目录：

        | 工程 | 简介 |
        |---|---|
        | gemini-task-acp | bridge |
        """
        let baseline = TurnBaseline(
            answerText: denial,
            thoughtText: "Checking project folders in the AI directory",
            rowCount: 4,
            assistantIndex: 4,
            assistantByteSize: 1646,
            copyRowCount: 2
        )
        let rows = MessageExtractor.latestAssistant([
            (y: -2272, part: ExtractedTurn(
                thoughtText: "",
                answerText: "[Working Directory: /Users/carlzuo/.t3]",
                hasCopyResponse: false,
                hasStopButton: false
            )),
            (y: -1740, part: ExtractedTurn(
                thoughtText: "Checking project folders in the AI directory",
                answerText: "",
                hasCopyResponse: true,
                hasStopButton: false
            )),
            (y: -1103, part: ExtractedTurn(
                thoughtText: "old step",
                answerText: denial,
                hasCopyResponse: true,
                hasStopButton: false
            )),
            (y: -278, part: ExtractedTurn(
                thoughtText: "Listed 12 projects",
                answerText: table,
                hasCopyResponse: true,
                hasStopButton: false
            )),
        ])
        XCTAssertEqual(rows.answerText, table)
        XCTAssertTrue(MessageExtractor.contentNeedsTailScroll(0.2))
        XCTAssertTrue(MessageExtractor.contentNeedsTailScroll(nil))
        XCTAssertFalse(MessageExtractor.contentNeedsTailScroll(1))

        var gate = FollowUpGate()
        let stuck = gate.observe(baseline: baseline, sample: FollowUpSample(
            answerText: denial,
            thoughtText: baseline.thoughtText,
            rowCount: 4,
            assistantIndex: 4,
            assistantByteSize: 1646,
            stopVisible: false,
            copyRowCount: 2
        ))
        XCTAssertEqual(stuck.markdown, "")
        XCTAssertEqual(stuck.thoughtText, "")
        XCTAssertTrue(stuck.blocksFinish)
        XCTAssertFalse(stuck.sawNewMessage)

        let thinking = gate.observe(baseline: baseline, sample: FollowUpSample(
            answerText: denial,
            thoughtText: "Checking project folders in the AI directory\nListing the twelve projects",
            rowCount: 5,
            assistantIndex: 4,
            assistantByteSize: 8000,
            stopVisible: true,
            copyRowCount: 2
        ))
        XCTAssertEqual(thinking.markdown, "")
        XCTAssertTrue(thinking.blocksFinish)
        XCTAssertTrue(thinking.sawNewMessage)
        XCTAssertTrue(thinking.thoughtText.contains("Listing the twelve projects"))
        XCTAssertFalse(thinking.markdown.contains("没有权限"))

        var engine = StreamingDiffEngine()
        var end = TurnEndGate(emptyWait: 6)
        let held = engine.push(StreamSample(text: thinking.markdown, stopVisible: true, byteSize: 8000, now: 1))
        XCTAssertEqual(held.delta, "")
        XCTAssertEqual(held.emitted, "")
        let wouldFinish = !thinking.blocksFinish && end.ready(
            stopVisible: false,
            answerEmpty: held.emitted.isEmpty,
            waiting: false,
            approving: false,
            updateFinished: held.finished,
            now: 20
        )
        XCTAssertFalse(wouldFinish)

        let fresh = gate.observe(baseline: baseline, sample: FollowUpSample(
            answerText: table,
            thoughtText: "Listed 12 projects",
            rowCount: 6,
            assistantIndex: 8,
            assistantByteSize: 12115,
            stopVisible: false,
            copyRowCount: 3
        ))
        XCTAssertEqual(fresh.markdown, table)
        XCTAssertFalse(fresh.blocksFinish)
        XCTAssertFalse(fresh.markdown.contains("没有权限"))
        XCTAssertFalse(fresh.markdown.contains("\u{FFFC}"))
        let chunk = engine.push(StreamSample(text: fresh.markdown, stopVisible: false, byteSize: 12115, now: 21))
        XCTAssertEqual(chunk.delta, table)
        XCTAssertEqual(chunk.emitted, table)

        var poisoned = StreamingDiffEngine()
        _ = poisoned.push(StreamSample(text: denial, stopVisible: false, byteSize: 1646, now: 0))
        let ignored = poisoned.push(StreamSample(text: table, stopVisible: false, byteSize: 12115, now: 1))
        XCTAssertEqual(ignored.delta, "")
        XCTAssertEqual(ignored.authoritative, denial)

        var firstTurn = FollowUpGate()
        let opened = firstTurn.observe(baseline: .empty, sample: FollowUpSample(
            answerText: "pong",
            thoughtText: "Thinking it through",
            rowCount: 2,
            assistantIndex: 1,
            assistantByteSize: 4,
            stopVisible: false,
            copyRowCount: 1
        ))
        XCTAssertEqual(opened.markdown, "pong")
        XCTAssertFalse(opened.blocksFinish)
    }

    func testObjectReplacementIsStripped() {
        let denial = "当前会话只连接了 \u{FFFC} `.t3`，没有权限读取 /Users/carlzuo/Projects/AI"
        let turn = MessageExtractor.extract(MessageNode(role: "AXGroup", children: [
            MessageNode(role: "AXButton", description: "Checking \u{FFFC} folders", value: "Collapsed"),
            MessageNode(role: "AXStaticText", value: denial),
            MessageNode(role: "AXStaticText", value: "见下：\n\n```\n    a  b\n```"),
            MessageNode(role: "AXButton", identifier: "copy-button", description: "Copy response"),
        ]), stopVisible: false)
        XCTAssertFalse(turn.answerText.contains("\u{FFFC}"))
        XCTAssertFalse(turn.thoughtText.contains("\u{FFFC}"))
        XCTAssertTrue(turn.answerText.contains("只连接了 `.t3`"))
        XCTAssertFalse(turn.answerText.contains("  `.t3`"))
        XCTAssertTrue(turn.answerText.contains("    a  b"))
        XCTAssertEqual(turn.thoughtText, "Checking folders")
        XCTAssertEqual(
            MessageExtractor.sanitizeText("图标\u{FFFC}后"),
            "图标 后"
        )
    }

    func testFollowUpDoesNotReplayPriorAnswerWhileGenerating() {
        let prior = "第一轮正文"
        let baseline = TurnBaseline(
            answerText: prior,
            thoughtText: "",
            rowCount: 4,
            assistantIndex: 2,
            assistantByteSize: 120,
            copyRowCount: 1
        )
        var gate = FollowUpGate()
        let replayed = gate.observe(baseline: baseline, sample: FollowUpSample(
            answerText: prior,
            thoughtText: "",
            rowCount: 6,
            assistantIndex: 4,
            assistantByteSize: 120,
            stopVisible: true,
            hasCopyResponse: true,
            copyRowCount: 1
        ))
        XCTAssertEqual(replayed.markdown, "")
        XCTAssertTrue(replayed.blocksFinish)

        let thinking = gate.observe(baseline: baseline, sample: FollowUpSample(
            answerText: prior,
            thoughtText: "第二轮开始思考",
            rowCount: 7,
            assistantIndex: 4,
            assistantByteSize: 400,
            stopVisible: true,
            hasCopyResponse: true,
            copyRowCount: 1
        ))
        XCTAssertEqual(thinking.markdown, "")
        XCTAssertTrue(thinking.blocksFinish)
        XCTAssertFalse(thinking.markdown.contains(prior))
        XCTAssertTrue(thinking.thoughtText.contains("第二轮开始思考"))

        let copying = gate.observe(baseline: baseline, sample: FollowUpSample(
            answerText: prior,
            thoughtText: "第二轮开始思考",
            rowCount: 8,
            assistantIndex: 5,
            assistantByteSize: 400,
            stopVisible: true,
            hasCopyResponse: true,
            copyRowCount: 2
        ))
        XCTAssertEqual(copying.markdown, "")
        XCTAssertTrue(copying.blocksFinish)

        let fresh = gate.observe(baseline: baseline, sample: FollowUpSample(
            answerText: "第二轮正文",
            thoughtText: "第二轮开始思考",
            rowCount: 8,
            assistantIndex: 5,
            assistantByteSize: 480,
            stopVisible: true,
            hasCopyResponse: false,
            copyRowCount: 1
        ))
        XCTAssertEqual(fresh.markdown, "第二轮正文")
        XCTAssertFalse(fresh.blocksFinish)

        var identical = FollowUpGate()
        let held = identical.observe(baseline: baseline, sample: FollowUpSample(
            answerText: prior,
            thoughtText: "",
            rowCount: 6,
            assistantIndex: 4,
            assistantByteSize: 120,
            stopVisible: true,
            hasCopyResponse: true,
            copyRowCount: 1
        ))
        XCTAssertEqual(held.markdown, "")
        XCTAssertTrue(held.blocksFinish)
        let same = identical.observe(baseline: baseline, sample: FollowUpSample(
            answerText: prior,
            thoughtText: "",
            rowCount: 8,
            assistantIndex: 5,
            assistantByteSize: 120,
            stopVisible: false,
            hasCopyResponse: true,
            copyRowCount: 2
        ))
        XCTAssertEqual(same.markdown, prior)
        XCTAssertFalse(same.blocksFinish)
    }

    func testIdenticalFollowUpPublishesAndEnds() {
        let baseline = TurnBaseline(
            answerText: "pong",
            thoughtText: "",
            rowCount: 2,
            assistantIndex: 1,
            assistantByteSize: 4,
            copyRowCount: 1
        )
        var gate = FollowUpGate()
        let held = gate.observe(baseline: baseline, sample: FollowUpSample(
            answerText: "pong",
            thoughtText: "",
            rowCount: 2,
            assistantIndex: 1,
            assistantByteSize: 4,
            stopVisible: false,
            hasCopyResponse: true,
            copyRowCount: 1
        ))
        XCTAssertEqual(held.markdown, "")
        XCTAssertTrue(held.blocksFinish)

        let thinking = gate.observe(baseline: baseline, sample: FollowUpSample(
            answerText: "pong",
            thoughtText: "Thinking it through",
            rowCount: 3,
            assistantIndex: 1,
            assistantByteSize: 4,
            stopVisible: true,
            hasCopyResponse: true,
            copyRowCount: 1
        ))
        XCTAssertEqual(thinking.markdown, "")
        XCTAssertTrue(thinking.blocksFinish)

        let again = gate.observe(baseline: baseline, sample: FollowUpSample(
            answerText: "pong",
            thoughtText: "",
            rowCount: 4,
            assistantIndex: 2,
            assistantByteSize: 4,
            stopVisible: false,
            hasCopyResponse: true,
            copyRowCount: 2
        ))
        XCTAssertEqual(again.markdown, "pong")
        XCTAssertFalse(again.blocksFinish)
        XCTAssertTrue(again.sawNewMessage)

        var byRow = FollowUpGate()
        _ = byRow.observe(baseline: baseline, sample: FollowUpSample(
            answerText: "pong",
            thoughtText: "",
            rowCount: 2,
            assistantIndex: 1,
            assistantByteSize: 4,
            stopVisible: true,
            hasCopyResponse: true,
            copyRowCount: 1
        ))
        let rowOnly = byRow.observe(baseline: baseline, sample: FollowUpSample(
            answerText: "pong",
            thoughtText: "",
            rowCount: 4,
            assistantIndex: 1,
            assistantByteSize: 4,
            stopVisible: false,
            hasCopyResponse: true,
            copyRowCount: 2
        ))
        XCTAssertEqual(rowOnly.markdown, "pong")
        XCTAssertFalse(rowOnly.blocksFinish)

        var engine = StreamingDiffEngine()
        var end = TurnEndGate(emptyWait: 6)
        let chunk = engine.push(StreamSample(text: again.markdown, stopVisible: false, byteSize: 4, now: 3))
        XCTAssertEqual(chunk.delta, "pong")
        XCTAssertEqual(chunk.emitted, "pong")
        let arming = engine.push(StreamSample(text: "pong", stopVisible: false, byteSize: 4, now: 3.2))
        XCTAssertFalse(arming.finished)
        let settled = engine.push(StreamSample(text: "pong", stopVisible: false, byteSize: 4, now: 3.8))
        XCTAssertTrue(settled.finished)
        XCTAssertTrue(end.ready(
            stopVisible: false,
            answerEmpty: false,
            waiting: false,
            approving: false,
            updateFinished: settled.finished,
            now: 3.8
        ))
        XCTAssertFalse(again.blocksFinish)
    }

    func testReflowKeepsTheFinalMarkdown() {
        let draft = "Looking through the folder, the writeup is next."
        let table = """
        | 工程 | 简介 |
        |---|---|
        | gemini-task-acp | bridge |
        | other | demo |
        """
        var engine = StreamingDiffEngine()
        let opened = engine.push(StreamSample(text: draft, stopVisible: true, byteSize: 10, now: 0))
        XCTAssertEqual(opened.delta, draft)
        let flicker = engine.push(StreamSample(text: table, stopVisible: false, byteSize: 80, now: 1))
        XCTAssertEqual(flicker.delta, "")
        XCTAssertTrue(flicker.ignoredGlitch)
        XCTAssertFalse(flicker.reflowed)
        XCTAssertFalse(flicker.finished)
        XCTAssertEqual(flicker.emitted, draft)
        let stable = engine.push(StreamSample(text: table, stopVisible: false, byteSize: 80, now: 1.2))
        XCTAssertTrue(stable.reflowed)
        XCTAssertFalse(stable.ignoredGlitch)
        XCTAssertEqual(stable.delta, "\n\n" + table)
        XCTAssertEqual(stable.authoritative, table)
        XCTAssertTrue(stable.emitted.contains("| gemini-task-acp | bridge |"))
        let repeated = engine.push(StreamSample(text: table, stopVisible: false, byteSize: 80, now: 1.4))
        XCTAssertEqual(repeated.delta, "")
        XCTAssertFalse(repeated.reflowed)

        let head = "AI 目录下的工程如下。\n\n"
        let transitional = head + "先给一个过渡句，表格还在整理，终稿马上替换这一行。"
        let rewritten = head + "| 工程 | 简介 |\n|---|---|\n| gemini-task-acp | bridge |"
        var shared = StreamingDiffEngine()
        _ = shared.push(StreamSample(text: transitional, stopVisible: false, byteSize: 20, now: 0))
        let patched = shared.push(
            StreamSample(text: rewritten, stopVisible: false, byteSize: 40, now: 1),
            commitReflow: true
        )
        XCTAssertTrue(patched.reflowed)
        XCTAssertEqual(patched.delta, "| 工程 | 简介 |\n|---|---|\n| gemini-task-acp | bridge |")
        XCTAssertEqual(patched.authoritative, rewritten)
        XCTAssertFalse(patched.delta.hasPrefix("\n\n"))

        var late = StreamingDiffEngine()
        _ = late.push(StreamSample(text: draft, stopVisible: false, byteSize: 10, now: 0))
        let forced = late.push(
            StreamSample(text: table, stopVisible: false, byteSize: 80, now: 2),
            commitReflow: true
        )
        XCTAssertTrue(forced.reflowed)
        XCTAssertTrue(forced.delta.contains("| gemini-task-acp | bridge |"))
        XCTAssertEqual(forced.authoritative, table)

        var rolled = StreamingDiffEngine()
        _ = rolled.push(StreamSample(text: "hello world", stopVisible: false, byteSize: 11, now: 0))
        let cut = rolled.push(
            StreamSample(text: "hello", stopVisible: false, byteSize: 5, now: 1),
            commitReflow: true
        )
        XCTAssertTrue(cut.ignoredGlitch)
        XCTAssertFalse(cut.reflowed)
        XCTAssertEqual(cut.delta, "")
        XCTAssertEqual(cut.emitted, "hello world")
    }

    func testTitlePrefixDetectsClientAndEnv() {
        XCTAssertEqual(
            TitlePrefix.resolve(environment: [:], clientTitle: "T3 Code", clientName: "", prompt: "hi"),
            .text("[T3] ")
        )
        XCTAssertEqual(
            TitlePrefix.resolve(environment: [:], clientTitle: "", clientName: "t3code", prompt: "hi"),
            .text("[T3] ")
        )
        XCTAssertEqual(
            TitlePrefix.resolve(environment: [:], clientTitle: "t3-code", clientName: "zed", prompt: "hi"),
            .text("[T3] ")
        )
        XCTAssertEqual(
            TitlePrefix.resolve(environment: [:], clientTitle: "", clientName: "Zed Editor", prompt: "hi"),
            .text("[Zed] ")
        )
        XCTAssertEqual(
            TitlePrefix.resolve(environment: [:], clientTitle: "JetBrains IDE", clientName: "", prompt: "hi"),
            .text("[JetBrains] ")
        )
        XCTAssertEqual(
            TitlePrefix.resolve(environment: [:], clientTitle: "", clientName: "IntelliJ IDEA", prompt: "hi"),
            .text("[JetBrains] ")
        )
        XCTAssertEqual(
            TitlePrefix.resolve(environment: [:], clientTitle: "Neovim", clientName: "", prompt: "hi"),
            .text("[Nvim] ")
        )
        XCTAssertEqual(
            TitlePrefix.resolve(environment: [:], clientTitle: "", clientName: "nvim", prompt: "hi"),
            .text("[Nvim] ")
        )
        XCTAssertEqual(
            TitlePrefix.resolve(environment: [:], clientTitle: "", clientName: "Cursor 1.2.3", prompt: "hi"),
            .text("[Cursor] ")
        )
        XCTAssertEqual(
            TitlePrefix.resolve(environment: [:], clientTitle: "client", clientName: "Cursor", prompt: "hi"),
            .text("[Cursor] ")
        )
        let instructions = "before <t3_code_instructions> after"
        XCTAssertEqual(
            TitlePrefix.resolve(environment: [:], clientTitle: "", clientName: "", prompt: instructions),
            .text("[T3] ")
        )
        XCTAssertEqual(
            TitlePrefix.resolve(environment: [:], clientTitle: "", clientName: "acp", prompt: "You are running in T3 Code."),
            .text("[T3] ")
        )
        XCTAssertEqual(
            TitlePrefix.resolve(environment: [:], clientTitle: "", clientName: "", prompt: "hello"),
            .text("[ACP] ")
        )
        XCTAssertEqual(
            TitlePrefix.resolve(
                environment: [TitlePrefix.environmentKey: "[Custom] "],
                clientTitle: "T3 Code",
                clientName: "zed",
                prompt: instructions
            ),
            .text("[Custom] ")
        )
        XCTAssertEqual(
            TitlePrefix.resolve(
                environment: [TitlePrefix.environmentKey: "[T3]"],
                clientTitle: "",
                clientName: "",
                prompt: "hello"
            ),
            .text("[T3]")
        )
        XCTAssertEqual(
            TitlePrefix.resolve(
                environment: [TitlePrefix.environmentKey: ""],
                clientTitle: "T3 Code",
                clientName: "",
                prompt: instructions
            ),
            .disabled
        )
        XCTAssertEqual(
            TitlePrefix.resolve(
                environment: [TitlePrefix.environmentKey: "   "],
                clientTitle: "nvim",
                clientName: "",
                prompt: "hello"
            ),
            .disabled
        )
        let long = String(repeating: "A", count: 30)
        XCTAssertEqual(
            TitlePrefix.resolve(environment: [:], clientTitle: "", clientName: long, prompt: "hi"),
            .text("[\(String(repeating: "A", count: 24))] ")
        )
    }

    func testTitleCleaningAndIdempotentPrefix() {
        XCTAssertEqual(TitlePrefix.clean("进行中 · 列出项目"), "列出项目")
        XCTAssertEqual(TitlePrefix.clean("列出项目 未读"), "列出项目")
        XCTAssertEqual(TitlePrefix.clean("Needs attention · Ship the fix"), "Ship the fix")
        XCTAssertEqual(TitlePrefix.clean("In progress · [T3] 已经有了"), "[T3] 已经有了")
        XCTAssertEqual(TitlePrefix.clean("未读完的计划"), "未读完的计划")
        XCTAssertNil(TitlePrefix.usableSidebar("新对话"))
        XCTAssertNil(TitlePrefix.usableSidebar("进行中 · New chat"))
        XCTAssertEqual(TitlePrefix.usableSidebar("进行中 · 列出项目"), "列出项目")
        XCTAssertEqual(
            TitlePrefix.preferredSidebarLabel(title: "列出项目", description: "进行中", value: ""),
            "列出项目"
        )
        XCTAssertEqual(TitlePrefix.promptSnippet("  hello\nworld  "), "hello world")
        XCTAssertEqual(TitlePrefix.promptSnippet(String(repeating: "题", count: 30)).count, 24)
        XCTAssertEqual(TitlePrefix.decide(prefix: "[T3] ", body: "列出项目"), .rename("[T3] 列出项目"))
        XCTAssertEqual(TitlePrefix.decide(prefix: "[T3]", body: "列出项目"), .rename("[T3]列出项目"))
        XCTAssertEqual(TitlePrefix.decide(prefix: "[T3] ", body: "[T3] 列出项目"), .skip("prefixed"))
        XCTAssertEqual(TitlePrefix.decide(prefix: "[T3] ", body: "[T3]列出项目"), .skip("prefixed"))
        XCTAssertEqual(TitlePrefix.decide(prefix: "[ACP] ", body: "[ACP]ok"), .skip("prefixed"))
        XCTAssertEqual(TitlePrefix.decide(prefix: "[T3] ", body: "[ACP] 列出项目"), .rename("[T3] [ACP] 列出项目"))
        XCTAssertEqual(TitlePrefix.decide(prefix: "[T3] ", body: "   "), .skip("empty"))
        let cleaned = TitlePrefix.clean("未读 · [T3] 已经有了")
        XCTAssertEqual(TitlePrefix.decide(prefix: "[T3] ", body: cleaned), .skip("prefixed"))
    }

    func testTitlePrefixSticksAcrossTurns() {
        let instructions = "<t3_code_instructions>\nrunning a task\n</t3_code_instructions>\nhello"
        let first = TitlePrefix.sticky(
            environment: [:],
            stored: "",
            clientTitle: "",
            clientName: "",
            prompt: instructions
        )
        XCTAssertEqual(first.choice, .text("[T3] "))
        XCTAssertEqual(first.remember, "[T3] ")
        let later = TitlePrefix.sticky(
            environment: [:],
            stored: first.remember,
            clientTitle: "",
            clientName: "",
            prompt: "第二轮没有客户端信息"
        )
        XCTAssertEqual(later.choice, .text("[T3] "))
        XCTAssertEqual(later.remember, "")
        let overridden = TitlePrefix.sticky(
            environment: [TitlePrefix.environmentKey: "[Zed] "],
            stored: "[T3] ",
            clientTitle: "",
            clientName: "",
            prompt: instructions
        )
        XCTAssertEqual(overridden.choice, .text("[Zed] "))
        XCTAssertEqual(overridden.remember, "")
        let disabled = TitlePrefix.sticky(
            environment: [TitlePrefix.environmentKey: "   "],
            stored: "[T3] ",
            clientTitle: "T3 Code",
            clientName: "",
            prompt: instructions
        )
        XCTAssertEqual(disabled.choice, .disabled)
        XCTAssertEqual(disabled.remember, "")
        let generic = TitlePrefix.sticky(
            environment: [:],
            stored: "",
            clientTitle: "",
            clientName: "",
            prompt: "协议标题"
        )
        XCTAssertEqual(generic.choice, .text("[ACP] "))
        XCTAssertEqual(generic.remember, "[ACP] ")
    }

    func testMockRenameRecordsTheTitle() {
        let mock = MockAgentDriver()
        XCTAssertEqual(mock.conversationTitle(chatUUID: "c_1"), "Listing projects")
        XCTAssertTrue(mock.renameConversation(chatUUID: "c_1", title: " [T3] Listing projects "))
        XCTAssertEqual(mock.renames.count, 1)
        XCTAssertEqual(mock.renames[0].chatUUID, "c_1")
        XCTAssertEqual(mock.renames[0].title, "[T3] Listing projects")
        XCTAssertEqual(mock.conversationTitle(chatUUID: "c_1"), "[T3] Listing projects")
        XCTAssertEqual(mock.renameFailure(), "")
        XCTAssertFalse(mock.renameConversation(chatUUID: "", title: "x"))
        XCTAssertEqual(mock.renames.count, 1)
        XCTAssertFalse(mock.renameFailure().isEmpty)
    }

    func testTitleSyncDetectsChanges() {
        let prefix = TitlePrefix.Choice.text("[T3] ")
        let wrapped = """
        Gemini Model Identification
        <user_request>
        查询当前模型身份
        </user_request>
        """
        XCTAssertEqual(TitleSync.userRequestBody(wrapped), "查询当前模型身份")
        XCTAssertFalse(TitleSync.userRequestBody(wrapped).contains("Gemini"))
        XCTAssertEqual(TitleSync.userRequestBody("  给会话\n加标题  "), "给会话 加标题")
        let long = String(repeating: "问", count: 30)
        XCTAssertEqual(TitleSync.userRequestBody("<user_request>\(long)</user_request>"), String(repeating: "问", count: 24))
        XCTAssertTrue(TitleSync.isPlaceholder("New thread"))
        XCTAssertTrue(TitleSync.isPlaceholder("  "))
        XCTAssertTrue(TitleSync.isPlaceholder("Deleted thread"))
        XCTAssertTrue(TitleSync.isPlaceholder("Untitled thread"))
        XCTAssertTrue(TitleSync.isPlaceholder("New thread 2"))
        XCTAssertTrue(TitleSync.isPlaceholder("untitled thread 3"))
        XCTAssertTrue(TitleSync.isPlaceholder("Deleted thread 1"))
        XCTAssertFalse(TitleSync.isPlaceholder("Parent thread 2"))
        XCTAssertFalse(TitleSync.isPlaceholder("Debug thread 2"))
        XCTAssertFalse(TitleSync.isPlaceholder("查询当前模型身份"))
        XCTAssertEqual(
            TitleSync.threadID(environment: [TitleSync.threadEnvironmentKey: " from-env "], params: nil),
            "from-env"
        )
        XCTAssertEqual(
            TitleSync.threadID(environment: [TitleSync.threadEnvironmentKey: "env"], params: ["threadId": " param "]),
            "param"
        )
        XCTAssertEqual(
            TitleSync.threadID(environment: [:], params: ["_meta": ["threadId": "meta"]]),
            "meta"
        )
        let mcp: [String: Any] = [
            "mcpServers": [
                ["name": "t3-code", "env": [["name": "T3CODE_THREAD_ID", "value": " mcp "]]],
            ],
        ]
        XCTAssertEqual(TitleSync.threadID(environment: [:], params: mcp), "mcp")
        XCTAssertEqual(
            TitleSync.databasePath(environment: [TitleSync.databaseEnvironmentKey: "/tmp/fixture.sqlite"], homeDirectory: "/Users/me"),
            "/tmp/fixture.sqlite"
        )
        XCTAssertEqual(
            TitleSync.databasePath(environment: [TitleSync.homeEnvironmentKey: "/custom/t3"], homeDirectory: "/Users/me"),
            "/custom/t3/userdata/statev2.sqlite"
        )
        XCTAssertEqual(
            TitleSync.databasePath(environment: [:], homeDirectory: "/Users/me"),
            "/Users/me/.t3/userdata/statev2.sqlite"
        )

        let first = TitleSync.step(
            prefix: prefix,
            pushed: nil,
            read: .title("查询当前模型身份"),
            prompt: wrapped,
            lastSyncedTitle: "",
            rechecksLeft: 2
        )
        XCTAssertEqual(first, .rename("[T3] 查询当前模型身份", source: "t3"))
        let same = TitleSync.step(
            prefix: prefix,
            pushed: nil,
            read: .title("查询当前模型身份"),
            prompt: "第二轮",
            lastSyncedTitle: "[T3] 查询当前模型身份",
            rechecksLeft: 2
        )
        XCTAssertEqual(same, .skip("unchanged"))
        let renamed = TitleSync.step(
            prefix: prefix,
            pushed: nil,
            read: .title("用户改名"),
            prompt: "第三轮",
            lastSyncedTitle: "[T3] 查询当前模型身份",
            rechecksLeft: 2
        )
        XCTAssertEqual(renamed, .rename("[T3] 用户改名", source: "t3"))
        XCTAssertEqual(
            TitleSync.step(prefix: prefix, pushed: nil, read: .placeholder, prompt: wrapped, lastSyncedTitle: "", rechecksLeft: 2),
            .recheck
        )
        XCTAssertEqual(
            TitleSync.step(prefix: prefix, pushed: nil, read: .placeholder, prompt: wrapped, lastSyncedTitle: "", rechecksLeft: 1),
            .recheck
        )
        XCTAssertEqual(
            TitleSync.step(prefix: prefix, pushed: nil, read: .placeholder, prompt: wrapped, lastSyncedTitle: "", rechecksLeft: 0),
            .rename("[T3] 查询当前模型身份", source: "prompt")
        )
        XCTAssertEqual(
            TitleSync.step(
                prefix: prefix,
                pushed: nil,
                read: .placeholder,
                prompt: wrapped,
                lastSyncedTitle: "[T3] 查询当前模型身份",
                rechecksLeft: 0
            ),
            .skip("placeholder")
        )
        XCTAssertEqual(
            TitleSync.step(prefix: prefix, pushed: nil, read: .unavailable, prompt: wrapped, lastSyncedTitle: "", rechecksLeft: 0),
            .rename("[T3] 查询当前模型身份", source: "prompt")
        )
        XCTAssertEqual(
            TitleSync.step(
                prefix: prefix,
                pushed: "协议标题",
                read: .title("查询当前模型身份"),
                prompt: wrapped,
                lastSyncedTitle: "",
                rechecksLeft: 0
            ),
            .rename("[T3] 协议标题", source: "protocol")
        )
        XCTAssertEqual(
            TitleSync.step(prefix: .disabled, pushed: nil, read: .title("查询当前模型身份"), prompt: wrapped, lastSyncedTitle: "", rechecksLeft: 2),
            .skip("disabled")
        )
        XCTAssertEqual(TitleSync.placeholderRetryDelay, 2)
        XCTAssertEqual(TitleSync.maxPlaceholderRechecks, 2)
    }

    func testTitleSyncSkipsARepeatedPrefix() {
        let prefix = TitlePrefix.Choice.text("[T3] ")
        XCTAssertEqual(
            TitleSync.step(
                prefix: prefix,
                pushed: nil,
                read: .title("[T3] 用户改名"),
                prompt: "第三轮",
                lastSyncedTitle: "[T3] 查询当前模型身份",
                rechecksLeft: 2
            ),
            .rename("[T3] 用户改名", source: "t3")
        )
        XCTAssertEqual(
            TitleSync.step(
                prefix: prefix,
                pushed: nil,
                read: .title("[t3] 用户改名"),
                prompt: "第三轮",
                lastSyncedTitle: "",
                rechecksLeft: 2
            ),
            .rename("[t3] 用户改名", source: "t3")
        )
        XCTAssertEqual(
            TitleSync.step(
                prefix: .text("[T3]"),
                pushed: nil,
                read: .title("[T3] 用户改名"),
                prompt: "第三轮",
                lastSyncedTitle: "",
                rechecksLeft: 2
            ),
            .rename("[T3] 用户改名", source: "t3")
        )
        XCTAssertEqual(
            TitleSync.step(
                prefix: prefix,
                pushed: "[T3] 协议标题",
                read: .unavailable,
                prompt: "协议标题",
                lastSyncedTitle: "",
                rechecksLeft: 0
            ),
            .rename("[T3] 协议标题", source: "protocol")
        )
        XCTAssertEqual(
            TitleSync.step(
                prefix: prefix,
                pushed: nil,
                read: .title("[T3] 查询当前模型身份"),
                prompt: "第二轮",
                lastSyncedTitle: "[T3] 查询当前模型身份",
                rechecksLeft: 2
            ),
            .skip("unchanged")
        )
    }

    func testTitleSyncRetriesABusyRead() {
        let prefix = TitlePrefix.Choice.text("[T3] ")
        let wrapped = """
        <user_request>
        查询当前模型身份
        </user_request>
        """
        XCTAssertEqual(
            TitleSync.step(prefix: prefix, pushed: nil, read: .busy, prompt: wrapped, lastSyncedTitle: "", rechecksLeft: 2),
            .recheck
        )
        XCTAssertEqual(
            TitleSync.step(prefix: prefix, pushed: nil, read: .busy, prompt: wrapped, lastSyncedTitle: "", rechecksLeft: 1),
            .recheck
        )
        XCTAssertEqual(
            TitleSync.step(prefix: prefix, pushed: nil, read: .busy, prompt: wrapped, lastSyncedTitle: "", rechecksLeft: 0),
            .rename("[T3] 查询当前模型身份", source: "prompt")
        )
        XCTAssertEqual(
            TitleSync.step(
                prefix: prefix,
                pushed: nil,
                read: .busy,
                prompt: wrapped,
                lastSyncedTitle: "[T3] 查询当前模型身份",
                rechecksLeft: 0
            ),
            .skip("busy")
        )
        XCTAssertEqual(
            TitleSync.step(prefix: prefix, pushed: nil, read: .unavailable, prompt: wrapped, lastSyncedTitle: "", rechecksLeft: 2),
            .rename("[T3] 查询当前模型身份", source: "prompt")
        )
    }

    func testT3ThreadTitleStoreReadsFixture() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("t3-title-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        let sql = """
        CREATE TABLE orchestration_v2_projection_threads (thread_id TEXT PRIMARY KEY, title TEXT NOT NULL);
        INSERT INTO orchestration_v2_projection_threads VALUES ('thread-real', '查询当前模型身份');
        INSERT INTO orchestration_v2_projection_threads VALUES ('thread-new', 'New thread');
        INSERT INTO orchestration_v2_projection_threads VALUES ('thread-blank', '   ');
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        XCTAssertTrue(T3ThreadTitleStore.uri(for: url.path).contains("mode=ro"))
        XCTAssertEqual(T3ThreadTitleStore.read(threadID: "thread-real", databasePath: url.path), .title("查询当前模型身份"))
        XCTAssertEqual(T3ThreadTitleStore.read(threadID: "thread-new", databasePath: url.path), .placeholder)
        XCTAssertEqual(T3ThreadTitleStore.read(threadID: "thread-blank", databasePath: url.path), .placeholder)
        XCTAssertEqual(T3ThreadTitleStore.read(threadID: "missing", databasePath: url.path), .unavailable)
        XCTAssertEqual(T3ThreadTitleStore.read(threadID: "", databasePath: url.path), .unavailable)
        XCTAssertTrue(T3ThreadTitleStore.rejectsWrites(databasePath: url.path))
        let empty = FileManager.default.temporaryDirectory.appendingPathComponent("t3-empty-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: empty) }
        XCTAssertEqual(sqlite3_open(empty.path, &db), SQLITE_OK)
        sqlite3_close(db)
        XCTAssertEqual(T3ThreadTitleStore.read(threadID: "thread-real", databasePath: empty.path), .unavailable)
        let missing = url.deletingLastPathComponent().appendingPathComponent("t3-missing-\(UUID().uuidString).sqlite")
        XCTAssertEqual(T3ThreadTitleStore.read(threadID: "thread-real", databasePath: missing.path), .unavailable)
    }

    func testT3ThreadTitleStoreReportsABusyDatabase() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("t3-busy-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        var writer: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &writer), SQLITE_OK)
        defer { sqlite3_close(writer) }
        let sql = """
        PRAGMA journal_mode = DELETE;
        CREATE TABLE orchestration_v2_projection_threads (thread_id TEXT PRIMARY KEY, title TEXT NOT NULL);
        INSERT INTO orchestration_v2_projection_threads VALUES ('thread-real', '查询当前模型身份');
        BEGIN EXCLUSIVE;
        """
        XCTAssertEqual(sqlite3_exec(writer, sql, nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(T3ThreadTitleStore.read(threadID: "thread-real", databasePath: url.path), .busy)
        XCTAssertEqual(sqlite3_exec(writer, "COMMIT;", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(T3ThreadTitleStore.read(threadID: "thread-real", databasePath: url.path), .title("查询当前模型身份"))
    }

    func testTailIndicesAndNodeApprovalExtraction() {
        // Out-of-order minY simulates SwiftUI virtualized/recycled AXRows.
        let ys: [CGFloat?] = [300, 100, 500, 200, 400]
        XCTAssertEqual(MessageExtractor.tailIndices(ys: ys, limit: 3), [0, 4, 2])
        XCTAssertEqual(MessageExtractor.tailIndices(ys: [10, 20], limit: 4), [0, 1])
        XCTAssertEqual(MessageExtractor.tailIndices(ys: [], limit: 4), [])
        // Strict weak ordering regression: mixed nil/NaN and 0.4-step jitter must not cycle or trap.
        XCTAssertEqual(MessageExtractor.tailIndices(ys: [100, nil, 50], limit: 2), [2, 0])
        XCTAssertEqual(MessageExtractor.tailIndices(ys: [10.4, 10.0, 9.6, .nan, nil], limit: 3), [0, 1, 2])
        XCTAssertEqual(MessageExtractor.tailIndices(ys: [10.6, 10.0, 9.4, .nan, nil], limit: 3), [2, 1, 0])
        let jitter: [CGFloat?] = (0..<40).map { idx in
            idx % 5 == 0 ? nil : CGFloat(idx % 7) * 0.4
        }
        let picked = MessageExtractor.tailIndices(ys: jitter, limit: 4)
        XCTAssertEqual(picked.count, 4)

        let card = MessageNode(role: "AXGroup", description: "Allow access to AI?", children: [
            MessageNode(role: "AXHeading", description: "Allow access to AI?"),
            MessageNode(role: "AXStaticText", value: "Allow Gemini to see and control AI to complete your task?"),
            MessageNode(role: "AXButton", identifier: "tab_stop_Cancel", description: "Cancel"),
            MessageNode(role: "AXButton", identifier: "tab_stop_Allow", description: "Allow"),
        ])
        let row = MessageNode(role: "AXRow", children: [
            MessageNode(role: "AXGroup", children: [card]),
        ])
        let extracted = MessageExtractor.extractApproval(from: row)
        XCTAssertEqual(extracted?.kind, "folder")
        XCTAssertEqual(extracted?.target, "AI")
        XCTAssertNil(MessageExtractor.extractApproval(from: MessageNode(role: "AXRow", children: [
            MessageNode(role: "AXStaticText", value: "plain answer"),
        ])))
    }

    func testCopyResponseFastFinishAndByteLag() {
        var engine = StreamingDiffEngine()
        let streaming = engine.push(StreamSample(
            text: "final answer",
            stopVisible: true,
            byteSize: 10,
            now: 0,
            hasCopyResponse: true
        ))
        XCTAssertFalse(streaming.finished)

        // Stop disappears and Copy response appears on the same frame text finalizes.
        let appeared = engine.push(StreamSample(
            text: "final answer!",
            stopVisible: false,
            byteSize: 10,
            now: 1.0,
            hasCopyResponse: true
        ))
        XCTAssertEqual(appeared.delta, "!")
        XCTAssertFalse(appeared.finished)

        // Even if SQLite ZBYTESIZE flushes slightly later (10 -> 24), fastCopy finishes after 120ms.
        let finished = engine.push(StreamSample(
            text: "final answer!",
            stopVisible: false,
            byteSize: 24,
            now: 1.13,
            hasCopyResponse: true
        ))
        XCTAssertTrue(finished.finished)

        // Without hasCopyResponse, ZBYTESIZE change still resets the 500ms fallback timer.
        var fallback = StreamingDiffEngine()
        _ = fallback.push(StreamSample(text: "hello", stopVisible: false, byteSize: 5, now: 0, hasCopyResponse: false))
        let lag = fallback.push(StreamSample(text: "hello", stopVisible: false, byteSize: 12, now: 0.4, hasCopyResponse: false))
        XCTAssertFalse(lag.finished)
    }

    func testFollowUpGateNewRowIdentity() {
        let baseline = TurnBaseline(
            answerText: "pong",
            thoughtText: "",
            rowCount: 10,
            assistantIndex: 5,
            assistantByteSize: 4,
            copyRowCount: 2
        )
        var gate = FollowUpGate()
        // Same row while generating: stay blocked.
        let whileStop = gate.observe(baseline: baseline, sample: FollowUpSample(
            answerText: "pong",
            thoughtText: "",
            rowCount: 10,
            assistantIndex: 6,
            assistantByteSize: 4,
            stopVisible: true,
            hasCopyResponse: true,
            copyRowCount: 2,
            isNewRow: true
        ))
        XCTAssertEqual(whileStop.markdown, "")
        XCTAssertTrue(whileStop.blocksFinish)

        // Tail-only mode keeps copyRowCount constant (window of 4 rows), but isNewRow confirms a fresh row.
        let freshSameText = gate.observe(baseline: baseline, sample: FollowUpSample(
            answerText: "pong",
            thoughtText: "",
            rowCount: 10,
            assistantIndex: 6,
            assistantByteSize: 4,
            stopVisible: false,
            hasCopyResponse: true,
            copyRowCount: 2,
            isNewRow: true
        ))
        XCTAssertEqual(freshSameText.markdown, "pong")
        XCTAssertFalse(freshSameText.blocksFinish)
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
        let monitor = AXEventMonitor()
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

    func testUniqueAuthorizedMountValidation() {
        XCTAssertFalse(LiveGeminiAXDriver.isUniqueAuthorizedMount("/Personal/app", folders: []))
        XCTAssertFalse(LiveGeminiAXDriver.isUniqueAuthorizedMount("/Personal/app", folders: ["/Work/app"]))
        XCTAssertFalse(LiveGeminiAXDriver.isUniqueAuthorizedMount(
            "/Personal/app",
            folders: ["/Work/app", "/Personal/app"]
        ))
        XCTAssertTrue(LiveGeminiAXDriver.isUniqueAuthorizedMount(
            "/Personal/app",
            folders: ["/Work/other", "/Personal/app"]
        ))
        XCTAssertFalse(LiveGeminiAXDriver.isUniqueAuthorizedMount("", folders: ["/Personal/app"]))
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

    func testUserPromptRowsAreExcludedFromLatestAssistant() {
        let t3Submitted = """
        <t3_code_instructions>
        ## T3 Code interaction mode: Default
        Use `preview_*` when asked.
        </t3_code_instructions>

        <pull_request_linking>
        PR <full URL>, head <SHA>, checks and reviews <state>
        </pull_request_linking>

        请你帮我检查一下最近的改动
        """
        // Gemini renders Markdown and strips angle-bracket placeholders in the user bubble.
        let t3Rendered = """
        <t3_code_instructions>
        T3 Code interaction mode: Default
        Use preview_* when asked.
        </t3_code_instructions>

        <pull_request_linking>
        PR , head , checks and reviews
        </pull_request_linking>

        请你帮我检查一下最近的改动
        """
        // When a long follow-up prompt pushes the previous Copy response row out of the
        // virtualized tail, latestAssistant must return empty instead of emitting the prompt.
        let envelopeOnly = MessageExtractor.latestAssistant([
            (y: 420, part: ExtractedTurn(
                thoughtText: "",
                answerText: t3Rendered,
                hasCopyResponse: false,
                hasStopButton: false
            )),
        ])
        XCTAssertEqual(envelopeOnly.answerText, "")
        XCTAssertEqual(envelopeOnly.thoughtText, "")
        XCTAssertTrue(MessageExtractor.matchesSubmittedPrompt(t3Rendered, prompt: t3Submitted))

        // Plain user prompts without T3 wrappers are filtered via ignoredPrompts.
        let plainPrompt = "## 请检查\n- `AcpServer.swift` 的改动"
        let plainRendered = "请检查\n• AcpServer.swift 的改动"
        let plainFiltered = MessageExtractor.latestAssistant([
            (y: 500, part: ExtractedTurn(
                thoughtText: "",
                answerText: plainRendered,
                hasCopyResponse: false,
                hasStopButton: false
            )),
        ], ignoredPrompts: [plainPrompt])
        XCTAssertEqual(plainFiltered.answerText, "")

        // An identical assistant reply WITH Copy response is never filtered out.
        let pongReply = MessageExtractor.latestAssistant([
            (y: 100, part: ExtractedTurn(
                thoughtText: "",
                answerText: "pong",
                hasCopyResponse: false,
                hasStopButton: false
            )),
            (y: 220, part: ExtractedTurn(
                thoughtText: "",
                answerText: "pong",
                hasCopyResponse: true,
                hasStopButton: false
            )),
        ], ignoredPrompts: ["pong"])
        XCTAssertEqual(pongReply.answerText, "pong")
        XCTAssertTrue(pongReply.hasCopyResponse)

        // An active thinking assistant row below a prior Copy response row is preferred,
        // while the user prompt row between them is ignored.
        let activeThinking = MessageExtractor.latestAssistant([
            (y: 100, part: ExtractedTurn(
                thoughtText: "old thought",
                answerText: "Turn 1 reply",
                hasCopyResponse: true,
                hasStopButton: false
            )),
            (y: 250, part: ExtractedTurn(
                thoughtText: "",
                answerText: plainRendered,
                hasCopyResponse: false,
                hasStopButton: false
            )),
            (y: 400, part: ExtractedTurn(
                thoughtText: "Inspecting AcpServer.swift",
                answerText: "",
                hasCopyResponse: false,
                hasStopButton: false
            )),
        ], ignoredPrompts: [plainPrompt])
        XCTAssertEqual(activeThinking.thoughtText, "Inspecting AcpServer.swift")
        XCTAssertEqual(activeThinking.answerText, "")

        // Auxiliary copy buttons (Copy / Copy table / 复制) must not set hasCopyResponse
        // or leak into thoughtText; only Copy response / 复制回复 / non-auxiliary copy-button do.
        let tableCopyOnly = MessageExtractor.extract(MessageNode(role: "AXGroup", children: [
            MessageNode(role: "AXStaticText", value: "Some user text"),
            MessageNode(role: "AXButton", identifier: "copy-button", description: "Copy table"),
            MessageNode(role: "AXButton", identifier: "code-widget-copy-button", description: "Copy"),
            MessageNode(role: "AXButton", description: "复制"),
        ]), stopVisible: false)
        XCTAssertFalse(tableCopyOnly.hasCopyResponse)
        XCTAssertEqual(tableCopyOnly.thoughtText, "")

        let chineseCopyResponse = MessageExtractor.extract(MessageNode(role: "AXGroup", children: [
            MessageNode(role: "AXStaticText", value: "助手回复"),
            MessageNode(role: "AXButton", description: "复制回复"),
        ]), stopVisible: false)
        XCTAssertTrue(chineseCopyResponse.hasCopyResponse)
        XCTAssertEqual(chineseCopyResponse.answerText, "助手回复")
    }
}

private final class RecordingTransport: AcpTransport {
    private let lock = NSLock()
    private var responses: [String: [String: Any]] = [:]
    private var updates: [[String: Any]] = []
    private let signal = DispatchSemaphore(value: 0)

    func readMessage() -> [String: Any]? { nil }

    func deliverIfResponse(_ message: [String: Any]) -> Bool { false }

    func respond(id: Any, result: Any) {
        lock.lock()
        responses[JsonRpcTransport.idKey(id)] = ["id": id, "result": result]
        lock.unlock()
        signal.signal()
    }

    func respondError(id: Any, code: Int, message: String) {
        lock.lock()
        responses[JsonRpcTransport.idKey(id)] = ["id": id, "error": ["code": code, "message": message]]
        lock.unlock()
        signal.signal()
    }

    func notify(method: String, params: [String: Any]) {
        lock.lock()
        updates.append(["method": method, "params": params])
        lock.unlock()
    }

    func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval) -> [String: Any]? {
        nil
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
}
