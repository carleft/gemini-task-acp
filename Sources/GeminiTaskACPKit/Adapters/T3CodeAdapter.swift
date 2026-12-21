import Foundation

enum T3PromptMode: String, Equatable {
    case compact
    case raw
}

/// T3 Code client: scratch cwds, `<user_request>` summaries, and T3 prompt envelope compaction.
final class T3CodeClientAdapter: ClientAdapter {
    let id = "t3"
    static let promptModeKey = "GEMINI_TASK_ACP_T3_PROMPT_MODE"

    private let injectedPromptMode: T3PromptMode?
    private let environmentProvider: () -> [String: String]
    private let warningLogger: (String) -> Void
    private let warningLock = NSLock()
    private var warnedUnknownPromptModes: Set<String> = []

    init(
        promptMode: T3PromptMode? = nil,
        environment: [String: String]? = nil,
        warningLogger: @escaping (String) -> Void = { StderrLog.write($0) }
    ) {
        self.injectedPromptMode = promptMode
        if let environment {
            self.environmentProvider = { environment }
        } else {
            self.environmentProvider = { ProcessInfo.processInfo.environment }
        }
        self.warningLogger = warningLogger
    }

    var promptModeLabel: String {
        effectivePromptMode(logWarning: false).rawValue
    }

    func isFolderlessSession(cwd: String, environment: [String: String], home: String) -> Bool {
        Self.isScratchDirectory(cwd, home: home, environment: environment)
    }

    func extractPromptSummary(_ prompt: String, limit: Int) -> String {
        let source: String
        if let envelope = Self.parseEnvelope(prompt) {
            source = envelope.userRequestInner
        } else {
            source = taggedSection(prompt, tag: "user_request") ?? prompt
        }
        return GenericClientAdapter.promptSnippet(source, limit: limit)
    }

    func preparePrompt(_ text: String) -> String {
        let mode = effectivePromptMode(logWarning: true)
        guard mode == .compact else { return text }
        return Self.compactPrompt(text)
    }

    func makeTurnPresenter(turnTag: String) -> TurnPresenter {
        T3CodeTurnPresenter(turnTag: turnTag)
    }

    static func resolvePromptMode(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        warningLogger: ((String) -> Void)? = { StderrLog.write($0) }
    ) -> T3PromptMode {
        guard let raw = RuntimeConfig.cleaned(environment[promptModeKey]) else {
            return .compact
        }
        if let mode = parsePromptMode(raw) {
            return mode
        }
        warningLogger?("unknown \(promptModeKey)=\(raw), falling back to compact")
        return .compact
    }

    private static func parsePromptMode(_ raw: String) -> T3PromptMode? {
        switch raw.lowercased() {
        case "compact":
            return .compact
        case "raw":
            return .raw
        default:
            return nil
        }
    }

    private func effectivePromptMode(logWarning: Bool) -> T3PromptMode {
        if let injectedPromptMode { return injectedPromptMode }
        guard let raw = RuntimeConfig.cleaned(environmentProvider()[Self.promptModeKey]) else {
            return .compact
        }
        if let mode = Self.parsePromptMode(raw) {
            return mode
        }
        if logWarning {
            warnUnknownPromptModeOnce(raw)
        }
        return .compact
    }

    private func warnUnknownPromptModeOnce(_ raw: String) {
        warningLock.lock()
        let inserted = warnedUnknownPromptModes.insert(raw).inserted
        warningLock.unlock()
        guard inserted else { return }
        warningLogger("unknown \(Self.promptModeKey)=\(raw), falling back to compact")
    }

    /// `<T3CODE_HOME>/scratch` and its children. Other paths under `~/.t3` are real workspaces.
    static func isScratchDirectory(
        _ cwd: String,
        home: String = NSHomeDirectory(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard !cwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let t3Home = RuntimeConfig.cleaned(environment[ClientAdapterRegistry.homeEnvironmentKey])
            ?? (home as NSString).appendingPathComponent(".t3")
        let scratchRoot = FolderAuthResolver.canonical((t3Home as NSString).appendingPathComponent("scratch"))
        let target = FolderAuthResolver.canonical(cwd)
        return target == scratchRoot || target.hasPrefix(scratchRoot + "/")
    }

    // MARK: - T3 Envelope Compaction

    private struct WrapperBlock {
        let tag: String
        let inner: String
        let raw: String
        let isCompactionTarget: Bool
    }

    private struct T3Envelope {
        let leading: [WrapperBlock]
        let userRequestRaw: String
        let userRequestInner: String
        let trailing: [WrapperBlock]
    }

    /// Known T3 blocks whose contents are compacted. At least one of these must be
    /// present for the envelope to be treated as T3; passthrough blocks alone never trigger compaction.
    private static let compactionWrapperTags = [
        "t3_code_instructions",
        "runtime_info",
        "pull_request_linking",
    ]

    /// Known T3 blocks kept verbatim in place. They never trigger compaction on their own.
    private static let passthroughWrapperTags = [
        "workspace_folders",
    ]

    static func compactPrompt(_ text: String) -> String {
        guard let envelope = parseEnvelope(text) else {
            return text
        }
        var parts: [String] = []
        for block in envelope.leading {
            if let compacted = compactWrapperBlock(block) {
                parts.append(compacted)
            }
        }
        parts.append(envelope.userRequestRaw)
        for block in envelope.trailing {
            if let compacted = compactWrapperBlock(block) {
                parts.append(compacted)
            }
        }
        return parts.joined(separator: "\n\n")
    }

    private static func compactWrapperBlock(_ block: WrapperBlock) -> String? {
        guard block.isCompactionTarget else {
            return block.raw
        }
        switch block.tag {
        case "t3_code_instructions":
            guard let section = extractInteractionModeSection(from: block.inner) else {
                // Fail safe: keep the original block when T3 changes the heading text.
                return block.raw
            }
            return "<t3_code_instructions>\n\(section)\n</t3_code_instructions>"
        case "pull_request_linking":
            return nil
        case "runtime_info":
            guard let kept = filterRuntimeInfo(block.inner) else {
                return nil
            }
            return "<runtime_info>\(kept)</runtime_info>"
        default:
            return block.raw
        }
    }

    /// Keeps only the `## T3 Code interaction mode: ...` section up to the next `## ` heading.
    private static func extractInteractionModeSection(from instructions: String) -> String? {
        let normalized = instructions
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        guard let startIndex = lines.firstIndex(where: {
            $0.trimmingCharacters(in: .whitespaces)
                .lowercased()
                .hasPrefix("## t3 code interaction mode:")
        }) else {
            return nil
        }
        var collected: [String] = [lines[startIndex]]
        for index in (startIndex + 1)..<lines.count {
            let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("## ") {
                break
            }
            collected.append(lines[index])
        }
        let joined = collected.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return joined.isEmpty ? nil : joined
    }

    /// Keeps only rendering rules for absolute-path media embeds and file links; drops harness/model self-descriptions.
    private static func filterRuntimeInfo(_ content: String) -> String? {
        let normalized = content
            .replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }
        let sentences = splitSentences(normalized)
        let kept = sentences.filter(isUsefulRuntimeInfoSentence)
        guard !kept.isEmpty else { return nil }
        return kept.joined(separator: " ")
    }

    private static func splitSentences(_ text: String) -> [String] {
        var result: [String] = []
        var start = text.startIndex
        var index = text.startIndex
        while index < text.endIndex {
            let ch = text[index]
            let next = text.index(after: index)
            if ch == "." || ch == "!" || ch == "?" {
                if next == text.endIndex || text[next].isWhitespace {
                    let sentence = text[start..<next].trimmingCharacters(in: .whitespacesAndNewlines)
                    if !sentence.isEmpty {
                        result.append(sentence)
                    }
                    start = next
                    while start < text.endIndex && text[start].isWhitespace {
                        start = text.index(after: start)
                    }
                    index = start
                    continue
                }
            }
            index = next
        }
        if start < text.endIndex {
            let tail = text[start..<text.endIndex].trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty {
                result.append(tail)
            }
        }
        return result
    }

    private static func isUsefulRuntimeInfoSentence(_ sentence: String) -> Bool {
        let folded = sentence.lowercased()
        if folded.contains("running in t3 code")
            || folded.contains("acpregistry")
            || folded.contains("in case you're asked")
            || folded.contains("no need to mention this") {
            return false
        }
        let isMediaEmbedRule = folded.contains("markdown image syntax")
            || (folded.contains("embed") && (folded.contains("image") || folded.contains("video") || folded.contains("audio")))
        let isFileLinkRule = folded.contains("absolute path")
            || folded.contains("absolute file path")
            || (folded.contains("link") && (folded.contains("files viewer") || folded.contains("/abs/path")))
        return isMediaEmbedRule || isFileLinkRule
    }

    /// Recognizes a strict top-level T3 envelope:
    /// optional leading wrapper blocks + `<user_request>...</user_request>` + optional trailing wrapper blocks,
    /// with at least one compaction wrapper block present and no stray non-whitespace text outside top-level tags.
    /// Parsing trailing wrapper blocks from the end keeps literal XML tags inside `<user_request>` intact.
    private static func parseEnvelope(_ text: String) -> T3Envelope? {
        var remaining = trimWhitespace(text[...])
        guard !remaining.isEmpty else { return nil }

        var leading: [WrapperBlock] = []
        while let (block, rest) = peelLeadingWrapperBlock(from: remaining) {
            leading.append(block)
            remaining = trimWhitespace(rest)
        }

        guard let openUserEnd = openingTagEnd(in: remaining, tag: "user_request") else {
            return nil
        }

        var trailingReversed: [WrapperBlock] = []
        while let (block, prefix) = peelTrailingWrapperBlock(from: remaining, minStart: openUserEnd) {
            trailingReversed.append(block)
            remaining = trimWhitespace(prefix)
        }

        let trailing = Array(trailingReversed.reversed())
        let hasCompactionTarget = (leading + trailing).contains { $0.isCompactionTarget }
        guard hasCompactionTarget else {
            return nil
        }

        guard let closeUserStart = closingTagStart(atEndOf: remaining, tag: "user_request"),
              closeUserStart >= openUserEnd else {
            return nil
        }

        let userRaw = String(remaining)
        let userInner = String(remaining[openUserEnd..<closeUserStart])
        return T3Envelope(
            leading: leading,
            userRequestRaw: userRaw,
            userRequestInner: userInner,
            trailing: trailing
        )
    }

    private static func peelLeadingWrapperBlock(from slice: Substring) -> (WrapperBlock, Substring)? {
        for tag in compactionWrapperTags {
            if let result = peelLeadingTag(tag, from: slice, isCompactionTarget: true) {
                return result
            }
        }
        for tag in passthroughWrapperTags {
            if let result = peelLeadingTag(tag, from: slice, isCompactionTarget: false) {
                return result
            }
        }
        if let tag = leadingTagName(in: slice), isExternalWrapperTag(tag) {
            return peelLeadingTag(tag, from: slice, isCompactionTarget: false)
        }
        return nil
    }

    private static func peelLeadingTag(
        _ tag: String,
        from slice: Substring,
        isCompactionTarget: Bool
    ) -> (WrapperBlock, Substring)? {
        guard let openEnd = openingTagEnd(in: slice, tag: tag) else { return nil }
        let closeToken = "</\(tag)>"
        guard let closeRange = slice.range(
            of: closeToken,
            options: [.caseInsensitive],
            range: openEnd..<slice.endIndex
        ) else {
            return nil
        }
        let inner = String(slice[openEnd..<closeRange.lowerBound])
        let raw = String(slice[slice.startIndex..<closeRange.upperBound])
        let rest = slice[closeRange.upperBound...]
        return (
            WrapperBlock(tag: tag, inner: inner, raw: raw, isCompactionTarget: isCompactionTarget),
            rest
        )
    }

    private static func peelTrailingWrapperBlock(
        from slice: Substring,
        minStart: Substring.Index
    ) -> (WrapperBlock, Substring)? {
        for tag in compactionWrapperTags {
            if let result = peelTrailingTag(tag, from: slice, minStart: minStart, isCompactionTarget: true) {
                return result
            }
        }
        for tag in passthroughWrapperTags {
            if let result = peelTrailingTag(tag, from: slice, minStart: minStart, isCompactionTarget: false) {
                return result
            }
        }
        if let tag = trailingTagName(atEndOf: slice), isExternalWrapperTag(tag) {
            return peelTrailingTag(tag, from: slice, minStart: minStart, isCompactionTarget: false)
        }
        return nil
    }

    private static func peelTrailingTag(
        _ tag: String,
        from slice: Substring,
        minStart: Substring.Index,
        isCompactionTarget: Bool
    ) -> (WrapperBlock, Substring)? {
        guard let closeStart = closingTagStart(atEndOf: slice, tag: tag),
              closeStart >= minStart else { return nil }
        guard let openRange = lastOpeningTag(in: slice, tag: tag, searchRange: minStart..<closeStart) else {
            return nil
        }
        let prefix = trimWhitespace(slice[..<openRange.lowerBound])
        // The text before a valid trailing wrapper block must end with `</user_request>`
        // or another top-level wrapper closing tag.
        guard endsWithExpectedTopLevelClose(prefix) else {
            return nil
        }
        let inner = String(slice[openRange.upperBound..<closeStart])
        let closeEnd = slice.index(closeStart, offsetBy: tag.count + 3)
        let raw = String(slice[openRange.lowerBound..<closeEnd])
        return (
            WrapperBlock(tag: tag, inner: inner, raw: raw, isCompactionTarget: isCompactionTarget),
            prefix
        )
    }

    private static func endsWithExpectedTopLevelClose(_ slice: Substring) -> Bool {
        if closingTagStart(atEndOf: slice, tag: "user_request") != nil { return true }
        for tag in compactionWrapperTags {
            if closingTagStart(atEndOf: slice, tag: tag) != nil { return true }
        }
        for tag in passthroughWrapperTags {
            if closingTagStart(atEndOf: slice, tag: tag) != nil { return true }
        }
        if let tag = trailingTagName(atEndOf: slice), isExternalWrapperTag(tag) { return true }
        return false
    }

    private static func isExternalWrapperTag(_ tag: String) -> Bool {
        tag.lowercased().hasPrefix("external_")
    }

    private static func leadingTagName(in slice: Substring) -> String? {
        guard slice.first == "<" else { return nil }
        var index = slice.index(after: slice.startIndex)
        var name = ""
        while index < slice.endIndex {
            let ch = slice[index]
            if ch == ">" || ch.isWhitespace { break }
            name.append(ch)
            index = slice.index(after: index)
        }
        return isValidTagName(name) ? name : nil
    }

    private static func trailingTagName(atEndOf slice: Substring) -> String? {
        guard slice.count >= 4, slice[slice.index(before: slice.endIndex)] == ">" else { return nil }
        let withoutGt = slice[..<slice.index(before: slice.endIndex)]
        let closeStart = withoutGt.index(withoutGt.endIndex, offsetBy: -2)
        guard withoutGt[closeStart] == "<", withoutGt[withoutGt.index(after: closeStart)] == "/" else {
            return nil
        }
        let name = String(withoutGt[withoutGt.index(closeStart, offsetBy: 2)...])
        return isValidTagName(name) ? name : nil
    }

    private static func isValidTagName(_ name: String) -> Bool {
        guard let first = name.first, first.isLetter || first == "_" else { return false }
        return name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
    }

    private static func openingTagEnd(in slice: Substring, tag: String) -> Substring.Index? {
        let prefix = "<\(tag)"
        guard slice.count >= prefix.count + 1 else { return nil }
        let candidateEnd = slice.index(slice.startIndex, offsetBy: prefix.count)
        guard slice[slice.startIndex..<candidateEnd].caseInsensitiveCompare(prefix) == .orderedSame else {
            return nil
        }
        let nextChar = slice[candidateEnd]
        guard nextChar == ">" || nextChar.isWhitespace else { return nil }
        guard let gt = slice[candidateEnd...].firstIndex(of: ">") else { return nil }
        return slice.index(after: gt)
    }

    private static func closingTagStart(atEndOf slice: Substring, tag: String) -> Substring.Index? {
        let token = "</\(tag)>"
        guard slice.count >= token.count else { return nil }
        let start = slice.index(slice.endIndex, offsetBy: -token.count)
        guard slice[start..<slice.endIndex].caseInsensitiveCompare(token) == .orderedSame else {
            return nil
        }
        return start
    }

    private static func lastOpeningTag(
        in slice: Substring,
        tag: String,
        searchRange: Range<Substring.Index>
    ) -> Range<Substring.Index>? {
        let prefix = "<\(tag)"
        var cursor = searchRange.upperBound
        while cursor > searchRange.lowerBound {
            guard let found = slice.range(
                of: prefix,
                options: [.caseInsensitive, .backwards],
                range: searchRange.lowerBound..<cursor
            ) else {
                return nil
            }
            if found.upperBound < searchRange.upperBound {
                let nextChar = slice[found.upperBound]
                if nextChar == ">" || nextChar.isWhitespace,
                   let gt = slice[found.upperBound..<searchRange.upperBound].firstIndex(of: ">") {
                    return found.lowerBound..<slice.index(after: gt)
                }
            }
            cursor = found.lowerBound
        }
        return nil
    }

    private static func trimWhitespace(_ slice: Substring) -> Substring {
        var start = slice.startIndex
        var end = slice.endIndex
        while start < end && slice[start].isWhitespace {
            start = slice.index(after: start)
        }
        while end > start {
            let prev = slice.index(before: end)
            if slice[prev].isWhitespace {
                end = prev
            } else {
                break
            }
        }
        return slice[start..<end]
    }

    private func taggedSection(_ prompt: String, tag: String) -> String? {
        let pattern = "<\(tag)\\b[^>]*>\\s*([\\s\\S]*?)\\s*</\(tag)>"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(prompt.startIndex..., in: prompt)
        guard let match = regex.firstMatch(in: prompt, options: [], range: range),
              match.numberOfRanges > 1,
              let inner = Range(match.range(at: 1), in: prompt) else {
            return nil
        }
        return String(prompt[inner])
    }
}
