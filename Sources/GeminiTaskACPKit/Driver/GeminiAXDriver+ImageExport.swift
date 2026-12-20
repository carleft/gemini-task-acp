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

    static func sortCardsByFrameMaxY(_ cards: [ImageCardCandidate]) -> [ImageCardCandidate] {
        let framesUsable = cards.contains { card in
            guard let frame = card.frame else { return false }
            return frame.width > 0 || frame.height > 0
        }
        guard framesUsable else { return cards }
        return cards.sorted { lhs, rhs in
            let ly = lhs.frame?.maxY ?? 0
            let ry = rhs.frame?.maxY ?? 0
            if ly == ry { return false }
            return ly < ry
        }
    }

    static func fuzzyMatchStrength(cardDescription: String, altText: String) -> (matches: Bool, ratio: Double) {
        let match = descriptionsMatch(cardDescription: cardDescription, altText: altText)
        guard match.fuzzy else { return (false, 0) }
        let card = normalizeMatchText(cardDescription)
        let alt = normalizeMatchText(altText)
        guard !card.isEmpty, !alt.isEmpty else { return (false, 0) }
        let ratio = Double(min(card.count, alt.count)) / Double(max(card.count, alt.count))
        return (ratio >= 0.4, ratio)
    }

    static func normalizeMatchText(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func descriptionsMatch(cardDescription: String, altText: String) -> (exact: Bool, fuzzy: Bool) {
        let card = normalizeMatchText(cardDescription)
        let alt = normalizeMatchText(altText)
        guard !card.isEmpty, !alt.isEmpty else { return (false, false) }
        if card.caseInsensitiveCompare(alt) == .orderedSame {
            return (true, true)
        }
        guard card.count >= 12, alt.count >= 12 else { return (false, false) }
        let cardLower = card.lowercased()
        let altLower = alt.lowercased()
        let fuzzy = cardLower.hasPrefix(altLower)
            || altLower.hasPrefix(cardLower)
            || cardLower.contains(altLower)
            || altLower.contains(cardLower)
        return (false, fuzzy)
    }

    /// Picks the bottom-most unused generated-image card, preferring alt-text matches.
    static func selectCard(
        candidates: [ImageCardCandidate],
        image: DecodedGeneratedImage,
        excludedCardIdentifiers: Set<String>
    ) -> ImageCardCandidate? {
        let usable = candidates.filter { card in
            card.hasCopyImageAction && !excludedCardIdentifiers.contains(card.identifier)
        }
        guard !usable.isEmpty else { return nil }
        let sorted = sortCardsByFrameMaxY(usable)
        let alt = (image.altText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !alt.isEmpty {
            if let exact = sorted.last(where: { descriptionsMatch(cardDescription: $0.description, altText: alt).exact }) {
                return exact
            }
            let fuzzyMatches = sorted.filter { fuzzyMatchStrength(cardDescription: $0.description, altText: alt).matches }
            if fuzzyMatches.count == 1 {
                return fuzzyMatches[0]
            }
            if let bottomFuzzy = fuzzyMatches.last {
                return bottomFuzzy
            }
        }
        return sorted.last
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
        shouldCancel: @escaping () -> Bool
    ) -> ExportedGeneratedImage? {
        let started = Date()
        let globalDeadline = started.addingTimeInterval(TimeInterval(ImageExportSupport.exportTimeoutMs()) / 1000.0)
        guard ImageExportSupport.axExportEnabled() else { return nil }

        do {
            let context = try requireApp()
            if shouldCancel() { return nil }
            if !chatUUID.isEmpty, !isSelectedChat(chatUUID, in: context.window) {
                try focusImpl(chatUUID)
            }
            if shouldCancel() { return nil }
            let window = try refreshedWindow(context.app, context.application)
            guard let selected = waitForImageCard(
                window: window,
                image: image,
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

    private func waitForImageCard(
        window: AXUIElement,
        image: DecodedGeneratedImage,
        excludedCardIdentifiers: Set<String>,
        shouldCancel: @escaping () -> Bool,
        globalDeadline: Date
    ) -> (candidate: ImageExportSupport.ImageCardCandidate, element: AXUIElement)? {
        let cardWait = min(ImageExportSupport.cardPollSeconds, max(0, globalDeadline.timeIntervalSinceNow))
        let deadline = Date().addingTimeInterval(cardWait)
        while Date() < deadline {
            if shouldCancel() { return nil }
            if let match = pickImageCard(in: window, image: image, excludedCardIdentifiers: excludedCardIdentifiers) {
                return match
            }
            Thread.sleep(forTimeInterval: ImageExportSupport.pollIntervalSeconds)
        }
        return pickImageCard(in: window, image: image, excludedCardIdentifiers: excludedCardIdentifiers)
    }

    private func pickImageCard(
        in window: AXUIElement,
        image: DecodedGeneratedImage,
        excludedCardIdentifiers: Set<String>
    ) -> (candidate: ImageExportSupport.ImageCardCandidate, element: AXUIElement)? {
        let collected = collectImageCards(in: window)
        let candidates = collected.map(\.candidate)
        guard let picked = ImageExportSupport.selectCard(
            candidates: candidates,
            image: image,
            excludedCardIdentifiers: excludedCardIdentifiers
        ) else {
            return nil
        }
        return collected.last(where: {
            $0.candidate.identifier == picked.identifier && $0.candidate.description == picked.description
        })
    }

    private func collectImageCards(
        in window: AXUIElement
    ) -> [(candidate: ImageExportSupport.ImageCardCandidate, element: AXUIElement)] {
        var elements: [AXUIElement] = []
        axFindAll(window, maxDepth: 40, where: { element in
            axString(element, kAXRoleAttribute) == "AXButton"
        }, into: &elements)

        var output: [(candidate: ImageExportSupport.ImageCardCandidate, element: AXUIElement)] = []
        var seenIdentifiers = Set<String>()
        for (index, element) in elements.enumerated() {
            let names = axActionNames(element)
            let descriptions = names.map { axActionDescription(element, $0) }
            let rawIdentifier = axString(element, "AXIdentifier")
            let isCard = ImageExportSupport.isGeneratedImageCardIdentifier(rawIdentifier)
                || ImageExportSupport.findCopyImageAction(actionNames: names, descriptions: descriptions) != nil
            guard isCard else { continue }
            let hasCopy = ImageExportSupport.findCopyImageAction(actionNames: names, descriptions: descriptions) != nil
            let identifier = ImageExportSupport.disambiguateCardIdentifier(
                rawIdentifier,
                index: index,
                seen: &seenIdentifiers
            )
            output.append((
                candidate: ImageExportSupport.ImageCardCandidate(
                    identifier: identifier,
                    description: axString(element, kAXDescriptionAttribute),
                    parentHeader: parentHeader(of: element),
                    frame: axFrame(element),
                    hasCopyImageAction: hasCopy
                ),
                element: element
            ))
        }
        return output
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
