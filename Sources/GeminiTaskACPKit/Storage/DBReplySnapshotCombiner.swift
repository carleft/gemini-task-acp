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
        var generatedImages: [DecodedGeneratedImage] = []
        var followUpSuggestions: DecodedFollowUpSuggestions? = nil
        var documentArtifacts: [DecodedDocumentArtifact] = []
        var webSources: [DecodedWebSource] = []
        var unhandledMessageTreeFields: [UnhandledMessageTreeField] = []
        let anyAuthoritativeWebSources = rows.contains {
            !$0.webSourcesFromFallbackOnly && !$0.webSources.isEmpty
        }
        for row in rows {
            remyStatusLines.append(contentsOf: row.remyStatusLines)
            remyToolCalls = DecodedMediaSupport.mergeToolCalls(
                remyToolCalls,
                row.remyToolCalls,
                cap: DecodedMediaSupport.maxToolCallsPerRow
            )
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
        let combinedWaiting = Self.combinedWaitingForUser(
            markdown: markdown,
            rows: rows,
            latest: latest,
            goalStatus: goalStatus
        )
        let completionSignal: DBCompletionSignal
        if anyStreaming || combinedWaiting || anyConsent {
            completionSignal = .streaming
        } else if latest.completionSignal == .complete {
            completionSignal = .complete
        } else if latest.completionSignal == .stopped {
            completionSignal = .stopped
        } else {
            completionSignal = latest.completionSignal
        }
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
            completenessLabel: latest.completenessLabel,
            segmentLabel: latest.segmentLabel,
            wasStopped: latest.wasStopped,
            abortReasonLabel: latest.abortReasonLabel,
            deliveryStatusLabel: latest.deliveryStatusLabel,
            deliveryStatusCode: latest.deliveryStatusCode,
            hasDeliveryFailure: rows.contains(where: \.hasDeliveryFailure),
            deliveryFailureRetryable: rows.last(where: \.hasDeliveryFailure)?.deliveryFailureRetryable ?? false,
            hasNonUserAbort: rows.contains(where: \.hasNonUserAbort),
            waitingForUser: combinedWaiting,
            hasToolConsentBlock: rows.contains(where: \.hasToolConsentBlock),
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
            actionCards: latest.actionCards,
            followUpSuggestions: followUpSuggestions ?? latest.followUpSuggestions,
            documentArtifacts: documentArtifacts,
            webSources: webSources,
            unhandledMessageTreeFields: unhandledMessageTreeFields,
            protoTimestamp: latest.protoTimestamp,
            turnPairUserUUID: latest.turnPairUserUUID,
            remyDisplayTruncated: rows.contains(where: \.remyDisplayTruncated),
            toolCallsDisplayTruncated: rows.contains(where: \.toolCallsDisplayTruncated),
            topLevelFieldsTruncated: rows.contains(where: \.topLevelFieldsTruncated)
        )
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
        goalStatus: RemyGoalStatus
    ) -> Bool {
        if latest.browserWaitingForUser { return true }
        if rows.contains(where: \.hasToolConsentBlock) { return true }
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
