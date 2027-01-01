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
        makeTurnPresenter(turnTag: turnTag, locale: locale, mediaDirectory: nil, artifactDirectory: nil)
    }

    func makeTurnPresenter(
        turnTag: String,
        locale: AppLocale,
        mediaDirectory: String?,
        artifactDirectory: String?
    ) -> TurnPresenter {
        T3CodeTurnPresenter(
            turnTag: turnTag,
            mediaDirectory: mediaDirectory,
            artifactDirectory: artifactDirectory,
            locale: locale
        )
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
        case ambiguousUserRequestClose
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
        case .ambiguousUserRequestClose:
            return "ambiguous_user_request_close"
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
        if userRequestCloseAmbiguous(in: text, innerStart: userOpenEnd) {
            return .failure(.ambiguousUserRequestClose)
        }
        guard let closeRange = resolveUserRequestClose(in: text, innerStart: userOpenEnd) else {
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

    /// Compacts harness boilerplate inside `<t3_code_instructions>` while preserving unknown `##` sections.
    private static func extractInteractionModeSection(from instructions: String) -> String? {
        let normalized = instructions
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }
        let lines = normalized.components(separatedBy: "\n")
        var parts: [String] = []
        var cursor = 0
        while cursor < lines.count {
            let trimmed = lines[cursor].trimmingCharacters(in: .whitespaces)
            if !trimmed.hasPrefix("## ") {
                var end = cursor
                while end < lines.count, !lines[end].trimmingCharacters(in: .whitespaces).hasPrefix("## ") {
                    end += 1
                }
                parts.append(lines[cursor..<end].joined(separator: "\n"))
                cursor = end
                continue
            }
            let title = trimmed.dropFirst(3).trimmingCharacters(in: .whitespaces).lowercased()
            var sectionEnd = lines.count
            for index in (cursor + 1)..<lines.count {
                if lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("## ") {
                    sectionEnd = index
                    break
                }
            }
            let body = lines[cursor..<sectionEnd].joined(separator: "\n")
            if title.hasPrefix("t3 code interaction mode:") {
                parts.append(body)
            } else if !knownRemovableInstructionSectionTitles.contains(title) {
                parts.append(body)
            }
            cursor = sectionEnd
        }
        let joined = parts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard joined.localizedCaseInsensitiveContains("t3 code interaction mode:") else {
            return nil
        }
        return joined.isEmpty ? nil : joined
    }

    /// Exact titles (lowercased, without `##`) stripped from compacted `t3_code_instructions`.
    private static let knownRemovableInstructionSectionTitles: Set<String> = [
        "t3 code browser",
        "t3 code devices",
        "t3 code orchestration",
    ]

    /// Strips the leading harness self-description sentence; keeps all other `runtime_info` verbatim.
    private static func filterRuntimeInfo(_ content: String) -> String? {
        let text = content
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let regex = try? NSRegularExpression(
            pattern:
                #"^\s*In case you(?:'|’)re asked:\s*you are running in T3 Code\b.*?\bas\s+[^.\n]+(?:\.\s*[^.\n]+)*\.\s*No need to mention this otherwise\.\s*"#,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ) else {
            return trimmed
        }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        let stripped = regex.stringByReplacingMatches(in: trimmed, options: [], range: range, withTemplate: "")
        let output = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        return output.isEmpty ? nil : output
    }

    private static func removeCaseInsensitiveSubstring(_ needle: String, from haystack: String) -> String {
        guard !needle.isEmpty else { return haystack }
        var output = haystack
        while let range = output.range(of: needle, options: [.caseInsensitive]) {
            output.removeSubrange(range)
        }
        return output
    }

    private static func collapseWhitespacePreservingNewlines(_ text: String) -> String {
        var out = ""
        var previousWasSpace = false
        for ch in text {
            if ch.isNewline {
                previousWasSpace = false
                out.append(ch)
                continue
            }
            if ch.isWhitespace {
                if !previousWasSpace {
                    out.append(" ")
                    previousWasSpace = true
                }
                continue
            }
            previousWasSpace = false
            out.append(ch)
        }
        return out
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

    private static func resolveUserRequestClose(in text: String, innerStart: String.Index) -> Range<String.Index>? {
        userRequestCloseRange(in: text, innerStart: innerStart)
    }

    private static func userRequestCloseAmbiguous(in text: String, innerStart: String.Index) -> Bool {
        let valid = validUserRequestCloseRanges(in: text, innerStart: innerStart)
        return valid.count > 1 && userRequestCloseRange(in: text, innerStart: innerStart) == nil
    }

    private static func countValidUserRequestCloses(in text: String, innerStart: String.Index) -> Int {
        validUserRequestCloseRanges(in: text, innerStart: innerStart).count
    }

    private static func validUserRequestCloseRanges(
        in text: String,
        innerStart: String.Index
    ) -> [Range<String.Index>] {
        let token = "</user_request>"
        var search = innerStart
        var valid: [Range<String.Index>] = []
        while search < text.endIndex {
            search = skipHTMLComments(in: text, from: search)
            if search >= text.endIndex { break }
            guard let range = text.range(
                of: token,
                options: [.caseInsensitive],
                range: search..<text.endIndex
            ) else {
                break
            }
            if !rangeOverlapsHTMLComment(text, range: range),
               hasCleanTrailingBoundary(text, after: range.upperBound) {
                valid.append(range)
            }
            search = range.upperBound
        }
        return valid
    }

    private static func userRequestCloseRange(in text: String, innerStart: String.Index) -> Range<String.Index>? {
        let valid = validUserRequestCloseRanges(in: text, innerStart: innerStart)
        let plausible = valid.filter { close in
            trailingAllowsUserRequestClose(String(text[close.upperBound...]))
        }
        if plausible.count >= 2 { return nil }
        if let onlyPlausible = plausible.first {
            if valid.count == 1 || onlyPlausible.lowerBound == valid[0].lowerBound {
                return onlyPlausible
            }
            let afterFirstValid = String(text[valid[0].upperBound...])
            let trimmed = afterFirstValid.drop(while: \.isWhitespace)
            if trimmed.lowercased().hasPrefix("</user_request>") {
                return onlyPlausible
            }
            return nil
        }
        if valid.count == 1 { return valid[0] }
        return nil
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

    private static func trailingAllowsUserRequestClose(_ trailing: String) -> Bool {
        var index = trailing.startIndex
        while index < trailing.endIndex {
            index = skipWhitespace(in: trailing, from: index)
            if index >= trailing.endIndex { return true }
            if trailing[index...].lowercased().hasPrefix("</") {
                return false
            }
            if trailing[index] != "<" {
                index = trailing.index(after: index)
                continue
            }
            if trailing[index...].hasPrefix("<!--") {
                index = skipHTMLComments(in: trailing, from: index)
                continue
            }
            guard isAtCleanOpeningBoundary(in: trailing, before: index),
                  let tagName = readTagName(in: trailing, from: index),
                  let blockEnd = closingTagEnd(
                    in: trailing,
                    tag: tagName,
                    searchFrom: index,
                    requireCleanCloseSuffix: true
                  ) else {
                return false
            }
            index = blockEnd
        }
        return true
    }

    private static func skipHTMLComments(in text: String, from index: String.Index) -> String.Index {
        var cursor = index
        while cursor < text.endIndex {
            cursor = skipWhitespace(in: text, from: cursor)
            if cursor >= text.endIndex { break }
            guard text[cursor...].hasPrefix("<!--") else { break }
            guard let end = text.range(of: "-->", range: cursor..<text.endIndex) else {
                return text.endIndex
            }
            cursor = end.upperBound
        }
        return cursor
    }

    private static func rangeOverlapsHTMLComment(_ text: String, range: Range<String.Index>) -> Bool {
        var cursor = text.startIndex
        while cursor < text.endIndex {
            guard let open = text.range(of: "<!--", range: cursor..<text.endIndex) else { break }
            guard let close = text.range(of: "-->", range: open.upperBound..<text.endIndex) else { break }
            if range.lowerBound < close.upperBound && range.upperBound > open.lowerBound {
                return true
            }
            cursor = close.upperBound
        }
        return false
    }
}
