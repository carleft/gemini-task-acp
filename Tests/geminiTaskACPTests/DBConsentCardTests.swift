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
        try testBlockedHintWithoutActionCardsExposesFlagsAndNilPendingCard()
        testCombineUsesLatestRowTaskCompleteForPending()
        try testDecodeActionCardButtonLabelIgnoresResolvedState()
        try testF13ToolConsentBlockDecodesActionsAndButtonIDs()
        try testF13ButtonTypeFallbackWithoutActionField()
        try testF13NonInteractiveAndMalformedShapesReturnNilAndKeepConsentFlag()
        try testF13FeatureFlagDisabledFallsBackToConsentFlagOnly()
        try testF13CoexistingWithF52PrioritizesApproval()
        testCombinePreservesF13ActionCardsAcrossRows()
        try testF13SingleButtonReturnsNilAndKeepsConsentFlag()
        try testF13DenyFallbackExcludesExplicitAllowActions()
        try testF13OneofActionFieldUsesLastWins()
        try testF13DecodeLimitFlagDisablesWithoutGlobalEnv()
        testCombineDoesNotResurrectStaleActionCardsAfterProgress()
        try testF13FullChainConvergenceAllowRejectAndStopped()
        testCombineRemyTaskCompleteDoesNotOverridePartialStreaming()
        testCombineDoesNotInheritStaleF24OverUnparsedF13()
        testCombineF13FollowedByF52DoesNotMaskElicitation()
        testTurnEngineRepeatedFinishPreservesUnresolvedConsentNotice()
        testToolCardMatchingPriorityCapAndToolOverride()
        try testF13ActionFieldSemanticsPropagation()
        testToolCardMatchingReverseExclusionAndPriorityReorder()
        testUnexpectedDialogDefensiveCancelSelection()
        testForbiddenHostPositiveButtonCompoundLabelsAndNegatives()
        testButtonSnapshotChildTextFallbackAndReverseExclusion()
        testResidualPostClickDeclinedCardClassification()
        try testDeduplicatedActionCardsMoveUpdatedCardToEnd()
        testP04ExpandedScopeAmbiguousCardMatchingAndApprovalFidelity()
        testP04CollectApprovalTextPreservesRepeatedLines()
        testP04ToolCardResolveRunnerExpandedScopeAndPathTargets()
        try testP04FromDBActionCardPreservesWarningText()
        testP04RequestPermissionEmitsWarningRawInput()
        try testF08UnparsedF13ThenValidF24ResetsConsentFlag()
        try testF08DecodeF13DisabledClearsPriorF24OnSameRow()
        testF07NoNewRowHeldPreservesControlPlaneTruncated()
        testF07StoppedTruncatedDoesNotBlockFinish()
        testF07CompleteTruncatedSurfacesObservationError()
    }

    func testF08UnparsedF13ThenValidF24ResetsConsentFlag() throws {
        var badConsentBlock = Data()
        ProtobufWireWriter.appendBytes(13, Data([0xFF, 0xFF, 0xFF]), to: &badConsentBlock)
        var badTree = Data()
        ProtobufWireWriter.appendBytes(1, badConsentBlock, to: &badTree)
        let validTree = ChatMessageProto.encodeActionCardBlockForTesting(
            cardID: "old",
            title: "Old",
            body: "",
            allowLabel: "Allow",
            denyLabel: "Deny"
        )
        let tree = badTree + validTree
        let decoded = try ChatMessageProto.decode(
            ChatMessageProto.encodeForTesting(
                messageUUID: "m_f08",
                text: "ok",
                chatUUID: "c_f08",
                messageTree: tree,
                remyProcessingStates: [
                    ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .blocked),
                ]
            )
        )
        XCTAssertFalse(decoded.unparsedConsentAfterLastCard)
        XCTAssertEqual(decoded.actionCards.count, 1)
    }

    func testF08DecodeF13DisabledClearsPriorF24OnSameRow() throws {
        let oldTree = ChatMessageProto.encodeActionCardBlockForTesting(
            cardID: "old",
            title: "Old",
            body: "",
            allowLabel: "Allow",
            denyLabel: "Deny"
        )
        var f13Block = Data()
        ProtobufWireWriter.appendBytes(13, Data([0xFF, 0xFF, 0xFF]), to: &f13Block)
        var f13Tree = Data()
        ProtobufWireWriter.appendBytes(1, f13Block, to: &f13Tree)
        let tree = oldTree + f13Tree
        let decoded = try ChatMessageProto.decode(
            ChatMessageProto.encodeForTesting(
                messageUUID: "m_f08b",
                text: "ok",
                chatUUID: "c_f08b",
                messageTree: tree
            ),
            limits: ChatMessageDecodeLimits(decodeF13Consent: false)
        )
        XCTAssertNil(decoded.pendingActionCard)
        XCTAssertTrue(decoded.actionCards.isEmpty)
    }

    private func minimalSnapshot(
        pk: Int64,
        controlPlaneTruncated: Bool = false,
        completenessLabel: String = "unspecified",
        wasStopped: Bool = false,
        completionSignal: DBCompletionSignal = .unknown,
        remyTaskComplete: Bool = false
    ) -> DBReplySnapshot {
        DBReplySnapshot(
            markdown: "",
            pk: pk,
            opt: 1,
            messageIndex: 1,
            byteSize: 1,
            rowCount: 1,
            hasTaskArtifacts: false,
            activityBlockCount: 0,
            thoughtField19Count: 0,
            thoughtField21Count: 0,
            topLevelVarints: [:],
            keyVersion: 1,
            cipherBytes: 1,
            plainBytes: 1,
            completionSignal: completionSignal,
            completenessLabel: completenessLabel,
            wasStopped: wasStopped,
            remyTaskComplete: remyTaskComplete,
            controlPlaneTruncated: controlPlaneTruncated
        )
    }

    func testF07NoNewRowHeldPreservesControlPlaneTruncated() {
        var state = TurnReplyState()
        state.emittedFromDB = true
        state.lastDBSnapshot = minimalSnapshot(pk: 9, controlPlaneTruncated: true, completenessLabel: "complete")
        let obs = DBTurnCoordinator.observation(
            state: &state,
            result: .noNewRow(),
            approval: nil,
            log: { _ in }
        )
        XCTAssertTrue(obs.controlPlaneTruncated)
    }

    func testF07StoppedTruncatedDoesNotBlockFinish() {
        let snap = minimalSnapshot(
            pk: 10,
            controlPlaneTruncated: true,
            wasStopped: true,
            completionSignal: .stopped
        )
        var state = TurnReplyState()
        let obs = DBTurnCoordinator.observation(
            state: &state,
            result: .decrypted(snap),
            approval: nil,
            log: { _ in }
        )
        XCTAssertFalse(obs.blocksFinish)
        XCTAssertTrue(obs.controlPlaneTruncated)
    }

    func testF07CompleteTruncatedSurfacesObservationError() {
        let snap = minimalSnapshot(
            pk: 11,
            controlPlaneTruncated: true,
            completenessLabel: "complete",
            remyTaskComplete: true
        )
        var state = TurnReplyState()
        let obs = DBTurnCoordinator.observation(
            state: &state,
            result: .decrypted(snap),
            approval: nil,
            log: { _ in }
        )
        XCTAssertNotNil(obs.error)
        XCTAssertTrue(obs.blocksFinish)
    }

    func testP04ExpandedScopeAmbiguousCardMatchingAndApprovalFidelity() {
        let always = ToolCardMatching.ButtonSnapshot(identifier: "", title: "Always allow", description: "")
        XCTAssertEqual(ToolCardMatching.matchPriority(button: always, allow: true, expected: nil), 0)
        XCTAssertEqual(
            ToolCardMatching.matchPriority(
                button: always,
                allow: true,
                expected: ApprovalRequest(kind: "tool", title: "T", target: "A", identity: "id", allowLabel: "Always allow")
            ),
            0
        )
        let cancel = ToolCardMatching.ButtonSnapshot(identifier: "", title: "Cancel", description: "")
        XCTAssertGreaterThan(ToolCardMatching.matchPriority(button: cancel, allow: false, expected: nil), 0)
        let expected = ApprovalRequest(kind: "tool", title: "Run tool?", target: "tool_A", identity: "c1", stableIdentity: "c1")
        XCTAssertFalse(ToolCardMatching.toolConsentCardMatches(text: "Run tool?\ntool_AB", expected: expected))
        XCTAssertFalse(ToolCardMatching.toolConsentCardMatches(text: "Folder\n/tmp/AB", expected: ApprovalRequest(
            kind: "folder", title: "Folder", target: "/tmp/A", identity: "f1", stableIdentity: "f1"
        )))
        struct Card { var request: ApprovalRequest; var id: Int }
        let a = Card(request: expected, id: 1)
        let b = Card(request: expected, id: 2)
        if case .ambiguous(let n) = ToolCardMatching.selectUniqueCard(
            from: [a, b],
            isSameAnchor: { $0.id == $1.id },
            request: { $0.request },
            expected: expected
        ) {
            XCTAssertEqual(n, 2)
        } else {
            XCTFail("expected ambiguous multi-card match")
        }
        XCTAssertEqual(ApprovalRequest.unwrapEnclosingCodeSpan("`echo alpha`"), "echo alpha")
        XCTAssertEqual(ApprovalRequest.unwrapEnclosingCodeSpan("echo `date`"), "echo `date`")
        XCTAssertFalse(ToolCardMatching.requestMatchesExpected(
            ApprovalRequest(kind: "execute", title: "Run", target: "echo foo`", identity: "x"),
            expected: ApprovalRequest(kind: "execute", title: "Run", target: "echo foo", identity: "y")
        ))
        let withWarning = ApprovalRequest(
            kind: "tool",
            title: "T",
            target: "cmd",
            identity: "w1",
            stableIdentity: "w1",
            warningText: "careful"
        )
        var copy = withWarning
        copy.warningText = "changed"
        XCTAssertNotEqual(withWarning, copy)
    }

    func testP04CollectApprovalTextPreservesRepeatedLines() {
        let multiline = ToolCardMatching.collectApprovalText(
            nodeAttributes: ["echo hi", "echo hi"],
            childTexts: ["echo hi\necho hi"]
        )
        XCTAssertEqual(multiline, "echo hi\necho hi\necho hi")
        let dedupedOwn = ToolCardMatching.collectApprovalText(
            nodeAttributes: ["title", "title", "body"],
            childTexts: []
        )
        XCTAssertEqual(dedupedOwn, "title\nbody")
    }

    func testP04ToolCardResolveRunnerExpandedScopeAndPathTargets() {
        let fastTimings = ToolCardResolveTimings(
            matchTimeout: 0.05,
            matchIntervalUs: 10_000,
            cardRenderTimeout: 0.05,
            cardRenderIntervalUs: 10_000,
            buttonEnableTimeout: 0.05,
            buttonEnableIntervalUs: 10_000
        )
        func waitUntil(_ timeout: TimeInterval, intervalUs: useconds_t, body: () -> Bool) -> Bool {
            let deadline = CFAbsoluteTimeGetCurrent() + timeout
            while CFAbsoluteTimeGetCurrent() < deadline {
                if body() { return true }
                usleep(intervalUs)
            }
            return body()
        }
        var presses = 0
        let ops = ToolCardResolveOps<String, String>(
            isChatMatched: { _ in true },
            invalidateSidebarCache: {},
            focusTarget: { _ in (true, nil) },
            refreshAndCheckChatMatched: { _ in true },
            refreshWindowAfterMatch: {},
            isAgentViewActive: { false },
            scanCards: {
                ToolCardScanOutcome(
                    hasCard: true,
                    allowButton: "always",
                    denyButton: "deny",
                    detail: "ok",
                    hasExpandedScopeAllowOnly: true
                )
            },
            refreshAndScanCards: { nil },
            isButtonEnabled: { _ in true },
            pressButton: { _ in presses += 1; return .success },
            pressDecisionSheet: {},
            restoreFocusArtifacts: { _ in },
            recordHealth: { _, _ in },
            waitUntil: waitUntil
        )
        let expandedExpected = ApprovalRequest(
            kind: "tool",
            title: "Connect?",
            target: "Tool",
            identity: "expanded",
            stableIdentity: "expanded",
            allowLabel: "Always allow",
            denyLabel: "Cancel"
        )
        let blockedAllow = ToolCardResolveRunner.run(
            chatUUID: "c",
            allow: true,
            expected: expandedExpected,
            timings: fastTimings,
            ops: ops
        )
        XCTAssertFalse(blockedAllow.ok)
        XCTAssertEqual(blockedAllow.reason, "expanded-scope-allow-blocked")
        XCTAssertEqual(presses, 0)
        presses = 0
        let allowedDeny = ToolCardResolveRunner.run(
            chatUUID: "c",
            allow: false,
            expected: expandedExpected,
            timings: fastTimings,
            ops: ops
        )
        XCTAssertTrue(allowedDeny.ok)
        XCTAssertEqual(presses, 1)

        let buttons = [
            ToolCardMatching.ButtonSnapshot(identifier: "", title: "Allow once", description: ""),
            ToolCardMatching.ButtonSnapshot(identifier: "", title: "Always allow", description: ""),
            ToolCardMatching.ButtonSnapshot(identifier: "", title: "Cancel", description: ""),
        ]
        let (allowIndex, denyIndex) = ToolCardMatching.selectBestButtons(buttons: buttons, expected: nil)
        XCTAssertEqual(allowIndex, 0)
        XCTAssertEqual(buttons[allowIndex!].title, "Allow once")
        XCTAssertNotNil(denyIndex)

        XCTAssertFalse(ToolCardMatching.toolConsentCardMatches(
            text: "Folder\n/tmp/A B",
            expected: ApprovalRequest(kind: "folder", title: "Folder", target: "/tmp/A", identity: "ab", stableIdentity: "ab")
        ))
        XCTAssertFalse(ToolCardMatching.toolConsentCardMatches(
            text: "Run tool-A-prod",
            expected: ApprovalRequest(kind: "tool", title: "Run", target: "tool-A", identity: "suffix", stableIdentity: "suffix")
        ))
    }

    func testP04FromDBActionCardPreservesWarningText() throws {
        let decoded = try decodePK62(goal: .blocked, taskComplete: false)
        guard let card = decoded.pendingActionCard else {
            return XCTFail("expected pending action card")
        }
        let approval = ApprovalRequest.fromDBActionCard(card, pk: 62, toolCalls: decoded.remyToolCalls)
        XCTAssertEqual(approval.warningText, "此命令可能会修改文件")
    }

    func testP04RequestPermissionEmitsWarningRawInput() {
        let approval = ApprovalRequest(
            kind: "tool",
            title: "Run",
            target: "echo",
            identity: "warn-test",
            stableIdentity: "warn-test",
            warningText: "careful"
        )
        let transport = P04CapturingPermissionTransport()
        let logDir = FileManager.default.temporaryDirectory.appendingPathComponent("p04-warn-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: logDir) }
        let flow = TurnPermissionFlow(
            driver: P04NoopPermissionDriver(),
            transport: transport,
            turnLog: TurnLog(environment: [:], directory: logDir),
            recorder: TurnTraceRecorder(turnLog: TurnLog(environment: [:], directory: logDir))
        )
        let trace = TurnTrace(logDir: logDir, traceDir: logDir, env: [:])
        _ = flow.requestPermission(
            sessionId: "s",
            approval: approval,
            turnId: "t",
            obsSeq: 1,
            trace: trace,
            control: TurnControl()
        )
        let toolCall = transport.lastPermissionParams?["toolCall"] as? [String: Any]
        let rawInput = toolCall?["rawInput"] as? [String: String]
        XCTAssertEqual(rawInput?["warning"], "careful")
    }

    func testDeduplicatedActionCardsMoveUpdatedCardToEnd() throws {
        let sameRow = try ChatMessageProto.decode(
            ChatMessageProto.encodeForTesting(
                messageUUID: "m1",
                text: "t",
                chatUUID: "c",
                messageTree: ChatMessageProto.encodeActionCardBlockForTesting(
                    cardID: "dup",
                    title: "A",
                    body: "first",
                    allowLabel: "OK",
                    denyLabel: "No"
                )
                    + ChatMessageProto.encodeActionCardBlockForTesting(
                        cardID: "other",
                        title: "B",
                        body: "mid",
                        allowLabel: "OK",
                        denyLabel: "No"
                    )
                    + ChatMessageProto.encodeActionCardBlockForTesting(
                        cardID: "dup",
                        title: "A2",
                        body: "updated",
                        allowLabel: "OK",
                        denyLabel: "No"
                    )
            )
        )
        XCTAssertEqual(sameRow.actionCards.map(\.cardID), ["other", "dup"])
        XCTAssertEqual(sameRow.actionCards.last?.title, "A2")
    }

    func testPK468FolderCardIsPendingAndSynthesizesDBApproval() throws {
        let cardID = "http://googleusercontent.com/action_card_content/8177240758676482791"
        let tree = ChatMessageProto.encodeActionCardBlockForTesting(
            cardID: cardID,
            title: "关联文件夹",
            body: "允许访问以下文件夹：\n• /Users/example/.t3/userdata/attachments",
            allowLabel: "允许",
            denyLabel: "跳过",
            iconName: "folder_open",
            stateFlag: 1,
            actionKindCode: 5,
            targetPath: "/Users/example/.t3/userdata/attachments",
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
        XCTAssertEqual(decoded.actionCards[0].targetPath, "/Users/example/.t3/userdata/attachments")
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
        XCTAssertEqual(approval.target, "/Users/example/.t3/userdata/attachments")
        XCTAssertEqual(approval.title, "关联文件夹: attachments")
        XCTAssertEqual(approval.identity, "db-action-card:\(cardID)")
        XCTAssertEqual(approval.stableIdentity, "db-action-card:\(cardID)")
        XCTAssertEqual(approval.allowLabel, "允许")
        XCTAssertEqual(approval.denyLabel, "跳过")
        XCTAssertTrue(approval.body.contains("/Users/example/.t3/userdata/attachments"), approval.body)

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
        XCTAssertEqual(observation.approval?.target, "/Users/example/.t3/userdata/attachments")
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

    func testBlockedHintWithoutActionCardsExposesFlagsAndNilPendingCard() throws {
        let hintText = "请先在 Gemini 应用设置中手动开启 Git app，然后再试。"
        let decoded = try ChatMessageProto.decode(
            ChatMessageProto.encodeForTesting(
                messageUUID: "m_git_app_blocked",
                text: hintText,
                chatUUID: "c_git_app_blocked",
                completenessState: .complete,
                remyProcessingStates: [
                    ChatMessageProto.encodeRemyProcessingStateForTesting(
                        detailedToolCalls: [
                            DecodedToolCall(
                                toolCallId: "tc-git-1",
                                name: "git_status",
                                summary: "Checking git status"
                            ),
                        ],
                        goalStatus: .blocked,
                        isTaskComplete: false
                    ),
                ]
            )
        )
        XCTAssertTrue(decoded.actionCards.isEmpty)
        XCTAssertEqual(decoded.latestGoalStatus, .blocked)
        XCTAssertNil(decoded.pendingActionCard)

        let blockedSnapshot = snapshotFromDecoded(decoded, pk: 201)
        XCTAssertNil(blockedSnapshot.pendingActionCard)
        XCTAssertEqual(blockedSnapshot.goalStatus, .blocked)
        XCTAssertEqual(blockedSnapshot.completionSignal, .streaming)
        var state = TurnReplyState()
        let blockedObs = DBTurnCoordinator.observation(
            state: &state,
            result: .decrypted(blockedSnapshot),
            approval: nil,
            log: { _ in }
        )
        XCTAssertNil(blockedObs.pendingActionCard)
        XCTAssertNil(blockedObs.approval)
        XCTAssertFalse(blockedObs.blocksFinish)
        XCTAssertEqual(blockedObs.goalStatus, .blocked)
        XCTAssertEqual(blockedObs.markdown, hintText)

        var consentSnapshot = blockedSnapshot
        consentSnapshot.goalStatus = .running
        consentSnapshot.hasToolConsentBlock = true
        XCTAssertNil(consentSnapshot.pendingActionCard)
        XCTAssertTrue(consentSnapshot.hasToolConsentBlock)
        var consentState = TurnReplyState()
        let consentObs = DBTurnCoordinator.observation(
            state: &consentState,
            result: .decrypted(consentSnapshot),
            approval: nil,
            log: { _ in }
        )
        XCTAssertNil(consentObs.pendingActionCard)
        XCTAssertNil(consentObs.approval)
        XCTAssertFalse(consentObs.blocksFinish)
        XCTAssertTrue(consentObs.hasToolConsentBlock)
        XCTAssertEqual(consentObs.markdown, hintText)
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

    func testF13ToolConsentBlockDecodesActionsAndButtonIDs() throws {
        let tree = ChatMessageProto.encodeToolConsentBlockForTesting(
            toolName: "git_desktop",
            toolTitle: "Git (desktop)",
            toolDescription: "Inspect repositories on this Mac",
            actionsTitle: "Connect Git (desktop)",
            actionsDescription: "Allow Gemini to connect to Git (desktop)?",
            buttons: [
                (buttonType: 2, label: "Not now", actionField: 6),
                (buttonType: 1, label: "Continue", actionField: 8),
            ]
        )
        let decoded = try ChatMessageProto.decode(
            ChatMessageProto.encodeForTesting(
                messageUUID: "m_f13_git",
                text: "",
                chatUUID: "c_f13",
                messageTree: tree,
                remyProcessingStates: [
                    ChatMessageProto.encodeRemyProcessingStateForTesting(
                        detailedToolCalls: [DecodedToolCall(toolCallId: "tc-1", name: "git_status")],
                        goalStatus: .blocked,
                        isTaskComplete: false
                    ),
                ]
            )
        )
        XCTAssertTrue(decoded.hasToolConsentBlock)
        XCTAssertEqual(decoded.actionCards.count, 1)
        let card = decoded.actionCards[0]
        XCTAssertEqual(card.source, .toolConsentF13)
        XCTAssertEqual(card.cardID, "f13:git_desktop")
        XCTAssertEqual(card.title, "Connect Git (desktop)")
        XCTAssertEqual(card.body, "Allow Gemini to connect to Git (desktop)?")
        XCTAssertEqual(card.targetPath, "Git (desktop)")
        XCTAssertEqual(card.allowLabel, "Continue")
        XCTAssertEqual(card.denyLabel, "Not now")
        XCTAssertEqual(card.allowButtonIndex, 1)
        XCTAssertEqual(card.denyButtonIndex, 0)

        guard let pending = decoded.pendingActionCard else {
            TestLog.fail("f13 blocked row should expose pendingActionCard")
            return
        }
        let approval = ApprovalRequest.fromDBActionCard(pending, pk: 500, toolCalls: decoded.remyToolCalls)
        XCTAssertEqual(approval.kind, "tool")
        XCTAssertEqual(approval.acpKind, "other")
        XCTAssertEqual(approval.title, "Connect Git (desktop)")
        XCTAssertEqual(approval.target, "Git (desktop)")
        XCTAssertEqual(approval.allowLabel, "Continue")
        XCTAssertEqual(approval.denyLabel, "Not now")
        XCTAssertEqual(approval.allowButtonID, "ToolConsentActionButton_1")
        XCTAssertEqual(approval.denyButtonID, "ToolConsentActionButton_0")
        XCTAssertEqual(approval.identity, "db-action-card:f13:git_desktop")

        let snapshot = snapshotFromDecoded(decoded, pk: 500)
        var state = TurnReplyState()
        let observation = DBTurnCoordinator.observation(
            state: &state,
            result: .decrypted(snapshot),
            approval: nil,
            log: { _ in }
        )
        XCTAssertTrue(observation.blocksFinish)
        XCTAssertEqual(observation.approval?.kind, "tool")
        XCTAssertEqual(observation.approval?.acpKind, "other")
        XCTAssertEqual(observation.approval?.allowButtonID, "ToolConsentActionButton_1")
        XCTAssertEqual(observation.approval?.denyButtonID, "ToolConsentActionButton_0")
    }

    func testF13ButtonTypeFallbackWithoutActionField() throws {
        let tree = ChatMessageProto.encodeToolConsentBlockForTesting(
            preferenceToolName: "calendar_ext",
            preferenceDisplayName: "Google Calendar",
            preferenceDescription: "Read calendar events",
            buttons: [
                (buttonType: 3, label: "允许连接", actionField: nil),
                (buttonType: 2, label: "暂不", actionField: nil),
            ]
        )
        let decoded = try ChatMessageProto.decode(
            ChatMessageProto.encodeForTesting(
                messageUUID: "m_f13_fallback",
                text: "",
                chatUUID: "c_f13",
                messageTree: tree,
                remyProcessingStates: [
                    ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .blocked),
                ]
            )
        )
        XCTAssertEqual(decoded.actionCards.count, 1)
        let card = decoded.actionCards[0]
        XCTAssertEqual(card.source, .toolConsentF13)
        XCTAssertEqual(card.cardID, "f13:calendar_ext")
        XCTAssertEqual(card.title, "Google Calendar")
        XCTAssertEqual(card.body, "Read calendar events")
        XCTAssertEqual(card.allowButtonIndex, 0)
        XCTAssertEqual(card.denyButtonIndex, 1)
        XCTAssertEqual(card.allowLabel, "允许连接")
        XCTAssertEqual(card.denyLabel, "暂不")
    }

    func testF13NonInteractiveAndMalformedShapesReturnNilAndKeepConsentFlag() throws {
        let cases: [(name: String, tree: Data)] = [
            (
                "workspaceDeniedByEecc",
                ChatMessageProto.encodeToolConsentBlockForTesting(
                    toolName: "git_desktop",
                    toolTitle: "Git (desktop)",
                    workspaceDeniedByEecc: true,
                    actionsTitle: "Blocked by policy",
                    buttons: [(buttonType: 1, label: "Continue", actionField: 8)]
                )
            ),
            (
                "networkReauthRequiredAction",
                ChatMessageProto.encodeToolConsentBlockForTesting(
                    toolName: "git_desktop",
                    toolTitle: "Git (desktop)",
                    includeNetworkReauth: true,
                    actionsTitle: "Reauth",
                    buttons: [(buttonType: 1, label: "Continue", actionField: 8)]
                )
            ),
            (
                "onlyDirectOpenLinkAction",
                ChatMessageProto.encodeToolConsentBlockForTesting(
                    toolName: "git_desktop",
                    toolTitle: "Git (desktop)",
                    actionsTitle: "Open settings",
                    buttons: [(buttonType: 1, label: "Open", actionField: 5)]
                )
            ),
            (
                "preferenceOnlyWithoutF4",
                ChatMessageProto.encodeToolConsentBlockForTesting(
                    toolName: "git_desktop",
                    toolTitle: "Git (desktop)",
                    includePreferenceOnly: true
                )
            ),
            (
                "malformedBytes",
                {
                    var block = Data()
                    ProtobufWireWriter.appendBytes(13, Data([0xFF, 0xFF, 0xFF]), to: &block)
                    var tree = Data()
                    ProtobufWireWriter.appendBytes(1, block, to: &tree)
                    return tree
                }()
            ),
        ]
        for (name, tree) in cases {
            let decoded = try ChatMessageProto.decode(
                ChatMessageProto.encodeForTesting(
                    messageUUID: "m_f13_\(name)",
                    text: "",
                    chatUUID: "c_f13",
                    messageTree: tree,
                    remyProcessingStates: [
                        ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .blocked),
                    ]
                )
            )
            XCTAssertTrue(decoded.hasToolConsentBlock, "\(name) must preserve hasToolConsentBlock")
            XCTAssertTrue(decoded.actionCards.isEmpty, "\(name) must not emit DecodedActionCard")
            XCTAssertNil(decoded.pendingActionCard, "\(name) must fall back to 4s grace")
        }
    }

    func testF13FeatureFlagDisabledFallsBackToConsentFlagOnly() throws {
        let tree = ChatMessageProto.encodeToolConsentBlockForTesting(
            toolName: "git_desktop",
            toolTitle: "Git (desktop)",
            actionsTitle: "Connect Git (desktop)",
            buttons: [
                (buttonType: 1, label: "Continue", actionField: 8),
                (buttonType: 2, label: "Not now", actionField: 6),
            ]
        )
        XCTAssertTrue(RuntimeConfig.decodeF13Consent(environment: [:]))
        XCTAssertFalse(RuntimeConfig.decodeF13Consent(environment: ["GEMINI_TASK_ACP_DECODE_F13_CONSENT": "0"]))
        XCTAssertFalse(RuntimeConfig.decodeF13Consent(environment: ["GEMINI_TASK_ACP_DECODE_F13_CONSENT": "false"]))
        XCTAssertFalse(RuntimeConfig.decodeF13Consent(environment: ["GEMINI_TASK_ACP_DECODE_F13_CONSENT": "no"]))
        try withEnvironment(["GEMINI_TASK_ACP_DECODE_F13_CONSENT": "0"]) {
            let decoded = try ChatMessageProto.decode(
                ChatMessageProto.encodeForTesting(
                    messageUUID: "m_f13_off",
                    text: "",
                    chatUUID: "c_f13",
                    messageTree: tree,
                    remyProcessingStates: [
                        ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .blocked),
                    ]
                )
            )
            XCTAssertTrue(decoded.hasToolConsentBlock)
            XCTAssertTrue(decoded.actionCards.isEmpty)
            XCTAssertNil(decoded.pendingActionCard)
        }
    }

    func testF13CoexistingWithF52PrioritizesApproval() throws {
        var tree = ChatMessageProto.encodeToolConsentBlockForTesting(
            toolName: "git_desktop",
            toolTitle: "Git (desktop)",
            actionsTitle: "Connect Git (desktop)",
            buttons: [
                (buttonType: 1, label: "Continue", actionField: 8),
                (buttonType: 2, label: "Not now", actionField: 6),
            ]
        )
        tree.append(ChatMessageProto.encodeMessageTreeForTesting(hasElicitationsBlock: true))
        let decoded = try ChatMessageProto.decode(
            ChatMessageProto.encodeForTesting(
                messageUUID: "m_f13_f52",
                text: "",
                chatUUID: "c_f13",
                messageTree: tree,
                remyProcessingStates: [
                    ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .blocked),
                ]
            )
        )
        XCTAssertTrue(decoded.hasToolConsentBlock)
        XCTAssertTrue(decoded.hasElicitationsBlock)
        XCTAssertNotNil(decoded.pendingActionCard)
        let snapshot = snapshotFromDecoded(decoded, pk: 501)
        var state = TurnReplyState()
        let observation = DBTurnCoordinator.observation(
            state: &state,
            result: .decrypted(snapshot),
            approval: nil,
            log: { _ in }
        )
        XCTAssertNotNil(observation.approval)
        XCTAssertTrue(observation.blocksFinish)
        XCTAssertTrue(observation.hasToolConsentBlock)
        XCTAssertTrue(observation.hasElicitationsBlock)
    }

    func testCombinePreservesF13ActionCardsAcrossRows() {
        let f13Card = DecodedActionCard(
            cardID: "f13:git_desktop",
            title: "Connect Git (desktop)",
            body: "Allow Gemini to connect to Git (desktop)?",
            allowLabel: "Continue",
            denyLabel: "Not now",
            targetPath: "Git (desktop)",
            source: .toolConsentF13,
            allowButtonIndex: 1,
            denyButtonIndex: 0
        )
        let row1 = CachedDecodedRow(
            chatUUID: "c_f13",
            pk: 1,
            opt: 1,
            messageIndex: 0,
            byteSize: 10,
            hasTaskArtifacts: false,
            text: "",
            normalizedText: "",
            activityBlockCount: 1,
            thoughtField19Count: 1,
            thoughtField21Count: 0,
            topLevelVarints: [:],
            keyVersion: 1,
            cipherBytes: 10,
            plainBytes: 10,
            thoughtLines: [],
            completionSignal: .streaming,
            completenessLabel: "partial",
            segmentLabel: "partial",
            wasStopped: false,
            abortReasonLabel: "unspecified",
            deliveryStatusLabel: "unspecified",
            deliveryStatusCode: nil,
            hasDeliveryFailure: false,
            deliveryFailureRetryable: false,
            hasNonUserAbort: false,
            waitingForUser: true,
            hasToolConsentBlock: true,
            hasElicitationsBlock: false,
            goalStatusLabel: "blocked",
            modelName: "Neon",
            goalStatus: .blocked,
            remyTaskComplete: false,
            messageUUID: "m_1",
            actionCards: [f13Card]
        )
        let row2 = CachedDecodedRow(
            chatUUID: "c_f13",
            pk: 2,
            opt: 2,
            messageIndex: 1,
            byteSize: 10,
            hasTaskArtifacts: false,
            text: "Waiting for permission",
            normalizedText: "Waiting for permission",
            activityBlockCount: 1,
            thoughtField19Count: 1,
            thoughtField21Count: 0,
            topLevelVarints: [:],
            keyVersion: 1,
            cipherBytes: 10,
            plainBytes: 10,
            thoughtLines: [],
            completionSignal: .streaming,
            completenessLabel: "partial",
            segmentLabel: "partial",
            wasStopped: false,
            abortReasonLabel: "unspecified",
            deliveryStatusLabel: "unspecified",
            deliveryStatusCode: nil,
            hasDeliveryFailure: false,
            deliveryFailureRetryable: false,
            hasNonUserAbort: false,
            waitingForUser: true,
            hasToolConsentBlock: true,
            hasElicitationsBlock: false,
            goalStatusLabel: "blocked",
            modelName: "Neon",
            goalStatus: .blocked,
            remyTaskComplete: false,
            messageUUID: "m_2",
            actionCards: []
        )
        let combined = DBReplySnapshotCombiner.combine([row1, row2])
        XCTAssertEqual(combined.actionCards, [f13Card])
        XCTAssertNotNil(combined.pendingActionCard)
        XCTAssertTrue(combined.hasToolConsentBlock)
    }

    func testF13SingleButtonReturnsNilAndKeepsConsentFlag() throws {
        let tree = ChatMessageProto.encodeToolConsentBlockForTesting(
            toolName: "git_desktop",
            toolTitle: "Git (desktop)",
            actionsTitle: "Connect Git (desktop)",
            buttons: [(buttonType: 1, label: "Continue", actionField: 8)]
        )
        let decoded = try ChatMessageProto.decode(
            ChatMessageProto.encodeForTesting(
                messageUUID: "m_f13_single",
                text: "",
                chatUUID: "c_f13",
                messageTree: tree,
                remyProcessingStates: [
                    ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .blocked),
                ]
            )
        )
        XCTAssertTrue(decoded.hasToolConsentBlock)
        XCTAssertTrue(decoded.actionCards.isEmpty)
        XCTAssertNil(decoded.pendingActionCard)
    }

    func testF13DenyFallbackExcludesExplicitAllowActions() throws {
        for allowAction: UInt64 in [4, 8, 10] {
            let tree = ChatMessageProto.encodeToolConsentBlockForTesting(
                toolName: "ext_app",
                toolTitle: "Ext App",
                actionsTitle: "Connect Ext App",
                buttons: [
                    (buttonType: 1, label: "Connect", actionField: 8),
                    (buttonType: 2, label: "Settings", actionField: allowAction),
                ]
            )
            let decoded = try ChatMessageProto.decode(
                ChatMessageProto.encodeForTesting(
                    messageUUID: "m_f13_allow_\(allowAction)",
                    text: "",
                    chatUUID: "c_f13",
                    messageTree: tree,
                    remyProcessingStates: [
                        ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .blocked),
                    ]
                )
            )
            XCTAssertTrue(decoded.hasToolConsentBlock)
            XCTAssertTrue(
                decoded.actionCards.isEmpty,
                "secondary button with explicit allow action \(allowAction) must not be classified as deny"
            )
        }
    }

    func testF13OneofActionFieldUsesLastWins() throws {
        var buttonMsg = Data()
        ProtobufWireWriter.appendVarintField(1, 2, to: &buttonMsg)
        ProtobufWireWriter.appendString(2, "Cancel", to: &buttonMsg)
        ProtobufWireWriter.appendBytes(8, Data(), to: &buttonMsg)
        ProtobufWireWriter.appendBytes(6, Data(), to: &buttonMsg)

        var allowMsg = Data()
        ProtobufWireWriter.appendVarintField(1, 1, to: &allowMsg)
        ProtobufWireWriter.appendString(2, "Continue", to: &allowMsg)
        ProtobufWireWriter.appendBytes(8, Data(), to: &allowMsg)

        var actions = Data()
        ProtobufWireWriter.appendBytes(1, allowMsg, to: &actions)
        ProtobufWireWriter.appendBytes(1, buttonMsg, to: &actions)
        ProtobufWireWriter.appendString(2, "Connect Tool", to: &actions)

        var consent = Data()
        ProtobufWireWriter.appendBytes(4, actions, to: &consent)
        var block = Data()
        ProtobufWireWriter.appendBytes(13, consent, to: &block)
        var tree = Data()
        ProtobufWireWriter.appendBytes(1, block, to: &tree)

        let decoded = try ChatMessageProto.decode(
            ChatMessageProto.encodeForTesting(
                messageUUID: "m_f13_oneof",
                text: "",
                chatUUID: "c_f13",
                messageTree: tree,
                remyProcessingStates: [
                    ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .blocked),
                ]
            )
        )
        XCTAssertEqual(decoded.actionCards.count, 1)
        XCTAssertEqual(decoded.actionCards[0].allowButtonIndex, 0)
        XCTAssertEqual(decoded.actionCards[0].denyButtonIndex, 1)
    }

    func testF13DecodeLimitFlagDisablesWithoutGlobalEnv() throws {
        let tree = ChatMessageProto.encodeToolConsentBlockForTesting(
            toolName: "git_desktop",
            toolTitle: "Git (desktop)",
            actionsTitle: "Connect Git (desktop)",
            buttons: [
                (buttonType: 1, label: "Continue", actionField: 8),
                (buttonType: 2, label: "Not now", actionField: 6),
            ]
        )
        var limits = ChatMessageDecodeLimits.default
        limits.decodeF13Consent = false
        let decoded = try ChatMessageProto.decode(
            ChatMessageProto.encodeForTesting(
                messageUUID: "m_f13_limit_off",
                text: "",
                chatUUID: "c_f13",
                messageTree: tree,
                remyProcessingStates: [
                    ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .blocked),
                ]
            ),
            limits: limits
        )
        XCTAssertTrue(decoded.hasToolConsentBlock)
        XCTAssertTrue(decoded.actionCards.isEmpty)
        XCTAssertNil(decoded.pendingActionCard)
    }

    func testCombineDoesNotResurrectStaleActionCardsAfterProgress() {
        let oldCard = DecodedActionCard(
            cardID: "http://googleusercontent.com/action_card_content/old",
            title: "关联文件夹",
            body: "old",
            allowLabel: "允许",
            denyLabel: "跳过",
            targetPath: "/tmp/old"
        )
        func makeRow(pk: Int64, goal: RemyGoalStatus, complete: Bool = false, stopped: Bool = false, elicit: Bool = false, cards: [DecodedActionCard] = []) -> CachedDecodedRow {
            CachedDecodedRow(
                chatUUID: "c_stale",
                pk: pk,
                opt: Int(pk),
                messageIndex: Int(pk),
                byteSize: 10,
                hasTaskArtifacts: false,
                text: "",
                normalizedText: "",
                activityBlockCount: 1,
                thoughtField19Count: 1,
                thoughtField21Count: 0,
                topLevelVarints: [:],
                keyVersion: 1,
                cipherBytes: 10,
                plainBytes: 10,
                thoughtLines: [],
                completionSignal: complete ? .complete : (stopped ? .stopped : .streaming),
                completenessLabel: complete ? "complete" : "partial",
                segmentLabel: complete ? "final" : "partial",
                wasStopped: stopped,
                abortReasonLabel: "unspecified",
                deliveryStatusLabel: "unspecified",
                deliveryStatusCode: nil,
                hasDeliveryFailure: false,
                deliveryFailureRetryable: false,
                hasNonUserAbort: false,
                waitingForUser: goal == .blocked,
                hasToolConsentBlock: false,
                hasElicitationsBlock: elicit,
                goalStatusLabel: goal.label,
                modelName: "Neon",
                goalStatus: goal,
                remyTaskComplete: complete,
                messageUUID: "m_\(pk)",
                actionCards: cards
            )
        }

        let afterRunning = DBReplySnapshotCombiner.combine([
            makeRow(pk: 1, goal: .blocked, cards: [oldCard]),
            makeRow(pk: 2, goal: .running),
            makeRow(pk: 3, goal: .blocked),
        ])
        XCTAssertTrue(afterRunning.actionCards.isEmpty)
        XCTAssertNil(afterRunning.pendingActionCard)

        let beforeF52 = DBReplySnapshotCombiner.combine([
            makeRow(pk: 1, goal: .blocked, cards: [oldCard]),
            makeRow(pk: 2, goal: .blocked, elicit: true),
        ])
        XCTAssertTrue(beforeF52.actionCards.isEmpty)
        XCTAssertNil(beforeF52.pendingActionCard)
    }

    func testF13FullChainConvergenceAllowRejectAndStopped() throws {
        let tree = ChatMessageProto.encodeToolConsentBlockForTesting(
            toolName: "git_desktop",
            toolTitle: "Git (desktop)",
            actionsTitle: "Connect Git (desktop)",
            buttons: [
                (buttonType: 1, label: "Continue", actionField: 8),
                (buttonType: 2, label: "Not now", actionField: 6),
            ]
        )
        func cachedRow(from decoded: DecodedChatMessage, pk: Int64) -> CachedDecodedRow {
            CachedDecodedRow(
                chatUUID: decoded.chatUUID,
                pk: pk,
                opt: Int(pk),
                messageIndex: Int(pk),
                byteSize: 40,
                hasTaskArtifacts: false,
                text: decoded.text,
                normalizedText: decoded.text,
                activityBlockCount: decoded.activityBlockCount,
                thoughtField19Count: decoded.thoughtField19Count,
                thoughtField21Count: decoded.thoughtField21Count,
                topLevelVarints: decoded.topLevelVarints,
                keyVersion: 1,
                cipherBytes: 40,
                plainBytes: 24,
                thoughtLines: decoded.thinkingLines,
                completionSignal: decoded.completionSignal,
                completenessLabel: decoded.completenessState.label,
                segmentLabel: decoded.segmentType.label,
                wasStopped: decoded.wasStopped,
                abortReasonLabel: decoded.abortReason.label,
                deliveryStatusLabel: decoded.deliveryStatus.label,
                deliveryStatusCode: nil,
                hasDeliveryFailure: decoded.hasDeliveryFailure,
                deliveryFailureRetryable: false,
                hasNonUserAbort: decoded.hasNonUserAbort,
                waitingForUser: decoded.waitingForUserFromDB,
                hasToolConsentBlock: decoded.hasToolConsentBlock,
                hasElicitationsBlock: decoded.hasElicitationsBlock,
                goalStatusLabel: decoded.latestGoalStatus.label,
                modelName: decoded.modelName,
                goalStatus: decoded.latestGoalStatus,
                remyTaskComplete: decoded.remyTaskComplete,
                messageUUID: decoded.messageUUID,
                actionCards: decoded.actionCards
            )
        }

        let blockedRow = cachedRow(from: try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m_allow_1",
            text: "",
            chatUUID: "c_chain",
            completenessState: .partial,
            messageTree: tree,
            remyProcessingStates: [ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .blocked)]
        )), pk: 1)
        let runningRow = cachedRow(from: try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m_allow_2",
            text: "Running",
            chatUUID: "c_chain",
            completenessState: .partial,
            messageTree: tree,
            remyProcessingStates: [ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .running)]
        )), pk: 2)
        let doneRow = cachedRow(from: try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m_allow_3",
            text: "All done",
            chatUUID: "c_chain",
            completenessState: .complete,
            messageTree: tree,
            remyProcessingStates: [ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .done, isTaskComplete: true)]
        )), pk: 3)

        let allowRunningSnap = DBReplySnapshotCombiner.combine([blockedRow, runningRow])
        XCTAssertNil(allowRunningSnap.pendingActionCard)
        XCTAssertFalse(allowRunningSnap.activeToolConsentBlock)
        XCTAssertFalse(allowRunningSnap.waitingForUser)

        let allowDoneSnap = DBReplySnapshotCombiner.combine([blockedRow, runningRow, doneRow])
        XCTAssertNil(allowDoneSnap.pendingActionCard)
        XCTAssertFalse(allowDoneSnap.activeToolConsentBlock)
        XCTAssertFalse(allowDoneSnap.waitingForUser)
        XCTAssertEqual(allowDoneSnap.completionSignal, .complete)
        var allowState = TurnReplyState()
        let allowObs = DBTurnCoordinator.observation(state: &allowState, result: .decrypted(allowDoneSnap), approval: nil, log: { _ in })
        XCTAssertNil(allowObs.approval)
        XCTAssertFalse(allowObs.blocksFinish)
        XCTAssertEqual(allowObs.dbCompletion, .complete)
        let allowEngine = TurnEngine(dbSettle: 0, dbCompleteSettle: 0, unresolvedConsentGrace: 1.0)
        _ = allowEngine.process(TurnEngineInput(observation: allowObs, obsSeq: 1, now: 1.0))
        let allowOut = allowEngine.finish(TurnEngineInput(observation: allowObs, obsSeq: 2, now: 1.0, commitFinal: true))
        XCTAssertTrue(allowOut.canFinish)
        XCTAssertEqual(allowOut.phase, .complete)
        XCTAssertEqual(allowOut.because, "db-complete")

        // Single-row Reject with explicit goalStatus=.done (remyTaskComplete=false)
        let rejectDoneDecoded = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m_reject_done",
            text: "Declined.",
            chatUUID: "c_chain",
            completenessState: .complete,
            messageTree: tree,
            remyProcessingStates: [ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .done, isTaskComplete: false)]
        ))
        let rejectDoneRow = cachedRow(from: rejectDoneDecoded, pk: 4)
        let rejectSnap = DBReplySnapshotCombiner.combine([rejectDoneRow])
        XCTAssertNil(rejectSnap.pendingActionCard)
        XCTAssertFalse(rejectSnap.activeToolConsentBlock)
        XCTAssertFalse(rejectSnap.waitingForUser)
        XCTAssertEqual(rejectSnap.completionSignal, .complete)
        var rejectState = TurnReplyState()
        let rejectObs = DBTurnCoordinator.observation(state: &rejectState, result: .decrypted(rejectSnap), approval: nil, log: { _ in })
        let rejectEngine = TurnEngine(dbSettle: 0, dbCompleteSettle: 0, unresolvedConsentGrace: 1.0)
        _ = rejectEngine.process(TurnEngineInput(observation: rejectObs, obsSeq: 1, now: 1.0))
        let rejectOut = rejectEngine.finish(TurnEngineInput(observation: rejectObs, obsSeq: 2, now: 1.0, commitFinal: true))
        XCTAssertTrue(rejectOut.canFinish)
        XCTAssertEqual(rejectOut.phase, .complete)
        XCTAssertEqual(rejectOut.because, "db-complete")

        // Multi-row Reject: [blockedRow, rejectDoneRow] (goalStatus=.done, remyTaskComplete=false)
        let multiRejectDoneSnap = DBReplySnapshotCombiner.combine([blockedRow, rejectDoneRow])
        XCTAssertNil(multiRejectDoneSnap.pendingActionCard)
        XCTAssertFalse(multiRejectDoneSnap.activeToolConsentBlock)
        XCTAssertFalse(multiRejectDoneSnap.waitingForUser)
        XCTAssertEqual(multiRejectDoneSnap.completionSignal, .complete)

        // Multi-row Reject: [blockedRow, rejectPlainRow] (no f31, no f13, completenessState=.complete)
        let rejectPlainDecoded = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m_reject_plain",
            text: "Declined without f31.",
            chatUUID: "c_chain",
            completenessState: .complete
        ))
        let multiRejectPlainSnap = DBReplySnapshotCombiner.combine([blockedRow, cachedRow(from: rejectPlainDecoded, pk: 5)])
        XCTAssertTrue(multiRejectPlainSnap.actionCards.isEmpty)
        XCTAssertNil(multiRejectPlainSnap.pendingActionCard)
        XCTAssertFalse(multiRejectPlainSnap.activeToolConsentBlock)
        XCTAssertFalse(multiRejectPlainSnap.waitingForUser)
        XCTAssertEqual(multiRejectPlainSnap.goalStatus, .unspecified)
        XCTAssertEqual(multiRejectPlainSnap.completionSignal, .complete)

        let stoppedDecoded = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m_stopped",
            text: "",
            chatUUID: "c_chain",
            completenessState: .partial,
            wasStopped: true,
            messageTree: tree,
            remyProcessingStates: [ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .blocked)]
        ))
        let stoppedSnap = DBReplySnapshotCombiner.combine([blockedRow, cachedRow(from: stoppedDecoded, pk: 6)])
        XCTAssertNil(stoppedSnap.pendingActionCard)
        XCTAssertFalse(stoppedSnap.activeToolConsentBlock)
        XCTAssertFalse(stoppedSnap.waitingForUser)
        XCTAssertEqual(stoppedSnap.completionSignal, .stopped)
    }

    func testCombineRemyTaskCompleteDoesNotOverridePartialStreaming() {
        let streamingDoneRow = CachedDecodedRow(
            chatUUID: "c_stream_complete",
            pk: 1,
            opt: 2,
            messageIndex: 1,
            byteSize: 40,
            hasTaskArtifacts: false,
            text: "Still streaming final text",
            normalizedText: "Still streaming final text",
            activityBlockCount: 1,
            thoughtField19Count: 0,
            thoughtField21Count: 0,
            topLevelVarints: [:],
            keyVersion: 1,
            cipherBytes: 40,
            plainBytes: 24,
            thoughtLines: [],
            completionSignal: .streaming,
            completenessLabel: "partial",
            segmentLabel: "partial",
            wasStopped: false,
            abortReasonLabel: "unspecified",
            deliveryStatusLabel: "unspecified",
            deliveryStatusCode: nil,
            hasDeliveryFailure: false,
            deliveryFailureRetryable: false,
            hasNonUserAbort: false,
            waitingForUser: false,
            hasToolConsentBlock: false,
            hasElicitationsBlock: false,
            goalStatusLabel: "done",
            modelName: "Neon",
            goalStatus: .done,
            remyTaskComplete: true,
            messageUUID: "m_stream_1",
            actionCards: []
        )
        let snap = DBReplySnapshotCombiner.combine([streamingDoneRow])
        XCTAssertTrue(snap.remyTaskComplete)
        XCTAssertEqual(snap.completionSignal, .streaming)
    }

    func testCombineDoesNotInheritStaleF24OverUnparsedF13() {
        let f24Card = DecodedActionCard(
            cardID: "http://googleusercontent.com/action_card_content/f24",
            title: "关联文件夹",
            body: "old f24",
            allowLabel: "允许",
            denyLabel: "跳过",
            targetPath: "/tmp/old",
            source: .actionCardF24
        )
        let f24Row = CachedDecodedRow(
            chatUUID: "c_f24_f13",
            pk: 1,
            opt: 1,
            messageIndex: 1,
            byteSize: 20,
            hasTaskArtifacts: false,
            text: "",
            normalizedText: "",
            activityBlockCount: 1,
            thoughtField19Count: 1,
            thoughtField21Count: 0,
            topLevelVarints: [:],
            keyVersion: 1,
            cipherBytes: 20,
            plainBytes: 12,
            thoughtLines: [],
            completionSignal: .streaming,
            completenessLabel: "partial",
            segmentLabel: "partial",
            wasStopped: false,
            abortReasonLabel: "unspecified",
            deliveryStatusLabel: "unspecified",
            deliveryStatusCode: nil,
            hasDeliveryFailure: false,
            deliveryFailureRetryable: false,
            hasNonUserAbort: false,
            waitingForUser: false,
            hasToolConsentBlock: false,
            hasElicitationsBlock: false,
            goalStatusLabel: "blocked",
            modelName: "Neon",
            goalStatus: .blocked,
            remyTaskComplete: false,
            messageUUID: "m_f24",
            actionCards: [f24Card]
        )
        let unparsedF13Row = CachedDecodedRow(
            chatUUID: "c_f24_f13",
            pk: 2,
            opt: 2,
            messageIndex: 2,
            byteSize: 20,
            hasTaskArtifacts: false,
            text: "",
            normalizedText: "",
            activityBlockCount: 1,
            thoughtField19Count: 1,
            thoughtField21Count: 0,
            topLevelVarints: [:],
            keyVersion: 1,
            cipherBytes: 20,
            plainBytes: 12,
            thoughtLines: [],
            completionSignal: .streaming,
            completenessLabel: "partial",
            segmentLabel: "partial",
            wasStopped: false,
            abortReasonLabel: "unspecified",
            deliveryStatusLabel: "unspecified",
            deliveryStatusCode: nil,
            hasDeliveryFailure: false,
            deliveryFailureRetryable: false,
            hasNonUserAbort: false,
            waitingForUser: true,
            hasToolConsentBlock: true,
            hasElicitationsBlock: false,
            goalStatusLabel: "blocked",
            modelName: "Neon",
            goalStatus: .blocked,
            remyTaskComplete: false,
            messageUUID: "m_f13_unparsed",
            actionCards: []
        )
        let combined = DBReplySnapshotCombiner.combine([f24Row, unparsedF13Row])
        XCTAssertTrue(combined.actionCards.isEmpty)
        XCTAssertNil(combined.pendingActionCard)
        XCTAssertTrue(combined.hasToolConsentBlock)
    }

    func testCombineF13FollowedByF52DoesNotMaskElicitation() {
        let f13Row = CachedDecodedRow(
            chatUUID: "c_f13_to_f52",
            pk: 1,
            opt: 1,
            messageIndex: 1,
            byteSize: 20,
            hasTaskArtifacts: false,
            text: "",
            normalizedText: "",
            activityBlockCount: 1,
            thoughtField19Count: 1,
            thoughtField21Count: 0,
            topLevelVarints: [:],
            keyVersion: 1,
            cipherBytes: 20,
            plainBytes: 12,
            thoughtLines: [],
            completionSignal: .streaming,
            completenessLabel: "partial",
            segmentLabel: "partial",
            wasStopped: false,
            abortReasonLabel: "unspecified",
            deliveryStatusLabel: "unspecified",
            deliveryStatusCode: nil,
            hasDeliveryFailure: false,
            deliveryFailureRetryable: false,
            hasNonUserAbort: false,
            waitingForUser: true,
            hasToolConsentBlock: true,
            hasElicitationsBlock: false,
            goalStatusLabel: "blocked",
            modelName: "Neon",
            goalStatus: .blocked,
            remyTaskComplete: false,
            messageUUID: "m_f13",
            actionCards: []
        )
        let runningRow = CachedDecodedRow(
            chatUUID: "c_f13_to_f52",
            pk: 2,
            opt: 1,
            messageIndex: 2,
            byteSize: 20,
            hasTaskArtifacts: false,
            text: "Running",
            normalizedText: "Running",
            activityBlockCount: 1,
            thoughtField19Count: 0,
            thoughtField21Count: 0,
            topLevelVarints: [:],
            keyVersion: 1,
            cipherBytes: 20,
            plainBytes: 12,
            thoughtLines: [],
            completionSignal: .streaming,
            completenessLabel: "partial",
            segmentLabel: "partial",
            wasStopped: false,
            abortReasonLabel: "unspecified",
            deliveryStatusLabel: "unspecified",
            deliveryStatusCode: nil,
            hasDeliveryFailure: false,
            deliveryFailureRetryable: false,
            hasNonUserAbort: false,
            waitingForUser: false,
            hasToolConsentBlock: false,
            hasElicitationsBlock: false,
            goalStatusLabel: "running",
            modelName: "Neon",
            goalStatus: .running,
            remyTaskComplete: false,
            messageUUID: "m_run",
            actionCards: []
        )
        let f52Row = CachedDecodedRow(
            chatUUID: "c_f13_to_f52",
            pk: 3,
            opt: 1,
            messageIndex: 3,
            byteSize: 20,
            hasTaskArtifacts: false,
            text: "",
            normalizedText: "",
            activityBlockCount: 1,
            thoughtField19Count: 1,
            thoughtField21Count: 0,
            topLevelVarints: [:],
            keyVersion: 1,
            cipherBytes: 20,
            plainBytes: 12,
            thoughtLines: [],
            completionSignal: .streaming,
            completenessLabel: "partial",
            segmentLabel: "partial",
            wasStopped: false,
            abortReasonLabel: "unspecified",
            deliveryStatusLabel: "unspecified",
            deliveryStatusCode: nil,
            hasDeliveryFailure: false,
            deliveryFailureRetryable: false,
            hasNonUserAbort: false,
            waitingForUser: true,
            hasToolConsentBlock: false,
            hasElicitationsBlock: true,
            goalStatusLabel: "blocked",
            modelName: "Neon",
            goalStatus: .blocked,
            remyTaskComplete: false,
            messageUUID: "m_f52",
            actionCards: []
        )
        let combined = DBReplySnapshotCombiner.combine([f13Row, runningRow, f52Row])
        XCTAssertFalse(combined.hasToolConsentBlock)
        XCTAssertTrue(combined.hasElicitationsBlock)
        XCTAssertTrue(combined.waitingForUser)
    }

    func testTurnEngineRepeatedFinishPreservesUnresolvedConsentNotice() {
        let obs = TurnObservation(
            markdown: "",
            stopVisible: true,
            byteSize: 20,
            waitingForInput: false,
            replyFromDB: true,
            dbCompletion: .streaming,
            hasToolConsentBlock: true,
            goalStatus: .blocked
        )
        let engine = TurnEngine(dbSettle: 0, dbCompleteSettle: 0, unresolvedConsentGrace: 1.0)
        _ = engine.process(TurnEngineInput(observation: obs, obsSeq: 1, now: 1.0))
        let firstFinish = engine.finish(TurnEngineInput(observation: obs, obsSeq: 2, now: 2.5, commitFinal: true))
        XCTAssertTrue(firstFinish.canFinish)
        XCTAssertEqual(firstFinish.because, TurnEngine.unresolvedConsentBlockReason)
        XCTAssertTrue(engine.emittedAnswer.contains(TurnEngine.unresolvedConsentNotice))
        XCTAssertTrue(engine.authoritativeAnswer.contains(TurnEngine.unresolvedConsentNotice))

        let secondFinish = engine.finish(TurnEngineInput(observation: obs, obsSeq: 3, now: 3.0, commitFinal: true))
        XCTAssertEqual(secondFinish.phase, .complete)
        XCTAssertTrue(engine.emittedAnswer.contains(TurnEngine.unresolvedConsentNotice))
        XCTAssertTrue(engine.authoritativeAnswer.contains(TurnEngine.unresolvedConsentNotice))
    }

    func testToolCardMatchingPriorityCapAndToolOverride() {
        let expected = ApprovalRequest(
            kind: "tool",
            title: "Connect Git (desktop)",
            target: "Git (desktop)",
            identity: "db-action-card:f13:git_desktop",
            stableIdentity: "db-action-card:f13:git_desktop",
            allowLabel: "Continue",
            denyLabel: "Not now",
            allowButtonID: "ToolConsentActionButton_1",
            denyButtonID: "ToolConsentActionButton_0"
        )
        let buttons: [ToolCardMatching.ButtonSnapshot] = [
            .init(identifier: "ToolConsentActionButton_1", title: "Continue", description: ""),
            .init(identifier: "ToolConsentActionButton_0", title: "Not now", description: ""),
            .init(identifier: "", title: "Allow", description: ""),
            .init(identifier: "", title: "Cancel", description: ""),
        ]
        let picked = ToolCardMatching.selectBestButtons(buttons: buttons, expected: expected)
        XCTAssertEqual(picked.allowIndex, 0)
        XCTAssertEqual(picked.denyIndex, 1)

        let shortText = "Allow Gemini to use Git (desktop)?\nConnect Git (desktop)"
        XCTAssertTrue(ToolCardMatching.toolConsentCardMatches(text: shortText, expected: expected))
        let hugeText = shortText + String(repeating: " x", count: 250)
        XCTAssertFalse(ToolCardMatching.toolConsentCardMatches(text: hugeText, expected: expected))

        let resolvedUse = ToolCardMatching.resolveCardRequest(
            text: shortText,
            expected: expected,
            fallbackParse: { _ in ApprovalRequest(kind: "browser", title: "browser", target: "browser", identity: "browser") }
        )
        XCTAssertEqual(resolvedUse?.kind, "tool")
        XCTAssertEqual(resolvedUse?.identity, expected.identity)

        let resolvedAccess = ToolCardMatching.resolveCardRequest(
            text: "Allow access to Git (desktop)?",
            expected: expected,
            fallbackParse: { _ in ApprovalRequest(kind: "folder", title: "folder", target: "folders", identity: "folder:folders") }
        )
        XCTAssertEqual(resolvedAccess?.kind, "tool")
        XCTAssertEqual(resolvedAccess?.identity, expected.identity)
    }

    func testF13ActionFieldSemanticsPropagation() throws {
        let cases: [(UInt64, ToolConsentActionSemantics)] = [
            (4, .showConsentDialog),
            (8, .connectExternalApp),
            (10, .updateSettings),
        ]
        for (field, expectedSemantics) in cases {
            let tree = ChatMessageProto.encodeToolConsentBlockForTesting(
                toolName: "ext_\(field)",
                toolTitle: "Neutral Tool",
                actionsTitle: "Action",
                actionsDescription: "Proceed with neutral action?",
                buttons: [
                    (buttonType: 1, label: "OK", actionField: field),
                    (buttonType: 2, label: "Dismiss", actionField: 6),
                ]
            )
            let decoded = try ChatMessageProto.decode(
                ChatMessageProto.encodeForTesting(
                    messageUUID: "m_f13_sem_\(field)",
                    text: "",
                    chatUUID: "c_f13_sem",
                    messageTree: tree,
                    remyProcessingStates: [
                        ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .blocked),
                    ]
                )
            )
            guard let card = decoded.pendingActionCard else {
                TestLog.fail("actionField \(field) should produce pendingActionCard")
                return
            }
            XCTAssertEqual(card.allowActionField, field)
            XCTAssertEqual(card.actionSemantics, expectedSemantics)
            XCTAssertTrue(card.actionSemantics.isHostLevelConsent)

            let approval = ApprovalRequest.fromDBActionCard(card, pk: 600, toolCalls: [])
            XCTAssertEqual(approval.allowActionField, field)
            XCTAssertEqual(approval.actionSemantics, expectedSemantics)
            XCTAssertTrue(approval.isHostLevelConsent)
        }

        // f13 without allow actionField must stay in-task.
        let nilFieldTree = ChatMessageProto.encodeToolConsentBlockForTesting(
            toolName: "generic_tool",
            toolTitle: "Git Helper",
            actionsTitle: "Git Action",
            buttons: [
                (buttonType: 3, label: "Allow", actionField: nil),
                (buttonType: 2, label: "Deny", actionField: nil),
            ]
        )
        let nilFieldDecoded = try ChatMessageProto.decode(
            ChatMessageProto.encodeForTesting(
                messageUUID: "m_f13_nil",
                text: "",
                chatUUID: "c_f13_sem",
                messageTree: nilFieldTree,
                remyProcessingStates: [
                    ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .blocked),
                ]
            )
        )
        guard let nilCard = nilFieldDecoded.pendingActionCard else {
            TestLog.fail("nil actionField f13 should produce pendingActionCard")
            return
        }
        XCTAssertNil(nilCard.allowActionField)
        XCTAssertEqual(nilCard.actionSemantics, .inTaskTool)
        XCTAssertFalse(nilCard.actionSemantics.isHostLevelConsent)
        let nilApproval = ApprovalRequest.fromDBActionCard(nilCard, pk: 601, toolCalls: [])
        XCTAssertFalse(nilApproval.isHostLevelConsent)

        // f24 containing "Git" in title must stay in-task (never classified by text).
        let f24Card = DecodedActionCard(
            cardID: "http://googleusercontent.com/action_card_content/git_f24",
            title: "Connect Git repository",
            body: "Allow access to Git",
            allowLabel: "Allow",
            denyLabel: "Cancel",
            targetPath: "/tmp/git",
            source: .actionCardF24,
            allowActionField: 8
        )
        XCTAssertEqual(f24Card.actionSemantics, .inTaskTool)
        XCTAssertFalse(f24Card.actionSemantics.isHostLevelConsent)
        let f24Approval = ApprovalRequest.fromDBActionCard(f24Card, pk: 602, toolCalls: [])
        XCTAssertFalse(f24Approval.isHostLevelConsent)
    }

    func testToolCardMatchingReverseExclusionAndPriorityReorder() {
        let expected = ApprovalRequest(
            kind: "tool",
            title: "Action",
            target: "Tool",
            identity: "db-action-card:f13:tool",
            stableIdentity: "db-action-card:f13:tool",
            allowLabel: "Continue",
            denyLabel: "Not now",
            allowButtonID: "ToolConsentActionButton_1",
            denyButtonID: "ToolConsentActionButton_0",
            allowActionField: 8,
            actionSemantics: .connectExternalApp
        )

        // Swapped AXIdentifier with opposite label must be rejected (priority 0).
        let swappedAllow = ToolCardMatching.ButtonSnapshot(
            identifier: "ToolConsentActionButton_1",
            title: "Not now",
            description: ""
        )
        let swappedDeny = ToolCardMatching.ButtonSnapshot(
            identifier: "ToolConsentActionButton_0",
            title: "Continue",
            description: ""
        )
        XCTAssertEqual(ToolCardMatching.matchPriority(button: swappedAllow, allow: true, expected: expected), 0)
        XCTAssertEqual(ToolCardMatching.matchPriority(button: swappedDeny, allow: false, expected: expected), 0)

        // Priority ordering: 4 (ID + label) > 3 (label exact) > 2 (ID only) > 1 (catalog fallback).
        let p4 = ToolCardMatching.ButtonSnapshot(identifier: "ToolConsentActionButton_0", title: "Not now", description: "")
        let p3 = ToolCardMatching.ButtonSnapshot(identifier: "", title: "Not now", description: "")
        let p2 = ToolCardMatching.ButtonSnapshot(identifier: "ToolConsentActionButton_0", title: "Later", description: "")
        let p1 = ToolCardMatching.ButtonSnapshot(identifier: "", title: "Cancel", description: "")
        XCTAssertEqual(ToolCardMatching.matchPriority(button: p4, allow: false, expected: expected), 4)
        XCTAssertEqual(ToolCardMatching.matchPriority(button: p3, allow: false, expected: expected), 3)
        XCTAssertEqual(ToolCardMatching.matchPriority(button: p2, allow: false, expected: expected), 2)
        XCTAssertEqual(ToolCardMatching.matchPriority(button: p1, allow: false, expected: expected), 1)

        // Host positive words must be blocked when allow == false even if denyButtonID collides.
        for label in ["Connect", "Turn on", "开启", "关联", "Manage access", "管理访问权限", "Open Settings", "打开设置"] {
            let colliding = ToolCardMatching.ButtonSnapshot(
                identifier: "ToolConsentActionButton_0",
                title: label,
                description: ""
            )
            XCTAssertEqual(
                ToolCardMatching.matchPriority(button: colliding, allow: false, expected: expected),
                0,
                "deny matching must reject host positive button \(label)"
            )
        }
    }

    func testUnexpectedDialogDefensiveCancelSelection() {
        // Forbidden positive labels must never be chosen as cancel.
        let positiveOnly: [ToolCardMatching.ButtonSnapshot] = [
            .init(identifier: "", title: "Connect", description: ""),
            .init(identifier: "", title: "关联", description: ""),
            .init(identifier: "", title: "连接", description: ""),
            .init(identifier: "", title: "Turn on", description: ""),
            .init(identifier: "", title: "开启", description: ""),
            .init(identifier: "", title: "Enable", description: ""),
            .init(identifier: "", title: "启用", description: ""),
            .init(identifier: "", title: "Open Settings", description: ""),
            .init(identifier: "", title: "打开设置", description: ""),
            .init(identifier: "", title: "Manage access", description: ""),
            .init(identifier: "", title: "管理访问权限", description: ""),
            .init(identifier: "", title: "Allow", description: ""),
            .init(identifier: "", title: "Continue", description: ""),
            .init(identifier: "", title: "OK", description: ""),
            .init(identifier: "", title: "Confirm", description: ""),
        ]
        XCTAssertNil(ToolCardMatching.selectUnexpectedDialogCancelButton(buttons: positiveOnly))

        // Positional ID `action-button-2` must NOT outrank explicit Cancel or match non-cancel buttons.
        let positionalWithCancel: [ToolCardMatching.ButtonSnapshot] = [
            .init(identifier: "action-button-2", title: "Open Settings", description: ""),
            .init(identifier: "action-button-3", title: "Cancel", description: ""),
        ]
        let pickedExplicitCancel = ToolCardMatching.selectUnexpectedDialogCancelButton(buttons: positionalWithCancel)
        XCTAssertEqual(pickedExplicitCancel?.index, 1)
        XCTAssertEqual(pickedExplicitCancel?.viaIdentifier, false)

        let positionalOnly: [ToolCardMatching.ButtonSnapshot] = [
            .init(identifier: "action-button-1", title: "Connect", description: ""),
            .init(identifier: "action-button-2", title: "Dismiss", description: ""),
        ]
        XCTAssertNil(ToolCardMatching.selectUnexpectedDialogCancelButton(buttons: positionalOnly))

        // Stable semantic cancel AXIdentifier beats label fallback.
        let idAndLabel: [ToolCardMatching.ButtonSnapshot] = [
            .init(identifier: "", title: "Cancel", description: ""),
            .init(identifier: "tab_stop_cancel", title: "Dismiss", description: ""),
        ]
        let pickedID = ToolCardMatching.selectUnexpectedDialogCancelButton(buttons: idAndLabel)
        XCTAssertEqual(pickedID?.index, 1)
        XCTAssertEqual(pickedID?.viaIdentifier, true)

        // Conservative exact Chinese label fallback works when no stable ID exists.
        let zhFallback: [ToolCardMatching.ButtonSnapshot] = [
            .init(identifier: "", title: "关联", description: ""),
            .init(identifier: "", title: "取消", description: ""),
        ]
        let pickedZh = ToolCardMatching.selectUnexpectedDialogCancelButton(buttons: zhFallback)
        XCTAssertEqual(pickedZh?.index, 1)
        XCTAssertEqual(pickedZh?.viaIdentifier, false)

        // Ambiguous tie at top priority returns nil (never guess).
        let tied: [ToolCardMatching.ButtonSnapshot] = [
            .init(identifier: "", title: "Cancel", description: ""),
            .init(identifier: "", title: "取消", description: ""),
        ]
        XCTAssertNil(ToolCardMatching.selectUnexpectedDialogCancelButton(buttons: tied))
    }

    func testForbiddenHostPositiveButtonCompoundLabelsAndNegatives() {
        for positive in [
            "Connect Git",
            "Turn on access",
            "Open Settings",
            "Open System Settings",
            "Manage access",
            "Allow, once",
            "开启 Git",
            "关联 Git",
            "连接仓库",
            "打开系统设置",
            "打开设置",
            "管理访问权限",
            "了解详情",
            "了解更多",
        ] {
            XCTAssertTrue(
                GeminiUICatalog.isForbiddenHostPositiveButton(title: positive, description: ""),
                "expected forbidden host positive label: \(positive)"
            )
        }
        for negative in [
            "Don't allow",
            "Don’t allow",
            "Not now",
            "Cancel",
            "Decline",
            "Deny",
            "Skip",
            "不允许",
            "取消关联",
            "以后再说",
            "暂不开启",
            "拒绝",
            "取消",
            "跳过",
        ] {
            XCTAssertFalse(
                GeminiUICatalog.isForbiddenHostPositiveButton(title: negative, description: ""),
                "expected rejection label not to be misclassified as positive: \(negative)"
            )
        }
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
            hasElicitationsBlock: decoded.hasElicitationsBlock,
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

    func testButtonSnapshotChildTextFallbackAndReverseExclusion() {
        let expected = ApprovalRequest(
            kind: "tool",
            title: "Connect Git",
            target: "Git",
            identity: "db-action-card:f13:child_text",
            stableIdentity: "db-action-card:f13:child_text",
            allowLabel: "Continue",
            denyLabel: "Not now",
            allowButtonID: "ToolConsentActionButton_1",
            denyButtonID: "ToolConsentActionButton_0",
            allowActionField: 8,
            actionSemantics: .connectExternalApp
        )
        // Before child AXStaticText fallback: empty title/description/help -> ID-only matchPrio == 2.
        let emptyDeny = ToolCardMatching.ButtonSnapshot(
            identifier: "ToolConsentActionButton_0",
            title: "",
            description: "",
            help: ""
        )
        XCTAssertFalse(emptyDeny.hasVisibleText)
        XCTAssertEqual(ToolCardMatching.matchPriority(button: emptyDeny, allow: false, expected: expected), 2)

        // After child AXStaticText fallback with exact label -> upgraded to matchPrio == 4.
        let hydratedDeny = ToolCardMatching.applyChildTextFallback(to: emptyDeny, childTexts: ["", "Not now"])
        XCTAssertTrue(hydratedDeny.hasVisibleText)
        XCTAssertEqual(hydratedDeny.title, "Not now")
        XCTAssertEqual(ToolCardMatching.matchPriority(button: hydratedDeny, allow: false, expected: expected), 4)

        // Reverse mutual exclusion restored when child AXStaticText reveals a forbidden positive label.
        let misleadingDeny = ToolCardMatching.applyChildTextFallback(to: emptyDeny, childTexts: ["Continue"])
        XCTAssertEqual(ToolCardMatching.matchPriority(button: misleadingDeny, allow: false, expected: expected), 0)

        // Empty/whitespace-only child texts leave hasVisibleText == false.
        let stillEmpty = ToolCardMatching.applyChildTextFallback(to: emptyDeny, childTexts: ["   ", "\n"])
        XCTAssertFalse(stillEmpty.hasVisibleText)
        XCTAssertEqual(ToolCardMatching.matchPriority(button: stillEmpty, allow: false, expected: expected), 2)

        // AXHelp-only button still counts as missing title/description so child AXStaticText fallback runs.
        let helpOnly = ToolCardMatching.ButtonSnapshot(
            identifier: "ToolConsentActionButton_0",
            title: "",
            description: "",
            help: "Tooltip"
        )
        XCTAssertFalse(helpOnly.hasTitleOrDescription)
        XCTAssertTrue(helpOnly.hasVisibleText)

        // Post-click card classification helper checks (button-label exact match, no body substring false positive).
        XCTAssertEqual(ToolCardMatching.classifyPostClickCardState(hasCard: false, denyEnabled: nil, buttonLabels: []), .gone)
        XCTAssertEqual(ToolCardMatching.classifyPostClickCardState(hasCard: true, denyEnabled: false, buttonLabels: ["Connect Git"]), .declined)
        XCTAssertEqual(ToolCardMatching.classifyPostClickCardState(hasCard: true, denyEnabled: true, buttonLabels: ["Declined"]), .declined)
        XCTAssertEqual(ToolCardMatching.classifyPostClickCardState(hasCard: true, denyEnabled: true, buttonLabels: ["\u{2068}已拒绝\u{2069}"]), .declined)
        XCTAssertEqual(ToolCardMatching.classifyPostClickCardState(hasCard: true, denyEnabled: true, buttonLabels: ["Request declined by policy"]), .present)
        XCTAssertEqual(ToolCardMatching.classifyPostClickCardState(hasCard: true, denyEnabled: true, buttonLabels: ["Continue"]), .present)
    }

    func testResidualPostClickDeclinedCardClassification() {
        let expected = ApprovalRequest(
            kind: "tool",
            title: "Connect Git",
            target: "Git",
            identity: "db-action-card:f13:residual",
            stableIdentity: "db-action-card:f13:residual",
            allowLabel: "Continue",
            denyLabel: "Not now",
            allowButtonID: "ToolConsentActionButton_1",
            denyButtonID: "ToolConsentActionButton_0",
            allowActionField: 8,
            actionSemantics: .connectExternalApp
        )

        // Post-click residual: exact "Declined"/"已拒绝" (after shortcut/bidi stripping) -> declined.
        XCTAssertEqual(
            ToolCardMatching.residualPostClickCardState(buttonLabels: ["Declined"], buttonEnabledStates: [true]),
            .declined
        )
        XCTAssertEqual(
            ToolCardMatching.residualPostClickCardState(buttonLabels: ["\u{2068}已拒绝\u{2069}"], buttonEnabledStates: [true]),
            .declined
        )
        XCTAssertEqual(
            ToolCardMatching.residualPostClickCardState(buttonLabels: ["Declined esc"], buttonEnabledStates: [true]),
            .declined
        )
        XCTAssertEqual(
            ToolCardMatching.residualPostClickCardState(buttonLabels: ["已拒绝 ⎋"], buttonEnabledStates: [true]),
            .declined
        )
        // Post-click residual: lone disabled button -> declined regardless of label.
        XCTAssertEqual(
            ToolCardMatching.residualPostClickCardState(buttonLabels: ["Not now"], buttonEnabledStates: [false]),
            .declined
        )
        // Body-text substrings never match; enabled non-declined buttons are not residual declines.
        XCTAssertNil(
            ToolCardMatching.residualPostClickCardState(
                buttonLabels: ["Request declined by policy"],
                buttonEnabledStates: [true]
            )
        )
        XCTAssertNil(
            ToolCardMatching.residualPostClickCardState(buttonLabels: ["Continue"], buttonEnabledStates: [true])
        )
        XCTAssertNil(ToolCardMatching.residualPostClickCardState(buttonLabels: [], buttonEnabledStates: []))

        // Pre-click gating is unchanged: a lone "Declined" button without AXIdentifier is neither
        // a deny match nor part of a clickable card.
        let declinedButton = ToolCardMatching.ButtonSnapshot(
            identifier: "",
            title: "Declined",
            description: "",
            help: ""
        )
        XCTAssertEqual(ToolCardMatching.matchPriority(button: declinedButton, allow: false, expected: expected), 0)
        XCTAssertEqual(ToolCardMatching.matchPriority(button: declinedButton, allow: true, expected: expected), 0)
        let matched = ToolCardMatching.selectBestButtons(buttons: [declinedButton], expected: expected)
        XCTAssertNil(matched.allowIndex)
        XCTAssertNil(matched.denyIndex)
    }
}

private final class P04NoopPermissionDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.01
    func health() -> EnvironmentReport { EnvironmentReport() }
    func currentModelName() -> String? { nil }
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        existingChatUUID.isEmpty ? "c" : existingChatUUID
    }
    func observation(chatUUID: String) -> TurnObservation {
        TurnObservation(markdown: "", stopVisible: false, byteSize: 0)
    }
    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
        .success
    }
    func stopConversation(chatUUID: String) -> Bool { true }
}

private final class P04CapturingPermissionTransport: AcpTransport {
    var outputClosed: Bool { false }
  var lastPermissionParams: [String: Any]?
  func readMessage() -> [String: Any]? { nil }
  func deliverIfResponse(_ message: [String: Any]) -> Bool { false }
  @discardableResult func respond(id: Any, result: Any) -> FrameWriteResult { .complete }
  @discardableResult func respondError(id: Any, code: Int, message: String) -> FrameWriteResult { .complete }
  @discardableResult func notify(method: String, params: [String: Any]) -> FrameWriteResult { .complete }
  func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval) -> [String: Any]? {
    guard method == "session/request_permission" else { return nil }
    lastPermissionParams = params
    return ["result": ["outcome": ["outcome": "selected", "optionId": "allow-once"]]]
  }

    @discardableResult func respondError(id: Any, code: Int, message: String, data: [String: Any]?) -> FrameWriteResult { respondError(id: id, code: code, message: message) }

    func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval, control: TurnControl?, onWritten: (() -> Void)?) -> [String: Any]? { onWritten?(); return sendReverseRequest(method: method, params: params, timeout: timeout) }
}
