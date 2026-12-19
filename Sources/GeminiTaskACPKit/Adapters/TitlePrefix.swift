import Foundation

/// Sidebar title prefix chosen from the caller.
/// `nil` choice means auto-rename is off. A non-empty environment value is kept as written,
/// including a missing trailing space.
enum TitlePrefix {
    static let environmentKey = "GEMINI_TASK_ACP_TITLE_PREFIX"

    enum Choice: Equatable {
        case disabled
        case text(String)
    }

    enum Decision: Equatable {
        case skip(String)
        case rename(String)
    }

    static func resolve(
        environment: [String: String],
        clientTitle: String,
        clientName: String,
        prompt: String,
        sniffT3Prompt: Bool = true
    ) -> Choice {
        if let override = environment[environmentKey] {
            if override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return .disabled
            }
            return .text(override)
        }
        if let known = knownClientPrefix(title: clientTitle, name: clientName) {
            return .text(known)
        }
        if let custom = customClientPrefix(title: clientTitle, name: clientName) {
            return .text(custom)
        }
        if sniffT3Prompt {
            let folded = prompt.lowercased()
            if folded.contains("<t3_code_instructions>") || folded.contains("running in t3 code") {
                return .text("[T3] ")
            }
        }
        return .text("[ACP] ")
    }

    /// Reuses `stored` once a turn has resolved a prefix.
    /// A set `GEMINI_TASK_ACP_TITLE_PREFIX` still wins, including an empty value that turns renaming off.
    /// `remember` is empty when nothing new should be written onto the session.
    static func sticky(
        environment: [String: String],
        stored: String,
        clientTitle: String,
        clientName: String,
        prompt: String
    ) -> (choice: Choice, remember: String) {
        if environment[environmentKey] != nil {
            return (
                resolve(
                    environment: environment,
                    clientTitle: clientTitle,
                    clientName: clientName,
                    prompt: prompt
                ),
                ""
            )
        }
        if !stored.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (.text(stored), "")
        }
        let choice = resolve(
            environment: environment,
            clientTitle: clientTitle,
            clientName: clientName,
            prompt: prompt
        )
        if case .text(let mark) = choice, !mark.isEmpty {
            return (choice, mark)
        }
        return (choice, "")
    }

    /// Drops sidebar status badges from either end. A badge glued into a real word stays.
    static func clean(_ raw: String) -> String {
        var text = raw.replacingOccurrences(of: "\n", with: " ")
        text = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "·•●|/-—–:：,，、"))
        for _ in 0..<8 {
            let trimmed = text.trimmingCharacters(in: separators)
            if trimmed != text {
                text = trimmed
                continue
            }
            let lower = text.lowercased()
            var stripped = false
            for token in statusTokens {
                if lower.hasPrefix(token) {
                    let rest = text.dropFirst(token.count)
                    if rest.isEmpty || isStatusBoundary(rest.first) {
                        text = String(rest)
                        stripped = true
                        break
                    }
                }
                if lower.hasSuffix(token) {
                    let rest = text.dropLast(token.count)
                    if rest.isEmpty || isStatusBoundary(rest.last) {
                        text = String(rest)
                        stripped = true
                        break
                    }
                }
            }
            if !stripped { break }
        }
        return text.trimmingCharacters(in: separators)
    }

    static func isPlaceholder(_ title: String) -> Bool {
        let key = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return placeholders.contains(key)
    }

    /// Clean sidebar text that can stand as a conversation title.
    static func usableSidebar(_ raw: String) -> String? {
        let cleaned = clean(raw)
        if cleaned.isEmpty || isPlaceholder(cleaned) { return nil }
        return cleaned
    }

    static func preferredSidebarLabel(title: String, description: String, value: String) -> String {
        for candidate in [description, title, value] {
            if usableSidebar(candidate) != nil { return candidate }
        }
        for candidate in [description, title, value] {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return candidate }
        }
        return ""
    }

    static func promptSnippet(_ prompt: String, limit: Int = 24) -> String {
        let flat = prompt
            .replacingOccurrences(of: "\n", with: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if flat.isEmpty { return "" }
        return String(flat.prefix(limit)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func alreadyPrefixed(_ title: String, prefix: String) -> Bool {
        let body = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let mark = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.isEmpty || mark.isEmpty { return false }
        if body.hasPrefix(mark) { return true }
        if let bracket = bracketToken(mark), body.hasPrefix(bracket) { return true }
        return false
    }

    static func decide(prefix: String, body: String) -> Decision {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .skip("empty") }
        if alreadyPrefixed(trimmed, prefix: prefix) { return .skip("prefixed") }
        return .rename(prefix + trimmed)
    }

    private static let statusTokens = [
        "需要注意",
        "进行中",
        "未读",
        "needs attention",
        "in progress",
        "unread",
    ]

    private static let placeholders: Set<String> = [
        "新对话",
        "新聊天",
        "新会话",
        "新任务",
        "未命名",
        "未命名对话",
        "无标题",
        "untitled",
        "untitled chat",
        "new chat",
        "new conversation",
        "new task",
        "chat",
        "conversation",
        "gemini",
    ]

    private static func isStatusBoundary(_ character: Character?) -> Bool {
        guard let character else { return true }
        if character.isWhitespace { return true }
        return "·•●|/-—–:：,，、".contains(character)
    }

    private static func knownClientPrefix(title: String, name: String) -> String? {
        let blob = (title + "\n" + name).lowercased()
        if blob.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return nil }
        if ClientAdapterRegistry.matchesT3(title: title, name: name) { return "[T3] " }
        if blob.contains("zed") { return "[Zed] " }
        if blob.contains("jetbrains") || blob.contains("intellij") { return "[JetBrains] " }
        if blob.contains("neovim") || blob.contains("nvim") { return "[Nvim] " }
        return nil
    }

    private static func customClientPrefix(title: String, name: String) -> String? {
        for candidate in [title, name] {
            let short = shortName(candidate)
            if !isGenericClient(short) {
                return "[\(short)] "
            }
        }
        return nil
    }

    private static func shortName(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("["), text.hasSuffix("]"), text.count > 2 {
            text = String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let range = text.range(
            of: #"\s+v?\d+(?:\.\d+){0,3}$"#,
            options: [.regularExpression, .caseInsensitive]
        ) {
            text.removeSubrange(range)
        }
        text = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        if text.count > 24 {
            text = String(text.prefix(24)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }

    /// Empty, or every supplied name is a placeholder such as `client` or `acp`.
    static func isUnspecifiedClient(title: String, name: String) -> Bool {
        let names = [title, name].map(shortName).filter { !$0.isEmpty }
        if names.isEmpty { return true }
        return names.allSatisfy(isGenericClient)
    }

    private static func isGenericClient(_ raw: String) -> Bool {
        let words = raw
            .lowercased()
            .replacingOccurrences(of: "[-_]+", with: " ", options: .regularExpression)
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        let joined = words.joined(separator: " ")
        if joined.isEmpty { return true }
        let generics: Set<String> = [
            "client",
            "acp",
            "acp client",
            "acpclient",
            "agent",
            "unknown",
            "generic",
            "default",
            "test",
            "user",
            "app",
            "application",
            "host",
        ]
        return generics.contains(joined) || generics.contains(words.joined())
    }

    private static func bracketToken(_ prefix: String) -> String? {
        let trimmed = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("["), let end = trimmed.firstIndex(of: "]") else { return nil }
        let token = trimmed[...end]
        if token.count < 3 { return nil }
        return String(token)
    }
}
