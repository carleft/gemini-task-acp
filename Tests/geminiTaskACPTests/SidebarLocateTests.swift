import ApplicationServices
import Foundation
import SQLite3

final class SidebarLocateTests {
    func runAll() throws {
        try testSidebarRankOrderingAndPlaceholders()
        try testSidebarRankMatchesRobinID()
        try testSidebarRankNullUpdatedAndCollisions()
        testChatInfoProtoDecodeTitle()
        testAnchorAndFullSweepSequences()
        testSearchRowIDMatching()
        try testSessionStoreTitleLookup()
        try testSessionStoreTitleDeterminism()
        try testChatExistsTreatsPlaceholderRowsAsPresent()
        testRequireVisibleRowRejectsCollapsedOrHiddenSelectedCache()
        try testSidebarBatchParityAndAliasCollisionFailClosed()
        try testResolveUniqueMatchStopsAtAmbiguousTier()
        try testLatestTurnDBMetasVerifiedFailClosedOnAmbiguousAlias()
        testSidebarActionScopeExcludesSurfaceSelector()
        testSidebarActionReadMixedDualSelectViaInjectedNodes()
        testSidebarActionReadRowProbeFailureAndTrustedEmpty()
        testSidebarActionReadUnidentifiedSelectedButtonFromRawAttributes()
        testDismissBackupFastHonoursCancelDuringContinueLookup()
    }

    func testSidebarActionScopeExcludesSurfaceSelector() {
        func selection(_ rows: [String], outlines: [String] = ["list"]) -> SidebarSelectionReadResult {
            let tree: [String: (String, [String])] = [
                "pane": ("AXGroup", ["agent", "scroll"]), "agent": ("AXButton", []),
                "scroll": ("AXScrollArea", outlines), "list": ("AXOutline", rows)
            ]
            guard let list = SidebarActionScope.outline(in: "pane", read: { tree[$0] }),
                  let children = tree[list]?.1 else { return .unreadable }
            let buttons = children.map { (identifier: $0 == "A" ? "sidebar.conversation.A" : "",
                buttonSelected: true, valueSelected: false, rowSelected: Optional(false)) }
            return SidebarSelectionActionRead.fromSnapshot(sidebarActionSnapshotFromRawAttributeReads(buttons))
        }
        XCTAssertEqual(selection(["A"]), .selected("A"))
        XCTAssertEqual(selection([]), .noneSelected)
        XCTAssertEqual(selection(["unknown"]), .unreadable)
        XCTAssertEqual(selection([], outlines: []), .unreadable)
        XCTAssertEqual(selection([], outlines: ["list", "list"]), .unreadable)
    }

    func testSidebarActionReadMixedDualSelectViaInjectedNodes() {
        let orderAB = sidebarActionSnapshotFromNodeReads([
            (identifier: "c_a", buttonSelected: true, valueSelected: false, rowSelected: false),
            (identifier: "c_b", buttonSelected: false, valueSelected: false, rowSelected: true),
        ])
        XCTAssertEqual(SidebarSelectionActionRead.fromSnapshot(orderAB), .unreadable)

        let orderBA = sidebarActionSnapshotFromNodeReads([
            (identifier: "c_b", buttonSelected: false, valueSelected: false, rowSelected: true),
            (identifier: "c_a", buttonSelected: true, valueSelected: false, rowSelected: false),
        ])
        XCTAssertEqual(SidebarSelectionActionRead.fromSnapshot(orderBA), .unreadable)

        let observationStyle = SidebarButtonSnapshot(entries: [
            (
                element: AXUIElementCreateApplication(0),
                identifier: "sidebar.conversation.c_a",
                description: "",
                isSelected: true
            ),
            (
                element: AXUIElementCreateApplication(0),
                identifier: "sidebar.conversation.c_b",
                description: "",
                isSelected: false
            ),
        ])
        XCTAssertEqual(
            SidebarSelectionActionRead.fromSnapshot(observationStyle),
            .selected("c_a"),
            "hand-built isSelected must not replace per-node merge in production scans"
        )
        XCTAssertEqual(
            SidebarSelectionActionRead.fromSnapshot(orderAB),
            .unreadable,
            "production action merge must see button+row dual select"
        )
    }

    func testSidebarActionReadUnidentifiedSelectedButtonFromRawAttributes() {
        let mixed = sidebarActionSnapshotFromRawAttributeReads([
            (identifier: "sidebar.conversation.c_a", buttonSelected: true, valueSelected: false, rowSelected: false),
            (identifier: "", buttonSelected: true, valueSelected: false, rowSelected: nil),
        ])
        XCTAssertTrue(mixed.hasIndeterminateSelection)
        XCTAssertEqual(SidebarSelectionActionRead.fromSnapshot(mixed), .unreadable)

        let loneUnidentified = sidebarActionSnapshotFromRawAttributeReads([
            (identifier: "", buttonSelected: true, valueSelected: false, rowSelected: true),
        ])
        XCTAssertTrue(loneUnidentified.hasIndeterminateSelection)
        XCTAssertEqual(SidebarSelectionActionRead.fromSnapshot(loneUnidentified), .unreadable)

        let missingRow = sidebarActionSnapshotFromRawAttributeReads([
            (identifier: "", buttonSelected: false, valueSelected: false, rowSelected: true),
        ])
        XCTAssertEqual(SidebarSelectionActionRead.fromSnapshot(missingRow), .unreadable)
        let toolbarOnly = sidebarActionSnapshotFromRawAttributeReads([
            (identifier: "toolbar.settings", buttonSelected: false, valueSelected: false, rowSelected: nil),
        ])
        XCTAssertFalse(toolbarOnly.hasIndeterminateSelection)
        XCTAssertEqual(SidebarSelectionActionRead.fromSnapshot(toolbarOnly), .noneSelected)
    }

    func testDismissBackupFastHonoursCancelDuringContinueLookup() {
        var cancelled = false
        var presses = 0
        let dismissed = LiveGeminiAXDriver.dismissBackupIfActive(
            shouldCancel: { cancelled },
            find: { cancelled = true; return 1 },
            press: { _ in presses += 1; return true }
        )
        XCTAssertFalse(dismissed)
        XCTAssertEqual(presses, 0)
    }

    func testSidebarActionReadRowProbeFailureAndTrustedEmpty() {
        let rowUnreadable = sidebarActionSnapshotFromNodeReads([
            (identifier: "c_a", buttonSelected: false, valueSelected: false, rowSelected: nil),
        ])
        XCTAssertTrue(rowUnreadable.hasIndeterminateSelection)
        XCTAssertEqual(SidebarSelectionActionRead.fromSnapshot(rowUnreadable), .unreadable)

        let trustedEmpty = sidebarActionSnapshotFromNodeReads([], scanComplete: true)
        XCTAssertEqual(SidebarSelectionActionRead.fromSnapshot(trustedEmpty), .noneSelected)

        let missingSidebar = SidebarButtonSnapshot(entries: [], scanComplete: false)
        XCTAssertEqual(SidebarSelectionActionRead.fromSnapshot(missingSidebar), .unreadable)
    }

    func testLatestTurnDBMetasVerifiedFailClosedOnAmbiguousAlias() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("latest-turn-ambiguous.store")
        try createRankStore(at: url.path, rows: [
            RankRow(pk: 10, opt: 4, updated: 1, chatUUID: "c_a", robin: "c_shared"),
            RankRow(pk: 11, opt: 5, updated: 2, chatUUID: "c_b", robin: "c_shared"),
        ])
        let reader = try ChatStoreReader(path: url.path)
        do {
            _ = try reader.latestTurnDBMetasVerified(chatUUID: "c_shared")
            XCTFail("expected ambiguous binding")
        } catch is BindingError {
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    func testResolveUniqueMatchStopsAtAmbiguousTier() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("tier-fallthrough.store")
        try createRankStore(at: url.path, rows: [
            RankRow(pk: 10, opt: 4, updated: 1, chatUUID: "c_a", robin: "c_shared"),
            RankRow(pk: 11, opt: 5, updated: 2, chatUUID: "c_b", robin: "c_shared"),
            RankRow(pk: 12, opt: 3, updated: 3, chatUUID: "c_c", robin: "shared"),
        ])
        let reader = try ChatStoreReader(path: url.path)
        XCTAssertNil(try reader.sidebarRank(matching: "c_shared"))
        let batch = try reader.sidebarChatMetas(matching: ["c_shared"])
        XCTAssertNil(batch["c_shared"])
    }

    func testSidebarBatchParityAndAliasCollisionFailClosed() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("parity.store")
        try createRankStore(at: url.path, rows: [
            RankRow(pk: 1, opt: 7, updated: 10, chatUUID: "c_collision", robin: "c_primary"),
            RankRow(pk: 2, opt: 6, updated: 20, chatUUID: "c_primary", robin: "c_robin_only"),
        ])
        let reader = try ChatStoreReader(path: url.path)
        let single = try reader.sidebarRank(matching: "c_primary")
        XCTAssertEqual(single?.chatUUID, "c_primary")
        let batch = try reader.sidebarChatMetas(matching: ["c_primary"])
        XCTAssertEqual(batch["c_primary"]?.chatUUID, "c_primary")
        let dual = try reader.sidebarChatMetas(matching: ["c_collision", "c_primary"])
        XCTAssertEqual(dual["c_primary"]?.chatUUID, "c_primary")
        XCTAssertEqual(dual["c_collision"]?.chatUUID, "c_collision")
        XCTAssertNotEqual(dual["c_collision"]?.chatUUID, dual["c_primary"]?.chatUUID)

        let ambDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: ambDir) }
        let ambURL = ambDir.appendingPathComponent("ambiguous.store")
        try createRankStore(at: ambURL.path, rows: [
            RankRow(pk: 10, opt: 4, updated: 1, chatUUID: "c_a", robin: "c_shared"),
            RankRow(pk: 11, opt: 5, updated: 2, chatUUID: "c_b", robin: "c_shared"),
        ])
        let ambReader = try ChatStoreReader(path: ambURL.path)
        XCTAssertNil(try ambReader.sidebarRank(matching: "c_shared"))
        let ambBatch = try ambReader.sidebarChatMetas(matching: ["c_shared"])
        XCTAssertNil(ambBatch["c_shared"])
    }

    func testSidebarRankOrderingAndPlaceholders() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("rank.store")
        try createRankStore(at: url.path, rows: [
            RankRow(pk: 1, opt: 1, updated: 900, chatUUID: "c_placeholder", robin: ""),
            RankRow(pk: 2, opt: 4, updated: 300, chatUUID: "c_old", robin: "c_old"),
            RankRow(pk: 3, opt: 2, updated: 500, chatUUID: "c_mid", robin: "c_mid"),
            RankRow(pk: 4, opt: 8, updated: 500, chatUUID: "c_mid_newer_pk", robin: "c_mid_newer_pk"),
            RankRow(pk: 5, opt: 3, updated: 800, chatUUID: "c_newest", robin: "c_newest"),
            RankRow(pk: 6, opt: 1, updated: 950, chatUUID: "c_hidden_titled", robin: "c_hidden_titled"),
        ])

        let reader = try ChatStoreReader(path: url.path)
        let newest = try reader.sidebarRank(matching: "c_newest")
        XCTAssertEqual(newest?.rank, 0)
        XCTAssertEqual(newest?.total, 4)
        XCTAssertEqual(newest?.zOpt, 3)

        let tieHighPK = try reader.sidebarRank(matching: "c_mid_newer_pk")
        XCTAssertEqual(tieHighPK?.rank, 1, "equal timestamps break ties with Z_PK DESC")
        let tieLowPK = try reader.sidebarRank(matching: "c_mid")
        XCTAssertEqual(tieLowPK?.rank, 2)

        let oldest = try reader.sidebarRank(matching: "c_old")
        XCTAssertEqual(oldest?.rank, 3)
        XCTAssertEqual(oldest?.total, 4)

        let placeholder = try reader.sidebarRank(matching: "c_placeholder")
        XCTAssertNil(placeholder?.rank)
        XCTAssertEqual(placeholder?.zOpt, 1)
        XCTAssertEqual(placeholder?.total, 4)

        let hidden = try reader.sidebarRank(matching: "c_hidden_titled")
        XCTAssertNil(hidden?.rank)
        XCTAssertEqual(hidden?.zOpt, 1)

        XCTAssertNil(try reader.sidebarRank(matching: "c_missing"))
        XCTAssertNil(try reader.sidebarRank(matching: "  "))
    }

    func testSidebarRankMatchesRobinID() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("robin.store")
        try createRankStore(at: url.path, rows: [
            RankRow(pk: 10, opt: 5, updated: 100, chatUUID: "c_local", robin: "c_robin_server"),
            RankRow(pk: 11, opt: 2, updated: 50, chatUUID: "c_other", robin: "c_other"),
        ])
        let reader = try ChatStoreReader(path: url.path)
        let byChat = try reader.sidebarRank(matching: "c_local")
        let byRobin = try reader.sidebarRank(matching: "c_robin_server")
        XCTAssertEqual(byChat?.rank, 0)
        XCTAssertEqual(byRobin?.rank, 0)
        XCTAssertEqual(byChat?.chatUUID, "c_local")
        XCTAssertEqual(byRobin?.robinConversationID, "c_robin_server")
        XCTAssertTrue(byChat?.candidateIDs.contains("c_local") == true)
        XCTAssertTrue(byChat?.candidateIDs.contains("c_robin_server") == true)
        XCTAssertTrue(byRobin?.candidateIDs.contains("c_local") == true)
        XCTAssertTrue(byRobin?.candidateIDs.contains("c_robin_server") == true)
        XCTAssertEqual(try reader.sidebarRank(matching: "c_other")?.rank, 1)
    }

    func testSidebarRankNullUpdatedAndCollisions() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("collision.store")
        try createRankStore(at: url.path, rows: [
            RankRow(pk: 20, opt: 6, updated: 0, chatUUID: "c_primary", robin: "c_robin_only"),
            RankRow(pk: 21, opt: 7, updated: 0, chatUUID: "c_collision", robin: "c_primary"),
        ], nullUpdatedPKs: [20, 21])
        let reader = try ChatStoreReader(path: url.path)
        let byUUID = try reader.sidebarRank(matching: "c_primary")
        XCTAssertEqual(byUUID?.chatUUID, "c_primary", "exact ZCHATUUID match must beat ZROBINCONVERSATIONID collision")
        XCTAssertEqual(byUUID?.zOpt, 6)

        let bareDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: bareDir) }
        let bareURL = bareDir.appendingPathComponent("bare.store")
        try createRankStore(at: bareURL.path, rows: [
            RankRow(pk: 30, opt: 4, updated: 50, chatUUID: "c_local", robin: ""),
        ])
        let bareReader = try ChatStoreReader(path: bareURL.path)
        XCTAssertEqual(try bareReader.sidebarRank(matching: "local")?.chatUUID, "c_local")
        XCTAssertEqual(try bareReader.sidebarRank(matching: "c_local")?.rank, 0)
    }

    func testChatInfoProtoDecodeTitle() {
        var data = Data()
        ProtobufWireWriter.appendString(1, "c_example", to: &data)
        ProtobufWireWriter.appendString(10, "  Project notes  ", to: &data)
        ProtobufWireWriter.appendVarintField(9, 1, to: &data)
        XCTAssertEqual(ChatInfoProto.decodeTitle(data), "Project notes")

        var missing = Data()
        ProtobufWireWriter.appendString(1, "c_example", to: &missing)
        XCTAssertNil(ChatInfoProto.decodeTitle(missing))

        var emptyTitle = Data()
        ProtobufWireWriter.appendString(10, "   ", to: &emptyTitle)
        XCTAssertNil(ChatInfoProto.decodeTitle(emptyTitle))

        XCTAssertNil(ChatInfoProto.decodeTitle(Data()))
        XCTAssertNil(ChatInfoProto.decodeTitle(Data([0xFF, 0x00, 0x01])))

        var wrongWire = Data()
        ProtobufWireWriter.appendVarintField(10, 12, to: &wrongWire)
        XCTAssertNil(ChatInfoProto.decodeTitle(wrongWire))

        var truncated = Data()
        ProtobufWireWriter.appendTag(fieldNumber: 10, wireType: 2, to: &truncated)
        ProtobufWireWriter.appendVarint(4, to: &truncated)
        truncated.append(contentsOf: [0x41, 0x42])
        XCTAssertNil(ChatInfoProto.decodeTitle(truncated))

        var duplicate = Data()
        ProtobufWireWriter.appendString(10, "First title", to: &duplicate)
        ProtobufWireWriter.appendString(10, "   ", to: &duplicate)
        XCTAssertNil(ChatInfoProto.decodeTitle(duplicate), "last f10 wins; trailing empty clears title")

        var validThenEmpty = Data()
        ProtobufWireWriter.appendString(10, "Kept", to: &validThenEmpty)
        ProtobufWireWriter.appendString(10, "Still kept", to: &validThenEmpty)
        XCTAssertEqual(ChatInfoProto.decodeTitle(validThenEmpty), "Still kept")

        var nonUTF8 = Data()
        ProtobufWireWriter.appendBytes(10, Data([0xFF, 0xFE, 0xFC]), to: &nonUTF8)
        XCTAssertNil(ChatInfoProto.decodeTitle(nonUTF8))

        var fixed64 = Data()
        ProtobufWireWriter.appendFixed64(10, 0x0102030405060708, to: &fixed64)
        XCTAssertNil(ChatInfoProto.decodeTitle(fixed64))

        var fixed32 = Data()
        ProtobufWireWriter.appendFixed32(10, 0xDEADBEEF, to: &fixed32)
        XCTAssertNil(ChatInfoProto.decodeTitle(fixed32))

        var overflow = Data()
        ProtobufWireWriter.appendTag(fieldNumber: 10, wireType: 0, to: &overflow)
        overflow.append(contentsOf: Array(repeating: 0x80, count: 10))
        overflow.append(0x01)
        XCTAssertNil(ChatInfoProto.decodeTitle(overflow))
    }

    func testAnchorAndFullSweepSequences() {
        XCTAssertEqual(SidebarLocate.estimatedScroll(rank: 0, total: 1), 0)
        XCTAssertEqual(SidebarLocate.estimatedScroll(rank: 0, total: 10), 0)
        XCTAssertEqual(SidebarLocate.estimatedScroll(rank: 9, total: 10), 1)
        XCTAssertEqual(SidebarLocate.estimatedScroll(rank: 5, total: 11), 0.5)

        let mid = SidebarLocate.anchorProbes(estimated: 0.5)
        XCTAssertEqual(mid.first, 0.5)
        XCTAssertTrue(mid.contains(0.53) || mid.contains(where: { abs($0 - 0.53) < 0.0001 }))
        XCTAssertTrue(mid.allSatisfy { $0 >= 0 && $0 <= 1 })
        XCTAssertEqual(Set(mid.map { String(format: "%.4f", $0) }).count, mid.count)
        assertNoSkippedGaps(mid.sorted(), maxGap: SidebarLocate.maxProbeGap)

        let start = SidebarLocate.anchorProbes(estimated: 0)
        XCTAssertEqual(start.first, 0)
        XCTAssertTrue(start.allSatisfy { $0 >= 0 && $0 <= 1 })
        XCTAssertFalse(start.contains(where: { $0 < 0 }))

        let end = SidebarLocate.anchorProbes(estimated: 1)
        XCTAssertEqual(end.first, 1)
        XCTAssertTrue(end.allSatisfy { $0 >= 0 && $0 <= 1 })

        let sweep = SidebarLocate.fullSweepTargets()
        XCTAssertEqual(sweep.first, 0)
        XCTAssertEqual(sweep.last, 1)
        XCTAssertTrue(sweep.count > 12, "full sweep must not keep the old 12-step truncation")
        XCTAssertTrue(sweep.count >= 200 / 16, "long lists still need coverage")
        assertNoSkippedGaps(sweep, maxGap: SidebarLocate.maxProbeGap)
        XCTAssertTrue(SidebarLocate.maxAdjacentGap(sweep) <= 0.08)

        let longListCoverage = SidebarLocate.fullSweepTargets(step: 0.075)
        XCTAssertTrue(longListCoverage.contains(1))
        XCTAssertGreaterThan(longListCoverage.count, 12)

        let itemCount = 250
        let deepestRank = SidebarLocate.estimatedScroll(rank: itemCount - 1, total: itemCount)
        XCTAssertTrue(
            sweep.contains(where: { abs($0 - deepestRank) <= SidebarLocate.maxProbeGap + 1e-9 }),
            "full sweep must cover a 250-item sidebar without old truncation"
        )
        XCTAssertTrue(sweep.count >= Int((1.0 / SidebarLocate.fullSweepStep).rounded(.up)) + 1)
        for index in 1..<sweep.count {
            let step = abs(sweep[index] - sweep[index - 1])
            XCTAssertTrue(step <= 0.08 + 1e-9, "consecutive probe \(index) gap \(step)")
        }
    }

    func testSearchRowIDMatching() {
        let candidates = SidebarLocate.candidateIDs(
            input: "c_robin_server",
            chatUUID: "c_local",
            robinConversationID: "c_robin_server"
        )
        XCTAssertTrue(SidebarLocate.searchRowMatches(
            identifier: "gemini_search_row_c_local",
            candidateIDs: candidates
        ))
        XCTAssertTrue(SidebarLocate.searchRowMatches(
            identifier: "gemini_search_row_c_robin_server",
            candidateIDs: candidates
        ))
        XCTAssertTrue(SidebarLocate.searchRowMatches(
            identifier: "gemini_search_row_local",
            candidateIDs: candidates
        ), "c_ prefix normalization must accept the bare token")
        XCTAssertTrue(SidebarLocate.sidebarButtonMatches(
            identifier: "sidebar.conversation.c_local",
            candidateIDs: candidates
        ))
        XCTAssertTrue(SidebarLocate.sidebarButtonMatches(
            identifier: "sidebar.conversation.c_robin_server",
            candidateIDs: candidates
        ))

        XCTAssertFalse(SidebarLocate.searchRowMatches(
            identifier: "gemini_search_row_c_other",
            candidateIDs: candidates
        ))
        XCTAssertFalse(SidebarLocate.searchRowMatches(
            identifier: "gemini_search_row_",
            candidateIDs: candidates
        ))
        XCTAssertFalse(SidebarLocate.searchRowMatches(
            identifier: "Project notes",
            candidateIDs: candidates
        ), "fuzzy titles must never match a search row")
        XCTAssertFalse(SidebarLocate.searchRowMatches(
            identifier: "gemini_search_row_Project notes",
            candidateIDs: candidates
        ))
        XCTAssertFalse(SidebarLocate.sidebarButtonMatches(
            identifier: "sidebar.conversation.c_other",
            candidateIDs: candidates
        ))
    }

    func testSessionStoreTitleLookup() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SessionStore(directory: dir)
        store.upsert(SessionRecord(
            sessionId: "sess_title",
            chatUUID: "c_local",
            cwd: "/tmp",
            mountDir: nil,
            model: "flash",
            title: "Stored title",
            createdAt: 1,
            updatedAt: 2,
            turnCount: 1
        ))
        XCTAssertEqual(store.title(matchingChatUUID: "c_local"), "Stored title")
        XCTAssertEqual(store.title(matchingChatUUID: "local"), "Stored title")
        XCTAssertNil(store.title(matchingChatUUID: "c_missing"))
    }

    func testSessionStoreTitleDeterminism() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SessionStore(directory: dir)
        store.upsert(SessionRecord(
            sessionId: "sess_old",
            chatUUID: "c_local",
            cwd: "/tmp",
            mountDir: nil,
            model: "flash",
            title: "Older title",
            createdAt: 1,
            updatedAt: 2,
            turnCount: 1
        ))
        store.upsert(SessionRecord(
            sessionId: "sess_new",
            chatUUID: "local",
            cwd: "/tmp",
            mountDir: nil,
            model: "flash",
            title: "Newest title",
            createdAt: 1,
            updatedAt: 9,
            turnCount: 1
        ))
        XCTAssertEqual(store.title(matchingChatUUID: "c_local"), "Newest title")
        XCTAssertEqual(store.title(matchingChatUUID: "local"), "Newest title")
    }

    func testChatExistsTreatsPlaceholderRowsAsPresent() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("exists.store")
        try createRankStore(at: url.path, rows: [
            RankRow(pk: 1, opt: 4, updated: 300, chatUUID: "c_live", robin: "robin_live"),
            RankRow(pk: 2, opt: 1, updated: 900, chatUUID: "c_placeholder", robin: ""),
        ])
        let reader = try ChatStoreReader(path: url.path)
        XCTAssertTrue(try reader.chatExists(matching: ["c_live"]))
        XCTAssertTrue(try reader.chatExists(matching: ["robin_live"]))
        XCTAssertTrue(try reader.chatExists(matching: ["c_placeholder"]))
        XCTAssertFalse(try reader.chatExists(matching: ["c_deleted"]))
        XCTAssertFalse(try reader.chatExists(matching: ["c_absent"]))
        XCTAssertFalse(try reader.chatExists(matching: []))
        let placeholder = try reader.sidebarRank(matching: "c_placeholder")
        XCTAssertNil(placeholder?.rank)
        XCTAssertEqual(placeholder?.zOpt, 1 as Int?)
    }

    func testRequireVisibleRowRejectsCollapsedOrHiddenSelectedCache() {
        XCTAssertFalse(SidebarLocate.shouldAcceptSelectedFastPath(hasVisibleButton: false, requireVisibleRow: true))
        XCTAssertTrue(SidebarLocate.shouldAcceptSelectedFastPath(hasVisibleButton: true, requireVisibleRow: true))
        XCTAssertTrue(SidebarLocate.shouldAcceptSelectedFastPath(hasVisibleButton: false, requireVisibleRow: false))
        XCTAssertTrue(SidebarLocate.shouldAcceptSelectedFastPath(hasVisibleButton: true, requireVisibleRow: false))
    }

    private func assertNoSkippedGaps(_ values: [Double], maxGap: Double) {
        XCTAssertFalse(values.isEmpty)
        for index in 1..<values.count {
            let gap = abs(values[index] - values[index - 1])
            XCTAssertTrue(gap <= maxGap + 1e-9, "gap \(gap) exceeds \(maxGap)")
        }
    }

    private struct RankRow {
        var pk: Int64
        var opt: Int
        var updated: Double
        var chatUUID: String
        var robin: String
    }

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gemini-task-acp-sidebar-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func createRankStore(
        at path: String,
        rows: [RankRow],
        nullUpdatedPKs: Set<Int64> = []
    ) throws {
        var db: OpaquePointer?
        let openCode = sqlite3_open(path, &db)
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
          ZLASTUPDATEDTIME TIMESTAMP,
          ZCHATUUID VARCHAR,
          ZROBINCONVERSATIONID VARCHAR,
          ZENCRYPTEDPROTOBYTES BLOB
        );
        CREATE TABLE ZCHATMESSAGESTOREDMODEL (
          Z_PK INTEGER PRIMARY KEY,
          ZCHATUUID VARCHAR
        );
        """)
        for row in rows {
            let updatedSQL = nullUpdatedPKs.contains(row.pk) ? "NULL" : "\(row.updated)"
            try exec(db, """
            INSERT INTO ZCHATINFOSTOREDMODEL
              (Z_PK, Z_ENT, Z_OPT, ZLASTUPDATEDTIME, ZCHATUUID, ZROBINCONVERSATIONID, ZENCRYPTEDPROTOBYTES)
            VALUES (\(row.pk), 1, \(row.opt), \(updatedSQL), '\(row.chatUUID)', '\(row.robin)', NULL);
            """)
        }
    }

    private func exec(_ db: OpaquePointer, _ sql: String) throws {
        let code = sqlite3_exec(db, sql, nil, nil, nil)
        guard code == SQLITE_OK else {
            throw fixtureError("sqlite3_exec failed (\(code)): \(String(cString: sqlite3_errmsg(db)))")
        }
    }

    private func fixtureError(_ message: String) -> NSError {
        NSError(domain: "SidebarLocateTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
