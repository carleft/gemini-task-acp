import ApplicationServices
import Foundation

/// Composer-relative attachment chip containers (gemini-ui-catalog §6.7 hop 2 / hop 3).
enum ComposerAttachmentScope {
    static let terminalAncestorRoles: Set<String> = ["AXWindow", "AXSplitGroup"]
    static let attachmentHostingRole = "AXHostingView"
    static let newChatScrollRole = "AXScrollArea"

    /// Supported chains only: hop-2 `AXHostingView`, or hop-2 `AXScrollArea` with hop-3 `AXHostingView`.
    /// Returns nil for any other shape (never falls back to hop 3 alone or the composer).
    static func selectAttachmentRoot(
        hop2Role: String?,
        hop2: AXUIElement?,
        hop3Role: String?,
        hop3: AXUIElement?,
        composer: AXUIElement
    ) -> (roots: [AXUIElement], hopLevel: Int)? {
        if hop2Role == newChatScrollRole {
            guard hop2 != nil, hop3Role == attachmentHostingRole, let hop3 else { return nil }
            return ([hop3], 3)
        }
        if hop2Role == attachmentHostingRole, let hop2 {
            return ([hop2], 2)
        }
        _ = composer
        return nil
    }
}