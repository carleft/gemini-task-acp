import Foundation
import SQLite3

final class NewChatBindingTests {
    func runAll() throws {
        try testProvisionalSiblingPreventsNewChatBinding()
        try testProvisionalUserRowsCannotProveSend()
        try testCancelledSendUsesOnlyPostPressRows()
        try testReaderLoadsAllChatUUIDsAndEmptyPlaceholders()
        try testPrewarmPlaceholderRejectsOldSidebarBackfillAndConcurrentRows()
        try testNonPrewarmNewChatSelectsNewRow()
        testTwoStageNoNewRowTimeout()
        try testEmptyChatExcludesHistoricalZOpt2()
        testStage1ClockIgnoresSlowSendTurnStartedAt()
        testUserRowConfirmedFromReadPathAdvancesStage2()
        testTurnTracePendingTimeoutDiagnostics()
        try testCaptureAXRequirementSingleMessageNeedsNoSidebar()
        try testCaptureAXRequirementConcurrentMessagesNeedSelectedOnce()
        try testSidebarCandidateBuildLinearWith250Rows()
        try testCaptureAXRequirementPrewarmedConcurrentNeedsNoSidebar()
        try testCaptureAXRequirementTwoRowsSameChatUUIDNeedsNoSidebar()
        try testConcurrentMessagesAmbiguousFallbackGating()
        try testCaptureAXRequirementPriority2TwoReadyNeedsSelectedUUID()
        try testCaptureAXRequirementFullSidebarWhenNoDBCandidates()
        try testSidebarChatMetasBatchedLookup()
        testSidebarCandidatesKeepFirstSelected()
        testAssistantRowObservedWithoutSnapshotFallsBackToPending()
        testAssistantRowObservedSkipsStage2TimeoutWhenSnapshotPresent()
        try testCaptureChatUUIDCancelReturnsDBRowWithoutTimeoutProbe()
        try testCaptureChatUUIDCancelThrowsWhenNoDBRow()
        try testCaptureChatUUIDCancelRejectsForeignChatWhenTargetPinned()
        testFailedTurnEmptyBindingSuppressedAfterRetry()
        try testCaptureChatUUIDHasUserRowFastReturnSkipsRetry()
        try testSelectNewChatUUIDFailClosedWhenAmbiguous()
        try testUnpinnedHighZOptReusedChatConflictsWithBrandNewFreshRow()
        try testUnpinnedHighZOptReusedChatConflictsWithBrandNewProvisionalRow()
        try testHistoricalBackfillOnHighZOptZeroRowDoesNotBlockBrandNewBind()
        try testPinnedHighZOptEmptyChatBindsDespiteConcurrentBrandNew()
        try testPriority1PlaceholderStillBindsUnpinned()
    }

    func testProvisionalSiblingPreventsNewChatBinding() throws {
        for payload in ["NULL", "X''"] {
            let fixture = try makeFixture(includePrewarmPlaceholder: false)
            defer { fixture.cleanup() }
            let driver = LiveGeminiAXDriver(chatStore: PersistentChatStore(pathProvider: { fixture.path }),
                sessions: SessionStore(directory: fixture.directory, environment: [:]))
            let initial = try driver.snapshotStoreBeforeNewChat()
            let before = initial.bindingSnapshot
            let when = Date().timeIntervalSinceReferenceDate
            try fixture.insertChat(pk: 211, uuid: "c_pending", zOpt: 1)
            try fixture.insertChat(pk: 212, uuid: "c_other", zOpt: 1)
            _ = driver.armBaseline(chatUUID: "c_pending")
            _ = try driver.prepareNewChatPress(before: before, target: nil, minCreated: when - 1)
            driver.submitSendPressAttempted = true
            try fixture.insertMessage(pk: before.maxMessagePK + 1, chatUUID: "c_pending", isUser: true, createdTime: when)
            try fixture.exec("UPDATE ZCHATMESSAGESTOREDMODEL SET ZENCRYPTEDPROTOBYTES=\(payload) WHERE ZCHATUUID='c_pending'")
            try fixture.insertMessage(pk: before.maxMessagePK + 2, chatUUID: "c_other", isUser: true, createdTime: when)
            XCTAssertFalse(driver.hasNewEligibleUserRow(before: before, minCreatedTimestamp: when - 1))
            XCTAssertNil(driver.recoverCancelledSend(existingChatUUID: ""))
            XCTAssertTrue(driver.baselines.isEmpty)
            XCTAssertTrue(driver.hasNewEligibleUserRow(before: before, minCreatedTimestamp: when - 1, verifiedTargetUUID: "c_other"))
            do {
                _ = try driver.captureChatUUID(before: before, turnStartedAt: Date(), shouldCancel: { true })
                XCTFail("ambiguous chats")
            } catch let error as DriverError { XCTAssertEqual(error.kind, .axLockCancelled) }
        }
    }

    func testProvisionalUserRowsCannotProveSend() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let store = PersistentChatStore(pathProvider: { fixture.path })
        let driver = LiveGeminiAXDriver(chatStore: store)
        let target = "c_rowid50"
        let reader = try ChatStoreReader(path: fixture.path)
        let pk = (try reader.maxMessagePK() ?? 0) + 1
        let when = Date().timeIntervalSinceReferenceDate
        _ = driver.armBaseline(chatUUID: target)
        guard let prior = driver.armedBaseline, prior.dbBaselineValid else { XCTFail("baseline"); return }
        try driver.verifyFollowupPress(chatUUID: target, baseline: prior)
        try fixture.insertMessage(pk: pk, chatUUID: target, isUser: true, createdTime: when)
        for payload in ["NULL", "X''"] {
            try fixture.exec("UPDATE ZCHATMESSAGESTOREDMODEL SET ZENCRYPTEDPROTOBYTES=\(payload) WHERE Z_PK=\(pk)")
            XCTAssertFalse(driver.armBaseline(chatUUID: target).valid)
            do {
                try driver.verifyFollowupPress(chatUUID: target, baseline: prior)
                XCTFail("pre-existing provisional user must prevent the press")
            } catch is BindingError {}
        }
        try fixture.exec("UPDATE ZCHATMESSAGESTOREDMODEL SET ZENCRYPTEDPROTOBYTES=X'01' WHERE Z_PK=\(pk)")
        guard let failed = driver.armedBaseline else { XCTFail("missing failed baseline"); return }
        XCTAssertFalse(driver.confirmedUserRow(chatUUID: target, baseline: failed))
        XCTAssertTrue(driver.confirmedUserRow(chatUUID: target, baseline: prior))
        try fixture.insertMessage(pk: pk + 1, chatUUID: target, isUser: true, createdTime: when)
        try fixture.exec("UPDATE ZCHATMESSAGESTOREDMODEL SET ZENCRYPTEDPROTOBYTES=NULL WHERE Z_PK=\(pk + 1)")
        XCTAssertFalse(driver.confirmedUserRow(chatUUID: target, baseline: prior))
    }

    func testCancelledSendUsesOnlyPostPressRows() throws {
        for mode in ["foreignOnly", "new", "followup", "pinned"] {
            let fixture = try makeFixture()
            defer { fixture.cleanup() }
            let store = PersistentChatStore(pathProvider: { fixture.path })
            let sessions = SessionStore(directory: fixture.directory, environment: [:])
            let driver = LiveGeminiAXDriver(chatStore: store, sessions: sessions)
            let existing = mode == "followup" ? "c_rowid50" : ""
            let expected = existing.isEmpty ? "c_prewarm_placeholder" : existing
            let now = Date().timeIntervalSinceReferenceDate
            var cancelled = false
            do {
                let result = try driver.submit(existingChatUUID: existing, mountDir: "", model: "", prompt: "x",
                    attachments: [], shouldCancel: { cancelled }, performSubmit: {
                        let initial = try driver.snapshotStoreBeforeNewChat()
                        let pk = initial.maxMessagePK + 1
                        try fixture.insertChat(pk: 211, uuid: "c_foreign", zOpt: 1)
                        try fixture.insertMessage(pk: pk, chatUUID: "c_foreign", isUser: true, createdTime: now)
                        _ = driver.armBaseline(chatUUID: expected)
                        if existing.isEmpty {
                            let floor = try driver.prepareNewChatPress(before: initial.bindingSnapshot,
                                target: mode == "pinned" ? expected : nil, minCreated: now - 1)
                            XCTAssertEqual(floor, pk)
                        }
                        driver.submitSendPressAttempted = true
                        if mode != "foreignOnly" {
                            try fixture.insertMessage(pk: pk + 1, chatUUID: expected, isUser: true, createdTime: now + 1)
                        }
                        cancelled = true
                        throw DriverError(message: "cancel during confirmation", maybeSent: true, kind: .maybeSent)
                    })
                XCTAssertFalse(mode == "foreignOnly")
                XCTAssertEqual(result, expected)
                XCTAssertTrue(driver.baselines[expected]?.dbBaselineValid == true)
            } catch let error as DriverError {
                XCTAssertEqual(mode, "foreignOnly")
                XCTAssertTrue(error.maybeSent)
                XCTAssertTrue(driver.baselines.isEmpty)
            }
        }
    }

    func testSelectNewChatUUIDFailClosedWhenAmbiguous() throws {
        let fixture = try makeFixture(includePrewarmPlaceholder: false)
        defer { fixture.cleanup() }
        let reader = try ChatStoreReader(path: fixture.path)
        let before = try reader.newChatStoreSnapshot()
        let minCreated = NewChatBindingSupport.minCreatedTimestamp(turnStartedAt: Date())
        let created = Date().timeIntervalSinceReferenceDate
        try fixture.insertChat(pk: 220, uuid: "c_amb_a", zOpt: 2)
        try fixture.insertChat(pk: 221, uuid: "c_amb_b", zOpt: 2)
        try fixture.insertMessage(pk: before.maxMessagePK + 1, chatUUID: "c_amb_a", isUser: true, createdTime: created)
        try fixture.insertMessage(pk: before.maxMessagePK + 2, chatUUID: "c_amb_b", isUser: true, createdTime: created)
        let messages = try reader.newUserMessageChats(
            afterMessagePK: before.maxMessagePK,
            minCreatedTimestamp: minCreated
        )
        let rows = try reader.chats(afterRowID: before.maxChatRowID)
        XCTAssertNil(NewChatBindingSupport.selectNewChatUUID(
            before: before,
            newUserMessages: messages,
            newChatRows: rows,
            sidebar: [],
            prewarmedPlaceholderUUID: nil,
            selectedSidebarUUID: nil,
            allowPriority2: true,
            allowPriority2WithoutMessages: true,
            allowSidebarFallback: true
        ))
        let sidebarRows = [
            SidebarChatCandidate(
                chatUUID: "c_amb_a",
                isSelected: false,
                chatRowID: 220,
                messageCount: 1,
                hasRecentUserMessage: true
            ),
            SidebarChatCandidate(
                chatUUID: "c_amb_b",
                isSelected: false,
                chatRowID: 221,
                messageCount: 1,
                hasRecentUserMessage: true
            ),
        ]
        XCTAssertNil(NewChatBindingSupport.selectNewChatUUID(
            before: before,
            newUserMessages: messages,
            newChatRows: rows,
            sidebar: sidebarRows,
            prewarmedPlaceholderUUID: nil,
            selectedSidebarUUID: nil,
            allowPriority2: false,
            allowPriority2WithoutMessages: false,
            allowSidebarFallback: true
        ))
    }

    func testReaderLoadsAllChatUUIDsAndEmptyPlaceholders() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let reader = try ChatStoreReader(path: fixture.path)
        let all = try reader.allChatUUIDs()
        XCTAssertEqual(all.count, 210)
        XCTAssertTrue(all.contains("c_old_rowid3"))
        XCTAssertTrue(all.contains("c_prewarm_placeholder"))
        XCTAssertEqual(try reader.maxChatRowID(), 210)
        XCTAssertEqual(try reader.chatRowID(for: "c_old_rowid3"), 3)
        let empty = try reader.emptyChatUUIDs()
        XCTAssertTrue(empty.contains("c_prewarm_placeholder"))
        XCTAssertFalse(empty.contains("c_old_rowid3"))
        XCTAssertEqual(try reader.messageCount(chatUUID: "c_prewarm_placeholder"), 0)
        XCTAssertGreaterThan(try reader.messageCount(chatUUID: "c_old_rowid3"), 0)
        let recent = Set(try reader.recentChats(limit: 200).map(\.chatUUID))
        XCTAssertFalse(recent.contains("c_old_rowid3"), "limit:200 must still drop low rowids; binding must not use it")
    }

    func testPrewarmPlaceholderRejectsOldSidebarBackfillAndConcurrentRows() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let reader = try ChatStoreReader(path: fixture.path)
        let before = try reader.newChatStoreSnapshot()
        XCTAssertEqual(before.allChatUUIDs.count, 210)
        XCTAssertTrue(before.allChatUUIDs.contains("c_old_rowid3"))
        XCTAssertTrue(before.emptyChatUUIDs.contains("c_prewarm_placeholder"))
        XCTAssertFalse(before.emptyChatUUIDs.contains("c_old_rowid3"))

        let sidebar = [
            SidebarChatCandidate(
                chatUUID: "c_old_rowid3",
                isSelected: true,
                chatRowID: 3,
                messageCount: try reader.messageCount(chatUUID: "c_old_rowid3"),
                hasRecentUserMessage: false
            ),
            SidebarChatCandidate(
                chatUUID: "c_prewarm_placeholder",
                isSelected: false,
                chatRowID: 210,
                messageCount: 0,
                hasRecentUserMessage: false
            ),
        ]
        let turnStartedAt = Date()
        let minCreated = NewChatBindingSupport.minCreatedTimestamp(turnStartedAt: turnStartedAt)

        let beforeSend = NewChatBindingSupport.selectNewChatUUID(
            before: before,
            newUserMessages: try reader.newUserMessageChats(
                afterMessagePK: before.maxMessagePK,
                minCreatedTimestamp: minCreated
            ),
            newChatRows: try reader.chats(afterRowID: before.maxChatRowID),
            sidebar: sidebar,
            prewarmedPlaceholderUUID: "c_prewarm_placeholder",
            selectedSidebarUUID: "c_old_rowid3",
            allowPriority2: true,
            allowPriority2WithoutMessages: true,
            allowSidebarFallback: true
        )
        XCTAssertNil(beforeSend, "must not bind the visible low-rowid old chat from the sidebar")

        let twoHoursAgo = turnStartedAt.timeIntervalSinceReferenceDate - 7_200
        try fixture.insertMessage(
            pk: before.maxMessagePK + 1,
            chatUUID: "c_rowid50",
            isUser: true,
            createdTime: twoHoursAgo
        )
        try fixture.insertMessage(
            pk: before.maxMessagePK + 2,
            chatUUID: "c_rowid100",
            isUser: true,
            createdTime: turnStartedAt.timeIntervalSinceReferenceDate
        )
        let afterNoise = NewChatBindingSupport.selectNewChatUUID(
            before: before,
            newUserMessages: try reader.newUserMessageChats(
                afterMessagePK: before.maxMessagePK,
                minCreatedTimestamp: minCreated
            ),
            newChatRows: try reader.chats(afterRowID: before.maxChatRowID),
            sidebar: sidebar,
            prewarmedPlaceholderUUID: "c_prewarm_placeholder",
            selectedSidebarUUID: "c_old_rowid3",
            allowPriority2: true,
            allowPriority2WithoutMessages: true,
            allowSidebarFallback: true
        )
        XCTAssertNil(afterNoise, "backfill and concurrent rows in existing non-empty chats must be rejected")

        try fixture.insertMessage(
            pk: before.maxMessagePK + 3,
            chatUUID: "c_prewarm_placeholder",
            isUser: true,
            createdTime: turnStartedAt.timeIntervalSinceReferenceDate
        )
        let selected = NewChatBindingSupport.selectNewChatUUID(
            before: before,
            newUserMessages: try reader.newUserMessageChats(
                afterMessagePK: before.maxMessagePK,
                minCreatedTimestamp: minCreated
            ),
            newChatRows: try reader.chats(afterRowID: before.maxChatRowID),
            sidebar: sidebar,
            prewarmedPlaceholderUUID: "c_prewarm_placeholder",
            selectedSidebarUUID: "c_old_rowid3",
            allowPriority2: false,
            allowPriority2WithoutMessages: false,
            allowSidebarFallback: false
        )
        XCTAssertEqual(selected, "c_prewarm_placeholder")
    }

    func testCaptureChatUUIDCancelReturnsDBRowWithoutTimeoutProbe() throws {
        let fixture = try makeFixture(includePrewarmPlaceholder: false)
        defer { fixture.cleanup() }
        let reader = try ChatStoreReader(path: fixture.path)
        let before = try reader.newChatStoreSnapshot()
        try fixture.insertChat(pk: 211, uuid: "c_cancel_bound", zOpt: 1)
        let created = Date().timeIntervalSinceReferenceDate
        try fixture.insertMessage(
            pk: before.maxMessagePK + 1,
            chatUUID: "c_cancel_bound",
            isUser: true,
            createdTime: created
        )
        let store = PersistentChatStore(pathProvider: { fixture.path })
        let driver = LiveGeminiAXDriver(chatStore: store)
        let bound = try driver.captureChatUUID(
            before: before,
            turnStartedAt: Date(),
            shouldCancel: { true }
        )
        XCTAssertEqual(bound.chatUUID, "c_cancel_bound")
        XCTAssertTrue(bound.hasUserRow)
        XCTAssertNil(driver.lastSubmitTimeoutSnapshot())
    }

    func testFailedTurnEmptyBindingSuppressedAfterRetry() {
        XCTAssertFalse(FailedTurnRetryGuard.permitsEmptyChatBindingAfterRetry(
            retryAttempted: true,
            remaining: 2.0,
            failedCardPresent: true
        ))
        XCTAssertFalse(FailedTurnRetryGuard.permitsEmptyChatBindingAfterRetry(
            retryAttempted: true,
            remaining: 0.4,
            failedCardPresent: true
        ))
        XCTAssertTrue(FailedTurnRetryGuard.permitsEmptyChatBindingAfterRetry(
            retryAttempted: true,
            remaining: 0.4,
            failedCardPresent: false
        ))
        XCTAssertTrue(FailedTurnRetryGuard.permitsEmptyChatBindingAfterRetry(
            retryAttempted: false,
            remaining: 0.1,
            failedCardPresent: true
        ))
    }

    func testCaptureChatUUIDHasUserRowFastReturnSkipsRetry() throws {
        let fixture = try makeFixture(includePrewarmPlaceholder: false)
        defer { fixture.cleanup() }
        let reader = try ChatStoreReader(path: fixture.path)
        let before = try reader.newChatStoreSnapshot()
        try fixture.insertChat(pk: 211, uuid: "c_fast_user", zOpt: 1)
        let created = Date().timeIntervalSinceReferenceDate
        try fixture.insertMessage(
            pk: before.maxMessagePK + 1,
            chatUUID: "c_fast_user",
            isUser: true,
            createdTime: created
        )
        let store = PersistentChatStore(pathProvider: { fixture.path })
        let driver = LiveGeminiAXDriver(chatStore: store)
        let bound = try driver.captureChatUUID(
            before: before,
            turnStartedAt: Date(),
            shouldCancel: { false }
        )
        XCTAssertEqual(bound.chatUUID, "c_fast_user")
        XCTAssertTrue(bound.hasUserRow)
        XCTAssertFalse(bound.failedTurnRetried)
        XCTAssertNil(driver.lastSubmitTimeoutSnapshot())
    }

    func testCaptureChatUUIDCancelRejectsForeignChatWhenTargetPinned() throws {
        let fixture = try makeFixture(includePrewarmPlaceholder: false)
        defer { fixture.cleanup() }
        let reader = try ChatStoreReader(path: fixture.path)
        let before = try reader.newChatStoreSnapshot()
        try fixture.insertChat(pk: 211, uuid: "c_foreign", zOpt: 1)
        let created = Date().timeIntervalSinceReferenceDate
        try fixture.insertMessage(
            pk: before.maxMessagePK + 1,
            chatUUID: "c_foreign",
            isUser: true,
            createdTime: created
        )
        let store = PersistentChatStore(pathProvider: { fixture.path })
        let driver = LiveGeminiAXDriver(chatStore: store)
        do {
            _ = try driver.captureChatUUID(
                before: before,
                turnStartedAt: Date(),
                shouldCancel: { true },
                verifiedTargetUUID: "c_pinned_b"
            )
            XCTFail("expected axLockCancelled")
        } catch let err as DriverError {
            XCTAssertEqual(err.kind, .axLockCancelled)
        }
        XCTAssertNil(driver.lastSubmitTimeoutSnapshot())
    }

    func testCaptureChatUUIDCancelThrowsWhenNoDBRow() throws {
        let fixture = try makeFixture(includePrewarmPlaceholder: false)
        defer { fixture.cleanup() }
        let reader = try ChatStoreReader(path: fixture.path)
        let before = try reader.newChatStoreSnapshot()
        // A newly created chat without a user row cannot establish ownership.
        try fixture.insertChat(pk: 211, uuid: "c_empty_only", zOpt: 1)
        let store = PersistentChatStore(pathProvider: { fixture.path })
        let driver = LiveGeminiAXDriver(chatStore: store)
        var thrown: DriverError?
        do {
            _ = try driver.captureChatUUID(
                before: before,
                turnStartedAt: Date(),
                shouldCancel: { true }
            )
            XCTFail("expected axLockCancelled")
        } catch let err as DriverError {
            thrown = err
        }
        XCTAssertEqual(thrown?.kind, .axLockCancelled)
        XCTAssertNil(driver.lastSubmitTimeoutSnapshot())
    }

    func testNonPrewarmNewChatSelectsNewRow() throws {
        let fixture = try makeFixture(includePrewarmPlaceholder: false)
        defer { fixture.cleanup() }
        let reader = try ChatStoreReader(path: fixture.path)
        let before = try reader.newChatStoreSnapshot()
        XCTAssertEqual(before.maxChatRowID, 209)

        try fixture.insertChat(pk: 211, uuid: "c_brand_new", zOpt: 1)
        try fixture.insertMessage(
            pk: before.maxMessagePK + 1,
            chatUUID: "c_brand_new",
            isUser: true,
            createdTime: Date().timeIntervalSinceReferenceDate
        )
        let selected = NewChatBindingSupport.selectNewChatUUID(
            before: before,
            newUserMessages: try reader.newUserMessageChats(
                afterMessagePK: before.maxMessagePK,
                minCreatedTimestamp: NewChatBindingSupport.minCreatedTimestamp(turnStartedAt: Date())
            ),
            newChatRows: try reader.chats(afterRowID: before.maxChatRowID),
            sidebar: [],
            prewarmedPlaceholderUUID: nil,
            selectedSidebarUUID: nil,
            allowPriority2: true,
            allowPriority2WithoutMessages: false,
            allowSidebarFallback: false
        )
        XCTAssertEqual(selected, "c_brand_new")
    }

    func testEmptyChatExcludesHistoricalZOpt2() throws {
        let fixture = try makeFixture(includePrewarmPlaceholder: false)
        defer { fixture.cleanup() }
        try fixture.insertChat(pk: 300, uuid: "c_old_empty", zOpt: 4)
        let reader = try ChatStoreReader(path: fixture.path)
        let empty = try reader.emptyChatUUIDs()
        XCTAssertFalse(empty.contains("c_old_empty"))
        XCTAssertTrue(try reader.zeroMessageChatUUIDs().contains("c_old_empty"))
    }

    func testUnpinnedHighZOptReusedChatConflictsWithBrandNewFreshRow() throws {
        let fixture = try makeFixture(includePrewarmPlaceholder: false)
        defer { fixture.cleanup() }
        try fixture.insertChat(pk: 300, uuid: "c_reused_high", zOpt: 4)
        let reader = try ChatStoreReader(path: fixture.path)
        let before = try reader.newChatStoreSnapshot()
        let turnStartedAt = Date()
        let created = turnStartedAt.timeIntervalSinceReferenceDate
        try fixture.insertChat(pk: 301, uuid: "c_brand_new_b", zOpt: 2)
        try fixture.insertMessage(pk: before.maxMessagePK + 1, chatUUID: "c_reused_high", isUser: true, createdTime: created)
        try fixture.insertMessage(pk: before.maxMessagePK + 2, chatUUID: "c_brand_new_b", isUser: true, createdTime: created)
        let driver = LiveGeminiAXDriver(chatStore: PersistentChatStore(pathProvider: { fixture.path }))
        do {
            _ = try driver.captureChatUUID(
                before: before, turnStartedAt: turnStartedAt, shouldCancel: { false }, initialDeadlineSeconds: 0.001
            )
            XCTFail("expected maybeSent")
        } catch let error as DriverError {
            XCTAssertTrue(error.maybeSent)
        }
        let minCreated = NewChatBindingSupport.minCreatedTimestamp(turnStartedAt: turnStartedAt)
        XCTAssertFalse(driver.hasNewEligibleUserRow(before: before, minCreatedTimestamp: minCreated))
    }

    func testUnpinnedHighZOptReusedChatConflictsWithBrandNewProvisionalRow() throws {
        for createdTime in [0.0, Date().timeIntervalSinceReferenceDate] {
            let fixture = try makeFixture(includePrewarmPlaceholder: false)
            defer { fixture.cleanup() }
            try fixture.insertChat(pk: 300, uuid: "c_reused_high", zOpt: 4)
            let reader = try ChatStoreReader(path: fixture.path)
            let before = try reader.newChatStoreSnapshot()
            let turnStartedAt = Date()
            try fixture.insertChat(pk: 301, uuid: "c_brand_new_b", zOpt: 2)
            try fixture.insertMessage(
                pk: before.maxMessagePK + 1, chatUUID: "c_reused_high", isUser: true, createdTime: createdTime
            )
            try fixture.exec(
                "UPDATE ZCHATMESSAGESTOREDMODEL SET ZENCRYPTEDPROTOBYTES=NULL WHERE ZCHATUUID='c_reused_high'"
            )
            try fixture.insertMessage(
                pk: before.maxMessagePK + 2,
                chatUUID: "c_brand_new_b",
                isUser: true,
                createdTime: turnStartedAt.timeIntervalSinceReferenceDate
            )
            let driver = LiveGeminiAXDriver(chatStore: PersistentChatStore(pathProvider: { fixture.path }))
            do {
                _ = try driver.captureChatUUID(
                    before: before, turnStartedAt: turnStartedAt, shouldCancel: { false }, initialDeadlineSeconds: 0.001
                )
                XCTFail("expected maybeSent")
            } catch let error as DriverError {
                XCTAssertTrue(error.maybeSent)
            }
        }
    }

    func testHistoricalBackfillOnHighZOptZeroRowDoesNotBlockBrandNewBind() throws {
        let fixture = try makeFixture(includePrewarmPlaceholder: false)
        defer { fixture.cleanup() }
        try fixture.insertChat(pk: 300, uuid: "c_reused_high", zOpt: 4)
        let reader = try ChatStoreReader(path: fixture.path)
        let before = try reader.newChatStoreSnapshot()
        let turnStartedAt = Date()
        let minCreated = NewChatBindingSupport.minCreatedTimestamp(turnStartedAt: turnStartedAt)
        let backfill = turnStartedAt.timeIntervalSinceReferenceDate - 7_200
        try fixture.insertChat(pk: 301, uuid: "c_brand_new_b", zOpt: 2)
        try fixture.insertMessage(pk: before.maxMessagePK + 1, chatUUID: "c_reused_high", isUser: true, createdTime: backfill)
        try fixture.insertMessage(
            pk: before.maxMessagePK + 2,
            chatUUID: "c_brand_new_b",
            isUser: true,
            createdTime: turnStartedAt.timeIntervalSinceReferenceDate
        )
        let driver = LiveGeminiAXDriver(chatStore: PersistentChatStore(pathProvider: { fixture.path }))
        let bound = try driver.captureChatUUID(
            before: before, turnStartedAt: turnStartedAt, shouldCancel: { true }
        )
        XCTAssertEqual(bound.chatUUID, "c_brand_new_b")
        XCTAssertTrue(
            driver.hasNewEligibleUserRow(before: before, minCreatedTimestamp: minCreated, verifiedTargetUUID: "c_brand_new_b")
        )
    }

    func testPinnedHighZOptEmptyChatBindsDespiteConcurrentBrandNew() throws {
        let fixture = try makeFixture(includePrewarmPlaceholder: false)
        defer { fixture.cleanup() }
        try fixture.insertChat(pk: 300, uuid: "c_pinned_high", zOpt: 4)
        let reader = try ChatStoreReader(path: fixture.path)
        let before = try reader.newChatStoreSnapshot()
        let turnStartedAt = Date()
        let created = turnStartedAt.timeIntervalSinceReferenceDate
        let minCreated = NewChatBindingSupport.minCreatedTimestamp(turnStartedAt: turnStartedAt)
        let store = PersistentChatStore(pathProvider: { fixture.path })
        let driver = LiveGeminiAXDriver(chatStore: store)
        _ = driver.armBaseline(chatUUID: "c_pinned_high")
        _ = try driver.prepareNewChatPress(before: before, target: "c_pinned_high", minCreated: minCreated)
        try fixture.insertChat(pk: 301, uuid: "c_brand_b", zOpt: 2)
        try fixture.insertMessage(pk: before.maxMessagePK + 1, chatUUID: "c_pinned_high", isUser: true, createdTime: created)
        try fixture.insertMessage(pk: before.maxMessagePK + 2, chatUUID: "c_brand_b", isUser: true, createdTime: created)
        let bound = try driver.captureChatUUID(
            before: before,
            turnStartedAt: turnStartedAt,
            shouldCancel: { true },
            verifiedTargetUUID: "c_pinned_high"
        )
        XCTAssertEqual(bound.chatUUID, "c_pinned_high")
    }

    func testPriority1PlaceholderStillBindsUnpinned() throws {
        let fixture = try makeFixture(includePrewarmPlaceholder: true)
        defer { fixture.cleanup() }
        let reader = try ChatStoreReader(path: fixture.path)
        let before = try reader.newChatStoreSnapshot()
        XCTAssertTrue(before.emptyChatUUIDs.contains("c_prewarm_placeholder"))
        XCTAssertTrue(before.zeroMessageChatUUIDs.contains("c_prewarm_placeholder"))
        let turnStartedAt = Date()
        try fixture.insertMessage(
            pk: before.maxMessagePK + 1,
            chatUUID: "c_prewarm_placeholder",
            isUser: true,
            createdTime: turnStartedAt.timeIntervalSinceReferenceDate
        )
        let driver = LiveGeminiAXDriver(chatStore: PersistentChatStore(pathProvider: { fixture.path }))
        let bound = try driver.captureChatUUID(
            before: before, turnStartedAt: turnStartedAt, shouldCancel: { true }
        )
        XCTAssertEqual(bound.chatUUID, "c_prewarm_placeholder")
    }

    func testStage1ClockIgnoresSlowSendTurnStartedAt() {
        var stage1 = TurnReplyState()
        stage1.noNewRowWaitStartedAt = 1_000
        let pending = DBTurnCoordinator.observation(
            state: &stage1,
            result: .noNewRow(),
            now: 1_000.02,
            userRowConfirmed: false,
            turnStartedAt: 500,
            noUserRowTimeout: 0.05,
            noAssistantRowTimeout: 0.05,
            log: { _ in }
        )
        XCTAssertEqual(pending.dbDiagnostic, "no-user-row")
        XCTAssertNil(pending.error)

        let timedOut = DBTurnCoordinator.observation(
            state: &stage1,
            result: .noNewRow(),
            now: 1_000.06,
            userRowConfirmed: false,
            turnStartedAt: 500,
            noUserRowTimeout: 0.05,
            noAssistantRowTimeout: 0.05,
            log: { _ in }
        )
        XCTAssertEqual(timedOut.dbDiagnostic, "no-user-row-timeout")
    }

    func testUserRowConfirmedFromReadPathAdvancesStage2() {
        var state = TurnReplyState()
        let awaiting = DBTurnCoordinator.observation(
            state: &state,
            result: .noNewRow(userRowConfirmed: true),
            now: 2_000,
            userRowConfirmed: false,
            turnStartedAt: 1_000,
            noUserRowTimeout: 0.05,
            noAssistantRowTimeout: 0.2,
            log: { _ in }
        )
        XCTAssertEqual(awaiting.dbDiagnostic, "awaiting-assistant-row")
        XCTAssertNil(awaiting.error)
    }

    func testTurnTracePendingTimeoutDiagnostics() {
        let userTimeout = TurnObservation(
            markdown: "",
            stopVisible: false,
            byteSize: 0,
            error: "timeout",
            dbDiagnostic: "no-user-row-timeout"
        )
        XCTAssertEqual(TurnTrace.observationSource(userTimeout), "db-pending")

        let assistantTimeout = TurnObservation(
            markdown: "",
            stopVisible: false,
            byteSize: 0,
            dbDiagnostic: "awaiting-assistant-row"
        )
        XCTAssertEqual(TurnTrace.observationSource(assistantTimeout), "db-pending")
    }

    func testCaptureAXRequirementSingleMessageNeedsNoSidebar() throws {
        let fixture = try makeFixture(includePrewarmPlaceholder: false)
        defer { fixture.cleanup() }
        let reader = try ChatStoreReader(path: fixture.path)
        let before = try reader.newChatStoreSnapshot()
        let turnStartedAt = Date()
        let minCreated = NewChatBindingSupport.minCreatedTimestamp(turnStartedAt: turnStartedAt)
        try fixture.insertChat(pk: 211, uuid: "c_brand_new", zOpt: 2)
        try fixture.insertMessage(
            pk: before.maxMessagePK + 1,
            chatUUID: "c_brand_new",
            isUser: true,
            createdTime: turnStartedAt.timeIntervalSinceReferenceDate
        )
        let messages = try reader.newUserMessageChats(
            afterMessagePK: before.maxMessagePK,
            minCreatedTimestamp: minCreated
        )
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(
            NewChatBindingSupport.captureAXRequirement(
                before: before,
                newUserMessages: messages,
                newChatRows: try reader.chats(afterRowID: before.maxChatRowID),
                prewarmedPlaceholderUUID: nil,
                allowPriority2: true,
                allowPriority2WithoutMessages: false,
                allowSidebarFallback: true
            ),
            .none
        )
        let selected = NewChatBindingSupport.selectNewChatUUID(
            before: before,
            newUserMessages: messages,
            newChatRows: try reader.chats(afterRowID: before.maxChatRowID),
            sidebar: [],
            prewarmedPlaceholderUUID: nil,
            selectedSidebarUUID: nil,
            allowPriority2: true,
            allowPriority2WithoutMessages: false,
            allowSidebarFallback: false
        )
        XCTAssertEqual(selected, "c_brand_new")
    }

    func testCaptureAXRequirementConcurrentMessagesNeedSelectedOnce() throws {
        let fixture = try makeFixture(includePrewarmPlaceholder: false)
        defer { fixture.cleanup() }
        let reader = try ChatStoreReader(path: fixture.path)
        let before = try reader.newChatStoreSnapshot()
        let turnStartedAt = Date()
        let minCreated = NewChatBindingSupport.minCreatedTimestamp(turnStartedAt: turnStartedAt)
        let created = turnStartedAt.timeIntervalSinceReferenceDate
        try fixture.insertChat(pk: 211, uuid: "c_new_a", zOpt: 2)
        try fixture.insertChat(pk: 212, uuid: "c_new_b", zOpt: 2)
        try fixture.insertMessage(
            pk: before.maxMessagePK + 1,
            chatUUID: "c_new_a",
            isUser: true,
            createdTime: created
        )
        try fixture.insertMessage(
            pk: before.maxMessagePK + 2,
            chatUUID: "c_new_b",
            isUser: true,
            createdTime: created
        )
        let messages = try reader.newUserMessageChats(
            afterMessagePK: before.maxMessagePK,
            minCreatedTimestamp: minCreated
        )
        XCTAssertEqual(
            NewChatBindingSupport.captureAXRequirement(
                before: before,
                newUserMessages: messages,
                newChatRows: try reader.chats(afterRowID: before.maxChatRowID),
                prewarmedPlaceholderUUID: nil,
                allowPriority2: false,
                allowPriority2WithoutMessages: false,
                allowSidebarFallback: true
            ),
            .selectedUUIDOnly
        )
        let tieBroken = NewChatBindingSupport.selectNewChatUUID(
            before: before,
            newUserMessages: messages,
            newChatRows: try reader.chats(afterRowID: before.maxChatRowID),
            sidebar: [],
            prewarmedPlaceholderUUID: nil,
            selectedSidebarUUID: "c_new_b",
            allowPriority2: false,
            allowPriority2WithoutMessages: false,
            allowSidebarFallback: false
        )
        XCTAssertEqual(tieBroken, "c_new_b")
    }

    func testCaptureAXRequirementPrewarmedConcurrentNeedsNoSidebar() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let reader = try ChatStoreReader(path: fixture.path)
        let before = try reader.newChatStoreSnapshot()
        let turnStartedAt = Date()
        let minCreated = NewChatBindingSupport.minCreatedTimestamp(turnStartedAt: turnStartedAt)
        let created = turnStartedAt.timeIntervalSinceReferenceDate
        try fixture.insertMessage(
            pk: before.maxMessagePK + 1,
            chatUUID: "c_prewarm_placeholder",
            isUser: true,
            createdTime: created
        )
        try fixture.insertMessage(
            pk: before.maxMessagePK + 2,
            chatUUID: "c_rowid50",
            isUser: true,
            createdTime: created
        )
        let messages = try reader.newUserMessageChats(
            afterMessagePK: before.maxMessagePK,
            minCreatedTimestamp: minCreated
        )
        XCTAssertEqual(
            NewChatBindingSupport.captureAXRequirement(
                before: before,
                newUserMessages: messages,
                newChatRows: try reader.chats(afterRowID: before.maxChatRowID),
                prewarmedPlaceholderUUID: "c_prewarm_placeholder",
                allowPriority2: false,
                allowPriority2WithoutMessages: false,
                allowSidebarFallback: true
            ),
            .none
        )
    }

    func testCaptureAXRequirementTwoRowsSameChatUUIDNeedsNoSidebar() throws {
        let fixture = try makeFixture(includePrewarmPlaceholder: false)
        defer { fixture.cleanup() }
        let reader = try ChatStoreReader(path: fixture.path)
        let before = try reader.newChatStoreSnapshot()
        let turnStartedAt = Date()
        let minCreated = NewChatBindingSupport.minCreatedTimestamp(turnStartedAt: turnStartedAt)
        let created = turnStartedAt.timeIntervalSinceReferenceDate
        try fixture.insertChat(pk: 211, uuid: "c_same", zOpt: 2)
        try fixture.insertMessage(pk: before.maxMessagePK + 1, chatUUID: "c_same", isUser: true, createdTime: created)
        try fixture.insertMessage(pk: before.maxMessagePK + 2, chatUUID: "c_same", isUser: true, createdTime: created)
        let messages = try reader.newUserMessageChats(
            afterMessagePK: before.maxMessagePK,
            minCreatedTimestamp: minCreated
        )
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(
            NewChatBindingSupport.captureAXRequirement(
                before: before,
                newUserMessages: messages,
                newChatRows: try reader.chats(afterRowID: before.maxChatRowID),
                prewarmedPlaceholderUUID: nil,
                allowPriority2: false,
                allowPriority2WithoutMessages: false,
                allowSidebarFallback: true
            ),
            .none
        )
    }

    func testConcurrentMessagesAmbiguousFallbackGating() throws {
        let fixture = try makeFixture(includePrewarmPlaceholder: false)
        defer { fixture.cleanup() }
        let reader = try ChatStoreReader(path: fixture.path)
        let before = try reader.newChatStoreSnapshot()
        let turnStartedAt = Date()
        let minCreated = NewChatBindingSupport.minCreatedTimestamp(turnStartedAt: turnStartedAt)
        let created = turnStartedAt.timeIntervalSinceReferenceDate
        try fixture.insertChat(pk: 211, uuid: "c_new_a", zOpt: 2)
        try fixture.insertChat(pk: 212, uuid: "c_new_b", zOpt: 2)
        try fixture.insertMessage(pk: before.maxMessagePK + 1, chatUUID: "c_new_a", isUser: true, createdTime: created)
        try fixture.insertMessage(pk: before.maxMessagePK + 2, chatUUID: "c_new_b", isUser: true, createdTime: created)
        let messages = try reader.newUserMessageChats(
            afterMessagePK: before.maxMessagePK,
            minCreatedTimestamp: minCreated
        )
        let rows = try reader.chats(afterRowID: before.maxChatRowID)
        let withoutSelection = NewChatBindingSupport.selectNewChatUUID(
            before: before,
            newUserMessages: messages,
            newChatRows: rows,
            sidebar: [],
            prewarmedPlaceholderUUID: nil,
            selectedSidebarUUID: nil,
            allowPriority2: false,
            allowPriority2WithoutMessages: false,
            allowSidebarFallback: false,
        )
        XCTAssertNil(withoutSelection)
        let withSelection = NewChatBindingSupport.selectNewChatUUID(
            before: before,
            newUserMessages: messages,
            newChatRows: rows,
            sidebar: [],
            prewarmedPlaceholderUUID: nil,
            selectedSidebarUUID: "c_new_b",
            allowPriority2: false,
            allowPriority2WithoutMessages: false,
            allowSidebarFallback: false,
        )
        XCTAssertEqual(withSelection, "c_new_b")
    }

    func testCaptureAXRequirementPriority2TwoReadyNeedsSelectedUUID() throws {
        let fixture = try makeFixture(includePrewarmPlaceholder: false)
        defer { fixture.cleanup() }
        let reader = try ChatStoreReader(path: fixture.path)
        let before = try reader.newChatStoreSnapshot()
        try fixture.insertChat(pk: 211, uuid: "c_ready_a", zOpt: 2)
        try fixture.insertChat(pk: 212, uuid: "c_ready_b", zOpt: 2)
        let messages = try reader.newUserMessageChats(
            afterMessagePK: before.maxMessagePK,
            minCreatedTimestamp: NewChatBindingSupport.minCreatedTimestamp(turnStartedAt: Date())
        )
        XCTAssertTrue(messages.isEmpty)
        XCTAssertEqual(
            NewChatBindingSupport.captureAXRequirement(
                before: before,
                newUserMessages: messages,
                newChatRows: try reader.chats(afterRowID: before.maxChatRowID),
                prewarmedPlaceholderUUID: nil,
                allowPriority2: true,
                allowPriority2WithoutMessages: true,
                allowSidebarFallback: true
            ),
            .selectedUUIDOnly
        )
    }

    func testCaptureAXRequirementFullSidebarWhenNoDBCandidates() throws {
        let fixture = try makeFixture(includePrewarmPlaceholder: false)
        defer { fixture.cleanup() }
        let reader = try ChatStoreReader(path: fixture.path)
        let before = try reader.newChatStoreSnapshot()
        let messages = try reader.newUserMessageChats(
            afterMessagePK: before.maxMessagePK,
            minCreatedTimestamp: NewChatBindingSupport.minCreatedTimestamp(turnStartedAt: Date())
        )
        XCTAssertTrue(messages.isEmpty)
        XCTAssertEqual(
            NewChatBindingSupport.captureAXRequirement(
                before: before,
                newUserMessages: messages,
                newChatRows: [],
                prewarmedPlaceholderUUID: nil,
                allowPriority2: true,
                allowPriority2WithoutMessages: true,
                allowSidebarFallback: true
            ),
            .fullSidebarScan
        )
    }

    func testSidebarChatMetasBatchedLookup() throws {
        let fixture = try makeFixture(includePrewarmPlaceholder: false)
        defer { fixture.cleanup() }
        let reader = try ChatStoreReader(path: fixture.path)
        var robinIDs: [String] = []
        for index in 0..<250 {
            let pk = 300 + index
            let uuid = "c_batch_\(pk)"
            let robin = "robin_\(pk)"
            try fixture.insertChat(pk: Int64(pk), uuid: uuid, zOpt: 2)
            try fixture.setRobinConversationID(pk: Int64(pk), robin: robin)
            if index == 0 {
                try fixture.insertMessage(pk: 9_000, chatUUID: uuid, isUser: true, createdTime: Date().timeIntervalSinceReferenceDate)
            }
            robinIDs.append(robin)
        }
        let metas = try reader.sidebarChatMetas(matching: robinIDs + ["c_old_rowid3", "missing"])
        XCTAssertEqual(metas["robin_300"]?.chatUUID, "c_batch_300")
        XCTAssertEqual(metas["robin_300"]?.messageCount, 1)
        XCTAssertEqual(metas["c_old_rowid3"]?.rowID, 3)
        XCTAssertNil(metas["missing"])
        XCTAssertTrue(try reader.sidebarChatMetas(matching: []).isEmpty)
    }

    func testSidebarCandidatesKeepFirstSelected() {
        let rows = [
            NewChatBindingSupport.SidebarBindingRow(
                identifier: "a",
                chatUUID: "c_first",
                isSelected: true,
                chatRowID: 1,
                messageCount: 0,
                hasRecentUserMessage: false
            ),
            NewChatBindingSupport.SidebarBindingRow(
                identifier: "b",
                chatUUID: "c_second",
                isSelected: true,
                chatRowID: 2,
                messageCount: 0,
                hasRecentUserMessage: false
            ),
        ]
        let built = NewChatBindingSupport.sidebarCandidates(from: rows)
        XCTAssertEqual(built.selectedChatUUID, "c_first")
    }

    func testSidebarCandidateBuildLinearWith250Rows() throws {
        let messageChatUUIDs: Set<String> = ["c_winner"]
        var rows: [NewChatBindingSupport.SidebarBindingRow] = []
        rows.reserveCapacity(250)
        for index in 0..<250 {
            let uuid = index == 42 ? "c_winner" : "c_sidebar_\(index)"
            rows.append(NewChatBindingSupport.SidebarBindingRow(
                identifier: uuid,
                chatUUID: uuid,
                isSelected: index == 42,
                chatRowID: Int64(index + 1),
                messageCount: uuid == "c_winner" ? 1 : 0,
                hasRecentUserMessage: messageChatUUIDs.contains(uuid)
            ))
        }
        let built = NewChatBindingSupport.sidebarCandidates(from: rows)
        XCTAssertEqual(built.candidates.count, 250)
        XCTAssertEqual(built.selectedChatUUID, "c_winner")
        XCTAssertEqual(built.candidates.filter(\.isSelected).count, 1)
        XCTAssertTrue(built.candidates[42].hasRecentUserMessage)
        let eligible = built.candidates.filter {
            NewChatBindingSupport.isEligibleSidebarChat($0, before: NewChatStoreSnapshot(
                maxChatRowID: 0,
                allChatUUIDs: Set((0..<250).map { "c_sidebar_\($0)" }),
                maxMessagePK: 0,
                emptyChatUUIDs: []
            ))
        }
        XCTAssertEqual(eligible.first?.chatUUID, "c_winner")
    }

    func testTwoStageNoNewRowTimeout() {
        var stage1 = TurnReplyState()
        let t0: TimeInterval = 1_000
        let pending = DBTurnCoordinator.observation(
            state: &stage1,
            result: .noNewRow(),
            now: t0,
            userRowConfirmed: false,
            turnStartedAt: t0,
            noUserRowTimeout: 0.05,
            noAssistantRowTimeout: 0.05,
            log: { _ in }
        )
        XCTAssertEqual(pending.dbDiagnostic, "no-user-row")
        XCTAssertNil(pending.error)
        XCTAssertTrue(pending.blocksFinish)
        XCTAssertTrue(pending.stopVisible)

        let timedOut = DBTurnCoordinator.observation(
            state: &stage1,
            result: .noNewRow(),
            now: t0 + 0.06,
            userRowConfirmed: false,
            turnStartedAt: t0,
            noUserRowTimeout: 0.05,
            noAssistantRowTimeout: 0.05,
            log: { _ in }
        )
        XCTAssertEqual(timedOut.dbDiagnostic, "no-user-row-timeout")
        XCTAssertEqual(timedOut.error, DBTurnCoordinator.noUserRowTimeoutError)
        XCTAssertFalse(timedOut.blocksFinish)
        XCTAssertFalse(timedOut.stopVisible)

        var stage2 = TurnReplyState()
        let waitingUser = DBTurnCoordinator.observation(
            state: &stage2,
            result: .noNewRow(),
            now: t0,
            userRowConfirmed: false,
            turnStartedAt: t0,
            noUserRowTimeout: 0.05,
            noAssistantRowTimeout: 0.05,
            log: { _ in }
        )
        XCTAssertEqual(waitingUser.dbDiagnostic, "no-user-row")

        let awaiting = DBTurnCoordinator.observation(
            state: &stage2,
            result: .noNewRow(),
            now: t0 + 0.02,
            userRowConfirmed: true,
            turnStartedAt: t0,
            noUserRowTimeout: 0.05,
            noAssistantRowTimeout: 0.05,
            log: { _ in }
        )
        XCTAssertEqual(awaiting.dbDiagnostic, "awaiting-assistant-row")
        XCTAssertNil(awaiting.error)
        XCTAssertTrue(awaiting.blocksFinish)

        let pastUserTimeout = DBTurnCoordinator.observation(
            state: &stage2,
            result: .noNewRow(),
            now: t0 + 0.06,
            userRowConfirmed: true,
            turnStartedAt: t0,
            noUserRowTimeout: 0.05,
            noAssistantRowTimeout: 0.05,
            log: { _ in }
        )
        XCTAssertEqual(pastUserTimeout.dbDiagnostic, "awaiting-assistant-row")
        XCTAssertNil(pastUserTimeout.error, "Stage 1 timeout must not fire after the user row is confirmed")

        let assistantTimedOut = DBTurnCoordinator.observation(
            state: &stage2,
            result: .noNewRow(),
            now: t0 + 0.02 + 0.06,
            userRowConfirmed: true,
            turnStartedAt: t0,
            noUserRowTimeout: 0.05,
            noAssistantRowTimeout: 0.05,
            log: { _ in }
        )
        XCTAssertEqual(assistantTimedOut.dbDiagnostic, "no-assistant-row-timeout")
        XCTAssertEqual(assistantTimedOut.error, DBTurnCoordinator.noAssistantRowTimeoutError)
        XCTAssertFalse(assistantTimedOut.blocksFinish)
        XCTAssertFalse(assistantTimedOut.stopVisible)
    }

    func testAssistantRowObservedWithoutSnapshotFallsBackToPending() {
        var unconfirmed = TurnReplyState()
        unconfirmed.assistantRowObserved = true
        let pendingUnconfirmed = DBTurnCoordinator.observation(
            state: &unconfirmed,
            result: .noNewRow(),
            now: 1_500,
            userRowConfirmed: false,
            turnStartedAt: 1_000,
            noUserRowTimeout: 0.05,
            noAssistantRowTimeout: 0.05,
            log: { _ in }
        )
        XCTAssertEqual(pendingUnconfirmed.dbDiagnostic, "awaiting-assistant-row")
        XCTAssertEqual(pendingUnconfirmed.origin, .heldAfterAssistant)
        XCTAssertNil(pendingUnconfirmed.error)
        XCTAssertTrue(pendingUnconfirmed.blocksFinish)
        XCTAssertTrue(pendingUnconfirmed.stopVisible)

        var confirmed = TurnReplyState()
        confirmed.assistantRowObserved = true
        confirmed.userRowConfirmed = true
        confirmed.userRowConfirmedAt = 1_000
        let pendingConfirmed = DBTurnCoordinator.observation(
            state: &confirmed,
            result: .noNewRow(userRowConfirmed: true),
            now: 1_500,
            userRowConfirmed: true,
            turnStartedAt: 1_000,
            noUserRowTimeout: 0.05,
            noAssistantRowTimeout: 0.05,
            log: { _ in }
        )
        XCTAssertEqual(pendingConfirmed.dbDiagnostic, "awaiting-assistant-row")
        XCTAssertEqual(pendingConfirmed.origin, .heldAfterAssistant)
        XCTAssertNil(pendingConfirmed.error)
        XCTAssertTrue(pendingConfirmed.blocksFinish)
        XCTAssertTrue(pendingConfirmed.stopVisible)
    }

    func testAssistantRowObservedSkipsStage2TimeoutWhenSnapshotPresent() {
        let toolOnly = DBReplySnapshot(
            markdown: "",
            pk: 99,
            opt: 1,
            messageIndex: 1,
            byteSize: 12,
            rowCount: 1,
            hasTaskArtifacts: false,
            activityBlockCount: 1,
            thoughtField19Count: 0,
            thoughtField21Count: 0,
            topLevelVarints: [:],
            keyVersion: 1,
            cipherBytes: 12,
            plainBytes: 8,
            completionSignal: .streaming,
            remyToolCalls: [DecodedToolCall(toolCallId: "c1", name: "list_dir")]
        )
        var state = TurnReplyState()
        let first = DBTurnCoordinator.observation(
            state: &state,
            result: .decrypted(toolOnly),
            now: 1_000,
            noUserRowTimeout: 0.05,
            noAssistantRowTimeout: 0.05,
            log: { _ in }
        )
        XCTAssertTrue(state.assistantRowObserved)
        XCTAssertFalse(state.emittedFromDB)
        XCTAssertNil(first.error)

        let afterTimeout = DBTurnCoordinator.observation(
            state: &state,
            result: .noNewRow(userRowConfirmed: true),
            now: 1_200,
            userRowConfirmed: true,
            noUserRowTimeout: 0.05,
            noAssistantRowTimeout: 0.05,
            log: { _ in }
        )
        XCTAssertEqual(first.origin, .assistant)
        XCTAssertEqual(afterTimeout.origin, .heldAfterAssistant)
        XCTAssertEqual(afterTimeout.dbDiagnostic, toolOnly.diagnosticSummary)
        XCTAssertNil(afterTimeout.error)
        XCTAssertTrue(afterTimeout.blocksFinish)
        XCTAssertTrue(afterTimeout.stopVisible)
        XCTAssertEqual(afterTimeout.latestRowPK, 99)
    }

    private struct Fixture {
        var path: String
        var directory: URL

        func cleanup() {
            try? FileManager.default.removeItem(at: directory)
        }

        func insertChat(pk: Int64, uuid: String, zOpt: Int) throws {
            try exec("""
            INSERT INTO ZCHATINFOSTOREDMODEL (Z_PK, Z_ENT, Z_OPT, ZLASTUPDATEDTIME, ZCHATUUID, ZROBINCONVERSATIONID)
            VALUES (\(pk), 1, \(zOpt), 0, '\(uuid)', '');
            """)
        }

        func setRobinConversationID(pk: Int64, robin: String) throws {
            try exec("""
            UPDATE ZCHATINFOSTOREDMODEL SET ZROBINCONVERSATIONID = '\(robin)' WHERE Z_PK = \(pk);
            """)
        }

        func insertMessage(pk: Int64, chatUUID: String, isUser: Bool, createdTime: Double) throws {
            try exec("""
            INSERT INTO ZCHATMESSAGESTOREDMODEL
              (Z_PK, Z_OPT, ZCHATUUID, ZISUSERTURN, ZMESSAGEINDEX, ZBYTESIZE, ZMESSAGEUUID, ZHASTASKARTIFACTS, ZCREATEDTIME, ZENCRYPTEDPROTOBYTES)
            VALUES (\(pk), 1, '\(chatUUID)', \(isUser ? 1 : 0), 0, 1, 'm\(pk)', 0, \(createdTime), X'01');
            """)
        }

        func exec(_ sql: String) throws {
            var db: OpaquePointer?
            let openCode = sqlite3_open(path, &db)
            guard openCode == SQLITE_OK, let db else {
                if let db { sqlite3_close(db) }
                throw fixtureError("sqlite3_open failed (\(openCode))")
            }
            defer { sqlite3_close(db) }
            let code = sqlite3_exec(db, sql, nil, nil, nil)
            guard code == SQLITE_OK else {
                throw fixtureError("sqlite3_exec failed (\(code)): \(String(cString: sqlite3_errmsg(db)))")
            }
        }
    }

    private func makeFixture(includePrewarmPlaceholder: Bool = true) throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("gemini-task-acp-newchat-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("ChatInfo2.store")
        var db: OpaquePointer?
        let openCode = sqlite3_open(url.path, &db)
        guard openCode == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            throw fixtureError("sqlite3_open failed (\(openCode))")
        }
        defer { sqlite3_close(db) }
        try exec(db, "PRAGMA journal_mode=WAL;")
        try exec(db, """
        CREATE TABLE ZCHATINFOSTOREDMODEL (
          Z_PK INTEGER PRIMARY KEY,
          Z_ENT INTEGER,
          Z_OPT INTEGER,
          ZLASTUPDATEDTIME REAL,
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
          ZCREATEDTIME REAL,
          ZENCRYPTEDPROTOBYTES BLOB
        );
        """)

        let lastPK = includePrewarmPlaceholder ? 210 : 209
        var messagePK: Int64 = 1
        let created = Date().timeIntervalSinceReferenceDate - 3_600
        for pk in 1...lastPK {
            let uuid: String
            if pk == 3 {
                uuid = "c_old_rowid3"
            } else if pk == 50 {
                uuid = "c_rowid50"
            } else if pk == 100 {
                uuid = "c_rowid100"
            } else if pk == 210 {
                uuid = "c_prewarm_placeholder"
            } else {
                uuid = "c_chat_\(pk)"
            }
            let zOpt = pk == 3 ? 4 : (pk == 210 ? 1 : 2)
            try exec(db, """
            INSERT INTO ZCHATINFOSTOREDMODEL (Z_PK, Z_ENT, Z_OPT, ZLASTUPDATEDTIME, ZCHATUUID, ZROBINCONVERSATIONID)
            VALUES (\(pk), 1, \(zOpt), \(created), '\(uuid)', '');
            """)
            if uuid == "c_prewarm_placeholder" { continue }
            try exec(db, """
            INSERT INTO ZCHATMESSAGESTOREDMODEL
              (Z_PK, Z_OPT, ZCHATUUID, ZISUSERTURN, ZMESSAGEINDEX, ZBYTESIZE, ZMESSAGEUUID, ZHASTASKARTIFACTS, ZCREATEDTIME, ZENCRYPTEDPROTOBYTES)
            VALUES (\(messagePK), 1, '\(uuid)', 1, 0, 1, 'u\(messagePK)', 0, \(created), X'01');
            """)
            messagePK += 1
            try exec(db, """
            INSERT INTO ZCHATMESSAGESTOREDMODEL
              (Z_PK, Z_OPT, ZCHATUUID, ZISUSERTURN, ZMESSAGEINDEX, ZBYTESIZE, ZMESSAGEUUID, ZHASTASKARTIFACTS, ZCREATEDTIME, ZENCRYPTEDPROTOBYTES)
            VALUES (\(messagePK), 1, '\(uuid)', 0, 1, 1, 'a\(messagePK)', 0, \(created), X'01');
            """)
            messagePK += 1
        }
        return Fixture(path: url.path, directory: directory)
    }

    private func exec(_ db: OpaquePointer, _ sql: String) throws {
        let code = sqlite3_exec(db, sql, nil, nil, nil)
        guard code == SQLITE_OK else {
            throw fixtureError("sqlite3_exec failed (\(code)): \(String(cString: sqlite3_errmsg(db)))")
        }
    }
}

private func fixtureError(_ message: String) -> NSError {
    NSError(domain: "NewChatBindingTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}
