import Foundation

/// A bilingual AX matching term table pairing English and Simplified Chinese literals.
/// AX matching is intentionally locale-independent because Gemini.app's own UI language
/// determines what appears in the accessibility tree.
struct BilingualTerms: Equatable {
    let name: String
    let en: [String]
    let zhHans: [String]

    var all: [String] { en + zhHans }
}

/// Approval, status, and UI control matching helpers taken from Gemini.app `en.lproj`
/// and `zh_CN.lproj` `App.strings` / `Shared.strings` (there is no `.loctable`).
/// Button matching stays exact so a title like `Allow access to AI?` is not an Allow button.
enum GeminiUICatalog {
    static let allowLabels = BilingualTerms(
        name: "allowLabels",
        en: [
            "Allow", "Allow once",
            "Continue", "Approve", "Submit", "Upload", "Download", "Confirm",
        ],
        zhHans: [
            "允许", "允许一次", "继续", "确认", "提交", "上传", "下载",
        ]
    )

    static let expandedScopeAllowLabels = BilingualTerms(
        name: "expandedScopeAllowLabels",
        en: ["Allow for this chat", "Always allow"],
        zhHans: ["在此对话中允许", "始终允许"]
    )

    static let commandCardProsePrefixes = BilingualTerms(
        name: "commandCardProsePrefixes",
        en: [
            "allow the following command",
            "allow gemini to run",
            "this command may",
        ],
        zhHans: [
            "允许运行以下命令",
            "此命令可能会",
            "允许 gemini 运行",
        ]
    )

    static let denyLabels = BilingualTerms(
        name: "denyLabels",
        en: ["Skip", "Cancel", "Deny", "Decline", "Don't allow", "Don’t allow", "Not now"],
        zhHans: ["跳过", "取消", "拒绝", "不允许", "以后再说"]
    )

    static let forbiddenHostPositiveLabels = BilingualTerms(
        name: "forbiddenHostPositiveLabels",
        en: [
            "connect", "turn on", "manage access", "allow", "continue", "ok", "confirm",
            "enable", "grant", "authorize", "accept", "yes", "open settings", "open system settings",
            "sign in", "install", "learn more",
        ],
        zhHans: [
            "关联", "连接", "开启", "启用", "打开", "授权", "同意", "确定",
            "管理访问权限", "允许", "继续", "确认", "打开设置", "打开系统设置", "登录", "安装", "了解更多", "了解详情",
        ]
    )

    static let forbiddenHostPositivePrefixes = BilingualTerms(
        name: "forbiddenHostPositivePrefixes",
        en: [
            "connect ", "turn on ", "enable ", "open ", "manage ", "authorize ", "grant ",
            "allow ", "install ", "sign in ",
        ],
        zhHans: [
            "关联", "连接", "开启", "启用", "打开", "授权", "管理访问权限",
        ]
    )

    static let signInWindowTitles = BilingualTerms(
        name: "signInWindowTitles",
        en: ["gemini sign in"],
        zhHans: ["登录 gemini"]
    )

    static let signInWelcomeTexts = BilingualTerms(
        name: "signInWelcomeTexts",
        en: ["welcome to gemini"],
        zhHans: ["欢迎使用 gemini"]
    )

    static let signInButtonLabels = BilingualTerms(
        name: "signInButtonLabels",
        en: ["sign in"],
        zhHans: ["登录"]
    )

    static let createAccountButtonLabels = BilingualTerms(
        name: "createAccountButtonLabels",
        en: ["create account"],
        zhHans: ["创建账号"]
    )

    static let newChatLabels = BilingualTerms(
        name: "newChatLabels",
        en: ["New Chat", "New chat"],
        zhHans: ["发起新对话"]
    )

    static let nextModelTitles = BilingualTerms(
        name: "nextModelTitles",
        en: ["Next Model"],
        zhHans: ["下一个模型"]
    )

    static let previousModelTitles = BilingualTerms(
        name: "previousModelTitles",
        en: ["Previous Model"],
        zhHans: ["上一个模型"]
    )

    static let modelSelectorDescriptions = BilingualTerms(
        name: "modelSelectorDescriptions",
        en: ["select model", "choose model"],
        zhHans: ["选择模型"]
    )

    static let modelSelectorHelps = BilingualTerms(
        name: "modelSelectorHelps",
        en: ["next model"],
        zhHans: ["下一个模型"]
    )

    static let taskModeComposerTerms = BilingualTerms(
        name: "taskModeComposerTerms",
        en: ["assign", "task", "what’s next?", "what's next?"],
        zhHans: ["分配任务", "接下来做什么"]
    )

    static let composerDescriptionTerms = BilingualTerms(
        name: "composerDescriptionTerms",
        en: ["assign", "ask", "what's next", "what’s next"],
        zhHans: ["分配任务", "接下来做什么", "问问"]
    )

    static let folderButtonDescriptions = BilingualTerms(
        name: "folderButtonDescriptions",
        en: ["Folders", "Folder"],
        zhHans: ["文件夹"]
    )

    static let removeFolderHelps = BilingualTerms(
        name: "removeFolderHelps",
        en: ["Remove this selection"],
        zhHans: ["移除此选择"]
    )

    static let pasteMenuLabels = BilingualTerms(
        name: "pasteMenuLabels",
        en: ["paste"],
        zhHans: ["粘贴"]
    )

    static let deleteMenuLabels = BilingualTerms(
        name: "deleteMenuLabels",
        en: ["delete"],
        zhHans: ["删除"]
    )

    static let deleteConfirmSheetTitles = BilingualTerms(
        name: "deleteConfirmSheetTitles",
        en: ["delete this chat?", "delete this task?", "delete chat?", "delete task?"],
        zhHans: ["要删除此对话吗？", "要删除此任务吗？", "删除此对话？", "删除此任务？"]
    )

    static let deleteCancelLabels = BilingualTerms(
        name: "deleteCancelLabels",
        en: ["cancel"],
        zhHans: ["取消"]
    )

    static let deleteConfirmLabels = BilingualTerms(
        name: "deleteConfirmLabels",
        en: ["delete"],
        zhHans: ["删除"]
    )

    static let attachmentPreviewLabels = BilingualTerms(
        name: "attachmentPreviewLabels",
        en: ["preview attachment"],
        zhHans: ["预览附件"]
    )

    static let removeAttachmentLabels = BilingualTerms(
        name: "removeAttachmentLabels",
        en: ["remove attachment"],
        zhHans: ["移除附件"]
    )

    static let copyResponseLabels = BilingualTerms(
        name: "copyResponseLabels",
        en: ["copy response", "copy button"],
        zhHans: ["复制回复", "复制回答"]
    )

    static let auxiliaryCopyLabels = BilingualTerms(
        name: "auxiliaryCopyLabels",
        en: ["copy", "copy table", "copy code"],
        zhHans: ["复制", "复制表格", "复制代码"]
    )

    static let sendButtonLabels = BilingualTerms(
        name: "sendButtonLabels",
        en: ["send"],
        zhHans: ["发送"]
    )

    static let stopButtonLabels = BilingualTerms(
        name: "stopButtonLabels",
        en: ["stop", "stop response"],
        zhHans: ["停止", "停止回答"]
    )

    static let failedTurnErrorViewID = "chat.failedTurnErrorView"

    static let failedTurnTryAgainLabels = BilingualTerms(
        name: "failedTurnTryAgainLabels",
        en: ["try again"],
        zhHans: ["重试"]
    )

    static let failedTurnGoBackLabels = BilingualTerms(
        name: "failedTurnGoBackLabels",
        en: ["go back"],
        zhHans: ["返回"]
    )

    static let sidebarExpandTitles = BilingualTerms(
        name: "sidebarExpandTitles",
        en: ["Toggle Sidebar", "Show Sidebar"],
        zhHans: ["切换边栏", "显示边栏", "打开/关闭边栏", "边栏"]
    )

    static let sidebarCollapseTitles = BilingualTerms(
        name: "sidebarCollapseTitles",
        en: ["Toggle Sidebar", "Hide Sidebar"],
        zhHans: ["切换边栏", "隐藏边栏", "打开/关闭边栏", "边栏"]
    )

    static let sidebarToggleTitles = BilingualTerms(
        name: "sidebarToggleTitles",
        en: ["Toggle Sidebar", "Show Sidebar", "Hide Sidebar"],
        zhHans: ["切换边栏", "显示边栏", "隐藏边栏", "打开/关闭边栏", "边栏"]
    )

    static let backupFailureContinueLabels = BilingualTerms(
        name: "backupFailureContinueLabels",
        en: ["Continue"],
        zhHans: ["继续"]
    )

    static let backupFailureStopLabels = BilingualTerms(
        name: "backupFailureStopLabels",
        en: ["Stop"],
        zhHans: ["停止"]
    )

    static let backupFailureAlertTexts = BilingualTerms(
        name: "backupFailureAlertTexts",
        en: [
            "backup can't be completed",
            "backup can’t be completed",
            "over the 100,000-file backup limit",
            "continue without a backup",
            "manage alerts for failed backups",
            "backup failed for",
        ],
        zhHans: [
            "无法完成备份",
            "备份无法完成",
            "备份失败",
            "超过 100,000 个文件的备份限制",
            "管理备份失败",
        ]
    )

    static let backupFailureExcludedTexts = BilingualTerms(
        name: "backupFailureExcludedTexts",
        en: [
            "full disk access",
            "background item",
            "system settings",
            "on-demand file backups",
            "allow gemini to access files",
            "allow gemini to see and control",
            "run command",
        ],
        zhHans: [
            "完全磁盘访问权限",
            "后台项目",
            "系统设置",
            "按需文件备份",
            "允许 gemini 访问",
            "查看和控制",
            "运行命令",
        ]
    )

    static let allBilingualTerms: [BilingualTerms] = [
        allowLabels,
        expandedScopeAllowLabels,
        commandCardProsePrefixes,
        denyLabels,
        forbiddenHostPositiveLabels,
        forbiddenHostPositivePrefixes,
        signInWindowTitles,
        signInWelcomeTexts,
        signInButtonLabels,
        createAccountButtonLabels,
        newChatLabels,
        nextModelTitles,
        previousModelTitles,
        modelSelectorDescriptions,
        modelSelectorHelps,
        taskModeComposerTerms,
        composerDescriptionTerms,
        folderButtonDescriptions,
        removeFolderHelps,
        pasteMenuLabels,
        deleteMenuLabels,
        deleteConfirmSheetTitles,
        deleteCancelLabels,
        deleteConfirmLabels,
        attachmentPreviewLabels,
        removeAttachmentLabels,
        copyResponseLabels,
        auxiliaryCopyLabels,
        sendButtonLabels,
        stopButtonLabels,
        failedTurnTryAgainLabels,
        failedTurnGoBackLabels,
        sidebarExpandTitles,
        sidebarCollapseTitles,
        sidebarToggleTitles,
        backupFailureContinueLabels,
        backupFailureStopLabels,
        backupFailureAlertTexts,
        backupFailureExcludedTexts,
    ]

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

    static func parse(_ text: String, allowedPreLabelLines: Set<String> = []) -> ApprovalRequest? {
        let trimmed = stripUnicodeBidiFormatting(text).trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        let rawLines = trimmed.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        if let rawHeader = rawLines.first {
            let header = rawHeader.trimmingCharacters(in: .whitespaces)
            let isEnglishRunCommand = matches(header, prefixes: ["run command"])
            let isChineseRunCommand = matches(header, prefixes: ["运行命令"])
            if isEnglishRunCommand || isChineseRunCommand {
                let bodyLines = Array(rawLines.dropFirst())
                let sectionLabel = isEnglishRunCommand ? "Command" : "命令"
                let labelIndex = bodyLines.firstIndex(where: {
                    $0.trimmingCharacters(in: .whitespaces) == sectionLabel
                })
                let commandLines: [String]
                if let labelIndex {
                    let preLabel = bodyLines[..<labelIndex]
                    let mayDropPreLabel = labelIndex == 0
                        || preLabel.allSatisfy { line in
                            let trimmed = line.trimmingCharacters(in: .whitespaces)
                            return trimmed.isEmpty
                                || allowedPreLabelLines.contains(trimmed)
                                || isRecognizedCommandCardProse(trimmed)
                        }
                    if mayDropPreLabel {
                        commandLines = Array(bodyLines[(labelIndex + 1)...])
                    } else {
                        commandLines = bodyLines
                    }
                } else {
                    commandLines = bodyLines
                }
                let extracted = commandLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                return request(kind: "execute", title: header, target: extracted.isEmpty ? "command" : extracted)
            }
        }
        let lines = trimmed.split(whereSeparator: \.isNewline).map {
            String($0).trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
        for line in lines {
            if let prompt = commandPrompt(line) {
                return request(kind: "execute", title: prompt.title, target: prompt.command)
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
        return nil
    }

    static func isExpandedScopeAllow(id: String, title: String, description: String, help: String = "") -> Bool {
        let foldedID = stripUnicodeBidiFormatting(id).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let expandedIDs: Set<String> = [
            "tab_stop_alwaysallow", "tab_stop_always_allow",
            "tab_stop_allowforthischat", "tab_stop_allow_for_this_chat",
            "tab_stop_始终允许", "tab_stop_在此对话中允许",
        ]
        if expandedIDs.contains(foldedID) { return true }
        for raw in [title, description, help] {
            let cleaned = stripButtonShortcut(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            let lower = cleaned.lowercased()
            for label in expandedScopeAllowLabels.all {
                if exact(cleaned, label) { return true }
                if lower.hasPrefix(label.lowercased() + ",") || lower.hasPrefix(label.lowercased() + "，") {
                    return true
                }
                if lower.hasPrefix(label.lowercased() + " ") { return true }
            }
        }
        return false
    }

    private static func isRecognizedCommandCardProse(_ line: String) -> Bool {
        let folded = line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !folded.isEmpty else { return false }
        return commandCardProsePrefixes.all.contains { folded.hasPrefix($0.lowercased()) }
    }

    static func isAllow(id: String, title: String, description: String) -> Bool {
        if isExpandedScopeAllow(id: id, title: title, description: description) { return false }
        let id = stripUnicodeBidiFormatting(id)
        let title = stripUnicodeBidiFormatting(title)
        let description = stripUnicodeBidiFormatting(description)
        let folded = id.lowercased()
        let allowIDs = [
            "tab_stop_允许", "tab_stop_allow", "tab_stop_continue", "tab_stop_approve",
            "tab_stop_confirm", "tab_stop_submit", "tab_stop_upload", "tab_stop_download",
        ]
        if allowIDs.contains(folded) { return true }
        return allowLabels.all.contains {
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
        return denyLabels.all.contains {
            exact(stripButtonShortcut(title), $0) || exact(stripButtonShortcut(description), $0)
        }
    }

    /// Shared guardrail matching positive/host-level action labels that must never be
    /// clicked when denying or defensively dismissing an unexpected secondary dialog.
    static func isForbiddenHostPositiveButton(title: String, description: String, help: String = "") -> Bool {
        if isExpandedScopeAllow(id: "", title: title, description: description, help: help) {
            return true
        }
        let forbiddenLabels = Set(forbiddenHostPositiveLabels.all)
        let englishPrefixes = forbiddenHostPositivePrefixes.en
        let chinesePrefixes = forbiddenHostPositivePrefixes.zhHans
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
        if isExpandedScopeAllow(id: id, title: title, description: description, help: help) {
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
        if deleteCancelLabels.all.contains(cleanTitle) || deleteCancelLabels.all.contains(cleanDesc) {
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
        if signInWindowTitles.all.contains(title) { return true }
        let textSet = Set(texts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        let buttonSet = Set(buttons.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        let hasWelcome = signInWelcomeTexts.all.contains { textSet.contains($0) }
        let hasSignIn = signInButtonLabels.all.contains { buttonSet.contains($0) }
        let hasCreate = createAccountButtonLabels.all.contains { buttonSet.contains($0) }
        return (hasWelcome && hasSignIn) || (hasSignIn && hasCreate)
    }

    static func commandPrompt(_ text: String) -> (command: String, title: String)? {
        let title = stripUnicodeBidiFormatting(text).trimmingCharacters(in: .whitespacesAndNewlines)
        let patterns: [(pattern: String, isChinese: Bool)] = [
            (#"^要运行\s*[“「『"]([^”」』"\r\n]+)[”」』"]\s*吗\s*[?？]$"#, true),
            (#"^(?:Do you want to run|Run)\s+[“"]([^”"\r\n]+)[”"]\s*[?？]$"#, false),
        ]
        for entry in patterns {
            guard let regex = try? NSRegularExpression(pattern: entry.pattern, options: [.caseInsensitive]),
                  let match = regex.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)),
                  let range = Range(match.range(at: 1), in: title) else { continue }
            let command = String(title[range])
            let localizedTitle = entry.isChinese ? "要运行 \"\(command)\" 吗？" : "Run \(command)?"
            return (command: command, title: localizedTitle)
        }
        return nil
    }

    static func commandName(_ text: String) -> String? {
        commandPrompt(text)?.command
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

    private static func trimTrailingPathPunctuation(_ raw: String) -> String {
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while path.count > 1, let last = path.last, ".,;；。?？”」』\"".contains(last) {
            path.removeLast()
        }
        return path.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func folderTarget(_ text: String) -> String? {
        let normalized = stripUnicodeBidiFormatting(text)
        let lines = normalized.split(whereSeparator: \.isNewline).map {
            String($0).trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
        // 1. Bulleted or standalone absolute path lines preserve spaces, commas, dots, and '?' in folder names.
        var linePaths: [String] = []
        for line in lines {
            let candidate: String?
            if let captured = firstCapture(line, #"^[•\-*]\s*(/(?!/)[^\r\n]+)$"#) {
                candidate = captured
            } else if line.hasPrefix("/") && !line.hasPrefix("//") {
                candidate = line
            } else {
                candidate = nil
            }
            if let candidate {
                let cleaned = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
                if cleaned.count > 1 && !linePaths.contains(cleaned) {
                    linePaths.append(cleaned)
                }
            }
        }
        if !linePaths.isEmpty {
            return linePaths.joined(separator: ", ")
        }
        // 2. Structured prompt captures preserve spaces, trailing dots, and internal '?'.
        if let name = firstCapture(normalized, #"(?i)allow access to\s+([^\r\n]+?)[?？]?[ \t]*(?=\r?\n|$)"#) {
            let cleaned = stripUnicodeBidiFormatting(name).trimmingCharacters(in: .whitespacesAndNewlines)
            if cleaned.hasPrefix("/") || !isGenericFolderName(cleaned) {
                return cleaned
            }
        }
        if let name = firstCapture(normalized, #"(?i)see and control\s+(.+?)\s+to complete"#), !isGenericFolderName(name) {
            return stripUnicodeBidiFormatting(name).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let name = firstCapture(normalized, #"要授予对\s*[“「『"]([^”」』"\r\n]+)[”」』"]\s*的访问权限吗"#) {
            let cleaned = stripUnicodeBidiFormatting(name).trimmingCharacters(in: .whitespacesAndNewlines)
            if cleaned.hasPrefix("/") || !isGenericFolderName(cleaned) {
                return cleaned
            }
        }
        if let name = firstCapture(normalized, #"允许访问\s*([^：:\r\n]+?)[?？]?[ \t]*(?=\r?\n|$)"#) {
            let cleaned = stripUnicodeBidiFormatting(name).trimmingCharacters(in: .whitespacesAndNewlines)
            if cleaned.hasPrefix("/") || !isGenericFolderName(cleaned) {
                return cleaned
            }
        }
        // 3. Fallback absolute path scan.
        let paths = absolutePaths(normalized)
        if !paths.isEmpty { return paths.joined(separator: ", ") }
        if isFolderPrompt(normalized) { return "folders" }
        return nil
    }

    static func absolutePaths(_ text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"(?<![\w/])(/(?!/)[^\s\n，,;；•]+)"#) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        var paths: [String] = []
        for match in regex.matches(in: text, range: range) {
            guard let found = Range(match.range(at: 1), in: text) else { continue }
            let path = trimTrailingPathPunctuation(String(text[found]))
            if path.count > 1 && !paths.contains(path) { paths.append(path) }
        }
        return paths
    }

    static let menuModifierShift = 1
    static let menuModifierControl = 4

    static func isNewChatLabel(_ text: String) -> Bool {
        let exact = Set(newChatLabels.all)
        return exact.contains(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Matches `File → New Chat` by localized title or language-independent `⇧⌘O` shortcut.
    static func isNewChatMenuItem(title: String, cmdChar: String = "", cmdModifiers: Int? = nil) -> Bool {
        if isNewChatLabel(title) { return true }
        return cmdChar.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == "O"
            && cmdModifiers == menuModifierShift
    }

    static func isNextModelTitle(_ text: String) -> Bool {
        let exact = Set(nextModelTitles.all)
        return exact.contains(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Matches `Edit → Next Model` by localized title or language-independent `⇧⌘]` shortcut.
    static func isNextModelMenuItem(title: String, cmdChar: String = "", cmdModifiers: Int? = nil) -> Bool {
        if isNextModelTitle(title) { return true }
        return cmdChar.trimmingCharacters(in: .whitespacesAndNewlines) == "]"
            && cmdModifiers == menuModifierShift
    }

    static func isPreviousModelTitle(_ text: String) -> Bool {
        let exact = Set(previousModelTitles.all)
        return exact.contains(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Matches `Edit → Previous Model` by localized title or language-independent `⇧⌘[` shortcut.
    static func isPreviousModelMenuItem(title: String, cmdChar: String = "", cmdModifiers: Int? = nil) -> Bool {
        if isPreviousModelTitle(title) { return true }
        return cmdChar.trimmingCharacters(in: .whitespacesAndNewlines) == "["
            && cmdModifiers == menuModifierShift
    }

    static func isModelSelector(description: String, help: String) -> Bool {
        let foldedDescription = description.lowercased()
        let foldedHelp = help.lowercased()
        return modelSelectorDescriptions.all.contains { foldedDescription.contains($0) }
            || modelSelectorHelps.all.contains { foldedHelp.contains($0) }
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
        return taskModeComposerTerms.all.contains { folded.contains($0) }
    }

    static func isComposerField(description: String, help: String) -> Bool {
        let folded = description.lowercased()
        return composerDescriptionTerms.all.contains { folded.contains($0) }
            || help.contains("Gemini")
    }

    static func isFolderButton(identifier: String, description: String) -> Bool {
        if identifier == "ConnectedFolderNSMenu" || identifier.contains("ConnectedFolder") { return true }
        return folderButtonDescriptions.all.contains(description)
    }

    static func isRemoveFolder(help: String, description: String) -> Bool {
        let cleanHelp = help.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanDesc = description.trimmingCharacters(in: .whitespacesAndNewlines)
        let foldedHelp = cleanHelp.lowercased()
        let foldedDesc = cleanDesc.lowercased()
        return removeFolderHelps.all.contains(cleanHelp)
            || (cleanDesc == "移除" && cleanHelp.contains("选择"))
            || (foldedDesc == "remove" && foldedHelp.contains("selection"))
    }

    static func isSendButton(identifier: String, title: String = "", description: String = "") -> Bool {
        let foldedID = stripUnicodeBidiFormatting(identifier).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if foldedID == "send_button" { return true }
        if foldedID == "stop_button" { return false }
        let cleanTitle = stripButtonShortcut(title).lowercased()
        let cleanDesc = stripButtonShortcut(description).lowercased()
        return sendButtonLabels.all.contains(cleanTitle) || sendButtonLabels.all.contains(cleanDesc)
    }

    static func isStopButton(identifier: String, title: String = "", description: String = "") -> Bool {
        let foldedID = stripUnicodeBidiFormatting(identifier).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if foldedID == "stop_button" { return true }
        if foldedID == "send_button" { return false }
        let cleanTitle = stripButtonShortcut(title).lowercased()
        let cleanDesc = stripButtonShortcut(description).lowercased()
        return stopButtonLabels.all.contains(cleanTitle) || stopButtonLabels.all.contains(cleanDesc)
    }

    static func isFailedTurnGoBackButton(title: String = "", description: String = "") -> Bool {
        let cleanTitle = stripButtonShortcut(title).lowercased()
        let cleanDesc = stripButtonShortcut(description).lowercased()
        return failedTurnGoBackLabels.all.contains(cleanTitle) || failedTurnGoBackLabels.all.contains(cleanDesc)
    }

    static func isFailedTurnTryAgainButton(
        identifier: String,
        role: String,
        title: String = "",
        description: String = ""
    ) -> Bool {
        let foldedID = stripUnicodeBidiFormatting(identifier).trimmingCharacters(in: .whitespacesAndNewlines)
        guard foldedID == failedTurnErrorViewID else { return false }
        guard role == "AXButton" else { return false }
        if isFailedTurnGoBackButton(title: title, description: description) { return false }
        let cleanTitle = stripButtonShortcut(title).lowercased()
        let cleanDesc = stripButtonShortcut(description).lowercased()
        return failedTurnTryAgainLabels.all.contains(cleanTitle) || failedTurnTryAgainLabels.all.contains(cleanDesc)
    }

    static func isSidebarToggleTitle(_ text: String) -> Bool {
        let trimmed = stripUnicodeBidiFormatting(text).trimmingCharacters(in: .whitespacesAndNewlines)
        return sidebarToggleTitles.all.contains { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
    }

    static func isSidebarExpandTitle(_ text: String) -> Bool {
        let trimmed = stripUnicodeBidiFormatting(text).trimmingCharacters(in: .whitespacesAndNewlines)
        return sidebarExpandTitles.all.contains { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
    }

    static func isSidebarCollapseTitle(_ text: String) -> Bool {
        let trimmed = stripUnicodeBidiFormatting(text).trimmingCharacters(in: .whitespacesAndNewlines)
        return sidebarCollapseTitles.all.contains { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
    }

    /// Matches `View → Toggle Sidebar` by localized title or language-independent `⌃⌘S` shortcut.
    /// When `expanding` is `true` / `false`, explicitly opposite localized labels (`Hide` / `Show`)
    /// are rejected so a stale state cannot accidentally invert the sidebar.
    static func isSidebarToggleMenuItem(
        title: String,
        cmdChar: String = "",
        cmdModifiers: Int? = nil,
        expanding: Bool? = nil
    ) -> Bool {
        if let expanding {
            if expanding {
                if isSidebarCollapseTitle(title) && !isSidebarExpandTitle(title) { return false }
                if isSidebarExpandTitle(title) { return true }
            } else {
                if isSidebarExpandTitle(title) && !isSidebarCollapseTitle(title) { return false }
                if isSidebarCollapseTitle(title) { return true }
            }
        } else if isSidebarToggleTitle(title) {
            return true
        }
        return cmdChar.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == "S"
            && cmdModifiers == menuModifierControl
    }

    /// Matches assistant reaction thumb buttons by `AXIdentifier` first, then localized labels.
    static func isAssistantThumbButton(identifier: String, title: String = "", description: String = "") -> Bool {
        let foldedID = stripUnicodeBidiFormatting(identifier).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if foldedID.contains("thumb-up") || foldedID.contains("thumb-down")
            || foldedID.contains("thumbs_up") || foldedID.contains("thumbs_down") {
            return true
        }
        let folded = (title + " " + description).lowercased()
        return folded.contains("thumb-up") || folded.contains("thumb-down")
            || folded.contains("good response") || folded.contains("bad response")
            || title.contains("好评") || description.contains("好评")
            || title.contains("差评") || description.contains("差评")
            || title.contains("答得好") || description.contains("答得好")
            || title.contains("答得不好") || description.contains("答得不好")
    }

    static func isPasteMenuItem(identifier: String, title: String, description: String) -> Bool {
        if identifier.trimmingCharacters(in: .whitespacesAndNewlines) == "_NS:29" {
            return true
        }
        let foldedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let foldedDescription = description.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return pasteMenuLabels.all.contains(foldedTitle) || pasteMenuLabels.all.contains(foldedDescription)
    }

    /// Matches the conversation context-menu Delete item per docs §4.6:
    /// prefers `AXIdentifier == "performAction"` (also accepting empty or `"delete"`),
    /// rejects known non-delete identifiers even if localized copy says Delete,
    /// and matches exact localized `Delete`/`删除` title or description.
    static func isDeleteMenuItem(identifier: String = "", title: String, description: String = "") -> Bool {
        let foldedID = stripUnicodeBidiFormatting(identifier).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !foldedID.isEmpty && foldedID != "performaction" && foldedID != "delete" {
            return false
        }
        let cleanTitle = stripUnicodeBidiFormatting(title).trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanDesc = stripUnicodeBidiFormatting(description).trimmingCharacters(in: .whitespacesAndNewlines)
        let foldedTitle = cleanTitle.lowercased()
        let foldedDesc = cleanDesc.lowercased()
        let labels = [foldedTitle, foldedDesc].filter { !$0.isEmpty }
        return !labels.isEmpty && labels.allSatisfy(deleteMenuLabels.all.contains)
    }

    static func isDeleteConfirmSheetTitle(_ text: String) -> Bool {
        let cleaned = stripUnicodeBidiFormatting(text).trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty { return false }
        let folded = cleaned.lowercased()
        if deleteConfirmSheetTitles.en.contains(folded) { return true }
        let normalizedZh = cleaned.replacingOccurrences(of: "?", with: "？")
        return deleteConfirmSheetTitles.zhHans.contains(normalizedZh)
    }

    static func isDeleteCancelButton(identifier: String, title: String, description: String) -> Bool {
        let id = stripUnicodeBidiFormatting(identifier).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard ["", "action-button-2", "tab_stop_cancel", "tab_stop_取消"].contains(id) else { return false }
        let labels = [title, description].map { stripButtonShortcut($0).lowercased() }.filter { !$0.isEmpty }
        return !labels.isEmpty && labels.allSatisfy(deleteCancelLabels.all.contains)
    }

    static func isDeleteConfirmButton(identifier: String, title: String, description: String) -> Bool {
        let id = stripUnicodeBidiFormatting(identifier).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard id.isEmpty || id == "action-button-1" else { return false }
        let labels = [title, description].map { stripButtonShortcut($0).lowercased() }.filter { !$0.isEmpty }
        return !labels.isEmpty && labels.allSatisfy(deleteConfirmLabels.all.contains)
    }

    static func isAttachmentPreviewLabel(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let folded = trimmed.lowercased()
        return attachmentPreviewLabels.all.contains { folded == $0 || folded.hasPrefix($0) }
    }

    static func isRemoveAttachmentLabel(_ raw: String) -> Bool {
        let folded = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return removeAttachmentLabels.all.contains(folded)
    }

    static func rawActionHasRemoveAttachmentName(_ rawAction: String) -> Bool {
        for line in rawAction.split(whereSeparator: \.isNewline) {
            let lowered = String(line).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if removeAttachmentLabels.all.contains(where: { lowered == "name:\($0)" }) {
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
        return copyResponseLabels.all.contains(folded)
    }

    static func isAuxiliaryCopyLabel(_ text: String) -> Bool {
        let folded = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return auxiliaryCopyLabels.all.contains(folded)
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
        let generics: Set<String> = [
            "", "folder", "folders", "this folder", "the folder",
            "the following folder", "the following folders", "the following folder(s)",
            "selected folder", "selected folders",
            "文件夹", "此文件夹", "该文件夹", "以下文件夹", "所选文件夹",
        ]
        return generics.contains(folded)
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

    /// Exact match for the backup-failure alert's `Continue` / `继续` button.
    static func isBackupFailureContinueButton(
        id: String,
        title: String,
        description: String,
        help: String = ""
    ) -> Bool {
        if isExpandedScopeAllow(id: id, title: title, description: description, help: help) {
            return false
        }
        let foldedID = stripUnicodeBidiFormatting(id).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if foldedID == "tab_stop_continue" || foldedID == "tab_stop_继续" {
            return true
        }
        for raw in [title, description] {
            let cleaned = stripButtonShortcut(raw)
            if backupFailureContinueLabels.all.contains(where: { exactCaseInsensitive(cleaned, $0) }) {
                return true
            }
        }
        return false
    }

    /// Exact match for the backup-failure alert's `Stop` / `停止` button (never composer `stop_button`).
    static func isBackupFailureStopButton(
        id: String,
        title: String,
        description: String,
        help: String = ""
    ) -> Bool {
        _ = help
        let foldedID = stripUnicodeBidiFormatting(id).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if foldedID == "stop_button" || foldedID == "send_button" {
            return false
        }
        if foldedID == "tab_stop_stop" || foldedID == "tab_stop_停止" {
            return true
        }
        for raw in [title, description] {
            let cleaned = stripButtonShortcut(raw)
            if backupFailureStopLabels.all.contains(where: { exactCaseInsensitive(cleaned, $0) }) {
                return true
            }
        }
        return false
    }

    /// Strictly matches Gemini.app's local backup-failure alert (`CONFIRMATION_TYPE_BACKUP_FAILURE`),
    /// such as `"Backup can’t be completed"` / `"over the 100,000-file backup limit"` with `Stop`/`Continue`.
    /// Rejects real tool consent cards, `Cancel`/`Not now`/`Allow` modals, and TCC/Full Disk Access prompts.
    static func isBackupFailureAlertCard(
        text: String,
        buttons: [ToolCardMatching.ButtonSnapshot]
    ) -> Bool {
        let normalized = stripUnicodeBidiFormatting(text)
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty, normalized.count <= 800 else { return false }
        let folded = normalized.lowercased()
        if backupFailureExcludedTexts.all.contains(where: { folded.contains($0.lowercased()) }) {
            return false
        }
        let hasKnownPhrase = backupFailureAlertTexts.all.contains { folded.contains($0.lowercased()) }
        let hasLimitPair = (folded.contains("backup") || folded.contains("备份"))
            && folded.contains("100,000")
        guard hasKnownPhrase || hasLimitPair else { return false }

        var continueCount = 0
        var stopCount = 0
        for button in buttons {
            if isExpandedScopeAllow(
                id: button.identifier,
                title: button.title,
                description: button.description,
                help: button.help
            ) {
                return false
            }
            let foldedID = stripUnicodeBidiFormatting(button.identifier)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if foldedID == "stop_button" || foldedID == "send_button" {
                return false
            }
            if isBackupFailureContinueButton(
                id: button.identifier,
                title: button.title,
                description: button.description,
                help: button.help
            ) {
                continueCount += 1
                continue
            }
            if isBackupFailureStopButton(
                id: button.identifier,
                title: button.title,
                description: button.description,
                help: button.help
            ) {
                stopCount += 1
                continue
            }
            if isAllow(id: button.identifier, title: button.title, description: button.description)
                || isDeny(id: button.identifier, title: button.title, description: button.description) {
                return false
            }
        }
        return continueCount == 1 && stopCount >= 1
    }

    private static func exactCaseInsensitive(_ text: String, _ label: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let target = label.lowercased()
        if trimmed == target { return true }
        if trimmed.hasPrefix(target) {
            let rest = trimmed.dropFirst(target.count)
            if rest.hasPrefix("，") || rest.hasPrefix(",") { return true }
        }
        return false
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
