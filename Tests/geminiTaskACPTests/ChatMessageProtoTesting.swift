import Foundation

extension ChatMessageProto {
    static func encodeForTesting(
        messageUUID: String,
        sender: UInt64 = 2,
        text: String,
        chatUUID: String,
        extraVarints: [UInt64: UInt64] = [:],
        activityBlocks: Int = 0,
        timestamp: UInt64? = nil,
        role: ChatMessageRole? = nil,
        segmentType: ChatMessageSegmentType? = nil,
        completenessState: ChatMessageCompletenessState? = nil,
        abortReason: ChatMessageAbortReason? = nil,
        wasStopped: Bool? = nil,
        deliveryStatus: ChatMessageDeliveryStatus? = nil,
        messageTree: Data? = nil,
        thinkingStates: [Data] = [],
        remyProcessingStates: [Data] = [],
        webSources: [Data] = [],
        modelAttributionName: String? = nil,
        modelDisplayName: String? = nil,
        turnPairUserUUID: String? = nil,
        turnPairAssistantUUID: String? = nil,
        canvasArtifacts: [Data] = []
    ) -> Data {
        var data = Data()
        ProtobufWireWriter.appendString(1, messageUUID, to: &data)
        ProtobufWireWriter.appendVarintField(2, sender, to: &data)
        ProtobufWireWriter.appendString(3, text, to: &data)
        ProtobufWireWriter.appendString(5, chatUUID, to: &data)
        if let deliveryStatus {
            ProtobufWireWriter.appendBytes(9, encodeDeliveryStatusForTesting(deliveryStatus), to: &data)
        }
        if let role {
            ProtobufWireWriter.appendVarintField(10, role.rawValue, to: &data)
        }
        if let timestamp {
            ProtobufWireWriter.appendVarintField(13, timestamp, to: &data)
        }
        if let segmentType {
            ProtobufWireWriter.appendVarintField(16, segmentType.rawValue, to: &data)
        }
        if let messageTree {
            ProtobufWireWriter.appendBytes(19, messageTree, to: &data)
        }
        for state in thinkingStates {
            ProtobufWireWriter.appendBytes(21, state, to: &data)
        }
        for source in webSources {
            ProtobufWireWriter.appendBytes(22, source, to: &data)
        }
        if turnPairUserUUID != nil || turnPairAssistantUUID != nil {
            var pair = Data()
            if let turnPairUserUUID {
                ProtobufWireWriter.appendString(1, turnPairUserUUID, to: &pair)
            }
            if let turnPairAssistantUUID {
                ProtobufWireWriter.appendString(2, turnPairAssistantUUID, to: &pair)
            }
            ProtobufWireWriter.appendBytes(26, pair, to: &data)
        }
        if let modelAttributionName {
            ProtobufWireWriter.appendString(28, modelAttributionName, to: &data)
        }
        if let wasStopped {
            ProtobufWireWriter.appendVarintField(29, wasStopped ? 1 : 0, to: &data)
        }
        for state in remyProcessingStates {
            ProtobufWireWriter.appendBytes(31, state, to: &data)
        }
        if let completenessState {
            ProtobufWireWriter.appendVarintField(32, completenessState.rawValue, to: &data)
        }
        for canvas in canvasArtifacts {
            ProtobufWireWriter.appendBytes(38, canvas, to: &data)
        }
        if let abortReason {
            ProtobufWireWriter.appendVarintField(41, abortReason.rawValue, to: &data)
        }
        if let modelDisplayName {
            ProtobufWireWriter.appendString(47, modelDisplayName, to: &data)
        }
        for fieldNumber in extraVarints.keys.sorted() {
            ProtobufWireWriter.appendVarintField(fieldNumber, extraVarints[fieldNumber] ?? 0, to: &data)
        }
        for _ in 0..<max(0, activityBlocks) {
            ProtobufWireWriter.appendBytes(31, Data(), to: &data)
        }
        return data
    }

    static func encodeDeliveryStatusForTesting(_ status: ChatMessageDeliveryStatus) -> Data {
        var data = Data()
        switch status {
        case .unspecified:
            break
        case .pending(let retryCount):
            var pending = Data()
            ProtobufWireWriter.appendVarintField(1, UInt64(max(0, retryCount)), to: &pending)
            ProtobufWireWriter.appendBytes(1, pending, to: &data)
        case .delivered(let messageIndex):
            var delivered = Data()
            ProtobufWireWriter.appendVarintField(1, UInt64(max(0, messageIndex)), to: &delivered)
            ProtobufWireWriter.appendBytes(2, delivered, to: &data)
        case .failed(let message, let retryable, let isAuthError):
            var failed = Data()
            ProtobufWireWriter.appendString(1, message, to: &failed)
            ProtobufWireWriter.appendVarintField(2, retryable ? 1 : 0, to: &failed)
            ProtobufWireWriter.appendVarintField(4, isAuthError ? 1 : 0, to: &failed)
            ProtobufWireWriter.appendBytes(3, failed, to: &data)
        }
        return data
    }

    static func encodeMessageTreeBlocksForTesting(blockCount: Int, consentAtIndex: Int? = nil) -> Data {
        var tree = Data()
        for index in 0..<max(0, blockCount) {
            var block = Data()
            if consentAtIndex == index {
                ProtobufWireWriter.appendBytes(13, Data(), to: &block)
            }
            ProtobufWireWriter.appendBytes(1, block, to: &tree)
        }
        return tree
    }

    static func encodeMessageTreeForTesting(
        hasToolConsentBlock: Bool = false,
        hasElicitationsBlock: Bool = false
    ) -> Data {
        var tree = Data()
        if hasToolConsentBlock {
            var block = Data()
            ProtobufWireWriter.appendBytes(13, Data(), to: &block)
            ProtobufWireWriter.appendBytes(1, block, to: &tree)
        }
        if hasElicitationsBlock {
            var block = Data()
            ProtobufWireWriter.appendBytes(52, Data(), to: &block)
            ProtobufWireWriter.appendBytes(1, block, to: &tree)
        }
        return tree
    }

    static func encodeThinkingStateForTesting(
        header: String? = nil,
        body: String? = nil,
        snippet: String? = nil,
        steps: [Data] = []
    ) -> Data {
        var data = Data()
        if let header {
            ProtobufWireWriter.appendString(1, header, to: &data)
        }
        if let body {
            ProtobufWireWriter.appendString(2, body, to: &data)
        }
        if let snippet {
            ProtobufWireWriter.appendString(4, snippet, to: &data)
        }
        if !steps.isEmpty {
            var thoughts = Data()
            for step in steps {
                ProtobufWireWriter.appendBytes(3, step, to: &thoughts)
            }
            ProtobufWireWriter.appendBytes(7, thoughts, to: &data)
        }
        return data
    }

    static func encodeThoughtStepForTesting(
        header: String? = nil,
        toolHeader: String? = nil,
        toolName: String? = nil,
        body: String? = nil
    ) -> Data {
        var data = Data()
        if let header {
            ProtobufWireWriter.appendString(1, header, to: &data)
        }
        if let body {
            ProtobufWireWriter.appendString(2, body, to: &data)
        }
        if let toolHeader {
            ProtobufWireWriter.appendString(3, toolHeader, to: &data)
        }
        if let toolName {
            ProtobufWireWriter.appendString(4, toolName, to: &data)
        }
        return data
    }

    static func encodeRemyProcessingStateForTesting(
        toolCalls: [(summary: String?, explanation: String?, name: String?)] = [],
        detailedToolCalls: [DecodedToolCall] = [],
        modelThoughtSummary: String? = nil,
        goalStatus: RemyGoalStatus? = nil,
        modelThoughtText: String? = nil,
        milestoneSummaries: [String] = [],
        summary: String? = nil,
        browserActuationState: UInt64? = nil,
        isTaskComplete: Bool = false
    ) -> Data {
        var data = Data()
        for call in toolCalls {
            var callData = Data()
            if let explanation = call.explanation {
                ProtobufWireWriter.appendString(1, explanation, to: &callData)
            }
            if let summary = call.summary {
                ProtobufWireWriter.appendString(2, summary, to: &callData)
            }
            if let name = call.name {
                ProtobufWireWriter.appendString(5, name, to: &callData)
            }
            ProtobufWireWriter.appendBytes(1, callData, to: &data)
        }
        for call in detailedToolCalls {
            ProtobufWireWriter.appendBytes(1, encodeRemyToolCallForTesting(call), to: &data)
        }
        if let modelThoughtSummary {
            ProtobufWireWriter.appendString(4, modelThoughtSummary, to: &data)
        }
        if let goalStatus {
            var goalData = Data()
            ProtobufWireWriter.appendVarintField(1, goalStatus.rawValue, to: &goalData)
            ProtobufWireWriter.appendBytes(5, goalData, to: &data)
        }
        if modelThoughtText != nil || !milestoneSummaries.isEmpty {
            var summaryData = Data()
            if let modelThoughtText {
                ProtobufWireWriter.appendString(1, modelThoughtText, to: &summaryData)
            }
            for milestone in milestoneSummaries {
                var milestoneData = Data()
                ProtobufWireWriter.appendString(3, milestone, to: &milestoneData)
                ProtobufWireWriter.appendBytes(5, milestoneData, to: &summaryData)
            }
            ProtobufWireWriter.appendBytes(6, summaryData, to: &data)
        }
        if let summary {
            ProtobufWireWriter.appendString(10, summary, to: &data)
        }
        if let browserActuationState {
            var actuationState = Data()
            ProtobufWireWriter.appendVarintField(1, browserActuationState, to: &actuationState)
            var update = Data()
            ProtobufWireWriter.appendBytes(2, actuationState, to: &update)
            ProtobufWireWriter.appendBytes(12, update, to: &data)
        }
        if isTaskComplete {
            ProtobufWireWriter.appendVarintField(14, 1, to: &data)
        }
        return data
    }

    static func encodeRemyToolCallForTesting(_ call: DecodedToolCall) -> Data {
        var data = Data()
        if !call.explanation.isEmpty {
            ProtobufWireWriter.appendString(1, call.explanation, to: &data)
        }
        if !call.summary.isEmpty {
            ProtobufWireWriter.appendString(2, call.summary, to: &data)
        }
        if !call.action.isEmpty {
            ProtobufWireWriter.appendString(3, call.action, to: &data)
        }
        if call.toolCallType != 0 {
            ProtobufWireWriter.appendVarintField(4, UInt64(max(0, call.toolCallType)), to: &data)
        }
        if !call.name.isEmpty {
            ProtobufWireWriter.appendString(5, call.name, to: &data)
        }
        if !call.toolExecutionId.isEmpty {
            ProtobufWireWriter.appendString(9, call.toolExecutionId, to: &data)
        }
        if !call.toolCallId.isEmpty {
            ProtobufWireWriter.appendString(10, call.toolCallId, to: &data)
        }
        for url in call.sourceURLs {
            ProtobufWireWriter.appendString(11, url, to: &data)
        }
        if !call.phaseId.isEmpty {
            ProtobufWireWriter.appendString(12, call.phaseId, to: &data)
        }
        let permissionNamespace = call.permissionNamespace ?? ""
        let permissionName = call.permissionName ?? ""
        if !permissionNamespace.isEmpty || !permissionName.isEmpty {
            var inner = Data()
            if let namespace = call.permissionNamespace, !namespace.isEmpty {
                ProtobufWireWriter.appendString(1, namespace, to: &inner)
            }
            if let name = call.permissionName, !name.isEmpty {
                ProtobufWireWriter.appendString(2, name, to: &inner)
            }
            var permission = Data()
            ProtobufWireWriter.appendBytes(1, inner, to: &permission)
            ProtobufWireWriter.appendBytes(8, permission, to: &data)
        }
        return data
    }

    static func encodeActionCardBlockForTesting(
        cardID: String,
        title: String,
        body: String,
        allowLabel: String,
        denyLabel: String,
        warningText: String? = nil,
        detailIcon: String? = nil,
        detailLabel: String? = nil,
        detailText: String? = nil,
        iconName: String? = nil,
        stateFlag: UInt64? = nil,
        actionKindCode: UInt64? = nil,
        targetPath: String? = nil,
        allowResolved: String? = nil,
        denyResolved: String? = nil
    ) -> Data {
        var cardIDMsg = Data()
        ProtobufWireWriter.appendString(1, cardID, to: &cardIDMsg)

        var allow = Data()
        ProtobufWireWriter.appendString(1, allowLabel, to: &allow)
        if let allowResolved {
            ProtobufWireWriter.appendString(10, allowResolved, to: &allow)
        }
        var deny = Data()
        ProtobufWireWriter.appendString(1, denyLabel, to: &deny)
        if let denyResolved {
            ProtobufWireWriter.appendString(10, denyResolved, to: &deny)
        }

        var ui = Data()
        ProtobufWireWriter.appendString(2, title, to: &ui)
        ProtobufWireWriter.appendString(3, body, to: &ui)
        ProtobufWireWriter.appendBytes(7, allow, to: &ui)
        ProtobufWireWriter.appendBytes(9, deny, to: &ui)
        if let stateFlag {
            ProtobufWireWriter.appendVarintField(10, stateFlag, to: &ui)
        }
        if let warningText {
            ProtobufWireWriter.appendString(11, warningText, to: &ui)
        }
        if detailIcon != nil || detailLabel != nil || detailText != nil {
            var box = Data()
            if let detailIcon {
                ProtobufWireWriter.appendString(1, detailIcon, to: &box)
            }
            if let detailLabel {
                ProtobufWireWriter.appendString(2, detailLabel, to: &box)
            }
            if let detailText {
                ProtobufWireWriter.appendString(3, detailText, to: &box)
            }
            ProtobufWireWriter.appendBytes(12, box, to: &ui)
        }
        if let iconName {
            ProtobufWireWriter.appendString(16, iconName, to: &ui)
        }

        var payload = Data()
        ProtobufWireWriter.appendBytes(2, cardIDMsg, to: &payload)
        ProtobufWireWriter.appendBytes(154, ui, to: &payload)
        if actionKindCode != nil || targetPath != nil {
            var metadata = Data()
            if let actionKindCode {
                ProtobufWireWriter.appendVarintField(1, actionKindCode, to: &metadata)
            }
            if let targetPath {
                var pathMsg = Data()
                ProtobufWireWriter.appendString(1, targetPath, to: &pathMsg)
                ProtobufWireWriter.appendBytes(2, pathMsg, to: &metadata)
            }
            ProtobufWireWriter.appendBytes(166, metadata, to: &payload)
        }

        var block = Data()
        ProtobufWireWriter.appendBytes(1, payload, to: &block)
        var treeBlock = Data()
        ProtobufWireWriter.appendBytes(24, block, to: &treeBlock)
        var tree = Data()
        ProtobufWireWriter.appendBytes(1, treeBlock, to: &tree)
        return tree
    }

    static func encodeImagesBlockForTesting(
        images: [(
            url: String?,
            fullSizeURL: String?,
            description: String?,
            imageType: UInt64,
            errorCode: UInt64,
            widthPx: Int?,
            heightPx: Int?,
            inlineBytes: Data?
        )]
    ) -> Data {
        var block = Data()
        var imagesMsg = Data()
        for image in images {
            var item = Data()
            if let url = image.url {
                ProtobufWireWriter.appendString(1, url, to: &item)
            }
            if let description = image.description {
                ProtobufWireWriter.appendString(2, description, to: &item)
            }
            if image.errorCode != 0 {
                ProtobufWireWriter.appendVarintField(5, image.errorCode, to: &item)
            }
            if image.imageType != 0 {
                ProtobufWireWriter.appendVarintField(7, image.imageType, to: &item)
            }
            if let fullSizeURL = image.fullSizeURL {
                ProtobufWireWriter.appendString(12, fullSizeURL, to: &item)
            }
            if let widthPx = image.widthPx {
                ProtobufWireWriter.appendVarintField(13, UInt64(max(0, widthPx)), to: &item)
            }
            if let heightPx = image.heightPx {
                ProtobufWireWriter.appendVarintField(14, UInt64(max(0, heightPx)), to: &item)
            }
            if let inlineBytes = image.inlineBytes {
                ProtobufWireWriter.appendBytes(15, inlineBytes, to: &item)
            }
            ProtobufWireWriter.appendBytes(1, item, to: &imagesMsg)
        }
        ProtobufWireWriter.appendBytes(2, imagesMsg, to: &block)
        var tree = Data()
        ProtobufWireWriter.appendBytes(1, block, to: &tree)
        return tree
    }

    static func encodeImageGenerationBlockForTesting(
        images: [(
            imageURL: String?,
            downloadURL: String?,
            hasError: Bool,
            isPending: Bool,
            prompt: String?,
            widthPx: Int?,
            heightPx: Int?,
            inlineBytes: Data?
        )]
    ) -> Data {
        var block = Data()
        var generation = Data()
        for image in images {
            var item = Data()
            if let imageURL = image.imageURL {
                ProtobufWireWriter.appendString(1, imageURL, to: &item)
            }
            if let downloadURL = image.downloadURL {
                ProtobufWireWriter.appendString(2, downloadURL, to: &item)
            }
            if image.hasError {
                ProtobufWireWriter.appendVarintField(4, 1, to: &item)
            }
            if image.isPending {
                ProtobufWireWriter.appendVarintField(5, 1, to: &item)
            }
            if let prompt = image.prompt {
                var metadata = Data()
                ProtobufWireWriter.appendString(2, prompt, to: &metadata)
                ProtobufWireWriter.appendBytes(12, metadata, to: &item)
            }
            if image.widthPx != nil || image.heightPx != nil {
                var size = Data()
                if let widthPx = image.widthPx {
                    ProtobufWireWriter.appendVarintField(1, UInt64(max(0, widthPx)), to: &size)
                }
                if let heightPx = image.heightPx {
                    ProtobufWireWriter.appendVarintField(2, UInt64(max(0, heightPx)), to: &size)
                }
                ProtobufWireWriter.appendBytes(14, size, to: &item)
            }
            if let inlineBytes = image.inlineBytes {
                ProtobufWireWriter.appendBytes(8, inlineBytes, to: &item)
            }
            ProtobufWireWriter.appendBytes(1, item, to: &generation)
        }
        ProtobufWireWriter.appendBytes(21, generation, to: &block)
        var tree = Data()
        ProtobufWireWriter.appendBytes(1, block, to: &tree)
        return tree
    }

    static func encodeFollowUpSuggestionsForTesting(
        header: String,
        items: [(label: String, prompt: String, description: String?)],
        question: String? = nil,
        isMultiSelect: Bool = false,
        directStringLabels: Bool = false
    ) -> Data {
        var block = Data()
        var payload = Data()
        for item in items {
            var entry = Data()
            if directStringLabels {
                ProtobufWireWriter.appendString(1, item.label, to: &entry)
            } else {
                var labelMsg = Data()
                ProtobufWireWriter.appendString(1, item.label, to: &labelMsg)
                ProtobufWireWriter.appendBytes(1, labelMsg, to: &entry)
            }
            ProtobufWireWriter.appendString(2, item.prompt, to: &entry)
            if let description = item.description {
                ProtobufWireWriter.appendString(3, description, to: &entry)
            }
            ProtobufWireWriter.appendBytes(1, entry, to: &payload)
        }
        if let question {
            ProtobufWireWriter.appendString(2, question, to: &payload)
        }
        if !header.isEmpty {
            var headerMsg = Data()
            ProtobufWireWriter.appendString(1, header, to: &headerMsg)
            ProtobufWireWriter.appendBytes(3, headerMsg, to: &payload)
        }
        if isMultiSelect {
            ProtobufWireWriter.appendVarintField(4, 1, to: &payload)
        }
        ProtobufWireWriter.appendBytes(52, payload, to: &block)
        var tree = Data()
        ProtobufWireWriter.appendBytes(1, block, to: &tree)
        return tree
    }

    static func encodeDocumentArtifactForTesting(
        title: String,
        content: String,
        artifactID: String = "",
        category: String = "",
        jsonData: String? = nil,
        statusCode: UInt64? = 200
    ) -> Data {
        var inner = Data()
        if !content.isEmpty {
            ProtobufWireWriter.appendString(1, content, to: &inner)
        }
        if let statusCode {
            ProtobufWireWriter.appendVarintField(3, statusCode, to: &inner)
        }
        if !artifactID.isEmpty {
            ProtobufWireWriter.appendString(8, artifactID, to: &inner)
        }
        var payload = Data()
        if !title.isEmpty {
            ProtobufWireWriter.appendString(1, title, to: &payload)
        }
        ProtobufWireWriter.appendBytes(2, inner, to: &payload)
        if let jsonData {
            ProtobufWireWriter.appendString(3, jsonData, to: &payload)
        }
        if !category.isEmpty {
            var categoryMsg = Data()
            ProtobufWireWriter.appendString(1, category, to: &categoryMsg)
            ProtobufWireWriter.appendBytes(4, categoryMsg, to: &payload)
        }
        var block = Data()
        ProtobufWireWriter.appendBytes(61, payload, to: &block)
        var tree = Data()
        ProtobufWireWriter.appendBytes(1, block, to: &tree)
        return tree
    }

    static func encodeCanvasStubBlockForTesting(
        artifactID: String,
        title: String = "",
        status: UInt64? = 1
    ) -> Data {
        var payload = Data()
        if !artifactID.isEmpty {
            ProtobufWireWriter.appendString(1, artifactID, to: &payload)
        }
        if !title.isEmpty {
            ProtobufWireWriter.appendString(2, title, to: &payload)
        }
        if let status {
            ProtobufWireWriter.appendVarintField(3, status, to: &payload)
        }
        var block = Data()
        ProtobufWireWriter.appendBytes(62, payload, to: &block)
        var tree = Data()
        ProtobufWireWriter.appendBytes(1, block, to: &tree)
        return tree
    }

    static func encodeCanvasArtifactForTesting(
        artifactID: String,
        language: String? = nil,
        rawSource: String? = nil,
        rawLanguage: String? = nil,
        fencedF4: String? = nil,
        title: String? = nil,
        externalURL: String? = nil,
        fencedF15: String? = nil,
        status: UInt64? = 1
    ) -> Data {
        var meta = Data()
        if !artifactID.isEmpty {
            ProtobufWireWriter.appendString(1, artifactID, to: &meta)
        }
        if let status {
            ProtobufWireWriter.appendVarintField(2, status, to: &meta)
        }
        if let language {
            ProtobufWireWriter.appendString(13, language, to: &meta)
        }
        var canvas = Data()
        ProtobufWireWriter.appendBytes(1, meta, to: &canvas)
        if let status {
            ProtobufWireWriter.appendVarintField(2, status, to: &canvas)
        }
        if rawSource != nil || rawLanguage != nil {
            var f5 = Data()
            if let rawSource {
                ProtobufWireWriter.appendString(1, rawSource, to: &f5)
            }
            if let rawLanguage {
                ProtobufWireWriter.appendString(2, rawLanguage, to: &f5)
            }
            var f1 = Data()
            ProtobufWireWriter.appendBytes(5, f5, to: &f1)
            var f3 = Data()
            ProtobufWireWriter.appendBytes(1, f1, to: &f3)
            ProtobufWireWriter.appendBytes(3, f3, to: &canvas)
        }
        if let fencedF4 {
            ProtobufWireWriter.appendString(4, fencedF4, to: &canvas)
        }
        if let title {
            ProtobufWireWriter.appendString(6, title, to: &canvas)
        }
        if let externalURL {
            ProtobufWireWriter.appendString(7, externalURL, to: &canvas)
        }
        if let fencedF15 {
            ProtobufWireWriter.appendString(15, fencedF15, to: &canvas)
        }
        return canvas
    }

    static func encodeToolConsentBlockForTesting(
        toolName: String? = nil,
        toolTitle: String? = nil,
        toolDescription: String? = nil,
        toolShortDescription: String? = nil,
        preferenceToolName: String? = nil,
        preferenceDisplayName: String? = nil,
        preferenceDescription: String? = nil,
        preferenceDisplayToolName: String? = nil,
        workspaceDeniedByEecc: Bool = false,
        includeNetworkReauth: Bool = false,
        includePreferenceOnly: Bool = false,
        actionsTitle: String? = nil,
        actionsDescription: String? = nil,
        buttons: [(buttonType: UInt64, label: String, actionField: UInt64?)]? = nil
    ) -> Data {
        var consent = Data()
        if includePreferenceOnly {
            ProtobufWireWriter.appendBytes(1, Data(), to: &consent)
        }
        if workspaceDeniedByEecc {
            ProtobufWireWriter.appendVarintField(2, 1, to: &consent)
        }
        if toolName != nil || toolTitle != nil || toolDescription != nil || toolShortDescription != nil
            || preferenceToolName != nil || preferenceDisplayName != nil || preferenceDescription != nil || preferenceDisplayToolName != nil {
            var toolData = Data()
            if let toolName {
                ProtobufWireWriter.appendString(1, toolName, to: &toolData)
            }
            if let toolTitle {
                ProtobufWireWriter.appendString(2, toolTitle, to: &toolData)
            }
            if let toolDescription {
                ProtobufWireWriter.appendString(3, toolDescription, to: &toolData)
            }
            if preferenceToolName != nil || preferenceDisplayName != nil || preferenceDescription != nil || preferenceDisplayToolName != nil {
                var pref = Data()
                if let preferenceToolName {
                    ProtobufWireWriter.appendString(1, preferenceToolName, to: &pref)
                }
                if preferenceDisplayName != nil || preferenceDescription != nil || preferenceDisplayToolName != nil {
                    var props = Data()
                    if let preferenceDisplayName {
                        ProtobufWireWriter.appendString(1, preferenceDisplayName, to: &props)
                    }
                    if let preferenceDescription {
                        ProtobufWireWriter.appendString(2, preferenceDescription, to: &props)
                    }
                    if let preferenceDisplayToolName {
                        ProtobufWireWriter.appendString(4, preferenceDisplayToolName, to: &props)
                    }
                    ProtobufWireWriter.appendBytes(3, props, to: &pref)
                }
                ProtobufWireWriter.appendBytes(13, pref, to: &toolData)
            }
            if let toolShortDescription {
                ProtobufWireWriter.appendString(29, toolShortDescription, to: &toolData)
            }
            ProtobufWireWriter.appendBytes(3, toolData, to: &consent)
        }
        if actionsTitle != nil || actionsDescription != nil || buttons != nil {
            var actions = Data()
            if let buttons {
                for btn in buttons {
                    var buttonMsg = Data()
                    if btn.buttonType != 0 {
                        ProtobufWireWriter.appendVarintField(1, btn.buttonType, to: &buttonMsg)
                    }
                    if !btn.label.isEmpty {
                        ProtobufWireWriter.appendString(2, btn.label, to: &buttonMsg)
                    }
                    if let actionField = btn.actionField {
                        ProtobufWireWriter.appendBytes(actionField, Data(), to: &buttonMsg)
                    }
                    ProtobufWireWriter.appendBytes(1, buttonMsg, to: &actions)
                }
            }
            if let actionsTitle {
                ProtobufWireWriter.appendString(2, actionsTitle, to: &actions)
            }
            if let actionsDescription {
                ProtobufWireWriter.appendString(3, actionsDescription, to: &actions)
            }
            ProtobufWireWriter.appendBytes(4, actions, to: &consent)
        }
        if includeNetworkReauth {
            ProtobufWireWriter.appendBytes(6, Data(), to: &consent)
        }
        var block = Data()
        ProtobufWireWriter.appendBytes(13, consent, to: &block)
        var tree = Data()
        ProtobufWireWriter.appendBytes(1, block, to: &tree)
        return tree
    }

    static func encodeUnknownMessageTreeFieldForTesting(fieldNumber: UInt64, payload: Data = Data()) -> Data {
        var block = Data()
        ProtobufWireWriter.appendBytes(fieldNumber, payload, to: &block)
        var tree = Data()
        ProtobufWireWriter.appendBytes(1, block, to: &tree)
        return tree
    }

    static func encodeWebSourceForTesting(
        sourceID: String = "",
        siteName: String = "",
        title: String = "",
        url: String = "",
        domain: String = "",
        dedupeID: String = "",
        attachment: Bool = false
    ) -> Data {
        var data = Data()
        if !sourceID.isEmpty {
            ProtobufWireWriter.appendString(1, sourceID, to: &data)
        }
        if !siteName.isEmpty {
            ProtobufWireWriter.appendString(3, siteName, to: &data)
        }
        if !title.isEmpty {
            ProtobufWireWriter.appendString(5, title, to: &data)
        }
        if !url.isEmpty {
            var urlMsg = Data()
            ProtobufWireWriter.appendString(1, url, to: &urlMsg)
            ProtobufWireWriter.appendBytes(8, urlMsg, to: &data)
        }
        if attachment {
            ProtobufWireWriter.appendBytes(10, Data(), to: &data)
        }
        if !domain.isEmpty {
            var domainMsg = Data()
            ProtobufWireWriter.appendString(1, domain, to: &domainMsg)
            ProtobufWireWriter.appendBytes(14, domainMsg, to: &data)
        }
        if !dedupeID.isEmpty {
            ProtobufWireWriter.appendString(21, dedupeID, to: &data)
        }
        return data
    }

    static func encodeSearchThoughtStepForTesting(url: String, title: String) -> Data {
        var detail = Data()
        ProtobufWireWriter.appendString(2, url, to: &detail)
        ProtobufWireWriter.appendString(3, title, to: &detail)
        var step = Data()
        ProtobufWireWriter.appendBytes(6, detail, to: &step)
        return step
    }

    static func encodeTimestampForTesting(seconds: UInt64, nanos: UInt64 = 0) -> Data {
        var data = Data()
        ProtobufWireWriter.appendVarintField(1, seconds, to: &data)
        ProtobufWireWriter.appendVarintField(2, nanos, to: &data)
        return data
    }
}
