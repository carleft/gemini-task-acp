import AppKit
import ApplicationServices
import Darwin
import Foundation

extension LiveGeminiAXDriver {
    func inTaskMode(_ window: AXUIElement) -> Bool {
        if folderButton(window) != nil || removeFolderButton(window) != nil { return true }
        if let composer = cachedComposer(in: window) {
            if GeminiUICatalog.isTaskModeComposer(axString(composer, kAXDescriptionAttribute)) {
                return true
            }
        }
        return false
    }

    func folderButton(_ window: AXUIElement) -> AXUIElement? {
        if let composer = cachedComposer(in: window) {
            var node: AXUIElement? = composer
            for _ in 0..<6 {
                guard let current = node else { break }
                if let found = axFind(current, maxDepth: 3, where: isFolderButton) {
                    return found
                }
                node = axParent(current)
            }
        }
        let root = cachedContentContainer(in: window)
        return axFind(root, maxDepth: 8, where: isFolderButton)
    }

    /// Matches Gemini's ConnectedFolderNSMenu button by identifier or localized label.
    func isFolderButton(_ element: AXUIElement) -> Bool {
        guard axString(element, kAXRoleAttribute) == "AXButton" else { return false }
        return GeminiUICatalog.isFolderButton(
            identifier: axString(element, "AXIdentifier"),
            description: axString(element, kAXDescriptionAttribute)
        )
    }

    func removeFolderButton(_ window: AXUIElement) -> AXUIElement? {
        let content = cachedContentContainer(in: window)
        let root = CachedAXValidation.resolveComposerContainerRoot(
            cachedContainer: cache.composerContainer,
            content: content,
            isValidInContent: {
                axIsLiveElement($0, requireVisibleFrame: true)
                    && axHasAncestor($0, matching: content, maxHops: axDefaultAncestorMaxHops)
            },
            clearContainer: { self.cache.composerContainer = nil }
        )
        return axFind(root, maxDepth: 12, where: { element in
            guard axString(element, kAXRoleAttribute) == "AXButton" else { return false }
            return GeminiUICatalog.isRemoveFolder(
                help: axString(element, kAXHelpAttribute),
                description: axString(element, kAXDescriptionAttribute)
            )
        })
    }

    static let backupScanAttributes: CFArray = [
        kAXRoleAttribute,
        "AXIdentifier",
        kAXDescriptionAttribute,
        kAXChildrenAttribute,
    ] as CFArray

    func dismissBackupFast(in root: AXUIElement, shouldCancel: (() -> Bool)? = nil) -> Bool {
        Self.dismissBackupIfActive(
            shouldCancel: shouldCancel,
            find: { self.findBackupContinueFast(in: root, depth: 0, shouldCancel: shouldCancel) },
            press: { button in
                self.preservingFocus("dismissBackupFast") {
                    guard shouldCancel?() != true else { return false }
                    return axPress(button) == .success
                }
            }
        )
    }

    static func dismissBackupIfActive<Button>(
        shouldCancel: (() -> Bool)?, find: () -> Button?, press: (Button) -> Bool
    ) -> Bool {
        guard shouldCancel?() != true, let button = find(), shouldCancel?() != true else { return false }
        return press(button)
    }

    func findBackupContinueFast(
        in element: AXUIElement,
        depth: Int,
        shouldCancel: (() -> Bool)? = nil
    ) -> AXUIElement? {
        if shouldCancel?() == true { return nil }
        if depth > 12 { return nil }
        guard let values = axCopyMultiple(element, attributes: Self.backupScanAttributes), values.count == 4 else { return nil }
        let role = values[0] as? String ?? ""
        if role == "AXRow" || role == "AXOutline" || role == "AXMenu" || role == "AXMenuBar" { return nil }
        if role == "AXButton" {
            let identifier = values[1] as? String ?? ""
            let description = values[2] as? String ?? ""
            if identifier == "tab_stop_继续" || identifier == "tab_stop_Continue" {
                if backupTextNearby(element) { return element }
            }
            let continueLabel = description == "继续" || description == "Continue"
                || description.hasPrefix("继续，") || description.hasPrefix("Continue,")
            if continueLabel && backupTextNearby(element) { return element }
            return nil
        }
        let children = values[3] as? [AXUIElement] ?? []
        for child in children {
            if shouldCancel?() == true { return nil }
            if let found = findBackupContinueFast(in: child, depth: depth + 1, shouldCancel: shouldCancel) {
                return found
            }
        }
        return nil
    }

    func backupTextNearby(_ element: AXUIElement) -> Bool {
        var current: AXUIElement? = element
        for _ in 0..<4 {
            guard let node = current else { return false }
            let blob = axString(node, kAXDescriptionAttribute) + " " + axString(node, kAXValueAttribute)
            if blob.contains("备份") || blob.lowercased().contains("backup") { return true }
            current = axParent(node)
        }
        return false
    }
}
