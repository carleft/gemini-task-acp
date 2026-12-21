import AppKit
import Darwin
import Foundation
import SQLite3

final class FocusGuardTests {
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
                XCTAssertFalse(source.contains("activatePIDHandler"), "\(relative) contains activatePIDHandler")
            }
        }
    }

    func testLegacyAXReadPlaneIsGone() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sources = root.appendingPathComponent("Sources")
        let files = try FileManager.default.subpathsOfDirectory(atPath: sources.path).filter { $0.hasSuffix(".swift") }
        XCTAssertFalse(files.isEmpty, "Sources 目录里没有 Swift 文件")
        let gone = [
            "MessageExtractor.swift",
            "FollowUpGate.swift",
            "PromptFilter.swift",
            "ProbeCommand.swift",
            "GeminiAXProbe.swift",
            "ProbeLogic.swift",
        ]
        for name in gone {
            XCTAssertFalse(files.contains(where: { $0.hasSuffix(name) }), "\(name) should be deleted")
        }
        for relative in files {
            let source = try String(contentsOf: sources.appendingPathComponent(relative), encoding: .utf8)
            XCTAssertFalse(source.contains("MessageExtractor"), "\(relative) still references MessageExtractor")
            XCTAssertFalse(source.contains("FollowUpGate"), "\(relative) still references FollowUpGate")
            XCTAssertFalse(source.contains("PromptFilter"), "\(relative) still references PromptFilter")
            XCTAssertFalse(source.contains("AXObserver"), "\(relative) still references AXObserver")
        }
        let driver = try String(
            contentsOf: sources.appendingPathComponent("GeminiTaskACPKit/Driver/GeminiAXDriver+Observation.swift"),
            encoding: .utf8
        )
        guard let start = driver.range(of: "func observationImpl(chatUUID: String)") else {
            TestLog.fail("observationImpl missing")
            return
        }
        let rest = driver[start.lowerBound...]
        let nextFunc = rest.range(of: "\n    func ")?.lowerBound
        let nextPrivate = rest.range(of: "\n    private func ")?.lowerBound
        let end = [nextFunc, nextPrivate].compactMap { $0 }.min() ?? rest.endIndex
        let body = String(rest[..<end])
        XCTAssertFalse(body.contains("scrollContentToBottomFast"), "observationImpl must not scroll during polling")
        XCTAssertFalse(body.contains("focusImpl"), "observationImpl must not focus during polling")
        XCTAssertFalse(body.contains("AXIsProcessTrusted"), "observationImpl must not require AX trust for DB reads")
        XCTAssertFalse(body.contains("findStopFast"), "observationImpl must not read the AX stop button")
        XCTAssertFalse(body.contains("dismissBackupFast"), "observationImpl must not dismiss AX backup UI")
        XCTAssertTrue(body.contains("dbAwareObservation"), "observationImpl must read the decrypted DB reply")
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

    func testTemporaryActivationEnabledRestoresWhenGeminiStillFrontmost() {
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
        let value = guardr.withTemporaryActivation(geminiPID: gemini, label: "t", settleMs: 0) { 5 }
        XCTAssertEqual(value, 5)
        XCTAssertEqual(activated, [gemini, prev])
    }

    func testTemporaryActivationEnabledLeavesThirdAppAlone() {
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
        guardr.withTemporaryActivation(geminiPID: gemini, label: "t", settleMs: 0) { }
        XCTAssertEqual(activated, [gemini])
    }

    func testTemporaryActivationDisabledDoesNotRestore() {
        let prev: pid_t = 10
        let gemini: pid_t = 42
        let guardr = FocusGuard(enabled: false)
        var activated: [pid_t] = []
        guardr.activatePIDHandler = { activated.append($0) }
        guardr.frontmostPIDProvider = { prev }
        guardr.withTemporaryActivation(geminiPID: gemini, label: "t", settleMs: 0) { }
        XCTAssertEqual(activated, [gemini])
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

    func runAll() throws {
        try testSourcesDoNotRaiseOrLaunchGemini()
        try testLegacyAXReadPlaneIsGone()
        testFocusGuardSkipsWhenUserAlreadyOnGemini()
        testFocusGuardRestoresWhenGeminiStealsFocus()
        testFocusGuardDoesNotRestoreWhenUserSwitchedToThirdApp()
        testFocusGuardDisabledDoesNothing()
        testTemporaryActivationEnabledRestoresWhenGeminiStillFrontmost()
        testTemporaryActivationEnabledLeavesThirdAppAlone()
        testTemporaryActivationDisabledDoesNotRestore()
        testStoreResolverUsesAliasAndOverride()
        try testReaderJoinsRobinToChatUUIDWithoutBlob()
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
