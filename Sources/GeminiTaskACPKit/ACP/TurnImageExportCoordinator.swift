import Foundation

/// Per-turn AX image export bookkeeping. Card ids stay out of logs.
final class ImageExportTurnState {
    var exportedCardIDs: Set<String> = []
    var missingImage = false
    var pending: [PendingImageExport] = []
    var turnStartConversationImageCount: Int? = nil
    var deadline: Date?
    var baselinePK: Int64 = 0
    var attemptedExportKeys: Set<String> = []
}

struct PendingImageExport {
    var image: DecodedGeneratedImage
    var obsSeq: Int
}

/// Coordinates per-turn generated image AX export, deferral, retry, and fallback materialization.
struct TurnImageExportCoordinator {
    private let driver: AgentDriver
    private let turnLog: TurnLog

    init(driver: AgentDriver, turnLog: TurnLog) {
        self.driver = driver
        self.turnLog = turnLog
    }

    func makeInitialState(chatUUID: String) -> ImageExportTurnState {
        let imageExport = ImageExportTurnState()
        switch driver.imageExportBaseline(chatUUID: chatUUID) {
        case .unknown:
            imageExport.turnStartConversationImageCount = nil
        case .verifiedEmpty:
            imageExport.turnStartConversationImageCount = 0
        case .assistantPK(let pk):
            guard pk > 0 else { return imageExport }
            imageExport.baselinePK = pk
            imageExport.turnStartConversationImageCount = driver.conversationImageCount(
                chatUUID: chatUUID,
                upToInclusivePK: pk
            )
        }
        return imageExport
    }

    func materializeGeneratedImages(
        events: [TurnEvent],
        chatUUID: String,
        turnId: String,
        obsSeq: Int,
        sample: TurnObservation,
        finishing: Bool,
        allowNewAXImageExport: Bool,
        exportDeadline: Date?,
        imageExport: ImageExportTurnState,
        control: TurnControl
    ) -> [TurnEvent] {
        let enabled = ImageExportSupport.axExportEnabled()
        let canExport = enabled && driver.supportsAXImageExport && allowNewAXImageExport
            && sample.dbCompletion != .stopped && !sample.wasStopped && sample.error == nil
        let settled = finishing || !allowNewAXImageExport || sample.dbCompletion == .stopped
            || sample.wasStopped || sample.error != nil
        let expired = { control.isCancelled() || (exportDeadline.map { Date() >= $0 } ?? false) }
        var output: [TurnEvent] = []

        func materialize(_ image: DecodedGeneratedImage, seq: Int) {
            guard !control.isCancelled() else { return }
            func log(_ result: String) {
                let fields = "result=\(result)"
                StderrLog.layer("ax", turnId: turnId, obsSeq: obsSeq, event: "image_export", fields: fields)
                turnLog.layer("ax", turnId: turnId, obsSeq: obsSeq, event: "image_export", fields: fields)
            }
            func unavailable(_ reason: String) {
                log(reason)
                if settled { imageExport.missingImage = true }
                else { imageExport.pending.append(PendingImageExport(image: image, obsSeq: seq)) }
            }
            guard let minIdx = imageExport.turnStartConversationImageCount, minIdx >= 0 else {
                return unavailable("deferred_baseline")
            }
            guard let slot = image.slotKey, slot == image.dedupKey,
                  let pk = Self.pkFromSlotKey(slot), pk > imageExport.baselinePK,
                  let address = driver.computeImageAddress(chatUUID: chatUUID, messagePK: pk, imageSlotKey: slot)
            else { return unavailable("no_address") }
            guard address.chatUUID == chatUUID else { return unavailable("address_chat_mismatch") }
            guard address.messagePK == pk,
                  address.conversationImageIndex >= minIdx,
                  address.conversationImageIndex < address.totalConversationImages,
                  address.assistantTurnOrdinal >= 0,
                  address.assistantTurnOrdinal < address.totalAssistantTurnsInChat,
                  address.imageIndexInMessage >= 0, address.imageIndexInMessage < address.messageImageCount,
                  address.messageImageCount <= address.totalConversationImages
            else { return unavailable("below_baseline minIdx=\(minIdx)") }
            guard !control.isCancelled() else { return }
            if let data = image.data, !data.isEmpty, data.count <= DecodedMediaSupport.maxImageBytes,
               let mime = ImageExportSupport.verifiedImageMIME(data) {
                var verified = image
                verified.mimeType = mime
                verified.url = DecodedMediaSupport.validatedHTTPURL(image.url)
                output.append(.imageGenerated(image: verified, obsSeq: seq))
                return
            }
            func fallback() {
                guard let url = DecodedMediaSupport.validatedHTTPURL(image.url) else {
                    return unavailable("missing_content")
                }
                var link = image
                link.url = url
                link.data = nil
                link.mimeType = nil
                output.append(.imageGenerated(image: link, obsSeq: seq))
            }
            guard canExport else {
                if enabled { log("capability_off") }
                return fallback()
            }
            guard !expired() else { log("deadline"); return fallback() }
            guard imageExport.attemptedExportKeys.insert(slot).inserted else {
                log("already_attempted")
                return fallback()
            }
            let exported = driver.exportGeneratedImage(
                chatUUID: chatUUID, image: image, excludedCardIdentifiers: imageExport.exportedCardIDs,
                address: address, minConversationImageIndex: minIdx, shouldCancel: expired
            )
            guard !control.isCancelled() else { log("cancelled"); return }
            guard !expired() else { log("deadline"); return fallback() }
            if let exported, exported.data.count <= DecodedMediaSupport.maxImageBytes,
               ImageExportSupport.verifiedImageMIME(exported.data) == exported.mimeType {
                if let card = exported.cardIdentifier, !card.isEmpty { imageExport.exportedCardIDs.insert(card) }
                log("ok byteSize=\(exported.data.count) ms=\(exported.elapsedMs)")
                let enriched = image.withMaterializedData(
                    exported.data, mimeType: exported.mimeType, widthPx: exported.widthPx, heightPx: exported.heightPx
                )
                output.append(.imageGenerated(image: enriched, obsSeq: seq))
            } else if settled {
                log("miss")
                fallback()
            } else {
                // Only refresh DB metadata at settlement. Never issue a second action.
                log("miss deferred=true")
                imageExport.pending.append(PendingImageExport(image: image, obsSeq: seq))
            }
        }

        if settled {
            let pending = imageExport.pending
            imageExport.pending.removeAll()
            for item in pending {
                if item.image.slotKey == nil, let key = item.image.urlKey,
                   sample.generatedImages.contains(where: { $0.slotKey != nil && $0.urlKey == key }) {
                    continue
                }
                let latest = sample.generatedImages.first {
                    $0.slotKey == item.image.slotKey && $0.dedupKey == item.image.dedupKey
                }
                materialize(latest ?? item.image, seq: item.obsSeq)
            }
        }
        for event in events {
            if case .imageGenerated(let image, let seq) = event {
                if !imageExport.pending.contains(where: { $0.image.dedupKey == image.dedupKey }) {
                    materialize(image, seq: seq)
                }
            } else {
                output.append(event)
            }
        }
        if control.isCancelled() {
            imageExport.pending.removeAll()
            output.removeAll { if case .imageGenerated = $0 { return true }; return false }
        }
        return output
    }

    private static func pkFromSlotKey(_ slotKey: String) -> Int64? {
        // slot:pk418:f19.f21:0:0
        guard slotKey.hasPrefix("slot:pk") else { return nil }
        let rest = slotKey.dropFirst("slot:pk".count)
        let digits = rest.prefix(while: { $0.isNumber })
        guard rest.dropFirst(digits.count).first == ":", !digits.isEmpty else { return nil }
        return Int64(digits)
    }
}