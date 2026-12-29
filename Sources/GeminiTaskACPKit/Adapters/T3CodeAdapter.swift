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
        if case .success(let anchor) = Self.locateUserRequestAnchor(prompt) {
            source = anchor.userRequestInner
        } else {
            source = prompt
        }
        return GenericClientAdapter.promptSnippet(source, limit: limit)
    }

    func preparePrompt(_ text: String) -> String {
        preparePromptDetailed(text).text
    }

    func preparePromptDetailed(_ text: String) -> PromptPreparationResult {
        let mode = effectivePromptMode(logWarning: true)
        guard mode == .compact else {
            return PromptPreparationResult(text: text)
        }
        return Self.prepareCompactDetailed(text)
    }

    func makeTurnPresenter(turnTag: String, locale: AppLocale) -> TurnPresenter {
        T3CodeTurnPresenter(turnTag: turnTag, locale: locale)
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
        let env = environmentProvider()
        guard let raw = RuntimeConfig.cleaned(env[Self.promptModeKey]) else {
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
        ScratchDirectoryMatcher.isT3ScratchDirectory(cwd, home: home, environment: environment)
    }

    // MARK: - T3 Envelope Compaction

    private struct TaggedBlock {
        let tag: String
        let inner: String
        let raw: String
        let isCompactionTarget: Bool
    }

    private struct EnvelopeAnchor {
        let leadingBlocks: [TaggedBlock]
        let userRequestRaw: String
        let userRequestInner: String
        let trailing: String
        let hasCompactionWrapper: Bool
    }

    private enum AnchorLocateFailure: Error, Equatable {
        case leadingNonTagText
        case unclosedWrapperTag
        case noUserRequestAnchor
    }

    /// Known T3 blocks whose contents are compacted. At least one must be present before rewriting.
    private static let compactionWrapperTags = [
        "t3_code_instructions",
        "runtime_info",
        "pull_request_linking",
    ]

    private static let passthroughWrapperTags = [
        "workspace_folders",
    ]

    static func compactPrompt(_ text: String) -> String {
        prepareCompactDetailed(text).text
    }

    static func prepareCompactDetailed(_ text: String) -> PromptPreparationResult {
        let markers = containsCompactionTagMarker(text)
        switch locateUserRequestAnchor(text) {
        case .failure(let failure):
            let reason = telemetryReason(for: failure, text: text, markers: markers)
            return PromptPreparationResult(text: text, compactSkipReason: reason)
        case .success(let anchor):
            guard anchor.hasCompactionWrapper else {
                return PromptPreparationResult(text: text)
            }
            let (rewritten, headingUnmatched) = rewriteEnvelope(anchor)
            if headingUnmatched {
                return PromptPreparationResult(
                    text: rewritten,
                    compactSkipReason: "instructions_heading_unmatched"
                )
            }
            if rewritten.count == text.count, markers, text.count >= 500 {
                return PromptPreparationResult(text: rewritten, compactSkipReason: "no_reduction")
            }
            return PromptPreparationResult(text: rewritten)
        }
    }

    private static func telemetryReason(
        for failure: AnchorLocateFailure,
        text: String,
        markers: Bool
    ) -> String? {
        guard markers, text.count >= 500 else { return nil }
        switch failure {
        case .leadingNonTagText:
            return "leading_non_tag_text"
        case .unclosedWrapperTag:
            return "unclosed_wrapper_tag"
        case .noUserRequestAnchor:
            return "no_user_request_anchor"
        }
    }

    private static func containsCompactionTagMarker(_ text: String) -> Bool {
        let folded = text.lowercased()
        for tag in compactionWrapperTags where folded.contains("<\(tag)") {
            return true
        }
        return false
    }

    private static func locateUserRequestAnchor(
        _ text: String
    ) -> Result<EnvelopeAnchor, AnchorLocateFailure> {
        var index = text.startIndex
        var leadingBlocks: [TaggedBlock] = []

        while true {
            index = skipWhitespace(in: text, from: index)
            if index >= text.endIndex {
                return .failure(.noUserRequestAnchor)
            }
            guard text[index] == "<" else {
                return .failure(.leadingNonTagText)
            }
            guard let tagName = readTagName(in: text, from: index) else {
                return .failure(.leadingNonTagText)
            }
            if tagName.caseInsensitiveCompare("user_request") == .orderedSame {
                break
            }
            guard let blockEnd = closingTagEnd(in: text, tag: tagName, searchFrom: index) else {
                return .failure(.unclosedWrapperTag)
            }
            let openEnd = openingTagEnd(in: text, tag: tagName, at: index)
            let innerStart = openEnd ?? text.index(after: index)
            let innerEnd = closingTagStart(in: text, tag: tagName, before: blockEnd)
            let inner = innerEnd.map { String(text[innerStart..<$0]) } ?? ""
            let raw = String(text[index..<blockEnd])
            let isCompaction = isCompactionTag(tagName)
            leadingBlocks.append(
                TaggedBlock(tag: tagName, inner: inner, raw: raw, isCompactionTarget: isCompaction)
            )
            index = blockEnd
        }

        guard let userOpenEnd = openingTagEnd(in: text, tag: "user_request", at: index) else {
            return .failure(.noUserRequestAnchor)
        }
        guard let closeRange = lastUserRequestCloseRange(in: text),
              closeRange.lowerBound >= userOpenEnd else {
            return .failure(.noUserRequestAnchor)
        }

        let userRequestRaw = String(text[index..<closeRange.upperBound])
        let userRequestInner = String(text[userOpenEnd..<closeRange.lowerBound])
        let trailing = String(text[closeRange.upperBound...])

        let leadingCompaction = leadingBlocks.contains { $0.isCompactionTarget }
        let trailingCompaction = regionContainsCompactionWrapper(trailing)
        let hasCompactionWrapper = leadingCompaction || trailingCompaction

        return .success(
            EnvelopeAnchor(
                leadingBlocks: leadingBlocks,
                userRequestRaw: userRequestRaw,
                userRequestInner: userRequestInner,
                trailing: trailing,
                hasCompactionWrapper: hasCompactionWrapper
            )
        )
    }

    private static func rewriteEnvelope(_ anchor: EnvelopeAnchor) -> (String, Bool) {
        var parts: [String] = []
        var headingUnmatched = false
        for block in anchor.leadingBlocks {
            if let piece = rewriteTaggedBlock(block, headingUnmatched: &headingUnmatched) {
                parts.append(piece)
            }
        }
        parts.append(anchor.userRequestRaw)
        if let trailingPiece = rewriteTrailingRegion(anchor.trailing, headingUnmatched: &headingUnmatched),
           !trailingPiece.isEmpty {
            parts.append(trailingPiece)
        }
        return (normalizeEnvelopeJoin(parts), headingUnmatched)
    }

    private static func rewriteTaggedBlock(
        _ block: TaggedBlock,
        headingUnmatched: inout Bool
    ) -> String? {
        guard block.isCompactionTarget else {
            return block.raw
        }
        switch block.tag.lowercased() {
        case "t3_code_instructions":
            guard let section = extractInteractionModeSection(from: block.inner) else {
                headingUnmatched = true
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

    private static func rewriteTrailingRegion(
        _ trailing: String,
        headingUnmatched: inout Bool
    ) -> String? {
        guard !trailing.isEmpty else { return nil }
        var index = trailing.startIndex
        var out = ""
        while index < trailing.endIndex {
            if trailing[index] == "<",
               isAtCleanOpeningBoundary(in: trailing, before: index),
               let tagName = readTagName(in: trailing, from: index),
               let blockEnd = closingTagEnd(
                   in: trailing,
                   tag: tagName,
                   searchFrom: index,
                   requireCleanCloseSuffix: true
               ) {
                let openEnd = openingTagEnd(in: trailing, tag: tagName, at: index) ?? trailing.index(after: index)
                let innerEnd = closingTagStart(in: trailing, tag: tagName, before: blockEnd)
                let inner = innerEnd.map { String(trailing[openEnd..<$0]) } ?? ""
                let raw = String(trailing[index..<blockEnd])
                let block = TaggedBlock(
                    tag: tagName,
                    inner: inner,
                    raw: raw,
                    isCompactionTarget: isCompactionTag(tagName)
                )
                if let piece = rewriteTaggedBlock(block, headingUnmatched: &headingUnmatched) {
                    out.append(piece)
                }
                index = blockEnd
                continue
            }
            let start = index
            if trailing[index] == "<" {
                index = trailing.index(after: index)
            } else {
                while index < trailing.endIndex, trailing[index] != "<" {
                    index = trailing.index(after: index)
                }
            }
            out.append(contentsOf: trailing[start..<index])
        }
        return out.isEmpty ? nil : out
    }

    private static func regionContainsCompactionWrapper(_ region: String) -> Bool {
        var index = region.startIndex
        while index < region.endIndex {
            index = skipWhitespace(in: region, from: index)
            if index >= region.endIndex { break }
            if region[index] != "<" {
                while index < region.endIndex, region[index] != "<" {
                    index = region.index(after: index)
                }
                continue
            }
            guard isAtCleanOpeningBoundary(in: region, before: index),
                  let tagName = readTagName(in: region, from: index),
                  isCompactionTag(tagName),
                  closingTagEnd(
                    in: region,
                    tag: tagName,
                    searchFrom: index,
                    requireCleanCloseSuffix: true
                  ) != nil else {
                index = region.index(after: index)
                continue
            }
            return true
        }
        return false
    }

    private static func normalizeEnvelopeJoin(_ parts: [String]) -> String {
        var nonEmpty: [String] = []
        for part in parts {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            nonEmpty.append(part)
        }
        var joined = nonEmpty.joined(separator: "\n\n")
        while joined.contains("\n\n\n") {
            joined = joined.replacingOccurrences(of: "\n\n\n", with: "\n\n")
        }
        return joined.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isCompactionTag(_ tag: String) -> Bool {
        compactionWrapperTags.contains { $0.caseInsensitiveCompare(tag) == .orderedSame }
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
        let folded = normalized.lowercased()
        let hasHarnessMarker = folded.contains("running in t3 code")
            || folded.contains("acpregistry")
            || folded.contains("in case you're asked")
        if !hasHarnessMarker {
            return normalized
        }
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

    private static func skipWhitespace(in text: String, from index: String.Index) -> String.Index {
        var cursor = index
        while cursor < text.endIndex, text[cursor].isWhitespace {
            cursor = text.index(after: cursor)
        }
        return cursor
    }

    private static func readTagName(in text: String, from index: String.Index) -> String? {
        guard index < text.endIndex, text[index] == "<" else { return nil }
        var cursor = text.index(after: index)
        var name = ""
        while cursor < text.endIndex {
            let ch = text[cursor]
            if ch == ">" || ch.isWhitespace { break }
            name.append(ch)
            cursor = text.index(after: cursor)
        }
        return isValidTagName(name) ? name : nil
    }

    private static func isValidTagName(_ name: String) -> Bool {
        guard let first = name.first, first.isLetter || first == "_" else { return false }
        return name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
    }

    private static func openingTagEnd(in text: String, tag: String, at index: String.Index) -> String.Index? {
        let prefix = "<\(tag)"
        guard text.distance(from: index, to: text.endIndex) >= prefix.count + 1 else { return nil }
        let candidateEnd = text.index(index, offsetBy: prefix.count)
        guard text[index..<candidateEnd].caseInsensitiveCompare(prefix) == .orderedSame else {
            return nil
        }
        let nextChar = text[candidateEnd]
        guard nextChar == ">" || nextChar.isWhitespace else { return nil }
        guard let gt = text[candidateEnd...].firstIndex(of: ">") else { return nil }
        return text.index(after: gt)
    }

    private static func closingTagStart(
        in text: String,
        tag: String,
        before blockEnd: String.Index
    ) -> String.Index? {
        let token = "</\(tag)>"
        guard blockEnd >= text.startIndex,
              text.distance(from: text.startIndex, to: blockEnd) >= token.count else { return nil }
        let start = text.index(blockEnd, offsetBy: -token.count)
        guard text[start..<blockEnd].caseInsensitiveCompare(token) == .orderedSame else {
            return nil
        }
        return start
    }

    private static func closingTagEnd(
        in text: String,
        tag: String,
        searchFrom index: String.Index,
        requireCleanCloseSuffix: Bool = false
    ) -> String.Index? {
        let closeToken = "</\(tag)>"
        guard let openEnd = openingTagEnd(in: text, tag: tag, at: index) else { return nil }
        var searchStart = openEnd
        while searchStart < text.endIndex,
              let closeRange = text.range(
                  of: closeToken,
                  options: [.caseInsensitive],
                  range: searchStart..<text.endIndex
              ) {
            let blockEnd = closeRange.upperBound
            if !requireCleanCloseSuffix || hasCleanTrailingBoundary(text, after: blockEnd) {
                return blockEnd
            }
            searchStart = closeRange.upperBound
        }
        return nil
    }

    private static func isAtCleanOpeningBoundary(in text: String, before index: String.Index) -> Bool {
        if index == text.startIndex { return true }
        let prev = text[text.index(before: index)]
        return prev.isWhitespace || prev == ">"
    }

    private static func hasCleanTrailingBoundary(_ text: String, after index: String.Index) -> Bool {
        guard index <= text.endIndex else { return false }
        if index == text.endIndex { return true }
        let next = skipWhitespace(in: text, from: index)
        if next >= text.endIndex { return true }
        if text[next] == "<" { return true }
        return text[index..<next].contains(where: \.isNewline)
    }

    private static func lastUserRequestCloseRange(in text: String) -> Range<String.Index>? {
        let token = "</user_request>"
        var searchEnd = text.endIndex
        while searchEnd > text.startIndex {
            guard let range = text.range(
                of: token,
                options: [.caseInsensitive, .backwards],
                range: text.startIndex..<searchEnd
            ) else {
                return nil
            }
            if hasCleanTrailingBoundary(text, after: range.upperBound) {
                return range
            }
            searchEnd = range.lowerBound
        }
        return nil
    }
}
