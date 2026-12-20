import AppKit
import ApplicationServices
import Darwin
import Foundation

extension LiveGeminiAXDriver {
    struct ScrollSearch {
        var item: AXUIElement?
        var scrolled: Bool
        var before: Double?
        var switchedViaSearch: Bool = false
        var alreadySelected: Bool = false
        var hitTier: String = "miss"
        var sidebarWasCollapsed: Bool = false
        var dbRank: Int?
        var dbTotal: Int = 0
        var zOpt: Int?
        var candidateIDs: Set<String> = []
    }

    struct RenameField {
        var element: AXUIElement
        var container: AXUIElement
    }

    struct LocateContext {
        var chatUUID: String
        var candidateIDs: Set<String>
        var rank: Int?
        var total: Int
        var zOpt: Int?
    }

    func focusImpl(_ chatUUID: String) throws {
        try preservingFocus("focusImpl", settleMs: 40) {
            let context = try requireApp()
            let search = findConversation(chatUUID, application: context.application)
            defer {
                restoreScroll(application: context.application, search: search)
                restoreSidebarIfNeeded(application: context.application, search: search)
            }
            if search.alreadySelected {
                cache.selectedChatUUID = chatUUID
                if let item = search.item {
                    cache.selectedSidebarButton = item
                }
                return
            }
            if search.switchedViaSearch {
                cache.clearConversationRefs()
                cache.selectedChatUUID = chatUUID
                if let item = search.item {
                    cache.selectedSidebarButton = item
                }
                return
            }
            guard let item = search.item else {
                throw DriverError(message: "侧栏没有会话 \(chatUUID)")
            }
            if axBool(item, kAXSelectedAttribute) == true {
                cache.clearConversationRefs()
                cache.selectedChatUUID = chatUUID
                cache.selectedSidebarButton = item
                return
            }
            if let window = GeminiAX.mainWindow(in: context.application),
               isSelectedChat(
                   candidateIDs: search.candidateIDs,
                   in: window,
                   preferredChatUUID: chatUUID
               ) {
                cache.clearConversationRefs()
                cache.selectedChatUUID = chatUUID
                cache.selectedSidebarButton = item
                return
            }
            let pressed = axPress(item)
            if pressed != .success {
                let landed = waitUntil(0.8, intervalUs: 50_000) {
                    if axBool(item, kAXSelectedAttribute) == true { return true }
                    guard let window = GeminiAX.mainWindow(in: context.application) else { return false }
                    return self.isSelectedChat(
                        candidateIDs: search.candidateIDs,
                        in: window,
                        preferredChatUUID: chatUUID
                    )
                }
                guard landed else {
                    throw DriverError(message: "侧栏选中会话失败")
                }
            }
            cache.clearConversationRefs()
            cache.selectedChatUUID = chatUUID
            cache.selectedSidebarButton = item
        }
    }
    func renameImpl(chatUUID: String, title: String) -> Bool {
        renameError = ""
        return preservingFocus("renameImpl", settleMs: 40) {
            renameImplBody(chatUUID: chatUUID, title: title)
        }
    }

    private func renameImplBody(chatUUID: String, title: String) -> Bool {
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
        defer {
            restoreScroll(application: application, search: search)
            restoreSidebarIfNeeded(application: application, search: search)
        }
        var button = search.item
        if search.switchedViaSearch && (search.sidebarWasCollapsed || button == nil) {
            if var window = GeminiAX.mainWindow(in: application) {
                if isSidebarCollapsed(window) {
                    _ = expandSidebar(application: application, window: window)
                    cache.sidebarContainer = nil
                    _ = waitUntil(1.5, intervalUs: 40_000) {
                        guard let current = GeminiAX.mainWindow(in: application) else { return false }
                        return !self.isSidebarCollapsed(current)
                    }
                    if let current = GeminiAX.mainWindow(in: application) {
                        window = current
                        updateCachedWindow(current)
                    }
                }
                button = sidebarButton(window, candidateIDs: search.candidateIDs)
            }
        }
        if button == nil, search.switchedViaSearch || search.alreadySelected,
           let window = GeminiAX.mainWindow(in: application) {
            button = sidebarButton(window, candidateIDs: search.candidateIDs)
        }
        guard let button else {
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
        isSelectedChat(candidateIDs: locateCandidateIDs(chatUUID), in: window)
    }
    func isSelectedChat(
        candidateIDs: Set<String>,
        in window: AXUIElement,
        preferredChatUUID: String? = nil
    ) -> Bool {
        if SidebarLocate.matchesAny(cache.selectedChatUUID, candidateIDs: candidateIDs),
           let button = cache.selectedSidebarButton,
           let selected = isSidebarButtonSelected(button, candidateIDs: candidateIDs) {
            if selected { return true }
        }
        let sidebar = cachedSidebarContainer(in: window)
        guard let chosen = sidebarSelectedButton(
            in: window,
            sidebar: sidebar,
            candidateIDs: candidateIDs,
            preferredChatUUID: preferredChatUUID
        ) else {
            cache.selectedChatUUID = ""
            cache.selectedSidebarButton = nil
            return false
        }
        cache.selectedChatUUID = chosen.chatUUID
        cache.selectedSidebarButton = chosen.button
        return SidebarLocate.matchesAny(chosen.chatUUID, candidateIDs: candidateIDs)
    }
    func findConversation(_ chatUUID: String, application: AXUIElement) -> ScrollSearch {
        let startedAt = CFAbsoluteTimeGetCurrent()
        let locate = resolveLocateContext(chatUUID)
        var result = ScrollSearch(
            item: nil,
            scrolled: false,
            before: nil,
            candidateIDs: locate.candidateIDs
        )
        result.dbRank = locate.rank
        result.dbTotal = locate.total
        result.zOpt = locate.zOpt
        defer {
            let ms = Int(((CFAbsoluteTimeGetCurrent() - startedAt) * 1000).rounded())
            let rankText = result.dbRank.map(String.init) ?? "nil"
            let zOptText = result.zOpt.map(String.init) ?? "nil"
            StderrLog.write(
                "locate chat=\(chatUUID) hitTier=\(result.hitTier) sidebarWasCollapsed=\(result.sidebarWasCollapsed) dbRank=\(rankText) dbTotal=\(result.dbTotal) zOpt=\(zOptText) ms=\(ms)"
            )
        }
        guard var window = GeminiAX.mainWindow(in: application) else {
            return result
        }
        result.sidebarWasCollapsed = isSidebarCollapsed(window)
        if isSelectedChat(
            candidateIDs: locate.candidateIDs,
            in: window,
            preferredChatUUID: locate.chatUUID
        ) {
            result.item = sidebarButton(window, candidateIDs: locate.candidateIDs)
                ?? cache.selectedSidebarButton
            result.alreadySelected = true
            result.hitTier = "selected"
            return result
        }
        if let visible = sidebarButton(window, candidateIDs: locate.candidateIDs) {
            result.item = visible
            result.before = sidebarScroll(window)
            result.hitTier = "visible"
            return result
        }
        if result.sidebarWasCollapsed {
            _ = expandSidebar(application: application, window: window)
            cache.sidebarContainer = nil
            _ = waitUntil(1.5, intervalUs: 40_000) {
                guard let current = GeminiAX.mainWindow(in: application) else { return false }
                return !self.isSidebarCollapsed(current)
            }
            if let current = GeminiAX.mainWindow(in: application) {
                window = current
                updateCachedWindow(current)
            }
            if isSelectedChat(
                candidateIDs: locate.candidateIDs,
                in: window,
                preferredChatUUID: locate.chatUUID
            ) {
                result.item = sidebarButton(window, candidateIDs: locate.candidateIDs)
                    ?? cache.selectedSidebarButton
                result.alreadySelected = true
                result.hitTier = "expanded"
                return result
            }
            if let visible = sidebarButton(window, candidateIDs: locate.candidateIDs) {
                result.item = visible
                result.before = sidebarScroll(window)
                result.hitTier = "expanded"
                return result
            }
        }
        let before = sidebarScroll(window)
        result.before = before
        if let rank = locate.rank, locate.total > 0, before != nil {
            let estimated = SidebarLocate.estimatedScroll(rank: rank, total: locate.total)
            let probes = SidebarLocate.anchorProbes(estimated: estimated)
            if let hit = scrollAndFind(
                application: application,
                candidateIDs: locate.candidateIDs,
                targets: probes,
                origin: before
            ) {
                result.item = hit.item
                result.scrolled = hit.scrolled
                result.hitTier = "db_scroll"
                return result
            }
            result.scrolled = true
        }
        if let title = searchKeyword(chatUUID: chatUUID, candidateIDs: locate.candidateIDs), !title.isEmpty {
            if let jumped = jumpViaSearchSheet(
                application: application,
                candidateIDs: locate.candidateIDs,
                keyword: title
            ) {
                result.item = jumped.item
                result.switchedViaSearch = jumped.switched
                result.alreadySelected = jumped.switched
                result.hitTier = "search_sheet"
                return result
            }
        }
        if before != nil {
            let sweep = SidebarLocate.fullSweepTargets()
            if let hit = scrollAndFind(
                application: application,
                candidateIDs: locate.candidateIDs,
                targets: sweep,
                origin: before
            ) {
                result.item = hit.item
                result.scrolled = hit.scrolled
                result.hitTier = "full_sweep"
                return result
            }
            result.scrolled = true
        }
        result.hitTier = "miss"
        return result
    }
    func restoreScroll(application: AXUIElement, search: ScrollSearch) {
        guard search.scrolled, let before = search.before, let window = GeminiAX.mainWindow(in: application) else { return }
        _ = setSidebarScroll(window, before)
    }
    func restoreSidebarIfNeeded(application: AXUIElement, search: ScrollSearch) {
        guard search.sidebarWasCollapsed else { return }
        guard let window = GeminiAX.mainWindow(in: application) else { return }
        if isSidebarCollapsed(window) { return }
        _ = collapseSidebar(application: application, window: window)
        cache.sidebarContainer = nil
    }
    func sidebarButton(_ window: AXUIElement, chatUUID: String) -> AXUIElement? {
        sidebarButton(window, candidateIDs: locateCandidateIDs(chatUUID))
    }
    func sidebarButton(_ window: AXUIElement, candidateIDs: Set<String>) -> AXUIElement? {
        let root = GeminiAX.sidebarContainer(in: window) ?? window
        var matches: [AXUIElement] = []
        axFindAll(root, maxDepth: 14, where: { element in
            axString(element, kAXRoleAttribute) == "AXButton"
                && SidebarLocate.sidebarButtonMatches(
                    identifier: axString(element, "AXIdentifier"),
                    candidateIDs: candidateIDs
                )
        }, into: &matches)
        return matches.first(where: isVisibleSidebarButton)
    }

    private func isVisibleSidebarButton(_ element: AXUIElement) -> Bool {
        guard let frame = axFrame(element) else { return false }
        guard frame.width > 1, frame.height > 1 else { return false }
        guard frame.origin.x.isFinite, frame.origin.y.isFinite else { return false }
        guard frame.size.width.isFinite, frame.size.height.isFinite else { return false }
        return true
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
        let candidates = locateCandidateIDs(chatUUID)
        if SidebarLocate.matchesAny(menuID, candidateIDs: candidates) { return true }
        if menuID.hasPrefix("sidebar.conversation.") {
            return SidebarLocate.sidebarButtonMatches(identifier: menuID, candidateIDs: candidates)
        }
        return candidates.contains { menuID.hasSuffix($0) }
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

    func locateCandidateIDs(_ chatUUID: String) -> Set<String> {
        if let info = (try? chatStore.withReader { try $0.sidebarRank(matching: chatUUID) }) ?? nil {
            return info.candidateIDs
        }
        return SidebarLocate.seedCandidateIDs(chatUUID)
    }

    func resolveLocateContext(_ chatUUID: String) -> LocateContext {
        var candidateIDs = SidebarLocate.seedCandidateIDs(chatUUID)
        var rank: Int?
        var total = 0
        var zOpt: Int?
        if let info = (try? chatStore.withReader { try $0.sidebarRank(matching: chatUUID) }) ?? nil {
            candidateIDs.formUnion(info.candidateIDs)
            rank = info.rank
            total = info.total
            zOpt = info.zOpt
        }
        return LocateContext(
            chatUUID: chatUUID,
            candidateIDs: candidateIDs,
            rank: rank,
            total: total,
            zOpt: zOpt
        )
    }

    func searchKeyword(chatUUID: String, candidateIDs: Set<String>) -> String? {
        if let sessions {
            for id in candidateIDs.union([chatUUID]) {
                if let title = sessions.title(matchingChatUUID: id) {
                    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                }
            }
        }
        return decryptedChatTitle(candidateIDs: candidateIDs)
    }

    func decryptedChatTitle(candidateIDs: Set<String>) -> String? {
        guard keystore.status().state == "loaded" else { return nil }
        for id in candidateIDs.sorted() {
            guard let row = (try? chatStore.withReader { try $0.encryptedChatInfo(matching: id) }) ?? nil else {
                continue
            }
            do {
                let opened = try ArgoCrypt.decrypt(row.encryptedBytes) { keyID, version in
                    try self.keystore.key(keyID: keyID, version: version, allowReload: false)
                }
                if let title = ChatInfoProto.decodeTitle(opened.plaintext) {
                    return title
                }
            } catch {
                continue
            }
        }
        return nil
    }

    func isSidebarCollapsed(_ window: AXUIElement) -> Bool {
        let hasVisibleConversationRow = axFind(window, maxDepth: 12, where: { element in
            guard axString(element, kAXRoleAttribute) == "AXButton" else { return false }
            guard axString(element, "AXIdentifier").hasPrefix("sidebar.conversation.") else { return false }
            return isVisibleSidebarButton(element)
        }) != nil
        if hasVisibleConversationRow { return false }
        let hasOutline = axFind(window, maxDepth: 10, where: {
            axString($0, kAXRoleAttribute) == "AXOutline"
                && axString($0, kAXDescriptionAttribute) == "Sidebar"
        }) != nil
        if hasOutline { return false }
        let hasSearch = axFind(window, maxDepth: 10, where: {
            axString($0, "AXIdentifier") == "sidebar_header_search"
        }) != nil
        if hasSearch { return false }
        guard let toggle = sidebarToggleButton(in: window) else { return false }
        return ancestorRole(toggle, named: "AXToolbar")
    }

    func sidebarToggleButton(in window: AXUIElement) -> AXUIElement? {
        axFind(window, maxDepth: 12, where: {
            axString($0, kAXRoleAttribute) == "AXButton"
                && axString($0, "AXIdentifier") == "sidebar_toggle"
        })
    }

    func ancestorRole(_ element: AXUIElement, named role: String) -> Bool {
        var current: AXUIElement? = element
        for _ in 0..<8 {
            guard let parent = current.flatMap(axParent) else { return false }
            if axString(parent, kAXRoleAttribute) == role { return true }
            current = parent
        }
        return false
    }

    func expandSidebar(application: AXUIElement, window: AXUIElement) -> Bool {
        if let toggle = sidebarToggleButton(in: window), axPress(toggle) == .success {
            return true
        }
        return pressMenuItem(
            application: application,
            path: [
                ["View", "显示"],
                ["Toggle Sidebar", "Show Sidebar", "切换边栏", "显示边栏", "打开/关闭边栏"],
            ]
        )
    }

    func collapseSidebar(application: AXUIElement, window: AXUIElement) -> Bool {
        if let toggle = sidebarToggleButton(in: window), axPress(toggle) == .success {
            return true
        }
        return pressMenuItem(
            application: application,
            path: [
                ["View", "显示"],
                ["Toggle Sidebar", "Hide Sidebar", "切换边栏", "隐藏边栏", "打开/关闭边栏"],
            ]
        )
    }

    func pressMenuItem(application: AXUIElement, titles: [String]) -> Bool {
        pressMenuItem(application: application, path: [titles])
    }

    func pressMenuItem(application: AXUIElement, path: [[String]]) -> Bool {
        guard let menuBar = axAttr(application, kAXMenuBarAttribute) else { return false }
        var searchRoot: AXUIElement = menuBar as! AXUIElement
        let maxDepth = path.count == 1 ? 5 : 8
        for (index, titles) in path.enumerated() {
            let wanted = Set(titles.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
            guard let item = axFind(searchRoot, maxDepth: index == 0 ? 5 : maxDepth, where: { element in
                let title = axString(element, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
                return wanted.contains(title)
            }) else { return false }
            let isLast = index == path.count - 1
            guard axPress(item) == .success else { return false }
            if isLast { return true }
            usleep(80_000)
            guard let menu = openedMenu(for: item, application: application) else { return false }
            searchRoot = menu
        }
        return false
    }

    private func openedMenu(for item: AXUIElement, application: AXUIElement) -> AXUIElement? {
        if let child = axFind(item, maxDepth: 2, where: { axString($0, kAXRoleAttribute) == "AXMenu" }) {
            return child
        }
        var found: AXUIElement?
        _ = waitUntil(1.0, intervalUs: 25_000) {
            if let menu = axFind(item, maxDepth: 3, where: { axString($0, kAXRoleAttribute) == "AXMenu" }) {
                found = menu
                return true
            }
            guard let window = GeminiAX.mainWindow(in: application) else { return false }
            if let menu = axFind(window, maxDepth: 8, where: {
                axString($0, kAXRoleAttribute) == "AXMenu" && (axFrame($0)?.width ?? 0) > 1
            }) {
                found = menu
                return true
            }
            return false
        }
        return found
    }

    func scrollAndFind(
        application: AXUIElement,
        candidateIDs: Set<String>,
        targets: [Double],
        origin: Double?
    ) -> (item: AXUIElement, scrolled: Bool)? {
        var scrolled = false
        for target in targets {
            if let origin, abs(origin - target) <= SidebarLocate.probeDedupeEpsilon,
               let window = GeminiAX.mainWindow(in: application),
               let found = sidebarButton(window, candidateIDs: candidateIDs) {
                return (found, scrolled)
            }
            guard let current = GeminiAX.mainWindow(in: application), setSidebarScroll(current, target) else { break }
            scrolled = true
            usleep(80_000)
            guard let after = GeminiAX.mainWindow(in: application) else { break }
            if let found = sidebarButton(after, candidateIDs: candidateIDs) {
                return (found, true)
            }
        }
        return nil
    }

    func jumpViaSearchSheet(
        application: AXUIElement,
        candidateIDs: Set<String>,
        keyword: String
    ) -> (item: AXUIElement?, switched: Bool)? {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        defer { closeSidebarSearch(application: application) }
        guard openSidebarSearch(application: application) else { return nil }
        var field: AXUIElement?
        let appeared = waitUntil(1.5, intervalUs: 30_000) {
            guard let sheet = self.sidebarSearchSheet(in: application) else { return false }
            field = axFind(sheet, maxDepth: 8, where: {
                axString($0, "AXIdentifier") == "gemini_search_text_field"
            })
            return field != nil
        }
        guard appeared, let field else { return nil }
        guard setSearchFieldValue(field, text: trimmed) else { return nil }
        var matched: AXUIElement?
        let found = waitUntil(2.0, intervalUs: 40_000) {
            guard let sheet = self.sidebarSearchSheet(in: application) else { return false }
            matched = self.searchResultRow(in: sheet, candidateIDs: candidateIDs)
            return matched != nil
        }
        guard found, let row = matched else { return nil }
        _ = axPress(row)
        let switched = waitUntil(0.8, intervalUs: 50_000) {
            guard let window = GeminiAX.mainWindow(in: application) else { return false }
            return self.isSelectedChat(candidateIDs: candidateIDs, in: window)
        }
        guard switched else { return nil }
        let window = GeminiAX.mainWindow(in: application)
        let item = window.flatMap { sidebarButton($0, candidateIDs: candidateIDs) }
        return (item, true)
    }

    func setSearchFieldValue(_ field: AXUIElement, text: String) -> Bool {
        func matches() -> Bool {
            axString(field, kAXValueAttribute) == text
        }
        guard axSet(field, kAXValueAttribute, text as CFTypeRef) == .success else { return false }
        if matches() { return true }
        guard axSet(field, kAXValueAttribute, text as CFTypeRef) == .success else { return false }
        if matches() { return true }
        AXUIElementSetMessagingTimeout(field, 1.5)
        _ = AXUIElementPerformAction(field, kAXConfirmAction as CFString)
        return matches()
    }

    func openSidebarSearch(application: AXUIElement) -> Bool {
        if sidebarSearchSheet(in: application) != nil { return true }
        var opened = false
        if let window = GeminiAX.mainWindow(in: application),
           let button = axFind(window, maxDepth: 10, where: {
               axString($0, "AXIdentifier") == "sidebar_header_search"
           }),
           axPress(button) == .success {
            opened = waitUntil(1.5, intervalUs: 30_000) {
                self.sidebarSearchSheet(in: application) != nil
            }
        }
        if !opened {
            guard pressMenuItem(
                application: application,
                path: [
                    ["Chats", "对话"],
                    ["Search", "搜索"],
                ]
            ) else { return false }
            opened = waitUntil(1.5, intervalUs: 30_000) {
                self.sidebarSearchSheet(in: application) != nil
            }
        }
        return opened
    }

    func closeSidebarSearch(application: AXUIElement) {
        guard let sheet = sidebarSearchSheet(in: application) else { return }
        if let close = axFind(sheet, maxDepth: 8, where: {
            axString($0, "AXIdentifier") == "gemini_search_close_button"
        }), axPress(close) == .success {
            let closed = waitUntil(0.8, intervalUs: 20_000) {
                self.sidebarSearchSheet(in: application) == nil
            }
            if closed { return }
        }
        _ = axCancel(sheet)
        _ = waitUntil(0.8, intervalUs: 20_000) {
            self.sidebarSearchSheet(in: application) == nil
        }
    }

    func sidebarSearchSheet(in application: AXUIElement) -> AXUIElement? {
        let windows = axAttr(application, kAXWindowsAttribute) as? [AXUIElement] ?? []
        return windows.first { GeminiAX.isSearchSheetWindow($0) }
    }

    func searchResultRow(in sheet: AXUIElement, candidateIDs: Set<String>) -> AXUIElement? {
        axFind(sheet, maxDepth: 10, where: { element in
            axString(element, kAXRoleAttribute) == "AXButton"
                && SidebarLocate.searchRowMatches(
                    identifier: axString(element, "AXIdentifier"),
                    candidateIDs: candidateIDs
                )
        })
    }
}
