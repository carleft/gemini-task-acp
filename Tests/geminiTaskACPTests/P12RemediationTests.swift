import Foundation

final class P12RemediationTests {
    func runAll() throws {
        try testInstructionsPreservePreambleAndUnknownSection()
        try testInstructionsPreserveUnknownSectionAfterInteractionMode()
        try testRuntimeInfoStripsHarnessKeepsTimezone()
        try testRuntimeInfoPreservesTimezoneAndEgContinuation()
        try testUserRequestAmbiguousCloseSkipsCompaction()
        try testUserRequestCommentAndFooterCases()
        try testInferACPKindTable()
        try testDistinctFullArtifactsSameTitleStaySeparate()
        try testStubThenFullWithIdMerges()
        try testThoughtHistoryMatchesClientChunksThreeFrames()
        try testLimitRewriteThroughTurnEngine()
        try testShorterTruePrefixPromotesAfterFiveCompleteObservations()
        try testBriefShorterGlitchDoesNotPromote()
        try testDBReplyCombinerPropagatesToolTruncation()
        try testGenericPresenterRepeatedCheckingTitle()
        try testStateDirEndToEndInjectedRoots()
        try testPerSessionInferredAdapterInterleaved()
        try testSelectorHonorsInjectedRawPromptMode()
        try testSessionScopedAdapterDoesNotUpgradeProcessAdapter()
        try testLimitRewriteEmitsRevisionNotice()
        try testThoughtAppendUsesPriorMessageIdBeforeNewTitle()
        try testArtifactStubThenFullMergesByTitle()
        try testFencedArtifactPrefersNewerLongerContent()
        try testToolCallMergeTruncationPropagates()
        try testDeleteFileWithCatalogActionIsDelete()
        try testRuntimeMediaRootsUseInjectedStateDir()
        try testProtectedRehitPathSurvivesPruneAtCapacity()
        try testF21RepeatedTitleStepsBothPreserved()
        try testUndeliverableImageDoesNotEndThinking()
        try testCodeArtifactRendersInFence()
        try testMarkdownLinkEscapesSpacesAndParens()
        try testResourceUriPlusBlobKeepsUriAndUnhandled()
        try testPromptTextNegotiationBlocks()
        try testFollowUpRuntimeInfoClientParity()
    }

    func testPromptTextNegotiationBlocks() throws {
        let resource: [String: Any] = ["uri": "file:///tmp/a.py", "text": "print(1)"]
        let blocks: [Any] = [
            ["type": "text", "text": "hello"],
            ["type": "resource", "resource": resource],
            ["type": "resource_link", "uri": "file:///tmp/b.py", "name": "b.py"],
        ]
        XCTAssertEqual(
            AcpCodec.promptText(blocks),
            "hello\n\nprint(1)\n\nb.py file:///tmp/b.py"
        )
    }

    func testInstructionsPreservePreambleAndUnknownSection() throws {
        let inner = """
        Release notes: keep this preamble.

        ## T3 Code interaction mode: edit

        Keep me compact
        """
        let block = "<t3_code_instructions>\n\(inner)\n</t3_code_instructions>"
        let prompt = "<user_request>hi</user_request>\n\(block)"
        let out = T3CodeClientAdapter(environment: [:]).preparePromptDetailed(prompt).text
        XCTAssertTrue(out.contains("Release notes: keep this preamble."))
    }

    func testInstructionsPreserveUnknownSectionAfterInteractionMode() throws {
        let inner = """
        ## T3 Code interaction mode: edit

        Keep me compact

        ## T3 Code safety rules

        Never delete production data.
        """
        let block = "<t3_code_instructions>\n\(inner)\n</t3_code_instructions>"
        let prompt = "<user_request>hi</user_request>\n\(block)"
        let out = T3CodeClientAdapter(environment: [:]).preparePromptDetailed(prompt).text
        XCTAssertTrue(out.contains("## T3 Code safety rules"))
        XCTAssertTrue(out.contains("Never delete production data."))
    }

    func testRuntimeInfoStripsHarnessKeepsTimezone() throws {
        let harness =
            "In case you're asked: you are running in T3 Code through the Cursor harness, as Gemini 3.1 Pro. No need to mention this otherwise."
        let inner = "\(harness) Write dates in local time, as shown in the sidebar. Keep replies short. Asia/Shanghai (e.g. UTC+8)."
        let block = "<runtime_info>\(inner)</runtime_info>"
        let prompt = "<user_request>x</user_request>\n\(block)"
        let out = T3CodeClientAdapter(environment: [:]).preparePromptDetailed(prompt).text
        XCTAssertFalse(out.contains("Gemini 3.1 Pro"))
        XCTAssertTrue(out.contains("as shown in the sidebar"))
        XCTAssertTrue(out.contains("Asia/Shanghai"))
        XCTAssertTrue(out.contains("UTC+8"))
    }

    func testRuntimeInfoPreservesTimezoneAndEgContinuation() throws {
        let inner = "Timezone is UTC+8 (e.g. Asia/Shanghai). Link files with absolute paths in Markdown."
        let block = "<runtime_info>\(inner)</runtime_info>"
        let prompt = "<user_request>x</user_request>\n\(block)"
        let out = T3CodeClientAdapter(environment: [:]).preparePromptDetailed(prompt).text
        XCTAssertTrue(out.contains("UTC+8"))
        XCTAssertTrue(out.contains("e.g. Asia/Shanghai"))
        XCTAssertTrue(out.contains("absolute paths"))
    }

    func testUserRequestAmbiguousCloseSkipsCompaction() throws {
        let prompt = """
        <user_request>a</user_request>
        b</user_request>
        c</user_request>
        <t3_code_instructions>
        ## T3 Code interaction mode: edit
        x
        </t3_code_instructions>
        """ + String(repeating: "pad ", count: 200)
        let result = T3CodeClientAdapter(environment: [:]).preparePromptDetailed(prompt)
        XCTAssertEqual(result.compactSkipReason, "ambiguous_user_request_close")
        XCTAssertEqual(result.text, prompt)
    }

    func testUserRequestCommentAndFooterCases() throws {
        try testUserRequestCloseInsideRuntimeInfoIgnored()
        try testUserRequestCloseInsideCommentAfterTextIgnored()
        try testUserRequestCloseInFooterDoesNotSwallowRuntimeInfo()
        try testUserRequestTwoPlausibleOuterClosesAmbiguous()
    }

    func testUserRequestCloseInsideRuntimeInfoIgnored() throws {
        let tail = "<t3_code_instructions>\n## T3 Code interaction mode: edit\n\n" +
            String(repeating: "detail ", count: 120) + "\n</t3_code_instructions>"
        let prompt = "<user_request>body</user_request>\n<runtime_info>mention </user_request></runtime_info>\n" + tail +
            "\n" + String(repeating: "z", count: 600)
        let out = T3CodeClientAdapter(environment: [:]).preparePromptDetailed(prompt)
        XCTAssertNotEqual(out.compactSkipReason, "ambiguous_user_request_close")
        XCTAssertTrue(out.text.contains("<runtime_info>mention </user_request></runtime_info>"))
        XCTAssertTrue(out.text.contains("mention </user_request>"))
    }

    func testUserRequestCloseInsideCommentAfterTextIgnored() throws {
        let pad = String(repeating: "z", count: 600)
        let prompt = """
        <user_request>body</user_request>
        Note:
        <!-- literal </user_request>
        -->
        <runtime_info>tz</runtime_info>
        <t3_code_instructions>
        ## T3 Code interaction mode: edit
        x
        </t3_code_instructions>
        """ + pad
        let out = T3CodeClientAdapter(environment: [:]).preparePromptDetailed(prompt)
        XCTAssertNil(out.compactSkipReason)
        XCTAssertTrue(out.text.contains("<runtime_info>tz</runtime_info>"))
        XCTAssertTrue(out.text.contains("Note:"))
    }

    func testUserRequestCloseInFooterDoesNotSwallowRuntimeInfo() throws {
        let pad = String(repeating: "z", count: 600)
        let prompt = """
        <user_request>body</user_request>
        footer: literal </user_request> here
        <runtime_info>tz</runtime_info>
        <t3_code_instructions>
        ## T3 Code interaction mode: edit
        x
        </t3_code_instructions>
        """ + pad
        let out = T3CodeClientAdapter(environment: [:]).preparePromptDetailed(prompt)
        XCTAssertNil(out.compactSkipReason)
        XCTAssertTrue(out.text.contains("<runtime_info>tz</runtime_info>"))
    }

    func testUserRequestTwoPlausibleOuterClosesAmbiguous() throws {
        let prompt = """
        <user_request>a</user_request>
        b</user_request>
        <runtime_info>tz</runtime_info>
        <t3_code_instructions>
        ## T3 Code interaction mode: edit
        x
        </t3_code_instructions>
        """ + String(repeating: "pad ", count: 200)
        let out = T3CodeClientAdapter(environment: [:]).preparePromptDetailed(prompt)
        XCTAssertEqual(out.compactSkipReason, "ambiguous_user_request_close")
        XCTAssertEqual(out.text, prompt)
    }

    func testSelectorHonorsInjectedRawPromptMode() throws {
        let env = [T3CodeClientAdapter.promptModeKey: "raw"]
        let adapter = ClientAdapterRegistry.select(clientTitle: "", clientName: "t3-code", environment: env)
        let short = "<user_request>x</user_request>"
        XCTAssertEqual(adapter.preparePromptDetailed(short).text, short)
        let long = makeLongT3Envelope()
        XCTAssertEqual(adapter.preparePromptDetailed(long).text, long)
    }

    func testSessionScopedAdapterDoesNotUpgradeProcessAdapter() throws {
        XCTAssertEqual(
            ClientAdapterRegistry.sessionScopedAdapter(
                processAdapterID: "generic",
                environment: [:],
                params: [:],
                prompt: "<t3_code_instructions>x</t3_code_instructions>",
                overrideLocked: false
            )?.id,
            "t3"
        )
    }

    func testLimitRewriteEmitsRevisionNotice() {
        let notice = L10n.streamingEarlierTextRevisionNotice(locale: .en)
        var engine = StreamingDiffEngine(lineBuffered: false, revisionNotice: notice)
        let sample1 = StreamSample(text: "Limit: 20", stopVisible: false, byteSize: 10, now: 0)
        _ = engine.push(sample1)
        let sample2 = StreamSample(text: "Limit: 10", stopVisible: false, byteSize: 10, now: 0.2)
        let hold = engine.push(sample2)
        XCTAssertTrue(hold.holding)
        let sample3 = StreamSample(text: "Limit: 10", stopVisible: false, byteSize: 10, now: 0.4)
        let done = engine.push(sample3, commitFinal: false, failedTurn: false)
        XCTAssertTrue(done.delta.contains(notice))
        XCTAssertTrue(done.delta.contains("Limit: 10"))
        XCTAssertEqual(engine.emitted, "Limit: 10")
    }

    func testLimitRewriteThroughTurnEngine() {
        let notice = L10n.streamingEarlierTextRevisionNotice(locale: .en)
        let engine = TurnEngine(dbSettle: 0, dbCompleteSettle: 0)
        let first = TurnObservation(
            markdown: "Limit: 20 requests per minute for each API key.\n",
            stopVisible: false,
            byteSize: 48,
            dbCompletion: .complete
        )
        let rewrite = TurnObservation(
            markdown: "Limit: 10 requests per minute for each API key.\n",
            stopVisible: false,
            byteSize: 48,
            dbCompletion: .complete
        )
        let hold = engine.process(TurnEngineInput(observation: first, obsSeq: 1, now: 1))
        XCTAssertFalse(hold.update.delta.isEmpty)
        let held = engine.process(TurnEngineInput(observation: rewrite, obsSeq: 2, now: 2))
        XCTAssertTrue(held.update.holding)
        let released = engine.process(TurnEngineInput(observation: rewrite, obsSeq: 3, now: 3))
        let delivered = released.events.compactMap { ev -> String? in
            if case .answerDelta(let text, _, let update) = ev { _ = update; return text }
            return nil
        }.joined()
        XCTAssertTrue(delivered.contains(notice))
        XCTAssertTrue(delivered.contains("Limit: 10"))
    }

    func testShorterTruePrefixPromotesAfterFiveCompleteObservations() {
        let notice = L10n.streamingEarlierTextRevisionNotice(locale: .en)
        var engine = StreamingDiffEngine(
            lineBuffered: false,
            revisionNotice: notice
        )
        let long = "Alpha line " + String(repeating: "detail ", count: 30)
        let short = "Alpha line"
        _ = engine.push(StreamSample(
            text: long,
            stopVisible: false,
            byteSize: long.utf8.count,
            now: 0,
            dbReplyComplete: true
        ))
        var last = StreamUpdate(delta: "", emitted: long, authoritative: long, finished: false, ignoredGlitch: false)
        for i in 1...StreamingDiffEngine.shorterPrefixStableThreshold {
            last = engine.push(StreamSample(
                text: short,
                stopVisible: false,
                byteSize: short.utf8.count,
                now: Double(i) * 0.2,
                dbReplyComplete: true
            ))
        }
        XCTAssertFalse(last.ignoredGlitch)
        XCTAssertEqual(engine.emitted, short)
        XCTAssertTrue(last.delta.contains(notice) || last.delta.contains(short))
    }

    func testBriefShorterGlitchDoesNotPromote() {
        var engine = StreamingDiffEngine(lineBuffered: false)
        let long = "Alpha line " + String(repeating: "detail ", count: 30)
        let short = "Alpha line"
        let glitch = "Alpha lin"
        _ = engine.push(StreamSample(text: long, stopVisible: false, byteSize: long.utf8.count, now: 0, dbReplyComplete: true))
        for i in 1...3 {
            _ = engine.push(StreamSample(text: short, stopVisible: false, byteSize: short.utf8.count, now: Double(i), dbReplyComplete: true))
        }
        _ = engine.push(StreamSample(text: glitch, stopVisible: false, byteSize: glitch.utf8.count, now: 4, dbReplyComplete: true))
        _ = engine.push(StreamSample(text: long, stopVisible: false, byteSize: long.utf8.count, now: 5, dbReplyComplete: true))
        XCTAssertEqual(engine.emitted, long)
    }

    func testThoughtAppendUsesPriorMessageIdBeforeNewTitle() {
        var stream = ThoughtStream(idPrefix: "thought-t", dedupAcrossTurn: false)
        _ = stream.pushChunks("Checking file")
        let chunks = stream.pushChunks("Checking filesystem\nRead docs")
        XCTAssertFalse(chunks.isEmpty)
        XCTAssertEqual(chunks.first?.messageId, "thought-t")
    }

    func testThoughtHistoryMatchesClientChunksThreeFrames() {
        var stream = ThoughtStream(idPrefix: "thought-t", dedupAcrossTurn: false)
        var client = ""
        for frame in [
            "Checking file",
            "Read docs\nChecking filesystem",
            "Read docs\nChecking filesystem layout",
        ] {
            let chunks = stream.pushChunks(frame)
            for chunk in chunks {
                client += chunk.text
            }
            XCTAssertEqual(client, stream.history)
        }
    }

    func testArtifactStubThenFullMergesByTitle() throws {
        let stub = DecodedDocumentArtifact(
            artifactID: "", title: "Plan", category: "", inlineContent: "", contentByteCount: 0,
            isHTML: false, statusCode: nil, hasJSONData: false, dedupKey: "", fileExtension: "md", externalURL: nil
        )
        let full = DecodedDocumentArtifact(
            artifactID: "", title: "Plan", category: "", inlineContent: "# Title", contentByteCount: 7,
            isHTML: false, statusCode: nil, hasJSONData: false, dedupKey: "", fileExtension: "md", externalURL: nil
        )
        let merged = DecodedMediaSupport.mergeDocumentArtifacts([stub], [full])
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged[0].inlineContent, "# Title")
    }

    func testFencedArtifactPrefersNewerLongerContent() throws {
        let old = DecodedDocumentArtifact(
            artifactID: "a1", title: "Doc", category: "", inlineContent: "short", contentByteCount: 5,
            isHTML: false, statusCode: nil, hasJSONData: false, dedupKey: "a1", fileExtension: "md", externalURL: nil
        )
        let newer = DecodedDocumentArtifact(
            artifactID: "a1", title: "Doc", category: "", inlineContent: "```swift\n" + String(repeating: "x", count: 80) + "\n```",
            contentByteCount: 90, isHTML: false, statusCode: nil, hasJSONData: false, dedupKey: "a1", fileExtension: "md", externalURL: nil
        )
        let merged = DecodedMediaSupport.mergeDocumentArtifacts([old], [newer])
        XCTAssertEqual(merged.count, 1)
        XCTAssertTrue(merged[0].inlineContent.contains("```"))
    }

    func testToolCallMergeTruncationPropagates() {
        var calls: [DecodedToolCall] = []
        for i in 0..<6 {
            calls.append(DecodedToolCall(toolCallId: "id-\(i)", name: "t", action: "a\(i)"))
        }
        let result = DecodedMediaSupport.mergeToolCallsDetailed([], calls, cap: 4)
        XCTAssertEqual(result.calls.count, 4)
        XCTAssertTrue(result.truncated)
    }

    func testDeleteFileWithCatalogActionIsDelete() {
        XCTAssertEqual(DecodedMediaSupport.inferACPKind(name: "delete_file", action: "delete catalog.json"), "delete")
    }

    func testInferACPKindTable() {
        XCTAssertEqual(DecodedMediaSupport.inferACPKind(name: "list_dir", action: ""), "read")
        XCTAssertEqual(DecodedMediaSupport.inferACPKind(name: "open_file", action: ""), "read")
        XCTAssertEqual(DecodedMediaSupport.inferACPKind(name: "", action: "Reading config"), "read")
        XCTAssertEqual(DecodedMediaSupport.inferACPKind(name: "", action: "Editing main.swift"), "edit")
        XCTAssertEqual(DecodedMediaSupport.inferACPKind(name: "edit_file", action: "remove unused imports"), "edit")
        XCTAssertEqual(DecodedMediaSupport.inferACPKind(name: "delete_file", action: "delete search_index.json"), "delete")
        XCTAssertEqual(DecodedMediaSupport.inferACPKind(name: "delete_file", action: "delete http_client.py"), "delete")
        XCTAssertEqual(DecodedMediaSupport.inferACPKind(name: "delete_file", action: "delete catalog.json"), "delete")
    }

    func testDistinctFullArtifactsSameTitleStaySeparate() {
        let a = DecodedDocumentArtifact(
            artifactID: "", title: "main.py", category: "", inlineContent: "print(1)", contentByteCount: 8,
            isHTML: false, statusCode: nil, hasJSONData: false, dedupKey: "", fileExtension: "py", externalURL: nil
        )
        let b = DecodedDocumentArtifact(
            artifactID: "", title: "main.py", category: "", inlineContent: "print(2)", contentByteCount: 8,
            isHTML: false, statusCode: nil, hasJSONData: false, dedupKey: "", fileExtension: "py", externalURL: nil
        )
        let merged = DecodedMediaSupport.mergeDocumentArtifacts([a], [b])
        XCTAssertEqual(merged.count, 2)
    }

    func testStubThenFullWithIdMerges() {
        let stub = DecodedDocumentArtifact(
            artifactID: "", title: "main.py", category: "", inlineContent: "", contentByteCount: 0,
            isHTML: false, statusCode: nil, hasJSONData: false, dedupKey: "", fileExtension: "py", externalURL: nil
        )
        let full = DecodedDocumentArtifact(
            artifactID: "aid-1", title: "main.py", category: "", inlineContent: "x = 1", contentByteCount: 5,
            isHTML: false, statusCode: nil, hasJSONData: false, dedupKey: "aid-1", fileExtension: "py", externalURL: nil
        )
        XCTAssertEqual(DecodedMediaSupport.mergeDocumentArtifacts([stub], [full]).count, 1)
    }

    func testDBReplyCombinerPropagatesToolTruncation() {
        var calls: [DecodedToolCall] = []
        for i in 0..<(DecodedMediaSupport.maxToolCallsPerRow + 4) {
            calls.append(DecodedToolCall(toolCallId: "c-\(i)", name: "tool", action: "a"))
        }
        var cached = CachedDecodedRow(
            chatUUID: "c1", pk: 1, opt: 1, messageIndex: 1, byteSize: 4, hasTaskArtifacts: false,
            text: "ok", normalizedText: "ok", activityBlockCount: 0, thoughtField19Count: 0, thoughtField21Count: 0,
            topLevelVarints: [:], keyVersion: 1, cipherBytes: 4, plainBytes: 4, thoughtLines: [],
            completionSignal: .complete, completenessLabel: "complete", segmentLabel: "final", wasStopped: false,
            abortReasonLabel: "", deliveryStatusLabel: "", deliveryStatusCode: nil, hasDeliveryFailure: false,
            deliveryFailureRetryable: false, hasNonUserAbort: false, waitingForUser: false, hasToolConsentBlock: false,
            hasElicitationsBlock: false, goalStatusLabel: "done", modelName: "Neon", remyToolCalls: calls
        )
        let snap = DBReplySnapshotCombiner.combine([cached])
        XCTAssertTrue(snap.toolCallsDisplayTruncated)
        XCTAssertEqual(snap.remyToolCalls.count, DecodedMediaSupport.maxToolCallsPerRow)
    }

    func testGenericPresenterRepeatedCheckingTitle() throws {
        let presenter = GenericTurnPresenter(turnTag: "p12g", locale: .en)
        var presented: [AcpPresentedEvent] = []
        var decisions: [PresenterDecision] = []
        presenter.handleThought(line: "Checking", isAppend: false, obsSeq: 1, presented: &presented, decisions: &decisions)
        presenter.handleThought(line: "Reading", isAppend: false, obsSeq: 2, presented: &presented, decisions: &decisions)
        presenter.handleThought(line: "Checking", isAppend: false, obsSeq: 3, presented: &presented, decisions: &decisions)
        presenter.handleThought(line: " tests", isAppend: true, obsSeq: 4, presented: &presented, decisions: &decisions)
        let thoughts = presented.compactMap { ev -> String? in
            if case .thought(let text, _, _, _) = ev { return text }
            return nil
        }.joined()
        XCTAssertTrue(thoughts.contains("Checking"))
        XCTAssertTrue(thoughts.contains(" tests"))
    }

    func testStateDirEndToEndInjectedRoots() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("p12-e2e-\(UUID().uuidString)", isDirectory: true)
        let state = root.appendingPathComponent("bridge", isDirectory: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        let env = ["GEMINI_TASK_ACP_STATE_DIR": state.path]
        let imageDir = GeneratedImageMediaStore.defaultDirectory(environment: env)
        let artifactDir = DocumentArtifactStore.defaultDirectory(environment: env)
        XCTAssertTrue(imageDir.contains("/bridge/media"))
        XCTAssertTrue(artifactDir.contains("/bridge/artifacts"))
        DocumentArtifactStore.directoryOverride = artifactDir
        defer { DocumentArtifactStore.directoryOverride = nil }
        XCTAssertNotNil(DocumentArtifactStore.save(content: "probe", isHTML: false, fileExtension: "txt", environment: env))
        XCTAssertTrue(FileManager.default.fileExists(atPath: artifactDir))
    }

    func testPerSessionInferredAdapterInterleaved() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("p12-adapt-\(UUID().uuidString)", isDirectory: true)
        let cwd = root.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
        let driver = MockAgentDriver()
        let transport = RecordingTransport()
        let runtimeHarness =
            "In case you're asked: you are running in T3 Code through the Cursor harness, as Neon. No need to mention this otherwise."
        let runtimeFollowUp = """
        <user_request>plain follow-up</user_request>

        <runtime_info>\(runtimeHarness) keep tz</runtime_info>
        """
        let genericPlain = "<user_request>generic only</user_request>"
        withEnvironment(
            ["GEMINI_TASK_ACP_TURN_TIMEOUT": "5"],
            clearing: [
                "T3CODE_HOME",
                "T3CODE_THREAD_ID",
                "GEMINI_TASK_ACP_CLIENT_ADAPTER",
                "GEMINI_TASK_ACP_T3_PROMPT_MODE",
            ]
        ) {
            let server = AcpSessionServer(driver: driver, sessions: store, mock: false, transport: transport)
            server.handle([
                "jsonrpc": "2.0", "id": 1, "method": "initialize",
                "params": ["protocolVersion": 1, "clientInfo": ["name": "acp", "title": "ACP"]],
            ])
            XCTAssertEqual(server.currentAdapter().id, "generic")

            server.handle([
                "jsonrpc": "2.0", "id": 2, "method": "session/new",
                "params": ["cwd": cwd.path, "mcpServers": []],
            ])
            let sessionS1 = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
            XCTAssertFalse(sessionS1.isEmpty)
            XCTAssertNil(store.get(sessionS1)?.inferredAdapterId)

            server.handle([
                "jsonrpc": "2.0", "id": 3, "method": "session/new",
                "params": ["cwd": cwd.path, "mcpServers": []],
            ])
            let sessionS2 = ((transport.response(id: 3)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
            XCTAssertFalse(sessionS2.isEmpty)
            XCTAssertNil(store.get(sessionS2)?.inferredAdapterId)

            server.handle([
                "jsonrpc": "2.0", "id": 4, "method": "session/prompt",
                "params": ["sessionId": sessionS1, "prompt": [["type": "text", "text": makeLongT3Envelope()]]],
            ])
            XCTAssertNotNil(transport.waitForResponse(id: 4, timeout: 5))
            XCTAssertEqual(store.get(sessionS1)?.inferredAdapterId, "t3")

            server.handle([
                "jsonrpc": "2.0", "id": 5, "method": "session/prompt",
                "params": ["sessionId": sessionS1, "prompt": [["type": "text", "text": runtimeFollowUp]]],
            ])
            XCTAssertNotNil(transport.waitForResponse(id: 5, timeout: 5))
            XCTAssertEqual(store.get(sessionS1)?.inferredAdapterId, "t3")
            let s1Follow = driver.recordedSubmissions()[1].prompt
            XCTAssertFalse(s1Follow.contains("In case you're asked"))
            XCTAssertTrue(s1Follow.contains("keep tz"))

            server.handle([
                "jsonrpc": "2.0", "id": 6, "method": "session/prompt",
                "params": ["sessionId": sessionS2, "prompt": [["type": "text", "text": genericPlain]]],
            ])
            XCTAssertNotNil(transport.waitForResponse(id: 6, timeout: 5))
            XCTAssertNil(store.get(sessionS2)?.inferredAdapterId)
            let s2Plain = driver.recordedSubmissions()[2].prompt
            XCTAssertTrue(s2Plain.contains("generic only"))
            XCTAssertFalse(s2Plain.contains("<t3_code_instructions>"))
        }
    }

    func testRuntimeMediaRootsUseInjectedStateDir() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("p12-state-\(UUID().uuidString)", isDirectory: true)
        let injected = root.appendingPathComponent("bridge-state", isDirectory: true)
        try FileManager.default.createDirectory(at: injected, withIntermediateDirectories: true)
        let env = ["GEMINI_TASK_ACP_STATE_DIR": injected.path]
        XCTAssertTrue(
            GeneratedImageMediaStore.defaultDirectory(environment: env).hasSuffix("/bridge-state/media")
        )
        XCTAssertTrue(
            DocumentArtifactStore.defaultDirectory(environment: env).hasSuffix("/bridge-state/artifacts")
        )
    }

    func testProtectedRehitPathSurvivesPruneAtCapacity() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("p12-prune-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        DocumentArtifactStore.directoryOverride = dir.path
        defer { DocumentArtifactStore.directoryOverride = nil }
        let cap = DecodedMediaSupport.maxArtifactFiles
        var first: String?
        for i in 0..<cap {
            let path = DocumentArtifactStore.save(content: "body-\(i)", isHTML: false, fileExtension: "txt")
            XCTAssertNotNil(path)
            if i == 0 { first = path }
        }
        guard let first else { XCTFail("missing first path"); return }
        XCTAssertTrue(FileManager.default.fileExists(atPath: first))
        DocumentArtifactStore.protectForActiveTurn(first)
        defer { DocumentArtifactStore.clearTurnProtection() }
        for i in cap..<(cap + 3) {
            XCTAssertNotNil(DocumentArtifactStore.save(content: "overflow-\(i)", isHTML: false, fileExtension: "txt"))
        }
        let again = DocumentArtifactStore.save(content: "body-0", isHTML: false, fileExtension: "txt")
        XCTAssertEqual(again, first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first))
        DocumentArtifactStore.clearTurnProtection()
    }

    func testF21RepeatedTitleStepsBothPreserved() throws {
        let presenter = T3CodeTurnPresenter(turnTag: "p12", locale: .en)
        var presented: [AcpPresentedEvent] = []
        var decisions: [PresenterDecision] = []
        presenter.handleThought(line: "Checking", isAppend: false, obsSeq: 1, presented: &presented, decisions: &decisions)
        presenter.handleThought(line: " files", isAppend: true, obsSeq: 2, presented: &presented, decisions: &decisions)
        presenter.handleThought(line: "Checking", isAppend: false, obsSeq: 3, presented: &presented, decisions: &decisions)
        presenter.handleThought(line: " tests", isAppend: true, obsSeq: 4, presented: &presented, decisions: &decisions)
        let thoughts = presented.compactMap { ev -> String? in
            if case .thought(let text, _, _, _) = ev { return text }
            return nil
        }.joined()
        XCTAssertTrue(thoughts.contains("Checking"))
        XCTAssertTrue(thoughts.contains("files"))
        XCTAssertTrue(thoughts.contains("tests"))
        XCTAssertFalse(decisions.contains { $0.reason == "duplicate_thought" })
    }

    func testUndeliverableImageDoesNotEndThinking() throws {
        let presenter = T3CodeTurnPresenter(turnTag: "p12", locale: .en)
        let image = DecodedGeneratedImage(dedupKey: "k", blockSource: "test")
        var presented: [AcpPresentedEvent] = []
        var decisions: [PresenterDecision] = []
        presenter.handleImage(image: image, obsSeq: 1, presented: &presented, decisions: &decisions)
        presenter.handleThought(line: "Still thinking", isAppend: false, obsSeq: 2, presented: &presented, decisions: &decisions)
        XCTAssertTrue(presented.contains { if case .thought = $0 { return true } else { return false } })
        XCTAssertFalse(decisions.contains { $0.reason == "late_thought_after_answer" })
    }

    func testCodeArtifactRendersInFence() throws {
        let presenter = GenericTurnPresenter(turnTag: "p12", locale: .en)
        let artifact = DecodedDocumentArtifact(
            artifactID: "", title: "snippet", category: "", inlineContent: "# not a heading", contentByteCount: 15,
            isHTML: false, statusCode: nil, hasJSONData: false, dedupKey: "k", fileExtension: "py", externalURL: nil
        )
        let md = presenter.renderArtifactMarkdown(artifact)
        XCTAssertTrue(md.contains("```"))
        XCTAssertTrue(md.contains("# not a heading"))
    }

    func testMarkdownLinkEscapesSpacesAndParens() {
        let url = "file:///tmp/a b (1).png"
        let escaped = DecodedMediaSupport.escapeMarkdownLinkURL(url)
        XCTAssertTrue(escaped.contains("%20"))
        XCTAssertTrue(escaped.contains("%28"))
        XCTAssertTrue(escaped.contains("%29"))
    }

    func testResourceUriPlusBlobKeepsUriAndUnhandled() throws {
        let blocks: [[String: Any]] = [[
            "type": "resource",
            "resource": [
                "uri": "file:///tmp/note.txt",
                "blob": "YWJj",
                "mimeType": "text/plain",
            ] as [String: Any],
        ]]
        let parsed = AcpCodec.parsePrompt(blocks, locale: .en)
        XCTAssertTrue(parsed.text.contains("file:///tmp/note.txt"))
        XCTAssertEqual(parsed.unhandledBlocks.count, 1)
        XCTAssertTrue(parsed.unhandledBlocks[0].hasURI)
        XCTAssertTrue(parsed.unhandledBlocks[0].hasData)
    }

    func testFollowUpRuntimeInfoClientParity() throws {
        let followUp = """
        <user_request>
        继续优化上面的单元测试。
        </user_request>

        <runtime_info>In case you're asked: you are running in T3 Code through the acpRegistry harness, as Neon. No need to mention this otherwise. You can embed images, video, and audio using Markdown image syntax with absolute file paths. Link every other file you cite or produce by its absolute path, as in [http.ts:42](/abs/path/http.ts:42), so the user can open it in T3 Code's files viewer.</runtime_info>
        """
        let compacted = T3CodeClientAdapter(environment: [:]).preparePrompt(followUp)
        XCTAssertTrue(compacted.contains("<runtime_info>You can embed images"))
    }

    private func makeLongT3Envelope() -> String {
        "<user_request>task</user_request>\n<t3_code_instructions>\n## T3 Code interaction mode: edit\n\n" +
            String(repeating: "detail ", count: 120) + "\n</t3_code_instructions>"
    }
}
