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

    /// Walk only the last content `AXRow` in the content pane.
    /// Rows are collected without entering them, then scanned from the bottom
    /// so an empty trailing row does not hide the assistant message.
    static func lastAssistantMarkdown(in window: AXUIElement) -> String {
        let content = GeminiAX.contentContainer(in: window) ?? window
        var rows: [AXUIElement] = []
        collectRows(content, depth: 0, into: &rows)
        for row in orderedRows(rows, content: content) {
            let text = render(segments(in: row))
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return text
            }
        }
        return ""
    }

    static func segments(in row: AXUIElement) -> [DraftSegment] {
        var output: [DraftSegment] = []
        walk(row, into: &output)
        return output
    }

    private static func collectRows(_ element: AXUIElement, depth: Int, into rows: inout [AXUIElement]) {
        if depth > 20 { return }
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

    private static func orderedRows(_ rows: [AXUIElement], content: AXUIElement) -> [AXUIElement] {
        let frame = axFrame(content) ?? .null
        let midX = frame.width > 40 ? frame.midX : CGFloat.greatestFiniteMagnitude
        return rows.enumerated().sorted { lhs, rhs in
            let leftFrame = axFrame(lhs.element)
            let rightFrame = axFrame(rhs.element)
            let leftY = leftFrame?.minY ?? CGFloat(lhs.offset)
            let rightY = rightFrame?.minY ?? CGFloat(rhs.offset)
            if abs(leftY - rightY) > 1 { return leftY > rightY }
            let leftSide = leftFrame.map { $0.width <= 1 || $0.minX <= midX } ?? true
            let rightSide = rightFrame.map { $0.width <= 1 || $0.minX <= midX } ?? true
            if leftSide != rightSide { return leftSide && !rightSide }
            return lhs.offset > rhs.offset
        }.map(\.element)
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
