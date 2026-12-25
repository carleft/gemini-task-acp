import AppKit
import ApplicationServices
import Foundation
import ImageIO

/// Pure helpers for matching Gemini image cards and normalizing pasteboard bytes.
enum ImageExportSupport {
    static let clipboardLock = NSLock()
    static let pngSoftLimit = 12 * 1024 * 1024
    static let jpegQuality = 0.90
    static let cardPollSeconds: TimeInterval = 4
    static let copyRetryDelaySeconds: TimeInterval = 0.20
    static let defaultTimeoutMs = 15_000
    static let pollIntervalSeconds: TimeInterval = 0.10
    static let maxImageDimensionPx = 16_384

    struct ImageCardCandidate: Equatable {
        var identifier: String
        var description: String
        var parentHeader: String
        var frame: CGRect?
        var hasCopyImageAction: Bool
        var conversationIndex: Int = -1
    }

    struct AssistantImageRow: Equatable {
        var cards: [ImageCardCandidate]
    }

    struct ImageCardSelection: Equatable {
        var card: ImageCardCandidate
        var selection: String
    }

    struct NormalizedImage: Equatable {
        var data: Data
        var mimeType: String
        var widthPx: Int?
        var heightPx: Int?
    }

    struct PasteboardSnapshot: Equatable {
        var items: [[NSPasteboard.PasteboardType: Data]]
        var isComplete: Bool
    }

    static func axExportEnabled(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        let raw = (environment["GEMINI_TASK_ACP_IMAGE_AX_EXPORT"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !["0", "false", "no", "off"].contains(raw)
    }

    static func exportTimeoutMs(environment: [String: String] = ProcessInfo.processInfo.environment) -> Int {
        if let raw = environment["GEMINI_TASK_ACP_IMAGE_EXPORT_TIMEOUT_MS"],
           let value = Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
           value > 0 {
            return value
        }
        return defaultTimeoutMs
    }

    static func isCopyImageLabel(_ raw: String) -> Bool {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return value == "copy image" || value == "复制图片"
    }

    static func rawActionHasCopyImageName(_ rawAction: String) -> Bool {
        for line in rawAction.split(whereSeparator: \.isNewline) {
            let trimmed = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
            let lowered = trimmed.lowercased()
            if lowered == "name:copy image" || lowered == "name:复制图片" {
                return true
            }
        }
        return false
    }

    /// Returns the exact raw `AXActionNames` entry to pass to `AXUIElementPerformAction`.
    static func findCopyImageAction(actionNames: [String], descriptions: [String] = []) -> String? {
        for (index, raw) in actionNames.enumerated() {
            if index < descriptions.count, isCopyImageLabel(descriptions[index]) {
                return raw
            }
            if rawActionHasCopyImageName(raw) {
                return raw
            }
        }
        return nil
    }

    static func isGeneratedImageCardIdentifier(_ identifier: String) -> Bool {
        identifier.hasPrefix("tab_stop_rich_image_card_") || identifier.hasPrefix("rich_image_card_")
    }

    static func disambiguateCardIdentifier(_ raw: String, index: Int, seen: inout Set<String>) -> String {
        var identifier = raw.isEmpty ? "anon_image_card_\(index)" : raw
        if seen.contains(identifier) {
            identifier = "\(identifier)#\(index)"
        }
        seen.insert(identifier)
        return identifier
    }

    /// Picks an image card from a DB address. Never falls back to frame order or alt-text guesses.
    static func selectCardByDBAddress(
        address: DBImageAddress,
        assistantRows: [AssistantImageRow],
        allCardsInChat: [ImageCardCandidate],
        minConversationImageIndex: Int
    ) -> ImageCardSelection? {
        if address.conversationImageIndex < minConversationImageIndex
            || allCardsInChat.count < address.totalConversationImages
            || address.conversationImageIndex >= allCardsInChat.count {
            return nil
        }
        if assistantRows.count == address.totalAssistantTurnsInChat,
           address.assistantTurnOrdinal >= 0,
           address.assistantTurnOrdinal < assistantRows.count {
            let row = assistantRows[address.assistantTurnOrdinal]
            if row.cards.count == address.messageImageCount,
               address.imageIndexInMessage >= 0,
               address.imageIndexInMessage < row.cards.count {
                let card = row.cards[address.imageIndexInMessage]
                guard card.conversationIndex == address.conversationImageIndex,
                      card.conversationIndex >= minConversationImageIndex else {
                    return nil
                }
                return ImageCardSelection(card: card, selection: "db_row")
            }
        }
        if allCardsInChat.count == address.totalConversationImages {
            return ImageCardSelection(
                card: allCardsInChat[address.conversationImageIndex],
                selection: "db_conv_idx"
            )
        }
        return nil
    }

    static func imagePixelDimensionsFromSource(_ data: Data) -> (width: Int?, height: Int?) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return (nil, nil)
        }
        let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue
        let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue
        return (width, height)
    }

    static func imageDimensions(_ data: Data) -> (width: Int?, height: Int?) {
        let fromSource = imagePixelDimensionsFromSource(data)
        if fromSource.width != nil {
            return fromSource
        }
        if let rep = NSBitmapImageRep(data: data) {
            return (rep.pixelsWide, rep.pixelsHigh)
        }
        return (nil, nil)
    }

    static func validatedNormalized(data: Data, mimeType: String) -> NormalizedImage? {
        guard !data.isEmpty, data.count <= DecodedMediaSupport.maxImageBytes else { return nil }
        guard let sniffed = DecodedMediaSupport.detectImageMagic(data), sniffed == mimeType || mimeType.isEmpty else {
            return nil
        }
        let dims = imageDimensions(data)
        return NormalizedImage(data: data, mimeType: sniffed, widthPx: dims.width, heightPx: dims.height)
    }

    static func normalizedFromTIFFRepresentations(png: Data, jpeg: Data?) -> NormalizedImage? {
        if png.count <= pngSoftLimit {
            return validatedNormalized(data: png, mimeType: "image/png")
        }
        if png.count <= DecodedMediaSupport.maxImageBytes {
            if let jpeg, !jpeg.isEmpty, jpeg.count <= DecodedMediaSupport.maxImageBytes,
               let normalized = validatedNormalized(data: jpeg, mimeType: "image/jpeg") {
                return normalized
            }
            return validatedNormalized(data: png, mimeType: "image/png")
        }
        guard let jpeg, !jpeg.isEmpty else { return nil }
        return validatedNormalized(data: jpeg, mimeType: "image/jpeg")
    }

    static func convertTIFF(_ data: Data) -> NormalizedImage? {
        let dims = imagePixelDimensionsFromSource(data)
        if let w = dims.width, w > maxImageDimensionPx { return nil }
        if let h = dims.height, h > maxImageDimensionPx { return nil }
        guard let rep = NSBitmapImageRep(data: data) else { return nil }
        guard let png = rep.representation(using: .png, properties: [:]), !png.isEmpty else { return nil }
        let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: jpegQuality])
        return normalizedFromTIFFRepresentations(png: png, jpeg: jpeg)
    }

    /// Prefers PNG, then JPEG, then WebP, then TIFF converted to PNG/JPEG.
    static func normalizePasteboardImage(representations: [(type: String, data: Data)]) -> NormalizedImage? {
        let order = ["public.png", "public.jpeg", "org.webmproject.webp", "public.tiff"]
        var byType: [String: Data] = [:]
        for item in representations where !item.data.isEmpty {
            if byType[item.type] == nil {
                byType[item.type] = item.data
            }
        }
        for type in order {
            guard let data = byType[type] else { continue }
            if type == "public.tiff" {
                if let converted = convertTIFF(data) { return converted }
                continue
            }
            let mime: String
            switch type {
            case "public.png": mime = "image/png"
            case "public.jpeg": mime = "image/jpeg"
            default: mime = "image/webp"
            }
            if let normalized = validatedNormalized(data: data, mimeType: mime) {
                return normalized
            }
        }
        return nil
    }

    static func pasteboardHasImage(_ pasteboard: NSPasteboard) -> Bool {
        let types: [NSPasteboard.PasteboardType] = [
            .png,
            NSPasteboard.PasteboardType("public.jpeg"),
            NSPasteboard.PasteboardType("public.tiff"),
            NSPasteboard.PasteboardType("org.webmproject.webp"),
            .tiff,
        ]
        if pasteboard.availableType(from: types) != nil { return true }
        if let items = pasteboard.pasteboardItems {
            for item in items {
                if item.availableType(from: types) != nil { return true }
            }
        }
        return false
    }

    static func readPasteboardRepresentations(_ pasteboard: NSPasteboard) -> [(type: String, data: Data)] {
        var output: [(type: String, data: Data)] = []
        let wanted = ["public.png", "public.jpeg", "org.webmproject.webp", "public.tiff"]
        if let items = pasteboard.pasteboardItems {
            for item in items {
                for type in wanted {
                    let pbType = NSPasteboard.PasteboardType(type)
                    if let data = item.data(forType: pbType), !data.isEmpty {
                        output.append((type, data))
                    }
                }
            }
        }
        if output.isEmpty {
            for type in wanted {
                let pbType = NSPasteboard.PasteboardType(type)
                if let data = pasteboard.data(forType: pbType), !data.isEmpty {
                    output.append((type, data))
                }
            }
        }
        return output
    }

    static func snapshotPasteboard(_ pasteboard: NSPasteboard) -> PasteboardSnapshot {
        guard let items = pasteboard.pasteboardItems else {
            return PasteboardSnapshot(items: [], isComplete: false)
        }
        var storedItems: [[NSPasteboard.PasteboardType: Data]] = []
        var complete = true
        for item in items {
            var stored: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                guard let data = item.data(forType: type) else {
                    complete = false
                    continue
                }
                stored[type] = data
            }
            storedItems.append(stored)
        }
        return PasteboardSnapshot(items: storedItems, isComplete: complete)
    }

    static func shouldRestorePasteboard(
        snapshot: PasteboardSnapshot,
        mutatedByCopyChangeCount: Int?,
        currentChangeCount: Int
    ) -> Bool {
        snapshot.isComplete
            && mutatedByCopyChangeCount != nil
            && currentChangeCount == mutatedByCopyChangeCount
    }

    static func restorePasteboard(_ pasteboard: NSPasteboard, snapshot: PasteboardSnapshot) {
        restorePasteboard(pasteboard, snapshot: snapshot.items)
    }

    static func restorePasteboard(_ pasteboard: NSPasteboard, snapshot: [[NSPasteboard.PasteboardType: Data]]) {
        pasteboard.clearContents()
        guard !snapshot.isEmpty else { return }
        var objects: [NSPasteboardItem] = []
        for item in snapshot {
            let restored = NSPasteboardItem()
            for (type, data) in item {
                restored.setData(data, forType: type)
            }
            objects.append(restored)
        }
        pasteboard.writeObjects(objects)
    }

    /// Runs the copy action in pure background and polls for the pasted result until `deadline`.
    ///
    /// There is no activation path in here. The action is performed as-is (once, or twice after a
    /// short delay when the first `AXUIElementPerformAction` fails), then the pasteboard is polled
    /// for the whole remaining budget so Gemini's first uncached `DownloadGeneratedImage` RPC
    /// (observed 6–13 s) can land while another app stays frontmost. The caller wraps only the
    /// short action call in `preservingFocus` as a defensive net.
    static func copyImageInPureBackground<T>(
        deadline: Date,
        pollInterval: TimeInterval = pollIntervalSeconds,
        retryDelay: TimeInterval = copyRetryDelaySeconds,
        now: () -> Date = { Date() },
        sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
        shouldCancel: () -> Bool,
        performCopy: () -> Bool,
        readResult: () -> T?
    ) -> T? {
        guard !shouldCancel(), now() < deadline else { return nil }
        if !performCopy() {
            if shouldCancel() { return nil }
            if let result = readResult() { return result }
            var remainingRetry = min(retryDelay, deadline.timeIntervalSince(now()))
            while remainingRetry > 0 {
                if shouldCancel() { return nil }
                if let result = readResult() { return result }
                let step = min(pollInterval, remainingRetry)
                sleep(step)
                remainingRetry -= step
            }
            guard !shouldCancel(), now() < deadline else { return nil }
            if let result = readResult() { return result }
            _ = performCopy()
        }
        while now() < deadline {
            if shouldCancel() { return nil }
            if let result = readResult() { return result }
            let remaining = deadline.timeIntervalSince(now())
            if remaining <= 0 { break }
            sleep(min(pollInterval, remaining))
        }
        if shouldCancel() { return nil }
        return readResult()
    }
}

extension LiveGeminiAXDriver {
    func exportGeneratedImageImpl(
        chatUUID: String,
        image: DecodedGeneratedImage,
        excludedCardIdentifiers: Set<String>,
        address: DBImageAddress?,
        minConversationImageIndex: Int,
        shouldCancel: @escaping () -> Bool
    ) -> ExportedGeneratedImage? {
        let started = Date()
        let globalDeadline = started.addingTimeInterval(TimeInterval(ImageExportSupport.exportTimeoutMs()) / 1000.0)
        lastImageExportDiagnostics = imageExportLogFields(
            selection: address == nil ? "no_address" : "miss",
            cards: 0,
            dbTotal: address?.totalConversationImages ?? 0,
            targetIdx: address?.conversationImageIndex ?? -1,
            minIdx: minConversationImageIndex
        )
        guard ImageExportSupport.axExportEnabled() else { return nil }
        guard let address else { return nil }

        do {
            let context = try requireApp()
            if shouldCancel() { return nil }
            if !chatUUID.isEmpty, !activeChatMatchesForExport(chatUUID, in: context.window) {
                lastImageExportDiagnostics = imageExportLogFields(
                    selection: "chat_mismatch",
                    cards: 0,
                    dbTotal: address.totalConversationImages,
                    targetIdx: address.conversationImageIndex,
                    minIdx: minConversationImageIndex
                )
                return nil
            }
            if shouldCancel() { return nil }
            let window = try refreshedWindow(context.app, context.application)
            guard let selected = waitForImageCard(
                window: window,
                address: address,
                minConversationImageIndex: minConversationImageIndex,
                excludedCardIdentifiers: excludedCardIdentifiers,
                shouldCancel: shouldCancel,
                globalDeadline: globalDeadline
            ) else {
                return nil
            }
            if shouldCancel() { return nil }
            return copyImageFromCard(
                selected.element,
                cardIdentifier: selected.candidate.identifier,
                started: started,
                globalDeadline: globalDeadline,
                shouldCancel: shouldCancel
            )
        } catch {
            return nil
        }
    }

    private func imageExportLogFields(
        selection: String,
        cards: Int,
        dbTotal: Int,
        targetIdx: Int,
        minIdx: Int
    ) -> String {
        "selection=\(selection) cards=\(cards) dbTotal=\(dbTotal) targetIdx=\(targetIdx) minIdx=\(minIdx)"
    }

    /// Sidebar `AXSelected` is authoritative. Window title stays stale on the Agent view.
    func activeChatMatchesForExport(_ chatUUID: String, in window: AXUIElement) -> Bool {
        if agentViewIsActive(in: window) { return false }
        return isSelectedChat(chatUUID, in: window)
    }

    func agentViewIsActive(in window: AXUIElement) -> Bool {
        axFind(window, maxDepth: 8, where: { element in
            let role = axString(element, kAXRoleAttribute)
            let identifier = axString(element, "AXIdentifier")
            return role == "AXOpaqueProviderList" || identifier == "AXOpaqueProviderList"
        }) != nil
    }

    private func waitForImageCard(
        window: AXUIElement,
        address: DBImageAddress,
        minConversationImageIndex: Int,
        excludedCardIdentifiers: Set<String>,
        shouldCancel: @escaping () -> Bool,
        globalDeadline: Date
    ) -> (candidate: ImageExportSupport.ImageCardCandidate, element: AXUIElement)? {
        let cardWait = min(ImageExportSupport.cardPollSeconds, max(0, globalDeadline.timeIntervalSinceNow))
        let deadline = Date().addingTimeInterval(cardWait)
        while Date() < deadline {
            if shouldCancel() { return nil }
            if let match = pickImageCard(
                in: window,
                address: address,
                minConversationImageIndex: minConversationImageIndex,
                excludedCardIdentifiers: excludedCardIdentifiers
            ) {
                return match
            }
            Thread.sleep(forTimeInterval: ImageExportSupport.pollIntervalSeconds)
        }
        return pickImageCard(
            in: window,
            address: address,
            minConversationImageIndex: minConversationImageIndex,
            excludedCardIdentifiers: excludedCardIdentifiers
        )
    }

    private func pickImageCard(
        in window: AXUIElement,
        address: DBImageAddress,
        minConversationImageIndex: Int,
        excludedCardIdentifiers: Set<String>
    ) -> (candidate: ImageExportSupport.ImageCardCandidate, element: AXUIElement)? {
        let collected = collectImageCards(in: window)
        let assistantRows = collected.assistantRows.map { row in
            ImageExportSupport.AssistantImageRow(cards: row.cards.map(\.candidate))
        }
        let allCards = collected.allCards.map(\.candidate)
        guard let picked = ImageExportSupport.selectCardByDBAddress(
            address: address,
            assistantRows: assistantRows,
            allCardsInChat: allCards,
            minConversationImageIndex: minConversationImageIndex
        ) else {
            return nil
        }
        let index = picked.card.conversationIndex
        guard index >= 0, index < collected.allCards.count else { return nil }
        let item = collected.allCards[index]
        if excludedCardIdentifiers.contains(item.candidate.identifier) {
            lastImageExportDiagnostics = imageExportLogFields(
                selection: "excluded",
                cards: collected.allCards.count,
                dbTotal: address.totalConversationImages,
                targetIdx: address.conversationImageIndex,
                minIdx: minConversationImageIndex
            )
            return nil
        }
        lastImageExportDiagnostics = imageExportLogFields(
            selection: picked.selection,
            cards: collected.allCards.count,
            dbTotal: address.totalConversationImages,
            targetIdx: address.conversationImageIndex,
            minIdx: minConversationImageIndex
        )
        return (candidate: item.candidate, element: item.element)
    }

    private struct CollectedImageCard {
        var candidate: ImageExportSupport.ImageCardCandidate
        var element: AXUIElement
    }

    private struct CollectedAssistantRow {
        var cards: [CollectedImageCard]
    }

    private struct CollectedImageCards {
        var allCards: [CollectedImageCard]
        var assistantRows: [CollectedAssistantRow]
    }

    /// Collect generated-image cards from the chat message scroll area in AX tree order.
    private func collectImageCards(in window: AXUIElement) -> CollectedImageCards {
        let content = cachedContentContainer(in: window)
        guard let scrollArea = cachedScrollBar(in: window, content: content).area else {
            return CollectedImageCards(allCards: [], assistantRows: [])
        }
        var allCards: [CollectedImageCard] = []
        var assistantRows: [CollectedAssistantRow] = []
        var nextConversationIndex = 0
        var seenCardIDs: Set<String> = []
        walkChatRows(
            scrollArea,
            depth: 0,
            allCards: &allCards,
            assistantRows: &assistantRows,
            nextConversationIndex: &nextConversationIndex,
            seenCardIDs: &seenCardIDs
        )
        return CollectedImageCards(allCards: allCards, assistantRows: assistantRows)
    }

    private func walkChatRows(
        _ element: AXUIElement,
        depth: Int,
        allCards: inout [CollectedImageCard],
        assistantRows: inout [CollectedAssistantRow],
        nextConversationIndex: inout Int,
        seenCardIDs: inout Set<String>
    ) {
        if depth > 40 { return }
        let role = axString(element, kAXRoleAttribute)
        if role == "AXOutline" || role == "AXMenu" || role == "AXMenuBar" { return }
        if role == "AXRow" {
            var rowCards: [CollectedImageCard] = []
            collectCardsInTreeOrder(
                element,
                depth: 0,
                nextConversationIndex: &nextConversationIndex,
                seenCardIDs: &seenCardIDs,
                into: &rowCards
            )
            let assistant = isAssistantTurnRow(element, cards: rowCards)
            if assistant {
                assistantRows.append(CollectedAssistantRow(cards: rowCards))
            }
            allCards.append(contentsOf: rowCards)
            return
        }
        if isGeneratedImageCard(element) {
            appendImageCard(
                element,
                nextConversationIndex: &nextConversationIndex,
                seenCardIDs: &seenCardIDs,
                into: &allCards
            )
            return
        }
        for child in axChildren(element) {
            walkChatRows(
                child,
                depth: depth + 1,
                allCards: &allCards,
                assistantRows: &assistantRows,
                nextConversationIndex: &nextConversationIndex,
                seenCardIDs: &seenCardIDs
            )
        }
    }

    private func collectCardsInTreeOrder(
        _ element: AXUIElement,
        depth: Int,
        nextConversationIndex: inout Int,
        seenCardIDs: inout Set<String>,
        into output: inout [CollectedImageCard]
    ) {
        if depth > 40 { return }
        if isGeneratedImageCard(element) {
            appendImageCard(
                element,
                nextConversationIndex: &nextConversationIndex,
                seenCardIDs: &seenCardIDs,
                into: &output
            )
            return
        }
        for child in axChildren(element) {
            collectCardsInTreeOrder(
                child,
                depth: depth + 1,
                nextConversationIndex: &nextConversationIndex,
                seenCardIDs: &seenCardIDs,
                into: &output
            )
        }
    }

    private func isGeneratedImageCard(_ element: AXUIElement) -> Bool {
        let rawIdentifier = axString(element, "AXIdentifier")
        if ImageExportSupport.isGeneratedImageCardIdentifier(rawIdentifier) { return true }
        let names = axActionNames(element)
        let descriptions = names.map { axActionDescription(element, $0) }
        return ImageExportSupport.findCopyImageAction(actionNames: names, descriptions: descriptions) != nil
            && axString(element, kAXRoleAttribute) == "AXButton"
    }

    private func appendImageCard(
        _ element: AXUIElement,
        nextConversationIndex: inout Int,
        seenCardIDs: inout Set<String>,
        into output: inout [CollectedImageCard]
    ) {
        let names = axActionNames(element)
        let descriptions = names.map { axActionDescription(element, $0) }
        let rawIdentifier = axString(element, "AXIdentifier")
        let identifier = ImageExportSupport.disambiguateCardIdentifier(
            rawIdentifier,
            index: nextConversationIndex,
            seen: &seenCardIDs
        )
        let hasCopy = ImageExportSupport.findCopyImageAction(actionNames: names, descriptions: descriptions) != nil
        let conversationIndex = nextConversationIndex
        nextConversationIndex += 1
        output.append(
            CollectedImageCard(
                candidate: ImageExportSupport.ImageCardCandidate(
                    identifier: identifier,
                    description: axString(element, kAXDescriptionAttribute),
                    parentHeader: parentHeader(of: element),
                    frame: axFrame(element),
                    hasCopyImageAction: hasCopy,
                    conversationIndex: conversationIndex
                ),
                element: element
            )
        )
    }

    /// Assistant turns carry generated-image cards or reply chrome; user/footer rows do not.
    private func isAssistantTurnRow(
        _ row: AXUIElement,
        cards: [CollectedImageCard]
    ) -> Bool {
        if !cards.isEmpty { return true }
        var buttons: [AXUIElement] = []
        axFindAll(row, maxDepth: 12, where: { axString($0, kAXRoleAttribute) == "AXButton" }, into: &buttons)
        var hasThumb = false
        var hasStandaloneCopy = false
        for button in buttons {
            let identifier = axString(button, "AXIdentifier")
            let title = axString(button, kAXTitleAttribute)
            let description = axString(button, kAXDescriptionAttribute)
            if identifier == "copy-button"
                || GeminiUICatalog.isCopyResponseLabel(title)
                || GeminiUICatalog.isCopyResponseLabel(description) {
                return true
            }
            let folded = (title + " " + description).lowercased()
            if GeminiUICatalog.isAssistantThumbButton(
                identifier: identifier,
                title: title,
                description: description
            ) {
                hasThumb = true
            }
            if GeminiUICatalog.isAuxiliaryCopyLabel(title) || GeminiUICatalog.isAuxiliaryCopyLabel(description) {
                hasStandaloneCopy = true
            }
            if folded.contains("regenerate") || title.contains("重新生成") || description.contains("重新生成") {
                return true
            }
        }
        return hasThumb && hasStandaloneCopy
    }

    private func parentHeader(of element: AXUIElement) -> String {
        var current = axParent(element)
        var hops = 0
        while let node = current, hops < 8 {
            let role = axString(node, kAXRoleAttribute)
            if role == "AXHeading" || role == "AXRow" || role == "AXGroup" {
                let description = axString(node, kAXDescriptionAttribute)
                if !description.isEmpty { return description }
                let title = axString(node, kAXTitleAttribute)
                if !title.isEmpty { return title }
            }
            current = axParent(node)
            hops += 1
        }
        return ""
    }

    private func copyImageFromCard(
        _ card: AXUIElement,
        cardIdentifier: String,
        started: Date,
        globalDeadline: Date,
        shouldCancel: @escaping () -> Bool
    ) -> ExportedGeneratedImage? {
        let names = axActionNames(card)
        let descriptions = names.map { axActionDescription(card, $0) }
        guard let rawAction = ImageExportSupport.findCopyImageAction(actionNames: names, descriptions: descriptions) else {
            return nil
        }

        let pasteboard = NSPasteboard.general
        ImageExportSupport.clipboardLock.lock()
        let snapshot = ImageExportSupport.snapshotPasteboard(pasteboard)
        let snapshotChangeCount = pasteboard.changeCount
        ImageExportSupport.clipboardLock.unlock()

        var mutatedByCopyChangeCount: Int?
        defer {
            ImageExportSupport.clipboardLock.lock()
            defer { ImageExportSupport.clipboardLock.unlock() }
            if ImageExportSupport.shouldRestorePasteboard(
                snapshot: snapshot,
                mutatedByCopyChangeCount: mutatedByCopyChangeCount,
                currentChangeCount: pasteboard.changeCount
            ) {
                ImageExportSupport.restorePasteboard(pasteboard, snapshot: snapshot)
            }
        }

        func markMutationIfOurCopy() {
            let current = pasteboard.changeCount
            if current == snapshotChangeCount + 1, ImageExportSupport.pasteboardHasImage(pasteboard) {
                mutatedByCopyChangeCount = current
            }
        }

        func tryReadCopiedImage() -> ExportedGeneratedImage? {
            ImageExportSupport.clipboardLock.lock()
            defer { ImageExportSupport.clipboardLock.unlock() }
            let current = pasteboard.changeCount
            if current < snapshotChangeCount || current == snapshotChangeCount {
                return nil
            }
            if current > snapshotChangeCount + 1 {
                mutatedByCopyChangeCount = nil
                return nil
            }
            if ImageExportSupport.pasteboardHasImage(pasteboard) {
                markMutationIfOurCopy()
            }
            guard let normalized = ImageExportSupport.normalizePasteboardImage(
                representations: ImageExportSupport.readPasteboardRepresentations(pasteboard)
            ) else {
                return nil
            }
            let elapsed = max(0, Int((Date().timeIntervalSince(started) * 1000).rounded()))
            return ExportedGeneratedImage(
                data: normalized.data,
                mimeType: normalized.mimeType,
                cardIdentifier: cardIdentifier,
                widthPx: normalized.widthPx,
                heightPx: normalized.heightPx,
                elapsedMs: elapsed
            )
        }

        return ImageExportSupport.copyImageInPureBackground(
            deadline: globalDeadline,
            // A foreign pasteboard write (or user copy) beyond our single mutation ends the wait early.
            shouldCancel: {
                if shouldCancel() { return true }
                ImageExportSupport.clipboardLock.lock()
                let foreign = pasteboard.changeCount > snapshotChangeCount + 1
                ImageExportSupport.clipboardLock.unlock()
                return foreign
            },
            performCopy: {
                preservingFocus("exportGeneratedImage") {
                    AXUIElementPerformAction(card, rawAction as CFString) == .success
                }
            },
            readResult: {
                tryReadCopiedImage()
            }
        )
    }
}
