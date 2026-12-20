import AppKit
import ApplicationServices
import Darwin
import Foundation

extension LiveGeminiAXDriver {
    func healthImpl() -> EnvironmentReport {
        let location = AccountResolver.resolveStore()
        var report = EnvironmentReport()
        report.accessibilityTrusted = AXIsProcessTrusted()
        let geminiURL = GeminiAX.resolvedAppURL()
        report.geminiInstalled = FileManager.default.fileExists(atPath: geminiURL.path)
        report.screenLocked = isScreenLocked()
        report.displayAsleep = isDisplayAsleep()
        report.alias = location.alias
        report.aliasSource = location.aliasSource
        report.storePath = location.path
        report.replySourceMode = "db"
        report.connectedFolders = FolderAuthResolver.connectedFolders()
        if !report.accessibilityTrusted {
            report.notes.append("辅助功能未授权，AX 读写会失败。")
        }
        if !report.geminiInstalled {
            report.notes.append("没有找到 \(geminiURL.path)。\(Product.name) 不会启动它。")
        }
        guard let app = GeminiAX.runningApplication() else {
            report.notes.append("Gemini.app 没有在运行。")
            report.storeReadable = readableStore(location.path, into: &report)
            return report
        }
        report.geminiRunning = true
        let application = GeminiAX.applicationElement(pid: app.processIdentifier)
        if let window = GeminiAX.mainWindow(in: application) {
            report.mainWindow = true
            report.model = readModelName(window: window)
            if signInScreenVisible(application: application, window: window) {
                report.geminiSignedIn = false
                report.notes.append("Gemini 尚未登录。请先在 Gemini.app 中登录，再派发任务。")
            } else if cachedComposer(in: window) != nil {
                report.geminiSignedIn = true
            }
        } else if anySignInWindow(in: application) {
            report.geminiSignedIn = false
            report.notes.append("Gemini 尚未登录。请先在 Gemini.app 中登录，再派发任务。")
        } else if let reason = windowUnavailableReason() {
            report.notes.append(reason)
        } else {
            report.notes.append("Gemini 在运行，但没有可读的标准主窗口。")
        }
        report.storeReadable = readableStore(location.path, into: &report)
        if report.connectedFolders.isEmpty {
            report.notes.append("当前账号没有已授权的父目录。首轮仍会带上 Working Directory，但不会点文件夹菜单。")
        }
        return report
    }
    func readableStore(_ path: String, into report: inout EnvironmentReport) -> Bool {
        guard FileManager.default.isReadableFile(atPath: path) else {
            report.storeError = "ChatInfo2.store 不存在或不可读"
            return false
        }
        do {
            _ = try ChatStoreReader(path: path).corpus()
            return true
        } catch {
            report.storeError = String(describing: error)
            return false
        }
    }
    func cachedPreparation() -> SessionPreparationResult {
        SessionPreparationResult(
            availableModels: cache.cachedAvailableModels,
            currentModel: cache.cachedModelName
        )
    }
    func prepareSessionImpl(existingChatUUID: String, mountDir: String, model: String) -> SessionPreparationResult {
        guard AXIsProcessTrusted(), !isScreenLocked(), !isDisplayAsleep() else { return cachedPreparation() }
        guard let app = GeminiAX.runningApplication(), !app.isHidden else { return cachedPreparation() }
        guard let (application, window) = cachedWindow(for: app) else { return cachedPreparation() }
        if signInScreenVisible(application: application, window: window) { return cachedPreparation() }
        if axBool(window, kAXMinimizedAttribute) == true { return cachedPreparation() }
        // Never disturb an active generation or an unsent user draft in the composer.
        let content = cachedContentContainer(in: window)
        if findStopFast(in: window, content: content) != nil { return cachedPreparation() }
        if let composer = cachedComposer(in: window),
           !axString(composer, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return cachedPreparation()
        }
        let t0 = CFAbsoluteTimeGetCurrent()
        var activeWindow = window
        let mode: String
        do {
            if !existingChatUUID.isEmpty {
                mode = "existing:\(existingChatUUID)"
                try focusImpl(existingChatUUID)
                _ = waitUntil(2.0, intervalUs: 25_000) {
                    guard let win = GeminiAX.mainWindow(in: application) else { return false }
                    self.updateCachedWindow(win)
                    return self.readModelName(window: win) != nil
                }
                activeWindow = cache.window ?? GeminiAX.mainWindow(in: application) ?? window
            } else {
                mode = "new-task"
                if isPrewarmReusable(window: window) {
                    try ensureTaskFolderMatch(window: window, mountDir: mountDir)
                } else {
                    let before = currentNewChatStoreSnapshot()
                    try startNewTask(application: application, window: window, mountDir: mountDir)
                    if let before {
                        cache.prewarmBeforeSnapshot = before
                        cache.prewarmedChatUUID = detectPrewarmedChatUUID(before: before) ?? ""
                    } else {
                        cache.clearPrewarmBinding()
                    }
                }
                cache.prewarmedAt = CFAbsoluteTimeGetCurrent()
                cache.prewarmedMountDir = mountDir
                cache.prewarmedModel = model
                cache.prewarmedLatestUUID = latestChatUUIDFromStore()
                if cache.prewarmedChatUUID.isEmpty, let before = cache.prewarmBeforeSnapshot {
                    cache.prewarmedChatUUID = detectPrewarmedChatUUID(before: before) ?? ""
                }
                activeWindow = cache.window ?? GeminiAX.mainWindow(in: application) ?? window
            }
        } catch {
            if existingChatUUID.isEmpty {
                cache.prewarmedAt = 0
                cache.clearPrewarmBinding()
            }
            StderrLog.write("prepare skipped mode=\(mode) error=\(error)")
            return cachedPreparation()
        }
        let forceProbe = cache.cachedAvailableModels.isEmpty
        let result = probeModelsImpl(
            application: application,
            window: activeWindow,
            preferredModel: model,
            forceProbe: forceProbe
        )
        let ms = Int(((CFAbsoluteTimeGetCurrent() - t0) * 1000).rounded())
        StderrLog.write("prepare ready (\(ms)ms mode=\(mode) mount=\(mountDir) models=\(result.availableModels) current=\(result.currentModel ?? "-"))")
        return result
    }
    func isPrewarmReusable(window: AXUIElement) -> Bool {
        guard cache.prewarmedAt > 0, CFAbsoluteTimeGetCurrent() - cache.prewarmedAt < 30 else { return false }
        guard inTaskMode(window) else { return false }
        return latestChatUUIDFromStore() == cache.prewarmedLatestUUID
    }

    func latestChatUUIDFromStore() -> String {
        ((try? chatStore.withReader { try $0.latestChatUUID() }) ?? nil) ?? ""
    }

    func currentNewChatStoreSnapshot() -> NewChatStoreSnapshot? {
        try? chatStore.withReader { try $0.newChatStoreSnapshot() }
    }

    /// UUID of the blank chat `startNewTask` just opened, if the store has flushed it.
    func detectPrewarmedChatUUID(before: NewChatStoreSnapshot) -> String? {
        let detected: String = ((try? chatStore.withReader { reader -> String in
            let created = try reader.chats(afterRowID: before.maxChatRowID)
            if let newest = created.first(where: { !before.allChatUUIDs.contains($0.chatUUID) }) {
                return newest.chatUUID
            }
            if let latest = try reader.latestChatUUID(), !latest.isEmpty,
               !before.allChatUUIDs.contains(latest) {
                return latest
            }
            let emptyNow = try reader.emptyChatUUIDs()
            let freshEmpty = emptyNow.subtracting(before.emptyChatUUIDs)
            if freshEmpty.count == 1, let only = freshEmpty.first { return only }
            return ""
        }) ?? nil) ?? ""
        return detected.isEmpty ? nil : detected
    }
    func ensureTaskFolderMatch(window: AXUIElement, mountDir: String) throws {
        preservingFocus("ensureTaskFolderMatch", settleMs: 60) {
            if !mountDir.isEmpty && canReuseFolderChip(window, mountDir: mountDir) { return }
            if let remove = removeFolderButton(window) {
                _ = axPress(remove)
                _ = waitUntil(1.5, intervalUs: 20_000) {
                    self.folderButton(window) != nil
                }
            }
        }
    }
    func signInScreenVisible(application: AXUIElement, window: AXUIElement) -> Bool {
        if cachedComposer(in: window) != nil { return false }
        if isSignInWindow(window, composerChecked: true) { return true }
        let windows = axAttr(application, kAXWindowsAttribute) as? [AXUIElement] ?? []
        return windows.contains { !axSame($0, window) && isSignInWindow($0, composerChecked: false) }
    }
    func anySignInWindow(in application: AXUIElement) -> Bool {
        let windows = axAttr(application, kAXWindowsAttribute) as? [AXUIElement] ?? []
        return windows.contains { isSignInWindow($0, composerChecked: false) }
    }
    func isSignInWindow(_ window: AXUIElement, composerChecked: Bool) -> Bool {
        if !composerChecked && GeminiAX.composer(in: window) != nil { return false }
        let title = axString(window, kAXTitleAttribute)
        if GeminiUICatalog.isSignInScreen(windowTitle: title, texts: [], buttons: [], hasComposer: false) {
            return true
        }
        var texts: [String] = []
        var buttons: [String] = []
        var stack: [(element: AXUIElement, depth: Int)] = [(window, 0)]
        while let current = stack.popLast() {
            let role = axString(current.element, kAXRoleAttribute)
            if role == "AXStaticText" || role == "AXHeading" {
                for attribute in [kAXValueAttribute, kAXDescriptionAttribute, kAXTitleAttribute] {
                    texts.append(axString(current.element, attribute))
                }
            } else if role == "AXButton" {
                for attribute in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
                    buttons.append(axString(current.element, attribute))
                }
            }
            if current.depth < 8 {
                for child in axChildren(current.element) {
                    stack.append((child, current.depth + 1))
                }
            }
        }
        return GeminiUICatalog.isSignInScreen(
            windowTitle: title,
            texts: texts,
            buttons: buttons,
            hasComposer: false
        )
    }
    func startNewTask(application: AXUIElement, window: AXUIElement, mountDir: String) throws {
        try preservingFocus("startNewTask", settleMs: 60) {
            try startNewTaskImpl(application: application, window: window, mountDir: mountDir)
        }
    }

    private func startNewTaskImpl(application: AXUIElement, window: AXUIElement, mountDir: String) throws {
        if signInScreenVisible(application: application, window: window) {
            throw DriverError(message: Self.signInMessage)
        }
        var triggered = false
        if let button = axFind(window, maxDepth: 12, where: { element in
            guard axString(element, kAXRoleAttribute) == "AXButton" else { return false }
            return GeminiUICatalog.isNewChatLabel(axString(element, kAXDescriptionAttribute))
        }), axPress(button) == .success {
            triggered = true
        }
        if !triggered, let menuBar = axAttr(application, kAXMenuBarAttribute) {
            let bar = menuBar as! AXUIElement
            if let item = axFind(bar, maxDepth: 4, where: { GeminiUICatalog.isNewChatLabel(axString($0, kAXTitleAttribute)) }),
               axPress(item) == .success {
                triggered = true
            }
        }
        guard triggered else { throw DriverError(message: "没有找到「发起新对话」") }
        cache.clearConversationRefs()
        var assignButton: AXUIElement?
        guard waitUntil(5, intervalUs: 25_000, {
            guard let current = GeminiAX.mainWindow(in: application) else { return false }
            self.updateCachedWindow(current)
            if self.inTaskMode(current) { return true }
            let root = self.cachedContentContainer(in: current)
            if let task = axFind(root, maxDepth: 15, where: { axString($0, "AXIdentifier") == "chat-input-mode-assign" }) {
                assignButton = task
                return true
            }
            return false
        }) else {
            if let current = cache.window ?? GeminiAX.mainWindow(in: application),
               signInScreenVisible(application: application, window: current) {
                throw DriverError(message: Self.signInMessage)
            }
            throw DriverError(message: "新建对话后没有进入可输入状态")
        }
        if let current = cache.window ?? GeminiAX.mainWindow(in: application), !inTaskMode(current) {
            let root = cachedContentContainer(in: current)
            let task = assignButton ?? axFind(root, maxDepth: 15, where: { axString($0, "AXIdentifier") == "chat-input-mode-assign" })
            if let task {
                _ = axPress(task)
            }
            guard waitUntil(4, intervalUs: 25_000, {
                guard let win = GeminiAX.mainWindow(in: application) else { return false }
                self.updateCachedWindow(win)
                return self.inTaskMode(win)
            }) else {
                if let win = cache.window ?? GeminiAX.mainWindow(in: application),
                   signInScreenVisible(application: application, window: win) {
                    throw DriverError(message: Self.signInMessage)
                }
                throw DriverError(message: "没有切到任务模式")
            }
            cache.clearConversationRefs()
        }
        // Only remove an existing folder chip if it does NOT already match `mountDir`
        // (or if multiple authorized roots share the same basename).
        if let current = cache.window ?? GeminiAX.mainWindow(in: application) {
            let alreadyMatched = !mountDir.isEmpty && canReuseFolderChip(current, mountDir: mountDir)
            if !alreadyMatched, let remove = removeFolderButton(current) {
                _ = axPress(remove)
                _ = waitUntil(1.5, intervalUs: 20_000) {
                    guard let win = GeminiAX.mainWindow(in: application) else { return false }
                    return self.folderButton(win) != nil
                }
            }
        }
    }
    func shouldDriveModelPicker(_ model: String) -> Bool {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return false }
        let folded = trimmed.lowercased()
        if folded.contains("/") || folded.hasPrefix("group") || folded.hasPrefix("gpt")
            || folded.hasPrefix("codex") || folded.hasPrefix("claude") {
            return false
        }
        return true
    }
    func nextModelMenuItem(application: AXUIElement) -> AXUIElement? {
        guard let menuBar = axAttr(application, kAXMenuBarAttribute) else { return nil }
        let bar = menuBar as! AXUIElement
        return axFind(bar, maxDepth: 6, where: {
            GeminiUICatalog.isNextModelTitle(axString($0, kAXTitleAttribute))
        })
    }
    func probeModelsImpl(
        application: AXUIElement,
        window: AXUIElement,
        preferredModel: String,
        forceProbe: Bool
    ) -> SessionPreparationResult {
        var start = ""
        let ready = waitUntil(1.5, intervalUs: 25_000) {
            guard let win = self.cache.window ?? GeminiAX.mainWindow(in: application),
                  let name = self.readModelName(window: win),
                  !name.isEmpty else { return false }
            start = name
            return true
        }
        guard ready, !start.isEmpty else {
            return cachedPreparation()
        }
        let now = CFAbsoluteTimeGetCurrent()
        let activeWindow = cache.window ?? GeminiAX.mainWindow(in: application) ?? window
        if !forceProbe,
           !cache.cachedAvailableModels.isEmpty,
           now - cache.cachedAvailableModelsAt < Self.modelProbeTTL {
            var finalModel = start
            if shouldDriveModelPicker(preferredModel),
               let match = cache.cachedAvailableModels.first(where: { modelMatches($0, preferredModel) }),
               !exactModelMatch(finalModel, match) {
                try? selectModelIfNeeded(application: application, window: activeWindow, target: match)
                if let win = cache.window ?? GeminiAX.mainWindow(in: application),
                   let updated = readModelName(window: win), !updated.isEmpty {
                    finalModel = updated
                }
            }
            cache.cachedModelName = finalModel
            cache.cachedModelAt = now
            return SessionPreparationResult(availableModels: cache.cachedAvailableModels, currentModel: finalModel)
        }
        guard let next = nextModelMenuItem(application: application),
              axBool(next, kAXEnabledAttribute) != false else {
            let single = [start]
            cache.cachedAvailableModels = single
            cache.cachedAvailableModelsAt = now
            cache.cachedModelName = start
            cache.cachedModelAt = now
            return SessionPreparationResult(availableModels: single, currentModel: start)
        }
        var discovered = [start]
        var seen = start
        for _ in 0..<8 {
            let pressed = preservingFocus("probeModels") {
                axPress(next) == .success
            }
            guard pressed else { break }
            cache.cachedModelName = nil
            var updated = seen
            let changed = waitUntil(1.2, intervalUs: 25_000) {
                guard let win = self.cache.window ?? GeminiAX.mainWindow(in: application),
                      let name = self.readModelName(window: win),
                      !name.isEmpty else { return false }
                updated = name
                return !self.exactModelMatch(name, seen)
            }
            guard changed else { break }
            if exactModelMatch(updated, start) {
                seen = updated
                break
            }
            if !discovered.contains(where: { exactModelMatch($0, updated) }) {
                discovered.append(updated)
            }
            seen = updated
        }
        let targetModel: String
        if shouldDriveModelPicker(preferredModel),
           let match = discovered.first(where: { modelMatches($0, preferredModel) }) {
            targetModel = match
        } else {
            targetModel = start
        }
        var finalModel = seen
        if !exactModelMatch(seen, targetModel) {
            let currentWin = cache.window ?? GeminiAX.mainWindow(in: application) ?? activeWindow
            try? selectModelIfNeeded(application: application, window: currentWin, target: targetModel)
            if let win = cache.window ?? GeminiAX.mainWindow(in: application),
               let refreshed = readModelName(window: win), !refreshed.isEmpty {
                finalModel = refreshed
            }
        }
        let finishedAt = CFAbsoluteTimeGetCurrent()
        cache.cachedAvailableModels = discovered
        cache.cachedAvailableModelsAt = finishedAt
        cache.cachedModelName = finalModel
        cache.cachedModelAt = finishedAt
        return SessionPreparationResult(availableModels: discovered, currentModel: finalModel)
    }
    func selectModelIfNeeded(application: AXUIElement, window: AXUIElement, target: String) throws {
        try selectModelIfNeededImpl(application: application, window: window, target: target)
    }

    private func selectModelIfNeededImpl(application: AXUIElement, window: AXUIElement, target: String) throws {
        guard shouldDriveModelPicker(target) else { return }
        let current = readModelName(window: window) ?? ""
        if modelMatches(current, target) { return }
        guard axAttr(application, kAXMenuBarAttribute) != nil else {
            throw DriverError(message: "没有菜单栏，不能切换模型")
        }
        guard let next = nextModelMenuItem(application: application) else {
            throw DriverError(message: "菜单栏没有「下一个模型」")
        }
        var seen = current
        for _ in 0..<8 {
            preservingFocus("selectModelIfNeeded", settleMs: 60) {
                _ = axPress(next)
            }
            cache.cachedModelName = nil
            var updated = seen
            _ = waitUntil(1.2, intervalUs: 25_000) {
                guard let win = self.cache.window ?? GeminiAX.mainWindow(in: application),
                      let name = self.readModelName(window: win),
                      !name.isEmpty else { return false }
                updated = name
                return name != seen
            }
            seen = updated
            if modelMatches(seen, target) {
                cache.cachedModelName = seen
                cache.cachedModelAt = CFAbsoluteTimeGetCurrent()
                return
            }
            if seen == current { break }
        }
        throw DriverError(message: "模型选择器里没有「\(target)」，当前是「\(seen)」")
    }
    static let modelLabelAttributes: CFArray = [
        kAXDescriptionAttribute,
        kAXTitleAttribute,
        kAXValueAttribute,
    ] as CFArray
    func readModelName(window: AXUIElement) -> String? {
        guard let button = modelButton(window) else { return nil }
        let values = axCopyMultiple(button, attributes: Self.modelLabelAttributes)
        let raw = [
            values?[0] as? String ?? "",
            values?[1] as? String ?? "",
            values?[2] as? String ?? "",
        ].first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? ""
        return GeminiUICatalog.stripModelSuffix(raw)
    }
    func modelButton(_ window: AXUIElement) -> AXUIElement? {
        if let cached = cache.modelButton, axIsValid(cached) {
            return cached
        }
        let searchRoot = cache.composerContainer.flatMap { axIsValid($0) ? $0 : nil } ?? cachedContentContainer(in: window)
        if let exact = findIdentifier("tab_stop_model_selector", in: searchRoot, maxDepth: 14)
            ?? findIdentifier("tab_stop_model_selector", in: window, maxDepth: 18) {
            cache.modelButton = exact
            return exact
        }
        let fallback = axFind(searchRoot, maxDepth: 16, where: { element in
            let role = axString(element, kAXRoleAttribute)
            guard role == "AXButton" || role == "AXPopUpButton" || role == "AXMenuButton" else { return false }
            return GeminiUICatalog.isModelSelector(
                description: axString(element, kAXDescriptionAttribute),
                help: axString(element, kAXHelpAttribute)
            )
        })
        cache.modelButton = fallback
        return fallback
    }
    func exactModelMatch(_ left: String, _ right: String) -> Bool {
        let a = left.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let b = right.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !a.isEmpty && a == b
    }
    func modelMatches(_ actual: String, _ target: String) -> Bool {
        let left = actual.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let right = target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if left.isEmpty || right.isEmpty { return false }
        return left == right || left.contains(right) || right.contains(left)
    }
}
