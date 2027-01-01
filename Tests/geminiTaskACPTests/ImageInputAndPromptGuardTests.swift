import ApplicationServices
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
        try testAttachmentScanFailures()
        testInputAttachmentPasteboardAndMenuGuards()
        testInputAttachmentChipEvidenceAndSendValidation()
        testInputAttachmentRollbackRespectsOwnership()
        try testWrappedTimelineAndPostPasteChildFaultRollback()
        try testNewChatScrollContainerAllowsOrdinaryControlsAndFailsClosedOnNestedStrip()
        testComposerAttachmentHopSelectionAndSendGate()
        testComposerAttachmentPinnedSubtreeAndFollowUpComposer()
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

        // Sweep removes only stale input-* files whose content matches the filename hash.
        let pngHash = DecodedMediaSupport.sha256Hex16(Self.pngBytes)
        let stalePath = tempDir.appendingPathComponent("input-12345678-\(pngHash).png")
        try Self.pngBytes.write(to: stalePath)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-7200)],
            ofItemAtPath: stalePath.path
        )
        let freshPath = tempDir.appendingPathComponent("input-87654321-\(pngHash).png")
        try Self.pngBytes.write(to: freshPath)
        store.sweepStaleTempFiles(olderThan: 3600)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stalePath.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: freshPath.path))

        let first = try store.materialize([
            .inline(data: Self.pngBytes, mimeType: "image/png", byteCount: Self.pngBytes.count),
        ])
        let path = first[0].fileURL.path
        store.cleanup(first)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        try Self.pngBytes.write(to: URL(fileURLWithPath: path))
        store.cleanup(first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path), "second cleanup must not delete same-path replacement")
    }

    private func sampleAttachment(name: String, path: String) -> PromptAttachment {
        PromptAttachment(
            fileURL: URL(fileURLWithPath: path),
            mimeType: "image/png",
            displayName: name,
            byteCount: 64,
            isTemporary: true
        )
    }

    private func chipStub(pid: pid_t, help: String = "", description: String = "") -> AttachmentChipSnapshot {
        AttachmentChipSnapshot(element: AXUIElementCreateApplication(pid), help: help, description: description)
    }

    func testAttachmentScanFailures() throws {
        let root = AXUIElementCreateApplication(7001)
        let strip = AXUIElementCreateApplication(7002)
        let chip = AXUIElementCreateApplication(7003)
        let busy = AXUIElementCreateApplication(7004)
        let timeline = AXUIElementCreateApplication(7005)
        let row = AXUIElementCreateApplication(7006)
        let column = AXUIElementCreateApplication(7007)
        enum State: CaseIterable { case empty, inserted, uploading, unreadable, unknown, badAction, childFault, removeEN, removeZH, drift }
        for state in State.allCases {
            let scanner = ComposerAttachmentScanner(read: { element, attribute in
                if axSame(element, row) { return .ok(attribute == kAXRoleAttribute ? "AXRow" : "AXTableRow") }
                if axSame(element, column) { return .ok(attribute == kAXRoleAttribute ? "AXColumn" : "content") }
                if axSame(element, timeline) { return .ok("AXScrollArea") }
                if attribute == kAXRoleAttribute {
                    if axSame(element, root) { return .ok("AXHostingView") }
                    if axSame(element, strip) { return .ok("AXScrollArea") }
                    if axSame(element, busy) { return .ok("AXBusyIndicator") }
                    return .ok("AXButton")
                }
                if attribute == kAXDescriptionAttribute && state == .removeEN { return .ok(" Remove ") }
                if attribute == kAXDescriptionAttribute && state == .removeZH { return .ok("移除\n") }
                if attribute == kAXDescriptionAttribute && state != .unknown { return .ok("Preview attachment") }
                return .missing
            }, actions: { _ in
                if state == .badAction { throw DriverError(message: "action fault") }
                return ([], [])
            }, children: { element in
                if axSame(element, root) { return [.removeEN, .removeZH].contains(state) ? [timeline, chip] : [timeline, strip] }
                if axSame(element, timeline) { return [row, column] }
                if axSame(element, chip), state == .childFault { throw DriverError(message: "partial read") }
                if axSame(element, chip) { return state == .uploading ? [busy] : [] }
                if state == .unreadable { throw DriverError(message: "read fault") }
                if state == .empty || state == .drift { return [] }
                return [chip]
            })
            var sends = 0
            var selected = "A"
            let selection = SendSelectionGuard(target: .followup(exactChatUUID: "A"),
                clearCachedSelection: {}, readSelection: {
                    let previous = selected
                    if state == .drift { selected = "B" }
                    return .selected(previous)
                }, readUI: { .selected(selected) })
            try? selection.performValidatedAction(prepare: {}, verifyAttachments: {
                let scan = try scanner.scan([root])
                guard !scan.hasBusy, scan.chips.isEmpty else { throw DriverError(message: "unexpected chip") }
            }, action: { sends += 1 })
            XCTAssertEqual(sends, state == .empty ? 1 : 0)
            if state == .inserted || state == .uploading {
                let scan = try scanner.scan([root])
                XCTAssertEqual(scan.hasBusy, state == .uploading)
                XCTAssertEqual(scan.chips.count, 1)
            }
        }
    }

    func testInputAttachmentPasteboardAndMenuGuards() {
        var attempts = 0
        for scenario in 0...5 {
            var active = true
            var chat = "A"
            let selection = SendSelectionGuard(target: .followup(exactChatUUID: "A"),
                clearCachedSelection: {}, readSelection: { .selected(chat) })
            if scenario == 0 { chat = "B" }
            _ = try? InputAttachmentSendGuard.pressPaste(
                prepare: { try selection.validate() }, validateItem: { scenario != 1 },
                active: { active && scenario != 2 },
                commit: { active = scenario != 3; if scenario == 4 { chat = "B" }; return true },
                validateTarget: { try selection.validate(); return true },
                press: { attempts += 1; return .success }
            )
            XCTAssertEqual(attempts, scenario == 5 ? 1 : 0)
        }

        let url = URL(fileURLWithPath: "/tmp/gtacp-evidence/photo.png")
        let attachment = sampleAttachment(name: "photo.png", path: url.path)
        XCTAssertEqual(InputAttachmentSendGuard.canonicalPasteboardFileURL(for: attachment).path, url.standardizedFileURL.path)

        let menu = AXUIElementCreateApplication(8100)
        let other = AXUIElementCreateApplication(8101)
        for candidates in [[menu], [other], [menu, other]] {
            var reads = 0
            var cancels = 0
            InputAttachmentSendGuard.cleanupMenu(
                registered: nil, observe: { reads += 1; return reads == 1 ? [] : candidates },
                owned: { axSame($0, menu) }, retry: { reads < 3 },
                cancel: { XCTAssertTrue(axSame($0, menu)); cancels += 1 }
            )
            XCTAssertEqual(cancels, candidates.count == 1 && axSame(candidates.first, menu) ? 1 : 0)
        }
        let uniquePaste = [
            (identifier: "_NS:29", title: "", description: "", enabled: true),
            (identifier: "_NS:30", title: "Cut", description: "", enabled: true),
        ]
        XCTAssertEqual(InputAttachmentSendGuard.selectUniquePasteMenuIndex(candidates: uniquePaste), 0)

        let ambiguous = [
            (identifier: "_NS:29", title: "Paste", description: "", enabled: true),
            (identifier: "", title: "粘贴", description: "", enabled: true),
        ]
        XCTAssertNil(InputAttachmentSendGuard.selectUniquePasteMenuIndex(candidates: ambiguous))
    }

    func testInputAttachmentChipEvidenceAndSendValidation() {
        let path = "/var/tmp/clip.png"
        let attachment = sampleAttachment(name: "clip.png", path: path)
        XCTAssertTrue(InputAttachmentSendGuard.attachmentFilenameEvidence(
            help: "clip.png",
            description: "Preview attachment",
            attachment: attachment
        ))
        XCTAssertFalse(InputAttachmentSendGuard.attachmentFilenameEvidence(
            help: "not-clip.png",
            description: "Preview attachment",
            attachment: attachment
        ))
        XCTAssertFalse(InputAttachmentSendGuard.attachmentFilenameEvidence(
            help: "xclip.png",
            description: "Preview attachment",
            attachment: attachment
        ))

        let localPath = "/Users/me/photos/vacation.jpg"
        let localAttachment = PromptAttachment(
            fileURL: URL(fileURLWithPath: localPath),
            mimeType: "image/jpeg",
            displayName: "vacation.jpg",
            byteCount: 64,
            isTemporary: false
        )
        XCTAssertTrue(InputAttachmentSendGuard.attachmentFilenameEvidence(
            help: localPath,
            description: "",
            attachment: localAttachment
        ))
        XCTAssertFalse(InputAttachmentSendGuard.attachmentFilenameEvidence(
            help: "vacation.jpg",
            description: "",
            attachment: localAttachment
        ))

        let before: [AttachmentChipSnapshot] = []
        let chipNew = chipStub(pid: 8801, help: "clip.png", description: "Preview attachment")
        let afterGood = [chipNew]
        let record = InputAttachmentSendGuard.identifySingleNewChip(
            before: before,
            after: afterGood,
            attachment: attachment
        )
        XCTAssertTrue(axSame(record?.chip.element, chipNew.element))

        let afterTwo = [
            chipStub(pid: 8802, help: "user.png", description: "Preview attachment"),
            chipStub(pid: 8803, help: "clip.png", description: "Preview attachment"),
        ]
        XCTAssertNil(InputAttachmentSendGuard.identifySingleNewChip(before: before, after: afterTwo, attachment: attachment))

        let composer = AXUIElementCreateApplication(8700)
        var context = SubmitInputAttachmentContext(
            requestedCount: 1,
            textOnly: false,
            baselineChips: [],
            addedRecords: [record!],
            rootsHopLevel: 2,
            composer: composer,
            postAttachClipboardChangeCount: 9
        )
        XCTAssertNil(InputAttachmentSendGuard.validateForSend(
            context: context,
            currentChips: afterGood,
            hasBusy: false,
            clipboardChangeCount: 9,
            composer: composer
        ))

        XCTAssertEqual(
            InputAttachmentSendGuard.validateForSend(
                context: context,
                currentChips: afterGood,
                hasBusy: false,
                clipboardChangeCount: 10,
                composer: composer
            ),
            .foreignClipboard
        )

        context.postAttachClipboardChangeCount = nil
        context.textOnly = true
        context.addedRecords = []
        context.requestedCount = 0
        XCTAssertEqual(
            InputAttachmentSendGuard.validateForSend(
                context: context,
                currentChips: afterGood,
                hasBusy: false,
                clipboardChangeCount: nil,
                composer: composer
            ),
            .unexpectedPreexistingChip
        )
        XCTAssertNil(InputAttachmentSendGuard.validateForSend(
            context: context,
            currentChips: [],
            hasBusy: false,
            clipboardChangeCount: nil,
            composer: composer
        ))
    }

    func testComposerAttachmentPinnedSubtreeAndFollowUpComposer() {
        let host = AXUIElementCreateApplication(7400)
        let hop2Scroll = AXUIElementCreateApplication(7401)
        let siblingComposer = AXUIElementCreateApplication(7402)
        let composerText = AXUIElementCreateApplication(7403)
        let siblingScanner = ComposerAttachmentScanner(
            read: { element, attribute in
                if axSame(element, host) { return .ok("AXHostingView") }
                if axSame(element, hop2Scroll) || axSame(element, siblingComposer) { return .ok("AXScrollArea") }
                if axSame(element, composerText) { return .ok("AXTextArea") }
                return .missing
            },
            actions: { _ in ([], []) },
            children: { element in
                if axSame(element, host) { return [hop2Scroll, siblingComposer] }
                if axSame(element, siblingComposer) { return [composerText] }
                return []
            },
            composerContainerScroll: hop2Scroll,
            expectedComposer: composerText
        )
        var siblingThrew = false
        do { _ = try siblingScanner.scan([host]) } catch { siblingThrew = true }
        XCTAssertTrue(siblingThrew, "composer in sibling scroll area must fail closed")

        let followUpScanner = ComposerAttachmentScanner(
            read: { element, attribute in
                if axSame(element, host) { return .ok("AXHostingView") }
                if axSame(element, composerText) { return .ok("AXTextArea") }
                return .missing
            },
            actions: { _ in ([], []) },
            children: { element in
                if axSame(element, host) { return [] }
                return []
            },
            composerContainerScroll: nil,
            expectedComposer: composerText
        )
        var followUpThrew = false
        do { _ = try followUpScanner.scan([host]) } catch { followUpThrew = true }
        XCTAssertTrue(followUpThrew, "expected composer missing on empty follow-up root must fail closed")
    }

    func testComposerAttachmentHopSelectionAndSendGate() {
        let composer = AXUIElementCreateApplication(9000)
        let hop2Scroll = AXUIElementCreateApplication(9001)
        let hop3Host = AXUIElementCreateApplication(9002)
        let hop2Host = AXUIElementCreateApplication(9003)

        let newChat = ComposerAttachmentScope.selectAttachmentRoot(
            hop2Role: "AXScrollArea",
            hop2: hop2Scroll,
            hop3Role: "AXHostingView",
            hop3: hop3Host,
            composer: composer
        )
        XCTAssertEqual(newChat?.hopLevel, 3)
        XCTAssertTrue(axSame(newChat?.roots[0], hop3Host))

        let activeChat = ComposerAttachmentScope.selectAttachmentRoot(
            hop2Role: "AXHostingView",
            hop2: hop2Host,
            hop3Role: "AXGroup",
            hop3: hop3Host,
            composer: composer
        )
        XCTAssertEqual(activeChat?.hopLevel, 2)
        XCTAssertTrue(axSame(activeChat?.roots[0], hop2Host))

        XCTAssertNil(ComposerAttachmentScope.selectAttachmentRoot(
            hop2Role: nil,
            hop2: nil,
            hop3Role: "AXHostingView",
            hop3: hop3Host,
            composer: composer
        ))
        XCTAssertNil(ComposerAttachmentScope.selectAttachmentRoot(
            hop2Role: nil,
            hop2: nil,
            hop3Role: nil,
            hop3: nil,
            composer: composer
        ))
        XCTAssertNil(ComposerAttachmentScope.selectAttachmentRoot(
            hop2Role: "AXScrollArea",
            hop2: hop2Scroll,
            hop3Role: nil,
            hop3: nil,
            composer: composer
        ))
        XCTAssertNil(ComposerAttachmentScope.selectAttachmentRoot(
            hop2Role: "AXScrollArea",
            hop2: hop2Scroll,
            hop3Role: "AXGroup",
            hop3: hop3Host,
            composer: composer
        ))
        XCTAssertNil(ComposerAttachmentScope.selectAttachmentRoot(
            hop2Role: "AXGroup",
            hop2: hop2Host,
            hop3Role: "AXHostingView",
            hop3: hop3Host,
            composer: composer
        ))

        let unknownChip = chipStub(pid: 9010, help: "foreign.png", description: "Preview attachment")
        let staged = chipStub(pid: 9011, help: "ours.png", description: "Preview attachment")
        let attachment = sampleAttachment(name: "ours.png", path: "/tmp/ours.png")
        let record = InputAttachmentPasteRecord(attachment: attachment, chip: staged)
        var context = SubmitInputAttachmentContext(
            requestedCount: 1,
            textOnly: false,
            baselineChips: [],
            addedRecords: [record],
            rootsHopLevel: 2,
            composer: composer,
            postAttachClipboardChangeCount: nil
        )
        XCTAssertEqual(
            InputAttachmentSendGuard.validateForSend(
                context: context,
                currentChips: [unknownChip],
                hasBusy: false,
                clipboardChangeCount: nil,
                composer: composer
            ),
            .missingRequestedChip
        )
        XCTAssertEqual(
            InputAttachmentSendGuard.validateForSend(
                context: context,
                currentChips: [staged, unknownChip],
                hasBusy: false,
                clipboardChangeCount: nil,
                composer: composer
            ),
            .extraChip
        )
        XCTAssertNil(
            InputAttachmentSendGuard.validateForSend(
                context: context,
                currentChips: [staged],
                hasBusy: false,
                clipboardChangeCount: nil,
                composer: composer
            )
        )
        context.postAttachClipboardChangeCount = nil
        context.textOnly = true
        context.addedRecords = []
        context.requestedCount = 0
        XCTAssertEqual(
            InputAttachmentSendGuard.validateForSend(
                context: context,
                currentChips: [unknownChip],
                hasBusy: false,
                clipboardChangeCount: nil,
                composer: composer
            ),
            .unexpectedPreexistingChip
        )
    }

    func testInputAttachmentRollbackRespectsOwnership() {
        let userChip = chipStub(pid: 8901, help: "user.jpg", description: "Preview attachment")
        let bridgeChip = chipStub(pid: 8902, help: "a.png", description: "Preview attachment")
        let ours = InputAttachmentPasteRecord(
            attachment: sampleAttachment(name: "a.png", path: "/tmp/a.png"),
            chip: bridgeChip
        )
        let context = SubmitInputAttachmentContext(
            requestedCount: 1,
            textOnly: false,
            baselineChips: [],
            addedRecords: [ours],
            rootsHopLevel: 2,
            composer: AXUIElementCreateApplication(8900),
            postAttachClipboardChangeCount: nil
        )
        let current = [
            userChip,
            bridgeChip,
            chipStub(pid: 8903, help: "extra.png", description: "Preview attachment"),
        ]
        XCTAssertFalse(InputAttachmentSendGuard.consumed(context, scan: .init(chips: current, hasBusy: false)))
        XCTAssertTrue(InputAttachmentSendGuard.consumed(context, scan: .init(chips: [], hasBusy: false)))
        let replacement = chipStub(pid: 8905, help: bridgeChip.help, description: bridgeChip.description)
        XCTAssertTrue(InputAttachmentSendGuard.rollbackChipElements(
            context: context, currentChips: [replacement], sendPressAttempted: false
        ).isEmpty)
        XCTAssertNotNil(InputAttachmentSendGuard.validateForSend(
            context: context, currentChips: [replacement], hasBusy: false, clipboardChangeCount: nil,
            composer: context.composer
        ))
        let rollback = InputAttachmentSendGuard.rollbackChipElements(
            context: context,
            currentChips: current,
            sendPressAttempted: false
        )
        XCTAssertEqual(rollback.count, 1)
        XCTAssertTrue(axSame(rollback[0], bridgeChip.element))
        XCTAssertTrue(InputAttachmentSendGuard.rollbackChipElements(
            context: context,
            currentChips: current,
            sendPressAttempted: true
        ).isEmpty)
        XCTAssertTrue(InputAttachmentSendGuard.rollbackChipElements(
            context: context,
            currentChips: [userChip],
            sendPressAttempted: false
        ).isEmpty)
    }

    func testWrappedTimelineAndPostPasteChildFaultRollback() throws {
        // Documented §5.2 wrapped timeline: AXScrollArea -> AXGroup -> [AXRow(AXTableRow), AXRow(footer), AXColumn(content)]
        let root = AXUIElementCreateApplication(7101)
        let timeline = AXUIElementCreateApplication(7102)
        let group = AXUIElementCreateApplication(7103)
        let turnRow = AXUIElementCreateApplication(7104)
        let footerRow = AXUIElementCreateApplication(7105)
        let column = AXUIElementCreateApplication(7106)
        let strip = AXUIElementCreateApplication(7107)
        let stray = AXUIElementCreateApplication(7108)
        let busy = AXUIElementCreateApplication(7109)

        enum TimelineMode { case wrappedEmpty, wrappedWithFooter, wrappedWithStray, wrappedWithBusy, adjacentStray, adjacentBusy }
        for mode in [TimelineMode.wrappedEmpty, .wrappedWithFooter, .wrappedWithStray, .wrappedWithBusy, .adjacentStray, .adjacentBusy] {
            let scanner = ComposerAttachmentScanner(read: { element, attribute in
                if axSame(element, root) { return attribute == kAXRoleAttribute ? .ok("AXHostingView") : .missing }
                if axSame(element, timeline) || axSame(element, strip) { return attribute == kAXRoleAttribute ? .ok("AXScrollArea") : .missing }
                if axSame(element, group) { return attribute == kAXRoleAttribute ? .ok("AXGroup") : .missing }
                if axSame(element, turnRow) {
                    if attribute == kAXRoleAttribute { return .ok("AXRow") }
                    if attribute == kAXSubroleAttribute { return .ok("AXTableRow") }
                    return .missing
                }
                if axSame(element, footerRow) {
                    return attribute == kAXRoleAttribute ? .ok("AXRow") : .missing
                }
                if axSame(element, column) {
                    if attribute == kAXRoleAttribute { return .ok("AXColumn") }
                    if attribute == "AXIdentifier" { return .ok("content") }
                    return .missing
                }
                if axSame(element, busy) { return attribute == kAXRoleAttribute ? .ok("AXBusyIndicator") : .missing }
                if axSame(element, stray) {
                    if attribute == kAXRoleAttribute { return .ok("AXButton") }
                    if attribute == kAXDescriptionAttribute { return .ok("Unknown control") }
                    return .missing
                }
                return .missing
            }, actions: { _ in ([], []) }, children: { element in
                if axSame(element, root) {
                    return [.adjacentStray, .adjacentBusy].contains(mode) ? [timeline, strip] : [timeline]
                }
                if axSame(element, timeline) { return [group] }
                if axSame(element, group) {
                    switch mode {
                    case .wrappedEmpty, .adjacentStray, .adjacentBusy: return [turnRow, column]
                    case .wrappedWithFooter: return [turnRow, footerRow, column]
                    case .wrappedWithStray: return [turnRow, column, stray]
                    case .wrappedWithBusy: return [turnRow, column, busy]
                    }
                }
                if axSame(element, strip) {
                    return mode == .adjacentBusy ? [busy] : [stray]
                }
                return []
            })
            var sends = 0
            let selection = SendSelectionGuard(
                target: .followup(exactChatUUID: "A"),
                clearCachedSelection: {},
                readSelection: { .selected("A") },
                readUI: { .selected("A") }
            )
            try? selection.performValidatedAction(prepare: {}, verifyAttachments: {
                let scan = try scanner.scan([root])
                guard !scan.hasBusy, scan.chips.isEmpty else { throw DriverError(message: "blocked") }
            }, action: { sends += 1 })
            let shouldPass = (mode == .wrappedEmpty || mode == .wrappedWithFooter)
            XCTAssertEqual(sends, shouldPass ? 1 : 0, "mode=\(mode)")
            if mode == .adjacentBusy {
                let scan = try scanner.scan([root])
                XCTAssertTrue(scan.hasBusy, "mode=\(mode)")
            } else if mode == .wrappedWithBusy {
                var threw = false
                do { _ = try scanner.scan([root]) } catch { threw = true }
                XCTAssertTrue(threw, "wrapped busy timeline must fail closed")
            }
        }

        // Production post-paste registration + rollback helper under child read fault:
        // Case 1: only replacement B appears after A's first scan throws -> zero Remove(B), zero Send.
        // Case 2: previously registered item prev + failed child scan on A, later sees [prev, B] -> Remove(prev) once, zero Remove(B), zero Send.
        let prevChip = chipStub(pid: 7201, help: "prev.png", description: "Preview attachment")
        let chipA = chipStub(pid: 7202, help: "a.png", description: "Preview attachment")
        let chipB = chipStub(pid: 7203, help: "a.png", description: "Preview attachment")
        let composer = AXUIElementCreateApplication(7200)
        let prevAtt = sampleAttachment(name: "prev.png", path: "/tmp/prev.png")
        let attA = sampleAttachment(name: "a.png", path: "/tmp/a.png")

        for withPrev in [false, true] {
            var context = SubmitInputAttachmentContext(
                requestedCount: withPrev ? 2 : 1,
                textOnly: false,
                baselineChips: [],
                addedRecords: withPrev ? [InputAttachmentPasteRecord(attachment: prevAtt, chip: prevChip)] : [],
                rootsHopLevel: 2,
                composer: composer,
                postAttachClipboardChangeCount: nil
            )
            let before = context.addedRecords.map(\.chip)
            var pendingPaste = true
            var sends = 0
            let failingScanner = ComposerAttachmentScanner(read: { element, attribute in
                if attribute == kAXRoleAttribute {
                    if axSame(element, composer) { return .ok("AXHostingView") }
                    return .ok("AXButton")
                }
                if attribute == kAXDescriptionAttribute { return .ok("Preview attachment") }
                if attribute == kAXHelpAttribute {
                    if axSame(element, prevChip.element) { return .ok("prev.png") }
                    if axSame(element, chipA.element) { return .ok("a.png") }
                }
                return .missing
            }, actions: { _ in ([], []) }, children: { element in
                if axSame(element, composer) {
                    return withPrev ? [prevChip.element, chipA.element] : [chipA.element]
                }
                if axSame(element, chipA.element) {
                    throw DriverError(message: "child read fault", stage: .imageAttachFailed)
                }
                return []
            })
            var removed: [AXUIElement] = []
            do {
                let firstScan = try failingScanner.scan([composer])
                guard InputAttachmentSendGuard.registerFirstChangeIfPending(
                    pendingPaste: &pendingPaste, before: before, current: firstScan.chips,
                    attachment: attA, context: &context
                ) else {
                    throw DriverError(message: "conflict", stage: .imageAttachFailed)
                }
                sends += 1
            } catch {
                XCTAssertTrue(pendingPaste)
                let laterSnapshot = withPrev ? [prevChip, chipB] : [chipB]
                InputAttachmentSendGuard.performVerifiedRollback(
                    context: context,
                    sendPressAttempted: false,
                    scan: { laterSnapshot },
                    remove: { removed.append($0.element) }
                )
            }
            XCTAssertEqual(sends, 0)
            XCTAssertEqual(removed.count, withPrev ? 1 : 0)
            XCTAssertFalse(removed.contains(where: { axSame($0, chipB.element) }))
            if withPrev {
                XCTAssertTrue(axSame(removed[0], prevChip.element))
            }
        }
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

    func testNewChatScrollContainerAllowsOrdinaryControlsAndFailsClosedOnNestedStrip() throws {
        // Live Gemini.app 1.159.5.1849 New Task layout:
        // hop3 AXHostingView -> hop2 AXScrollArea [AXStaticText, AXScrollArea->AXTextArea, ordinary buttons, AXGroup(mode toggle), optional strip AXScrollArea]
        let host = AXUIElementCreateApplication(7301)
        let hop2Scroll = AXUIElementCreateApplication(7302)
        let label = AXUIElementCreateApplication(7303)
        let composerScroll = AXUIElementCreateApplication(7304)
        let composerText = AXUIElementCreateApplication(7305)
        let modelButton = AXUIElementCreateApplication(7306)
        let toggleGroup = AXUIElementCreateApplication(7307)
        let toggleAssign = AXUIElementCreateApplication(7308)
        let strip = AXUIElementCreateApplication(7309)
        let chip = AXUIElementCreateApplication(7310)
        let stray = AXUIElementCreateApplication(7311)
        let removeBtn = AXUIElementCreateApplication(7312)
        let busy = AXUIElementCreateApplication(7313)

        enum Mode { case clean, withoutPin, nestedChip, nestedStray, nestedChildFault, directRemove, directBusy, missingPinChild, missingExpectedComposer, duplicatePinChild }
        for mode in [Mode.clean, .withoutPin, .nestedChip, .nestedStray, .nestedChildFault, .directRemove, .directBusy, .missingPinChild, .missingExpectedComposer, .duplicatePinChild] {
            let scanner = ComposerAttachmentScanner(
                read: { element, attribute in
                    if attribute == kAXRoleAttribute {
                        if axSame(element, host) { return .ok("AXHostingView") }
                        if axSame(element, hop2Scroll) || axSame(element, composerScroll) || axSame(element, strip) { return .ok("AXScrollArea") }
                        if axSame(element, label) { return .ok("AXStaticText") }
                        if axSame(element, composerText) { return .ok("AXTextArea") }
                        if axSame(element, toggleGroup) { return .ok("AXGroup") }
                        if axSame(element, busy) { return .ok("AXBusyIndicator") }
                        return .ok("AXButton")
                    }
                    if attribute == kAXDescriptionAttribute {
                        if axSame(element, chip) { return .ok("Preview attachment") }
                        if axSame(element, removeBtn) { return .ok("Remove") }
                        if axSame(element, modelButton) { return .ok("Model") }
                        if axSame(element, toggleAssign) { return .ok("Assign a task") }
                        if axSame(element, stray) { return .ok("Unknown control") }
                    }
                    if attribute == kAXHelpAttribute {
                        if axSame(element, chip) { return .ok("a.png") }
                    }
                    return .missing
                },
                actions: { _ in ([], []) },
                children: { element in
                    if axSame(element, host) {
                        if mode == .missingPinChild { return [] }
                        if mode == .duplicatePinChild { return [hop2Scroll, hop2Scroll] }
                        return [hop2Scroll]
                    }
                    if axSame(element, composerScroll) { return mode == .missingExpectedComposer ? [] : [composerText] }
                    if axSame(element, toggleGroup) { return [toggleAssign] }
                    if axSame(element, hop2Scroll) {
                        var items = [label, composerScroll, modelButton, toggleGroup]
                        switch mode {
                        case .clean, .withoutPin, .missingPinChild, .missingExpectedComposer, .duplicatePinChild: break
                        case .nestedChip, .nestedStray, .nestedChildFault: items.append(strip)
                        case .directRemove: items.append(removeBtn)
                        case .directBusy: items.append(busy)
                        }
                        return items
                    }
                    if axSame(element, strip) {
                        switch mode {
                        case .nestedChip, .nestedChildFault: return [chip]
                        case .nestedStray: return [stray]
                        default: return []
                        }
                    }
                    if axSame(element, chip), mode == .nestedChildFault {
                        throw DriverError(message: "child read fault", stage: .imageAttachFailed)
                    }
                    return []
                },
                composerContainerScroll: mode == .withoutPin ? nil : hop2Scroll,
                expectedComposer: mode == .withoutPin ? nil : composerText
            )
            switch mode {
            case .clean:
                let result = try scanner.scan([host])
                XCTAssertTrue(result.chips.isEmpty)
                XCTAssertFalse(result.hasBusy)
            case .nestedChip:
                let result = try scanner.scan([host])
                XCTAssertEqual(result.chips.count, 1)
                XCTAssertEqual(result.chips[0].help, "a.png")
                XCTAssertFalse(result.hasBusy)
            case .directBusy:
                let result = try scanner.scan([host])
                XCTAssertTrue(result.chips.isEmpty)
                XCTAssertTrue(result.hasBusy)
            case .withoutPin, .nestedStray, .nestedChildFault, .directRemove, .missingPinChild, .missingExpectedComposer, .duplicatePinChild:
                var threw = false
                do { _ = try scanner.scan([host]) } catch { threw = true }
                XCTAssertTrue(threw, "mode=\(mode) must fail closed")
            }
        }

        // P1-3: Message timeline with inert AXScrollBar sibling (direct or wrapped AXGroup) still skips cleanly,
        // while mixing an unknown button fails closed.
        let timeline = AXUIElementCreateApplication(7320)
        let tlGroup = AXUIElementCreateApplication(7321)
        let tlRow = AXUIElementCreateApplication(7322)
        let tlCol = AXUIElementCreateApplication(7323)
        let tlBar = AXUIElementCreateApplication(7324)
        enum TLMode { case directWithBar, wrappedWithBar, wrappedInnerBar, directWithBarAndStray }
        for mode in [TLMode.directWithBar, .wrappedWithBar, .wrappedInnerBar, .directWithBarAndStray] {
            let scanner = ComposerAttachmentScanner(
                read: { element, attribute in
                    if axSame(element, host) { return attribute == kAXRoleAttribute ? .ok("AXHostingView") : .missing }
                    if axSame(element, timeline) { return attribute == kAXRoleAttribute ? .ok("AXScrollArea") : .missing }
                    if axSame(element, tlGroup) { return attribute == kAXRoleAttribute ? .ok("AXGroup") : .missing }
                    if axSame(element, tlBar) { return attribute == kAXRoleAttribute ? .ok("AXScrollBar") : .missing }
                    if axSame(element, tlRow) {
                        if attribute == kAXRoleAttribute { return .ok("AXRow") }
                        if attribute == kAXSubroleAttribute { return .ok("AXTableRow") }
                    }
                    if axSame(element, tlCol) {
                        if attribute == kAXRoleAttribute { return .ok("AXColumn") }
                        if attribute == "AXIdentifier" { return .ok("content") }
                    }
                    if axSame(element, stray) {
                        if attribute == kAXRoleAttribute { return .ok("AXButton") }
                        if attribute == kAXDescriptionAttribute { return .ok("Unknown control") }
                    }
                    return .missing
                },
                actions: { _ in ([], []) },
                children: { element in
                    if axSame(element, host) { return [timeline] }
                    if axSame(element, timeline) {
                        switch mode {
                        case .directWithBar: return [tlRow, tlCol, tlBar]
                        case .wrappedWithBar: return [tlGroup, tlBar]
                        case .wrappedInnerBar: return [tlGroup]
                        case .directWithBarAndStray: return [tlRow, tlCol, tlBar, stray]
                        }
                    }
                    if axSame(element, tlGroup) {
                        return mode == .wrappedInnerBar ? [tlRow, tlCol, tlBar] : [tlRow, tlCol]
                    }
                    return []
                }
            )
            if mode == .directWithBarAndStray {
                var threw = false
                do { _ = try scanner.scan([host]) } catch { threw = true }
                XCTAssertTrue(threw, "mode=\(mode) must fail closed")
            } else {
                let res = try scanner.scan([host])
                XCTAssertTrue(res.chips.isEmpty)
                XCTAssertFalse(res.hasBusy)
            }
        }
    }
}
