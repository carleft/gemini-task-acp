import Darwin
import Foundation

public enum PromptImageInput: Equatable, Sendable {
    case inline(data: Data, mimeType: String, byteCount: Int)
    case localFile(url: URL, mimeType: String, byteCount: Int, displayName: String)
}

public struct ParsedPrompt: Equatable, Sendable {
    public var text: String
    public var images: [PromptImageInput]
    public var unhandledBlocks: [UnhandledPromptBlock]
    public var imageErrors: [String]

    public init(
        text: String = "",
        images: [PromptImageInput] = [],
        unhandledBlocks: [UnhandledPromptBlock] = [],
        imageErrors: [String] = []
    ) {
        self.text = text
        self.images = images
        self.unhandledBlocks = unhandledBlocks
        self.imageErrors = imageErrors
    }
}

enum AcpCodec {
    private static let maxEncodedImageBytes = (DecodedMediaSupport.maxImageBytes * 4 / 3) + 1024
    private static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "webp", "gif"]
    private static let maxBlockTypeChars = 48
    private static let maxMimeChars = 64

    /// Agents that only speak v1 answer a higher request with 1.
    /// A non-positive request still gets v1, the only version this agent implements.
    static func negotiatedVersion(_ requested: Int) -> Int {
        let capped = min(requested, 1)
        return capped < 1 ? 1 : capped
    }

    static func intValue(_ value: Any?) -> Int? {
        if let number = value as? Int { return number }
        if let number = value as? NSNumber { return number.intValue }
        if let text = value as? String, let number = Int(text) { return number }
        return nil
    }

    static func initializeResult(requestedVersion: Int) -> [String: Any] {
        [
            "protocolVersion": negotiatedVersion(requestedVersion),
            "agentInfo": [
                "name": Product.name,
                "title": Product.title,
                "version": Product.version,
            ],
            "agentCapabilities": [
                "loadSession": false,
                "promptCapabilities": [
                    "image": true,
                    "audio": false,
                    "embeddedContext": true,
                ],
                "sessionCapabilities": [
                    "resume": [:] as [String: Any],
                    "title": [:] as [String: Any],
                    "close": [:] as [String: Any],
                ],
            ],
            "authMethods": [] as [Any],
        ]
    }

    static func promptText(_ value: Any?) -> String {
        parsePrompt(value).text
    }

    static func parsePrompt(_ value: Any?) -> ParsedPrompt {
        let blocks: [Any]
        if let array = value as? [Any] {
            blocks = array
        } else if let array = value as? NSArray {
            blocks = Array(array)
        } else {
            return ParsedPrompt()
        }

        var parts: [String] = []
        var images: [PromptImageInput] = []
        var unhandled: [UnhandledPromptBlock] = []
        var imageErrors: [String] = []

        for block in blocks {
            guard let object = block as? [String: Any] else { continue }
            let rawType = object["type"] as? String ?? ""
            switch rawType {
            case "text":
                append(object["text"] as? String, to: &parts)

            case "image":
                parseInlineImage(object, into: &images, errors: &imageErrors)

            case "resource":
                guard let resource = object["resource"] as? [String: Any] else { continue }
                if let text = resource["text"] as? String, !text.isEmpty {
                    parts.append(text)
                } else if let uri = (resource["uri"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !uri.isEmpty {
                    parts.append(uri)
                } else if let blob = resource["blob"] as? String, !blob.isEmpty {
                    unhandled.append(
                        UnhandledPromptBlock(
                            type: "resource",
                            mimeType: sanitizeMIME(resource["mimeType"] as? String),
                            hasData: true,
                            hasURI: false,
                            byteHint: estimatedBase64Bytes(blob)
                        )
                    )
                }

            case "resource_link":
                parseResourceLink(object, textParts: &parts, images: &images, errors: &imageErrors)

            default:
                let dataString = (object["data"] as? String) ?? (object["blob"] as? String)
                let resourceBlob = (object["resource"] as? [String: Any])?["blob"] as? String
                let rawPayload = (dataString?.isEmpty == false ? dataString : nil)
                    ?? (resourceBlob?.isEmpty == false ? resourceBlob : nil)
                let rawURI = object["uri"] as? String
                let hasURI = (rawURI?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                unhandled.append(
                    UnhandledPromptBlock(
                        type: sanitizeBlockType(rawType),
                        mimeType: sanitizeMIME(object["mimeType"] as? String),
                        hasData: rawPayload != nil,
                        hasURI: hasURI,
                        byteHint: rawPayload.map(estimatedBase64Bytes)
                    )
                )
            }
        }

        return ParsedPrompt(
            text: parts.joined(separator: "\n\n"),
            images: images,
            unhandledBlocks: unhandled,
            imageErrors: imageErrors
        )
    }

    /// `true` allows once, `false` rejects once, `nil` means cancelled, unrecognized, or timed out.
    static func permissionDecision(_ message: [String: Any]?) -> Bool? {
        guard let message, message["error"] == nil else { return nil }
        guard let result = message["result"] as? [String: Any] else { return nil }
        if let text = result["outcome"] as? String {
            return allowToken(text)
        }
        guard let outcome = result["outcome"] as? [String: Any] else { return nil }
        let kind = (outcome["outcome"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if kind == "cancelled" { return nil }
        let option = (outcome["optionId"] as? String) ?? (outcome["kind"] as? String) ?? ""
        if option.isEmpty { return nil }
        return allowToken(option)
    }

    static func allowToken(_ raw: String) -> Bool? {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "-", with: "_")
        if token.contains("reject") || token.contains("deny") { return false }
        if token.contains("allow") { return true }
        return nil
    }

    static func normalizeImageMIME(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let head = raw.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first
            .map(String.init) ?? ""
        let cleaned = head.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if cleaned.isEmpty { return nil }
        if cleaned == "image/jpg" { return "image/jpeg" }
        return cleaned
    }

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

    private static func sanitizeMIME(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        let allowed = trimmed.unicodeScalars.filter { scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39)
                || (scalar.value >= 0x61 && scalar.value <= 0x7A)
                || scalar == "/" || scalar == "+" || scalar == "-" || scalar == "."
        }
        let cleaned = String(String.UnicodeScalarView(allowed).prefix(maxMimeChars))
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func estimatedBase64Bytes(_ encoded: String) -> Int {
        max(0, (encoded.utf8.count * 3) / 4)
    }

    private static func parseInlineImage(
        _ object: [String: Any],
        into images: inout [PromptImageInput],
        errors: inout [String]
    ) {
        if images.count >= DecodedMediaSupport.maxImagesPerMessage {
            errors.append("图片数量超过上限（最多 \(DecodedMediaSupport.maxImagesPerMessage) 张）")
            return
        }
        guard let rawData = object["data"] as? String else {
            errors.append("图片块缺少 data 字段")
            return
        }
        let trimmed = rawData.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errors.append("图片数据为空")
            return
        }
        guard trimmed.utf8.count <= maxEncodedImageBytes else {
            errors.append("图片体积超过上限（最大 \(DecodedMediaSupport.maxImageBytes / (1024 * 1024)) MB）")
            return
        }
        guard let data = Data(base64Encoded: trimmed, options: .ignoreUnknownCharacters), !data.isEmpty else {
            errors.append("图片 base64 数据无效")
            return
        }
        guard data.count <= DecodedMediaSupport.maxImageBytes else {
            errors.append("图片体积超过上限（最大 \(DecodedMediaSupport.maxImageBytes / (1024 * 1024)) MB）")
            return
        }
        guard let sniffed = DecodedMediaSupport.sniffMIME(data) else {
            errors.append("不支持或损坏的图片格式（仅支持 PNG、JPEG、WebP、GIF）")
            return
        }
        if let declared = normalizeImageMIME(object["mimeType"] as? String), declared != sniffed {
            let safeDeclared = sanitizeMIME(declared) ?? "unknown"
            errors.append("图片 MIME 类型不匹配（声明 \(safeDeclared)，实际 \(sniffed)）")
            return
        }
        images.append(.inline(data: data, mimeType: sniffed, byteCount: data.count))
    }

    private static func parseResourceLink(
        _ object: [String: Any],
        textParts: inout [String],
        images: inout [PromptImageInput],
        errors: inout [String]
    ) {
        let name = (object["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let uri = (object["uri"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackLine = [name, uri].filter { !$0.isEmpty }.joined(separator: " ")
        let declaredMIME = normalizeImageMIME(object["mimeType"] as? String)

        guard let localURL = localFileURL(from: uri) else {
            if !fallbackLine.isEmpty { textParts.append(fallbackLine) }
            return
        }
        let ext = localURL.pathExtension.lowercased()
        let looksLikeImage = imageExtensions.contains(ext) || (declaredMIME?.hasPrefix("image/") == true)
        guard looksLikeImage else {
            if !fallbackLine.isEmpty { textParts.append(fallbackLine) }
            return
        }

        let path = localURL.path
        var st = stat()
        guard lstat(path, &st) == 0 else {
            if !fallbackLine.isEmpty { textParts.append(fallbackLine) }
            return
        }
        let mode = st.st_mode & S_IFMT
        guard mode == S_IFREG else {
            errors.append("本地图片路径不是常规文件（已拒绝符号链接或目录）")
            return
        }
        guard access(path, R_OK) == 0 else {
            errors.append("本地图片文件不可读")
            return
        }
        let fileSize = st.st_size
        guard fileSize >= 1, fileSize <= Int64(DecodedMediaSupport.maxImageBytes) else {
            errors.append("本地图片体积超出允许范围（1 B 至 \(DecodedMediaSupport.maxImageBytes / (1024 * 1024)) MB）")
            return
        }
        guard let header = readHeaderBytes(path: path, count: 16),
              let sniffed = DecodedMediaSupport.sniffMIME(header) else {
            errors.append("本地图片文件头无效或格式不受支持（仅支持 PNG、JPEG、WebP、GIF）")
            return
        }
        if let declaredMIME, declaredMIME != sniffed {
            let safeDeclared = sanitizeMIME(declaredMIME) ?? "unknown"
            errors.append("本地图片 MIME 类型不匹配（声明 \(safeDeclared)，实际 \(sniffed)）")
            return
        }
        if images.count >= DecodedMediaSupport.maxImagesPerMessage {
            errors.append("图片数量超过上限（最多 \(DecodedMediaSupport.maxImagesPerMessage) 张）")
            return
        }
        let displayName = name.isEmpty ? localURL.lastPathComponent : name
        images.append(
            .localFile(
                url: localURL,
                mimeType: sniffed,
                byteCount: Int(fileSize),
                displayName: displayName
            )
        )
    }

    private static func localFileURL(from uri: String) -> URL? {
        if uri.lowercased().hasPrefix("file://") {
            guard let url = URL(string: uri), url.isFileURL else { return nil }
            return url
        }
        if uri.hasPrefix("/") {
            return URL(fileURLWithPath: uri)
        }
        return nil
    }

    private static func readHeaderBytes(path: String, count: Int) -> Data? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        var buffer = [UInt8](repeating: 0, count: count)
        let n = buffer.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return read(fd, base, count)
        }
        guard n > 0 else { return nil }
        return Data(buffer.prefix(n))
    }

    private static func append(_ text: String?, to parts: inout [String]) {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return }
        parts.append(text)
    }
}
