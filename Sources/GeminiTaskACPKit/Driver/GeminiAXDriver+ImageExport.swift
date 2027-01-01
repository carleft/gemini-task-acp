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
        _ = environment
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

    /// Recognizes historical Copy labels without invoking the action.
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
        if minConversationImageIndex < 0 || address.conversationImageIndex < minConversationImageIndex
            || allCardsInChat.count != address.totalConversationImages
            || assistantRows.flatMap({ $0.cards }) != allCardsInChat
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
                guard card.hasCopyImageAction, !card.identifier.isEmpty,
                      allCardsInChat.filter({ $0.identifier == card.identifier }).count == 1,
                      allCardsInChat[address.conversationImageIndex] == card,
                      card.conversationIndex == address.conversationImageIndex,
                      card.conversationIndex >= minConversationImageIndex else {
                    return nil
                }
                return ImageCardSelection(card: card, selection: "db_row")
            }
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

    static func verifiedImageMIME(_ data: Data) -> String? {
        guard data.count <= DecodedMediaSupport.maxImageBytes,
              let mime = DecodedMediaSupport.sniffMIME(data),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetCount(source) > 0,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              (1...maxImageDimensionPx).contains(width), (1...maxImageDimensionPx).contains(height),
              CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 16
              ] as CFDictionary) != nil,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return nil }
        return mime
    }

}

extension LiveGeminiAXDriver {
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
}
