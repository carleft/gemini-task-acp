import Foundation
import SQLite3

final class MessageExtractorTests {
    func runAll() throws {
        testMessageFencesPreferClosedDescription()
        testToolCardLabels()
        testFolderCardsAndPermissionGate()
        testRunningStepsStayOutOfAnswer()
        testCatalogCardsWaitingAndNoise()
        testSignedOutScreenDetection()
        testStaticAnswerAndCodeWidget()
        testAppearanceSeparatesThoughtsFromMarkdown()
        testCollapsedFoldLeavesFollowingBody()
        testContentColumnAnchorsIndent()
        testInfoChromeNeverBecomesThoughtOrAnswer()
        testSolidBodyInsideExpandedFoldStaysAnswer()
        testObjectReplacementIsStripped()
        testTailIndicesAndNodeApprovalExtraction()
        testUserPromptRowsAreExcludedFromLatestAssistant()
        testOrdinaryOpeningsStayAnswers()
    }

    func testMessageFencesPreferClosedDescription() {
        let closed = MessageExtractor.fence(
            description: "```swift\nlet value = 1\n```",
            language: "swift",
            body: "let value = 1"
        )
        XCTAssertEqual(closed, "```swift\nlet value = 1\n```")
        let rebuilt = MessageExtractor.fence(description: "```swift", language: "swift", body: "let value = 1")
        XCTAssertEqual(rebuilt, "```swift\nlet value = 1\n```")
        let rendered = MessageExtractor.render([
            .text("标题"),
            .code(description: "", language: "py", body: "print(1)"),
        ])
        XCTAssertEqual(rendered, "标题\n\n```py\nprint(1)\n```")
        XCTAssertTrue(MessageExtractor.fenceClosed("```\ncode\n```"))
        XCTAssertFalse(MessageExtractor.fenceClosed("```swift"))
    }

    func testToolCardLabels() {
        XCTAssertEqual(ToolConfirmation.commandName("要运行 \"echo hi\" 吗？"), "echo hi")
        XCTAssertEqual(ToolConfirmation.commandName("Do you want to run \"ls\"?"), "ls")
        XCTAssertNil(ToolConfirmation.commandName("允许"))
        XCTAssertTrue(ToolConfirmation.isAllow(id: "tab_stop_允许", title: "", description: ""))
        XCTAssertTrue(ToolConfirmation.isDeny(id: "", title: "拒绝", description: ""))
        XCTAssertTrue(ToolConfirmation.isDeny(id: "", title: "", description: "Cancel"))
        XCTAssertTrue(ToolConfirmation.isDeny(id: "tab_stop_Skip", title: "", description: "Skip"))
        XCTAssertTrue(ToolConfirmation.isDeny(id: "", title: "跳过", description: ""))
        XCTAssertTrue(ToolConfirmation.isAllow(id: "tab_stop_Allow", title: "", description: "Allow"))
        XCTAssertFalse(ToolConfirmation.isAllow(id: "send_button", title: "发送", description: ""))
        XCTAssertFalse(ToolConfirmation.isAllow(id: "", title: "Allow access to AI?", description: ""))
    }

    func testFolderCardsAndPermissionGate() {
        let english = ToolConfirmation.parseApproval("""
        Connect Folders
        Allow access to the following folder(s):
        • /Users/carlzuo/Projects/AI
        """)
        XCTAssertEqual(english?.kind, "folder")
        XCTAssertEqual(english?.target, "/Users/carlzuo/Projects/AI")
        XCTAssertEqual(english?.title, "Allow access to /Users/carlzuo/Projects/AI")
        let chinese = ToolConfirmation.parseApproval("""
        连接文件夹
        允许访问以下文件夹：
        • /Users/carlzuo/Projects/AI
        """)
        XCTAssertEqual(chinese?.kind, "folder")
        XCTAssertEqual(chinese?.target, "/Users/carlzuo/Projects/AI")
        XCTAssertEqual(chinese?.title, "允许访问 /Users/carlzuo/Projects/AI")
        let live = ToolConfirmation.parseApproval("""
        Allow access to AI?
        Allow Gemini to see and control AI to complete your task? Learn more
        """)
        XCTAssertEqual(live?.kind, "folder")
        XCTAssertEqual(live?.target, "AI")
        XCTAssertEqual(live?.identity, "folder:AI")
        let command = ToolConfirmation.parseApproval("Do you want to run \"ls\"?")
        XCTAssertEqual(command?.kind, "execute")
        XCTAssertEqual(command?.target, "ls")

        var gate = PermissionGate()
        let card = english!
        XCTAssertTrue(gate.claim(card))
        XCTAssertFalse(gate.claim(card))
        XCTAssertTrue(gate.claim(live!))
        XCTAssertTrue(gate.blocksFinish(
            cardVisible: true,
            stopVisible: false,
            answer: "Locating your ai folder to list your local engineering projects",
            byteSize: 20,
            now: 10
        ))
        gate.resolved(now: 10, byteSize: 20, answer: "")
        gate.cardHidden()
        XCTAssertTrue(gate.blocksFinish(cardVisible: false, stopVisible: false, answer: "", byteSize: 20, now: 12))
        XCTAssertFalse(gate.blocksFinish(cardVisible: false, stopVisible: true, answer: "", byteSize: 20, now: 12.2))
        gate.resolved(now: 20, byteSize: 4, answer: "")
        XCTAssertFalse(gate.blocksFinish(
            cardVisible: false,
            stopVisible: false,
            answer: "AI projects: gemini-task-acp",
            byteSize: 30,
            now: 21
        ))
    }

    func testRunningStepsStayOutOfAnswer() {
        let steps = MessageNode(role: "AXGroup", children: [
            MessageNode(role: "AXStaticText", value: "Locating your ai folder to list your local engineering projects"),
            MessageNode(role: "AXStaticText", value: "查找电脑上名为 ai 的文件夹"),
            MessageNode(role: "AXStaticText", value: "查找名称包含 ai 和 project 的文件夹"),
        ])
        let card = MessageNode(role: "AXGroup", description: "Allow access to AI?", children: [
            MessageNode(role: "AXHeading", description: "Allow access to AI?"),
            MessageNode(role: "AXStaticText", value: "Allow Gemini to see and control AI to complete your task? Learn more"),
            MessageNode(role: "AXButton", identifier: "tab_stop_Cancel", description: "Cancel"),
            MessageNode(role: "AXButton", identifier: "tab_stop_Allow", description: "Allow"),
        ])
        let running = MessageNode(role: "AXGroup", children: [
            MessageNode(role: "AXButton", description: "Checking project folders in the AI directory", value: "Expanded"),
            steps,
            card,
            MessageNode(role: "AXStaticText", value: "Waiting for input"),
            MessageNode(role: "AXButton", identifier: "copy-button", description: "Copy response"),
        ])
        let leaked = MessageExtractor.extract(running, stopVisible: true)
        XCTAssertEqual(leaked.answerText, "")
        XCTAssertTrue(leaked.hasCopyResponse)
        XCTAssertTrue(leaked.thoughtText.contains("Locating your ai folder to list your local engineering projects"))
        XCTAssertTrue(leaked.thoughtText.contains("查找电脑上名为 ai 的文件夹"))
        XCTAssertTrue(leaked.thoughtText.contains("查找名称包含 ai 和 project 的文件夹"))
        XCTAssertTrue(leaked.thoughtText.contains("Allow access to AI?"))
        XCTAssertFalse(leaked.answerText.contains("Allow access"))
        XCTAssertFalse(leaked.thoughtText.contains("Waiting for input"))
        XCTAssertTrue(leaked.waitingForInput)

        let connect = MessageNode(role: "AXGroup", description: "Connect Folders", children: [
            MessageNode(role: "AXStaticText", value: "Allow access to the following folder(s):\n• /Users/carlzuo/Projects/AI"),
            MessageNode(role: "AXButton", identifier: "tab_stop_Skip", description: "Skip"),
            MessageNode(role: "AXButton", identifier: "tab_stop_Allow", description: "Allow"),
        ])
        let connectTurn = MessageExtractor.extract(
            MessageNode(role: "AXGroup", children: [steps, connect]),
            stopVisible: false
        )
        XCTAssertEqual(connectTurn.answerText, "")
        XCTAssertTrue(connectTurn.thoughtText.contains("/Users/carlzuo/Projects/AI"))
        XCTAssertFalse(connectTurn.answerText.contains("Connect Folders"))

        let answered = MessageNode(role: "AXGroup", children: [
            MessageNode(role: "AXButton", description: "Checking project folders in the AI directory", value: ""),
            steps,
            MessageNode(role: "AXGroup", description: "Projects under AI.\n\n- gemini-task-acp"),
        ])
        let done = MessageExtractor.extract(answered, stopVisible: false)
        XCTAssertEqual(done.answerText, "Projects under AI.\n\n- gemini-task-acp")
        XCTAssertFalse(done.answerText.contains("Locating"))
        XCTAssertFalse(done.answerText.contains("查找"))
        XCTAssertTrue(done.thoughtText.contains("查找名称包含 ai 和 project 的文件夹"))
    }

    func testCatalogCardsWaitingAndNoise() {
        let granted = GeminiUICatalog.parse("要授予对“AI”的访问权限吗？")
        XCTAssertEqual(granted?.kind, "folder")
        XCTAssertEqual(granted?.target, "AI")
        XCTAssertEqual(granted?.acpKind, "read")
        let files = GeminiUICatalog.parse("Allow Gemini to access files in /Users/carlzuo/Projects/AI?")
        XCTAssertEqual(files?.kind, "folder")
        XCTAssertEqual(files?.target, "/Users/carlzuo/Projects/AI")
        let run = GeminiUICatalog.parse("Run ls?")
        XCTAssertEqual(run?.kind, "execute")
        XCTAssertEqual(run?.target, "ls")
        let network = GeminiUICatalog.parse("Always allow Gemini to use network access?")
        XCTAssertEqual(network?.kind, "network")
        XCTAssertEqual(network?.acpKind, "execute")
        let browser = GeminiUICatalog.parse("Confirm this action\nGemini wants to click “OK” on example.com.")
        XCTAssertEqual(browser?.kind, "browser")
        let chineseNet = GeminiUICatalog.parse("允许 Gemini 在此对话中访问网络吗？")
        XCTAssertEqual(chineseNet?.kind, "network")
        XCTAssertTrue(GeminiUICatalog.isAllow(id: "", title: "Continue", description: ""))
        XCTAssertTrue(GeminiUICatalog.isAllow(id: "", title: "确认", description: ""))
        XCTAssertTrue(GeminiUICatalog.isDeny(id: "", title: "Not now", description: ""))
        XCTAssertTrue(GeminiUICatalog.isDeny(id: "", title: "Don’t allow", description: ""))
        XCTAssertFalse(GeminiUICatalog.isAllow(id: "", title: "Don’t allow", description: ""))
        XCTAssertTrue(GeminiUICatalog.isWaiting("Waiting for input"))
        XCTAssertTrue(GeminiUICatalog.isWaiting("正在等待输入"))
        XCTAssertTrue(GeminiUICatalog.isWaiting("需要注意"))
        XCTAssertTrue(GeminiUICatalog.isNoise("Gemini is AI and can make mistakes."))
        XCTAssertTrue(GeminiUICatalog.isNoise(
            "Files in your connected folders are backed up for this task. Backups are available for up to 24 hours."
        ))
        XCTAssertFalse(GeminiUICatalog.isNoise("AI 目录下的工程：\n\n- gemini-task-acp"))
        let quoted = "直接复制下面这段发给 Agent 即可：\n```markdown\n" + String(repeating: "正文 ", count: 80) + "\nGemini is AI and can make mistakes.\n```"
        XCTAssertFalse(GeminiUICatalog.isNoise(quoted))
        var gate = PermissionGate()
        gate.resolved(now: 0, byteSize: 1, answer: "")
        XCTAssertTrue(gate.blocksFinish(cardVisible: false, stopVisible: false, answer: "", byteSize: 1, now: 7))
        XCTAssertFalse(gate.blocksFinish(cardVisible: false, stopVisible: false, answer: "", byteSize: 1, now: 8.1))
        var end = TurnEndGate(emptyWait: 6)
        XCTAssertFalse(end.ready(
            stopVisible: false,
            answerEmpty: true,
            waiting: true,
            approving: false,
            updateFinished: true,
            now: 30
        ))
        XCTAssertFalse(end.ready(
            stopVisible: false,
            answerEmpty: false,
            waiting: false,
            approving: true,
            updateFinished: true,
            now: 31
        ))
    }

    func testSignedOutScreenDetection() {
        XCTAssertTrue(GeminiUICatalog.isSignInScreen(
            windowTitle: "Gemini Sign In",
            texts: ["Welcome to Gemini"],
            buttons: ["Sign in", "Create account"],
            hasComposer: false
        ))
        XCTAssertTrue(GeminiUICatalog.isSignInScreen(
            windowTitle: "登录 Gemini",
            texts: ["欢迎使用 Gemini"],
            buttons: ["登录", "创建账号"],
            hasComposer: false
        ))
        XCTAssertTrue(GeminiUICatalog.isSignInScreen(
            windowTitle: "Gemini",
            texts: ["Welcome to Gemini"],
            buttons: ["Sign in"],
            hasComposer: false
        ))
        XCTAssertFalse(GeminiUICatalog.isSignInScreen(
            windowTitle: "Gemini Sign In",
            texts: ["Welcome to Gemini"],
            buttons: ["Sign in", "Create account"],
            hasComposer: true
        ))
        XCTAssertFalse(GeminiUICatalog.isSignInScreen(
            windowTitle: "Gemini",
            texts: ["Welcome to Gemini", "A chat about sign-in buttons"],
            buttons: ["Sign in"],
            hasComposer: true
        ))
        XCTAssertFalse(GeminiUICatalog.isSignInScreen(
            windowTitle: "Gemini",
            texts: ["Welcome to Gemini"],
            buttons: ["Copy response"],
            hasComposer: false
        ))
    }

    func testStaticAnswerAndCodeWidget() {
        let steps = MessageNode(role: "AXGroup", children: [
            MessageNode(role: "AXStaticText", value: "Checking project folders in the AI directory"),
            MessageNode(role: "AXStaticText", value: "Thinking it through"),
            MessageNode(role: "AXStaticText", value: "尝试列出 AI 项目目录的内容"),
        ])
        let answered = MessageNode(role: "AXGroup", children: [
            MessageNode(role: "AXButton", description: "Checking project folders in the AI directory", value: "Collapsed"),
            steps,
            MessageNode(role: "AXStaticText", value: "AI 目录下的工程：\n\n- gemini-task-acp\n- geminidock"),
            MessageNode(
                role: "AXTextArea",
                value: "Files in your connected folders are backed up for this task. Backups are available for up to 24 hours or until you send your next prompt."
            ),
            MessageNode(role: "AXStaticText", value: "Gemini is AI and can make mistakes."),
            MessageNode(role: "AXButton", identifier: "copy-button", description: "Copy response"),
        ])
        let turn = MessageExtractor.extract(answered, stopVisible: false)
        XCTAssertEqual(turn.answerText, "AI 目录下的工程：\n\n- gemini-task-acp\n- geminidock")
        XCTAssertTrue(turn.thoughtText.contains("尝试列出 AI 项目目录的内容"))
        XCTAssertFalse(turn.answerText.contains("Thinking it through"))
        XCTAssertFalse(turn.answerText.contains("backed up"))
        XCTAssertFalse(turn.answerText.contains("can make mistakes"))
        XCTAssertTrue(turn.hasCopyResponse)

        let names = MessageExtractor.extract(MessageNode(role: "AXGroup", children: [
            MessageNode(role: "AXStaticText", value: "gemini-task-acp"),
            MessageNode(role: "AXStaticText", value: "geminidock"),
        ]), stopVisible: false)
        XCTAssertEqual(names.answerText, "gemini-task-acp\n\ngeminidock")

        let code = MessageExtractor.extract(MessageNode(role: "AXGroup", children: [
            MessageNode(role: "AXButton", description: "Generated the prompt.", value: "Collapsed"),
            MessageNode(
                role: "AXButton",
                identifier: "code-widget-copy-button",
                description: "直接复制下面这段发给 Agent 即可：\n```markdown\nhello\nGemini is AI and can make mistakes.\n```",
                value: "直接复制"
            ),
            MessageNode(role: "AXButton", identifier: "copy-button", description: "Copy response"),
        ]), stopVisible: false)
        XCTAssertTrue(code.answerText.contains("```markdown"))
        XCTAssertTrue(code.answerText.contains("hello"))
        XCTAssertTrue(code.answerText.contains("can make mistakes"))
        XCTAssertFalse(code.answerText.contains("Generated the prompt"))
        XCTAssertTrue(code.thoughtText.contains("Generated the prompt."))
    }

    func testAppearanceSeparatesThoughtsFromMarkdown() {
        let steps = [
            "查询 Gemini 4 Neon 和 Hydrogen 的区别",
            "Google Search",
            "Translating ...",
            "Contrasting ...",
        ]
        let aligned = "两者都是 Gemini 4 的型号，定位不同"
        let markdown = "Gemini 4 **Neon** 和 **Hydrogen** 的区别如下。\n\n- Neon\n- Hydrogen"
        let plain = "Gemini 4 Neon 和 Hydrogen 的区别如下。\n\n- Neon\n- Hydrogen"
        // Collapsed folds do not absorb the next group; that case is separate.
        let folds = ["Expanded", "已展开", "Expanded", "已展开"]
        let widths: [CGFloat] = [200, 720, 1400, 2200]
        for (width, fold) in zip(widths, folds) {
            let turn = Self.finishedReply(
                width: width,
                fold: fold,
                steps: steps,
                aligned: aligned,
                markdown: markdown,
                plain: plain
            )
            XCTAssertEqual(turn.answerText, markdown, "width \(width) fold \(fold)")
            XCTAssertTrue(turn.answerText.contains("**Neon**"), "width \(width)")
            XCTAssertTrue(turn.answerText.contains("**Hydrogen**"), "width \(width)")
            XCTAssertFalse(turn.answerText.contains(plain), "width \(width)")
            for step in steps {
                XCTAssertTrue(turn.thoughtText.contains(step), "missing \(step) width \(width): \(turn.thoughtText)")
                XCTAssertFalse(turn.answerText.contains(step), "leaked \(step) width \(width): \(turn.answerText)")
            }
            XCTAssertTrue(turn.thoughtText.contains(aligned), "width \(width): \(turn.thoughtText)")
            XCTAssertFalse(turn.answerText.contains(aligned), "width \(width)")
            XCTAssertFalse(turn.thoughtText.contains("Complete"), turn.thoughtText)
            XCTAssertFalse(turn.thoughtText.contains("完成"), turn.thoughtText)
            XCTAssertFalse(turn.answerText.contains("Complete"), turn.answerText)
            XCTAssertFalse(turn.answerText.contains("完成"), turn.answerText)
            XCTAssertTrue(turn.hasCopyResponse)
        }

        let alphaOnly = MessageExtractor.extract(MessageNode(role: "AXGroup", children: steps.map { step in
            MessageNode(role: "AXStaticText", description: "", value: step, foregroundAlpha: 0.55)
        } + [
            MessageNode(role: "AXStaticText", description: "", value: "Complete", foregroundAlpha: 0.9),
            MessageNode(role: "AXStaticText", description: "", value: "完成", foregroundAlpha: 0.9),
        ]), stopVisible: true)
        XCTAssertEqual(alphaOnly.answerText, "")
        for step in steps {
            XCTAssertTrue(alphaOnly.thoughtText.contains(step), alphaOnly.thoughtText)
        }
        XCTAssertFalse(alphaOnly.thoughtText.contains("Complete"))
        XCTAssertFalse(alphaOnly.thoughtText.contains("完成"))

        for width in widths {
            let indented = MessageExtractor.extract(
                Self.anchoredSteps(width: width, indent: max(width * 0.04, 12), lines: steps),
                stopVisible: true
            )
            XCTAssertEqual(indented.answerText, "", "width \(width) thought \(indented.thoughtText)")
            for step in steps {
                XCTAssertTrue(indented.thoughtText.contains(step), "width \(width): \(indented.thoughtText)")
            }
        }

        // 10pt is past the 6pt floor on a narrow row, and short of 1.5% on a wide row.
        let narrow = MessageExtractor.extract(
            Self.anchoredSteps(width: 400, indent: 10, lines: steps),
            stopVisible: true
        )
        XCTAssertEqual(narrow.answerText, "")
        XCTAssertTrue(narrow.thoughtText.contains("Google Search"), narrow.thoughtText)

        let wide = MessageExtractor.extract(
            Self.anchoredSteps(width: 2000, indent: 20, lines: ["Google Search"]),
            stopVisible: false
        )
        XCTAssertEqual(wide.answerText, "Google Search")
        XCTAssertEqual(wide.thoughtText, "")

        let streaming = MessageExtractor.extract(
            Self.finishedReplyNode(width: 960, fold: "Expanded", steps: steps, aligned: aligned, markdown: markdown, plain: plain, includeBody: false),
            stopVisible: true
        )
        XCTAssertEqual(streaming.answerText, "")
        for step in steps {
            XCTAssertTrue(streaming.thoughtText.contains(step), streaming.thoughtText)
            XCTAssertFalse(streaming.answerText.contains(step))
        }
        XCTAssertTrue(streaming.thoughtText.contains(aligned), streaming.thoughtText)
        XCTAssertFalse(streaming.thoughtText.contains("Complete"))
        XCTAssertFalse(streaming.answerText.contains("Complete"))
    }

    /// A collapsed fold has no step list. The anonymous group after it is the reply,
    /// and the copy button sits on a later sibling, so copy-detection cannot save it.
    func testCollapsedFoldLeavesFollowingBody() {
        let body = "这是已经写完的正文，包含 **重点**。"
        let plain = "这是已经写完的正文，包含 重点。"
        for fold in ["Collapsed", "已折叠"] {
            let turn = MessageExtractor.extract(MessageNode(role: "AXGroup", children: [
                MessageNode(role: "AXButton", value: fold),
                MessageNode(role: "AXGroup", description: "", children: [
                    MessageNode(
                        role: "AXStaticText",
                        description: body,
                        value: plain,
                        foregroundAlpha: 0.85
                    ),
                ]),
                MessageNode(role: "AXGroup", children: [
                    MessageNode(role: "AXButton", identifier: "copy-button", description: "Copy response"),
                ]),
            ]), stopVisible: false)
            XCTAssertEqual(turn.answerText, body, fold)
            XCTAssertFalse(turn.thoughtText.contains(body), "\(fold) \(turn.thoughtText)")
            XCTAssertFalse(turn.thoughtText.contains(plain), "\(fold) \(turn.thoughtText)")
            XCTAssertTrue(turn.hasCopyResponse, fold)
        }
    }

    /// The row and cell sit at 496. Text starts at 551. Using the cell edge would
    /// indent the body past the thought threshold and swallow it.
    func testContentColumnAnchorsIndent() {
        let width: CGFloat = 720
        let rowX: CGFloat = 496
        let columnX: CGFloat = 551
        let turn = MessageExtractor.extract(MessageNode(
            role: "AXRow",
            minX: rowX,
            width: width,
            children: [
                MessageNode(role: "AXCell", minX: rowX, width: width, children: [
                    MessageNode(role: "AXGroup", minX: rowX, width: width, children: [
                        MessageNode(
                            role: "AXStaticText",
                            description: "",
                            value: "普通正文",
                            minX: columnX,
                            width: 400,
                            foregroundAlpha: 0.85
                        ),
                        MessageNode(
                            role: "AXStaticText",
                            description: "",
                            value: "某个步骤",
                            minX: 583,
                            width: 360,
                            foregroundAlpha: 0.85
                        ),
                    ]),
                ]),
            ]
        ), stopVisible: false)
        XCTAssertEqual(turn.answerText, "普通正文")
        XCTAssertFalse(turn.thoughtText.contains("普通正文"), turn.thoughtText)
        XCTAssertTrue(turn.thoughtText.contains("某个步骤"), turn.thoughtText)
        XCTAssertFalse(turn.answerText.contains("某个步骤"), turn.answerText)
    }

    func testInfoChromeNeverBecomesThoughtOrAnswer() {
        let body = "修改已经完成，测试通过。"
        let turn = MessageExtractor.extract(MessageNode(role: "AXGroup", children: [
            MessageNode(role: "AXButton", description: "info"),
            MessageNode(role: "AXButton", description: "info_outline"),
            MessageNode(role: "AXStaticText", description: body, value: body, foregroundAlpha: 0.85),
            MessageNode(role: "AXButton", identifier: "copy-button", description: "Copy response"),
        ]), stopVisible: false)
        XCTAssertEqual(turn.answerText, body)
        XCTAssertFalse(turn.thoughtText.contains("info"), turn.thoughtText)
        XCTAssertTrue(GeminiUICatalog.isNoise("info"))
        XCTAssertTrue(GeminiUICatalog.isNoise("info_outline"))

        let buttonOnly = MessageExtractor.extract(MessageNode(role: "AXGroup", children: [
            MessageNode(role: "AXButton", description: "info"),
        ]), stopVisible: true)
        XCTAssertEqual(buttonOnly.thoughtText, "")
        XCTAssertEqual(buttonOnly.answerText, "")
    }

    func testSolidBodyInsideExpandedFoldStaysAnswer() {
        let body = "已完成修改，并补上了单元测试。"
        let step = "查看 AcpServer.swift"
        let turn = MessageExtractor.extract(MessageNode(role: "AXGroup", children: [
            MessageNode(role: "AXButton", description: "思考过程", value: "Expanded"),
            MessageNode(role: "AXGroup", children: [
                MessageNode(role: "AXStaticText", description: "", value: step, foregroundAlpha: 0.55),
                MessageNode(role: "AXStaticText", description: body, value: body, foregroundAlpha: 0.85),
            ]),
        ]), stopVisible: false)
        XCTAssertEqual(turn.answerText, body)
        XCTAssertFalse(turn.thoughtText.contains(body), turn.thoughtText)
        XCTAssertTrue(turn.thoughtText.contains(step), turn.thoughtText)

        let heading = MessageExtractor.extract(MessageNode(role: "AXGroup", children: [
            MessageNode(role: "AXButton", description: "思考过程", value: "已展开"),
            MessageNode(role: "AXGroup", children: [
                MessageNode(role: "AXStaticText", description: "", value: step, foregroundAlpha: 0.55),
                MessageNode(role: "AXHeading", description: body, value: body, foregroundAlpha: 0.85),
            ]),
        ]), stopVisible: false)
        XCTAssertEqual(heading.answerText, body)
        XCTAssertFalse(heading.thoughtText.contains(body), heading.thoughtText)
        XCTAssertTrue(heading.thoughtText.contains(step), heading.thoughtText)

        // A progress-shaped heading at body opacity is still the answer.
        let progressHeading = "查看 AcpServer.swift，超时已经去掉。"
        let progress = MessageExtractor.extract(MessageNode(role: "AXGroup", children: [
            MessageNode(role: "AXButton", description: "思考过程", value: "Expanded"),
            MessageNode(role: "AXGroup", children: [
                MessageNode(role: "AXStaticText", description: "", value: step, foregroundAlpha: 0.55),
                MessageNode(
                    role: "AXHeading",
                    description: progressHeading,
                    value: progressHeading,
                    foregroundAlpha: 0.85
                ),
            ]),
        ]), stopVisible: false)
        XCTAssertEqual(progress.answerText, progressHeading)
        XCTAssertFalse(progress.thoughtText.contains(progressHeading), progress.thoughtText)
        XCTAssertTrue(progress.thoughtText.contains(step), progress.thoughtText)

        // A value-only heading is body structure even when indented.
        let indentedHeading = "正文标题"
        let indented = MessageExtractor.extract(MessageNode(role: "AXGroup", minX: 10, width: 800, children: [
            MessageNode(
                role: "AXHeading",
                description: "",
                value: indentedHeading,
                minX: 40,
                width: 600,
                foregroundAlpha: 0.85
            ),
        ]), stopVisible: false)
        XCTAssertEqual(indented.answerText, indentedHeading)
        XCTAssertEqual(indented.thoughtText, "")
    }

    private static func finishedReply(
        width: CGFloat,
        fold: String,
        steps: [String],
        aligned: String,
        markdown: String,
        plain: String
    ) -> ExtractedTurn {
        MessageExtractor.extract(
            finishedReplyNode(
                width: width,
                fold: fold,
                steps: steps,
                aligned: aligned,
                markdown: markdown,
                plain: plain,
                includeBody: true
            ),
            stopVisible: false
        )
    }

    private static func finishedReplyNode(
        width: CGFloat,
        fold: String,
        steps: [String],
        aligned: String,
        markdown: String,
        plain: String,
        includeBody: Bool
    ) -> MessageNode {
        let baseX = width * 0.02
        let indent = max(width * 0.04, 12)
        func line(_ text: String, alpha: Double, x: CGFloat) -> MessageNode {
            MessageNode(
                role: "AXStaticText",
                description: "",
                value: text,
                minX: x,
                width: width * 0.8,
                foregroundAlpha: alpha
            )
        }
        let thought = MessageNode(role: "AXGroup", minX: baseX, width: width, children: [
            MessageNode(role: "AXGroup", minX: baseX, width: width, children: [
                MessageNode(role: "AXGroup", minX: baseX + indent, width: width * 0.8, children: [
                    line(steps[0], alpha: 0.55, x: baseX + indent),
                ]),
            ]),
            MessageNode(role: "AXGroup", minX: baseX, width: width, children: [
                MessageNode(role: "AXGroup", minX: baseX + indent, width: width * 0.8, children: [
                    line(steps[1], alpha: 0.55, x: baseX + indent),
                ]),
            ]),
            MessageNode(role: "AXGroup", minX: baseX + indent, width: width * 0.8, children: [
                line(steps[2], alpha: 0.55, x: baseX + indent),
            ]),
            MessageNode(role: "AXGroup", minX: baseX + indent, width: width * 0.8, children: [
                line(steps[3], alpha: 0.55, x: baseX + indent),
            ]),
            line(aligned, alpha: 0.85, x: baseX),
            line("Complete", alpha: 0.92, x: baseX + indent),
            line("完成", alpha: 0.92, x: baseX),
        ])
        var children = [
            MessageNode(
                role: "AXButton",
                description: "思考摘要：对比两个模型",
                value: fold,
                minX: baseX,
                width: max(width * 0.4, 80)
            ),
            thought,
        ]
        if includeBody {
            children.append(MessageNode(
                role: "AXStaticText",
                description: markdown,
                value: plain,
                minX: baseX,
                width: width * 0.9,
                foregroundAlpha: 0.85
            ))
        }
        children.append(MessageNode(role: "AXGroup", minX: baseX, width: width, children: [
            MessageNode(role: "AXButton", identifier: "copy-button", description: "Copy response", minX: baseX),
        ]))
        return MessageNode(role: "AXGroup", minX: baseX, width: width, children: children)
    }

    private static func anchoredSteps(width: CGFloat, indent: CGFloat, lines: [String]) -> MessageNode {
        let baseX: CGFloat = 10
        let texts = lines.map { text in
            MessageNode(
                role: "AXStaticText",
                description: "",
                value: text,
                minX: baseX + indent,
                width: width * 0.6
            )
        }
        return MessageNode(role: "AXGroup", minX: baseX, width: width, children: [
            MessageNode(role: "AXGroup", minX: baseX, width: width, children: texts + [
                MessageNode(role: "AXStaticText", description: "", value: "Complete", minX: baseX, width: width * 0.4),
            ]),
        ])
    }

    func testObjectReplacementIsStripped() {
        let denial = "当前会话只连接了 \u{FFFC} `.t3`，没有权限读取 /Users/carlzuo/Projects/AI"
        let turn = MessageExtractor.extract(MessageNode(role: "AXGroup", children: [
            MessageNode(role: "AXButton", description: "Checking \u{FFFC} folders", value: "Collapsed"),
            MessageNode(role: "AXStaticText", value: denial),
            MessageNode(role: "AXStaticText", value: "见下：\n\n```\n    a  b\n```"),
            MessageNode(role: "AXButton", identifier: "copy-button", description: "Copy response"),
        ]), stopVisible: false)
        XCTAssertFalse(turn.answerText.contains("\u{FFFC}"))
        XCTAssertFalse(turn.thoughtText.contains("\u{FFFC}"))
        XCTAssertTrue(turn.answerText.contains("只连接了 `.t3`"))
        XCTAssertFalse(turn.answerText.contains("  `.t3`"))
        XCTAssertTrue(turn.answerText.contains("    a  b"))
        XCTAssertEqual(turn.thoughtText, "Checking folders")
        XCTAssertEqual(
            MessageExtractor.sanitizeText("图标\u{FFFC}后"),
            "图标 后"
        )
    }

    func testOrdinaryOpeningsStayAnswers() {
        let kept = [
            "I updated the config file.\n\nHere is what changed:\n- a",
            "The build succeeded without errors.\n\nYou can now run the app.",
            "Here is the summary you asked for.\n\nDetails...",
            "1. First step done.\n\nNext...",
            "Done. I fixed it. Tests pass.\n\nDetails",
        ]
        for text in kept {
            let turn = MessageExtractor.extract(
                MessageNode(role: "AXStaticText", value: text),
                stopVisible: false
            )
            XCTAssertEqual(turn.answerText, text, text)
            XCTAssertEqual(turn.thoughtText, "", text)
        }

        let legacy = MessageExtractor.extract(
            MessageNode(role: "AXStaticText", value: "Sent the requested pong character.\n\npong"),
            stopVisible: false
        )
        XCTAssertEqual(legacy.thoughtText, "Sent the requested pong character.")
        XCTAssertEqual(legacy.answerText, "pong")

        let visible = MessageExtractor.extract(
            MessageNode(
                role: "AXStaticText",
                description: "Sent the requested pong character.\n\npong",
                minX: 12,
                width: 400,
                foregroundAlpha: 0.9
            ),
            stopVisible: false
        )
        XCTAssertEqual(visible.answerText, "Sent the requested pong character.\n\npong")
        XCTAssertEqual(visible.thoughtText, "")

        let alreadySplit = MessageExtractor.extract(
            MessageNode(role: "AXGroup", children: [
                MessageNode(role: "AXStaticText", value: "Checking files"),
                MessageNode(role: "AXStaticText", value: "Sent the requested pong character.\n\npong"),
            ]),
            stopVisible: false
        )
        XCTAssertEqual(alreadySplit.thoughtText, "Checking files")
        XCTAssertEqual(alreadySplit.answerText, "Sent the requested pong character.\n\npong")
    }

    func testTailIndicesAndNodeApprovalExtraction() {
        // Out-of-order minY simulates SwiftUI virtualized/recycled AXRows.
        let ys: [CGFloat?] = [300, 100, 500, 200, 400]
        XCTAssertEqual(MessageExtractor.tailIndices(ys: ys, limit: 3), [0, 4, 2])
        XCTAssertEqual(MessageExtractor.tailIndices(ys: [10, 20], limit: 4), [0, 1])
        XCTAssertEqual(MessageExtractor.tailIndices(ys: [], limit: 4), [])
        // Strict weak ordering regression: mixed nil/NaN and 0.4-step jitter must not cycle or trap.
        XCTAssertEqual(MessageExtractor.tailIndices(ys: [100, nil, 50], limit: 2), [2, 0])
        XCTAssertEqual(MessageExtractor.tailIndices(ys: [10.4, 10.0, 9.6, .nan, nil], limit: 3), [0, 1, 2])
        XCTAssertEqual(MessageExtractor.tailIndices(ys: [10.6, 10.0, 9.4, .nan, nil], limit: 3), [2, 1, 0])
        let jitter: [CGFloat?] = (0..<40).map { idx in
            idx % 5 == 0 ? nil : CGFloat(idx % 7) * 0.4
        }
        let picked = MessageExtractor.tailIndices(ys: jitter, limit: 4)
        XCTAssertEqual(picked.count, 4)

        let card = MessageNode(role: "AXGroup", description: "Allow access to AI?", children: [
            MessageNode(role: "AXHeading", description: "Allow access to AI?"),
            MessageNode(role: "AXStaticText", value: "Allow Gemini to see and control AI to complete your task?"),
            MessageNode(role: "AXButton", identifier: "tab_stop_Cancel", description: "Cancel"),
            MessageNode(role: "AXButton", identifier: "tab_stop_Allow", description: "Allow"),
        ])
        let row = MessageNode(role: "AXRow", children: [
            MessageNode(role: "AXGroup", children: [card]),
        ])
        let extracted = MessageExtractor.extractApproval(from: row)
        XCTAssertEqual(extracted?.kind, "folder")
        XCTAssertEqual(extracted?.target, "AI")
        XCTAssertNil(MessageExtractor.extractApproval(from: MessageNode(role: "AXRow", children: [
            MessageNode(role: "AXStaticText", value: "plain answer"),
        ])))
    }

    func testUserPromptRowsAreExcludedFromLatestAssistant() {
        let t3Submitted = """
        <t3_code_instructions>
        ## T3 Code interaction mode: Default
        Use `preview_*` when asked.
        </t3_code_instructions>

        <pull_request_linking>
        PR <full URL>, head <SHA>, checks and reviews <state>
        </pull_request_linking>

        请你帮我检查一下最近的改动
        """
        // Gemini renders Markdown and strips angle-bracket placeholders in the user bubble.
        let t3Rendered = """
        <t3_code_instructions>
        T3 Code interaction mode: Default
        Use preview_* when asked.
        </t3_code_instructions>

        <pull_request_linking>
        PR , head , checks and reviews
        </pull_request_linking>

        请你帮我检查一下最近的改动
        """
        // When a long follow-up prompt pushes the previous Copy response row out of the
        // virtualized tail, latestAssistant must return empty instead of emitting the prompt.
        let envelopeOnly = MessageExtractor.latestAssistant([
            (y: 420, part: ExtractedTurn(
                thoughtText: "",
                answerText: t3Rendered,
                hasCopyResponse: false,
                hasStopButton: false
            )),
        ], promptEnvelope: T3CodeClientAdapter().isPromptEnvelope)
        XCTAssertEqual(envelopeOnly.answerText, "")
        XCTAssertEqual(envelopeOnly.thoughtText, "")
        XCTAssertTrue(MessageExtractor.matchesSubmittedPrompt(t3Rendered, prompt: t3Submitted))

        // Plain user prompts without T3 wrappers are filtered via ignoredPrompts.
        let plainPrompt = "## 请检查\n- `AcpServer.swift` 的改动"
        let plainRendered = "请检查\n• AcpServer.swift 的改动"
        let plainFiltered = MessageExtractor.latestAssistant([
            (y: 500, part: ExtractedTurn(
                thoughtText: "",
                answerText: plainRendered,
                hasCopyResponse: false,
                hasStopButton: false
            )),
        ], ignoredPrompts: [plainPrompt])
        XCTAssertEqual(plainFiltered.answerText, "")

        // An identical assistant reply WITH Copy response is never filtered out.
        let pongReply = MessageExtractor.latestAssistant([
            (y: 100, part: ExtractedTurn(
                thoughtText: "",
                answerText: "pong",
                hasCopyResponse: false,
                hasStopButton: false
            )),
            (y: 220, part: ExtractedTurn(
                thoughtText: "",
                answerText: "pong",
                hasCopyResponse: true,
                hasStopButton: false
            )),
        ], ignoredPrompts: ["pong"])
        XCTAssertEqual(pongReply.answerText, "pong")
        XCTAssertTrue(pongReply.hasCopyResponse)

        // An active thinking assistant row below a prior Copy response row is preferred,
        // while the user prompt row between them is ignored.
        let activeThinking = MessageExtractor.latestAssistant([
            (y: 100, part: ExtractedTurn(
                thoughtText: "old thought",
                answerText: "Turn 1 reply",
                hasCopyResponse: true,
                hasStopButton: false
            )),
            (y: 250, part: ExtractedTurn(
                thoughtText: "",
                answerText: plainRendered,
                hasCopyResponse: false,
                hasStopButton: false
            )),
            (y: 400, part: ExtractedTurn(
                thoughtText: "Inspecting AcpServer.swift",
                answerText: "",
                hasCopyResponse: false,
                hasStopButton: false
            )),
        ], ignoredPrompts: [plainPrompt])
        XCTAssertEqual(activeThinking.thoughtText, "Inspecting AcpServer.swift")
        XCTAssertEqual(activeThinking.answerText, "")

        // Auxiliary copy buttons (Copy / Copy table / 复制) must not set hasCopyResponse
        // or leak into thoughtText; only Copy response / 复制回复 / non-auxiliary copy-button do.
        let tableCopyOnly = MessageExtractor.extract(MessageNode(role: "AXGroup", children: [
            MessageNode(role: "AXStaticText", value: "Some user text"),
            MessageNode(role: "AXButton", identifier: "copy-button", description: "Copy table"),
            MessageNode(role: "AXButton", identifier: "code-widget-copy-button", description: "Copy"),
            MessageNode(role: "AXButton", description: "复制"),
        ]), stopVisible: false)
        XCTAssertFalse(tableCopyOnly.hasCopyResponse)
        XCTAssertEqual(tableCopyOnly.thoughtText, "")

        let chineseCopyResponse = MessageExtractor.extract(MessageNode(role: "AXGroup", children: [
            MessageNode(role: "AXStaticText", value: "助手回复"),
            MessageNode(role: "AXButton", description: "复制回复"),
        ]), stopVisible: false)
        XCTAssertTrue(chineseCopyResponse.hasCopyResponse)
        XCTAssertEqual(chineseCopyResponse.answerText, "助手回复")
    }
}
