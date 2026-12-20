import Foundation

final class MarkdownParagraphNormalizerTests {
    func runAll() throws {
        testFourParagraphChineseProse()
        testMixedProseHeadingsTableAndList()
        testPipeLessGFMTable()
        testFencedCodeBlocks()
        testDisplayMathBlock()
        testBlockquotes()
        testLists()
        testThematicBreaksAfterProse()
        testExistingBlankLinesAndIdempotency()
        testCRLFAndTrailingNewline()
        testIndentedFenceInsideTopLevelFence()
        testIndentedCodeBlockContiguous()
        testTableFollowedByQuoteListAndProse()
        testHTMLAndBracketMathBlocks()
        testHardLineBreaks()
        testIndentedFenceInListExact()
    }

    func testFourParagraphChineseProse() {
        // Gemini field-3 markdown uses a single `\n` between prose paragraphs.
        let gemini = [
            "第一段说明当前任务的背景，并给出**关键结论**。",
            "第二段补充约束条件，避免把软换行粘成一段。",
            "第三段继续展开实现细节，保持段落边界清晰。",
            "第四段收束全文，确认尾部换行仍被保留。",
        ].joined(separator: "\n") + "\n"
        let normalized = MarkdownParagraphNormalizer.normalize(gemini)
        XCTAssertEqual(
            normalized,
            [
                "第一段说明当前任务的背景，并给出**关键结论**。",
                "第二段补充约束条件，避免把软换行粘成一段。",
                "第三段继续展开实现细节，保持段落边界清晰。",
                "第四段收束全文，确认尾部换行仍被保留。",
            ].joined(separator: "\n\n") + "\n"
        )
        XCTAssertEqual(normalized.components(separatedBy: "\n\n").count, 4)
        XCTAssertTrue(normalized.hasSuffix("\n"))
        XCTAssertFalse(normalized.hasSuffix("\n\n"))
        XCTAssertEqual(MarkdownParagraphNormalizer.normalize(normalized), normalized)
    }

    func testMixedProseHeadingsTableAndList() {
        let raw = [
            "下面汇总本轮结果。",
            "### 评分表",
            "| 模型 | 分数 |",
            "| --- | --- |",
            "| Gemini | 95 |",
            "### 后续步骤",
            "* 先核对表格",
            "* 再给出结论",
            "以上内容已经写完。",
        ].joined(separator: "\n") + "\n"
        let expected = [
            "下面汇总本轮结果。",
            "",
            "### 评分表",
            "",
            "| 模型 | 分数 |",
            "| --- | --- |",
            "| Gemini | 95 |",
            "",
            "### 后续步骤",
            "",
            "* 先核对表格",
            "* 再给出结论",
            "",
            "以上内容已经写完。",
            "",
        ].joined(separator: "\n")
        let normalized = MarkdownParagraphNormalizer.normalize(raw)
        XCTAssertEqual(normalized, expected)
        XCTAssertEqual(MarkdownParagraphNormalizer.normalize(normalized), normalized)
    }

    func testPipeLessGFMTable() {
        let raw = "Name | Value\n--- | ---\nA | B\n"
        let normalized = MarkdownParagraphNormalizer.normalize(raw)
        XCTAssertEqual(normalized, raw)
        XCTAssertEqual(MarkdownParagraphNormalizer.normalize(normalized), normalized)

        let withProse = "Intro line.\nName | Value\n--- | ---\nA | B\nClosing line.\n"
        let expected = "Intro line.\n\nName | Value\n--- | ---\nA | B\n\nClosing line.\n"
        XCTAssertEqual(MarkdownParagraphNormalizer.normalize(withProse), expected)
        XCTAssertEqual(
            MarkdownParagraphNormalizer.normalize(expected),
            expected
        )
    }

    func testFencedCodeBlocks() {
        let backtick = [
            "See the snippet:",
            "```swift",
            "let value = 1",
            "",
            "print(value)",
            "```",
            "Done.",
        ].joined(separator: "\n") + "\n"
        let backtickExpected = [
            "See the snippet:",
            "",
            "```swift",
            "let value = 1",
            "",
            "print(value)",
            "```",
            "",
            "Done.",
            "",
        ].joined(separator: "\n")
        XCTAssertEqual(MarkdownParagraphNormalizer.normalize(backtick), backtickExpected)

        let tilde = "~~~\nline a\n\nline b\n~~~\n"
        XCTAssertEqual(MarkdownParagraphNormalizer.normalize(tilde), tilde)

        let longer = [
            "````",
            "```",
            "inner fence stays verbatim",
            "```",
            "````",
        ].joined(separator: "\n") + "\n"
        XCTAssertEqual(MarkdownParagraphNormalizer.normalize(longer), longer)

        let indented = [
            "- item with fence",
            "    ```",
            "    code line",
            "",
            "    still code",
            "    ```",
            "after list",
        ].joined(separator: "\n") + "\n"
        let indentedExpected = [
            "- item with fence",
            "    ```",
            "    code line",
            "",
            "    still code",
            "    ```",
            "",
            "after list",
            "",
        ].joined(separator: "\n")
        XCTAssertEqual(MarkdownParagraphNormalizer.normalize(indented), indentedExpected)
        XCTAssertEqual(MarkdownParagraphNormalizer.normalize(indentedExpected), indentedExpected)
        XCTAssertEqual(MarkdownParagraphNormalizer.normalize(backtickExpected), backtickExpected)
        XCTAssertEqual(MarkdownParagraphNormalizer.normalize(tilde), tilde)
        XCTAssertEqual(MarkdownParagraphNormalizer.normalize(longer), longer)
    }

    func testDisplayMathBlock() {
        let raw = "$$\na = 1\nb = 2\n$$\n"
        XCTAssertEqual(MarkdownParagraphNormalizer.normalize(raw), raw)
        let withProse = "Before math.\n$$\na = 1\nb = 2\n$$\nAfter math.\n"
        let expected = "Before math.\n\n$$\na = 1\nb = 2\n$$\n\nAfter math.\n"
        XCTAssertEqual(MarkdownParagraphNormalizer.normalize(withProse), expected)
        XCTAssertEqual(MarkdownParagraphNormalizer.normalize(expected), expected)
        XCTAssertFalse(MarkdownParagraphNormalizer.normalize(raw).contains("a = 1\n\nb = 2"))
    }

    func testBlockquotes() {
        let raw = "> a\n> b\nProse\n"
        let expected = "> a\n> b\n\nProse\n"
        XCTAssertEqual(MarkdownParagraphNormalizer.normalize(raw), expected)
        XCTAssertEqual(MarkdownParagraphNormalizer.normalize(expected), expected)

        let leading = "Intro\n> quoted\n> still quoted\n"
        XCTAssertEqual(
            MarkdownParagraphNormalizer.normalize(leading),
            "Intro\n\n> quoted\n> still quoted\n"
        )
    }

    func testLists() {
        let unordered = "Intro\n- one\n- two\n  continuation\n* three\n+ four\nOutro\n"
        let unorderedExpected = "Intro\n\n- one\n- two\n  continuation\n* three\n+ four\n\nOutro\n"
        XCTAssertEqual(MarkdownParagraphNormalizer.normalize(unordered), unorderedExpected)

        let ordered = "1. first\n2. second\n3) third\n  nested cont\nClosing prose\n"
        let orderedExpected = "1. first\n2. second\n3) third\n  nested cont\n\nClosing prose\n"
        XCTAssertEqual(MarkdownParagraphNormalizer.normalize(ordered), orderedExpected)

        let nested = "- parent\n  - child\n    continuation\nAfter\n"
        let nestedExpected = "- parent\n  - child\n    continuation\n\nAfter\n"
        XCTAssertEqual(MarkdownParagraphNormalizer.normalize(nested), nestedExpected)

        XCTAssertEqual(MarkdownParagraphNormalizer.normalize(unorderedExpected), unorderedExpected)
        XCTAssertEqual(MarkdownParagraphNormalizer.normalize(orderedExpected), orderedExpected)
        XCTAssertEqual(MarkdownParagraphNormalizer.normalize(nestedExpected), nestedExpected)
    }

    func testThematicBreaksAfterProse() {
        for marker in ["---", "***", "___", "- - -"] {
            let raw = "Paragraph before the break.\n\(marker)\nParagraph after the break.\n"
            let expected = "Paragraph before the break.\n\n\(marker)\n\nParagraph after the break.\n"
            let normalized = MarkdownParagraphNormalizer.normalize(raw)
            XCTAssertEqual(normalized, expected, marker)
            XCTAssertFalse(normalized.contains("break.\n\(marker)"), marker)
            XCTAssertEqual(MarkdownParagraphNormalizer.normalize(normalized), normalized)
        }
    }

    func testExistingBlankLinesAndIdempotency() {
        let fixtures = [
            "already\n\nseparated\n",
            "keep\n\n\ntriple\n",
            "第一段\n第二段\n",
            "Name | Value\n--- | ---\nA | B\n",
            "> a\n> b\nProse\n",
            "- one\n- two\nOutro\n",
            "```\ncode\n\nmore\n```\n",
            "$$\na = 1\nb = 2\n$$\n",
            "Hello\n---\nWorld\n",
            "### Title\nBody\n",
        ]
        for fixture in fixtures {
            let once = MarkdownParagraphNormalizer.normalize(fixture)
            let twice = MarkdownParagraphNormalizer.normalize(once)
            XCTAssertEqual(twice, once, fixture)
        }

        let preserved = "alpha\n\nbeta\n"
        XCTAssertEqual(MarkdownParagraphNormalizer.normalize(preserved), preserved)
        let triple = "alpha\n\n\nbeta\n"
        XCTAssertEqual(MarkdownParagraphNormalizer.normalize(triple), triple)
    }

    func testCRLFAndTrailingNewline() {
        let crlf = "one\r\ntwo\r\n"
        let normalized = MarkdownParagraphNormalizer.normalize(crlf)
        XCTAssertEqual(normalized, "one\n\ntwo\n")
        XCTAssertTrue(normalized.hasSuffix("\n"))
        XCTAssertFalse(normalized.hasSuffix("\n\n"))

        XCTAssertEqual(MarkdownParagraphNormalizer.normalize(""), "")
        XCTAssertEqual(MarkdownParagraphNormalizer.normalize("\n"), "\n")
        XCTAssertEqual(MarkdownParagraphNormalizer.normalize("solo"), "solo")
        XCTAssertEqual(MarkdownParagraphNormalizer.normalize("solo\n"), "solo\n")
    }

    func testIndentedFenceInsideTopLevelFence() {
        let raw = [
            "```",
            "outer",
            "    ```",
            "    not a close",
            "```",
        ].joined(separator: "\n") + "\n"
        XCTAssertEqual(MarkdownParagraphNormalizer.normalize(raw), raw)
    }

    func testIndentedCodeBlockContiguous() {
        let raw = [
            "    let a = 1",
            "    let b = 2",
            "After code.",
        ].joined(separator: "\n") + "\n"
        let expected = [
            "    let a = 1",
            "    let b = 2",
            "",
            "After code.",
            "",
        ].joined(separator: "\n")
        XCTAssertEqual(MarkdownParagraphNormalizer.normalize(raw), expected)
    }

    func testTableFollowedByQuoteListAndProse() {
        let raw = [
            "| A | B |",
            "| --- | --- |",
            "| 1 | 2 |",
            "> quote a | b",
            "> quote c",
            "- item with `a | b`",
            "- item 2",
            "Use `a | b` here.",
        ].joined(separator: "\n") + "\n"
        let expected = [
            "| A | B |",
            "| --- | --- |",
            "| 1 | 2 |",
            "",
            "> quote a | b",
            "> quote c",
            "",
            "- item with `a | b`",
            "- item 2",
            "",
            "Use `a | b` here.",
            "",
        ].joined(separator: "\n")
        XCTAssertEqual(MarkdownParagraphNormalizer.normalize(raw), expected)
    }

    func testHTMLAndBracketMathBlocks() {
        let html = [
            "<details>",
            "<summary>Hi</summary>",
            "Body",
            "</details>",
        ].joined(separator: "\n") + "\n"
        XCTAssertEqual(MarkdownParagraphNormalizer.normalize(html), html)

        let math = "\\[\na = 1\nb = 2\n\\]\n"
        XCTAssertEqual(MarkdownParagraphNormalizer.normalize(math), math)
    }

    func testHardLineBreaks() {
        let spaces = "line1  \nline2\n"
        XCTAssertEqual(MarkdownParagraphNormalizer.normalize(spaces), spaces)
        let backslash = "line1\\\nline2\n"
        XCTAssertEqual(MarkdownParagraphNormalizer.normalize(backslash), backslash)
    }

    func testIndentedFenceInListExact() {
        let raw = [
            "- item with fence",
            "    ```",
            "    code line",
            "",
            "    still code",
            "    ```",
            "after list",
        ].joined(separator: "\n") + "\n"
        let expected = [
            "- item with fence",
            "    ```",
            "    code line",
            "",
            "    still code",
            "    ```",
            "",
            "after list",
            "",
        ].joined(separator: "\n")
        XCTAssertEqual(MarkdownParagraphNormalizer.normalize(raw), expected)
    }
}
