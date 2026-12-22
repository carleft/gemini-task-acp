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

/// Origin block for a decoded consent/action card.
public enum DecodedActionCardSource: String, Equatable, Sendable {
    case actionCardF24
    case toolConsentF13
}

/// Permission semantics derived strictly from DB `source` and `f13.f4.f1[].actionField`.
public enum ToolConsentActionSemantics: String, Equatable, Sendable {
    /// Normal in-task tool / folder / command authorization (`f24` or `f13` with `allowActionField == nil`).
    case inTaskTool
    /// `f13.f4.f1[].f4` (`showConsentDialogAction`).
    case showConsentDialog
    /// `f13.f4.f1[].f8` (`connectAction`).
    case connectExternalApp
    /// `f13.f4.f1[].f10` (`updateSettingsAction`).
    case updateSettings

    public var isHostLevelConsent: Bool {
        switch self {
        case .inTaskTool:
            return false
        case .showConsentDialog, .connectExternalApp, .updateSettings:
            return true
        }
    }

    public static func resolve(
        source: DecodedActionCardSource,
        allowActionField: UInt64?
    ) -> ToolConsentActionSemantics {
        guard source == .toolConsentF13, let field = allowActionField else {
            return .inTaskTool
        }
        switch field {
        case 4:
            return .showConsentDialog
        case 8:
            return .connectExternalApp
        case 10:
            return .updateSettings
        default:
            return .inTaskTool
        }
    }
}

/// One `f19.f1.f24` action / consent card or `f19.f1.f13` tool consent block decoded from an assistant chat row.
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
    public var source: DecodedActionCardSource
    /// 0-based button index in `f13.f4.f1[]`, corresponding to `ToolConsentActionButton_<index>`.
    public var allowButtonIndex: Int?
    /// 0-based button index in `f13.f4.f1[]`, corresponding to `ToolConsentActionButton_<index>`.
    public var denyButtonIndex: Int?
    /// Protobuf `oneof action` field number (`4` / `8` / `10` etc.) for the allow button in `f13.f4.f1[]`.
    public var allowActionField: UInt64?

    public var actionSemantics: ToolConsentActionSemantics {
        ToolConsentActionSemantics.resolve(source: source, allowActionField: allowActionField)
    }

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
        targetPath: String? = nil,
        source: DecodedActionCardSource = .actionCardF24,
        allowButtonIndex: Int? = nil,
        denyButtonIndex: Int? = nil,
        allowActionField: UInt64? = nil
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
        self.source = source
        self.allowButtonIndex = allowButtonIndex
        self.denyButtonIndex = denyButtonIndex
        self.allowActionField = allowActionField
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
