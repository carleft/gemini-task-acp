import Darwin
import Foundation

final class ImageInputAndPromptGuardTests {
    func runAll() throws {
        testInitializeAdvertisesImageCapability()
        testInlineImagesValidFormatsAndNormalization()
        testInlineImagesRejectMismatchCorruptOversizedAndCap()
        try testResourceLinkLocalImagesAndRejections()
        testUnknownContentBlocksAndBinaryResourceGuard()
        try testPromptInputImageStoreMaterializeCleanupAndSweep()
        testImageInputSupportAndCatalogMatching()
        try testServerRejectsUnknownOnlyAndRunsImageOnlyAndMixedPrompts()
        try testServerRejectsMixedPromptWithInvalidImage()
    }

    private static let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52])
    private static let jpegBytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00, 0x01])
    private static let gifBytes = Data("GIF89a\u{01}\u{00}\u{01}\u{00}".utf8)
    private static let webpBytes = Data("RIFF\u{10}\u{00}\u{00}\u{00}WEBPVP8 ".utf8)

    func testInitializeAdvertisesImageCapability() {
        let result = AcpCodec.initializeResult(requestedVersion: 1)
        let caps = result["agentCapabilities"] as? [String: Any]
        let promptCaps = caps?["promptCapabilities"] as? [String: Any]
        XCTAssertEqual(promptCaps?["image"] as? Bool, true)
        XCTAssertEqual(promptCaps?["audio"] as? Bool, false)
        XCTAssertEqual(promptCaps?["embeddedContext"] as? Bool, true)
    }

    func testInlineImagesValidFormatsAndNormalization() {
        let blocks: [Any] = [
            ["type": "text", "text": "describe these"],
            ["type": "image", "data": Self.pngBytes.base64EncodedString(), "mimeType": "image/png; charset=binary"],
            ["type": "image", "data": Self.jpegBytes.base64EncodedString(), "mimeType": "image/jpg"],
            ["type": "image", "data": Self.webpBytes.base64EncodedString()],
            ["type": "image", "data": Self.gifBytes.base64EncodedString(), "mimeType": "IMAGE/GIF"],
        ]
        let parsed = AcpCodec.parsePrompt(blocks)
        XCTAssertEqual(parsed.text, "describe these")
        XCTAssertTrue(parsed.imageErrors.isEmpty, "\(parsed.imageErrors)")
        XCTAssertTrue(parsed.unhandledBlocks.isEmpty)
        XCTAssertEqual(parsed.images.count, 4)
        XCTAssertEqual(parsed.images[0], .inline(data: Self.pngBytes, mimeType: "image/png", byteCount: Self.pngBytes.count))
        XCTAssertEqual(parsed.images[1], .inline(data: Self.jpegBytes, mimeType: "image/jpeg", byteCount: Self.jpegBytes.count))
        XCTAssertEqual(parsed.images[2], .inline(data: Self.webpBytes, mimeType: "image/webp", byteCount: Self.webpBytes.count))
        XCTAssertEqual(parsed.images[3], .inline(data: Self.gifBytes, mimeType: "image/gif", byteCount: Self.gifBytes.count))
        XCTAssertEqual(AcpCodec.promptText(blocks), "describe these")
    }

    func testInlineImagesRejectMismatchCorruptOversizedAndCap() {
        let corruptPayload = "CORRUPT_SECRET_BASE64_TOKEN_12345"
        let mismatch = AcpCodec.parsePrompt([
            ["type": "image", "data": Self.pngBytes.base64EncodedString(), "mimeType": "image/jpeg"],
            ["type": "image", "data": corruptPayload, "mimeType": "image/png"],
            ["type": "image", "data": Data("not-an-image".utf8).base64EncodedString()],
            ["type": "image", "data": ""],
            ["type": "image", "data": String(repeating: "A", count: (DecodedMediaSupport.maxImageBytes * 4 / 3) + 2048)],
        ])
        XCTAssertTrue(mismatch.images.isEmpty)
        XCTAssertEqual(mismatch.imageErrors.count, 5)
        let joinedErrors = mismatch.imageErrors.joined(separator: "\n")
        XCTAssertFalse(joinedErrors.contains(corruptPayload))
        XCTAssertFalse(joinedErrors.contains(Self.pngBytes.base64EncodedString()))

        var tooMany: [Any] = []
        for _ in 0..<(DecodedMediaSupport.maxImagesPerMessage + 2) {
            tooMany.append(["type": "image", "data": Self.pngBytes.base64EncodedString(), "mimeType": "image/png"])
        }
        let capped = AcpCodec.parsePrompt(tooMany)
        XCTAssertEqual(capped.images.count, DecodedMediaSupport.maxImagesPerMessage)
        XCTAssertEqual(capped.imageErrors.count, 2)
    }

    func testResourceLinkLocalImagesAndRejections() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gtacp-reslink-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let pngFile = dir.appendingPathComponent("sample.png")
        let jpgFile = dir.appendingPathComponent("photo.jpg")
        let fakeFile = dir.appendingPathComponent("fake.png")
        let linkFile = dir.appendingPathComponent("symlink.png")
        let subDir = dir.appendingPathComponent("folder.png")
        try Self.pngBytes.write(to: pngFile)
        try Self.jpegBytes.write(to: jpgFile)
        try Data("NOT_A_PNG_AT_ALL".utf8).write(to: fakeFile)
        try FileManager.default.createSymbolicLink(at: linkFile, withDestinationURL: pngFile)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)

        let valid = AcpCodec.parsePrompt([
            ["type": "resource_link", "uri": pngFile.absoluteString, "name": "sample.png"],
            ["type": "resource_link", "uri": jpgFile.path, "mimeType": "image/jpg"],
            ["type": "resource_link", "uri": "https://example.com/pic.png", "name": "remote.png"],
            ["type": "resource_link", "uri": "file:///tmp/code.swift", "name": "code.swift"],
            ["type": "resource_link", "uri": dir.appendingPathComponent("missing.png").absoluteString, "name": "missing.png"],
        ])
        XCTAssertEqual(valid.images.count, 2)
        XCTAssertTrue(valid.imageErrors.isEmpty, "\(valid.imageErrors)")
        XCTAssertFalse(valid.text.contains(pngFile.path))
        XCTAssertFalse(valid.text.contains(jpgFile.path))
        XCTAssertTrue(valid.text.contains("remote.png https://example.com/pic.png"))
        XCTAssertTrue(valid.text.contains("code.swift file:///tmp/code.swift"))
        XCTAssertTrue(valid.text.contains("missing.png"))

        let rejected = AcpCodec.parsePrompt([
            ["type": "resource_link", "uri": fakeFile.absoluteString],
            ["type": "resource_link", "uri": linkFile.absoluteString],
            ["type": "resource_link", "uri": subDir.absoluteString],
        ])
        XCTAssertTrue(rejected.images.isEmpty)
        XCTAssertEqual(rejected.imageErrors.count, 3)
    }

    func testUnknownContentBlocksAndBinaryResourceGuard() {
        let secretAudio = "SUPER_SECRET_AUDIO_BASE64_PAYLOAD"
        let secretBlob = "SUPER_SECRET_RESOURCE_BLOB"
        let parsed = AcpCodec.parsePrompt([
            ["type": "audio", "data": secretAudio, "mimeType": "audio/wav"],
            ["type": "video", "uri": "https://example.com/clip.mp4", "mimeType": "video/mp4"],
            ["type": "custom!widget/$with_bad_chars", "data": "QUJDRA==", "text": "do not leak me"],
            ["type": "resource", "resource": ["blob": secretBlob, "mimeType": "application/pdf"]],
        ])
        XCTAssertEqual(parsed.text, "")
        XCTAssertTrue(parsed.images.isEmpty)
        XCTAssertEqual(parsed.unhandledBlocks.count, 4)
        XCTAssertEqual(parsed.unhandledBlocks[0].type, "audio")
        XCTAssertEqual(parsed.unhandledBlocks[0].mimeType, "audio/wav")
        XCTAssertTrue(parsed.unhandledBlocks[0].hasData)
        XCTAssertFalse(parsed.unhandledBlocks[0].hasURI)
        XCTAssertEqual(parsed.unhandledBlocks[1].type, "video")
        XCTAssertTrue(parsed.unhandledBlocks[1].hasURI)
        XCTAssertEqual(parsed.unhandledBlocks[2].type, "customwidgetwith_bad_chars")
        XCTAssertEqual(parsed.unhandledBlocks[3].type, "resource")
        XCTAssertEqual(parsed.unhandledBlocks[3].mimeType, "application/pdf")
        XCTAssertTrue(parsed.unhandledBlocks[3].hasData)

        let placeholder = PromptInputImageStore.unhandledPromptPlaceholder(for: parsed.unhandledBlocks)
        XCTAssertTrue(placeholder.contains("audio"))
        XCTAssertTrue(placeholder.contains("video"))
        XCTAssertTrue(placeholder.contains("resource"))
        XCTAssertFalse(placeholder.contains(secretAudio))
        XCTAssertFalse(placeholder.contains(secretBlob))
        XCTAssertFalse(placeholder.contains("do not leak me"))
    }

    func testPromptInputImageStoreMaterializeCleanupAndSweep() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("gtacp-input-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let tempDir = root.appendingPathComponent("tmp-input")
        let localFile = root.appendingPathComponent("user-photo.jpg")
        try Self.jpegBytes.write(to: localFile)

        let store = PromptInputImageStore(baseDirectory: tempDir.path)
        let attachments = try store.materialize([
            .inline(data: Self.pngBytes, mimeType: "image/png", byteCount: Self.pngBytes.count),
            .localFile(url: localFile, mimeType: "image/jpeg", byteCount: Self.jpegBytes.count, displayName: "user-photo.jpg"),
        ])
        XCTAssertEqual(attachments.count, 2)
        XCTAssertTrue(attachments[0].isTemporary)
        XCTAssertFalse(attachments[1].isTemporary)
        XCTAssertEqual(attachments[1].fileURL, localFile)

        var dirStat = stat()
        XCTAssertEqual(lstat(tempDir.path, &dirStat), 0)
        XCTAssertEqual(dirStat.st_mode & 0o777, 0o700)

        var fileStat = stat()
        XCTAssertEqual(lstat(attachments[0].fileURL.path, &fileStat), 0)
        XCTAssertEqual(fileStat.st_mode & 0o777, 0o600)

        store.cleanup(attachments)
        XCTAssertFalse(FileManager.default.fileExists(atPath: attachments[0].fileURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: localFile.path))

        // Sweep removes only stale input-* files.
        let stalePath = tempDir.appendingPathComponent("input-12345678-abcdef0123456789.png")
        try Self.pngBytes.write(to: stalePath)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-7200)],
            ofItemAtPath: stalePath.path
        )
        let freshPath = tempDir.appendingPathComponent("input-87654321-abcdef0123456789.png")
        try Self.pngBytes.write(to: freshPath)
        store.sweepStaleTempFiles(olderThan: 3600)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stalePath.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: freshPath.path))
    }

    func testImageInputSupportAndCatalogMatching() {
        XCTAssertTrue(ImageInputSupport.isPasteMenuItem(identifier: "_NS:29", title: "", description: ""))
        XCTAssertTrue(ImageInputSupport.isPasteMenuItem(identifier: "", title: "Paste", description: ""))
        XCTAssertTrue(ImageInputSupport.isPasteMenuItem(identifier: "", title: "粘贴", description: ""))
        XCTAssertFalse(ImageInputSupport.isPasteMenuItem(identifier: "_NS:30", title: "Paste and Match Style", description: ""))

        let removeEN = "Name:Remove attachment\nTarget:0x0\nSelector:(null)"
        let removeZH = "Name:移除附件\nTarget:0x0\nSelector:(null)"
        XCTAssertEqual(ImageInputSupport.findRemoveAttachmentAction(actionNames: ["AXPress", removeEN]), removeEN)
        XCTAssertEqual(ImageInputSupport.findRemoveAttachmentAction(actionNames: ["AXCustom"], descriptions: ["移除附件"]), "AXCustom")
        XCTAssertEqual(ImageInputSupport.findRemoveAttachmentAction(actionNames: [removeZH]), removeZH)
        XCTAssertNil(ImageInputSupport.findRemoveAttachmentAction(actionNames: ["AXPress"], descriptions: ["Press"]))

        XCTAssertTrue(ImageInputSupport.isAttachmentChip(role: "AXButton", description: "Preview attachment", actionNames: []))
        XCTAssertTrue(ImageInputSupport.isAttachmentChip(role: "AXButton", description: "预览附件 foo.png", actionNames: []))
        XCTAssertTrue(ImageInputSupport.isAttachmentChip(role: "AXButton", description: "image", actionNames: [removeEN]))
        XCTAssertFalse(ImageInputSupport.isAttachmentChip(role: "AXStaticText", description: "Preview attachment", actionNames: []))
        XCTAssertTrue(ImageInputSupport.isBusyIndicator(role: "AXBusyIndicator"))
        XCTAssertFalse(ImageInputSupport.isBusyIndicator(role: "AXProgressIndicator"))
    }

    func testServerRejectsMixedPromptWithInvalidImage() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("gtacp-mixed-bad-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cwd = root.appendingPathComponent("scratch")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)

        withEnvironment([
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("turn.log").path,
        ]) {
            let driver = MockAgentDriver()
            let transport = RecordingTransport()
            let server = AcpSessionServer(
                driver: driver,
                sessions: SessionStore(directory: root.appendingPathComponent("state"), environment: [:]),
                mock: false,
                transport: transport
            )
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
            server.handle([
                "jsonrpc": "2.0", "id": 2, "method": "session/new",
                "params": ["cwd": cwd.path, "mcpServers": []],
            ])
            let sessionId = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
            server.handle([
                "jsonrpc": "2.0", "id": 3, "method": "session/prompt",
                "params": [
                    "sessionId": sessionId,
                    "prompt": [
                        ["type": "text", "text": "describe"],
                        ["type": "image", "data": Self.pngBytes.base64EncodedString(), "mimeType": "image/jpeg"],
                    ],
                ],
            ])
            let err = transport.waitForResponse(id: 3, timeout: 5)?["error"] as? [String: Any]
            XCTAssertEqual(err?["code"] as? Int, -32602)
            XCTAssertEqual(driver.recordedSubmittedAttachments().count, 0)
        }
    }

    func testServerRejectsUnknownOnlyAndRunsImageOnlyAndMixedPrompts() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("gtacp-prompt-guard-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cwd = root.appendingPathComponent("t3home/scratch/2026-12-20-guard")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        let logPath = root.appendingPathComponent("last-turn.log").path

        try withEnvironment([
            "T3CODE_HOME": root.appendingPathComponent("t3home").path,
            "GEMINI_TASK_ACP_LOG": logPath,
        ]) {
            let driver = MockAgentDriver()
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

            // 1. Unknown-only prompt returns -32602 naming the unsupported block type, without leaking raw payload.
            let secret = "AUDIO_RAW_SECRET_987654"
            server.handle([
                "jsonrpc": "2.0",
                "id": 3,
                "method": "session/prompt",
                "params": [
                    "sessionId": sessionId,
                    "prompt": [["type": "audio", "data": secret, "mimeType": "audio/mpeg"]],
                ],
            ])
            let errResp = transport.waitForResponse(id: 3, timeout: 5)
            let errObj = errResp?["error"] as? [String: Any]
            XCTAssertEqual(errObj?["code"] as? Int, -32602)
            let errMsg = errObj?["message"] as? String ?? ""
            XCTAssertTrue(errMsg.contains("audio"), errMsg)
            XCTAssertFalse(errMsg.contains(secret), errMsg)

            // 2. Image-only multi-image submission succeeds and forwards attachments.
            let directUUID = try driver.submit(
                existingChatUUID: "",
                mountDir: "",
                model: "Neon",
                prompt: "",
                attachments: [
                    PromptAttachment(fileURL: root.appendingPathComponent("a.png"), mimeType: "image/png", displayName: "a.png", byteCount: Self.pngBytes.count, isTemporary: false),
                    PromptAttachment(fileURL: root.appendingPathComponent("b.jpg"), mimeType: "image/jpeg", displayName: "b.jpg", byteCount: Self.jpegBytes.count, isTemporary: false),
                ]
            )
            XCTAssertFalse(directUUID.isEmpty)

            server.handle([
                "jsonrpc": "2.0",
                "id": 4,
                "method": "session/prompt",
                "params": [
                    "sessionId": sessionId,
                    "prompt": [
                        ["type": "image", "data": Self.pngBytes.base64EncodedString(), "mimeType": "image/png"],
                        ["type": "image", "data": Self.jpegBytes.base64EncodedString(), "mimeType": "image/jpeg"],
                    ],
                ],
            ])
            let imgDone = transport.waitForResponse(id: 4, timeout: 5)
            XCTAssertEqual((imgDone?["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")
            XCTAssertEqual(driver.recordedSubmittedAttachments().last?.count, 2)

            // 3. Mixed prompt (text + unknown block) succeeds and appends readable placeholder.
            server.handle([
                "jsonrpc": "2.0",
                "id": 5,
                "method": "session/prompt",
                "params": [
                    "sessionId": sessionId,
                    "prompt": [
                        ["type": "text", "text": "hello"],
                        ["type": "video", "uri": "https://example.com/v.mp4", "mimeType": "video/mp4"],
                    ],
                ],
            ])
            let mixedDone = transport.waitForResponse(id: 5, timeout: 5)
            XCTAssertEqual((mixedDone?["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")
            let lastPrompt = driver.recordedSubmissions().last?.prompt ?? ""
            XCTAssertTrue(lastPrompt.contains("hello"), lastPrompt)
            XCTAssertTrue(lastPrompt.contains("video"), lastPrompt)

            let logText = (try? String(contentsOfFile: logPath, encoding: .utf8)) ?? ""
            XCTAssertFalse(logText.contains(secret), logText)
            XCTAssertFalse(logText.contains(Self.pngBytes.base64EncodedString()), logText)
            let unhandledLines = logText.split(separator: "\n").filter { $0.contains("unhandled_prompt_blocks") }
            XCTAssertEqual(unhandledLines.count, 1, logText)
        }
    }
}
