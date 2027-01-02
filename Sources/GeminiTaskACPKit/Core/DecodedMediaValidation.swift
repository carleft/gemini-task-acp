import Foundation

extension DecodedMediaSupport {
    static func boundedAlt(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.count <= maxAltChars { return trimmed }
        return String(trimmed.prefix(maxAltChars))
    }

    static func validatedHTTPURL(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard var components = URLComponents(string: trimmed) else { return nil }
        guard components.scheme?.lowercased() == "https" else { return nil }
        guard let host = components.host, !host.isEmpty else { return nil }
        guard components.user == nil, components.password == nil else { return nil }
        components.user = nil
        components.password = nil
        return components.string ?? trimmed
    }

    /// Accepts `http://` or `https://` citation URLs. Strips `#:~:text=` fragments.
    static func validatedWebURL(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        trimmed = stripTextFragment(trimmed)
        guard var components = URLComponents(string: trimmed) else { return nil }
        let scheme = components.scheme?.lowercased() ?? ""
        guard scheme == "http" || scheme == "https" else { return nil }
        guard let host = components.host, !host.isEmpty else { return nil }
        guard components.user == nil, components.password == nil else { return nil }
        components.user = nil
        components.password = nil
        return components.string ?? trimmed
    }

    static func stripTextFragment(_ raw: String) -> String {
        guard let range = raw.range(of: "#:~:text=", options: .caseInsensitive) else { return raw }
        return String(raw[..<range.lowerBound])
    }

    /// Normalize a citation URL for answer-markdown dedup.
    static func normalizedWebURL(_ raw: String) -> String {
        var value = stripTextFragment(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        let trailing = CharacterSet(charactersIn: ").,;!?]")
        while let last = value.unicodeScalars.last, trailing.contains(last) {
            value.removeLast()
        }
        while value.hasSuffix("/") {
            value.removeLast()
        }
        guard var components = URLComponents(string: value) else {
            return value.lowercased()
        }
        if let scheme = components.scheme {
            components.scheme = scheme.lowercased()
        }
        if let host = components.host {
            components.host = host.lowercased()
        }
        var normalized = components.string ?? value
        while normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized
    }

    static func unhandledFieldToken(_ fields: [UnhandledMessageTreeField]) -> String {
        let nums = fields.map(\.fieldNumber).sorted()
        if nums.isEmpty { return "none" }
        return nums.map(String.init).joined(separator: ",")
    }

    private static func asciiLower(_ scalar: UnicodeScalar) -> UnicodeScalar {
        if scalar.value >= 0x41 && scalar.value <= 0x5A {
            return UnicodeScalar(scalar.value + 32)!
        }
        return scalar
    }

    private static func matchesHTTPPrefix(_ scalars: [UnicodeScalar], at index: Int) -> Int? {
        guard index + 4 <= scalars.count else { return nil }
        guard asciiLower(scalars[index]) == "h",
              asciiLower(scalars[index + 1]) == "t",
              asciiLower(scalars[index + 2]) == "t",
              asciiLower(scalars[index + 3]) == "p" else {
            return nil
        }
        var cursor = index + 4
        if cursor < scalars.count, asciiLower(scalars[cursor]) == "s" {
            cursor += 1
        }
        guard cursor + 2 < scalars.count,
              scalars[cursor] == ":",
              scalars[cursor + 1] == "/",
              scalars[cursor + 2] == "/" else {
            return nil
        }
        return cursor + 3
    }

    static func urlsInMarkdown(_ markdown: String) -> Set<String> {
        var found: Set<String> = []
        let scalars = Array(markdown.unicodeScalars)
        var index = 0
        while index < scalars.count {
            guard let bodyStart = matchesHTTPPrefix(scalars, at: index) else {
                index += 1
                continue
            }
            var end = bodyStart
            var parenDepth = 0
            while end < scalars.count {
                let scalar = scalars[end]
                if scalar == " " || scalar == "\n" || scalar == "\r" || scalar == "\t"
                    || scalar == "<" || scalar == ">" || scalar == "\"" || scalar == "'" || scalar == "]" {
                    break
                }
                if scalar == "(" {
                    parenDepth += 1
                    end += 1
                    continue
                }
                if scalar == ")" {
                    if parenDepth == 0 { break }
                    parenDepth -= 1
                    end += 1
                    continue
                }
                end += 1
            }
            let raw = String(String.UnicodeScalarView(scalars[index..<end]))
            let normalized = normalizedWebURL(raw)
            if !normalized.isEmpty {
                found.insert(normalized)
            }
            index = max(index + 1, end)
        }
        return found
    }

    static func looksLikeHTML(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = trimmed.lowercased()
        if lowered.hasPrefix("<!doctype html") || lowered.hasPrefix("<html") {
            return true
        }
        if lowered.contains("<body"), lowered.contains("</body>") { return true }
        if lowered.contains("<head"), lowered.contains("</head>") { return true }
        return false
    }

    /// Returns true when the payload's root element is `<svg>` (not an HTML page embedding an inline `<svg>`).
    static func looksLikeSVG(_ raw: String) -> Bool {
        if looksLikeHTML(raw) { return false }
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("<?xml") {
            if let close = trimmed.range(of: "?>") {
                trimmed = trimmed[close.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        while trimmed.hasPrefix("<!--") {
            guard let close = trimmed.range(of: "-->") else { break }
            trimmed = trimmed[close.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let lowered = trimmed.lowercased()
        guard lowered.hasPrefix("<svg") else { return false }
        if lowered.count == 4 { return true }
        let next = lowered[lowered.index(lowered.startIndex, offsetBy: 4)]
        return next == ">" || next == "/" || next.isWhitespace
    }

    /// Strips a single outer triple-backtick markdown fence if present (fallback for fenced Canvas fields).
    static func stripOuterCodeFence(_ raw: String) -> (content: String, language: String?) {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let trimmed = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        let lang: String?
        let body: String
        if trimmed.hasPrefix("```"),
           let firstNewline = trimmed.firstIndex(of: "\n") {
            let infoLine = trimmed[trimmed.index(trimmed.startIndex, offsetBy: 3)..<firstNewline]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let langToken = infoLine.split(whereSeparator: \.isWhitespace).first.map(String.init)
            lang = (langToken?.isEmpty == false) ? langToken : nil
            body = String(trimmed[trimmed.index(after: firstNewline)...])
        } else {
            return (raw, nil)
        }
        var withoutFence = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard withoutFence.hasSuffix("```") else {
            return (raw, nil)
        }
        withoutFence = String(withoutFence.dropLast(3))
        if let lastNewline = withoutFence.lastIndex(of: "\n") {
            let trailing = withoutFence[withoutFence.index(after: lastNewline)...]
            guard trailing.trimmingCharacters(in: .whitespaces).isEmpty else {
                return (raw, nil)
            }
            withoutFence = String(withoutFence[..<lastNewline])
        }
        withoutFence = withoutFence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !withoutFence.isEmpty else { return (raw, nil) }
        return (withoutFence, lang)
    }

    /// Extracts a raw extension suffix from a simple filename/artifact ID with no path separators.
    static func extensionFromFilename(_ name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains(".."),
              let dot = trimmed.lastIndex(of: ".") else {
            return nil
        }
        let after = trimmed[trimmed.index(after: dot)...]
        return after.isEmpty ? nil : String(after)
    }

    static func escapeMarkdownLinkTitle(_ title: String) -> String {
        title
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "[", with: "\\[")
            .replacingOccurrences(of: "]", with: "\\]")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }

    static func escapeMarkdownLinkURL(_ url: String) -> String {
        var output = ""
        for scalar in url.unicodeScalars {
            switch scalar {
            case "(":
                output += "%28"
            case ")":
                output += "%29"
            case " ":
                output += "%20"
            case "\t":
                output += "%09"
            case "\n":
                output += "%0A"
            case "\r":
                output += "%0D"
            case "<":
                output += "%3C"
            case ">":
                output += "%3E"
            case "\"":
                output += "%22"
            default:
                output.unicodeScalars.append(scalar)
            }
        }
        return output
    }

    static func detectImageMagic(_ data: Data) -> String? {
        sniffMIME(data)
    }

    static func sniffMIME(_ data: Data) -> String? {
        let bytes = [UInt8](data.prefix(16))
        if bytes.count >= 8,
           bytes[0] == 0x89, bytes[1] == 0x50, bytes[2] == 0x4E, bytes[3] == 0x47,
           bytes[4] == 0x0D, bytes[5] == 0x0A, bytes[6] == 0x1A, bytes[7] == 0x0A {
            return "image/png"
        }
        if bytes.count >= 3, bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF {
            return "image/jpeg"
        }
        if bytes.count >= 6 {
            let prefix = String(bytes: bytes.prefix(6), encoding: .ascii) ?? ""
            if prefix == "GIF87a" || prefix == "GIF89a" { return "image/gif" }
        }
        if bytes.count >= 12,
           bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46,
           bytes[8] == 0x57, bytes[9] == 0x45, bytes[10] == 0x42, bytes[11] == 0x50 {
            return "image/webp"
        }
        return nil
    }

    static func fileExtension(for mimeType: String?) -> String {
        switch mimeType {
        case "image/jpeg": return "jpg"
        case "image/webp": return "webp"
        case "image/gif": return "gif"
        default: return "png"
        }
    }
}
