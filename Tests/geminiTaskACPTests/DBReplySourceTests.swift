import CryptoKit
import Foundation
import SQLite3

private let secretPlaintext = "SECRET_PLAINTEXT_SHOULD_NEVER_APPEAR"

private final class CountingKeystore: KeyProviding {
    let key: SymmetricKey
    var keyCalls = 0
    var probeCalls = 0
    var statusCalls = 0

    init(key: SymmetricKey) {
        self.key = key
    }

    func key(keyID: UInt32, version: UInt32, allowReload: Bool) throws -> SymmetricKey {
        _ = allowReload
        keyCalls += 1
        guard keyID == 2 else { throw KeystoreError.disallowedKeyID(keyID) }
        guard version == 1 else { throw KeystoreError.missingKeyVersion(version) }
        return key
    }

    func status() -> KeystoreStatus {
        statusCalls += 1
        return KeystoreStatus(state: keyCalls > 0 || probeCalls > 0 ? "loaded" : "unloaded", loadedVersions: [1], failureReason: nil)
    }

    func probeLoad(allowInteraction: Bool) -> Result<[UInt32], KeystoreError> {
        _ = allowInteraction
        probeCalls += 1
        return .success([1])
    }
}

private final class SlowLateTailDBDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.05
    let fastPollInterval: TimeInterval = 0.05
    private let lock = NSLock()
    private var startedAt = Date()
    private let first = "Hello from the database reply"
    private let full = "Hello from the database reply with a late tail"

    func health() -> EnvironmentReport { EnvironmentReport() }
    func currentModelName() -> String? { "Neon" }
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        _ = mountDir
        _ = model
        _ = prompt
        lock.lock()
        startedAt = Date()
        lock.unlock()
        return existingChatUUID.isEmpty ? "c_db_tail_slow" : existingChatUUID
    }
    func observation(chatUUID: String) -> TurnObservation {
        _ = chatUUID
        lock.lock()
        let elapsed = Date().timeIntervalSince(startedAt)
        lock.unlock()
        let late = elapsed >= 1.0
        return TurnObservation(
            markdown: late ? full : first,
            hasCopyResponse: true,
            stopVisible: false,
            byteSize: late ? 80 : 40,
            replyFromDB: true
        )
    }
    func resolveToolCard(allow: Bool) -> Bool {
        _ = allow
        return true
    }
    func stopConversation(chatUUID: String) -> Bool {
        _ = chatUUID
        return true
    }
    func renameConversation(chatUUID: String, title: String) -> Bool {
        _ = chatUUID
        _ = title
        return true
    }
    func renameFailure() -> String { "" }
}

private final class LateTailDBDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.05
    let fastPollInterval: TimeInterval = 0.05
    private let lock = NSLock()
    private var startedAt = Date()
    private let first = "Hello from the database reply"
    private let full = "Hello from the database reply with a late tail"

    func health() -> EnvironmentReport { EnvironmentReport() }
    func currentModelName() -> String? { "Neon" }
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        _ = mountDir
        _ = model
        _ = prompt
        lock.lock()
        startedAt = Date()
        lock.unlock()
        return existingChatUUID.isEmpty ? "c_db_tail" : existingChatUUID
    }
    func observation(chatUUID: String) -> TurnObservation {
        _ = chatUUID
        lock.lock()
        let elapsed = Date().timeIntervalSince(startedAt)
        lock.unlock()
        let late = elapsed >= 0.30
        return TurnObservation(
            markdown: late ? full : first,
            hasCopyResponse: true,
            stopVisible: false,
            byteSize: late ? 80 : 40,
            replyFromDB: true,
            dbDiagnostic: late ? "pk=2 opt=2 idx=1 rows=1 act=0 v=-" : "pk=2 opt=1 idx=1 rows=1 act=0 v=-"
        )
    }
    func resolveToolCard(allow: Bool) -> Bool {
        _ = allow
        return true
    }
    func stopConversation(chatUUID: String) -> Bool {
        _ = chatUUID
        return true
    }
    func renameConversation(chatUUID: String, title: String) -> Bool {
        _ = chatUUID
        _ = title
        return true
    }
    func renameFailure() -> String { "" }
}

final class DBReplySourceTests {
    private let keyBytes = Data(repeating: 0x42, count: 32)
    private var testKey: SymmetricKey { SymmetricKey(data: keyBytes) }

    func runAll() throws {
        testRuntimeConfig()
        try testDecryptorNoNewRowAndFirstTurn()
        try testDecryptorCacheHitAndOptBump()
        try testDecryptorMultiRowJoin()
        try testCheckDecryptMetadataOnly()
        try testSameTextFollowUpBypassesGate()
        try testTurnExecutorKeepsLateDBTail()
        testCoordinatorFallbackAndLock()
        testDriverInitDoesNotTouchKeystore()
        try testAXModeDoesNotTouchKeystore()
        try testInvalidBaselineDoesNotReplayHistory()
        try testStoreGenerationInvalidatesDecryptCache()
        try testSnapshotInvalidatesDecryptCache()
        try testCheckDecryptGlobalLatestAcceptsProtoChatUUID()
        try testUUIDMismatchHardFailure()
        testTransientEscalationAfterGrace()
        testAutoNoNewRowFallsBackToAX()
        testDBModeFollowUpPreservesThoughtBaseline()
        try testLateTailWithTwoSecondSettle()
        try testDoctorCLIExitCodes()
        testProbeDBCLIExitCodes()
        testProbeDBFlagParsing()
    }

    func testRuntimeConfig() {
        XCTAssertEqual(RuntimeConfig.replySource(environment: [:]), .auto)
        XCTAssertEqual(RuntimeConfig.replySource(environment: ["GEMINI_TASK_ACP_REPLY_SOURCE": "DB"]), .db)
        XCTAssertEqual(RuntimeConfig.replySource(environment: ["GEMINI_TASK_ACP_REPLY_SOURCE": "Ax"]), .ax)
        XCTAssertEqual(RuntimeConfig.replySource(environment: ["GEMDEX_REPLY_SOURCE": "db"]), .db)
        XCTAssertEqual(
            RuntimeConfig.replySource(environment: [
                "GEMINI_TASK_ACP_REPLY_SOURCE": "ax",
                "GEMDEX_REPLY_SOURCE": "db",
            ]),
            .ax
        )
        XCTAssertEqual(RuntimeConfig.replySource(environment: ["GEMINI_TASK_ACP_REPLY_SOURCE": "nope"]), .auto)
        XCTAssertEqual(RuntimeConfig.dbSettleInterval(environment: [:]), 2.0)
        XCTAssertEqual(RuntimeConfig.dbSettleInterval(environment: ["GEMINI_TASK_ACP_DB_SETTLE": "1.25"]), 1.25)
        XCTAssertEqual(RuntimeConfig.dbSettleInterval(environment: ["GEMINI_TASK_ACP_DB_SETTLE": "0"]), 2.0)
        XCTAssertEqual(RuntimeConfig.dbSettleInterval(environment: ["GEMINI_TASK_ACP_DB_SETTLE": "-1"]), 2.0)
        XCTAssertTrue(RuntimeConfig.keychainInteractionAllowed(environment: [:]))
        XCTAssertFalse(RuntimeConfig.keychainInteractionAllowed(environment: ["GEMINI_TASK_ACP_KEYCHAIN_INTERACTION": "0"]))
        XCTAssertEqual(RuntimeConfig.dbSettleInterval(environment: ["GEMDEX_DB_SETTLE": "0.9"]), 0.9)
    }

    func testDecryptorNoNewRowAndFirstTurn() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try fixture.insertUser(pk: 1, chatUUID: "c_first", index: 0)
        let empty = fixture.decryptor.readLatestReply(chatUUID: "c_first", afterIndex: nil, excludingPK: nil)
        XCTAssertEqual(empty, .noNewRow)

        try fixture.insertAssistant(
            pk: 2,
            opt: 1,
            chatUUID: "c_first",
            index: 0,
            text: "first turn body",
            extraVarints: [32: 2]
        )
        let first = fixture.decryptor.readLatestReply(chatUUID: "c_first", afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let snapshot) = first else {
            TestLog.fail("expected decrypted first turn, got \(first)")
            return
        }
        XCTAssertEqual(snapshot.markdown, "first turn body")
        XCTAssertEqual(snapshot.pk, 2)
        XCTAssertEqual(snapshot.messageIndex, 0)
        XCTAssertEqual(snapshot.rowCount, 1)
        XCTAssertFalse(snapshot.diagnosticSummary.contains("first turn body"))
        XCTAssertTrue(snapshot.diagnosticSummary.contains("pk=2"))
    }

    func testDecryptorCacheHitAndOptBump() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try fixture.insertAssistant(pk: 10, opt: 4, chatUUID: "c_cache", index: 1, text: "cached body")
        let first = fixture.decryptor.readLatestReply(chatUUID: "c_cache", afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let snap1) = first else {
            TestLog.fail("expected first decrypt, got \(first)")
            return
        }
        XCTAssertEqual(snap1.markdown, "cached body")
        XCTAssertEqual(fixture.keystore.keyCalls, 1)

        let second = fixture.decryptor.readLatestReply(chatUUID: "c_cache", afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let snap2) = second else {
            TestLog.fail("expected cache hit, got \(second)")
            return
        }
        XCTAssertEqual(snap2.markdown, "cached body")
        XCTAssertEqual(fixture.keystore.keyCalls, 1, "unchanged (pk, opt) must skip decrypt")

        try fixture.updateAssistant(pk: 10, opt: 5, chatUUID: "c_cache", index: 1, text: "cached body grown")
        let third = fixture.decryptor.readLatestReply(chatUUID: "c_cache", afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let snap3) = third else {
            TestLog.fail("expected redecrypt after opt bump, got \(third)")
            return
        }
        XCTAssertEqual(snap3.markdown, "cached body grown")
        XCTAssertEqual(snap3.opt, 5)
        XCTAssertEqual(fixture.keystore.keyCalls, 2)
    }

    func testDecryptorMultiRowJoin() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try fixture.insertAssistant(pk: 20, opt: 1, chatUUID: "c_join", index: 1, text: "step one")
        try fixture.insertAssistant(pk: 21, opt: 1, chatUUID: "c_join", index: 2, text: "")
        let joined = fixture.decryptor.readLatestReply(chatUUID: "c_join", afterIndex: 0, excludingPK: nil)
        guard case .decrypted(let snapshot) = joined else {
            TestLog.fail("expected joined decrypt, got \(joined)")
            return
        }
        XCTAssertEqual(snapshot.markdown, "step one")
        XCTAssertEqual(snapshot.pk, 21)
        XCTAssertEqual(snapshot.rowCount, 2)

        try fixture.insertAssistant(pk: 22, opt: 1, chatUUID: "c_join", index: 3, text: "step two")
        let grown = fixture.decryptor.readLatestReply(chatUUID: "c_join", afterIndex: 0, excludingPK: nil)
        guard case .decrypted(let grownSnap) = grown else {
            TestLog.fail("expected grown join, got \(grown)")
            return
        }
        XCTAssertEqual(grownSnap.markdown, "step one\n\nstep two")
        XCTAssertEqual(grownSnap.pk, 22)
        XCTAssertEqual(grownSnap.rowCount, 3)
    }

    func testCheckDecryptMetadataOnly() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try fixture.insertAssistant(
            pk: 30,
            opt: 2,
            chatUUID: "c_check",
            index: 1,
            text: secretPlaintext,
            extraVarints: [32: 2, 41: 0],
            activityBlocks: 2
        )
        let report = fixture.decryptor.checkDecrypt(chatUUID: "c_check", mode: .db, allowInteraction: false)
        XCTAssertTrue(report.ok)
        XCTAssertEqual(report.pk, 30)
        XCTAssertEqual(report.textChars, secretPlaintext.count)
        XCTAssertEqual(report.activityBlockCount, 2)
        let text = report.text()
        XCTAssertFalse(text.contains(secretPlaintext))
        let json = report.jsonObject()
        let encoded = try JSONSerialization.data(withJSONObject: json, options: [])
        let jsonText = String(data: encoded, encoding: .utf8) ?? ""
        XCTAssertFalse(jsonText.contains(secretPlaintext))
        XCTAssertFalse(text.contains(keyBytes.base64EncodedString()))
        XCTAssertEqual(fixture.keystore.probeCalls, 1)
    }

    func testSameTextFollowUpBypassesGate() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try fixture.insertAssistant(pk: 40, opt: 1, chatUUID: "c_ok", index: 1, text: "OK")
        try fixture.insertUser(pk: 41, chatUUID: "c_ok", index: 2)
        try fixture.insertAssistant(pk: 42, opt: 1, chatUUID: "c_ok", index: 3, text: "OK")

        var gate = FollowUpGate()
        let blocked = gate.observe(
            baseline: TurnBaseline(
                answerText: "OK",
                thoughtText: "",
                rowCount: 2,
                assistantIndex: 1,
                assistantByteSize: 10,
                copyRowCount: 1
            ),
            sample: FollowUpSample(
                answerText: "OK",
                thoughtText: "",
                rowCount: 2,
                assistantIndex: 1,
                assistantByteSize: 10,
                stopVisible: false,
                hasCopyResponse: true,
                copyRowCount: 1
            )
        )
        XCTAssertEqual(blocked.markdown, "")
        XCTAssertTrue(blocked.blocksFinish)

        let result = fixture.decryptor.readLatestReply(chatUUID: "c_ok", afterIndex: 1, excludingPK: 40)
        var state = TurnReplyState()
        let observation = DBTurnCoordinator.observation(
            mode: .db,
            state: &state,
            result: result,
            thoughtText: "",
            stopVisible: false,
            approval: nil,
            waitingForInput: false,
            metaByteSize: 10,
            baselineByteSize: 10,
            axFallback: TurnObservation(markdown: "", stopVisible: false, byteSize: 10)
        )
        XCTAssertEqual(observation.markdown, "OK")
        XCTAssertFalse(observation.blocksFinish)
        XCTAssertTrue(observation.replyFromDB)
        XCTAssertFalse(observation.hasCopyResponse)
        XCTAssertFalse((observation.dbDiagnostic ?? "").contains("OK"))
    }

    func testTurnExecutorKeepsLateDBTail() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-db-tail-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cwd = root.appendingPathComponent("t3home/scratch/2026-12-19-db-tail")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        withEnvironment([
            "T3CODE_HOME": root.appendingPathComponent("t3home").path,
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
            "GEMINI_TASK_ACP_TURN_TIMEOUT": "5",
        ]) {
            let driver = LateTailDBDriver()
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
                "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "hello"]]],
            ])
            let finished = transport.waitForResponse(id: 3, timeout: 5)
            XCTAssertTrue(finished != nil, "turn should finish")
            XCTAssertNil(finished?["error"])
            let emitted = transport.recordedMessageText()
            XCTAssertTrue(emitted.contains("late tail"), "late DB tail was truncated: \(emitted)")
            XCTAssertTrue(emitted.contains("Hello from the database reply with a late tail"))
            let log = (try? String(contentsOfFile: root.appendingPathComponent("last-turn.log").path, encoding: .utf8)) ?? ""
            XCTAssertTrue(log.contains("because=db-settled"), log)
            XCTAssertTrue(log.contains("src=db"), log)
            XCTAssertFalse(log.contains(secretPlaintext))
        }
    }

    func testCoordinatorFallbackAndLock() {
        let ax = TurnObservation(markdown: "ax body", stopVisible: true, byteSize: 3)
        var beforeEmit = TurnReplyState()
        let autoFallback = DBTurnCoordinator.observation(
            mode: .auto,
            state: &beforeEmit,
            result: .hardFailure("keystore disabled"),
            thoughtText: "",
            stopVisible: true,
            approval: nil,
            waitingForInput: false,
            metaByteSize: 3,
            baselineByteSize: 3,
            axFallback: ax,
            log: { _ in }
        )
        XCTAssertEqual(autoFallback.markdown, "ax body")
        XCTAssertFalse(autoFallback.replyFromDB)
        XCTAssertTrue(beforeEmit.lockedToAX)
        XCTAssertNil(autoFallback.error)

        var dbMode = TurnReplyState()
        let dbHard = DBTurnCoordinator.observation(
            mode: .db,
            state: &dbMode,
            result: .hardFailure("keystore disabled"),
            thoughtText: "",
            stopVisible: true,
            approval: nil,
            waitingForInput: false,
            metaByteSize: 3,
            baselineByteSize: 3,
            axFallback: ax,
            log: { _ in }
        )
        XCTAssertEqual(dbHard.error, "DB 回复读取失败: keystore disabled")
        XCTAssertTrue(dbHard.replyFromDB)
        XCTAssertFalse(dbMode.lockedToAX)

        let snapshot = DBReplySnapshot(
            markdown: "db body",
            pk: 7,
            opt: 2,
            messageIndex: 1,
            byteSize: 40,
            rowCount: 1,
            hasTaskArtifacts: false,
            activityBlockCount: 0,
            thoughtField19Count: 0,
            thoughtField21Count: 0,
            topLevelVarints: [:],
            keyVersion: 1,
            cipherBytes: 40,
            plainBytes: 24
        )
        var afterEmit = TurnReplyState()
        let emitted = DBTurnCoordinator.observation(
            mode: .auto,
            state: &afterEmit,
            result: .decrypted(snapshot),
            thoughtText: "thinking",
            stopVisible: true,
            approval: nil,
            waitingForInput: false,
            metaByteSize: 40,
            baselineByteSize: 40,
            axFallback: ax,
            log: { _ in }
        )
        XCTAssertEqual(emitted.markdown, "db body")
        XCTAssertTrue(afterEmit.emittedFromDB)
        XCTAssertEqual(emitted.thoughtText, "thinking")

        let held = DBTurnCoordinator.observation(
            mode: .auto,
            state: &afterEmit,
            result: .transientError("busy"),
            thoughtText: "thinking",
            stopVisible: false,
            approval: nil,
            waitingForInput: false,
            metaByteSize: 40,
            baselineByteSize: 40,
            axFallback: ax,
            now: 10,
            log: { _ in }
        )
        XCTAssertEqual(held.markdown, "db body")
        XCTAssertTrue(held.blocksFinish)
        XCTAssertTrue(held.replyFromDB)
        XCTAssertNil(held.error)
        XCTAssertFalse(afterEmit.lockedToAX)

        let interrupted = DBTurnCoordinator.observation(
            mode: .auto,
            state: &afterEmit,
            result: .hardFailure("decryption failed"),
            thoughtText: "thinking",
            stopVisible: false,
            approval: nil,
            waitingForInput: false,
            metaByteSize: 40,
            baselineByteSize: 40,
            axFallback: ax,
            log: { _ in }
        )
        XCTAssertEqual(interrupted.error, "DB 解密中断: decryption failed")
        XCTAssertEqual(interrupted.markdown, "db body")
        XCTAssertTrue(interrupted.replyFromDB)
        XCTAssertFalse(afterEmit.lockedToAX)
        XCTAssertFalse(interrupted.markdown.contains("ax body"))
    }

    func testDriverInitDoesNotTouchKeystore() {
        let keystore = CountingKeystore(key: testKey)
        let store = PersistentChatStore(pathProvider: { "/tmp/gemini-task-acp-missing-store-\(UUID().uuidString)" })
        _ = LiveGeminiAXDriver(replySourceMode: .auto, keystore: keystore, chatStore: store)
        XCTAssertEqual(keystore.keyCalls, 0)
        XCTAssertEqual(keystore.probeCalls, 0)
        XCTAssertEqual(keystore.statusCalls, 0)
    }

    func testAXModeDoesNotTouchKeystore() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try fixture.insertAssistant(pk: 50, opt: 1, chatUUID: "c_ax", index: 1, text: secretPlaintext)
        let driver = LiveGeminiAXDriver(
            replySourceMode: .ax,
            keystore: fixture.keystore,
            chatStore: fixture.store
        )
        let observation = driver.dbAwareObservation(
            chatUUID: "c_ax",
            axObservation: TurnObservation(markdown: "ax only", stopVisible: false, byteSize: 4),
            thoughtText: "",
            stopVisible: false,
            approval: nil,
            waitingForInput: false,
            metaByteSize: 4
        )
        XCTAssertEqual(observation.markdown, "ax only")
        XCTAssertFalse(observation.replyFromDB)
        XCTAssertEqual(fixture.keystore.keyCalls, 0)
        XCTAssertEqual(fixture.keystore.probeCalls, 0)
    }

    func testInvalidBaselineDoesNotReplayHistory() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try fixture.insertAssistant(pk: 60, opt: 1, chatUUID: "c_bad", index: 1, text: secretPlaintext)
        let driver = LiveGeminiAXDriver(replySourceMode: .auto, keystore: fixture.keystore, chatStore: fixture.store)
        driver.baselines["c_bad"] = TurnBaseline(
            answerText: "",
            thoughtText: "",
            rowCount: 0,
            assistantIndex: 0,
            assistantByteSize: 0,
            dbBaselineValid: false
        )
        let auto = driver.dbAwareObservation(
            chatUUID: "c_bad",
            axObservation: TurnObservation(markdown: "ax path", stopVisible: false, byteSize: 1),
            thoughtText: "",
            stopVisible: false,
            approval: nil,
            waitingForInput: false,
            metaByteSize: 99
        )
        XCTAssertEqual(auto.markdown, "ax path")
        XCTAssertFalse(auto.replyFromDB)
        XCTAssertEqual(fixture.keystore.keyCalls, 0)

        let driverDB = LiveGeminiAXDriver(replySourceMode: .db, keystore: fixture.keystore, chatStore: fixture.store)
        driverDB.baselines["c_bad"] = driver.baselines["c_bad"]!
        let db = driverDB.dbAwareObservation(
            chatUUID: "c_bad",
            axObservation: TurnObservation(markdown: "", stopVisible: false, byteSize: 1),
            thoughtText: "",
            stopVisible: false,
            approval: nil,
            waitingForInput: false,
            metaByteSize: 99
        )
        XCTAssertEqual(db.error, "DB 基线无效，无法安全读取会话历史")
    }

    func testStoreGenerationInvalidatesDecryptCache() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try fixture.insertAssistant(pk: 70, opt: 1, chatUUID: "c_gen", index: 1, text: "first-store")
        _ = fixture.decryptor.readLatestReply(chatUUID: "c_gen", afterIndex: nil, excludingPK: nil)
        XCTAssertEqual(fixture.decryptor.cachedRowCount(), 1)

        let replacementPath = fixture.dir.appendingPathComponent("replacement.store").path
        try createEmptyStore(at: replacementPath)
        try fixture.execOn(path: replacementPath, """
        INSERT INTO ZCHATINFOSTOREDMODEL (ZCHATUUID, ZROBINCONVERSATIONID) VALUES ('c_gen', '');
        """)
        let blob = try fixture.encryptBlob(text: "second-store", chatUUID: "c_gen", pk: 70)
        try fixture.execOn(path: replacementPath, """
        INSERT INTO ZCHATMESSAGESTOREDMODEL
          (Z_PK, Z_OPT, ZCHATUUID, ZISUSERTURN, ZMESSAGEINDEX, ZBYTESIZE, ZMESSAGEUUID, ZHASTASKARTIFACTS, ZENCRYPTEDPROTOBYTES)
        VALUES (70, 1, 'c_gen', 0, 1, \(blob.count), 'm70', 0, \(hexLiteral(blob)));
        """)
        let storePath = fixture.path
        XCTAssertEqual(rename(replacementPath, storePath), 0)

        let second = fixture.decryptor.readLatestReply(chatUUID: "c_gen", afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let snap) = second else {
            TestLog.fail("expected decrypt after store replace, got \(second)")
            return
        }
        XCTAssertEqual(snap.markdown, "second-store")
        XCTAssertEqual(fixture.keystore.keyCalls, 2)
    }

    func testUUIDMismatchHardFailure() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try fixture.insertAssistant(
            pk: 80,
            opt: 1,
            chatUUID: "c_uuid",
            index: 1,
            text: "ok",
            messageUUID: "row-uuid",
            protoMessageUUID: "m80"
        )
        let result = fixture.decryptor.readLatestReply(chatUUID: "c_uuid", afterIndex: nil, excludingPK: nil)
        guard case .hardFailure(let reason) = result else {
            TestLog.fail("expected UUID mismatch failure, got \(result)")
            return
        }
        XCTAssertEqual(reason, "decrypted message UUID mismatch")
    }

    func testTransientEscalationAfterGrace() {
        var state = TurnReplyState()
        let ax = TurnObservation(markdown: "ax", stopVisible: false, byteSize: 5)
        let out = DBTurnCoordinator.observation(
            mode: .db,
            state: &state,
            result: .transientError("database is locked"),
            thoughtText: "",
            stopVisible: false,
            approval: nil,
            waitingForInput: false,
            metaByteSize: 99,
            baselineByteSize: 7,
            axFallback: ax,
            now: 100,
            transientGrace: 5,
            log: { _ in }
        )
        XCTAssertNil(out.error, "within grace")
        XCTAssertEqual(out.byteSize, 7)

        let timedOut = DBTurnCoordinator.observation(
            mode: .db,
            state: &state,
            result: .transientError("database is locked"),
            thoughtText: "",
            stopVisible: false,
            approval: nil,
            waitingForInput: false,
            metaByteSize: 99,
            baselineByteSize: 7,
            axFallback: ax,
            now: 106,
            transientGrace: 5,
            log: { _ in }
        )
        XCTAssertEqual(timedOut.error, "DB 回复暂不可用: database is locked")
    }

    func testAutoNoNewRowFallsBackToAX() {
        var state = TurnReplyState()
        let ax = TurnObservation(markdown: "ax visible", stopVisible: false, byteSize: 4, blocksFinish: false)
        _ = DBTurnCoordinator.observation(
            mode: .auto,
            state: &state,
            result: .noNewRow,
            thoughtText: "",
            stopVisible: false,
            approval: nil,
            waitingForInput: false,
            metaByteSize: 99,
            baselineByteSize: 4,
            axFallback: ax,
            now: 0,
            noNewRowFallbackGrace: 2,
            log: { _ in }
        )
        let fallback = DBTurnCoordinator.observation(
            mode: .auto,
            state: &state,
            result: .noNewRow,
            thoughtText: "",
            stopVisible: false,
            approval: nil,
            waitingForInput: false,
            metaByteSize: 99,
            baselineByteSize: 4,
            axFallback: ax,
            now: 2.5,
            noNewRowFallbackGrace: 2,
            log: { _ in }
        )
        XCTAssertEqual(fallback.markdown, "ax visible")
        XCTAssertFalse(fallback.replyFromDB)
        XCTAssertTrue(state.lockedToAX)
    }

    func testDBModeFollowUpPreservesThoughtBaseline() {
        var gate = FollowUpGate()
        let view = gate.observe(
            baseline: TurnBaseline(
                answerText: "",
                thoughtText: "prior thought",
                rowCount: 2,
                assistantIndex: 1,
                assistantByteSize: 10
            ),
            sample: FollowUpSample(
                answerText: "",
                thoughtText: "prior thought",
                rowCount: 2,
                assistantIndex: 1,
                assistantByteSize: 10,
                stopVisible: true,
                hasCopyResponse: false,
                copyRowCount: 0
            )
        )
        XCTAssertEqual(view.thoughtText, "", "unchanged thought must not republish in db follow-up")
    }

    func testLateTailWithTwoSecondSettle() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-db-tail2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cwd = root.appendingPathComponent("home/scratch/late-tail-2s")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        withEnvironment([
            "T3CODE_HOME": root.appendingPathComponent("home").path,
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
            "GEMINI_TASK_ACP_TURN_TIMEOUT": "8",
            "GEMINI_TASK_ACP_DB_SETTLE": "2",
        ]) {
            let driver = SlowLateTailDBDriver()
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
            let finished = transport.waitForResponse(id: 3, timeout: 8)
            XCTAssertTrue(finished != nil)
            let emitted = transport.recordedMessageText()
            XCTAssertTrue(emitted.contains("late tail"), emitted)
        }
    }

    func testCheckDecryptGlobalLatestAcceptsProtoChatUUID() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try fixture.insertAssistant(pk: 91, opt: 1, chatUUID: "chat-1", index: 1, text: "global latest")
        let report = fixture.decryptor.checkDecrypt(chatUUID: nil, mode: .auto, allowInteraction: false)
        XCTAssertTrue(report.ok)
        XCTAssertNil(report.error)
    }

    func testSnapshotInvalidatesDecryptCache() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try fixture.insertAssistant(pk: 71, opt: 1, chatUUID: "c_snap", index: 1, text: "first-snapshot")
        let first = fixture.decryptor.readLatestAssistantSnapshot(chatUUID: "c_snap")
        guard case .decrypted(let snap1) = first else {
            TestLog.fail("expected first snapshot decrypt, got \(first)")
            return
        }
        XCTAssertEqual(snap1.markdown, "first-snapshot")
        XCTAssertEqual(fixture.keystore.keyCalls, 1)

        let replacementPath = fixture.dir.appendingPathComponent("replacement-snap.store").path
        try createEmptyStore(at: replacementPath)
        try fixture.execOn(path: replacementPath, """
        INSERT INTO ZCHATINFOSTOREDMODEL (ZCHATUUID, ZROBINCONVERSATIONID) VALUES ('c_snap', '');
        """)
        let blob = try fixture.encryptBlob(text: "second-snapshot", chatUUID: "c_snap", pk: 71)
        try fixture.execOn(path: replacementPath, """
        INSERT INTO ZCHATMESSAGESTOREDMODEL
          (Z_PK, Z_OPT, ZCHATUUID, ZISUSERTURN, ZMESSAGEINDEX, ZBYTESIZE, ZMESSAGEUUID, ZHASTASKARTIFACTS, ZENCRYPTEDPROTOBYTES)
        VALUES (71, 2, 'c_snap', 0, 1, \(blob.count), 'm71', 0, \(hexLiteral(blob)));
        """)
        let storePath = fixture.path
        XCTAssertEqual(rename(replacementPath, storePath), 0)

        let second = fixture.decryptor.readLatestAssistantSnapshot(chatUUID: "c_snap")
        guard case .decrypted(let snap2) = second else {
            TestLog.fail("expected decrypt after store replace via snapshot, got \(second)")
            return
        }
        XCTAssertEqual(snap2.markdown, "second-snapshot")
        XCTAssertEqual(fixture.keystore.keyCalls, 2)
    }

    func testDoctorCLIExitCodes() throws {
        var decryptCalls = 0
        let healthy = EnvironmentReport(
            accessibilityTrusted: true,
            geminiInstalled: true,
            geminiRunning: true,
            mainWindow: true,
            geminiSignedIn: true,
            storePath: "/tmp/hermetic-doctor.store",
            storeReadable: true
        )
        let okDecrypt = DecryptCheckReport(
            ok: true,
            mode: "auto",
            alias: nil,
            storePath: "/tmp/hermetic-doctor.store",
            keystoreState: "loaded",
            loadedKeyVersions: [1],
            topLevelVarints: [:]
        )
        let failedDecrypt = DecryptCheckReport(
            ok: false,
            mode: "auto",
            alias: nil,
            storePath: "/tmp/hermetic-doctor.store",
            keystoreState: "unloaded",
            loadedKeyVersions: [],
            topLevelVarints: [:],
            error: "keystore unavailable"
        )
        var stdout = Data()
        let writeStdout: (Data) -> Void = { stdout.append($0) }

        XCTAssertEqual(
            DoctorCommand.run(
                [],
                healthProvider: { healthy },
                decryptCheckProvider: { decryptCalls += 1; return okDecrypt },
                writeStdout: writeStdout
            ),
            0
        )
        XCTAssertEqual(decryptCalls, 0)

        XCTAssertEqual(
            DoctorCommand.run(
                ["--bad-flag"],
                healthProvider: { healthy },
                decryptCheckProvider: { decryptCalls += 1; return okDecrypt },
                writeStdout: { _ in }
            ),
            2
        )

        decryptCalls = 0
        stdout = Data()
        XCTAssertEqual(
            DoctorCommand.run(
                ["--check-decrypt", "--json"],
                healthProvider: { healthy },
                decryptCheckProvider: { decryptCalls += 1; return okDecrypt },
                writeStdout: writeStdout
            ),
            0
        )
        XCTAssertEqual(decryptCalls, 1)
        let okJSON = try JSONSerialization.jsonObject(with: stdout) as? [String: Any]
        XCTAssertEqual(okJSON?["ok"] as? Bool, true)

        stdout = Data()
        XCTAssertEqual(
            DoctorCommand.run(
                ["--check-decrypt", "--json"],
                healthProvider: { healthy },
                decryptCheckProvider: { failedDecrypt },
                writeStdout: writeStdout
            ),
            1
        )
        let failedJSON = try JSONSerialization.jsonObject(with: stdout) as? [String: Any]
        XCTAssertEqual(failedJSON?["ok"] as? Bool, false)
    }

    func testProbeDBCLIExitCodes() {
        XCTAssertEqual(ProbeDBCommand.run(["--bogus"]), 2)
    }

    func testProbeDBFlagParsing() {
        switch ProbeDBCommand.parseArguments(["--with-ax", "--no-interaction", "--interval-ms", "100"]) {
        case .success(let options):
            XCTAssertTrue(options.withAX)
            XCTAssertFalse(options.allowKeychainInteraction)
            XCTAssertEqual(options.intervalMs, 100)
            XCTAssertFalse(options.json)
        case .failure(let error):
            TestLog.fail("parse failed: \(error)")
        }

        switch ProbeDBCommand.parseArguments([]) {
        case .success(let options):
            XCTAssertFalse(options.withAX)
            XCTAssertTrue(options.allowKeychainInteraction)
        case .failure(let error):
            TestLog.fail("parse failed: \(error)")
        }
    }

    private struct Fixture {
        var dir: URL
        var path: String
        var store: PersistentChatStore
        var keystore: CountingKeystore
        var decryptor: ChatMessageDecryptor
        var key: SymmetricKey

        func cleanup() {
            try? FileManager.default.removeItem(at: dir)
        }

        func insertUser(pk: Int64, chatUUID: String, index: Int) throws {
            try exec("""
            INSERT INTO ZCHATMESSAGESTOREDMODEL
              (Z_PK, Z_OPT, ZCHATUUID, ZISUSERTURN, ZMESSAGEINDEX, ZBYTESIZE, ZMESSAGEUUID, ZHASTASKARTIFACTS, ZENCRYPTEDPROTOBYTES)
            VALUES (\(pk), 1, '\(chatUUID)', 1, \(index), 0, 'u\(pk)', 0, NULL);
            """)
        }

        func insertAssistant(
            pk: Int64,
            opt: Int,
            chatUUID: String,
            index: Int,
            text: String,
            extraVarints: [UInt64: UInt64] = [:],
            activityBlocks: Int = 0,
            messageUUID: String? = nil,
            protoMessageUUID: String? = nil
        ) throws {
            let rowUUID = messageUUID ?? "m\(pk)"
            let blob = try encrypt(
                text: text,
                chatUUID: chatUUID,
                extraVarints: extraVarints,
                activityBlocks: activityBlocks,
                nonceSeed: pk,
                messageUUID: protoMessageUUID ?? rowUUID
            )
            try exec("""
            INSERT INTO ZCHATINFOSTOREDMODEL (ZCHATUUID, ZROBINCONVERSATIONID)
            SELECT '\(chatUUID)', '' WHERE NOT EXISTS (SELECT 1 FROM ZCHATINFOSTOREDMODEL WHERE ZCHATUUID = '\(chatUUID)');
            """)
            try exec("""
            INSERT INTO ZCHATMESSAGESTOREDMODEL
              (Z_PK, Z_OPT, ZCHATUUID, ZISUSERTURN, ZMESSAGEINDEX, ZBYTESIZE, ZMESSAGEUUID, ZHASTASKARTIFACTS, ZENCRYPTEDPROTOBYTES)
            VALUES (\(pk), \(opt), '\(chatUUID)', 0, \(index), \(blob.count), '\(rowUUID)', 0, \(hexLiteral(blob)));
            """)
        }

        func encryptBlob(text: String, chatUUID: String, pk: Int64) throws -> Data {
            try encrypt(text: text, chatUUID: chatUUID, extraVarints: [:], activityBlocks: 0, nonceSeed: pk, messageUUID: "m\(pk)")
        }

        func execOn(path: String, _ sql: String) throws {
            var db: OpaquePointer?
            let openCode = sqlite3_open(path, &db)
            guard openCode == SQLITE_OK, let db else {
                if let db { sqlite3_close(db) }
                throw NSError(domain: "DBReplySourceTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "sqlite3_open failed"])
            }
            defer { sqlite3_close(db) }
            let code = sqlite3_exec(db, sql, nil, nil, nil)
            guard code == SQLITE_OK else {
                throw NSError(
                    domain: "DBReplySourceTests",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))]
                )
            }
        }

        func updateAssistant(pk: Int64, opt: Int, chatUUID: String, index: Int, text: String) throws {
            let blob = try encrypt(
                text: text,
                chatUUID: chatUUID,
                extraVarints: [:],
                activityBlocks: 0,
                nonceSeed: pk + Int64(opt),
                messageUUID: "m\(pk)"
            )
            try exec("""
            UPDATE ZCHATMESSAGESTOREDMODEL
            SET Z_OPT = \(opt), ZBYTESIZE = \(blob.count), ZENCRYPTEDPROTOBYTES = \(hexLiteral(blob))
            WHERE Z_PK = \(pk);
            """)
            _ = index
        }

        private func encrypt(
            text: String,
            chatUUID: String,
            extraVarints: [UInt64: UInt64],
            activityBlocks: Int,
            nonceSeed: Int64,
            messageUUID: String
        ) throws -> Data {
            let proto = ChatMessageProto.encodeForTesting(
                messageUUID: messageUUID,
                text: text,
                chatUUID: chatUUID,
                extraVarints: extraVarints,
                activityBlocks: activityBlocks
            )
            var nonce = Data(repeating: 0, count: 12)
            nonce[0] = UInt8(truncatingIfNeeded: nonceSeed)
            nonce[1] = UInt8(truncatingIfNeeded: nonceSeed >> 8)
            return try ArgoCrypt.encryptForTesting(plaintext: proto, key: key, nonce: nonce)
        }

        private func exec(_ sql: String) throws {
            var db: OpaquePointer?
            let openCode = sqlite3_open(path, &db)
            guard openCode == SQLITE_OK, let db else {
                if let db { sqlite3_close(db) }
                throw NSError(domain: "DBReplySourceTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "sqlite3_open failed"])
            }
            defer { sqlite3_close(db) }
            let code = sqlite3_exec(db, sql, nil, nil, nil)
            guard code == SQLITE_OK else {
                throw NSError(
                    domain: "DBReplySourceTests",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))]
                )
            }
        }
    }

    private func makeFixture() throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gemini-task-acp-dbreply-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("ChatInfo2.store").path
        try createEmptyStore(at: path)
        let store = PersistentChatStore(pathProvider: { path }, pathRefreshInterval: 15)
        let keystore = CountingKeystore(key: testKey)
        let decryptor = ChatMessageDecryptor(chatStore: store, keystore: keystore)
        return Fixture(dir: dir, path: path, store: store, keystore: keystore, decryptor: decryptor, key: testKey)
    }

    private func createEmptyStore(at path: String) throws {
        var db: OpaquePointer?
        let openCode = sqlite3_open(path, &db)
        guard openCode == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            throw NSError(domain: "DBReplySourceTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "sqlite3_open failed"])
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
        """
        let code = sqlite3_exec(db, sql, nil, nil, nil)
        guard code == SQLITE_OK else {
            throw NSError(domain: "DBReplySourceTests", code: 2, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
    }
}

private func hexLiteral(_ data: Data) -> String {
    "X'" + data.map { String(format: "%02X", $0) }.joined() + "'"
}
