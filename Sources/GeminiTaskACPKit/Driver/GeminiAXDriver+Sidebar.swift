import AppKit
import ApplicationServices
import Darwin
import Foundation

extension LiveGeminiAXDriver {
    struct ScrollSearch {
        var item: AXUIElement?
        var scrolled: Bool
        var before: Double?
    }

    struct RenameField {
        var element: AXUIElement
        var container: AXUIElement
    }

    func focusImpl(_ chatUUID: String) throws {
        try preservingFocus("focusImpl", settleMs: 40) {
            let context = try requireApp()
            let search = findConversation(chatUUID, application: context.application)
            defer { restoreScroll(application: context.application, search: search) }
            guard let item = search.item else {
                throw DriverError(message: "侧栏没有会话 \(chatUUID)")
            }
            guard axPress(item) == .success else {
                throw DriverError(message: "侧栏选中会话失败")
            }
            cache.clearConversationRefs()
            cache.selectedChatUUID = chatUUID
            cache.selectedSidebarButton = item
        }
    }
    func renameImpl(chatUUID: String, title: String) -> Bool {
        renameError = ""
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !chatUUID.isEmpty else {
            renameError = "标题或会话 id 为空"
            return false
        }
        guard let app = GeminiAX.runningApplication() else {
            renameError = "Gemini.app 没有在运行"
            return false
        }
        let application = GeminiAX.applicationElement(pid: app.processIdentifier)
        let search = findConversation(chatUUID, application: application)
        defer { restoreScroll(application: application, search: search) }
        guard let button = search.item else {
            renameError = "侧栏没有会话 \(chatUUID)"
            return false
        }
        let current = TitlePrefix.clean(sidebarLabel(button))
        if !current.isEmpty && current == TitlePrefix.clean(trimmed) {
            return true
        }
        guard let menu = openConversationMenu(button: button, application: application, chatUUID: chatUUID) else {
            renameError = "未能打开侧栏会话菜单"
            return false
        }
        guard let item = renameMenuItem(in: menu) else {
            _ = axCancel(menu)
            renameError = "菜单里没有重命名"
            return false
        }
        guard axPress(item) == .success else {
            _ = axCancel(menu)
            renameError = "点击重命名失败"
            return false
        }
        guard let field = waitForRenameField(application: application) else {
            renameError = "没有找到标题输入框"
            return false
        }
        guard axSet(field.element, kAXValueAttribute, trimmed as CFTypeRef) == .success else {
            dismissRenameField(field)
            renameError = "写入标题失败"
            return false
        }
        usleep(120_000)
        if confirmRename(field) { return true }
        dismissRenameField(field)
        renameError = "确认重命名失败"
        return false
    }
    func isSelectedChat(_ chatUUID: String, in window: AXUIElement) -> Bool {
        if cache.selectedChatUUID == chatUUID,
           let button = cache.selectedSidebarButton,
           let selected = isSidebarButtonSelected(button, expectedChatUUID: chatUUID) {
            if selected { return true }
        }
        let sidebar = cachedSidebarContainer(in: window)
        guard let chosen = sidebarSelectedButton(in: window, sidebar: sidebar, preferredChatUUID: chatUUID) else {
            cache.selectedChatUUID = ""
            cache.selectedSidebarButton = nil
            return false
        }
        cache.selectedChatUUID = chosen.chatUUID
        cache.selectedSidebarButton = chosen.button
        return chosen.chatUUID == chatUUID
    }
    func findConversation(_ chatUUID: String, application: AXUIElement) -> ScrollSearch {
        guard let window = GeminiAX.mainWindow(in: application) else {
            return ScrollSearch(item: nil, scrolled: false, before: nil)
        }
        let before = sidebarScroll(window)
        if let direct = sidebarButton(window, chatUUID: chatUUID) {
            return ScrollSearch(item: direct, scrolled: false, before: before)
        }
        guard let origin = before else { return ScrollSearch(item: nil, scrolled: false, before: nil) }
        var targets: [Double] = []
        var position = origin + 0.18
        while position < 1, targets.count < 12 {
            targets.append(position)
            position += 0.18
        }
        if origin < 1 { targets.append(1) }
        var top = 0.0
        while top < origin && targets.count < 12 {
            targets.append(top)
            top += 0.18
        }
        var scrolled = false
        for target in targets {
            guard let current = GeminiAX.mainWindow(in: application), setSidebarScroll(current, target) else { break }
            scrolled = true
            usleep(80_000)
            guard let after = GeminiAX.mainWindow(in: application) else { break }
            if let found = sidebarButton(after, chatUUID: chatUUID) {
                return ScrollSearch(item: found, scrolled: true, before: before)
            }
        }
        return ScrollSearch(item: nil, scrolled: scrolled, before: before)
    }
    func restoreScroll(application: AXUIElement, search: ScrollSearch) {
        guard search.scrolled, let before = search.before, let window = GeminiAX.mainWindow(in: application) else { return }
        _ = setSidebarScroll(window, before)
    }
    func sidebarButton(_ window: AXUIElement, chatUUID: String) -> AXUIElement? {
        let root = GeminiAX.sidebarContainer(in: window) ?? window
        return axFind(root, maxDepth: 14, where: { element in
            axString(element, kAXRoleAttribute) == "AXButton"
                && GeminiAX.sidebarSuffix(axString(element, "AXIdentifier")) == chatUUID
        })
    }
    func sidebarScrollArea(_ window: AXUIElement) -> AXUIElement? {
        let root = GeminiAX.sidebarContainer(in: window) ?? window
        return axFind(root, maxDepth: 8, where: { axString($0, kAXRoleAttribute) == "AXScrollArea" })
    }
    func sidebarScrollbar(_ window: AXUIElement) -> AXUIElement? {
        guard let area = sidebarScrollArea(window) else { return nil }
        if let value = axAttr(area, kAXVerticalScrollBarAttribute) {
            return (value as! AXUIElement)
        }
        return axFind(area, maxDepth: 3, where: {
            axString($0, kAXRoleAttribute) == "AXScrollBar"
                && axString($0, kAXOrientationAttribute) == "AXVerticalOrientation"
        })
    }
    func sidebarScroll(_ window: AXUIElement) -> Double? {
        guard let bar = sidebarScrollbar(window) else { return nil }
        return axDouble(bar, kAXValueAttribute)
    }
    func setSidebarScroll(_ window: AXUIElement, _ value: Double) -> Bool {
        guard let bar = sidebarScrollbar(window) else { return false }
        let clamped = min(1, max(0, value))
        return axSet(bar, kAXValueAttribute, NSNumber(value: clamped) as CFTypeRef) == .success
    }
    func sidebarLabel(_ button: AXUIElement) -> String {
        TitlePrefix.preferredSidebarLabel(
            title: axString(button, kAXTitleAttribute),
            description: axString(button, kAXDescriptionAttribute),
            value: axString(button, kAXValueAttribute)
        )
    }
    func openConversationMenu(
        button: AXUIElement,
        application: AXUIElement,
        chatUUID: String
    ) -> AXUIElement? {
        if let menu = siblingConversationMenu(button: button, chatUUID: chatUUID) {
            return menu
        }
        if let more = sidebarMoreButton(button) {
            _ = axPress(more)
            if let menu = waitForRenameMenu(button: button, application: application, chatUUID: chatUUID) {
                return menu
            }
        }
        AXUIElementSetMessagingTimeout(button, 1.5)
        _ = AXUIElementPerformAction(button, kAXShowMenuAction as CFString)
        if let menu = waitForRenameMenu(button: button, application: application, chatUUID: chatUUID) {
            return menu
        }
        if let parent = axParent(button) {
            AXUIElementSetMessagingTimeout(parent, 1.5)
            _ = AXUIElementPerformAction(parent, kAXShowMenuAction as CFString)
            if let menu = waitForRenameMenu(button: button, application: application, chatUUID: chatUUID) {
                return menu
            }
        }
        return nil
    }
    func waitForRenameMenu(
        button: AXUIElement,
        application: AXUIElement,
        chatUUID: String
    ) -> AXUIElement? {
        var found: AXUIElement?
        let ok = waitUntil(2) {
            if let menu = siblingConversationMenu(button: button, chatUUID: chatUUID) {
                found = menu
                return true
            }
            found = visibleRenameMenu(application: application, chatUUID: chatUUID)
            return found != nil
        }
        return ok ? found : nil
    }
    func siblingConversationMenu(button: AXUIElement, chatUUID: String) -> AXUIElement? {
        guard let parent = axParent(button) else { return nil }
        for child in axChildren(parent) where axString(child, kAXRoleAttribute) == "AXMenu" {
            let menuID = axString(child, "AXIdentifier")
            if !menuID.isEmpty && !menuIdentifies(menuID, chatUUID: chatUUID) { continue }
            if renameMenuItem(in: child) != nil { return child }
        }
        return nil
    }
    func visibleRenameMenu(application: AXUIElement, chatUUID: String) -> AXUIElement? {
        guard let window = GeminiAX.mainWindow(in: application) else { return nil }
        var menus: [AXUIElement] = []
        axFindAll(window, maxDepth: 16, where: { axString($0, kAXRoleAttribute) == "AXMenu" }, into: &menus)
        for menu in menus {
            guard renameMenuItem(in: menu) != nil else { continue }
            let menuID = axString(menu, "AXIdentifier")
            if menuIdentifies(menuID, chatUUID: chatUUID) { return menu }
            if !menuID.isEmpty { continue }
            if (axFrame(menu)?.width ?? 0) > 1 { return menu }
        }
        return nil
    }
    func menuIdentifies(_ menuID: String, chatUUID: String) -> Bool {
        if menuID.isEmpty { return false }
        if menuID == chatUUID { return true }
        let full = "sidebar.conversation.\(chatUUID)"
        return menuID == full || (menuID.hasPrefix("sidebar.conversation.") && menuID.hasSuffix(chatUUID))
    }
    func sidebarMoreButton(_ button: AXUIElement) -> AXUIElement? {
        var current: AXUIElement? = button
        for _ in 0..<3 {
            guard let parent = current.flatMap({ axParent($0) }) else { return nil }
            let role = axString(parent, kAXRoleAttribute)
            if role == "AXOutline" || role == "AXScrollArea" { return nil }
            var candidates: [AXUIElement] = []
            axFindAll(parent, maxDepth: 3, where: { element in
                if axSame(element, button) { return false }
                let elementRole = axString(element, kAXRoleAttribute)
                if elementRole == "AXMenuButton" { return true }
                guard elementRole == "AXButton" else { return false }
                let blob = [
                    axString(element, "AXIdentifier"),
                    axString(element, kAXDescriptionAttribute),
                    axString(element, kAXTitleAttribute),
                    axString(element, kAXHelpAttribute),
                ].joined(separator: " ").lowercased()
                return blob.contains("more") || blob.contains("menu") || blob.contains("option")
                    || blob.contains("ellipsis") || blob.contains("更多") || blob.contains("选项") || blob.contains("菜单")
            }, into: &candidates)
            if let first = candidates.first { return first }
            current = parent
        }
        return nil
    }
    func renameMenuItem(in menu: AXUIElement) -> AXUIElement? {
        var items: [AXUIElement] = []
        axFindAll(menu, maxDepth: 8, where: { axString($0, kAXRoleAttribute) == "AXMenuItem" }, into: &items)
        return items.first { item in
            return GeminiUICatalog.isRenameMenuItem(
                title: axString(item, kAXTitleAttribute),
                description: axString(item, kAXDescriptionAttribute)
            )
        }
    }
    func waitForRenameField(application: AXUIElement) -> RenameField? {
        var found: RenameField?
        let ok = waitUntil(2) {
            found = locateRenameField(application: application)
            return found != nil
        }
        return ok ? found : nil
    }
    func locateRenameField(application: AXUIElement) -> RenameField? {
        guard let window = GeminiAX.mainWindow(in: application) else { return nil }
        if let sheet = axFind(window, maxDepth: 8, where: { element in
            let role = axString(element, kAXRoleAttribute)
            return role == "AXSheet" || role == "AXDialog" || role == "AXPopover"
        }), let field = axFind(sheet, maxDepth: 8, where: { axString($0, kAXRoleAttribute) == "AXTextField" }) {
            return RenameField(element: field, container: sheet)
        }
        if let area = sidebarScrollArea(window),
           let field = axFind(area, maxDepth: 16, where: { axString($0, kAXRoleAttribute) == "AXTextField" }) {
            return RenameField(element: field, container: area)
        }
        return nil
    }
    func confirmRename(_ field: RenameField) -> Bool {
        if let button = axFind(field.container, maxDepth: 8, where: isRenameConfirmButton),
           axPress(button) == .success {
            return true
        }
        AXUIElementSetMessagingTimeout(field.element, 1.5)
        return AXUIElementPerformAction(field.element, kAXConfirmAction as CFString) == .success
    }
    func dismissRenameField(_ field: RenameField) {
        if let button = axFind(field.container, maxDepth: 8, where: isRenameCancelButton),
           axPress(button) == .success {
            return
        }
        _ = axCancel(field.container)
    }
    func isRenameCancelButton(_ element: AXUIElement) -> Bool {
        guard axString(element, kAXRoleAttribute) == "AXButton" else { return false }
        if axBool(element, kAXEnabledAttribute) == false { return false }
        return GeminiUICatalog.isRenameCancel(
            title: axString(element, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines),
            description: axString(element, kAXDescriptionAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }
    func isRenameConfirmButton(_ element: AXUIElement) -> Bool {
        guard axString(element, kAXRoleAttribute) == "AXButton" else { return false }
        if axBool(element, kAXEnabledAttribute) == false { return false }
        return GeminiUICatalog.isRenameConfirm(
            identifier: axString(element, "AXIdentifier"),
            title: axString(element, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines),
            description: axString(element, kAXDescriptionAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }
}
