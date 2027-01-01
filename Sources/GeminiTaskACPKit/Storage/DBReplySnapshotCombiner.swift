import Foundation

/// Pure aggregation helpers that merge per-row decoded assistant snapshots into a single `DBReplySnapshot`.
enum DBReplySnapshotCombiner {
    private static let maxCombinedThoughtLines = 256
    private static let maxThoughtLineChars = ChatMessageProto.maxThoughtLineChars

    static func combine(_ rows: [CachedDecodedRow]) -> DBReplySnapshot {
        let latest = rows[rows.count - 1]
        // Per-row normalization (cached on decode) prevents an unclosed fence in one row
        // from suppressing breaks in subsequent rows when rows are joined.
        let markdown = rows
            .map(\.normalizedText)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n\n")
        let thoughtText = combinedThoughtText(rows)
        var remyStatusLines: [String] = []
        var remyToolCalls: [DecodedToolCall] = []
        var combinedToolCallsTruncated = false
        var generatedImages: [DecodedGeneratedImage] = []
        var followUpSuggestions: DecodedFollowUpSuggestions? = nil
        var documentArtifacts: [DecodedDocumentArtifact] = []
        var webSources: [DecodedWebSource] = []
        var topLevelFieldSet: Set<UInt64> = []
        var unhandledMessageTreeFields: [UnhandledMessageTreeField] = []
        let anyAuthoritativeWebSources = rows.contains {
            !$0.webSourcesFromFallbackOnly && !$0.webSources.isEmpty
        }
        for row in rows {
            topLevelFieldSet.formUnion(row.topLevelFieldNumbers)
            remyStatusLines.append(contentsOf: row.remyStatusLines)
            let mergedTools = DecodedMediaSupport.mergeToolCallsDetailed(
                remyToolCalls,
                row.remyToolCalls,
                cap: DecodedMediaSupport.maxToolCallsPerRow
            )
            remyToolCalls = mergedTools.calls
            combinedToolCallsTruncated = combinedToolCallsTruncated
                || mergedTools.truncated
                || row.toolCallsDisplayTruncated
            generatedImages = DecodedMediaSupport.mergeImages(generatedImages, row.generatedImages)
            if let suggestions = row.followUpSuggestions, !suggestions.isEmpty {
                followUpSuggestions = suggestions
            }
            documentArtifacts = DecodedMediaSupport.mergeDocumentArtifacts(
                documentArtifacts,
                row.documentArtifacts
            )
            if !row.webSources.isEmpty,
               !(anyAuthoritativeWebSources && row.webSourcesFromFallbackOnly) {
                webSources = DecodedMediaSupport.mergeWebSources(webSources, row.webSources)
            }
            unhandledMessageTreeFields = DecodedMediaSupport.mergeUnhandledFields(
                unhandledMessageTreeFields,
                row.unhandledMessageTreeFields
            )
        }
        var goalStatus: RemyGoalStatus = .unspecified
        for row in rows where row.goalStatus != .unspecified {
            goalStatus = row.goalStatus
        }
        let anyStreaming = rows.contains { $0.completionSignal == .streaming }
        let anyConsent = rows.contains(where: \.hasToolConsentBlock)
        let latestClearedBlock = latest.completionSignal == .complete
            && (latest.goalStatus == .done
                || (rows.count > 1
                    && !latest.hasToolConsentBlock
                    && latest.completenessLabel == "complete"
                    && latest.goalStatus != .blocked))
        if latestClearedBlock && goalStatus == .blocked {
            goalStatus = latest.goalStatus
        }
        let effectiveConsentFlag: Bool
        if latestClearedBlock {
            effectiveConsentFlag = latest.hasToolConsentBlock
        } else if latest.hasElicitationsBlock && !latest.hasToolConsentBlock {
            effectiveConsentFlag = false
        } else {
            effectiveConsentFlag = anyConsent
        }
        let activeConsent = ToolConsentBlockState.isActive(
            hasToolConsentBlock: effectiveConsentFlag,
            goalStatus: goalStatus,
            remyTaskComplete: latest.remyTaskComplete,
            wasStopped: latest.wasStopped,
            isComplete: latest.completenessLabel == "complete"
        )
        let combinedWaiting = Self.combinedWaitingForUser(
            markdown: markdown,
            rows: rows,
            latest: latest,
            goalStatus: goalStatus,
            activeConsent: activeConsent
        )
        let controlPlaneTruncated = rows.contains(where: \.controlPlaneTruncated)
        let missingGeneratedImage = rows.contains(where: \.missingGeneratedImage)
        let evaluation = DBTurnResultEvaluator.evaluate(rows)
        let rawCompletionSignal = latest.rawCompletionSignal
        let completionSignal: DBCompletionSignal
        if evaluation.evidence == .failed || evaluation.evidence == .unknown {
            completionSignal = .unknown
        } else if evaluation.evidence == .retrying {
            completionSignal = .streaming
        } else if controlPlaneTruncated && !latest.wasStopped && latest.completionSignal != .stopped {
            completionSignal = .streaming
        } else if evaluation.hasUserStopped || latest.wasStopped || latest.completionSignal == .stopped {
            completionSignal = .stopped
        } else if latest.remyTaskComplete
            && !latest.browserWaitingForUser
            && latest.completionSignal == .complete
            && !combinedWaiting
            && !activeConsent {
            completionSignal = .complete
        } else if latestClearedBlock && !combinedWaiting && !activeConsent {
            completionSignal = .complete
        } else if anyStreaming || combinedWaiting || activeConsent {
            completionSignal = .streaming
        } else if latest.completionSignal == .complete {
            completionSignal = .complete
        } else {
            completionSignal = latest.completionSignal
        }
        let combinedTopLevelFields = topLevelFieldSet.sorted()
        let combinedUnknownTopLevelFields = ChatMessageProto.unknownTopLevelFields(from: combinedTopLevelFields)
        let inheritedCards = Self.inheritedActionCardsWithSourceRowPK(rows: rows, latest: latest)
        return DBReplySnapshot(
            markdown: markdown,
            pk: latest.pk,
            opt: latest.opt,
            messageIndex: latest.messageIndex,
            byteSize: latest.byteSize,
            rowCount: rows.count,
            hasTaskArtifacts: latest.hasTaskArtifacts,
            activityBlockCount: latest.activityBlockCount,
            thoughtField19Count: latest.thoughtField19Count,
            thoughtField21Count: latest.thoughtField21Count,
            topLevelVarints: latest.topLevelVarints,
            keyVersion: latest.keyVersion,
            cipherBytes: latest.cipherBytes,
            plainBytes: latest.plainBytes,
            thoughtText: thoughtText,
            completionSignal: completionSignal,
            rawCompletionSignal: rawCompletionSignal,
            completenessLabel: latest.completenessLabel,
            segmentLabel: latest.segmentLabel,
            wasStopped: latest.wasStopped,
            abortReasonLabel: latest.abortReasonLabel,
            deliveryStatusLabel: latest.deliveryStatusLabel,
            deliveryStatusCode: latest.deliveryStatusCode,
            hasDeliveryFailure: evaluation.hasDeliveryFailure,
            deliveryFailureRetryable: evaluation.deliveryFailureRetryable,
            hasNonUserAbort: evaluation.hasNonUserAbort,
            waitingForUser: combinedWaiting,
            hasToolConsentBlock: effectiveConsentFlag,
            hasElicitationsBlock: rows.contains(where: \.hasElicitationsBlock),
            goalStatusLabel: goalStatus.label,
            modelName: latest.modelName,
            remyStatusLines: remyStatusLines,
            remyToolCalls: remyToolCalls,
            generatedImages: generatedImages,
            goalStatus: goalStatus,
            browserWaitingForUser: latest.browserWaitingForUser,
            remyTaskComplete: latest.remyTaskComplete,
            chatUUID: latest.chatUUID,
            messageUUID: latest.messageUUID,
            actionCards: inheritedCards.cards,
            actionCardSourceRowPK: inheritedCards.sourceRowPK,
            followUpSuggestions: followUpSuggestions ?? latest.followUpSuggestions,
            documentArtifacts: documentArtifacts,
            webSources: webSources,
            topLevelFieldNumbers: combinedTopLevelFields,
            unknownTopLevelFields: combinedUnknownTopLevelFields,
            unhandledMessageTreeFields: unhandledMessageTreeFields,
            protoTimestamp: latest.protoTimestamp,
            turnPairUserUUID: latest.turnPairUserUUID,
            remyDisplayTruncated: rows.contains(where: \.remyDisplayTruncated),
            toolCallsDisplayTruncated: combinedToolCallsTruncated,
            topLevelFieldsTruncated: rows.contains(where: \.topLevelFieldsTruncated),
            controlPlaneTruncated: controlPlaneTruncated,
            resultEvidence: evaluation.evidence,
            missingGeneratedImage: missingGeneratedImage
        )
    }

    private static func inheritedActionCardsWithSourceRowPK(
        rows: [CachedDecodedRow],
        latest: CachedDecodedRow
    ) -> (cards: [DecodedActionCard], sourceRowPK: Int64?) {
        guard let cardRowIdx = rows.lastIndex(where: { !$0.actionCards.isEmpty }) else {
            return (latest.actionCards, latest.actionCards.isEmpty ? nil : latest.pk)
        }
        if cardRowIdx == rows.count - 1 {
            return (rows[cardRowIdx].actionCards, rows[cardRowIdx].pk)
        }
        let cardRowHasF13 = rows[cardRowIdx].actionCards.contains { $0.source == .toolConsentF13 }
        let trailing = rows[(cardRowIdx + 1)...]
        let progressedPastCard = trailing.contains { row in
            row.goalStatus == .running
                || row.goalStatus == .done
                || row.remyTaskComplete
                || row.wasStopped
                || row.hasElicitationsBlock
                || row.unparsedConsentAfterLastCard
                || (row.hasToolConsentBlock && !cardRowHasF13)
                || (!row.hasToolConsentBlock
                    && row.completenessLabel == "complete"
                    && row.goalStatus != .blocked)
        }
        if progressedPastCard {
            return (latest.actionCards, latest.actionCards.isEmpty ? nil : latest.pk)
        }
        return (rows[cardRowIdx].actionCards, rows[cardRowIdx].pk)
    }

    static func deliveryStatusCode(_ status: ChatMessageDeliveryStatus) -> Int? {
        switch status {
        case .unspecified:
            return nil
        case .pending:
            return 1
        case .delivered:
            return 2
        case .failed:
            return 3
        }
    }

    static func unknownVarintsSummary(_ varints: [UInt64: UInt64]) -> String? {
        if varints.isEmpty { return nil }
        return varints.keys.sorted().map { key in
            "\(key):\(varints[key] ?? 0)"
        }.joined(separator: ",")
    }

    private static func combinedWaitingForUser(
        markdown: String,
        rows: [CachedDecodedRow],
        latest: CachedDecodedRow,
        goalStatus: RemyGoalStatus,
        activeConsent: Bool
    ) -> Bool {
        if latest.browserWaitingForUser { return true }
        if activeConsent { return true }
        let hasElicit = rows.contains(where: \.hasElicitationsBlock)
        guard hasElicit, !latest.remyTaskComplete, !latest.wasStopped else { return false }
        if goalStatus == .blocked || latest.goalStatus == .blocked { return true }
        let unanswered = markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let incomplete = latest.completionSignal != .complete
        return unanswered && incomplete
    }

    private static func combinedThoughtText(_ rows: [CachedDecodedRow]) -> String {
        var lines: [String] = []
        var seen: Set<String> = []
        for row in rows {
            for candidate in row.thoughtLines {
                guard lines.count < Self.maxCombinedThoughtLines else {
                    return lines.joined(separator: "\n")
                }
                var trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                if trimmed.count > Self.maxThoughtLineChars {
                    trimmed = String(trimmed.prefix(Self.maxThoughtLineChars))
                }
                guard seen.insert(trimmed).inserted else { continue }
                lines.append(trimmed)
            }
        }
        return lines.joined(separator: "\n")
    }
}
