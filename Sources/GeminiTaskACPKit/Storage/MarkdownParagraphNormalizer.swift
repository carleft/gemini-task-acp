import Foundation

/// Insert-only CommonMark paragraph breaks for Gemini DB markdown.
///
/// Gemini writes canonical field-3 markdown with a single `\n` between blocks.
/// CommonMark treats that as a soft break, so adjacent prose lines collapse.
/// This normalizer inserts a blank line only where a new block would otherwise
/// be misparsed, and leaves fences, math, tables, lists, and existing blank
/// lines unchanged.
enum MarkdownParagraphNormalizer {
    static func normalize(_ markdown: String) -> String {
        guard !markdown.isEmpty else { return markdown }

        let hadTrailingNewline = markdown.hasSuffix("\n") || markdown.hasSuffix("\r")
        let unified = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var lines = unified.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if hadTrailingNewline, lines.last == "" {
            lines.removeLast()
        }

        let classified = classify(lines)
        var output: [String] = []
        output.reserveCapacity(classified.count * 2)
        for (index, line) in classified.enumerated() {
            if index > 0 {
                let previous = classified[index - 1]
                if shouldInsertBlank(between: previous, and: line) {
                    output.append("")
                }
            }
            output.append(line.text)
        }

        var result = output.joined(separator: "\n")
        if hadTrailingNewline {
            result.append("\n")
        }
        return result
    }

    private enum Kind: Equatable {
        case blank
        case fence
        case math
        case table
        case list
        case blockquote
        case heading
        case thematic
        case html
        case indentedCode
        case prose
    }

    private struct Line {
        var text: String
        var kind: Kind
        var blank: Bool { kind == .blank }
    }

    private struct Fence {
        var marker: Character
        var length: Int
        var indent: Int
        var openedInList: Bool
    }

    private static func classify(_ lines: [String]) -> [Line] {
        var classified: [Line] = []
        classified.reserveCapacity(lines.count)
        var fence: Fence?
        var inDollarMath = false
        var inBracketMath = false
        var inTable = false
        var tablePipePrefixed = false
        var inList = false
        var inHTML = false

        for (index, text) in lines.enumerated() {
            if fence != nil {
                classified.append(Line(text: text, kind: .fence))
                if let open = fence, isClosingFence(text, open: open) {
                    fence = nil
                }
                continue
            }
            if inDollarMath {
                classified.append(Line(text: text, kind: .math))
                if text.trimmingCharacters(in: .whitespaces) == "$$" {
                    inDollarMath = false
                }
                continue
            }
            if inBracketMath {
                classified.append(Line(text: text, kind: .math))
                if text.trimmingCharacters(in: .whitespaces) == "\\]" {
                    inBracketMath = false
                }
                continue
            }

            if isBlank(text) {
                inTable = false
                inHTML = false
                classified.append(Line(text: text, kind: .blank))
                continue
            }

            if inHTML {
                classified.append(Line(text: text, kind: .html))
                continue
            }

            if let open = openingFence(text, inList: inList) {
                fence = open
                inTable = false
                inList = false
                classified.append(Line(text: text, kind: .fence))
                continue
            }

            if text.trimmingCharacters(in: .whitespaces) == "$$" {
                inDollarMath = true
                inTable = false
                inList = false
                classified.append(Line(text: text, kind: .math))
                continue
            }

            if text.trimmingCharacters(in: .whitespaces) == "\\[" {
                inBracketMath = true
                inTable = false
                inList = false
                classified.append(Line(text: text, kind: .math))
                continue
            }

            if isHeading(text) {
                inTable = false
                inList = false
                classified.append(Line(text: text, kind: .heading))
                continue
            }
            if isThematicBreak(text) {
                inTable = false
                inList = false
                classified.append(Line(text: text, kind: .thematic))
                continue
            }
            if isListItem(text) {
                inTable = false
                inList = true
                classified.append(Line(text: text, kind: .list))
                continue
            }
            if inList && isListContinuation(text) {
                classified.append(Line(text: text, kind: .list))
                continue
            }
            inList = false

            if isBlockquote(text) {
                inTable = false
                classified.append(Line(text: text, kind: .blockquote))
                continue
            }

            if isIndentedCodeLine(text) {
                inTable = false
                classified.append(Line(text: text, kind: .indentedCode))
                continue
            }

            let next = index + 1 < lines.count ? lines[index + 1] : nil
            if let tableKind = tableLineKind(
                text,
                next: next,
                inTable: inTable,
                tablePipePrefixed: tablePipePrefixed
            ) {
                if tableKind.opening {
                    tablePipePrefixed = tableKind.pipePrefixed
                }
                inTable = true
                classified.append(Line(text: text, kind: .table))
                continue
            }
            inTable = false

            if isHTMLBlockLine(text) {
                inHTML = true
                classified.append(Line(text: text, kind: .html))
                continue
            }

            classified.append(Line(text: text, kind: .prose))
        }
        return classified
    }

    private struct TableLineKind {
        var opening: Bool
        var pipePrefixed: Bool
    }

    private static func tableLineKind(
        _ line: String,
        next: String?,
        inTable: Bool,
        tablePipePrefixed: Bool
    ) -> TableLineKind? {
        if isTableDelimiter(line) {
            let (_, rest) = leadingIndent(line)
            return TableLineKind(opening: !inTable, pipePrefixed: rest.hasPrefix("|"))
        }
        if isPipePrefixedRow(line) {
            return TableLineKind(opening: !inTable, pipePrefixed: true)
        }
        if !inTable, line.contains("|"), let next, isTableDelimiter(next) {
            return TableLineKind(opening: true, pipePrefixed: false)
        }
        if inTable {
            if tablePipePrefixed {
                if isPipePrefixedRow(line) {
                    return TableLineKind(opening: false, pipePrefixed: true)
                }
                return nil
            }
            guard line.contains("|") else { return nil }
            if isHeading(line) || isThematicBreak(line) || isListItem(line)
                || isBlockquote(line) || openingFence(line, inList: false) != nil
                || isIndentedCodeLine(line) {
                return nil
            }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "$$" || trimmed == "\\[" || trimmed == "\\]" { return nil }
            return TableLineKind(opening: false, pipePrefixed: false)
        }
        return nil
    }

    /// Insert `\n\n` between two non-blank lines unless they belong to the same
    /// contiguous block (table rows, list items, blockquotes, fence/math body).
    private static func shouldInsertBlank(between previous: Line, and current: Line) -> Bool {
        if previous.blank || current.blank { return false }
        // Gemini uses single `\n` before ATX headings and `---` thematic breaks; keep separated.
        if previous.kind == .prose, current.kind == .thematic { return true }
        // Setext H1 (`Title` + `===`) stays adjacent; `---` remains a thematic break, not underline.
        if previous.kind == .prose, isSetextUnderline(current.text) {
            return false
        }
        // Gemini field-3: closing prose after a list item or blockquote is a separate
        // paragraph (verified on DB pk=306 — list body ends with `* item\n` then prose).
        if previous.kind == .list, current.kind == .fence {
            return false
        }
        if previous.kind == .list || previous.kind == .blockquote, current.kind == .prose {
            return true
        }
        if previous.kind == .prose, current.kind == .prose, preservesHardLineBreak(previous.text) {
            return false
        }
        if previous.kind == current.kind {
            switch previous.kind {
            case .fence, .math, .table, .list, .blockquote, .html, .indentedCode:
                return false
            case .blank, .heading, .thematic, .prose:
                return true
            }
        }
        return true
    }

    private static func preservesHardLineBreak(_ line: String) -> Bool {
        guard let last = line.last else { return false }
        if last == "\\" { return true }
        if line.hasSuffix("  ") { return true }
        if line.hasSuffix("\t") { return false }
        var trailingSpaces = 0
        for character in line.reversed() {
            if character == " " { trailingSpaces += 1 } else { break }
        }
        return trailingSpaces >= 2
    }

    private static func isSetextUnderline(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }
        if trimmed.allSatisfy({ $0 == "=" }) { return true }
        return false
    }

    private static func isBlank(_ line: String) -> Bool {
        line.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private static func leadingIndent(_ line: String) -> (indent: Int, rest: Substring) {
        var indent = 0
        var index = line.startIndex
        while index < line.endIndex {
            let character = line[index]
            if character == " " {
                indent += 1
            } else if character == "\t" {
                indent += 4
            } else {
                break
            }
            index = line.index(after: index)
        }
        return (indent, line[index...])
    }

    /// Opening fence: ``` or ~~~, length >= 3. Backtick info strings cannot
    /// contain backticks. At top level only `indent <= 3`; in a list, list-indented fences are allowed.
    private static func openingFence(_ line: String, inList: Bool) -> Fence? {
        let (indent, rest) = leadingIndent(line)
        guard indent <= 3 || inList else { return nil }
        guard let marker = rest.first, marker == "`" || marker == "~" else { return nil }
        var length = 0
        var index = rest.startIndex
        while index < rest.endIndex, rest[index] == marker {
            length += 1
            index = rest.index(after: index)
        }
        guard length >= 3 else { return nil }
        if marker == "`", rest[index...].contains("`") { return nil }
        return Fence(marker: marker, length: length, indent: indent, openedInList: inList)
    }

    private static func isClosingFence(_ line: String, open: Fence) -> Bool {
        let (indent, rest) = leadingIndent(line)
        if open.openedInList {
            guard indent <= open.indent + 3 else { return false }
        } else {
            guard indent <= 3 else { return false }
        }
        var length = 0
        var index = rest.startIndex
        while index < rest.endIndex, rest[index] == open.marker {
            length += 1
            index = rest.index(after: index)
        }
        guard length >= open.length else { return false }
        return rest[index...].allSatisfy { $0 == " " || $0 == "\t" }
    }

    private static func isIndentedCodeLine(_ line: String) -> Bool {
        if line.first == "\t" { return true }
        let (indent, rest) = leadingIndent(line)
        guard indent >= 4 else { return false }
        return !rest.isEmpty
    }

    private static func isPipePrefixedRow(_ line: String) -> Bool {
        let (_, rest) = leadingIndent(line)
        return rest.hasPrefix("|")
    }

    /// GFM delimiter: optional pipes around cells of dashes with optional colons.
    /// A bare `---` is a thematic break, not a delimiter, because it has no `|`.
    private static func isTableDelimiter(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|"), trimmed.contains("-") else { return false }
        var body = trimmed
        if body.hasPrefix("|") { body.removeFirst() }
        if body.hasSuffix("|") { body.removeLast() }
        let cells = body.split(separator: "|", omittingEmptySubsequences: false)
        guard !cells.isEmpty else { return false }
        return cells.allSatisfy { cell in
            let value = cell.trimmingCharacters(in: .whitespaces)
            guard !value.isEmpty else { return false }
            var index = value.startIndex
            if value[index] == ":" {
                index = value.index(after: index)
            }
            var dashes = 0
            while index < value.endIndex, value[index] == "-" {
                dashes += 1
                index = value.index(after: index)
            }
            if index < value.endIndex, value[index] == ":" {
                index = value.index(after: index)
            }
            return dashes >= 1 && index == value.endIndex
        }
    }

    private static func isHeading(_ line: String) -> Bool {
        let (indent, rest) = leadingIndent(line)
        guard indent <= 3 else { return false }
        var hashes = 0
        var index = rest.startIndex
        while index < rest.endIndex, rest[index] == "#", hashes < 6 {
            hashes += 1
            index = rest.index(after: index)
        }
        guard hashes >= 1, hashes <= 6, index < rest.endIndex else { return false }
        return rest[index] == " "
    }

    private static func isThematicBreak(_ line: String) -> Bool {
        let (indent, rest) = leadingIndent(line)
        guard indent <= 3 else { return false }
        let stripped = rest.filter { $0 != " " && $0 != "\t" }
        guard stripped.count >= 3, let marker = stripped.first else { return false }
        guard marker == "-" || marker == "*" || marker == "_" else { return false }
        return stripped.allSatisfy { $0 == marker }
    }

    private static func isListItem(_ line: String) -> Bool {
        let (_, rest) = leadingIndent(line)
        guard let first = rest.first else { return false }
        if first == "-" || first == "*" || first == "+" {
            let after = rest.index(after: rest.startIndex)
            return after < rest.endIndex && (rest[after] == " " || rest[after] == "\t")
        }
        var index = rest.startIndex
        var digits = 0
        while index < rest.endIndex, rest[index].isNumber {
            digits += 1
            index = rest.index(after: index)
        }
        guard digits >= 1, index < rest.endIndex else { return false }
        let marker = rest[index]
        guard marker == "." || marker == ")" else { return false }
        index = rest.index(after: index)
        return index < rest.endIndex && (rest[index] == " " || rest[index] == "\t")
    }

    private static func isListContinuation(_ line: String) -> Bool {
        guard let first = line.first else { return false }
        if first == "\t" { return true }
        var spaces = 0
        for character in line {
            if character == " " {
                spaces += 1
                if spaces >= 2 { return true }
            } else {
                break
            }
        }
        return false
    }

    private static func isBlockquote(_ line: String) -> Bool {
        let (indent, rest) = leadingIndent(line)
        guard indent <= 3 else { return false }
        return rest.hasPrefix(">")
    }

    private static func isHTMLBlockLine(_ line: String) -> Bool {
        let (indent, rest) = leadingIndent(line)
        guard indent <= 3 else { return false }
        if rest.hasPrefix("<!--") { return true }
        let prefixes = [
            "<div", "</div", "<details", "</details", "<summary", "</summary",
            "<table", "</table", "<pre", "</pre", "<script", "</script", "<style", "</style",
            "<p", "</p", "<ul", "</ul", "<ol", "</ol", "<li", "</li", "<blockquote", "</blockquote",
        ]
        for prefix in prefixes {
            if rest.hasPrefix(prefix) { return true }
        }
        return false
    }
}