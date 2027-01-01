import Foundation

private final class TruncationFlag {
    var value = false
    func absorb(_ nested: Bool) {
        if nested { value = true }
    }
}

extension ChatMessageProto {
    private static let maxImages = DecodedMediaSupport.maxImagesPerMessage
    /// Robin / Hydrofoil `Images.Image.image_type` icon values.
    private static let iconImageTypes: Set<UInt64> = [5, 6]

    struct MessageTreeFlags {
        var hasToolConsentBlock = false
        var hasElicitationsBlock = false
        var images: [DecodedGeneratedImage] = []
        var actionCards: [DecodedActionCard] = []
        var followUpSuggestions: DecodedFollowUpSuggestions? = nil
        var documentArtifacts: [DecodedDocumentArtifact] = []
        var unhandledMessageTreeFields: [UnhandledMessageTreeField] = []
        var controlPlaneTruncated = false
        var clearedPriorActionCards = false
        var unparsedConsentAfterLastCard = false
        var missingGeneratedImage = false
    }

    static func decodeMessageTree(
        _ data: Data,
        depth: Int,
        imagesBlockOrdinal: inout Int,
        generationBlockOrdinal: inout Int,
        decodeF13Consent: Bool = RuntimeConfig.decodeF13Consent(),
        limits: ChatMessageDecodeLimits = .default
    ) -> MessageTreeFlags? {
        var flags = MessageTreeFlags()
        var blockCount = 0
        var treeTruncated = false
        let ok = ChatMessageProtoWire.parseNested(
            data,
            depth: depth,
            maxFields: limits.maxNestedFields,
            truncated: &treeTruncated
        ) { field, value in
            guard field == 1, case .bytes(let range) = value else { return }
            guard blockCount < limits.maxBlocksPerTree,
                  let block = ChatMessageProtoWire.nestedSlice(data, range: range) else {
                if blockCount >= limits.maxBlocksPerTree {
                    flags.controlPlaneTruncated = true
                }
                return
            }
            blockCount += 1
            var blockFlags = MessageTreeFlags()
            var blockTruncated = false
            let parsed = ChatMessageProtoWire.parseNested(
                block,
                depth: depth + 1,
                maxFields: limits.maxNestedFields,
                truncated: &blockTruncated
            ) { blockField, blockValue in
                if blockField == 13 {
                    blockFlags.hasToolConsentBlock = true
                }
                if blockField == 52 {
                    blockFlags.hasElicitationsBlock = true
                }
                if !Self.handledMessageTreeFields.contains(blockField)
                    && !Self.knownIgnoredMessageTreeFields.contains(blockField) {
                    let meta = wireMeta(blockValue)
                    blockFlags.unhandledMessageTreeFields = DecodedMediaSupport.mergeUnhandledFields(
                        blockFlags.unhandledMessageTreeFields,
                        [UnhandledMessageTreeField(
                            fieldNumber: blockField,
                            wireType: meta.wireType,
                            byteSize: meta.byteSize
                        )]
                    )
                }
                guard case .bytes(let nestedRange) = blockValue,
                      let nested = ChatMessageProtoWire.nestedSlice(block, range: nestedRange) else { return }
                if blockField == 24 {
                    var cardTruncated = false
                    if let card = decodeActionCardBlock(
                        nested,
                        depth: depth + 2,
                        maxNestedFields: limits.maxNestedFields,
                        truncated: &cardTruncated
                    ) {
                        blockFlags.actionCards.append(card)
                        blockFlags.unparsedConsentAfterLastCard = false
                    } else if cardTruncated {
                        blockFlags.controlPlaneTruncated = true
                    } else if !nested.isEmpty {
                        blockFlags.actionCards = []
                        blockFlags.clearedPriorActionCards = true
                        blockFlags.unparsedConsentAfterLastCard = true
                    }
                } else if blockField == 13 {
                    blockFlags.hasToolConsentBlock = true
                    var consentTruncated = false
                    if decodeF13Consent,
                       let card = decodeToolConsentBlock(
                           nested,
                           depth: depth + 2,
                           maxNestedFields: limits.maxNestedFields,
                           truncated: &consentTruncated
                       ) {
                        blockFlags.actionCards.append(card)
                        blockFlags.unparsedConsentAfterLastCard = false
                    } else if consentTruncated {
                        blockFlags.controlPlaneTruncated = true
                    } else if !nested.isEmpty {
                        blockFlags.actionCards = []
                        blockFlags.clearedPriorActionCards = true
                        blockFlags.unparsedConsentAfterLastCard = true
                    }
                } else if blockField == 2 {
                    let decoded = decodeImagesBlock(
                        nested,
                        depth: depth + 2,
                        blockOrdinal: imagesBlockOrdinal
                    )
                    imagesBlockOrdinal += 1
                    blockFlags.images = DecodedMediaSupport.mergeImages(blockFlags.images, decoded)
                } else if blockField == 21 {
                    let decoded = decodeImageGenerationBlock(
                        nested,
                        depth: depth + 2,
                        blockOrdinal: generationBlockOrdinal
                    )
                    generationBlockOrdinal += 1
                    blockFlags.images = DecodedMediaSupport.mergeImages(blockFlags.images, decoded.images)
                    if decoded.missingImage {
                        blockFlags.missingGeneratedImage = true
                    }
                } else if blockField == 52 {
                    if let suggestions = decodeFollowUpSuggestions(nested, depth: depth + 2) {
                        blockFlags.followUpSuggestions = suggestions
                    }
                } else if blockField == 61 {
                    if let artifact = decodeDocumentArtifact(nested, depth: depth + 2) {
                        blockFlags.documentArtifacts = DecodedMediaSupport.mergeDocumentArtifacts(
                            blockFlags.documentArtifacts,
                            [artifact]
                        )
                    }
                } else if blockField == 62 {
                    if let stub = decodeCanvasArtifactStub(nested, depth: depth + 2) {
                        blockFlags.documentArtifacts = DecodedMediaSupport.mergeDocumentArtifacts(
                            blockFlags.documentArtifacts,
                            [stub]
                        )
                    }
                }
            }
            if blockTruncated {
                blockFlags.controlPlaneTruncated = true
            }
            if parsed {
                if blockFlags.clearedPriorActionCards {
                    flags.actionCards = []
                }
                flags.hasToolConsentBlock = flags.hasToolConsentBlock || blockFlags.hasToolConsentBlock
                flags.hasElicitationsBlock = flags.hasElicitationsBlock || blockFlags.hasElicitationsBlock
                flags.images = DecodedMediaSupport.mergeImages(flags.images, blockFlags.images)
                flags.actionCards.append(contentsOf: blockFlags.actionCards)
                if let suggestions = blockFlags.followUpSuggestions, !suggestions.isEmpty {
                    flags.followUpSuggestions = suggestions
                }
                flags.documentArtifacts = DecodedMediaSupport.mergeDocumentArtifacts(
                    flags.documentArtifacts,
                    blockFlags.documentArtifacts
                )
                flags.unhandledMessageTreeFields = DecodedMediaSupport.mergeUnhandledFields(
                    flags.unhandledMessageTreeFields,
                    blockFlags.unhandledMessageTreeFields
                )
                if blockFlags.clearedPriorActionCards {
                    flags.clearedPriorActionCards = true
                }
                if blockFlags.unparsedConsentAfterLastCard {
                    flags.unparsedConsentAfterLastCard = true
                }
                if !blockFlags.actionCards.isEmpty {
                    flags.unparsedConsentAfterLastCard = false
                }
                if blockFlags.controlPlaneTruncated {
                    flags.controlPlaneTruncated = true
                }
                if blockFlags.missingGeneratedImage {
                    flags.missingGeneratedImage = true
                }
            }
        }
        if treeTruncated {
            flags.controlPlaneTruncated = true
        }
        return ok ? flags : nil
    }

    private struct ToolConsentToolData {
        var name: String = ""
        var title: String = ""
        var description: String = ""
    }

    private struct ToolConsentActionButton {
        var index: Int
        var buttonType: UInt64 = 0
        var label: String = ""
        var actionField: UInt64? = nil
    }

    private struct ToolConsentActionsPayload {
        var title: String = ""
        var body: String = ""
        var buttons: [ToolConsentActionButton] = []
    }

    /// `BlockNode.f13` (`ROBINToolConsentBlock`): app / extension tool consent card.
    /// Returns `nil` for non-interactive or unknown shapes so callers safely fall back to the 4s grace.
    private static func decodeToolConsentBlock(
        _ data: Data,
        depth: Int,
        maxNestedFields: Int,
        truncated: inout Bool
    ) -> DecodedActionCard? {
        var workspaceDenied = false
        var hasNetworkReauth = false
        var toolData: ToolConsentToolData?
        var actions: ToolConsentActionsPayload?
        var localTruncated = false
        let nestedTruncated = TruncationFlag()
        let parsed = ChatMessageProtoWire.parseNested(
            data,
            depth: depth,
            maxFields: maxNestedFields,
            truncated: &localTruncated
        ) { field, value in
            switch field {
            case 2:
                if case .varint(let raw) = value, raw != 0 {
                    workspaceDenied = true
                }
            case 3:
                guard case .bytes(let range) = value,
                      let nested = ChatMessageProtoWire.nestedSlice(data, range: range) else { return }
                var toolTruncated = false
                toolData = decodeToolData(
                    nested,
                    depth: depth + 1,
                    maxNestedFields: maxNestedFields,
                    truncated: &toolTruncated
                )
                nestedTruncated.absorb(toolTruncated)
            case 4:
                guard case .bytes(let range) = value,
                      let nested = ChatMessageProtoWire.nestedSlice(data, range: range) else { return }
                var actionsTruncated = false
                actions = decodeToolConsentActions(
                    nested,
                    depth: depth + 1,
                    maxNestedFields: maxNestedFields,
                    truncated: &actionsTruncated
                )
                nestedTruncated.absorb(actionsTruncated)
            case 6:
                hasNetworkReauth = true
            default:
                break
            }
        }
        if localTruncated || nestedTruncated.value {
            truncated = true
            return nil
        }
        guard parsed, !workspaceDenied, !hasNetworkReauth, let actions else { return nil }

        let explicitAllowActions: Set<UInt64> = [4, 8, 10]
        let nonConsentActions: Set<UInt64> = [5, 6, 7, 9, 11]

        let allowButton = actions.buttons.first { btn in
            guard let action = btn.actionField else { return false }
            return explicitAllowActions.contains(action)
        } ?? actions.buttons.first { btn in
            let isPrimary = btn.buttonType == 1 || btn.buttonType == 3
            guard isPrimary else { return false }
            guard let action = btn.actionField else { return true }
            if action >= 12 { return false }
            return !nonConsentActions.contains(action)
        }

        guard let allowButton else { return nil }
        let allowLabel = allowButton.label.trimmingCharacters(in: .whitespacesAndNewlines)

        let denyButton = actions.buttons.first { btn in
            btn.index != allowButton.index && btn.actionField == 6
        } ?? actions.buttons.first { btn in
            guard btn.index != allowButton.index, btn.buttonType == 2 else { return false }
            return btn.actionField == nil
        }
        guard let denyButton else { return nil }
        let denyLabel = denyButton.label.trimmingCharacters(in: .whitespacesAndNewlines)

        let toolTitle = toolData?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let toolName = toolData?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let toolDesc = toolData?.description.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let title = firstNonEmpty([actions.title, toolTitle, toolName])?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty else {
            return nil
        }
        let body = firstNonEmpty([actions.body, toolDesc])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let targetPath = firstNonEmpty([toolTitle, toolName])?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cardID = "f13:\(toolName.isEmpty ? title : toolName)"
        return DecodedActionCard(
            cardID: cardID,
            title: title,
            body: body,
            allowLabel: allowLabel,
            denyLabel: denyLabel,
            targetPath: targetPath,
            source: .toolConsentF13,
            allowButtonIndex: allowButton.index,
            denyButtonIndex: denyButton.index,
            allowActionField: allowButton.actionField
        )
    }

    private static func decodeToolData(
        _ data: Data,
        depth: Int,
        maxNestedFields: Int,
        truncated: inout Bool
    ) -> ToolConsentToolData? {
        var name = ""
        var title = ""
        var description = ""
        var shortDescription = ""
        var prefToolName = ""
        var displayName = ""
        var displayDesc = ""
        var displayToolName = ""
        var scanTruncated = false
        let nestedTruncated = TruncationFlag()
        let parsed = ChatMessageProtoWire.parseNested(
            data,
            depth: depth,
            maxFields: maxNestedFields,
            truncated: &scanTruncated
        ) { field, value in
            switch field {
            case 1:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    name = string
                }
            case 2:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    title = string
                }
            case 3:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    description = string
                }
            case 13:
                guard case .bytes(let range) = value,
                      let payload = ChatMessageProtoWire.nestedSlice(data, range: range) else { return }
                var payloadTruncated = false
                let payloadFlag = TruncationFlag()
                _ = ChatMessageProtoWire.parseNested(
                    payload,
                    depth: depth + 1,
                    maxFields: maxNestedFields,
                    truncated: &payloadTruncated
                ) { pField, pValue in
                    switch pField {
                    case 1:
                        if case .bytes(let stringRange) = pValue,
                           let string = ChatMessageProtoWire.bestEffortUTF8(payload, range: stringRange) {
                            prefToolName = string
                        }
                    case 3:
                        guard case .bytes(let propsRange) = pValue,
                              let props = ChatMessageProtoWire.nestedSlice(payload, range: propsRange) else { return }
                        var propsTruncated = false
                        _ = ChatMessageProtoWire.parseNested(
                            props,
                            depth: depth + 2,
                            maxFields: maxNestedFields,
                            truncated: &propsTruncated
                        ) { propField, propValue in
                            guard case .bytes(let stringRange) = propValue,
                                  let string = ChatMessageProtoWire.bestEffortUTF8(props, range: stringRange) else { return }
                            switch propField {
                            case 1: displayName = string
                            case 2: displayDesc = string
                            case 4: displayToolName = string
                            default: break
                            }
                        }
                        payloadFlag.absorb(propsTruncated)
                    default:
                        break
                    }
                }
                nestedTruncated.absorb(payloadTruncated || payloadFlag.value)
            case 29:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    shortDescription = string
                }
            default:
                break
            }
        }
        if scanTruncated || nestedTruncated.value { truncated = true }
        guard parsed else { return nil }
        return ToolConsentToolData(
            name: firstNonEmpty([name, prefToolName, displayToolName]) ?? "",
            title: firstNonEmpty([title, displayName]) ?? "",
            description: firstNonEmpty([description, shortDescription, displayDesc]) ?? ""
        )
    }

    private static func decodeToolConsentActions(
        _ data: Data,
        depth: Int,
        maxNestedFields: Int,
        truncated: inout Bool
    ) -> ToolConsentActionsPayload? {
        var title = ""
        var body = ""
        var buttons: [ToolConsentActionButton] = []
        var buttonIndex = 0
        var scanTruncated = false
        let nestedTruncated = TruncationFlag()
        let parsed = ChatMessageProtoWire.parseNested(
            data,
            depth: depth,
            maxFields: maxNestedFields,
            truncated: &scanTruncated
        ) { field, value in
            switch field {
            case 1:
                let currentIndex = buttonIndex
                buttonIndex += 1
                guard case .bytes(let range) = value,
                      let nested = ChatMessageProtoWire.nestedSlice(data, range: range) else { return }
                var buttonTruncated = false
                if let button = decodeToolConsentActionButton(
                    nested,
                    index: currentIndex,
                    depth: depth + 1,
                    maxNestedFields: maxNestedFields,
                    truncated: &buttonTruncated
                ) {
                    buttons.append(button)
                }
                nestedTruncated.absorb(buttonTruncated)
            case 2:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    title = string
                }
            case 3:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    body = string
                }
            default:
                break
            }
        }
        if scanTruncated || nestedTruncated.value { truncated = true }
        guard parsed else { return nil }
        return ToolConsentActionsPayload(title: title, body: body, buttons: buttons)
    }

    private static func decodeToolConsentActionButton(
        _ data: Data,
        index: Int,
        depth: Int,
        maxNestedFields: Int,
        truncated: inout Bool
    ) -> ToolConsentActionButton? {
        var buttonType: UInt64 = 0
        var label = ""
        var actionField: UInt64? = nil
        let parsed = ChatMessageProtoWire.parseNested(
            data,
            depth: depth,
            maxFields: maxNestedFields,
            truncated: &truncated
        ) { field, value in
            switch field {
            case 1:
                if case .varint(let raw) = value {
                    buttonType = raw
                }
            case 2:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    label = string
                }
            case 4...11:
                actionField = field
            case 12...:
                actionField = field
            default:
                break
            }
        }
        guard parsed else { return nil }
        return ToolConsentActionButton(
            index: index,
            buttonType: buttonType,
            label: label,
            actionField: actionField
        )
    }

    /// `BlockNode.f24` action_card_block: `f1` payload with card UI and optional metadata.
    private static func decodeActionCardBlock(
        _ data: Data,
        depth: Int,
        maxNestedFields: Int,
        truncated: inout Bool
    ) -> DecodedActionCard? {
        var payload: Data?
        let parsed = ChatMessageProtoWire.parseNested(
            data,
            depth: depth,
            maxFields: maxNestedFields,
            truncated: &truncated
        ) { field, value in
            if field == 1, case .bytes(let range) = value {
                payload = ChatMessageProtoWire.nestedSlice(data, range: range)
            }
        }
        guard parsed, !truncated, let payload else { return nil }
        return decodeActionCardPayload(payload, depth: depth + 1, maxNestedFields: maxNestedFields, truncated: &truncated)
    }

    private static func decodeActionCardPayload(
        _ data: Data,
        depth: Int,
        maxNestedFields: Int,
        truncated: inout Bool
    ) -> DecodedActionCard? {
        var cardID = ""
        var title = ""
        var body = ""
        var allowLabel = ""
        var denyLabel = ""
        var warningText: String?
        var detailLabel: String?
        var detailText: String?
        var iconName: String?
        var actionKindCode: Int?
        var targetPath: String?
        var scanTruncated = false
        let nestedTruncated = TruncationFlag()
        let parsed = ChatMessageProtoWire.parseNested(
            data,
            depth: depth,
            maxFields: maxNestedFields,
            truncated: &scanTruncated
        ) { field, value in
            switch field {
            case 2:
                guard case .bytes(let range) = value,
                      let nested = ChatMessageProtoWire.nestedSlice(data, range: range) else { return }
                var innerTruncated = false
                _ = ChatMessageProtoWire.parseNested(
                    nested,
                    depth: depth + 1,
                    maxFields: maxNestedFields,
                    truncated: &innerTruncated
                ) { nestedField, nestedValue in
                    if nestedField == 1, case .bytes(let stringRange) = nestedValue,
                       let string = ChatMessageProtoWire.bestEffortUTF8(nested, range: stringRange) {
                        cardID = string
                    }
                }
                nestedTruncated.absorb(innerTruncated)
            case 154:
                guard case .bytes(let range) = value,
                      let ui = ChatMessageProtoWire.nestedSlice(data, range: range) else { return }
                var uiTruncated = false
                decodeActionCardUI(
                    ui,
                    depth: depth + 1,
                    maxNestedFields: maxNestedFields,
                    truncated: &uiTruncated,
                    title: &title,
                    body: &body,
                    allowLabel: &allowLabel,
                    denyLabel: &denyLabel,
                    warningText: &warningText,
                    detailLabel: &detailLabel,
                    detailText: &detailText,
                    iconName: &iconName
                )
                nestedTruncated.absorb(uiTruncated)
            case 166:
                guard case .bytes(let range) = value,
                      let metadata = ChatMessageProtoWire.nestedSlice(data, range: range) else { return }
                var metaTruncated = false
                let metaFlag = TruncationFlag()
                _ = ChatMessageProtoWire.parseNested(
                    metadata,
                    depth: depth + 1,
                    maxFields: maxNestedFields,
                    truncated: &metaTruncated
                ) { nestedField, nestedValue in
                    switch nestedField {
                    case 1:
                        if case .varint(let raw) = nestedValue {
                            actionKindCode = Int(clamping: raw)
                        }
                    case 2:
                        guard case .bytes(let pathRange) = nestedValue,
                              let pathMsg = ChatMessageProtoWire.nestedSlice(metadata, range: pathRange) else { return }
                        var pathTruncated = false
                        _ = ChatMessageProtoWire.parseNested(
                            pathMsg,
                            depth: depth + 2,
                            maxFields: maxNestedFields,
                            truncated: &pathTruncated
                        ) { pathField, pathValue in
                            if pathField == 1, case .bytes(let stringRange) = pathValue,
                               let string = ChatMessageProtoWire.bestEffortUTF8(pathMsg, range: stringRange) {
                                targetPath = string
                            }
                        }
                        metaFlag.absorb(pathTruncated)
                    default:
                        break
                    }
                }
                nestedTruncated.absorb(metaTruncated || metaFlag.value)
            default:
                break
            }
        }
        if scanTruncated || nestedTruncated.value { truncated = true }
        guard parsed, !truncated else { return nil }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedID = cardID.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedID.isEmpty && trimmedTitle.isEmpty && trimmedBody.isEmpty {
            return nil
        }
        return DecodedActionCard(
            cardID: trimmedID,
            title: trimmedTitle,
            body: body,
            allowLabel: allowLabel.trimmingCharacters(in: .whitespacesAndNewlines),
            denyLabel: denyLabel.trimmingCharacters(in: .whitespacesAndNewlines),
            warningText: warningText,
            detailLabel: detailLabel,
            detailText: detailText,
            iconName: iconName,
            actionKindCode: actionKindCode,
            targetPath: targetPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    private static func decodeActionCardUI(
        _ data: Data,
        depth: Int,
        maxNestedFields: Int,
        truncated: inout Bool,
        title: inout String,
        body: inout String,
        allowLabel: inout String,
        denyLabel: inout String,
        warningText: inout String?,
        detailLabel: inout String?,
        detailText: inout String?,
        iconName: inout String?
    ) {
        var scanTruncated = false
        let nestedTruncated = TruncationFlag()
        _ = ChatMessageProtoWire.parseNested(
            data,
            depth: depth,
            maxFields: maxNestedFields,
            truncated: &scanTruncated
        ) { field, value in
            switch field {
            case 2:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    title = string
                }
            case 3:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    body = string
                }
            case 7:
                guard case .bytes(let range) = value,
                      let button = ChatMessageProtoWire.nestedSlice(data, range: range) else { return }
                var allowTruncated = false
                allowLabel = decodeActionCardButtonLabel(
                    button,
                    depth: depth + 1,
                    maxNestedFields: maxNestedFields,
                    truncated: &allowTruncated
                ) ?? allowLabel
                nestedTruncated.absorb(allowTruncated)
            case 9:
                guard case .bytes(let range) = value,
                      let button = ChatMessageProtoWire.nestedSlice(data, range: range) else { return }
                var denyTruncated = false
                denyLabel = decodeActionCardButtonLabel(
                    button,
                    depth: depth + 1,
                    maxNestedFields: maxNestedFields,
                    truncated: &denyTruncated
                ) ?? denyLabel
                nestedTruncated.absorb(denyTruncated)
            case 11:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
                    warningText = trimmed.isEmpty ? nil : string
                }
            case 12:
                guard case .bytes(let range) = value,
                      let box = ChatMessageProtoWire.nestedSlice(data, range: range) else { return }
                var boxTruncated = false
                _ = ChatMessageProtoWire.parseNested(
                    box,
                    depth: depth + 1,
                    maxFields: maxNestedFields,
                    truncated: &boxTruncated
                ) { boxField, boxValue in
                    guard case .bytes(let stringRange) = boxValue,
                          let string = ChatMessageProtoWire.bestEffortUTF8(box, range: stringRange) else { return }
                    let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
                    if boxField == 2, !trimmed.isEmpty {
                        detailLabel = trimmed
                    } else if boxField == 3, !trimmed.isEmpty {
                        detailText = string
                    }
                }
                nestedTruncated.absorb(boxTruncated)
            case 16:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
                    iconName = trimmed.isEmpty ? nil : trimmed
                }
            default:
                break
            }
        }
        if scanTruncated || nestedTruncated.value { truncated = true }
    }

    private static func decodeActionCardButtonLabel(
        _ data: Data,
        depth: Int,
        maxNestedFields: Int,
        truncated: inout Bool
    ) -> String? {
        var primary = ""
        var fallback = ""
        var scanTruncated = false
        let nestedTruncated = TruncationFlag()
        _ = ChatMessageProtoWire.parseNested(
            data,
            depth: depth,
            maxFields: maxNestedFields,
            truncated: &scanTruncated
        ) { field, value in
            switch field {
            case 1:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    primary = string
                }
            case 2:
                guard case .bytes(let range) = value,
                      let nested = ChatMessageProtoWire.nestedSlice(data, range: range) else { return }
                var innerTruncated = false
                _ = ChatMessageProtoWire.parseNested(
                    nested,
                    depth: depth + 1,
                    maxFields: maxNestedFields,
                    truncated: &innerTruncated
                ) { nestedField, nestedValue in
                    if nestedField == 4, case .bytes(let stringRange) = nestedValue,
                       let string = ChatMessageProtoWire.bestEffortUTF8(nested, range: stringRange) {
                        fallback = string
                    }
                }
                nestedTruncated.absorb(innerTruncated)
            case 10:
                break
            default:
                break
            }
        }
        if scanTruncated || nestedTruncated.value { truncated = true }
        return firstNonEmpty([primary, fallback])
    }

    /// `BlockNode.f2` Images: `f1[]` Image.
    /// Image fields: 1 url, 2 description, 5 error_code, 7 image_type, 12 full_size_url, 13 width_px, 14 height_px.
    private static func decodeImagesBlock(
        _ data: Data,
        depth: Int,
        blockOrdinal: Int
    ) -> [DecodedGeneratedImage] {
        var images: [DecodedGeneratedImage] = []
        var itemIndex = 0
        _ = ChatMessageProtoWire.parseNested(data, depth: depth) { field, value in
            guard field == 1, case .bytes(let range) = value else { return }
            let currentIndex = itemIndex
            itemIndex += 1
            guard images.count < maxImages,
                  let imageData = ChatMessageProtoWire.nestedSlice(data, range: range) else { return }
            if let image = decodeImagesImage(
                imageData,
                depth: depth + 1,
                blockOrdinal: blockOrdinal,
                itemIndex: currentIndex
            ) {
                images = DecodedMediaSupport.mergeImages(images, [image])
            }
        }
        return images
    }

    private static func decodeImagesImage(
        _ data: Data,
        depth: Int,
        blockOrdinal: Int,
        itemIndex: Int
    ) -> DecodedGeneratedImage? {
        var url = ""
        var fullSizeURL = ""
        var description = ""
        var errorCode: UInt64 = 0
        var imageType: UInt64 = 0
        var widthPx: Int?
        var heightPx: Int?
        var inlineBytes: Data?
        let parsed = ChatMessageProtoWire.parseNested(data, depth: depth) { field, value in
            switch field {
            case 1:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    url = string
                }
            case 2:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    description = string
                }
            case 5:
                if case .varint(let raw) = value {
                    errorCode = raw
                }
            case 7:
                if case .varint(let raw) = value {
                    imageType = raw
                }
            case 12:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    fullSizeURL = string
                }
            case 13:
                if case .varint(let raw) = value {
                    widthPx = Int(clamping: raw)
                }
            case 14:
                if case .varint(let raw) = value {
                    heightPx = Int(clamping: raw)
                }
            default:
                if case .bytes(let range) = value,
                   let payload = ChatMessageProtoWire.nestedSlice(data, range: range),
                   inlineBytes == nil,
                   payload.count <= DecodedMediaSupport.maxImageBytes,
                   DecodedMediaSupport.sniffMIME(payload) != nil {
                    inlineBytes = payload
                }
            }
        }
        guard parsed else { return nil }
        if iconImageTypes.contains(imageType) { return nil }
        if errorCode != 0 { return nil }
        let validatedURL = DecodedMediaSupport.validatedHTTPURL(fullSizeURL)
            ?? DecodedMediaSupport.validatedHTTPURL(url)
        return DecodedMediaSupport.makeImage(
            url: validatedURL,
            data: inlineBytes,
            mimeType: nil,
            altText: description,
            widthPx: widthPx,
            heightPx: heightPx,
            blockSource: "f19.f2",
            blockOrdinal: blockOrdinal,
            itemIndex: itemIndex
        )
    }

    /// `BlockNode.f21` ImageGenerationBlock: `f1[]` GeneratedImage.
    /// GeneratedImage (Robin/Hydrofoil): 1 image_url, 2 download_url, 4 has_error, 5 is_pending,
    /// 12 image_metadata, 14 image_size. GeneratedImageMetadata.f2 = prompt. ImageSize: 1 width, 2 height.
    private enum GeneratedImageDecodeResult {
        case image(DecodedGeneratedImage)
        case pending
        case error
        case skipped
    }

    private static func decodeImageGenerationBlock(
        _ data: Data,
        depth: Int,
        blockOrdinal: Int
    ) -> (images: [DecodedGeneratedImage], missingImage: Bool) {
        var images: [DecodedGeneratedImage] = []
        var missingImage = false
        var itemIndex = 0
        _ = ChatMessageProtoWire.parseNested(data, depth: depth) { field, value in
            guard field == 1, case .bytes(let range) = value else { return }
            let currentIndex = itemIndex
            itemIndex += 1
            guard let imageData = ChatMessageProtoWire.nestedSlice(data, range: range) else { return }
            switch decodeGeneratedImage(
                imageData,
                depth: depth + 1,
                blockOrdinal: blockOrdinal,
                itemIndex: currentIndex
            ) {
            case .image(let image):
                if images.count < maxImages {
                    images = DecodedMediaSupport.mergeImages(images, [image])
                }
            case .error:
                missingImage = true
            case .pending, .skipped:
                break
            }
        }
        return (images, missingImage)
    }

    private static func decodeGeneratedImage(
        _ data: Data,
        depth: Int,
        blockOrdinal: Int,
        itemIndex: Int
    ) -> GeneratedImageDecodeResult {
        var imageURL = ""
        var downloadURL = ""
        var hasError = false
        var isPending = false
        var prompt = ""
        var widthPx: Int?
        var heightPx: Int?
        var inlineBytes: Data?
        let parsed = ChatMessageProtoWire.parseNested(data, depth: depth) { field, value in
            switch field {
            case 1:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    imageURL = string
                }
            case 2:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    downloadURL = string
                }
            case 4:
                if case .varint(let raw) = value {
                    hasError = raw != 0
                }
            case 5:
                if case .varint(let raw) = value {
                    isPending = raw != 0
                }
            case 12:
                if case .bytes(let range) = value,
                   let metadata = ChatMessageProtoWire.nestedSlice(data, range: range) {
                    prompt = decodeGeneratedImagePrompt(metadata, depth: depth + 1) ?? prompt
                }
            case 14:
                if case .bytes(let range) = value,
                   let size = ChatMessageProtoWire.nestedSlice(data, range: range) {
                    let dims = decodeImageSize(size, depth: depth + 1)
                    widthPx = dims.width ?? widthPx
                    heightPx = dims.height ?? heightPx
                }
            default:
                if case .bytes(let range) = value,
                   let payload = ChatMessageProtoWire.nestedSlice(data, range: range),
                   inlineBytes == nil,
                   payload.count <= DecodedMediaSupport.maxImageBytes,
                   DecodedMediaSupport.sniffMIME(payload) != nil {
                    inlineBytes = payload
                }
            }
        }
        guard parsed else { return .skipped }
        if hasError { return .error }
        if isPending { return .pending }
        let validatedURL = DecodedMediaSupport.validatedHTTPURL(downloadURL)
            ?? DecodedMediaSupport.validatedHTTPURL(imageURL)
        guard let image = DecodedMediaSupport.makeImage(
            url: validatedURL,
            data: inlineBytes,
            mimeType: nil,
            altText: prompt,
            widthPx: widthPx,
            heightPx: heightPx,
            blockSource: "f19.f21",
            blockOrdinal: blockOrdinal,
            itemIndex: itemIndex
        ) else {
            return .skipped
        }
        return .image(image)
    }

    private static func decodeGeneratedImagePrompt(_ data: Data, depth: Int) -> String? {
        var prompt = ""
        let parsed = ChatMessageProtoWire.parseNested(data, depth: depth) { field, value in
            if field == 2, case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                prompt = string
            }
        }
        guard parsed else { return nil }
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func decodeImageSize(_ data: Data, depth: Int) -> (width: Int?, height: Int?) {
        var width: Int?
        var height: Int?
        _ = ChatMessageProtoWire.parseNested(data, depth: depth) { field, value in
            if field == 1, case .varint(let raw) = value {
                width = Int(clamping: raw)
            }
            if field == 2, case .varint(let raw) = value {
                height = Int(clamping: raw)
            }
        }
        return (width, height)
    }

    private static func wireMeta(_ value: ProtobufWireValue) -> (wireType: UInt64, byteSize: Int) {
        switch value {
        case .varint:
            return (0, 0)
        case .fixed64:
            return (1, 8)
        case .bytes(let range):
            return (2, range.count)
        case .fixed32:
            return (5, 4)
        }
    }

    /// `BlockNode.f52` follow-up suggestion chips.
    private static func decodeFollowUpSuggestions(_ data: Data, depth: Int) -> DecodedFollowUpSuggestions? {
        var items: [DecodedSuggestionItem] = []
        var question = ""
        var header = ""
        var isMultiSelect = false
        let parsed = ChatMessageProtoWire.parseNested(data, depth: depth) { field, value in
            switch field {
            case 1:
                guard items.count < DecodedMediaSupport.maxFollowUpItems else { return }
                guard case .bytes(let range) = value else { return }
                if let nested = ChatMessageProtoWire.nestedSlice(data, range: range),
                   let item = decodeSuggestionItem(nested, depth: depth + 1) {
                    items.append(item)
                } else if let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        items.append(DecodedSuggestionItem(label: trimmed, prompt: trimmed, description: ""))
                    }
                }
            case 2:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    question = string
                }
            case 3:
                if case .bytes(let range) = value, let nested = ChatMessageProtoWire.nestedSlice(data, range: range) {
                    _ = ChatMessageProtoWire.parseNested(nested, depth: depth + 1) { nestedField, nestedValue in
                        if nestedField == 1, case .bytes(let stringRange) = nestedValue,
                           let string = ChatMessageProtoWire.bestEffortUTF8(nested, range: stringRange) {
                            header = string
                        }
                    }
                    if header.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                        header = string
                    }
                }
            case 4:
                if case .varint(let raw) = value {
                    isMultiSelect = raw != 0
                }
            default:
                break
            }
        }
        guard parsed else { return nil }
        let trimmedHeader = firstNonEmpty([header, question]) ?? ""
        let suggestions = DecodedFollowUpSuggestions(
            header: trimmedHeader.trimmingCharacters(in: .whitespacesAndNewlines),
            items: items,
            isMultiSelect: isMultiSelect,
            dedupKey: ""
        )
        guard !suggestions.isEmpty else { return nil }
        var keyed = suggestions
        keyed.dedupKey = DecodedMediaSupport.followUpDedupKey(keyed)
        return keyed
    }

    private static func decodeSuggestionItem(_ data: Data, depth: Int) -> DecodedSuggestionItem? {
        var label = ""
        var prompt = ""
        var description = ""
        let parsed = ChatMessageProtoWire.parseNested(data, depth: depth) { field, value in
            switch field {
            case 1:
                if case .bytes(let range) = value, let nested = ChatMessageProtoWire.nestedSlice(data, range: range) {
                    _ = ChatMessageProtoWire.parseNested(nested, depth: depth + 1) { nestedField, nestedValue in
                        if nestedField == 1, case .bytes(let stringRange) = nestedValue,
                           let string = ChatMessageProtoWire.bestEffortUTF8(nested, range: stringRange) {
                            label = string
                        }
                    }
                    if label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                        label = string
                    }
                }
            case 2:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    prompt = string
                }
            case 3:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    description = string
                }
            default:
                break
            }
        }
        guard parsed else { return nil }
        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedDescription = description.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedLabel.isEmpty && trimmedPrompt.isEmpty && trimmedDescription.isEmpty {
            return nil
        }
        return DecodedSuggestionItem(
            label: trimmedLabel.isEmpty ? trimmedPrompt : trimmedLabel,
            prompt: trimmedPrompt,
            description: trimmedDescription
        )
    }

    /// `BlockNode.f61` canvas / document artifact.
    private static func decodeDocumentArtifact(_ data: Data, depth: Int) -> DecodedDocumentArtifact? {
        var title = ""
        var inlineContent = ""
        var statusCode: UInt64?
        var artifactID = ""
        var jsonData = ""
        var category = ""
        let parsed = ChatMessageProtoWire.parseNested(data, depth: depth) { field, value in
            switch field {
            case 1:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    title = string
                }
            case 2:
                guard case .bytes(let range) = value,
                      let nested = ChatMessageProtoWire.nestedSlice(data, range: range) else { return }
                _ = ChatMessageProtoWire.parseNested(nested, depth: depth + 1) { nestedField, nestedValue in
                    switch nestedField {
                    case 1:
                        if case .bytes(let stringRange) = nestedValue,
                           let string = ChatMessageProtoWire.bestEffortUTF8(nested, range: stringRange) {
                            inlineContent = string
                        }
                    case 3:
                        if case .varint(let raw) = nestedValue {
                            statusCode = raw
                        }
                    case 8:
                        if case .bytes(let stringRange) = nestedValue,
                           let string = ChatMessageProtoWire.bestEffortUTF8(nested, range: stringRange) {
                            artifactID = string
                        }
                    default:
                        break
                    }
                }
            case 3:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    jsonData = string
                }
            case 4:
                guard case .bytes(let range) = value,
                      let nested = ChatMessageProtoWire.nestedSlice(data, range: range) else { return }
                _ = ChatMessageProtoWire.parseNested(nested, depth: depth + 1) { nestedField, nestedValue in
                    if nestedField == 1, case .bytes(let stringRange) = nestedValue,
                       let string = ChatMessageProtoWire.bestEffortUTF8(nested, range: stringRange) {
                        category = string
                    }
                }
            default:
                break
            }
        }
        guard parsed else { return nil }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedID = artifactID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCategory = category.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedTitle.isEmpty && trimmedID.isEmpty && inlineContent.isEmpty {
            return nil
        }
        let byteCount = inlineContent.utf8.count
        return DecodedDocumentArtifact(
            artifactID: trimmedID,
            title: trimmedTitle,
            category: trimmedCategory,
            inlineContent: inlineContent,
            contentByteCount: byteCount,
            isHTML: DecodedMediaSupport.looksLikeHTML(inlineContent),
            statusCode: statusCode,
            hasJSONData: !jsonData.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            dedupKey: DecodedMediaSupport.documentArtifactDedupKey(
                artifactID: trimmedID,
                title: trimmedTitle,
                inlineContent: inlineContent
            )
        )
    }

    /// `BlockNode.f62` Canvas artifact stub (paired with top-level `f38` payload when present).
    /// Empirical shape (`pk=508`): `f1` artifact ID/filename, `f2` title, `f3` varint status.
    private static func decodeCanvasArtifactStub(_ data: Data, depth: Int) -> DecodedDocumentArtifact? {
        var artifactID = ""
        var title = ""
        var statusCode: UInt64?
        let parsed = ChatMessageProtoWire.parseNested(data, depth: depth) { field, value in
            switch field {
            case 1:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    artifactID = string
                }
            case 2:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    title = string
                }
            case 3:
                if case .varint(let raw) = value {
                    statusCode = raw
                }
            default:
                break
            }
        }
        guard parsed else { return nil }
        let trimmedID = artifactID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedID.isEmpty && trimmedTitle.isEmpty {
            return nil
        }
        let extHint = DecodedMediaSupport.extensionFromFilename(trimmedID)
        let loweredExt = extHint?.lowercased()
        return DecodedDocumentArtifact(
            artifactID: trimmedID,
            title: trimmedTitle,
            category: "",
            inlineContent: "",
            contentByteCount: 0,
            isHTML: loweredExt == "html" || loweredExt == "htm",
            statusCode: statusCode,
            hasJSONData: false,
            dedupKey: DecodedMediaSupport.documentArtifactDedupKey(
                artifactID: trimmedID,
                title: trimmedTitle,
                inlineContent: ""
            ),
            fileExtension: extHint,
            externalURL: nil
        )
    }

    private static func firstNonEmpty(_ candidates: [String]) -> String? {
        for candidate in candidates
            where !candidate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return candidate
        }
        return nil
    }
}
