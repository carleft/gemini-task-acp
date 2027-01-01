import CryptoKit
import Foundation
import SQLite3

final class P06StopTests {
    func runAll() throws {
        testTurnControlStopClaimAtMostOnce()
        testTurnStopCoordinatorDedupesAcrossPaths()
        testHasEligibleUserRowRequiresBaselineProgress()
        testShouldRefuseStopWhenNewUserTurnStarted()
        testStopTurnRequiresDBConfirmationNotButtonAlone()
        testStopResultLogTokenReflectsEvidence()
        try testTurnStateUnknownWhenLatestUserRowHasNoCiphertext()
        try testUserProgressIsVerifiableAcrossFilteredAndRawQueries()
        testBuildMarkerPinsStoreIdentityFromBaselineNotLiveBinding()
        try testReplacementStoreCannotAdoptUnconfirmedSend()
        try testCommittedBaselineObservationRejectsStoreSwap()
        testBuildMarkerPinsTurnStartedAtFromBaseline()
        testUnknownSettledClearanceVersusStopTerminal()
    }

    private func testUnknownSettledClearanceVersusStopTerminal() {
        let user = MessageMeta(
            pk: 12, opt: 0, isUser: true, messageIndex: 3, byteSize: 1, messageUUID: "u2", hasTaskArtifacts: false
        )
        let assistant = AssistantMessageMeta(
            pk: 13, opt: 1, messageIndex: 4, byteSize: 10, messageUUID: "a2", hasTaskArtifacts: false
        )
        let baseline = StopTurnBaseline(userPK: 10, assistantPK: 11)
        let unknownDelivered = DBReplySnapshotCombiner.combine([
            cachedRow(
                pk: 13,
                completenessLabel: "complete",
                completionSignal: .unknown,
                rawCompletionSignal: .complete,
                remyTaskComplete: true,
                deliveryStatusUnknownBranch: true
            ),
        ])
        XCTAssertEqual(unknownDelivered.resultEvidence, .unknown)
        XCTAssertEqual(unknownDelivered.completionSignal, .unknown)
        XCTAssertEqual(unknownDelivered.rawCompletionSignal, .complete)
        let unknownRunning = DBReplySnapshotCombiner.combine([
            cachedRow(
                pk: 15,
                completenessLabel: "complete",
                completionSignal: .unknown,
                rawCompletionSignal: .streaming,
                deliveryStatusUnknownBranch: true,
                goalStatus: .running
            ),
        ])
        let unknownRunningResult = DBReplyReadResult.decrypted(unknownRunning)
        XCTAssertFalse(StopConversationCoordinator.isDBSettledForClearance(
            latestUserMeta: user,
            latestAssistantMeta: AssistantMessageMeta(
                pk: 15, opt: 1, messageIndex: 6, byteSize: 10, messageUUID: "a4", hasTaskArtifacts: false
            ),
            latestAssistantResult: unknownRunningResult,
            baseline: baseline
        ))
        let truncatedComplete = DBReplySnapshotCombiner.combine([
            cachedRow(
                pk: 16,
                completenessLabel: "complete",
                completionSignal: .streaming,
                rawCompletionSignal: .complete,
                remyTaskComplete: true,
                deliveryStatusUnknownBranch: true,
                controlPlaneTruncated: true
            ),
        ])
        XCTAssertTrue(StopConversationCoordinator.isDBSettledForClearance(
            latestUserMeta: user,
            latestAssistantMeta: AssistantMessageMeta(
                pk: 16, opt: 1, messageIndex: 7, byteSize: 10, messageUUID: "a5", hasTaskArtifacts: false
            ),
            latestAssistantResult: .decrypted(truncatedComplete),
            baseline: baseline
        ))
        let unknownResult = DBReplyReadResult.decrypted(unknownDelivered)
        XCTAssertFalse(StopConversationCoordinator.isDBTerminal(
            latestUserMeta: user,
            latestAssistantMeta: assistant,
            latestAssistantResult: unknownResult,
            baseline: baseline
        ))
        XCTAssertTrue(StopConversationCoordinator.isDBSettledForClearance(
            latestUserMeta: user,
            latestAssistantMeta: assistant,
            latestAssistantResult: unknownResult,
            baseline: baseline
        ))
        let stoppedResidualConsent = DBReplySnapshotCombiner.combine([
            cachedRow(
                pk: 14,
                completenessLabel: "complete",
                completionSignal: .stopped,
                wasStopped: true,
                hasToolConsentBlock: true,
                goalStatus: .blocked
            ),
        ])
        XCTAssertTrue(stoppedResidualConsent.wasStopped)
        XCTAssertTrue(StopConversationCoordinator.isDBSettledForClearance(
            latestUserMeta: user,
            latestAssistantMeta: AssistantMessageMeta(
                pk: 14, opt: 1, messageIndex: 5, byteSize: 10, messageUUID: "a3", hasTaskArtifacts: false
            ),
            latestAssistantResult: .decrypted(stoppedResidualConsent),
            baseline: baseline
        ))
    }

    private func cachedRow(
        pk: Int64,
        completenessLabel: String = "unspecified",
        completionSignal: DBCompletionSignal = .unknown,
        rawCompletionSignal: DBCompletionSignal? = nil,
        remyTaskComplete: Bool = false,
        deliveryStatusUnknownBranch: Bool = false,
        wasStopped: Bool = false,
        hasToolConsentBlock: Bool = false,
        goalStatus: RemyGoalStatus = .unspecified,
        controlPlaneTruncated: Bool = false
    ) -> CachedDecodedRow {
        CachedDecodedRow(
            chatUUID: "c_clear",
            pk: pk,
            opt: 1,
            messageIndex: Int(pk),
            byteSize: 10,
            hasTaskArtifacts: false,
            text: "body",
            normalizedText: "body",
            activityBlockCount: 0,
            thoughtField19Count: 0,
            thoughtField21Count: 0,
            topLevelVarints: [:],
            keyVersion: 1,
            cipherBytes: 10,
            plainBytes: 10,
            thoughtLines: [],
            completionSignal: completionSignal,
            rawCompletionSignal: rawCompletionSignal ?? completionSignal,
            completenessLabel: completenessLabel,
            segmentLabel: "final",
            wasStopped: wasStopped,
            abortReasonLabel: "unspecified",
            deliveryStatusLabel: "unspecified",
            deliveryStatusCode: remyTaskComplete ? 2 : nil,
            hasDeliveryFailure: false,
            deliveryFailureRetryable: false,
            hasNonUserAbort: false,
            waitingForUser: false,
            hasToolConsentBlock: hasToolConsentBlock,
            hasElicitationsBlock: false,
            goalStatusLabel: goalStatus.label,
            modelName: "Neon",
            goalStatus: goalStatus,
            remyTaskComplete: remyTaskComplete,
            controlPlaneTruncated: controlPlaneTruncated,
            deliveryStatusUnknownBranch: deliveryStatusUnknownBranch,
            resultEvidence: (deliveryStatusUnknownBranch || controlPlaneTruncated) ? .unknown : .none
        )
    }

    private func testReplacementStoreCannotAdoptUnconfirmedSend() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("original.store")
        let replacement = root.appendingPathComponent("replacement.store")
        for file in [original, replacement] {
            try createP06StopTestStore(at: file.path)
            try insertP06User(path: file.path, pk: 10, chatUUID: "c_same", index: 1, ciphertextHex: "X'01'")
        }
        let store = PersistentChatStore(pathProvider: { original.path })
        let driver = LiveGeminiAXDriver(chatStore: store, sessions: SessionStore(directory: root, environment: [:]))
        let (_, first) = try store.verifiedSnapshot { _ in () }
        let pinned = StopTurnBaseline(userPK: 10, assistantPK: 0, generation: first.generation,
                                      storePath: first.path, storeDevice: first.device, storeInode: first.inode)
        do {
            _ = try driver.submit(existingChatUUID: "c_same", mountDir: "", model: "", prompt: "test",
                                  attachments: [], shouldCancel: nil, performSubmit: {
                driver.armedBaseline = TurnBaseline(assistantByteSize: 0, storePath: first.path,
                    storeGeneration: first.generation, storeDevice: first.device, storeInode: first.inode)
                XCTAssertTrue(driver.verifyArmedStore())
                driver.inFlightSubmittedBaselineChat = "c_same"
                driver.inFlightSubmittedBaseline = pinned
                driver.submitSendPressAttempted = true
                try FileManager.default.moveItem(at: original, to: root.appendingPathComponent("old.store"))
                try FileManager.default.moveItem(at: replacement, to: original)
                XCTAssertFalse(driver.verifyArmedStore())
                throw DriverError(message: "unconfirmed")
            })
            XCTFail("expected uncertain Send")
        } catch let error as DriverError { XCTAssertTrue(error.maybeSent) }
        let marker = TurnIsolationCoordinator.buildMarker(driver: driver, chatUUID: "c_same", kind: .maybeSent)
        XCTAssertEqual(marker.storeInode, first.inode)
        XCTAssertEqual(marker.userPK, 10)
        XCTAssertFalse(driver.confirmUnsettledTurnTerminal(chatUUID: "c_same", marker: marker))
        let decryptor = ChatMessageDecryptor(chatStore: store, keystore: StaticTestKeystore(key: SymmetricKey(size: .bits256)))
        try insertP06User(path: original.path, pk: 12, chatUUID: "c_same", index: 3, ciphertextHex: "X'01'")
        XCTAssertEqual(StopConversationCoordinator.turnState(chatUUID: "c_same", chatStore: store,
                       decryptor: decryptor, baseline: pinned), .unknown)
    }

    private func testTurnControlStopClaimAtMostOnce() {
        let control = TurnControl()
        XCTAssertTrue(control.claimStopConversation())
        XCTAssertFalse(control.claimStopConversation())
    }

    private func testTurnStopCoordinatorDedupesAcrossPaths() {
        let driver = RecordingStopDriver()
        let control = TurnControl()
        XCTAssertTrue(TurnStopCoordinator.stopIfNeeded(
            driver: driver, chatUUID: "c1", control: control, selectedOnly: false))
        XCTAssertFalse(TurnStopCoordinator.stopIfNeeded(
            driver: driver, chatUUID: "c1", control: control, selectedOnly: true))
        XCTAssertEqual(driver.stopConversationCalls, 1)
        XCTAssertEqual(control.lastStopEvidence()?.stopConfirmed, true)
    }

    private func testHasEligibleUserRowRequiresBaselineProgress() {
        let user = MessageMeta(
            pk: 105, opt: 0, isUser: true, messageIndex: 1, byteSize: 1, messageUUID: "u", hasTaskArtifacts: false
        )
        let baseline = StopTurnBaseline(userPK: 100, assistantPK: 101)
        XCTAssertTrue(StopConversationCoordinator.hasEligibleUserRow(latestUser: user, baseline: baseline))
        XCTAssertFalse(StopConversationCoordinator.hasEligibleUserRow(
            latestUser: user,
            baseline: StopTurnBaseline(userPK: 105, assistantPK: 101)
        ))
        XCTAssertFalse(StopConversationCoordinator.hasEligibleUserRow(latestUser: nil, baseline: baseline))
    }

    private func testShouldRefuseStopWhenNewUserTurnStarted() {
        let turnBaseline = StopTurnBaseline(userPK: 0, assistantPK: 0)
        let sameTurn = MessageMeta(
            pk: 10, opt: 0, isUser: true, messageIndex: 1, byteSize: 1, messageUUID: "u1", hasTaskArtifacts: false
        )
        let nextTurn = MessageMeta(
            pk: 11, opt: 0, isUser: true, messageIndex: 2, byteSize: 1, messageUUID: "u2", hasTaskArtifacts: false
        )
        XCTAssertTrue(StopConversationCoordinator.uniqueUser([sameTurn], baseline: turnBaseline))
        XCTAssertFalse(StopConversationCoordinator.uniqueUser([sameTurn, nextTurn], baseline: turnBaseline))
        var following = nextTurn
        following.messageIndex = sameTurn.messageIndex + 2
        let followup = StopTurnBaseline(userPK: sameTurn.pk, assistantPK: 0)
        XCTAssertTrue(StopConversationCoordinator.uniqueUser([sameTurn, following], baseline: followup))
        XCTAssertFalse(StopConversationCoordinator.uniqueUser([following], baseline: followup))
    }

    private func testStopTurnRequiresDBConfirmationNotButtonAlone() {
        var axCalls = 0
        let result = StopConversationCoordinator.stopTurn(
            chatUUID: "c_stream",
            preflight: { nil },
            performAXStop: { axCalls += 1; return true },
            confirmAfterAX: { false },
            postTerminalCheck: { false }
        )
        XCTAssertEqual(axCalls, 1)
        XCTAssertEqual(result.evidence.outcome, .axPressedUnconfirmed)
        XCTAssertFalse(result.evidence.stopConfirmed)
        XCTAssertTrue(result.evidence.axPressed)
        XCTAssertFalse(result.legacySuccess)
    }

    private func testStopResultLogTokenReflectsEvidence() {
        let control = TurnControl()
        XCTAssertEqual(TurnStopCoordinator.stopResultLogToken(control: control, requested: false), "-")
        control.recordStopEvidence(StopTurnEvidence(
            outcome: .axPressedUnconfirmed, stopConfirmed: false, axPressed: true
        ))
        XCTAssertEqual(TurnStopCoordinator.stopResultLogToken(control: control, requested: true), "0")
        control.recordStopEvidence(StopTurnEvidence(
            outcome: .confirmedTerminal, stopConfirmed: true, axPressed: true
        ))
        XCTAssertEqual(TurnStopCoordinator.stopResultLogToken(control: control, requested: true), "1")
    }

    private func testTurnStateUnknownWhenLatestUserRowHasNoCiphertext() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("p06-stop-null-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let storePath = dir.appendingPathComponent("ChatInfo2.store").path
        let key = SymmetricKey(size: .bits256)
        try createP06StopTestStore(at: storePath)
        try insertP06User(path: storePath, pk: 10, chatUUID: "c_pending", index: 1, ciphertextHex: "X'01'")
        try insertP06Assistant(path: storePath, pk: 11, chatUUID: "c_pending", index: 2, key: key)
        try insertP06User(path: storePath, pk: 12, chatUUID: "c_pending", index: 3, ciphertextHex: "X'01'")
        try insertP06Assistant(path: storePath, pk: 13, chatUUID: "c_pending", index: 4, key: key)
        try insertP06User(path: storePath, pk: 14, chatUUID: "c_pending", index: 5, ciphertextHex: "NULL")

        let chatStore = PersistentChatStore(pathProvider: { storePath }, pathRefreshInterval: 60)
        let decryptor = ChatMessageDecryptor(chatStore: chatStore, keystore: StaticTestKeystore(key: key))
        let baseline = StopTurnBaseline(userPK: 10, assistantPK: 11)
        XCTAssertEqual(
            StopConversationCoordinator.turnState(
                chatUUID: "c_pending",
                chatStore: chatStore,
                decryptor: decryptor,
                baseline: baseline
            ),
            .unknown
        )
        XCTAssertFalse(StopConversationCoordinator.shouldSkipAXStop(
            chatUUID: "c_pending",
            chatStore: chatStore,
            decryptor: decryptor,
            baseline: baseline
        ))
    }

    private func testUserProgressIsVerifiableAcrossFilteredAndRawQueries() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("p06-stop-verify-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let storePath = dir.appendingPathComponent("ChatInfo2.store").path
        try createP06StopTestStore(at: storePath)
        try insertP06User(path: storePath, pk: 10, chatUUID: "c_ok", index: 1, ciphertextHex: "X'01'")
        try insertP06User(path: storePath, pk: 12, chatUUID: "c_ok", index: 3, ciphertextHex: "X'01'")

        let reader = try ChatStoreReader(path: storePath)
        let baseline = StopTurnBaseline(userPK: 10, assistantPK: 11)
        try reader.withReadSnapshot {
            XCTAssertTrue(try StopConversationCoordinator.userProgressIsVerifiable(
                reader: reader, chatUUID: "c_ok", baseline: baseline
            ))
        }
        try insertP06User(path: storePath, pk: 16, chatUUID: "c_hidden", index: 3, ciphertextHex: "X'01'")
        try insertP06User(path: storePath, pk: 18, chatUUID: "c_hidden", index: 5, ciphertextHex: "NULL")
        try insertP06User(path: storePath, pk: 20, chatUUID: "c_empty", index: 2, ciphertextHex: "X''")
        try insertP06User(path: storePath, pk: 21, chatUUID: "c_empty", index: 3, ciphertextHex: "X'01'")
        let reader2 = try ChatStoreReader(path: storePath)
        let hiddenBaseline = StopTurnBaseline(userPK: 16, assistantPK: 0)
        try reader2.withReadSnapshot {
            XCTAssertFalse(try StopConversationCoordinator.userProgressIsVerifiable(
                reader: reader2, chatUUID: "c_empty", baseline: hiddenBaseline
            ))
            XCTAssertFalse(try StopConversationCoordinator.userProgressIsVerifiable(
                reader: reader2, chatUUID: "c_hidden", baseline: hiddenBaseline
            ))
        }
    }

    private func testBuildMarkerPinsTurnStartedAtFromBaseline() {
        let driver = PinningMarkerDriver()
        let marker = TurnIsolationCoordinator.buildMarker(
            driver: driver,
            chatUUID: "c_A",
            kind: .maybeSent
        )
        XCTAssertEqual(marker.turnStartedAt, 1_700)
    }

    private func testCommittedBaselineObservationRejectsStoreSwap() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("original.store")
        let replacement = root.appendingPathComponent("replacement.store")
        let key = SymmetricKey(size: .bits256)
        for file in [original, replacement] {
            try createP06StopTestStore(at: file.path)
            try insertP06User(path: file.path, pk: 10, chatUUID: "c_obs", index: 1, ciphertextHex: "X'01'")
            try insertP06Assistant(path: file.path, pk: 11, chatUUID: "c_obs", index: 2, key: key, text: "baseline")
        }
        try insertP06Assistant(
            path: replacement.path,
            pk: 23,
            chatUUID: "c_obs",
            index: 4,
            key: key,
            text: "replacement-reply"
        )
        try insertP06User(path: replacement.path, pk: 22, chatUUID: "c_obs", index: 3, ciphertextHex: "X'01'")
        let store = PersistentChatStore(pathProvider: { original.path })
        let driver = LiveGeminiAXDriver(
            keystore: StaticTestKeystore(key: key),
            chatStore: store,
            sessions: SessionStore(directory: root, environment: [:])
        )
        let (_, first) = try store.verifiedSnapshot { _ in () }
        let turnStart = Date().timeIntervalSince1970
        driver.baselines["c_obs"] = TurnBaseline(
            assistantByteSize: 0,
            dbAssistantIndex: 2,
            dbAssistantPK: 11,
            dbUserIndex: 1,
            dbUserPK: 10,
            requireNewUserRow: true,
            turnStartedAt: turnStart,
            dbBaselineValid: true,
            storePath: first.path,
            storeGeneration: first.generation,
            storeDevice: first.device,
            storeInode: first.inode
        )
        try FileManager.default.moveItem(at: original, to: root.appendingPathComponent("old.store"))
        try FileManager.default.moveItem(at: replacement, to: original)
        let obs = driver.dbAwareObservation(chatUUID: "c_obs")
        XCTAssertEqual(obs.dbDiagnostic, TurnDBDiagnostics.storeIdentityMismatch)
        XCTAssertNotNil(obs.error)
        XCTAssertFalse(obs.markdown.contains("replacement-reply"))
    }

    private func testBuildMarkerPinsStoreIdentityFromBaselineNotLiveBinding() {
        let driver = PinningMarkerDriver()
        let marker = TurnIsolationCoordinator.buildMarker(
            driver: driver,
            chatUUID: "c_A",
            kind: .maybeSent
        )
        XCTAssertEqual(marker.storeDevice, 11)
        XCTAssertEqual(marker.storeInode, 22)
        XCTAssertEqual(marker.userPK, 5)
        XCTAssertEqual(marker.assistantPK, 6)
    }
}

private final class RecordingStopDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.01
    var stopConversationCalls = 0

    func health() -> EnvironmentReport { EnvironmentReport() }
    func currentModelName() -> String? { "Neon" }
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        existingChatUUID.isEmpty ? "c1" : existingChatUUID
    }

    func observation(chatUUID: String) -> TurnObservation {
        _ = chatUUID
        return TurnObservation(markdown: "", stopVisible: false, byteSize: 0)
    }

    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
        _ = chatUUID
        _ = allow
        _ = expected
        return .success
    }

    func stopConversation(chatUUID: String) -> Bool {
        _ = chatUUID
        stopConversationCalls += 1
        return true
    }

    func lastStopEvidence() -> StopTurnEvidence? {
        StopTurnEvidence(outcome: .confirmedTerminal, stopConfirmed: true, axPressed: true)
    }
}

private final class PinningMarkerDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.01

    func health() -> EnvironmentReport { EnvironmentReport() }
    func currentModelName() -> String? { "Neon" }
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String { "c_A" }
    func observation(chatUUID: String) -> TurnObservation {
        TurnObservation(markdown: "", stopVisible: false, byteSize: 0)
    }
    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult { .success }
    func stopConversation(chatUUID: String) -> Bool { true }

    func unsettledTurnBaseline(chatUUID: String) -> StopTurnBaseline? {
        StopTurnBaseline(
            userPK: 5,
            assistantPK: 6,
            storeDevice: 11,
            storeInode: 22,
            turnStartedAt: 1_700
        )
    }

    func storeIdentity(forChatUUID chatUUID: String) -> (UInt64, UInt64)? {
        _ = chatUUID
        return (99, 99)
    }
}

private func createP06StopTestStore(at path: String) throws {
    var db: OpaquePointer?
    guard sqlite3_open(path, &db) == SQLITE_OK, let db else {
        if let db { sqlite3_close(db) }
        throw NSError(domain: "P06StopTests", code: 1)
    }
    defer { sqlite3_close(db) }
    let sql = """
    CREATE TABLE ZCHATINFOSTOREDMODEL (Z_PK INTEGER PRIMARY KEY, ZCHATUUID TEXT UNIQUE, ZROBINCONVERSATIONID TEXT);
    CREATE TABLE ZCHATMESSAGESTOREDMODEL (
      Z_PK INTEGER PRIMARY KEY, Z_OPT INTEGER, ZCHATUUID TEXT, ZISUSERTURN INTEGER,
      ZMESSAGEINDEX INTEGER, ZBYTESIZE INTEGER, ZMESSAGEUUID TEXT, ZHASTASKARTIFACTS INTEGER,
      ZENCRYPTEDPROTOBYTES BLOB
    );
    """
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
        throw NSError(domain: "P06StopTests", code: 2)
    }
}

private func insertP06User(path: String, pk: Int64, chatUUID: String, index: Int, ciphertextHex: String) throws {
    var db: OpaquePointer?
    guard sqlite3_open(path, &db) == SQLITE_OK, let db else {
        if let db { sqlite3_close(db) }
        throw NSError(domain: "P06StopTests", code: 3)
    }
    defer { sqlite3_close(db) }
    let sql = """
    INSERT OR IGNORE INTO ZCHATINFOSTOREDMODEL (ZCHATUUID, ZROBINCONVERSATIONID) VALUES ('\(chatUUID)', '');
    INSERT INTO ZCHATMESSAGESTOREDMODEL
      (Z_PK, Z_OPT, ZCHATUUID, ZISUSERTURN, ZMESSAGEINDEX, ZBYTESIZE, ZMESSAGEUUID, ZHASTASKARTIFACTS, ZENCRYPTEDPROTOBYTES)
    VALUES (\(pk), 1, '\(chatUUID)', 1, \(index), 1, 'u\(pk)', 0, \(ciphertextHex));
    """
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
        throw NSError(domain: "P06StopTests", code: 4)
    }
}

private func insertP06Assistant(
    path: String,
    pk: Int64,
    chatUUID: String,
    index: Int,
    key: SymmetricKey,
    complete: Bool = true,
    text: String = ""
) throws {
    let completeness: ChatMessageCompletenessState = complete ? .complete : .partial
    let body = text.isEmpty ? "reply \(pk)" : text
    let proto = ChatMessageProto.encodeForTesting(
        messageUUID: "m\(pk)",
        text: body,
        chatUUID: chatUUID,
        completenessState: completeness
    )
    var nonce = Data(repeating: 0, count: 12)
    nonce[0] = UInt8(truncatingIfNeeded: pk)
    let blob = try ArgoCrypt.encryptForTesting(plaintext: proto, key: key, nonce: nonce)
    let hex = "X'" + blob.map { String(format: "%02X", $0) }.joined() + "'"
    try insertP06User(path: path, pk: pk, chatUUID: chatUUID, index: index, ciphertextHex: hex)
    var db: OpaquePointer?
    guard sqlite3_open(path, &db) == SQLITE_OK, let db else {
        if let db { sqlite3_close(db) }
        throw NSError(domain: "P06StopTests", code: 5)
    }
    defer { sqlite3_close(db) }
    let fix = "UPDATE ZCHATMESSAGESTOREDMODEL SET ZISUSERTURN = 0 WHERE Z_PK = \(pk);"
    guard sqlite3_exec(db, fix, nil, nil, nil) == SQLITE_OK else {
        throw NSError(domain: "P06StopTests", code: 6)
    }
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