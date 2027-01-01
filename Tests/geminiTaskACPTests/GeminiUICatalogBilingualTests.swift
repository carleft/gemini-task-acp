import Foundation

final class GeminiUICatalogBilingualTests {
    func runAll() throws {
        testAllBilingualTermsIntegrity()
        testTaskModeComposer()
        testModelSelector()
        testRemoveFolder()
        testSendAndStopButtons()
        testSidebarToggleTitles()
        testLanguageIndependentMenuShortcutsAndThumbButtons()
        testDeleteMenuItem()
        testCommandApprovalPromptPreservesLanguage()
        testFailedTurnErrorButtons()
        testP04SingleScopeAllowAndCommandParsing()
    }

    private func testP04SingleScopeAllowAndCommandParsing() {
        for label in ["Always allow", "Allow for this chat", "始终允许", "在此对话中允许", "Always allow ⌘↵"] {
            XCTAssertFalse(GeminiUICatalog.isAllow(id: "", title: label, description: ""))
            XCTAssertTrue(GeminiUICatalog.isExpandedScopeAllow(id: "", title: label, description: ""))
            XCTAssertEqual(GeminiUICatalog.dialogCancelMatchPriority(id: "", title: label, description: "", help: ""), 0)
            XCTAssertTrue(GeminiUICatalog.isForbiddenHostPositiveButton(title: label, description: ""))
        }
        for label in ["Allow", "Allow once", "允许", "允许一次"] {
            XCTAssertTrue(GeminiUICatalog.isAllow(id: "", title: label, description: ""))
        }
        let hostile = GeminiUICatalog.parse("Run Command\nrm -rf /tmp/x\ncommand\necho alpha")
        XCTAssertEqual(hostile?.target, "rm -rf /tmp/x\ncommand\necho alpha")
        let hostile2 = GeminiUICatalog.parse("Run Command\nrm -rf /tmp/x\nCommand\necho alpha")
        XCTAssertEqual(hostile2?.target, "rm -rf /tmp/x\nCommand\necho alpha")
        let benign = GeminiUICatalog.parse("Run Command\nAllow the following command\nCommand\necho alpha")
        XCTAssertEqual(benign?.target, "echo alpha")
        let dbBacked = GeminiUICatalog.parse(
            "Run Command\nwarn line\nCommand\necho alpha",
            allowedPreLabelLines: ["warn line"]
        )
        XCTAssertEqual(dbBacked?.target, "echo alpha")
    }

    private func containsHan(_ text: String) -> Bool {
        text.range(of: #"\p{Han}"#, options: .regularExpression) != nil
    }

    private func testAllBilingualTermsIntegrity() {
        XCTAssertTrue(!GeminiUICatalog.allBilingualTerms.isEmpty, "allBilingualTerms must not be empty")
        var seenNames: Set<String> = []
        for table in GeminiUICatalog.allBilingualTerms {
            XCTAssertTrue(seenNames.insert(table.name).inserted, "duplicate table name: \(table.name)")
            XCTAssertTrue(!table.en.isEmpty, "\(table.name).en must not be empty")
            XCTAssertTrue(!table.zhHans.isEmpty, "\(table.name).zhHans must not be empty")
            XCTAssertEqual(table.all, table.en + table.zhHans, "\(table.name).all must equal en + zhHans")
            for term in table.en {
                XCTAssertTrue(!term.isEmpty, "\(table.name).en contains empty string")
                XCTAssertFalse(containsHan(term), "\(table.name).en leaked Han characters: \(term)")
            }
            for term in table.zhHans {
                XCTAssertTrue(!term.isEmpty, "\(table.name).zhHans contains empty string")
                XCTAssertTrue(containsHan(term), "\(table.name).zhHans missing Han characters: \(term)")
            }
        }
    }

    private func testTaskModeComposer() {
        XCTAssertTrue(GeminiUICatalog.isTaskModeComposer("What’s next?"))
        XCTAssertTrue(GeminiUICatalog.isTaskModeComposer("What's next?"))
        XCTAssertTrue(GeminiUICatalog.isTaskModeComposer("接下来做什么？"))
        XCTAssertTrue(GeminiUICatalog.isTaskModeComposer("接下来做什么"))
        XCTAssertTrue(GeminiUICatalog.isTaskModeComposer("Assign a task"))
        XCTAssertTrue(GeminiUICatalog.isTaskModeComposer("分配任务"))
        XCTAssertFalse(GeminiUICatalog.isTaskModeComposer("Ask Gemini"))
        XCTAssertFalse(GeminiUICatalog.isTaskModeComposer("问问 Gemini"))
        XCTAssertTrue(GeminiUICatalog.isComposerField(description: "What’s next?", help: ""))
        XCTAssertTrue(GeminiUICatalog.isComposerField(description: "What's next?", help: ""))
        XCTAssertTrue(GeminiUICatalog.isComposerField(description: "接下来做什么？", help: ""))
    }

    private func testModelSelector() {
        XCTAssertTrue(GeminiUICatalog.isModelSelector(description: "Neon, Choose model", help: ""))
        XCTAssertTrue(GeminiUICatalog.isModelSelector(description: "Neon, Select model", help: ""))
        XCTAssertTrue(GeminiUICatalog.isModelSelector(description: "Neon，选择模型", help: ""))
        XCTAssertTrue(GeminiUICatalog.isModelSelector(description: "", help: "Next model (⇧⌘])"))
        XCTAssertTrue(GeminiUICatalog.isModelSelector(description: "", help: "下一个模型 (⇧⌘])"))
        XCTAssertFalse(GeminiUICatalog.isModelSelector(description: "Attach", help: "Add files"))
    }

    private func testRemoveFolder() {
        XCTAssertTrue(GeminiUICatalog.isRemoveFolder(help: "Remove this selection", description: ""))
        XCTAssertTrue(GeminiUICatalog.isRemoveFolder(help: "移除此选择", description: ""))
        XCTAssertTrue(GeminiUICatalog.isRemoveFolder(help: "选择内容", description: "移除"))
        XCTAssertTrue(GeminiUICatalog.isRemoveFolder(help: "Remove folder selection", description: "Remove"))
        XCTAssertTrue(GeminiUICatalog.isRemoveFolder(help: "SELECTION", description: "remove"))
        XCTAssertFalse(GeminiUICatalog.isRemoveFolder(help: "Add folder", description: "Remove"))
        XCTAssertFalse(GeminiUICatalog.isRemoveFolder(help: "Remove this item", description: "Close"))
    }

    private func testSendAndStopButtons() {
        // Identifier takes precedence
        XCTAssertTrue(GeminiUICatalog.isSendButton(identifier: "send_button", title: "", description: ""))
        XCTAssertTrue(GeminiUICatalog.isStopButton(identifier: "stop_button", title: "", description: ""))

        // Opposite identifier must never be overridden by copy
        XCTAssertFalse(GeminiUICatalog.isSendButton(identifier: "stop_button", title: "Send", description: "发送"))
        XCTAssertFalse(GeminiUICatalog.isStopButton(identifier: "send_button", title: "Stop", description: "停止回答"))

        // Exact localized copy fallback
        XCTAssertTrue(GeminiUICatalog.isSendButton(identifier: "", title: "Send"))
        XCTAssertTrue(GeminiUICatalog.isSendButton(identifier: "", description: "发送"))
        XCTAssertTrue(GeminiUICatalog.isSendButton(identifier: "", title: "Send ⌘↵"))
        XCTAssertFalse(GeminiUICatalog.isSendButton(identifier: "", title: "Send feedback"))

        XCTAssertTrue(GeminiUICatalog.isStopButton(identifier: "", title: "Stop"))
        XCTAssertTrue(GeminiUICatalog.isStopButton(identifier: "", description: "停止"))
        XCTAssertTrue(GeminiUICatalog.isStopButton(identifier: "", title: "Stop response"))
        XCTAssertTrue(GeminiUICatalog.isStopButton(identifier: "", description: "停止回答"))
        XCTAssertTrue(GeminiUICatalog.isStopButton(identifier: "", title: "Stop Esc"))
        XCTAssertFalse(GeminiUICatalog.isStopButton(identifier: "", title: "Stop task?"))
    }

    private func testSidebarToggleTitles() {
        for title in ["Toggle Sidebar", "Show Sidebar", "切换边栏", "显示边栏", "打开/关闭边栏", "边栏"] {
            XCTAssertTrue(GeminiUICatalog.isSidebarExpandTitle(title), "expected expand match for \(title)")
            XCTAssertTrue(GeminiUICatalog.isSidebarToggleTitle(title), "expected toggle match for \(title)")
        }
        XCTAssertFalse(GeminiUICatalog.isSidebarExpandTitle("Hide Sidebar"))
        XCTAssertFalse(GeminiUICatalog.isSidebarExpandTitle("隐藏边栏"))

        for title in ["Toggle Sidebar", "Hide Sidebar", "切换边栏", "隐藏边栏", "打开/关闭边栏", "边栏"] {
            XCTAssertTrue(GeminiUICatalog.isSidebarCollapseTitle(title), "expected collapse match for \(title)")
            XCTAssertTrue(GeminiUICatalog.isSidebarToggleTitle(title), "expected toggle match for \(title)")
        }
        XCTAssertFalse(GeminiUICatalog.isSidebarCollapseTitle("Show Sidebar"))
        XCTAssertFalse(GeminiUICatalog.isSidebarCollapseTitle("显示边栏"))

        XCTAssertFalse(GeminiUICatalog.isSidebarToggleTitle("Sidebar"))
        XCTAssertFalse(GeminiUICatalog.isSidebarToggleTitle("Close"))
    }

    private func testLanguageIndependentMenuShortcutsAndThumbButtons() {
        // New Chat: localized title OR ⇧⌘O shortcut (e.g. Japanese / German / Traditional Chinese)
        XCTAssertTrue(GeminiUICatalog.isNewChatMenuItem(title: "New Chat"))
        XCTAssertTrue(GeminiUICatalog.isNewChatMenuItem(title: "发起新对话"))
        XCTAssertTrue(GeminiUICatalog.isNewChatMenuItem(title: "新しいチャット", cmdChar: "O", cmdModifiers: 1))
        XCTAssertTrue(GeminiUICatalog.isNewChatMenuItem(title: "Neuer Chat", cmdChar: "o", cmdModifiers: 1))
        XCTAssertFalse(GeminiUICatalog.isNewChatMenuItem(title: "Open…", cmdChar: "O", cmdModifiers: 0))
        XCTAssertFalse(GeminiUICatalog.isNewChatMenuItem(title: "Other", cmdChar: "N", cmdModifiers: 1))

        // Next Model / Previous Model: localized title OR ⇧⌘] / ⇧⌘[ shortcut
        XCTAssertTrue(GeminiUICatalog.isNextModelMenuItem(title: "Next Model"))
        XCTAssertTrue(GeminiUICatalog.isNextModelMenuItem(title: "下一个模型"))
        XCTAssertTrue(GeminiUICatalog.isNextModelMenuItem(title: "次のモデル", cmdChar: "]", cmdModifiers: 1))
        XCTAssertFalse(GeminiUICatalog.isNextModelMenuItem(title: "前のモデル", cmdChar: "[", cmdModifiers: 1))
        XCTAssertFalse(GeminiUICatalog.isNextModelMenuItem(title: "Other", cmdChar: "]", cmdModifiers: 0))

        XCTAssertTrue(GeminiUICatalog.isPreviousModelMenuItem(title: "Previous Model"))
        XCTAssertTrue(GeminiUICatalog.isPreviousModelMenuItem(title: "上一个模型"))
        XCTAssertTrue(GeminiUICatalog.isPreviousModelMenuItem(title: "前のモデル", cmdChar: "[", cmdModifiers: 1))
        XCTAssertFalse(GeminiUICatalog.isPreviousModelMenuItem(title: "次のモデル", cmdChar: "]", cmdModifiers: 1))
        XCTAssertFalse(GeminiUICatalog.isPreviousModelMenuItem(title: "Other", cmdChar: "[", cmdModifiers: 0))

        // Toggle Sidebar: localized title OR ⌃⌘S shortcut, never matching explicit opposite Hide/Show
        XCTAssertTrue(GeminiUICatalog.isSidebarToggleMenuItem(title: "Toggle Sidebar"))
        XCTAssertTrue(GeminiUICatalog.isSidebarToggleMenuItem(title: "サイドバーを切り替え", cmdChar: "S", cmdModifiers: 4))
        XCTAssertTrue(GeminiUICatalog.isSidebarToggleMenuItem(title: "サイドバーを表示", cmdChar: "S", cmdModifiers: 4, expanding: true))
        XCTAssertFalse(GeminiUICatalog.isSidebarToggleMenuItem(title: "Hide Sidebar", cmdChar: "S", cmdModifiers: 4, expanding: true))
        XCTAssertFalse(GeminiUICatalog.isSidebarToggleMenuItem(title: "隐藏边栏", cmdChar: "S", cmdModifiers: 4, expanding: true))
        XCTAssertFalse(GeminiUICatalog.isSidebarToggleMenuItem(title: "Show Sidebar", cmdChar: "S", cmdModifiers: 4, expanding: false))
        XCTAssertFalse(GeminiUICatalog.isSidebarToggleMenuItem(title: "显示边栏", cmdChar: "S", cmdModifiers: 4, expanding: false))
        XCTAssertFalse(GeminiUICatalog.isSidebarToggleMenuItem(title: "Save", cmdChar: "S", cmdModifiers: 0))

        // Assistant thumb buttons: AXIdentifier takes precedence across all languages
        XCTAssertTrue(GeminiUICatalog.isAssistantThumbButton(identifier: "thumb-up-unselected", title: "良い回答"))
        XCTAssertTrue(GeminiUICatalog.isAssistantThumbButton(identifier: "thumb-down-unselected", title: "悪い回答"))
        XCTAssertTrue(GeminiUICatalog.isAssistantThumbButton(identifier: "your_gemini_reply_reaction_thumbs_up"))
        XCTAssertTrue(GeminiUICatalog.isAssistantThumbButton(identifier: "", description: "Good response"))
        XCTAssertTrue(GeminiUICatalog.isAssistantThumbButton(identifier: "", description: "答得好"))
        XCTAssertFalse(GeminiUICatalog.isAssistantThumbButton(identifier: "more_button", description: "More actions"))
    }

    private func testDeleteMenuItem() {
        XCTAssertTrue(GeminiUICatalog.isDeleteMenuItem(identifier: "performAction", title: "Delete", description: ""))
        XCTAssertTrue(GeminiUICatalog.isDeleteMenuItem(identifier: "performAction", title: "删除", description: ""))
        XCTAssertTrue(GeminiUICatalog.isDeleteMenuItem(identifier: "  performAction  ", title: "Delete", description: ""))
        XCTAssertTrue(GeminiUICatalog.isDeleteMenuItem(identifier: "", title: "", description: "Delete"))
        XCTAssertTrue(GeminiUICatalog.isDeleteMenuItem(identifier: "delete", title: "Delete", description: ""))
        XCTAssertFalse(GeminiUICatalog.isDeleteMenuItem(identifier: "performAction", title: "Rename", description: ""))
        XCTAssertFalse(GeminiUICatalog.isDeleteMenuItem(identifier: "performAction", title: "Pin", description: ""))
        XCTAssertFalse(GeminiUICatalog.isDeleteMenuItem(identifier: "performAction", title: "Delete all", description: ""))
        XCTAssertFalse(GeminiUICatalog.isDeleteMenuItem(identifier: "otherAction", title: "Delete", description: "Delete"))
    }

    private func testCommandApprovalPromptPreservesLanguage() {
        for enPrompt in ["Do you want to run \"echo hi\"?", "Run \"echo hi\"?"] {
            let req = GeminiUICatalog.parse(enPrompt)
            XCTAssertEqual(req?.kind, "execute")
            XCTAssertEqual(req?.target, "echo hi")
            XCTAssertEqual(req?.title, "Run echo hi?")
            XCTAssertEqual(req?.identity, "execute:echo hi")
            XCTAssertEqual(GeminiUICatalog.commandName(enPrompt), "echo hi")
        }

        let zhPrompt = "要运行 \"echo hi\" 吗？"
        let zhReq = GeminiUICatalog.parse(zhPrompt)
        XCTAssertEqual(zhReq?.kind, "execute")
        XCTAssertEqual(zhReq?.target, "echo hi")
        XCTAssertEqual(zhReq?.title, "要运行 \"echo hi\" 吗？")
        XCTAssertEqual(zhReq?.identity, "execute:echo hi")
        XCTAssertEqual(GeminiUICatalog.commandName(zhPrompt), "echo hi")
    }

    private func testFailedTurnErrorButtons() {
        let id = GeminiUICatalog.failedTurnErrorViewID
        XCTAssertTrue(GeminiUICatalog.isFailedTurnTryAgainButton(identifier: id, role: "AXButton", title: "Try again"))
        XCTAssertTrue(GeminiUICatalog.isFailedTurnTryAgainButton(identifier: id, role: "AXButton", title: "Try again ⌘↵"))
        XCTAssertTrue(GeminiUICatalog.isFailedTurnTryAgainButton(identifier: id, role: "AXButton", title: "重试"))
        XCTAssertFalse(GeminiUICatalog.isFailedTurnTryAgainButton(identifier: id, role: "AXButton", title: "Go back"))
        XCTAssertFalse(GeminiUICatalog.isFailedTurnTryAgainButton(identifier: id, role: "AXButton", title: "返回"))
        XCTAssertFalse(GeminiUICatalog.isFailedTurnTryAgainButton(identifier: id, role: "AXStaticText", title: "Try again"))
        XCTAssertFalse(GeminiUICatalog.isFailedTurnTryAgainButton(identifier: "", role: "AXButton", title: "Try again"))
        XCTAssertFalse(GeminiUICatalog.isFailedTurnTryAgainButton(identifier: "send_button", role: "AXButton", title: "Try again"))
    }
}
