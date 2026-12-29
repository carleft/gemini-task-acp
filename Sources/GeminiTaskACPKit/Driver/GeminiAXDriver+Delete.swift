import AppKit
import ApplicationServices
import Darwin
import Foundation

/// Pure decision coordinator for background-first `AXShowMenu` with optional activation fallback.
enum DeleteMenuAttemptCoordinator {
    static let backgroundMenuPollTimeout: TimeInterval = 0.8
    static let activationFallbackMinBudget: TimeInterval = 1.5
    static let activationMenuPollTimeout: TimeInterval = 2.0

    enum AttemptOutcome: Equatable {
        case confirmClicked
        case menuNotFound(Int32)
        case failed(String)
    }

    enum FinalOutcome: Equatable {
        case confirmClicked
        case failed(String)
    }

    static func run(
        remaining: () -> TimeInterval,
        backgroundAttempt: () -> AttemptOutcome,
        activatedFallbackAttempt: () -> AttemptOutcome
    ) -> FinalOutcome {
        if remaining() < 0.5 {
            return .failed("deadline_exceeded_before_menu")
        }
        switch backgroundAttempt() {
        case .confirmClicked:
            return .confirmClicked
        case .failed(let reason):
            return .failed(reason)
        case .menuNotFound(let bgErr):
            let left = remaining()
            guard left > activationFallbackMinBudget else {
                if left <= 0 {
                    return .failed("deadline_exceeded_before_menu")
                }
                return .failed("menu_not_found(ax=\(bgErr))")
            }
            switch activatedFallbackAttempt() {
            case .confirmClicked:
                return .confirmClicked
            case .failed(let reason):
                return .failed(reason)
            case .menuNotFound(let fgErr):
                if remaining() <= 0 {
                    return .failed("deadline_exceeded_before_menu")
                }
                return .failed("menu_not_found(ax=\(fgErr))")
            }
        }
    }
}

extension LiveGeminiAXDriver {
    /// Deletes a conversation in Gemini.app via sidebar `AXShowMenu` -> `Delete` -> `AXSheet` confirm,
    /// then polls read-only `ChatInfo2.store` until the `ZCHATUUID` row disappears.
    /// Never throws; returns `false` on failure or timeout.
    func deleteConversation(chatUUID: String, timeout: TimeInterval) -> Bool {
        deleteConversationDetailed(
            chatUUID: chatUUID,
            timeout: timeout,
            deferRestore: false,
            shouldProceed: nil
        ).isSuccess
    }

    func deleteConversationDetailed(
        chatUUID: String,
        timeout: TimeInterval,
        deferRestore: Bool = false,
        shouldProceed: (() -> Bool)? = nil
    ) -> DeleteConversationOutcome {
        let trimmed = chatUUID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .alreadyDeleted }
        let budget = max(0, timeout)
        return deleteConversationImpl(
            chatUUID: trimmed,
            timeout: budget,
            deferRestore: deferRestore,
            shouldProceed: shouldProceed
        )
    }

    func finishDeleteBatch() {
        let state = sync { () -> (snapshot: FocusSnapshot?, geminiPID: pid_t, collapseSidebar: Bool) in
            let out = (pendingDeleteBatchFocusSnapshot, pendingDeleteBatchGeminiPID, pendingDeleteBatchSidebarWasCollapsed)
            pendingDeleteBatchFocusSnapshot = nil
            pendingDeleteBatchGeminiPID = 0
            pendingDeleteBatchSidebarWasCollapsed = false
            return out
        }
        guard state.collapseSidebar || (state.geminiPID != 0 && state.snapshot != nil) else {
            return
        }
        let restoreTimeout = min(1.5, RuntimeConfig.axLockTimeout())
        var sidebarRestored = !state.collapseSidebar
        let ranUnderLock: Void? = tryWithAXLock(op: "deleteBatchRestore", timeout: restoreTimeout, priority: .low) {
            if state.collapseSidebar {
                if let context = try? requireApp() {
                    let search = ScrollSearch(
                        item: nil,
                        scrolled: false,
                        before: nil,
                        sidebarWasCollapsed: true
                    )
                    restoreSidebarIfNeeded(application: context.application, search: search)
                    sidebarRestored = true
                }
            }
            if state.geminiPID != 0,
               let snapshot = state.snapshot,
               FocusGuard.shared.frontmostPID() == state.geminiPID {
                FocusGuard.shared.restoreIfGeminiStoleFocus(
                    geminiPID: state.geminiPID,
                    snapshot: snapshot,
                    label: "deleteBatch.finish"
                )
            }
        }
        if !sidebarRestored {
            sync { pendingDeleteBatchSidebarWasCollapsed = true }
            StderrLog.write("deleteBatchRestoreSidebar deferred (\(ranUnderLock == nil ? "ax_lock_timeout" : "app_unavailable"))")
        }
    }

    /// O(1) fast check on the main window's `AXSheets` attribute to dismiss any orphaned
    /// `"Delete this chat?"` sheet left behind by a previously crashed/killed bridge process.
    @discardableResult
    func dismissOrphanedDeleteSheetIfPresent(in window: AXUIElement?) -> Bool {
        guard let window,
              let sheets = axAttr(window, "AXSheets") as? [AXUIElement],
              !sheets.isEmpty else {
            return false
        }
        var dismissed = false
        for sheet in sheets {
            if let frame = axFrame(sheet), frame.width <= 1 || frame.height <= 1 { continue }
            if deleteConfirmSheetTitleMatches(sheet) {
                StderrLog.write("delete_chat: dismissing orphaned confirmation sheet")
                cancelDeleteConfirmSheet(sheet)
                dismissed = true
            }
        }
        return dismissed
    }

    private func deleteConversationImpl(
        chatUUID: String,
        timeout: TimeInterval,
        deferRestore: Bool,
        shouldProceed: (() -> Bool)?
    ) -> DeleteConversationOutcome {
        let startedAt = CFAbsoluteTimeGetCurrent()
        let deadline = startedAt + timeout
        func remaining() -> TimeInterval {
            max(0, deadline - CFAbsoluteTimeGetCurrent())
        }
        func elapsedMs() -> Int {
            Int(((CFAbsoluteTimeGetCurrent() - startedAt) * 1000).rounded())
        }
        func classifyFailure(_ reason: String) -> DeleteConversationOutcome {
            if reason == "sidebar_row_not_found" {
                return .permanentFailure(reason: reason)
            }
            return .transientFailure(reason: reason)
        }

        if shouldProceed?() == false {
            return .skipped
        }

        var candidateIDs = sync { locateCandidateIDs(chatUUID) }

        // Fail fast when the read-only store is unavailable: never run a destructive AX delete
        // while the DB state is unknown. Retain pendingDeleteAt so a later sweep retries.
        guard let initiallyExists = sync({ readOnlyChatExists(chatUUID, candidateIDs: candidateIDs) }) else {
            StderrLog.write("delete_chat chat=\(chatUUID) result=store_unavailable ms=\(elapsedMs())")
            return .transientFailure(reason: "store_unavailable")
        }
        if !initiallyExists {
            releaseSession(chatUUID: chatUUID)
            StderrLog.write("delete_chat chat=\(chatUUID) result=already_deleted ms=\(elapsedMs())")
            return .alreadyDeleted
        }
        guard remaining() > 0 else {
            StderrLog.write("delete_chat chat=\(chatUUID) result=failed reason=deadline_exceeded ms=\(elapsedMs())")
            return .transientFailure(reason: "deadline_exceeded")
        }

        enum AXDeleteStageResult {
            case alreadyDeleted
            case skipped
            case confirmClicked
            case failed(String)
        }

        var usedActivation = false
        func attemptMode() -> String {
            usedActivation ? "activated" : "background"
        }
        var focusGeminiPID: pid_t = 0
        var focusSnapshot: FocusSnapshot? = nil
        var loggedRestoreDiagnostic = false
        func restoreFocusIfGeminiFrontmost(_ label: String) {
            guard let snapshot = focusSnapshot else {
                if !loggedRestoreDiagnostic {
                    loggedRestoreDiagnostic = true
                    StderrLog.write(
                        "focus_guard: delete_restore snapshot=nil geminiPID=\(focusGeminiPID) front=\(FocusGuard.shared.frontmostPID() ?? -1)"
                    )
                }
                return
            }
            let front = FocusGuard.shared.frontmostPID()
            guard front == focusGeminiPID else { return }
            StderrLog.write(
                "focus_guard: delete_restore trigger label=\(label) prevPID=\(snapshot.previousPID) geminiPID=\(focusGeminiPID)"
            )
            FocusGuard.shared.restoreIfGeminiStoleFocus(
                geminiPID: focusGeminiPID,
                snapshot: snapshot,
                label: label
            )
        }

        let axResult: AXDeleteStageResult = tryWithAXLock(
            op: "deleteConversation",
            timeout: min(remaining(), RuntimeConfig.axLockTimeout()),
            priority: .low
        ) {
            preservingFocus(
                "deleteConversation",
                settleMs: deferRestore ? 0 : 60,
                watchMs: deferRestore ? 0 : 800
            ) {
            // Re-verify eligibility strictly under ax-ui.lock (prevents deleting a resumed chat).
            if shouldProceed?() == false {
                return .skipped
            }
            guard let context = try? requireApp() else {
                return .failed("app_unavailable")
            }
            // Self-heal any orphaned "Delete this chat?" sheet left behind by a crashed/killed bridge.
            dismissOrphanedDeleteSheetIfPresent(in: context.window)
            switch readOnlyChatExists(chatUUID, candidateIDs: candidateIDs) {
            case .none:
                return .failed("store_unavailable")
            case .some(false):
                return .alreadyDeleted
            case .some(true):
                break
            }
            focusGeminiPID = context.app.processIdentifier
            if deferRestore {
                if let existing = pendingDeleteBatchFocusSnapshot {
                    focusSnapshot = existing
                } else {
                    let captured = FocusGuard.shared.captureSnapshot(geminiPID: focusGeminiPID)
                    focusSnapshot = captured
                    pendingDeleteBatchFocusSnapshot = captured
                    pendingDeleteBatchGeminiPID = focusGeminiPID
                }
            } else {
                focusSnapshot = FocusGuard.shared.captureSnapshot(geminiPID: focusGeminiPID)
            }
            let search = findConversation(
                chatUUID,
                application: context.application,
                deadline: deadline,
                requireVisibleRow: true
            )
            candidateIDs.formUnion(search.candidateIDs)
            if deferRestore, search.sidebarWasCollapsed {
                pendingDeleteBatchSidebarWasCollapsed = true
            }
            var sidebarRestored = false
            let restoreSidebarOnce = {
                guard !sidebarRestored else { return }
                sidebarRestored = true
                self.restoreScroll(application: context.application, search: search)
                if !deferRestore {
                    self.restoreSidebarIfNeeded(application: context.application, search: search)
                }
            }
            defer {
                restoreSidebarOnce()
            }
            guard let rowButton = search.item else {
                switch readOnlyChatExists(chatUUID, candidateIDs: candidateIDs) {
                case .none:
                    return .failed("store_unavailable")
                case .some(false):
                    return .alreadyDeleted
                case .some(true):
                    break
                }
                if remaining() <= 0 {
                    return .failed("deadline_exceeded")
                }
                return .failed("sidebar_row_not_found")
            }
            if remaining() <= 0 {
                return .failed("deadline_exceeded")
            }

            var backgroundShowMenu: ShowMenuHandle?
            let menuOutcome = DeleteMenuAttemptCoordinator.run(
                remaining: remaining,
                backgroundAttempt: {
                    StderrLog.write("delete_chat_attempt chat=\(chatUUID) mode=background")
                    return self.performDeleteMenuAttempt(
                        rowButton: rowButton,
                        application: context.application,
                        menuPollCap: DeleteMenuAttemptCoordinator.backgroundMenuPollTimeout,
                        remaining: remaining,
                        onShowMenuStarted: { backgroundShowMenu = $0 }
                    )
                },
                activatedFallbackAttempt: {
                    usedActivation = true
                    StderrLog.write("delete_chat_attempt chat=\(chatUUID) mode=activated")
                    if let prior = backgroundShowMenu, !prior.isCompleted {
                        guard prior.waitUntilSettled(remainingBudget: remaining()) else {
                            if remaining() <= 0 {
                                return .failed("deadline_exceeded_before_menu")
                            }
                            return .failed("show_menu_in_flight")
                        }
                        let window = GeminiAX.mainWindow(in: context.application)
                        self.dismissPendingDeleteUI(
                            in: window,
                            menu: nil,
                            application: context.application,
                            rowButton: rowButton,
                            baselineMenus: [],
                            showMenuTriggered: true
                        )
                        if remaining() < 0.5 {
                            return .failed("deadline_exceeded_before_menu")
                        }
                    }
                    return self.withTemporaryActivation("deleteConversation.showMenu", settleMs: 60) {
                        defer { restoreSidebarOnce() }
                        let activateWait = min(0.8, remaining())
                        if activateWait > 0 {
                            _ = self.waitUntil(activateWait, intervalUs: 25_000) {
                                context.app.isActive
                            }
                        }
                        if remaining() < 0.5 {
                            return .failed("deadline_exceeded_before_menu")
                        }
                        return self.performDeleteMenuAttempt(
                            rowButton: rowButton,
                            application: context.application,
                            menuPollCap: DeleteMenuAttemptCoordinator.activationMenuPollTimeout,
                            remaining: remaining
                        )
                    }
                }
            )
            switch menuOutcome {
            case .confirmClicked:
                return .confirmClicked
            case .failed(let reason):
                return .failed(reason)
            }
        }
        } ?? .failed("ax_lock_timeout")

        switch axResult {
        case .alreadyDeleted:
            releaseSession(chatUUID: chatUUID)
            StderrLog.write("delete_chat chat=\(chatUUID) result=already_deleted ms=\(elapsedMs()) mode=\(attemptMode())")
            return .alreadyDeleted
        case .skipped:
            StderrLog.write("delete_chat chat=\(chatUUID) result=skipped_resumed ms=\(elapsedMs())")
            return .skipped
        case .failed(let reason):
            StderrLog.write("delete_chat chat=\(chatUUID) result=failed reason=\(reason) ms=\(elapsedMs()) mode=\(attemptMode())")
            return classifyFailure(reason)
        case .confirmClicked:
            break
        }

        // Poll read-only ChatInfo2.store within the shared deadline until the row disappears (lock-free).
        // Focus restoration already ran inside the AX lock via `preservingFocus`; never mutate focus lock-free.
        sync { ensureWALWatch() }
        let verifyDeadline = CFAbsoluteTimeGetCurrent() + remaining()
        while true {
            if let exists = sync({ readOnlyChatExists(chatUUID, candidateIDs: candidateIDs) }), !exists {
                releaseSession(chatUUID: chatUUID)
                sync { cache.clearConversationRefs() }
                StderrLog.write("delete_chat chat=\(chatUUID) result=ok ms=\(elapsedMs()) mode=\(attemptMode())")
                return .deleted
            }
            let left = verifyDeadline - CFAbsoluteTimeGetCurrent()
            if left <= 0 { break }
            let gen = eventMonitor.currentGeneration()
            eventMonitor.wait(after: gen, timeout: min(0.15, left), coalesce: 0.02)
        }
        StderrLog.write("delete_chat chat=\(chatUUID) result=db_verify_timeout ms=\(elapsedMs()) mode=\(attemptMode())")
        return .transientFailure(reason: "db_verify_timeout")
    }

    final class ShowMenuHandle {
        private let lock = NSLock()
        private let finished = DispatchSemaphore(value: 0)
        private var completed = false
        private var error: AXError = .success
        private let startedAt: CFAbsoluteTime
        private let maxTimeout: TimeInterval

        init(maxTimeout: TimeInterval = 2.0) {
            self.startedAt = CFAbsoluteTimeGetCurrent()
            self.maxTimeout = maxTimeout
        }

        func finish(with error: AXError) {
            lock.lock()
            self.error = error
            lock.unlock()
            finished.signal()
        }

        @discardableResult
        func wait(timeout: TimeInterval) -> Bool {
            lock.lock()
            if completed {
                lock.unlock()
                return true
            }
            lock.unlock()
            if finished.wait(timeout: .now() + max(0, timeout)) == .success {
                lock.lock()
                completed = true
                lock.unlock()
                return true
            }
            return false
        }

        @discardableResult
        func waitUntilSettled(remainingBudget: TimeInterval) -> Bool {
            let elapsed = max(0, CFAbsoluteTimeGetCurrent() - startedAt)
            let leftForAction = max(0, maxTimeout - elapsed)
            return wait(timeout: min(leftForAction, max(0, remainingBudget)))
        }

        var isCompleted: Bool {
            lock.lock()
            defer { lock.unlock() }
            return completed
        }

        var axError: AXError {
            lock.lock()
            defer { lock.unlock() }
            return error
        }
    }

    private func performDeleteMenuAttempt(
        rowButton: AXUIElement,
        application: AXUIElement,
        menuPollCap: TimeInterval,
        remaining: () -> TimeInterval,
        onShowMenuStarted: ((ShowMenuHandle) -> Void)? = nil
    ) -> DeleteMenuAttemptCoordinator.AttemptOutcome {
        let showMenuHandle = ShowMenuHandle(maxTimeout: 2.0)

        var pendingWindow: AXUIElement? = GeminiAX.mainWindow(in: application)
        // Exclude delete-bearing menus from baseline so a late-arriving context menu stays eligible.
        let baselineMenus = collectDeleteMenus(
            application: application,
            window: pendingWindow,
            rowButton: rowButton
        ).filter { findDeleteMenuItem(in: $0) == nil }
        var pendingMenu: AXUIElement?
        var confirmed = false
        var showMenuTriggered = false
        defer {
            if !confirmed {
                let window = pendingWindow ?? GeminiAX.mainWindow(in: application)
                dismissPendingDeleteUI(
                    in: window,
                    menu: pendingMenu,
                    application: application,
                    rowButton: rowButton,
                    baselineMenus: baselineMenus,
                    showMenuTriggered: showMenuTriggered
                )
            }
        }
        let rowFrame = axFrame(rowButton)

        showMenuTriggered = true
        onShowMenuStarted?(showMenuHandle)
        DispatchQueue.global(qos: .userInitiated).async {
            AXUIElementSetMessagingTimeout(rowButton, 2.0)
            let err = AXUIElementPerformAction(rowButton, kAXShowMenuAction as CFString)
            showMenuHandle.finish(with: err)
        }

        var foundMenu: AXUIElement?
        var foundDeleteItem: AXUIElement?
        let menuWait = min(menuPollCap, remaining())
        var menuAppeared = false
        if menuWait > 0 {
            menuAppeared = waitUntil(menuWait, intervalUs: 25_000) {
                let menus = self.collectDeleteMenus(
                    application: application,
                    window: pendingWindow,
                    rowButton: rowButton,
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
            showMenuHandle.wait(timeout: min(0.5, remaining()))
            return .menuNotFound(showMenuHandle.axError.rawValue)
        }

        if remaining() <= 0 {
            return .failed("deadline_exceeded_before_delete_item")
        }
        let pressDeleteError = axPress(deleteItem)
        showMenuHandle.wait(timeout: min(1.0, remaining()))

        var confirmButton: AXUIElement?
        let sheetWait = min(2.5, remaining())
        var sheetAppeared = false
        if sheetWait > 0 {
            sheetAppeared = waitUntil(sheetWait, intervalUs: 30_000) {
                let window = GeminiAX.mainWindow(in: application)
                if let window {
                    pendingWindow = window
                }
                confirmButton = self.findDeleteConfirmButton(in: window, application: application)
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

    private func readOnlyChatExists(_ chatUUID: String, candidateIDs: Set<String> = []) -> Bool? {
        var ids = candidateIDs
        ids.insert(chatUUID)
        ids.formUnion(SidebarLocate.seedCandidateIDs(chatUUID))
        do {
            return try chatStore.withReader { try $0.chatExists(matching: ids) }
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

    private func collectDeleteContextMenus(
        _ element: AXUIElement,
        depth: Int,
        maxDepth: Int = 10,
        remainingNodes: inout Int,
        into menus: inout [AXUIElement]
    ) {
        if depth > maxDepth || remainingNodes <= 0 { return }
        remainingNodes -= 1
        let role = deleteQuickString(element, kAXRoleAttribute)
        if role == "AXMenu" {
            if let frame = axFrame(element), frame.width > 1, frame.height > 1 {
                menus.append(element)
            }
            return
        }
        if role == "AXMenuBar" { return }
        for child in axChildren(element) {
            if remainingNodes <= 0 { break }
            collectDeleteContextMenus(
                child,
                depth: depth + 1,
                maxDepth: maxDepth,
                remainingNodes: &remainingNodes,
                into: &menus
            )
        }
    }

    /// Collects visible context menus under the row button, its parent, window, and application,
    /// keeping only menus that appeared after `baseline` and sorting by closeness to `rowFrame`.
    private func collectDeleteMenus(
        application: AXUIElement,
        window: AXUIElement?,
        rowButton: AXUIElement? = nil,
        excluding baseline: [AXUIElement] = [],
        near rowFrame: CGRect? = nil
    ) -> [AXUIElement] {
        var all: [AXUIElement] = []
        if let rowButton {
            var rowBudget = 80
            collectDeleteContextMenus(rowButton, depth: 0, maxDepth: 6, remainingNodes: &rowBudget, into: &all)
            if let parent = axParent(rowButton) {
                var parentBudget = 80
                collectDeleteContextMenus(parent, depth: 0, maxDepth: 6, remainingNodes: &parentBudget, into: &all)
            }
        }
        if let window {
            var windowBudget = 300
            collectDeleteContextMenus(window, depth: 0, maxDepth: 10, remainingNodes: &windowBudget, into: &all)
        }
        var appBudget = 300
        collectDeleteContextMenus(application, depth: 0, maxDepth: 10, remainingNodes: &appBudget, into: &all)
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

    private func collectDeleteSheets(
        in root: AXUIElement,
        includeDialogs: Bool = false,
        into sheets: inout [AXUIElement]
    ) {
        if includeDialogs {
            let role = axString(root, kAXRoleAttribute)
            let subrole = axString(root, kAXSubroleAttribute)
            if (role == "AXSheet" || role == "AXDialog" || subrole == "AXDialog" || subrole == "AXSystemDialog")
                && !sheets.contains(where: { axSame($0, root) }) {
                sheets.append(root)
            }
        }
        if let rawSheets = axAttr(root, "AXSheets") as? [AXUIElement] {
            for sheet in rawSheets where !sheets.contains(where: { axSame($0, sheet) }) {
                sheets.append(sheet)
            }
        }
        var found: [AXUIElement] = []
        axFindAll(root, maxDepth: 6, where: { element in
            let role = axString(element, kAXRoleAttribute)
            if role == "AXSheet" { return true }
            return includeDialogs && role == "AXDialog"
        }, into: &found)
        for sheet in found where !sheets.contains(where: { axSame($0, sheet) }) {
            sheets.append(sheet)
        }
    }

    func deleteConfirmSheetTitleMatches(_ sheet: AXUIElement) -> Bool {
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

    private func findDeleteConfirmSheet(in window: AXUIElement?, application: AXUIElement? = nil) -> AXUIElement? {
        if let window {
            var sheets: [AXUIElement] = []
            collectDeleteSheets(in: window, includeDialogs: false, into: &sheets)
            for sheet in sheets {
                if let frame = axFrame(sheet), frame.width <= 1 || frame.height <= 1 { continue }
                if deleteConfirmSheetTitleMatches(sheet) {
                    return sheet
                }
            }
        }
        if let application {
            let appWindows = axAttr(application, kAXWindowsAttribute) as? [AXUIElement] ?? []
            var fallbackCandidates: [AXUIElement] = []
            for appWindow in appWindows {
                collectDeleteSheets(in: appWindow, includeDialogs: true, into: &fallbackCandidates)
            }
            for candidate in fallbackCandidates {
                if let frame = axFrame(candidate), frame.width <= 1 || frame.height <= 1 { continue }
                if deleteConfirmSheetTitleMatches(candidate) {
                    return candidate
                }
            }
        }
        return nil
    }

    private func findDeleteConfirmButton(in window: AXUIElement?, application: AXUIElement? = nil) -> AXUIElement? {
        guard let sheet = findDeleteConfirmSheet(in: window, application: application) else { return nil }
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

    private func collectVisibleDeleteMenus(
        window: AXUIElement?,
        application: AXUIElement?,
        rowButton: AXUIElement? = nil
    ) -> [AXUIElement] {
        var all: [AXUIElement] = []
        if let rowButton {
            var rowBudget = 80
            collectDeleteContextMenus(rowButton, depth: 0, maxDepth: 6, remainingNodes: &rowBudget, into: &all)
            if let parent = axParent(rowButton) {
                var parentBudget = 80
                collectDeleteContextMenus(parent, depth: 0, maxDepth: 6, remainingNodes: &parentBudget, into: &all)
            }
        }
        if let window {
            var windowBudget = 300
            collectDeleteContextMenus(window, depth: 0, maxDepth: 10, remainingNodes: &windowBudget, into: &all)
        }
        if let application {
            var appBudget = 300
            collectDeleteContextMenus(application, depth: 0, maxDepth: 10, remainingNodes: &appBudget, into: &all)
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
            collectDeleteSheets(in: root, includeDialogs: true, into: &sheets)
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
        rowButton: AXUIElement? = nil,
        baselineMenus: [AXUIElement] = [],
        showMenuTriggered: Bool = false
    ) {
        let app = application ?? window.flatMap { applicationRoot(from: $0) }

        func remainingModalUI() -> (menus: [AXUIElement], sheets: [AXUIElement]) {
            let menus = collectVisibleDeleteMenus(window: window, application: app, rowButton: rowButton).filter { candidate in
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
            menuCandidates.append(contentsOf: collectVisibleDeleteMenus(window: window, application: app, rowButton: rowButton))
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
                "delete_chat: residual modal UI after cleanup sheets=\(leftover.sheets.count) menus=\(leftover.menus.count)"
            )
        }
    }
}
