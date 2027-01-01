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

enum ToolCardClickOutcome: Equatable, Sendable {
    case notAttempted
    case uncertain
    case definitivePressRejected
    case confirmed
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
    var pressAttempted: Bool? = nil

    static let success = ToolCardResolveResult(ok: true, reason: "ok")

    static func failure(_ reason: String) -> ToolCardResolveResult {
        ToolCardResolveResult(ok: false, reason: reason)
    }

    var logResultToken: String { ok ? "ok" : "fail" }

    var clickOutcome: ToolCardClickOutcome {
        if ok { return .confirmed }
        if pressAttempted == true || reason.hasPrefix("ax-press-failed") {
            if reason == "ax-press-failed" { return .uncertain }
            if reason.hasPrefix("ax-press-failed:axErr=") {
                let raw = String(reason.dropFirst("ax-press-failed:axErr=".count))
                if let code = Int32(raw) {
                    switch AXError(rawValue: code) {
                    case .apiDisabled, .actionUnsupported, .attributeUnsupported,
                         .parameterizedAttributeUnsupported, .notEnoughPrecision, .illegalArgument:
                        return .definitivePressRejected
                    case .cannotComplete, .failure, .invalidUIElement, .notImplemented:
                        return .uncertain
                    default:
                        return .uncertain
                    }
                }
            }
            return .uncertain
        }
        return .notAttempted
    }
}

enum SecondaryDialogRunner {
    static func run<Dialog, Button>(
        allow: Bool,
        expected: ApprovalRequest?,
        now: @escaping () -> Date = Date.init,
        sleep: @escaping (useconds_t) -> Void = { usleep($0) },
        listNewDialogs: () -> [Dialog],
        isSameDialog: (Dialog, Dialog) -> Bool,
        sheetText: (Dialog) -> String,
        isFolderSheet: (Dialog) -> Bool,
        findFolderButton: (Dialog) -> Button?,
        findUnexpectedCancel: (Dialog) -> (button: Button, viaIdentifier: Bool)?,
        pressButton: (Button) -> AXError,
        shouldCancel: () -> Bool
    ) -> SecondaryDialogOutcome {
        let startedAt = now()
        let initialWindow: TimeInterval
        if !allow {
            initialWindow = 0.4
        } else if expected?.kind == "command" || expected?.kind == "execute" {
            initialWindow = 0.4
        } else {
            initialWindow = 1.0
        }
        var deadline = startedAt.addingTimeInterval(initialWindow)
        let dialogRenderDeadline = startedAt.addingTimeInterval(1.0)
        var sawUnexpectedDialog = false
        var sawMismatchedFolderSheet = false
        var sawUnreadableFolderSheet = false
        var sawFailedPress = false
        var attemptedDialogs: [Dialog] = []
        while now() < deadline {
            if shouldCancel() {
                return sawUnexpectedDialog || sawMismatchedFolderSheet || sawFailedPress
                    ? .unexpectedDialogUntouched : .none
            }
            let newDialogs = listNewDialogs().filter { dialog in
                !attemptedDialogs.contains(where: { isSameDialog($0, dialog) })
            }
            if newDialogs.isEmpty {
                sleep(50_000)
                continue
            }
            if deadline < dialogRenderDeadline {
                deadline = dialogRenderDeadline
            }
            for dialog in newDialogs {
                if attemptedDialogs.contains(where: { isSameDialog($0, dialog) }) {
                    continue
                }
                if expected?.kind == "folder", isFolderSheet(dialog) {
                    let text = sheetText(dialog).trimmingCharacters(in: .whitespacesAndNewlines)
                    if text.isEmpty {
                        sawUnreadableFolderSheet = true
                        continue
                    }
                    guard let expected else { continue }
                    if !ToolCardMatching.folderSecondarySheetMatches(sheetText: text, expected: expected) {
                        sawMismatchedFolderSheet = true
                        attemptedDialogs.append(dialog)
                        continue
                    }
                    guard let button = findFolderButton(dialog) else { continue }
                    if shouldCancel() {
                        return .unexpectedDialogUntouched
                    }
                    attemptedDialogs.append(dialog)
                    let err = pressButton(button)
                    if err == .success {
                        return .pressedFolderSheet
                    }
                    sawFailedPress = true
                    return .unexpectedDialogUntouched
                }
                sawUnexpectedDialog = true
                guard let match = findUnexpectedCancel(dialog) else { continue }
                if shouldCancel() {
                    return .unexpectedDialogUntouched
                }
                attemptedDialogs.append(dialog)
                let err = pressButton(match.button)
                if err == .success {
                    return .defensiveCancelledUnexpectedDialog(viaIdentifier: match.viaIdentifier)
                }
                sawFailedPress = true
                return .unexpectedDialogUntouched
            }
            sleep(50_000)
        }
        if sawMismatchedFolderSheet || sawFailedPress || sawUnreadableFolderSheet {
            return .unexpectedDialogUntouched
        }
        return sawUnexpectedDialog ? .unexpectedDialogCancelNotFound : .none
    }
}
