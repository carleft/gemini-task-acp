import Foundation
import SQLite3

final class MVPTests {
    func runAll() throws {
        try testFolderBookmarkPicksDeepestParent()
        testFolderTestArrayRequiresCustomPlist()
        try testStoreQueries()
        testMessageFencesPreferClosedDescription()
        testDiffPrefixGlitchAndFinish()
        testPlaceholderWaitsForAnswer()
        testThoughtReplacementKeepsSteps()
        testFoldHeaderAndEndGate()
        try testSessionStoreRoundTrip()
        testStateDirPrefersNewPrefix()
        testNewEnvPrefixWins()
        testModelCatalogOrderAndOverride()
        testAcpNegotiationAndPromptText()
        testPermissionDecision()
        testToolCardLabels()
        testFolderCardsAndPermissionGate()
        testRunningStepsStayOutOfAnswer()
        testCatalogCardsWaitingAndNoise()
        testStaticAnswerAndCodeWidget()
        try testTurnLogRollsAndReplaces()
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
        var glued = ThoughtStream()
        XCTAssertEqual(
            glued.push("Checking project folders in the AI directory\nThinking it through\n尝试列出 AI 项目目录的内容"),
            "Checking project folders in the AI directory\n\nThinking it through\n\n尝试列出 AI 项目目录的内容"
        )
        XCTAssertTrue(stream.history.contains("Thinking it through"))
        XCTAssertTrue(stream.history.contains("列出 .t3 目录下的配置文件"))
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

    func testTurnLogRollsAndReplaces() throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("gemini-task-acp-log-\(UUID().uuidString).log").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        var log = TurnLog(environment: ["GEMINI_TASK_ACP_LOG": path])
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
}
