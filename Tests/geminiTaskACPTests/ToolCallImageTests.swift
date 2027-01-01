import AppKit
import CryptoKit
import Foundation
import SQLite3

final class ToolCallImageTests {
    func runAll() throws {
        try testF31ToolCallsStayOutOfRemyStatusLines()
        try testF31StateSignalsUnaffectedByToolSplit()
        testPresentersSuppressF31StatusAndKeepF21Thoughts()
        testNativeToolCallLifecycleAndDedup()
        try testDecodeImagesBlockSkipsIconsErrorsAndPrefersFullSize()
        try testDecodeImageGenerationBlockSkipsPendingErrorAndMalformed()
        try testImageByteCapAndMalformedTreeDoesNotBlockText()
        testImageDedupAcrossPolls()
        testPureImageTurnFinishesWithoutEmptySettled()
        try testT3AndGenericImageRenderingAndMediaPermissions()
        try testTraceAndLogRedactImagePayloads()
        testPromptCapabilitiesImageEnabled()
        testTurnEndGateMediaOutputSkipsEmptyWait()
        try testImageThenTextMarkdownSpacingPreservesAnswerExactMatch()
        try testInvalidPreferredURLFallsBackToHTTPS()
        testToolCallStableIDUpgradeAcrossPolls()
        testStreamingImageDoesNotCompleteToolsEarly()
        testPureImageTurnEmitsTurnEndedOnce()
        testT3LateThoughtAfterPureImageDropped()
        try testGeneratedImageMediaStoreRejectsSymlinkDirectory()
        testMarkdownImageEscapeAltCollapsesNewlines()
        try testTracePresenterSourceAndImageCounts()
        testFindCopyImageActionMatchesLocalizedAndMultilineNames()
        testSelectCardByDBAddressPrefersLaterTurnDespiteCollapsedFrame()
        testSelectCardByDBAddressFailsClosedWhenAXCardsLag()
        testSelectCardByDBAddressHonorsMinConversationImageIndex()
        testSelectCardByDBAddressPicksMultiImageSlotsInOneTurn()
        try testComputeImageAddressOrdersNegativeIndexAndPK()
        try testNormalizePasteboardImageConvertsAndRejects()
        try testTurnExecutorMaterializesURLOnlyImageForT3AndGeneric()
        try testTurnExecutorFallsBackToMarkdownURLWhenExportMisses()
        try testTurnExecutorPassesExcludedCardIdentifiersAcrossImages()
        testInputClipboardOwnership()
        testDisambiguateCardIdentifierKeepsStableRawIDs()
        testWithMaterializedDataPrefersExportedDimensions()
        testNormalizedFromTIFFRepresentationsFallbacks()
        try testAxExportDisabledSkipsExportWithoutMissLog()
        try testTurnExecutorSkipsImageExportWhenCancelled()
        testExportGeneratedImageHonorsShouldCancelAtEntry()
        try testStructuralSlotKeysSurviveURLRotation()
        try testOutOfOrderMultiImageCompletionKeepsItemIndex()
        try testDistinctImagesEmitWhenBytesDiffer()
        try testContentHashDedupDropsDuplicateImageContent()
        try testPossibleCopyNeverRepressesOnComplete()
        try testMidTurnAXMissFallsBackOnceAtFinish()
        try testMidTurnAXMissCancelledEmitsNoImages()
        testMergeImagesRespectsStructuralIdentity()
        try testSlotShortKeysStayUntruncatedAndPresenterEmitsImageKey()
        testUnscopedURLDoesNotSuppressVerifiedSlot()
        try testRepeatedF19TreesGetDistinctBlockOrdinals()
        try testSharedURLSlotsAndRecoveredAddress()
        try testRowCacheRefreshesIncompleteInlineImageAcrossOptUpdates()
        try testDeferredFallbackReportsAttemptOnce()
        try testTerminalFailureFlushesDeferredImageOnce()
        testT3DuplicateImageDropDoesNotMarkAnswerStarted()
        testSelectCardByDBAddressRejectsConversationIndexFallback()
        try testImageExportSourceDisablesUnverifiedClipboardCopy()
        try testImageExportSourceDropsFrameAndFuzzyGuesses()
        testSelectCardByDBAddressFailsOnConversationIndexMismatch()
        testCopyResponseLabelsRecognizeChineseAndIdentifier()
        testDisambiguateCardIdentifierAcrossRows()
        testMergeToolCallsPreservesDistinctCallIDsWithSharedExecutionID()
        testTurnEngineDistinctToolCallsWithSharedExecutionID()
        testToolCallProvisionalUpgradeThenSiblingWithSharedExecutionID()
        testTurnEngineToolCallTitleUpdatesWhenExplanationArrives()
        testTurnEngineClosedProvisionalExecDoesNotSwallowConcreteSibling()
        testIncompatibleToolCallNamesPreventProvisionalHijack()
        testMergeToolCallsConcreteThenEmptyStubMergesAndDropsAmbiguous()
        testTurnEngineConcreteThenEmptyStubMergesAndDropsAmbiguous()
        testTurnEngineSameSnapshotProvisionalUpgradeAndSibling()
        testT3ToolCallEmitsKindOtherAndPreservesInferredKindWhileGenericPreservesKind()
        testTurnEngineSamePollEmitsToolCallBeforeThoughtAndAnswer()
        testDistinctEmptyToolCallIDPreservedAlongsideTwoConcreteSharedExecOwners()
        testSharedExecFallbackIDStableAcrossExplanationAndSourceURLUpdates()
        testSharedExecFallbackUpgradesInPlaceWhenConcreteCallIDArrives()
        testSharedExecRoutingPreventsElseBranchLeakage()
        testTurnEngineLateSummaryFillInEmitsUpdateAndOmitsDuplicateRawInputSummary()
        testT3CompletedToolCallKeepsKindOtherAndMatchingID()
        testSameNameEmptyToolCallIDWithDistinctChineseExplanationPreservedWhileBareOrMatchingDropped()
    }

    func testFindCopyImageActionMatchesLocalizedAndMultilineNames() {
        let raw = "Name:Copy image\nTarget:0x0\nSelector:(null)"
        XCTAssertEqual(
            ImageExportSupport.findCopyImageAction(actionNames: ["AXPress", raw]),
            raw
        )
        XCTAssertEqual(
            ImageExportSupport.findCopyImageAction(
                actionNames: ["AXCustom"],
                descriptions: ["Copy image"]
            ),
            "AXCustom"
        )
        XCTAssertEqual(
            ImageExportSupport.findCopyImageAction(
                actionNames: ["Name:复制图片\nTarget:0x0\nSelector:(null)"]
            ),
            "Name:复制图片\nTarget:0x0\nSelector:(null)"
        )
        XCTAssertEqual(
            ImageExportSupport.findCopyImageAction(
                actionNames: ["AXCustom"],
                descriptions: ["复制图片"]
            ),
            "AXCustom"
        )
        XCTAssertNil(
            ImageExportSupport.findCopyImageAction(
                actionNames: ["Name:Download image\nTarget:0x0\nSelector:(null)", "AXPress"],
                descriptions: ["Download image", "Press"]
            )
        )
    }

    func testSelectCardByDBAddressPrefersLaterTurnDespiteCollapsedFrame() {
        let card0 = ImageExportSupport.ImageCardCandidate(
            identifier: "tab_stop_rich_image_card_0",
            description: "turn 1 offscreen",
            parentHeader: "turn1",
            frame: CGRect(x: 0, y: 1080, width: 0, height: 0),
            hasCopyImageAction: true,
            conversationIndex: 0
        )
        let card1 = ImageExportSupport.ImageCardCandidate(
            identifier: "tab_stop_rich_image_card_1",
            description: "turn 2 visible",
            parentHeader: "turn2",
            frame: CGRect(x: 1352, y: 498, width: 536, height: 340),
            hasCopyImageAction: true,
            conversationIndex: 1
        )
        let address = DBImageAddress(
            chatUUID: "c_img",
            messagePK: 20,
            messageUUID: "m20",
            messageIndex: 2,
            assistantTurnOrdinal: 1,
            totalAssistantTurnsInChat: 2,
            imageIndexInMessage: 0,
            messageImageCount: 1,
            conversationImageIndex: 1,
            totalConversationImages: 2
        )
        let picked = ImageExportSupport.selectCardByDBAddress(
            address: address,
            assistantRows: [
                ImageExportSupport.AssistantImageRow(cards: [card0]),
                ImageExportSupport.AssistantImageRow(cards: [card1]),
            ],
            allCardsInChat: [card0, card1],
            minConversationImageIndex: 0
        )
        XCTAssertEqual(picked?.card.identifier, "tab_stop_rich_image_card_1")
        XCTAssertEqual(picked?.selection, "db_row")
        XCTAssertFalse(picked?.card.identifier == "tab_stop_rich_image_card_0")
    }

    func testSelectCardByDBAddressRejectsConversationIndexFallback() {
        let card0 = ImageExportSupport.ImageCardCandidate(
            identifier: "tab_stop_rich_image_card_0",
            description: "only card",
            parentHeader: "turn1",
            frame: nil,
            hasCopyImageAction: true,
            conversationIndex: 0
        )
        let address = DBImageAddress(
            chatUUID: "c_img",
            messagePK: 20,
            messageUUID: "m20",
            messageIndex: 2,
            assistantTurnOrdinal: 1,
            totalAssistantTurnsInChat: 2,
            imageIndexInMessage: 0,
            messageImageCount: 1,
            conversationImageIndex: 0,
            totalConversationImages: 1
        )
        XCTAssertNil(
            ImageExportSupport.selectCardByDBAddress(
                address: address,
                assistantRows: [ImageExportSupport.AssistantImageRow(cards: [card0])],
                allCardsInChat: [card0],
                minConversationImageIndex: 0
            )
        )
    }

    func testSelectCardByDBAddressFailsClosedWhenAXCardsLag() {
        let card0 = ImageExportSupport.ImageCardCandidate(
            identifier: "tab_stop_rich_image_card_0",
            description: "only mounted card",
            parentHeader: "turn1",
            frame: CGRect(x: 0, y: 1080, width: 0, height: 0),
            hasCopyImageAction: true,
            conversationIndex: 0
        )
        let address = DBImageAddress(
            chatUUID: "c_img",
            messagePK: 20,
            messageUUID: "m20",
            messageIndex: 2,
            assistantTurnOrdinal: 1,
            totalAssistantTurnsInChat: 2,
            imageIndexInMessage: 0,
            messageImageCount: 1,
            conversationImageIndex: 1,
            totalConversationImages: 2
        )
        XCTAssertNil(
            ImageExportSupport.selectCardByDBAddress(
                address: address,
                assistantRows: [ImageExportSupport.AssistantImageRow(cards: [card0])],
                allCardsInChat: [card0],
                minConversationImageIndex: 0
            )
        )
    }

    func testSelectCardByDBAddressHonorsMinConversationImageIndex() {
        let card0 = ImageExportSupport.ImageCardCandidate(
            identifier: "old",
            description: "prior turn",
            parentHeader: "",
            frame: nil,
            hasCopyImageAction: true,
            conversationIndex: 0
        )
        let address = DBImageAddress(
            chatUUID: "c_img",
            messagePK: 10,
            messageUUID: "m10",
            messageIndex: 1,
            assistantTurnOrdinal: 0,
            totalAssistantTurnsInChat: 1,
            imageIndexInMessage: 0,
            messageImageCount: 1,
            conversationImageIndex: 0,
            totalConversationImages: 1
        )
        XCTAssertNil(
            ImageExportSupport.selectCardByDBAddress(
                address: address,
                assistantRows: [ImageExportSupport.AssistantImageRow(cards: [card0])],
                allCardsInChat: [card0],
                minConversationImageIndex: 1
            )
        )
    }

    func testSelectCardByDBAddressPicksMultiImageSlotsInOneTurn() {
        let card0 = ImageExportSupport.ImageCardCandidate(
            identifier: "slot0",
            description: "first",
            parentHeader: "",
            frame: nil,
            hasCopyImageAction: true,
            conversationIndex: 0
        )
        let card1 = ImageExportSupport.ImageCardCandidate(
            identifier: "slot1",
            description: "second",
            parentHeader: "",
            frame: nil,
            hasCopyImageAction: true,
            conversationIndex: 1
        )
        let rows = [ImageExportSupport.AssistantImageRow(cards: [card0, card1])]
        let first = DBImageAddress(
            chatUUID: "c_img",
            messagePK: 30,
            messageUUID: "m30",
            messageIndex: 1,
            assistantTurnOrdinal: 0,
            totalAssistantTurnsInChat: 1,
            imageIndexInMessage: 0,
            messageImageCount: 2,
            conversationImageIndex: 0,
            totalConversationImages: 2
        )
        let second = DBImageAddress(
            chatUUID: "c_img",
            messagePK: 30,
            messageUUID: "m30",
            messageIndex: 1,
            assistantTurnOrdinal: 0,
            totalAssistantTurnsInChat: 1,
            imageIndexInMessage: 1,
            messageImageCount: 2,
            conversationImageIndex: 1,
            totalConversationImages: 2
        )
        XCTAssertEqual(
            ImageExportSupport.selectCardByDBAddress(
                address: first,
                assistantRows: rows,
                allCardsInChat: [card0, card1],
                minConversationImageIndex: 0
            )?.card.identifier,
            "slot0"
        )
        XCTAssertEqual(
            ImageExportSupport.selectCardByDBAddress(
                address: second,
                assistantRows: rows,
                allCardsInChat: [card0, card1],
                minConversationImageIndex: 0
            )?.card.identifier,
            "slot1"
        )
    }

    func testComputeImageAddressOrdersNegativeIndexAndPK() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gemini-task-acp-imgaddr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("ChatInfo2.store").path
        let key = SymmetricKey(size: .bits256)
        try createImageAddressStore(at: path)
        let chatUUID = "c_addr"
        try insertImageAddressUser(path: path, pk: 10, chatUUID: chatUUID, index: -2)
        try insertImageAddressAssistant(
            path: path,
            pk: 50,
            opt: 1,
            chatUUID: chatUUID,
            index: -1,
            key: key,
            imageCount: 1
        )
        try insertImageAddressUser(path: path, pk: 11, chatUUID: chatUUID, index: 0)
        try insertImageAddressAssistant(
            path: path,
            pk: 60,
            opt: 1,
            chatUUID: chatUUID,
            index: 1,
            key: key,
            imageCount: 1
        )
        try insertImageAddressAssistant(
            path: path,
            pk: 55,
            opt: 1,
            chatUUID: chatUUID,
            index: 1,
            key: key,
            imageCount: 2
        )
        let store = PersistentChatStore(pathProvider: { path }, pathRefreshInterval: 15)
        let decryptor = ChatMessageDecryptor(
            chatStore: store,
            keystore: ImageAddressKeystore(key: key)
        )
        XCTAssertEqual(decryptor.conversationImageCount(chatUUID: chatUUID, upToInclusivePK: nil), 4)
        XCTAssertEqual(decryptor.conversationImageCount(chatUUID: chatUUID, upToInclusivePK: 50), 1)
        XCTAssertNil(decryptor.conversationImageCount(chatUUID: chatUUID, upToInclusivePK: 49))
        func address(_ slot: String, after pk: Int64, pin: TurnStoreReadPin? = nil) -> DBImageAddress? {
            decryptor.computeImageAddress(
                chatUUID: chatUUID, messagePK: 55, imageSlotKey: slot,
                expectedStorePin: pin, afterAssistantPK: pk
            )
        }
        let slot = "slot:pk55:f19.f21:0:1"
        XCTAssertEqual(address(slot, after: 50)?.conversationImageIndex, 2)
        XCTAssertNil(address(slot, after: 49))
        XCTAssertNil(address(slot, after: 55))
        XCTAssertNil(address("f19.f21:0:1", after: 50))
        XCTAssertNil(address("slot:pk60:f19.f21:0:1", after: 50))
        XCTAssertNil(address(slot, after: 50, pin: TurnStoreReadPin(generation: .max, device: 1, inode: 1)))

        guard let first = decryptor.computeImageAddress(
            chatUUID: chatUUID,
            messagePK: 50,
            imageSlotKey: "slot:pk50:f19.f21:0:0"
        ) else {
            TestLog.fail("expected address for pk=50")
            return
        }
        XCTAssertEqual(first.assistantTurnOrdinal, 0)
        XCTAssertEqual(first.totalAssistantTurnsInChat, 3)
        XCTAssertEqual(first.imageIndexInMessage, 0)
        XCTAssertEqual(first.messageImageCount, 1)
        XCTAssertEqual(first.conversationImageIndex, 0)
        XCTAssertEqual(first.totalConversationImages, 4)
        XCTAssertEqual(first.messageIndex, -1)

        guard let mid = decryptor.computeImageAddress(
            chatUUID: chatUUID,
            messagePK: 55,
            imageSlotKey: "slot:pk55:f19.f21:0:1"
        ) else {
            TestLog.fail("expected address for pk=55 second image")
            return
        }
        XCTAssertEqual(mid.assistantTurnOrdinal, 1)
        XCTAssertEqual(mid.imageIndexInMessage, 1)
        XCTAssertEqual(mid.messageImageCount, 2)
        XCTAssertEqual(mid.conversationImageIndex, 2)
        XCTAssertEqual(mid.totalConversationImages, 4)

        guard let last = decryptor.computeImageAddress(
            chatUUID: chatUUID,
            messagePK: 60,
            imageSlotKey: "slot:pk60:f19.f21:0:0"
        ) else {
            TestLog.fail("expected address for pk=60")
            return
        }
        XCTAssertEqual(last.assistantTurnOrdinal, 2)
        XCTAssertEqual(last.conversationImageIndex, 3)
        XCTAssertEqual(decryptor.cachedRowCount() > 0, true)
        let cachedBefore = decryptor.cachedRowCount()
        _ = decryptor.computeImageAddress(
            chatUUID: chatUUID,
            messagePK: 60,
            imageSlotKey: "slot:pk60:f19.f21:0:0"
        )
        XCTAssertEqual(decryptor.cachedRowCount(), cachedBefore)
    }

    func testNormalizePasteboardImageConvertsAndRejects() throws {
        let png = Self.tinyPNG()
        let pngOut = ImageExportSupport.normalizePasteboardImage(representations: [("public.png", png)])
        XCTAssertEqual(pngOut?.mimeType, "image/png")
        XCTAssertEqual(pngOut?.data, png)

        let jpeg = Self.tinyJPEG()
        let jpegOut = ImageExportSupport.normalizePasteboardImage(representations: [
            ("public.jpeg", jpeg),
            ("public.png", png),
        ])
        XCTAssertEqual(jpegOut?.mimeType, "image/png")
        XCTAssertEqual(jpegOut?.data, png)
        let jpegOnly = ImageExportSupport.normalizePasteboardImage(representations: [("public.jpeg", jpeg)])
        XCTAssertEqual(jpegOnly?.mimeType, "image/jpeg")
        XCTAssertEqual(jpegOnly?.data, jpeg)

        let tiff = try Self.tinyTIFF()
        let tiffOut = ImageExportSupport.normalizePasteboardImage(representations: [("public.tiff", tiff)])
        XCTAssertEqual(tiffOut?.mimeType, "image/png")
        XCTAssertEqual(DecodedMediaSupport.detectImageMagic(tiffOut?.data ?? Data()), "image/png")
        XCTAssertGreaterThan(tiffOut?.widthPx ?? 0, 0)
        XCTAssertGreaterThan(tiffOut?.heightPx ?? 0, 0)

        var huge = png
        huge.append(Data(count: DecodedMediaSupport.maxImageBytes))
        XCTAssertNil(ImageExportSupport.normalizePasteboardImage(representations: [("public.png", huge)]))
        XCTAssertNil(ImageExportSupport.normalizePasteboardImage(representations: [("public.png", Data([0x00, 0x01, 0x02, 0x03]))]))
    }

    func testTurnExecutorMaterializesURLOnlyImageForT3AndGeneric() throws {
        let png = Self.tinyPNG()
        let secretURL = "https://lh3.googleusercontent.com/gg-dl/SECRET_IMAGE_TOKEN"
        let prompt = "draw-secret-prompt-text"
        let image = DecodedGeneratedImage(
            dedupKey: "url:materialize",
            url: secretURL,
            altText: "cube",
            blockSource: "f19.f21"
        )

        let t3Root = try makeImageTurnTempDir("img-export-t3")
        defer { try? FileManager.default.removeItem(at: t3Root) }
        let mediaDir = t3Root.appendingPathComponent("media").path
        GeneratedImageMediaStore.directoryOverride = mediaDir
        defer { GeneratedImageMediaStore.directoryOverride = nil }
        let t3Driver = ImageExportTurnDriver(images: [image], export: .png(png, card: "tab_stop_rich_image_card_0"))
        let t3 = try runImageTurn(root: t3Root, prompt: prompt, driver: t3Driver, t3: true)
        XCTAssertTrue(t3.finished, t3.log)
        XCTAssertTrue(t3.emitted.contains("file://"), t3.emitted)
        XCTAssertTrue(t3.log.contains("image_export result=ok"), t3.log)
        XCTAssertTrue(t3.log.contains("renderMode=markdown_file"), t3.log)
        XCTAssertTrue(t3.log.contains("mimeType=image/png"), t3.log)
        XCTAssertTrue(t3.log.contains("byteSize=\(png.count)"), t3.log)
        XCTAssertFalse(t3.log.contains(secretURL), t3.log)
        XCTAssertFalse(t3.log.contains(prompt), t3.log)
        XCTAssertFalse(t3.log.contains(png.base64EncodedString()), t3.log)
        XCTAssertFalse(t3.emitted.contains(secretURL), t3.emitted)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: mediaDir)) ?? []
        XCTAssertFalse(files.isEmpty)

        let genericRoot = try makeImageTurnTempDir("img-export-generic")
        defer { try? FileManager.default.removeItem(at: genericRoot) }
        let genericDriver = ImageExportTurnDriver(images: [image], export: .png(png, card: "tab_stop_rich_image_card_0"))
        let generic = try runImageTurn(root: genericRoot, prompt: prompt, driver: genericDriver, t3: false)
        XCTAssertTrue(generic.finished, generic.log)
        XCTAssertTrue(generic.log.contains("renderMode=acp_image_block"), generic.log)
        XCTAssertTrue(generic.log.contains("image_export result=ok"), generic.log)
        XCTAssertTrue(generic.imageBlocks.contains { block in
            (block["type"] as? String) == "image"
                && (block["mimeType"] as? String) == "image/png"
                && ((block["data"] as? String)?.isEmpty == false)
        }, "\(generic.imageBlocks)")
        XCTAssertFalse(generic.log.contains(png.base64EncodedString()), generic.log)
        XCTAssertFalse(generic.log.contains(secretURL), generic.log)
        XCTAssertFalse(generic.log.contains(prompt), generic.log)
    }

    func testTurnExecutorFallsBackToMarkdownURLWhenExportMisses() throws {
        let secretURL = "https://lh3.googleusercontent.com/gg-dl/MISS_TOKEN"
        let image = DecodedGeneratedImage(
            dedupKey: "url:miss",
            url: secretURL,
            altText: "cube",
            blockSource: "f19.f21"
        )
        let root = try makeImageTurnTempDir("img-export-miss")
        defer { try? FileManager.default.removeItem(at: root) }
        let driver = ImageExportTurnDriver(images: [image], export: .miss)
        let result = try runImageTurn(root: root, prompt: "draw-miss", driver: driver, t3: true)
        XCTAssertTrue(result.finished, result.log)
        XCTAssertTrue(result.log.contains("image_export result=miss"), result.log)
        XCTAssertTrue(result.log.contains("renderMode=markdown_url"), result.log)
        XCTAssertTrue(result.emitted.contains("https://lh3.googleusercontent.com/gg-dl/MISS_TOKEN"), result.emitted)
        XCTAssertFalse(result.log.contains(secretURL), result.log)
    }

    func testInputClipboardOwnership() {
        typealias Snapshot = InputClipboard.Snapshot
        let original = Snapshot(items: [[.string: Data("saved".utf8)]], isComplete: true)
        let foreign = Snapshot(items: [[.png: Self.tinyPNG()]], isComplete: true)
        let empty = Snapshot(items: [], isComplete: true)
        let url = URL(fileURLWithPath: "/tmp/example.png")
        enum Change: CaseIterable { case none, unchanged, extraItem, jump, incomplete, duringRead, afterClear, failedWrite, afterWrite, beforeRestore, duringRestore }
        for change in Change.allCases {
            var current = original
            var generation = 10
            var clears = 0
            var writes = 0
            let clip = InputClipboard(.init(count: { generation }, read: {
                if change == .duringRead { generation += 1 }
                if change == .incomplete { return Snapshot(items: [], isComplete: false) }
                return current
            }, clear: {
                clears += 1
                generation += 1
                let cleared = generation
                current = empty
                if change == .afterClear || (change == .duringRestore && clears == 2) {
                    generation += 1
                    current = foreign
                }
                return cleared
            }, write: { snapshot, expected in
                XCTAssertEqual(expected, generation)
                writes += 1
                if change == .failedWrite && writes == 1 { return false }
                if change != .unchanged { generation += change == .jump ? 2 : 1 }
                current = change == .afterWrite ? foreign : snapshot
                if change == .extraItem { current.items += foreign.items }
                return true
            }))
            if change == .duringRead || change == .incomplete {
                XCTAssertNil(clip)
                XCTAssertEqual(clears, 0)
                continue
            }
            guard let clip else { XCTFail("expected valid snapshot"); continue }
            let staged = clip.stage(url)
            XCTAssertEqual(staged, [.none, .unchanged, .beforeRestore, .duringRestore].contains(change))
            if change == .beforeRestore { generation += 1; current = foreign }
            let beforeRestore = current
            let restored = clip.restore()
            if change == .none || change == .unchanged || change == .failedWrite {
                XCTAssertEqual(restored, generation)
                XCTAssertEqual(current, original)
            } else {
                XCTAssertNil(restored)
                XCTAssertEqual(current, change == .duringRestore ? foreign : beforeRestore)
                XCTAssertEqual(writes, change == .afterClear ? 0 : 1)
            }
            XCTAssertNil(clip.restore())
        }
    }

    func testDisambiguateCardIdentifierKeepsStableRawIDs() {
        var seen = Set<String>()
        XCTAssertEqual(
            ImageExportSupport.disambiguateCardIdentifier("rich_image_card_1", index: 0, seen: &seen),
            "rich_image_card_1"
        )
        XCTAssertEqual(
            ImageExportSupport.disambiguateCardIdentifier("rich_image_card_1", index: 3, seen: &seen),
            "rich_image_card_1#3"
        )
    }

    func testWithMaterializedDataPrefersExportedDimensions() {
        let base = DecodedGeneratedImage(
            dedupKey: "url:dim",
            url: "https://img.example/d.png",
            altText: "alt",
            widthPx: 10,
            heightPx: 12,
            blockSource: "f19.f21"
        )
        let enriched = base.withMaterializedData(Data([0x01, 0x02]), mimeType: "image/png", widthPx: 400, heightPx: 300)
        XCTAssertEqual(enriched.dedupKey, "url:dim")
        XCTAssertEqual(enriched.url, "https://img.example/d.png")
        XCTAssertEqual(enriched.altText, "alt")
        XCTAssertEqual(enriched.blockSource, "f19.f21")
        XCTAssertEqual(enriched.widthPx, 400)
        XCTAssertEqual(enriched.heightPx, 300)
    }

    func testNormalizedFromTIFFRepresentationsFallbacks() {
        let smallPNG = Self.tinyPNG()
        XCTAssertEqual(
            ImageExportSupport.normalizedFromTIFFRepresentations(png: smallPNG, jpeg: nil)?.mimeType,
            "image/png"
        )
        var largePNG = Self.tinyPNG()
        let paddedSize = ImageExportSupport.pngSoftLimit + 4_096
        largePNG.append(Data(count: paddedSize - largePNG.count))
        XCTAssertEqual(
            ImageExportSupport.normalizedFromTIFFRepresentations(png: largePNG, jpeg: Data([0x00]))?.mimeType,
            "image/png"
        )
        let jpeg = Self.tinyJPEG()
        XCTAssertEqual(
            ImageExportSupport.normalizedFromTIFFRepresentations(png: largePNG, jpeg: jpeg)?.mimeType,
            "image/jpeg"
        )
        var hugePNG = Self.tinyPNG()
        let overMax = DecodedMediaSupport.maxImageBytes + 4_096
        hugePNG.append(Data(count: overMax - hugePNG.count))
        XCTAssertEqual(
            ImageExportSupport.normalizedFromTIFFRepresentations(png: hugePNG, jpeg: jpeg)?.mimeType,
            "image/jpeg"
        )
    }

    func testExportGeneratedImageHonorsShouldCancelAtEntry() {
        let png = Self.tinyPNG()
        let image = DecodedGeneratedImage(dedupKey: "url:cancel-entry", url: "https://img.example/c.png", blockSource: "f19.f21")
        let driver = ImageExportTurnDriver(images: [image], export: .png(png, card: "tab_stop_rich_image_card_0"))
        XCTAssertNil(driver.exportGeneratedImage(
            chatUUID: "c",
            image: image,
            excludedCardIdentifiers: [],
            shouldCancel: { true }
        ))
    }

    func testTurnExecutorSkipsImageExportWhenCancelled() throws {
        let png = Self.tinyPNG()
        let image = DecodedGeneratedImage(
            dedupKey: "url:cancel-mid",
            url: "https://img.example/m.png",
            blockSource: "f19.f21"
        )
        let root = try makeImageTurnTempDir("img-export-cancel")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("home/scratch"),
            withIntermediateDirectories: true
        )
        let driver = SlowCancelImageExportDriver(images: [image], payload: png)
        let env = [
            "T3CODE_HOME": root.appendingPathComponent("home").path,
            "GEMINI_TASK_ACP_LOG_DIR": root.path,
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
            "GEMINI_TASK_ACP_TURN_TIMEOUT": "8",
        ]
        withEnvironment(env) {
            let transport = RecordingTransport()
            let server = AcpSessionServer(
                driver: driver,
                sessions: SessionStore(directory: root.appendingPathComponent("state"), environment: [:]),
                mock: false,
                transport: transport
            )
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1, "clientInfo": ["name": "T3 Code"]]])
            server.handle([
                "jsonrpc": "2.0", "id": 2, "method": "session/new",
                "params": ["cwd": root.appendingPathComponent("home/scratch").path, "mcpServers": []],
            ])
            let sessionId = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
            DispatchQueue.global().async {
                server.handle([
                    "jsonrpc": "2.0", "id": 3, "method": "session/prompt",
                    "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "draw-cancel"]]],
                ])
            }
            while !driver.exportStarted {
                Thread.sleep(forTimeInterval: 0.005)
            }
            server.handle(["jsonrpc": "2.0", "method": "session/cancel", "params": ["sessionId": sessionId]])
            XCTAssertTrue(transport.waitForResponse(id: 3, timeout: 8) != nil)
            let log = (try? String(contentsOfFile: root.appendingPathComponent("last-turn.log").path, encoding: .utf8)) ?? ""
            XCTAssertTrue(log.contains("image_export result=cancelled"), log)
            XCTAssertFalse(log.contains("image_export result=ok"), log)
            XCTAssertFalse(log.contains("image_export result=miss"), log)
        }
    }

    func testAxExportDisabledSkipsExportWithoutMissLog() throws {
        let secretURL = "https://lh3.googleusercontent.com/gg-dl/DISABLED"
        let image = DecodedGeneratedImage(dedupKey: "url:disabled", url: secretURL, blockSource: "f19.f21")
        let root = try makeImageTurnTempDir("img-export-disabled")
        defer { try? FileManager.default.removeItem(at: root) }
        let driver = ImageExportTurnDriver(images: [image], export: .miss)
        let result = try runImageTurn(
            root: root,
            prompt: "draw-disabled",
            driver: driver,
            t3: true,
            environmentOverrides: ["GEMINI_TASK_ACP_IMAGE_AX_EXPORT": "0"]
        )
        XCTAssertTrue(result.finished, result.log)
        XCTAssertFalse(result.log.contains("image_export"), result.log)
        XCTAssertTrue(driver.exportCalls.isEmpty)
    }

    func testTurnExecutorPassesExcludedCardIdentifiersAcrossImages() throws {
        let png = Self.tinyPNG()
        let images = [
            DecodedGeneratedImage(dedupKey: "url:one", url: "https://img.example/1.png", altText: "one", blockSource: "f19.f21"),
            DecodedGeneratedImage(dedupKey: "url:two", url: "https://img.example/2.png", altText: "two", blockSource: "f19.f21"),
        ]
        let root = try makeImageTurnTempDir("img-export-multi")
        defer { try? FileManager.default.removeItem(at: root) }
        GeneratedImageMediaStore.directoryOverride = root.appendingPathComponent("media").path
        defer { GeneratedImageMediaStore.directoryOverride = nil }
        let driver = ImageExportTurnDriver(images: images, export: .png(png, card: "tab_stop_rich_image_card_0"))
        let result = try runImageTurn(root: root, prompt: "draw-two", driver: driver, t3: true)
        XCTAssertTrue(result.finished, result.log)
        XCTAssertEqual(driver.exportCalls.count, 2)
        guard driver.exportCalls.count == 2 else { return }
        XCTAssertTrue(driver.exportCalls[0].excluded.isEmpty)
        XCTAssertEqual(driver.exportCalls[1].excluded, ["tab_stop_rich_image_card_0"])
        XCTAssertEqual(driver.exportCalls[1].cardReturned, "tab_stop_rich_image_card_1")
    }

    func testF31ToolCallsStayOutOfRemyStatusLines() throws {
        let remy = ChatMessageProto.encodeRemyProcessingStateForTesting(
            detailedToolCalls: [
                DecodedToolCall(
                    toolCallId: "call-aaa-1111111111111",
                    toolExecutionId: "exec-bbbbbbbbbbbbbbbbbbbbbbbbbbbb",
                    name: "google_search",
                    summary: "",
                    explanation: "Search the public docs",
                    action: "search",
                    toolCallType: 1,
                    sourceURLs: ["https://example.com/a"],
                    phaseId: "phase-1"
                )
            ],
            modelThoughtSummary: "Working through sources",
            summary: "Still working"
        )
        let decoded = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            remyProcessingStates: [remy]
        ))
        XCTAssertEqual(decoded.remyToolCalls.count, 1)
        XCTAssertEqual(decoded.remyToolCalls[0].toolCallId, "call-aaa-1111111111111")
        XCTAssertEqual(decoded.remyToolCalls[0].displayTitle, "Search the public docs")
        XCTAssertEqual(decoded.remyToolCalls[0].acpKind, "search")
        XCTAssertEqual(decoded.remyStatusLines, ["Working through sources", "Still working"])
        XCTAssertFalse(decoded.remyStatusLines.contains("google_search"))
        XCTAssertFalse(decoded.remyStatusLines.contains("Search the public docs"))
    }

    func testF31StateSignalsUnaffectedByToolSplit() throws {
        let running = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            completenessState: .complete,
            remyProcessingStates: [
                ChatMessageProto.encodeRemyProcessingStateForTesting(
                    detailedToolCalls: [DecodedToolCall(toolCallId: "id-1", name: "read_file")],
                    goalStatus: .running,
                    browserActuationState: 2,
                    isTaskComplete: true
                )
            ]
        ))
        XCTAssertEqual(running.latestGoalStatus, .running)
        XCTAssertTrue(running.browserWaitingForUser)
        XCTAssertTrue(running.remyTaskComplete)
        XCTAssertEqual(running.completionSignal, .streaming)
        XCTAssertEqual(running.remyToolCalls.count, 1)
    }

    func testPresentersSuppressF31StatusAndKeepF21Thoughts() {
        let t3 = T3CodeTurnPresenter(turnTag: "tool-f21")
        let generic = GenericTurnPresenter(turnTag: "tool-f21-g")
        let events: [TurnEvent] = [
            .thoughtDelta(line: "Planning the search", isAppend: false),
            .activityStatus(lines: ["Confirming identity as a Gemini model"], goalStatus: .running),
        ]
        let t3Out = t3.present(events, obsSeq: 1)
        let genericOut = generic.present(events, obsSeq: 1)
        let t3Thought = t3Out.events.compactMap { event -> String? in
            if case .thought(let text, _, _, _) = event { return text }
            return nil
        }.joined()
        XCTAssertEqual(t3Thought, "Planning the search")
        XCTAssertFalse(t3Thought.contains("Status:"))
        XCTAssertTrue(t3Out.decisions.contains { $0.reason == "suppressed_f31_status" && $0.source == .f31 })
        XCTAssertTrue(genericOut.decisions.contains { $0.reason == "suppressed_f31_status" && $0.source == .f31 })
        XCTAssertFalse(genericOut.events.contains { event in
            if case .thought(let text, _, _, _) = event { return text.contains("Status:") }
            return false
        })
    }

    func testNativeToolCallLifecycleAndDedup() {
        let engine = TurnEngine(thoughtPrefix: "thought-tools", dbSettle: 0, dbCompleteSettle: 0)
        let t3 = T3CodeTurnPresenter(turnTag: "tools")
        var first = TurnObservation(markdown: "", stopVisible: true, byteSize: 1, replyFromDB: true, dbCompletion: .streaming)
        first.remyToolCalls = [
            DecodedToolCall(toolCallId: "stable-1", name: "google_search", explanation: "Look up docs")
        ]
        let out1 = engine.process(TurnEngineInput(observation: first, obsSeq: 1, now: 1))
        let presented1 = t3.present(out1.events, obsSeq: 1)
        let calls1 = presented1.events.compactMap { event -> (String, String, Bool)? in
            if case .toolCall(let id, _, _, let status, let isUpdate, _, _, _) = event {
                return (id, status, isUpdate)
            }
            return nil
        }
        XCTAssertEqual(calls1.count, 1)
        XCTAssertEqual(calls1[0].0, "stable-1")
        XCTAssertEqual(calls1[0].1, "in_progress")
        XCTAssertFalse(calls1[0].2)

        var richer = first
        richer.remyToolCalls = [
            DecodedToolCall(
                toolCallId: "stable-1",
                name: "google_search",
                summary: "Searched docs",
                explanation: "Look up docs",
                sourceURLs: ["https://example.com"]
            )
        ]
        let out2 = engine.process(TurnEngineInput(observation: richer, obsSeq: 2, now: 2))
        let presented2 = t3.present(out2.events, obsSeq: 2)
        XCTAssertTrue(presented2.events.contains {
            if case .toolCall(let id, let title, let kind, let status, let isUpdate, let rawInput, _, _) = $0 {
                return id == "stable-1"
                    && title == "Look up docs"
                    && kind == "other"
                    && rawInput["inferredKind"] == "search"
                    && rawInput["summary"] == "Searched docs"
                    && status == "in_progress"
                    && isUpdate
            }
            return false
        })

        let dup = engine.process(TurnEngineInput(observation: richer, obsSeq: 3, now: 3))
        XCTAssertFalse(dup.events.contains { if case .toolCall = $0 { return true }; return false })

        var answered = richer
        answered.markdown = "Done."
        answered.stopVisible = false
        answered.dbCompletion = .complete
        let out4 = engine.process(TurnEngineInput(observation: answered, obsSeq: 4, now: 4))
        XCTAssertFalse(out4.events.contains {
            if case .toolCall(_, _, let status, _, _) = $0 { return status == "completed" }
            return false
        })
        let out5 = engine.finish(TurnEngineInput(observation: answered, obsSeq: 5, now: 5, commitFinal: true))
        XCTAssertTrue(out5.events.contains {
            if case .toolCall(_, _, let status, _, _) = $0 { return status == "completed" }
            return false
        })

        let stopEngine = TurnEngine(thoughtPrefix: "thought-stop-tools", dbSettle: 0, dbCompleteSettle: 0)
        _ = stopEngine.process(TurnEngineInput(observation: first, obsSeq: 1, now: 1))
        let stopped = stopEngine.markStopped(reason: "client")
        XCTAssertTrue(stopped.events.contains {
            if case .toolCall(_, _, let status, _, _) = $0 { return status == "cancelled" }
            return false
        })

        let failEngine = TurnEngine(thoughtPrefix: "thought-fail-tools", dbSettle: 0, dbCompleteSettle: 0)
        _ = failEngine.process(TurnEngineInput(observation: first, obsSeq: 1, now: 1))
        let failed = failEngine.markFailed(reason: "error")
        XCTAssertTrue(failed.events.contains {
            if case .toolCall(_, _, let status, _, _) = $0 { return status == "failed" }
            return false
        })
    }

    func testDecodeImagesBlockSkipsIconsErrorsAndPrefersFullSize() throws {
        let tree = ChatMessageProto.encodeImagesBlockForTesting(images: [
            (url: "https://cdn.example/icon.png", fullSizeURL: nil, description: "icon", imageType: 5, errorCode: 0, widthPx: 16, heightPx: 16, inlineBytes: nil),
            (url: "https://cdn.example/bad.png", fullSizeURL: nil, description: "bad", imageType: 1, errorCode: 3, widthPx: nil, heightPx: nil, inlineBytes: nil),
            (url: "https://cdn.example/small.png", fullSizeURL: "https://cdn.example/full.png", description: "A cat", imageType: 1, errorCode: 0, widthPx: 640, heightPx: 480, inlineBytes: nil),
            (url: "ftp://cdn.example/nope.png", fullSizeURL: nil, description: "nope", imageType: 1, errorCode: 0, widthPx: nil, heightPx: nil, inlineBytes: nil),
        ])
        let decoded = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "here is a picture",
            chatUUID: "c",
            messageTree: tree
        ))
        XCTAssertEqual(decoded.text, "here is a picture")
        XCTAssertEqual(decoded.generatedImages.count, 1)
        XCTAssertEqual(decoded.generatedImages[0].url, "https://cdn.example/full.png")
        XCTAssertEqual(decoded.generatedImages[0].altText, "A cat")
        XCTAssertEqual(decoded.generatedImages[0].widthPx, 640)
        XCTAssertEqual(decoded.generatedImages[0].heightPx, 480)
        XCTAssertEqual(decoded.generatedImages[0].blockSource, "f19.f2")
        XCTAssertTrue(decoded.generatedImages[0].dedupKey.hasPrefix("url:"))
        XCTAssertEqual(decoded.generatedImages[0].itemIndex, 2)
        XCTAssertEqual(decoded.generatedImages[0].localSlotKey, "f19.f2:0:2")
    }

    func testDecodeImageGenerationBlockSkipsPendingErrorAndMalformed() throws {
        let tree = ChatMessageProto.encodeImageGenerationBlockForTesting(images: [
            (imageURL: "https://img.example/pending.png", downloadURL: nil, hasError: false, isPending: true, prompt: "pending", widthPx: nil, heightPx: nil, inlineBytes: nil),
            (imageURL: "https://img.example/error.png", downloadURL: nil, hasError: true, isPending: false, prompt: "error", widthPx: nil, heightPx: nil, inlineBytes: nil),
            (imageURL: "https://img.example/preview.png", downloadURL: "https://img.example/download.png", hasError: false, isPending: false, prompt: "A red cube", widthPx: 512, heightPx: 512, inlineBytes: nil),
        ])
        let decoded = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "",
            chatUUID: "c",
            messageTree: tree
        ))
        XCTAssertEqual(decoded.generatedImages.count, 1)
        XCTAssertEqual(decoded.generatedImages[0].url, "https://img.example/download.png")
        XCTAssertEqual(decoded.generatedImages[0].altText, "A red cube")
        XCTAssertEqual(decoded.generatedImages[0].blockSource, "f19.f21")
        XCTAssertEqual(decoded.generatedImages[0].widthPx, 512)
        XCTAssertEqual(decoded.generatedImages[0].itemIndex, 2)
        XCTAssertEqual(decoded.generatedImages[0].localSlotKey, "f19.f21:0:2")

        var malformed = Data()
        ProtobufWireWriter.appendBytes(1, Data([0x0B]), to: &malformed)
        let survived = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "text survives",
            chatUUID: "c",
            messageTree: malformed
        ))
        XCTAssertEqual(survived.text, "text survives")
        XCTAssertEqual(survived.generatedImages, [])
    }

    func testImageByteCapAndMalformedTreeDoesNotBlockText() throws {
        var huge = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        huge.append(Data(count: DecodedMediaSupport.maxImageBytes))
        let tree = ChatMessageProto.encodeImageGenerationBlockForTesting(images: [
            (imageURL: nil, downloadURL: nil, hasError: false, isPending: false, prompt: "huge", widthPx: nil, heightPx: nil, inlineBytes: huge)
        ])
        let decoded = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "still here",
            chatUUID: "c",
            messageTree: tree
        ))
        XCTAssertEqual(decoded.text, "still here")
        XCTAssertEqual(decoded.generatedImages, [])
    }

    func testImageDedupAcrossPolls() {
        let engine = TurnEngine(thoughtPrefix: "thought-img", dbSettle: 0, dbCompleteSettle: 0)
        let image = DecodedGeneratedImage(
            dedupKey: "url:abcdabcdabcdabcd",
            url: "https://img.example/a.png",
            mimeType: nil,
            data: nil,
            altText: "cube",
            widthPx: nil,
            heightPx: nil,
            blockSource: "f19.f21"
        )
        var sample = TurnObservation(markdown: "", stopVisible: true, byteSize: 1, replyFromDB: true, dbCompletion: .streaming)
        sample.generatedImages = [image]
        let first = engine.process(TurnEngineInput(observation: sample, obsSeq: 1, now: 1))
        XCTAssertEqual(first.events.filter { if case .imageGenerated = $0 { return true }; return false }.count, 1)
        let second = engine.process(TurnEngineInput(observation: sample, obsSeq: 2, now: 2))
        XCTAssertEqual(second.events.filter { if case .imageGenerated = $0 { return true }; return false }.count, 0)
    }

    func testPureImageTurnFinishesWithoutEmptySettled() {
        let engine = TurnEngine(thoughtPrefix: "thought-pure", dbSettle: 0, dbCompleteSettle: 0, emptyWait: 6)
        let image = DecodedGeneratedImage(
            dedupKey: "url:purepurepurepure",
            url: "https://img.example/pure.png",
            blockSource: "f19.f21"
        )
        var streaming = TurnObservation(markdown: "", stopVisible: true, byteSize: 2, replyFromDB: true, dbCompletion: .streaming)
        streaming.generatedImages = [image]
        let mid = engine.process(TurnEngineInput(observation: streaming, obsSeq: 1, now: 1))
        XCTAssertEqual(mid.phase, .streaming)
        XCTAssertEqual(TurnTrace.observationSource(streaming), "db")

        var done = streaming
        done.stopVisible = false
        done.dbCompletion = .complete
        _ = engine.process(TurnEngineInput(observation: done, obsSeq: 2, now: 2))
        let finished = engine.finish(TurnEngineInput(observation: done, obsSeq: 3, now: 3, commitFinal: true))
        XCTAssertTrue(finished.canFinish || finished.readyToFinish)
        XCTAssertEqual(finished.because, "db-complete")
        XCTAssertFalse(finished.because == "empty-settled")
        XCTAssertFalse(finished.because == "db-stopped-empty")
    }

    func testT3AndGenericImageRenderingAndMediaPermissions() throws {
        let mediaDir = FileManager.default.temporaryDirectory.appendingPathComponent("gta-media-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: mediaDir) }
        let png = Self.tinyPNG()
        let binary = DecodedGeneratedImage(
            dedupKey: DecodedMediaSupport.binDedupKey(png),
            url: nil,
            mimeType: "image/png",
            data: png,
            altText: "dot [x]",
            blockSource: "inline"
        )
        let remote = DecodedGeneratedImage(
            dedupKey: "url:remote",
            url: "https://img.example/a (1).png",
            altText: "cube",
            blockSource: "f19.f21"
        )

        let t3 = T3CodeTurnPresenter(turnTag: "img-t3", mediaDirectory: mediaDir)
        let t3Binary = t3.present([.imageGenerated(image: binary, obsSeq: 1)], obsSeq: 1)
        let t3Markdown = t3Binary.events.compactMap { event -> String? in
            if case .image(let markdown, _, _, let mode, _, _, _, _) = event, mode == "markdown_file" {
                return markdown
            }
            return nil
        }.first ?? ""
        XCTAssertTrue(t3Markdown.contains("file://"), t3Markdown)
        XCTAssertTrue(t3Markdown.contains("\\["), t3Markdown)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: mediaDir)) ?? []
        XCTAssertFalse(files.isEmpty)
        if let name = files.first {
            let path = (mediaDir as NSString).appendingPathComponent(name)
            let attrs = try FileManager.default.attributesOfItem(atPath: path)
            let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
            XCTAssertEqual(perms & 0o777, 0o600)
        }
        let t3URL = t3.present([.imageGenerated(image: remote, obsSeq: 2)], obsSeq: 2)
        let t3URLText = t3URL.events.compactMap { event -> String? in
            if case .image(let markdown, _, _, let mode, _, _, _, _) = event, mode == "markdown_url" {
                return markdown
            }
            return nil
        }.first ?? ""
        XCTAssertTrue(t3URLText.contains("https://img.example/a%20%281%29.png") || t3URLText.contains("%28"), t3URLText)

        let generic = GenericTurnPresenter(turnTag: "img-g")
        let genericBinary = generic.present([.imageGenerated(image: binary, obsSeq: 1)], obsSeq: 1)
        XCTAssertTrue(genericBinary.events.contains {
            if case .image(_, let data, let mime, let mode, _, _, _, _) = $0 {
                return mode == "acp_image_block" && mime == "image/png" && !(data ?? "").isEmpty
            }
            return false
        })
        let genericURL = generic.present([.imageGenerated(image: remote, obsSeq: 2)], obsSeq: 2)
        XCTAssertTrue(genericURL.events.contains {
            if case .image(let markdown, _, _, let mode, _, _, _, _) = $0 {
                return mode == "markdown_url" && (markdown ?? "").contains("https://img.example/")
            }
            return false
        })
    }

    func testTraceAndLogRedactImagePayloads() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("trace-image-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let tracer = TurnTrace(logDir: root.path, env: ["GEMINI_TASK_ACP_TRACE_CONTENT": "1"])
        tracer.begin(sessionId: "sess-img", chatUUID: "c_img", prompt: "draw", turnId: "imgturn1", clientAdapter: "generic")
        let secretURL = "https://img.example/signed?token=SUPER_SECRET_QUERY"
        let png = Self.tinyPNG()
        let base64 = png.base64EncodedString()
        var sample = TurnObservation(markdown: "", stopVisible: false, byteSize: 3, replyFromDB: true, dbCompletion: .complete)
        sample.generatedImages = [
            DecodedGeneratedImage(dedupKey: "url:secret", url: secretURL, blockSource: "f19.f21")
        ]
        tracer.recordObservation(sample, obsSeq: 1)
        tracer.recordImageSend(
            renderMode: "acp_image_block",
            mimeType: "image/png",
            byteSize: png.count,
            imageKey: "bin:abcd",
            obsSeq: 1,
            markdownLen: 0
        )
        tracer.recordTurnEnd(stopReason: "end_turn", because: "db-complete", sample: sample)
        let trace = (try? String(contentsOf: root.appendingPathComponent("last-trace.jsonl"), encoding: .utf8)) ?? ""
        XCTAssertFalse(trace.contains(base64), trace)
        XCTAssertFalse(trace.contains("SUPER_SECRET_QUERY"), trace)
        XCTAssertFalse(trace.contains(secretURL), trace)
        XCTAssertTrue(trace.contains("\"source\":\"image\"") || trace.contains("\"source\": \"image\""), trace)
        XCTAssertTrue(trace.contains("\"answerExactMatch\":true") || trace.contains("\"answerExactMatch\": true"), trace)

        let log = TurnLog(environment: [:], directory: root.path)
        log.begin(sessionId: "sess-img", chatUUID: "c_img", prompt: "draw")
        log.layer("acp", obsSeq: 1, event: "acp_send", fields: "kind=agent_message_chunk mimeType=image/png byteSize=\(png.count) imageKey=bin:abcd renderMode=acp_image_block source=image")
        let logText = (try? String(contentsOfFile: log.path, encoding: .utf8)) ?? ""
        XCTAssertFalse(logText.contains(base64), logText)
        XCTAssertFalse(logText.contains("SUPER_SECRET_QUERY"), logText)
        XCTAssertFalse(logText.contains(secretURL), logText)
    }

    func testPromptCapabilitiesImageEnabled() {
        let result = AcpCodec.initializeResult(requestedVersion: 1)
        let capabilities = result["agentCapabilities"] as? [String: Any]
        let prompt = capabilities?["promptCapabilities"] as? [String: Any]
        XCTAssertEqual(prompt?["image"] as? Bool, true)
    }

    func testTurnEndGateMediaOutputSkipsEmptyWait() {
        var gate = TurnEndGate(emptyWait: 6)
        XCTAssertTrue(gate.holdingForAnswer(stopVisible: false, answerEmpty: true, now: 1))
        XCTAssertFalse(gate.holdingForAnswer(stopVisible: false, answerEmpty: true, now: 1, hasMediaOutput: true))
        XCTAssertFalse(gate.ready(
            stopVisible: false,
            answerEmpty: true,
            waiting: false,
            approving: false,
            updateFinished: true,
            now: 1,
            hasMediaOutput: true
        ))
    }

    func testImageThenTextMarkdownSpacingPreservesAnswerExactMatch() throws {
        let remote = DecodedGeneratedImage(
            dedupKey: "url:spacing",
            url: "https://img.example/spacing.png",
            altText: "pic",
            blockSource: "f19.f21"
        )
        let t3 = T3CodeTurnPresenter(turnTag: "img-space")
        let img = t3.present([.imageGenerated(image: remote, obsSeq: 1)], obsSeq: 1)
        let ans = t3.present([.answerDelta(text: "Caption", reflowed: false, update: StreamUpdate(
            delta: "Caption", emitted: "Caption", authoritative: "Caption", finished: true, ignoredGlitch: false
        ))], obsSeq: 2)
        let wire = (img.events + ans.events).compactMap { event -> String? in
            switch event {
            case .image(let markdown, _, _, _, _, _, _, _):
                return markdown
            case .answer(let text, _, _, _):
                return text
            default:
                return nil
            }
        }.joined()
        XCTAssertTrue(wire.contains(")\n\nCaption"), wire)
        XCTAssertFalse(wire.contains(")Caption"), wire)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("trace-space-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let tracer = TurnTrace(logDir: root.path, env: ["GEMINI_TASK_ACP_TRACE_CONTENT": "1"])
        tracer.begin(sessionId: "s", chatUUID: "c", prompt: "p", turnId: "imgspace1", clientAdapter: "t3")
        let sample = TurnObservation(markdown: "Caption", stopVisible: false, byteSize: 7, replyFromDB: true, dbCompletion: .complete)
        tracer.recordObservation(sample, obsSeq: 1)
        tracer.recordAcpSend(kind: "agent_message_chunk", text: "Caption", messageId: "msg-img-space", obsSeq: 2)
        tracer.recordTurnEnd(stopReason: "end_turn", because: "db-complete", sample: sample)
        let trace = try String(contentsOf: root.appendingPathComponent("last-trace.jsonl"), encoding: .utf8)
        XCTAssertTrue(trace.contains("\"answerExactMatch\":true") || trace.contains("\"answerExactMatch\": true"), trace)
    }

    func testInvalidPreferredURLFallsBackToHTTPS() throws {
        let tree = ChatMessageProto.encodeImagesBlockForTesting(images: [
            (url: "ftp://cdn.example/nope.png", fullSizeURL: "https://cdn.example/full.png", description: "fallback", imageType: 1, errorCode: 0, widthPx: nil, heightPx: nil, inlineBytes: nil),
        ])
        let decoded = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "",
            chatUUID: "c",
            messageTree: tree
        ))
        XCTAssertEqual(decoded.generatedImages.count, 1)
        XCTAssertEqual(decoded.generatedImages[0].url, "https://cdn.example/full.png")
    }

    func testToolCallStableIDUpgradeAcrossPolls() {
        let engine = TurnEngine(thoughtPrefix: "thought-upgrade", dbSettle: 0, dbCompleteSettle: 0)
        let t3 = T3CodeTurnPresenter(turnTag: "upgrade")
        var first = TurnObservation(markdown: "", stopVisible: true, byteSize: 1, replyFromDB: true, dbCompletion: .streaming)
        first.remyToolCalls = [
            DecodedToolCall(toolExecutionId: "exec-stable-upgrade", name: "read_file", explanation: "Read")
        ]
        let out1 = engine.process(TurnEngineInput(observation: first, obsSeq: 1, now: 1))
        let presented1 = t3.present(out1.events, obsSeq: 1)
        let ids1 = presented1.events.compactMap { event -> String? in
            if case .toolCall(let id, _, _, _, let isUpdate, _, _, _) = event, !isUpdate { return id }
            return nil
        }
        XCTAssertEqual(ids1, ["exec-stable-upgrade"])

        var second = first
        second.remyToolCalls = [
            DecodedToolCall(
                toolCallId: "call-new-id-123456789",
                toolExecutionId: "exec-stable-upgrade",
                name: "read_file",
                explanation: "Read"
            )
        ]
        let out2 = engine.process(TurnEngineInput(observation: second, obsSeq: 2, now: 2))
        let presented2 = t3.present(out2.events, obsSeq: 2)
        XCTAssertFalse(presented2.events.contains { event in
            if case .toolCall(_, _, _, _, let isUpdate, _, _, _) = event { return !isUpdate }
            return false
        })
        let openCards = (presented1.events + presented2.events).filter { event in
            if case .toolCall(_, _, _, _, let isUpdate, _, _, _) = event { return !isUpdate }
            return false
        }
        XCTAssertEqual(openCards.count, 1)
    }

    func testMergeToolCallsPreservesDistinctCallIDsWithSharedExecutionID() {
        let sharedExec = "exec-shared-batch-eeeeeeeeeeee"
        let calls = [
            DecodedToolCall(
                toolCallId: "call-alpha-11111111111",
                toolExecutionId: sharedExec,
                name: "Viewing file",
                explanation: "查看 magpie 目录下的文件和子目录"
            ),
            DecodedToolCall(
                toolCallId: "call-beta-222222222222",
                toolExecutionId: sharedExec,
                name: "Google Search",
                explanation: ""
            ),
            DecodedToolCall(
                toolCallId: "call-gamma-333333333333",
                toolExecutionId: sharedExec,
                name: "Connecting folders",
                explanation: "解析 magpie 配置文件中的运营商列表（脱敏）"
            ),
        ]
        let merged = DecodedMediaSupport.mergeToolCalls([], calls, cap: 128)
        XCTAssertEqual(merged.map(\.toolCallId), [
            "call-alpha-11111111111",
            "call-beta-222222222222",
            "call-gamma-333333333333",
        ])
        XCTAssertEqual(merged.map(\.displayTitle), [
            "查看 magpie 目录下的文件和子目录",
            "Google Search",
            "解析 magpie 配置文件中的运营商列表（脱敏）",
        ])

        var updated = merged
        updated[1] = DecodedToolCall(
            toolCallId: "call-beta-222222222222",
            toolExecutionId: sharedExec,
            name: "Google Search",
            summary: "Found docs",
            explanation: ""
        )
        let afterUpdate = DecodedMediaSupport.mergeToolCalls(merged, [updated[1]], cap: 128)
        XCTAssertEqual(afterUpdate.count, 3)
        XCTAssertEqual(afterUpdate[1].displayTitle, "Found docs")
        XCTAssertEqual(afterUpdate[0].displayTitle, "查看 magpie 目录下的文件和子目录")
        XCTAssertEqual(afterUpdate[2].displayTitle, "解析 magpie 配置文件中的运营商列表（脱敏）")
    }

    func testTurnEngineDistinctToolCallsWithSharedExecutionID() {
        let sharedExec = "exec-row-scope-ffffffffffffffff"
        let engine = TurnEngine(thoughtPrefix: "thought-shared-exec", dbSettle: 0, dbCompleteSettle: 0)
        let t3 = T3CodeTurnPresenter(turnTag: "shared-exec")
        var sample = TurnObservation(markdown: "", stopVisible: true, byteSize: 1, replyFromDB: true, dbCompletion: .streaming)
        sample.remyToolCalls = [
            DecodedToolCall(
                toolCallId: "call-view-aaaaaaaaaaaaa",
                toolExecutionId: sharedExec,
                name: "Viewing file",
                explanation: "检查 config.json 结构和各运营商密钥数量"
            ),
            DecodedToolCall(
                toolCallId: "call-search-bbbbbbbbbbbbb",
                toolExecutionId: sharedExec,
                name: "Google Search",
                explanation: ""
            ),
            DecodedToolCall(
                toolCallId: "call-connect-ccccccccccccc",
                toolExecutionId: sharedExec,
                name: "Connecting folders",
                explanation: "连接工作区文件夹"
            ),
        ]
        let out = engine.process(TurnEngineInput(observation: sample, obsSeq: 1, now: 1))
        let presented = t3.present(out.events, obsSeq: 1)
        let opens = presented.events.compactMap { event -> (String, String, String)? in
            if case .toolCall(let id, let title, let kind, _, let isUpdate, _, _, _) = event, !isUpdate {
                return (id, title, kind)
            }
            return nil
        }
        XCTAssertEqual(opens.map(\.0), [
            "call-view-aaaaaaaaaaaaa",
            "call-search-bbbbbbbbbbbbb",
            "call-connect-ccccccccccccc",
        ])
        XCTAssertEqual(opens.map(\.1), [
            "检查 config.json 结构和各运营商密钥数量",
            "Google Search",
            "连接工作区文件夹",
        ])
        XCTAssertEqual(opens.map(\.2), ["other", "other", "other"])

        let generic = GenericTurnPresenter(turnTag: "shared-exec-generic")
        let genericOpens = generic.present(out.events, obsSeq: 1).events.compactMap { event -> String? in
            if case .toolCall(_, _, let kind, _, let isUpdate, _, _, _) = event, !isUpdate { return kind }
            return nil
        }
        XCTAssertEqual(genericOpens, ["read", "search", "other"])

        let dup = engine.process(TurnEngineInput(observation: sample, obsSeq: 2, now: 2))
        XCTAssertFalse(dup.events.contains { if case .toolCall = $0 { return true }; return false })
    }

    func testToolCallProvisionalUpgradeThenSiblingWithSharedExecutionID() {
        let sharedExec = "exec-upgrade-sibling-gggggggggg"
        let engine = TurnEngine(thoughtPrefix: "thought-prov-sibling", dbSettle: 0, dbCompleteSettle: 0)
        let t3 = T3CodeTurnPresenter(turnTag: "prov-sibling")

        var poll1 = TurnObservation(markdown: "", stopVisible: true, byteSize: 1, replyFromDB: true, dbCompletion: .streaming)
        poll1.remyToolCalls = [
            DecodedToolCall(toolExecutionId: sharedExec, name: "read_file", explanation: "Read config")
        ]
        let out1 = engine.process(TurnEngineInput(observation: poll1, obsSeq: 1, now: 1))
        let id1 = t3.present(out1.events, obsSeq: 1).events.compactMap { event -> String? in
            if case .toolCall(let id, _, _, _, let isUpdate, _, _, _) = event, !isUpdate { return id }
            return nil
        }
        XCTAssertEqual(id1, [sharedExec])

        var poll2 = poll1
        poll2.remyToolCalls = [
            DecodedToolCall(
                toolCallId: "call_1-111111111111111",
                toolExecutionId: sharedExec,
                name: "read_file",
                explanation: "Read config"
            )
        ]
        let out2 = engine.process(TurnEngineInput(observation: poll2, obsSeq: 2, now: 2))
        XCTAssertFalse(out2.events.contains(where: { if case .toolCall(_, let isUpdate, _, _, _) = $0, !isUpdate { return true }; return false }))
        XCTAssertTrue(out2.events.contains(where: { if case .toolCall(_, let isUpdate, _, _, _) = $0, isUpdate { return true }; return false }))

        var poll3 = poll2
        poll3.remyToolCalls = poll2.remyToolCalls + [
            DecodedToolCall(
                toolCallId: "call_2-222222222222222",
                toolExecutionId: sharedExec,
                name: "run_command",
                explanation: "运行诊断命令"
            )
        ]
        let out3 = engine.process(TurnEngineInput(observation: poll3, obsSeq: 3, now: 3))
        let presented3 = t3.present(out3.events, obsSeq: 3)
        let newOpens = presented3.events.compactMap { event -> (String, String)? in
            if case .toolCall(let id, let title, _, _, let isUpdate, _, _, _) = event, !isUpdate {
                return (id, title)
            }
            return nil
        }
        XCTAssertEqual(newOpens.count, 1)
        XCTAssertEqual(newOpens[0].0, "call_2-222222222222222")
        XCTAssertEqual(newOpens[0].1, "运行诊断命令")

        let allOpens = (t3.present(out1.events, obsSeq: 1).events + t3.present(out2.events, obsSeq: 2).events + presented3.events)
            .compactMap { event -> String? in
                if case .toolCall(let id, _, _, _, let isUpdate, _, _, _) = event, !isUpdate { return id }
                return nil
            }
        XCTAssertEqual(allOpens, [sharedExec, "call_2-222222222222222"])
    }

    func testTurnEngineToolCallTitleUpdatesWhenExplanationArrives() {
        let engine = TurnEngine(thoughtPrefix: "thought-title-cn", dbSettle: 0, dbCompleteSettle: 0)
        let t3 = T3CodeTurnPresenter(turnTag: "title-cn")
        var poll1 = TurnObservation(markdown: "", stopVisible: true, byteSize: 1, replyFromDB: true, dbCompletion: .streaming)
        poll1.remyToolCalls = [
            DecodedToolCall(toolCallId: "call-cn-title-111111111", name: "Google Search", explanation: "")
        ]
        _ = engine.process(TurnEngineInput(observation: poll1, obsSeq: 1, now: 1))

        var poll2 = poll1
        poll2.remyToolCalls = [
            DecodedToolCall(
                toolCallId: "call-cn-title-111111111",
                name: "Google Search",
                explanation: "搜索公开文档中的配置说明"
            )
        ]
        let out2 = engine.process(TurnEngineInput(observation: poll2, obsSeq: 2, now: 2))
        let updates = t3.present(out2.events, obsSeq: 2).events.compactMap { event -> String? in
            if case .toolCall(_, let title, _, _, let isUpdate, _, _, _) = event, isUpdate { return title }
            return nil
        }
        XCTAssertEqual(updates, ["搜索公开文档中的配置说明"])
    }

    func testTurnEngineClosedProvisionalExecDoesNotSwallowConcreteSibling() {
        let sharedExec = "exec-closed-prov-hhhhhhhhhhhh"
        let engine = TurnEngine(thoughtPrefix: "thought-closed-prov", dbSettle: 0, dbCompleteSettle: 0)
        let t3 = T3CodeTurnPresenter(turnTag: "closed-prov")

        var poll1 = TurnObservation(markdown: "", stopVisible: true, byteSize: 1, replyFromDB: true, dbCompletion: .streaming)
        poll1.remyToolCalls = [
            DecodedToolCall(toolExecutionId: sharedExec, name: "read_file", explanation: "Read config")
        ]
        _ = engine.process(TurnEngineInput(observation: poll1, obsSeq: 1, now: 1))

        var poll2 = TurnObservation(markdown: "Answer starts", stopVisible: true, byteSize: 8, replyFromDB: true, dbCompletion: .streaming)
        poll2.remyToolCalls = poll1.remyToolCalls
        _ = engine.process(TurnEngineInput(observation: poll2, obsSeq: 2, now: 2))

        var poll3 = poll2
        poll3.remyToolCalls = [
            DecodedToolCall(
                toolCallId: "call_2-after-close-222222",
                toolExecutionId: sharedExec,
                name: "run_command",
                explanation: "运行诊断命令"
            )
        ]
        let out3 = engine.process(TurnEngineInput(observation: poll3, obsSeq: 3, now: 3))
        let opens = t3.present(out3.events, obsSeq: 3).events.compactMap { event -> String? in
            if case .toolCall(let id, _, _, _, let isUpdate, _, _, _) = event, !isUpdate { return id }
            return nil
        }
        XCTAssertEqual(opens, ["call_2-after-close-222222"])
    }

    func testIncompatibleToolCallNamesPreventProvisionalHijack() {
        let sharedExec = "exec-name-guard-iiiiiiiiiiii"
        let engine = TurnEngine(thoughtPrefix: "thought-name-guard", dbSettle: 0, dbCompleteSettle: 0)
        let t3 = T3CodeTurnPresenter(turnTag: "name-guard")

        var poll1 = TurnObservation(markdown: "", stopVisible: true, byteSize: 1, replyFromDB: true, dbCompletion: .streaming)
        poll1.remyToolCalls = [
            DecodedToolCall(toolExecutionId: sharedExec, name: "Google Search", explanation: "")
        ]
        let out1 = engine.process(TurnEngineInput(observation: poll1, obsSeq: 1, now: 1))

        var poll2 = poll1
        poll2.remyToolCalls = poll1.remyToolCalls + [
            DecodedToolCall(
                toolCallId: "call-connect-guard-333333",
                toolExecutionId: sharedExec,
                name: "Connecting folders",
                explanation: "连接工作区"
            )
        ]
        let out2 = engine.process(TurnEngineInput(observation: poll2, obsSeq: 2, now: 2))
        let presented2 = t3.present(out2.events, obsSeq: 2)
        let opens2 = presented2.events.compactMap { event -> String? in
            if case .toolCall(let id, _, _, _, let isUpdate, _, _, _) = event, !isUpdate { return id }
            return nil
        }
        XCTAssertEqual(opens2, ["call-connect-guard-333333"])
        let allIDs = (t3.present(out1.events, obsSeq: 1).events + presented2.events).compactMap { event -> String? in
            if case .toolCall(let id, _, _, _, let isUpdate, _, _, _) = event, !isUpdate { return id }
            return nil
        }
        XCTAssertEqual(Set(allIDs).count, 2)

        let merged = DecodedMediaSupport.mergeToolCalls([], poll2.remyToolCalls, cap: 128)
        XCTAssertEqual(merged.count, 2)
        XCTAssertEqual(Set(merged.map(\.name)), ["Google Search", "Connecting folders"])
    }

    func testMergeToolCallsConcreteThenEmptyStubMergesAndDropsAmbiguous() {
        let sharedExec = "exec-reverse-merge-jjjjjjjjjj"
        let call1 = DecodedToolCall(
            toolCallId: "call_1-merge-1111111111",
            toolExecutionId: sharedExec,
            name: "read_file",
            explanation: "Read"
        )
        let call2 = DecodedToolCall(
            toolCallId: "call_2-merge-2222222222",
            toolExecutionId: sharedExec,
            name: "run_command",
            explanation: "Run"
        )
        let stub = DecodedToolCall(toolExecutionId: sharedExec, name: "read_file", explanation: "Read more")

        let mergedSingle = DecodedMediaSupport.mergeToolCalls([], [call1, stub], cap: 128)
        XCTAssertEqual(mergedSingle.count, 1)
        XCTAssertEqual(mergedSingle[0].toolCallId, "call_1-merge-1111111111")

        let ambiguousStub = DecodedToolCall(toolExecutionId: sharedExec, name: "read_file", explanation: "")
        let mergedAmbiguous = DecodedMediaSupport.mergeToolCalls([], [call1, call2, ambiguousStub], cap: 128)
        XCTAssertEqual(mergedAmbiguous.count, 2)
        XCTAssertEqual(mergedAmbiguous.map(\.toolCallId), [
            "call_1-merge-1111111111",
            "call_2-merge-2222222222",
        ])
    }

    func testTurnEngineConcreteThenEmptyStubMergesAndDropsAmbiguous() {
        let sharedExec = "exec-reverse-engine-kkkkkkkkkk"
        let engine = TurnEngine(thoughtPrefix: "thought-reverse", dbSettle: 0, dbCompleteSettle: 0)
        let t3 = T3CodeTurnPresenter(turnTag: "reverse-engine")

        let call1 = DecodedToolCall(
            toolCallId: "call_1-eng-1111111111",
            toolExecutionId: sharedExec,
            name: "read_file",
            explanation: "Read"
        )
        let call2 = DecodedToolCall(
            toolCallId: "call_2-eng-2222222222",
            toolExecutionId: sharedExec,
            name: "run_command",
            explanation: "Run"
        )
        var poll1 = TurnObservation(markdown: "", stopVisible: true, byteSize: 1, replyFromDB: true, dbCompletion: .streaming)
        poll1.remyToolCalls = [call1]
        _ = engine.process(TurnEngineInput(observation: poll1, obsSeq: 1, now: 1))

        var poll2 = poll1
        poll2.remyToolCalls = poll1.remyToolCalls + [
            DecodedToolCall(toolExecutionId: sharedExec, name: "read_file", explanation: "Read more")
        ]
        let out2 = engine.process(TurnEngineInput(observation: poll2, obsSeq: 2, now: 2))
        XCTAssertFalse(out2.events.contains(where: { if case .toolCall(_, let isUpdate, _, _, _) = $0, !isUpdate { return true }; return false }))

        var poll3 = poll1
        poll3.remyToolCalls = [call1, call2]
        let out3 = engine.process(TurnEngineInput(observation: poll3, obsSeq: 3, now: 3))
        let opens3 = t3.present(out3.events, obsSeq: 3).events.compactMap { event -> String? in
            if case .toolCall(let id, _, _, _, let isUpdate, _, _, _) = event, !isUpdate { return id }
            return nil
        }
        XCTAssertEqual(opens3, ["call_2-eng-2222222222"])

        var poll4 = poll3
        poll4.remyToolCalls = poll3.remyToolCalls + [
            DecodedToolCall(toolExecutionId: sharedExec, name: "read_file", explanation: "Read")
        ]
        let out4 = engine.process(TurnEngineInput(observation: poll4, obsSeq: 4, now: 4))
        XCTAssertFalse(out4.events.contains(where: { if case .toolCall(_, let isUpdate, _, _, _) = $0, !isUpdate { return true }; return false }))
    }

    func testTurnEngineSameSnapshotProvisionalUpgradeAndSibling() {
        let sharedExec = "exec-same-snap-llllllllllll"
        let engine = TurnEngine(thoughtPrefix: "thought-same-snap", dbSettle: 0, dbCompleteSettle: 0)
        let t3 = T3CodeTurnPresenter(turnTag: "same-snap")

        var poll1 = TurnObservation(markdown: "", stopVisible: true, byteSize: 1, replyFromDB: true, dbCompletion: .streaming)
        poll1.remyToolCalls = [
            DecodedToolCall(toolExecutionId: sharedExec, name: "read_file", explanation: "Read config")
        ]
        _ = engine.process(TurnEngineInput(observation: poll1, obsSeq: 1, now: 1))

        var poll2 = poll1
        poll2.remyToolCalls = [
            DecodedToolCall(
                toolCallId: "call_1-snap-1111111111",
                toolExecutionId: sharedExec,
                name: "read_file",
                explanation: "Read config"
            ),
            DecodedToolCall(
                toolCallId: "call_2-snap-2222222222",
                toolExecutionId: sharedExec,
                name: "run_command",
                explanation: "运行诊断"
            ),
        ]
        let out2 = engine.process(TurnEngineInput(observation: poll2, obsSeq: 2, now: 2))
        let presented = t3.present(out2.events, obsSeq: 2)
        let newOpens = presented.events.compactMap { event -> String? in
            if case .toolCall(let id, _, _, _, let isUpdate, _, _, _) = event, !isUpdate { return id }
            return nil
        }
        XCTAssertEqual(newOpens, ["call_2-snap-2222222222"])
        let upgradeUpdates = presented.events.filter { event in
            if case .toolCall(let id, _, _, _, let isUpdate, _, _, _) = event {
                return isUpdate && (id == sharedExec || id == "call_1-snap-1111111111")
            }
            return false
        }
        XCTAssertEqual(upgradeUpdates.count, 1)
    }

    func testT3ToolCallEmitsKindOtherAndPreservesInferredKindWhileGenericPreservesKind() {
        let calls = [
            DecodedToolCall(
                toolCallId: "call-find-folders-1",
                name: "Searching for folders",
                summary: "Searched files",
                explanation: "搜索本机包含Magpie的文件夹",
                permissionNamespace: "client",
                permissionName: "find_folders"
            ),
            DecodedToolCall(
                toolCallId: "call-google-search-2",
                name: "Google Search",
                summary: "",
                explanation: "检索最新版本发布说明"
            ),
            DecodedToolCall(
                toolCallId: "call-run-cmd-3",
                name: "Running command",
                summary: "Ran shell command",
                explanation: "运行诊断脚本检查配置"
            ),
        ]
        let events = calls.map { TurnEvent.toolCall(call: $0, isUpdate: false, status: "in_progress", obsSeq: 1) }

        let t3 = T3CodeTurnPresenter(turnTag: "t3-kind")
        let t3Presented = t3.present(events, obsSeq: 1).events.compactMap { event -> (String, String, [String: String])? in
            if case .toolCall(_, let title, let kind, _, _, let rawInput, _, _) = event {
                return (title, kind, rawInput)
            }
            return nil
        }
        XCTAssertEqual(t3Presented.map(\.0), [
            "搜索本机包含Magpie的文件夹",
            "检索最新版本发布说明",
            "运行诊断脚本检查配置",
        ])
        XCTAssertEqual(t3Presented.map(\.1), ["other", "other", "other"])
        XCTAssertEqual(t3Presented.map { $0.2["inferredKind"] ?? "" }, ["search", "search", "execute"])
        XCTAssertEqual(t3Presented[0].2["summary"], "Searched files")
        XCTAssertNil(t3Presented[1].2["summary"])
        XCTAssertEqual(t3Presented[2].2["summary"], "Ran shell command")

        let generic = GenericTurnPresenter(turnTag: "generic-kind")
        let genericPresented = generic.present(events, obsSeq: 1).events.compactMap { event -> (String, String, [String: String])? in
            if case .toolCall(_, let title, let kind, _, _, let rawInput, _, _) = event {
                return (title, kind, rawInput)
            }
            return nil
        }
        XCTAssertEqual(genericPresented.map(\.0), [
            "搜索本机包含Magpie的文件夹",
            "检索最新版本发布说明",
            "运行诊断脚本检查配置",
        ])
        XCTAssertEqual(genericPresented.map(\.1), ["search", "search", "execute"])
        XCTAssertTrue(genericPresented.allSatisfy { $0.2["inferredKind"] == nil })
        XCTAssertEqual(genericPresented[0].2["summary"], "Searched files")
    }

    func testTurnEngineSamePollEmitsToolCallBeforeThoughtAndAnswer() {
        let engine = TurnEngine(thoughtPrefix: "thought-order", dbSettle: 0, dbCompleteSettle: 0)
        var sample = TurnObservation(
            thoughtText: "分析目录并整理结论",
            markdown: "已找到配置文件。\n",
            stopVisible: false,
            byteSize: 24,
            replyFromDB: true,
            dbCompletion: .complete,
            thoughts: ["分析目录并整理结论"]
        )
        sample.remyToolCalls = [
            DecodedToolCall(
                toolCallId: "call-order-1",
                name: "Searching for folders",
                explanation: "搜索本机包含Magpie的文件夹"
            )
        ]
        let out = engine.process(TurnEngineInput(observation: sample, obsSeq: 1, now: 1))
        let toolIdx = out.events.firstIndex { if case .toolCall(_, let isUpdate, _, _, _) = $0 { return !isUpdate }; return false }
        let thoughtIdx = out.events.firstIndex { if case .thoughtDelta = $0 { return true }; return false }
        let answerIdx = out.events.firstIndex { if case .answerDelta = $0 { return true }; return false }
        XCTAssertNotNil(toolIdx)
        XCTAssertNotNil(thoughtIdx)
        XCTAssertNotNil(answerIdx)
        XCTAssertFalse(out.events.contains {
            if case .toolCall(_, let isUpdate, let status, _, _) = $0 { return isUpdate && status == "completed" }
            return false
        })
        if let toolIdx, let thoughtIdx, let answerIdx {
            XCTAssertTrue(toolIdx < thoughtIdx, "tool call must emit before thought on the same poll")
            XCTAssertTrue(thoughtIdx < answerIdx, "thought must emit before answerDelta on the same poll")
        }
        let finished = engine.finish(TurnEngineInput(observation: sample, obsSeq: 2, now: 2, commitFinal: true))
        let completeIdx = finished.events.firstIndex {
            if case .toolCall(_, let isUpdate, let status, _, _) = $0 { return isUpdate && status == "completed" }
            return false
        }
        XCTAssertNotNil(completeIdx)
        if let answerIdx = finished.events.firstIndex(where: { if case .answerDelta = $0 { return true }; return false }),
           let completeIdx {
            XCTAssertTrue(answerIdx < completeIdx, "tool call completion must emit after answerDelta on commit")
        }
    }

    func testDistinctEmptyToolCallIDPreservedAlongsideTwoConcreteSharedExecOwners() {
        let sharedExec = "exec-distinct-empty-f10-mmmmmm"
        let call1 = DecodedToolCall(
            toolCallId: "call_1-dist-1111111111",
            toolExecutionId: sharedExec,
            name: "read_file",
            explanation: "Read config"
        )
        let call2 = DecodedToolCall(
            toolCallId: "call_2-dist-2222222222",
            toolExecutionId: sharedExec,
            name: "run_command",
            explanation: "Run diagnostics"
        )
        let distinctNoID = DecodedToolCall(
            toolExecutionId: sharedExec,
            name: "Connecting folders",
            explanation: "连接工作区文件夹"
        )
        let bareStub = DecodedToolCall(toolExecutionId: sharedExec)

        let merged = DecodedMediaSupport.mergeToolCalls([], [call1, call2, distinctNoID, bareStub], cap: 128)
        XCTAssertEqual(merged.count, 3)
        XCTAssertEqual(merged.map(\.displayTitle), ["Read config", "Run diagnostics", "连接工作区文件夹"])

        let engine = TurnEngine(thoughtPrefix: "thought-dist-empty", dbSettle: 0, dbCompleteSettle: 0)
        let t3 = T3CodeTurnPresenter(turnTag: "dist-empty")
        var poll1 = TurnObservation(markdown: "", stopVisible: true, byteSize: 1, replyFromDB: true, dbCompletion: .streaming)
        poll1.remyToolCalls = [call1, call2]
        _ = engine.process(TurnEngineInput(observation: poll1, obsSeq: 1, now: 1))

        var poll2 = poll1
        poll2.remyToolCalls = [call1, call2, distinctNoID, bareStub]
        let out2 = engine.process(TurnEngineInput(observation: poll2, obsSeq: 2, now: 2))
        let opens2 = t3.present(out2.events, obsSeq: 2).events.compactMap { event -> (String, String)? in
            if case .toolCall(let id, let title, _, _, let isUpdate, _, _, _) = event, !isUpdate {
                return (id, title)
            }
            return nil
        }
        XCTAssertEqual(opens2.count, 1)
        XCTAssertEqual(opens2[0].1, "连接工作区文件夹")
        XCTAssertTrue(opens2[0].0.hasPrefix("fallback:"), "distinct empty-f10 call must use fallback ID, not shared exec ID")

        let out3 = engine.process(TurnEngineInput(observation: poll2, obsSeq: 3, now: 3))
        XCTAssertFalse(out3.events.contains { if case .toolCall = $0 { return true }; return false })
    }

    func testSharedExecFallbackIDStableAcrossExplanationAndSourceURLUpdates() {
        let sharedExec = "exec-stable-fallback-nnnnnnnn"
        let call1 = DecodedToolCall(
            toolCallId: "call_1-stable-1111111111",
            toolExecutionId: sharedExec,
            name: "read_file",
            explanation: "Read config"
        )
        let call2 = DecodedToolCall(
            toolCallId: "call_2-stable-2222222222",
            toolExecutionId: sharedExec,
            name: "run_command",
            explanation: "Run diagnostics"
        )
        let searchInitial = DecodedToolCall(
            toolExecutionId: sharedExec,
            name: "Google Search",
            explanation: ""
        )
        let searchEnriched = DecodedToolCall(
            toolExecutionId: sharedExec,
            name: "Google Search",
            summary: "Searched public docs",
            explanation: "检索公开文档中的配置说明",
            sourceURLs: ["https://example.com/docs"]
        )

        let merged1 = DecodedMediaSupport.mergeToolCalls([], [call1, call2, searchInitial], cap: 128)
        XCTAssertEqual(merged1.count, 3)
        XCTAssertTrue(merged1[2].toolCallId.hasPrefix("fallback:"))
        let merged2 = DecodedMediaSupport.mergeToolCalls(merged1, [call1, call2, searchEnriched], cap: 128)
        XCTAssertEqual(merged2.count, 3)
        XCTAssertEqual(merged2[2].toolCallId, merged1[2].toolCallId)
        XCTAssertEqual(merged2[2].displayTitle, "检索公开文档中的配置说明")
        XCTAssertEqual(merged2[2].sourceURLs, ["https://example.com/docs"])

        let engine = TurnEngine(thoughtPrefix: "thought-stable-fb", dbSettle: 0, dbCompleteSettle: 0)
        let t3 = T3CodeTurnPresenter(turnTag: "stable-fb")
        var poll1 = TurnObservation(markdown: "", stopVisible: true, byteSize: 1, replyFromDB: true, dbCompletion: .streaming)
        poll1.remyToolCalls = [call1, call2, searchInitial]
        let out1 = engine.process(TurnEngineInput(observation: poll1, obsSeq: 1, now: 1))
        let opens1 = t3.present(out1.events, obsSeq: 1).events.compactMap { event -> (String, String)? in
            if case .toolCall(let id, let title, _, _, let isUpdate, _, _, _) = event, !isUpdate {
                return (id, title)
            }
            return nil
        }
        XCTAssertEqual(opens1.count, 3)
        let fallbackID = opens1[2].0
        XCTAssertTrue(fallbackID.hasPrefix("fallback:"))

        var poll2 = poll1
        poll2.remyToolCalls = [call1, call2, searchEnriched]
        let out2 = engine.process(TurnEngineInput(observation: poll2, obsSeq: 2, now: 2))
        let presented2 = t3.present(out2.events, obsSeq: 2).events
        XCTAssertFalse(presented2.contains { if case .toolCall(_, _, _, _, let isUpdate, _, _, _) = $0 { return !isUpdate }; return false })
        let updates2 = presented2.compactMap { event -> (String, String, String?)? in
            if case .toolCall(let id, let title, _, _, let isUpdate, let rawInput, _, _) = event, isUpdate {
                return (id, title, rawInput["summary"])
            }
            return nil
        }
        XCTAssertEqual(updates2.count, 1)
        XCTAssertEqual(updates2[0].0, fallbackID)
        XCTAssertEqual(updates2[0].1, "检索公开文档中的配置说明")
        XCTAssertEqual(updates2[0].2, "Searched public docs")

        let out3 = engine.process(TurnEngineInput(observation: poll2, obsSeq: 3, now: 3))
        XCTAssertFalse(out3.events.contains { if case .toolCall = $0 { return true }; return false })
    }

    func testSharedExecFallbackUpgradesInPlaceWhenConcreteCallIDArrives() {
        let sharedExec = "exec-fb-upgrade-oooooooooooo"
        let call1 = DecodedToolCall(
            toolCallId: "call_1-fbu-1111111111",
            toolExecutionId: sharedExec,
            name: "read_file",
            explanation: "Read config"
        )
        let call2 = DecodedToolCall(
            toolCallId: "call_2-fbu-2222222222",
            toolExecutionId: sharedExec,
            name: "run_command",
            explanation: "Run diagnostics"
        )
        let searchNoID = DecodedToolCall(
            toolExecutionId: sharedExec,
            name: "Google Search",
            explanation: "查找版本说明"
        )
        let searchConcrete = DecodedToolCall(
            toolCallId: "call_3-fbu-3333333333",
            toolExecutionId: sharedExec,
            name: "Google Search",
            summary: "Found release notes",
            explanation: "查找版本说明"
        )

        let merged1 = DecodedMediaSupport.mergeToolCalls([], [call1, call2, searchNoID], cap: 128)
        XCTAssertEqual(merged1.count, 3)
        XCTAssertTrue(merged1[2].toolCallId.hasPrefix("fallback:"))
        let merged2 = DecodedMediaSupport.mergeToolCalls(merged1, [call1, call2, searchConcrete], cap: 128)
        XCTAssertEqual(merged2.count, 3)
        XCTAssertEqual(merged2[2].toolCallId, merged1[2].toolCallId)
        XCTAssertEqual(merged2[2].summary, "Found release notes")

        let engine = TurnEngine(thoughtPrefix: "thought-fb-upg", dbSettle: 0, dbCompleteSettle: 0)
        let t3 = T3CodeTurnPresenter(turnTag: "fb-upg")
        var poll1 = TurnObservation(markdown: "", stopVisible: true, byteSize: 1, replyFromDB: true, dbCompletion: .streaming)
        poll1.remyToolCalls = [call1, call2, searchNoID]
        let out1 = engine.process(TurnEngineInput(observation: poll1, obsSeq: 1, now: 1))
        let opens1 = t3.present(out1.events, obsSeq: 1).events.compactMap { event -> String? in
            if case .toolCall(let id, _, _, _, let isUpdate, _, _, _) = event, !isUpdate { return id }
            return nil
        }
        XCTAssertEqual(opens1.count, 3)
        let fallbackID = opens1[2]
        XCTAssertTrue(fallbackID.hasPrefix("fallback:"))

        var poll2 = poll1
        poll2.remyToolCalls = [call1, call2, searchConcrete]
        let out2 = engine.process(TurnEngineInput(observation: poll2, obsSeq: 2, now: 2))
        let presented2 = t3.present(out2.events, obsSeq: 2).events
        XCTAssertFalse(presented2.contains { if case .toolCall(_, _, _, _, let isUpdate, _, _, _) = $0 { return !isUpdate }; return false })
        let updates2 = presented2.compactMap { event -> String? in
            if case .toolCall(let id, _, _, _, let isUpdate, _, _, _) = event, isUpdate { return id }
            return nil
        }
        XCTAssertEqual(updates2, [fallbackID])

        let out3 = engine.process(TurnEngineInput(observation: poll2, obsSeq: 3, now: 3))
        XCTAssertFalse(out3.events.contains { if case .toolCall = $0 { return true }; return false })
    }

    func testSharedExecRoutingPreventsElseBranchLeakage() {
        let execA = "exec-leak-a-pppppppppppp"
        let owner1 = DecodedToolCall(
            toolCallId: "call_1-leak-1111111111",
            toolExecutionId: execA,
            name: "read_file",
            explanation: "Read config"
        )
        let distinctEmpty = DecodedToolCall(
            toolExecutionId: execA,
            name: "Google Search",
            explanation: "查找文档"
        )
        let mergedA = DecodedMediaSupport.mergeToolCalls([], [owner1, distinctEmpty], cap: 128)
        XCTAssertEqual(mergedA.count, 2)
        XCTAssertEqual(mergedA[0].toolCallId, "call_1-leak-1111111111")
        XCTAssertTrue(mergedA[1].toolCallId.hasPrefix("fallback:"))

        let engineA = TurnEngine(thoughtPrefix: "thought-leak-a", dbSettle: 0, dbCompleteSettle: 0)
        let t3A = T3CodeTurnPresenter(turnTag: "leak-a")
        var pollA = TurnObservation(markdown: "", stopVisible: true, byteSize: 1, replyFromDB: true, dbCompletion: .streaming)
        pollA.remyToolCalls = [owner1, distinctEmpty]
        let opensA = t3A.present(engineA.process(TurnEngineInput(observation: pollA, obsSeq: 1, now: 1)).events, obsSeq: 1)
            .events.compactMap { event -> String? in
                if case .toolCall(let id, _, _, _, let isUpdate, _, _, _) = event, !isUpdate { return id }
                return nil
            }
        XCTAssertEqual(opensA.count, 2)
        XCTAssertEqual(opensA[0], "call_1-leak-1111111111")
        XCTAssertTrue(opensA[1].hasPrefix("fallback:"))

        let execB = "exec-leak-b-qqqqqqqqqqqq"
        let prov1 = DecodedToolCall(toolExecutionId: execB, name: "read_file", explanation: "Read config")
        let prov2 = DecodedToolCall(toolExecutionId: execB, name: "Connecting folders", explanation: "连接文件夹")
        let mergedB = DecodedMediaSupport.mergeToolCalls([], [prov1, prov2], cap: 128)
        XCTAssertEqual(mergedB.count, 2)
        XCTAssertEqual(mergedB[0].stableID, execB)
        XCTAssertTrue(mergedB[1].toolCallId.hasPrefix("fallback:"))

        let engineB = TurnEngine(thoughtPrefix: "thought-leak-b", dbSettle: 0, dbCompleteSettle: 0)
        let t3B = T3CodeTurnPresenter(turnTag: "leak-b")
        var pollB = TurnObservation(markdown: "", stopVisible: true, byteSize: 1, replyFromDB: true, dbCompletion: .streaming)
        pollB.remyToolCalls = [prov1, prov2]
        let opensB = t3B.present(engineB.process(TurnEngineInput(observation: pollB, obsSeq: 1, now: 1)).events, obsSeq: 1)
            .events.compactMap { event -> String? in
                if case .toolCall(let id, _, _, _, let isUpdate, _, _, _) = event, !isUpdate { return id }
                return nil
            }
        XCTAssertEqual(opensB.count, 2)
        XCTAssertEqual(opensB[0], execB)
        XCTAssertTrue(opensB[1].hasPrefix("fallback:"))

        let execC = "exec-leak-c-rrrrrrrrrrrr"
        let engineC = TurnEngine(thoughtPrefix: "thought-leak-c", dbSettle: 0, dbCompleteSettle: 0)
        var pollC1 = TurnObservation(markdown: "", stopVisible: true, byteSize: 1, replyFromDB: true, dbCompletion: .streaming)
        pollC1.remyToolCalls = [DecodedToolCall(toolCallId: "call_c-1111111111", toolExecutionId: execC, name: "read_file", explanation: "Read")]
        _ = engineC.process(TurnEngineInput(observation: pollC1, obsSeq: 1, now: 1))
        var pollC2 = pollC1
        pollC2.markdown = "Answer started"
        _ = engineC.process(TurnEngineInput(observation: pollC2, obsSeq: 2, now: 2))
        var pollC3 = pollC2
        pollC3.remyToolCalls = pollC1.remyToolCalls + [DecodedToolCall(toolExecutionId: execC)]
        let outC3 = engineC.process(TurnEngineInput(observation: pollC3, obsSeq: 3, now: 3))
        XCTAssertFalse(outC3.events.contains { if case .toolCall = $0 { return true }; return false })
    }

    func testTurnEngineLateSummaryFillInEmitsUpdateAndOmitsDuplicateRawInputSummary() {
        let engine = TurnEngine(thoughtPrefix: "thought-late-sum", dbSettle: 0, dbCompleteSettle: 0)
        let t3 = T3CodeTurnPresenter(turnTag: "late-sum")
        var poll1 = TurnObservation(markdown: "", stopVisible: true, byteSize: 1, replyFromDB: true, dbCompletion: .streaming)
        poll1.remyToolCalls = [
            DecodedToolCall(
                toolCallId: "call-late-sum-1111111111",
                name: "Viewing file",
                summary: "",
                explanation: "检查配置文件"
            )
        ]
        _ = engine.process(TurnEngineInput(observation: poll1, obsSeq: 1, now: 1))

        var poll2 = poll1
        poll2.remyToolCalls = [
            DecodedToolCall(
                toolCallId: "call-late-sum-1111111111",
                name: "Viewing file",
                summary: "Inspected config.json",
                explanation: "检查配置文件"
            )
        ]
        let out2 = engine.process(TurnEngineInput(observation: poll2, obsSeq: 2, now: 2))
        let updates2 = t3.present(out2.events, obsSeq: 2).events.compactMap { event -> (String, String?)? in
            if case .toolCall(let id, _, _, _, let isUpdate, let rawInput, _, _) = event, isUpdate {
                return (id, rawInput["summary"])
            }
            return nil
        }
        XCTAssertEqual(updates2.count, 1)
        XCTAssertEqual(updates2[0].0, "call-late-sum-1111111111")
        XCTAssertEqual(updates2[0].1, "Inspected config.json")

        let dupSummaryCall = DecodedToolCall(
            toolCallId: "call-dup-sum-2222222222",
            name: "Google Search",
            summary: "Searched docs",
            explanation: ""
        )
        let dupPresented = t3.present([.toolCall(call: dupSummaryCall, isUpdate: false, status: "in_progress", obsSeq: 3)], obsSeq: 3)
        let dupRawInput = dupPresented.events.compactMap { event -> [String: String]? in
            if case .toolCall(_, let title, _, _, _, let rawInput, _, _) = event {
                XCTAssertEqual(title, "Searched docs")
                return rawInput
            }
            return nil
        }.first
        XCTAssertNotNil(dupRawInput)
        XCTAssertNil(dupRawInput?["summary"])
    }

    func testT3CompletedToolCallKeepsKindOtherAndMatchingID() {
        let sharedExec = "exec-t3-complete-ssssssssssss"
        let call1 = DecodedToolCall(
            toolCallId: "call_1-comp-1111111111",
            toolExecutionId: sharedExec,
            name: "read_file",
            explanation: "Read config"
        )
        let call2 = DecodedToolCall(
            toolCallId: "call_2-comp-2222222222",
            toolExecutionId: sharedExec,
            name: "run_command",
            explanation: "Run checks"
        )
        let fallbackCall = DecodedToolCall(
            toolExecutionId: sharedExec,
            name: "Google Search",
            explanation: "检索版本说明"
        )

        let engine = TurnEngine(thoughtPrefix: "thought-t3-comp", dbSettle: 0, dbCompleteSettle: 0)
        let t3 = T3CodeTurnPresenter(turnTag: "t3-comp")
        var poll1 = TurnObservation(markdown: "", stopVisible: true, byteSize: 1, replyFromDB: true, dbCompletion: .streaming)
        poll1.remyToolCalls = [call1, call2, fallbackCall]
        let out1 = engine.process(TurnEngineInput(observation: poll1, obsSeq: 1, now: 1))
        let openIDs = t3.present(out1.events, obsSeq: 1).events.compactMap { event -> String? in
            if case .toolCall(let id, _, let kind, _, let isUpdate, _, _, _) = event, !isUpdate {
                XCTAssertEqual(kind, "other")
                return id
            }
            return nil
        }
        XCTAssertEqual(openIDs.count, 3)
        XCTAssertTrue(openIDs[2].hasPrefix("fallback:"))

        var poll2 = poll1
        poll2.markdown = "完成。"
        poll2.stopVisible = false
        poll2.dbCompletion = .complete
        let out2 = engine.process(TurnEngineInput(observation: poll2, obsSeq: 2, now: 2))
        XCTAssertFalse(out2.events.contains {
            if case .toolCall(_, let isUpdate, let status, _, _) = $0 { return isUpdate && status == "completed" }
            return false
        })
        let finished = engine.finish(TurnEngineInput(observation: poll2, obsSeq: 3, now: 3, commitFinal: true))
        let completed = t3.present(finished.events, obsSeq: 3).events.compactMap { event -> (String, String, String)? in
            if case .toolCall(let id, _, let kind, let status, let isUpdate, _, _, _) = event, isUpdate {
                return (id, kind, status)
            }
            return nil
        }
        XCTAssertEqual(completed.map(\.0), openIDs)
        XCTAssertEqual(completed.map(\.1), ["other", "other", "other"])
        XCTAssertEqual(completed.map(\.2), ["completed", "completed", "completed"])
    }

    func testSameNameEmptyToolCallIDWithDistinctChineseExplanationPreservedWhileBareOrMatchingDropped() {
        let sharedExec = "exec-same-name-cn-tttttttttt"
        let call1 = DecodedToolCall(
            toolCallId: "call_1-cn-1111111111",
            toolExecutionId: sharedExec,
            name: "read_file",
            explanation: "读取 package.json"
        )
        let call2 = DecodedToolCall(
            toolCallId: "call_2-cn-2222222222",
            toolExecutionId: sharedExec,
            name: "run_command",
            explanation: "运行测试"
        )
        let distinctSameName = DecodedToolCall(
            toolExecutionId: sharedExec,
            name: "read_file",
            explanation: "读取 tsconfig.json"
        )
        let bareStub = DecodedToolCall(toolExecutionId: sharedExec)
        let emptyExpStub = DecodedToolCall(toolExecutionId: sharedExec, name: "read_file", explanation: "")
        let matchingExpStub = DecodedToolCall(toolExecutionId: sharedExec, name: "read_file", explanation: "读取 package.json")

        let merged = DecodedMediaSupport.mergeToolCalls(
            [],
            [call1, call2, distinctSameName, bareStub, emptyExpStub, matchingExpStub],
            cap: 128
        )
        XCTAssertEqual(merged.count, 3)
        XCTAssertEqual(merged.map(\.displayTitle), ["读取 package.json", "运行测试", "读取 tsconfig.json"])
        XCTAssertTrue(merged[2].toolCallId.hasPrefix("fallback:"))

        let engine = TurnEngine(thoughtPrefix: "thought-same-name-cn", dbSettle: 0, dbCompleteSettle: 0)
        let t3 = T3CodeTurnPresenter(turnTag: "same-name-cn")
        var poll1 = TurnObservation(markdown: "", stopVisible: true, byteSize: 1, replyFromDB: true, dbCompletion: .streaming)
        poll1.remyToolCalls = [call1, call2]
        _ = engine.process(TurnEngineInput(observation: poll1, obsSeq: 1, now: 1))

        var poll2 = poll1
        poll2.remyToolCalls = [call1, call2, distinctSameName, bareStub, emptyExpStub, matchingExpStub]
        let out2 = engine.process(TurnEngineInput(observation: poll2, obsSeq: 2, now: 2))
        let opens2 = t3.present(out2.events, obsSeq: 2).events.compactMap { event -> (String, String)? in
            if case .toolCall(let id, let title, _, _, let isUpdate, _, _, _) = event, !isUpdate {
                return (id, title)
            }
            return nil
        }
        XCTAssertEqual(opens2.count, 1)
        XCTAssertTrue(opens2[0].0.hasPrefix("fallback:"))
        XCTAssertEqual(opens2[0].1, "读取 tsconfig.json")

        let out3 = engine.process(TurnEngineInput(observation: poll2, obsSeq: 3, now: 3))
        XCTAssertFalse(out3.events.contains { if case .toolCall = $0 { return true }; return false })
    }

    func testStreamingImageDoesNotCompleteToolsEarly() {
        let engine = TurnEngine(thoughtPrefix: "thought-stream-img", dbSettle: 0, dbCompleteSettle: 0)
        var sample = TurnObservation(markdown: "", stopVisible: true, byteSize: 1, replyFromDB: true, dbCompletion: .streaming)
        sample.remyToolCalls = [DecodedToolCall(toolCallId: "tc-stream", name: "search")]
        sample.generatedImages = [
            DecodedGeneratedImage(dedupKey: "url:streamimg", url: "https://img.example/i.png", blockSource: "f19.f21")
        ]
        let out = engine.process(TurnEngineInput(observation: sample, obsSeq: 1, now: 1))
        XCTAssertFalse(out.events.contains {
            if case .toolCall(_, _, let status, _, _) = $0 { return status == "completed" }
            return false
        })
        XCTAssertTrue(out.events.contains {
            if case .toolCall(_, _, let status, _, _) = $0 { return status == "in_progress" }
            return false
        })
    }

    func testPureImageTurnEmitsTurnEndedOnce() {
        let engine = TurnEngine(thoughtPrefix: "thought-pure-end", dbSettle: 0, dbCompleteSettle: 0, emptyWait: 6)
        let image = DecodedGeneratedImage(
            dedupKey: "url:pureend",
            url: "https://img.example/pureend.png",
            blockSource: "f19.f21"
        )
        var streaming = TurnObservation(markdown: "", stopVisible: true, byteSize: 2, replyFromDB: true, dbCompletion: .streaming)
        streaming.generatedImages = [image]
        _ = engine.process(TurnEngineInput(observation: streaming, obsSeq: 1, now: 1))
        XCTAssertFalse(engine.phase == .complete)

        var done = streaming
        done.stopVisible = false
        done.dbCompletion = .complete
        _ = engine.process(TurnEngineInput(observation: done, obsSeq: 2, now: 3))
        let finished = engine.finish(TurnEngineInput(observation: done, obsSeq: 3, now: 4, commitFinal: true))
        let ended = finished.events.filter { if case .turnEnded = $0 { return true }; return false }
        XCTAssertEqual(ended.count, 1)
        XCTAssertEqual(finished.phase, .complete)
    }

    func testT3LateThoughtAfterPureImageDropped() {
        let t3 = T3CodeTurnPresenter(turnTag: "late-img")
        let image = DecodedGeneratedImage(
            dedupKey: "url:late",
            url: "https://img.example/late.png",
            blockSource: "f19.f21"
        )
        _ = t3.present([.imageGenerated(image: image, obsSeq: 1)], obsSeq: 1)
        let late = t3.present([.thoughtDelta(line: "Still thinking", isAppend: false)], obsSeq: 2)
        XCTAssertTrue(late.decisions.contains { $0.reason == "late_thought_after_answer" && $0.source == .f21 })
        XCTAssertFalse(late.events.contains { if case .thought = $0 { return true }; return false })
    }

    func testGeneratedImageMediaStoreRejectsSymlinkDirectory() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("gta-sym-\(UUID().uuidString)")
        let target = base.appendingPathComponent("real")
        let link = base.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        XCTAssertNil(GeneratedImageMediaStore.save(data: Self.tinyPNG(), mimeType: "image/png", directory: link.path))
    }

    func testMarkdownImageEscapeAltCollapsesNewlines() {
        let escaped = MarkdownImageEscape.alt("line1\nline2\rtab\there")
        XCTAssertFalse(escaped.contains("\n"))
        XCTAssertTrue(escaped.contains("line1 line2"))
    }

    func testTracePresenterSourceAndImageCounts() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("trace-counts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let tracer = TurnTrace(logDir: root.path, env: ["GEMINI_TASK_ACP_TRACE_CONTENT": "1"])
        tracer.begin(sessionId: "s", chatUUID: "c", prompt: "p", turnId: "counts1", clientAdapter: "t3")
        var sample = TurnObservation(markdown: "", stopVisible: false, byteSize: 0, replyFromDB: true, dbCompletion: .complete)
        sample.remyToolCalls = [
            DecodedToolCall(toolCallId: "a", name: "one"),
            DecodedToolCall(toolCallId: "b", name: "two"),
        ]
        sample.generatedImages = [
            DecodedGeneratedImage(dedupKey: "url:one", url: "https://img.example/1.png", blockSource: "f19.f21")
        ]
        tracer.recordObservation(sample, obsSeq: 1)
        var low = sample
        low.remyToolCalls = [DecodedToolCall(toolCallId: "a", name: "one")]
        tracer.recordObservation(low, obsSeq: 2)
        tracer.recordPresenterDecision(PresenterDecision(
            action: .emit, stream: .toolCall, source: .f31Tool, reason: "tool_call",
            messageId: "a", text: "", textLen: 0, cumulativeLen: 0, reflowed: false, obsSeq: 1
        ), client: "t3")
        tracer.recordImageSend(
            renderMode: "markdown_url",
            mimeType: nil,
            byteSize: 0,
            imageKey: "url:one",
            obsSeq: 1,
            markdownLen: 12,
            messageId: "msg-counts1"
        )
        tracer.recordTurnEnd(stopReason: "end_turn", because: "db-complete", sample: low)
        let trace = try String(contentsOf: root.appendingPathComponent("last-trace.jsonl"), encoding: .utf8)
        XCTAssertTrue(trace.contains("\"source\":\"f31_tool\"") || trace.contains("\"source\": \"f31_tool\""), trace)
        XCTAssertTrue(trace.contains("\"toolCallCount\":2") || trace.contains("\"toolCallCount\": 2"), trace)
        XCTAssertTrue(trace.contains("\"messageId\":\"msg-counts1\"") || trace.contains("\"messageId\": \"msg-counts1\""), trace)
    }

    func testStructuralSlotKeysSurviveURLRotation() throws {
        func decodeGeneration(url: String, prompt: String?) throws -> DecodedGeneratedImage {
            let tree = ChatMessageProto.encodeImageGenerationBlockForTesting(images: [
                (imageURL: url, downloadURL: url, hasError: false, isPending: false, prompt: prompt, widthPx: 512, heightPx: 512, inlineBytes: nil)
            ])
            let decoded = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
                messageUUID: "m",
                text: "caption",
                chatUUID: "c",
                messageTree: tree
            ))
            XCTAssertEqual(decoded.generatedImages.count, 1)
            return decoded.generatedImages[0]
        }

        let first = try decodeGeneration(url: "https://img.example/rot-1.png", prompt: "draw a cube on a table with lighting")
        let second = try decodeGeneration(url: "https://img.example/rot-2.png", prompt: nil)
        let third = try decodeGeneration(url: "https://img.example/rot-3.png", prompt: nil)
        XCTAssertEqual(first.localSlotKey, "f19.f21:0:0")
        XCTAssertEqual(second.localSlotKey, "f19.f21:0:0")
        XCTAssertEqual(third.localSlotKey, "f19.f21:0:0")
        XCTAssertTrue(first.dedupKey.hasPrefix("url:"))
        XCTAssertTrue(first.dedupKey != second.dedupKey)

        let stamped1 = DecodedMediaSupport.stampSlotKeys([first], pk: 418)
        let stamped2 = DecodedMediaSupport.stampSlotKeys([second], pk: 418)
        let stamped3 = DecodedMediaSupport.stampSlotKeys([third], pk: 418)
        XCTAssertEqual(stamped1[0].slotKey, "slot:pk418:f19.f21:0:0")
        XCTAssertEqual(stamped1[0].dedupKey, stamped2[0].dedupKey)
        XCTAssertEqual(stamped2[0].dedupKey, stamped3[0].dedupKey)
        XCTAssertEqual(stamped1[0].urlKey != stamped2[0].urlKey, true)

        let engine = TurnEngine(thoughtPrefix: "thought-rot", dbSettle: 0, dbCompleteSettle: 0)
        var sample = TurnObservation(markdown: "caption", stopVisible: true, byteSize: 1, replyFromDB: true, dbCompletion: .streaming)
        sample.generatedImages = stamped1
        let out1 = engine.process(TurnEngineInput(observation: sample, obsSeq: 1, now: 1))
        XCTAssertEqual(out1.events.filter { if case .imageGenerated = $0 { return true }; return false }.count, 1)
        sample.generatedImages = stamped2
        sample.stopVisible = false
        sample.dbCompletion = .complete
        let out2 = engine.process(TurnEngineInput(observation: sample, obsSeq: 2, now: 2))
        XCTAssertEqual(out2.events.filter { if case .imageGenerated = $0 { return true }; return false }.count, 0)
        sample.generatedImages = stamped3
        let out3 = engine.process(TurnEngineInput(observation: sample, obsSeq: 3, now: 3))
        XCTAssertEqual(out3.events.filter { if case .imageGenerated = $0 { return true }; return false }.count, 0)

        let png = Self.tinyPNG()
        let root = try makeImageTurnTempDir("img-slot-rotate")
        defer { try? FileManager.default.removeItem(at: root) }
        GeneratedImageMediaStore.directoryOverride = root.appendingPathComponent("media").path
        defer { GeneratedImageMediaStore.directoryOverride = nil }
        let driver = RotatingURLImageDriver(
            polls: [
                stamped1,
                stamped2,
                stamped3,
            ],
            export: .png(png, card: "tab_stop_rich_image_card_0")
        )
        let result = try runImageTurn(root: root, prompt: "draw-rotate", driver: driver, t3: true)
        XCTAssertTrue(result.finished, result.log)
        XCTAssertEqual(driver.exportCalls, 1, result.log)
        XCTAssertEqual(result.log.components(separatedBy: "renderMode=markdown_file").count - 1, 1, result.log)
        XCTAssertFalse(result.log.contains("renderMode=markdown_url"), result.log)
        XCTAssertFalse(result.emitted.contains("https://img.example/rot-"), result.emitted)
    }

    func testOutOfOrderMultiImageCompletionKeepsItemIndex() throws {
        let pendingThenReady = ChatMessageProto.encodeImageGenerationBlockForTesting(images: [
            (imageURL: "https://img.example/slot0-a.png", downloadURL: nil, hasError: false, isPending: true, prompt: "first", widthPx: nil, heightPx: nil, inlineBytes: nil),
            (imageURL: "https://img.example/slot1-a.png", downloadURL: nil, hasError: false, isPending: false, prompt: "second", widthPx: nil, heightPx: nil, inlineBytes: nil),
        ])
        let bothReady = ChatMessageProto.encodeImageGenerationBlockForTesting(images: [
            (imageURL: "https://img.example/slot0-b.png", downloadURL: nil, hasError: false, isPending: false, prompt: "first", widthPx: nil, heightPx: nil, inlineBytes: nil),
            (imageURL: "https://img.example/slot1-b.png", downloadURL: nil, hasError: false, isPending: false, prompt: "second", widthPx: nil, heightPx: nil, inlineBytes: nil),
        ])
        let poll1 = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m", text: "", chatUUID: "c", messageTree: pendingThenReady
        ))
        let poll2 = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m", text: "", chatUUID: "c", messageTree: bothReady
        ))
        XCTAssertEqual(poll1.generatedImages.count, 1)
        XCTAssertEqual(poll1.generatedImages[0].localSlotKey, "f19.f21:0:1")
        XCTAssertEqual(poll2.generatedImages.count, 2)
        XCTAssertEqual(poll2.generatedImages[0].localSlotKey, "f19.f21:0:0")
        XCTAssertEqual(poll2.generatedImages[1].localSlotKey, "f19.f21:0:1")

        let stamped1 = DecodedMediaSupport.stampSlotKeys(poll1.generatedImages, pk: 418)
        let stamped2 = DecodedMediaSupport.stampSlotKeys(poll2.generatedImages, pk: 418)
        XCTAssertEqual(stamped1[0].slotKey, "slot:pk418:f19.f21:0:1")
        XCTAssertEqual(stamped2[1].slotKey, "slot:pk418:f19.f21:0:1")

        let engine = TurnEngine(thoughtPrefix: "thought-ooo", dbSettle: 0, dbCompleteSettle: 0)
        var sample = TurnObservation(markdown: "", stopVisible: true, byteSize: 1, replyFromDB: true, dbCompletion: .streaming)
        sample.generatedImages = stamped1
        let out1 = engine.process(TurnEngineInput(observation: sample, obsSeq: 1, now: 1))
        let keys1 = out1.events.compactMap { event -> String? in
            if case .imageGenerated(let image, _) = event { return image.dedupKey }
            return nil
        }
        XCTAssertEqual(keys1, ["slot:pk418:f19.f21:0:1"])
        sample.generatedImages = stamped2
        sample.stopVisible = false
        sample.dbCompletion = .complete
        let out2 = engine.process(TurnEngineInput(observation: sample, obsSeq: 2, now: 2))
        let keys2 = out2.events.compactMap { event -> String? in
            if case .imageGenerated(let image, _) = event { return image.dedupKey }
            return nil
        }
        XCTAssertEqual(keys2, ["slot:pk418:f19.f21:0:0"])
    }

    func testDistinctImagesEmitWhenBytesDiffer() throws {
        let pngA = Self.tinyPNG()
        var pngB = Self.tinyPNG()
        pngB.append(0x00)
        let sameRow = DecodedMediaSupport.stampSlotKeys([
            DecodedGeneratedImage(
                dedupKey: "url:a",
                url: "https://img.example/a.png",
                mimeType: "image/png",
                data: pngA,
                altText: "a",
                blockSource: "f19.f21",
                localSlotKey: "f19.f21:0:0",
                blockOrdinal: 0,
                itemIndex: 0
            ),
            DecodedGeneratedImage(
                dedupKey: "url:b",
                url: "https://img.example/b.png",
                mimeType: "image/png",
                data: pngB,
                altText: "b",
                blockSource: "f19.f21",
                localSlotKey: "f19.f21:0:1",
                blockOrdinal: 0,
                itemIndex: 1
            ),
        ], pk: 10)
        let engine = TurnEngine(thoughtPrefix: "thought-distinct", dbSettle: 0, dbCompleteSettle: 0)
        var sample = TurnObservation(markdown: "", stopVisible: false, byteSize: 1, replyFromDB: true, dbCompletion: .complete)
        sample.generatedImages = sameRow
        let out = engine.process(TurnEngineInput(observation: sample, obsSeq: 1, now: 1))
        XCTAssertEqual(out.events.filter { if case .imageGenerated = $0 { return true }; return false }.count, 2)

        let mediaDir = FileManager.default.temporaryDirectory.appendingPathComponent("gta-distinct-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: mediaDir) }
        let t3 = T3CodeTurnPresenter(turnTag: "distinct", mediaDirectory: mediaDir)
        let presented = t3.present(out.events, obsSeq: 1)
        let files = presented.events.filter { event in
            if case .image(_, _, _, let mode, _, _, _, _) = event { return mode == "markdown_file" }
            return false
        }
        XCTAssertEqual(files.count, 2)
        XCTAssertFalse(presented.decisions.contains { $0.reason == "duplicate_image_content" })

        let rowA = DecodedMediaSupport.stampSlotKeys([
            DecodedGeneratedImage(
                dedupKey: "url:row-a",
                url: "https://img.example/row-a.png",
                mimeType: "image/png",
                data: pngA,
                blockSource: "f19.f21",
                localSlotKey: "f19.f21:0:0",
                blockOrdinal: 0,
                itemIndex: 0
            )
        ], pk: 10)
        let rowB = DecodedMediaSupport.stampSlotKeys([
            DecodedGeneratedImage(
                dedupKey: "url:row-b",
                url: "https://img.example/row-b.png",
                mimeType: "image/png",
                data: pngB,
                blockSource: "f19.f21",
                localSlotKey: "f19.f21:0:0",
                blockOrdinal: 0,
                itemIndex: 0
            )
        ], pk: 11)
        XCTAssertEqual(rowA[0].slotKey, "slot:pk10:f19.f21:0:0")
        XCTAssertEqual(rowB[0].slotKey, "slot:pk11:f19.f21:0:0")
        let engine2 = TurnEngine(thoughtPrefix: "thought-rows", dbSettle: 0, dbCompleteSettle: 0)
        sample.generatedImages = rowA + rowB
        let outRows = engine2.process(TurnEngineInput(observation: sample, obsSeq: 1, now: 1))
        XCTAssertEqual(outRows.events.filter { if case .imageGenerated = $0 { return true }; return false }.count, 2)
    }

    func testContentHashDedupDropsDuplicateImageContent() throws {
        let png = Self.tinyPNG()
        let first = DecodedGeneratedImage(
            dedupKey: "slot:pk418:f19.f21:0:0",
            url: "https://img.example/one.png",
            mimeType: "image/png",
            data: png,
            altText: "cube",
            blockSource: "f19.f21",
            slotKey: "slot:pk418:f19.f21:0:0"
        )
        let second = DecodedGeneratedImage(
            dedupKey: "slot:pk418:f19.f2:0:0",
            url: "https://img.example/two.png",
            mimeType: "image/png",
            data: png,
            altText: "cube",
            blockSource: "f19.f2",
            slotKey: "slot:pk418:f19.f2:0:0"
        )
        let mediaDir = FileManager.default.temporaryDirectory.appendingPathComponent("gta-dup-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: mediaDir) }

        let t3 = T3CodeTurnPresenter(turnTag: "dup-t3", mediaDirectory: mediaDir)
        let t3First = t3.present([.imageGenerated(image: first, obsSeq: 1)], obsSeq: 1)
        XCTAssertTrue(t3First.events.contains {
            if case .image(_, _, _, let mode, _, _, _, _) = $0 { return mode == "markdown_file" }
            return false
        })
        let t3Second = t3.present([.imageGenerated(image: second, obsSeq: 2)], obsSeq: 2)
        XCTAssertTrue(t3Second.events.isEmpty)
        XCTAssertTrue(t3Second.decisions.contains {
            $0.action == .drop && $0.reason == "duplicate_image_content" && $0.source == .image
                && $0.imageKey == second.dedupKey
        })

        let generic = GenericTurnPresenter(turnTag: "dup-g")
        let gFirst = generic.present([.imageGenerated(image: first, obsSeq: 1)], obsSeq: 1)
        XCTAssertTrue(gFirst.events.contains {
            if case .image(_, _, _, let mode, _, _, _, _) = $0 { return mode == "acp_image_block" }
            return false
        })
        let gSecond = generic.present([.imageGenerated(image: second, obsSeq: 2)], obsSeq: 2)
        XCTAssertTrue(gSecond.events.isEmpty)
        XCTAssertTrue(gSecond.decisions.contains {
            $0.action == .drop && $0.reason == "duplicate_image_content" && $0.source == .image
                && $0.imageKey == second.dedupKey
        })
    }

    func testPossibleCopyNeverRepressesOnComplete() throws {
        let png = Self.tinyPNG()
        let image = DecodedGeneratedImage(
            dedupKey: "slot:pk418:f19.f21:0:0",
            url: "https://img.example/retry.png",
            altText: "cube",
            blockSource: "f19.f21",
            slotKey: "slot:pk418:f19.f21:0:0"
        )
        let root = try makeImageTurnTempDir("img-export-retry")
        defer { try? FileManager.default.removeItem(at: root) }
        GeneratedImageMediaStore.directoryOverride = root.appendingPathComponent("media").path
        defer { GeneratedImageMediaStore.directoryOverride = nil }
        let driver = PhasedImageExportDriver(
            image: image,
            phases: [.miss, .png(png, card: "tab_stop_rich_image_card_0")],
            completeAfterExports: 1
        )
        let result = try runImageTurn(root: root, prompt: "draw-retry", driver: driver, t3: true)
        XCTAssertTrue(result.finished, result.log)
        XCTAssertTrue(result.log.contains("image_export result=miss"), result.log)
        XCTAssertTrue(result.log.contains("deferred=true"), result.log)
        XCTAssertFalse(result.log.contains("image_export result=ok"), result.log)
        XCTAssertTrue(result.log.contains("result=already_attempted"), result.log)
        XCTAssertFalse(result.log.contains("renderMode=markdown_file"), result.log)
        XCTAssertTrue(result.log.contains("renderMode=markdown_url"), result.log)
        XCTAssertTrue(result.emitted.contains("https://img.example/retry.png"), result.emitted)
        XCTAssertEqual(driver.exportCalls, 1)
    }

    func testMidTurnAXMissFallsBackOnceAtFinish() throws {
        let image = DecodedGeneratedImage(
            dedupKey: "slot:pk418:f19.f21:0:0",
            url: "https://img.example/fallback-once.png",
            altText: "cube",
            blockSource: "f19.f21",
            slotKey: "slot:pk418:f19.f21:0:0"
        )
        let root = try makeImageTurnTempDir("img-export-fallback-once")
        defer { try? FileManager.default.removeItem(at: root) }
        let driver = PhasedImageExportDriver(
            image: image,
            phases: [.miss, .miss],
            completeAfterExports: 1
        )
        let result = try runImageTurn(root: root, prompt: "draw-fallback-once", driver: driver, t3: true)
        XCTAssertTrue(result.finished, result.log)
        XCTAssertEqual(result.log.components(separatedBy: "renderMode=markdown_url").count - 1, 1, result.log)
        XCTAssertFalse(result.log.contains("renderMode=markdown_file"), result.log)
        XCTAssertTrue(result.emitted.contains("https://img.example/fallback-once.png"), result.emitted)
        XCTAssertEqual(driver.exportCalls, 1)
    }

    func testMidTurnAXMissCancelledEmitsNoImages() throws {
        let image = DecodedGeneratedImage(
            dedupKey: "slot:pk418:f19.f21:0:0",
            url: "https://img.example/cancel-pending.png",
            altText: "cube",
            blockSource: "f19.f21",
            slotKey: "slot:pk418:f19.f21:0:0"
        )
        let root = try makeImageTurnTempDir("img-export-cancel-pending")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("home/scratch"),
            withIntermediateDirectories: true
        )
        let driver = PhasedImageExportDriver(
            image: image,
            phases: [.miss],
            completeAfterExports: 99,
            stayStreaming: true
        )
        let env = [
            "T3CODE_HOME": root.appendingPathComponent("home").path,
            "GEMINI_TASK_ACP_LOG_DIR": root.path,
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
            "GEMINI_TASK_ACP_TURN_TIMEOUT": "8",
        ]
        withEnvironment(env) {
            let transport = RecordingTransport()
            let server = AcpSessionServer(
                driver: driver,
                sessions: SessionStore(directory: root.appendingPathComponent("state"), environment: [:]),
                mock: false,
                transport: transport
            )
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1, "clientInfo": ["name": "T3 Code"]]])
            server.handle([
                "jsonrpc": "2.0", "id": 2, "method": "session/new",
                "params": ["cwd": root.appendingPathComponent("home/scratch").path, "mcpServers": []],
            ])
            let sessionId = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
            DispatchQueue.global().async {
                server.handle([
                    "jsonrpc": "2.0", "id": 3, "method": "session/prompt",
                    "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "draw-cancel-pending"]]],
                ])
            }
            let deadline = Date().addingTimeInterval(4)
            while driver.exportCalls == 0 && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
            XCTAssertGreaterThan(driver.exportCalls, 0)
            server.handle(["jsonrpc": "2.0", "method": "session/cancel", "params": ["sessionId": sessionId]])
            XCTAssertTrue(transport.waitForResponse(id: 3, timeout: 8) != nil)
            let emitted = transport.recordedMessageText()
            XCTAssertFalse(emitted.contains("https://img.example/cancel-pending.png"), emitted)
            XCTAssertFalse(emitted.contains("file://"), emitted)
            let imageChunks = transport.recordedUpdates().filter { item in
                let params = item["params"] as? [String: Any]
                let update = params?["update"] as? [String: Any]
                let content = update?["content"] as? [String: Any]
                let text = content?["text"] as? String ?? ""
                return text.contains("![") || (content?["type"] as? String) == "image"
            }
            XCTAssertTrue(imageChunks.isEmpty, "\(imageChunks)")
        }
    }

    func testSlotShortKeysStayUntruncatedAndPresenterEmitsImageKey() throws {
        let slot0 = DecodedGeneratedImage(
            dedupKey: "slot:pk418:f19.f21:0:0",
            url: "https://img.example/a.png",
            mimeType: "image/png",
            data: Self.tinyPNG(),
            blockSource: "f19.f21",
            slotKey: "slot:pk418:f19.f21:0:0"
        )
        var pngB = Self.tinyPNG()
        pngB.append(0x01)
        let slot1 = DecodedGeneratedImage(
            dedupKey: "slot:pk418:f19.f21:0:1",
            url: "https://img.example/b.png",
            mimeType: "image/png",
            data: pngB,
            blockSource: "f19.f21",
            slotKey: "slot:pk418:f19.f21:0:1"
        )
        XCTAssertEqual(slot0.shortKey, "slot:pk418:f19.f21:0:0")
        XCTAssertEqual(slot1.shortKey, "slot:pk418:f19.f21:0:1")
        XCTAssertTrue(slot0.shortKey != slot1.shortKey)

        let presenter = GenericTurnPresenter(turnTag: "slot-key")
        let presented = presenter.present([
            .imageGenerated(image: slot0, obsSeq: 2),
            .imageGenerated(image: slot1, obsSeq: 2),
        ], obsSeq: 2)
        XCTAssertEqual(
            presented.decisions.filter { $0.action == .emit && $0.stream == .image }.map(\.imageKey),
            ["slot:pk418:f19.f21:0:0", "slot:pk418:f19.f21:0:1"]
        )

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("slot-key-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let log = TurnLog(environment: [:], directory: root.path)
        log.begin(sessionId: "s", chatUUID: "c", prompt: "p", turnId: "slot1", replySource: "db", dbSettle: 0, dbCompleteSettle: 0)
        log.layer(
            "engine",
            turnId: "slot1",
            obsSeq: 2,
            event: "image",
            fields: "imageKey=\(slot0.shortKey) mimeType=image/png byteSize=\(slot0.byteSize) images=2 block=f19.f21"
        )
        let logText = try String(contentsOfFile: log.path, encoding: .utf8)
        XCTAssertTrue(logText.contains("slot:pk418:f19.f21:0:0"), logText)

        let trace = TurnTrace(logDir: root.path, env: ["GEMINI_TASK_ACP_TRACE_CONTENT": "1"])
        trace.begin(sessionId: "s", chatUUID: "c", prompt: "p", turnId: "slot1", clientAdapter: "generic")
        if let emit = presented.decisions.first(where: { $0.action == .emit && $0.stream == .image }) {
            trace.recordPresenterDecision(emit, client: "generic")
        }
        let traceText = try String(contentsOf: root.appendingPathComponent("last-trace.jsonl"), encoding: .utf8)
        XCTAssertTrue(traceText.contains("slot:pk418:f19.f21:0:0"), traceText)
    }

    func testUnscopedURLDoesNotSuppressVerifiedSlot() {
        let url = "https://img.example/cross-poll.png"
        let urlKey = DecodedMediaSupport.urlDedupKey(url)
        let referenced = DecodedGeneratedImage(
            dedupKey: urlKey,
            url: url,
            altText: "cube",
            blockSource: "f19.f2",
            urlKey: urlKey
        )
        let generation = DecodedGeneratedImage(
            dedupKey: "slot:pk418:f19.f21:0:0",
            url: url,
            altText: "cube",
            blockSource: "f19.f21",
            urlKey: urlKey,
            slotKey: "slot:pk418:f19.f21:0:0"
        )
        let engine = TurnEngine(thoughtPrefix: "thought-cross", dbSettle: 0, dbCompleteSettle: 0)
        var sample = TurnObservation(markdown: "", stopVisible: true, byteSize: 1, replyFromDB: true, dbCompletion: .streaming)
        var other = generation
        other.slotKey = "slot:pk419:f19.f21:0:0"
        other.dedupKey = other.slotKey!
        XCTAssertEqual(DecodedMediaSupport.mergeImages([generation], [other]).count, 2)
        let distinct = TurnEngine(thoughtPrefix: "distinct", dbSettle: 0, dbCompleteSettle: 0)
        sample.generatedImages = [generation, other]
        let pair = distinct.process(TurnEngineInput(observation: sample, obsSeq: 1, now: 1))
        XCTAssertEqual(pair.events.filter { if case .imageGenerated = $0 { return true }; return false }.count, 2)
        sample.generatedImages = [referenced]
        let first = engine.process(TurnEngineInput(observation: sample, obsSeq: 1, now: 1))
        XCTAssertEqual(first.events.filter { if case .imageGenerated = $0 { return true }; return false }.count, 1)
        sample.generatedImages = [generation]
        sample.dbCompletion = .complete
        let second = engine.process(TurnEngineInput(observation: sample, obsSeq: 2, now: 2))
        XCTAssertEqual(second.events.filter { if case .imageGenerated = $0 { return true }; return false }.count, 1)
    }

    func testSharedURLSlotsAndRecoveredAddress() throws {
        let url = "https://img.example/shared.png"
        let tree = ChatMessageProto.encodeImageGenerationBlockForTesting(images: [
            (imageURL: url, downloadURL: nil, hasError: false, isPending: false, prompt: "one", widthPx: nil, heightPx: nil, inlineBytes: Self.tinyPNG()),
            (imageURL: url, downloadURL: nil, hasError: false, isPending: false, prompt: "two", widthPx: nil, heightPx: nil, inlineBytes: Self.tinyJPEG()),
        ])
        let decoded = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m", text: "", chatUUID: "c", messageTree: tree
        ))
        XCTAssertEqual(decoded.generatedImages.map(\.localSlotKey), ["f19.f21:0:0", "f19.f21:0:1"])
        XCTAssertEqual(decoded.generatedImages.map(\.data), [Self.tinyPNG(), Self.tinyJPEG()])
        for t3 in [false, true] {
            let root = try makeImageTurnTempDir("shared-url")
            defer { try? FileManager.default.removeItem(at: root) }
            GeneratedImageMediaStore.directoryOverride = root.appendingPathComponent("media").path
            defer { GeneratedImageMediaStore.directoryOverride = nil }
            let driver = ImageExportTurnDriver(images: decoded.generatedImages, export: .miss)
            driver.supportsAXImageExport = false
            driver.missFirstAddress = true
            let result = try runImageTurn(root: root, prompt: "two", driver: driver, t3: t3)
            XCTAssertTrue(result.finished, result.log)
            XCTAssertTrue(driver.exportCalls.isEmpty)
            XCTAssertTrue(result.log.contains("result=no_address"))
            if t3 {
                XCTAssertEqual(result.log.components(separatedBy: "renderMode=markdown_file").count - 1, 2)
            } else {
                XCTAssertEqual(result.imageBlocks.count, 2)
            }
        }
    }

    func testRepeatedF19TreesGetDistinctBlockOrdinals() throws {
        let treeA = ChatMessageProto.encodeImageGenerationBlockForTesting(images: [
            (imageURL: "https://img.example/tree-a.png", downloadURL: nil, hasError: false, isPending: false, prompt: "a", widthPx: nil, heightPx: nil, inlineBytes: nil),
        ])
        let treeB = ChatMessageProto.encodeImageGenerationBlockForTesting(images: [
            (imageURL: "https://img.example/tree-b.png", downloadURL: nil, hasError: false, isPending: false, prompt: "b", widthPx: nil, heightPx: nil, inlineBytes: nil),
        ])
        var payload = ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "",
            chatUUID: "c",
            messageTree: treeA
        )
        ProtobufWireWriter.appendBytes(19, treeB, to: &payload)
        let decoded = try ChatMessageProto.decode(payload)
        XCTAssertEqual(decoded.generatedImages.count, 2)
        XCTAssertEqual(decoded.generatedImages[0].localSlotKey, "f19.f21:0:0")
        XCTAssertEqual(decoded.generatedImages[1].localSlotKey, "f19.f21:1:0")

        let stamped = DecodedMediaSupport.stampSlotKeys(decoded.generatedImages, pk: 418)
        XCTAssertEqual(stamped[0].slotKey, "slot:pk418:f19.f21:0:0")
        XCTAssertEqual(stamped[1].slotKey, "slot:pk418:f19.f21:1:0")
        let engine = TurnEngine(thoughtPrefix: "thought-dual-tree", dbSettle: 0, dbCompleteSettle: 0)
        var sample = TurnObservation(markdown: "", stopVisible: false, byteSize: 1, replyFromDB: true, dbCompletion: .complete)
        sample.generatedImages = stamped
        let out = engine.process(TurnEngineInput(observation: sample, obsSeq: 1, now: 1))
        let keys = out.events.compactMap { event -> String? in
            if case .imageGenerated(let image, _) = event { return image.dedupKey }
            return nil
        }
        XCTAssertEqual(keys.count, 2)
        XCTAssertEqual(Set(keys), Set(stamped.map(\.dedupKey)))
    }

    func testDeferredFallbackReportsAttemptOnce() throws {
        let png = Self.tinyPNG()
        let image = DecodedGeneratedImage(
            dedupKey: "slot:pk418:f19.f21:0:0",
            url: "https://img.example/deferred-retry.png",
            altText: "cube",
            blockSource: "f19.f21",
            slotKey: "slot:pk418:f19.f21:0:0"
        )
        let root = try makeImageTurnTempDir("img-deferred-retry")
        defer { try? FileManager.default.removeItem(at: root) }
        GeneratedImageMediaStore.directoryOverride = root.appendingPathComponent("media").path
        defer { GeneratedImageMediaStore.directoryOverride = nil }
        let driver = PhasedImageExportDriver(
            image: image,
            phases: [.miss, .png(png, card: "tab_stop_rich_image_card_0")],
            completeAfterExports: 1
        )
        let result = try runImageTurn(root: root, prompt: "draw-deferred-retry", driver: driver, t3: true)
        XCTAssertTrue(result.log.contains("image_export result=miss"), result.log)
        XCTAssertTrue(result.log.contains("deferred=true"), result.log)
        XCTAssertFalse(result.log.contains("image_export result=ok"), result.log)
        XCTAssertTrue(result.log.contains("result=already_attempted"), result.log)
        XCTAssertTrue(result.log.contains("imageKey=slot:pk418:f19.f21:0:0"), result.log)
    }

    func testTerminalFailureFlushesDeferredImageOnce() throws {
        let image = DecodedGeneratedImage(
            dedupKey: "slot:pk418:f19.f21:0:0",
            url: "https://img.example/failed-flush.png",
            altText: "cube",
            blockSource: "f19.f21",
            slotKey: "slot:pk418:f19.f21:0:0"
        )
        let root = try makeImageTurnTempDir("img-failed-flush")
        defer { try? FileManager.default.removeItem(at: root) }
        let driver = FailedThenFallbackImageDriver(image: image)
        let result = try runImageTurn(
            root: root,
            prompt: "draw-failed-flush",
            driver: driver,
            t3: true,
            environmentOverrides: ["GEMINI_TASK_ACP_ERROR_GRACE": "0"]
        )
        XCTAssertFalse(result.log.contains("image_export result=ok"), result.log)
        XCTAssertEqual(result.log.components(separatedBy: "renderMode=markdown_url").count - 1, 1, result.log)
        XCTAssertTrue(result.emitted.contains("https://img.example/failed-flush.png"), result.emitted)
        XCTAssertTrue(result.log.contains("phase_change from=streaming to=failed"), result.log)
    }

    func testT3DuplicateImageDropDoesNotMarkAnswerStarted() {
        let png = Self.tinyPNG()
        let seeded = DecodedGeneratedImage(
            dedupKey: "slot:pk418:f19.f21:0:0",
            url: "https://img.example/one.png",
            mimeType: "image/png",
            data: png,
            blockSource: "f19.f21",
            slotKey: "slot:pk418:f19.f21:0:0"
        )
        let duplicateOnly = DecodedGeneratedImage(
            dedupKey: "slot:pk418:f19.f21:0:1",
            url: "https://img.example/two.png",
            mimeType: "image/png",
            data: png,
            blockSource: "f19.f21",
            slotKey: "slot:pk418:f19.f21:0:1"
        )
        let mediaDir = FileManager.default.temporaryDirectory.appendingPathComponent("gta-ans-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: mediaDir) }
        let t3 = T3CodeTurnPresenter(turnTag: "ans-order", mediaDirectory: mediaDir)
        t3.rememberEmittedImageContent(seeded)
        let dropped = t3.present([.imageGenerated(image: duplicateOnly, obsSeq: 1)], obsSeq: 1)
        XCTAssertTrue(dropped.decisions.contains { $0.reason == "duplicate_image_content" })
        XCTAssertTrue(dropped.events.isEmpty)
        let late = t3.present([.thoughtDelta(line: "Still planning", isAppend: false)], obsSeq: 2)
        XCTAssertFalse(late.decisions.contains { $0.reason == "late_thought_after_answer" })
        XCTAssertTrue(late.events.contains { if case .thought = $0 { return true }; return false })
    }

    func testImageExportSourceDisablesUnverifiedClipboardCopy() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+ImageExport.swift"),
            encoding: .utf8
        )
        let forbidden = [
            "activatePIDHandler",
            ".activate(",
            "frontmostApplication",
            "FocusGuard",
            "needsActivationRetry",
            "geminiWasActive",
            "inactivePasteboardWaitSeconds",
            "postActivatePasteboardWaitSeconds",
            "copyImageInPureBackground",
            "copyImageFromCard",
            "AXUIElementPerformAction",
            "db_conv_idx",
        ]
        for token in forbidden {
            XCTAssertFalse(source.contains(token), "ImageExport contains \(token)")
        }
        XCTAssertFalse(source.contains("exportGeneratedImageImpl"))
        XCTAssertTrue(source.contains("selectCardByDBAddress"), source)
    }

    func testImageExportSourceDropsFrameAndFuzzyGuesses() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+ImageExport.swift"),
            encoding: .utf8
        )
        XCTAssertFalse(source.contains("sortCardsByFrameMaxY"), source)
        XCTAssertFalse(source.contains("fuzzyMatchStrength"), source)
        XCTAssertFalse(source.contains("static func selectCard("), source)
        XCTAssertTrue(source.contains("selectCardByDBAddress"), source)
        XCTAssertFalse(source.contains("focusImpl"), "image export must fail closed instead of switching chats")
    }

    func testSelectCardByDBAddressFailsOnConversationIndexMismatch() {
        let card0 = ImageExportSupport.ImageCardCandidate(
            identifier: "tab_stop_rich_image_card_0",
            description: "only card",
            parentHeader: "turn1",
            frame: nil,
            hasCopyImageAction: true,
            conversationIndex: 0
        )
        let address = DBImageAddress(
            chatUUID: "c",
            messagePK: 1,
            messageUUID: "m",
            messageIndex: 0,
            assistantTurnOrdinal: 0,
            totalAssistantTurnsInChat: 1,
            imageIndexInMessage: 0,
            messageImageCount: 1,
            conversationImageIndex: 1,
            totalConversationImages: 2
        )
        XCTAssertNil(
            ImageExportSupport.selectCardByDBAddress(
                address: address,
                assistantRows: [ImageExportSupport.AssistantImageRow(cards: [card0])],
                allCardsInChat: [card0],
                minConversationImageIndex: 0
            )
        )
    }

    func testCopyResponseLabelsRecognizeChineseAndIdentifier() {
        XCTAssertTrue(GeminiUICatalog.isCopyResponseLabel("复制回答"))
        XCTAssertTrue(GeminiUICatalog.isCopyResponseLabel("Copy response"))
    }

    func testDisambiguateCardIdentifierAcrossRows() {
        var seen: Set<String> = []
        let first = ImageExportSupport.disambiguateCardIdentifier("", index: 0, seen: &seen)
        let second = ImageExportSupport.disambiguateCardIdentifier("", index: 1, seen: &seen)
        XCTAssertTrue(first != second)
    }

    func testMergeImagesRespectsStructuralIdentity() {
        let generation = DecodedGeneratedImage(
            dedupKey: "url:shared",
            url: "https://img.example/shared.png",
            altText: "prompt alt",
            blockSource: "f19.f21",
            urlKey: "url:shared",
            localSlotKey: "f19.f21:0:0"
        )
        let referenced = DecodedGeneratedImage(
            dedupKey: "url:shared",
            url: "https://img.example/shared.png",
            altText: nil,
            widthPx: 640,
            blockSource: "f19.f2",
            urlKey: "url:shared",
            localSlotKey: "f19.f2:0:0"
        )
        let merged = DecodedMediaSupport.mergeImages([referenced], [generation])
        XCTAssertEqual(merged.map(\.localSlotKey), ["f19.f2:0:0", "f19.f21:0:0"])
        XCTAssertEqual(merged.last?.altText, "prompt alt")
        XCTAssertNil(merged.last?.widthPx)

        let later = DecodedGeneratedImage(
            dedupKey: "slot:pk1:f19.f21:0:0",
            url: "https://img.example/rotated.png",
            altText: nil,
            blockSource: "f19.f21",
            slotKey: "slot:pk1:f19.f21:0:0"
        )
        var first = generation
        first.dedupKey = "slot:pk1:f19.f21:0:0"
        first.slotKey = first.dedupKey
        let kept = DecodedMediaSupport.mergeImages([first], [later])
        XCTAssertEqual(kept.count, 1)
        XCTAssertEqual(kept[0].altText, "prompt alt")
        XCTAssertEqual(kept[0].url, "https://img.example/shared.png")
    }

    func testRowCacheRefreshesIncompleteInlineImageAcrossOptUpdates() throws {
        let partial = Data(Self.tinyPNG().prefix(12))
        let complete = Self.tinyPNG()
        let slot = "slot:pk418:f19.f21:0:0"
        let safeURL = "https://img.example/recovered.png"

        func makeRow(opt: Int, image: DecodedGeneratedImage) -> CachedDecodedRow {
            CachedDecodedRow(
                chatUUID: "c_imgexport",
                pk: 418,
                opt: opt,
                messageIndex: 1,
                byteSize: 7,
                hasTaskArtifacts: false,
                text: "caption",
                normalizedText: "caption",
                activityBlockCount: 0,
                thoughtField19Count: 0,
                thoughtField21Count: 0,
                topLevelVarints: [:],
                keyVersion: 1,
                cipherBytes: 0,
                plainBytes: 0,
                thoughtLines: [],
                completionSignal: .complete,
                completenessLabel: "complete",
                segmentLabel: "text",
                wasStopped: false,
                abortReasonLabel: "none",
                deliveryStatusLabel: "ok",
                deliveryStatusCode: nil,
                hasDeliveryFailure: false,
                deliveryFailureRetryable: false,
                hasNonUserAbort: false,
                waitingForUser: false,
                hasToolConsentBlock: false,
                hasElicitationsBlock: false,
                goalStatusLabel: "unspecified",
                modelName: "Neon",
                generatedImages: [image]
            )
        }

        enum Outcome { case completePNG, urlFallback, stillIncomplete }
        for outcome in [Outcome.completePNG, .urlFallback, .stillIncomplete] {
            let cache = ChatDecryptRowCache(maxCachedRows: 8)
            cache.invalidateIfStoreChanged(generation: 1)
            let frame1Image = DecodedGeneratedImage(
                dedupKey: slot, url: nil, mimeType: "image/png", data: partial,
                altText: "alt", blockSource: "f19.f21", localSlotKey: "f19.f21:0:0", slotKey: slot
            )
            let frame1 = makeRow(opt: 1, image: cache.preserveFirstSeenImageMetadata(pk: 418, images: [frame1Image])[0])
            cache.store(frame1, generation: 1)
            XCTAssertNotNil(cache.row(pk: 418, opt: 1, expectedGeneration: 1))
            XCTAssertNil(cache.row(pk: 418, opt: 2, expectedGeneration: 1))

            let incoming2: DecodedGeneratedImage = {
                switch outcome {
                case .completePNG:
                    return DecodedGeneratedImage(
                        dedupKey: slot, url: nil, mimeType: "image/png", data: complete,
                        altText: nil, blockSource: "f19.f21", localSlotKey: "f19.f21:0:0", slotKey: slot
                    )
                case .urlFallback:
                    return DecodedGeneratedImage(
                        dedupKey: slot, url: safeURL, mimeType: nil, data: nil,
                        altText: nil, blockSource: "f19.f21", urlKey: "url:recovered",
                        localSlotKey: "f19.f21:0:0", slotKey: slot
                    )
                case .stillIncomplete:
                    return frame1Image
                }
            }()
            let mergedImages = cache.preserveFirstSeenImageMetadata(pk: 418, images: [incoming2])
            let frame2 = makeRow(opt: 2, image: mergedImages[0])
            cache.store(frame2, generation: 1)
            let cached2 = cache.row(pk: 418, opt: 2, expectedGeneration: 1)
            XCTAssertEqual(cached2?.generatedImages.count, 1)
            if outcome == .completePNG {
                XCTAssertEqual(cached2?.generatedImages[0].data, complete)
                XCTAssertEqual(cached2?.generatedImages[0].altText, "alt")
            } else if outcome == .urlFallback {
                XCTAssertEqual(cached2?.generatedImages[0].url, safeURL)
            } else {
                XCTAssertEqual(cached2?.generatedImages[0].data, partial)
            }

            let root = try makeImageTurnTempDir("rowcache-e2e")
            defer { try? FileManager.default.removeItem(at: root) }
            GeneratedImageMediaStore.directoryOverride = root.appendingPathComponent("media").path
            defer { GeneratedImageMediaStore.directoryOverride = nil }
            let driver = ImageExportTurnDriver(images: frame1.generatedImages, export: .miss)
            driver.supportsAXImageExport = false
            driver.bodyText = "caption"
            driver.imageFrames = [frame1.generatedImages, cached2?.generatedImages ?? []]
            let result = try runImageTurn(root: root, prompt: "make image", driver: driver, t3: false)
            XCTAssertTrue(driver.exportCalls.isEmpty)
            switch outcome {
            case .completePNG:
                XCTAssertTrue(result.finished, result.log)
                XCTAssertEqual(result.imageBlocks.count, 1)
                XCTAssertNil(result.errorCode)
            case .urlFallback:
                XCTAssertTrue(result.finished, result.log)
                XCTAssertEqual(result.imageBlocks.count, 0)
                XCTAssertTrue(result.emitted.contains(safeURL), result.emitted)
                XCTAssertNil(result.errorCode)
            case .stillIncomplete:
                XCTAssertFalse(result.finished)
                XCTAssertEqual(result.errorCode, "IMAGE_UNAVAILABLE", result.log)
                XCTAssertEqual(result.imageBlocks.count, 0)
            }
        }
    }

    private struct ImageTurnResult {
        var finished: Bool
        var emitted: String
        var log: String
        var imageBlocks: [[String: Any]]
        var errorCode: String? = nil
    }

    private func runImageTurn(
        root: URL,
        prompt: String,
        driver: AgentDriver,
        t3: Bool,
        environmentOverrides: [String: String] = [:]
    ) throws -> ImageTurnResult {
        let cwd = root.appendingPathComponent("home/scratch/img")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        var result = ImageTurnResult(finished: false, emitted: "", log: "", imageBlocks: [])
        var env = [
            "T3CODE_HOME": root.appendingPathComponent("home").path,
            "GEMINI_TASK_ACP_LOG_DIR": root.path,
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
            "GEMINI_TASK_ACP_TURN_TIMEOUT": "8",
        ]
        for (key, value) in environmentOverrides {
            env[key] = value
        }
        withEnvironment(env) {
            let transport = RecordingTransport()
            let server = AcpSessionServer(
                driver: driver,
                sessions: SessionStore(directory: root.appendingPathComponent("state"), environment: [:]),
                mock: false,
                transport: transport
            )
            var initParams: [String: Any] = ["protocolVersion": 1]
            if t3 {
                initParams["clientInfo"] = ["name": "T3 Code"]
            } else {
                initParams["clientInfo"] = ["name": "zed", "title": "Zed"]
            }
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": initParams])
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
                "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": prompt]]],
            ])
            let finished = transport.waitForResponse(id: 3, timeout: 8)
            result.finished = finished != nil && finished?["error"] == nil
            result.errorCode = ((finished?["error"] as? [String: Any])?["data"] as? [String: Any])?["code"] as? String
            result.emitted = transport.recordedMessageText()
            result.log = (try? String(contentsOfFile: root.appendingPathComponent("last-turn.log").path, encoding: .utf8)) ?? ""
            result.imageBlocks = transport.recordedUpdates().compactMap { item in
                let params = item["params"] as? [String: Any]
                let update = params?["update"] as? [String: Any]
                return update?["content"] as? [String: Any]
            }.filter { ($0["type"] as? String) == "image" }
        }
        return result
    }

    private func makeImageTurnTempDir(_ name: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    static func tinyPNG() -> Data {
        Data([
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
            0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
            0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
            0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53,
            0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41,
            0x54, 0x08, 0xD7, 0x63, 0xF8, 0xCF, 0xC0, 0x00,
            0x00, 0x00, 0x03, 0x00, 0x01, 0x18, 0xDD, 0x8D,
            0xB4, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E,
            0x44, 0xAE, 0x42, 0x60, 0x82,
        ])
    }

    private static func tinyJPEG() -> Data {
        Data([
            0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00, 0x01,
            0x01, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0xFF, 0xDB, 0x00, 0x43,
            0x00, 0x08, 0x06, 0x06, 0x07, 0x06, 0x05, 0x08, 0x07, 0x07, 0x07, 0x09,
            0x09, 0x08, 0x0A, 0x0C, 0x14, 0x0D, 0x0C, 0x0B, 0x0B, 0x0C, 0x19, 0x12,
            0x13, 0x0F, 0x14, 0x1D, 0x1A, 0x1F, 0x1E, 0x1D, 0x1A, 0x1C, 0x1C, 0x20,
            0x24, 0x2E, 0x27, 0x20, 0x22, 0x2C, 0x23, 0x1C, 0x1C, 0x28, 0x37, 0x29,
            0x2C, 0x30, 0x31, 0x34, 0x34, 0x34, 0x1F, 0x27, 0x39, 0x3D, 0x38, 0x32,
            0x3C, 0x2E, 0x33, 0x34, 0x32, 0xFF, 0xC0, 0x00, 0x0B, 0x08, 0x00, 0x01,
            0x00, 0x01, 0x01, 0x01, 0x11, 0x00, 0xFF, 0xC4, 0x00, 0x14, 0x00, 0x01,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x08, 0xFF, 0xC4, 0x00, 0x14, 0x10, 0x01, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0xFF, 0xDA, 0x00, 0x08, 0x01, 0x01, 0x00, 0x00, 0x3F, 0x00,
            0x7F, 0xFF, 0xD9,
        ])
    }

    private static func tinyTIFF() throws -> Data {
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 2,
            pixelsHigh: 2,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 8,
            bitsPerPixel: 32
        ) else {
            throw NSError(domain: "tinyTIFF", code: 1)
        }
        if let pixels = rep.bitmapData {
            for i in 0..<(2 * 2 * 4) {
                pixels[i] = i % 2 == 0 ? 255 : 0
            }
        }
        guard let tiff = rep.tiffRepresentation else {
            throw NSError(domain: "tinyTIFF", code: 2)
        }
        return tiff
    }
}

private enum SyntheticImageExportSupport {

    static func stubAddress(
        chatUUID: String,
        messagePK: Int64,
        imageSlotKey: String,
        totalConversationImages: Int = 1
    ) -> DBImageAddress? {
        _ = imageSlotKey
        let pk = messagePK
        let convIndex = conversationImageIndex(from: imageSlotKey)
        return DBImageAddress(
            chatUUID: chatUUID,
            messagePK: pk,
            messageUUID: "m\(pk)",
            messageIndex: 1,
            assistantTurnOrdinal: 0,
            totalAssistantTurnsInChat: 1,
            imageIndexInMessage: convIndex,
            messageImageCount: max(totalConversationImages, convIndex + 1),
            conversationImageIndex: convIndex,
            totalConversationImages: totalConversationImages
        )
    }

    private static func conversationImageIndex(from imageSlotKey: String) -> Int {
        let tail = imageSlotKey.split(separator: ":").last
        return tail.flatMap { Int($0) } ?? 0
    }
}

private final class ImageExportTurnDriver: AgentDriver {
    enum ExportMode {
        case png(Data, card: String)
        case miss
    }

    struct ExportCall {
        var excluded: Set<String>
        var cardReturned: String?
    }

    let pollInterval: TimeInterval = 0.04
    let fastPollInterval: TimeInterval = 0.04
    var supportsAXImageExport = true
    var missFirstAddress = false
    var bodyText = ""
    var imageFrames: [[DecodedGeneratedImage]]? = nil
    private let lock = NSLock()
    private var startedAt = Date()
    private let images: [DecodedGeneratedImage]
    private let export: ExportMode
    private(set) var exportCalls: [ExportCall] = []

    init(images: [DecodedGeneratedImage], export: ExportMode) {
        self.images = images.enumerated().map { index, raw in
            var image = raw
            image.localSlotKey = "f19.f21:0:\(index)"
            return DecodedMediaSupport.stampSlotKeys([image], pk: 418)[0]
        }
        self.export = export
    }

    func health() -> EnvironmentReport { EnvironmentReport() }
    func currentModelName() -> String? { "Neon" }
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        _ = mountDir
        _ = model
        _ = prompt
        lock.lock()
        startedAt = Date()
        lock.unlock()
        return existingChatUUID.isEmpty ? "c_imgexport" : existingChatUUID
    }
    func observation(chatUUID: String) -> TurnObservation {
        _ = chatUUID
        lock.lock()
        let elapsed = Date().timeIntervalSince(startedAt)
        lock.unlock()
        let streaming = elapsed < 0.12
        var sample = TurnObservation(
            markdown: bodyText,
            stopVisible: streaming,
            byteSize: max(1, bodyText.utf8.count),
            replyFromDB: true,
            dbCompletion: streaming ? .streaming : .complete
        )
        if let imageFrames, !imageFrames.isEmpty {
            sample.generatedImages = streaming ? imageFrames[0] : (imageFrames.last ?? [])
        } else {
            sample.generatedImages = images
        }
        return sample
    }
    func imageExportBaseline(chatUUID: String) -> ImageExportBaseline {
        .verifiedEmpty
    }
    func conversationImageCount(chatUUID: String, upToInclusivePK: Int64?) -> Int? {
        _ = chatUUID
        _ = upToInclusivePK
        return 0
    }
    func computeImageAddress(chatUUID: String, messagePK: Int64, imageSlotKey: String) -> DBImageAddress? {
        if missFirstAddress { missFirstAddress = false; return nil }
        return SyntheticImageExportSupport.stubAddress(
            chatUUID: chatUUID,
            messagePK: messagePK,
            imageSlotKey: imageSlotKey,
            totalConversationImages: max(images.count, 1)
        )
    }
    func exportGeneratedImage(
        chatUUID: String,
        image: DecodedGeneratedImage,
        excludedCardIdentifiers: Set<String>,
        shouldCancel: @escaping () -> Bool
    ) -> ExportedGeneratedImage? {
        exportGeneratedImage(
            chatUUID: chatUUID,
            image: image,
            excludedCardIdentifiers: excludedCardIdentifiers,
            address: nil,
            minConversationImageIndex: 0,
            shouldCancel: shouldCancel
        )
    }
    func exportGeneratedImage(
        chatUUID: String,
        image: DecodedGeneratedImage,
        excludedCardIdentifiers: Set<String>,
        address: DBImageAddress?,
        minConversationImageIndex: Int,
        shouldCancel: @escaping () -> Bool
    ) -> ExportedGeneratedImage? {
        _ = chatUUID
        _ = image
        _ = address
        _ = minConversationImageIndex
        if shouldCancel() { return nil }
        switch export {
        case .miss:
            lock.lock()
            exportCalls.append(ExportCall(excluded: excludedCardIdentifiers, cardReturned: nil))
            lock.unlock()
            return nil
        case .png(let data, let card):
            let index = excludedCardIdentifiers.count
            let identifier: String
            if card.hasPrefix("tab_stop_rich_image_card_") {
                identifier = "tab_stop_rich_image_card_\(index)"
            } else {
                identifier = card
            }
            lock.lock()
            exportCalls.append(ExportCall(excluded: excludedCardIdentifiers, cardReturned: identifier))
            lock.unlock()
            return ExportedGeneratedImage(
                data: data,
                mimeType: "image/png",
                cardIdentifier: identifier,
                widthPx: 1,
                heightPx: 1,
                elapsedMs: 4
            )
        }
    }
    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
        _ = chatUUID
        _ = expected
        _ = allow
        return .success    }
    func stopConversation(chatUUID: String) -> Bool {
        _ = chatUUID
        return true
    }
}

private final class SlowCancelImageExportDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.04
    let fastPollInterval: TimeInterval = 0.04
    var supportsAXImageExport: Bool { true }
    private let lock = NSLock()
    private var startedAt = Date()
    private let images: [DecodedGeneratedImage]
    private let payload: Data
    private(set) var exportStarted = false

    init(images: [DecodedGeneratedImage], payload: Data) {
        self.images = images.enumerated().map { index, raw in
            var image = raw
            image.localSlotKey = "f19.f21:0:\(index)"
            return DecodedMediaSupport.stampSlotKeys([image], pk: 418)[0]
        }
        self.payload = payload
    }

    func health() -> EnvironmentReport { EnvironmentReport() }
    func currentModelName() -> String? { "Neon" }
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        _ = mountDir
        _ = model
        _ = prompt
        lock.lock()
        startedAt = Date()
        lock.unlock()
        return existingChatUUID.isEmpty ? "c_slowcancel" : existingChatUUID
    }
    func observation(chatUUID: String) -> TurnObservation {
        _ = chatUUID
        lock.lock()
        let elapsed = Date().timeIntervalSince(startedAt)
        lock.unlock()
        var sample = TurnObservation(
            markdown: "",
            stopVisible: elapsed < 4.0,
            byteSize: 1,
            replyFromDB: true,
            dbCompletion: elapsed < 4.0 ? .streaming : .complete
        )
        sample.generatedImages = images
        return sample
    }
    func imageExportBaseline(chatUUID: String) -> ImageExportBaseline {
        .verifiedEmpty
    }
    func conversationImageCount(chatUUID: String, upToInclusivePK: Int64?) -> Int? {
        _ = chatUUID
        _ = upToInclusivePK
        return 0
    }
    func computeImageAddress(chatUUID: String, messagePK: Int64, imageSlotKey: String) -> DBImageAddress? {
        SyntheticImageExportSupport.stubAddress(chatUUID: chatUUID, messagePK: messagePK, imageSlotKey: imageSlotKey)
    }
    func exportGeneratedImage(
        chatUUID: String,
        image: DecodedGeneratedImage,
        excludedCardIdentifiers: Set<String>,
        shouldCancel: @escaping () -> Bool
    ) -> ExportedGeneratedImage? {
        exportGeneratedImage(
            chatUUID: chatUUID,
            image: image,
            excludedCardIdentifiers: excludedCardIdentifiers,
            address: nil,
            minConversationImageIndex: 0,
            shouldCancel: shouldCancel
        )
    }
    func exportGeneratedImage(
        chatUUID: String,
        image: DecodedGeneratedImage,
        excludedCardIdentifiers: Set<String>,
        address: DBImageAddress?,
        minConversationImageIndex: Int,
        shouldCancel: @escaping () -> Bool
    ) -> ExportedGeneratedImage? {
        _ = chatUUID
        _ = image
        _ = excludedCardIdentifiers
        _ = address
        _ = minConversationImageIndex
        lock.lock()
        exportStarted = true
        lock.unlock()
        while true {
            if shouldCancel() { return nil }
            Thread.sleep(forTimeInterval: 0.01)
        }
    }
    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
        _ = chatUUID
        _ = expected
        _ = allow
        return .success    }
    func stopConversation(chatUUID: String) -> Bool {
        _ = chatUUID
        return true
    }
}

private final class RotatingURLImageDriver: AgentDriver {
    enum ExportMode {
        case png(Data, card: String)
        case miss
    }

    let pollInterval: TimeInterval = 0.04
    let fastPollInterval: TimeInterval = 0.04
    var supportsAXImageExport: Bool { true }
    private let lock = NSLock()
    private var observationCount = 0
    private let polls: [[DecodedGeneratedImage]]
    private let export: ExportMode
    private(set) var exportCalls = 0

    init(polls: [[DecodedGeneratedImage]], export: ExportMode) {
        self.polls = polls
        self.export = export
    }

    func health() -> EnvironmentReport { EnvironmentReport() }
    func currentModelName() -> String? { "Neon" }
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        _ = mountDir
        _ = model
        _ = prompt
        lock.lock()
        observationCount = 0
        exportCalls = 0
        lock.unlock()
        return existingChatUUID.isEmpty ? "c_rotate" : existingChatUUID
    }
    func observation(chatUUID: String) -> TurnObservation {
        _ = chatUUID
        lock.lock()
        let index = min(observationCount, max(polls.count - 1, 0))
        observationCount += 1
        let images = polls.isEmpty ? [] : polls[index]
        let streaming = index == 0
        lock.unlock()
        var sample = TurnObservation(
            markdown: "caption",
            stopVisible: streaming,
            byteSize: 1,
            replyFromDB: true,
            dbCompletion: streaming ? .streaming : .complete
        )
        sample.generatedImages = images
        return sample
    }
    func imageExportBaseline(chatUUID: String) -> ImageExportBaseline {
        .verifiedEmpty
    }
    func conversationImageCount(chatUUID: String, upToInclusivePK: Int64?) -> Int? {
        _ = chatUUID
        _ = upToInclusivePK
        return 0
    }
    func computeImageAddress(chatUUID: String, messagePK: Int64, imageSlotKey: String) -> DBImageAddress? {
        SyntheticImageExportSupport.stubAddress(chatUUID: chatUUID, messagePK: messagePK, imageSlotKey: imageSlotKey)
    }
    func exportGeneratedImage(
        chatUUID: String,
        image: DecodedGeneratedImage,
        excludedCardIdentifiers: Set<String>,
        shouldCancel: @escaping () -> Bool
    ) -> ExportedGeneratedImage? {
        exportGeneratedImage(
            chatUUID: chatUUID,
            image: image,
            excludedCardIdentifiers: excludedCardIdentifiers,
            address: nil,
            minConversationImageIndex: 0,
            shouldCancel: shouldCancel
        )
    }
    func exportGeneratedImage(
        chatUUID: String,
        image: DecodedGeneratedImage,
        excludedCardIdentifiers: Set<String>,
        address: DBImageAddress?,
        minConversationImageIndex: Int,
        shouldCancel: @escaping () -> Bool
    ) -> ExportedGeneratedImage? {
        _ = chatUUID
        _ = image
        _ = excludedCardIdentifiers
        _ = address
        _ = minConversationImageIndex
        if shouldCancel() { return nil }
        lock.lock()
        exportCalls += 1
        lock.unlock()
        switch export {
        case .miss:
            return nil
        case .png(let data, let card):
            return ExportedGeneratedImage(
                data: data,
                mimeType: "image/png",
                cardIdentifier: card,
                widthPx: 1,
                heightPx: 1,
                elapsedMs: 4
            )
        }
    }
    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
        _ = chatUUID
        _ = expected
        _ = allow
        return .success    }
    func stopConversation(chatUUID: String) -> Bool {
        _ = chatUUID
        return true
    }
}

private final class FailedThenFallbackImageDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.04
    let fastPollInterval: TimeInterval = 0.04
    var supportsAXImageExport: Bool { true }
    private let image: DecodedGeneratedImage
    private var polls = 0
    private(set) var exportCalls = 0

    init(image: DecodedGeneratedImage) {
        self.image = image
    }

    func health() -> EnvironmentReport { EnvironmentReport() }
    func currentModelName() -> String? { "Neon" }
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        _ = mountDir
        _ = model
        _ = prompt
        polls = 0
        exportCalls = 0
        return existingChatUUID.isEmpty ? "c_failed_flush" : existingChatUUID
    }
    func observation(chatUUID: String) -> TurnObservation {
        _ = chatUUID
        polls += 1
        let streaming = polls == 1
        var sample = TurnObservation(
            markdown: "",
            stopVisible: streaming,
            byteSize: 1,
            replyFromDB: true,
            dbCompletion: streaming ? .streaming : .stopped
        )
        if polls > 1 {
            sample.error = "synthetic-failure"
        }
        sample.generatedImages = [image]
        return sample
    }
    func imageExportBaseline(chatUUID: String) -> ImageExportBaseline {
        .verifiedEmpty
    }
    func conversationImageCount(chatUUID: String, upToInclusivePK: Int64?) -> Int? {
        _ = chatUUID
        _ = upToInclusivePK
        return 0
    }
    func computeImageAddress(chatUUID: String, messagePK: Int64, imageSlotKey: String) -> DBImageAddress? {
        SyntheticImageExportSupport.stubAddress(chatUUID: chatUUID, messagePK: messagePK, imageSlotKey: imageSlotKey)
    }
    func exportGeneratedImage(
        chatUUID: String,
        image: DecodedGeneratedImage,
        excludedCardIdentifiers: Set<String>,
        shouldCancel: @escaping () -> Bool
    ) -> ExportedGeneratedImage? {
        exportGeneratedImage(
            chatUUID: chatUUID,
            image: image,
            excludedCardIdentifiers: excludedCardIdentifiers,
            address: nil,
            minConversationImageIndex: 0,
            shouldCancel: shouldCancel
        )
    }
    func exportGeneratedImage(
        chatUUID: String,
        image: DecodedGeneratedImage,
        excludedCardIdentifiers: Set<String>,
        address: DBImageAddress?,
        minConversationImageIndex: Int,
        shouldCancel: @escaping () -> Bool
    ) -> ExportedGeneratedImage? {
        _ = chatUUID
        _ = image
        _ = excludedCardIdentifiers
        _ = address
        _ = minConversationImageIndex
        if shouldCancel() { return nil }
        exportCalls += 1
        return nil
    }
    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
        _ = chatUUID
        _ = expected
        _ = allow
        return .success    }
    func stopConversation(chatUUID: String) -> Bool {
        _ = chatUUID
        return true
    }
}

private final class PhasedImageExportDriver: AgentDriver {
    enum ExportMode {
        case png(Data, card: String)
        case miss
    }

    let pollInterval: TimeInterval = 0.04
    let fastPollInterval: TimeInterval = 0.04
    var supportsAXImageExport: Bool { true }
    private let lock = NSLock()
    private let image: DecodedGeneratedImage
    private let phases: [ExportMode]
    private let completeAfterExports: Int
    private let stayStreaming: Bool
    private(set) var exportCalls = 0

    init(
        image: DecodedGeneratedImage,
        phases: [ExportMode],
        completeAfterExports: Int,
        stayStreaming: Bool = false
    ) {
        self.image = image
        self.phases = phases
        self.completeAfterExports = completeAfterExports
        self.stayStreaming = stayStreaming
    }

    func health() -> EnvironmentReport { EnvironmentReport() }
    func currentModelName() -> String? { "Neon" }
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        _ = mountDir
        _ = model
        _ = prompt
        lock.lock()
        exportCalls = 0
        lock.unlock()
        return existingChatUUID.isEmpty ? "c_phased" : existingChatUUID
    }
    func observation(chatUUID: String) -> TurnObservation {
        _ = chatUUID
        lock.lock()
        let exports = exportCalls
        lock.unlock()
        let streaming = stayStreaming || exports < completeAfterExports
        var sample = TurnObservation(
            markdown: "",
            stopVisible: streaming,
            byteSize: 1,
            replyFromDB: true,
            dbCompletion: streaming ? .streaming : .complete
        )
        sample.generatedImages = [image]
        return sample
    }
    func imageExportBaseline(chatUUID: String) -> ImageExportBaseline {
        .verifiedEmpty
    }
    func conversationImageCount(chatUUID: String, upToInclusivePK: Int64?) -> Int? {
        _ = chatUUID
        _ = upToInclusivePK
        return 0
    }
    func computeImageAddress(chatUUID: String, messagePK: Int64, imageSlotKey: String) -> DBImageAddress? {
        SyntheticImageExportSupport.stubAddress(chatUUID: chatUUID, messagePK: messagePK, imageSlotKey: imageSlotKey)
    }
    func exportGeneratedImage(
        chatUUID: String,
        image: DecodedGeneratedImage,
        excludedCardIdentifiers: Set<String>,
        shouldCancel: @escaping () -> Bool
    ) -> ExportedGeneratedImage? {
        exportGeneratedImage(
            chatUUID: chatUUID,
            image: image,
            excludedCardIdentifiers: excludedCardIdentifiers,
            address: nil,
            minConversationImageIndex: 0,
            shouldCancel: shouldCancel
        )
    }
    func exportGeneratedImage(
        chatUUID: String,
        image: DecodedGeneratedImage,
        excludedCardIdentifiers: Set<String>,
        address: DBImageAddress?,
        minConversationImageIndex: Int,
        shouldCancel: @escaping () -> Bool
    ) -> ExportedGeneratedImage? {
        _ = chatUUID
        _ = image
        _ = excludedCardIdentifiers
        _ = address
        _ = minConversationImageIndex
        if shouldCancel() { return nil }
        lock.lock()
        let index = min(exportCalls, max(phases.count - 1, 0))
        exportCalls += 1
        let phase = phases.isEmpty ? ExportMode.miss : phases[index]
        lock.unlock()
        switch phase {
        case .miss:
            return nil
        case .png(let data, let card):
            return ExportedGeneratedImage(
                data: data,
                mimeType: "image/png",
                cardIdentifier: card,
                widthPx: 1,
                heightPx: 1,
                elapsedMs: 4
            )
        }
    }
    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
        _ = chatUUID
        _ = expected
        _ = allow
        return .success    }
    func stopConversation(chatUUID: String) -> Bool {
        _ = chatUUID
        return true
    }
}

private final class ImageAddressKeystore: KeyProviding {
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

private func createImageAddressStore(at path: String) throws {
    var db: OpaquePointer?
    let openCode = sqlite3_open(path, &db)
    guard openCode == SQLITE_OK, let db else {
        if let db { sqlite3_close(db) }
        throw NSError(domain: "ToolCallImageTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "sqlite3_open failed"])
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
    INSERT INTO ZCHATINFOSTOREDMODEL (ZCHATUUID, ZROBINCONVERSATIONID) VALUES ('c_addr', '');
    """
    let code = sqlite3_exec(db, sql, nil, nil, nil)
    guard code == SQLITE_OK else {
        throw NSError(domain: "ToolCallImageTests", code: 2, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
    }
}

private func insertImageAddressUser(path: String, pk: Int64, chatUUID: String, index: Int) throws {
    try execImageAddressSQL(path, """
    INSERT INTO ZCHATMESSAGESTOREDMODEL
      (Z_PK, Z_OPT, ZCHATUUID, ZISUSERTURN, ZMESSAGEINDEX, ZBYTESIZE, ZMESSAGEUUID, ZHASTASKARTIFACTS, ZENCRYPTEDPROTOBYTES)
    VALUES (\(pk), 1, '\(chatUUID)', 1, \(index), 0, 'u\(pk)', 0, NULL);
    """)
}

private func insertImageAddressAssistant(
    path: String,
    pk: Int64,
    opt: Int,
    chatUUID: String,
    index: Int,
    key: SymmetricKey,
    imageCount: Int
) throws {
    let images = (0..<imageCount).map { idx in
        (
            imageURL: "https://img.example/\(pk).png",
            downloadURL: "https://img.example/\(pk).png",
            hasError: false,
            isPending: false,
            prompt: "img \(pk)-\(idx)",
            widthPx: 8,
            heightPx: 8,
            inlineBytes: nil as Data?
        )
    }
    let tree = ChatMessageProto.encodeImageGenerationBlockForTesting(images: images)
    let proto = ChatMessageProto.encodeForTesting(
        messageUUID: "m\(pk)",
        text: "turn \(pk)",
        chatUUID: chatUUID,
        completenessState: .complete,
        messageTree: tree
    )
    var nonce = Data(repeating: 0, count: 12)
    nonce[0] = UInt8(truncatingIfNeeded: pk)
    nonce[1] = UInt8(truncatingIfNeeded: pk >> 8)
    let blob = try ArgoCrypt.encryptForTesting(plaintext: proto, key: key, nonce: nonce)
    let hex = "X'" + blob.map { String(format: "%02X", $0) }.joined() + "'"
    try execImageAddressSQL(path, """
    INSERT INTO ZCHATMESSAGESTOREDMODEL
      (Z_PK, Z_OPT, ZCHATUUID, ZISUSERTURN, ZMESSAGEINDEX, ZBYTESIZE, ZMESSAGEUUID, ZHASTASKARTIFACTS, ZENCRYPTEDPROTOBYTES)
    VALUES (\(pk), \(opt), '\(chatUUID)', 0, \(index), \(blob.count), 'm\(pk)', 0, \(hex));
    """)
}

private func execImageAddressSQL(_ path: String, _ sql: String) throws {
    var db: OpaquePointer?
    let openCode = sqlite3_open(path, &db)
    guard openCode == SQLITE_OK, let db else {
        if let db { sqlite3_close(db) }
        throw NSError(domain: "ToolCallImageTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "sqlite3_open failed"])
    }
    defer { sqlite3_close(db) }
    let code = sqlite3_exec(db, sql, nil, nil, nil)
    guard code == SQLITE_OK else {
        throw NSError(domain: "ToolCallImageTests", code: 2, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
    }
}
