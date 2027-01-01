import Foundation

final class StreamingDiffTests {
    func runAll() throws {
        testDiffPrefixGlitchAndFinish()
        testThoughtReplacementKeepsSteps()
        testFoldHeaderAndEndGate()
        testReflowKeepsTheFinalMarkdown()
        testTransientTailGlitchDoesNotReflow()
        testPersistentMildTailRewriteSettlesEqual()
        testChineseTailRewriteThenGrowth()
        testEmojiAndNewlineTailRewriteStayClean()
        testEmptyGlitchDoesNotWipeValidText()
        testGoldenTraceThoughtChunksStayDelimited()
        test2045SplitThoughtSequenceKeepsOneMessageId()
        testLineBufferedCompletedPrefix()
        test2147LineBufferedTableAndBoldRewrite()
        testNormalizedStreamingZeroReflow()
        testThoughtPushDeltasMatchChunks()
        testAutoClosedFenceAndBoundaryDriftZeroReflow()
        testMidStreamSubstitutionTailAnchorResync()
        testRepeatedMidStreamEditsFiveTimesZeroDuplication()
        try testTurnEnginePresenterAndTraceResyncEndToEnd()
        testRepeatedBoilerplateWithTrailingNewlineEditPicksCloserMatch()
        testLowEntropyTableSeparatorAnchorRejected()
        testNonWhitespaceTailRewriteDoesNotResyncGlue()
        testAheadOfTargetResyncHoldbackNoGlitchThenCommitFinal()
        testChineseMidStreamSubstitutionResyncAndShortTextReflowBoundary()
        testCompletedLinesPrefixUnstableTailDelimiters()
    }

    func testThoughtPushDeltasMatchChunks() {
        var deltas = ThoughtStream(idPrefix: "thought-t1", dedupAcrossTurn: true)
        var chunks = ThoughtStream(idPrefix: "thought-t1", dedupAcrossTurn: true)
        let first = deltas.pushDeltas("Step one")
        XCTAssertEqual(first, [ThoughtDelta(line: "Step one", isAppend: false, messageId: "thought-t1")])
        XCTAssertEqual(chunks.pushChunks("Step one"), [ThoughtChunk(messageId: "thought-t1", text: "Step one")])
        let grown = deltas.pushDeltas("Step one more")
        XCTAssertEqual(grown, [ThoughtDelta(line: " more", isAppend: true, messageId: "thought-t1")])
        XCTAssertEqual(chunks.pushChunks("Step one more"), [ThoughtChunk(messageId: "thought-t1", text: " more")])
        let next = deltas.pushDeltas("Step one more\nStep two")
        XCTAssertEqual(next, [ThoughtDelta(line: "Step two", isAppend: false, messageId: "thought-t1")])
        XCTAssertEqual(chunks.pushChunks("Step one more\nStep two"), [ThoughtChunk(messageId: "thought-t1", text: "\n\nStep two")])
    }

    func testDiffPrefixGlitchAndFinish() {
        var engine = StreamingDiffEngine(lineBuffered: false)
        let first = engine.push(StreamSample(text: "hel", stopVisible: true, byteSize: 3, now: 0))
        XCTAssertEqual(first.delta, "hel")
        XCTAssertFalse(first.finished)
        let grown = engine.push(StreamSample(text: "hello", stopVisible: true, byteSize: 5, now: 0.2))
        XCTAssertEqual(grown.delta, "lo")
        let blank = engine.push(StreamSample(text: "", stopVisible: true, byteSize: 5, now: 0.3))
        XCTAssertEqual(blank.delta, "")
        XCTAssertTrue(blank.ignoredGlitch)
        XCTAssertEqual(blank.authoritative, "hello")
        let truncated = engine.push(StreamSample(text: "hell", stopVisible: false, byteSize: 5, now: 0.4))
        XCTAssertTrue(truncated.ignoredGlitch)
        XCTAssertEqual(truncated.authoritative, "hello")
        let seeded = engine.push(StreamSample(text: "hello world!!", stopVisible: false, byteSize: 8, now: 0.5))
        XCTAssertEqual(seeded.delta, " world!!")
        let mild = engine.push(StreamSample(text: "hello worldXY", stopVisible: false, byteSize: 8, now: 1.0))
        XCTAssertEqual(mild.delta, "")
        XCTAssertTrue(mild.holding)
        XCTAssertFalse(mild.reflowed)
        XCTAssertEqual(mild.emitted, "hello world!!")
        XCTAssertFalse(mild.finished)
        let confirmed = engine.push(StreamSample(text: "hello worldXY", stopVisible: false, byteSize: 8, now: 1.2))
        XCTAssertTrue(confirmed.reflowed)
        XCTAssertEqual(confirmed.emitted, "hello worldXY")
        XCTAssertEqual(confirmed.authoritative, "hello worldXY")
        XCTAssertFalse(confirmed.finished)
        let calming = engine.push(StreamSample(text: "hello worldXY", stopVisible: false, byteSize: 8, now: 1.6))
        XCTAssertFalse(calming.finished)
        XCTAssertEqual(calming.emitted, calming.authoritative)
        let settled = engine.push(StreamSample(text: "hello worldXY", stopVisible: false, byteSize: 8, now: 2.2))
        XCTAssertTrue(settled.finished)
        XCTAssertEqual(settled.emitted, settled.authoritative)
        var held = StreamingDiffEngine(lineBuffered: false)
        _ = held.push(StreamSample(text: "pong", stopVisible: true, byteSize: 4, now: 0))
        let still = held.push(StreamSample(text: "pong", stopVisible: true, byteSize: 4, now: 2))
        XCTAssertFalse(still.finished)
    }

    func testThoughtReplacementKeepsSteps() {
        var stream = ThoughtStream()
        XCTAssertEqual(stream.push("Thinking it through"), "Thinking it through")
        XCTAssertEqual(stream.push("Thinking it through"), "")
        XCTAssertEqual(stream.push("Listing your T3 files..."), "\n\nListing your T3 files...")
        XCTAssertEqual(stream.push("Listing your T3 files... done"), " done")
        XCTAssertEqual(stream.push("列出 .t3 目录下的配置文件"), "\n\n列出 .t3 目录下的配置文件")
        XCTAssertTrue(stream.history.contains("Thinking it through"))
        XCTAssertTrue(stream.history.contains("列出 .t3 目录下的配置文件"))

        var glued = ThoughtStream()
        XCTAssertEqual(
            glued.push("Checking project folders in the AI directory\nThinking it through\n尝试列出 AI 项目目录的内容"),
            "Checking project folders in the AI directory\n\n尝试列出 AI 项目目录的内容"
        )

        var stable = ThoughtStream()
        XCTAssertEqual(
            stable.push("Inspecting your codebase\n列出项目文件\n查看 AcpServer.swift"),
            "Inspecting your codebase\n\n列出项目文件\n\n查看 AcpServer.swift"
        )
        XCTAssertEqual(
            stable.push("Thinking it through\n列出项目文件\n查看 AcpServer.swift\n搜索超时设置"),
            "\n\n搜索超时设置"
        )
        XCTAssertEqual(
            stable.push("Scanning your codebase\n列出项目文件\n查看 AcpServer.swift\n搜索超时设置"),
            "\n\nScanning your codebase"
        )
        XCTAssertEqual(stable.push("正在深入思考"), "")
        XCTAssertEqual(stable.history.components(separatedBy: "列出项目文件").count - 1, 1)
        XCTAssertEqual(stable.history.components(separatedBy: "查看 AcpServer.swift").count - 1, 1)

        var split = ThoughtStream()
        XCTAssertEqual(split.push("Read"), "Read")
        XCTAssertEqual(split.push("Read\nReading logs"), "\n\nReading logs")
        XCTAssertEqual(split.history, "Read\n\nReading logs")

        var repeated = ThoughtStream()
        XCTAssertEqual(repeated.push("查看文件"), "查看文件")
        XCTAssertEqual(repeated.push("查看文件\n修改代码"), "\n\n修改代码")
        XCTAssertEqual(repeated.push("查看文件\n修改代码\n查看文件"), "\n\n查看文件")
        XCTAssertEqual(repeated.push("查看文件\n修改代码\n查看文件"), "")

        var single = ThoughtStream()
        XCTAssertEqual(single.push("查看文件"), "查看文件")
        XCTAssertEqual(single.push("修改代码"), "\n\n修改代码")
        XCTAssertEqual(single.push("查看文件"), "\n\n查看文件")

        var chunked = ThoughtStream(idPrefix: "thought-t1")
        var concatenated = ""
        func take(_ chunks: [ThoughtChunk]) {
            concatenated += chunks.map(\.text).joined()
        }
        let firstChunks = chunked.pushChunks("Browsing online to check current Mac mini M6 prices in China")
        XCTAssertEqual(
            firstChunks,
            [ThoughtChunk(messageId: "thought-t1", text: "Browsing online to check current Mac mini M6 prices in China")]
        )
        take(firstChunks)
        let secondChunks = chunked.pushChunks(
            "Browsing online to check current Mac mini M6 prices in China\nGoogle Search"
        )
        XCTAssertEqual(
            secondChunks,
            [ThoughtChunk(messageId: "thought-t1", text: "\n\nGoogle Search")]
        )
        take(secondChunks)
        let thirdChunks = chunked.pushChunks(
            "Browsing online to find current Mac mini M6 pricing in China\nGoogle Search"
        )
        XCTAssertEqual(
            thirdChunks,
            [ThoughtChunk(messageId: "thought-t1", text: "\n\nBrowsing online to find current Mac mini M6 pricing in China")]
        )
        take(thirdChunks)
        XCTAssertEqual(
            concatenated,
            "Browsing online to check current Mac mini M6 prices in China"
                + "\n\nGoogle Search"
                + "\n\nBrowsing online to find current Mac mini M6 pricing in China"
        )
        XCTAssertEqual(
            chunked.pushChunks(
                "Searching online for December pricing details\nBrowsing JD online"
            ),
            [
                ThoughtChunk(messageId: "thought-t1", text: "\n\nSearching online for December pricing details"),
                ThoughtChunk(messageId: "thought-t1", text: "\n\nBrowsing JD online"),
            ]
        )
        XCTAssertEqual(
            chunked.pushChunks("Browsing JD online to check December prices"),
            [ThoughtChunk(messageId: "thought-t1", text: " to check December prices")]
        )
        XCTAssertEqual(
            chunked.pushChunks("Checking official Apple stores\nBrowsing JD online to check December prices in China"),
            [
                ThoughtChunk(messageId: "thought-t1", text: " in China"),
                ThoughtChunk(messageId: "thought-t1", text: "\n\nChecking official Apple stores"),
            ]
        )
        XCTAssertEqual(
            chunked.pushChunks("Google Search"),
            [ThoughtChunk(messageId: "thought-t1", text: "\n\nGoogle Search")]
        )

        var dbDedup = ThoughtStream(idPrefix: "thought-db", dedupAcrossTurn: true)
        XCTAssertEqual(
            dbDedup.pushChunks("Generating one hundred random numbers"),
            [ThoughtChunk(messageId: "thought-db", text: "Generating one hundred random numbers")]
        )
        XCTAssertEqual(dbDedup.pushChunks("Drafting 100 random numbers for your request"), [
            ThoughtChunk(messageId: "thought-db", text: "\n\nDrafting 100 random numbers for your request"),
        ])
        XCTAssertEqual(dbDedup.pushChunks("Generating one hundred random numbers"), [])
    }

    func testFoldHeaderAndEndGate() {
        XCTAssertTrue(ThoughtStream.isPlaceholder("Thinking it through…"))
        XCTAssertFalse(ThoughtStream.isPlaceholder("pong"))
        var gate = TurnEndGate(emptyWait: 4)
        XCTAssertTrue(gate.holdingForAnswer(stopVisible: false, answerEmpty: true, now: 10))
        XCTAssertTrue(gate.holdingForAnswer(stopVisible: false, answerEmpty: true, now: 13))
        XCTAssertFalse(gate.holdingForAnswer(stopVisible: false, answerEmpty: true, now: 14.1))
        XCTAssertFalse(gate.holdingForAnswer(stopVisible: false, answerEmpty: false, now: 20))
    }

    func testReflowKeepsTheFinalMarkdown() {
        var engine = StreamingDiffEngine(lineBuffered: false)
        var delivered = ""
        delivered += engine.push(StreamSample(text: "hello world!!", stopVisible: true, byteSize: 13, now: 0)).delta
        let held = engine.push(StreamSample(text: "rewritten body", stopVisible: true, byteSize: 14, now: 0.1))
        XCTAssertEqual(held.delta, "")
        XCTAssertTrue(held.holding)
        let confirmed = engine.push(StreamSample(text: "rewritten body plus growth", stopVisible: true, byteSize: 26, now: 0.2))
        delivered += confirmed.delta
        XCTAssertTrue(confirmed.reflowed)
        XCTAssertEqual(confirmed.delta, "\n\nrewritten body plus growth")
        XCTAssertEqual(delivered, "hello world!!\n\nrewritten body plus growth")
        XCTAssertFalse(delivered.contains("hello world!!rewritten"))
    }

    func testTransientTailGlitchDoesNotReflow() {
        let stable = "当前会话无法启动 Codex 子 agent：\n\n• T3 Code 的编完整"
        let glitch = "当前会话无法启动 Codex 子 agent：\n\n• T3 Code 的改写"
        XCTAssertFalse(glitch.hasPrefix(stable))
        var engine = StreamingDiffEngine(lineBuffered: false)
        _ = engine.push(StreamSample(text: stable, stopVisible: true, byteSize: 40, now: 0))
        let flicker = engine.push(StreamSample(text: glitch, stopVisible: true, byteSize: 40, now: 0.1))
        XCTAssertEqual(flicker.delta, "")
        XCTAssertTrue(flicker.holding)
        XCTAssertFalse(flicker.reflowed)
        XCTAssertEqual(flicker.emitted, stable)
        let reverted = engine.push(StreamSample(text: stable + "后缀", stopVisible: true, byteSize: 48, now: 0.2))
        XCTAssertEqual(reverted.delta, "后缀")
        XCTAssertFalse(reverted.reflowed)
        XCTAssertEqual(reverted.emitted, stable + "后缀")
        XCTAssertEqual(reverted.authoritative, stable + "后缀")
    }

    func testPersistentMildTailRewriteSettlesEqual() {
        var engine = StreamingDiffEngine(lineBuffered: false)
        _ = engine.push(StreamSample(text: "hello world!!", stopVisible: false, byteSize: 13, now: 0))
        let first = engine.push(StreamSample(text: "hello worldXY", stopVisible: false, byteSize: 13, now: 0.2))
        XCTAssertFalse(first.reflowed)
        XCTAssertEqual(first.emitted, "hello world!!")
        XCTAssertFalse(first.finished)
        let forced = engine.push(
            StreamSample(text: "hello worldXY", stopVisible: false, byteSize: 13, now: 0.3),
            commitFinal: true
        )
        XCTAssertTrue(forced.reflowed)
        XCTAssertEqual(forced.emitted, "hello worldXY")
        XCTAssertEqual(forced.authoritative, "hello worldXY")
        XCTAssertEqual(forced.delta, "\n\nhello worldXY")
        XCTAssertEqual("hello world!!" + forced.delta, "hello world!!\n\nhello worldXY")
        XCTAssertFalse(("hello world!!" + forced.delta).contains("hello world!!XY"))
        let arming = engine.push(StreamSample(text: "hello worldXY", stopVisible: false, byteSize: 13, now: 0.5))
        XCTAssertFalse(arming.finished)
        XCTAssertEqual(arming.emitted, arming.authoritative)
        let settled = engine.push(StreamSample(text: "hello worldXY", stopVisible: false, byteSize: 13, now: 1.1))
        XCTAssertTrue(settled.finished)
        XCTAssertEqual(settled.emitted, "hello worldXY")
        XCTAssertEqual(settled.emitted, settled.authoritative)
    }

    func testChineseTailRewriteThenGrowth() {
        let head = "当前会话无法启动 Codex 子 agent：\n\n"
        let first = head + "• T3 Code 的编"
        let rewritten = head + "- T3 Code 的编排已经完成，后续步骤如下。"
        XCTAssertFalse(rewritten.hasPrefix(first))
        var engine = StreamingDiffEngine(lineBuffered: false)
        _ = engine.push(StreamSample(text: first, stopVisible: true, byteSize: first.count, now: 0))
        let held = engine.push(StreamSample(text: rewritten, stopVisible: true, byteSize: rewritten.count, now: 0.1))
        XCTAssertEqual(held.delta, "")
        XCTAssertFalse(held.reflowed)
        XCTAssertEqual(held.emitted, first)
        let grown = rewritten + "请先确认工作目录。"
        let confirmed = engine.push(StreamSample(text: grown, stopVisible: true, byteSize: grown.count, now: 0.2))
        XCTAssertTrue(confirmed.reflowed)
        XCTAssertEqual(confirmed.emitted, grown)
        XCTAssertEqual(confirmed.authoritative, grown)
        XCTAssertEqual(confirmed.delta, "\n\n" + grown)
        let delivered = first + confirmed.delta
        XCTAssertTrue(delivered.contains("\n\n" + grown))
        XCTAssertFalse(delivered.contains("• T3 Code 的编**T3 Code**"))
        XCTAssertFalse(delivered.contains(first + "- T3 Code"))
        let settled = engine.push(StreamSample(text: grown, stopVisible: false, byteSize: grown.count, now: 0.9))
        XCTAssertEqual(settled.emitted, settled.authoritative)
        XCTAssertEqual(settled.emitted, grown)
    }

    func testEmojiAndNewlineTailRewriteStayClean() {
        let family = "👨‍👩‍👧‍👦"
        let first = "状态更新 " + family + " 完成"
        let rewritten = "状态更新 👨‍👩‍👧 完成\n下一行"
        XCTAssertFalse(rewritten.hasPrefix(first))
        var engine = StreamingDiffEngine(lineBuffered: false)
        var delivered = ""
        delivered += engine.push(StreamSample(text: first, stopVisible: true, byteSize: first.count, now: 0)).delta
        let held = engine.push(StreamSample(text: rewritten, stopVisible: true, byteSize: rewritten.count, now: 0.1))
        XCTAssertEqual(held.delta, "")
        XCTAssertFalse(held.reflowed)
        let confirmed = engine.push(StreamSample(text: rewritten, stopVisible: true, byteSize: rewritten.count, now: 0.2))
        delivered += confirmed.delta
        XCTAssertTrue(confirmed.reflowed)
        XCTAssertEqual(confirmed.delta, "\n\n" + rewritten)
        XCTAssertEqual(delivered, first + "\n\n" + rewritten)
        XCTAssertFalse(delivered.contains(first + "\n下一行"))

        let newlineFirst = "hello world\n"
        let newlineRewrite = "hello world!"
        var newlineEngine = StreamingDiffEngine(lineBuffered: false)
        var newlineDelivered = newlineEngine.push(
            StreamSample(text: newlineFirst, stopVisible: false, byteSize: newlineFirst.count, now: 0)
        ).delta
        _ = newlineEngine.push(StreamSample(text: newlineRewrite, stopVisible: false, byteSize: newlineRewrite.count, now: 0.2))
        let newlineForced = newlineEngine.push(
            StreamSample(text: newlineRewrite, stopVisible: false, byteSize: newlineRewrite.count, now: 0.3),
            commitFinal: true
        )
        newlineDelivered += newlineForced.delta
        XCTAssertTrue(newlineForced.reflowed)
        XCTAssertEqual(newlineForced.delta, "\n\n" + newlineRewrite)
        XCTAssertEqual(newlineDelivered, newlineFirst + "\n\n" + newlineRewrite)
    }

    func testEmptyGlitchDoesNotWipeValidText() {
        var engine = StreamingDiffEngine(lineBuffered: false)
        _ = engine.push(StreamSample(text: "完整回复正文还在继续写", stopVisible: true, byteSize: 20, now: 0))
        let blank = engine.push(StreamSample(text: "", stopVisible: true, byteSize: 20, now: 0.1))
        XCTAssertTrue(blank.ignoredGlitch)
        XCTAssertEqual(blank.delta, "")
        XCTAssertEqual(blank.emitted, "完整回复正文还在继续写")
        XCTAssertEqual(blank.authoritative, "完整回复正文还在继续写")
        let truncated = engine.push(StreamSample(text: "完整回复", stopVisible: true, byteSize: 8, now: 0.2))
        XCTAssertTrue(truncated.ignoredGlitch)
        XCTAssertEqual(truncated.emitted, "完整回复正文还在继续写")
        let grown = engine.push(StreamSample(text: "完整回复正文还在继续写下去", stopVisible: false, byteSize: 28, now: 0.3))
        XCTAssertEqual(grown.delta, "下去")
        XCTAssertEqual(grown.emitted, "完整回复正文还在继续写下去")
    }

    func testGoldenTraceThoughtChunksStayDelimited() {
        let line1 = "Generating one hundred random numbers"
        let line2 = "Drafting 100 random numbers for your request"
        let line3 = "Generated a sequence of one hundred unique random numbers."
        var stream = ThoughtStream(idPrefix: "thought-0b38f3c2", dedupAcrossTurn: true)
        let chunk1 = stream.pushChunks(line1)
        XCTAssertEqual(chunk1, [ThoughtChunk(messageId: "thought-0b38f3c2", text: line1)])
        let chunk2 = stream.pushChunks("\(line2)\n\(line1)")
        XCTAssertEqual(chunk2, [ThoughtChunk(messageId: "thought-0b38f3c2", text: "\n\n" + line2)])
        let chunk3 = stream.pushChunks("\(line2)\n\(line1)\n\(line3)")
        XCTAssertEqual(chunk3, [ThoughtChunk(messageId: "thought-0b38f3c2", text: "\n\n" + line3)])
        let concatenated = (chunk1 + chunk2 + chunk3).map(\.text).joined()
        XCTAssertEqual(concatenated, line1 + "\n\n" + line2 + "\n\n" + line3)
        XCTAssertFalse(concatenated.contains(line1 + line2), "adjacent thoughts must not glue together")
        XCTAssertEqual(concatenated.components(separatedBy: line1).count - 1, 1)
        XCTAssertEqual(concatenated.components(separatedBy: line2).count - 1, 1)
        XCTAssertEqual(concatenated.components(separatedBy: line3).count - 1, 1)
        XCTAssertEqual(stream.history, concatenated)
    }

    func test2045SplitThoughtSequenceKeepsOneMessageId() {
        let confirming = "Confirming identity as a Gemini model"
        let stating = "Stating the required model identity"
        let drafting = "Drafting the identity reply"
        let provided = "Provided the required model identity information."
        let idPrefix = "thought-t1-2045"

        var stream = ThoughtStream(idPrefix: idPrefix, dedupAcrossTurn: true)
        XCTAssertEqual(stream.pushChunks(""), [])
        XCTAssertEqual(
            stream.pushChunks(stating),
            [ThoughtChunk(messageId: idPrefix, text: stating)]
        )
        XCTAssertEqual(
            stream.pushChunks("\(stating)\n\(drafting)"),
            [ThoughtChunk(messageId: idPrefix, text: "\n\n" + drafting)]
        )
        XCTAssertEqual(stream.history, stating + "\n\n" + drafting)
        XCTAssertFalse(stream.history.contains(confirming))
        XCTAssertFalse(stream.history.contains(provided))
        XCTAssertFalse(TurnTrace.detectThoughtOrderDrift(thoughts: [stating], seen: []))
        XCTAssertFalse(TurnTrace.detectThoughtOrderDrift(thoughts: [stating, drafting], seen: [stating]))
    }

    func testLineBufferedCompletedPrefix() {
        XCTAssertEqual(StreamingDiffEngine.completedLinesPrefix(""), "")
        XCTAssertEqual(StreamingDiffEngine.completedLinesPrefix("typing"), "")
        XCTAssertEqual(StreamingDiffEngine.completedLinesPrefix("typing\n"), "")
        XCTAssertEqual(StreamingDiffEngine.completedLinesPrefix("done\nstill typing"), "done\n")
        XCTAssertEqual(StreamingDiffEngine.completedLinesPrefix("done\nstill typing\n"), "done\n")
        XCTAssertEqual(StreamingDiffEngine.completedLinesPrefix("a\nb\n"), "a\n")
        XCTAssertEqual(StreamingDiffEngine.completedLinesPrefix("a\n\nb"), "a\n")
        XCTAssertEqual(StreamingDiffEngine.completedLinesPrefix("a\n\n"), "a\n")
        XCTAssertEqual(StreamingDiffEngine.completedLinesPrefix("\n\nfoo"), "\n")
        XCTAssertEqual(StreamingDiffEngine.completedLinesPrefix("- item 1\n\nFoo"), "- item 1\n")
    }

    func test2147LineBufferedTableAndBoldRewrite() {
        let header = """
        | 模型 | 分数 | 备注 |
        | --- | --- | --- |

        """
        let unfinishedRow = "| Gemini 4 Carbon (High |  |  |  |  |\n"
        let rewrittenRow = "| **Gemini 4 Carbon (High)** | 1,527（#2） | 55（并 |  |  |\n"
        let unfinishedBullet = " * 极限深度推理与复杂软件工程：Claude Fable 5.2 (Max\n"
        let rewrittenBullet = " * **极限深度推理与复杂软件工程：Claude Fable 5.2 (Max)**\n"
        let closing = "结论已经写完。"
        let finalText = header + rewrittenRow + rewrittenBullet + closing

        var engine = StreamingDiffEngine()
        var delivered = ""
        var reflowCount = 0
        func take(_ update: StreamUpdate) {
            delivered += update.delta
            if update.reflowed { reflowCount += 1 }
        }

        take(engine.push(StreamSample(
            text: header + unfinishedRow,
            stopVisible: true,
            byteSize: 40,
            now: 0,
            isStreaming: true
        )))
        XCTAssertFalse(delivered.contains("|  |  |  |"), delivered)
        // The no-reflow cap holds the extra blank line after the delimiter until
        // the next line is known to be complete.
        XCTAssertEqual(engine.emitted, "| 模型 | 分数 | 备注 |\n| --- | --- | --- |\n")

        take(engine.push(StreamSample(
            text: header + rewrittenRow,
            stopVisible: true,
            byteSize: 80,
            now: 0.1,
            isStreaming: true
        )))
        XCTAssertFalse(delivered.contains("|  |  |  |"), delivered)
        XCTAssertEqual(engine.emitted, "| 模型 | 分数 | 备注 |\n| --- | --- | --- |\n")

        take(engine.push(StreamSample(
            text: header + rewrittenRow + unfinishedBullet,
            stopVisible: true,
            byteSize: 120,
            now: 0.2,
            isStreaming: true
        )))
        XCTAssertTrue(delivered.contains(rewrittenRow.trimmingCharacters(in: .newlines)) || engine.emitted.contains("**Gemini 4 Carbon (High)**"))
        XCTAssertFalse(delivered.contains("Claude Fable 5.2 (Max\n") && !delivered.contains("**极限深度推理"))

        take(engine.push(StreamSample(
            text: header + rewrittenRow + rewrittenBullet,
            stopVisible: true,
            byteSize: 160,
            now: 0.3,
            isStreaming: true
        )))
        XCTAssertFalse(delivered.contains("|  |  |  |"), delivered)

        take(engine.push(StreamSample(
            text: header + rewrittenRow + rewrittenBullet + closing,
            stopVisible: true,
            byteSize: 180,
            now: 0.4,
            isStreaming: true
        )))
        XCTAssertEqual(engine.emitted, header + rewrittenRow + rewrittenBullet)
        XCTAssertFalse(engine.emitted.contains(closing))

        take(engine.push(StreamSample(
            text: finalText,
            stopVisible: false,
            byteSize: 180,
            now: 0.5,
            isStreaming: false
        )))
        XCTAssertEqual(reflowCount, 0)
        XCTAssertEqual(delivered, finalText)
        XCTAssertEqual(engine.emitted, finalText)
        XCTAssertEqual(engine.authoritative, finalText)
        XCTAssertFalse(delivered.contains("|  |  |  |"))
        XCTAssertTrue(delivered.hasSuffix(closing))
    }

    func testNormalizedStreamingZeroReflow() {
        let paragraphs = [
            "第一段说明当前任务的背景，并给出**关键结论**。",
            "第二段补充约束条件，避免把软换行粘成一段。",
            "第三段继续展开实现细节，保持段落边界清晰。",
            "第四段收束全文，确认尾部换行仍被保留。",
        ]
        var progressive: [String] = []
        var built = ""
        for (index, paragraph) in paragraphs.enumerated() {
            if index > 0 { built += "\n" }
            for character in paragraph {
                built.append(character)
                progressive.append(built)
            }
            progressive.append(built + "\n")
        }
        assertNormalizedStreaming(rawFrames: progressive, rawFinal: paragraphs.joined(separator: "\n") + "\n")

        assertNormalizedStreaming(
            rawFrames: [
                "- item 1\n",
                "- item 1\nF",
                "- item 1\nFoo",
                "- item 1\n- item 2\n",
            ],
            rawFinal: "- item 1\n- item 2\n"
        )
        assertNormalizedStreaming(
            rawFrames: [
                "- item 1\n",
                "- item 1\n ",
                "- item 1\n  cont\n",
            ],
            rawFinal: "- item 1\n  cont\n"
        )
        assertNormalizedStreaming(
            rawFrames: [
                "| a | b |\n| --- | --- |\n",
                "| a | b |\n| --- | --- |\nP",
                "| a | b |\n| --- | --- |\nProse",
                "| a | b |\n| --- | --- |\n| c | d |\n",
            ],
            rawFinal: "| a | b |\n| --- | --- |\n| c | d |\n"
        )
        assertNormalizedStreaming(
            rawFrames: [
                "ColA | ColB\n",
                "ColA | ColB\n-",
                "ColA | ColB\n---",
                "ColA | ColB\n--- | ---\n",
            ],
            rawFinal: "ColA | ColB\n--- | ---\n"
        )
        assertNormalizedStreaming(
            rawFrames: [
                "Intro\n",
                "Intro\n`",
                "Intro\n``",
                "Intro\n```",
                "Intro\n```\n",
                "Intro\n```\ncode",
                "Intro\n```\ncode\n",
                "Intro\n```\ncode\n`",
                "Intro\n```\ncode\n``",
                "Intro\n```\ncode\n```",
                "Intro\n```\ncode\n```\n",
            ],
            rawFinal: "Intro\n```\ncode\n```\n"
        )
        assertNormalizedStreaming(
            rawFrames: [
                "alpha\n",
                "alpha\n\n",
                "alpha\n\n\n",
                "alpha\n\n\nbeta\n",
            ],
            rawFinal: "alpha\n\n\nbeta\n"
        )
        assertNormalizedStreaming(
            rawFrames: [
                "```\n",
                "```\n    ",
                "```\n    `",
                "```\n    ``",
                "```\n    ```",
                "```\n    ```\n",
                "```\n    ```\nc",
                "```\n    ```\ncode",
                "```\n    ```\ncode\n",
                "```\n    ```\ncode\n```",
                "```\n    ```\ncode\n```\n",
            ],
            rawFinal: "```\n    ```\ncode\n```\n"
        )
        assertNormalizedStreaming(
            rawFrames: [
                "| A | B |\n| --- | --- |\n| 1 | 2 |\n",
                "| A | B |\n| --- | --- |\n| 1 | 2 |\n>",
                "| A | B |\n| --- | --- |\n| 1 | 2 |\n> q",
            ],
            rawFinal: "| A | B |\n| --- | --- |\n| 1 | 2 |\n> q | pipe\n"
        )
        assertNormalizedStreaming(
            rawFrames: [
                "<details>\n",
                "<details>\n<summary>",
                "<details>\n<summary>Hi</summary>\n",
            ],
            rawFinal: "<details>\n<summary>Hi</summary>\nBody\n</details>\n"
        )
        assertNormalizedStreaming(
            rawFrames: ["line1  \n", "line1  \nl", "line1  \nli", "line1  \nline2\n"],
            rawFinal: "line1  \nline2\n"
        )
    }

    private func assertNormalizedStreaming(rawFrames: [String], rawFinal: String) {
        var engine = StreamingDiffEngine()
        var delivered = ""
        var reflowCount = 0
        var previousPrefix = ""
        for (index, raw) in rawFrames.enumerated() {
            let normalized = MarkdownParagraphNormalizer.normalize(raw)
            let prefix = StreamingDiffEngine.completedLinesPrefix(normalized)
            XCTAssertTrue(
                prefix.hasPrefix(previousPrefix),
                "completed prefix shrank at frame \(index): \(previousPrefix.debugDescription) -> \(prefix.debugDescription)"
            )
            previousPrefix = prefix
            let update = engine.push(StreamSample(
                text: normalized,
                stopVisible: true,
                byteSize: index + 1,
                now: Double(index) * 0.05,
                isStreaming: true
            ))
            delivered += update.delta
            if update.reflowed { reflowCount += 1 }
            XCTAssertFalse(update.reflowed, "reflow during streaming frame \(index)")
            XCTAssertTrue(
                engine.emitted.isEmpty || normalized.hasPrefix(engine.emitted),
                "emitted is not a prefix of normalized snapshot at frame \(index)"
            )
        }
        let finalNormalized = MarkdownParagraphNormalizer.normalize(rawFinal)
        let finished = engine.push(StreamSample(
            text: finalNormalized,
            stopVisible: false,
            byteSize: rawFrames.count + 1,
            now: Double(rawFrames.count) * 0.05,
            isStreaming: false
        ))
        delivered += finished.delta
        if finished.reflowed { reflowCount += 1 }
        XCTAssertEqual(reflowCount, 0, "expected 0 reflows, delivered=\(delivered)")
        XCTAssertEqual(delivered, finalNormalized)
        XCTAssertEqual(engine.emitted, finalNormalized)
        XCTAssertEqual(engine.authoritative, finalNormalized)
    }

    func testAutoClosedFenceAndBoundaryDriftZeroReflow() {
        // Part A: Gemini auto-closes an active fenced code block with trailing \n```\n or \n\n```\n.
        // Previously completedLinesPrefix committed through the line before ```, leaving held=5;
        // when that line grew (replacing \n with more text), shared == prevEmitted - 1 triggered reflow.
        let fenceFrames = [
            "Intro paragraph explaining the fix.\n\n```swift\nlet alpha = 1\n```\n",
            "Intro paragraph explaining the fix.\n\n```swift\nlet alpha = 10\n```\n",
            "Intro paragraph explaining the fix.\n\n```swift\nlet alpha = 10\nlet beta = 2\n```\n",
            "Intro paragraph explaining the fix.\n\n```swift\nlet alpha = 10\nlet beta = 20\n\n```\n",
            "Intro paragraph explaining the fix.\n\n```swift\nlet alpha = 10\nlet beta = 20\nlet gamma = 30\n```\n",
        ]
        let fenceFinal = "Intro paragraph explaining the fix.\n\n```swift\nlet alpha = 10\nlet beta = 20\nlet gamma = 30\n```\n\nDone."
        var fenceEngine = StreamingDiffEngine()
        var fenceDelivered = ""
        var fenceReflows = 0
        for (i, text) in fenceFrames.enumerated() {
            let update = fenceEngine.push(StreamSample(
                text: text,
                stopVisible: true,
                byteSize: text.utf8.count,
                now: Double(i) * 0.2,
                isStreaming: true
            ))
            fenceDelivered += update.delta
            if update.reflowed { fenceReflows += 1 }
            XCTAssertFalse(update.reflowed, "auto-closed fence frame \(i) must not reflow")
        }
        let fenceFinish = fenceEngine.push(StreamSample(
            text: fenceFinal,
            stopVisible: false,
            byteSize: fenceFinal.utf8.count,
            now: 2.0,
            isStreaming: false
        ))
        fenceDelivered += fenceFinish.delta
        if fenceFinish.reflowed { fenceReflows += 1 }
        XCTAssertEqual(fenceReflows, 0)
        XCTAssertEqual(fenceDelivered, fenceFinal)
        XCTAssertEqual(fenceEngine.emitted, fenceFinal)

        // Part B: Direct boundary 1-char drift (shared == prevEmitted - 1, like obsSeq=2749 / 5344).
        var driftEngine = StreamingDiffEngine()
        var driftDelivered = ""
        var driftReflows = 0
        var driftResyncs = 0
        let base = "Section 1: Overview of the streaming architecture and why append-only ACP chunks must not duplicate.\nSection 2: Detailed analysis of line buffering behavior"
        let firstSnapshot = base + "\nNext line in progress"
        let u1 = driftEngine.push(StreamSample(text: firstSnapshot, stopVisible: true, byteSize: 200, now: 0.0, isStreaming: true))
        driftDelivered += u1.delta
        XCTAssertEqual(driftEngine.emitted, base + "\n")

        // Now the boundary newline at prevEmitted - 1 changes to " — updated" + new lines.
        let drifted = base + " — updated\nSection 3: Verified tail-anchor resync emits only the new suffix.\nMore"
        let u2 = driftEngine.push(StreamSample(text: drifted, stopVisible: true, byteSize: 300, now: 0.2, isStreaming: true))
        driftDelivered += u2.delta
        if u2.reflowed { driftReflows += 1 }
        if u2.resynced { driftResyncs += 1 }

        let u3 = driftEngine.push(StreamSample(text: drifted + "\nFinal line.", stopVisible: false, byteSize: 320, now: 0.5, isStreaming: false))
        driftDelivered += u3.delta
        if u3.reflowed { driftReflows += 1 }
        if u3.resynced { driftResyncs += 1 }

        XCTAssertEqual(u2.previousEmittedCount, (base + "\n").count)
        XCTAssertEqual(u3.previousEmittedCount, (base + "\n").count)
        XCTAssertEqual(driftReflows, 0)
        XCTAssertTrue(driftResyncs >= 1)
        XCTAssertEqual(occurrences(of: "Section 1: Overview", in: driftDelivered), 1)
        XCTAssertEqual(occurrences(of: "Section 2: Detailed analysis", in: driftDelivered), 1)
        XCTAssertEqual(occurrences(of: "Section 3: Verified tail-anchor resync", in: driftDelivered), 1)
        XCTAssertEqual(
            driftDelivered,
            base + "\n — updated\nSection 3: Verified tail-anchor resync emits only the new suffix.\nMore\nFinal line."
        )
    }

    func testMidStreamSubstitutionTailAnchorResync() {
        // Part A: Mid-stream in-place substitution (Gemini.app -> [invalid URL]) at ~char 244 while
        // 1,500+ subsequent chars remain intact, including brief shrink below prevEmitted (like 4db0703d).
        let prefix = String(repeating: "A", count: 230) + " checking "
        let body = (1...25).map { "Line \($0): Deterministic streaming diff state keeps output strictly append-only without duplicating earlier paragraphs.\n" }.joined()
        let initialText = prefix + "Gemini.app" + " status:\n" + body + "Partial tail"

        var engine = StreamingDiffEngine()
        var delivered = ""
        var reflowCount = 0
        var resyncCount = 0

        let u1 = engine.push(StreamSample(text: initialText, stopVisible: true, byteSize: initialText.utf8.count, now: 0.0, isStreaming: true))
        delivered += u1.delta
        XCTAssertGreaterThan(engine.emitted.count, 1500)

        // Simulate brief shrink + mid-stream safety-filter substitution (e.g., "Gemini.app" -> "[x]" shorter, or "[invalid URL]").
        let shrunk = prefix + "[x]" + " status:\n" + body
        let u2 = engine.push(StreamSample(text: shrunk, stopVisible: true, byteSize: shrunk.utf8.count, now: 0.2, isStreaming: true))
        delivered += u2.delta
        if u2.reflowed { reflowCount += 1 }
        if u2.resynced { resyncCount += 1 }
        // No full-reply reflow; delta should be empty because shrunk has no new text past anchor.
        XCTAssertEqual(u2.delta, "")

        // Next frame replaces with "[invalid URL]" and appends genuinely new lines.
        let expanded = prefix + "[invalid URL]" + " status:\n" + body + "Line 26: Brand new content after substitution.\nTrailing"
        let u3 = engine.push(StreamSample(text: expanded, stopVisible: true, byteSize: expanded.utf8.count, now: 0.4, isStreaming: true))
        delivered += u3.delta
        if u3.reflowed { reflowCount += 1 }
        if u3.resynced { resyncCount += 1 }

        let finalText = prefix + "[invalid URL]" + " status:\n" + body + "Line 26: Brand new content after substitution.\nLine 27: Complete."
        let u4 = engine.push(StreamSample(text: finalText, stopVisible: false, byteSize: finalText.utf8.count, now: 0.8, isStreaming: false))
        delivered += u4.delta
        if u4.reflowed { reflowCount += 1 }
        if u4.resynced { resyncCount += 1 }

        XCTAssertEqual(reflowCount, 0)
        XCTAssertTrue(resyncCount >= 1)
        XCTAssertEqual(occurrences(of: "Line 1: Deterministic streaming diff", in: delivered), 1)
        XCTAssertEqual(occurrences(of: "Line 25: Deterministic streaming diff", in: delivered), 1)
        XCTAssertEqual(occurrences(of: "Line 26: Brand new content after substitution.", in: delivered), 1)
        XCTAssertTrue(delivered.hasSuffix("Line 27: Complete."))

        // Part B: Repeated earlier boilerplate must anchor near expectedEnd, not the earlier occurrence.
        let repeatedChunk = "Repeated boilerplate paragraph that appears both early and late in the response.\n"
        let middleUnique = "UNIQUE_MIDDLE_SECTION_SHOULD_APPEAR_ONCE\n" + String(repeating: "Middle filler line with details.\n", count: 12)
        let repInitial = "Header Gemini.app intro\n" + repeatedChunk + middleUnique + repeatedChunk + "Pending"
        var repEngine = StreamingDiffEngine()
        var repDelivered = ""
        let r1 = repEngine.push(StreamSample(text: repInitial, stopVisible: true, byteSize: repInitial.utf8.count, now: 0.0, isStreaming: true))
        repDelivered += r1.delta

        let repFinal = "Header [invalid URL] intro\n" + repeatedChunk + middleUnique + repeatedChunk + "Tail after second boilerplate."
        let r2 = repEngine.push(StreamSample(text: repFinal, stopVisible: true, byteSize: repFinal.utf8.count, now: 0.2, isStreaming: true))
        repDelivered += r2.delta
        let r3 = repEngine.push(StreamSample(text: repFinal, stopVisible: false, byteSize: repFinal.utf8.count, now: 0.5, isStreaming: false))
        repDelivered += r3.delta
        XCTAssertFalse(r2.reflowed)
        XCTAssertFalse(r3.reflowed)
        XCTAssertEqual(occurrences(of: "UNIQUE_MIDDLE_SECTION_SHOULD_APPEAR_ONCE", in: repDelivered), 1)
        XCTAssertTrue(repDelivered.hasSuffix("Tail after second boilerplate."))
    }

    func testRepeatedMidStreamEditsFiveTimesZeroDuplication() {
        // Simulates 5 separate mid-stream edits across a ~6KB response (like a24dd347).
        var sections: [String] = []
        for i in 1...6 {
            let filler = String(repeating: "Detailed technical explanation for part \(i) of the response covering state transitions.\n", count: 10)
            sections.append("## Section \(i) (Gemini.app ref \(i))\n" + filler)
        }

        var engine = StreamingDiffEngine()
        var delivered = ""
        var reflowCount = 0
        var resyncCount = 0
        var t: TimeInterval = 0

        var current = sections[0] + "typing..."
        func step(_ text: String, streaming: Bool = true) {
            t += 0.2
            let u = engine.push(StreamSample(text: text, stopVisible: streaming, byteSize: text.utf8.count, now: t, isStreaming: streaming))
            delivered += u.delta
            if u.reflowed { reflowCount += 1 }
            if u.resynced { resyncCount += 1 }
        }

        step(current)
        for i in 1..<6 {
            // Edit an earlier section's "Gemini.app" -> "[invalid URL]" while appending section i+1.
            sections[i - 1] = sections[i - 1].replacingOccurrences(of: "Gemini.app", with: "[invalid URL]")
            current = sections[0...i].joined() + "typing..."
            step(current)
            // Second poll confirms persistence past 1-poll candidate_hold and triggers resync.
            step(current + " more")
        }
        let finalText = sections.joined() + "All six sections completed cleanly."
        step(finalText, streaming: false)

        XCTAssertEqual(reflowCount, 0)
        XCTAssertTrue(resyncCount >= 5)
        for i in 1...6 {
            XCTAssertEqual(occurrences(of: "## Section \(i) (", in: delivered), 1, "Section \(i) duplicated")
        }
        XCTAssertTrue(delivered.hasSuffix("All six sections completed cleanly."))
        // Delivered length should stay right around finalText.count (no 2x-5x stacking).
        XCTAssertTrue(delivered.count < finalText.count + 128)
    }

    func testTurnEnginePresenterAndTraceResyncEndToEnd() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("resync-e2e-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let trace = TurnTrace(logDir: root.path, env: ["GEMINI_TASK_ACP_TRACE_CONTENT": "1"])
        trace.begin(sessionId: "sess-resync", chatUUID: "c_resync", prompt: "check resync", turnId: "resync01")

        let engine = TurnEngine(thoughtPrefix: "thought-resync", dbSettle: 0, dbCompleteSettle: 0)
        let presenter = T3CodeTurnPresenter(turnTag: "resync")
        var delivered = ""
        var reflowCount = 0

        let sectionA = "Part A: Checking Gemini.app integration details.\n" + String(repeating: "Stable analysis line explaining ACP append-only stream semantics.\n", count: 12)
        let frame1 = TurnObservation(markdown: sectionA + "working", stopVisible: true, byteSize: sectionA.utf8.count + 7)
        let editedA = sectionA.replacingOccurrences(of: "Gemini.app", with: "[invalid URL]")
        let frame2 = TurnObservation(markdown: editedA + "Part B: Appended after mid-stream edit.\nworking", stopVisible: true, byteSize: editedA.utf8.count + 48)
        let frame2b = TurnObservation(markdown: editedA + "Part B: Appended after mid-stream edit.\nworking more", stopVisible: true, byteSize: editedA.utf8.count + 53)
        let finalMarkdown = editedA + "Part B: Appended after mid-stream edit.\nPart C: Final line."
        let frame3 = TurnObservation(markdown: finalMarkdown, stopVisible: false, byteSize: finalMarkdown.utf8.count)

        var seq = 0
        var now: TimeInterval = 0
        var resyncPrevEmitted = -1
        for frame in [frame1, frame2, frame2b] {
            seq += 1
            now += 0.5
            let out = engine.process(TurnEngineInput(observation: frame, obsSeq: seq, now: now))
            if out.update.reflowed { reflowCount += 1 }
            if out.update.resynced { resyncPrevEmitted = out.update.previousEmittedCount }
            if out.update.resynced || out.update.reflowed || !out.update.heldTail.isEmpty {
                trace.recordDiffDecision(stream: "answer", update: out.update, obsSeq: seq)
            }
            let presented = presenter.present(out.events, obsSeq: seq)
            for ev in presented.events {
                if case .answer(let text, _, _, _) = ev { delivered += text }
            }
        }
        seq += 1
        now += 0.5
        let finished = engine.finish(TurnEngineInput(observation: frame3, obsSeq: seq, now: now, commitFinal: true))
        if finished.update.reflowed { reflowCount += 1 }
        let presentedFinal = presenter.present(finished.events, obsSeq: seq)
        for ev in presentedFinal.events {
            if case .answer(let text, _, _, _) = ev { delivered += text }
        }
        trace.recordTurnEnd(stopReason: "end_turn", because: "settled", sample: nil)

        XCTAssertEqual(reflowCount, 0)
        XCTAssertEqual(resyncPrevEmitted, sectionA.count)
        XCTAssertEqual(occurrences(of: "Part A: Checking", in: delivered), 1)
        XCTAssertEqual(occurrences(of: "Part B: Appended after mid-stream edit.", in: delivered), 1)
        XCTAssertEqual(delivered, sectionA + "Part B: Appended after mid-stream edit.\nPart C: Final line.")

        let traceRaw = try String(contentsOf: root.appendingPathComponent("last-trace.jsonl"), encoding: .utf8)
        let traceEvents = traceRaw.split(separator: "\n").compactMap { line -> [String: Any]? in
            try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
        }
        let diffKinds = traceEvents.filter { ($0["type"] as? String) == "diff_decision" }.compactMap { $0["kind"] as? String }
        XCTAssertTrue(diffKinds.contains("resync"), "expected resync diff_decision in trace, got \(diffKinds)")
        XCTAssertFalse(diffKinds.contains("reflow"), "unexpected reflow diff_decision in trace: \(diffKinds)")
    }

    func testRepeatedBoilerplateWithTrailingNewlineEditPicksCloserMatch() {
        // Repeated 64-char boilerplate earlier in text + 1-char trailing newline edit:
        // trim=0 matches the earlier boilerplate (with trailing \n), while trim=1 matches the real tail near emitted.count.
        let boilerplate = "Standard disclaimer block for deterministic ACP streaming output"
        XCTAssertEqual(boilerplate.count, 64)
        let middle = "UNIQUE_MIDDLE_BLOCK_MUST_NOT_DUPLICATE\n" + String(repeating: "Mid line detail.\n", count: 8)
        let emitted = "Intro line.\n" + boilerplate + "\n" + middle + boilerplate + "\n"
        let text = "Intro line.\n" + boilerplate + "\n" + middle + boilerplate + " — revised\nClosing line."

        let anchorEnd = StreamingDiffEngine.findTailAnchorEnd(emitted: emitted, in: text)
        XCTAssertEqual(anchorEnd, emitted.count - 1)

        var engine = StreamingDiffEngine()
        var delivered = ""
        let u1 = engine.push(StreamSample(text: emitted + "typing", stopVisible: true, byteSize: emitted.utf8.count + 6, now: 0.0, isStreaming: true))
        delivered += u1.delta
        XCTAssertEqual(engine.emitted, emitted)

        let u2 = engine.push(StreamSample(text: text, stopVisible: true, byteSize: text.utf8.count, now: 0.2, isStreaming: true))
        delivered += u2.delta
        let u3 = engine.push(StreamSample(text: text, stopVisible: false, byteSize: text.utf8.count, now: 0.4, isStreaming: false))
        delivered += u3.delta
        XCTAssertFalse(u2.reflowed)
        XCTAssertFalse(u3.reflowed)
        XCTAssertTrue(u3.resynced)
        XCTAssertEqual(occurrences(of: "UNIQUE_MIDDLE_BLOCK_MUST_NOT_DUPLICATE", in: delivered), 1)
        XCTAssertTrue(delivered.hasSuffix(" — revised\nClosing line."))
    }

    func testLowEntropyTableSeparatorAnchorRejected() {
        let sep = "| --- | --- | --- | --- | --- | --- |"
        let emitted = "Header A\n" + sep + "\n" + String(repeating: "Row content alpha beta gamma.\n", count: 14) + sep
        let text = "Header B rewritten\n" + sep + "\n" + String(repeating: "Completely replaced section text.\n", count: 14) + "New conclusion."
        XCTAssertNil(StreamingDiffEngine.findTailAnchorEnd(emitted: emitted, in: text))
    }

    func testNonWhitespaceTailRewriteDoesNotResyncGlue() {
        let sharedPrefix = String(repeating: "Stable prefix content for streaming diff verification. ", count: 2)
        let oldTail = "old_non_ws_tail_1234" // 20 non-whitespace chars
        let newTail = "new_non_ws_tail_9876"
        let emitted = sharedPrefix + oldTail
        let text = sharedPrefix + newTail
        XCTAssertTrue(emitted.count >= 64)
        XCTAssertEqual(emitted.count - sharedPrefix.count, 20)
        XCTAssertNil(StreamingDiffEngine.findTailAnchorEnd(emitted: emitted, in: text))

        var engine = StreamingDiffEngine(lineBuffered: false)
        _ = engine.push(StreamSample(text: emitted, stopVisible: true, byteSize: emitted.utf8.count, now: 0.0, isStreaming: true))
        _ = engine.push(StreamSample(text: text, stopVisible: true, byteSize: text.utf8.count, now: 0.2, isStreaming: true))
        let confirmed = engine.push(StreamSample(text: text, stopVisible: false, byteSize: text.utf8.count, now: 0.4, isStreaming: false))
        XCTAssertFalse(confirmed.resynced)
        XCTAssertTrue(confirmed.reflowed)
        XCTAssertFalse((emitted + confirmed.delta).contains(oldTail + newTail))
    }

    func testAheadOfTargetResyncHoldbackNoGlitchThenCommitFinal() {
        // Trigger a resync where anchorEnd > target.count (emitted advances past completedLinesPrefix),
        // then verify a subsequent streaming poll is treated as normal holdback (ignoredGlitch == false, delta == "")
        // and commitFinal: true flushes the exact suffix cleanly.
        let prefix = "Header Gemini.app check\n"
        let body = String(repeating: "Line with stable anchor words for ahead-of-target holdback.\n", count: 3)
        let initial = prefix + body + "pending"
        var engine = StreamingDiffEngine()
        var delivered = ""
        let u1 = engine.push(StreamSample(text: initial, stopVisible: true, byteSize: initial.utf8.count, now: 0.0, isStreaming: true))
        delivered += u1.delta
        XCTAssertEqual(engine.emitted, prefix + body)

        // Mid-stream edit turns "Gemini.app" -> "[invalid URL]" and removes the trailing newline after body
        // so completedLinesPrefix(editedNoTrailingNL) ends BEFORE anchorEnd.
        let bodyNoTrailingNL = String(body.dropLast())
        let editedNoTrailingNL = "Header [invalid URL] check\n" + bodyNoTrailingNL + " continued"
        let u2 = engine.push(StreamSample(text: editedNoTrailingNL, stopVisible: true, byteSize: editedNoTrailingNL.utf8.count, now: 0.2, isStreaming: true))
        XCTAssertTrue(u2.holding)
        let u3 = engine.push(StreamSample(text: editedNoTrailingNL + " more", stopVisible: true, byteSize: editedNoTrailingNL.utf8.count + 5, now: 0.4, isStreaming: true))
        delivered += u3.delta
        XCTAssertTrue(u3.resynced)
        XCTAssertEqual(u3.delta, "")
        XCTAssertFalse(u3.ignoredGlitch)
        XCTAssertEqual(engine.emitted, "Header [invalid URL] check\n" + bodyNoTrailingNL)

        // Subsequent streaming poll while still on that same unfinished line: target < emitted, text.hasPrefix(emitted).
        let u4 = engine.push(StreamSample(text: editedNoTrailingNL + " more tokens", stopVisible: true, byteSize: editedNoTrailingNL.utf8.count + 12, now: 0.6, isStreaming: true))
        XCTAssertFalse(u4.ignoredGlitch, "ahead-of-target resync holdback must not trigger glitch")
        XCTAssertEqual(u4.delta, "")
        XCTAssertGreaterThan(u4.heldChars, 0)

        // Final commit flushes the exact remaining suffix cleanly.
        let finalText = editedNoTrailingNL + " more tokens."
        let u5 = engine.push(StreamSample(text: finalText, stopVisible: false, byteSize: finalText.utf8.count, now: 0.8, isStreaming: false), commitFinal: true)
        delivered += u5.delta
        XCTAssertFalse(u5.ignoredGlitch)
        XCTAssertFalse(u5.reflowed)
        XCTAssertEqual(u5.delta, " continued more tokens.")
        XCTAssertEqual(engine.emitted, finalText)
        XCTAssertTrue(delivered.hasSuffix(" continued more tokens."))
    }

    func testChineseMidStreamSubstitutionResyncAndShortTextReflowBoundary() {
        // Multi-byte Chinese mid-stream substitution + tail-anchor resync.
        let zhPrefix = "状态报告：正在检查 Gemini.app 的本地连接情况。\n"
        let zhBody = String(repeating: "中文流式增量校验行：确保前文不会被重复推送到客户端。\n", count: 4)
        var zhEngine = StreamingDiffEngine()
        var zhDelivered = ""
        let z1 = zhEngine.push(StreamSample(text: zhPrefix + zhBody + "输入中", stopVisible: true, byteSize: 400, now: 0.0, isStreaming: true))
        zhDelivered += z1.delta
        let zhEdited = zhPrefix.replacingOccurrences(of: "Gemini.app", with: "[invalid URL]") + zhBody + "新增中文段落。\n输入中"
        _ = zhEngine.push(StreamSample(text: zhEdited, stopVisible: true, byteSize: 430, now: 0.2, isStreaming: true))
        let z3 = zhEngine.push(StreamSample(text: zhEdited + "！", stopVisible: true, byteSize: 433, now: 0.4, isStreaming: true))
        zhDelivered += z3.delta
        XCTAssertTrue(z3.resynced)
        XCTAssertFalse(z3.reflowed)
        XCTAssertEqual(occurrences(of: "中文流式增量校验行", in: zhDelivered), 4)
        XCTAssertTrue(zhDelivered.contains("新增中文段落。")) 

        // Short-text boundary: emitted.count < 24 must still reflow (not resync).
        var shortEngine = StreamingDiffEngine(lineBuffered: false)
        _ = shortEngine.push(StreamSample(text: "short reply A", stopVisible: true, byteSize: 13, now: 0.0))
        _ = shortEngine.push(StreamSample(text: "short reply B", stopVisible: true, byteSize: 13, now: 0.2))
        let shortConfirmed = shortEngine.push(StreamSample(text: "short reply B", stopVisible: false, byteSize: 13, now: 0.4))
        XCTAssertFalse(shortConfirmed.resynced)
        XCTAssertTrue(shortConfirmed.reflowed)
    }

    func testCompletedLinesPrefixUnstableTailDelimiters() {
        XCTAssertEqual(StreamingDiffEngine.completedLinesPrefix("line1\nline2\n   ```\n"), "line1\n")
        XCTAssertEqual(StreamingDiffEngine.completedLinesPrefix("line1\nline2\n~~~\n"), "line1\n")
        XCTAssertEqual(StreamingDiffEngine.completedLinesPrefix("line1\nline2\n$$\n"), "line1\n")
        XCTAssertEqual(StreamingDiffEngine.completedLinesPrefix("line1\nline2\n\\]\n"), "line1\n")
    }

    private func occurrences(of needle: String, in haystack: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        var count = 0
        var searchRange = haystack.startIndex..<haystack.endIndex
        while let range = haystack.range(of: needle, range: searchRange) {
            count += 1
            searchRange = range.upperBound..<haystack.endIndex
        }
        return count
    }
}
