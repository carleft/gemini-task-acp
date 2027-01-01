import Foundation

/// Builds conversation-order image layout indices from assistant message metadata and decrypted rows.
struct ConversationImageIndex {
    private let chatStore: PersistentChatStore

    init(chatStore: PersistentChatStore) {
        self.chatStore = chatStore
    }

    /// Locates one generated image in conversation order using the `(pk, opt)` decode cache.
    /// Fails closed (`nil`) when any assistant row in the chat cannot be decrypted.
    func computeImageAddress(
        chatUUID: String,
        messagePK: Int64,
        imageSlotKey: String,
        expectedStorePath: String? = nil,
        expectedStorePin: TurnStoreReadPin? = nil,
        afterAssistantPK: Int64? = nil,
        onBeforeDecode: (UInt64) -> Void,
        decodeRow: (MessageMeta, String, EncryptedAssistantRow, UInt64) -> CachedDecodedRow?
    ) -> DBImageAddress? {
        guard let layout = conversationImageLayout(
            chatUUID: chatUUID,
            expectedStorePath: expectedStorePath,
            expectedStorePin: expectedStorePin,
            onBeforeDecode: onBeforeDecode,
            decodeRow: decodeRow
        ) else {
            return nil
        }
        guard let turn = layout.turns.first(where: { $0.pk == messagePK }) else { return nil }
        if let pk = afterAssistantPK {
            guard pk > 0, messagePK > pk,
                  let previous = layout.turns.first(where: { $0.pk == pk }),
                  previous.ordinal < turn.ordinal else { return nil }
        }
        guard messagePK > 0, imageSlotKey.hasPrefix("slot:pk\(messagePK):") else { return nil }
        let matches = turn.images.indices.filter { turn.images[$0].slotKey == imageSlotKey }
        guard matches.count == 1, let imageIndex = matches.first else { return nil }
        return DBImageAddress(
            chatUUID: chatUUID,
            messagePK: messagePK,
            messageUUID: turn.messageUUID,
            messageIndex: turn.messageIndex,
            assistantTurnOrdinal: turn.ordinal,
            totalAssistantTurnsInChat: layout.turns.count,
            imageIndexInMessage: imageIndex,
            messageImageCount: turn.images.count,
            conversationImageIndex: turn.conversationImageOffset + imageIndex,
            totalConversationImages: layout.totalImages
        )
    }

    /// Counts generated images on assistant rows in `chatUUID`.
    /// When `upToInclusivePK` is set, count through that exact row in conversation order.
    /// Fails closed when any required assistant row cannot be decrypted.
    func conversationImageCount(
        chatUUID: String,
        upToInclusivePK: Int64?,
        expectedStorePath: String? = nil,
        expectedStorePin: TurnStoreReadPin? = nil,
        onBeforeDecode: (UInt64) -> Void,
        decodeRow: (MessageMeta, String, EncryptedAssistantRow, UInt64) -> CachedDecodedRow?
    ) -> Int? {
        guard let layout = conversationImageLayout(
            chatUUID: chatUUID,
            expectedStorePath: expectedStorePath,
            expectedStorePin: expectedStorePin,
            onBeforeDecode: onBeforeDecode,
            decodeRow: decodeRow
        ) else {
            return nil
        }
        guard let upToInclusivePK else { return layout.totalImages }
        guard let baseline = layout.turns.first(where: { $0.pk == upToInclusivePK }) else { return nil }
        return baseline.conversationImageOffset + baseline.images.count
    }

    private struct ConversationImageTurn {
        var pk: Int64
        var ordinal: Int
        var messageIndex: Int
        var messageUUID: String
        var images: [DecodedGeneratedImage]
        var conversationImageOffset: Int
    }

    private struct ConversationImageLayout {
        var turns: [ConversationImageTurn]
        var totalImages: Int
    }

    private struct SnapshotBatch {
        var assistant: [MessageMeta]
        var encryptedRows: [Int64: EncryptedAssistantRow]
    }

    private func conversationImageLayout(
        chatUUID: String,
        expectedStorePath: String? = nil,
        expectedStorePin: TurnStoreReadPin? = nil,
        onBeforeDecode: (UInt64) -> Void,
        decodeRow: (MessageMeta, String, EncryptedAssistantRow, UInt64) -> CachedDecodedRow?
    ) -> ConversationImageLayout? {
        guard !chatUUID.isEmpty else { return nil }
        do {
            guard let fetched = try chatStore.withReaderWithGeneration(expectedPath: expectedStorePath, expectedStorePin: expectedStorePin, { reader in
                try reader.withReadSnapshot {
                    let metas = try reader.allMessageMetas(chatUUID: chatUUID)
                    let assistant = collapsedAssistantMetas(metas.filter { !$0.isUser })
                    var map: [Int64: EncryptedAssistantRow] = [:]
                    for meta in assistant {
                        guard let row = try reader.encryptedAssistantRow(pk: meta.pk) else { return nil as SnapshotBatch? }
                        guard row.pk == meta.pk,
                              row.opt == meta.opt,
                              row.chatUUID.isEmpty || row.chatUUID == chatUUID,
                              meta.messageUUID.isEmpty || row.messageUUID.isEmpty || row.messageUUID == meta.messageUUID else {
                            return nil
                        }
                        map[meta.pk] = row
                    }
                    return SnapshotBatch(assistant: assistant, encryptedRows: map)
                }
            }) else {
                return nil
            }
            let generation = fetched.generation
            if chatStore.generation != generation {
                return nil
            }
            onBeforeDecode(generation)
            guard let batch = fetched.value else { return nil }
            var turns: [ConversationImageTurn] = []
            var offset = 0
            for (ordinal, meta) in batch.assistant.enumerated() {
                guard let encrypted = batch.encryptedRows[meta.pk],
                      let row = decodeRow(meta, chatUUID, encrypted, generation) else {
                    return nil
                }
                turns.append(
                    ConversationImageTurn(
                        pk: meta.pk,
                        ordinal: ordinal,
                        messageIndex: meta.messageIndex,
                        messageUUID: row.messageUUID.isEmpty ? meta.messageUUID : row.messageUUID,
                        images: row.generatedImages,
                        conversationImageOffset: offset
                    )
                )
                offset += row.generatedImages.count
            }
            guard chatStore.generation == generation else { return nil }
            return ConversationImageLayout(turns: turns, totalImages: offset)
        } catch {
            return nil
        }
    }

    private func collapsedAssistantMetas(_ rows: [MessageMeta]) -> [MessageMeta] {
        var bestByKey: [String: MessageMeta] = [:]
        for meta in rows {
            let uuid = meta.messageUUID.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = uuid.isEmpty ? "idx:\(meta.messageIndex)" : "uuid:\(uuid)"
            if let existing = bestByKey[key] {
                if meta.pk > existing.pk || (meta.pk == existing.pk && meta.opt > existing.opt) {
                    bestByKey[key] = meta
                }
            } else {
                bestByKey[key] = meta
            }
        }
        return bestByKey.values.sorted {
            $0.messageIndex != $1.messageIndex
                ? $0.messageIndex < $1.messageIndex
                : $0.pk < $1.pk
        }
    }
}