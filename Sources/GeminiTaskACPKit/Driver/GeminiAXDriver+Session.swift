import AppKit
import ApplicationServices
import Darwin
import Foundation

enum SignedOutDetector {
    /// P2.3: A visible composer takes precedence over static `account_config` state.
    /// - `hasComposer == true`: signed in, zero AX calls.
    /// - `.signedOut` without a composer: confirmed signed out, zero AX calls.
    /// - `.signedIn` / `.unknown` without a composer: one AX sign-in screen check.
    static func isSignedOut(
        authStatus: AccountAuthStatus,
        hasComposer: Bool,
        axSignInCheck: () -> Bool
    ) -> Bool {
        if hasComposer { return false }
        switch authStatus {
        case .signedOut:
            return true
        case .signedIn, .unknown:
            return axSignInCheck()
        }
    }
}

extension LiveGeminiAXDriver {
    func healthImpl() -> EnvironmentReport {
        let location = AccountResolver.resolveStore()
        let authStatus = AccountResolver.authStatus()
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
        report.model = ModelCatalog.currentModelFromPlist()
        if !report.accessibilityTrusted {
            report.notes.append("辅助功能未授权，AX 读写会失败。")
        }
        if !report.geminiInstalled {
            report.notes.append("没有找到 \(geminiURL.path)。\(Product.name) 不会启动它。")
        }
        guard let app = GeminiAX.runningApplication() else {
            report.notes.append("Gemini.app 没有在运行。")
            if case .signedOut = authStatus {
                report.geminiSignedIn = false
                report.notes.append("Gemini 尚未登录。请先在 Gemini.app 中登录，再派发任务。")
            }
            report.storeReadable = readableStore(location.path, into: &report)
            return report
        }
        report.geminiRunning = true
        let application = GeminiAX.applicationElement(pid: app.processIdentifier)
        if let window = GeminiAX.mainWindow(in: application) {
            report.mainWindow = true
            if report.model == nil {
                report.model = readModelName(window: window)
            }
            if signInScreenVisible(application: application, window: window) {
                report.geminiSignedIn = false
                report.notes.append("Gemini 尚未登录。请先在 Gemini.app 中登录，再派发任务。")
            } else if cachedComposer(in: window) != nil {
                report.geminiSignedIn = true
            }
        } else if case .signedOut = authStatus {
            report.geminiSignedIn = false
            report.notes.append("Gemini 尚未登录。请先在 Gemini.app 中登录，再派发任务。")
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
            report.notes.append("当前账号没有已授权的父目录。首轮仍会带上 Working Directory，并由 Gemini 按需弹出目录授权。")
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
    func signInScreenVisible(application: AXUIElement, window: AXUIElement) -> Bool {
        let authStatus = AccountResolver.authStatus()
        let hasComposer = cachedComposer(in: window) != nil
        return SignedOutDetector.isSignedOut(authStatus: authStatus, hasComposer: hasComposer) {
            if isSignInWindow(window, composerChecked: true) { return true }
            let windows = axAttr(application, kAXWindowsAttribute) as? [AXUIElement] ?? []
            return windows.contains { !axSame($0, window) && isSignInWindow($0, composerChecked: false) }
        }
    }
    func anySignInWindow(in application: AXUIElement) -> Bool {
        let authStatus = AccountResolver.authStatus()
        return SignedOutDetector.isSignedOut(authStatus: authStatus, hasComposer: false) {
            let windows = axAttr(application, kAXWindowsAttribute) as? [AXUIElement] ?? []
            return windows.contains { isSignInWindow($0, composerChecked: false) }
        }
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
    func startNewTask(application: AXUIElement, window: AXUIElement) throws {
        try preservingFocus("startNewTask", settleMs: 60) {
            try startNewTaskImpl(application: application, window: window)
        }
    }

    private func startNewTaskImpl(application: AXUIElement, window: AXUIElement) throws {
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
        // Lightweight cleanup: clear any residual folder chip left on a new chat composer.
        if let current = cache.window ?? GeminiAX.mainWindow(in: application),
           let remove = removeFolderButton(current) {
            _ = axPress(remove)
            _ = waitUntil(1.5, intervalUs: 20_000) {
                guard let win = GeminiAX.mainWindow(in: application) else { return false }
                return self.removeFolderButton(win) == nil || self.folderButton(win) != nil
            }
        }
    }
    func nextModelMenuItem(application: AXUIElement) -> AXUIElement? {
        guard let menuBar = axAttr(application, kAXMenuBarAttribute) else { return nil }
        let bar = menuBar as! AXUIElement
        return axFind(bar, maxDepth: 6, where: {
            GeminiUICatalog.isNextModelTitle(axString($0, kAXTitleAttribute))
        })
    }
    func selectModelIfNeeded(application: AXUIElement, window: AXUIElement, target: String) throws {
        try selectModelIfNeededImpl(application: application, window: window, target: target)
    }

    private func selectModelIfNeededImpl(application: AXUIElement, window: AXUIElement, target: String) throws {
        guard ModelCatalog.shouldDriveModelPicker(target) else { return }
        let now = CFAbsoluteTimeGetCurrent()
        let cacheAge = now - cache.cachedModelAt
        let cachedCurrent = cacheAge < 5 ? cache.cachedModelName : nil
        let plistCurrent = ModelCatalog.currentModelFromPlist()
        guard ModelCatalog.isKnownGeminiModel(target, currentModel: cachedCurrent ?? plistCurrent) else {
            return
        }
        // Read the actual UI label first. The plist flushes lazily after a manual model
        // switch, so it must never be the sole reason to skip a requested switch.
        let uiCurrent = readModelName(window: window)
        if let uiCurrent = RuntimeConfig.cleaned(uiCurrent) {
            cache.cachedModelName = uiCurrent
            cache.cachedModelAt = now
        }
        if ModelCatalog.shouldSkipModelSwitch(
            target: target,
            uiModel: uiCurrent,
            plistModel: plistCurrent,
            cachedModel: cachedCurrent,
            cachedAge: cacheAge
        ) {
            return
        }
        let initialSeen = ModelCatalog.resolvedCurrentModelForSwitch(
            uiModel: uiCurrent,
            plistModel: plistCurrent,
            cachedModel: cachedCurrent,
            cachedAge: cacheAge
        ) ?? ""
        guard axAttr(application, kAXMenuBarAttribute) != nil else {
            throw DriverError(message: "没有菜单栏，不能切换模型")
        }
        guard let next = nextModelMenuItem(application: application) else {
            throw DriverError(message: "菜单栏没有「下一个模型」")
        }
        var seen = initialSeen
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
            if ModelCatalog.modelMatches(seen, target) {
                cache.cachedModelName = seen
                cache.cachedModelAt = CFAbsoluteTimeGetCurrent()
                return
            }
            if seen == initialSeen { break }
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
}
