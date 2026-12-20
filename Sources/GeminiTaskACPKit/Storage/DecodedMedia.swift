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
        return "fallback:" + DecodedMediaSupport.sha256Hex16(
            Data(DecodedMediaSupport.toolCallFallbackSeed(for: self).utf8)
        )
    }

    /// Prefer explanation, then summary, then generic tool name.
    public var displayTitle: String {
        for candidate in [explanation, summary, name] {
            if let value = DecodedMediaSupport.sanitizedDisplayLine(candidate) {
                return value
            }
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
}

/// One follow-up suggestion chip decoded from `f19.f1.f52`.
public struct DecodedSuggestionItem: Equatable, Sendable {
    public var label: String
    public var prompt: String
    public var description: String

    public init(label: String = "", prompt: String = "", description: String = "") {
        self.label = label
        self.prompt = prompt
        self.description = description
    }
}

/// Follow-up suggestion chips / elicitation options from `f19.f1.f52`.
public struct DecodedFollowUpSuggestions: Equatable, Sendable {
    public var header: String
    public var items: [DecodedSuggestionItem]
    public var isMultiSelect: Bool
    public var dedupKey: String

    public init(
        header: String = "",
        items: [DecodedSuggestionItem] = [],
        isMultiSelect: Bool = false,
        dedupKey: String = ""
    ) {
        self.header = header
        self.items = items
        self.isMultiSelect = isMultiSelect
        self.dedupKey = dedupKey
    }

    public var isEmpty: Bool {
        header.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && items.isEmpty
    }
}

/// Canvas / interactive HTML / SVG / document artifact from `f19.f1.f61`, `f19.f1.f62`, and top-level `f38`.
public struct DecodedDocumentArtifact: Equatable, Sendable {
    public var artifactID: String
    public var title: String
    public var category: String
    public var inlineContent: String
    public var contentByteCount: Int
    public var isHTML: Bool
    public var statusCode: UInt64?
    public var hasJSONData: Bool
    public var dedupKey: String
    public var fileExtension: String?
    public var externalURL: String?

    public init(
        artifactID: String = "",
        title: String = "",
        category: String = "",
        inlineContent: String = "",
        contentByteCount: Int = 0,
        isHTML: Bool = false,
        statusCode: UInt64? = nil,
        hasJSONData: Bool = false,
        dedupKey: String = "",
        fileExtension: String? = nil,
        externalURL: String? = nil
    ) {
        self.artifactID = artifactID
        self.title = title
        self.category = category
        self.inlineContent = inlineContent
        self.contentByteCount = contentByteCount
        self.isHTML = isHTML
        self.statusCode = statusCode
        self.hasJSONData = hasJSONData
        self.dedupKey = dedupKey
        self.fileExtension = fileExtension
        self.externalURL = externalURL
    }
}

/// One web / source citation from top-level `f22` or `f21.f7.f3.f6`.
public struct DecodedWebSource: Equatable, Sendable {
    public var title: String
    public var url: String
    public var siteName: String
    public var domain: String
    public var dedupKey: String

    public init(
        title: String = "",
        url: String = "",
        siteName: String = "",
        domain: String = "",
        dedupKey: String = ""
    ) {
        self.title = title
        self.url = url
        self.siteName = siteName
        self.domain = domain
        self.dedupKey = dedupKey
    }
}

/// Metadata-only record of an unhandled `f19.f1` field. Never stores plaintext or bytes.
public struct UnhandledMessageTreeField: Equatable, Hashable, Sendable {
    public let fieldNumber: UInt64
    public let wireType: UInt64
    public let byteSize: Int

    public init(fieldNumber: UInt64, wireType: UInt64, byteSize: Int) {
        self.fieldNumber = fieldNumber
        self.wireType = wireType
        self.byteSize = byteSize
    }
}

extension DecodedGeneratedImage {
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

    static func toolCallFallbackSeed(for call: DecodedToolCall) -> String {
        let permNS = call.permissionNamespace?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let permName = call.permissionName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let urls = call.sourceURLs.joined(separator: "\u{1e}")
        return [
            call.name, call.summary, call.explanation, call.action, call.phaseId,
            String(call.toolCallType), permNS, permName, urls,
        ].joined(separator: "\u{1f}")
    }

    static func toolCallFallbackKey(for call: DecodedToolCall) -> String {
        "fb:\(sha256Hex16(Data(toolCallFallbackSeed(for: call).utf8)))"
    }

    static func toolCallFallbackID(for call: DecodedToolCall) -> String {
        "fallback:\(sha256Hex16(Data(toolCallFallbackSeed(for: call).utf8)))"
    }

    enum SharedExecResolution: Equatable {
        case dropStub
        case fallback(disambiguator: String)
    }

    /// Stable seed for empty-`f10` calls sharing `f9`, excluding volatile fields like
    /// `explanation`, `summary`, and `sourceURLs` unless explicitly disambiguating a same-name sibling.
    static func sharedExecFallbackSeed(for call: DecodedToolCall, disambiguator: String = "") -> String {
        let execution = call.toolExecutionId.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = call.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let permNS = call.permissionNamespace?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let permName = call.permissionName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let typeStr = call.toolCallType == 0 ? "" : String(call.toolCallType)
        let disamb = sanitizedDisplayLine(disambiguator) ?? ""
        if name.isEmpty && permNS.isEmpty && permName.isEmpty && call.toolCallType == 0 {
            let action = sanitizedDisplayLine(call.action) ?? ""
            let fallbackText = !action.isEmpty
                ? action
                : (sanitizedDisplayLine(call.explanation) ?? sanitizedDisplayLine(call.summary) ?? "")
            return [execution, fallbackText, disamb].joined(separator: "\u{1f}")
        }
        return [execution, name, permNS, permName, typeStr, disamb].joined(separator: "\u{1f}")
    }

    static func sharedExecFallbackID(for call: DecodedToolCall, disambiguator: String = "") -> String {
        "fallback:\(sha256Hex16(Data(sharedExecFallbackSeed(for: call, disambiguator: disambiguator).utf8)))"
    }

    /// Classifies an empty-`f10` tool call sharing `f9` with existing owner(s) as either an
    /// ambiguous/bare duplicate stub (drop) or a distinct call routed to a stable `fallback:` ID.
    static func resolveSharedExecEmptyCall(
        _ call: DecodedToolCall,
        existingOwners: [DecodedToolCall]
    ) -> SharedExecResolution {
        let name = call.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let explanation = sanitizedDisplayLine(call.explanation) ?? ""
        let summary = sanitizedDisplayLine(call.summary) ?? ""
        let action = sanitizedDisplayLine(call.action) ?? ""
        if name.isEmpty && explanation.isEmpty && summary.isEmpty && action.isEmpty {
            return .dropStub
        }
        let matchesOwnerText = existingOwners.contains { owner in
            let ownerExplanation = sanitizedDisplayLine(owner.explanation) ?? ""
            let ownerSummary = sanitizedDisplayLine(owner.summary) ?? ""
            return (!explanation.isEmpty && ownerExplanation == explanation)
                || (!summary.isEmpty && ownerSummary == summary)
        }
        if !name.isEmpty, existingOwners.contains(where: { owner in
            let ownerName = owner.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return !ownerName.isEmpty && ownerName.caseInsensitiveCompare(name) == .orderedSame
        }) {
            if (explanation.isEmpty && summary.isEmpty) || matchesOwnerText {
                return .dropStub
            }
            let disambiguator = !explanation.isEmpty ? explanation : summary
            return .fallback(disambiguator: disambiguator)
        }
        if name.isEmpty && matchesOwnerText {
            return .dropStub
        }
        return .fallback(disambiguator: "")
    }

    static func isAmbiguousSharedExecStub(
        _ call: DecodedToolCall,
        existingOwners: [DecodedToolCall]
    ) -> Bool {
        resolveSharedExecEmptyCall(call, existingOwners: existingOwners) == .dropStub
    }

    static func compatibleToolCallNames(_ left: String, _ right: String) -> Bool {
        let a = left.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = right.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.isEmpty || b.isEmpty { return true }
        return a.caseInsensitiveCompare(b) == .orderedSame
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
        url.replacingOccurrences(of: ")", with: "%29")
    }

    static func documentArtifactDedupKey(artifactID: String, title: String, inlineContent: String) -> String {
        let id = artifactID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !id.isEmpty { return id }
        return title + ":" + sha256Hex16(Data(inlineContent.utf8))
    }

    static func followUpDedupKey(_ suggestions: DecodedFollowUpSuggestions) -> String {
        var seed = suggestions.header + "\u{1f}" + (suggestions.isMultiSelect ? "1" : "0")
        for item in suggestions.items {
            seed += "\u{1f}" + item.label + "\u{1e}" + item.prompt + "\u{1e}" + item.description
        }
        return "f52:" + sha256Hex16(Data(seed.utf8))
    }

    static func mergeUnhandledFields(
        _ existing: [UnhandledMessageTreeField],
        _ incoming: [UnhandledMessageTreeField]
    ) -> [UnhandledMessageTreeField] {
        var byNumber: [UInt64: UnhandledMessageTreeField] = [:]
        for field in existing + incoming {
            if byNumber[field.fieldNumber] == nil {
                byNumber[field.fieldNumber] = field
            }
        }
        return byNumber.keys.sorted().compactMap { byNumber[$0] }.prefix(maxUnhandledMessageTreeFields).map { $0 }
    }

    static func mergeDocumentArtifacts(
        _ existing: [DecodedDocumentArtifact],
        _ incoming: [DecodedDocumentArtifact]
    ) -> [DecodedDocumentArtifact] {
        var order: [String] = []
        var byKey: [String: DecodedDocumentArtifact] = [:]
        var keyByTitleStub: [String: String] = [:]

        func canonicalKey(for artifact: DecodedDocumentArtifact) -> String {
            let trimmedID = artifact.artifactID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedID.isEmpty { return trimmedID }
            let trimmedKey = artifact.dedupKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedKey.isEmpty { return trimmedKey }
            return documentArtifactDedupKey(
                artifactID: artifact.artifactID,
                title: artifact.title,
                inlineContent: artifact.inlineContent
            )
        }

        for artifact in existing + incoming {
            let rawKey = canonicalKey(for: artifact)
            let trimmedID = artifact.artifactID.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedTitle = artifact.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let isEmptyStub = artifact.inlineContent.isEmpty

            let matchedKey: String?
            if byKey[rawKey] != nil {
                matchedKey = rawKey
            } else if isEmptyStub && trimmedID.isEmpty && !trimmedTitle.isEmpty,
                      let existingKey = order.first(where: { key in
                          guard let candidate = byKey[key] else { return false }
                          return candidate.title.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedTitle
                      }) {
                matchedKey = existingKey
            } else if isEmptyStub && trimmedID.isEmpty && !trimmedTitle.isEmpty,
                      let stubKey = keyByTitleStub[trimmedTitle],
                      byKey[stubKey] != nil {
                matchedKey = stubKey
            } else {
                matchedKey = nil
            }

            if let targetKey = matchedKey, let current = byKey[targetKey] {
                let merged = mergeSingleDocumentArtifact(existing: current, incoming: artifact)
                let newKey = canonicalKey(for: merged)
                if newKey != targetKey, let idx = order.firstIndex(of: targetKey) {
                    byKey.removeValue(forKey: targetKey)
                    order[idx] = newKey
                    byKey[newKey] = merged
                } else {
                    byKey[targetKey] = merged
                }
                if !trimmedTitle.isEmpty {
                    keyByTitleStub.removeValue(forKey: trimmedTitle)
                }
            } else if order.count < maxDocumentArtifacts {
                order.append(rawKey)
                byKey[rawKey] = artifact
                if isEmptyStub && trimmedID.isEmpty && !trimmedTitle.isEmpty {
                    keyByTitleStub[trimmedTitle] = rawKey
                }
            }
        }
        return order.compactMap { byKey[$0] }
    }

    private static func documentContentPreferenceScore(_ content: String) -> Int {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return 0 }
        var score = trimmed.utf8.count
        if trimmed.contains("```") { score -= 100_000 }
        return score
    }

    private static func mergeSingleDocumentArtifact(
        existing: DecodedDocumentArtifact,
        incoming: DecodedDocumentArtifact
    ) -> DecodedDocumentArtifact {
        let incomingHasContent = !incoming.inlineContent.isEmpty
        let existingHasContent = !existing.inlineContent.isEmpty
        let incomingScore = documentContentPreferenceScore(incoming.inlineContent)
        let existingScore = documentContentPreferenceScore(existing.inlineContent)
        let preferIncomingContent: Bool
        if incomingHasContent && existingHasContent {
            preferIncomingContent = incomingScore > existingScore
        } else {
            preferIncomingContent = incomingHasContent || !existingHasContent
        }
        let content = preferIncomingContent ? incoming.inlineContent : existing.inlineContent
        let byteCount = preferIncomingContent
            ? (incoming.contentByteCount > 0 ? incoming.contentByteCount : content.utf8.count)
            : (existing.contentByteCount > 0 ? existing.contentByteCount : content.utf8.count)
        let isHTML = preferIncomingContent ? incoming.isHTML : existing.isHTML
        let artifactID = firstNonEmpty([incoming.artifactID, existing.artifactID]) ?? ""
        let title = firstNonEmpty([incoming.title, existing.title]) ?? ""
        let category = firstNonEmpty([incoming.category, existing.category]) ?? ""
        let fileExtension = firstNonEmpty([incoming.fileExtension ?? "", existing.fileExtension ?? ""])
        let externalURL = firstNonEmpty([incoming.externalURL ?? "", existing.externalURL ?? ""])
        let statusCode = preferIncomingContent
            ? (incoming.statusCode ?? existing.statusCode)
            : (existing.statusCode ?? incoming.statusCode)
        let hasJSONData = incoming.hasJSONData || existing.hasJSONData
        let dedupKey = firstNonEmpty([
            artifactID,
            incoming.dedupKey,
            existing.dedupKey,
        ]) ?? documentArtifactDedupKey(artifactID: artifactID, title: title, inlineContent: content)
        return DecodedDocumentArtifact(
            artifactID: artifactID,
            title: title,
            category: category,
            inlineContent: content,
            contentByteCount: byteCount,
            isHTML: isHTML,
            statusCode: statusCode,
            hasJSONData: hasJSONData,
            dedupKey: dedupKey,
            fileExtension: fileExtension,
            externalURL: externalURL
        )
    }

    static func mergeWebSources(
        _ existing: [DecodedWebSource],
        _ incoming: [DecodedWebSource]
    ) -> [DecodedWebSource] {
        var output: [DecodedWebSource] = []
        var seenKeys: Set<String> = []
        var seenURLs: Set<String> = []
        for source in existing + incoming {
            guard output.count < maxWebSources else { break }
            let urlKey = normalizedWebURL(source.url)
            guard !urlKey.isEmpty else { continue }
            let dedup = source.dedupKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if !dedup.isEmpty, !seenKeys.insert(dedup).inserted { continue }
            if !seenURLs.insert(urlKey).inserted { continue }
            output.append(source)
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

    static func inferACPKind(name: String, action: String) -> String {
        let blob = (name + " " + action).lowercased()
        if blob.contains("search") || blob.contains("google") || blob.contains("web_search") {
            return "search"
        }
        if blob.contains("fetch") || blob.contains("download") || blob.contains("http") {
            return "fetch"
        }
        if blob.contains("read") || blob.contains("list_dir") || blob.contains("list")
            || blob.contains("cat") || blob.contains("open_file")
            || blob.contains("viewing file") || blob.contains("view file") || blob.contains("view_file") {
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
        var acc = ToolCallMergeAccumulator(cap: cap)
        for call in existing + incoming {
            acc.ingest(call)
        }
        return acc.orderedCalls
    }

    /// Merge tool calls without aliasing distinct `tool_call_id`s on a shared `tool_execution_id`.
    struct ToolCallMergeAccumulator {
        var order: [String] = []
        var byID: [String: DecodedToolCall] = [:]
        var callAliases: [String: String] = [:]
        var provisionalExec: [String: String] = [:]
        var provisionalFallbackExec: [String: [String]] = [:]
        var concreteExecOwners: [String: [String]] = [:]
        var fallbackAliases: [String: String] = [:]
        let cap: Int
        /// True only when a new identity was dropped because `order.count` reached `cap`.
        /// Merges into tracked entries and `.dropStub` discards never set this.
        private(set) var truncated = false

        var orderedCalls: [DecodedToolCall] {
            order.compactMap { byID[$0] }
        }

        mutating func ingest(_ call: DecodedToolCall, allowNew: Bool = true) {
            let toolID = call.toolCallId.trimmingCharacters(in: .whitespacesAndNewlines)
            let execution = call.toolExecutionId.trimmingCharacters(in: .whitespacesAndNewlines)
            let execKey = execution.isEmpty ? nil : "exec:\(execution)"

            if !toolID.isEmpty {
                if let canon = callAliases["call:\(toolID)"] {
                    mergeInto(canon, call, preserveFallbackID: canon.hasPrefix("fallback:"))
                    return
                }
                if toolID.hasPrefix("fallback:") {
                    guard allowNew else { return }
                    let canon = toolID
                    callAliases["call:\(toolID)"] = canon
                    if let execKey {
                        recordProvisionalFallback(execKey: execKey, canon: canon)
                    }
                    upsert(canon, call, rewriteToolCallID: true, allowNew: allowNew)
                    return
                }
                if let execKey {
                    if let provCanon = provisionalExec[execKey],
                       let existing = byID[provCanon],
                       existing.toolCallId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       DecodedMediaSupport.compatibleToolCallNames(existing.name, call.name) {
                        mergeInto(provCanon, call)
                        callAliases["call:\(toolID)"] = provCanon
                        provisionalExec.removeValue(forKey: execKey)
                        recordConcreteOwner(execKey: execKey, canon: provCanon)
                        return
                    }
                    if var fbList = provisionalFallbackExec[execKey],
                       let matchIndex = fbList.firstIndex(where: { fbCanon in
                           guard let existing = byID[fbCanon] else { return false }
                           return DecodedMediaSupport.compatibleToolCallNames(existing.name, call.name)
                       }) {
                        let fbCanon = fbList.remove(at: matchIndex)
                        if fbList.isEmpty {
                            provisionalFallbackExec.removeValue(forKey: execKey)
                        } else {
                            provisionalFallbackExec[execKey] = fbList
                        }
                        mergeInto(fbCanon, call, preserveFallbackID: true)
                        callAliases["call:\(toolID)"] = fbCanon
                        recordConcreteOwner(execKey: execKey, canon: fbCanon)
                        return
                    }
                }
                let canon = toolID
                if allowNew {
                    callAliases["call:\(toolID)"] = canon
                    if let execKey {
                        recordConcreteOwner(execKey: execKey, canon: canon)
                    }
                }
                upsert(canon, call, rewriteToolCallID: false, allowNew: allowNew)
                return
            }

            if let execKey {
                if let provCanon = provisionalExec[execKey],
                   let existing = byID[provCanon],
                   DecodedMediaSupport.compatibleToolCallNames(existing.name, call.name) {
                    mergeInto(provCanon, call)
                    return
                }
                let owners = concreteExecOwners[execKey] ?? []
                if owners.count == 1,
                   let owner = owners.first,
                   let existing = byID[owner],
                   DecodedMediaSupport.compatibleToolCallNames(existing.name, call.name) {
                    mergeInto(owner, call, preserveFallbackID: owner.hasPrefix("fallback:"))
                    return
                }
                if owners.isEmpty,
                   provisionalExec[execKey] == nil,
                   (provisionalFallbackExec[execKey]?.isEmpty ?? true),
                   byID[execution] == nil {
                    guard allowNew else { return }
                    let canon = execution
                    provisionalExec[execKey] = canon
                    upsert(canon, call, rewriteToolCallID: false, allowNew: allowNew)
                    return
                }
                let existingOwners: [DecodedToolCall]
                if !owners.isEmpty {
                    existingOwners = owners.compactMap { byID[$0] }
                } else if let provCanon = provisionalExec[execKey], let provCall = byID[provCanon] {
                    existingOwners = [provCall]
                } else if let execCall = byID[execution] {
                    existingOwners = [execCall]
                } else {
                    existingOwners = []
                }
                switch DecodedMediaSupport.resolveSharedExecEmptyCall(call, existingOwners: existingOwners) {
                case .dropStub:
                    return
                case .fallback(let disambiguator):
                    guard allowNew else { return }
                    let canon = DecodedMediaSupport.sharedExecFallbackID(for: call, disambiguator: disambiguator)
                    callAliases["call:\(canon)"] = canon
                    if !(concreteExecOwners[execKey]?.contains(canon) ?? false) {
                        recordProvisionalFallback(execKey: execKey, canon: canon)
                    }
                    upsert(canon, call, rewriteToolCallID: true, allowNew: allowNew)
                    return
                }
            }

            let fb = DecodedMediaSupport.toolCallFallbackKey(for: call)
            if let canon = fallbackAliases[fb] {
                mergeInto(canon, call)
                return
            }
            guard allowNew else { return }
            let canon = call.stableID
            fallbackAliases[fb] = canon
            upsert(canon, call, rewriteToolCallID: false, allowNew: allowNew)
        }

        private mutating func mergeInto(_ canon: String, _ call: DecodedToolCall, preserveFallbackID: Bool = false) {
            guard let existing = byID[canon] else { return }
            var merged = existing.merging(call)
            if preserveFallbackID {
                merged.toolCallId = canon
            }
            byID[canon] = merged
        }

        private mutating func upsert(
            _ canon: String,
            _ call: DecodedToolCall,
            rewriteToolCallID: Bool,
            allowNew: Bool = true
        ) {
            if let existing = byID[canon] {
                var merged = existing.merging(call)
                if rewriteToolCallID {
                    merged.toolCallId = canon
                }
                byID[canon] = merged
            } else if allowNew {
                if order.count < cap {
                    order.append(canon)
                    var stored = call
                    if rewriteToolCallID {
                        stored.toolCallId = canon
                    }
                    byID[canon] = stored
                } else {
                    truncated = true
                }
            }
        }

        private mutating func recordProvisionalFallback(execKey: String, canon: String) {
            var list = provisionalFallbackExec[execKey, default: []]
            if !list.contains(canon) {
                list.append(canon)
            }
            provisionalFallbackExec[execKey] = list
        }

        private mutating func recordConcreteOwner(execKey: String, canon: String) {
            var owners = concreteExecOwners[execKey, default: []]
            if !owners.contains(canon) {
                owners.append(canon)
            }
            concreteExecOwners[execKey] = owners
        }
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
