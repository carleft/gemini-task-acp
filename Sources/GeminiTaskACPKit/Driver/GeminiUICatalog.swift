import Foundation

/// Approval, waiting, and noise phrases taken from Gemini.app `en.lproj` and
/// `zh_CN.lproj` `App.strings` / `Shared.strings` (there is no `.loctable`).
/// Button matching stays exact so a title like `Allow access to AI?` is not an Allow button.
enum GeminiUICatalog {
    /// Strip Unicode bidi isolate/formatting characters Gemini.app wraps around folder names in AX text.
    static func stripUnicodeBidiFormatting(_ text: String) -> String {
        let filtered = text.unicodeScalars.filter { scalar in
            switch scalar.value {
            case 0x061C, 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069:
                return false
            default:
                return true
            }
        }
        return String(String.UnicodeScalarView(filtered))
    }

    static func parse(_ text: String) -> ApprovalRequest? {
        let trimmed = stripUnicodeBidiFormatting(text).trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        let lines = trimmed.split(whereSeparator: \.isNewline).map {
            String($0).trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
        for line in lines {
            if let command = commandName(line) {
                return request(kind: "execute", title: "要运行 \"\(command)\" 吗？", target: command)
            }
            if let command = firstCapture(line, #"(?i)^run\s+(.+?)\s*[?？]$"#), command.lowercased() != "command" {
                return request(kind: "execute", title: "Run \(command)?", target: command)
            }
            if let command = firstCapture(line, #"^要运行\s*[“「『"]([^”」』"]+)[”」』"]\s*吗"#) {
                return request(kind: "execute", title: "要运行 \"\(command)\" 吗？", target: command)
            }
        }
        if isFolderPrompt(trimmed), let target = folderTarget(trimmed) {
            return folder(trimmed, target: target)
        }
        if let target = firstCapture(trimmed, #"要授予对\s*[“「『"]([^”」』"]+)[”」』"]\s*的访问权限吗"#) {
            return folder(trimmed, target: target)
        }
        if let target = firstCapture(trimmed, #"(?i)^allow gemini to access files in\s+(.+?)\s*[?？]?$"#) {
            return folder(trimmed, target: target)
        }
        if let target = firstCapture(trimmed, #"要允许 Gemini 访问\s*[“「『"]([^”」』"]+)[”」』"]\s*中的文件吗"#) {
            return folder(trimmed, target: target)
        }
        if matches(trimmed, prefixes: [
            "always allow gemini to use network access",
            "允许 gemini 在此对话中访问网络",
        ]) {
            return request(kind: "network", title: lines.first ?? trimmed, target: "network")
        }
        if matches(trimmed, prefixes: [
            "confirm this action", "confirm form submit", "download this file",
            "let gemini use ", "allow gemini to use ", "upload 1 file", "upload # files",
            "确认此操作", "确认提交表单", "要下载此文件吗", "要上传",
        ]) || trimmed.range(of: #"upload\s+\d+\s+files"#, options: [.regularExpression, .caseInsensitive]) != nil {
            let target = lines.dropFirst().first ?? lines.first ?? "browser"
            return request(kind: "browser", title: lines.first ?? trimmed, target: clip(target))
        }
        if matches(trimmed, prefixes: [
            "send message via messages", "要通过“信息”应用发送消息", "要通过「信息」应用发送消息",
            "allow gemini to send this message", "要允许 gemini 使用 apple",
        ]) {
            return request(kind: "message", title: lines.first ?? trimmed, target: "Messages")
        }
        if matches(trimmed, prefixes: [
            "computer control", "电脑控制", "let gemini work with your mac", "让 gemini 与 mac 协作",
            "full disk access required", "需要“完全磁盘访问权限",
        ]) {
            return request(kind: "computer", title: lines.first ?? trimmed, target: "computer")
        }
        if matches(trimmed, prefixes: [
            "let gemini take this action to complete your task",
            "要让 gemini 执行此操作来完成任务",
        ]) {
            return request(kind: "execute", title: lines.first ?? trimmed, target: "action")
        }
        if matches(trimmed, prefixes: ["run command", "运行命令"]) {
            return request(kind: "execute", title: lines.first ?? "Run Command", target: "command")
        }
        return nil
    }

    static func isAllow(id: String, title: String, description: String) -> Bool {
        let id = stripUnicodeBidiFormatting(id)
        let title = stripUnicodeBidiFormatting(title)
        let description = stripUnicodeBidiFormatting(description)
        let folded = id.lowercased()
        let allowIDs = [
            "tab_stop_允许", "tab_stop_allow", "tab_stop_continue", "tab_stop_approve",
            "tab_stop_confirm", "tab_stop_submit", "tab_stop_upload", "tab_stop_download",
        ]
        if allowIDs.contains(folded) { return true }
        let labels = [
            "Allow", "Allow once", "Allow for this chat", "Always allow",
            "Continue", "Approve", "Submit", "Upload", "Download", "Confirm",
            "允许", "允许一次", "在此对话中允许", "始终允许", "继续", "确认", "提交", "上传", "下载",
        ]
        return labels.contains {
            exact(stripButtonShortcut(title), $0) || exact(stripButtonShortcut(description), $0)
        }
    }

    static func isDeny(id: String, title: String, description: String) -> Bool {
        let id = stripUnicodeBidiFormatting(id)
        let title = stripUnicodeBidiFormatting(title)
        let description = stripUnicodeBidiFormatting(description)
        let folded = id.lowercased()
        let denyIDs = [
            "tab_stop_拒绝", "tab_stop_deny", "tab_stop_取消", "tab_stop_cancel",
            "tab_stop_skip", "tab_stop_跳过", "tab_stop_decline", "tab_stop_notnow",
        ]
        if denyIDs.contains(folded) { return true }
        let labels = [
            "Skip", "Cancel", "Deny", "Decline", "Don't allow", "Don’t allow", "Not now",
            "跳过", "取消", "拒绝", "不允许", "以后再说",
        ]
        return labels.contains {
            exact(stripButtonShortcut(title), $0) || exact(stripButtonShortcut(description), $0)
        }
    }

    /// Shared guardrail matching positive/host-level action labels that must never be
    /// clicked when denying or defensively dismissing an unexpected secondary dialog.
    static func isForbiddenHostPositiveButton(title: String, description: String, help: String = "") -> Bool {
        let forbiddenLabels: Set<String> = [
            "connect", "turn on", "manage access", "allow", "continue", "ok", "confirm",
            "enable", "grant", "authorize", "accept", "yes", "open settings", "open system settings",
            "sign in", "install", "learn more",
            "关联", "连接", "开启", "启用", "打开", "授权", "同意", "确定",
            "管理访问权限", "允许", "继续", "确认", "打开设置", "打开系统设置", "登录", "安装", "了解更多", "了解详情",
        ]
        let englishPrefixes = [
            "connect ", "turn on ", "enable ", "open ", "manage ", "authorize ", "grant ",
            "allow ", "install ", "sign in ",
        ]
        let chinesePrefixes = [
            "关联", "连接", "开启", "启用", "打开", "授权", "管理访问权限",
        ]
        for raw in [title, description, help] {
            let cleaned = stripButtonShortcut(raw).lowercased()
            if cleaned.isEmpty { continue }
            if forbiddenLabels.contains(cleaned) { return true }
            if forbiddenLabels.contains(where: { label in
                cleaned.hasPrefix(label + ",") || cleaned.hasPrefix(label + "，")
            }) {
                return true
            }
            if englishPrefixes.contains(where: { cleaned.hasPrefix($0) }) {
                return true
            }
            if chinesePrefixes.contains(where: { cleaned.hasPrefix($0) }) {
                return true
            }
        }
        return false
    }

    /// Priority for locating an explicit Cancel button inside an unexpected secondary dialog.
    /// Does NOT classify permission semantics — strictly for defensive dismissal.
    /// Returns 2 for stable cancel AXIdentifier, 1 for conservative exact Cancel/取消 label, 0 otherwise.
    /// Positional IDs like `action-button-2` are intentionally excluded because they lack cancel semantics in unknown dialogs.
    static func dialogCancelMatchPriority(id: String, title: String, description: String, help: String = "") -> Int {
        if isAllow(id: id, title: title, description: description) {
            return 0
        }
        if isForbiddenHostPositiveButton(title: title, description: description, help: help) {
            return 0
        }
        let cleanTitle = stripButtonShortcut(title).lowercased()
        let cleanDesc = stripButtonShortcut(description).lowercased()
        let foldedID = stripUnicodeBidiFormatting(id).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cancelIDs: Set<String> = ["tab_stop_cancel", "tab_stop_取消"]
        if cancelIDs.contains(foldedID) {
            return 2
        }
        if cleanTitle == "cancel" || cleanTitle == "取消" || cleanDesc == "cancel" || cleanDesc == "取消" {
            return 1
        }
        return 0
    }

    /// Drops trailing keyboard-shortcut hints such as `⌘↵` or `Esc` before allow/deny matching.
    static func stripButtonShortcut(_ raw: String) -> String {
        var text = stripUnicodeBidiFormatting(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        let suffixes = ["⌘↵", "⌘↩", "⌘⏎", "⎋"]
        var changed = true
        while changed {
            changed = false
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.count >= 3, text.suffix(3).lowercased() == "esc" {
                text = String(text.dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines)
                changed = true
                continue
            }
            for suffix in suffixes {
                if text.hasSuffix(suffix) {
                    text = String(text.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    changed = true
                    break
                }
            }
        }
        return text
    }

    /// Exact status labels. A sentence that merely mentions waiting stays content.
    static func isWaiting(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return false }
        let folded = trimmed.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".。…"))
        let latin: Set<String> = [
            "waiting for input", "waiting for your input", "waiting for gemini response",
            "needs input", "needs attention", "needs your help with this step",
        ]
        if latin.contains(folded) { return true }
        if folded.hasPrefix("gemini needs your help") || folded.hasPrefix("waiting for your input") {
            return true
        }
        let chinese: Set<String> = [
            "正在等待输入", "正在等待你输入", "正在等待你输入内容", "需要输入内容", "需要注意", "等待输入",
        ]
        if chinese.contains(trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "。.…"))) { return true }
        return trimmed.hasPrefix("Gemini 需要你协助") || trimmed.hasPrefix("正在等待你输入")
    }

    static func isDisclaimer(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.contains("```") { return false }
        let folded = trimmed.lowercased()
        let needles = [
            "can make mistakes", "isn't human", "isn’t human",
            "可能会出错", "可能会犯错", "未必正确无误", "并非真人", "不是真人",
        ]
        guard needles.contains(where: { folded.contains($0) }) else { return false }
        // A long reply may quote the footer. Only the footer itself is noise.
        if trimmed.count <= 500 { return true }
        let openers = [
            "gemini is ai", "gemini isn't", "gemini isn’t", "gemini can make mistakes",
            "gemini 是一款", "gemini 并非", "gemini 不是",
        ]
        return openers.contains { folded.hasPrefix($0) }
    }

    /// Footer banners, backup notices, and toolbar chrome that must not become the answer.
    static func isNoise(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return false }
        if isDisclaimer(trimmed) { return true }
        if isWaiting(trimmed) { return false }
        let folded = trimmed.lowercased()
        let prefixes = [
            "files in your connected folders are backed up",
            "files in connected folders and apps are backed up",
            "files in connected folders are backed up",
            "let gemini save a backup before changing files",
            "已为本次任务备份",
            "关联文件夹中的文件已备份",
        ]
        if prefixes.contains(where: { folded.hasPrefix($0) || trimmed.hasPrefix($0) }) { return true }
        let exact = [
            "view backups", "查看备份", "learn more", "了解更多", "了解详情",
            "good response", "bad response", "copy response", "regenerate", "more actions",
            "collapse", "expand", "collapsed", "expanded", "已收起", "已展开", "已折叠",
            "copy", "复制", "复制回复", "重新生成", "更多",
            "info", "info_outline",
        ]
        return exact.contains(folded) || exact.contains(trimmed)
    }

    /// Gemini.app's signed-out window (`LOGIN_WINDOW_TITLE`, `LOGIN_WELCOME_MESSAGE`,
    /// `LOGIN_BUTTON_TITLE`, `CREATE_ACCOUNT_LINK_TITLE`). A real chat always has a composer.
    static func isSignInScreen(
        windowTitle: String,
        texts: [String],
        buttons: [String],
        hasComposer: Bool
    ) -> Bool {
        if hasComposer { return false }
        let title = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if title == "gemini sign in" || title == "登录 gemini" { return true }
        let textSet = Set(texts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        let buttonSet = Set(buttons.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        let hasWelcome = textSet.contains("welcome to gemini") || textSet.contains("欢迎使用 gemini")
        let hasSignIn = buttonSet.contains("sign in") || buttonSet.contains("登录")
        let hasCreate = buttonSet.contains("create account") || buttonSet.contains("创建账号")
        return (hasWelcome && hasSignIn) || (hasSignIn && hasCreate)
    }

    static func commandName(_ text: String) -> String? {
        let patterns = [
            #"^要运行\s*[“「『"]([^”」』"\r\n]+)[”」』"]\s*吗\s*[?？]$"#,
            #"^(?:Do you want to run|Run)\s+[“"]([^”"\r\n]+)[”"]\s*[?？]$"#,
        ]
        let title = stripUnicodeBidiFormatting(text).trimmingCharacters(in: .whitespacesAndNewlines)
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let match = regex.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)),
                  let range = Range(match.range(at: 1), in: title) else { continue }
            return String(title[range])
        }
        return nil
    }

    static func isFolderPrompt(_ text: String) -> Bool {
        let normalized = stripUnicodeBidiFormatting(text)
        let folded = normalized.lowercased()
        if folded.contains("connect folders") || normalized.contains("连接文件夹") { return true }
        if folded.contains("allow access to") || normalized.contains("允许访问") { return true }
        if folded.contains("following folder") || normalized.contains("以下文件夹") { return true }
        if folded.contains("see and control") && (folded.contains("complete your task") || folded.contains("folder")) {
            return true
        }
        return false
    }

    static func folderTarget(_ text: String) -> String? {
        let normalized = stripUnicodeBidiFormatting(text)
        let paths = absolutePaths(normalized)
        if !paths.isEmpty { return paths.joined(separator: ", ") }
        if let name = firstCapture(normalized, #"(?i)allow access to\s+([^?\n]+?)\s*[?？]"#), !isGenericFolderName(name) {
            return stripUnicodeBidiFormatting(name).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let name = firstCapture(normalized, #"(?i)see and control\s+(.+?)\s+to complete"#), !isGenericFolderName(name) {
            return stripUnicodeBidiFormatting(name).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let name = firstCapture(normalized, #"允许访问\s*([^：:\n?？]+)"#), !isGenericFolderName(name) {
            return stripUnicodeBidiFormatting(name).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if isFolderPrompt(normalized) { return "folders" }
        return nil
    }

    static func absolutePaths(_ text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"(?<![\w/])(/(?!/)[^\s\n，,;；•]+)"#) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        var paths: [String] = []
        for match in regex.matches(in: text, range: range) {
            guard let found = Range(match.range(at: 1), in: text) else { continue }
            var path = String(text[found])
            while let last = path.last, ".,;；。".contains(last) { path.removeLast() }
            if path.count > 1 && !paths.contains(path) { paths.append(path) }
        }
        return paths
    }

    static func isNewChatLabel(_ text: String) -> Bool {
        let exact: Set<String> = ["发起新对话", "New Chat", "New chat"]
        return exact.contains(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func isNextModelTitle(_ text: String) -> Bool {
        let exact: Set<String> = ["下一个模型", "Next Model"]
        return exact.contains(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func isModelSelector(description: String, help: String) -> Bool {
        let foldedDescription = description.lowercased()
        let foldedHelp = help.lowercased()
        return foldedDescription.contains("选择模型") || foldedDescription.contains("select model")
            || foldedHelp.contains("下一个模型") || foldedHelp.contains("next model")
    }

    static func stripModelSuffix(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        let suffixes = [
            "，选择模型", ", 选择模型", "，Select model", ", Select model",
            "，Choose model", ", Choose model", "选择模型", "Select model", "Choose model",
        ]
        for suffix in suffixes {
            if let range = trimmed.range(of: suffix, options: [.caseInsensitive]) {
                let head = trimmed[..<range.lowerBound].trimmingCharacters(in: CharacterSet(charactersIn: " ,，\t\n"))
                if !head.isEmpty { return head }
            }
        }
        return trimmed
    }

    static func isTaskModeComposer(_ description: String) -> Bool {
        let folded = description.lowercased()
        return folded.contains("分配任务") || folded.contains("assign") || folded.contains("task")
    }

    static func isComposerField(description: String, help: String) -> Bool {
        let folded = description.lowercased()
        return description.contains("分配任务") || description.contains("接下来做什么") || description.contains("问问")
            || folded.contains("assign") || folded.contains("ask") || folded.contains("what's next")
            || help.contains("Gemini")
    }

    static func isFolderButton(identifier: String, description: String) -> Bool {
        if identifier == "ConnectedFolderNSMenu" || identifier.contains("ConnectedFolder") { return true }
        return description == "文件夹" || description == "Folders" || description == "Folder"
    }

    static func isRemoveFolder(help: String, description: String) -> Bool {
        help == "移除此选择" || help == "Remove this selection" || (description == "移除" && help.contains("选择"))
    }

    static func isPasteMenuItem(identifier: String, title: String, description: String) -> Bool {
        if identifier.trimmingCharacters(in: .whitespacesAndNewlines) == "_NS:29" {
            return true
        }
        let labels = ["paste", "粘贴"]
        let foldedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let foldedDescription = description.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return labels.contains(foldedTitle) || labels.contains(foldedDescription)
    }

    static func isDeleteMenuItem(identifier: String = "", title: String, description: String = "") -> Bool {
        _ = identifier
        let cleanTitle = stripUnicodeBidiFormatting(title).trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanDesc = stripUnicodeBidiFormatting(description).trimmingCharacters(in: .whitespacesAndNewlines)
        let foldedTitle = cleanTitle.lowercased()
        let foldedDesc = cleanDesc.lowercased()
        return foldedTitle == "delete" || cleanTitle == "删除"
            || foldedDesc == "delete" || cleanDesc == "删除"
    }

    static func isDeleteConfirmSheetTitle(_ text: String) -> Bool {
        let cleaned = stripUnicodeBidiFormatting(text).trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty { return false }
        let folded = cleaned.lowercased()
        let english: Set<String> = [
            "delete this chat?",
            "delete this task?",
            "delete chat?",
            "delete task?",
        ]
        if english.contains(folded) { return true }
        let normalizedZh = cleaned.replacingOccurrences(of: "?", with: "？")
        let chinese: Set<String> = [
            "要删除此对话吗？",
            "要删除此任务吗？",
            "删除此对话？",
            "删除此任务？",
        ]
        return chinese.contains(normalizedZh)
    }

    static func isDeleteCancelButton(identifier: String, title: String, description: String) -> Bool {
        let id = stripUnicodeBidiFormatting(identifier).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if id == "action-button-2" || id == "tab_stop_cancel" || id == "tab_stop_取消" {
            return true
        }
        let cleanTitle = stripButtonShortcut(title).lowercased()
        let cleanDesc = stripButtonShortcut(description).lowercased()
        return cleanTitle == "cancel" || cleanTitle == "取消"
            || cleanDesc == "cancel" || cleanDesc == "取消"
    }

    static func isDeleteConfirmButton(identifier: String, title: String, description: String) -> Bool {
        if isDeleteCancelButton(identifier: identifier, title: title, description: description) {
            return false
        }
        let id = stripUnicodeBidiFormatting(identifier).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if id == "action-button-1" {
            return true
        }
        let cleanTitle = stripButtonShortcut(title).lowercased()
        let cleanDesc = stripButtonShortcut(description).lowercased()
        return cleanTitle == "delete" || cleanTitle == "删除"
            || cleanDesc == "delete" || cleanDesc == "删除"
    }

    static func isAttachmentPreviewLabel(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let folded = trimmed.lowercased()
        return folded == "preview attachment"
            || folded.hasPrefix("preview attachment")
            || trimmed == "预览附件"
            || trimmed.hasPrefix("预览附件")
    }

    static func isRemoveAttachmentLabel(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let folded = trimmed.lowercased()
        return folded == "remove attachment" || trimmed == "移除附件"
    }

    static func rawActionHasRemoveAttachmentName(_ rawAction: String) -> Bool {
        for line in rawAction.split(whereSeparator: \.isNewline) {
            let lowered = String(line).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lowered == "name:remove attachment" || lowered == "name:移除附件" {
                return true
            }
        }
        return false
    }

    static func findRemoveAttachmentAction(actionNames: [String], descriptions: [String] = []) -> String? {
        for (index, raw) in actionNames.enumerated() {
            if index < descriptions.count, isRemoveAttachmentLabel(descriptions[index]) {
                return raw
            }
            if rawActionHasRemoveAttachmentName(raw) {
                return raw
            }
        }
        return nil
    }

    static func isAttachmentChip(
        description: String,
        actionNames: [String],
        actionDescriptions: [String] = []
    ) -> Bool {
        isAttachmentPreviewLabel(description)
            || findRemoveAttachmentAction(actionNames: actionNames, descriptions: actionDescriptions) != nil
    }

    static func isBusyIndicatorRole(_ role: String) -> Bool {
        role == "AXBusyIndicator"
    }

    static func isCopyResponseLabel(_ text: String) -> Bool {
        let folded = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return folded == "copy response"
            || folded == "copy button"
            || folded == "复制回复"
            || folded == "复制回答"
    }

    static func isAuxiliaryCopyLabel(_ text: String) -> Bool {
        let folded = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return folded == "copy" || folded == "复制" || folded == "copy table" || folded == "复制表格"
            || folded == "copy code" || folded == "复制代码"
    }

    static func isToolbarChrome(_ text: String) -> Bool {
        let folded = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let labels = [
            "good response", "bad response", "regenerate", "more actions", "copy response",
            "thumb-up-unselected", "thumb-down-unselected", "重新生成", "更多",
        ]
        return labels.contains(folded)
    }

    static func isThoughtFold(_ value: String, expandedOnly: Bool = false) -> Bool {
        let folded = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if expandedOnly { return folded == "expanded" || value == "已展开" }
        return folded == "collapsed" || folded == "expanded" || value == "已折叠" || value == "已展开"
    }

    /// A short single token such as `swift` or `python` painted above a code block.
    static func isLanguageBadge(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.count <= 24 && !trimmed.contains("\n") && !trimmed.contains(" ")
    }

    static func isThinkingPlaceholder(_ text: String) -> Bool {
        ThinkingPlaceholder.isThinkingPlaceholder(text)
    }

    private static func isGenericFolderName(_ name: String) -> Bool {
        let folded = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return folded.isEmpty || folded.contains("folder") || folded.contains("文件夹")
    }

    private static func folder(_ text: String, target: String) -> ApprovalRequest {
        let chinese = text.contains("连接文件夹") || text.contains("允许访问") || text.contains("授予") || text.contains("跳过")
        let title = chinese && !text.lowercased().contains("allow access")
            ? "允许访问 \(target)"
            : "Allow access to \(target)"
        return request(kind: "folder", title: title, target: target)
    }

    private static func request(kind: String, title: String, target: String) -> ApprovalRequest {
        ApprovalRequest(kind: kind, title: title, target: target, identity: "\(kind):\(target)")
    }

    private static func matches(_ text: String, prefixes: [String]) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count > 420 { return false }
        let folded = trimmed.lowercased()
        let head = folded.split(whereSeparator: \.isNewline).first.map(String.init) ?? folded
        return prefixes.contains { prefix in
            if prefix.hasSuffix(" ") { return head.hasPrefix(prefix) }
            guard head.hasPrefix(prefix) else { return false }
            let rest = head.dropFirst(prefix.count)
            return rest.allSatisfy { " ?？吗。.!！".contains($0) }
        }
    }

    private static func exact(_ text: String, _ label: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == label { return true }
        if trimmed.hasPrefix(label) {
            let rest = trimmed.dropFirst(label.count)
            if rest.hasPrefix("，") || rest.hasPrefix(",") { return true }
        }
        return false
    }

    private static func clip(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        if flat.count <= 120 { return flat }
        return String(flat.prefix(120))
    }

    private static func firstCapture(_ text: String, _ pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        let value = String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}
