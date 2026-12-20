import CryptoKit
import Foundation

/// One Remy `f31.f1` tool call decoded from an assistant chat row.
public struct DecodedToolCall: Equatable, Sendable {
    public var toolCallId: String
    public var toolExecutionId: String
    public var name: String
    public var summary: String
    public var explanation: String
    public var action: String
    public var toolCallType: Int
    public var sourceURLs: [String]
    public var phaseId: String

    public init(
        toolCallId: String = "",
        toolExecutionId: String = "",
        name: String = "",
        summary: String = "",
        explanation: String = "",
        action: String = "",
        toolCallType: Int = 0,
        sourceURLs: [String] = [],
        phaseId: String = ""
    ) {
        self.toolCallId = toolCallId
        self.toolExecutionId = toolExecutionId
        self.name = name
        self.summary = summary
        self.explanation = explanation
        self.action = action
        self.toolCallType = toolCallType
        self.sourceURLs = sourceURLs
        self.phaseId = phaseId
    }

    /// Prefer `tool_call_id`, then `tool_execution_id`, then a deterministic fallback.
    public var stableID: String {
        let call = toolCallId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !call.isEmpty { return call }
        let execution = toolExecutionId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !execution.isEmpty { return execution }
        let seed = [name, summary, explanation, action, phaseId, String(toolCallType)]
            .joined(separator: "\u{1f}")
        return "fallback:" + DecodedMediaSupport.sha256Hex16(Data(seed.utf8))
    }

    /// Prefer summary, then name, then explanation.
    public var displayTitle: String {
        if let value = DecodedMediaSupport.firstNonEmpty([summary, name, explanation]) {
            return value
        }
        return "Tool call"
    }

    /// ACP v1 tool kind inferred from the Remy tool name.
    public var acpKind: String {
        DecodedMediaSupport.inferACPKind(name: name, action: action)
    }

    public var shortIDSuffix: String {
        let id = stableID
        if id.count <= 6 { return id }
        return String(id.suffix(6))
    }

    public func merging(_ newer: DecodedToolCall) -> DecodedToolCall {
        DecodedToolCall(
            toolCallId: newer.toolCallId.isEmpty ? toolCallId : newer.toolCallId,
            toolExecutionId: newer.toolExecutionId.isEmpty ? toolExecutionId : newer.toolExecutionId,
            name: newer.name.isEmpty ? name : newer.name,
            summary: newer.summary.isEmpty ? summary : newer.summary,
            explanation: newer.explanation.isEmpty ? explanation : newer.explanation,
            action: newer.action.isEmpty ? action : newer.action,
            toolCallType: newer.toolCallType != 0 ? newer.toolCallType : toolCallType,
            sourceURLs: DecodedMediaSupport.mergeUnique(sourceURLs, newer.sourceURLs),
            phaseId: newer.phaseId.isEmpty ? phaseId : newer.phaseId
        )
    }
}

/// One generated or referenced image decoded from `f19` or supplied inline.
public struct DecodedGeneratedImage: Equatable, Sendable {
    public var dedupKey: String
    public var url: String?
    public var mimeType: String?
    public var data: Data?
    public var altText: String?
    public var widthPx: Int?
    public var heightPx: Int?
    public var blockSource: String

    public init(
        dedupKey: String,
        url: String? = nil,
        mimeType: String? = nil,
        data: Data? = nil,
        altText: String? = nil,
        widthPx: Int? = nil,
        heightPx: Int? = nil,
        blockSource: String
    ) {
        self.dedupKey = dedupKey
        self.url = url
        self.mimeType = mimeType
        self.data = data
        self.altText = altText
        self.widthPx = widthPx
        self.heightPx = heightPx
        self.blockSource = blockSource
    }

    public var byteSize: Int { data?.count ?? 0 }

    public var shortKey: String {
        if dedupKey.count <= 20 { return dedupKey }
        return String(dedupKey.prefix(20))
    }

    /// Replaces URL-only image metadata with locally materialized bytes.
    public func withMaterializedData(
        _ data: Data,
        mimeType: String,
        widthPx: Int?,
        heightPx: Int?
    ) -> DecodedGeneratedImage {
        DecodedGeneratedImage(
            dedupKey: dedupKey,
            url: url,
            mimeType: mimeType,
            data: data,
            altText: altText,
            widthPx: widthPx ?? self.widthPx,
            heightPx: heightPx ?? self.heightPx,
            blockSource: blockSource
        )
    }
}

enum DecodedMediaSupport {
    static let maxImageBytes = 16 * 1024 * 1024
    static let maxImagesPerMessage = 16
    static let maxToolCallsPerRow = 128
    static let maxAltChars = 500
    static let maxMediaFiles = 50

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
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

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

    static func inferACPKind(name: String, action: String) -> String {
        let blob = (name + " " + action).lowercased()
        if blob.contains("search") || blob.contains("google") || blob.contains("web_search") {
            return "search"
        }
        if blob.contains("fetch") || blob.contains("download") || blob.contains("http") {
            return "fetch"
        }
        if blob.contains("read") || blob.contains("list_dir") || blob.contains("list")
            || blob.contains("cat") || blob.contains("open_file") {
            return "read"
        }
        if blob.contains("edit") || blob.contains("write") || blob.contains("update")
            || blob.contains("patch") || blob.contains("apply") {
            return "edit"
        }
        if blob.contains("delete") || blob.contains("remove") || blob.contains("unlink") {
            return "delete"
        }
        if blob.contains("move") || blob.contains("rename") {
            return "move"
        }
        if blob.contains("exec") || blob.contains("run") || blob.contains("shell")
            || blob.contains("command") || blob.contains("bash") || blob.contains("terminal") {
            return "execute"
        }
        return "other"
    }

    static func mergeUnique(_ left: [String], _ right: [String]) -> [String] {
        var seen: Set<String> = []
        var merged: [String] = []
        for item in left + right {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            merged.append(trimmed)
        }
        return merged
    }

    static func mergeToolCalls(_ existing: [DecodedToolCall], _ incoming: [DecodedToolCall], cap: Int) -> [DecodedToolCall] {
        var order: [String] = []
        var byID: [String: DecodedToolCall] = [:]
        var aliases: [String: String] = [:]
        func aliasKeys(_ call: DecodedToolCall) -> [String] {
            var keys: [String] = []
            let execution = call.toolExecutionId.trimmingCharacters(in: .whitespacesAndNewlines)
            if !execution.isEmpty { keys.append("exec:\(execution)") }
            let toolID = call.toolCallId.trimmingCharacters(in: .whitespacesAndNewlines)
            if !toolID.isEmpty { keys.append("call:\(toolID)") }
            let seed = [call.name, call.summary, call.explanation, call.action, call.phaseId, String(call.toolCallType)]
                .joined(separator: "\u{1f}")
            keys.append("fb:\(sha256Hex16(Data(seed.utf8)))")
            return keys
        }
        func canonicalID(_ call: DecodedToolCall) -> String {
            for key in aliasKeys(call) {
                if let canon = aliases[key] { return canon }
            }
            let canon = call.stableID
            for key in aliasKeys(call) {
                aliases[key] = canon
            }
            return canon
        }
        for call in existing + incoming {
            let id = canonicalID(call)
            if let current = byID[id] {
                byID[id] = current.merging(call)
            } else if order.count < cap {
                order.append(id)
                byID[id] = call
            }
        }
        return order.compactMap { byID[$0] }
    }

    static func mergeImages(
        _ existing: [DecodedGeneratedImage],
        _ incoming: [DecodedGeneratedImage],
        cap: Int = maxImagesPerMessage
    ) -> [DecodedGeneratedImage] {
        var seen: Set<String> = []
        var merged: [DecodedGeneratedImage] = []
        for image in existing + incoming {
            guard merged.count < cap else { break }
            guard seen.insert(image.dedupKey).inserted else { continue }
            merged.append(image)
        }
        return merged
    }

    static func makeImage(
        url: String?,
        data: Data?,
        mimeType: String?,
        altText: String?,
        widthPx: Int?,
        heightPx: Int?,
        blockSource: String
    ) -> DecodedGeneratedImage? {
        let validatedURL = validatedHTTPURL(url)
        var payload = data
        var mime = mimeType
        if let payload, payload.count > maxImageBytes {
            return nil
        }
        if let payload, !payload.isEmpty {
            guard let sniffed = sniffMIME(payload) else { return nil }
            mime = sniffed
        } else {
            payload = nil
        }
        if validatedURL == nil && payload == nil {
            return nil
        }
        let key: String
        if let validatedURL {
            key = urlDedupKey(validatedURL)
        } else if let payload, !payload.isEmpty {
            key = binDedupKey(payload)
        } else {
            return nil
        }
        return DecodedGeneratedImage(
            dedupKey: key,
            url: validatedURL,
            mimeType: mime,
            data: payload,
            altText: boundedAlt(altText),
            widthPx: widthPx,
            heightPx: heightPx,
            blockSource: blockSource
        )
    }
}
