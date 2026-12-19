import AppKit
import ApplicationServices
import Darwin
import Foundation

extension LiveGeminiAXDriver {
    struct DesktopSnapshot {
        var geminiState: String
        var previousApp: NSRunningApplication?
        var previousFocus: AXUIElement?
    }

    static func isUniqueAuthorizedMount(_ mountDir: String, folders: [String]) -> Bool {
        guard !mountDir.isEmpty else { return false }
        let canonicalTarget = FolderAuthResolver.canonical(mountDir)
        let targetName = URL(fileURLWithPath: canonicalTarget).lastPathComponent
        guard !targetName.isEmpty else { return false }
        let matchingRoots = folders.filter {
            URL(fileURLWithPath: FolderAuthResolver.canonical($0)).lastPathComponent == targetName
        }
        guard matchingRoots.count == 1 else { return false }
        return FolderAuthResolver.canonical(matchingRoots[0]) == canonicalTarget
    }
    func canReuseFolderChip(_ window: AXUIElement, mountDir: String) -> Bool {
        guard Self.isUniqueAuthorizedMount(mountDir, folders: FolderAuthResolver.connectedFolders()) else {
            return false
        }
        return folderChipPresent(window, mountDir: mountDir)
    }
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
    /// The folder button opens Gemini's ConnectedFolderNSMenu. Match that identifier
    /// when it is exposed, otherwise the stable localized button label.
    func isFolderButton(_ element: AXUIElement) -> Bool {
        guard axString(element, kAXRoleAttribute) == "AXButton" else { return false }
        return GeminiUICatalog.isFolderButton(
            identifier: axString(element, "AXIdentifier"),
            description: axString(element, kAXDescriptionAttribute)
        )
    }
    func removeFolderButton(_ window: AXUIElement) -> AXUIElement? {
        let root = cache.composerContainer.flatMap { axIsValid($0) ? $0 : nil } ?? cachedContentContainer(in: window)
        return axFind(root, maxDepth: 12, where: { element in
            guard axString(element, kAXRoleAttribute) == "AXButton" else { return false }
            return GeminiUICatalog.isRemoveFolder(
                help: axString(element, kAXHelpAttribute),
                description: axString(element, kAXDescriptionAttribute)
            )
        })
    }
    func folderChipPresent(_ window: AXUIElement, mountDir: String) -> Bool {
        let name = URL(fileURLWithPath: mountDir).lastPathComponent
        guard !name.isEmpty else { return false }
        let root = cache.composerContainer.flatMap { axIsValid($0) ? $0 : nil } ?? cachedContentContainer(in: window)
        return axFind(root, maxDepth: 12, where: { element in
            guard axString(element, kAXRoleAttribute) == "AXButton" else { return false }
            return axString(element, kAXDescriptionAttribute) == name && axString(element, kAXHelpAttribute) == name
        }) != nil
    }
    func captureDesktop(app: NSRunningApplication, window: AXUIElement) -> DesktopSnapshot {
        let front = NSWorkspace.shared.frontmostApplication
        let state: String
        if axBool(window, kAXMinimizedAttribute) == true {
            state = "minimized"
        } else if app.isHidden {
            state = "hidden"
        } else if front?.processIdentifier == app.processIdentifier {
            state = "front"
        } else {
            state = "behind"
        }
        var previous: NSRunningApplication?
        var focus: AXUIElement?
        if let front, front.processIdentifier != app.processIdentifier, front.bundleIdentifier != GeminiAX.bundleID, !front.isTerminated {
            previous = front
            let element = AXUIElementCreateApplication(front.processIdentifier)
            if let focused = axAttr(element, kAXFocusedUIElementAttribute) {
                focus = (focused as! AXUIElement)
            }
        }
        return DesktopSnapshot(geminiState: state, previousApp: previous, previousFocus: focus)
    }
    func restoreDesktop(_ snapshot: DesktopSnapshot, app: NSRunningApplication, application: AXUIElement) {
        let geminiFront = NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier
        guard !geminiFront else { return }
        if snapshot.geminiState == "minimized", let window = GeminiAX.mainWindow(in: application) {
            _ = axSet(window, kAXMinimizedAttribute, kCFBooleanTrue)
        } else if snapshot.geminiState == "hidden" {
            _ = axSet(application, kAXHiddenAttribute, kCFBooleanTrue)
        }
    }
    func quickString(_ element: AXUIElement, _ name: String) -> String {
        AXUIElementSetMessagingTimeout(element, 0.3)
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return "" }
        return value as? String ?? ""
    }
    func collectQuickMenus(_ element: AXUIElement, depth: Int, into menus: inout [AXUIElement]) {
        if depth > 10 { return }
        let role = quickString(element, kAXRoleAttribute)
        if role == "AXMenu" {
            menus.append(element)
            return
        }
        if role == "AXMenuBar" || role == "AXRow" || role == "AXOutline" { return }
        for child in axChildren(element) {
            collectQuickMenus(child, depth: depth + 1, into: &menus)
        }
    }
    func menuItemPath(_ item: AXUIElement) -> String {
        for name in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] {
            let text = quickString(item, name).trimmingCharacters(in: .whitespacesAndNewlines)
            if text.hasPrefix("/") || text.hasPrefix("~") { return text }
        }
        return ""
    }
    func collectQuickItems(_ element: AXUIElement, depth: Int, into items: inout [AXUIElement]) {
        if depth > 6 { return }
        if quickString(element, kAXRoleAttribute) == "AXMenuItem" {
            items.append(element)
        }
        for child in axChildren(element) {
            collectQuickItems(child, depth: depth + 1, into: &items)
        }
    }
    func connectFolder(app: NSRunningApplication, application: AXUIElement, mountDir: String) throws {
        let window = try refreshedWindow(app, application)
        guard let button = folderButton(window) else {
            throw DriverError(message: "任务模式里没有「文件夹」按钮")
        }
        let snapshot = captureDesktop(app: app, window: window)
        defer { restoreDesktop(snapshot, app: app, application: application) }
        let connected = try preservingFocus("connectFolder", settleMs: 60) {
            try connectFolderMenu(app: app, application: application, button: button, mountDir: mountDir)
        }
        guard connected else { throw DriverError(message: "点选文件夹菜单失败") }
    }

    private func connectFolderMenu(
        app: NSRunningApplication,
        application: AXUIElement,
        button: AXUIElement,
        mountDir: String
    ) throws -> Bool {
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            // This action stays open until the menu is dismissed, so it keeps its own longer timeout.
            AXUIElementSetMessagingTimeout(button, 8)
            _ = AXUIElementPerformAction(button, kAXPressAction as CFString)
            finished.signal()
        }
        var menu: AXUIElement?
        var sawMenus = 0
        let appeared = waitUntil(6, intervalUs: 20_000) {
            var menus: [AXUIElement] = []
            // Scanning `application` covers both the main window and floating NSMenu windows.
            collectQuickMenus(application, depth: 0, into: &menus)
            sawMenus = menus.count
            for candidate in menus {
                var items: [AXUIElement] = []
                collectQuickItems(candidate, depth: 0, into: &items)
                if items.contains(where: { !menuItemPath($0).isEmpty }) {
                    menu = candidate
                    return true
                }
            }
            return false
        }
        StderrLog.write("folder menu appeared=\(appeared) menus=\(sawMenus)")
        guard appeared, let menu else {
            _ = finished.wait(timeout: .now() + 3)
            throw DriverError(message: "文件夹菜单没有出现")
        }
        var items: [AXUIElement] = []
        axFindAll(menu, maxDepth: 8, where: { axString($0, kAXRoleAttribute) == "AXMenuItem" }, into: &items)
        let target = FolderAuthResolver.canonical(mountDir)
        let match = items.first { item in
            let value = menuItemPath(item)
            return !value.isEmpty && FolderAuthResolver.canonical(value) == target
        }
        guard let match else {
            let sample = items.prefix(8).map { item in
                [axString(item, kAXTitleAttribute), axString(item, kAXValueAttribute), axString(item, kAXDescriptionAttribute)]
                    .first { !$0.isEmpty } ?? "?"
            }.joined(separator: " | ")
            StderrLog.write("folder menu items \(items.count): \(sample)")
            _ = axCancel(menu)
            _ = finished.wait(timeout: .now() + 3)
            throw DriverError(message: "文件夹菜单里没有 \(mountDir)")
        }
        guard axPress(match) == .success else {
            _ = finished.wait(timeout: .now() + 3)
            return false
        }
        _ = finished.wait(timeout: .now() + 3)
        return acceptFolderSheet(application: application, folderName: URL(fileURLWithPath: mountDir).lastPathComponent)
    }
    func acceptFolderSheet(application: AXUIElement, folderName: String) -> Bool {
        var sheet: AXUIElement?
        _ = waitUntil(2, intervalUs: 20_000) {
            guard let window = GeminiAX.mainWindow(in: application) else { return false }
            if folderChipPresent(window, mountDir: folderName) { return true }
            if let found = axFind(window, maxDepth: 4, where: { axString($0, kAXRoleAttribute) == "AXSheet" }) {
                sheet = found
                return true
            }
            return false
        }
        guard let sheet else { return true }
        guard let allow = axFind(sheet, maxDepth: 6, where: { element in
            ToolConfirmation.isAllow(
                id: axString(element, "AXIdentifier"),
                title: axString(element, kAXTitleAttribute),
                description: axString(element, kAXDescriptionAttribute)
            )
        }) else { return false }
        _ = axPress(allow)
        return true
    }
    static let backupScanAttributes: CFArray = [
        kAXRoleAttribute,
        "AXIdentifier",
        kAXDescriptionAttribute,
        kAXChildrenAttribute,
    ] as CFArray
    func dismissBackupFast(in root: AXUIElement) -> Bool {
        guard let button = findBackupContinueFast(in: root, depth: 0) else { return false }
        return preservingFocus("dismissBackupFast") {
            axPress(button) == .success
        }
    }
    func findBackupContinueFast(in element: AXUIElement, depth: Int) -> AXUIElement? {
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
            if let found = findBackupContinueFast(in: child, depth: depth + 1) { return found }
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
