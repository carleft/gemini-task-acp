import AppKit
import ApplicationServices
import Darwin
import Foundation

extension LiveGeminiAXDriver {
    /// Deletes a conversation in Gemini.app via sidebar `AXShowMenu` -> `Delete` -> `AXSheet` confirm,
    /// then polls read-only `ChatInfo2.store` until the `ZCHATUUID` row disappears.
    /// Never throws; returns `false` on failure or timeout.
    func deleteConversation(chatUUID: String, timeout: TimeInterval) -> Bool {
        let trimmed = chatUUID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let budget = max(0, timeout)
        return sync {
            deleteConversationImpl(chatUUID: trimmed, timeout: budget)
        }
    }

    private func deleteConversationImpl(chatUUID: String, timeout: TimeInterval) -> Bool {
        let startedAt = CFAbsoluteTimeGetCurrent()
        let deadline = startedAt + timeout
        func remaining() -> TimeInterval {
            max(0, deadline - CFAbsoluteTimeGetCurrent())
        }
        func elapsedMs() -> Int {
            Int(((CFAbsoluteTimeGetCurrent() - startedAt) * 1000).rounded())
        }

        // Fail fast when the read-only store is unavailable: never run a destructive AX delete
        // while the DB state is unknown.
        guard let initiallyExists = readOnlyChatExists(chatUUID) else {
            StderrLog.write("delete_chat chat=\(chatUUID) result=store_unavailable ms=\(elapsedMs())")
            return false
        }
        if !initiallyExists {
            releaseSession(chatUUID: chatUUID)
            StderrLog.write("delete_chat chat=\(chatUUID) result=already_deleted ms=\(elapsedMs())")
            return true
        }
        guard remaining() > 0 else {
            StderrLog.write("delete_chat chat=\(chatUUID) result=failed reason=deadline_exceeded ms=\(elapsedMs())")
            return false
        }

        enum AXDeleteStageResult {
            case alreadyDeleted
            case confirmClicked
            case failed(String)
        }

        let axResult: AXDeleteStageResult = preservingFocus("deleteConversation", settleMs: 60) {
            guard let context = try? requireApp() else {
                return .failed("app_unavailable")
            }
            let search = findConversation(chatUUID, application: context.application, deadline: deadline)
            defer {
                restoreScroll(application: context.application, search: search)
                restoreSidebarIfNeeded(application: context.application, search: search)
            }
            guard let rowButton = search.item else {
                if let exists = readOnlyChatExists(chatUUID), !exists {
                    return .alreadyDeleted
                }
                if remaining() <= 0 {
                    return .failed("deadline_exceeded")
                }
                return .failed("sidebar_row_not_found")
            }
            if remaining() <= 0 {
                return .failed("deadline_exceeded")
            }

            // Live 1.159.4 finding: activate Gemini.app before AXShowMenu via FocusGuard, and tolerate
            // kAXErrorCannotComplete (-25204) by verifying whether a visible AXMenu appears.
            return withTemporaryActivation("deleteConversation.showMenu", settleMs: 60) {
                let menuFinished = DispatchSemaphore(value: 0)
                var showMenuCompleted = false
                func waitForShowMenu(_ timeout: TimeInterval) {
                    guard !showMenuCompleted, timeout > 0 else { return }
                    if menuFinished.wait(timeout: .now() + timeout) == .success {
                        showMenuCompleted = true
                    }
                }
                let activateWait = min(0.8, remaining())
                if activateWait > 0 {
                    _ = waitUntil(activateWait, intervalUs: 25_000) {
                        context.app.isActive
                    }
                }
                // Budget gate before AXShowMenu: opening the menu, pressing Delete, and confirming
                // the sheet needs real headroom. Triggering AXShowMenu with a nearly spent budget
                // risks a menu landing in the AX tree after cleanup already finished.
                if remaining() < 0.5 {
                    return .failed("deadline_exceeded_before_menu")
                }

                // Snapshot pre-existing menus so only newly appeared context menus are considered.
                var pendingWindow: AXUIElement? = GeminiAX.mainWindow(in: context.application)
                let baselineMenus = self.collectDeleteMenus(
                    application: context.application,
                    window: pendingWindow
                )
                var pendingMenu: AXUIElement?
                var confirmed = false
                var showMenuTriggered = false
                defer {
                    if !confirmed {
                        // Wait briefly for an in-flight AXShowMenu to land before rescanning the AX tree.
                        waitForShowMenu(0.5)
                        let window = pendingWindow ?? GeminiAX.mainWindow(in: context.application)
                        self.dismissPendingDeleteUI(
                            in: window,
                            menu: pendingMenu,
                            application: context.application,
                            baselineMenus: baselineMenus,
                            showMenuTriggered: showMenuTriggered
                        )
                    }
                }
                let rowFrame = axFrame(rowButton)

                var showMenuError: AXError = .success
                showMenuTriggered = true
                DispatchQueue.global(qos: .userInitiated).async {
                    AXUIElementSetMessagingTimeout(rowButton, 2.0)
                    showMenuError = AXUIElementPerformAction(rowButton, kAXShowMenuAction as CFString)
                    menuFinished.signal()
                }

                var foundMenu: AXUIElement?
                var foundDeleteItem: AXUIElement?
                let menuWait = min(2.0, remaining())
                var menuAppeared = false
                if menuWait > 0 {
                    menuAppeared = waitUntil(menuWait, intervalUs: 25_000) {
                        let menus = self.collectDeleteMenus(
                            application: context.application,
                            window: pendingWindow,
                            excluding: baselineMenus,
                            near: rowFrame
                        )
                        for menu in menus {
                            if let match = self.findDeleteMenuItem(in: menu) {
                                foundMenu = menu
                                foundDeleteItem = match
                                pendingMenu = menu
                                return true
                            }
                            if foundMenu == nil {
                                foundMenu = menu
                                pendingMenu = menu
                            }
                        }
                        return false
                    }
                }

                guard menuAppeared, let deleteItem = foundDeleteItem else {
                    pendingMenu = foundMenu ?? pendingMenu
                    waitForShowMenu(0.5)
                    if remaining() <= 0 {
                        return .failed("deadline_exceeded_before_menu")
                    }
                    return .failed("menu_not_found(ax=\(showMenuError.rawValue))")
                }

                if remaining() <= 0 {
                    return .failed("deadline_exceeded_before_delete_item")
                }
                let pressDeleteError = axPress(deleteItem)
                waitForShowMenu(min(1.0, remaining()))

                var confirmButton: AXUIElement?
                let sheetWait = min(2.5, remaining())
                var sheetAppeared = false
                if sheetWait > 0 {
                    sheetAppeared = waitUntil(sheetWait, intervalUs: 30_000) {
                        guard let window = GeminiAX.mainWindow(in: context.application) else { return false }
                        pendingWindow = window
                        confirmButton = self.findDeleteConfirmButton(in: window)
                        return confirmButton != nil
                    }
                }

                guard sheetAppeared, let confirm = confirmButton else {
                    if remaining() <= 0 {
                        return .failed("deadline_exceeded_before_confirm_sheet")
                    }
                    return .failed("confirm_sheet_not_found(menuPress=\(pressDeleteError.rawValue))")
                }

                if remaining() <= 0 {
                    return .failed("deadline_exceeded_before_confirm")
                }
                let confirmError = axPress(confirm)
                if confirmError != .success {
                    return .failed("confirm_press_failed(ax=\(confirmError.rawValue))")
                }
                confirmed = true
                return .confirmClicked
            }
        }

        switch axResult {
        case .alreadyDeleted:
            releaseSession(chatUUID: chatUUID)
            StderrLog.write("delete_chat chat=\(chatUUID) result=already_deleted ms=\(elapsedMs())")
            return true
        case .failed(let reason):
            StderrLog.write("delete_chat chat=\(chatUUID) result=failed reason=\(reason) ms=\(elapsedMs())")
            return false
        case .confirmClicked:
            break
        }

        // Poll read-only ChatInfo2.store within the shared deadline until the row disappears.
        ensureWALWatch()
        let verifyDeadline = CFAbsoluteTimeGetCurrent() + remaining()
        while true {
            if let exists = readOnlyChatExists(chatUUID), !exists {
                releaseSession(chatUUID: chatUUID)
                cache.clearConversationRefs()
                StderrLog.write("delete_chat chat=\(chatUUID) result=ok ms=\(elapsedMs())")
                return true
            }
            let left = verifyDeadline - CFAbsoluteTimeGetCurrent()
            if left <= 0 { break }
            let gen = eventMonitor.currentGeneration()
            eventMonitor.wait(after: gen, timeout: min(0.15, left), coalesce: 0.02)
        }
        StderrLog.write("delete_chat chat=\(chatUUID) result=db_verify_timeout ms=\(elapsedMs())")
        return false
    }

    private func readOnlyChatExists(_ chatUUID: String) -> Bool? {
        do {
            return try chatStore.withReader { try $0.chatExists(chatUUID: chatUUID) }
        } catch {
            return nil
        }
    }

    private func deleteQuickString(_ element: AXUIElement, _ name: String) -> String {
        AXUIElementSetMessagingTimeout(element, 0.3)
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return "" }
        return value as? String ?? ""
    }

    private func collectDeleteContextMenus(_ element: AXUIElement, depth: Int, into menus: inout [AXUIElement]) {
        if depth > 10 { return }
        let role = deleteQuickString(element, kAXRoleAttribute)
        if role == "AXMenu" {
            if let frame = axFrame(element), frame.width > 1, frame.height > 1 {
                menus.append(element)
            }
            return
        }
        if role == "AXMenuBar" || role == "AXRow" || role == "AXOutline" { return }
        for child in axChildren(element) {
            collectDeleteContextMenus(child, depth: depth + 1, into: &menus)
        }
    }

    /// Collects visible context menus under the application and window, keeping only menus that
    /// appeared after `baseline` and, among those, sorting by closeness to the target sidebar row.
    private func collectDeleteMenus(
        application: AXUIElement,
        window: AXUIElement?,
        excluding baseline: [AXUIElement] = [],
        near rowFrame: CGRect? = nil
    ) -> [AXUIElement] {
        var all: [AXUIElement] = []
        collectDeleteContextMenus(application, depth: 0, into: &all)
        if let window {
            collectDeleteContextMenus(window, depth: 0, into: &all)
        }
        var unique: [AXUIElement] = []
        for menu in all where !unique.contains(where: { axSame($0, menu) }) {
            unique.append(menu)
        }
        let candidates = unique.filter { menu in
            !baseline.contains(where: { axSame($0, menu) })
        }
        guard let rowFrame else { return candidates }
        return candidates.sorted { lhs, rhs in
            let lhsY = axFrame(lhs)?.midY ?? .greatestFiniteMagnitude
            let rhsY = axFrame(rhs)?.midY ?? .greatestFiniteMagnitude
            return abs(lhsY - rowFrame.midY) < abs(rhsY - rowFrame.midY)
        }
    }

    private func collectDeleteMenuItems(_ element: AXUIElement, depth: Int, into items: inout [AXUIElement]) {
        if depth > 6 { return }
        if deleteQuickString(element, kAXRoleAttribute) == "AXMenuItem" {
            items.append(element)
        }
        for child in axChildren(element) {
            collectDeleteMenuItems(child, depth: depth + 1, into: &items)
        }
    }

    private func findDeleteMenuItem(in menu: AXUIElement) -> AXUIElement? {
        var items: [AXUIElement] = []
        collectDeleteMenuItems(menu, depth: 0, into: &items)
        return items.first { item in
            GeminiUICatalog.isDeleteMenuItem(
                identifier: deleteQuickString(item, "AXIdentifier"),
                title: deleteQuickString(item, kAXTitleAttribute),
                description: deleteQuickString(item, kAXDescriptionAttribute)
            )
        }
    }

    private func collectDeleteSheets(in window: AXUIElement, into sheets: inout [AXUIElement]) {
        if let rawSheets = axAttr(window, "AXSheets") as? [AXUIElement] {
            for sheet in rawSheets where !sheets.contains(where: { axSame($0, sheet) }) {
                sheets.append(sheet)
            }
        }
        var found: [AXUIElement] = []
        axFindAll(window, maxDepth: 6, where: { axString($0, kAXRoleAttribute) == "AXSheet" }, into: &found)
        for sheet in found where !sheets.contains(where: { axSame($0, sheet) }) {
            sheets.append(sheet)
        }
    }

    private func deleteConfirmSheetTitleMatches(_ sheet: AXUIElement) -> Bool {
        var texts: [AXUIElement] = []
        axFindAll(sheet, maxDepth: 8, where: { element in
            let role = axString(element, kAXRoleAttribute)
            return role == "AXStaticText" || role == "AXHeading"
        }, into: &texts)
        return texts.contains { textEl in
            let candidates = [
                axString(textEl, kAXValueAttribute),
                axString(textEl, kAXTitleAttribute),
                axString(textEl, kAXDescriptionAttribute),
            ]
            return candidates.contains(where: GeminiUICatalog.isDeleteConfirmSheetTitle)
        }
    }

    private func findDeleteConfirmSheet(in window: AXUIElement) -> AXUIElement? {
        var sheets: [AXUIElement] = []
        collectDeleteSheets(in: window, into: &sheets)
        for sheet in sheets {
            if let frame = axFrame(sheet), frame.width <= 1 || frame.height <= 1 { continue }
            if deleteConfirmSheetTitleMatches(sheet) {
                return sheet
            }
        }
        return nil
    }

    private func findDeleteConfirmButton(in window: AXUIElement) -> AXUIElement? {
        guard let sheet = findDeleteConfirmSheet(in: window) else { return nil }
        var buttons: [AXUIElement] = []
        axFindAll(sheet, maxDepth: 8, where: { axString($0, kAXRoleAttribute) == "AXButton" }, into: &buttons)
        return buttons.first(where: { button in
            GeminiUICatalog.isDeleteConfirmButton(
                identifier: axString(button, "AXIdentifier"),
                title: axString(button, kAXTitleAttribute),
                description: axString(button, kAXDescriptionAttribute)
            )
        })
    }

    private func applicationRoot(from element: AXUIElement) -> AXUIElement? {
        var current = element
        for _ in 0..<6 {
            guard let parent = axParent(current) else { return nil }
            if axString(parent, kAXRoleAttribute) == "AXApplication" {
                return parent
            }
            current = parent
        }
        return nil
    }

    private func collectVisibleDeleteMenus(window: AXUIElement?, application: AXUIElement?) -> [AXUIElement] {
        var all: [AXUIElement] = []
        if let window {
            collectDeleteContextMenus(window, depth: 0, into: &all)
        }
        if let application {
            collectDeleteContextMenus(application, depth: 0, into: &all)
        }
        var unique: [AXUIElement] = []
        for menu in all where !unique.contains(where: { axSame($0, menu) }) {
            unique.append(menu)
        }
        return unique
    }

    private func collectDeleteConfirmSheets(
        window: AXUIElement?,
        application: AXUIElement?
    ) -> [AXUIElement] {
        var roots: [AXUIElement] = []
        if let window {
            roots.append(window)
        }
        if let application {
            let appWindows = axAttr(application, kAXWindowsAttribute) as? [AXUIElement] ?? []
            for appWindow in appWindows where !roots.contains(where: { axSame($0, appWindow) }) {
                roots.append(appWindow)
            }
            if !roots.contains(where: { axSame($0, application) }) {
                roots.append(application)
            }
        }
        var sheets: [AXUIElement] = []
        for root in roots {
            collectDeleteSheets(in: root, into: &sheets)
        }
        return sheets.filter { sheet in
            if let frame = axFrame(sheet), frame.width <= 1 || frame.height <= 1 { return false }
            return deleteConfirmSheetTitleMatches(sheet)
        }
    }

    private func cancelDeleteConfirmSheet(_ sheet: AXUIElement) {
        var buttons: [AXUIElement] = []
        axFindAll(sheet, maxDepth: 8, where: { element in
            axString(element, kAXRoleAttribute) == "AXButton"
        }, into: &buttons)
        if let cancel = buttons.first(where: { button in
            GeminiUICatalog.isDeleteCancelButton(
                identifier: axString(button, "AXIdentifier"),
                title: axString(button, kAXTitleAttribute),
                description: axString(button, kAXDescriptionAttribute)
            )
        }), axPress(cancel) == .success {
            return
        }
        _ = axCancel(sheet)
    }

    /// Best-effort cleanup after a failed or timed-out delete attempt: cancel any pending,
    /// newly appeared, or delete-bearing context menu, cancel any residual delete confirmation
    /// sheet (Cancel button first, then `axCancel`), then re-check the AX tree and warn on
    /// stderr only if modal UI is still present.
    func dismissPendingDeleteUI(
        in window: AXUIElement?,
        menu: AXUIElement?,
        application: AXUIElement? = nil,
        baselineMenus: [AXUIElement] = [],
        showMenuTriggered: Bool = false
    ) {
        let app = application ?? window.flatMap { applicationRoot(from: $0) }

        func remainingModalUI() -> (menus: [AXUIElement], sheets: [AXUIElement]) {
            let menus = collectVisibleDeleteMenus(window: window, application: app).filter { candidate in
                !baselineMenus.contains(where: { axSame($0, candidate) })
                    || findDeleteMenuItem(in: candidate) != nil
            }
            let sheets = collectDeleteConfirmSheets(window: window, application: app)
            return (menus, sheets)
        }

        func cancelVisibleModalUI() -> (menus: [AXUIElement], sheets: [AXUIElement]) {
            var menuCandidates: [AXUIElement] = []
            if let menu {
                menuCandidates.append(menu)
            }
            menuCandidates.append(contentsOf: collectVisibleDeleteMenus(window: window, application: app))
            var uniqueMenus: [AXUIElement] = []
            for candidate in menuCandidates where !uniqueMenus.contains(where: { axSame($0, candidate) }) {
                uniqueMenus.append(candidate)
            }
            let menusToCancel = uniqueMenus.filter { candidate in
                let isFresh = !baselineMenus.contains(where: { axSame($0, candidate) })
                return isFresh || findDeleteMenuItem(in: candidate) != nil
            }
            for candidate in menusToCancel {
                _ = axCancel(candidate)
            }

            for sheet in collectDeleteConfirmSheets(window: window, application: app) {
                cancelDeleteConfirmSheet(sheet)
            }
            return remainingModalUI()
        }

        // AXShowMenu can return (e.g. -25204) while the menu still lands in the AX tree tens of
        // milliseconds later. When it was triggered, keep a short grace window that rescans and
        // cancels any late-arriving menu or delete confirmation sheet before giving up.
        let graceWindow: TimeInterval = showMenuTriggered ? 0.35 : 0
        let graceDeadline = CFAbsoluteTimeGetCurrent() + graceWindow
        var leftover = cancelVisibleModalUI()
        var cleanupRounds = 0
        while true {
            if !leftover.menus.isEmpty || !leftover.sheets.isEmpty {
                _ = waitUntil(0.4, intervalUs: 30_000) {
                    leftover = remainingModalUI()
                    return leftover.menus.isEmpty && leftover.sheets.isEmpty
                }
                if !leftover.menus.isEmpty || !leftover.sheets.isEmpty {
                    cleanupRounds += 1
                    if showMenuTriggered, cleanupRounds < 2, CFAbsoluteTimeGetCurrent() < graceDeadline {
                        leftover = cancelVisibleModalUI()
                        continue
                    }
                    break
                }
            }

            let left = graceDeadline - CFAbsoluteTimeGetCurrent()
            if !showMenuTriggered || left <= 0 {
                break
            }
            _ = waitUntil(min(0.05, left), intervalUs: 50_000) {
                leftover = remainingModalUI()
                return !leftover.menus.isEmpty || !leftover.sheets.isEmpty
            }
            if leftover.menus.isEmpty && leftover.sheets.isEmpty {
                continue
            }
            leftover = cancelVisibleModalUI()
        }
        if !leftover.menus.isEmpty || !leftover.sheets.isEmpty {
            StderrLog.write(
                "delete_chat: 清理后仍残留模态 UI sheets=\(leftover.sheets.count) menus=\(leftover.menus.count)"
            )
        }
    }
}
