import Foundation
import SQLite3

final class TitleSyncTests {
    func runAll() throws {
        testTitlePrefixDetectsClientAndEnv()
        testTitleCleaningAndIdempotentPrefix()
        testTitlePrefixSticksAcrossTurns()
        testMockRenameRecordsTheTitle()
        testTitleSyncDetectsChanges()
        testTitleSyncSkipsARepeatedPrefix()
        testTitleSyncRetriesABusyRead()
        try testT3ThreadTitleStoreReadsFixture()
        try testT3ThreadTitleStoreReportsABusyDatabase()
        try testT3TitleFileWatcherDetectsCreateAndUpdate()
        try testSessionCloseReleasesDriverAndTitleState()
        try testTitleSyncRunsDuringStreamingAndOnCancel()
        try testCloseAndResumeCannotReuseAStaleRenameEpoch()
        try testCloseDuringTurnDefersReleaseAndSkipsTitleSync()
        try testExplicitTitleIsNotClobberedByTurnCompletion()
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

    func testT3TitleFileWatcherDetectsCreateAndUpdate() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("t3-watch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("statev2.sqlite")
        let watcher = T3TitleFileWatcher(debounceDelay: 0.05)
        defer { watcher.stop() }

        let created = DispatchSemaphore(value: 0)
        let updated = DispatchSemaphore(value: 0)
        var hits = 0
        let lock = NSLock()
        watcher.watch(databasePath: url.path) {
            let title = T3ThreadTitleStore.read(threadID: "thread-watch", databasePath: url.path)
            lock.lock()
            defer { lock.unlock() }
            if title == .title("初始标题") && hits == 0 {
                hits = 1
                created.signal()
            } else if title == .title("新标题") && hits == 1 {
                hits = 2
                updated.signal()
            }
        }

        // Wait briefly so the directory watch is armed before creating the SQLite file.
        Thread.sleep(forTimeInterval: 0.1)
        func writeTitle(_ value: String) {
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
            defer { sqlite3_close(db) }
            let sql = """
            PRAGMA journal_mode = DELETE;
            CREATE TABLE IF NOT EXISTS orchestration_v2_projection_threads (thread_id TEXT PRIMARY KEY, title TEXT NOT NULL);
            INSERT INTO orchestration_v2_projection_threads (thread_id, title)
            VALUES ('thread-watch', '\(value)')
            ON CONFLICT(thread_id) DO UPDATE SET title = excluded.title;
            """
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        }

        writeTitle("初始标题")
        XCTAssertEqual(created.wait(timeout: .now() + 3.0), .success)
        writeTitle("新标题")
        XCTAssertEqual(updated.wait(timeout: .now() + 3.0), .success)
    }

    func testSessionCloseReleasesDriverAndTitleState() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("session-close-\(UUID().uuidString)")
        let t3Home = root.appendingPathComponent("t3home")
        let userdata = t3Home.appendingPathComponent("userdata")
        let scratchCwd = t3Home.appendingPathComponent("scratch/2026-12-19-close")
        try FileManager.default.createDirectory(at: userdata, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: scratchCwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let dbURL = userdata.appendingPathComponent("statev2.sqlite")
        let plist = root.appendingPathComponent("empty.plist")
        XCTAssertTrue(NSDictionary().write(toFile: plist.path, atomically: true))

        func writeT3Title(_ title: String) {
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
            defer { sqlite3_close(db) }
            sqlite3_busy_timeout(db, 2000)
            let sql = """
            PRAGMA journal_mode = DELETE;
            CREATE TABLE IF NOT EXISTS orchestration_v2_projection_threads (thread_id TEXT PRIMARY KEY, title TEXT NOT NULL);
            INSERT INTO orchestration_v2_projection_threads (thread_id, title)
            VALUES ('thread-close', '\(title)')
            ON CONFLICT(thread_id) DO UPDATE SET title = excluded.title;
            """
            let rc = sqlite3_exec(db, sql, nil, nil, nil)
            XCTAssertEqual(rc, SQLITE_OK, String(cString: sqlite3_errmsg(db)))
        }

        final class CloseTrackingDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.02
            private let lock = NSLock()
            private var renames: [String] = []
            private var released: [String] = []
            private var blockRename = false
            let renameStarted = DispatchSemaphore(value: 0)
            let renameRelease = DispatchSemaphore(value: 0)

            func setBlockRename(_ value: Bool) {
                lock.lock()
                blockRename = value
                lock.unlock()
            }

            func recordedRenames() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return renames
            }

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
            func prepareSession(existingChatUUID: String, mountDir: String, model: String) -> SessionPreparationResult {
                SessionPreparationResult(availableModels: ["Neon"], currentModel: "Neon")
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult { .success }
            func stopConversation(chatUUID: String) -> Bool { true }
            func renameConversation(chatUUID: String, title: String) -> Bool {
                lock.lock()
                let shouldBlock = blockRename
                lock.unlock()
                if shouldBlock {
                    renameStarted.signal()
                    _ = renameRelease.wait(timeout: .now() + 5)
                }
                lock.lock()
                renames.append(title)
                lock.unlock()
                return true
            }
            func renameFailure() -> String { "" }
            func releaseSession(chatUUID: String) {
                lock.lock()
                released.append(chatUUID)
                lock.unlock()
            }
        }

        writeT3Title("初始标题")
        withEnvironment([
            "T3CODE_HOME": t3Home.path,
            "GEMINI_TASK_ACP_PLIST": plist.path,
            "GEMINI_TASK_ACP_USER_ALIAS": "user9",
            "GEMINI_TASK_ACP_TITLE_PREFIX": "[T3] ",
            "GEMINI_TASK_ACP_PREWARM": "0",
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
                "params": ["cwd": scratchCwd.path, "threadId": "thread-close", "mcpServers": []],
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

            let synced = Date().addingTimeInterval(3.0)
            while Date() < synced && store.get(sessionId)?.lastSyncedTitle != "[T3] 初始标题" {
                usleep(20_000)
            }
            XCTAssertEqual(store.get(sessionId)?.lastSyncedTitle, "[T3] 初始标题")
            XCTAssertEqual(driver.recordedRenames(), ["[T3] 初始标题"])

            // Let any duplicate end_turn title read finish closing its connection before
            // this process writes the T3 database again.
            Thread.sleep(forTimeInterval: 0.4)
            driver.setBlockRename(true)
            writeT3Title("关闭前标题")
            XCTAssertEqual(driver.renameStarted.wait(timeout: .now() + 3.0), .success)
            XCTAssertTrue(server.hasTitleSyncState(sessionId))

            server.handle([
                "jsonrpc": "2.0",
                "id": 4,
                "method": "session/close",
                "params": ["sessionId": sessionId],
            ])
            XCTAssertNil(transport.response(id: 4)?["error"])
            XCTAssertEqual(driver.releasedSessions(), ["chat-close-1"])
            XCTAssertFalse(server.hasTitleSyncState(sessionId))

            driver.renameRelease.signal()
            Thread.sleep(forTimeInterval: 0.25)
            XCTAssertEqual(store.get(sessionId)?.lastSyncedTitle, "[T3] 初始标题")
        }
    }

    func testTitleSyncRunsDuringStreamingAndOnCancel() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("t3-stream-rename-\(UUID().uuidString)")
        let t3Home = root.appendingPathComponent("t3home")
        let userdata = t3Home.appendingPathComponent("userdata")
        let scratchCwd = t3Home.appendingPathComponent("scratch/2026-12-19-rename")
        try FileManager.default.createDirectory(at: userdata, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: scratchCwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let dbURL = userdata.appendingPathComponent("statev2.sqlite")
        let plist = root.appendingPathComponent("empty.plist")
        XCTAssertTrue(NSDictionary().write(toFile: plist.path, atomically: true))

        func writeT3Title(threadID: String, title: String) {
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
            defer { sqlite3_close(db) }
            let sql = """
            PRAGMA journal_mode = DELETE;
            CREATE TABLE IF NOT EXISTS orchestration_v2_projection_threads (thread_id TEXT PRIMARY KEY, title TEXT NOT NULL);
            INSERT INTO orchestration_v2_projection_threads (thread_id, title)
            VALUES ('\(threadID)', '\(title)')
            ON CONFLICT(thread_id) DO UPDATE SET title = excluded.title;
            """
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        }

        final class StreamingTitleDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.02
            private let lock = NSLock()
            private var renames: [String] = []
            private var failNextRename = false
            let submitted = DispatchSemaphore(value: 0)
            let renamed = DispatchSemaphore(value: 0)

            func setFailNextRename(_ value: Bool) {
                lock.lock()
                failNextRename = value
                lock.unlock()
            }

            func recordedRenames() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return renames
            }

            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }
            func availableModels() -> [String] { ["Neon"] }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                submitted.signal()
                return existingChatUUID.isEmpty ? "chat-stream-1" : existingChatUUID
            }
            func observation(chatUUID: String) -> TurnObservation {
                TurnObservation(markdown: "streaming...", stopVisible: true, byteSize: 12, replyFromDB: true, dbCompletion: .streaming)
            }
            func endObservation() {}
            func prepareSession(existingChatUUID: String, mountDir: String, model: String) -> SessionPreparationResult {
                SessionPreparationResult(availableModels: ["Neon"], currentModel: "Neon")
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult { .success }
            func stopConversation(chatUUID: String) -> Bool { true }
            func renameConversation(chatUUID: String, title: String) -> Bool {
                lock.lock()
                let shouldFail = failNextRename
                failNextRename = false
                if !shouldFail {
                    renames.append(title)
                }
                lock.unlock()
                if !shouldFail {
                    renamed.signal()
                }
                return !shouldFail
            }
            func renameFailure() -> String { "simulated" }
        }

        let threadID = "thread-stream-rename"
        writeT3Title(threadID: threadID, title: "New thread")

        withEnvironment([
            "T3CODE_HOME": t3Home.path,
            "T3CODE_THREAD_ID": threadID,
            "GEMINI_TASK_ACP_PLIST": plist.path,
            "GEMINI_TASK_ACP_USER_ALIAS": "user9",
            "GEMINI_TASK_ACP_TITLE_PREFIX": "[T3] ",
            "GEMINI_TASK_ACP_PREWARM": "0",
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
        ]) {
            let driver = StreamingTitleDriver()
            let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
            let transport = RecordingTransport()
            let server = AcpSessionServer(driver: driver, sessions: store, mock: false, transport: transport)
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1, "clientInfo": ["name": "T3 Code"]]])
            server.handle(["jsonrpc": "2.0", "id": 2, "method": "session/new", "params": ["cwd": scratchCwd.path, "mcpServers": []]])
            let sessionId = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
            XCTAssertFalse(sessionId.isEmpty)

            // 1. Streaming rename runs immediately while stopVisible=true (no end_turn yet).
            server.handle([
                "jsonrpc": "2.0",
                "id": 3,
                "method": "session/prompt",
                "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "hello"]]],
            ])
            XCTAssertEqual(driver.submitted.wait(timeout: .now() + 2.0), .success)
            writeT3Title(threadID: threadID, title: "流式改名标题")
            XCTAssertEqual(driver.renamed.wait(timeout: .now() + 3.0), .success)
            XCTAssertEqual(driver.recordedRenames(), ["[T3] 流式改名标题"])
            XCTAssertNil(transport.response(id: 3))

            // 2. If a watcher rename fails during streaming, cancelling the turn still retries and applies it.
            driver.setFailNextRename(true)
            writeT3Title(threadID: threadID, title: "取消后补改")
            Thread.sleep(forTimeInterval: 0.4)
            XCTAssertEqual(driver.recordedRenames(), ["[T3] 流式改名标题"])

            server.handle(["jsonrpc": "2.0", "method": "session/cancel", "params": ["sessionId": sessionId]])
            let cancelled = transport.waitForResponse(id: 3, timeout: 3.0)
            XCTAssertEqual((cancelled?["result"] as? [String: Any])?["stopReason"] as? String, "cancelled")
            XCTAssertEqual(driver.renamed.wait(timeout: .now() + 3.0), .success)
            XCTAssertEqual(driver.recordedRenames(), ["[T3] 流式改名标题", "[T3] 取消后补改"])
        }
    }

    func testCloseAndResumeCannotReuseAStaleRenameEpoch() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("epoch-aba-\(UUID().uuidString)")
        let t3Home = root.appendingPathComponent("t3home")
        let scratchCwd = t3Home.appendingPathComponent("scratch/2026-12-19-aba")
        try FileManager.default.createDirectory(at: scratchCwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let dbURL = t3Home.appendingPathComponent("userdata/statev2.sqlite")
        try FileManager.default.createDirectory(at: dbURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let plist = root.appendingPathComponent("empty.plist")
        XCTAssertTrue(NSDictionary().write(toFile: plist.path, atomically: true))

        func writeTitle(_ title: String) {
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
            defer { sqlite3_close(db) }
            let sql = """
            CREATE TABLE IF NOT EXISTS orchestration_v2_projection_threads (thread_id TEXT PRIMARY KEY, title TEXT NOT NULL);
            INSERT INTO orchestration_v2_projection_threads (thread_id, title)
            VALUES ('thread-aba', '\(title)')
            ON CONFLICT(thread_id) DO UPDATE SET title = excluded.title;
            """
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        }

        final class GateDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.02
            private let lock = NSLock()
            private var calls = 0
            private var renames: [String] = []
            let firstEntered = DispatchSemaphore(value: 0)
            let firstRelease = DispatchSemaphore(value: 0)

            func recordedRenames() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return renames
            }

            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                existingChatUUID.isEmpty ? "chat-aba" : existingChatUUID
            }
            func observation(chatUUID: String) -> TurnObservation {
                TurnObservation(markdown: "done", stopVisible: false, byteSize: 4, replyFromDB: true, dbCompletion: .complete)
            }
            func prepareSession(existingChatUUID: String, mountDir: String, model: String) -> SessionPreparationResult {
                SessionPreparationResult(availableModels: ["Neon"], currentModel: "Neon")
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult { .success }
            func stopConversation(chatUUID: String) -> Bool { true }
            func renameConversation(chatUUID: String, title: String) -> Bool {
                lock.lock()
                let index = calls
                calls += 1
                lock.unlock()
                if index == 0 {
                    firstEntered.signal()
                    _ = firstRelease.wait(timeout: .now() + 5)
                }
                lock.lock()
                renames.append(title)
                lock.unlock()
                return true
            }
            func renameFailure() -> String { "" }
            func releaseSession(chatUUID: String) {}
        }

        writeTitle("ABA初始")
        withEnvironment([
            "T3CODE_HOME": t3Home.path,
            "GEMINI_TASK_ACP_PLIST": plist.path,
            "GEMINI_TASK_ACP_USER_ALIAS": "user9",
            "GEMINI_TASK_ACP_TITLE_PREFIX": "[T3] ",
            "GEMINI_TASK_ACP_PREWARM": "0",
        ], clearing: ["GEMINI_TASK_ACP_T3_STATE_DB", "GEMINI_TASK_ACP_CLIENT_ADAPTER"]) {
            let driver = GateDriver()
            let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
            let transport = RecordingTransport()
            let server = AcpSessionServer(driver: driver, sessions: store, mock: false, transport: transport)
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1, "clientInfo": ["name": "T3 Code"]]])
            server.handle([
                "jsonrpc": "2.0",
                "id": 2,
                "method": "session/new",
                "params": ["cwd": scratchCwd.path, "threadId": "thread-aba", "mcpServers": []],
            ])
            let sessionId = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
            XCTAssertFalse(sessionId.isEmpty)
            server.handle([
                "jsonrpc": "2.0",
                "id": 3,
                "method": "session/prompt",
                "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "hello"]]],
            ])
            let finished = transport.waitForResponse(id: 3, timeout: 3)
            XCTAssertEqual((finished?["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")
            XCTAssertEqual(driver.firstEntered.wait(timeout: .now() + 3), .success)

            server.handle(["jsonrpc": "2.0", "id": 4, "method": "session/close", "params": ["sessionId": sessionId]])
            XCTAssertNil(transport.response(id: 4)?["error"])
            XCTAssertFalse(server.hasTitleSyncState(sessionId))
            server.handle(["jsonrpc": "2.0", "id": 5, "method": "session/resume", "params": ["sessionId": sessionId, "cwd": scratchCwd.path]])
            XCTAssertNil(transport.response(id: 5)?["error"])
            server.handle([
                "jsonrpc": "2.0",
                "id": 6,
                "method": "session/set_title",
                "params": ["sessionId": sessionId, "title": "恢复后标题"],
            ])
            // The in-flight post-turn rename holds the serial rename queue.
            // Releasing it lets the stale rename observe the new epoch, then the explicit rename runs.
            driver.firstRelease.signal()
            let renamed = Date().addingTimeInterval(3)
            while Date() < renamed && store.get(sessionId)?.lastSyncedTitle != "[T3] 恢复后标题" {
                usleep(20_000)
            }
            XCTAssertEqual(store.get(sessionId)?.lastSyncedTitle, "[T3] 恢复后标题")
            Thread.sleep(forTimeInterval: 0.4)
            XCTAssertEqual(store.get(sessionId)?.lastSyncedTitle, "[T3] 恢复后标题")
            XCTAssertTrue(driver.recordedRenames().contains("[T3] 恢复后标题"))
        }
    }

    func testCloseDuringTurnDefersReleaseAndSkipsTitleSync() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("close-during-turn-\(UUID().uuidString)")
        let t3Home = root.appendingPathComponent("t3home")
        let scratchCwd = t3Home.appendingPathComponent("scratch/2026-12-19-hold")
        try FileManager.default.createDirectory(at: scratchCwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let dbURL = t3Home.appendingPathComponent("userdata/statev2.sqlite")
        try FileManager.default.createDirectory(at: dbURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let plist = root.appendingPathComponent("empty.plist")
        XCTAssertTrue(NSDictionary().write(toFile: plist.path, atomically: true))

        func writeTitle(_ title: String) {
            var lastCode: Int32 = SQLITE_ERROR
            for _ in 0..<8 {
                var db: OpaquePointer?
                let openCode = sqlite3_open(dbURL.path, &db)
                if openCode != SQLITE_OK {
                    lastCode = openCode
                    sqlite3_close(db)
                    usleep(20_000)
                    continue
                }
                let sql = """
                CREATE TABLE IF NOT EXISTS orchestration_v2_projection_threads (thread_id TEXT PRIMARY KEY, title TEXT NOT NULL);
                INSERT INTO orchestration_v2_projection_threads (thread_id, title)
                VALUES ('thread-hold', '\(title)')
                ON CONFLICT(thread_id) DO UPDATE SET title = excluded.title;
                """
                lastCode = sqlite3_exec(db, sql, nil, nil, nil)
                sqlite3_close(db)
                if lastCode == SQLITE_OK { return }
                usleep(20_000)
            }
            XCTAssertEqual(lastCode, SQLITE_OK)
        }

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
            func prepareSession(existingChatUUID: String, mountDir: String, model: String) -> SessionPreparationResult {
                SessionPreparationResult(availableModels: ["Neon"], currentModel: "Neon")
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult { .success }
            func stopConversation(chatUUID: String) -> Bool { true }
            func renameConversation(chatUUID: String, title: String) -> Bool { true }
            func renameFailure() -> String { "" }
            func releaseSession(chatUUID: String) {
                lock.lock()
                released.append(chatUUID)
                lock.unlock()
            }
        }

        writeTitle("New thread")
        withEnvironment([
            "T3CODE_HOME": t3Home.path,
            "GEMINI_TASK_ACP_PLIST": plist.path,
            "GEMINI_TASK_ACP_USER_ALIAS": "user9",
            "GEMINI_TASK_ACP_TITLE_PREFIX": "[T3] ",
            "GEMINI_TASK_ACP_PREWARM": "0",
        ], clearing: ["GEMINI_TASK_ACP_T3_STATE_DB", "GEMINI_TASK_ACP_CLIENT_ADAPTER"]) {
            let driver = HoldDriver()
            let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
            let transport = RecordingTransport()
            let server = AcpSessionServer(driver: driver, sessions: store, mock: false, transport: transport)
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1, "clientInfo": ["name": "T3 Code"]]])
            server.handle([
                "jsonrpc": "2.0",
                "id": 2,
                "method": "session/new",
                "params": ["cwd": scratchCwd.path, "threadId": "thread-hold", "mcpServers": []],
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
            XCTAssertNil(transport.response(id: 4)?["error"])
            XCTAssertEqual(driver.releasedSessions(), [])
            writeTitle("关闭后标题")
            driver.releaseObservation.signal()
            _ = transport.waitForResponse(id: 3, timeout: 3)
            let releasedDeadline = Date().addingTimeInterval(2)
            while Date() < releasedDeadline && driver.releasedSessions().isEmpty {
                usleep(20_000)
            }
            XCTAssertEqual(driver.releasedSessions(), ["chat-hold-1"])
            Thread.sleep(forTimeInterval: 0.7)
            XCTAssertEqual(store.get(sessionId)?.lastSyncedTitle ?? "", "")
        }
    }

    func testExplicitTitleIsNotClobberedByTurnCompletion() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("explicit-hold-\(UUID().uuidString)")
        let authorized = root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: authorized, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plist = root.appendingPathComponent("Gemini.plist")
        XCTAssertTrue((["test_connected_folders": [authorized.path]] as NSDictionary).write(toFile: plist.path, atomically: true))

        final class ExplicitHoldDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.02
            private let lock = NSLock()
            private var observed = false
            private var renames: [String] = []
            let sawObservation = DispatchSemaphore(value: 0)
            let releaseObservation = DispatchSemaphore(value: 0)
            let sawRename = DispatchSemaphore(value: 0)
            let releaseRename = DispatchSemaphore(value: 0)

            func recordedRenames() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return renames
            }

            func health() -> EnvironmentReport { EnvironmentReport() }
            func currentModelName() -> String? { "Neon" }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                existingChatUUID.isEmpty ? "chat-explicit" : existingChatUUID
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
            func prepareSession(existingChatUUID: String, mountDir: String, model: String) -> SessionPreparationResult {
                SessionPreparationResult(availableModels: ["Neon"], currentModel: "Neon")
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult { .success }
            func stopConversation(chatUUID: String) -> Bool { true }
            func renameConversation(chatUUID: String, title: String) -> Bool {
                sawRename.signal()
                _ = releaseRename.wait(timeout: .now() + 5)
                lock.lock()
                renames.append(title)
                lock.unlock()
                return true
            }
            func renameFailure() -> String { "" }
            func releaseSession(chatUUID: String) {}
        }

        withEnvironment([
            "GEMINI_TASK_ACP_PLIST": plist.path,
            "GEMINI_TASK_ACP_USER_ALIAS": "user9",
            "GEMINI_TASK_ACP_PREWARM": "0",
        ], clearing: [
            "T3CODE_THREAD_ID", "T3CODE_HOME", "GEMINI_TASK_ACP_T3_STATE_DB",
            "GEMINI_TASK_ACP_CLIENT_ADAPTER", "GEMINI_TASK_ACP_TITLE_PREFIX",
        ]) {
            let driver = ExplicitHoldDriver()
            let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
            let transport = RecordingTransport()
            let server = AcpSessionServer(driver: driver, sessions: store, mock: false, transport: transport)
            server.handle([
                "jsonrpc": "2.0", "id": 1, "method": "initialize",
                "params": ["protocolVersion": 1, "clientInfo": ["name": "zed", "title": "Zed"]],
            ])
            server.handle([
                "jsonrpc": "2.0", "id": 2, "method": "session/new",
                "params": ["cwd": authorized.path, "mcpServers": []],
            ])
            let sessionId = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
            XCTAssertFalse(sessionId.isEmpty)
            server.handle([
                "jsonrpc": "2.0", "id": 3, "method": "session/prompt",
                "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "hello"]]],
            ])
            XCTAssertEqual(driver.sawObservation.wait(timeout: .now() + 3), .success)
            server.handle([
                "jsonrpc": "2.0", "id": 4, "method": "session/set_title",
                "params": ["sessionId": sessionId, "title": "保持标题"],
            ])
            XCTAssertEqual(
                (transport.response(id: 4)?["result"] as? [String: Any])?["title"] as? String,
                "[Zed] 保持标题"
            )
            XCTAssertEqual(driver.sawRename.wait(timeout: .now() + 3), .success)
            driver.releaseObservation.signal()
            let finished = transport.waitForResponse(id: 3, timeout: 3)
            XCTAssertEqual((finished?["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")
            driver.releaseRename.signal()
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline && store.get(sessionId)?.lastSyncedTitle != "[Zed] 保持标题" {
                usleep(20_000)
            }
            XCTAssertEqual(store.get(sessionId)?.lastSyncedTitle, "[Zed] 保持标题")
            Thread.sleep(forTimeInterval: 0.4)
            XCTAssertEqual(store.get(sessionId)?.lastSyncedTitle, "[Zed] 保持标题")
            XCTAssertEqual(driver.recordedRenames(), ["[Zed] 保持标题"])
        }
    }
}
