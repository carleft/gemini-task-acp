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
    }

    func testThoughtPushDeltasMatchChunks() {
        var deltas = ThoughtStream(idPrefix: "thought-t1", dedupAcrossTurn: true)
        var chunks = ThoughtStream(idPrefix: "thought-t1", dedupAcrossTurn: true)
        let first = deltas.pushDeltas("Step one")
        XCTAssertEqual(first, [ThoughtDelta(line: "Step one", isAppend: false)])
        XCTAssertEqual(chunks.pushChunks("Step one"), [ThoughtChunk(messageId: "thought-t1", text: "Step one")])
        let grown = deltas.pushDeltas("Step one more")
        XCTAssertEqual(grown, [ThoughtDelta(line: " more", isAppend: true)])
        XCTAssertEqual(chunks.pushChunks("Step one more"), [ThoughtChunk(messageId: "thought-t1", text: " more")])
        let next = deltas.pushDeltas("Step one more\nStep two")
        XCTAssertEqual(next, [ThoughtDelta(line: "Step two", isAppend: false)])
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
                ThoughtChunk(messageId: "thought-t1", text: "\n\nChecking official Apple stores"),
                ThoughtChunk(messageId: "thought-t1", text: " in China"),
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
}
