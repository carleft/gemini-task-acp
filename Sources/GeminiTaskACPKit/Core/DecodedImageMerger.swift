import Foundation

extension DecodedMediaSupport {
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
