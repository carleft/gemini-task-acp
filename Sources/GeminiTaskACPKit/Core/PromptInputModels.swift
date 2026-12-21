import Foundation

public enum PromptImageInput: Equatable, Sendable {
    case inline(data: Data, mimeType: String, byteCount: Int)
    case localFile(url: URL, mimeType: String, byteCount: Int, displayName: String)
}

enum PromptBlockSanitizer {
    private static let maxBlockTypeChars = 48

    static func sanitizeBlockType(_ raw: String) -> String {
        let allowed = raw.unicodeScalars.filter { scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39)
                || (scalar.value >= 0x41 && scalar.value <= 0x5A)
                || (scalar.value >= 0x61 && scalar.value <= 0x7A)
                || scalar == "_" || scalar == "-" || scalar == "."
        }
        let cleaned = String(String.UnicodeScalarView(allowed).prefix(maxBlockTypeChars))
        return cleaned.isEmpty ? "unknown" : cleaned
    }
}
