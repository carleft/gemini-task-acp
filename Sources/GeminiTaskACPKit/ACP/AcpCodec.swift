import Darwin
import Foundation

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
                    "list": [:] as [String: Any],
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

    static func parsePrompt(_ value: Any?, locale: AppLocale = L10n.current) -> ParsedPrompt {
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
                parseInlineImage(object, into: &images, errors: &imageErrors, locale: locale)

            case "resource":
                guard let resource = Self.resourceDictionary(object["resource"]) else { continue }
                let trimmedURI = (resource["uri"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let hasURI = trimmedURI?.isEmpty == false
                if let text = resource["text"] as? String, !text.isEmpty {
                    parts.append(text)
                } else if let uri = trimmedURI, !uri.isEmpty {
                    parts.append(uri)
                }
                if let blob = resource["blob"] as? String, !blob.isEmpty {
                    unhandled.append(
                        UnhandledPromptBlock(
                            type: "resource",
                            mimeType: sanitizeMIME(resource["mimeType"] as? String),
                            hasData: true,
                            hasURI: hasURI,
                            byteHint: estimatedBase64Bytes(blob)
                        )
                    )
                }

            case "resource_link":
                parseResourceLink(object, textParts: &parts, images: &images, errors: &imageErrors, locale: locale)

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
    static func permissionDecision(
        _ message: [String: Any]?,
        offeredOptions: [PermissionOfferedOption] = PermissionOfferedOption.standardRequest
    ) -> Bool? {
        permissionDecisionDetailed(message, offeredOptions: offeredOptions).choice
    }

    static func permissionDecisionDetailed(
        _ message: [String: Any]?,
        offeredOptions: [PermissionOfferedOption] = PermissionOfferedOption.standardRequest
    ) -> PermissionDecision {
        guard let message, message["error"] == nil else {
            return PermissionDecision(choice: nil, matchedOptionId: nil)
        }
        guard let result = message["result"] as? [String: Any] else {
            return PermissionDecision(choice: nil, matchedOptionId: nil)
        }
        // Legacy: some clients send `result.outcome` as a bare option kind string (see unit tests).
        if let text = result["outcome"] as? String {
            guard let matched = PermissionOfferedOption.matchingLegacyToken(text, in: offeredOptions) else {
                return PermissionDecision(choice: nil, matchedOptionId: nil)
            }
            return PermissionDecision(choice: matched.allows, matchedOptionId: matched.optionId)
        }
        guard let outcome = result["outcome"] as? [String: Any] else {
            return PermissionDecision(choice: nil, matchedOptionId: nil)
        }
        guard let outcomeDiscriminator = outcome["outcome"] as? String else {
            return PermissionDecision(choice: nil, matchedOptionId: nil)
        }
        if outcomeDiscriminator == "cancelled" {
            if outcome["optionId"] != nil || outcome.keys.contains("kind") {
                return PermissionDecision(choice: nil, matchedOptionId: nil)
            }
            return PermissionDecision(choice: nil, matchedOptionId: nil)
        }
        guard outcomeDiscriminator == "selected" else {
            return PermissionDecision(choice: nil, matchedOptionId: nil)
        }
        guard let optionId = outcome["optionId"] as? String else {
            return PermissionDecision(choice: nil, matchedOptionId: nil)
        }
        guard let byId = PermissionOfferedOption.matching(optionId: optionId, in: offeredOptions) else {
            return PermissionDecision(choice: nil, matchedOptionId: nil)
        }
        if outcome.keys.contains("kind") {
            guard let kindValue = outcome["kind"] as? String, kindValue == byId.kind else {
                return PermissionDecision(choice: nil, matchedOptionId: nil)
            }
        }
        return PermissionDecision(choice: byId.allows, matchedOptionId: byId.optionId)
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
        PromptBlockSanitizer.sanitizeBlockType(raw)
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
        errors: inout [String],
        locale: AppLocale
    ) {
        if images.count >= DecodedMediaSupport.maxImagesPerMessage {
            errors.append(L10n.acpImageTooMany(max: DecodedMediaSupport.maxImagesPerMessage, locale: locale))
            return
        }
        guard let rawData = object["data"] as? String else {
            errors.append(L10n.acpImageMissingData(locale: locale))
            return
        }
        let trimmed = rawData.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errors.append(L10n.acpImageEmptyData(locale: locale))
            return
        }
        guard trimmed.utf8.count <= maxEncodedImageBytes else {
            errors.append(L10n.acpImageTooLarge(maxMB: DecodedMediaSupport.maxImageBytes / (1024 * 1024), locale: locale))
            return
        }
        guard let data = Data(base64Encoded: trimmed, options: .ignoreUnknownCharacters), !data.isEmpty else {
            errors.append(L10n.acpImageInvalidBase64(locale: locale))
            return
        }
        guard data.count <= DecodedMediaSupport.maxImageBytes else {
            errors.append(L10n.acpImageTooLarge(maxMB: DecodedMediaSupport.maxImageBytes / (1024 * 1024), locale: locale))
            return
        }
        guard let sniffed = DecodedMediaSupport.sniffMIME(data) else {
            errors.append(L10n.acpImageUnsupportedFormat(locale: locale))
            return
        }
        if let declared = normalizeImageMIME(object["mimeType"] as? String), declared != sniffed {
            let safeDeclared = sanitizeMIME(declared) ?? "unknown"
            errors.append(L10n.acpImageMimeMismatch(declared: safeDeclared, actual: sniffed, locale: locale))
            return
        }
        images.append(.inline(data: data, mimeType: sniffed, byteCount: data.count))
    }

    private static func parseResourceLink(
        _ object: [String: Any],
        textParts: inout [String],
        images: inout [PromptImageInput],
        errors: inout [String],
        locale: AppLocale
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
            errors.append(L10n.acpLocalImageNotRegularFile(locale: locale))
            return
        }
        guard access(path, R_OK) == 0 else {
            errors.append(L10n.acpLocalImageUnreadable(locale: locale))
            return
        }
        let fileSize = st.st_size
        guard fileSize >= 1, fileSize <= Int64(DecodedMediaSupport.maxImageBytes) else {
            errors.append(L10n.acpLocalImageSizeOutOfRange(maxMB: DecodedMediaSupport.maxImageBytes / (1024 * 1024), locale: locale))
            return
        }
        guard let header = readHeaderBytes(path: path, count: 16),
              let sniffed = DecodedMediaSupport.sniffMIME(header) else {
            errors.append(L10n.acpLocalImageInvalidHeader(locale: locale))
            return
        }
        if let declaredMIME, declaredMIME != sniffed {
            let safeDeclared = sanitizeMIME(declaredMIME) ?? "unknown"
            errors.append(L10n.acpLocalImageMimeMismatch(declared: safeDeclared, actual: sniffed, locale: locale))
            return
        }
        if images.count >= DecodedMediaSupport.maxImagesPerMessage {
            errors.append(L10n.acpImageTooMany(max: DecodedMediaSupport.maxImagesPerMessage, locale: locale))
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

    private static func resourceDictionary(_ value: Any?) -> [String: Any]? {
        guard let value else { return nil }
        if let object = value as? [String: Any] { return object }
        if let object = value as? [String: String] {
            return Dictionary(uniqueKeysWithValues: object.map { ($0.key, $0.value as Any) })
        }
        if let object = value as? NSDictionary {
            return object as? [String: Any]
        }
        return nil
    }

    private static func append(_ text: String?, to parts: inout [String]) {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return }
        parts.append(text)
    }
}
