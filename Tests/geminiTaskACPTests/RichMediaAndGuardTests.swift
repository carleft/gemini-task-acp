import CryptoKit
import Foundation
import SQLite3

final class RichMediaAndGuardTests {
    func runAll() throws {
        try testFollowUpDecodeAndWaitStates()
        testFollowUpMarkdownRendering()
        testFollowUpMarkdownSkipsEmptyLabels()
        testUrlsInMarkdownCases()
        try testDocumentArtifactDecodePersistAndRender()
        try testDocumentArtifactStorePermissionsAndPrune()
        try testWebSourceDecodeFallbackAndRender()
        try testUnknownF19GuardAndKnownIgnoredFields()
        try testPresenterUnknownNoteDoesNotCorruptClientAnswer()
        testEngineEmitsRichMediaOnceAtFinalization()
        testT3PresenterBlockedF52PreservesThoughts()
        testBlockedF52ElicitationReadyToFinish()
        testBlockedF52EmptyShellDoesNotEarlyFinish()
        try testCombinePreservesUnhandledWithoutWebSources()
        testBridgeContractsCompileShape()
    }

    func testFollowUpDecodeAndWaitStates() throws {
        let tree = ChatMessageProto.encodeFollowUpSuggestionsForTesting(
            header: "接下来可以",
            items: [
                (label: "方案 A", prompt: "请展开方案 A 的细节", description: "更稳妥"),
                (label: "方案 B", prompt: "请展开方案 B", description: nil),
            ],
            isMultiSelect: true
        )
        let decoded = try ChatMessageProto.decode(
            ChatMessageProto.encodeForTesting(
                messageUUID: "m52",
                text: "这是完整回答",
                chatUUID: "c52",
                completenessState: .complete,
                messageTree: tree
            )
        )
        XCTAssertTrue(decoded.hasElicitationsBlock)
        XCTAssertEqual(decoded.followUpSuggestions?.header, "接下来可以")
        XCTAssertEqual(decoded.followUpSuggestions?.items.count, 2)
        XCTAssertEqual(decoded.followUpSuggestions?.items[0].label, "方案 A")
        XCTAssertEqual(decoded.followUpSuggestions?.items[0].prompt, "请展开方案 A 的细节")
        XCTAssertEqual(decoded.followUpSuggestions?.items[0].description, "更稳妥")
        XCTAssertEqual(decoded.followUpSuggestions?.isMultiSelect, true)
        XCTAssertFalse(decoded.waitingForUserFromDB)
        XCTAssertEqual(decoded.completionSignal, .complete)

        let blocked = try ChatMessageProto.decode(
            ChatMessageProto.encodeForTesting(
                messageUUID: "m52b",
                text: "请选择",
                chatUUID: "c52",
                completenessState: .complete,
                messageTree: tree,
                remyProcessingStates: [
                    ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .blocked)
                ]
            )
        )
        XCTAssertTrue(blocked.waitingForUserFromDB)

        let unanswered = try ChatMessageProto.decode(
            ChatMessageProto.encodeForTesting(
                messageUUID: "m52c",
                text: "   ",
                chatUUID: "c52",
                completenessState: .partial,
                messageTree: tree
            )
        )
        XCTAssertTrue(unanswered.waitingForUserFromDB)

        let direct = try ChatMessageProto.decode(
            ChatMessageProto.encodeForTesting(
                messageUUID: "m52d",
                text: "done",
                chatUUID: "c52",
                completenessState: .complete,
                messageTree: ChatMessageProto.encodeFollowUpSuggestionsForTesting(
                    header: "Pick",
                    items: [(label: "One", prompt: "One", description: nil)],
                    directStringLabels: true
                )
            )
        )
        XCTAssertEqual(direct.followUpSuggestions?.items.first?.label, "One")
    }

    func testFollowUpMarkdownSkipsEmptyLabels() {
        let suggestions = DecodedFollowUpSuggestions(
            header: "Pick",
            items: [
                DecodedSuggestionItem(label: "", prompt: "skip", description: ""),
                DecodedSuggestionItem(label: "One", prompt: "one", description: ""),
                DecodedSuggestionItem(label: "Two", prompt: "two", description: ""),
            ],
            dedupKey: "skip-empty"
        )
        let markdown = BaseTurnPresenter.renderFollowUpMarkdown(suggestions)
        XCTAssertTrue(markdown.contains("1. **One**"), markdown)
        XCTAssertTrue(markdown.contains("2. **Two**"), markdown)
        XCTAssertFalse(markdown.contains("3."), markdown)
    }

    func testUrlsInMarkdownCases() {
        let found = DecodedMediaSupport.urlsInMarkdown(
            "See HTTPS://EXAMPLE.COM/a and [https://a.example](https://b.example) plus https://en.wikipedia.org/wiki/File_(disambiguation)"
        )
        XCTAssertTrue(found.contains(DecodedMediaSupport.normalizedWebURL("https://example.com/a")))
        XCTAssertTrue(found.contains(DecodedMediaSupport.normalizedWebURL("https://b.example")))
        XCTAssertTrue(found.contains(DecodedMediaSupport.normalizedWebURL("https://en.wikipedia.org/wiki/File_(disambiguation)")))
    }

    func testFollowUpMarkdownRendering() {
        let suggestions = DecodedFollowUpSuggestions(
            header: "接下来可以",
            items: [
                DecodedSuggestionItem(label: "方案 A", prompt: "请展开方案 A 的细节", description: "更稳妥"),
                DecodedSuggestionItem(label: "方案 B", prompt: "请展开方案 B", description: ""),
            ],
            isMultiSelect: true,
            dedupKey: "k"
        )
        let markdown = BaseTurnPresenter.renderFollowUpMarkdown(suggestions)
        XCTAssertTrue(markdown.contains("**接下来可以**（可多选）"), markdown)
        XCTAssertTrue(markdown.contains("1. **方案 A** — 更稳妥"), markdown)
        XCTAssertTrue(markdown.contains("2. **方案 B** — 请展开方案 B"), markdown)
    }

    func testDocumentArtifactDecodePersistAndRender() throws {
        let html = "<!DOCTYPE html><html><head></head><body>hello canvas</body></html>"
        let tree = ChatMessageProto.encodeDocumentArtifactForTesting(
            title: "月度消费与储蓄规划",
            content: html,
            artifactID: "im_30d2076e1b5a6a85",
            category: "finance/budget",
            jsonData: "{\"ok\":true}",
            statusCode: 200
        )
        let decoded = try ChatMessageProto.decode(
            ChatMessageProto.encodeForTesting(
                messageUUID: "m61",
                text: "见附件",
                chatUUID: "c61",
                completenessState: .complete,
                messageTree: tree
            )
        )
        XCTAssertEqual(decoded.documentArtifacts.count, 1)
        let artifact = decoded.documentArtifacts[0]
        XCTAssertEqual(artifact.title, "月度消费与储蓄规划")
        XCTAssertEqual(artifact.artifactID, "im_30d2076e1b5a6a85")
        XCTAssertEqual(artifact.category, "finance/budget")
        XCTAssertTrue(artifact.isHTML)
        XCTAssertEqual(artifact.statusCode, 200)
        XCTAssertTrue(artifact.hasJSONData)
        XCTAssertEqual(artifact.dedupKey, "im_30d2076e1b5a6a85")
        XCTAssertFalse(decoded.unhandledMessageTreeFields.contains(where: { $0.fieldNumber == 61 }))

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("artifact-store-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: dir) }
        DocumentArtifactStore.directoryOverride = dir
        defer { DocumentArtifactStore.directoryOverride = nil }

        let presenter = GenericTurnPresenter(turnTag: "art", artifactDirectory: dir)
        let presented = presenter.present([.documentArtifacts([artifact, artifact])], obsSeq: 1)
        let text = presented.events.compactMap { event -> String? in
            if case .richMedia(let value, _, let source, _) = event, source == .f61 { return value }
            return nil
        }.joined()
        XCTAssertTrue(text.contains("月度消费与储蓄规划"), text)
        XCTAssertTrue(text.contains("[在本地打开](file:"), text)
        XCTAssertFalse(text.contains("<!DOCTYPE html>"), text)
        XCTAssertEqual(presented.events.count, 1)

        let plain = DecodedDocumentArtifact(
            artifactID: "",
            title: "Notes",
            category: "",
            inlineContent: "plain notes",
            contentByteCount: "plain notes".utf8.count,
            isHTML: false,
            statusCode: 200,
            hasJSONData: false,
            dedupKey: "notes"
        )
        let plainPresenter = GenericTurnPresenter(turnTag: "plain")
        let plainOut = plainPresenter.present([.documentArtifacts([plain])], obsSeq: 1)
        let plainText = plainOut.events.compactMap { event -> String? in
            if case .richMedia(let value, _, _, _) = event { return value }
            return nil
        }.joined()
        XCTAssertTrue(plainText.contains("### Notes"), plainText)
        XCTAssertTrue(plainText.contains("plain notes"), plainText)

        let external = DecodedDocumentArtifact(
            artifactID: "im_ext",
            title: "External",
            category: "docs",
            inlineContent: "",
            contentByteCount: 0,
            isHTML: false,
            dedupKey: "im_ext"
        )
        let notice = BaseTurnPresenter.externalArtifactNotice(external)
        XCTAssertTrue(notice.contains("Canvas / 文档产物：External"), notice)
        XCTAssertTrue(notice.contains("分类：docs"), notice)
        XCTAssertTrue(notice.contains("ID：`im_ext`"), notice)
        XCTAssertTrue(notice.contains("外部引用"), notice)
    }

    func testWebSourceDecodeFallbackAndRender() throws {
        let sourceA = ChatMessageProto.encodeWebSourceForTesting(
            sourceID: "s1",
            siteName: "Example",
            title: "Example Title",
            url: "https://example.com/a#:~:text=hello",
            domain: "example.com",
            dedupeID: "d1"
        )
        let attachment = ChatMessageProto.encodeWebSourceForTesting(
            sourceID: "img",
            title: "shot",
            url: "",
            attachment: true
        )
        let decoded = try ChatMessageProto.decode(
            ChatMessageProto.encodeForTesting(
                messageUUID: "m22",
                text: "See https://already.example/path for details.",
                chatUUID: "c22",
                completenessState: .complete,
                webSources: [sourceA, attachment]
            )
        )
        XCTAssertEqual(decoded.webSources.count, 1)
        XCTAssertEqual(decoded.webSources[0].title, "Example Title")
        XCTAssertEqual(decoded.webSources[0].url, "https://example.com/a")
        XCTAssertEqual(decoded.webSources[0].dedupKey, "d1")

        let fallback = try ChatMessageProto.decode(
            ChatMessageProto.encodeForTesting(
                messageUUID: "m21",
                text: "search answer",
                chatUUID: "c21",
                completenessState: .complete,
                thinkingStates: [
                    ChatMessageProto.encodeThinkingStateForTesting(
                        steps: [ChatMessageProto.encodeSearchThoughtStepForTesting(
                            url: "https://news.example/story",
                            title: "Story"
                        )]
                    )
                ]
            )
        )
        XCTAssertEqual(fallback.webSources.count, 1)
        XCTAssertEqual(fallback.webSources[0].url, "https://news.example/story")
        XCTAssertEqual(fallback.webSources[0].title, "Story")

        let markdown = BaseTurnPresenter.renderWebSourcesMarkdown(
            [
                DecodedWebSource(title: "Already", url: "https://already.example/path", dedupKey: "a"),
                DecodedWebSource(title: "Example Title", url: "https://example.com/a", siteName: "Example", dedupKey: "d1"),
            ],
            answerMarkdown: "See https://already.example/path for details."
        )
        XCTAssertTrue(markdown.contains("**参考来源：**"), markdown)
        XCTAssertTrue(markdown.contains("[Example Title](https://example.com/a)"), markdown)
        XCTAssertFalse(markdown.contains("already.example"), markdown)
    }

    func testUnknownF19GuardAndKnownIgnoredFields() throws {
        XCTAssertEqual(ChatMessageProto.handledMessageTreeFields, Set<UInt64>([2, 13, 21, 24, 52, 61]))
        XCTAssertEqual(ChatMessageProto.knownIgnoredMessageTreeFields, Set<UInt64>([1, 3, 4, 5, 6, 10, 31, 33]))

        for ignored in ChatMessageProto.knownIgnoredMessageTreeFields.sorted() {
            let decoded = try ChatMessageProto.decode(
                ChatMessageProto.encodeForTesting(
                    messageUUID: "ign",
                    text: "answer",
                    chatUUID: "c",
                    completenessState: .complete,
                    messageTree: ChatMessageProto.encodeUnknownMessageTreeFieldForTesting(
                        fieldNumber: ignored,
                        payload: Data("mirror".utf8)
                    )
                )
            )
            XCTAssertTrue(decoded.unhandledMessageTreeFields.isEmpty, "ignored f\(ignored) must not trip the guard")
        }

        let unknown = try ChatMessageProto.decode(
            ChatMessageProto.encodeForTesting(
                messageUUID: "unk",
                text: "answer",
                chatUUID: "c",
                completenessState: .complete,
                messageTree: ChatMessageProto.encodeUnknownMessageTreeFieldForTesting(
                    fieldNumber: 18,
                    payload: Data(repeating: 0x11, count: 12)
                )
            )
        )
        XCTAssertEqual(unknown.unhandledMessageTreeFields.count, 1)
        XCTAssertEqual(unknown.unhandledMessageTreeFields[0].fieldNumber, 18)
        XCTAssertEqual(unknown.unhandledMessageTreeFields[0].wireType, 2)
        XCTAssertEqual(unknown.unhandledMessageTreeFields[0].byteSize, 12)

        var tree = Data()
        var block = Data()
        ProtobufWireWriter.appendBytes(38, Data([0x01, 0x02]), to: &block)
        ProtobufWireWriter.appendBytes(99, Data([0x03]), to: &block)
        ProtobufWireWriter.appendBytes(1, block, to: &tree)
        let multi = try ChatMessageProto.decode(
            ChatMessageProto.encodeForTesting(
                messageUUID: "multi",
                text: "answer",
                chatUUID: "c",
                messageTree: tree
            )
        )
        XCTAssertEqual(multi.unhandledMessageTreeFields.map(\.fieldNumber), [38, 99])
        let note = BaseTurnPresenter.renderUnknownF19Note(multi.unhandledMessageTreeFields)
        XCTAssertEqual(
            note,
            "> 注：该回复包含当前尚未适配的 Gemini 富媒体内容（type: f19.f38, f19.f99），请在 Gemini.app 中查看完整效果。"
        )
    }

    func testPresenterUnknownNoteDoesNotCorruptClientAnswer() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("trace-rich-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let tracer = TurnTrace(logDir: root.path, env: ["GEMINI_TASK_ACP_TRACE_CONTENT": "1"])
        tracer.begin(sessionId: "s", chatUUID: "c", prompt: "p", turnId: "richnote1", clientAdapter: "generic")
        let sample = TurnObservation(
            markdown: "Caption",
            stopVisible: false,
            byteSize: 7,
            replyFromDB: true,
            dbCompletion: .complete,
            unhandledMessageTreeFields: [
                UnhandledMessageTreeField(fieldNumber: 18, wireType: 2, byteSize: 12)
            ]
        )
        tracer.recordObservation(sample, obsSeq: 1)
        tracer.recordAcpSend(kind: "agent_message_chunk", text: "Caption", messageId: "msg-t", obsSeq: 1)
        let note = BaseTurnPresenter.renderUnknownF19Note(sample.unhandledMessageTreeFields)
        tracer.recordAcpSend(
            kind: "agent_message_chunk",
            text: "\n\n" + note,
            messageId: "msg-t",
            source: "unknownF19",
            obsSeq: 2
        )
        tracer.recordTurnEnd(stopReason: "end_turn", because: "db-complete", sample: sample)
        let tracePath = root.appendingPathComponent("last-trace.jsonl").path
        let trace = (try? String(contentsOfFile: tracePath, encoding: .utf8)) ?? ""
        XCTAssertTrue(trace.contains("\"answerExactMatch\":true") || trace.contains("\"answerExactMatch\": true"), trace)
        XCTAssertTrue(trace.contains("\"finalClientAnswer\":\"Caption\"") || trace.contains("\"finalClientAnswer\": \"Caption\""), trace)
        XCTAssertTrue(trace.contains("unknownF19"), trace)
    }

    func testT3PresenterBlockedF52PreservesThoughts() {
        let engine = TurnEngine(thoughtPrefix: "thought-f52", dbSettle: 0, dbCompleteSettle: 0)
        let suggestions = DecodedFollowUpSuggestions(
            header: "Choose",
            items: [DecodedSuggestionItem(label: "A", prompt: "A", description: "")],
            dedupKey: "f52-block"
        )
        let blocked = TurnObservation(
            markdown: "Pick one",
            stopVisible: false,
            byteSize: 8,
            waitingForInput: true,
            replyFromDB: true,
            dbCompletion: .streaming,
            goalStatus: .blocked,
            hasElicitationsBlock: true,
            followUpSuggestions: suggestions
        )
        let mid = engine.process(TurnEngineInput(observation: blocked, obsSeq: 1, now: 1, interrupt: .waitingForUser))
        XCTAssertEqual(mid.phase, .waitingUser)

        let t3 = T3CodeTurnPresenter(turnTag: "f52-thought")
        let thoughtAfter = TurnObservation(
            thoughtText: "Refining option wording",
            markdown: "Pick one",
            stopVisible: false,
            byteSize: 8,
            replyFromDB: true,
            dbCompletion: .streaming,
            thoughts: ["Refining option wording"]
        )
        let finished = engine.process(TurnEngineInput(observation: thoughtAfter, obsSeq: 2, now: 2))
        let presented = t3.present(finished.events, obsSeq: 2)
        XCTAssertFalse(
            presented.decisions.contains { $0.reason == "late_thought_after_answer" && $0.source == PresenterSource.f21 },
            presented.decisions.map { "\($0.reason):\($0.source?.rawValue ?? "")" }.joined()
        )
    }

    func testDocumentArtifactStorePermissionsAndPrune() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("artifact-perm-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: dir) }
        DocumentArtifactStore.directoryOverride = dir
        defer { DocumentArtifactStore.directoryOverride = nil }

        let link = dir + "/evil-link"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "/etc/passwd")
        XCTAssertNil(DocumentArtifactStore.save(content: "x", isHTML: false, directory: link))

        let big = String(repeating: "x", count: DecodedMediaSupport.maxArtifactBytes + 64)
        XCTAssertNil(DocumentArtifactStore.save(content: big, isHTML: false, directory: dir))
        let notice = BaseTurnPresenter.inlineArtifactSaveFailedNotice(
            DecodedDocumentArtifact(
                artifactID: "",
                title: "Big",
                category: "",
                inlineContent: big,
                contentByteCount: big.utf8.count,
                isHTML: true,
                dedupKey: "big"
            )
        )
        XCTAssertTrue(notice.contains("本地保存失败"), notice)

        for index in 0..<(DecodedMediaSupport.maxArtifactFiles + 3) {
            _ = DocumentArtifactStore.save(content: "body-\(index)", isHTML: false, directory: dir)
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        let kept = names.filter { !$0.hasPrefix(".") && !$0.contains(".tmp-") }.count
        XCTAssertTrue(kept <= DecodedMediaSupport.maxArtifactFiles + 1)
    }

    func testBlockedF52EmptyShellDoesNotEarlyFinish() {
        let engine = TurnEngine(thoughtPrefix: "blocked-f52-shell", dbSettle: 0, dbCompleteSettle: 0)
        let shell = TurnObservation(
            markdown: "Choose",
            stopVisible: false,
            byteSize: 6,
            waitingForInput: true,
            replyFromDB: true,
            dbCompletion: .streaming,
            goalStatus: .blocked,
            hasElicitationsBlock: true,
            followUpSuggestions: nil
        )
        let waiting = engine.process(
            TurnEngineInput(observation: shell, obsSeq: 1, now: 1, interrupt: .waitingForUser)
        )
        XCTAssertEqual(waiting.phase, .waitingUser)
        XCTAssertFalse(waiting.readyToFinish, "TurnExecutor must not early-finish on empty f52 shell")
        XCTAssertFalse(waiting.canFinish)
        let premature = engine.finish(
            TurnEngineInput(observation: shell, obsSeq: 2, now: 2, commitFinal: true)
        )
        XCTAssertFalse(premature.canFinish)
        XCTAssertFalse(
            premature.events.contains { if case .turnEnded = $0 { return true }; return false },
            "empty f52 shell must not end the turn"
        )

        let populated = TurnObservation(
            markdown: "Choose",
            stopVisible: false,
            byteSize: 6,
            waitingForInput: true,
            replyFromDB: true,
            dbCompletion: .streaming,
            goalStatus: .blocked,
            hasElicitationsBlock: true,
            followUpSuggestions: DecodedFollowUpSuggestions(
                header: "Next",
                items: [DecodedSuggestionItem(label: "A", prompt: "a", description: "")],
                dedupKey: "populated"
            )
        )
        let streaming = engine.process(
            TurnEngineInput(observation: populated, obsSeq: 3, now: 3, interrupt: .waitingForUser)
        )
        XCTAssertTrue(
            streaming.events.contains { if case .followUpSuggestions = $0 { return true }; return false },
            streaming.events.debugDescription
        )
        XCTAssertTrue(streaming.readyToFinish, "TurnExecutor may finish once populated f52 options arrive")
        let finished = engine.finish(
            TurnEngineInput(observation: populated, obsSeq: 4, now: 4, commitFinal: true)
        )
        XCTAssertTrue(finished.canFinish)
        XCTAssertEqual(finished.because, "waitingForUser")
        XCTAssertTrue(
            finished.events.contains { if case .turnEnded(let reason) = $0 { return reason == "waitingForUser" }; return false }
        )
    }

    func testCombinePreservesUnhandledWithoutWebSources() throws {
        let fixture = try RichMediaReplyFixture.make()
        defer { fixture.cleanup() }
        let tree = ChatMessageProto.encodeUnknownMessageTreeFieldForTesting(
            fieldNumber: 18,
            payload: Data(repeating: 0x22, count: 12)
        )
        try fixture.insertAssistant(
            pk: 901,
            chatUUID: "c_unk_no_web",
            index: 1,
            text: "answer with widget",
            completenessState: .complete,
            messageTree: tree
        )
        let read = fixture.decryptor.readLatestReply(chatUUID: "c_unk_no_web", afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let snapshot) = read else {
            TestLog.fail("expected decrypt, got \(read)")
            return
        }
        XCTAssertTrue(snapshot.webSources.isEmpty)
        XCTAssertEqual(snapshot.unhandledMessageTreeFields.count, 1)
        XCTAssertEqual(snapshot.unhandledMessageTreeFields[0].fieldNumber, 18)

        var state = TurnReplyState()
        let obs = DBTurnCoordinator.observation(
            state: &state,
            result: .decrypted(snapshot),
            approval: nil,
            baselineByteSize: snapshot.byteSize,
            log: { _ in }
        )
        XCTAssertEqual(obs.unhandledMessageTreeFields.count, 1)
        XCTAssertEqual(obs.unhandledMessageTreeFields[0].fieldNumber, 18)
    }

    func testBlockedF52ElicitationReadyToFinish() {
        let engine = TurnEngine(thoughtPrefix: "blocked-f52", dbSettle: 0, dbCompleteSettle: 0)
        let sample = TurnObservation(
            markdown: "Choose",
            stopVisible: false,
            byteSize: 6,
            waitingForInput: true,
            replyFromDB: true,
            dbCompletion: .streaming,
            goalStatus: .blocked,
            hasElicitationsBlock: true,
            followUpSuggestions: DecodedFollowUpSuggestions(
                header: "Next",
                items: [DecodedSuggestionItem(label: "A", prompt: "a", description: "")],
                dedupKey: "x"
            )
        )
        _ = engine.process(TurnEngineInput(observation: sample, obsSeq: 1, now: 1, interrupt: .waitingForUser))
        let finished = engine.finish(TurnEngineInput(observation: sample, obsSeq: 2, now: 2, commitFinal: true))
        XCTAssertTrue(finished.canFinish)
        XCTAssertEqual(finished.because, "waitingForUser")
        XCTAssertTrue(finished.events.contains { if case .turnEnded(let reason) = $0 { return reason == "waitingForUser" }; return false })
    }

    func testEngineEmitsRichMediaOnceAtFinalization() {
        let engine = TurnEngine(thoughtPrefix: "thought-rich", dbSettle: 0, dbCompleteSettle: 0)
        var sample = TurnObservation(
            markdown: "Hello",
            stopVisible: false,
            byteSize: 5,
            replyFromDB: true,
            dbCompletion: .complete
        )
        sample.followUpSuggestions = DecodedFollowUpSuggestions(
            header: "Next",
            items: [DecodedSuggestionItem(label: "A", prompt: "A", description: "")],
            dedupKey: "f52"
        )
        sample.unhandledMessageTreeFields = [
            UnhandledMessageTreeField(fieldNumber: 18, wireType: 2, byteSize: 4)
        ]
        _ = engine.process(TurnEngineInput(observation: sample, obsSeq: 1, now: 1))
        let finished = engine.finish(TurnEngineInput(observation: sample, obsSeq: 2, now: 2, commitFinal: true))
        let followUps = finished.events.filter { if case .followUpSuggestions = $0 { return true }; return false }
        let notes = finished.events.filter { if case .unknownF19Note = $0 { return true }; return false }
        XCTAssertEqual(followUps.count, 1)
        XCTAssertEqual(notes.count, 1)
        XCTAssertEqual(finished.update.emitted, finished.update.authoritative)
        XCTAssertEqual(finished.update.emitted, "Hello")

        let again = engine.finish(TurnEngineInput(observation: sample, obsSeq: 3, now: 3, commitFinal: true))
        XCTAssertFalse(again.events.contains { if case .unknownF19Note = $0 { return true }; return false })
        XCTAssertFalse(again.events.contains { if case .followUpSuggestions = $0 { return true }; return false })
    }

    func testBridgeContractsCompileShape() {
        let attachment = PromptAttachment(
            fileURL: URL(fileURLWithPath: "/tmp/demo.png"),
            mimeType: "image/png",
            displayName: "demo.png",
            byteCount: 12,
            isTemporary: true
        )
        XCTAssertEqual(attachment.displayName, "demo.png")
        let block = UnhandledPromptBlock(type: "image", mimeType: "image/png", hasData: true, hasURI: false, byteHint: 12)
        XCTAssertEqual(block.type, "image")
        XCTAssertTrue(block.hasData)
    }
}

private final class RichMediaTestKeystore: KeyProviding {
    let key: SymmetricKey

    init(key: SymmetricKey) {
        self.key = key
    }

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

private struct RichMediaReplyFixture {
    var dir: URL
    var path: String
    var decryptor: ChatMessageDecryptor
    private let key = SymmetricKey(data: Data(repeating: 0x42, count: 32))

    static func make() throws -> RichMediaReplyFixture {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rich-media-reply-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("ChatInfo2.store").path
        try createEmptyStore(at: path)
        let store = PersistentChatStore(pathProvider: { path }, pathRefreshInterval: 15)
        let keystore = RichMediaTestKeystore(key: SymmetricKey(data: Data(repeating: 0x42, count: 32)))
        let decryptor = ChatMessageDecryptor(chatStore: store, keystore: keystore)
        return RichMediaReplyFixture(dir: dir, path: path, decryptor: decryptor)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: dir)
    }

    func insertAssistant(
        pk: Int64,
        chatUUID: String,
        index: Int,
        text: String,
        completenessState: ChatMessageCompletenessState? = nil,
        messageTree: Data? = nil
    ) throws {
        let rowUUID = "m\(pk)"
        let proto = ChatMessageProto.encodeForTesting(
            messageUUID: rowUUID,
            text: text,
            chatUUID: chatUUID,
            completenessState: completenessState,
            messageTree: messageTree
        )
        var nonce = Data(repeating: 0, count: 12)
        nonce[0] = UInt8(truncatingIfNeeded: pk)
        let blob = try ArgoCrypt.encryptForTesting(plaintext: proto, key: key, nonce: nonce)
        try exec("""
        INSERT INTO ZCHATMESSAGESTOREDMODEL
          (Z_PK, Z_OPT, ZCHATUUID, ZISUSERTURN, ZMESSAGEINDEX, ZBYTESIZE, ZMESSAGEUUID, ZHASTASKARTIFACTS, ZENCRYPTEDPROTOBYTES)
        VALUES (\(pk), 1, '\(chatUUID)', 0, \(index), \(blob.count), '\(rowUUID)', 0, \(richMediaHexLiteral(blob)));
        """)
    }

    private func exec(_ sql: String) throws {
        var db: OpaquePointer?
        let openCode = sqlite3_open(path, &db)
        guard openCode == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            throw NSError(domain: "RichMediaReplyFixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "sqlite3_open failed"])
        }
        defer { sqlite3_close(db) }
        let code = sqlite3_exec(db, sql, nil, nil, nil)
        guard code == SQLITE_OK else {
            throw NSError(
                domain: "RichMediaReplyFixture",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))]
            )
        }
    }

    private static func createEmptyStore(at path: String) throws {
        var db: OpaquePointer?
        let openCode = sqlite3_open(path, &db)
        guard openCode == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            throw NSError(domain: "RichMediaReplyFixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "sqlite3_open failed"])
        }
        defer { sqlite3_close(db) }
        let sql = """
        PRAGMA journal_mode=WAL;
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
        """
        let code = sqlite3_exec(db, sql, nil, nil, nil)
        guard code == SQLITE_OK else {
            throw NSError(domain: "RichMediaReplyFixture", code: 2, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
    }
}

private func richMediaHexLiteral(_ data: Data) -> String {
    "X'\(data.map { String(format: "%02x", $0) }.joined())'"
}
