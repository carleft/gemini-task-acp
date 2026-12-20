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
    /// `f31.f1.f8.f1.f1` permission namespace, e.g. `"client"`.
    public var permissionNamespace: String?
    /// `f31.f1.f8.f1.f2` permission name, e.g. `"connect_folders"`.
    public var permissionName: String?

    public init(
        toolCallId: String = "",
        toolExecutionId: String = "",
        name: String = "",
        summary: String = "",
        explanation: String = "",
        action: String = "",
        toolCallType: Int = 0,
        sourceURLs: [String] = [],
        phaseId: String = "",
        permissionNamespace: String? = nil,
        permissionName: String? = nil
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
        self.permissionNamespace = permissionNamespace
        self.permissionName = permissionName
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
            phaseId: newer.phaseId.isEmpty ? phaseId : newer.phaseId,
            permissionNamespace: {
                let newerNS = newer.permissionNamespace?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return newerNS.isEmpty ? permissionNamespace : newer.permissionNamespace
            }(),
            permissionName: {
                let newerName = newer.permissionName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return newerName.isEmpty ? permissionName : newer.permissionName
            }()
        )
    }
}

/// One `f19.f1.f24` action / consent card decoded from an assistant chat row.
public struct DecodedActionCard: Equatable, Sendable {
    public var cardID: String
    public var title: String
    public var body: String
    public var allowLabel: String
    public var denyLabel: String
    public var warningText: String?
    public var detailLabel: String?
    public var detailText: String?
    public var iconName: String?
    public var actionKindCode: Int?
    public var targetPath: String?

    public init(
        cardID: String = "",
        title: String = "",
        body: String = "",
        allowLabel: String = "",
        denyLabel: String = "",
        warningText: String? = nil,
        detailLabel: String? = nil,
        detailText: String? = nil,
        iconName: String? = nil,
        actionKindCode: Int? = nil,
        targetPath: String? = nil
    ) {
        self.cardID = cardID
        self.title = title
        self.body = body
        self.allowLabel = allowLabel
        self.denyLabel = denyLabel
        self.warningText = warningText
        self.detailLabel = detailLabel
        self.detailText = detailText
        self.iconName = iconName
        self.actionKindCode = actionKindCode
        self.targetPath = targetPath
    }
}

/// DB-derived address of one generated image inside a chat, used to pick the AX card.
public struct DBImageAddress: Equatable, Sendable {
    public var chatUUID: String
    public var messagePK: Int64
    public var messageUUID: String
    public var messageIndex: Int
    /// 0-based among assistant rows in `chatUUID` ordered by `(ZMESSAGEINDEX ASC, Z_PK ASC)`.
    public var assistantTurnOrdinal: Int
    public var totalAssistantTurnsInChat: Int
    /// 0-based within this message's `generatedImages`.
    public var imageIndexInMessage: Int
    public var messageImageCount: Int
    /// 0-based across all assistant rows in `chatUUID` up to this image.
    public var conversationImageIndex: Int
    public var totalConversationImages: Int

    public init(
        chatUUID: String,
        messagePK: Int64,
        messageUUID: String,
        messageIndex: Int,
        assistantTurnOrdinal: Int,
        totalAssistantTurnsInChat: Int,
        imageIndexInMessage: Int,
        messageImageCount: Int,
        conversationImageIndex: Int,
        totalConversationImages: Int
    ) {
        self.chatUUID = chatUUID
        self.messagePK = messagePK
        self.messageUUID = messageUUID
        self.messageIndex = messageIndex
        self.assistantTurnOrdinal = assistantTurnOrdinal
        self.totalAssistantTurnsInChat = totalAssistantTurnsInChat
        self.imageIndexInMessage = imageIndexInMessage
        self.messageImageCount = messageImageCount
        self.conversationImageIndex = conversationImageIndex
        self.totalConversationImages = totalConversationImages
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
    /// Hash of the current signed URL. Kept separate so URL rotation does not change identity.
    public var urlKey: String?
    /// Message-local slot, e.g. `f19.f21:0:0`, before the DB row pk is known.
    public var localSlotKey: String?
    /// Row-scoped slot, e.g. `slot:pk418:f19.f21:0:0`. When set, this is `dedupKey`.
    public var slotKey: String?
    public var blockOrdinal: Int?
    public var itemIndex: Int?

    public init(
        dedupKey: String,
        url: String? = nil,
        mimeType: String? = nil,
        data: Data? = nil,
        altText: String? = nil,
        widthPx: Int? = nil,
        heightPx: Int? = nil,
        blockSource: String,
        urlKey: String? = nil,
        localSlotKey: String? = nil,
        slotKey: String? = nil,
        blockOrdinal: Int? = nil,
        itemIndex: Int? = nil
    ) {
        self.dedupKey = dedupKey
        self.url = url
        self.mimeType = mimeType
        self.data = data
        self.altText = altText
        self.widthPx = widthPx
        self.heightPx = heightPx
        self.blockSource = blockSource
        self.urlKey = urlKey
        self.localSlotKey = localSlotKey
        self.slotKey = slotKey
        self.blockOrdinal = blockOrdinal
        self.itemIndex = itemIndex
    }

    public var byteSize: Int { data?.count ?? 0 }

    public var shortKey: String {
        if dedupKey.hasPrefix("slot:") { return dedupKey }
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
            blockSource: blockSource,
            urlKey: urlKey,
            localSlotKey: localSlotKey,
            slotKey: slotKey,
            blockOrdinal: blockOrdinal,
            itemIndex: itemIndex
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

    static func localImageSlotKey(blockSource: String, blockOrdinal: Int, itemIndex: Int) -> String {
        "\(blockSource):\(blockOrdinal):\(itemIndex)"
    }

    static func rowImageSlotKey(pk: Int64, localSlotKey: String) -> String {
        "slot:pk\(pk):\(localSlotKey)"
    }

    /// Stamps row-scoped `slotKey` and uses it as `dedupKey` so signed-URL rotation stays stable.
    static func stampSlotKeys(_ images: [DecodedGeneratedImage], pk: Int64) -> [DecodedGeneratedImage] {
        images.map { image in
            var stamped = image
            if let existing = stamped.slotKey, !existing.isEmpty {
                stamped.dedupKey = existing
                return stamped
            }
            guard let local = stamped.localSlotKey, !local.isEmpty else { return stamped }
            let slot = rowImageSlotKey(pk: pk, localSlotKey: local)
            stamped.slotKey = slot
            stamped.dedupKey = slot
            return stamped
        }
    }

    /// Fills empty metadata on `kept` from `incoming` without changing identity.
    static func mergeImageMetadata(
        _ kept: DecodedGeneratedImage,
        _ incoming: DecodedGeneratedImage
    ) -> DecodedGeneratedImage {
        var merged = kept
        if (merged.altText ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            merged.altText = boundedAlt(incoming.altText) ?? merged.altText
        }
        if merged.data == nil, let data = incoming.data, !data.isEmpty {
            merged.data = data
            merged.mimeType = incoming.mimeType ?? merged.mimeType
        } else if merged.mimeType == nil {
            merged.mimeType = incoming.mimeType
        }
        if merged.url == nil {
            merged.url = incoming.url
        }
        if merged.urlKey == nil {
            merged.urlKey = incoming.urlKey
        }
        if merged.widthPx == nil {
            merged.widthPx = incoming.widthPx
        }
        if merged.heightPx == nil {
            merged.heightPx = incoming.heightPx
        }
        if merged.localSlotKey == nil {
            merged.localSlotKey = incoming.localSlotKey
        }
        if merged.slotKey == nil {
            merged.slotKey = incoming.slotKey
        }
        if merged.blockOrdinal == nil {
            merged.blockOrdinal = incoming.blockOrdinal
        }
        if merged.itemIndex == nil {
            merged.itemIndex = incoming.itemIndex
        }
        return merged
    }

    static func mergeImages(
        _ existing: [DecodedGeneratedImage],
        _ incoming: [DecodedGeneratedImage],
        cap: Int = maxImagesPerMessage
    ) -> [DecodedGeneratedImage] {
        var merged: [DecodedGeneratedImage] = []
        var indexByKey: [String: Int] = [:]

        func validatedURL(_ image: DecodedGeneratedImage) -> String? {
            guard let url = image.url, !url.isEmpty else { return nil }
            return url
        }

        func upsert(_ image: DecodedGeneratedImage) {
            if let idx = indexByKey[image.dedupKey] {
                if merged[idx].blockSource == "f19.f2", image.blockSource == "f19.f21" {
                    var preferred = mergeImageMetadata(image, merged[idx])
                    preferred.blockSource = "f19.f21"
                    merged[idx] = preferred
                    indexByKey[preferred.dedupKey] = idx
                } else {
                    merged[idx] = mergeImageMetadata(merged[idx], image)
                }
                return
            }
            if let urlKey = image.urlKey,
               let idx = merged.firstIndex(where: { $0.urlKey == urlKey }) {
                if merged[idx].blockSource == "f19.f2", image.blockSource == "f19.f21" {
                    let previousKey = merged[idx].dedupKey
                    var preferred = mergeImageMetadata(image, merged[idx])
                    preferred.blockSource = "f19.f21"
                    indexByKey.removeValue(forKey: previousKey)
                    merged[idx] = preferred
                    indexByKey[preferred.dedupKey] = idx
                } else {
                    merged[idx] = mergeImageMetadata(merged[idx], image)
                }
                return
            }
            if let url = validatedURL(image) {
                if image.blockSource == "f19.f2",
                   let idx = merged.firstIndex(where: { $0.blockSource == "f19.f21" && $0.url == url }) {
                    merged[idx] = mergeImageMetadata(merged[idx], image)
                    return
                }
                if image.blockSource == "f19.f21",
                   let idx = merged.firstIndex(where: { $0.blockSource == "f19.f2" && $0.url == url }) {
                    let previousKey = merged[idx].dedupKey
                    var preferred = mergeImageMetadata(image, merged[idx])
                    preferred.blockSource = "f19.f21"
                    indexByKey.removeValue(forKey: previousKey)
                    merged[idx] = preferred
                    indexByKey[preferred.dedupKey] = idx
                    return
                }
            }
            guard merged.count < cap else { return }
            indexByKey[image.dedupKey] = merged.count
            merged.append(image)
        }

        for image in existing + incoming {
            upsert(image)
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
        blockSource: String,
        blockOrdinal: Int? = nil,
        itemIndex: Int? = nil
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
        let urlKey = validatedURL.map { urlDedupKey($0) }
        let key: String
        if let urlKey {
            key = urlKey
        } else if let payload, !payload.isEmpty {
            key = binDedupKey(payload)
        } else {
            return nil
        }
        var localSlot: String?
        if let blockOrdinal, let itemIndex {
            localSlot = localImageSlotKey(
                blockSource: blockSource,
                blockOrdinal: blockOrdinal,
                itemIndex: itemIndex
            )
        }
        return DecodedGeneratedImage(
            dedupKey: key,
            url: validatedURL,
            mimeType: mime,
            data: payload,
            altText: boundedAlt(altText),
            widthPx: widthPx,
            heightPx: heightPx,
            blockSource: blockSource,
            urlKey: urlKey,
            localSlotKey: localSlot,
            slotKey: nil,
            blockOrdinal: blockOrdinal,
            itemIndex: itemIndex
        )
    }
}
