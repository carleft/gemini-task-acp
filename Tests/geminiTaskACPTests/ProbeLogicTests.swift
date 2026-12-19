import AppKit
import CoreGraphics
import Darwin
import Foundation
import SQLite3

final class ProbeLogicTests {
    func testSidebarSuffixStripsPrefix() {
        XCTAssertEqual(ProbeLogic.sidebarSuffix("sidebar.conversation.c_abc"), "c_abc")
        XCTAssertEqual(ProbeLogic.sidebarSuffix("sidebar.conversation."), "")
        XCTAssertEqual(ProbeLogic.sidebarSuffix("c_abc"), "c_abc")
    }

    func testPrefixDeltaAppendsOrResets() {
        let appended = ProbeLogic.prefixDelta(previous: "hello", current: "hello world")
        XCTAssertFalse(appended.reset)
        XCTAssertEqual(appended.appended, " world")
        let reset = ProbeLogic.prefixDelta(previous: "hello", current: "goodbye")
        XCTAssertTrue(reset.reset)
        XCTAssertEqual(reset.appended, "")
    }

    func testTextStatsCountFencesTablesAndIndent() {
        let text = """
        简介

        ```swift
        func answer() -> Int {
            return 1
        }
        ```

        | a | b |
        | --- | --- |
            indented
        """
        let stats = ProbeLogic.textStats(text)
        XCTAssertEqual(stats.fenceMarkers, 2)
        XCTAssertEqual(stats.closedFences, 1)
        XCTAssertEqual(stats.tableLines, 2)
        XCTAssertGreaterThan(stats.indentedLines, 0)
        XCTAssertGreaterThan(stats.lines, 8)
    }

    func testCopyClassification() {
        XCTAssertEqual(
            ProbeLogic.classifyCopyControl(identifier: "", title: "", description: "复制", help: ""),
            .message
        )
        XCTAssertEqual(
            ProbeLogic.classifyCopyControl(identifier: "copy_code", title: "", description: "Copy code", help: ""),
            .codeBlock
        )
        XCTAssertEqual(
            ProbeLogic.classifyCopyControl(identifier: "copy-button", title: "", description: "Copy response", help: ""),
            .message
        )
        XCTAssertEqual(
            ProbeLogic.classifyCopyControl(identifier: "code-widget-copy-button", title: "", description: "Copy", help: ""),
            .codeBlock
        )
        XCTAssertEqual(
            ProbeLogic.classifyCopyControl(identifier: "copy-button", title: "", description: "Copy table", help: ""),
            .table
        )
        XCTAssertFalse(ProbeLogic.isPressableCopy(
            identifier: "code-widget-copy-button-code-widget-copy-button",
            label: "Copy"
        ))
        XCTAssertNil(ProbeLogic.classifyCopyControl(identifier: "", title: "Copyright", description: "", help: ""))
        XCTAssertNil(ProbeLogic.classifyCopyControl(identifier: "send_button", title: "发送", description: "", help: ""))
    }

    func testRenderAtomsJoinsGapsAndLines() {
        let atoms = [
            TextAtom(text: "func", frame: CGRect(x: 10, y: 10, width: 20, height: 12), role: "AXStaticText", order: 0),
            TextAtom(text: "main", frame: CGRect(x: 40, y: 10, width: 24, height: 12), role: "AXStaticText", order: 1),
            TextAtom(text: "()", frame: CGRect(x: 65, y: 11, width: 12, height: 12), role: "AXStaticText", order: 2),
            TextAtom(text: "next", frame: CGRect(x: 10, y: 30, width: 20, height: 12), role: "AXStaticText", order: 3),
        ]
        XCTAssertEqual(ProbeLogic.renderAtoms(atoms), "func main()\nnext")
    }

    func testLatestAssistantSkipsRightAlignedUserBubble() {
        let user = TextBlock(text: "我的问题", frame: CGRect(x: 500, y: 10, width: 80, height: 20), shortAtoms: 0, order: 0)
        let assistant = TextBlock(text: "回答", frame: CGRect(x: 20, y: 80, width: 200, height: 40), shortAtoms: 0, order: 1)
        let content = CGRect(x: 0, y: 0, width: 700, height: 400)
        let chosen = ProbeLogic.latestAssistantBlock(blocks: [user, assistant], contentFrame: content)
        XCTAssertEqual(chosen?.block.text, "回答")
        XCTAssertEqual(chosen?.reason, "last-left-aligned-block")
    }

    func testMatchRobinRequiresJoin() {
        let match = ProbeLogic.matchSidebar(
            identifier: "sidebar.conversation.c_robin",
            rows: [ChatIDRow(chatUUID: "c_chat", robinConversationID: "c_robin")]
        )
        XCTAssertEqual(match.matchedBy, "robinConversationID")
        XCTAssertEqual(match.chatUUID, "c_chat")
        XCTAssertEqual(match.valuesEqual, false)
        XCTAssertTrue(match.note.contains("ZCHATUUID"))
    }

    func testMatchChatUUIDDirectly() {
        let match = ProbeLogic.matchSidebar(
            identifier: "sidebar.conversation.c_chat",
            rows: [ChatIDRow(chatUUID: "c_chat", robinConversationID: "c_robin")]
        )
        XCTAssertEqual(match.matchedBy, "chatUUID")
    }

    func testMatchBothWhenIDsAreEqual() {
        let match = ProbeLogic.matchSidebar(
            identifier: "sidebar.conversation.c_same",
            rows: [ChatIDRow(chatUUID: "c_same", robinConversationID: "c_same")]
        )
        XCTAssertEqual(match.matchedBy, "both")
        XCTAssertEqual(match.valuesEqual, true)
    }

    func testAmbiguousAndMissingMatches() {
        let missing = ProbeLogic.matchSidebar(identifier: "sidebar.conversation.c_missing", rows: [])
        XCTAssertEqual(missing.matchedBy, "none")
        let ambiguous = ProbeLogic.matchSidebar(
            identifier: "sidebar.conversation.c_dup",
            rows: [
                ChatIDRow(chatUUID: "c_dup", robinConversationID: ""),
                ChatIDRow(chatUUID: "c_other", robinConversationID: "c_dup"),
            ]
        )
        XCTAssertEqual(ambiguous.matchedBy, "ambiguous")
    }

    func testAccountConfigParserLastFieldWins() {
        var data = Data([0x08, 0x01]) // unknown varint field 1
        data.append(contentsOf: field4("user1"))
        data.append(contentsOf: field4("user3"))
        XCTAssertEqual(ProbeLogic.parseActiveUserAlias(data), "user3")
        XCTAssertNil(ProbeLogic.parseActiveUserAlias(Data([0x22, 0x00])))
    }

    func testStoreResolverUsesAliasAndOverride() {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        let root = (home as NSString).appendingPathComponent("Library/Caches/com.google.GeminiMacOS/Gemini/user3")
        try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: home) }
        let store = (root as NSString).appendingPathComponent("ChatInfo2.store")
        FileManager.default.createFile(atPath: store, contents: Data())
        let resolved = AccountResolver.resolveStore(
            home: home,
            environment: [:],
            readData: { _ in field4("user3") }
        )
        XCTAssertEqual(resolved.alias, "user3")
        XCTAssertEqual(resolved.aliasSource, "account_config")
        XCTAssertEqual(resolved.path, store)

        let override = AccountResolver.resolveStore(
            home: home,
            environment: ["GEMDEX_CHAT_STORE": "/tmp/custom.store", "GEMDEX_USER_ALIAS": "user9"]
        )
        XCTAssertEqual(override.path, "/tmp/custom.store")
        XCTAssertEqual(override.alias, "user9")
    }

    func testReaderJoinsRobinToChatUUIDWithoutBlob() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-\(UUID().uuidString).store")
        defer { try? FileManager.default.removeItem(at: url) }
        try createFixture(at: url)
        let reader = try ChatStoreReader(path: url.path)
        let rows = try reader.chats(matching: "c_robin")
        XCTAssertEqual(rows, [ChatIDRow(chatUUID: "c_chat", robinConversationID: "c_robin")])
        let turns = try reader.latestTurns(chatUUID: rows[0].chatUUID)
        XCTAssertEqual(turns.assistant?.byteSize, 63646)
        XCTAssertEqual(turns.assistant?.isUser, false)
        XCTAssertEqual(turns.user?.byteSize, 120)
        let corpus = try reader.corpus()
        XCTAssertEqual(corpus.total, 2)
        XCTAssertEqual(corpus.same, 1)
        XCTAssertEqual(corpus.different, 1)
        XCTAssertEqual(corpus.robinEmpty, 0)
    }

    func testSourcesDoNotRaiseOrLaunchGemini() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let files = try FileManager.default.subpathsOfDirectory(atPath: root.path).filter { $0.hasSuffix(".swift") }
        XCTAssertFalse(files.isEmpty, "Sources 目录里没有 Swift 文件")
        let forbidden = ["AXRaise", "kAXRaiseAction", "activateIgnoringOtherApps", "unhide(", "googlegemini://", "NSApplication.shared"]
        for relative in files {
            let source = try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
            for token in forbidden {
                XCTAssertFalse(source.contains(token), "\(relative) contains \(token)")
            }
            if !relative.hasSuffix("FocusGuard.swift") {
                XCTAssertFalse(source.contains(".activate("), "\(relative) contains raw .activate(")
            }
        }
    }

    func testFocusGuardSkipsWhenUserAlreadyOnGemini() {
        let geminiPID: pid_t = 42
        let guardr = FocusGuard(enabled: true)
        var activated: [pid_t] = []
        guardr.activatePIDHandler = { activated.append($0) }
        guardr.frontmostPIDProvider = { geminiPID }
        let value = guardr.withPreservedFocus(geminiPID: geminiPID, label: "t") { 7 }
        XCTAssertEqual(value, 7)
        XCTAssertTrue(activated.isEmpty)
    }

    func testFocusGuardRestoresWhenGeminiStealsFocus() {
        let prev: pid_t = 10
        let gemini: pid_t = 42
        let guardr = FocusGuard(enabled: true)
        var activated: [pid_t] = []
        var lookups = 0
        guardr.activatePIDHandler = { activated.append($0) }
        guardr.frontmostPIDProvider = {
            lookups += 1
            return lookups == 1 ? prev : gemini
        }
        let value = guardr.withPreservedFocus(geminiPID: gemini, label: "t", settleMs: 0) { () -> Int in
            3
        }
        XCTAssertEqual(value, 3)
        XCTAssertEqual(activated, [prev])
    }

    func testFocusGuardDoesNotRestoreWhenUserSwitchedToThirdApp() {
        let prev: pid_t = 10
        let gemini: pid_t = 42
        let third: pid_t = 99
        let guardr = FocusGuard(enabled: true)
        var activated: [pid_t] = []
        var lookups = 0
        guardr.activatePIDHandler = { activated.append($0) }
        guardr.frontmostPIDProvider = {
            lookups += 1
            return lookups == 1 ? prev : third
        }
        guardr.withPreservedFocus(geminiPID: gemini, label: "t", settleMs: 0) { }
        XCTAssertTrue(activated.isEmpty)
    }

    func testFocusGuardDisabledDoesNothing() {
        let gemini: pid_t = 42
        let guardr = FocusGuard(enabled: false)
        var activated = 0
        guardr.activatePIDHandler = { _ in activated += 1 }
        guardr.frontmostPIDProvider = { gemini }
        guardr.withPreservedFocus(geminiPID: gemini, label: "t") { }
        XCTAssertEqual(activated, 0)
    }

    func testBackgroundAutoRenameSkippedWhenGeminiNotFrontmost() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bg-rename-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(directory: root, environment: [:])
        let driver = MockAgentDriver()
        let coordinator = TitleCoordinator(sessions: store, driver: driver, mock: false)
        coordinator.configureBackgroundRename(
            allowBackgroundAutoRename: { false },
            isGeminiFrontmost: { false },
            geminiIsRunning: { true }
        )
        let now = Date().timeIntervalSince1970
        let record = SessionRecord(
            sessionId: "s1",
            chatUUID: "c_bg",
            cwd: "/tmp",
            mountDir: nil,
            model: "Neon",
            title: "",
            createdAt: now,
            updatedAt: now,
            turnCount: 0,
            titleSeed: "hello"
        )
        store.upsert(record)
        coordinator.schedulePostTurnSync(sessionId: "s1", prompt: "hello")
        Thread.sleep(forTimeInterval: 0.4)
        XCTAssertTrue(driver.renames.isEmpty)
    }

    func runAll() throws {
        testSidebarSuffixStripsPrefix()
        testPrefixDeltaAppendsOrResets()
        testTextStatsCountFencesTablesAndIndent()
        testCopyClassification()
        testRenderAtomsJoinsGapsAndLines()
        testLatestAssistantSkipsRightAlignedUserBubble()
        testMatchRobinRequiresJoin()
        testMatchChatUUIDDirectly()
        testMatchBothWhenIDsAreEqual()
        testAmbiguousAndMissingMatches()
        testAccountConfigParserLastFieldWins()
        testStoreResolverUsesAliasAndOverride()
        try testReaderJoinsRobinToChatUUIDWithoutBlob()
        try testSourcesDoNotRaiseOrLaunchGemini()
        testFocusGuardSkipsWhenUserAlreadyOnGemini()
        testFocusGuardRestoresWhenGeminiStealsFocus()
        testFocusGuardDoesNotRestoreWhenUserSwitchedToThirdApp()
        testFocusGuardDisabledDoesNothing()
        try testBackgroundAutoRenameSkippedWhenGeminiNotFrontmost()
    }

    private func field4(_ alias: String) -> Data {
        var data = Data([0x22, UInt8(alias.utf8.count)])
        data.append(contentsOf: alias.utf8)
        return data
    }

    private func createFixture(at url: URL) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
        CREATE TABLE ZCHATINFOSTOREDMODEL (
          ZCHATUUID TEXT, ZROBINCONVERSATIONID TEXT, ZENCRYPTEDPROTOBYTES BLOB
        );
        CREATE TABLE ZCHATMESSAGESTOREDMODEL (
          ZCHATUUID TEXT, ZISUSERTURN INTEGER, ZMESSAGEINDEX INTEGER, ZBYTESIZE INTEGER, ZENCRYPTEDPROTOBYTES BLOB
        );
        INSERT INTO ZCHATINFOSTOREDMODEL VALUES ('c_chat', 'c_robin', X'736563726574');
        INSERT INTO ZCHATINFOSTOREDMODEL VALUES ('c_same', 'c_same', NULL);
        INSERT INTO ZCHATMESSAGESTOREDMODEL VALUES ('c_chat', 1, 1, 120, X'736563726574');
        INSERT INTO ZCHATMESSAGESTOREDMODEL VALUES ('c_chat', 0, 2, 63646, X'736563726574');
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    }
}
