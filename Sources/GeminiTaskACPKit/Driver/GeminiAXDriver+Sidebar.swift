import AppKit
import ApplicationServices
import Darwin
import Foundation

extension LiveGeminiAXDriver {
    func cappedWait(_ cap: TimeInterval, deadline: CFAbsoluteTime?) -> TimeInterval {
        guard let deadline else { return cap }
        return max(0, min(cap, deadline - CFAbsoluteTimeGetCurrent()))
    }

    func deadlineExpired(_ deadline: CFAbsoluteTime?) -> Bool {
        guard let deadline else { return false }
        return CFAbsoluteTimeGetCurrent() >= deadline
    }

    func sleepCapped(_ seconds: TimeInterval, deadline: CFAbsoluteTime?) {
        let wait: TimeInterval
        if let deadline {
            wait = min(seconds, max(0, deadline - CFAbsoluteTimeGetCurrent()))
        } else {
            wait = seconds
        }
        if wait > 0 {
            usleep(useconds_t((wait * 1_000_000).rounded()))
        }
    }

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

    struct LocateContext {
        var chatUUID: String
        var candidateIDs: Set<String>
        var rank: Int?
        var total: Int
        var zOpt: Int?
    }

    /// Pure decision helper verifying sidebar focus selection confirmation and defer-restore safety.
    enum FocusSelectionCoordinator {
        enum Outcome: Equatable {
            case selected
            case failed(Int32)
        }

        static func pressAndConfirm(
            deferRestore: Bool,
            press: () -> Int32,
            waitUntilSelected: () -> Bool,
            updateCache: () -> Void,
            restoreArtifacts: () -> Void
        ) -> Outcome {
            var succeeded = false
            defer {
                if !deferRestore || !succeeded {
                    restoreArtifacts()
                }
            }
            let pressErr = press()
            guard waitUntilSelected() else {
                return .failed(pressErr)
            }
            updateCache()
            succeeded = true
            return .selected
        }
    }

    func focusImpl(_ chatUUID: String) throws {
        _ = try focusImpl(chatUUID, deferRestore: false)
    }

    /// Switches Gemini.app to `chatUUID` inside a `FocusGuard` scope.
    @discardableResult
    func focusImpl(_ chatUUID: String, deferRestore: Bool) throws -> ScrollSearch {
        try preservingFocus("focusImpl", settleMs: 40) {
            let context = try requireApp()
            return try focusImplWithoutFocusGuard(
                chatUUID,
                application: context.application,
                deferRestore: deferRestore
            )
        }
    }

    /// Core focus implementation without an extra nested `FocusGuard`. Callers already inside
    /// `preservingFocus` (such as `resolveToolImpl`) use this so focus is never restored mid-operation.
    /// Even when `deferRestore == true`, throwing partway restores sidebar expand/scroll state.
    @discardableResult
    func focusImplWithoutFocusGuard(
        _ chatUUID: String,
        application: AXUIElement,
        deferRestore: Bool
    ) throws -> ScrollSearch {
        let search = findConversation(chatUUID, application: application)
        var succeeded = false
        defer {
            if !deferRestore || !succeeded {
                restoreFocusArtifacts(application: application, search: search)
            }
        }
        if search.alreadySelected {
            cache.setSelectedChat(chatUUID, button: search.item ?? cache.selectedSidebarButton)
            succeeded = true
            return search
        }
        if search.switchedViaSearch {
            cache.clearConversationRefs()
            cache.contentContainer = nil
            cache.setSelectedChat(chatUUID, button: search.item)
            succeeded = true
            return search
        }
        guard let item = search.item else {
            throw DriverError(
                message: "Conversation not found in sidebar: \(chatUUID)",
                stage: .sidebarChatNotFound
            )
        }
        if axBool(item, kAXSelectedAttribute) == true {
            cache.clearConversationRefs()
            cache.contentContainer = nil
            cache.setSelectedChat(chatUUID, button: item)
            succeeded = true
            return search
        }
        if let window = GeminiAX.mainWindow(in: application),
           isSelectedChat(
               candidateIDs: search.candidateIDs,
               in: window,
               preferredChatUUID: chatUUID
           ) {
            cache.clearConversationRefs()
            cache.contentContainer = nil
            cache.setSelectedChat(chatUUID, button: item)
            succeeded = true
            return search
        }
        let outcome = FocusSelectionCoordinator.pressAndConfirm(
            deferRestore: true, // outer defer handles restore based on `succeeded`
            press: { axPress(item).rawValue },
            waitUntilSelected: {
                self.waitUntil(0.8, intervalUs: 30_000) {
                    if axBool(item, kAXSelectedAttribute) == true { return true }
                    guard let window = GeminiAX.mainWindow(in: application) else { return false }
                    return self.isSelectedChat(
                        candidateIDs: search.candidateIDs,
                        in: window,
                        preferredChatUUID: chatUUID
                    )
                }
            },
            updateCache: {
                self.cache.clearConversationRefs()
                self.cache.contentContainer = nil
                self.cache.setSelectedChat(chatUUID, button: item)
            },
            restoreArtifacts: {}
        )
        if case .failed(let rawErr) = outcome {
            if let axErr = AXError(rawValue: rawErr), axIsTimeoutError(axErr) {
                recordAXOperationHealth(op: "focus_press", elapsedMs: 0, timedOut: true)
            }
            throw DriverError(
                message: "Failed to select conversation in sidebar (axErr=\(rawErr))",
                stage: .sidebarFocusFailed
            )
        }
        succeeded = true
        return search
    }

    func restoreFocusArtifacts(application: AXUIElement, search: ScrollSearch) {
        restoreScroll(application: application, search: search)
        restoreSidebarIfNeeded(application: application, search: search)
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
            cache.clearSelectedChat(clearLastKnown: false)
            return false
        }
        cache.setSelectedChat(chosen.chatUUID, button: chosen.button)
        return SidebarLocate.matchesAny(chosen.chatUUID, candidateIDs: candidateIDs)
    }
    func findConversation(
        _ chatUUID: String,
        application: AXUIElement,
        deadline: CFAbsoluteTime? = nil,
        requireVisibleRow: Bool = false,
        anchorWindow: AXUIElement? = nil
    ) -> ScrollSearch {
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
        if locate.zOpt == nil {
            do {
                if let exists = try chatStore.withReader({ try $0.chatExists(matching: locate.candidateIDs) }), !exists {
                    result.hitTier = "db-missing"
                    return result
                }
            } catch {
                // Store open/read failed: keep the existing AX locate path.
            }
        }
        guard let pinned = anchorWindow ?? GeminiAX.mainWindow(in: application) else {
            return result
        }
        guard anchorWindow == nil || axSame(pinned, GeminiAX.mainWindow(in: application)) else {
            result.hitTier = "window_changed"
            return result
        }
        var window = pinned
        if deadlineExpired(deadline) {
            result.hitTier = "deadline_exceeded"
            return result
        }
        result.sidebarWasCollapsed = isSidebarCollapsed(window)
        var initialVisibleChecked = false
        var initialVisible: AXUIElement?
        if isSelectedChat(
            candidateIDs: locate.candidateIDs,
            in: window,
            preferredChatUUID: locate.chatUUID
        ) {
            initialVisible = sidebarButton(window, candidateIDs: locate.candidateIDs)
            initialVisibleChecked = true
            if SidebarLocate.shouldAcceptSelectedFastPath(
                hasVisibleButton: initialVisible != nil,
                requireVisibleRow: requireVisibleRow
            ) {
                result.item = initialVisible ?? cache.selectedSidebarButton
                result.alreadySelected = true
                result.hitTier = "selected"
                return result
            }
        }
        if let visible = initialVisibleChecked
            ? initialVisible
            : sidebarButton(window, candidateIDs: locate.candidateIDs) {
            result.item = visible
            result.before = sidebarScroll(window)
            result.hitTier = "visible"
            return result
        }
        if result.sidebarWasCollapsed {
            if let anchorWindow {
                guard let toggle = sidebarToggleButton(in: anchorWindow),
                      !deadlineExpired(deadline), axSame(anchorWindow, GeminiAX.mainWindow(in: application)) else {
                    result.hitTier = "expand_unconfirmed"
                    return result
                }
                _ = axPress(toggle) // Even cannotComplete may have expanded the sidebar.
            } else {
                _ = expandSidebar(application: application, window: window, deadline: deadline)
            }
            cache.sidebarContainer = nil
            let expandWait = cappedWait(1.5, deadline: deadline)
            if expandWait > 0 {
                _ = waitUntil(expandWait, intervalUs: 40_000) {
                    guard let current = GeminiAX.mainWindow(in: application) else { return false }
                    return !self.isSidebarCollapsed(current)
                }
            }
            if anchorWindow == nil, let current = GeminiAX.mainWindow(in: application) {
                window = current
                updateCachedWindow(current)
            } else if let anchorWindow, !axSame(anchorWindow, GeminiAX.mainWindow(in: application)) {
                result.hitTier = "window_changed"
                return result
            }
            if anchorWindow != nil, isSidebarCollapsed(window) {
                result.hitTier = "expand_unconfirmed"
                return result
            }
            var expandedVisibleChecked = false
            var expandedVisible: AXUIElement?
            if isSelectedChat(
                candidateIDs: locate.candidateIDs,
                in: window,
                preferredChatUUID: locate.chatUUID
            ) {
                expandedVisible = sidebarButton(window, candidateIDs: locate.candidateIDs)
                expandedVisibleChecked = true
                if SidebarLocate.shouldAcceptSelectedFastPath(
                    hasVisibleButton: expandedVisible != nil,
                    requireVisibleRow: requireVisibleRow
                ) {
                    result.item = expandedVisible ?? cache.selectedSidebarButton
                    result.alreadySelected = true
                    result.hitTier = "expanded"
                    return result
                }
            }
            if let visible = expandedVisibleChecked
                ? expandedVisible
                : sidebarButton(window, candidateIDs: locate.candidateIDs) {
                result.item = visible
                result.before = sidebarScroll(window)
                result.hitTier = "expanded"
                return result
            }
        }
        let before = sidebarScroll(window)
        result.before = before
        if let rank = locate.rank, locate.total > 0, before != nil, !deadlineExpired(deadline) {
            let estimated = SidebarLocate.estimatedScroll(rank: rank, total: locate.total)
            let probes = SidebarLocate.anchorProbes(estimated: estimated)
            if let hit = scrollAndFind(
                application: application,
                candidateIDs: locate.candidateIDs,
                targets: probes,
                origin: before,
                deadline: deadline,
                anchorWindow: anchorWindow
            ) {
                result.item = hit.item
                result.scrolled = hit.scrolled
                result.hitTier = "db_scroll"
                return result
            }
            result.scrolled = true
        }
        // Application-wide search cannot prove ownership by the pinned deletion window.
        if anchorWindow == nil, !deadlineExpired(deadline),
           let title = searchKeyword(chatUUID: chatUUID, candidateIDs: locate.candidateIDs), !title.isEmpty {
            if let jumped = jumpViaSearchSheet(
                application: application,
                candidateIDs: locate.candidateIDs,
                keyword: title,
                deadline: deadline
            ), (!requireVisibleRow || jumped.item != nil) {
                result.item = jumped.item
                result.switchedViaSearch = jumped.switched
                result.alreadySelected = jumped.switched
                result.hitTier = "search_sheet"
                return result
            }
        }
        if before != nil, !deadlineExpired(deadline) {
            let sweep = SidebarLocate.fullSweepTargets()
            if let hit = scrollAndFind(
                application: application,
                candidateIDs: locate.candidateIDs,
                targets: sweep,
                origin: before,
                deadline: deadline,
                anchorWindow: anchorWindow
            ) {
                result.item = hit.item
                result.scrolled = hit.scrolled
                result.hitTier = "full_sweep"
                return result
            }
            result.scrolled = true
        }
        result.hitTier = deadlineExpired(deadline) ? "deadline_exceeded" : "miss"
        return result
    }

    private func locateScrollWindow(in application: AXUIElement, anchorWindow: AXUIElement?) -> AXUIElement? {
        if let anchorWindow {
            guard axSame(anchorWindow, GeminiAX.mainWindow(in: application)) else { return nil }
            return anchorWindow
        }
        return GeminiAX.mainWindow(in: application)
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

    /// Collapse sidebar expanded only for new-task transition, after action selection review.
    func restorePendingNewTaskSidebarCollapse(application: AXUIElement) {
        guard pendingNewTaskSidebarCollapse else { return }
        pendingNewTaskSidebarCollapse = false
        guard let window = GeminiAX.mainWindow(in: application) else {
            cache.sidebarContainer = nil
            return
        }
        if isSidebarCollapsed(window) {
            cache.sidebarContainer = nil
            return
        }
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
        if let dbTitle = decryptedChatTitle(candidateIDs: candidateIDs) {
            let trimmed = dbTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        if let sessions {
            for id in candidateIDs.union([chatUUID]) {
                if let title = sessions.title(matchingChatUUID: id) {
                    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                }
            }
        }
        return nil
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
        if let byID = axFind(window, maxDepth: 12, where: {
            axString($0, kAXRoleAttribute) == "AXButton"
                && axString($0, "AXIdentifier") == "sidebar_toggle"
        }) {
            return byID
        }
        return axFind(window, maxDepth: 12, where: { element in
            guard axString(element, kAXRoleAttribute) == "AXButton" else { return false }
            return GeminiUICatalog.isSidebarToggleTitle(axString(element, kAXDescriptionAttribute))
                || GeminiUICatalog.isSidebarToggleTitle(axString(element, kAXTitleAttribute))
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

    func expandSidebar(
        application: AXUIElement,
        window: AXUIElement,
        deadline: CFAbsoluteTime? = nil
    ) -> Bool {
        guard !deadlineExpired(deadline) else { return false }
        if let toggle = sidebarToggleButton(in: window), !deadlineExpired(deadline), axPress(toggle) == .success {
            return true
        }
        guard !deadlineExpired(deadline) else { return false }
        if pressMenuItem(
            application: application,
            path: [
                ["View", "显示"],
                GeminiUICatalog.sidebarExpandTitles.all,
            ],
            deadline: deadline
        ) {
            return true
        }
        guard !deadlineExpired(deadline) else { return false }
        return pressSidebarToggleMenuShortcut(application: application, expanding: true, deadline: deadline)
    }

    func collapseSidebar(application: AXUIElement, window: AXUIElement) -> Bool {
        if let toggle = sidebarToggleButton(in: window), axPress(toggle) == .success {
            return true
        }
        if pressMenuItem(
            application: application,
            path: [
                ["View", "显示"],
                GeminiUICatalog.sidebarCollapseTitles.all,
            ]
        ) {
            return true
        }
        return pressSidebarToggleMenuShortcut(application: application, expanding: false, deadline: nil)
    }

    private func pressSidebarToggleMenuShortcut(
        application: AXUIElement,
        expanding: Bool,
        deadline: CFAbsoluteTime?
    ) -> Bool {
        guard !deadlineExpired(deadline) else { return false }
        guard let item = axFindTopLevelMenuItem(in: application, deadline: deadline, matching: { info in
            GeminiUICatalog.isSidebarToggleMenuItem(
                title: info.title,
                cmdChar: info.cmdChar,
                cmdModifiers: info.cmdModifiers,
                expanding: expanding
            )
        }) else { return false }
        guard !deadlineExpired(deadline) else { return false }
        return axPress(item) == .success
    }

    func pressMenuItem(application: AXUIElement, titles: [String]) -> Bool {
        pressMenuItem(application: application, path: [titles])
    }

    func pressMenuItem(
        application: AXUIElement,
        path: [[String]],
        deadline: CFAbsoluteTime? = nil
    ) -> Bool {
        guard !deadlineExpired(deadline) else { return false }
        guard let menuBar = axAttr(application, kAXMenuBarAttribute) else { return false }
        var searchRoot: AXUIElement = menuBar as! AXUIElement
        let maxDepth = path.count == 1 ? 5 : 8
        for (index, titles) in path.enumerated() {
            if deadlineExpired(deadline) { return false }
            let wanted = Set(titles.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
            guard let item = axFind(searchRoot, maxDepth: index == 0 ? 5 : maxDepth, where: { element in
                let title = axString(element, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
                return wanted.contains(title)
            }) else { return false }
            let isLast = index == path.count - 1
            guard axPress(item) == .success else { return false }
            if isLast { return true }
            sleepCapped(0.08, deadline: deadline)
            if deadlineExpired(deadline) { return false }
            guard let menu = openedMenu(for: item, application: application, deadline: deadline) else { return false }
            searchRoot = menu
        }
        return false
    }

    private func openedMenu(
        for item: AXUIElement,
        application: AXUIElement,
        deadline: CFAbsoluteTime? = nil
    ) -> AXUIElement? {
        if let child = axFind(item, maxDepth: 2, where: { axString($0, kAXRoleAttribute) == "AXMenu" }) {
            return child
        }
        var found: AXUIElement?
        let wait = cappedWait(1.0, deadline: deadline)
        if wait > 0 {
            _ = waitUntil(wait, intervalUs: 25_000) {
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
        }
        return found
    }

    func scrollAndFind(
        application: AXUIElement,
        candidateIDs: Set<String>,
        targets: [Double],
        origin: Double?,
        deadline: CFAbsoluteTime? = nil,
        anchorWindow: AXUIElement? = nil
    ) -> (item: AXUIElement, scrolled: Bool)? {
        var scrolled = false
        for target in targets {
            if deadlineExpired(deadline) { break }
            if let origin, abs(origin - target) <= SidebarLocate.probeDedupeEpsilon,
               let window = locateScrollWindow(in: application, anchorWindow: anchorWindow),
               let found = sidebarButton(window, candidateIDs: candidateIDs) {
                return (found, scrolled)
            }
            guard let current = locateScrollWindow(in: application, anchorWindow: anchorWindow),
                  setSidebarScroll(current, target) else { break }
            scrolled = true
            sleepCapped(0.08, deadline: deadline)
            guard let after = locateScrollWindow(in: application, anchorWindow: anchorWindow) else { break }
            if let found = sidebarButton(after, candidateIDs: candidateIDs) {
                return (found, true)
            }
        }
        return nil
    }

    func jumpViaSearchSheet(
        application: AXUIElement,
        candidateIDs: Set<String>,
        keyword: String,
        deadline: CFAbsoluteTime? = nil
    ) -> (item: AXUIElement?, switched: Bool)? {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !deadlineExpired(deadline) else { return nil }
        defer { closeSidebarSearch(application: application, deadline: deadline) }
        guard openSidebarSearch(application: application, deadline: deadline) else { return nil }
        var field: AXUIElement?
        let appearWait = cappedWait(1.5, deadline: deadline)
        var appeared = false
        if appearWait > 0 {
            appeared = waitUntil(appearWait, intervalUs: 30_000) {
                guard let sheet = self.sidebarSearchSheet(in: application) else { return false }
                field = axFind(sheet, maxDepth: 8, where: {
                    axString($0, "AXIdentifier") == "gemini_search_text_field"
                })
                return field != nil
            }
        }
        guard appeared, let field else { return nil }
        guard setSearchFieldValue(field, text: trimmed) else { return nil }
        var matched: AXUIElement?
        let foundWait = cappedWait(2.0, deadline: deadline)
        var found = false
        if foundWait > 0 {
            found = waitUntil(foundWait, intervalUs: 40_000) {
                guard let sheet = self.sidebarSearchSheet(in: application) else { return false }
                matched = self.searchResultRow(in: sheet, candidateIDs: candidateIDs)
                return matched != nil
            }
        }
        guard found, let row = matched else { return nil }
        if deadlineExpired(deadline) { return nil }
        _ = axPress(row)
        let switchWait = cappedWait(0.8, deadline: deadline)
        var switched = false
        if switchWait > 0 {
            switched = waitUntil(switchWait, intervalUs: 50_000) {
                guard let window = GeminiAX.mainWindow(in: application) else { return false }
                return self.isSelectedChat(candidateIDs: candidateIDs, in: window)
            }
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

    func openSidebarSearch(application: AXUIElement, deadline: CFAbsoluteTime? = nil) -> Bool {
        if sidebarSearchSheet(in: application) != nil { return true }
        if deadlineExpired(deadline) { return false }
        var opened = false
        if let window = GeminiAX.mainWindow(in: application),
           let button = axFind(window, maxDepth: 10, where: {
               axString($0, "AXIdentifier") == "sidebar_header_search"
           }),
           axPress(button) == .success {
            let wait = cappedWait(1.5, deadline: deadline)
            if wait > 0 {
                opened = waitUntil(wait, intervalUs: 30_000) {
                    self.sidebarSearchSheet(in: application) != nil
                }
            }
        }
        if !opened && !deadlineExpired(deadline) {
            guard pressMenuItem(
                application: application,
                path: [
                    ["Chats", "对话"],
                    ["Search", "搜索"],
                ],
                deadline: deadline
            ) else { return false }
            let wait = cappedWait(1.5, deadline: deadline)
            if wait > 0 {
                opened = waitUntil(wait, intervalUs: 30_000) {
                    self.sidebarSearchSheet(in: application) != nil
                }
            }
        }
        return opened
    }

    func closeSidebarSearch(application: AXUIElement, deadline: CFAbsoluteTime? = nil) {
        guard let sheet = sidebarSearchSheet(in: application) else { return }
        if let close = axFind(sheet, maxDepth: 8, where: {
            axString($0, "AXIdentifier") == "gemini_search_close_button"
        }), axPress(close) == .success {
            let wait = cappedWait(0.8, deadline: deadline)
            if wait > 0 {
                let closed = waitUntil(wait, intervalUs: 20_000) {
                    self.sidebarSearchSheet(in: application) == nil
                }
                if closed { return }
            } else if sidebarSearchSheet(in: application) == nil {
                return
            }
        }
        _ = axCancel(sheet)
        let wait = cappedWait(0.8, deadline: deadline)
        if wait > 0 {
            _ = waitUntil(wait, intervalUs: 20_000) {
                self.sidebarSearchSheet(in: application) == nil
            }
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
