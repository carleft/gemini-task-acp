import Foundation

enum ChatMessageProtoWire {
    static let maxNestedFields = 16_384
    private static let maxNestedDepth = 12

    private enum NestingLimit: Error {
        case reached
    }

    @discardableResult
    static func parseNested(
        _ slice: Data,
        depth: Int,
        maxFields: Int = maxNestedFields,
        _ visitor: (_ fieldNumber: UInt64, _ value: ProtobufWireValue) -> Void
    ) -> Bool {
        var truncated = false
        return parseNested(slice, depth: depth, maxFields: maxFields, truncated: &truncated, visitor)
    }

    @discardableResult
    static func parseNested(
        _ slice: Data,
        depth: Int,
        maxFields: Int = maxNestedFields,
        truncated: inout Bool,
        _ visitor: (_ fieldNumber: UInt64, _ value: ProtobufWireValue) -> Void
    ) -> Bool {
        guard depth <= maxNestedDepth else {
            truncated = true
            return false
        }
        var seen = 0
        do {
            try ProtobufWireReader.parse(slice) { fieldNumber, value in
                seen += 1
                if seen > maxFields {
                    throw NestingLimit.reached
                }
                visitor(fieldNumber, value)
            }
            return true
        } catch NestingLimit.reached {
            truncated = true
            return true
        } catch {
            return false
        }
    }

    static func nestedSlice(
        _ data: Data,
        base: Data.Index,
        range: Range<Int>
    ) -> Data? {
        let lower = base + range.lowerBound
        let upper = base + range.upperBound
        guard lower >= data.startIndex, upper <= data.endIndex, lower <= upper else {
            return nil
        }
        return data[lower..<upper]
    }

    static func nestedSlice(_ slice: Data, range: Range<Int>) -> Data? {
        let lower = slice.startIndex + range.lowerBound
        let upper = slice.startIndex + range.upperBound
        guard lower >= slice.startIndex, upper <= slice.endIndex, lower <= upper else {
            return nil
        }
        return slice[lower..<upper]
    }

    static func bestEffortUTF8(
        _ data: Data,
        base: Data.Index,
        range: Range<Int>
    ) -> String? {
        let lower = base + range.lowerBound
        let upper = base + range.upperBound
        guard lower >= data.startIndex, upper <= data.endIndex, lower <= upper else {
            return nil
        }
        return String(data: data[lower..<upper], encoding: .utf8)
    }

    static func bestEffortUTF8(_ slice: Data, range: Range<Int>) -> String? {
        bestEffortUTF8(slice, base: slice.startIndex, range: range)
    }
}

enum ChatMessageProto {
    static let senderFrontendAgent: UInt64 = 2
    static let maxThoughtLineChars = 4096
    static let maxThoughtLines = 256

    /// Top-level fields explicitly decoded by `ChatMessageProto.decode`.
    public static let handledTopLevelFields: Set<UInt64> = [
        1, 2, 3, 5, 9, 10, 13, 16, 19, 21, 22, 26, 28, 29, 31, 32, 38, 41, 47,
    ]
    /// Empirically observed top-level fields documented in `docs/gemini-db-schema.md` (§3.3/§3.4)
    /// that do not need decoding for ACP output (`f4` attachment envelope, `f25` context pointers,
    /// `f27` capability flags, `f39` user flag, `f46` constant metadata triple).
    public static let knownAuxiliaryTopLevelFields: Set<UInt64> = [4, 25, 27, 39, 46]
    public static let knownTopLevelFields: Set<UInt64> = handledTopLevelFields.union(knownAuxiliaryTopLevelFields)

    static func unknownTopLevelFields(from fieldNumbers: [UInt64]) -> [UInt64] {
        Array(Set(fieldNumbers).subtracting(knownTopLevelFields)).sorted()
    }

    /// `f19.f1` fields this decoder materializes into structured output.
    public static let handledMessageTreeFields: Set<UInt64> = [2, 13, 21, 24, 52, 61, 62]
    /// Empirically observed `f19.f1` mirrors / non-output blocks from `ChatInfo2.store`.
    /// `1` status/progress line; `3` tool-call block; `4` markdown bullet list;
    /// `5` fenced code-block mirror (`{f1: code, f2: lang}`, 27/27 live rows);
    /// `6` nested result block; `10` one-off rich block; `31` nested sub-agent/activity;
    /// `33` thinking-summary mirror.
    public static let knownIgnoredMessageTreeFields: Set<UInt64> = [1, 3, 4, 5, 6, 10, 31, 33]

    private static let maxDecodedThinkingInstances = 256
    /// Top-level fields that affect turn completion, delivery, or wait/block state.
    private static let controlPlaneTopLevelFields: Set<UInt64> = [9, 16, 19, 29, 31, 32, 41]

    static func decode(
        _ data: Data,
        limits: ChatMessageDecodeLimits = .default
    ) throws -> DecodedChatMessage {
        let base = data.startIndex
        var messageUUID = ""
        var sender: UInt64 = 0
        var text = ""
        var chatUUID = ""
        var timestamp: UInt64?
        var thoughtField19Count = 0
        var thoughtField21Count = 0
        var activityBlockCount = 0
        var topLevelVarints: [UInt64: UInt64] = [:]
        var fieldNumbers: Set<UInt64> = []

        var role: ChatMessageRole = .unspecified
        var segmentType: ChatMessageSegmentType = .unspecified
        var completenessState: ChatMessageCompletenessState = .unspecified
        var abortReason: ChatMessageAbortReason = .unspecified
        var deliveryStatus: ChatMessageDeliveryStatus = .unspecified
        var wasStopped = false
        var hasToolConsentBlock = false
        var hasElicitationsBlock = false
        var browserWaitingForUser = false
        var latestBrowserActuationState: UInt64?
        var latestGoalStatus: RemyGoalStatus = .unspecified
        var remyTaskComplete = false
        var modelDisplayName = ""
        var modelAttributionName = ""
        var turnPairUserUUID = ""
        var turnPairAssistantUUID = ""
        var thinkingLines: [String] = []
        var remyStatusLines: [String] = []
        var toolCallAccumulator = DecodedMediaSupport.ToolCallMergeAccumulator(cap: limits.maxToolCalls)
        var generatedImages: [DecodedGeneratedImage] = []
        var actionCards: [DecodedActionCard] = []
        var followUpSuggestions: DecodedFollowUpSuggestions? = nil
        var documentArtifacts: [DecodedDocumentArtifact] = []
        var webSources: [DecodedWebSource] = []
        var fallbackSearchSources: [DecodedWebSource] = []
        var unhandledMessageTreeFields: [UnhandledMessageTreeField] = []
        var seenThinking: Set<String> = []
        var topLevelFieldCount = 0
        var decodedTreeInstances = 0
        var decodedThinkingInstances = 0
        var decodedRemyInstances = 0
        var imagesBlockOrdinal = 0
        var generationBlockOrdinal = 0
        var remyDisplayTruncated = false
        var topLevelFieldsTruncated = false
        var controlPlaneTruncated = false
        var unparsedConsentAfterLastCard = false
        var deliveryStatusCorrupt = false
        var deliveryStatusUnknownBranch = false
        var seenDeliveryBranch: UInt64?
        var abortReasonCorrupt = false
        var seenNonZeroAbortReasons: Set<UInt64> = []
        var missingGeneratedImage = false

        do {
            try ProtobufWireReader.parse(data) { fieldNumber, value in
                topLevelFieldCount += 1
                if topLevelFieldCount > limits.maxTopLevelFields {
                    topLevelFieldsTruncated = true
                    if !controlPlaneTopLevelFields.contains(fieldNumber) {
                        return
                    }
                }
                fieldNumbers.insert(fieldNumber)
                if case .varint(let raw) = value {
                    topLevelVarints[fieldNumber] = raw
                }
                switch fieldNumber {
                case 1:
                    if case .bytes(let range) = value {
                        messageUUID = try utf8String(data, base: base, range: range, field: 1)
                    }
                case 2:
                    if case .varint(let raw) = value {
                        sender = raw
                    }
                case 3:
                    if case .bytes(let range) = value {
                        text = try utf8String(data, base: base, range: range, field: 3)
                    }
                case 5:
                    if case .bytes(let range) = value {
                        chatUUID = try utf8String(data, base: base, range: range, field: 5)
                    }
                case 9:
                    guard case .bytes(let range) = value,
                          let statusData = ChatMessageProtoWire.nestedSlice(data, base: base, range: range) else {
                        deliveryStatusCorrupt = true
                        controlPlaneTruncated = true
                        break
                    }
                    let parsed = decodeDeliveryStatus(statusData, depth: 1)
                    if parsed.truncated {
                        controlPlaneTruncated = true
                    }
                    if parsed.unknownBranch {
                        deliveryStatusUnknownBranch = true
                    }
                    if parsed.corrupt {
                        deliveryStatusCorrupt = true
                        controlPlaneTruncated = true
                    }
                    if let branch = parsed.branch {
                        if let prior = seenDeliveryBranch, prior != branch {
                            deliveryStatusCorrupt = true
                            controlPlaneTruncated = true
                        }
                        if case .failed(_, let prevRetry, let prevAuth) = deliveryStatus,
                           case .failed(_, let newRetry, let newAuth) = parsed.status,
                           (prevRetry != newRetry || prevAuth != newAuth) {
                            deliveryStatusCorrupt = true
                            controlPlaneTruncated = true
                        }
                        seenDeliveryBranch = branch
                        deliveryStatus = parsed.status
                    }
                case 10:
                    if case .varint(let raw) = value {
                        role = ChatMessageRole(raw: raw)
                    }
                case 13:
                    switch value {
                    case .varint(let raw):
                        timestamp = raw
                    case .bytes(let range):
                        guard let timestampData = ChatMessageProtoWire.nestedSlice(data, base: base, range: range) else {
                            return
                        }
                        var seconds: UInt64?
                        let parsed = ChatMessageProtoWire.parseNested(timestampData, depth: 1) { field, value in
                            if field == 1, case .varint(let raw) = value {
                                seconds = raw
                            }
                        }
                        if parsed {
                            timestamp = seconds
                        }
                    default:
                        break
                    }
                case 16:
                    if case .varint(let raw) = value {
                        segmentType = ChatMessageSegmentType(raw: raw)
                    } else {
                        controlPlaneTruncated = true
                    }
                case 19:
                    thoughtField19Count += 1
                    if decodedTreeInstances >= limits.maxDecodedTreeInstances {
                        controlPlaneTruncated = true
                    } else if case .bytes(let range) = value,
                       let treeData = ChatMessageProtoWire.nestedSlice(data, base: base, range: range) {
                        decodedTreeInstances += 1
                        if let flags = decodeMessageTree(
                            treeData,
                            depth: 1,
                            imagesBlockOrdinal: &imagesBlockOrdinal,
                            generationBlockOrdinal: &generationBlockOrdinal,
                            decodeF13Consent: limits.decodeF13Consent,
                            limits: limits
                        ) {
                            if flags.controlPlaneTruncated {
                                controlPlaneTruncated = true
                            }
                            if flags.clearedPriorActionCards {
                                actionCards = []
                            }
                            if flags.unparsedConsentAfterLastCard {
                                unparsedConsentAfterLastCard = true
                            }
                            if flags.hasToolConsentBlock {
                                hasToolConsentBlock = true
                            }
                            if flags.hasElicitationsBlock {
                                hasElicitationsBlock = true
                            }
                            if flags.missingGeneratedImage {
                                missingGeneratedImage = true
                            }
                            generatedImages = DecodedMediaSupport.mergeImages(generatedImages, flags.images)
                            actionCards.append(contentsOf: flags.actionCards)
                            if !flags.actionCards.isEmpty {
                                unparsedConsentAfterLastCard = false
                            }
                            if let suggestions = flags.followUpSuggestions, !suggestions.isEmpty {
                                followUpSuggestions = suggestions
                            }
                            documentArtifacts = DecodedMediaSupport.mergeDocumentArtifacts(
                                documentArtifacts,
                                flags.documentArtifacts
                            )
                            unhandledMessageTreeFields = DecodedMediaSupport.mergeUnhandledFields(
                                unhandledMessageTreeFields,
                                flags.unhandledMessageTreeFields
                            )
                        } else {
                            controlPlaneTruncated = true
                        }
                    }
                case 21:
                    thoughtField21Count += 1
                    if decodedThinkingInstances < maxDecodedThinkingInstances,
                       case .bytes(let range) = value,
                       let stateData = ChatMessageProtoWire.nestedSlice(data, base: base, range: range) {
                        decodedThinkingInstances += 1
                        if let parsed = decodeThinkingState(stateData, depth: 1) {
                            mergeThoughtLines(parsed.stepLines, into: &thinkingLines, seen: &seenThinking)
                            fallbackSearchSources = DecodedMediaSupport.mergeWebSources(
                                fallbackSearchSources,
                                parsed.searchSources
                            )
                        }
                    }
                case 22:
                    if case .bytes(let range) = value,
                       let sourceData = ChatMessageProtoWire.nestedSlice(data, base: base, range: range),
                       let source = decodeWebSource(sourceData, depth: 1) {
                        webSources = DecodedMediaSupport.mergeWebSources(webSources, [source])
                    }
                case 26:
                    if case .bytes(let range) = value,
                       let pairData = ChatMessageProtoWire.nestedSlice(data, base: base, range: range) {
                        var pairTruncated = false
                        _ = ChatMessageProtoWire.parseNested(
                            pairData,
                            depth: 1,
                            maxFields: limits.maxNestedFields,
                            truncated: &pairTruncated
                        ) { field, nestedValue in
                            guard case .bytes(let nestedRange) = nestedValue,
                                  let str = ChatMessageProtoWire.bestEffortUTF8(pairData, base: pairData.startIndex, range: nestedRange) else {
                                return
                            }
                            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !trimmed.isEmpty else { return }
                            if field == 1 {
                                turnPairUserUUID = trimmed
                            } else if field == 2 {
                                turnPairAssistantUUID = trimmed
                            }
                        }
                        if pairTruncated {
                            controlPlaneTruncated = true
                        }
                    }
                case 28:
                    if case .bytes(let range) = value,
                       let string = ChatMessageProtoWire.bestEffortUTF8(data, base: base, range: range) {
                        modelAttributionName = sanitizeModelName(string)
                    }
                case 29:
                    if case .varint(let raw) = value {
                        wasStopped = raw != 0
                    } else {
                        controlPlaneTruncated = true
                    }
                case 31:
                    activityBlockCount += 1
                    guard case .bytes(let range) = value,
                          let blockData = ChatMessageProtoWire.nestedSlice(data, base: base, range: range) else {
                        return
                    }
                    let decodeDisplay = decodedRemyInstances < limits.maxDecodedRemyInstances
                    if decodeDisplay {
                        decodedRemyInstances += 1
                    } else {
                        remyDisplayTruncated = true
                    }
                    if let parsed = decodeRemyProcessingState(
                        blockData,
                        depth: 1,
                        decodeDisplay: decodeDisplay,
                        maxNestedFields: limits.maxNestedFields
                    ) {
                        if parsed.controlPlaneTruncated {
                            controlPlaneTruncated = true
                        }
                        if decodeDisplay {
                            appendRemyStatusLines(parsed.lines, into: &remyStatusLines)
                        }
                        for call in parsed.toolCalls {
                            toolCallAccumulator.ingest(call, allowNew: decodeDisplay)
                        }
                        applyRemyControlPlane(
                            parsed,
                            latestGoalStatus: &latestGoalStatus,
                            latestBrowserActuationState: &latestBrowserActuationState,
                            browserWaitingForUser: &browserWaitingForUser,
                            remyTaskComplete: &remyTaskComplete
                        )
                    } else if !blockData.isEmpty {
                        controlPlaneTruncated = true
                    }
                case 32:
                    if case .varint(let raw) = value {
                        completenessState = ChatMessageCompletenessState(raw: raw)
                    } else {
                        controlPlaneTruncated = true
                    }
                case 38:
                    if case .bytes(let range) = value,
                       let canvasData = ChatMessageProtoWire.nestedSlice(data, base: base, range: range),
                       let artifact = decodeCanvasArtifact(canvasData, depth: 1) {
                        documentArtifacts = DecodedMediaSupport.mergeDocumentArtifacts(
                            documentArtifacts,
                            [artifact]
                        )
                    }
                case 41:
                    if case .varint(let raw) = value {
                        if raw == 0 {
                            if !seenNonZeroAbortReasons.isEmpty {
                                abortReasonCorrupt = true
                                controlPlaneTruncated = true
                            } else {
                                abortReason = .unspecified
                            }
                        } else {
                            if !seenNonZeroAbortReasons.isEmpty && !seenNonZeroAbortReasons.contains(raw) {
                                abortReasonCorrupt = true
                                controlPlaneTruncated = true
                            }
                            seenNonZeroAbortReasons.insert(raw)
                            abortReason = ChatMessageAbortReason(raw: raw)
                        }
                    } else {
                        abortReasonCorrupt = true
                        controlPlaneTruncated = true
                    }
                case 47:
                    if case .bytes(let range) = value,
                       let string = ChatMessageProtoWire.bestEffortUTF8(data, base: base, range: range) {
                        modelDisplayName = sanitizeModelName(string)
                    }
                default:
                    break
                }
            }
        } catch let error as ChatMessageProtoError {
            throw error
        } catch let error as ProtobufWireError {
            throw ChatMessageProtoError.malformedProtobuf(error)
        } catch {
            throw error
        }

        let decoded = DecodedChatMessage(
            messageUUID: messageUUID,
            sender: sender,
            text: text,
            chatUUID: chatUUID,
            timestamp: timestamp,
            thoughtField19Count: thoughtField19Count,
            thoughtField21Count: thoughtField21Count,
            activityBlockCount: activityBlockCount,
            topLevelVarints: topLevelVarints,
            topLevelFieldNumbers: fieldNumbers.sorted(),
            role: role,
            segmentType: segmentType,
            completenessState: completenessState,
            abortReason: abortReason,
            deliveryStatus: deliveryStatus,
            wasStopped: wasStopped,
            hasToolConsentBlock: hasToolConsentBlock,
            hasElicitationsBlock: hasElicitationsBlock,
            browserWaitingForUser: browserWaitingForUser,
            latestBrowserActuationState: latestBrowserActuationState,
            latestGoalStatus: latestGoalStatus,
            remyTaskComplete: remyTaskComplete,
            modelDisplayName: modelDisplayName,
            modelAttributionName: modelAttributionName,
            thinkingLines: thinkingLines,
            remyStatusLines: remyStatusLines,
            remyToolCalls: toolCallAccumulator.orderedCalls,
            generatedImages: generatedImages,
            actionCards: deduplicatedActionCards(actionCards),
            followUpSuggestions: followUpSuggestions,
            documentArtifacts: documentArtifacts,
            webSources: webSources.isEmpty ? fallbackSearchSources : webSources,
            webSourcesFromFallbackOnly: webSources.isEmpty && !fallbackSearchSources.isEmpty,
            unhandledMessageTreeFields: unhandledMessageTreeFields,
            thoughtLines: thinkingLines,
            turnPairUserUUID: turnPairUserUUID,
            turnPairAssistantUUID: turnPairAssistantUUID,
            remyDisplayTruncated: remyDisplayTruncated,
            toolCallsDisplayTruncated: toolCallAccumulator.truncated,
            topLevelFieldsTruncated: topLevelFieldsTruncated,
            controlPlaneTruncated: controlPlaneTruncated,
            unparsedConsentAfterLastCard: unparsedConsentAfterLastCard,
            deliveryStatusCorrupt: deliveryStatusCorrupt,
            deliveryStatusUnknownBranch: deliveryStatusUnknownBranch,
            abortReasonCorrupt: abortReasonCorrupt,
            missingGeneratedImage: missingGeneratedImage
        )
        return decoded
    }

    private static func deduplicatedActionCards(_ cards: [DecodedActionCard]) -> [DecodedActionCard] {
        var output: [DecodedActionCard] = []
        var indexByID: [String: Int] = [:]
        for card in cards {
            let id = card.cardID.trimmingCharacters(in: .whitespacesAndNewlines)
            if id.isEmpty {
                output.append(card)
                continue
            }
            if indexByID[id] != nil {
                output.removeAll {
                    $0.cardID.trimmingCharacters(in: .whitespacesAndNewlines) == id
                }
                indexByID = [:]
                for (idx, existing) in output.enumerated() {
                    let existingID = existing.cardID.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !existingID.isEmpty {
                        indexByID[existingID] = idx
                    }
                }
            }
            indexByID[id] = output.count
            output.append(card)
        }
        return output
    }

    private struct ParsedDeliveryStatus {
        var status: ChatMessageDeliveryStatus = .unspecified
        var branch: UInt64? = nil
        var truncated: Bool = false
        var corrupt: Bool = false
        var unknownBranch: Bool = false
    }

    private static func decodeDeliveryStatus(
        _ data: Data,
        depth: Int
    ) -> ParsedDeliveryStatus {
        var result = ParsedDeliveryStatus()
        var outerTruncated = false
        var seenBranches: Set<UInt64> = []
        let ok = ChatMessageProtoWire.parseNested(data, depth: depth, truncated: &outerTruncated) { field, value in
            switch field {
            case 1, 2, 3:
                if !seenBranches.isEmpty && !seenBranches.contains(field) {
                    result.corrupt = true
                }
                seenBranches.insert(field)
                guard case .bytes(let range) = value,
                      let payload = ChatMessageProtoWire.nestedSlice(data, range: range) else {
                    result.corrupt = true
                    return
                }
                switch field {
                case 1:
                    var retryCount: UInt64 = 0
                    var subTruncated = false
                    var subCorrupt = false
                    let parsed = ChatMessageProtoWire.parseNested(payload, depth: depth + 1, truncated: &subTruncated) { nestedField, nestedValue in
                        if nestedField == 1 {
                            if case .varint(let raw) = nestedValue {
                                retryCount = raw
                            } else {
                                subCorrupt = true
                            }
                        }
                    }
                    if subTruncated { result.truncated = true }
                    if !parsed || subTruncated || subCorrupt {
                        result.corrupt = true
                        return
                    }
                    result.status = .pending(retryCount: Int(clamping: retryCount))
                    result.branch = 1
                case 2:
                    var messageIndex: UInt64 = 0
                    var subTruncated = false
                    var subCorrupt = false
                    let parsed = ChatMessageProtoWire.parseNested(payload, depth: depth + 1, truncated: &subTruncated) { nestedField, nestedValue in
                        if nestedField == 1 {
                            if case .varint(let raw) = nestedValue {
                                messageIndex = raw
                            } else {
                                subCorrupt = true
                            }
                        }
                    }
                    if subTruncated { result.truncated = true }
                    if !parsed || subTruncated || subCorrupt {
                        result.corrupt = true
                        return
                    }
                    result.status = .delivered(messageIndex: Int(clamping: messageIndex))
                    result.branch = 2
                case 3:
                    var message = ""
                    var retryable = false
                    var isAuthError = false
                    var subTruncated = false
                    var subCorrupt = false
                    let parsed = ChatMessageProtoWire.parseNested(payload, depth: depth + 1, truncated: &subTruncated) { nestedField, nestedValue in
                        switch nestedField {
                        case 1:
                            if case .bytes(let stringRange) = nestedValue {
                                if let string = ChatMessageProtoWire.bestEffortUTF8(payload, range: stringRange) {
                                    message = string
                                }
                            } else {
                                subCorrupt = true
                            }
                        case 2:
                            if case .varint(let raw) = nestedValue, raw <= 1 {
                                retryable = raw != 0
                            } else {
                                subCorrupt = true
                            }
                        case 4:
                            if case .varint(let raw) = nestedValue, raw <= 1 {
                                isAuthError = raw != 0
                            } else {
                                subCorrupt = true
                            }
                        default:
                            break
                        }
                    }
                    if subTruncated { result.truncated = true }
                    if !parsed || subTruncated || subCorrupt {
                        result.corrupt = true
                        return
                    }
                    if case .failed(_, let prevRetryable, let prevAuth) = result.status,
                       (prevRetryable != retryable || prevAuth != isAuthError) {
                        result.corrupt = true
                    }
                    result.status = .failed(message: message, retryable: retryable, isAuthError: isAuthError)
                    result.branch = 3
                default:
                    break
                }
            default:
                result.unknownBranch = true
            }
        }
        if outerTruncated {
            result.truncated = true
        }
        if !ok {
            result.corrupt = true
        }
        return result
    }

    /// Top-level `f38` Canvas artifact (repeated; empirical shape from `pk=508`):
    /// `f1.f1` artifact ID/filename, `f1.f2` status varint, `f1.f13` language/extension hint,
    /// `f3.f1.f5.f1` raw source payload (preferred over fenced markdown `f4`/`f15`),
    /// `f3.f1.f5.f2` raw language hint, `f6` title, `f7` external Canvas URL.
    private static func decodeCanvasArtifact(_ data: Data, depth: Int) -> DecodedDocumentArtifact? {
        var artifactID = ""
        var metaStatus: UInt64?
        var topStatus: UInt64?
        var metaLang = ""
        var rawSource = ""
        var rawLang = ""
        var fencedF4 = ""
        var fencedF15 = ""
        var title = ""
        var externalURL = ""

        let parsed = ChatMessageProtoWire.parseNested(data, depth: depth) { field, value in
            switch field {
            case 1:
                guard case .bytes(let range) = value,
                      let meta = ChatMessageProtoWire.nestedSlice(data, range: range) else { return }
                _ = ChatMessageProtoWire.parseNested(meta, depth: depth + 1) { metaField, metaValue in
                    switch metaField {
                    case 1:
                        if case .bytes(let stringRange) = metaValue,
                           let string = ChatMessageProtoWire.bestEffortUTF8(meta, range: stringRange) {
                            artifactID = string
                        }
                    case 2:
                        if case .varint(let raw) = metaValue {
                            metaStatus = raw
                        }
                    case 13:
                        if case .bytes(let stringRange) = metaValue,
                           let string = ChatMessageProtoWire.bestEffortUTF8(meta, range: stringRange) {
                            metaLang = string
                        }
                    default:
                        break
                    }
                }
            case 2:
                if case .varint(let raw) = value {
                    topStatus = raw
                }
            case 3:
                guard case .bytes(let range) = value,
                      let f3 = ChatMessageProtoWire.nestedSlice(data, range: range) else { return }
                _ = ChatMessageProtoWire.parseNested(f3, depth: depth + 1) { f3Field, f3Value in
                    guard f3Field == 1, case .bytes(let innerRange) = f3Value,
                          let f3f1 = ChatMessageProtoWire.nestedSlice(f3, range: innerRange) else { return }
                    _ = ChatMessageProtoWire.parseNested(f3f1, depth: depth + 2) { innerField, innerValue in
                        guard innerField == 5, case .bytes(let payloadRange) = innerValue,
                              let f3f1f5 = ChatMessageProtoWire.nestedSlice(f3f1, range: payloadRange) else { return }
                        _ = ChatMessageProtoWire.parseNested(f3f1f5, depth: depth + 3) { pField, pValue in
                            guard case .bytes(let stringRange) = pValue,
                                  let string = ChatMessageProtoWire.bestEffortUTF8(f3f1f5, range: stringRange) else { return }
                            if pField == 1 {
                                rawSource = string
                            } else if pField == 2 {
                                rawLang = string
                            }
                        }
                    }
                }
            case 4:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    fencedF4 = string
                }
            case 6:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    title = string
                }
            case 7:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    externalURL = string
                }
            case 15:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    fencedF15 = string
                }
            default:
                break
            }
        }
        guard parsed else { return nil }
        rawSource = rawSource.trimmingCharacters(in: .whitespacesAndNewlines)

        // Prefer raw source from f3.f1.f5.f1. Only fall back to f4/f15 with outer code fences stripped.
        let content: String
        var fenceLang: String? = nil
        if !rawSource.isEmpty {
            content = rawSource
        } else if !fencedF4.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let stripped = DecodedMediaSupport.stripOuterCodeFence(fencedF4)
            content = stripped.content
            fenceLang = stripped.language
        } else if !fencedF15.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let stripped = DecodedMediaSupport.stripOuterCodeFence(fencedF15)
            content = stripped.content
            fenceLang = stripped.language
        } else {
            content = ""
        }

        let trimmedID = artifactID.trimmingCharacters(in: .whitespacesAndNewlines)
        let validatedURL = DecodedMediaSupport.validatedHTTPURL(externalURL)
        let extHint = DecodedMediaSupport.firstNonEmpty([
            metaLang,
            rawLang,
            fenceLang ?? "",
            DecodedMediaSupport.extensionFromFilename(trimmedID) ?? "",
        ])
        let trimmedTitle = DecodedMediaSupport.firstNonEmpty([title, trimmedID]) ?? ""
        if trimmedID.isEmpty && trimmedTitle.isEmpty && content.isEmpty && validatedURL == nil {
            return nil
        }
        let loweredExt = extHint?.lowercased()
        let isHTML = DecodedMediaSupport.looksLikeHTML(content)
            || loweredExt == "html"
            || loweredExt == "htm"
        return DecodedDocumentArtifact(
            artifactID: trimmedID,
            title: trimmedTitle,
            category: "",
            inlineContent: content,
            contentByteCount: content.utf8.count,
            isHTML: isHTML,
            statusCode: metaStatus ?? topStatus,
            hasJSONData: false,
            dedupKey: DecodedMediaSupport.documentArtifactDedupKey(
                artifactID: trimmedID,
                title: trimmedTitle,
                inlineContent: content
            ),
            fileExtension: extHint,
            externalURL: validatedURL
        )
    }

    /// Top-level `f22` web / source citation.
    private static func decodeWebSource(_ data: Data, depth: Int) -> DecodedWebSource? {
        var sourceID = ""
        var siteName = ""
        var title = ""
        var url = ""
        var hasAttachment = false
        var domain = ""
        var dedupeID = ""
        let parsed = ChatMessageProtoWire.parseNested(data, depth: depth) { field, value in
            switch field {
            case 1:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    sourceID = string
                }
            case 3:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    siteName = string
                }
            case 5:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    title = string
                }
            case 8:
                guard case .bytes(let range) = value,
                      let nested = ChatMessageProtoWire.nestedSlice(data, range: range) else { return }
                _ = ChatMessageProtoWire.parseNested(nested, depth: depth + 1) { nestedField, nestedValue in
                    if nestedField == 1, case .bytes(let stringRange) = nestedValue,
                       let string = ChatMessageProtoWire.bestEffortUTF8(nested, range: stringRange) {
                        url = string
                    }
                }
            case 10:
                hasAttachment = true
            case 14:
                guard case .bytes(let range) = value,
                      let nested = ChatMessageProtoWire.nestedSlice(data, range: range) else { return }
                _ = ChatMessageProtoWire.parseNested(nested, depth: depth + 1) { nestedField, nestedValue in
                    if nestedField == 1, case .bytes(let stringRange) = nestedValue,
                       let string = ChatMessageProtoWire.bestEffortUTF8(nested, range: stringRange) {
                        domain = string
                    }
                }
            case 21:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    dedupeID = string
                }
            default:
                break
            }
        }
        guard parsed else { return nil }
        let cleaned = DecodedMediaSupport.validatedWebURL(url)
        if hasAttachment && (cleaned == nil || cleaned?.isEmpty == true) {
            return nil
        }
        guard let cleaned else { return nil }
        let trimmedDedupe = dedupeID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSourceID = sourceID.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = !trimmedDedupe.isEmpty
            ? trimmedDedupe
            : (!trimmedSourceID.isEmpty ? trimmedSourceID : DecodedMediaSupport.normalizedWebURL(cleaned))
        return DecodedWebSource(
            title: title.trimmingCharacters(in: .whitespacesAndNewlines),
            url: cleaned,
            siteName: siteName.trimmingCharacters(in: .whitespacesAndNewlines),
            domain: domain.trimmingCharacters(in: .whitespacesAndNewlines),
            dedupKey: key
        )
    }

    private static func sanitizeModelName(_ raw: String) -> String {
        ModelNameNormalizer.sanitize(raw)
    }

    private static func utf8String(
        _ data: Data,
        base: Data.Index,
        range: Range<Int>,
        field: UInt64
    ) throws -> String {
        let slice = data[(base + range.lowerBound)..<(base + range.upperBound)]
        guard let string = String(data: slice, encoding: .utf8) else {
            throw ChatMessageProtoError.invalidUTF8(field: field)
        }
        return string
    }
}
