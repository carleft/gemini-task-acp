import ApplicationServices
import Foundation

/// Skip-list construction for tool-card AX scans. Overlay scans skip the main content
/// shell (cards live inside it); content-root scans must still descend into content.
enum ToolCardTraversal {
    static func overlayScanSkip(content: AXUIElement?, sidebar: AXUIElement?) -> [AXUIElement] {
        skipElements(content: content, sidebar: sidebar, includeContent: true)
    }

    static func contentScanSkip(content: AXUIElement?, sidebar: AXUIElement?) -> [AXUIElement] {
        skipElements(content: content, sidebar: sidebar, includeContent: false)
    }

    /// Testable marker form for skip policies without AX elements.
    static func overlayScanSkipMarkers(content: String?, sidebar: String?) -> [String] {
        skipMarkers(content: content, sidebar: sidebar, includeContent: true)
    }

    static func contentScanSkipMarkers(content: String?, sidebar: String?) -> [String] {
        skipMarkers(content: content, sidebar: sidebar, includeContent: false)
    }

    private static func skipElements(
        content: AXUIElement?,
        sidebar: AXUIElement?,
        includeContent: Bool
    ) -> [AXUIElement] {
        if includeContent {
            return [content, sidebar].compactMap { $0 }
        }
        return [sidebar].compactMap { $0 }
    }

    private static func skipMarkers(
        content: String?,
        sidebar: String?,
        includeContent: Bool
    ) -> [String] {
        if includeContent {
            return [content, sidebar].compactMap { $0 }
        }
        return [sidebar].compactMap { $0 }
    }
}

struct ToolCardResolveResult: Equatable {
    var ok: Bool
    var reason: String

    static let success = ToolCardResolveResult(ok: true, reason: "ok")

    static func failure(_ reason: String) -> ToolCardResolveResult {
        ToolCardResolveResult(ok: false, reason: reason)
    }

    var logResultToken: String { ok ? "ok" : "fail" }
}