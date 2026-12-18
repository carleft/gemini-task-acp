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
    var hasCopyResponse: Bool = false
}

struct StreamUpdate: Equatable {
    var delta: String
    var emitted: String
    var authoritative: String
    var finished: Bool
    var ignoredGlitch: Bool
    /// The visible body replaced the pushed text and the replacement was delivered.
    var reflowed: Bool = false
}

/// Prefix diffs for the last assistant row.
/// An empty read or a short truncation keeps the previous text.
/// A mild tail reorder (long common prefix, at most 16 characters of drift)
/// does not append a broken delta.
/// A non-prefix body that is unchanged for two polls, or that appears on the
/// final read, is delivered from the common prefix. A tiny overlap is separated
/// with a blank line so the final markdown is not dropped. One differing frame
/// holds finish until the next poll confirms or discards it.
/// The turn is finished once `stop_button` is gone and both the text and `ZBYTESIZE`
/// stay unchanged for `settle` (500ms).
struct ThoughtChunk: Equatable {
    var messageId: String
    var text: String
}

/// Deduplicates Gemini thought snapshots line by line so fold-header changes
/// never re-emit prior tool steps, while still preserving suffix streaming on
/// the current line and filtering repeated transient placeholders.
/// Each distinct thought step gets its own `messageId` so ACP clients such as
/// T3 Code render steps as separate reasoning rows instead of collapsing them
/// into one run-on preview block.
struct ThoughtStream: Equatable {
    private let idPrefix: String
    private(set) var history = ""
    private var previousLines: [String] = []
    private var lastEmittedLine = ""
    private var lastEmittedID = ""
    private var nextSequence = 0
    private var hasRealStep = false
    private var emittedPlaceholder = false

    init(idPrefix: String = "thought") {
        self.idPrefix = idPrefix
    }

    mutating func push(_ current: String) -> String {
        let before = history.count
        _ = pushChunks(current)
        return String(history.dropFirst(before))
    }

    mutating func pushChunks(_ current: String) -> [ThoughtChunk] {
        let lines = current
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if lines.isEmpty { return [] }

        let hasRealInSnapshot = lines.contains { !StreamingDiffEngine.isPlaceholder($0) }
        let priorLine = lastEmittedLine
        let priorID = lastEmittedID
        let lastStillPresent = lines.contains(priorLine)
        var extendedPrior = false
        var carried = previousLines
        previousLines = lines
        var chunks: [ThoughtChunk] = []

        for line in lines {
            if let index = carried.firstIndex(of: line) {
                carried.remove(at: index)
                continue
            }
            if StreamingDiffEngine.isPlaceholder(line) {
                if hasRealStep || hasRealInSnapshot || emittedPlaceholder { continue }
                emittedPlaceholder = true
            }

            // In-place growth: the old last line is gone from this snapshot and the
            // new line extends it. Match against the frame-start `priorLine` so a
            // simultaneous fold-header swap earlier in the same frame still reuses
            // the tail line's `messageId` instead of duplicating it.
            if !extendedPrior,
               !priorLine.isEmpty,
               !priorID.isEmpty,
               !lastStillPresent,
               !StreamingDiffEngine.isPlaceholder(priorLine),
               line.hasPrefix(priorLine) {
                let suffix = String(line.dropFirst(priorLine.count))
                if !suffix.isEmpty {
                    chunks.append(ThoughtChunk(messageId: priorID, text: suffix))
                    if chunks.count == 1 {
                        history += suffix
                    } else {
                        history += history.isEmpty ? line : "\n\n" + line
                    }
                }
                lastEmittedLine = line
                lastEmittedID = priorID
                extendedPrior = true
                hasRealStep = true
                continue
            }

            nextSequence += 1
            let messageId = "\(idPrefix)-\(nextSequence)"
            chunks.append(ThoughtChunk(messageId: messageId, text: line))
            history += history.isEmpty ? line : "\n\n" + line
            lastEmittedLine = line
            lastEmittedID = messageId
            if !StreamingDiffEngine.isPlaceholder(line) { hasRealStep = true }
        }
        return chunks
    }
}

/// After `stop_button` disappears, hold the turn while the answer row is still empty
/// so a late-rendered reply is not closed out as thoughts only.
struct TurnEndGate: Equatable {
    var emptyWait: TimeInterval
    private var emptySince: TimeInterval = -1

    init(emptyWait: TimeInterval = 6) {
        self.emptyWait = emptyWait
    }

    /// Waiting for a person, or an approval card, is never `end_turn`.
    mutating func ready(
        stopVisible: Bool,
        answerEmpty: Bool,
        waiting: Bool,
        approving: Bool,
        updateFinished: Bool,
        now: TimeInterval
    ) -> Bool {
        if waiting || approving { return false }
        if holdingForAnswer(stopVisible: stopVisible, answerEmpty: answerEmpty, now: now) {
            return false
        }
        if answerEmpty { return !stopVisible }
        return updateFinished && !stopVisible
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
    private var reflowCandidate = ""
    private var reflowStreak = 0

    /// `commitReflow` is the confirmation read before `end_turn`. A non-prefix body
    /// there is delivered immediately instead of waiting for a second identical poll.
    /// When `sample.hasCopyResponse` is true and `stopVisible` is false, Gemini has already
    /// rendered the finished toolbar, so `copySettle` (120ms) is used and late SQLite
    /// `ZBYTESIZE` flushes do not reset the calm timer.
    mutating func push(
        _ sample: StreamSample,
        settle: TimeInterval = 0.5,
        copySettle: TimeInterval = 0.12,
        commitReflow: Bool = false
    ) -> StreamUpdate {
        // Gemini paints "Thinking it through" in the assistant row before the answer
        // replaces it. That status is not a prefix of the answer, so emitting it
        // would stick, and treating the replacement as an AX glitch would end the turn early.
        let text = Self.isPlaceholder(sample.text) ? "" : sample.text
        let decision = Self.classify(
            emitted: emitted,
            current: text,
            candidate: reflowCandidate,
            streak: reflowStreak,
            force: commitReflow
        )
        reflowCandidate = decision.candidate
        reflowStreak = decision.streak
        var changed = false
        if decision.holding {
            calmSince = -1
        } else if decision.glitch {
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
        let fastCopy = sample.hasCopyResponse && !sample.stopVisible
        if !decision.holding {
            if fastCopy {
                if changed || calmSince < 0 {
                    calmSince = sample.now
                }
            } else if sample.stopVisible || changed || byteChanged {
                calmSince = -1
            } else if calmSince < 0 {
                calmSince = sample.now
            }
        }
        let effectiveSettle = fastCopy ? copySettle : settle
        let finished = !decision.holding
            && !sample.stopVisible
            && !authoritative.isEmpty
            && calmSince >= 0
            && sample.now - calmSince >= effectiveSettle
        return StreamUpdate(
            delta: decision.glitch ? "" : decision.delta,
            emitted: emitted,
            authoritative: authoritative,
            finished: finished,
            ignoredGlitch: decision.glitch,
            reflowed: decision.reflowed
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
            "figuring this out",
            "思考中",
            "正在思考",
            "正在深入思考",
            "正在输入",
        ]
        return placeholders.contains(trimmed)
    }

    private struct DiffChoice {
        var delta = ""
        var emitted = ""
        var authoritative = ""
        var glitch = false
        var reflowed = false
        var holding = false
        var candidate = ""
        var streak = 0
    }

    /// Empty reads and short rollbacks stay glitches. A non-prefix body is held for
    /// one poll, then appended. `force` is the last read before `end_turn`.
    private static func classify(
        emitted: String,
        current: String,
        candidate: String,
        streak: Int,
        force: Bool
    ) -> DiffChoice {
        if current.isEmpty && !emitted.isEmpty {
            return DiffChoice(emitted: emitted, authoritative: emitted, glitch: true)
        }
        if current.hasPrefix(emitted) {
            return DiffChoice(
                delta: String(current.dropFirst(emitted.count)),
                emitted: current,
                authoritative: current
            )
        }
        if emitted.hasPrefix(current) {
            return DiffChoice(emitted: emitted, authoritative: emitted, glitch: true)
        }
        let shared = commonPrefixCount(emitted, current)
        if shared >= 8 && emitted.count - shared <= 16 {
            return DiffChoice(emitted: emitted, authoritative: current)
        }
        let nextStreak = current == candidate ? streak + 1 : 1
        if nextStreak >= 2 || force {
            return DiffChoice(
                delta: reflowDelta(emitted: emitted, current: current, shared: shared),
                emitted: current,
                authoritative: current,
                reflowed: true
            )
        }
        return DiffChoice(
            emitted: emitted,
            authoritative: emitted,
            glitch: true,
            holding: true,
            candidate: current,
            streak: nextStreak
        )
    }

    /// Shared head: send only the unsent tail. Almost no overlap: keep the previous
    /// chunk and append the whole final body after a blank line.
    private static func reflowDelta(emitted: String, current: String, shared: Int) -> String {
        if shared < 8 {
            return emitted.isEmpty ? current : "\n\n" + current
        }
        return String(current.dropFirst(shared))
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
    var waitingForInput: Bool = false
}

struct MessageSnapshot: Equatable {
    var turn: ExtractedTurn
    var rowCount: Int
    /// Rows in this tree whose extract saw `Copy response`.
    var copyRowCount: Int
    /// Tool approval card discovered inside the parsed tail rows.
    var approval: ApprovalRequest? = nil
}

struct LiveMessageSnapshot {
    var snapshot: MessageSnapshot
    var latestRowElement: AXUIElement?
    var tailRowElements: [AXUIElement]
    var parsedRowCount: Int
}

/// One accessibility node, so card and thought parsing can be tested without Gemini.
struct MessageNode: Equatable {
    var role: String = ""
    var identifier: String = ""
    var title: String = ""
    var description: String = ""
    var value: String = ""
    /// Left edge of `AXFrame`, in points. Nil when the frame could not be read.
    var minX: CGFloat? = nil
    /// Top edge of `AXFrame`, in points. Nil when the frame could not be read.
    var minY: CGFloat? = nil
    /// Width of `AXFrame`, in points.
    var width: CGFloat? = nil
    /// Normalized `AXForegroundColor` alpha (0...1). Nil when the text has no color.
    var foregroundAlpha: Double? = nil
    var children: [MessageNode] = []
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

    /// Accessibility `minY` grows downward, so the newest assistant row is the
    /// greatest `minY` among rows that have `Copy response`. Picking the smallest
    /// `minY` would replay the first reply of a long chat.
    /// An expanded fold button's following sibling group is the thought region.
    /// A collapsed button leaves that group alone: the steps are not in the tree,
    /// and the next group may be the reply. Text that is still translucent or
    /// indented relative to the content column is a thought too, so a streaming
    /// frame can be split before the button exists. The answer prefers the static
    /// text's `AXDescription`, which keeps Markdown. Permission-card copy never
    /// becomes the answer.
    static func extract(in window: AXUIElement) -> ExtractedTurn {
        snapshot(in: window).turn
    }

    static func snapshot(in window: AXUIElement) -> MessageSnapshot {
        liveTailSnapshot(in: window, content: nil, tailLimit: Int.max, checkStop: true).snapshot
    }

    static func liveTailSnapshot(
        in window: AXUIElement,
        content: AXUIElement? = nil,
        tailLimit: Int = 4,
        checkStop: Bool = false,
        ignoredPrompts: [String] = []
    ) -> LiveMessageSnapshot {
        let root = content ?? GeminiAX.contentContainer(in: window) ?? window
        var rows: [AXUIElement] = []
        collectRows(root, depth: 0, into: &rows)

        let selectedIndices: [Int]
        var precomputedYs: [Int: CGFloat] = [:]
        if rows.count <= tailLimit {
            selectedIndices = Array(rows.indices)
        } else {
            let ys = rows.map { axPositionY($0) }
            selectedIndices = tailIndices(ys: ys, limit: tailLimit)
            for idx in selectedIndices {
                if let y = ys[idx] { precomputedYs[idx] = y }
            }
        }

        var parsed: [(y: CGFloat, part: ExtractedTurn, row: AXUIElement, approval: ApprovalRequest?)] = []
        parsed.reserveCapacity(selectedIndices.count)
        var tailElements: [AXUIElement] = []
        tailElements.reserveCapacity(selectedIndices.count)

        for idx in selectedIndices {
            let row = rows[idx]
            tailElements.append(row)
            let tree = node(from: row)
            let y = precomputedYs[idx] ?? tree.minY ?? CGFloat(idx)
            let part = extract(tree, stopVisible: false)
            let approval = extractApproval(from: tree)
            parsed.append((y: y, part: part, row: row, approval: approval))
        }

        let chosenEntry = latestAssistantEntry(parsed, ignoredPrompts: ignoredPrompts)
        var chosen = chosenEntry?.part ?? ExtractedTurn(
            thoughtText: "",
            answerText: "",
            hasCopyResponse: false,
            hasStopButton: false
        )
        if checkStop {
            chosen.hasStopButton = containsStop(window, depth: 0)
        }
        chosen.waitingForInput = chosen.waitingForInput || parsed.contains { $0.part.waitingForInput }
        let copyRowCount = parsed.filter(\.part.hasCopyResponse).count
        let approval = parsed
            .compactMap { entry -> (y: CGFloat, request: ApprovalRequest)? in
                guard let req = entry.approval else { return nil }
                return (entry.y, req)
            }
            .max { $0.y < $1.y }?
            .request
        return LiveMessageSnapshot(
            snapshot: MessageSnapshot(
                turn: chosen,
                rowCount: rows.count,
                copyRowCount: copyRowCount,
                approval: approval
            ),
            latestRowElement: chosenEntry?.row,
            tailRowElements: tailElements,
            parsedRowCount: selectedIndices.count
        )
    }

    /// Pick up to `limit` indices with the greatest visual `minY`, preserving visual order.
    /// Maps each element to a deterministic `(roundedY, index)` key so `sorted(by:)` obeys
    /// strict weak ordering even with `nil` coordinates or fractional jitter.
    static func tailIndices(ys: [CGFloat?], limit: Int) -> [Int] {
        guard limit > 0, !ys.isEmpty else { return [] }
        if ys.count <= limit { return Array(ys.indices) }
        let ranked = ys.indices.sorted { lhs, rhs in
            let lY = ys[lhs].flatMap { $0.isFinite ? Int($0.rounded()) : nil } ?? Int.min
            let rY = ys[rhs].flatMap { $0.isFinite ? Int($0.rounded()) : nil } ?? Int.min
            return (lY, lhs) < (rY, rhs)
        }
        return Array(ranked.suffix(limit))
    }

    /// `1.0` is the bottom of the message list. A missing value still needs a pull
    /// because a long chat can leave the newest row out of the loaded tree.
    static func contentNeedsTailScroll(_ value: Double?) -> Bool {
        guard let value else { return true }
        return value < 0.98
    }

    static func latestAssistant(
        _ parsed: [(y: CGFloat, part: ExtractedTurn)],
        ignoredPrompts: [String] = []
    ) -> ExtractedTurn {
        let candidates = parsed.filter { item in
            let text = item.part.thoughtText + item.part.answerText
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !isDisclaimer(text) else {
                return false
            }
            return !isUserPrompt(item.part, ignoredPrompts: ignoredPrompts)
        }
        let copies = candidates.filter(\.part.hasCopyResponse)
        if let newestCopy = copies.max(by: { $0.y < $1.y }) {
            let newerThinking = candidates.filter {
                !$0.part.hasCopyResponse && $0.y > newestCopy.y && !$0.part.thoughtText.isEmpty
            }
            if let active = newerThinking.max(by: { $0.y < $1.y }) {
                return active.part
            }
            return newestCopy.part
        }
        return candidates.max { lhs, rhs in lhs.y < rhs.y }?.part ?? ExtractedTurn(
            thoughtText: "",
            answerText: "",
            hasCopyResponse: false,
            hasStopButton: false
        )
    }

    private static func latestAssistantEntry(
        _ parsed: [(y: CGFloat, part: ExtractedTurn, row: AXUIElement, approval: ApprovalRequest?)],
        ignoredPrompts: [String] = []
    ) -> (y: CGFloat, part: ExtractedTurn, row: AXUIElement, approval: ApprovalRequest?)? {
        let candidates = parsed.filter { item in
            let text = item.part.thoughtText + item.part.answerText
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !isDisclaimer(text) else {
                return false
            }
            return !isUserPrompt(item.part, ignoredPrompts: ignoredPrompts)
        }
        let copies = candidates.filter(\.part.hasCopyResponse)
        if let newestCopy = copies.max(by: { $0.y < $1.y }) {
            let newerThinking = candidates.filter {
                !$0.part.hasCopyResponse && $0.y > newestCopy.y && !$0.part.thoughtText.isEmpty
            }
            if let active = newerThinking.max(by: { $0.y < $1.y }) {
                return active
            }
            return newestCopy
        }
        return candidates.max { lhs, rhs in lhs.y < rhs.y }
    }

    /// User prompt rows never carry `Copy response` or thought steps. When a long
    /// prompt pushes the prior assistant row out of the virtualized tail, exclude
    /// the user row so it can never be emitted as the assistant reply.
    static func isUserPrompt(_ part: ExtractedTurn, ignoredPrompts: [String]) -> Bool {
        if part.hasCopyResponse || !part.thoughtText.isEmpty { return false }
        let answer = part.answerText.trimmingCharacters(in: .whitespacesAndNewlines)
        if answer.isEmpty { return false }
        if isPromptEnvelope(answer) { return true }
        return ignoredPrompts.contains { matchesSubmittedPrompt(answer, prompt: $0) }
    }

    static func isPromptEnvelope(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("[Working Directory:")
            || trimmed.hasPrefix("<t3_code_instructions>")
            || trimmed.hasPrefix("<user_request>") {
            return true
        }
        if trimmed.contains("<t3_code_instructions>") && trimmed.contains("</t3_code_instructions>") {
            return true
        }
        if trimmed.contains("<pull_request_linking>") && trimmed.contains("</pull_request_linking>") {
            return true
        }
        if trimmed.contains("<t3_context ") && trimmed.contains("</t3_context>") {
            return true
        }
        return false
    }

    static func matchesSubmittedPrompt(_ candidate: String, prompt: String) -> Bool {
        let rawCandidate = normalizePromptText(candidate, stripAngleTags: false)
        let rawPrompt = normalizePromptText(prompt, stripAngleTags: false)
        guard !rawCandidate.isEmpty, !rawPrompt.isEmpty else { return false }
        if rawCandidate == rawPrompt { return true }
        let normCandidate = normalizePromptText(candidate, stripAngleTags: true)
        let normPrompt = normalizePromptText(prompt, stripAngleTags: true)
        guard !normCandidate.isEmpty, !normPrompt.isEmpty else { return false }
        if normCandidate == normPrompt { return true }
        if normCandidate.count >= 24 && (normPrompt.contains(normCandidate) || normCandidate.contains(normPrompt)) {
            return true
        }
        if normCandidate.count >= 40 && normPrompt.count >= 40 {
            var shared = 0
            for (lhs, rhs) in zip(normCandidate, normPrompt) {
                if lhs != rhs { break }
                shared += 1
                if shared >= 40 { return true }
            }
        }
        return false
    }

    private static func normalizePromptText(_ text: String, stripAngleTags: Bool) -> String {
        var working = text
        if stripAngleTags {
            working = stripShortAngleTags(working)
        }
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(working.unicodeScalars.count)
        var lastWasSpace = true
        for scalar in working.lowercased().unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                if !lastWasSpace {
                    scalars.append(" ")
                    lastWasSpace = true
                }
                continue
            }
            switch scalar {
            case "#", "*", "`", "_", "~", ">", "•", "-":
                if !lastWasSpace {
                    scalars.append(" ")
                    lastWasSpace = true
                }
            default:
                scalars.append(scalar)
                lastWasSpace = false
            }
        }
        var normalized = String(scalars)
        if normalized.hasSuffix(" ") {
            normalized.removeLast()
        }
        return normalized
    }

    private static func stripShortAngleTags(_ text: String) -> String {
        guard text.contains("<") else { return text }
        var output = ""
        output.reserveCapacity(text.count)
        var index = text.startIndex
        while index < text.endIndex {
            if text[index] == "<" {
                var cursor = text.index(after: index)
                var length = 0
                var closed: String.Index?
                while cursor < text.endIndex && length < 64 {
                    let ch = text[cursor]
                    if ch == ">" {
                        closed = cursor
                        break
                    }
                    if ch == "\n" || ch == "\r" || ch == "<" {
                        break
                    }
                    cursor = text.index(after: cursor)
                    length += 1
                }
                if let end = closed, length > 0 {
                    output.append(" ")
                    index = text.index(after: end)
                    continue
                }
            }
            output.append(text[index])
            index = text.index(after: index)
        }
        return output
    }

    static func extractApproval(from node: MessageNode) -> ApprovalRequest? {
        var cards: [ApprovalRequest] = []
        func visit(_ item: MessageNode) -> Bool {
            if item.role == "AXMenu" || item.role == "AXMenuBar" || item.role == "AXOutline" { return false }
            var nested = false
            for child in item.children {
                if visit(child) { nested = true }
            }
            if nested { return true }
            if isPermissionCard(item), let request = ToolConfirmation.parseApproval(cardSummary(item)) {
                cards.append(request)
                return true
            }
            return false
        }
        _ = visit(node)
        return cards.last
    }

    /// SwiftUI leaves `U+FFFC` where an inline icon was. Drop the placeholder and the
    /// padding spaces that belonged to it. Other spacing, including code and tables, stays.
    static func sanitizeText(_ text: String) -> String {
        guard text.contains("\u{FFFC}") else { return text }
        var result = ""
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            if character != "\u{FFFC}" {
                result.append(character)
                index = text.index(after: index)
                continue
            }
            while let last = result.last, last == " " || last == "\t" {
                result.removeLast()
            }
            var next = text.index(after: index)
            while next < text.endIndex, text[next] == " " || text[next] == "\t" {
                next = text.index(after: next)
            }
            let left = result.last
            let right: Character? = next < text.endIndex ? text[next] : nil
            let leftSolid = left.map { $0 != "\n" && $0 != "\r" } ?? false
            let rightSolid = right.map { $0 != "\n" && $0 != "\r" } ?? false
            if leftSolid && rightSolid {
                result.append(" ")
            }
            index = next
        }
        return result
    }

    static func node(from element: AXUIElement, depth: Int = 0, skipAlpha: Bool = false) -> MessageNode {
        guard let values = axNodeValues(element) else {
            return MessageNode()
        }
        let role = values.role
        var node = MessageNode(
            role: role,
            identifier: values.identifier,
            title: values.title,
            description: values.description,
            value: values.value
        )
        if let frame = values.frame {
            node.minX = frame.minX
            node.minY = frame.minY
            node.width = frame.width
        }
        // Only query parameterized foreground alpha on non-empty static text / heading leaves.
        if !skipAlpha && (role == "AXStaticText" || role == "AXHeading") {
            let hasText = !values.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !values.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if hasText {
                node.foregroundAlpha = axForegroundAlpha(element)
            }
        }
        if depth >= 14 || role == "AXMenu" || role == "AXMenuBar" || role == "AXOutline" {
            return node
        }
        let childSkipAlpha = skipAlpha || role == "AXButton" || values.identifier.contains("code-widget")
        node.children = values.children.map { Self.node(from: $0, depth: depth + 1, skipAlpha: childSkipAlpha) }
        return node
    }

    static func extract(_ node: MessageNode, stopVisible: Bool) -> ExtractedTurn {
        var draft = RowDraft()
        read(node, into: &draft, geometry: replyGeometry(node))
        var thoughts = draft.thoughts
        var answer = draft.body
        if answer.isEmpty {
            answer = draft.fallback.joined(separator: "\n\n")
        }
        if !draft.segments.isEmpty && !answer.contains("```") {
            let extra = render(draft.segments)
            if !extra.isEmpty {
                answer = answer.isEmpty ? extra : answer + "\n\n" + extra
            }
        }
        if let header = thoughts.first {
            answer = stripParagraph(answer, equalTo: header)
        }
        let split = splitFoldHeader(answer)
        if !split.header.isEmpty {
            thoughts.append(split.header)
            answer = split.body
        }
        thoughts = thoughts.map { sanitizeText($0) }
        answer = sanitizeText(answer)
        var waiting = draft.waiting
        let progressLeak = !draft.bodyFromAppearance && isProgressLine(answer)
        if isCardText(answer) || progressLeak || GeminiUICatalog.isNoise(answer) {
            if !answer.isEmpty && !GeminiUICatalog.isNoise(answer) { thoughts.append(answer) }
            answer = ""
        }
        if GeminiUICatalog.isWaiting(answer) {
            waiting = true
            answer = ""
        }
        return ExtractedTurn(
            thoughtText: thoughts.joined(separator: "\n"),
            answerText: answer.trimmingCharacters(in: .whitespacesAndNewlines),
            hasCopyResponse: draft.hasCopy,
            hasStopButton: stopVisible,
            waitingForInput: waiting
        )
    }

    static func lastAssistantMarkdown(in window: AXUIElement) -> String {
        extract(in: window).answerText
    }

    static func isProgressLine(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.contains("\n") || trimmed.count > 180 { return false }
        let folded = trimmed.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".。…"))
        if trimmed.contains("：") || trimmed.contains(": ") || trimmed.contains("、") || trimmed.contains("**") {
            return false
        }
        if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("#") { return false }
        let statuses: Set<String> = [
            "thinking it through", "thinking", "思考中", "正在思考", "正在深入思考", "思考",
            "figuring this out", "working on it", "getting it done", "正在处理", "正在处理中",
        ]
        if statuses.contains(folded) { return true }
        let english = [
            "listing ", "locating ", "checking ", "looking ", "searching ", "connecting ",
            "opening ", "reading ", "trying ", "reviewing ", "inspecting ", "scanning ",
            "preparing ", "working ",
        ]
        if english.contains(where: { folded.hasPrefix($0) }) { return true }
        let chinese = ["列出", "查找", "正在", "连接", "搜索", "读取", "打开", "尝试", "查看", "检查", "定位", "扫描"]
        if chinese.contains(where: { trimmed.hasPrefix($0) }) { return true }
        if trimmed.hasSuffix("...") || trimmed.hasSuffix("…") || trimmed.hasSuffix("character.") { return true }
        return false
    }

    /// Short permission-card copy. A long reply that merely mentions access stays an answer.
    static func isCardText(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.count > 500 || trimmed.contains("```") { return false }
        if trimmed.contains("\n- ") || trimmed.contains("\n#") || trimmed.contains("\n * ") { return false }
        return ToolConfirmation.parseApproval(trimmed) != nil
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
        GeminiUICatalog.isDisclaimer(text)
    }

    static func segments(in row: AXUIElement) -> [DraftSegment] {
        var output: [DraftSegment] = []
        walk(node(from: row), into: &output)
        return output
    }

    private struct RowDraft {
        var thoughts: [String] = []
        var body = ""
        var fallback: [String] = []
        var segments: [DraftSegment] = []
        var hasCopy = false
        var waiting = false
        /// The body came from a node that had a frame or a foreground alpha.
        var bodyFromAppearance = false
    }

    /// Baseline for one assistant row. `baseX` prefers the thought-fold button.
    /// `baseWidth` is the row width, so indent is a fraction of the container
    /// rather than a hardcoded point size.
    private struct ReplyGeometry {
        var baseX: CGFloat?
        var baseWidth: CGFloat?
    }

    private static func read(_ node: MessageNode, into draft: inout RowDraft, geometry: ReplyGeometry) {
        let role = node.role
        if role == "AXMenu" || role == "AXMenuBar" || role == "AXOutline" { return }
        if isPermissionCard(node) {
            appendThought(cardSummary(node), into: &draft)
            return
        }
        if isStepContainer(node) {
            for line in staticLines(node) {
                if GeminiUICatalog.isWaiting(line) {
                    draft.waiting = true
                } else {
                    appendThought(line, into: &draft)
                }
            }
            return
        }
        if role == "AXButton" {
            noteButton(node, into: &draft)
            return
        }
        if role != "AXButton" && node.identifier.contains("code-widget") {
            draft.segments.append(codeSegment(node))
            return
        }
        let description = node.description.trimmingCharacters(in: .whitespacesAndNewlines)
        if role == "AXGroup" && qualifiesAsAnswer(description) && description.count > draft.body.count {
            draft.body = description
            if !lacksAppearance(node) { draft.bodyFromAppearance = true }
        }
        if role == "AXGroup" && lacksAppearance(node) && isProgressLine(description) {
            appendThought(description, into: &draft)
        }
        if role == "AXTextArea" {
            let value = node.value.trimmingCharacters(in: .whitespacesAndNewlines)
            let text = value.isEmpty ? description : value
            noteProse(text, into: &draft, preferBody: true, legacyProgress: lacksAppearance(node))
        }
        if role == "AXStaticText" || role == "AXHeading" {
            noteLeaf(node, into: &draft, geometry: geometry)
            if role == "AXStaticText" { return }
        }
        var index = 0
        while index < node.children.count {
            let child = node.children[index]
            // Collapsed steps are not in the tree. The next sibling group is often
            // the reply, so only an expanded fold absorbs that group wholesale.
            if isExpandedThoughtFold(child),
               index + 1 < node.children.count,
               let region = thoughtRegion(node.children[index + 1]) {
                noteButton(child, into: &draft)
                absorbThoughtRegion(region, into: &draft)
                index += 2
                continue
            }
            read(child, into: &draft, geometry: geometry)
            index += 1
        }
    }

    private static func replyGeometry(_ node: MessageNode) -> ReplyGeometry {
        let baseWidth = containerWidth(node)
        if let fold = firstFoldButton(node), let x = validMinX(fold) {
            return ReplyGeometry(baseX: x, baseWidth: baseWidth)
        }
        // AXRow -> AXCell -> AXGroup sits left of the text column. Pierce those
        // single-child wrappers, then measure the content itself.
        let content = contentColumn(node)
        var xs = content.children.filter { !isToolbarNode($0) }.compactMap { validMinX($0) }
        if xs.isEmpty {
            xs = textLeaves(content).compactMap { validMinX($0) }
        }
        return ReplyGeometry(baseX: xs.min(), baseWidth: baseWidth)
    }

    /// Single-child `AXRow` / `AXCell` / `AXGroup` shells around the real column.
    private static func contentColumn(_ node: MessageNode) -> MessageNode {
        var current = node
        while isStructuralWrapper(current),
              current.children.count == 1,
              isStructuralWrapper(current.children[0]) {
            current = current.children[0]
        }
        return current
    }

    private static func isStructuralWrapper(_ node: MessageNode) -> Bool {
        node.role == "AXRow" || node.role == "AXCell" || node.role == "AXGroup"
    }

    private static func textLeaves(_ node: MessageNode) -> [MessageNode] {
        var leaves: [MessageNode] = []
        func visit(_ item: MessageNode) {
            if item.role == "AXStaticText" || item.role == "AXHeading" || item.role == "AXTextArea" {
                leaves.append(item)
            }
            for child in item.children where !isToolbarNode(child) {
                visit(child)
            }
        }
        visit(node)
        return leaves
    }

    private static func containerWidth(_ node: MessageNode) -> CGFloat? {
        if let width = node.width, width > 1 { return width }
        return node.children.compactMap { child -> CGFloat? in
            guard let width = child.width, width > 1, !isToolbarNode(child) else { return nil }
            return width
        }.max()
    }

    private static func validMinX(_ node: MessageNode) -> CGFloat? {
        if let width = node.width, width <= 1 { return nil }
        return node.minX
    }

    private static func lacksAppearance(_ node: MessageNode) -> Bool {
        node.minX == nil && node.foregroundAlpha == nil
    }

    /// Measured thought steps sit near alpha 0.55. Body text sits near 0.85.
    /// Indent is relative to the row: `max(width * 1.5%, 6pt)` ignores sub-pixel
    /// jitter without freezing a pixel indent or a font size.
    private static func isThoughtLeaf(_ node: MessageNode, geometry: ReplyGeometry) -> Bool {
        guard node.role == "AXStaticText" || node.role == "AXHeading" else { return false }
        if let alpha = node.foregroundAlpha, alpha <= 0.65 { return true }
        let description = node.description.trimmingCharacters(in: .whitespacesAndNewlines)
        // A heading is body structure; only a plain value leaf can be an indented step.
        guard node.role == "AXStaticText",
              description.isEmpty,
              let minX = node.minX,
              let baseX = geometry.baseX,
              let baseWidth = geometry.baseWidth,
              baseWidth > 0 else { return false }
        let threshold = max(baseWidth * 0.015, 6)
        return (minX - baseX) > threshold
    }

    private static func noteLeaf(_ node: MessageNode, into draft: inout RowDraft, geometry: ReplyGeometry) {
        let description = node.description.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = node.value.trimmingCharacters(in: .whitespacesAndNewlines)
        if isThoughtLeaf(node, geometry: geometry) {
            let text = value.isEmpty ? description : value
            if GeminiUICatalog.isWaiting(text) {
                draft.waiting = true
                return
            }
            appendThought(text, into: &draft)
            return
        }
        let legacy = lacksAppearance(node)
        if node.role == "AXStaticText" {
            if !description.isEmpty {
                let prefer = qualifiesAsAnswer(description, legacyProgress: legacy)
                noteProse(description, into: &draft, preferBody: prefer, legacyProgress: legacy)
            } else {
                noteProse(value, into: &draft, preferBody: false, legacyProgress: legacy)
            }
            return
        }
        let text = value.isEmpty ? description : value
        noteProse(text, into: &draft, preferBody: false, legacyProgress: legacy)
    }

    /// The group immediately after an expanded fold button is the thought region
    /// unless it is the reply itself: a copy control, an answer description, a
    /// code widget, or body text that is not drawn at thought opacity.
    private static func thoughtRegion(_ node: MessageNode) -> MessageNode? {
        guard node.role == "AXGroup", !containsCopyResponse(node) else { return nil }
        let description = node.description.trimmingCharacters(in: .whitespacesAndNewlines)
        if qualifiesAsAnswer(description) { return nil }
        if containsCodeWidget(node) || containsSolidBodyText(node) { return nil }
        return node
    }

    private static func containsCodeWidget(_ node: MessageNode) -> Bool {
        if node.identifier.contains("code-widget") { return true }
        return node.children.contains(where: containsCodeWidget)
    }

    /// Body copy keeps a non-empty `AXDescription` and is not the dim thought color.
    /// Missing alpha counts as solid, so a legacy node is not swallowed either.
    private static func containsSolidBodyText(_ node: MessageNode) -> Bool {
        if node.role == "AXStaticText" {
            let description = node.description.trimmingCharacters(in: .whitespacesAndNewlines)
            let solid = node.foregroundAlpha == nil || node.foregroundAlpha! > 0.65
            if !description.isEmpty && solid { return true }
        }
        if node.role == "AXHeading" || node.role == "AXTextArea" {
            let description = node.description.trimmingCharacters(in: .whitespacesAndNewlines)
            let value = node.value.trimmingCharacters(in: .whitespacesAndNewlines)
            let text = description.isEmpty ? value : description
            let solid = node.foregroundAlpha == nil || node.foregroundAlpha! > 0.65
            // Opacity separates body from dim steps; only a legacy node without
            // alpha falls back to the progress-verb heuristic.
            let progressAllowed = node.foregroundAlpha != nil || !isProgressLine(text)
            if !text.isEmpty && solid && progressAllowed && !GeminiUICatalog.isNoise(text) { return true }
        }
        return node.children.contains(where: containsSolidBodyText)
    }

    private static func absorbThoughtRegion(_ node: MessageNode, into draft: inout RowDraft) {
        if isPermissionCard(node) {
            appendThought(cardSummary(node), into: &draft)
            return
        }
        if node.role == "AXButton" {
            if isResponseCopyButton(node) || isAuxiliaryCopyLabel(node.description) || isAuxiliaryCopyLabel(node.title) {
                return
            }
            let description = node.description.trimmingCharacters(in: .whitespacesAndNewlines)
            if !description.isEmpty { appendThought(description, into: &draft) }
            return
        }
        if node.role == "AXStaticText" || node.role == "AXHeading" || node.role == "AXTextArea" {
            let description = node.description.trimmingCharacters(in: .whitespacesAndNewlines)
            let value = node.value.trimmingCharacters(in: .whitespacesAndNewlines)
            let text = value.isEmpty ? description : value
            if GeminiUICatalog.isWaiting(text) {
                draft.waiting = true
            } else {
                appendThought(text, into: &draft)
            }
            if node.role == "AXStaticText" { return }
        }
        for child in node.children {
            absorbThoughtRegion(child, into: &draft)
        }
    }

    private static func isThoughtFoldButton(_ node: MessageNode) -> Bool {
        guard node.role == "AXButton" else { return false }
        let value = foldValue(node)
        return value == "collapsed" || value == "expanded" || value == "已折叠" || value == "已展开"
    }

    /// Thought steps are present only while the fold is open.
    private static func isExpandedThoughtFold(_ node: MessageNode) -> Bool {
        guard isThoughtFoldButton(node) else { return false }
        let value = foldValue(node)
        return value == "expanded" || value == "已展开"
    }

    private static func foldValue(_ node: MessageNode) -> String {
        node.value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func firstFoldButton(_ node: MessageNode) -> MessageNode? {
        if isThoughtFoldButton(node) { return node }
        for child in node.children {
            if let found = firstFoldButton(child) { return found }
        }
        return nil
    }

    private static func isResponseCopyButton(_ node: MessageNode) -> Bool {
        guard node.role == "AXButton" else { return false }
        let description = node.description.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = node.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if isCopyLabel(description) || isCopyLabel(title) { return true }
        if node.identifier == "copy-button" {
            return !isAuxiliaryCopyLabel(description) && !isAuxiliaryCopyLabel(title)
        }
        return false
    }

    private static func containsCopyResponse(_ node: MessageNode) -> Bool {
        if isResponseCopyButton(node) { return true }
        return node.children.contains(where: containsCopyResponse)
    }

    private static func isToolbarNode(_ node: MessageNode) -> Bool {
        if node.role == "AXButton" {
            if isResponseCopyButton(node) { return true }
            if isToolbarLabel(node.description) || isToolbarLabel(node.identifier) || isToolbarLabel(node.title) {
                return true
            }
        }
        return node.role == "AXGroup" && containsCopyResponse(node) && firstFoldButton(node) == nil
    }

    private static func noteButton(_ node: MessageNode, into draft: inout RowDraft) {
        let description = node.description.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = node.value.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = node.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if isResponseCopyButton(node) {
            draft.hasCopy = true
            return
        }
        if isAuxiliaryCopyLabel(description) || isAuxiliaryCopyLabel(title) {
            return
        }
        if description.contains("```") || node.identifier.contains("code-widget") {
            draft.segments.append(.code(description: description, language: "", body: ""))
            return
        }
        if isToolbarLabel(description) || isToolbarLabel(node.identifier) || isToolbarLabel(title) { return }
        if isActionLabel(description) || isActionLabel(title) { return }
        let folded = value.lowercased()
        let fold = folded == "collapsed" || folded == "expanded" || value == "已折叠" || value == "已展开"
        if !description.isEmpty && (fold || isProgressLine(description) || (!description.contains("\n") && description.count <= 180)) {
            appendThought(description, into: &draft)
        }
    }

    private static func qualifiesAsAnswer(_ text: String, legacyProgress: Bool = true) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || isDisclaimer(trimmed) || isCardText(trimmed) || isStatus(trimmed) {
            return false
        }
        if legacyProgress && isProgressLine(trimmed) { return false }
        if GeminiUICatalog.isNoise(trimmed) || GeminiUICatalog.isWaiting(trimmed) { return false }
        return true
    }

    private static func noteProse(
        _ text: String,
        into draft: inout RowDraft,
        preferBody: Bool,
        legacyProgress: Bool
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return }
        if GeminiUICatalog.isWaiting(trimmed) {
            draft.waiting = true
            return
        }
        if isDisclaimer(trimmed) || GeminiUICatalog.isNoise(trimmed) || isStatus(trimmed) { return }
        if legacyProgress && isProgressLine(trimmed) {
            appendThought(trimmed, into: &draft)
            return
        }
        if isCardText(trimmed) {
            appendThought(trimmed, into: &draft)
            return
        }
        guard qualifiesAsAnswer(trimmed, legacyProgress: legacyProgress) else { return }
        if preferBody {
            if trimmed.count > draft.body.count {
                draft.body = trimmed
                if !legacyProgress { draft.bodyFromAppearance = true }
            }
            return
        }
        if draft.fallback.contains(trimmed) || draft.thoughts.contains(trimmed) { return }
        draft.fallback.append(trimmed)
        if !legacyProgress { draft.bodyFromAppearance = true }
    }

    private static func isPermissionCard(_ node: MessageNode) -> Bool {
        if node.children.contains(where: isPermissionCard) { return false }
        guard node.role == "AXGroup" || node.role == "AXSheet" else { return false }
        guard hasDecisionPair(node) else { return false }
        return ToolConfirmation.parseApproval(cardSummary(node)) != nil
    }

    private static func isStepContainer(_ node: MessageNode) -> Bool {
        guard node.role == "AXGroup" else { return false }
        if isPermissionCard(node) || containsButton(node) || containsAnswer(node) { return false }
        let lines = staticLines(node)
        guard !lines.isEmpty else { return false }
        if qualifiesAsAnswer(node.description) { return false }
        // Verb prefixes are only a fallback for nodes captured without a frame or color.
        if staticTextNodes(node).contains(where: { !lacksAppearance($0) }) { return false }
        return lines.allSatisfy { line in
            isProgressLine(line) || isStatus(line) || GeminiUICatalog.isWaiting(line)
        }
    }

    private static func staticTextNodes(_ node: MessageNode) -> [MessageNode] {
        var nodes: [MessageNode] = []
        func visit(_ item: MessageNode) {
            if item.role == "AXStaticText" || item.role == "AXHeading" {
                nodes.append(item)
            }
            for child in item.children { visit(child) }
        }
        visit(node)
        return nodes
    }

    private static func containsAnswer(_ node: MessageNode) -> Bool {
        let description = node.description.trimmingCharacters(in: .whitespacesAndNewlines)
        if node.role == "AXGroup" && qualifiesAsAnswer(description) { return true }
        let value = node.value.trimmingCharacters(in: .whitespacesAndNewlines)
        if node.role == "AXTextArea" && qualifiesAsAnswer(value.isEmpty ? description : value) { return true }
        return node.children.contains(where: containsAnswer)
    }

    private static func containsButton(_ node: MessageNode) -> Bool {
        if node.role == "AXButton" { return true }
        return node.children.contains(where: containsButton)
    }

    private static func hasDecisionPair(_ node: MessageNode) -> Bool {
        var allow = false
        var deny = false
        func visit(_ item: MessageNode) {
            if item.role == "AXButton" {
                if ToolConfirmation.isAllow(id: item.identifier, title: item.title, description: item.description) {
                    allow = true
                }
                if ToolConfirmation.isDeny(id: item.identifier, title: item.title, description: item.description) {
                    deny = true
                }
            }
            for child in item.children { visit(child) }
        }
        visit(node)
        return allow && deny
    }

    private static func staticLines(_ node: MessageNode) -> [String] {
        var lines: [String] = []
        func visit(_ item: MessageNode) {
            if item.role == "AXStaticText" || item.role == "AXHeading" {
                let value = item.value.trimmingCharacters(in: .whitespacesAndNewlines)
                let text = value.isEmpty ? item.description.trimmingCharacters(in: .whitespacesAndNewlines) : value
                if !text.isEmpty { lines.append(text) }
            }
            for child in item.children { visit(child) }
        }
        visit(node)
        return lines
    }

    private static func cardSummary(_ node: MessageNode) -> String {
        var lines: [String] = []
        func visit(_ item: MessageNode) {
            if item.role == "AXButton" || item.role == "AXLink" { return }
            for raw in [item.title, item.description, item.value] {
                let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if text.isEmpty || lines.contains(text) || isStatus(text) || isActionLabel(text) { continue }
                lines.append(text)
            }
            for child in item.children { visit(child) }
        }
        visit(node)
        return lines.joined(separator: "\n")
    }

    private static func appendThought(_ text: String, into draft: inout RowDraft) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !isStatus(trimmed),
              !isActionLabel(trimmed),
              !GeminiUICatalog.isWaiting(trimmed),
              !GeminiUICatalog.isNoise(trimmed) else { return }
        if draft.thoughts.last == trimmed { return }
        draft.thoughts.append(trimmed)
    }

    private static func isStatus(_ text: String) -> Bool {
        let folded = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return folded == "waiting for input" || folded == "等待输入" || folded == "learn more" || folded == "了解更多"
            || folded == "complete" || folded == "完成"
    }

    private static func isActionLabel(_ text: String) -> Bool {
        ToolConfirmation.isAllow(id: "", title: text, description: "")
            || ToolConfirmation.isDeny(id: "", title: text, description: "")
    }

    private static func isCopyLabel(_ text: String) -> Bool {
        let folded = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return folded == "copy response" || folded == "复制回复"
    }

    private static func isAuxiliaryCopyLabel(_ text: String) -> Bool {
        let folded = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return folded == "copy" || folded == "复制" || folded == "copy table" || folded == "复制表格"
            || folded == "copy code" || folded == "复制代码"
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

    private static let rowScanAttributes: CFArray = [
        kAXRoleAttribute,
        kAXChildrenAttribute,
    ] as CFArray

    private static func collectRows(_ element: AXUIElement, depth: Int, into rows: inout [AXUIElement]) {
        if depth > 30 { return }
        guard let values = axCopyMultiple(element, attributes: rowScanAttributes), values.count == 2 else { return }
        let role = values[0] as? String ?? ""
        if role == "AXRow" {
            rows.append(element)
            return
        }
        if role == "AXOutline" || role == "AXMenu" || role == "AXMenuBar" { return }
        let children = values[1] as? [AXUIElement] ?? []
        for child in children {
            collectRows(child, depth: depth + 1, into: &rows)
        }
    }

    private static func walk(_ node: MessageNode, into output: inout [DraftSegment]) {
        if node.role != "AXButton" && node.identifier.contains("code-widget") {
            output.append(codeSegment(node))
            return
        }
        if node.role == "AXButton" {
            if node.description.contains("```") || node.identifier.contains("code-widget") {
                output.append(.code(description: node.description, language: "", body: ""))
            }
            return
        }
        let textRoles: Set<String> = ["AXStaticText", "AXHeading", "AXTextField", "AXTextArea"]
        if textRoles.contains(node.role) {
            let nested = node.children.contains { textRoles.contains($0.role) }
            if !nested {
                let text = node.value.isEmpty ? node.description : node.value
                if !text.isEmpty { output.append(.text(text)) }
            }
            if node.role == "AXStaticText" { return }
        }
        for child in node.children {
            walk(child, into: &output)
        }
    }

    private static func codeSegment(_ root: MessageNode) -> DraftSegment {
        var description = ""
        var language = ""
        var body: [String] = []
        collectCode(root, description: &description, language: &language, body: &body)
        return .code(description: description, language: language, body: body.joined(separator: "\n"))
    }

    private static func collectCode(
        _ node: MessageNode,
        description: inout String,
        language: inout String,
        body: inout [String]
    ) {
        if node.role == "AXButton" && node.description.contains("```") && node.description.count > description.count {
            description = node.description
        }
        let text = node.value.isEmpty ? node.description : node.value
        if node.role == "AXStaticText" || node.role == "AXHeading" || node.role == "AXTextField" {
            if language.isEmpty && isLanguageBadge(text) {
                language = text.trimmingCharacters(in: .whitespacesAndNewlines)
            } else if !text.isEmpty && !text.contains("```") && !isLanguageBadge(text) {
                body.append(text)
            }
            if node.role == "AXStaticText" { return }
        }
        for child in node.children {
            collectCode(child, description: &description, language: &language, body: &body)
        }
    }

    private static func isLanguageBadge(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.count <= 24 && !trimmed.contains("\n") && !trimmed.contains(" ")
    }
}
