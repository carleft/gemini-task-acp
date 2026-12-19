import Foundation
import SQLite3

final class StreamingDiffTests {
    func runAll() throws {
        testDiffPrefixGlitchAndFinish()
        testPlaceholderWaitsForAnswer()
        testThoughtReplacementKeepsSteps()
        testFoldHeaderAndEndGate()
        testFollowUpKeepsThePreviousAnswerOut()
        testFollowUpDoesNotReplayPriorAnswerWhileGenerating()
        testIdenticalFollowUpPublishesAndEnds()
        testReflowKeepsTheFinalMarkdown()
        testCopyResponseFastFinishAndByteLag()
        testFollowUpGateNewRowIdentity()
        testFollowUpGateDropsCollapsedPriorThought()
        testLiveTailRewriteThenGrowthReconciles()
        testTailHoldbackAbsorbsLiveRewrite()
        testTailHoldbackFlushesAfterDelayAndOnSettle()
        testTransientTailGlitchDoesNotReflow()
        testPersistentMildTailRewriteSettlesEqual()
        testChineseTailRewriteThenGrowth()
        testEmojiAndNewlineTailRewriteStayClean()
        testEmptyGlitchDoesNotWipeValidText()
        testGoldenTraceThoughtChunksStayDelimited()
        test2045SplitThoughtSequenceKeepsOneMessageId()
    }

    func testDiffPrefixGlitchAndFinish() {
        var engine = StreamingDiffEngine()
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
        XCTAssertTrue(mild.ignoredGlitch)
        XCTAssertFalse(mild.reflowed)
        XCTAssertEqual(mild.emitted, "hello world!!")
        XCTAssertEqual(mild.authoritative, "hello world!!")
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
        var held = StreamingDiffEngine()
        _ = held.push(StreamSample(text: "pong", stopVisible: true, byteSize: 4, now: 0))
        let still = held.push(StreamSample(text: "pong", stopVisible: true, byteSize: 4, now: 2))
        XCTAssertFalse(still.finished)
    }

    func testPlaceholderWaitsForAnswer() {
        var engine = StreamingDiffEngine()
        let thinking = engine.push(StreamSample(text: "Thinking it through", stopVisible: true, byteSize: 10, now: 0))
        XCTAssertEqual(thinking.delta, "")
        XCTAssertFalse(thinking.finished)
        let answer = engine.push(StreamSample(
            text: "responded with ping-pong signal.\n\npong",
            stopVisible: false,
            byteSize: 20,
            now: 1
        ))
        XCTAssertEqual(answer.delta, "responded with ping-pong signal.\n\npong")
        XCTAssertFalse(answer.finished)
        let arming = engine.push(StreamSample(
            text: "responded with ping-pong signal.\n\npong",
            stopVisible: false,
            byteSize: 20,
            now: 1.2
        ))
        XCTAssertEqual(arming.delta, "")
        XCTAssertFalse(arming.finished)
        let settled = engine.push(StreamSample(
            text: "responded with ping-pong signal.\n\npong",
            stopVisible: false,
            byteSize: 20,
            now: 1.8
        ))
        XCTAssertTrue(settled.finished)
        XCTAssertTrue(StreamingDiffEngine.isPlaceholder("Thinking it through…"))
        XCTAssertFalse(StreamingDiffEngine.isPlaceholder("pong"))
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

        // A fold header swap re-sends earlier steps; they must not stack again.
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

        // A step that grows in place is a suffix only when the old line is gone.
        var split = ThoughtStream()
        XCTAssertEqual(split.push("Read"), "Read")
        XCTAssertEqual(split.push("Read\nReading logs"), "\n\nReading logs")
        XCTAssertEqual(split.history, "Read\n\nReading logs")

        // The same step text appearing again later is a new step, not a replay.
        var repeated = ThoughtStream()
        XCTAssertEqual(repeated.push("查看文件"), "查看文件")
        XCTAssertEqual(repeated.push("查看文件\n修改代码"), "\n\n修改代码")
        XCTAssertEqual(repeated.push("查看文件\n修改代码\n查看文件"), "\n\n查看文件")
        XCTAssertEqual(repeated.push("查看文件\n修改代码\n查看文件"), "")

        // A single-step snapshot may repeat an earlier line after another step.
        var single = ThoughtStream()
        XCTAssertEqual(single.push("查看文件"), "查看文件")
        XCTAssertEqual(single.push("修改代码"), "\n\n修改代码")
        XCTAssertEqual(single.push("查看文件"), "\n\n查看文件")

        // Extract must keep a later repeat of the same step for ThoughtStream.
        let steps = ["查看文件", "修改代码", "查看文件"]
        let row = MessageExtractor.extract(MessageNode(role: "AXGroup", children: steps.map {
            MessageNode(role: "AXStaticText", description: "", value: $0, foregroundAlpha: 0.55)
        }), stopVisible: true)
        XCTAssertEqual(row.thoughtText, steps.joined(separator: "\n"))

        // Distinct steps share one messageId so ACP clients render a single thinking block.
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
        // Multiple new lines in one snapshot split into separate chunks with clean text.
        XCTAssertEqual(
            chunked.pushChunks(
                "Searching online for December pricing details\nBrowsing JD online"
            ),
            [
                ThoughtChunk(messageId: "thought-t1", text: "\n\nSearching online for December pricing details"),
                ThoughtChunk(messageId: "thought-t1", text: "\n\nBrowsing JD online"),
            ]
        )
        // In-place suffix growth reuses the turn's stable messageId.
        XCTAssertEqual(
            chunked.pushChunks("Browsing JD online to check December prices"),
            [ThoughtChunk(messageId: "thought-t1", text: " to check December prices")]
        )
        // Simultaneous fold-header swap and tail-line suffix growth in one frame
        // must still reuse the same turn messageId.
        XCTAssertEqual(
            chunked.pushChunks("Checking official Apple stores\nBrowsing JD online to check December prices in China"),
            [
                ThoughtChunk(messageId: "thought-t1", text: "\n\nChecking official Apple stores"),
                ThoughtChunk(messageId: "thought-t1", text: " in China"),
            ]
        )
        // Repeated step later still uses the same turn messageId.
        XCTAssertEqual(
            chunked.pushChunks("Google Search"),
            [ThoughtChunk(messageId: "thought-t1", text: "\n\nGoogle Search")]
        )

        // DB snapshots can drop a line and restore it; turn-wide dedup must not re-emit.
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
        let split = MessageExtractor.splitFoldHeader("Sent the requested pong character.\n\npong")
        XCTAssertEqual(split.header, "Sent the requested pong character.")
        XCTAssertEqual(split.body, "pong")
        XCTAssertTrue(MessageExtractor.isProgressLine("Listing directories for your configuration files"))
        XCTAssertTrue(MessageExtractor.isProgressLine("列出 .t3 目录下的配置文件"))
        XCTAssertTrue(MessageExtractor.isProgressLine("Locating your ai folder to list your local engineering projects"))
        XCTAssertTrue(MessageExtractor.isProgressLine("查找电脑上名为 ai 的文件夹"))
        XCTAssertTrue(MessageExtractor.isProgressLine("Checking project folders in the AI directory"))
        XCTAssertFalse(MessageExtractor.isProgressLine("当前 ~/.t3 目录下的配置主要分布在核心设置"))
        var gate = TurnEndGate(emptyWait: 4)
        XCTAssertTrue(gate.holdingForAnswer(stopVisible: false, answerEmpty: true, now: 10))
        XCTAssertTrue(gate.holdingForAnswer(stopVisible: false, answerEmpty: true, now: 13))
        XCTAssertFalse(gate.holdingForAnswer(stopVisible: false, answerEmpty: true, now: 14.1))
        XCTAssertFalse(gate.holdingForAnswer(stopVisible: false, answerEmpty: false, now: 20))
    }

    func testFollowUpKeepsThePreviousAnswerOut() {
        let denial = "当前会话只连接了 `.t3`，没有权限读取 /Users/carlzuo/Projects/AI"
        let table = """
        /Users/carlzuo/Projects/AI 目录下共有 **12** 个工程目录：

        | 工程 | 简介 |
        |---|---|
        | gemini-task-acp | bridge |
        """
        let baseline = TurnBaseline(
            answerText: denial,
            thoughtText: "Checking project folders in the AI directory",
            rowCount: 4,
            assistantIndex: 4,
            assistantByteSize: 1646,
            copyRowCount: 2
        )
        let rows = MessageExtractor.latestAssistant([
            (y: -2272, part: ExtractedTurn(
                thoughtText: "",
                answerText: "[Working Directory: /Users/carlzuo/.t3]",
                hasCopyResponse: false,
                hasStopButton: false
            )),
            (y: -1740, part: ExtractedTurn(
                thoughtText: "Checking project folders in the AI directory",
                answerText: "",
                hasCopyResponse: true,
                hasStopButton: false
            )),
            (y: -1103, part: ExtractedTurn(
                thoughtText: "old step",
                answerText: denial,
                hasCopyResponse: true,
                hasStopButton: false
            )),
            (y: -278, part: ExtractedTurn(
                thoughtText: "Listed 12 projects",
                answerText: table,
                hasCopyResponse: true,
                hasStopButton: false
            )),
        ])
        XCTAssertEqual(rows.answerText, table)
        XCTAssertTrue(MessageExtractor.contentNeedsTailScroll(0.2))
        XCTAssertTrue(MessageExtractor.contentNeedsTailScroll(nil))
        XCTAssertFalse(MessageExtractor.contentNeedsTailScroll(1))

        var gate = FollowUpGate()
        let stuck = gate.observe(baseline: baseline, sample: FollowUpSample(
            answerText: denial,
            thoughtText: baseline.thoughtText,
            rowCount: 4,
            assistantIndex: 4,
            assistantByteSize: 1646,
            stopVisible: false,
            copyRowCount: 2
        ))
        XCTAssertEqual(stuck.markdown, "")
        XCTAssertEqual(stuck.thoughtText, "")
        XCTAssertTrue(stuck.blocksFinish)
        XCTAssertFalse(stuck.sawNewMessage)

        let thinking = gate.observe(baseline: baseline, sample: FollowUpSample(
            answerText: denial,
            thoughtText: "Checking project folders in the AI directory\nListing the twelve projects",
            rowCount: 5,
            assistantIndex: 4,
            assistantByteSize: 8000,
            stopVisible: true,
            copyRowCount: 2
        ))
        XCTAssertEqual(thinking.markdown, "")
        XCTAssertTrue(thinking.blocksFinish)
        XCTAssertTrue(thinking.sawNewMessage)
        XCTAssertTrue(thinking.thoughtText.contains("Listing the twelve projects"))
        XCTAssertFalse(thinking.markdown.contains("没有权限"))

        var engine = StreamingDiffEngine()
        var end = TurnEndGate(emptyWait: 6)
        let held = engine.push(StreamSample(text: thinking.markdown, stopVisible: true, byteSize: 8000, now: 1))
        XCTAssertEqual(held.delta, "")
        XCTAssertEqual(held.emitted, "")
        let wouldFinish = !thinking.blocksFinish && end.ready(
            stopVisible: false,
            answerEmpty: held.emitted.isEmpty,
            waiting: false,
            approving: false,
            updateFinished: held.finished,
            now: 20
        )
        XCTAssertFalse(wouldFinish)

        let fresh = gate.observe(baseline: baseline, sample: FollowUpSample(
            answerText: table,
            thoughtText: "Listed 12 projects",
            rowCount: 6,
            assistantIndex: 8,
            assistantByteSize: 12115,
            stopVisible: false,
            copyRowCount: 3
        ))
        XCTAssertEqual(fresh.markdown, table)
        XCTAssertFalse(fresh.blocksFinish)
        XCTAssertFalse(fresh.markdown.contains("没有权限"))
        XCTAssertFalse(fresh.markdown.contains("\u{FFFC}"))
        let chunk = engine.push(StreamSample(text: fresh.markdown, stopVisible: false, byteSize: 12115, now: 21))
        XCTAssertEqual(chunk.delta, table)
        XCTAssertEqual(chunk.emitted, table)

        var poisoned = StreamingDiffEngine()
        _ = poisoned.push(StreamSample(text: denial, stopVisible: false, byteSize: 1646, now: 0))
        let ignored = poisoned.push(StreamSample(text: table, stopVisible: false, byteSize: 12115, now: 1))
        XCTAssertEqual(ignored.delta, "")
        XCTAssertEqual(ignored.authoritative, denial)

        var firstTurn = FollowUpGate()
        let opened = firstTurn.observe(baseline: .empty, sample: FollowUpSample(
            answerText: "pong",
            thoughtText: "Thinking it through",
            rowCount: 2,
            assistantIndex: 1,
            assistantByteSize: 4,
            stopVisible: false,
            copyRowCount: 1
        ))
        XCTAssertEqual(opened.markdown, "pong")
        XCTAssertFalse(opened.blocksFinish)
    }

    func testFollowUpDoesNotReplayPriorAnswerWhileGenerating() {
        let prior = "第一轮正文"
        let baseline = TurnBaseline(
            answerText: prior,
            thoughtText: "",
            rowCount: 4,
            assistantIndex: 2,
            assistantByteSize: 120,
            copyRowCount: 1
        )
        var gate = FollowUpGate()
        let replayed = gate.observe(baseline: baseline, sample: FollowUpSample(
            answerText: prior,
            thoughtText: "",
            rowCount: 6,
            assistantIndex: 4,
            assistantByteSize: 120,
            stopVisible: true,
            hasCopyResponse: true,
            copyRowCount: 1
        ))
        XCTAssertEqual(replayed.markdown, "")
        XCTAssertTrue(replayed.blocksFinish)

        let thinking = gate.observe(baseline: baseline, sample: FollowUpSample(
            answerText: prior,
            thoughtText: "第二轮开始思考",
            rowCount: 7,
            assistantIndex: 4,
            assistantByteSize: 400,
            stopVisible: true,
            hasCopyResponse: true,
            copyRowCount: 1
        ))
        XCTAssertEqual(thinking.markdown, "")
        XCTAssertTrue(thinking.blocksFinish)
        XCTAssertFalse(thinking.markdown.contains(prior))
        XCTAssertTrue(thinking.thoughtText.contains("第二轮开始思考"))

        let copying = gate.observe(baseline: baseline, sample: FollowUpSample(
            answerText: prior,
            thoughtText: "第二轮开始思考",
            rowCount: 8,
            assistantIndex: 5,
            assistantByteSize: 400,
            stopVisible: true,
            hasCopyResponse: true,
            copyRowCount: 2
        ))
        XCTAssertEqual(copying.markdown, "")
        XCTAssertTrue(copying.blocksFinish)

        let fresh = gate.observe(baseline: baseline, sample: FollowUpSample(
            answerText: "第二轮正文",
            thoughtText: "第二轮开始思考",
            rowCount: 8,
            assistantIndex: 5,
            assistantByteSize: 480,
            stopVisible: true,
            hasCopyResponse: false,
            copyRowCount: 1
        ))
        XCTAssertEqual(fresh.markdown, "第二轮正文")
        XCTAssertFalse(fresh.blocksFinish)

        var identical = FollowUpGate()
        let held = identical.observe(baseline: baseline, sample: FollowUpSample(
            answerText: prior,
            thoughtText: "",
            rowCount: 6,
            assistantIndex: 4,
            assistantByteSize: 120,
            stopVisible: true,
            hasCopyResponse: true,
            copyRowCount: 1
        ))
        XCTAssertEqual(held.markdown, "")
        XCTAssertTrue(held.blocksFinish)
        let same = identical.observe(baseline: baseline, sample: FollowUpSample(
            answerText: prior,
            thoughtText: "",
            rowCount: 8,
            assistantIndex: 5,
            assistantByteSize: 120,
            stopVisible: false,
            hasCopyResponse: true,
            copyRowCount: 2
        ))
        XCTAssertEqual(same.markdown, prior)
        XCTAssertFalse(same.blocksFinish)
    }

    func testIdenticalFollowUpPublishesAndEnds() {
        let baseline = TurnBaseline(
            answerText: "pong",
            thoughtText: "",
            rowCount: 2,
            assistantIndex: 1,
            assistantByteSize: 4,
            copyRowCount: 1
        )
        var gate = FollowUpGate()
        let held = gate.observe(baseline: baseline, sample: FollowUpSample(
            answerText: "pong",
            thoughtText: "",
            rowCount: 2,
            assistantIndex: 1,
            assistantByteSize: 4,
            stopVisible: false,
            hasCopyResponse: true,
            copyRowCount: 1
        ))
        XCTAssertEqual(held.markdown, "")
        XCTAssertTrue(held.blocksFinish)

        let thinking = gate.observe(baseline: baseline, sample: FollowUpSample(
            answerText: "pong",
            thoughtText: "Thinking it through",
            rowCount: 3,
            assistantIndex: 1,
            assistantByteSize: 4,
            stopVisible: true,
            hasCopyResponse: true,
            copyRowCount: 1
        ))
        XCTAssertEqual(thinking.markdown, "")
        XCTAssertTrue(thinking.blocksFinish)

        let again = gate.observe(baseline: baseline, sample: FollowUpSample(
            answerText: "pong",
            thoughtText: "",
            rowCount: 4,
            assistantIndex: 2,
            assistantByteSize: 4,
            stopVisible: false,
            hasCopyResponse: true,
            copyRowCount: 2
        ))
        XCTAssertEqual(again.markdown, "pong")
        XCTAssertFalse(again.blocksFinish)
        XCTAssertTrue(again.sawNewMessage)

        var byRow = FollowUpGate()
        _ = byRow.observe(baseline: baseline, sample: FollowUpSample(
            answerText: "pong",
            thoughtText: "",
            rowCount: 2,
            assistantIndex: 1,
            assistantByteSize: 4,
            stopVisible: true,
            hasCopyResponse: true,
            copyRowCount: 1
        ))
        let rowOnly = byRow.observe(baseline: baseline, sample: FollowUpSample(
            answerText: "pong",
            thoughtText: "",
            rowCount: 4,
            assistantIndex: 1,
            assistantByteSize: 4,
            stopVisible: false,
            hasCopyResponse: true,
            copyRowCount: 2
        ))
        XCTAssertEqual(rowOnly.markdown, "pong")
        XCTAssertFalse(rowOnly.blocksFinish)

        var engine = StreamingDiffEngine()
        var end = TurnEndGate(emptyWait: 6)
        let chunk = engine.push(StreamSample(text: again.markdown, stopVisible: false, byteSize: 4, now: 3))
        XCTAssertEqual(chunk.delta, "pong")
        XCTAssertEqual(chunk.emitted, "pong")
        let arming = engine.push(StreamSample(text: "pong", stopVisible: false, byteSize: 4, now: 3.2))
        XCTAssertFalse(arming.finished)
        let settled = engine.push(StreamSample(text: "pong", stopVisible: false, byteSize: 4, now: 3.8))
        XCTAssertTrue(settled.finished)
        XCTAssertTrue(end.ready(
            stopVisible: false,
            answerEmpty: false,
            waiting: false,
            approving: false,
            updateFinished: settled.finished,
            now: 3.8
        ))
        XCTAssertFalse(again.blocksFinish)
    }

    func testReflowKeepsTheFinalMarkdown() {
        let draft = "Looking through the folder, the writeup is next."
        let table = """
        | 工程 | 简介 |
        |---|---|
        | gemini-task-acp | bridge |
        | other | demo |
        """
        var engine = StreamingDiffEngine()
        let opened = engine.push(StreamSample(text: draft, stopVisible: true, byteSize: 10, now: 0))
        XCTAssertEqual(opened.delta, draft)
        let flicker = engine.push(StreamSample(text: table, stopVisible: false, byteSize: 80, now: 1))
        XCTAssertEqual(flicker.delta, "")
        XCTAssertTrue(flicker.ignoredGlitch)
        XCTAssertFalse(flicker.reflowed)
        XCTAssertFalse(flicker.finished)
        XCTAssertEqual(flicker.emitted, draft)
        let stable = engine.push(StreamSample(text: table, stopVisible: false, byteSize: 80, now: 1.2))
        XCTAssertTrue(stable.reflowed)
        XCTAssertFalse(stable.ignoredGlitch)
        XCTAssertEqual(stable.delta, "\n\n" + table)
        XCTAssertEqual(stable.authoritative, table)
        XCTAssertTrue(stable.emitted.contains("| gemini-task-acp | bridge |"))
        let repeated = engine.push(StreamSample(text: table, stopVisible: false, byteSize: 80, now: 1.4))
        XCTAssertEqual(repeated.delta, "")
        XCTAssertFalse(repeated.reflowed)

        let head = "AI 目录下的工程如下。\n\n"
        let transitional = head + "先给一个过渡句，表格还在整理，终稿马上替换这一行。"
        let rewritten = head + "| 工程 | 简介 |\n|---|---|\n| gemini-task-acp | bridge |"
        var shared = StreamingDiffEngine()
        _ = shared.push(StreamSample(text: transitional, stopVisible: false, byteSize: 20, now: 0))
        let patched = shared.push(
            StreamSample(text: rewritten, stopVisible: false, byteSize: 40, now: 1),
            commitReflow: true
        )
        XCTAssertTrue(patched.reflowed)
        XCTAssertEqual(patched.delta, "\n\n" + rewritten)
        XCTAssertEqual(patched.authoritative, rewritten)
        XCTAssertTrue(patched.delta.hasPrefix("\n\n"))
        XCTAssertFalse(patched.delta.contains(transitional + "| 工程 |"))

        var late = StreamingDiffEngine()
        _ = late.push(StreamSample(text: draft, stopVisible: false, byteSize: 10, now: 0))
        let forced = late.push(
            StreamSample(text: table, stopVisible: false, byteSize: 80, now: 2),
            commitReflow: true
        )
        XCTAssertTrue(forced.reflowed)
        XCTAssertTrue(forced.delta.contains("| gemini-task-acp | bridge |"))
        XCTAssertEqual(forced.authoritative, table)

        var rolled = StreamingDiffEngine()
        _ = rolled.push(StreamSample(text: "hello world", stopVisible: false, byteSize: 11, now: 0))
        let cut = rolled.push(
            StreamSample(text: "hello", stopVisible: false, byteSize: 5, now: 1),
            commitReflow: true
        )
        XCTAssertTrue(cut.ignoredGlitch)
        XCTAssertFalse(cut.reflowed)
        XCTAssertEqual(cut.delta, "")
        XCTAssertEqual(cut.emitted, "hello world")
    }

    func testCopyResponseFastFinishAndByteLag() {
        var engine = StreamingDiffEngine()
        let streaming = engine.push(StreamSample(
            text: "final answer",
            stopVisible: true,
            byteSize: 10,
            now: 0,
            hasCopyResponse: true
        ))
        XCTAssertFalse(streaming.finished)

        // Stop disappears and Copy response appears on the same frame text finalizes.
        let appeared = engine.push(StreamSample(
            text: "final answer!",
            stopVisible: false,
            byteSize: 10,
            now: 1.0,
            hasCopyResponse: true
        ))
        XCTAssertEqual(appeared.delta, "!")
        XCTAssertFalse(appeared.finished)

        // Even if SQLite ZBYTESIZE flushes slightly later (10 -> 24), fastCopy finishes after 120ms.
        let finished = engine.push(StreamSample(
            text: "final answer!",
            stopVisible: false,
            byteSize: 24,
            now: 1.13,
            hasCopyResponse: true
        ))
        XCTAssertTrue(finished.finished)

        // Without hasCopyResponse, ZBYTESIZE change still resets the 500ms fallback timer.
        var fallback = StreamingDiffEngine()
        _ = fallback.push(StreamSample(text: "hello", stopVisible: false, byteSize: 5, now: 0, hasCopyResponse: false))
        let lag = fallback.push(StreamSample(text: "hello", stopVisible: false, byteSize: 12, now: 0.4, hasCopyResponse: false))
        XCTAssertFalse(lag.finished)
    }

    func testFollowUpGateDropsCollapsedPriorThought() {
        let baseline = TurnBaseline(
            answerText: "ACK",
            thoughtText: "Drafting your requested keyword response\nStoring your specific keyword for future retrieval\nStored the requested keyword securely.",
            rowCount: 4,
            assistantIndex: 2,
            assistantByteSize: 41,
            copyRowCount: 1
        )
        var gate = FollowUpGate()
        let collapsed = gate.observe(baseline: baseline, sample: FollowUpSample(
            answerText: "ACK",
            thoughtText: "Stored the requested keyword securely.",
            rowCount: 4,
            assistantIndex: 2,
            assistantByteSize: 41,
            stopVisible: true,
            hasCopyResponse: true,
            copyRowCount: 1
        ))
        XCTAssertEqual(collapsed.thoughtText, "")
        XCTAssertTrue(collapsed.blocksFinish)

        let mixed = gate.observe(baseline: baseline, sample: FollowUpSample(
            answerText: "ACK",
            thoughtText: "Stored the requested keyword securely.\nRetrieving your requested keyword from previous communication",
            rowCount: 5,
            assistantIndex: 2,
            assistantByteSize: 41,
            stopVisible: true,
            hasCopyResponse: true,
            copyRowCount: 1
        ))
        XCTAssertEqual(mixed.thoughtText, "Retrieving your requested keyword from previous communication")

        let fresh = gate.observe(baseline: baseline, sample: FollowUpSample(
            answerText: "",
            thoughtText: "Retrieving your requested keyword from previous communication",
            rowCount: 6,
            assistantIndex: 4,
            assistantByteSize: 80,
            stopVisible: true,
            hasCopyResponse: false,
            copyRowCount: 1
        ))
        XCTAssertEqual(fresh.thoughtText, "Retrieving your requested keyword from previous communication")
    }

    func testFollowUpGateNewRowIdentity() {
        let baseline = TurnBaseline(
            answerText: "pong",
            thoughtText: "",
            rowCount: 10,
            assistantIndex: 5,
            assistantByteSize: 4,
            copyRowCount: 2
        )
        var gate = FollowUpGate()
        // Same row while generating: stay blocked.
        let whileStop = gate.observe(baseline: baseline, sample: FollowUpSample(
            answerText: "pong",
            thoughtText: "",
            rowCount: 10,
            assistantIndex: 6,
            assistantByteSize: 4,
            stopVisible: true,
            hasCopyResponse: true,
            copyRowCount: 2,
            isNewRow: true
        ))
        XCTAssertEqual(whileStop.markdown, "")
        XCTAssertTrue(whileStop.blocksFinish)

        // Tail-only mode keeps copyRowCount constant (window of 4 rows), but isNewRow confirms a fresh row.
        let freshSameText = gate.observe(baseline: baseline, sample: FollowUpSample(
            answerText: "pong",
            thoughtText: "",
            rowCount: 10,
            assistantIndex: 6,
            assistantByteSize: 4,
            stopVisible: false,
            hasCopyResponse: true,
            copyRowCount: 2,
            isNewRow: true
        ))
        XCTAssertEqual(freshSameText.markdown, "pong")
        XCTAssertFalse(freshSameText.blocksFinish)
    }

    func testLiveTailRewriteThenGrowthReconciles() {
        let prefix = String(repeating: "前", count: 24)
        let staleTail = String(repeating: "甲", count: 14)
        let rewrittenTail = String(repeating: "乙", count: 14)
        let first = prefix + staleTail
        XCTAssertEqual(first.count, 38)
        func grown(_ count: Int) -> String {
            prefix + rewrittenTail + String(repeating: "丙", count: count - 38)
        }
        let full = grown(238)
        XCTAssertEqual(full.count, 238)
        XCTAssertFalse(grown(102).hasPrefix(first))

        var engine = StreamingDiffEngine()
        var delivered = ""
        var reflowCount = 0
        func take(_ update: StreamUpdate) {
            delivered += update.delta
            if update.reflowed { reflowCount += 1 }
        }

        take(engine.push(StreamSample(text: prefix, stopVisible: true, byteSize: 24, now: 0)))
        take(engine.push(StreamSample(text: first, stopVisible: true, byteSize: 38, now: 0.1)))
        XCTAssertEqual(delivered, first)

        let lengths = [102, 154, 206, 238]
        var now = 0.2
        var sawCleanReflow = false
        for (index, length) in lengths.enumerated() {
            let current = grown(length)
            let update = engine.push(StreamSample(
                text: current,
                stopVisible: length < 238,
                byteSize: length,
                now: now
            ))
            now += 0.1
            if index == 0 {
                XCTAssertEqual(update.delta, "")
                XCTAssertTrue(update.ignoredGlitch)
                XCTAssertFalse(update.reflowed)
                XCTAssertEqual(update.emitted, first)
                XCTAssertEqual(update.authoritative, first)
                XCTAssertFalse(update.finished)
            } else {
                XCTAssertFalse(update.delta.isEmpty, "growth to \(length) must not be swallowed")
                if update.reflowed {
                    XCTAssertEqual(update.delta, "\n\n" + current)
                    sawCleanReflow = true
                }
                take(update)
                XCTAssertEqual(update.emitted, current)
                XCTAssertEqual(update.authoritative, current)
            }
        }
        XCTAssertTrue(sawCleanReflow)
        XCTAssertGreaterThan(reflowCount, 0)
        XCTAssertEqual(engine.emitted, full)
        XCTAssertEqual(engine.authoritative, full)
        XCTAssertEqual(delivered, first + "\n\n" + full)
        XCTAssertFalse(delivered.contains(first + String(repeating: "乙", count: 14)), "spliced 甲/乙 tail must not appear")
        XCTAssertFalse(delivered.contains("hello world!!XY"))

        let confirm = engine.push(StreamSample(text: full, stopVisible: false, byteSize: 238, now: now + 0.6))
        XCTAssertEqual(confirm.emitted, confirm.authoritative)
        XCTAssertEqual(confirm.emitted, full)
    }

    func testTailHoldbackAbsorbsLiveRewrite() {
        let prefix = String(repeating: "前", count: 24)
        let staleTail = String(repeating: "甲", count: 14)
        let rewrittenTail = String(repeating: "乙", count: 14)
        let first = prefix + staleTail
        func grown(_ count: Int) -> String {
            prefix + rewrittenTail + String(repeating: "丙", count: count - 38)
        }
        let full = grown(238)

        var engine = StreamingDiffEngine(tailHoldback: 24)
        var delivered = ""
        var reflowCount = 0
        func take(_ update: StreamUpdate) {
            delivered += update.delta
            if update.reflowed { reflowCount += 1 }
        }

        let opened = engine.push(StreamSample(text: first, stopVisible: true, byteSize: 38, now: 0, isStreaming: true))
        take(opened)
        XCTAssertEqual(opened.delta, String(first.prefix(14)))
        XCTAssertEqual(opened.emitted, String(first.prefix(14)))
        XCTAssertEqual(opened.authoritative, first)
        XCTAssertFalse(opened.emitted == opened.authoritative)
        XCTAssertFalse(opened.finished)

        let lengths = [102, 154, 206]
        var now = 0.1
        for length in lengths {
            let current = grown(length)
            XCTAssertTrue(current.hasPrefix(engine.emitted), "holdback must keep emitted inside the stable head")
            let update = engine.push(StreamSample(
                text: current,
                stopVisible: true,
                byteSize: length,
                now: now,
                isStreaming: true
            ))
            now += 0.1
            take(update)
            XCTAssertFalse(update.reflowed)
            XCTAssertEqual(update.authoritative, current)
            XCTAssertEqual(update.emitted, String(current.prefix(current.count - 24)))
            XCTAssertFalse(update.finished)
        }

        let done = engine.push(StreamSample(
            text: full,
            stopVisible: false,
            byteSize: 238,
            now: now,
            isStreaming: false
        ))
        take(done)
        XCTAssertFalse(done.reflowed)
        XCTAssertEqual(done.emitted, full)
        XCTAssertEqual(done.authoritative, full)
        XCTAssertEqual(delivered, full)
        XCTAssertEqual(reflowCount, 0)
        XCTAssertFalse(delivered.contains(String(repeating: "甲", count: 14) + String(repeating: "乙", count: 14)))

        var deep = StreamingDiffEngine(tailHoldback: 24)
        let head = String(repeating: "前", count: 24) + String(repeating: "甲", count: 14)
        var deepDelivered = deep.push(StreamSample(text: head, stopVisible: true, byteSize: 38, now: 0, isStreaming: true)).delta
        XCTAssertEqual(deep.emitted.count, 14)
        let rewrittenHead = "改" + String(head.dropFirst())
        XCTAssertFalse(rewrittenHead.hasPrefix(deep.emitted))
        let deepHeld = deep.push(StreamSample(text: rewrittenHead, stopVisible: true, byteSize: 38, now: 0.1, isStreaming: true))
        XCTAssertEqual(deepHeld.delta, "")
        XCTAssertTrue(deepHeld.ignoredGlitch)
        XCTAssertFalse(deepHeld.reflowed)
        let deepReflow = deep.push(StreamSample(text: rewrittenHead, stopVisible: true, byteSize: 38, now: 0.2, isStreaming: true))
        deepDelivered += deepReflow.delta
        XCTAssertTrue(deepReflow.reflowed)
        XCTAssertEqual(deepReflow.delta, "\n\n" + rewrittenHead)
        XCTAssertEqual(deepDelivered, String(head.prefix(14)) + "\n\n" + rewrittenHead)
        XCTAssertFalse(deepDelivered.contains(String(head.prefix(14)) + String(rewrittenHead.dropFirst(14))))
    }

    func testTailHoldbackFlushesAfterDelayAndOnSettle() {
        let body = String(repeating: "前", count: 24) + String(repeating: "甲", count: 14)
        XCTAssertEqual(body.count, 38)

        var delayed = StreamingDiffEngine(tailHoldback: 24, holdbackFlushDelay: 0.8)
        let held = delayed.push(StreamSample(text: body, stopVisible: true, byteSize: 38, now: 0, isStreaming: true))
        XCTAssertEqual(held.emitted.count, 14)
        XCTAssertEqual(held.authoritative, body)
        XCTAssertFalse(held.finished)
        let stillHeld = delayed.push(StreamSample(text: body, stopVisible: true, byteSize: 38, now: 0.4, isStreaming: true))
        XCTAssertEqual(stillHeld.delta, "")
        XCTAssertEqual(stillHeld.emitted.count, 14)
        let flushed = delayed.push(StreamSample(text: body, stopVisible: true, byteSize: 38, now: 0.8, isStreaming: true))
        XCTAssertEqual(flushed.delta, String(body.dropFirst(14)))
        XCTAssertEqual(flushed.emitted, body)
        XCTAssertEqual(flushed.authoritative, body)
        XCTAssertFalse(flushed.finished)

        var settled = StreamingDiffEngine(tailHoldback: 24)
        _ = settled.push(StreamSample(text: body, stopVisible: true, byteSize: 38, now: 0, isStreaming: true))
        let ended = settled.push(StreamSample(text: body, stopVisible: false, byteSize: 38, now: 0.1, isStreaming: false))
        XCTAssertEqual(ended.delta, String(body.dropFirst(14)))
        XCTAssertEqual(ended.emitted, body)

        var forced = StreamingDiffEngine(tailHoldback: 24)
        _ = forced.push(StreamSample(text: body, stopVisible: true, byteSize: 38, now: 0, isStreaming: true))
        let commit = forced.push(
            StreamSample(text: body, stopVisible: true, byteSize: 38, now: 0.1, isStreaming: true),
            commitReflow: true
        )
        XCTAssertEqual(commit.delta, String(body.dropFirst(14)))
        XCTAssertEqual(commit.emitted, body)
    }

    func testTransientTailGlitchDoesNotReflow() {
        let stable = "当前会话无法启动 Codex 子 agent：\n\n• T3 Code 的编完整"
        let glitch = "当前会话无法启动 Codex 子 agent：\n\n• T3 Code 的改写"
        XCTAssertFalse(glitch.hasPrefix(stable))
        var engine = StreamingDiffEngine()
        _ = engine.push(StreamSample(text: stable, stopVisible: true, byteSize: 40, now: 0))
        let flicker = engine.push(StreamSample(text: glitch, stopVisible: true, byteSize: 40, now: 0.1))
        XCTAssertEqual(flicker.delta, "")
        XCTAssertTrue(flicker.ignoredGlitch)
        XCTAssertFalse(flicker.reflowed)
        XCTAssertEqual(flicker.emitted, stable)
        let reverted = engine.push(StreamSample(text: stable + "后缀", stopVisible: true, byteSize: 48, now: 0.2))
        XCTAssertEqual(reverted.delta, "后缀")
        XCTAssertFalse(reverted.reflowed)
        XCTAssertEqual(reverted.emitted, stable + "后缀")
        XCTAssertEqual(reverted.authoritative, stable + "后缀")
    }

    func testPersistentMildTailRewriteSettlesEqual() {
        var engine = StreamingDiffEngine()
        _ = engine.push(StreamSample(text: "hello world!!", stopVisible: false, byteSize: 13, now: 0))
        let first = engine.push(StreamSample(text: "hello worldXY", stopVisible: false, byteSize: 13, now: 0.2))
        XCTAssertFalse(first.reflowed)
        XCTAssertEqual(first.emitted, "hello world!!")
        XCTAssertFalse(first.finished)
        let forced = engine.push(
            StreamSample(text: "hello worldXY", stopVisible: false, byteSize: 13, now: 0.3),
            commitReflow: true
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
        var engine = StreamingDiffEngine()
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
        var engine = StreamingDiffEngine()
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
        var newlineEngine = StreamingDiffEngine()
        var newlineDelivered = newlineEngine.push(
            StreamSample(text: newlineFirst, stopVisible: false, byteSize: newlineFirst.count, now: 0)
        ).delta
        _ = newlineEngine.push(StreamSample(text: newlineRewrite, stopVisible: false, byteSize: newlineRewrite.count, now: 0.2))
        let newlineForced = newlineEngine.push(
            StreamSample(text: newlineRewrite, stopVisible: false, byteSize: newlineRewrite.count, now: 0.3),
            commitReflow: true
        )
        newlineDelivered += newlineForced.delta
        XCTAssertTrue(newlineForced.reflowed)
        XCTAssertEqual(newlineForced.delta, "\n\n" + newlineRewrite)
        XCTAssertEqual(newlineDelivered, newlineFirst + "\n\n" + newlineRewrite)

        var heldEngine = StreamingDiffEngine(tailHoldback: 24)
        let live = "进度 " + family + " 还在写"
        let opened = heldEngine.push(StreamSample(text: live, stopVisible: true, byteSize: live.count, now: 0, isStreaming: true))
        XCTAssertEqual(opened.authoritative, live)
        XCTAssertTrue(opened.emitted.count < live.count)
        let grown = live + "\n下一行已经稳定下来了。"
        XCTAssertTrue(grown.hasPrefix(opened.emitted))
        let continued = heldEngine.push(StreamSample(text: grown, stopVisible: true, byteSize: grown.count, now: 0.1, isStreaming: true))
        XCTAssertFalse(continued.reflowed)
        let flushed = heldEngine.push(StreamSample(text: grown, stopVisible: false, byteSize: grown.count, now: 0.2, isStreaming: false))
        let holdbackDelivered = opened.delta + continued.delta + flushed.delta
        XCTAssertEqual(holdbackDelivered, grown)
        XCTAssertEqual(heldEngine.emitted, grown)
    }

    func testShortHeldReplyEmptyReadDoesNotWipeAuthoritative() {
        let short = String(repeating: "短", count: 20)
        XCTAssertTrue(short.count <= 24)
        var engine = StreamingDiffEngine(tailHoldback: 24)
        var delivered = ""
        let opened = engine.push(StreamSample(text: short, stopVisible: true, byteSize: short.count, now: 0, isStreaming: true))
        XCTAssertEqual(opened.emitted, "")
        XCTAssertEqual(opened.authoritative, short)
        XCTAssertFalse(opened.emitted == opened.authoritative)
        delivered += opened.delta

        let blank = engine.push(StreamSample(text: "", stopVisible: true, byteSize: short.count, now: 0.1, isStreaming: true))
        XCTAssertTrue(blank.ignoredGlitch)
        XCTAssertEqual(blank.emitted, "")
        XCTAssertEqual(blank.authoritative, short)
        XCTAssertEqual(blank.delta, "")

        let flushed = engine.push(StreamSample(text: short, stopVisible: false, byteSize: short.count, now: 0.2, isStreaming: false))
        XCTAssertEqual(flushed.emitted, short)
        XCTAssertEqual(flushed.authoritative, short)
        XCTAssertEqual(delivered + flushed.delta, short)
        XCTAssertTrue(flushed.finished || flushed.emitted == flushed.authoritative)
    }

    func testFlushTailFlushesHeldShortReplyWhileStopVisible() {
        let body = String(repeating: "前", count: 24) + String(repeating: "尾", count: 10)
        var engine = StreamingDiffEngine(tailHoldback: 24)
        let held = engine.push(StreamSample(text: body, stopVisible: true, byteSize: body.count, now: 0, isStreaming: true))
        XCTAssertEqual(held.emitted.count, body.count - 24)
        XCTAssertEqual(held.authoritative, body)
        XCTAssertFalse(held.finished)

        let flushed = engine.push(StreamSample(
            text: body,
            stopVisible: true,
            byteSize: body.count,
            now: 0.1,
            isStreaming: false,
            flushTail: true
        ))
        XCTAssertFalse(flushed.reflowed)
        XCTAssertEqual(flushed.emitted, body)
        XCTAssertEqual(flushed.authoritative, body)
        XCTAssertEqual(flushed.delta, String(body.dropFirst(held.emitted.count)))
        XCTAssertFalse(flushed.finished)
    }

    func testEmptyGlitchDoesNotWipeValidText() {
        var engine = StreamingDiffEngine()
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
        // obs 1: f31 only — thoughtLines stay empty, so nothing is emitted.
        XCTAssertEqual(stream.pushChunks(""), [])
        // obs 2: f21 Stating arrives; f31 Confirming is not a thought.
        XCTAssertEqual(
            stream.pushChunks(stating),
            [ThoughtChunk(messageId: idPrefix, text: stating)]
        )
        // obs 3: f21 grows with Drafting on the same messageId.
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
}
