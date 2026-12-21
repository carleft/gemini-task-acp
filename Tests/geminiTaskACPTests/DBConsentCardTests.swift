import Foundation

final class DBConsentCardTests {
    func runAll() throws {
        try testPK468FolderCardIsPendingAndSynthesizesDBApproval()
        try testPK62CompletedCommandCardIsNotPending()
        try testPK62BlockedCommandCardSynthesizesExecuteApproval()
        testCatalogMatchesLocalizedAndShortcutButtons()
        try testCoordinatorSynthesizesApprovalWithoutAX()
        testPermissionGateDedupsStableDBIdentity()
        testBidiIsolateFolderTargetMatchesMagpie()
        testBidiWrappedAllowDenyButtonsAndCommandNames()
        testToolCardSkipListMarkers()
        try testObservationImplDoesNotPollAXConsentCards()
        try testCommandCardAfterConnectFoldersToolCallUsesExecuteKind()
        try testBrowserWaitDoesNotReopenCompletedActionCard()
        try testConsentBlockWithoutActionCardsDoesNotBlockFinish()
        testCombineUsesLatestRowTaskCompleteForPending()
        try testDecodeActionCardButtonLabelIgnoresResolvedState()
    }

    func testPK468FolderCardIsPendingAndSynthesizesDBApproval() throws {
        let cardID = "http://googleusercontent.com/action_card_content/8177240758676482791"
        let tree = ChatMessageProto.encodeActionCardBlockForTesting(
            cardID: cardID,
            title: "关联文件夹",
            body: "允许访问以下文件夹：\n• /Users/carlzuo/.t3/userdata/attachments",
            allowLabel: "允许",
            denyLabel: "跳过",
            iconName: "folder_open",
            stateFlag: 1,
            actionKindCode: 5,
            targetPath: "/Users/carlzuo/.t3/userdata/attachments",
            allowResolved: "已允许",
            denyResolved: "已跳过"
        )
        let remy = ChatMessageProto.encodeRemyProcessingStateForTesting(
            detailedToolCalls: [
                DecodedToolCall(
                    name: "connect_folders",
                    permissionNamespace: "client",
                    permissionName: "connect_folders"
                ),
            ],
            goalStatus: .blocked,
            isTaskComplete: false
        )
        let decoded = try ChatMessageProto.decode(
            ChatMessageProto.encodeForTesting(
                messageUUID: "m468",
                text: "",
                chatUUID: "c_consent",
                completenessState: .complete,
                messageTree: tree,
                remyProcessingStates: [remy]
            )
        )
        XCTAssertEqual(decoded.actionCards.count, 1)
        XCTAssertEqual(decoded.actionCards[0].cardID, cardID)
        XCTAssertEqual(decoded.actionCards[0].title, "关联文件夹")
        XCTAssertEqual(decoded.actionCards[0].allowLabel, "允许")
        XCTAssertEqual(decoded.actionCards[0].denyLabel, "跳过")
        XCTAssertEqual(decoded.actionCards[0].iconName, "folder_open")
        XCTAssertEqual(decoded.actionCards[0].actionKindCode, 5)
        XCTAssertEqual(decoded.actionCards[0].targetPath, "/Users/carlzuo/.t3/userdata/attachments")
        XCTAssertEqual(decoded.latestGoalStatus, .blocked)
        XCTAssertFalse(decoded.remyTaskComplete)
        XCTAssertFalse(decoded.wasStopped)
        XCTAssertEqual(decoded.remyToolCalls.last?.permissionNamespace, "client")
        XCTAssertEqual(decoded.remyToolCalls.last?.permissionName, "connect_folders")
        guard let pending = decoded.pendingActionCard else {
            TestLog.fail("pk=468 should expose a pending action card")
            return
        }
        XCTAssertEqual(pending.cardID, cardID)

        let approval = ApprovalRequest.fromDBActionCard(
            pending,
            pk: 468,
            toolCalls: decoded.remyToolCalls
        )
        XCTAssertEqual(approval.kind, "folder")
        XCTAssertEqual(approval.acpKind, "read")
        XCTAssertEqual(approval.target, "/Users/carlzuo/.t3/userdata/attachments")
        XCTAssertEqual(approval.title, "关联文件夹: attachments")
        XCTAssertEqual(approval.identity, "db-action-card:\(cardID)")
        XCTAssertEqual(approval.stableIdentity, "db-action-card:\(cardID)")
        XCTAssertEqual(approval.allowLabel, "允许")
        XCTAssertEqual(approval.denyLabel, "跳过")
        XCTAssertTrue(approval.body.contains("/Users/carlzuo/.t3/userdata/attachments"), approval.body)

        let snapshot = snapshotFromDecoded(decoded, pk: 468)
        XCTAssertTrue(snapshot.pendingActionCard != nil)
        var state = TurnReplyState()
        let observation = DBTurnCoordinator.observation(
            state: &state,
            result: .decrypted(snapshot),
            approval: nil,
            log: { _ in }
        )
        XCTAssertEqual(observation.approval?.kind, "folder")
        XCTAssertEqual(observation.approval?.target, "/Users/carlzuo/.t3/userdata/attachments")
        XCTAssertEqual(observation.approval?.identity, "db-action-card:\(cardID)")
        XCTAssertTrue(observation.blocksFinish)
        XCTAssertEqual(observation.actionCards.count, 1)
        XCTAssertTrue(observation.pendingActionCard != nil)
    }

    func testPK62CompletedCommandCardIsNotPending() throws {
        let decoded = try decodePK62(goal: .done, taskComplete: true)
        XCTAssertEqual(decoded.actionCards.count, 1)
        XCTAssertEqual(decoded.actionCards[0].title, "运行命令")
        XCTAssertEqual(decoded.actionCards[0].actionKindCode, 2)
        XCTAssertEqual(decoded.actionCards[0].detailLabel, "命令")
        XCTAssertEqual(decoded.latestGoalStatus, .done)
        XCTAssertTrue(decoded.remyTaskComplete)
        XCTAssertNil(decoded.pendingActionCard)

        let snapshot = snapshotFromDecoded(decoded, pk: 62)
        XCTAssertNil(snapshot.pendingActionCard)
        var state = TurnReplyState()
        let observation = DBTurnCoordinator.observation(
            state: &state,
            result: .decrypted(snapshot),
            approval: nil,
            log: { _ in }
        )
        XCTAssertNil(observation.approval)
        XCTAssertFalse(observation.blocksFinish)
    }

    func testPK62BlockedCommandCardSynthesizesExecuteApproval() throws {
        let decoded = try decodePK62(goal: .blocked, taskComplete: false)
        guard let pending = decoded.pendingActionCard else {
            TestLog.fail("blocked pk=62 should stay pending")
            return
        }
        let approval = ApprovalRequest.fromDBActionCard(
            pending,
            pk: 62,
            toolCalls: decoded.remyToolCalls
        )
        XCTAssertEqual(approval.kind, "command")
        XCTAssertEqual(approval.acpKind, "execute")
        XCTAssertEqual(approval.target, "echo hi")
        XCTAssertTrue(approval.body.contains("echo hi"), approval.body)
        XCTAssertEqual(approval.allowLabel, "允许")
        XCTAssertEqual(approval.denyLabel, "拒绝")

        let snapshot = snapshotFromDecoded(decoded, pk: 62)
        var state = TurnReplyState()
        let observation = DBTurnCoordinator.observation(
            state: &state,
            result: .decrypted(snapshot),
            approval: nil,
            log: { _ in }
        )
        XCTAssertEqual(observation.approval?.kind, "command")
        XCTAssertEqual(observation.approval?.acpKind, "execute")
        XCTAssertEqual(observation.approval?.target, "echo hi")
        XCTAssertTrue(observation.blocksFinish)
    }

    func testCatalogMatchesLocalizedAndShortcutButtons() {
        XCTAssertTrue(GeminiUICatalog.isAllow(id: "", title: "Allow ⌘↵", description: ""))
        XCTAssertTrue(GeminiUICatalog.isAllow(id: "", title: "允许", description: ""))
        XCTAssertTrue(GeminiUICatalog.isDeny(id: "", title: "Cancel Esc", description: ""))
        XCTAssertTrue(GeminiUICatalog.isDeny(id: "", title: "跳过", description: ""))
        XCTAssertTrue(GeminiUICatalog.isDeny(id: "", title: "拒绝", description: ""))
        XCTAssertFalse(GeminiUICatalog.isAllow(id: "", title: "Allow access to attachments?", description: ""))
        XCTAssertEqual(GeminiUICatalog.stripButtonShortcut("Allow ⌘↵"), "Allow")
        XCTAssertEqual(GeminiUICatalog.stripButtonShortcut("Cancel Esc"), "Cancel")
    }

    func testCoordinatorSynthesizesApprovalWithoutAX() throws {
        let decoded = try ChatMessageProto.decode(
            ChatMessageProto.encodeForTesting(
                messageUUID: "m_coord",
                text: "need folder",
                chatUUID: "c_coord",
                messageTree: ChatMessageProto.encodeActionCardBlockForTesting(
                    cardID: "http://googleusercontent.com/action_card_content/1",
                    title: "关联文件夹",
                    body: "允许访问以下文件夹：\n• /tmp/project",
                    allowLabel: "允许",
                    denyLabel: "跳过",
                    iconName: "folder_open",
                    actionKindCode: 5,
                    targetPath: "/tmp/project"
                ),
                remyProcessingStates: [
                    ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .blocked),
                ]
            )
        )
        let snapshot = snapshotFromDecoded(decoded, pk: 9)
        var state = TurnReplyState()
        let observation = DBTurnCoordinator.observation(
            state: &state,
            result: .decrypted(snapshot),
            approval: nil,
            log: { _ in }
        )
        XCTAssertEqual(observation.approval?.kind, "folder")
        XCTAssertEqual(observation.approval?.target, "/tmp/project")
        XCTAssertTrue(observation.blocksFinish)
        XCTAssertTrue(observation.replyFromDB)
    }

    func testBidiIsolateFolderTargetMatchesMagpie() {
        let isolated = "Allow access to \u{2068}magpie\u{2069}?"
        XCTAssertEqual(GeminiUICatalog.folderTarget(isolated), "magpie")
        let control = "Allow Gemini to see and control \u{2068}magpie\u{2069} to complete your task?"
        XCTAssertEqual(GeminiUICatalog.folderTarget(control), "magpie")
        guard let parsed = GeminiUICatalog.parse(isolated) else {
            TestLog.fail("bidi folder prompt should parse")
            return
        }
        XCTAssertEqual(parsed.kind, "folder")
        XCTAssertEqual(parsed.target, "magpie")
        let dbCard = ApprovalRequest(
            kind: "folder",
            title: "Connect Folders: magpie",
            target: "magpie",
            identity: "folder:magpie"
        )
        XCTAssertTrue(parsed.target == dbCard.target)
        XCTAssertTrue(dbCard.title.contains(parsed.target))
    }

    func testBidiWrappedAllowDenyButtonsAndCommandNames() {
        XCTAssertTrue(GeminiUICatalog.isAllow(id: "", title: "\u{2068}Allow\u{2069}", description: ""))
        XCTAssertTrue(GeminiUICatalog.isAllow(id: "", title: "\u{2068}允许\u{2069}", description: ""))
        let commandLine = "要运行 「\u{2068}echo hi\u{2069}」 吗？"
        XCTAssertEqual(ToolConfirmation.commandName(commandLine), "echo hi")
        XCTAssertTrue(GeminiUICatalog.isDeny(id: "tab_stop_Cancel", title: "Skip", description: ""))
        XCTAssertTrue(GeminiUICatalog.isDeny(id: "", title: "Cancel", description: ""))
    }

    func testToolCardSkipListMarkers() {
        XCTAssertEqual(
            ToolCardTraversal.overlayScanSkipMarkers(content: "content", sidebar: "sidebar"),
            ["content", "sidebar"]
        )
        XCTAssertEqual(
            ToolCardTraversal.contentScanSkipMarkers(content: "content", sidebar: "sidebar"),
            ["sidebar"]
        )
        XCTAssertEqual(
            ToolCardTraversal.contentScanSkipMarkers(content: "content", sidebar: nil),
            []
        )
        XCTAssertFalse(
            ToolCardTraversal.contentScanSkipMarkers(content: "content", sidebar: "sidebar").contains("content")
        )
    }

    func testPermissionGateDedupsStableDBIdentity() {
        var gate = PermissionGate()
        let first = ApprovalRequest(
            kind: "folder",
            title: "关联文件夹: attachments",
            target: "/tmp/a",
            identity: "db-action-card:card-1",
            stableIdentity: "db-action-card:card-1"
        )
        let again = ApprovalRequest(
            kind: "folder",
            title: "关联文件夹: attachments",
            target: "/tmp/a",
            identity: "folder:/tmp/a",
            stableIdentity: "db-action-card:card-1"
        )
        XCTAssertTrue(gate.claim(first))
        XCTAssertFalse(gate.claim(again))
    }

    func testObservationImplDoesNotPollAXConsentCards() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let driverDir = root.appendingPathComponent("Sources/GeminiTaskACPKit/Driver")
        let driverFiles = try FileManager.default.contentsOfDirectory(atPath: driverDir.path)
            .filter { $0.hasSuffix(".swift") }
            .sorted()
        XCTAssertFalse(driverFiles.isEmpty, "Driver source files missing")
        XCTAssertTrue(driverFiles.contains("GeminiAXDriver+Observation.swift"), "GeminiAXDriver+Observation.swift missing")
        XCTAssertTrue(driverFiles.contains("GeminiAXCache.swift"), "GeminiAXCache.swift missing")
        for file in driverFiles {
            let source = try String(contentsOf: driverDir.appendingPathComponent(file), encoding: .utf8)
            XCTAssertFalse(source.contains("approvalForConsentBlock"), "DB polling must not read AX consent cards (\(file))")
        }
        let observationDriver = try String(
            contentsOf: driverDir.appendingPathComponent("GeminiAXDriver+Observation.swift"),
            encoding: .utf8
        )
        guard let start = observationDriver.range(of: "func observationImpl(chatUUID: String)") else {
            TestLog.fail("observationImpl missing")
            return
        }
        let rest = observationDriver[start.lowerBound...]
        let nextFunc = rest.range(of: "\n    func ")?.lowerBound
        let end = nextFunc ?? rest.endIndex
        let body = String(rest[..<end])
        XCTAssertFalse(body.contains("findSheetToolCard"), body)
        XCTAssertFalse(body.contains("findToolCard"), body)
        XCTAssertTrue(body.contains("dbAwareObservation"), body)
    }

    func testCommandCardAfterConnectFoldersToolCallUsesExecuteKind() throws {
        let tree = ChatMessageProto.encodeActionCardBlockForTesting(
            cardID: "http://googleusercontent.com/action_card_content/cmd_after_folder",
            title: "运行命令",
            body: "允许运行以下命令",
            allowLabel: "允许",
            denyLabel: "拒绝",
            detailLabel: "命令",
            detailText: "`echo hi`",
            iconName: "shield_lock_rond100",
            stateFlag: 1,
            actionKindCode: 2
        )
        let remy = ChatMessageProto.encodeRemyProcessingStateForTesting(
            detailedToolCalls: [
                DecodedToolCall(
                    name: "connect_folders",
                    permissionNamespace: "client",
                    permissionName: "connect_folders"
                ),
            ],
            goalStatus: .blocked,
            isTaskComplete: false
        )
        let decoded = try ChatMessageProto.decode(
            ChatMessageProto.encodeForTesting(
                messageUUID: "m_cmd_after_folder",
                text: "",
                chatUUID: "c_cmd_after_folder",
                messageTree: tree,
                remyProcessingStates: [remy]
            )
        )
        guard let pending = decoded.pendingActionCard else {
            TestLog.fail("command card should stay pending")
            return
        }
        let approval = ApprovalRequest.fromDBActionCard(
            pending,
            pk: 99,
            toolCalls: decoded.remyToolCalls
        )
        XCTAssertEqual(approval.kind, "command")
        XCTAssertEqual(approval.acpKind, "execute")
    }

    func testBrowserWaitDoesNotReopenCompletedActionCard() throws {
        let decoded = try ChatMessageProto.decode(
            ChatMessageProto.encodeForTesting(
                messageUUID: "m_browser_wait",
                text: "waiting",
                chatUUID: "c_browser",
                messageTree: ChatMessageProto.encodeActionCardBlockForTesting(
                    cardID: "http://googleusercontent.com/action_card_content/done_card",
                    title: "运行命令",
                    body: "done",
                    allowLabel: "允许",
                    denyLabel: "拒绝",
                    detailLabel: "命令",
                    detailText: "`echo done`",
                    actionKindCode: 2,
                    allowResolved: "已允许",
                    denyResolved: "已拒绝"
                ),
                remyProcessingStates: [
                    ChatMessageProto.encodeRemyProcessingStateForTesting(
                        goalStatus: .running,
                        browserActuationState: 2,
                        isTaskComplete: false
                    ),
                ]
            )
        )
        XCTAssertTrue(decoded.browserWaitingForUser)
        XCTAssertNil(decoded.pendingActionCard)
    }

    func testConsentBlockWithoutActionCardsDoesNotBlockFinish() throws {
        let decoded = try ChatMessageProto.decode(
            ChatMessageProto.encodeForTesting(
                messageUUID: "m_consent_only",
                text: "",
                chatUUID: "c_consent_only",
                remyProcessingStates: [
                    ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .running),
                ]
            )
        )
        let snapshot = DBReplySnapshot(
            markdown: decoded.text,
            pk: 1,
            opt: 1,
            messageIndex: 0,
            byteSize: 1,
            rowCount: 1,
            hasTaskArtifacts: false,
            activityBlockCount: decoded.activityBlockCount,
            thoughtField19Count: 0,
            thoughtField21Count: 0,
            topLevelVarints: [:],
            keyVersion: 1,
            cipherBytes: 1,
            plainBytes: 1,
            completionSignal: .streaming,
            hasToolConsentBlock: true,
            remyToolCalls: [],
            generatedImages: [],
            goalStatus: .running,
            actionCards: []
        )
        var state = TurnReplyState()
        let observation = DBTurnCoordinator.observation(
            state: &state,
            result: .decrypted(snapshot),
            approval: nil,
            log: { _ in }
        )
        XCTAssertFalse(observation.blocksFinish)
        XCTAssertNil(observation.approval)
    }

    func testCombineUsesLatestRowTaskCompleteForPending() {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        guard let source = try? String(
            contentsOf: root.appendingPathComponent("Sources/GeminiTaskACPKit/Storage/DBReplySnapshotCombiner.swift"),
            encoding: .utf8
        ) else {
            TestLog.fail("DBReplySnapshotCombiner source missing")
            return
        }
        XCTAssertTrue(source.contains("remyTaskComplete: latest.remyTaskComplete"), source)
        XCTAssertFalse(source.contains("remyTaskComplete: rows.contains(where: \\.remyTaskComplete)"), source)
    }

    func testDecodeActionCardButtonLabelIgnoresResolvedState() throws {
        let decoded = try decodePK62(goal: .done, taskComplete: true)
        XCTAssertEqual(decoded.actionCards[0].allowLabel, "允许")
        XCTAssertEqual(decoded.actionCards[0].denyLabel, "拒绝")
    }

    private func decodePK62(goal: RemyGoalStatus, taskComplete: Bool) throws -> DecodedChatMessage {
        let tree = ChatMessageProto.encodeActionCardBlockForTesting(
            cardID: "http://googleusercontent.com/action_card_content/62",
            title: "运行命令",
            body: "允许运行以下命令",
            allowLabel: "允许",
            denyLabel: "拒绝",
            warningText: "此命令可能会修改文件",
            detailLabel: "命令",
            detailText: "`echo hi`",
            iconName: "shield_lock_rond100",
            stateFlag: 1,
            actionKindCode: 2,
            allowResolved: "已允许",
            denyResolved: "已拒绝"
        )
        return try ChatMessageProto.decode(
            ChatMessageProto.encodeForTesting(
                messageUUID: "m62",
                text: "done",
                chatUUID: "c_cmd",
                completenessState: .complete,
                messageTree: tree,
                remyProcessingStates: [
                    ChatMessageProto.encodeRemyProcessingStateForTesting(
                        goalStatus: goal,
                        isTaskComplete: taskComplete
                    ),
                ]
            )
        )
    }

    private func snapshotFromDecoded(_ decoded: DecodedChatMessage, pk: Int64) -> DBReplySnapshot {
        DBReplySnapshot(
            markdown: decoded.text,
            pk: pk,
            opt: 10,
            messageIndex: 1,
            byteSize: 40,
            rowCount: 1,
            hasTaskArtifacts: false,
            activityBlockCount: decoded.activityBlockCount,
            thoughtField19Count: decoded.thoughtField19Count,
            thoughtField21Count: decoded.thoughtField21Count,
            topLevelVarints: decoded.topLevelVarints,
            keyVersion: 1,
            cipherBytes: 40,
            plainBytes: 24,
            completionSignal: decoded.completionSignal,
            wasStopped: decoded.wasStopped,
            hasToolConsentBlock: decoded.hasToolConsentBlock,
            remyToolCalls: decoded.remyToolCalls,
            generatedImages: decoded.generatedImages,
            goalStatus: decoded.latestGoalStatus,
            browserWaitingForUser: decoded.browserWaitingForUser,
            remyTaskComplete: decoded.remyTaskComplete,
            chatUUID: decoded.chatUUID,
            messageUUID: decoded.messageUUID,
            actionCards: decoded.actionCards
        )
    }
}
