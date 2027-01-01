import Foundation

private struct CachedDecryptEntry {
    var opt: Int
    var row: CachedDecodedRow
}

/// Thread-safe bounded `(pk, opt)` cache for decrypted chat rows, invalidating on store generation changes.
final class ChatDecryptRowCache {
    private let maxCachedRows: Int
    private let lock = NSLock()
    private var cache: [Int64: CachedDecryptEntry] = [:]
    private var cacheOrder: [Int64] = []
    private var cachedStoreGeneration: UInt64 = 0

    init(maxCachedRows: Int) {
        self.maxCachedRows = maxCachedRows
    }

    func release(chatUUID: String) {
        guard !chatUUID.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        let stale = cacheOrder.filter { cache[$0]?.row.chatUUID == chatUUID }
        for key in stale {
            cache.removeValue(forKey: key)
        }
        cacheOrder.removeAll { stale.contains($0) }
    }

    func clear() {
        lock.lock()
        cache.removeAll()
        cacheOrder.removeAll()
        cachedStoreGeneration = 0
        lock.unlock()
    }

    func count() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return cache.count
    }

    func invalidateIfStoreChanged(generation: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        guard generation != cachedStoreGeneration else { return }
        cache.removeAll()
        cacheOrder.removeAll()
        cachedStoreGeneration = generation
    }

    func row(pk: Int64, opt: Int) -> CachedDecodedRow? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = cache[pk], entry.opt == opt else { return nil }
        return entry.row
    }

    func row(pk: Int64, opt: Int, expectedGeneration: UInt64) -> CachedDecodedRow? {
        lock.lock()
        defer { lock.unlock() }
        guard cachedStoreGeneration == expectedGeneration else { return nil }
        guard let entry = cache[pk], entry.opt == opt else { return nil }
        return entry.row
    }

    /// Keep first-seen non-empty alt/dimensions across row re-flushes, while allowing newer non-empty
    /// inline bytes (e.g. a later Z_OPT completing a truncated header) to replace stale bytes.
    func preserveFirstSeenImageMetadata(
        pk: Int64,
        images: [DecodedGeneratedImage]
    ) -> [DecodedGeneratedImage] {
        lock.lock()
        let previous = cache[pk]?.row.generatedImages ?? []
        lock.unlock()
        guard !previous.isEmpty else { return images }
        var previousBySlot: [String: DecodedGeneratedImage] = [:]
        for image in previous {
            if let slot = image.slotKey, !slot.isEmpty {
                previousBySlot[slot] = image
            }
        }
        return images.map { image in
            guard let slot = image.slotKey, let earlier = previousBySlot[slot] else { return image }
            var merged = DecodedMediaSupport.mergeImageMetadata(earlier, image)
            if let incomingData = image.data, !incomingData.isEmpty {
                merged.data = incomingData
                merged.mimeType = image.mimeType ?? merged.mimeType
            }
            merged.url = image.url ?? merged.url
            merged.urlKey = image.urlKey ?? merged.urlKey
            merged.dedupKey = image.dedupKey
            merged.slotKey = image.slotKey
            merged.localSlotKey = image.localSlotKey ?? merged.localSlotKey
            merged.blockOrdinal = image.blockOrdinal ?? merged.blockOrdinal
            merged.itemIndex = image.itemIndex ?? merged.itemIndex
            merged.blockSource = image.blockSource
            return merged
        }
    }

    func store(_ row: CachedDecodedRow) {
        lock.lock()
        defer { lock.unlock() }
        if cache[row.pk] == nil {
            cacheOrder.append(row.pk)
        }
        cache[row.pk] = CachedDecryptEntry(opt: row.opt, row: row)
        while cacheOrder.count > maxCachedRows {
            let oldest = cacheOrder.removeFirst()
            cache.removeValue(forKey: oldest)
        }
    }

    func store(_ row: CachedDecodedRow, generation: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        guard generation == cachedStoreGeneration else { return }
        if cache[row.pk] == nil {
            cacheOrder.append(row.pk)
        }
        cache[row.pk] = CachedDecryptEntry(opt: row.opt, row: row)
        while cacheOrder.count > maxCachedRows {
            let oldest = cacheOrder.removeFirst()
            cache.removeValue(forKey: oldest)
        }
    }
}
