import Foundation

struct ApprovalRequest: Equatable {
    /// `execute` for a command card, `folder` for a directory card.
    var kind: String
    var title: String
    var target: String
    /// Stable while the same card is on screen. A second card (a new path or a follow-up prompt) differs.
    var identity: String

    var acpKind: String { kind == "folder" ? "read" : "execute" }

    var rawInput: [String: String] {
        kind == "folder" ? ["path": target] : ["command": target]
    }
}

/// One permission prompt per visible card, and a short grace after the click
/// so a vanished `stop_button` cannot close the turn before Gemini resumes.
struct PermissionGate {
    private var asked: String?
    private var resumeUntil: TimeInterval = -1
    private var baselineBytes = 0
    private var baselineAnswer = ""

    mutating func claim(_ request: ApprovalRequest) -> Bool {
        if asked == request.identity { return false }
        asked = request.identity
        return true
    }

    mutating func resolved(now: TimeInterval, byteSize: Int, answer: String, grace: TimeInterval = 4) {
        resumeUntil = now + grace
        baselineBytes = byteSize
        baselineAnswer = answer
    }

    mutating func cardHidden() {
        asked = nil
    }

    /// An open card always blocks `end_turn`. After a click, keep blocking until
    /// `stop_button` returns, the answer or `ZBYTESIZE` changes, or the grace elapses.
    mutating func blocksFinish(
        cardVisible: Bool,
        stopVisible: Bool,
        answer: String,
        byteSize: Int,
        now: TimeInterval
    ) -> Bool {
        if cardVisible { return true }
        guard resumeUntil >= 0 else { return false }
        let resumed = stopVisible || byteSize != baselineBytes || answer != baselineAnswer
        if resumed || now >= resumeUntil {
            resumeUntil = -1
            return false
        }
        return true
    }
}

enum ToolConfirmation {
    static func commandName(_ text: String) -> String? {
        let patterns = [
            #"^要运行\s*[“「『"]([^”」』"\r\n]+)[”」』"]\s*吗\s*[?？]$"#,
            #"^(?:Do you want to run|Run)\s+[“"]([^”"\r\n]+)[”"]\s*[?？]$"#,
        ]
        let title = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let match = regex.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)),
                  let range = Range(match.range(at: 1), in: title) else { continue }
            return String(title[range])
        }
        return nil
    }

    static func parseApproval(_ text: String) -> ApprovalRequest? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        let lines = trimmed.split(whereSeparator: \.isNewline).map {
            String($0).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        for line in lines {
            if let command = commandName(line) {
                return ApprovalRequest(
                    kind: "execute",
                    title: "要运行 \"\(command)\" 吗？",
                    target: command,
                    identity: "execute:\(command)"
                )
            }
        }
        guard isFolderPrompt(trimmed), let target = folderTarget(trimmed) else { return nil }
        let chinese = trimmed.contains("连接文件夹") || trimmed.contains("允许访问") || trimmed.contains("跳过")
        let title = chinese && !trimmed.lowercased().contains("allow access")
            ? "允许访问 \(target)"
            : "Allow access to \(target)"
        return ApprovalRequest(kind: "folder", title: title, target: target, identity: "folder:\(target)")
    }

    static func isAllow(id: String, title: String, description: String) -> Bool {
        if id == "tab_stop_允许" || id == "tab_stop_Allow" { return true }
        return isLabeled(title, prefixes: ["允许", "Allow"]) || isLabeled(description, prefixes: ["允许", "Allow"])
    }

    static func isDeny(id: String, title: String, description: String) -> Bool {
        let folded = id.lowercased()
        let denyIDs = [
            "tab_stop_拒绝", "tab_stop_deny", "tab_stop_取消", "tab_stop_cancel", "tab_stop_skip", "tab_stop_跳过",
        ]
        if denyIDs.contains(folded) { return true }
        let prefixes = ["拒绝", "Deny", "取消", "Cancel", "跳过", "Skip"]
        return isLabeled(title, prefixes: prefixes) || isLabeled(description, prefixes: prefixes)
    }

    static func isFolderPrompt(_ text: String) -> Bool {
        let folded = text.lowercased()
        if folded.contains("connect folders") || text.contains("连接文件夹") { return true }
        if folded.contains("allow access to") || text.contains("允许访问") { return true }
        if folded.contains("following folder") || text.contains("以下文件夹") { return true }
        if folded.contains("see and control") && (folded.contains("complete your task") || folded.contains("folder")) {
            return true
        }
        return false
    }

    static func folderTarget(_ text: String) -> String? {
        let paths = absolutePaths(text)
        if !paths.isEmpty { return paths.joined(separator: ", ") }
        if let name = firstCapture(text, pattern: #"(?i)allow access to\s+([^?\n]+?)\s*[?？]"#), !isGenericFolderName(name) {
            return name
        }
        if let name = firstCapture(text, pattern: #"(?i)see and control\s+(.+?)\s+to complete"#), !isGenericFolderName(name) {
            return name
        }
        if let name = firstCapture(text, pattern: #"允许访问\s*([^：:\n?？]+)"#), !isGenericFolderName(name) {
            return name
        }
        if isFolderPrompt(text) { return "folders" }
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

    private static func isGenericFolderName(_ name: String) -> Bool {
        let folded = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return folded.isEmpty || folded.contains("folder") || folded.contains("文件夹")
    }

    private static func firstCapture(_ text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        let value = String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private static func isLabeled(_ text: String, prefixes: [String]) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in prefixes {
            if trimmed == prefix { return true }
            if trimmed.hasPrefix(prefix) {
                let rest = trimmed.dropFirst(prefix.count)
                if rest.hasPrefix("，") || rest.hasPrefix(",") { return true }
            }
        }
        return false
    }
}
