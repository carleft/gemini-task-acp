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
        XCTAssertEqual(mild.authoritative, "hello worldXY")
        XCTAssertFalse(mild.finished)
        let calming = engine.push(StreamSample(text: "hello worldXY", stopVisible: false, byteSize: 8, now: 1.6))
        XCTAssertFalse(calming.finished)
        let settled = engine.push(StreamSample(text: "hello worldXY", stopVisible: false, byteSize: 8, now: 2.2))
        XCTAssertTrue(settled.finished)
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

        // Distinct steps emit separate messageIds so ACP clients do not collapse them into one block.
        var chunked = ThoughtStream(idPrefix: "thought-t1")
        XCTAssertEqual(
            chunked.pushChunks("Browsing online to check current Mac mini M6 prices in China"),
            [ThoughtChunk(messageId: "thought-t1-1", text: "Browsing online to check current Mac mini M6 prices in China")]
        )
        XCTAssertEqual(
            chunked.pushChunks(
                "Browsing online to check current Mac mini M6 prices in China\nGoogle Search"
            ),
            [ThoughtChunk(messageId: "thought-t1-2", text: "Google Search")]
        )
        XCTAssertEqual(
            chunked.pushChunks(
                "Browsing online to find current Mac mini M6 pricing in China\nGoogle Search"
            ),
            [ThoughtChunk(messageId: "thought-t1-3", text: "Browsing online to find current Mac mini M6 pricing in China")]
        )
        // Multiple new lines in one snapshot split into separate chunks with clean text.
        XCTAssertEqual(
            chunked.pushChunks(
                "Searching online for December pricing details\nBrowsing JD online"
            ),
            [
                ThoughtChunk(messageId: "thought-t1-4", text: "Searching online for December pricing details"),
                ThoughtChunk(messageId: "thought-t1-5", text: "Browsing JD online"),
            ]
        )
        // In-place suffix growth reuses the previous step's messageId.
        XCTAssertEqual(
            chunked.pushChunks("Browsing JD online to check December prices"),
            [ThoughtChunk(messageId: "thought-t1-5", text: " to check December prices")]
        )
        // Simultaneous fold-header swap and tail-line suffix growth in one frame
        // must still reuse the tail line's messageId instead of duplicating it.
        XCTAssertEqual(
            chunked.pushChunks("Checking official Apple stores\nBrowsing JD online to check December prices in China"),
            [
                ThoughtChunk(messageId: "thought-t1-6", text: "Checking official Apple stores"),
                ThoughtChunk(messageId: "thought-t1-5", text: " in China"),
            ]
        )
        // Repeated step later gets a fresh messageId.
        XCTAssertEqual(
            chunked.pushChunks("Google Search"),
            [ThoughtChunk(messageId: "thought-t1-7", text: "Google Search")]
        )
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
        XCTAssertEqual(patched.delta, "| 工程 | 简介 |\n|---|---|\n| gemini-task-acp | bridge |")
        XCTAssertEqual(patched.authoritative, rewritten)
        XCTAssertFalse(patched.delta.hasPrefix("\n\n"))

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
}
