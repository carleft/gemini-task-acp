import Foundation

/// Approval, waiting, and noise phrases taken from Gemini.app `en.lproj` and
/// `zh_CN.lproj` `App.strings` / `Shared.strings` (there is no `.loctable`).
/// Button matching stays exact so a title like `Allow access to AI?` is not an Allow button.
enum GeminiUICatalog {
    static func parse(_ text: String) -> ApprovalRequest? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        let lines = trimmed.split(whereSeparator: \.isNewline).map {
            String($0).trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
        for line in lines {
            if let command = ToolConfirmation.commandName(line) {
                return request(kind: "execute", title: "要运行 \"\(command)\" 吗？", target: command)
            }
            if let command = firstCapture(line, #"(?i)^run\s+(.+?)\s*[?？]$"#), command.lowercased() != "command" {
                return request(kind: "execute", title: "Run \(command)?", target: command)
            }
            if let command = firstCapture(line, #"^要运行\s*[“「『"]([^”」』"]+)[”」』"]\s*吗"#) {
                return request(kind: "execute", title: "要运行 \"\(command)\" 吗？", target: command)
            }
        }
        if ToolConfirmation.isFolderPrompt(trimmed), let target = ToolConfirmation.folderTarget(trimmed) {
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
        return labels.contains { exact(title, $0) || exact(description, $0) }
    }

    static func isDeny(id: String, title: String, description: String) -> Bool {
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
        return labels.contains { exact(title, $0) || exact(description, $0) }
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
