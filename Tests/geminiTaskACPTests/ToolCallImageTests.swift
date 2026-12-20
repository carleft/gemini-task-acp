import AppKit
import Foundation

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
        testPromptCapabilitiesImageRemainsFalse()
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
        testSelectCardPrefersAltTextAndHonorsExclusions()
        try testNormalizePasteboardImageConvertsAndRejects()
        try testTurnExecutorMaterializesURLOnlyImageForT3AndGeneric()
        try testTurnExecutorFallsBackToMarkdownURLWhenExportMisses()
        try testTurnExecutorPassesExcludedCardIdentifiersAcrossImages()
        testShouldRestorePasteboardDecisionMatrix()
        testSelectCardOrdersByFrameMaxYAndDisambiguatesIDs()
        testWithMaterializedDataPrefersExportedDimensions()
        testNormalizedFromTIFFRepresentationsFallbacks()
        try testAxExportDisabledSkipsExportWithoutMissLog()
        try testTurnExecutorSkipsImageExportWhenCancelled()
        testExportGeneratedImageHonorsShouldCancelAtEntry()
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

    func testSelectCardPrefersAltTextAndHonorsExclusions() {
        let cards = [
            ImageExportSupport.ImageCardCandidate(
                identifier: "tab_stop_rich_image_card_0",
                description: "A red cube on a table",
                parentHeader: "turn",
                frame: nil,
                hasCopyImageAction: true
            ),
            ImageExportSupport.ImageCardCandidate(
                identifier: "tab_stop_rich_image_card_1",
                description: "A blue sphere in space",
                parentHeader: "turn",
                frame: nil,
                hasCopyImageAction: true
            ),
            ImageExportSupport.ImageCardCandidate(
                identifier: "tab_stop_rich_image_card_2",
                description: "A blue sphere in space with stars",
                parentHeader: "turn",
                frame: nil,
                hasCopyImageAction: true
            ),
            ImageExportSupport.ImageCardCandidate(
                identifier: "rich_image_card_skip",
                description: "ignored",
                parentHeader: "",
                frame: nil,
                hasCopyImageAction: false
            ),
        ]
        let exact = DecodedGeneratedImage(
            dedupKey: "url:exact",
            url: "https://img.example/a.png",
            altText: "A blue sphere in space",
            blockSource: "f19.f21"
        )
        XCTAssertEqual(
            ImageExportSupport.selectCard(candidates: cards, image: exact, excludedCardIdentifiers: [])?.identifier,
            "tab_stop_rich_image_card_1"
        )
        let fuzzy = DecodedGeneratedImage(
            dedupKey: "url:fuzzy",
            url: "https://img.example/b.png",
            altText: "blue sphere in space",
            blockSource: "f19.f21"
        )
        XCTAssertEqual(
            ImageExportSupport.selectCard(candidates: cards, image: fuzzy, excludedCardIdentifiers: [])?.identifier,
            "tab_stop_rich_image_card_2"
        )
        XCTAssertEqual(
            ImageExportSupport.selectCard(
                candidates: cards,
                image: exact,
                excludedCardIdentifiers: ["tab_stop_rich_image_card_1"]
            )?.identifier,
            "tab_stop_rich_image_card_2"
        )
        let emptyAlt = DecodedGeneratedImage(
            dedupKey: "url:empty",
            url: "https://img.example/c.png",
            altText: "  ",
            blockSource: "f19.f21"
        )
        XCTAssertEqual(
            ImageExportSupport.selectCard(candidates: cards, image: emptyAlt, excludedCardIdentifiers: [])?.identifier,
            "tab_stop_rich_image_card_2"
        )
        XCTAssertEqual(
            ImageExportSupport.selectCard(
                candidates: cards,
                image: emptyAlt,
                excludedCardIdentifiers: ["tab_stop_rich_image_card_2"]
            )?.identifier,
            "tab_stop_rich_image_card_1"
        )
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

    func testShouldRestorePasteboardDecisionMatrix() {
        let complete = ImageExportSupport.PasteboardSnapshot(
            items: [[NSPasteboard.PasteboardType.string: Data("a".utf8)]],
            isComplete: true
        )
        let incomplete = ImageExportSupport.PasteboardSnapshot(items: [], isComplete: false)
        XCTAssertTrue(ImageExportSupport.shouldRestorePasteboard(
            snapshot: complete, mutatedByCopyChangeCount: 5, currentChangeCount: 5))
        XCTAssertFalse(ImageExportSupport.shouldRestorePasteboard(
            snapshot: incomplete, mutatedByCopyChangeCount: 5, currentChangeCount: 5))
        XCTAssertFalse(ImageExportSupport.shouldRestorePasteboard(
            snapshot: complete, mutatedByCopyChangeCount: nil, currentChangeCount: 5))
        XCTAssertFalse(ImageExportSupport.shouldRestorePasteboard(
            snapshot: complete, mutatedByCopyChangeCount: 5, currentChangeCount: 6))
    }

    func testSelectCardOrdersByFrameMaxYAndDisambiguatesIDs() {
        var seen = Set<String>()
        XCTAssertEqual(
            ImageExportSupport.disambiguateCardIdentifier("rich_image_card_1", index: 0, seen: &seen),
            "rich_image_card_1"
        )
        XCTAssertEqual(
            ImageExportSupport.disambiguateCardIdentifier("rich_image_card_1", index: 3, seen: &seen),
            "rich_image_card_1#3"
        )
        let cards = [
            ImageExportSupport.ImageCardCandidate(
                identifier: "top",
                description: "shared alt",
                parentHeader: "",
                frame: CGRect(x: 0, y: 0, width: 10, height: 10),
                hasCopyImageAction: true
            ),
            ImageExportSupport.ImageCardCandidate(
                identifier: "bottom",
                description: "other",
                parentHeader: "",
                frame: CGRect(x: 0, y: 100, width: 10, height: 10),
                hasCopyImageAction: true
            ),
        ]
        let emptyAlt = DecodedGeneratedImage(dedupKey: "url:frame", url: "https://img.example/f.png", blockSource: "f19.f21")
        XCTAssertEqual(
            ImageExportSupport.selectCard(candidates: cards, image: emptyAlt, excludedCardIdentifiers: [])?.identifier,
            "bottom"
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
            driver.cancelExport = true
            server.handle(["jsonrpc": "2.0", "method": "session/cancel", "params": ["sessionId": sessionId]])
            XCTAssertTrue(transport.waitForResponse(id: 3, timeout: 8) != nil)
            let log = (try? String(contentsOfFile: root.appendingPathComponent("last-turn.log").path, encoding: .utf8)) ?? ""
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
        XCTAssertEqual(decoded.remyToolCalls[0].displayTitle, "google_search")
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
            if case .toolCall(let id, let title, _, let status, let isUpdate, _, _, _) = $0 {
                return id == "stable-1" && title == "Searched docs" && status == "in_progress" && isUpdate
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
        XCTAssertTrue(out4.events.contains {
            if case .toolCall(_, _, let status, _) = $0 { return status == "completed" }
            return false
        })

        let stopEngine = TurnEngine(thoughtPrefix: "thought-stop-tools", dbSettle: 0, dbCompleteSettle: 0)
        _ = stopEngine.process(TurnEngineInput(observation: first, obsSeq: 1, now: 1))
        let stopped = stopEngine.markStopped(reason: "client")
        XCTAssertTrue(stopped.events.contains {
            if case .toolCall(_, _, let status, _) = $0 { return status == "cancelled" }
            return false
        })

        let failEngine = TurnEngine(thoughtPrefix: "thought-fail-tools", dbSettle: 0, dbCompleteSettle: 0)
        _ = failEngine.process(TurnEngineInput(observation: first, obsSeq: 1, now: 1))
        let failed = failEngine.markFailed(reason: "error")
        XCTAssertTrue(failed.events.contains {
            if case .toolCall(_, _, let status, _) = $0 { return status == "failed" }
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

    func testPromptCapabilitiesImageRemainsFalse() {
        let result = AcpCodec.initializeResult(requestedVersion: 1)
        let capabilities = result["agentCapabilities"] as? [String: Any]
        let prompt = capabilities?["promptCapabilities"] as? [String: Any]
        XCTAssertEqual(prompt?["image"] as? Bool, false)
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

    func testStreamingImageDoesNotCompleteToolsEarly() {
        let engine = TurnEngine(thoughtPrefix: "thought-stream-img", dbSettle: 0, dbCompleteSettle: 0)
        var sample = TurnObservation(markdown: "", stopVisible: true, byteSize: 1, replyFromDB: true, dbCompletion: .streaming)
        sample.remyToolCalls = [DecodedToolCall(toolCallId: "tc-stream", name: "search")]
        sample.generatedImages = [
            DecodedGeneratedImage(dedupKey: "url:streamimg", url: "https://img.example/i.png", blockSource: "f19.f21")
        ]
        let out = engine.process(TurnEngineInput(observation: sample, obsSeq: 1, now: 1))
        XCTAssertFalse(out.events.contains {
            if case .toolCall(_, _, let status, _) = $0 { return status == "completed" }
            return false
        })
        XCTAssertTrue(out.events.contains {
            if case .toolCall(_, _, let status, _) = $0 { return status == "in_progress" }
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

    private struct ImageTurnResult {
        var finished: Bool
        var emitted: String
        var log: String
        var imageBlocks: [[String: Any]]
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
        if !t3 {
            env["GEMINI_TASK_ACP_ALLOW_FOLDERLESS"] = "1"
        }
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

    private static func tinyPNG() -> Data {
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
    private let lock = NSLock()
    private var startedAt = Date()
    private let images: [DecodedGeneratedImage]
    private let export: ExportMode
    private(set) var exportCalls: [ExportCall] = []

    init(images: [DecodedGeneratedImage], export: ExportMode) {
        self.images = images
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
        var sample = TurnObservation(
            markdown: "",
            stopVisible: elapsed < 0.12,
            byteSize: 1,
            replyFromDB: true,
            dbCompletion: elapsed < 0.12 ? .streaming : .complete
        )
        sample.generatedImages = images
        return sample
    }
    func exportGeneratedImage(
        chatUUID: String,
        image: DecodedGeneratedImage,
        excludedCardIdentifiers: Set<String>,
        shouldCancel: @escaping () -> Bool
    ) -> ExportedGeneratedImage? {
        _ = chatUUID
        _ = image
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

private final class SlowCancelImageExportDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.04
    let fastPollInterval: TimeInterval = 0.04
    private let lock = NSLock()
    private var startedAt = Date()
    private let images: [DecodedGeneratedImage]
    private let payload: Data
    var cancelExport = false
    private(set) var exportStarted = false

    init(images: [DecodedGeneratedImage], payload: Data) {
        self.images = images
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
    func exportGeneratedImage(
        chatUUID: String,
        image: DecodedGeneratedImage,
        excludedCardIdentifiers: Set<String>,
        shouldCancel: @escaping () -> Bool
    ) -> ExportedGeneratedImage? {
        _ = chatUUID
        _ = image
        _ = excludedCardIdentifiers
        lock.lock()
        exportStarted = true
        lock.unlock()
        while true {
            if shouldCancel() || cancelExport { return nil }
            Thread.sleep(forTimeInterval: 0.01)
        }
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
