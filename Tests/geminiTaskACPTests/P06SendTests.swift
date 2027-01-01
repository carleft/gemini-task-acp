import ApplicationServices
import Foundation

final class P06SendTests {
    func runAll() throws {
        testNewTaskTargetEvidence()
        testUnsettledTargetCannotBeRebound()
        testSendPressAtMostOnceEvenWhenAXErrors()
        try testFollowupSelectionRequiresExactChatUUID()
        try testArmBaselineDoesNotReuseStaleCursorsOnReadFailure()
        try testFailedSubmitDoesNotGrowSubmittedBaselineCache()
        testSidebarActionReadRejectsDualSelect()
        testSidebarActionReadRejectsTruncatedScan()
        testVerifiedTargetRejectsConcurrentChatRow()
        testSameChatTwoNewUserRowsFailClosed()
        testConfirmSendSkipsDismissOnCancel()
    }

    func testUnsettledTargetCannotBeRebound() {
        var row = SessionRecord(sessionId: "x", chatUUID: "c_A", cwd: "/tmp", model: "Neon",
                                title: "", createdAt: 1, updatedAt: 1, turnCount: 1)
        let ids = ChatIDNormalizer.seedCandidateIDs("A")
        XCTAssertFalse(LiveGeminiAXDriver.permitsTarget(ids, creating: true, rows: [row]))
        XCTAssertTrue(LiveGeminiAXDriver.permitsTarget(ids, creating: false, rows: [row]))
        row.chatUUID = ""
        row.unsettledTurn = UnsettledTurnMarker(chatUUID: "c_A", storeDevice: 1, storeInode: 2,
            userPK: 0, assistantPK: 0, registeredAt: 1, kind: .persistenceFailed)
        XCTAssertFalse(LiveGeminiAXDriver.permitsTarget(ids, creating: false, rows: [row]))
        XCTAssertTrue(LiveGeminiAXDriver.permitsTarget(["B"], creating: true, rows: [row]))
    }

    func testNewTaskTargetEvidence() {
        let check = SendSelectionGuard.newTaskReady
        XCTAssertFalse(check(.selected("A"), .selected("c_A"), true))
        XCTAssertFalse(check(.selected("A"), .selected("B"), false))
        XCTAssertFalse(check(.selected("A"), .unreadable, true))
        XCTAssertTrue(check(.selected("A"), .selected("B"), true))
        XCTAssertTrue(check(.selected("A"), .noneSelected, false))
    }

    private func makeTempDir(_ name: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    func testSendPressAtMostOnceEvenWhenAXErrors() {
        var sendPresses = 0
        let failed = SendButtonPressCoordinator.pressOnce(
            initial: 1,
            refresh: { 1 },
            validate: {},
            press: { _ in
                sendPresses += 1
                return AXError.cannotComplete.rawValue
            }
        )
        XCTAssertEqual(sendPresses, 1)
        XCTAssertEqual(failed, .failed(AXError.cannotComplete.rawValue))
    }

    func testFollowupSelectionRequiresExactChatUUID() throws {
        let guardCheck = SendSelectionGuard(
            target: .followup(exactChatUUID: "c_a"),
            clearCachedSelection: {},
            readSelection: { .selected("c_b") }
        )
        do {
            try guardCheck.validate()
            XCTFail("expected selection drift")
        } catch let err as DriverError {
            XCTAssertEqual(err.stage, .selectionDrifted)
        }
    }

    func testFailedSubmitDoesNotGrowSubmittedBaselineCache() throws {
        let dir = try makeTempDir("p06-fail-baseline")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbFile = dir.appendingPathComponent("chat.store")
        XCTAssertTrue(FileManager.default.createFile(atPath: dbFile.path, contents: Data()))
        let store = PersistentChatStore(pathProvider: { dbFile.path })
        let driver = LiveGeminiAXDriver(chatStore: store, sessions: SessionStore(directory: dir, environment: [:]))
        for i in 0..<65 {
            let chat = "c_fail_\(i)"
            driver.sync {
                let armed = driver.armBaseline(chatUUID: chat)
                driver.inFlightSubmittedBaseline = armed
                driver.inFlightSubmittedBaselineChat = chat
                driver.clearInFlightSubmittedBaselineUnlessSendPressed()
            }
        }
        XCTAssertEqual(driver.sync { driver.lastSubmittedBaselineByChat.count }, 0)
    }

    func testArmBaselineDoesNotReuseStaleCursorsOnReadFailure() throws {
        let dir = try makeTempDir("p06-arm")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbFile = dir.appendingPathComponent("chat.store")
        XCTAssertTrue(FileManager.default.createFile(atPath: dbFile.path, contents: Data()))
        let store = PersistentChatStore(pathProvider: { dbFile.path })
        let driver = LiveGeminiAXDriver(chatStore: store, sessions: SessionStore(directory: dir, environment: [:]))
        driver.sync {
            driver.baselines["c_existing"] = TurnBaseline(
                assistantByteSize: 0,
                dbAssistantIndex: 8,
                dbAssistantPK: 80,
                dbUserIndex: 9,
                dbUserPK: 90,
                requireNewUserRow: true,
                turnStartedAt: Date().timeIntervalSince1970,
                dbBaselineValid: true,
                storePath: dbFile.path
            )
        }
        let submitted = driver.sync { driver.armBaseline(chatUUID: "c_existing") }
        XCTAssertFalse(submitted.valid)
        XCTAssertEqual(driver.sync { driver.armedBaseline?.dbBaselineValid }, false)
    }

    func testSidebarActionReadRejectsTruncatedScan() {
        let stub = AXUIElementCreateApplication(0)
        let snapshot = SidebarButtonSnapshot(
            entries: [
                (element: stub, identifier: "sidebar.conversation.c_a", description: "", isSelected: true),
            ],
            scanComplete: false
        )
        XCTAssertEqual(SidebarSelectionActionRead.fromSnapshot(snapshot), .unreadable)
    }

    func testVerifiedTargetRejectsConcurrentChatRow() {
        let before = NewChatStoreSnapshot(
            maxChatRowID: 10,
            allChatUUIDs: ["c_old"],
            maxMessagePK: 100,
            emptyChatUUIDs: ["c_target_b"]
        )
        let created = Date().timeIntervalSinceReferenceDate
        let messages = [
            NewUserMessageCandidate(chatUUID: "c_other_c", chatRowID: 11, messagePK: 101, createdTimestamp: created),
        ]
        XCTAssertNil(NewChatBindingSupport.selectNewChatUUID(
            before: before,
            newUserMessages: messages,
            newChatRows: [],
            sidebar: [],
            prewarmedPlaceholderUUID: "c_target_b",
            selectedSidebarUUID: "c_target_b",
            allowPriority2: true,
            allowPriority2WithoutMessages: true,
            allowSidebarFallback: false
        ))
        let targetOnly = [
            NewUserMessageCandidate(chatUUID: "c_target_b", chatRowID: 11, messagePK: 102, createdTimestamp: created),
        ]
        XCTAssertEqual(
            NewChatBindingSupport.selectNewChatUUID(
                before: before,
                newUserMessages: targetOnly,
                newChatRows: [],
                sidebar: [],
                prewarmedPlaceholderUUID: "c_target_b",
                selectedSidebarUUID: "c_target_b",
                allowPriority2: false,
                allowPriority2WithoutMessages: false,
                allowSidebarFallback: false
            ),
            "c_target_b"
        )
    }

    func testSameChatTwoNewUserRowsFailClosed() {
        let before = NewChatStoreSnapshot(maxChatRowID: 1, allChatUUIDs: [], maxMessagePK: 0, emptyChatUUIDs: [])
        let created = Date().timeIntervalSinceReferenceDate
        let messages = [
            NewUserMessageCandidate(chatUUID: "c_one", chatRowID: 2, messagePK: 1, createdTimestamp: created),
            NewUserMessageCandidate(chatUUID: "c_one", chatRowID: 2, messagePK: 2, createdTimestamp: created + 1),
        ]
        XCTAssertFalse(NewChatBindingSupport.hasUniqueEligibleNewUserRow(
            messages,
            before: before,
            verifiedTargetUUID: nil,
            prewarmedPlaceholderUUID: nil
        ))
        XCTAssertFalse(NewChatBindingSupport.hasUniqueEligibleNewUserRow(
            messages,
            before: before,
            verifiedTargetUUID: "c_one",
            prewarmedPlaceholderUUID: "c_one"
        ))
    }

    func testConfirmSendSkipsDismissOnCancel() {
        var dismissCalls = 0
        let confirmed = SendConfirmCoordinator.confirmSend(
            waitPrimary: { false },
            dismissBackup: {
                dismissCalls += 1
                return true
            },
            waitAfterDismiss: { true },
            isCancelled: { true }
        )
        XCTAssertFalse(confirmed)
        XCTAssertEqual(dismissCalls, 0)
    }

    func testSidebarActionReadRejectsDualSelect() {
        let stub = AXUIElementCreateApplication(0)
        let snapshot = SidebarButtonSnapshot(entries: [
            (element: stub, identifier: "sidebar.conversation.c_a", description: "", isSelected: true),
            (element: stub, identifier: "sidebar.conversation.c_b", description: "", isSelected: true),
        ])
        XCTAssertEqual(SidebarSelectionActionRead.fromSnapshot(snapshot), .unreadable)
        XCTAssertEqual(
            SidebarSelectionActionRead.fromSnapshot(
                SidebarButtonSnapshot(entries: [
                    (element: stub, identifier: "sidebar.conversation.c_a", description: "", isSelected: true),
                ])
            ),
            .selected("c_a")
        )
        let mixed = sidebarActionSnapshotFromNodeReads([
            (identifier: "c_a", buttonSelected: true, valueSelected: false, rowSelected: false),
            (identifier: "c_b", buttonSelected: false, valueSelected: false, rowSelected: true),
        ])
        XCTAssertEqual(SidebarSelectionActionRead.fromSnapshot(mixed), .unreadable)
    }
}