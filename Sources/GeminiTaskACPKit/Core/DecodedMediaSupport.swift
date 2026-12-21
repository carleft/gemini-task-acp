import CryptoKit
import Foundation

enum DecodedMediaSupport {
    static let maxImageBytes = 16 * 1024 * 1024
    static let maxImagesPerMessage = 16
    static let maxToolCallsPerRow = 1024
    static let maxAltChars = 500
    static let maxMediaFiles = 50
    static let maxArtifactBytes = 8 * 1024 * 1024
    static let maxArtifactFiles = 50
    static let maxFollowUpItems = 32
    static let maxDocumentArtifacts = 8
    static let maxWebSources = 64
    static let maxUnhandledMessageTreeFields = 32
    static let inlineArtifactRenderLimit = 16_384
    static let maxRenderedWebSources = 12

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Hex16(_ data: Data) -> String {
        String(sha256Hex(data).prefix(16))
    }

    static func urlDedupKey(_ url: String) -> String {
        "url:" + sha256Hex16(Data(url.utf8))
    }

    static func binDedupKey(_ data: Data) -> String {
        "bin:" + sha256Hex16(data)
    }

    static func firstNonEmpty(_ candidates: [String]) -> String? {
        for candidate in candidates {
            if let line = sanitizedDisplayLine(candidate) { return line }
        }
        return nil
    }

    /// Single-line title text: trim edges, strip bidi controls, and collapse internal whitespace.
    static func sanitizedDisplayLine(_ raw: String) -> String? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        trimmed = String(trimmed.unicodeScalars.filter { scalar in
            let v = scalar.value
            if v == 0x061C { return false }
            if (0x200E...0x200F).contains(v) { return false }
            if (0x202A...0x202E).contains(v) { return false }
            if (0x2066...0x2069).contains(v) { return false }
            return true
        })
        guard !trimmed.isEmpty else { return nil }
        let collapsed = trimmed.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return collapsed.isEmpty ? nil : collapsed
    }
}
