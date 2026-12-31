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
    func chatBinding(_ id: String) throws -> ChatBinding { try chatStore.binding(id) }

    func finishDeleteBatch() {
        let state = sync { () -> (snapshot: FocusSnapshot?, geminiPID: pid_t, window: AXUIElement?) in
            let out = (pendingDeleteBatchFocusSnapshot, pendingDeleteBatchGeminiPID, pendingDeleteBatchWindow)
            pendingDeleteBatchFocusSnapshot = nil
            pendingDeleteBatchGeminiPID = 0
            pendingDeleteBatchWindow = nil
            return out
        }
        guard state.window != nil || (state.geminiPID != 0 && state.snapshot != nil) else {
            return
        }
        let restoreTimeout = min(1.5, RuntimeConfig.axLockTimeout())
        var sidebarRestored = state.window == nil
        let ranUnderLock: Void? = tryWithAXLock(op: "deleteBatchRestore", timeout: restoreTimeout, priority: .low) {
            if let original = state.window {
                if let context = try? requireApp() {
                    let search = ScrollSearch(
                        item: nil,
                        scrolled: false,
                        before: nil,
                        sidebarWasCollapsed: true
                    )
                    restoreDeleteWindow(original, context: context, search: search, collapse: true)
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
            sync { if pendingDeleteBatchWindow == nil { pendingDeleteBatchWindow = state.window } }
            StderrLog.write("deleteBatchRestoreSidebar deferred (\(ranUnderLock == nil ? "ax_lock_timeout" : "app_unavailable"))")
        }
    }

    private func restoreDeleteWindow(_ original: AXUIElement, context: AppContext, search: ScrollSearch, collapse: Bool) {
        DeleteControlFlow<DeleteNode>.restore(original: DeleteNode(original), current: {
            GeminiAX.mainWindow(in: context.application).map(DeleteNode.init)
        }, scroll: {
            if search.scrolled, let before = search.before { _ = setSidebarScroll(original, before) }
        }, collapse: {
            guard collapse, search.sidebarWasCollapsed, !isSidebarCollapsed(original),
                  let toggle = sidebarToggleButton(in: original),
                  axSame(original, GeminiAX.mainWindow(in: context.application)) else { return }
            _ = axPress(toggle)
            cache.sidebarContainer = nil
        })
    }

    func clearOrphanedDeleteSheet(_ context: AppContext) -> Bool {
        let window = context.window
        return DeleteControlFlow<DeleteNode>.clearOrphan(read: {
            self.deleteConfirmationSheets(in: window, application: context.application)
        }, owned: { sheet in
            axString(sheet.element, kAXRoleAttribute) == "AXSheet" &&
                self.deleteConfirmSheetTitleMatches(sheet.element) &&
                self.deleteWindowConsistent(sheet.element, window) && axSame(axParent(sheet.element), window)
        }, cancel: { _ = axCancel($0.element) }, wait: { check in
            self.waitUntil(0.5, intervalUs: 25_000, check)
        })
    }

    private func deleteConfirmationSheets(in window: AXUIElement, application: AXUIElement) -> [DeleteNode]? {
        guard axSame(window, GeminiAX.mainWindow(in: application)) else { return nil }
        guard var sheets = deleteChildren(window, "AXSheets") else { return nil }
        guard axSame(window, GeminiAX.mainWindow(in: application)) else { return nil }
        guard let children = deleteChildren(window, kAXChildrenAttribute) else { return nil }
        for child in children {
            guard case let .ok(role) = axStringRead(child.element, kAXRoleAttribute), !role.isEmpty else { return nil }
            if role == "AXSheet", !sheets.contains(child) { sheets.append(child) }
        }
        return sheets
    }

    func deleteConversationDetailed(
        chatUUID: String,
        timeout: TimeInterval,
        deferRestore: Bool,
        gate: DeleteGate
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

        if !gate.check() {
            return .skipped
        }

        let target = gate.target
        var attempted = false
        func valid() -> Bool {
            gate.validate(chatUUID, lookup: chatStore.binding) && remaining() > 0
        }
        guard valid() else { return .transientFailure(reason: "store_unavailable") }
        guard remaining() > 0 else {
            StderrLog.write("delete_chat chat=\(chatUUID) result=failed reason=deadline_exceeded ms=\(elapsedMs())")
            return .transientFailure(reason: "deadline_exceeded")
        }

        enum AXDeleteStageResult {
            case skipped
            case confirmClicked
            case failed(String)
        }

        var usedActivation = false
        func attemptMode() -> String {
            usedActivation ? "activated" : "background"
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
            if !gate.check() {
                return .skipped
            }
            guard let context = try? requireApp() else {
                return .failed("app_unavailable")
            }
            // Self-heal any orphaned "Delete this chat?" sheet left behind by a crashed/killed bridge.
            guard clearOrphanedDeleteSheet(context) else { return .failed("unsafe_baseline") }
            guard valid(), axSame(context.window, GeminiAX.mainWindow(in: context.application)) else {
                return .failed("store_or_window_changed")
            }
            if deferRestore, pendingDeleteBatchFocusSnapshot == nil {
                let pid = context.app.processIdentifier
                pendingDeleteBatchFocusSnapshot = FocusGuard.shared.captureSnapshot(geminiPID: pid)
                pendingDeleteBatchGeminiPID = pid
            }
            let search = findConversation(
                chatUUID,
                application: context.application,
                deadline: deadline,
                requireVisibleRow: true,
                anchorWindow: context.window
            )
            if deferRestore, search.sidebarWasCollapsed {
                pendingDeleteBatchWindow = context.window
            }
            var sidebarRestored = false
            let restoreSidebarOnce = {
                guard !sidebarRestored else { return }
                sidebarRestored = true
                self.restoreDeleteWindow(context.window, context: context, search: search, collapse: !deferRestore)
            }
            defer {
                restoreSidebarOnce()
            }
            guard let rowButton = search.item else {
                guard valid(), axSame(context.window, GeminiAX.mainWindow(in: context.application)) else {
                    return .failed("store_or_window_changed")
                }
                if remaining() <= 0 {
                    return .failed("deadline_exceeded")
                }
                if search.hitTier == "expand_unconfirmed" { return .failed("expand_unconfirmed") }
                return .failed("sidebar_row_not_found")
            }
            if remaining() <= 0 {
                return .failed("deadline_exceeded")
            }

            let identifier: String
            switch axStringRead(rowButton, "AXIdentifier") {
            case .ok(let value):
                identifier = value
            case .missing, .fault:
                return .failed("sidebar_row_unreadable")
            }
            func begin() -> Bool {
                guard !attempted, gate.begin() else { return false }
                attempted = true
                return true
            }
            func rollback() -> Bool {
                guard attempted else { return false }
                attempted = false
                return gate.rollback()
            }
            var backgroundShowMenu: ShowMenuHandle?
            let menuOutcome = DeleteMenuAttemptCoordinator.run(
                remaining: remaining,
                backgroundAttempt: {
                    StderrLog.write("delete_chat_attempt chat=\(chatUUID) mode=background")
                    return self.performDeleteMenuAttempt(
                        rowButton: rowButton, context: context, identifier: identifier,
                        target: target, valid: valid, begin: begin, rollback: rollback,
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
                        if remaining() < 0.5 {
                            return .failed("deadline_exceeded_before_menu")
                        }
                    }
                    guard valid(), self.deleteSnapshot(context, rowButton, identifier, target, remaining) == .empty else {
                        return .failed("unsafe_activation")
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
                            rowButton: rowButton, context: context, identifier: identifier,
                            target: target, valid: valid, begin: begin, rollback: rollback,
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
        case .skipped:
            StderrLog.write("delete_chat chat=\(chatUUID) result=skipped_resumed ms=\(elapsedMs())")
            return .skipped
        case .failed(let reason):
            StderrLog.write("delete_chat chat=\(chatUUID) result=failed reason=\(reason) ms=\(elapsedMs()) mode=\(attemptMode())")
            if !attempted { return classifyFailure(reason) }
        case .confirmClicked:
            break
        }

        // Poll read-only ChatInfo2.store within the shared deadline until the row disappears (lock-free).
        // Focus restoration already ran inside the AX lock via `preservingFocus`; never mutate focus lock-free.
        sync { ensureWALWatch() }
        let verifyDeadline = CFAbsoluteTimeGetCurrent() + remaining()
        while true {
            if chatStore.disappeared(target) {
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
        return .resultUnknown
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
        rowButton: AXUIElement, context: AppContext, identifier: String, target: ChatBinding,
        valid: @escaping () -> Bool, begin: () -> Bool, rollback: () -> Bool, menuPollCap: TimeInterval, remaining: @escaping () -> TimeInterval,
        onShowMenuStarted: ((ShowMenuHandle) -> Void)? = nil
    ) -> DeleteMenuAttemptCoordinator.AttemptOutcome {
        let handle = ShowMenuHandle()
        let result = DeleteControlFlow<DeleteNode>.run(snapshot: {
            self.deleteSnapshot(context, rowButton, identifier, target, remaining, registry: valid)
        }, cancellationSnapshot: {
            self.deleteSnapshot(context, rowButton, identifier, target, remaining)
        }, show: {
            onShowMenuStarted?(handle)
            DispatchQueue.global(qos: .userInitiated).async {
                AXUIElementSetMessagingTimeout(rowButton, 2)
                handle.finish(with: AXUIElementPerformAction(rowButton, kAXShowMenuAction as CFString))
            }
        }, wait: { cap, check in
            _ = self.waitUntil(min(cap, remaining()), intervalUs: 25_000, check)
        }, valid: valid, begin: begin, rollback: rollback, press: { axPress($0.element) == .success },
        cancel: { _ = axCancel($0.element) }, menuTimeout: menuPollCap)
        if case .menuNotFound = result {
            handle.wait(timeout: min(0.5, remaining()))
            return .menuNotFound(handle.axError.rawValue)
        }
        return result
    }

    private struct DeleteNode: Equatable {
        let element: AXUIElement
        init(_ element: AXUIElement) { self.element = element }
        static func == (lhs: Self, rhs: Self) -> Bool { axSame(lhs.element, rhs.element) }
    }

    private func deleteChildren(_ node: AXUIElement, _ key: String) -> [DeleteNode]? {
        let result = axAttrStatus(node, key)
        if result.error == .attributeUnsupported || result.error == .noValue { return [] }
        return (result.value as? [AXUIElement])?.map(DeleteNode.init)
    }

    private func deleteWindowConsistent(_ node: AXUIElement, _ window: AXUIElement) -> Bool {
        let attr = axAttrStatus(node, kAXWindowAttribute)
        if let value = attr.value { return CFGetTypeID(value) == AXUIElementGetTypeID() && CFEqual(value, window) }
        return attr.error == .attributeUnsupported || attr.error == .noValue
    }

    private func deleteSnapshot(_ context: AppContext, _ row: AXUIElement, _ identifier: String,
                                _ target: ChatBinding, _ remaining: @escaping () -> TimeInterval,
                                registry: @escaping () -> Bool = { true }) -> DeleteControlFlow<DeleteNode>? {
        let window = context.window
        guard let uuid = target.uuid else { return nil }
        let tree = DeleteTree(window: DeleteNode(window), role: {
            guard remaining() > 0 else { return "" }
            return axString($0.element, kAXRoleAttribute)
        }, parent: { axParent($0.element).map(DeleteNode.init) },
        windowConsistent: { self.deleteWindowConsistent($0.element, window) },
        identifier: { axString($0.element, "AXIdentifier") },
        title: { axString($0.element, kAXTitleAttribute) },
        description: { axString($0.element, kAXDescriptionAttribute) },
        identifierRead: { axStringRead($0.element, "AXIdentifier") },
        titleRead: { axStringRead($0.element, kAXTitleAttribute) },
        descriptionRead: { axStringRead($0.element, kAXDescriptionAttribute) },
        children: { self.deleteChildren($0.element, kAXChildrenAttribute) },
        sheets: {
            guard let subrole = axStringReadValue(axStringRead($0.element, kAXSubroleAttribute)),
                  !["AXDialog", "AXSystemDialog"].contains(subrole) else { return nil }
            return self.deleteChildren($0.element, "AXSheets")
        }, enabled: { axBool($0.element, kAXEnabledAttribute) == true && axIsLiveElement($0.element, requireVisibleFrame: true) },
        titleMatches: { self.deleteConfirmSheetTitleMatches($0.element) })
        func rowPreflight() -> Bool {
            guard !context.app.isTerminated, remaining() > 0, axIsLiveElement(row, requireVisibleFrame: true),
                  let frame = axFrame(row), let bounds = axFrame(window), bounds.intersects(frame) else { return false }
            if let scroll = sidebarScrollArea(window) {
                guard let viewport = axFrame(scroll), viewport.intersects(frame) else { return false }
            }
            guard case let .ok(current) = axStringRead(row, "AXIdentifier"), current == identifier else { return false }
            return axSame(window, GeminiAX.mainWindow(in: context.application))
        }
        func rowPinned() -> Bool {
            guard !context.app.isTerminated, remaining() > 0, axIsLiveElement(row, requireVisibleFrame: true),
                  let frame = axFrame(row), let bounds = axFrame(window), bounds.intersects(frame) else { return false }
            guard case let .ok(current) = axStringRead(row, "AXIdentifier"), current == identifier else { return false }
            return axSame(window, GeminiAX.mainWindow(in: context.application)) && remaining() > 0
        }
        return tree.snapshot(root: DeleteNode(context.application), row: DeleteNode(row), uuid: uuid, aliases: target.aliases,
            preflight: rowPreflight, registry: registry, pin: rowPinned)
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
}
