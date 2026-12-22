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

enum SecondaryDialogOutcome: Equatable, Sendable {
    case none
    case pressedFolderSheet
    case defensiveCancelledUnexpectedDialog(viaIdentifier: Bool)
    case unexpectedDialogCancelNotFound
    case unexpectedDialogUntouched

    var logToken: String {
        switch self {
        case .none:
            return "none"
        case .pressedFolderSheet:
            return "folder-sheet"
        case .defensiveCancelledUnexpectedDialog(let viaIdentifier):
            return viaIdentifier ? "defensive-cancel-id" : "defensive-cancel-label"
        case .unexpectedDialogCancelNotFound:
            return "unexpected-cancel-not-found"
        case .unexpectedDialogUntouched:
            return "unexpected-untouched"
        }
    }
}

enum PostClickCardState: String, Equatable, Sendable {
    case present
    case declined
    case gone
}

struct PostClickAXProbe: Equatable, Sendable {
    var cardState: PostClickCardState
    var stopVisibleAX: Bool
    var secondaryDialogOutcome: SecondaryDialogOutcome = .none
    var secondaryChecked: Bool = false
}

struct ToolCardResolveResult: Equatable {
    var ok: Bool
    var reason: String
    var secondaryDialogOutcome: SecondaryDialogOutcome = .none
    var secondaryChecked: Bool = false
    var allowActionField: UInt64? = nil
    var actionSemantics: String = ToolConsentActionSemantics.inTaskTool.rawValue
    var clickedButtonID: String? = nil
    var clickedMatchPriority: Int? = nil

    static let success = ToolCardResolveResult(ok: true, reason: "ok")

    static func failure(_ reason: String) -> ToolCardResolveResult {
        ToolCardResolveResult(ok: false, reason: reason)
    }

    var logResultToken: String { ok ? "ok" : "fail" }
}
