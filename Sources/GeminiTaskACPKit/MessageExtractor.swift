import ApplicationServices
import CoreGraphics
import Foundation

enum DraftSegment: Equatable {
    case text(String)
    case code(description: String, language: String, body: String)
}

struct StreamSample: Equatable {
    var text: String
    var stopVisible: Bool
    var byteSize: Int
    var now: TimeInterval
}

struct StreamUpdate: Equatable {
    var delta: String
    var emitted: String
    var authoritative: String
    var finished: Bool
    var ignoredGlitch: Bool
}

/// Prefix diffs for the last assistant row.
/// An empty read or a short truncation keeps the previous text.
/// A mild tail reorder (long common prefix, at most 16 characters of drift)
/// does not append a broken delta.
/// The turn is finished once `stop_button` is gone and both the text and `ZBYTESIZE`
/// stay unchanged for `settle` (500ms).
/// One Gemini thought line at a time. A replacement is appended on its own line
/// so an in-place step change is not dropped the way an answer prefix-diff would drop it.
struct ThoughtStream: Equatable {
    private(set) var history = ""
    private var lastStep = ""

    mutating func push(_ current: String) -> String {
        let step = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if step.isEmpty || step == lastStep { return "" }
        if !lastStep.isEmpty && step.hasPrefix(lastStep) {
            let delta = String(step.dropFirst(lastStep.count))
            history += delta
            lastStep = step
            return delta
        }
        let delta = history.isEmpty ? step : "\n" + step
        history += delta
        lastStep = step
        return delta
    }
}

/// After `stop_button` disappears, hold the turn while the answer row is still empty
/// so a late-rendered reply is not closed out as thoughts only.
struct TurnEndGate: Equatable {
    var emptyWait: TimeInterval
    private var emptySince: TimeInterval = -1

    init(emptyWait: TimeInterval = 4) {
        self.emptyWait = emptyWait
    }

    mutating func holdingForAnswer(stopVisible: Bool, answerEmpty: Bool, now: TimeInterval) -> Bool {
        if stopVisible || !answerEmpty {
            emptySince = -1
            return false
        }
        if emptySince < 0 { emptySince = now }
        return now - emptySince < emptyWait
    }
}

struct StreamingDiffEngine: Equatable {
    private(set) var emitted = ""
    private(set) var authoritative = ""
    private var calmSince: TimeInterval = -1
    private var byteSize = Int.min

    mutating func push(_ sample: StreamSample, settle: TimeInterval = 0.5) -> StreamUpdate {
        // Gemini paints "Thinking it through" in the assistant row before the answer
        // replaces it. That status is not a prefix of the answer, so emitting it
        // would stick, and treating the replacement as an AX glitch would end the turn early.
        let text = Self.isPlaceholder(sample.text) ? "" : sample.text
        let decision = Self.delta(emitted: emitted, current: text)
        var changed = false
        if decision.glitch {
            // Transient AX miss. Leave the timer alone when we already have text.
        } else if decision.emitted != emitted || decision.authoritative != authoritative {
            emitted = decision.emitted
            authoritative = decision.authoritative
            changed = true
        }
        var byteChanged = false
        if sample.byteSize != byteSize {
            byteSize = sample.byteSize
            byteChanged = true
        }
        if sample.stopVisible || changed || byteChanged {
            calmSince = -1
        } else if calmSince < 0 {
            calmSince = sample.now
        }
        let finished = !sample.stopVisible
            && !authoritative.isEmpty
            && calmSince >= 0
            && sample.now - calmSince >= settle
        return StreamUpdate(
            delta: decision.glitch ? "" : decision.delta,
            emitted: emitted,
            authoritative: authoritative,
            finished: finished,
            ignoredGlitch: decision.glitch
        )
    }

    static func isPlaceholder(_ text: String) -> Bool {
        let trimmed = text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".。…"))
            .lowercased()
        let placeholders: Set<String> = [
            "thinking it through",
            "thinking",
            "思考中",
            "正在思考",
            "正在输入",
        ]
        return placeholders.contains(trimmed)
    }

    static func delta(emitted: String, current: String) -> (delta: String, emitted: String, authoritative: String, glitch: Bool) {
        if current.isEmpty && !emitted.isEmpty {
            return ("", emitted, emitted, true)
        }
        if current.hasPrefix(emitted) {
            return (String(current.dropFirst(emitted.count)), current, current, false)
        }
        if !current.isEmpty && emitted.hasPrefix(current) {
            return ("", emitted, emitted, true)
        }
        let shared = commonPrefixCount(emitted, current)
        if shared >= 8 && emitted.count - shared <= 16 {
            return ("", emitted, current, false)
        }
        return ("", emitted, emitted, true)
    }

    private static func commonPrefixCount(_ lhs: String, _ rhs: String) -> Int {
        var count = 0
        for (left, right) in zip(lhs, rhs) {
            if left != right { break }
            count += 1
        }
        return count
    }
}

struct ExtractedTurn: Equatable {
    var thoughtText: String
    var answerText: String
    var hasCopyResponse: Bool
    var hasStopButton: Bool
}

enum MessageExtractor {
    static func render(_ segments: [DraftSegment]) -> String {
        var parts: [String] = []
        for segment in segments {
            switch segment {
            case .text(let value):
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { parts.append(trimmed) }
            case .code(let description, let language, let body):
                let fenced = fence(description: description, language: language, body: body)
                if !fenced.isEmpty { parts.append(fenced) }
            }
        }
        return parts.joined(separator: "\n\n")
    }

    /// Prefer a balanced fenced description from the code button.
    /// Otherwise wrap the code-widget body and language label ourselves.
    static func fence(description: String, language: String, body: String) -> String {
        let described = description.trimmingCharacters(in: .whitespacesAndNewlines)
        if fenceClosed(described) { return described }
        let lang = language.trimmingCharacters(in: .whitespacesAndNewlines)
        var code = body.trimmingCharacters(in: .newlines)
        if code.isEmpty {
            code = described.replacingOccurrences(of: "```", with: "").trimmingCharacters(in: .newlines)
        }
        if code.isEmpty && lang.isEmpty { return "" }
        return "```\(lang)\n\(code)\n```"
    }

    static func fenceClosed(_ text: String) -> Bool {
        let markers = text.components(separatedBy: "```").count - 1
        return markers >= 2 && markers % 2 == 0
    }

    /// The latest assistant row is the lowest one with `Copy response`.
    /// Its collapsed fold button is the thought summary. The sibling group's
    /// `AXDescription` is the markdown answer. The disclaimer row underneath is ignored.
    static func extract(in window: AXUIElement) -> ExtractedTurn {
        let content = GeminiAX.contentContainer(in: window) ?? window
        var rows: [AXUIElement] = []
        collectRows(content, depth: 0, into: &rows)
        let parsed = rows.map { row -> (y: CGFloat, part: RowPart) in
            (axFrame(row)?.minY ?? 0, parse(row))
        }
        let copies = parsed.filter(\.part.hasCopyResponse)
        let pool = (copies.isEmpty ? parsed : copies).filter { item in
            let text = item.part.thoughtText + item.part.answerText
            return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isDisclaimer(text)
        }
        let chosen = pool.max { lhs, rhs in lhs.y < rhs.y }?.part
        return ExtractedTurn(
            thoughtText: chosen?.thoughtText ?? "",
            answerText: chosen?.answerText ?? "",
            hasCopyResponse: chosen?.hasCopyResponse ?? false,
            hasStopButton: containsStop(window, depth: 0)
        )
    }

    static func lastAssistantMarkdown(in window: AXUIElement) -> String {
        extract(in: window).answerText
    }

    static func isProgressLine(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.contains("\n") { return false }
        let folded = trimmed.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".。…"))
        if folded == "thinking it through" || folded == "thinking" || folded == "思考中" || folded == "正在思考" {
            return true
        }
        if folded.hasPrefix("listing ") || folded.hasPrefix("列出") { return true }
        if trimmed.hasSuffix("...") || trimmed.hasSuffix("…") || trimmed.hasSuffix("character.") { return true }
        return false
    }

    /// A one-line fold summary such as "Sent the requested pong character." sits above the reply.
    static func splitFoldHeader(_ text: String) -> (header: String, body: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.components(separatedBy: "\n\n").map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
        guard parts.count >= 2 else { return ("", trimmed) }
        let head = parts[0]
        guard !head.contains("\n"), head.count <= 140 else { return ("", trimmed) }
        if head.hasPrefix("#") || head.hasPrefix("*") || head.hasPrefix("-") || head.hasPrefix("|") {
            return ("", trimmed)
        }
        let folded = head.lowercased()
        let summary = isProgressLine(head) || folded.hasSuffix("character.") || folded.hasSuffix("as requested.")
        guard summary else { return ("", trimmed) }
        return (head, parts.dropFirst().joined(separator: "\n\n"))
    }

    static func isDisclaimer(_ text: String) -> Bool {
        let folded = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return folded.contains("can make mistakes") || folded.contains("可能会出错") || folded.contains("可能会犯错")
    }

    static func segments(in row: AXUIElement) -> [DraftSegment] {
        var output: [DraftSegment] = []
        walk(row, into: &output)
        return output
    }

    private struct RowPart {
        var thoughtText = ""
        var answerText = ""
        var hasCopyResponse = false
    }

    private static func parse(_ row: AXUIElement) -> RowPart {
        var draft = RowDraft()
        read(row, into: &draft)
        var thoughts = draft.thoughts
        var answer = draft.body
        if answer.isEmpty {
            answer = render(draft.segments)
        } else if !draft.segments.isEmpty && !answer.contains("```") {
            let extra = render(draft.segments)
            if !extra.isEmpty { answer += "\n\n" + extra }
        }
        if let header = thoughts.first {
            answer = stripParagraph(answer, equalTo: header)
        }
        let split = splitFoldHeader(answer)
        if !split.header.isEmpty {
            thoughts.append(split.header)
            answer = split.body
        }
        if !draft.hasCopy && isProgressOnly(answer) {
            if !answer.isEmpty { thoughts.append(answer) }
            answer = ""
        }
        return RowPart(
            thoughtText: thoughts.joined(separator: "\n"),
            answerText: answer.trimmingCharacters(in: .whitespacesAndNewlines),
            hasCopyResponse: draft.hasCopy
        )
    }

    private struct RowDraft {
        var thoughts: [String] = []
        var body = ""
        var segments: [DraftSegment] = []
        var hasCopy = false
        var tookBody = false
    }

    private static func read(_ element: AXUIElement, into draft: inout RowDraft) {
        let role = axString(element, kAXRoleAttribute)
        let identifier = axString(element, "AXIdentifier")
        if role == "AXMenu" || role == "AXMenuBar" || role == "AXOutline" { return }
        if role != "AXButton" && identifier.contains("code-widget") {
            draft.segments.append(codeSegment(in: element))
            return
        }
        if role == "AXButton" {
            noteButton(element, identifier: identifier, into: &draft)
            return
        }
        let description = axString(element, kAXDescriptionAttribute)
        if !draft.tookBody && looksLikeAnswer(description) {
            draft.body = description.trimmingCharacters(in: .whitespacesAndNewlines)
            draft.tookBody = true
            if description.contains("```") || !containsCodeWidget(element, depth: 0) {
                return
            }
        }
        let children = axChildren(element)
        let textRoles: Set<String> = ["AXStaticText", "AXHeading", "AXTextField", "AXTextArea"]
        if !draft.tookBody && textRoles.contains(role) {
            let nested = children.contains { textRoles.contains(axString($0, kAXRoleAttribute)) }
            if !nested {
                let value = axString(element, kAXValueAttribute)
                let text = (value.isEmpty ? description : value).trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty && !isDisclaimer(text) { draft.segments.append(.text(text)) }
            }
            if role == "AXStaticText" { return }
        }
        for child in children {
            read(child, into: &draft)
        }
    }

    private static func noteButton(_ element: AXUIElement, identifier: String, into draft: inout RowDraft) {
        let description = axString(element, kAXDescriptionAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
        let value = axString(element, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
        if identifier == "copy-button" || isCopyLabel(description) || isCopyLabel(axString(element, kAXTitleAttribute)) {
            draft.hasCopy = true
            return
        }
        if description.contains("```") || identifier.contains("code-widget") {
            draft.segments.append(.code(description: description, language: "", body: ""))
            return
        }
        if isToolbarLabel(description) || isToolbarLabel(identifier) { return }
        let folded = value.lowercased()
        if folded == "collapsed" || folded == "expanded" || value == "已折叠" || value == "已展开" || isProgressLine(description) {
            if !description.isEmpty { draft.thoughts.append(description) }
        }
    }

    private static func looksLikeAnswer(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count >= 80 { return true }
        if trimmed.contains("```") || trimmed.contains("\n###") || trimmed.contains("\n * ") || trimmed.contains("\n- ") {
            return true
        }
        return false
    }

    private static func isProgressOnly(_ text: String) -> Bool {
        isProgressLine(text)
    }

    private static func isCopyLabel(_ text: String) -> Bool {
        let folded = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return folded == "copy response" || folded == "copy" || folded == "复制" || folded == "复制回复"
    }

    private static func isToolbarLabel(_ text: String) -> Bool {
        let folded = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let labels = [
            "good response", "bad response", "regenerate", "more actions", "copy response",
            "thumb-up-unselected", "thumb-down-unselected", "重新生成", "更多",
        ]
        return labels.contains(folded)
    }

    private static func stripParagraph(_ text: String, equalTo header: String) -> String {
        let parts = text.components(separatedBy: "\n\n")
        guard let first = parts.first?.trimmingCharacters(in: .whitespacesAndNewlines), first == header else {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return parts.dropFirst().joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func containsCodeWidget(_ element: AXUIElement, depth: Int) -> Bool {
        if depth > 6 { return false }
        if axString(element, "AXIdentifier").contains("code-widget") { return true }
        for child in axChildren(element) {
            if containsCodeWidget(child, depth: depth + 1) { return true }
        }
        return false
    }

    private static func containsStop(_ element: AXUIElement, depth: Int) -> Bool {
        if depth > 22 { return false }
        if axString(element, "AXIdentifier") == "stop_button" { return true }
        let role = axString(element, kAXRoleAttribute)
        if role == "AXRow" || role == "AXMenu" || role == "AXMenuBar" || role == "AXOutline" { return false }
        for child in axChildren(element) {
            if containsStop(child, depth: depth + 1) { return true }
        }
        return false
    }

    private static func collectRows(_ element: AXUIElement, depth: Int, into rows: inout [AXUIElement]) {
        if depth > 30 { return }
        let role = axString(element, kAXRoleAttribute)
        if role == "AXRow" {
            rows.append(element)
            return
        }
        if role == "AXOutline" || role == "AXMenu" || role == "AXMenuBar" { return }
        for child in axChildren(element) {
            collectRows(child, depth: depth + 1, into: &rows)
        }
    }

    private static func walk(_ element: AXUIElement, into output: inout [DraftSegment]) {
        let role = axString(element, kAXRoleAttribute)
        let identifier = axString(element, "AXIdentifier")
        if role != "AXButton" && identifier.contains("code-widget") {
            output.append(codeSegment(in: element))
            return
        }
        if role == "AXButton" {
            let description = axString(element, kAXDescriptionAttribute)
            if description.contains("```") || identifier.contains("code-widget") {
                output.append(.code(description: description, language: "", body: ""))
            }
            return
        }
        let children = axChildren(element)
        let textRoles: Set<String> = ["AXStaticText", "AXHeading", "AXTextField", "AXTextArea"]
        if textRoles.contains(role) {
            let nested = children.contains { textRoles.contains(axString($0, kAXRoleAttribute)) }
            if !nested {
                let value = axString(element, kAXValueAttribute)
                let description = axString(element, kAXDescriptionAttribute)
                let text = value.isEmpty ? description : value
                if !text.isEmpty {
                    output.append(.text(text))
                }
            }
            if role == "AXStaticText" { return }
        }
        for child in children {
            walk(child, into: &output)
        }
    }

    private static func codeSegment(in root: AXUIElement) -> DraftSegment {
        var description = ""
        var language = ""
        var body: [String] = []
        collectCode(root, description: &description, language: &language, body: &body)
        return .code(description: description, language: language, body: body.joined(separator: "\n"))
    }

    private static func collectCode(
        _ element: AXUIElement,
        description: inout String,
        language: inout String,
        body: inout [String]
    ) {
        let role = axString(element, kAXRoleAttribute)
        let buttonDescription = axString(element, kAXDescriptionAttribute)
        if role == "AXButton" && buttonDescription.contains("```") && buttonDescription.count > description.count {
            description = buttonDescription
        }
        let value = axString(element, kAXValueAttribute)
        let text = value.isEmpty ? buttonDescription : value
        if role == "AXStaticText" || role == "AXHeading" || role == "AXTextField" {
            if language.isEmpty && isLanguageBadge(text) {
                language = text.trimmingCharacters(in: .whitespacesAndNewlines)
            } else if !text.isEmpty && !text.contains("```") && !isLanguageBadge(text) {
                body.append(text)
            }
            if role == "AXStaticText" { return }
        }
        for child in axChildren(element) {
            collectCode(child, description: &description, language: &language, body: &body)
        }
    }

    private static func isLanguageBadge(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.count <= 24 && !trimmed.contains("\n") && !trimmed.contains(" ")
    }
}
