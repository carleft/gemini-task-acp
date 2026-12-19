import Foundation

final class LightweightAXControlTests {
    func runAll() throws {
        testWaitingTextEnglishAndChinese()
        testNormalReplyTextIsNotWaiting()
        testWaitingInsideSkippedRolesIsIgnored()
        testWaitingDepthLimit()
        testWaitingTextAreaRole()
    }

    private func nested(_ leaf: MessageNode, levels: Int) -> MessageNode {
        var node = leaf
        for _ in 0..<levels {
            node = MessageNode(role: "AXGroup", children: [node])
        }
        return node
    }

    func testWaitingTextEnglishAndChinese() {
        let english = [
            "Waiting for input",
            "waiting for your input...",
            "Waiting for your input",
            "Gemini needs your help with this step",
            "Needs input",
        ]
        for text in english {
            XCTAssertTrue(
                LiveGeminiAXDriver.detectWaitingInNode(MessageNode(role: "AXStaticText", value: text)),
                "static text: \(text)"
            )
        }
        let chinese = [
            "等待输入",
            "正在等待输入",
            "正在等待你输入内容",
            "Gemini 需要你协助完成这一步",
        ]
        for text in chinese {
            XCTAssertTrue(
                LiveGeminiAXDriver.detectWaitingInNode(MessageNode(role: "AXHeading", description: text)),
                "heading: \(text)"
            )
        }
        XCTAssertTrue(LiveGeminiAXDriver.detectWaitingInNode(MessageNode(role: "AXGroup", description: "Waiting for input")))
        XCTAssertTrue(LiveGeminiAXDriver.detectWaitingInNode(MessageNode(role: "AXGroup", title: "等待输入")))
        XCTAssertTrue(LiveGeminiAXDriver.detectWaitingInNode(MessageNode(role: "AXStaticText", title: "等待输入")))
        let mixed = MessageNode(role: "AXGroup", children: [
            MessageNode(role: "AXStaticText", value: "Still working"),
            MessageNode(role: "AXStaticText", value: "等待输入"),
        ])
        XCTAssertTrue(LiveGeminiAXDriver.detectWaitingInNode(mixed))
    }

    func testNormalReplyTextIsNotWaiting() {
        let replies = [
            "The build succeeded and all tests passed.",
            "Waiting for input is only a status label in this UI.",
            "I am still waiting for your answer before I continue.",
            "这是助手的正常回复，说明构建已经完成。",
            "",
        ]
        for text in replies {
            XCTAssertFalse(
                LiveGeminiAXDriver.detectWaitingInNode(MessageNode(role: "AXStaticText", value: text)),
                "reply: \(text)"
            )
        }
        XCTAssertFalse(LiveGeminiAXDriver.detectWaitingInNode(MessageNode(role: "AXGroup", description: "Here is the result.")))
        XCTAssertFalse(LiveGeminiAXDriver.detectWaitingInNode(MessageNode(role: "AXHeading", value: "Summary")))
    }

    func testWaitingInsideSkippedRolesIsIgnored() {
        let waiting = MessageNode(role: "AXStaticText", value: "Waiting for input")
        XCTAssertFalse(LiveGeminiAXDriver.detectWaitingInNode(MessageNode(role: "AXButton", description: "Waiting for input")))
        XCTAssertFalse(LiveGeminiAXDriver.detectWaitingInNode(MessageNode(role: "AXButton", children: [waiting])))
        XCTAssertFalse(LiveGeminiAXDriver.detectWaitingInNode(MessageNode(role: "AXOutline", children: [waiting])))
        XCTAssertFalse(LiveGeminiAXDriver.detectWaitingInNode(MessageNode(role: "AXMenu", description: "等待输入")))
        XCTAssertFalse(LiveGeminiAXDriver.detectWaitingInNode(MessageNode(role: "AXMenu", children: [waiting])))
        XCTAssertFalse(LiveGeminiAXDriver.detectWaitingInNode(MessageNode(role: "AXMenuBar", children: [waiting])))
        let mixed = MessageNode(role: "AXGroup", children: [
            MessageNode(role: "AXButton", children: [waiting]),
            MessageNode(role: "AXStaticText", value: "等待输入"),
        ])
        XCTAssertTrue(LiveGeminiAXDriver.detectWaitingInNode(mixed))
    }

    func testWaitingDepthLimit() {
        let waiting = MessageNode(role: "AXStaticText", value: "Waiting for input")
        let limit = LiveGeminiAXDriver.waitingControlMaxDepth
        XCTAssertEqual(limit, 14)
        XCTAssertTrue(LiveGeminiAXDriver.detectWaitingInNode(nested(waiting, levels: limit - 1)))
        XCTAssertTrue(LiveGeminiAXDriver.detectWaitingInNode(nested(waiting, levels: limit)))
        XCTAssertFalse(LiveGeminiAXDriver.detectWaitingInNode(nested(waiting, levels: limit + 1)))
        let deepButton = nested(MessageNode(role: "AXButton", children: [waiting]), levels: 2)
        XCTAssertFalse(LiveGeminiAXDriver.detectWaitingInNode(deepButton))
        let normal = nested(MessageNode(role: "AXStaticText", value: "Done."), levels: limit)
        XCTAssertFalse(LiveGeminiAXDriver.detectWaitingInNode(normal))
    }

    func testWaitingTextAreaRole() {
        XCTAssertTrue(
            LiveGeminiAXDriver.detectWaitingInNode(
                MessageNode(role: "AXTextArea", value: "Waiting for your input")
            )
        )
        let deep = nested(MessageNode(role: "AXTextArea", value: "等待输入"), levels: 14)
        XCTAssertTrue(LiveGeminiAXDriver.detectWaitingInNode(deep))
        let tooDeep = nested(MessageNode(role: "AXTextArea", value: "等待输入"), levels: 15)
        XCTAssertFalse(LiveGeminiAXDriver.detectWaitingInNode(tooDeep))
    }
}
