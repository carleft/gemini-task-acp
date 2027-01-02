import Foundation

extension DecodedMediaSupport {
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
        var keyByUniqueTitle: [String: String] = [:]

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
            } else if !isEmptyStub && trimmedID.isEmpty && !trimmedTitle.isEmpty,
                      let stubKey = keyByTitleStub[trimmedTitle],
                      let stub = byKey[stubKey],
                      stub.inlineContent.isEmpty {
                matchedKey = stubKey
            } else if !isEmptyStub && !trimmedID.isEmpty && !trimmedTitle.isEmpty,
                      let stubKey = keyByTitleStub[trimmedTitle],
                      let stub = byKey[stubKey],
                      stub.inlineContent.isEmpty {
                matchedKey = stubKey
            } else if !isEmptyStub && trimmedID.isEmpty && !trimmedTitle.isEmpty,
                      let titleKey = keyByUniqueTitle[trimmedTitle],
                      let existingTitleArtifact = byKey[titleKey],
                      !existingTitleArtifact.inlineContent.isEmpty,
                      existingTitleArtifact.inlineContent != artifact.inlineContent {
                keyByUniqueTitle.removeValue(forKey: trimmedTitle)
                matchedKey = nil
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
                    if !artifact.inlineContent.isEmpty {
                        keyByUniqueTitle[trimmedTitle] = newKey != targetKey ? newKey : targetKey
                    }
                }
            } else if order.count < maxDocumentArtifacts {
                order.append(rawKey)
                byKey[rawKey] = artifact
                if isEmptyStub && trimmedID.isEmpty && !trimmedTitle.isEmpty {
                    keyByTitleStub[trimmedTitle] = rawKey
                } else if !isEmptyStub && trimmedID.isEmpty && !trimmedTitle.isEmpty,
                          keyByUniqueTitle[trimmedTitle] == nil {
                    keyByUniqueTitle[trimmedTitle] = rawKey
                }
            }
        }
        return order.compactMap { byKey[$0] }
    }

    private static func mergeSingleDocumentArtifact(
        existing: DecodedDocumentArtifact,
        incoming: DecodedDocumentArtifact
    ) -> DecodedDocumentArtifact {
        let incomingHasContent = !incoming.inlineContent.isEmpty
        let existingHasContent = !existing.inlineContent.isEmpty
        let preferIncomingContent: Bool
        if incomingHasContent && existingHasContent {
            if incoming.inlineContent == existing.inlineContent {
                preferIncomingContent = incoming.contentByteCount >= existing.contentByteCount
            } else if !existing.inlineContent.isEmpty && incoming.inlineContent.count > existing.inlineContent.count {
                preferIncomingContent = true
            } else if incoming.inlineContent.count < existing.inlineContent.count {
                preferIncomingContent = false
            } else {
                preferIncomingContent = true
            }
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
}
