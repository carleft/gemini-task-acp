import Foundation

/// Per-turn AX image export bookkeeping. Card ids stay out of logs.
final class ImageExportTurnState {
    var exportedCardIDs: Set<String> = []
    var cache: [String: ExportedGeneratedImage] = [:]
    var pending: [PendingImageExport] = []
    var turnStartConversationImageCount: Int? = nil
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

    func makeInitialState(chatUUID: String, firstTurn: Bool) -> ImageExportTurnState {
        let imageExport = ImageExportTurnState()
        let baselinePK = driver.turnBaselineAssistantPK(chatUUID: chatUUID)
        let baselineCount = driver.conversationImageCount(
            chatUUID: chatUUID,
            upToInclusivePK: baselinePK
        )
        if baselinePK != nil {
            imageExport.turnStartConversationImageCount = baselineCount
        } else if !firstTurn {
            imageExport.turnStartConversationImageCount = baselineCount ?? 0
        } else {
            imageExport.turnStartConversationImageCount = 0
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
        imageExport: ImageExportTurnState,
        control: TurnControl
    ) -> [TurnEvent] {
        let axExportEnabled = ImageExportSupport.axExportEnabled()
        let canDefer = axExportEnabled && driver.supportsAXImageExport
        let turnSettled = finishing
            || sample.dbCompletion == .complete
            || sample.dbCompletion == .stopped
        var output: [TurnEvent] = []

        func stripImages(_ batch: [TurnEvent]) -> [TurnEvent] {
            batch.filter { event in
                if case .imageGenerated = event { return false }
                return true
            }
        }

        if control.isCancelled() {
            imageExport.pending.removeAll()
            return stripImages(events)
        }

        if canDefer && turnSettled && !imageExport.pending.isEmpty {
            let pending = imageExport.pending
            imageExport.pending.removeAll()
            for item in pending {
                if control.isCancelled() {
                    imageExport.pending.removeAll()
                    return stripImages(output + events)
                }
                let refreshed = refreshPendingImage(item.image, sample: sample)
                if refreshed.data != nil {
                    output.append(.imageGenerated(image: refreshed, obsSeq: obsSeq))
                    continue
                }
                if let materialized = exportOrFallbackImage(
                    image: refreshed,
                    eventSeq: obsSeq,
                    chatUUID: chatUUID,
                    turnId: turnId,
                    obsSeq: obsSeq,
                    imageExport: imageExport,
                    sample: sample,
                    control: control,
                    axExportEnabled: axExportEnabled,
                    allowDefer: false,
                    isRetry: true
                ) {
                    output.append(materialized)
                }
            }
        }

        for event in events {
            guard case .imageGenerated(let image, let eventSeq) = event else {
                output.append(event)
                continue
            }
            if control.isCancelled() {
                imageExport.pending.removeAll()
                return stripImages(output)
            }
            if imageExport.pending.contains(where: { $0.image.dedupKey == image.dedupKey }) {
                continue
            }
            if let materialized = exportOrFallbackImage(
                image: image,
                eventSeq: eventSeq,
                chatUUID: chatUUID,
                turnId: turnId,
                obsSeq: obsSeq,
                imageExport: imageExport,
                sample: sample,
                control: control,
                axExportEnabled: axExportEnabled,
                allowDefer: canDefer && !turnSettled,
                isRetry: false
            ) {
                output.append(materialized)
            }
        }
        if control.isCancelled() {
            imageExport.pending.removeAll()
            return stripImages(output)
        }
        return output
    }

    private func refreshPendingImage(
        _ pending: DecodedGeneratedImage,
        sample: TurnObservation
    ) -> DecodedGeneratedImage {
        let latest = sample.generatedImages.first { $0.dedupKey == pending.dedupKey }
            ?? pending.urlKey.flatMap { urlKey in
                sample.generatedImages.first { $0.urlKey == urlKey }
            }
        guard let latest else { return pending }
        return DecodedMediaSupport.mergeImageMetadata(latest, pending)
    }

    private func logImageExport(turnId: String, obsSeq: Int, fields: String) {
        StderrLog.layer("ax", turnId: turnId, obsSeq: obsSeq, event: "image_export", fields: fields)
        turnLog.layer("ax", turnId: turnId, obsSeq: obsSeq, event: "image_export", fields: fields)
    }

    /// Returns a presentable image event, or `nil` when the image is deferred or dropped.
    private func exportOrFallbackImage(
        image: DecodedGeneratedImage,
        eventSeq: Int,
        chatUUID: String,
        turnId: String,
        obsSeq: Int,
        imageExport: ImageExportTurnState,
        sample: TurnObservation,
        control: TurnControl,
        axExportEnabled: Bool,
        allowDefer: Bool,
        isRetry: Bool
    ) -> TurnEvent? {
        if let data = image.data, !data.isEmpty {
            return .imageGenerated(image: image, obsSeq: eventSeq)
        }
        if let cached = imageExport.cache[image.dedupKey] {
            let enriched = image.withMaterializedData(
                cached.data,
                mimeType: cached.mimeType,
                widthPx: cached.widthPx,
                heightPx: cached.heightPx
            )
            return .imageGenerated(image: enriched, obsSeq: eventSeq)
        }
        guard axExportEnabled else {
            return .imageGenerated(image: image, obsSeq: eventSeq)
        }
        if control.isCancelled() {
            var fields = "result=cancelled ms=0"
            if isRetry { fields += " retry=true" }
            logImageExport(turnId: turnId, obsSeq: obsSeq, fields: fields)
            return nil
        }
        let started = Date()
        let slotKey = image.slotKey ?? image.dedupKey
        let messagePK = image.slotKey.flatMap(Self.pkFromSlotKey) ?? sample.latestRowPK ?? 0
        let address: DBImageAddress?
        if messagePK > 0 {
            address = driver.computeImageAddress(
                chatUUID: chatUUID,
                messagePK: messagePK,
                imageSlotKey: slotKey
            )
        } else {
            address = nil
        }
        guard let minIdx = imageExport.turnStartConversationImageCount else {
            var fields = "result=deferred_baseline ms=0 slot=\(slotKey)"
            if isRetry { fields += " retry=true" }
            logImageExport(turnId: turnId, obsSeq: obsSeq, fields: fields)
            return nil
        }
        let exported = driver.exportGeneratedImage(
            chatUUID: chatUUID,
            image: image,
            excludedCardIdentifiers: imageExport.exportedCardIDs,
            address: address,
            minConversationImageIndex: minIdx,
            shouldCancel: { control.isCancelled() }
        )
        let elapsed = max(0, Int((Date().timeIntervalSince(started) * 1000).rounded()))
        let selectionFields = imageExportSelectionFields(
            address: address,
            minIdx: minIdx
        )
        if control.isCancelled() {
            var fields = "result=cancelled ms=\(elapsed) \(selectionFields)"
            if isRetry { fields += " retry=true" }
            logImageExport(turnId: turnId, obsSeq: obsSeq, fields: fields)
            return nil
        }
        if let exported {
            if let card = exported.cardIdentifier, !card.isEmpty {
                imageExport.exportedCardIDs.insert(card)
            }
            imageExport.cache[image.dedupKey] = exported
            let ms = exported.elapsedMs > 0 ? exported.elapsedMs : elapsed
            var fields = "result=ok mimeType=\(exported.mimeType) byteSize=\(exported.data.count) ms=\(ms) \(selectionFields)"
            if isRetry { fields += " retry=true" }
            logImageExport(turnId: turnId, obsSeq: obsSeq, fields: fields)
            let enriched = image.withMaterializedData(
                exported.data,
                mimeType: exported.mimeType,
                widthPx: exported.widthPx,
                heightPx: exported.heightPx
            )
            return .imageGenerated(image: enriched, obsSeq: eventSeq)
        }
        var missFields = "result=miss ms=\(elapsed) \(selectionFields)"
        if allowDefer {
            missFields += " deferred=true"
        } else if isRetry {
            missFields += " retry=true"
        }
        logImageExport(turnId: turnId, obsSeq: obsSeq, fields: missFields)
        if allowDefer {
            if !imageExport.pending.contains(where: { $0.image.dedupKey == image.dedupKey }) {
                imageExport.pending.append(PendingImageExport(image: image, obsSeq: eventSeq))
            }
            return nil
        }
        return .imageGenerated(image: image, obsSeq: eventSeq)
    }

    private func imageExportSelectionFields(
        address: DBImageAddress?,
        minIdx: Int
    ) -> String {
        let reported = driver.lastImageExportLogFields()
        if !reported.isEmpty { return reported }
        guard let address else {
            return "selection=no_address cards=0 dbTotal=0 targetIdx=-1 minIdx=\(minIdx)"
        }
        return "selection=miss cards=0 dbTotal=\(address.totalConversationImages) targetIdx=\(address.conversationImageIndex) minIdx=\(minIdx)"
    }

    private static func pkFromSlotKey(_ slotKey: String) -> Int64? {
        // slot:pk418:f19.f21:0:0
        guard slotKey.hasPrefix("slot:pk") else { return nil }
        let rest = slotKey.dropFirst("slot:pk".count)
        let digits = rest.prefix(while: { $0.isNumber })
        return Int64(digits)
    }
}
