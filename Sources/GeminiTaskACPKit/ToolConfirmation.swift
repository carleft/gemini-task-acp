import Foundation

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

    static func isAllow(id: String, title: String, description: String) -> Bool {
        if id == "tab_stop_允许" || id == "tab_stop_Allow" { return true }
        return isLabeled(title, prefixes: ["允许", "Allow"]) || isLabeled(description, prefixes: ["允许", "Allow"])
    }

    static func isDeny(id: String, title: String, description: String) -> Bool {
        let folded = id.lowercased()
        if folded == "tab_stop_拒绝" || folded == "tab_stop_deny" || folded == "tab_stop_取消" || folded == "tab_stop_cancel" {
            return true
        }
        let prefixes = ["拒绝", "Deny", "取消", "Cancel"]
        return isLabeled(title, prefixes: prefixes) || isLabeled(description, prefixes: prefixes)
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
