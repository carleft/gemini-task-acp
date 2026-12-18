import AppKit
import ApplicationServices
import Darwin
import Foundation

struct TurnObservation: Equatable {
    var thoughtText: String = ""
    var markdown: String
    var hasCopyResponse: Bool = false
    var stopVisible: Bool
    var byteSize: Int
    var approval: ApprovalRequest? = nil
    var waitingForInput: Bool = false
    /// The sample is still the assistant reply from before this prompt. Never `end_turn`.
    var blocksFinish: Bool = false
    var error: String?
}

struct SessionPreparationResult: Equatable {
    var availableModels: [String] = []
    var currentModel: String? = nil
}

protocol AgentDriver: AnyObject {
    var pollInterval: TimeInterval { get }
    var fastPollInterval: TimeInterval { get }
    func health() -> EnvironmentReport
    /// The model label currently shown in Gemini. Does not press Next Model.
    func currentModelName() -> String?
    /// Last live model list discovered from Gemini. Does not interact with UI.
    func availableModels() -> [String]
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String
    func observation(chatUUID: String) -> TurnObservation
    func waitForNextPoll(timeout: TimeInterval)
    func endObservation()
    func prepareNewTask(mountDir: String, model: String)
    /// Moves Gemini into working state (existing chat or New Chat + Task mode) and probes available models.
    func prepareSession(existingChatUUID: String, mountDir: String, model: String) -> SessionPreparationResult
    func resolveToolCard(allow: Bool) -> Bool
    func stopGeneration() -> Bool
    func stopConversation(chatUUID: String) -> Bool
    func focusConversation(chatUUID: String) throws
    func conversationTitle(chatUUID: String) -> String
    func renameConversation(chatUUID: String, title: String) -> Bool
    func renameFailure() -> String
}

extension AgentDriver {
    var fastPollInterval: TimeInterval { pollInterval }
    func availableModels() -> [String] { [] }
    func waitForNextPoll(timeout: TimeInterval) {
        if timeout > 0 {
            Thread.sleep(forTimeInterval: timeout)
        }
    }
    func endObservation() {}
    func prepareNewTask(mountDir: String, model: String) {
        _ = mountDir
        _ = model
    }
    func prepareSession(existingChatUUID: String, mountDir: String, model: String) -> SessionPreparationResult {
        if existingChatUUID.isEmpty {
            prepareNewTask(mountDir: mountDir, model: model)
        }
        return SessionPreparationResult(availableModels: availableModels(), currentModel: currentModelName())
    }
}

struct DriverError: Error, CustomStringConvertible {
    var message: String
    var description: String { message }
}

/// One AX operation at a time. Does not raise Gemini or launch it.
/// Codex-style model ids (`group/...`, `gpt...`) are not fed to Next Model:
/// they are provider ids, not labels in Gemini's picker.
/// When `cwd` has no authorized ancestor, the folder menu stays closed and the
/// first prompt still carries `[Working Directory: ...]`.
final class LiveGeminiAXDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.20
    let fastPollInterval: TimeInterval = 0.10
    private static let signInMessage = "Gemini.app 尚未登录。请先打开 Gemini 并登录，再重试。"
    private static let modelProbeTTL: TimeInterval = 5
    private let tailRowLimit = 4
    private let queue = DispatchQueue(label: "gemini-task-acp.ax")
    private let marker = DispatchSpecificKey<Bool>()
    private let chatStore = PersistentChatStore()
    private let eventMonitor = AXEventMonitor()
    private lazy var walWatcher = WALWatcher { [weak self] in
        self?.eventMonitor.signal()
    }
    private var baselines: [String: TurnBaseline] = [:]
    private var baselineRows: [String: AXUIElement] = [:]
    private var followUps: [String: FollowUpGate] = [:]
    private var submittedPrompts: [String: [String]] = [:]
    private var armedBaseline: TurnBaseline?
    private var armedBaselineRow: AXUIElement?
    private var renameError = ""
    private var lastObservedGeneration: UInt64 = 0
    private var cache = AXCache()

    private struct AXCache {
        var pid: pid_t = 0
        var application: AXUIElement?
        var window: AXUIElement?
        var contentContainer: AXUIElement?
        var sidebarContainer: AXUIElement?
        var messageScrollArea: AXUIElement?
        var verticalScrollBar: AXUIElement?
        var composer: AXUIElement?
        var composerContainer: AXUIElement?
        var stopButton: AXUIElement?
        var modelButton: AXUIElement?
        var cachedModelName: String?
        var cachedModelAt: TimeInterval = 0
        var cachedAvailableModels: [String] = []
        var cachedAvailableModelsAt: TimeInterval = 0
        var selectedChatUUID = ""
        var selectedSidebarButton: AXUIElement?
        var lastRowCount = -1
        var lastTailRows: [AXUIElement] = []
        var didInitialScroll = false
        var backupChecksRemaining = 0
        var warnedHidden = false
        var prewarmedAt: TimeInterval = 0
        var prewarmedMountDir = ""
        var prewarmedModel = ""
        var lastObserveLogAt: TimeInterval = 0

        mutating func clearWindowRefs() {
            window = nil
            contentContainer = nil
            sidebarContainer = nil
            messageScrollArea = nil
            verticalScrollBar = nil
            composer = nil
            composerContainer = nil
            stopButton = nil
            modelButton = nil
            selectedChatUUID = ""
            selectedSidebarButton = nil
            lastRowCount = -1
            lastTailRows = []
            didInitialScroll = false
            prewarmedAt = 0
        }

        mutating func clearConversationRefs() {
            messageScrollArea = nil
            verticalScrollBar = nil
            composer = nil
            composerContainer = nil
            stopButton = nil
            modelButton = nil
            cachedModelName = nil
            lastRowCount = -1
            lastTailRows = []
            didInitialScroll = false
            backupChecksRemaining = 2
            warnedHidden = false
            prewarmedAt = 0
        }
    }

    init() {
        queue.setSpecific(key: marker, value: true)
    }

    deinit {
        walWatcher.stop()
        eventMonitor.stop()
    }

    func health() -> EnvironmentReport {
        sync { healthImpl() }
    }

    func currentModelName() -> String? {
        sync {
            let now = CFAbsoluteTimeGetCurrent()
            if let cached = cache.cachedModelName, !cached.isEmpty, now - cache.cachedModelAt < 5 {
                return cached
            }
            guard AXIsProcessTrusted(), let app = GeminiAX.runningApplication() else { return nil }
            guard let (_, window) = cachedWindow(for: app) else { return nil }
            let name = readModelName(window: window)
            if let name, !name.isEmpty {
                cache.cachedModelName = name
                cache.cachedModelAt = now
            }
            return name
        }
    }

    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        try sync { try submitImpl(existingChatUUID: existingChatUUID, mountDir: mountDir, model: model, prompt: prompt) }
    }

    func observation(chatUUID: String) -> TurnObservation {
        sync { observationImpl(chatUUID: chatUUID) }
    }

    func waitForNextPoll(timeout: TimeInterval) {
        let seen = sync { lastObservedGeneration }
        eventMonitor.wait(after: seen, timeout: timeout, coalesce: 0.025)
    }

    func endObservation() {
        sync {
            cache.stopButton = nil
            cache.warnedHidden = false
            eventMonitor.detach()
        }
    }

    func availableModels() -> [String] {
        sync { cache.cachedAvailableModels }
    }

    func prepareNewTask(mountDir: String, model: String) {
        _ = prepareSession(existingChatUUID: "", mountDir: mountDir, model: model)
    }

    func prepareSession(existingChatUUID: String, mountDir: String, model: String) -> SessionPreparationResult {
        sync {
            prepareSessionImpl(existingChatUUID: existingChatUUID, mountDir: mountDir, model: model)
        }
    }

    func resolveToolCard(allow: Bool) -> Bool {
        sync { resolveToolImpl(allow: allow) }
    }

    func stopGeneration() -> Bool {
        eventMonitor.signal()
        return sync { stopImpl() }
    }

    func stopConversation(chatUUID: String) -> Bool {
        eventMonitor.signal()
        return sync {
            if !chatUUID.isEmpty {
                _ = try? focusImpl(chatUUID)
            }
            return stopImpl()
        }
    }

    func focusConversation(chatUUID: String) throws {
        try sync { try focusImpl(chatUUID) }
    }

    func conversationTitle(chatUUID: String) -> String {
        sync { conversationTitleImpl(chatUUID) }
    }

    func renameConversation(chatUUID: String, title: String) -> Bool {
        sync { renameImpl(chatUUID: chatUUID, title: title) }
    }

    func renameFailure() -> String {
        sync { renameError }
    }

    private func sync<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: marker) == true {
            return try body()
        }
        return try queue.sync(execute: body)
    }

    private func healthImpl() -> EnvironmentReport {
        let location = AccountResolver.resolveStore()
        var report = EnvironmentReport()
        report.accessibilityTrusted = AXIsProcessTrusted()
        report.geminiInstalled = FileManager.default.fileExists(atPath: GeminiAX.appPath)
        report.screenLocked = isScreenLocked()
        report.displayAsleep = isDisplayAsleep()
        report.alias = location.alias
        report.aliasSource = location.aliasSource
        report.storePath = location.path
        report.connectedFolders = FolderAuthResolver.connectedFolders()
        if !report.accessibilityTrusted {
            report.notes.append("辅助功能未授权，AX 读写会失败。")
        }
        if !report.geminiInstalled {
            report.notes.append("没有找到 /Applications/Gemini.app。\(Product.name) 不会启动它。")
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

    private func readableStore(_ path: String, into report: inout EnvironmentReport) -> Bool {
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

    private func submitImpl(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        let startedAt = CFAbsoluteTimeGetCurrent()
        log("submit begin existing=\(existingChatUUID.isEmpty ? "new" : existingChatUUID) mount=\(mountDir)")
        let context = try requireApp()
        if signInScreenVisible(application: context.application, window: context.window) {
            throw DriverError(message: Self.signInMessage)
        }
        walWatcher.watch(storePath: chatStore.currentPath())

        if existingChatUUID.isEmpty {
            let beforeStore = snapshotStoreBeforeNewChat()
            let tNewTaskStart = CFAbsoluteTimeGetCurrent()
            let reusedPrewarm = isPrewarmReusable(window: context.window)
            if reusedPrewarm {
                log("reusing prewarmed blank task")
                cache.prewarmedAt = 0
                try ensureTaskFolderMatch(window: context.window, mountDir: mountDir)
            } else {
                try startNewTask(application: context.application, window: context.window, mountDir: mountDir)
            }
            let newTaskMs = Int(((CFAbsoluteTimeGetCurrent() - tNewTaskStart) * 1000).rounded())
            log("new task ready (\(newTaskMs)ms prewarm=\(reusedPrewarm))")

            let tFolderStart = CFAbsoluteTimeGetCurrent()
            if !mountDir.isEmpty {
                let window = try refreshedWindow(context.app, context.application)
                if canReuseFolderChip(window, mountDir: mountDir) {
                    log("folder chip already present")
                } else if folderButton(window) == nil {
                    // The directory is already authorized. If this Gemini build has no folder
                    // button on the new-task composer, keep going with the working-directory line.
                    log("no folder button; sending with working directory only")
                } else {
                    log("connecting folder")
                    try connectFolder(app: context.app, application: context.application, mountDir: mountDir)
                    log("folder connected")
                }
            }
            let folderMs = Int(((CFAbsoluteTimeGetCurrent() - tFolderStart) * 1000).rounded())

            let tModelStart = CFAbsoluteTimeGetCurrent()
            let window = try refreshedWindow(context.app, context.application)
            try selectModelIfNeeded(application: context.application, window: window, target: model)
            let modelMs = Int(((CFAbsoluteTimeGetCurrent() - tModelStart) * 1000).rounded())

            // Brand new task starts empty — no need to scroll or snapshot prior rows.
            armedBaseline = .empty
            armedBaselineRow = nil

            let tSendStart = CFAbsoluteTimeGetCurrent()
            log("sending prompt")
            try writeAndSend(app: context.app, application: context.application, prompt: prompt)
            let sendMs = Int(((CFAbsoluteTimeGetCurrent() - tSendStart) * 1000).rounded())

            let tUUIDStart = CFAbsoluteTimeGetCurrent()
            log("prompt sent, waiting for chat id")
            let captured = try captureChatUUID(
                beforeRowID: beforeStore.maxRowID,
                beforeIDs: beforeStore.recentIDs,
                previousLatest: beforeStore.latestUUID,
                previousCount: beforeStore.latestCount
            )
            let uuidMs = Int(((CFAbsoluteTimeGetCurrent() - tUUIDStart) * 1000).rounded())
            commitBaseline(chatUUID: captured)
            recordSubmittedPrompt(prompt, chatUUID: captured)
            cache.clearConversationRefs()
            cache.selectedChatUUID = captured
            cache.selectedSidebarButton = nil
            let totalMs = Int(((CFAbsoluteTimeGetCurrent() - startedAt) * 1000).rounded())
            log("captured \(captured) timing total=\(totalMs)ms newTask=\(newTaskMs)ms folder=\(folderMs)ms model=\(modelMs)ms send=\(sendMs)ms uuid=\(uuidMs)ms")
            return captured
        }

        let tFocusStart = CFAbsoluteTimeGetCurrent()
        try focusImpl(existingChatUUID)
        let focusMs = Int(((CFAbsoluteTimeGetCurrent() - tFocusStart) * 1000).rounded())
        let focused = try refreshedWindow(context.app, context.application)
        let tModelStart = CFAbsoluteTimeGetCurrent()
        try selectModelIfNeeded(application: context.application, window: focused, target: model)
        let modelMs = Int(((CFAbsoluteTimeGetCurrent() - tModelStart) * 1000).rounded())
        let tBaseStart = CFAbsoluteTimeGetCurrent()
        armBaseline(app: context.app, application: context.application, chatUUID: existingChatUUID)
        let baseMs = Int(((CFAbsoluteTimeGetCurrent() - tBaseStart) * 1000).rounded())
        let tSendStart = CFAbsoluteTimeGetCurrent()
        try writeAndSend(app: context.app, application: context.application, prompt: prompt)
        let sendMs = Int(((CFAbsoluteTimeGetCurrent() - tSendStart) * 1000).rounded())
        commitBaseline(chatUUID: existingChatUUID)
        recordSubmittedPrompt(prompt, chatUUID: existingChatUUID)
        cache.backupChecksRemaining = 2
        cache.didInitialScroll = false
        let totalMs = Int(((CFAbsoluteTimeGetCurrent() - startedAt) * 1000).rounded())
        log("followup sent timing total=\(totalMs)ms focus=\(focusMs)ms model=\(modelMs)ms baseline=\(baseMs)ms send=\(sendMs)ms")
        return existingChatUUID
    }

    private func cachedPreparation() -> SessionPreparationResult {
        SessionPreparationResult(
            availableModels: cache.cachedAvailableModels,
            currentModel: cache.cachedModelName
        )
    }

    private func prepareSessionImpl(existingChatUUID: String, mountDir: String, model: String) -> SessionPreparationResult {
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
        var switched = false
        var activeWindow = window
        let mode: String
        do {
            if !existingChatUUID.isEmpty {
                mode = "existing:\(existingChatUUID)"
                try focusImpl(existingChatUUID)
                switched = true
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
                    try startNewTask(application: application, window: window, mountDir: mountDir)
                    switched = true
                }
                cache.prewarmedAt = CFAbsoluteTimeGetCurrent()
                cache.prewarmedMountDir = mountDir
                cache.prewarmedModel = model
                activeWindow = cache.window ?? GeminiAX.mainWindow(in: application) ?? window
            }
        } catch {
            if existingChatUUID.isEmpty {
                cache.prewarmedAt = 0
            }
            log("prepare skipped mode=\(mode) error=\(error)")
            return cachedPreparation()
        }
        let result = probeModelsImpl(
            application: application,
            window: activeWindow,
            preferredModel: model,
            forceProbe: switched
        )
        let ms = Int(((CFAbsoluteTimeGetCurrent() - t0) * 1000).rounded())
        log("prepare ready (\(ms)ms mode=\(mode) mount=\(mountDir) models=\(result.availableModels) current=\(result.currentModel ?? "-"))")
        return result
    }

    private func isPrewarmReusable(window: AXUIElement) -> Bool {
        guard cache.prewarmedAt > 0, CFAbsoluteTimeGetCurrent() - cache.prewarmedAt < 30 else { return false }
        let content = cachedContentContainer(in: window)
        let snap = MessageExtractor.liveTailSnapshot(in: window, content: content, tailLimit: 1, checkStop: false)
        guard snap.snapshot.rowCount == 0 else { return false }
        return inTaskMode(window)
    }

    private func ensureTaskFolderMatch(window: AXUIElement, mountDir: String) throws {
        if !mountDir.isEmpty && canReuseFolderChip(window, mountDir: mountDir) { return }
        if let remove = removeFolderButton(window) {
            _ = axPress(remove)
            _ = waitUntil(1.5, intervalUs: 20_000) {
                self.folderButton(window) != nil
            }
        }
    }

    private func observationImpl(chatUUID: String) -> TurnObservation {
        let obsStart = CFAbsoluteTimeGetCurrent()
        lastObservedGeneration = eventMonitor.currentGeneration()
        guard AXIsProcessTrusted(), let app = GeminiAX.runningApplication() else {
            return TurnObservation(markdown: "", stopVisible: false, byteSize: 0, error: "Gemini 不可用")
        }
        guard var (application, visible) = cachedWindow(for: app) else {
            return TurnObservation(markdown: "", stopVisible: false, byteSize: 0, error: "没有主窗口")
        }
        if (app.isHidden || axBool(visible, kAXMinimizedAttribute) == true) && !cache.warnedHidden {
            cache.warnedHidden = true
            log("warning: Gemini window is hidden or minimized; AX updates may stall")
        }
        if !chatUUID.isEmpty && !isSelectedChat(chatUUID, in: visible) {
            _ = try? focusImpl(chatUUID)
            guard let refreshed = cachedWindow(for: app) else {
                return TurnObservation(markdown: "", stopVisible: false, byteSize: 0, error: "没有主窗口")
            }
            application = refreshed.application
            visible = refreshed.window
        }
        let content = cachedContentContainer(in: visible)
        if cache.backupChecksRemaining > 0 {
            cache.backupChecksRemaining -= 1
            _ = dismissBackupFast(in: content)
        }
        if !cache.didInitialScroll {
            if scrollContentToBottomFast(window: visible, content: content) {
                usleep(40_000)
            }
            cache.didInitialScroll = true
        }

        let ignoredPrompts = submittedPrompts[chatUUID] ?? []
        var live = MessageExtractor.liveTailSnapshot(
            in: visible,
            content: content,
            tailLimit: tailRowLimit,
            checkStop: false,
            ignoredPrompts: ignoredPrompts
        )
        if cache.lastRowCount >= 0 && live.snapshot.rowCount != cache.lastRowCount {
            if scrollContentToBottomFast(window: visible, content: content) {
                usleep(40_000)
                live = MessageExtractor.liveTailSnapshot(
                    in: visible,
                    content: content,
                    tailLimit: tailRowLimit,
                    checkStop: false,
                    ignoredPrompts: ignoredPrompts
                )
            }
        }
        cache.lastRowCount = live.snapshot.rowCount
        cache.lastTailRows = live.tailRowElements

        let snap = live.snapshot
        let stopElement = findStopFast(in: visible, content: content)
        let stopVisible = stopElement != nil
        let meta = assistantMeta(chatUUID)
        let baseline = baselines[chatUUID] ?? .empty
        let baselineRow = baselineRows[chatUUID]
        let isNewRow: Bool = {
            guard let latest = live.latestRowElement, let prior = baselineRow else { return false }
            return !axSame(latest, prior)
        }()
        var gate = followUps[chatUUID] ?? FollowUpGate()
        let view = gate.observe(baseline: baseline, sample: FollowUpSample(
            answerText: snap.turn.answerText,
            thoughtText: snap.turn.thoughtText,
            rowCount: snap.rowCount,
            assistantIndex: meta.index,
            assistantByteSize: meta.byteSize,
            stopVisible: stopVisible,
            hasCopyResponse: snap.turn.hasCopyResponse,
            copyRowCount: snap.copyRowCount,
            isNewRow: isNewRow
        ))
        if !chatUUID.isEmpty {
            followUps[chatUUID] = gate
        }
        let approval = snap.approval ?? findSheetToolCard(in: visible)?.request

        let scrollArea = cachedScrollBar(in: visible, content: content).area
        eventMonitor.updateTargets(
            pid: app.processIdentifier,
            application: application,
            window: visible,
            scrollArea: scrollArea,
            stopButton: stopElement
        )

        let obsMs = Int(((CFAbsoluteTimeGetCurrent() - obsStart) * 1000).rounded())
        let now = CFAbsoluteTimeGetCurrent()
        if now - cache.lastObserveLogAt >= 2 {
            cache.lastObserveLogAt = now
            log("observe ms=\(obsMs) rows=\(snap.rowCount) parsed=\(live.parsedRowCount) stop=\(stopVisible) copy=\(snap.turn.hasCopyResponse)")
        }

        return TurnObservation(
            thoughtText: view.thoughtText,
            markdown: view.markdown,
            hasCopyResponse: snap.turn.hasCopyResponse,
            stopVisible: stopVisible,
            byteSize: meta.byteSize,
            approval: approval,
            waitingForInput: snap.turn.waitingForInput,
            blocksFinish: view.blocksFinish,
            error: nil
        )
    }

    /// Scroll the message list to the tail, then record the last assistant reply and the store cursor.
    private func armBaseline(app: NSRunningApplication, application: AXUIElement, chatUUID: String) {
        guard let (_, window) = cachedWindow(for: app) else {
            armedBaseline = .empty
            armedBaselineRow = nil
            return
        }
        let content = cachedContentContainer(in: window)
        if scrollContentToBottomFast(window: window, content: content) {
            usleep(40_000)
        }
        let live = MessageExtractor.liveTailSnapshot(
            in: window,
            content: content,
            tailLimit: tailRowLimit,
            checkStop: false,
            ignoredPrompts: submittedPrompts[chatUUID] ?? []
        )
        let snap = live.snapshot
        let meta = assistantMeta(chatUUID)
        let baseline = TurnBaseline(
            answerText: snap.turn.answerText,
            thoughtText: snap.turn.thoughtText,
            rowCount: snap.rowCount,
            assistantIndex: meta.index,
            assistantByteSize: meta.byteSize,
            copyRowCount: snap.copyRowCount
        )
        armedBaseline = baseline
        armedBaselineRow = live.latestRowElement
        cache.lastRowCount = snap.rowCount
        log("baseline rows=\(baseline.rowCount) copy=\(baseline.copyRowCount) answer=\(baseline.answerText.count) index=\(baseline.assistantIndex) bytes=\(baseline.assistantByteSize)")
    }

    private func recordSubmittedPrompt(_ prompt: String, chatUUID: String) {
        guard !chatUUID.isEmpty else { return }
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var list = submittedPrompts[chatUUID] ?? []
        if list.last != trimmed {
            list.append(trimmed)
            if list.count > 16 {
                list.removeFirst(list.count - 16)
            }
            submittedPrompts[chatUUID] = list
        }
    }

    private func commitBaseline(chatUUID: String) {
        baselines[chatUUID] = armedBaseline ?? .empty
        if let row = armedBaselineRow {
            baselineRows[chatUUID] = row
        } else {
            baselineRows.removeValue(forKey: chatUUID)
        }
        followUps[chatUUID] = FollowUpGate()
        armedBaseline = nil
        armedBaselineRow = nil
    }

    /// The message list is the tall scroll area in the content pane. `1.0` loads the newest rows.
    private func scrollContentToBottomFast(window: AXUIElement, content: AXUIElement) -> Bool {
        guard let bar = cachedScrollBar(in: window, content: content).bar else { return false }
        guard MessageExtractor.contentNeedsTailScroll(axDouble(bar, kAXValueAttribute)) else { return false }
        return axSet(bar, kAXValueAttribute, NSNumber(value: 1.0) as CFTypeRef) == .success
    }

    private func resolveToolImpl(allow: Bool) -> Bool {
        guard let app = GeminiAX.runningApplication() else { return false }
        guard let (application, window) = cachedWindow(for: app) else { return false }
        let card = findSheetToolCard(in: window)
            ?? findToolCard(inRows: cache.lastTailRows)
            ?? findToolCard(in: window)
        guard let card else { return false }
        let button = allow ? card.allow : card.deny
        guard let button else { return false }
        guard axPress(button) == .success else { return false }
        pressDecisionSheet(application: application, allow: allow)
        return true
    }

    /// A folder Allow can open a second AXSheet. Apply the same decision when that sheet shows up.
    private func pressDecisionSheet(application: AXUIElement, allow: Bool) {
        let deadline = Date().addingTimeInterval(1.0)
        var quiet = 0
        while Date() < deadline && quiet < 8 {
            guard let window = GeminiAX.mainWindow(in: application),
                  let sheet = axFind(window, maxDepth: 5, where: { axString($0, kAXRoleAttribute) == "AXSheet" }) else {
                quiet += 1
                usleep(50_000)
                continue
            }
            guard let button = axFind(sheet, maxDepth: 6, where: { element in
                guard axString(element, kAXRoleAttribute) == "AXButton" else { return false }
                let id = axString(element, "AXIdentifier")
                let title = axString(element, kAXTitleAttribute)
                let description = axString(element, kAXDescriptionAttribute)
                return allow
                    ? ToolConfirmation.isAllow(id: id, title: title, description: description)
                    : ToolConfirmation.isDeny(id: id, title: title, description: description)
            }) else { return }
            _ = axPress(button)
            return
        }
    }

    private func stopImpl() -> Bool {
        guard let app = GeminiAX.runningApplication() else { return false }
        guard let (_, window) = cachedWindow(for: app) else { return true }
        let content = cachedContentContainer(in: window)
        guard let button = findStopFast(in: window, content: content) else { return true }
        guard axPress(button) == .success else { return false }
        cache.stopButton = nil
        return waitUntil(3, intervalUs: 25_000) {
            guard let (_, current) = cachedWindow(for: app) else { return false }
            let pane = cachedContentContainer(in: current)
            return findStopFast(in: current, content: pane) == nil
        }
    }

    private func focusImpl(_ chatUUID: String) throws {
        let context = try requireApp()
        let search = findConversation(chatUUID, application: context.application)
        defer { restoreScroll(application: context.application, search: search) }
        guard let item = search.item else {
            throw DriverError(message: "侧栏没有会话 \(chatUUID)")
        }
        _ = axPress(item)
        cache.clearConversationRefs()
        cache.selectedChatUUID = chatUUID
        cache.selectedSidebarButton = item
    }

    private func conversationTitleImpl(_ chatUUID: String) -> String {
        guard !chatUUID.isEmpty, let app = GeminiAX.runningApplication() else { return "" }
        let application = GeminiAX.applicationElement(pid: app.processIdentifier)
        let search = findConversation(chatUUID, application: application)
        defer { restoreScroll(application: application, search: search) }
        guard let button = search.item else { return "" }
        return sidebarLabel(button)
    }

    private func renameImpl(chatUUID: String, title: String) -> Bool {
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
            renameError = "写入标题失败"
            return false
        }
        usleep(120_000)
        if confirmRename(field) { return true }
        renameError = "确认重命名失败"
        return false
    }

    private struct AppContext {
        var app: NSRunningApplication
        var application: AXUIElement
        var window: AXUIElement
    }

    private func requireApp() throws -> AppContext {
        guard AXIsProcessTrusted() else { throw DriverError(message: "没有辅助功能权限") }
        if isScreenLocked() || isDisplayAsleep() {
            throw DriverError(message: windowUnavailableReason() ?? "窗口不可用")
        }
        guard let app = GeminiAX.runningApplication() else {
            throw DriverError(message: "Gemini.app 没有在运行")
        }
        guard let (application, window) = cachedWindow(for: app) else {
            let application = cache.application ?? GeminiAX.applicationElement(pid: app.processIdentifier)
            if anySignInWindow(in: application) {
                throw DriverError(message: Self.signInMessage)
            }
            throw DriverError(message: windowUnavailableReason() ?? "没有 Gemini 主窗口")
        }
        return AppContext(app: app, application: application, window: window)
    }

    private func refreshedWindow(_ app: NSRunningApplication, _ application: AXUIElement) throws -> AXUIElement {
        if let (_, window) = cachedWindow(for: app) {
            return window
        }
        guard let window = GeminiAX.mainWindow(in: application) else {
            cache.clearWindowRefs()
            throw DriverError(message: "主窗口在操作过程中消失了")
        }
        updateCachedWindow(window)
        return window
    }

    private func updateCachedWindow(_ current: AXUIElement) {
        if let existing = cache.window, !axSame(existing, current) {
            cache.clearWindowRefs()
        }
        cache.window = current
    }

    private func cachedWindow(for app: NSRunningApplication) -> (application: AXUIElement, window: AXUIElement)? {
        let pid = app.processIdentifier
        if cache.pid != pid {
            cache = AXCache()
            cache.pid = pid
            cache.application = GeminiAX.applicationElement(pid: pid)
        }
        let application = cache.application ?? GeminiAX.applicationElement(pid: pid)
        cache.application = application
        if let existing = cache.window, axIsValid(existing) {
            return (application, existing)
        }
        cache.clearWindowRefs()
        guard let fresh = GeminiAX.mainWindow(in: application) else { return nil }
        cache.window = fresh
        return (application, fresh)
    }

    private func cachedContentContainer(in window: AXUIElement) -> AXUIElement {
        if let cached = cache.contentContainer, axIsValid(cached) {
            return cached
        }
        if let found = GeminiAX.contentContainer(in: window) {
            cache.contentContainer = found
            return found
        }
        return window
    }

    private func cachedSidebarContainer(in window: AXUIElement) -> AXUIElement? {
        if let cached = cache.sidebarContainer, axIsValid(cached) {
            return cached
        }
        let found = GeminiAX.sidebarContainer(in: window)
        cache.sidebarContainer = found
        return found
    }

    private func cachedScrollBar(in window: AXUIElement, content: AXUIElement) -> (area: AXUIElement?, bar: AXUIElement?) {
        if let area = cache.messageScrollArea, let bar = cache.verticalScrollBar,
           axIsValid(area), axIsValid(bar) {
            return (area, bar)
        }
        var areas: [AXUIElement] = []
        axFindAll(content, maxDepth: 8, where: { axString($0, kAXRoleAttribute) == "AXScrollArea" }, into: &areas)
        guard let area = areas.max(by: { (axFrame($0)?.height ?? 0) < (axFrame($1)?.height ?? 0) }),
              (axFrame(area)?.height ?? 0) >= 120 else {
            cache.messageScrollArea = nil
            cache.verticalScrollBar = nil
            return (nil, nil)
        }
        let bar: AXUIElement?
        if let value = axAttr(area, kAXVerticalScrollBarAttribute) {
            bar = (value as! AXUIElement)
        } else {
            bar = axFind(area, maxDepth: 3, where: {
                axString($0, kAXRoleAttribute) == "AXScrollBar"
                    && axString($0, kAXOrientationAttribute) == "AXVerticalOrientation"
            })
        }
        cache.messageScrollArea = area
        cache.verticalScrollBar = bar
        return (area, bar)
    }

    private func cachedComposer(in window: AXUIElement) -> AXUIElement? {
        if let existing = cache.composer, axIsValid(existing) {
            return existing
        }
        let content = cachedContentContainer(in: window)
        var found = GeminiAX.composer(in: content)
        if found == nil && !axSame(content, window) {
            found = GeminiAX.composer(in: window)
        }
        guard let found else {
            cache.composer = nil
            cache.composerContainer = nil
            return nil
        }
        cache.composer = found
        cache.composerContainer = composerParentContainer(from: found)
        return found
    }

    private func composerParentContainer(from composer: AXUIElement) -> AXUIElement? {
        var current: AXUIElement? = composer
        var best: AXUIElement? = composer
        for _ in 0..<4 {
            guard let parent = current.flatMap(axParent) else { break }
            let role = axString(parent, kAXRoleAttribute)
            if role == "AXWindow" || role == "AXSplitGroup" || role == "AXScrollArea" { break }
            best = parent
            current = parent
        }
        return best
    }

    private func signInScreenVisible(application: AXUIElement, window: AXUIElement) -> Bool {
        if cachedComposer(in: window) != nil { return false }
        if isSignInWindow(window, composerChecked: true) { return true }
        let windows = axAttr(application, kAXWindowsAttribute) as? [AXUIElement] ?? []
        return windows.contains { !axSame($0, window) && isSignInWindow($0, composerChecked: false) }
    }

    private func anySignInWindow(in application: AXUIElement) -> Bool {
        let windows = axAttr(application, kAXWindowsAttribute) as? [AXUIElement] ?? []
        return windows.contains { isSignInWindow($0, composerChecked: false) }
    }

    private func isSignInWindow(_ window: AXUIElement, composerChecked: Bool) -> Bool {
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

    private func isSelectedChat(_ chatUUID: String, in window: AXUIElement) -> Bool {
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

    private struct StoreSnapshot {
        var maxRowID: Int64
        var recentIDs: Set<String>
        var latestUUID: String?
        var latestCount: Int
    }

    private func snapshotStoreBeforeNewChat() -> StoreSnapshot {
        let result: StoreSnapshot? = try? chatStore.withReader { reader in
            let maxID = (try? reader.maxChatRowID()) ?? 0
            let recent = Set(((try? reader.recentChats(limit: 200)) ?? []).map(\.chatUUID))
            let latest = try? reader.latestChatUUID()
            let count = latest.flatMap { id in try? reader.messageCount(chatUUID: id) } ?? 0
            return StoreSnapshot(maxRowID: maxID, recentIDs: recent, latestUUID: latest, latestCount: count)
        }
        return result ?? StoreSnapshot(maxRowID: 0, recentIDs: [], latestUUID: nil, latestCount: 0)
    }

    private func assistantMeta(_ chatUUID: String) -> (index: Int, byteSize: Int) {
        guard !chatUUID.isEmpty else { return (0, 0) }
        let meta: (Int, Int)? = try? chatStore.withReader { reader in
            guard let assistant = try reader.latestTurns(chatUUID: chatUUID).assistant else {
                return (0, 0)
            }
            return (assistant.index, assistant.byteSize)
        }
        return meta ?? (0, 0)
    }

    private func captureChatUUID(
        beforeRowID: Int64,
        beforeIDs: Set<String>,
        previousLatest: String?,
        previousCount: Int
    ) throws -> String {
        let startedAt = CFAbsoluteTimeGetCurrent()
        let deadline = startedAt + 8
        var lastSidebarCheck = startedAt
        while CFAbsoluteTimeGetCurrent() < deadline {
            let gen = eventMonitor.currentGeneration()
            if beforeRowID > 0,
               let fresh: String = (try? chatStore.withReader { try $0.latestChatUUID(afterRowID: beforeRowID) }) ?? nil,
               !fresh.isEmpty {
                return fresh
            }
            if let latest: String = (try? chatStore.withReader { try $0.latestChatUUID() }) ?? nil,
               !latest.isEmpty,
               !beforeIDs.contains(latest) {
                return latest
            }
            let now = CFAbsoluteTimeGetCurrent()
            if now - startedAt >= 0.45 && now - lastSidebarCheck >= 0.25 {
                lastSidebarCheck = now
                if let app = GeminiAX.runningApplication(), let (_, window) = cachedWindow(for: app) {
                    let sidebar = cachedSidebarContainer(in: window)
                    for identifier in sidebarConversationIDs(in: window, sidebar: sidebar) where !beforeIDs.contains(identifier) {
                        let matched: Bool = (try? chatStore.withReader { reader in
                            let rows = try reader.chats(matching: identifier)
                            return rows.contains(where: { $0.chatUUID == identifier })
                        }) ?? false
                        if matched { return identifier }
                    }
                }
            }
            let remaining = deadline - CFAbsoluteTimeGetCurrent()
            if remaining <= 0 { break }
            eventMonitor.wait(after: gen, timeout: min(0.05, remaining), coalesce: 0.005)
        }
        if let previousLatest {
            let count: Int = (try? chatStore.withReader { try $0.messageCount(chatUUID: previousLatest) }) ?? 0
            if count > previousCount {
                return previousLatest
            }
        }
        throw DriverError(message: "发送后没有看到新的 ZCHATUUID。为避免重复发送，没有再点一次发送。")
    }

    private func startNewTask(application: AXUIElement, window: AXUIElement, mountDir: String) throws {
        if signInScreenVisible(application: application, window: window) {
            throw DriverError(message: Self.signInMessage)
        }
        var triggered = false
        if let menuBar = axAttr(application, kAXMenuBarAttribute) {
            let bar = menuBar as! AXUIElement
            let titles: Set<String> = ["发起新对话", "New Chat", "New chat"]
            if let item = axFind(bar, maxDepth: 4, where: { titles.contains(axString($0, kAXTitleAttribute)) }),
               axPress(item) == .success {
                triggered = true
            }
        }
        if !triggered {
            if let button = axFind(window, maxDepth: 12, where: { element in
                guard axString(element, kAXRoleAttribute) == "AXButton" else { return false }
                let description = axString(element, kAXDescriptionAttribute)
                return description == "发起新对话" || description == "New chat" || description == "New Chat"
            }), axPress(button) == .success {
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

    private func canReuseFolderChip(_ window: AXUIElement, mountDir: String) -> Bool {
        guard Self.isUniqueAuthorizedMount(mountDir, folders: FolderAuthResolver.connectedFolders()) else {
            return false
        }
        return folderChipPresent(window, mountDir: mountDir)
    }

    private func inTaskMode(_ window: AXUIElement) -> Bool {
        if folderButton(window) != nil || removeFolderButton(window) != nil { return true }
        if let composer = cachedComposer(in: window) {
            let description = axString(composer, kAXDescriptionAttribute).lowercased()
            if description.contains("分配任务") || description.contains("assign") || description.contains("task") {
                return true
            }
        }
        return false
    }

    private func folderButton(_ window: AXUIElement) -> AXUIElement? {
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
    private func isFolderButton(_ element: AXUIElement) -> Bool {
        guard axString(element, kAXRoleAttribute) == "AXButton" else { return false }
        let identifier = axString(element, "AXIdentifier")
        if identifier == "ConnectedFolderNSMenu" || identifier.contains("ConnectedFolder") {
            return true
        }
        let description = axString(element, kAXDescriptionAttribute)
        return description == "文件夹" || description == "Folders" || description == "Folder"
    }

    private func removeFolderButton(_ window: AXUIElement) -> AXUIElement? {
        let root = cache.composerContainer.flatMap { axIsValid($0) ? $0 : nil } ?? cachedContentContainer(in: window)
        return axFind(root, maxDepth: 12, where: { element in
            guard axString(element, kAXRoleAttribute) == "AXButton" else { return false }
            let help = axString(element, kAXHelpAttribute)
            let description = axString(element, kAXDescriptionAttribute)
            return help == "移除此选择" || help == "Remove this selection" || (description == "移除" && help.contains("选择"))
        })
    }

    private func folderChipPresent(_ window: AXUIElement, mountDir: String) -> Bool {
        let name = URL(fileURLWithPath: mountDir).lastPathComponent
        guard !name.isEmpty else { return false }
        let root = cache.composerContainer.flatMap { axIsValid($0) ? $0 : nil } ?? cachedContentContainer(in: window)
        return axFind(root, maxDepth: 12, where: { element in
            guard axString(element, kAXRoleAttribute) == "AXButton" else { return false }
            return axString(element, kAXDescriptionAttribute) == name && axString(element, kAXHelpAttribute) == name
        }) != nil
    }

    private struct DesktopSnapshot {
        var geminiState: String
        var previousApp: NSRunningApplication?
        var previousFocus: AXUIElement?
    }

    private func captureDesktop(app: NSRunningApplication, window: AXUIElement) -> DesktopSnapshot {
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

    private func restoreDesktop(_ snapshot: DesktopSnapshot, app: NSRunningApplication, application: AXUIElement) {
        if snapshot.geminiState == "minimized", let window = GeminiAX.mainWindow(in: application) {
            _ = axSet(window, kAXMinimizedAttribute, kCFBooleanTrue)
        } else if snapshot.geminiState == "hidden" {
            _ = axSet(application, kAXHiddenAttribute, kCFBooleanTrue)
        }
        if let prevApp = snapshot.previousApp,
           prevApp.bundleIdentifier != GeminiAX.bundleID,
           prevApp.processIdentifier != app.processIdentifier,
           !prevApp.isTerminated {
            _ = prevApp.activate()
            if let focus = snapshot.previousFocus {
                _ = axSet(focus, kAXFocusedAttribute, kCFBooleanTrue)
            }
        }
    }

    private func quickString(_ element: AXUIElement, _ name: String) -> String {
        AXUIElementSetMessagingTimeout(element, 0.3)
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return "" }
        return value as? String ?? ""
    }

    private func collectQuickMenus(_ element: AXUIElement, depth: Int, into menus: inout [AXUIElement]) {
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

    private func menuItemPath(_ item: AXUIElement) -> String {
        for name in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] {
            let text = quickString(item, name).trimmingCharacters(in: .whitespacesAndNewlines)
            if text.hasPrefix("/") || text.hasPrefix("~") { return text }
        }
        return ""
    }

    private func collectQuickItems(_ element: AXUIElement, depth: Int, into items: inout [AXUIElement]) {
        if depth > 6 { return }
        if quickString(element, kAXRoleAttribute) == "AXMenuItem" {
            items.append(element)
        }
        for child in axChildren(element) {
            collectQuickItems(child, depth: depth + 1, into: &items)
        }
    }

    private func connectFolder(app: NSRunningApplication, application: AXUIElement, mountDir: String) throws {
        let window = try refreshedWindow(app, application)
        guard let button = folderButton(window) else {
            throw DriverError(message: "任务模式里没有「文件夹」按钮")
        }
        let snapshot = captureDesktop(app: app, window: window)
        defer { restoreDesktop(snapshot, app: app, application: application) }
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
        log("folder menu appeared=\(appeared) menus=\(sawMenus)")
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
            log("folder menu items \(items.count): \(sample)")
            _ = axCancel(menu)
            _ = finished.wait(timeout: .now() + 3)
            throw DriverError(message: "文件夹菜单里没有 \(mountDir)")
        }
        guard axPress(match) == .success else {
            _ = finished.wait(timeout: .now() + 3)
            throw DriverError(message: "点选文件夹菜单失败")
        }
        _ = finished.wait(timeout: .now() + 3)
        _ = acceptFolderSheet(application: application, folderName: URL(fileURLWithPath: mountDir).lastPathComponent)
    }

    private func acceptFolderSheet(application: AXUIElement, folderName: String) -> Bool {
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

    private func shouldDriveModelPicker(_ model: String) -> Bool {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return false }
        let folded = trimmed.lowercased()
        if folded.contains("/") || folded.hasPrefix("group") || folded.hasPrefix("gpt")
            || folded.hasPrefix("codex") || folded.hasPrefix("claude") {
            return false
        }
        return true
    }

    private func nextModelMenuItem(application: AXUIElement) -> AXUIElement? {
        guard let menuBar = axAttr(application, kAXMenuBarAttribute) else { return nil }
        let bar = menuBar as! AXUIElement
        return axFind(bar, maxDepth: 6, where: {
            let title = axString($0, kAXTitleAttribute)
            return title == "下一个模型" || title == "Next Model"
        })
    }

    private func probeModelsImpl(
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
            guard axPress(next) == .success else { break }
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

    private func selectModelIfNeeded(application: AXUIElement, window: AXUIElement, target: String) throws {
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
            _ = axPress(next)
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

    private static let modelLabelAttributes: CFArray = [
        kAXDescriptionAttribute,
        kAXTitleAttribute,
        kAXValueAttribute,
    ] as CFArray

    private func readModelName(window: AXUIElement) -> String? {
        guard let button = modelButton(window) else { return nil }
        let values = axCopyMultiple(button, attributes: Self.modelLabelAttributes)
        let raw = [
            values?[0] as? String ?? "",
            values?[1] as? String ?? "",
            values?[2] as? String ?? "",
        ].first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? ""
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        let suffixes = ["，选择模型", ", 选择模型", "，Select model", ", Select model", "，Choose model", ", Choose model", "选择模型", "Select model", "Choose model"]
        for suffix in suffixes {
            if let range = trimmed.range(of: suffix, options: [.caseInsensitive]) {
                let head = trimmed[..<range.lowerBound].trimmingCharacters(in: CharacterSet(charactersIn: " ,，\t\n"))
                if !head.isEmpty { return head }
            }
        }
        return trimmed
    }

    private func modelButton(_ window: AXUIElement) -> AXUIElement? {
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
            let description = axString(element, kAXDescriptionAttribute).lowercased()
            let help = axString(element, kAXHelpAttribute).lowercased()
            return description.contains("选择模型") || description.contains("select model")
                || help.contains("下一个模型") || help.contains("next model")
        })
        cache.modelButton = fallback
        return fallback
    }

    private func exactModelMatch(_ left: String, _ right: String) -> Bool {
        let a = left.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let b = right.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !a.isEmpty && a == b
    }

    private func modelMatches(_ actual: String, _ target: String) -> Bool {
        let left = actual.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let right = target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if left.isEmpty || right.isEmpty { return false }
        return left == right || left.contains(right) || right.contains(left)
    }

    private func writeAndSend(app: NSRunningApplication, application: AXUIElement, prompt: String) throws {
        guard let (_, window) = cachedWindow(for: app) else {
            throw DriverError(message: "没有找到任务输入框")
        }
        if signInScreenVisible(application: application, window: window) {
            throw DriverError(message: Self.signInMessage)
        }
        guard let composer = cachedComposer(in: window) else {
            throw DriverError(message: "没有找到任务输入框")
        }
        var wrote = false
        for _ in 0..<2 {
            let error = axSet(composer, kAXValueAttribute, prompt as CFTypeRef)
            if error == .success {
                let confirmed = waitUntil(0.35, intervalUs: 15_000) {
                    !axString(composer, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }
                if confirmed {
                    wrote = true
                    break
                }
            }
            usleep(40_000)
        }
        guard wrote else { throw DriverError(message: "写入任务输入框失败") }
        var sendButton: AXUIElement?
        let content = cachedContentContainer(in: window)
        let composerRoot = cache.composerContainer.flatMap { axIsValid($0) ? $0 : nil } ?? content
        guard waitUntil(3, intervalUs: 20_000, {
            if let existing = sendButton, axIsValid(existing) {
                return axBool(existing, kAXEnabledAttribute) ?? false
            }
            let found = self.findIdentifier("send_button", in: composerRoot, maxDepth: 8)
                ?? self.findIdentifier("send_button", in: content, maxDepth: 18)
            guard let found else { return false }
            sendButton = found
            return axBool(found, kAXEnabledAttribute) ?? false
        }), let send = sendButton else {
            throw DriverError(message: "发送按钮不可用")
        }
        guard axPress(send) == .success else { throw DriverError(message: "点击发送失败") }
        var dismissedBackup = false
        _ = waitUntil(4, intervalUs: 20_000) {
            if self.findStopFast(in: window, content: content) != nil { return true }
            if !dismissedBackup && self.dismissBackupFast(in: content) {
                dismissedBackup = true
                return false
            }
            if axIsValid(composer) {
                return axString(composer, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            return true
        }
        if !dismissedBackup {
            _ = dismissBackupFast(in: content)
        }
    }

    private static let backupScanAttributes: CFArray = [
        kAXRoleAttribute,
        "AXIdentifier",
        kAXDescriptionAttribute,
        kAXChildrenAttribute,
    ] as CFArray

    private func dismissBackupFast(in root: AXUIElement) -> Bool {
        guard let button = findBackupContinueFast(in: root, depth: 0) else { return false }
        guard axPress(button) == .success else { return false }
        return true
    }

    private func findBackupContinueFast(in element: AXUIElement, depth: Int) -> AXUIElement? {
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

    private func backupTextNearby(_ element: AXUIElement) -> Bool {
        var current: AXUIElement? = element
        for _ in 0..<4 {
            guard let node = current else { return false }
            let blob = axString(node, kAXDescriptionAttribute) + " " + axString(node, kAXValueAttribute)
            if blob.contains("备份") || blob.lowercased().contains("backup") { return true }
            current = axParent(node)
        }
        return false
    }

    private struct ToolCard {
        var request: ApprovalRequest
        var allow: AXUIElement?
        var deny: AXUIElement?
        var anchor: AXUIElement
    }

    private func findSheetToolCard(in window: AXUIElement) -> ToolCard? {
        guard let sheet = axFind(window, maxDepth: 4, where: { axString($0, kAXRoleAttribute) == "AXSheet" }) else {
            return nil
        }
        var found: [ToolCard] = []
        collectCards(sheet, depth: 0, into: &found)
        return found.last
    }

    private func findToolCard(inRows rows: [AXUIElement]) -> ToolCard? {
        guard !rows.isEmpty else { return nil }
        var found: [ToolCard] = []
        for row in rows {
            collectCards(row, depth: 0, into: &found)
        }
        return found.max { lhs, rhs in
            (axPositionY(lhs.anchor) ?? 0) < (axPositionY(rhs.anchor) ?? 0)
        }
    }

    private func findToolCard(in window: AXUIElement) -> ToolCard? {
        let root = cachedContentContainer(in: window)
        var found: [ToolCard] = []
        collectCards(root, depth: 0, into: &found)
        return found.max { lhs, rhs in
            (axPositionY(lhs.anchor) ?? 0) < (axPositionY(rhs.anchor) ?? 0)
        }
    }

    private func collectCards(_ element: AXUIElement, depth: Int, into found: inout [ToolCard]) {
        if depth > 24 { return }
        let role = axString(element, kAXRoleAttribute)
        if role == "AXOutline" || role == "AXMenu" || role == "AXMenuBar" { return }
        var nested = false
        for child in axChildren(element) {
            let before = found.count
            collectCards(child, depth: depth + 1, into: &found)
            if found.count > before { nested = true }
        }
        if nested { return }
        guard let card = card(from: element) else { return }
        found.append(card)
    }

    private func card(from element: AXUIElement) -> ToolCard? {
        let role = axString(element, kAXRoleAttribute)
        guard role == "AXGroup" || role == "AXSheet" else { return nil }
        var buttons: [AXUIElement] = []
        axFindAll(element, maxDepth: 6, where: { axString($0, kAXRoleAttribute) == "AXButton" }, into: &buttons)
        var allow: AXUIElement?
        var deny: AXUIElement?
        for button in buttons {
            let identifier = axString(button, "AXIdentifier")
            let label = axString(button, kAXTitleAttribute)
            let description = axString(button, kAXDescriptionAttribute)
            if ToolConfirmation.isAllow(id: identifier, title: label, description: description) {
                allow = button
            } else if ToolConfirmation.isDeny(id: identifier, title: label, description: description) {
                deny = button
            }
        }
        guard allow != nil, deny != nil else { return nil }
        guard let request = ToolConfirmation.parseApproval(approvalText(element, depth: 0)) else { return nil }
        return ToolCard(request: request, allow: allow, deny: deny, anchor: element)
    }

    private func approvalText(_ element: AXUIElement, depth: Int) -> String {
        if depth > 6 { return "" }
        let role = axString(element, kAXRoleAttribute)
        if role == "AXButton" || role == "AXLink" || role == "AXMenu" || role == "AXOutline" { return "" }
        var lines: [String] = []
        for raw in [axString(element, kAXTitleAttribute), axString(element, kAXDescriptionAttribute), axString(element, kAXValueAttribute)] {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty && !lines.contains(text) { lines.append(text) }
        }
        for child in axChildren(element) {
            let nested = approvalText(child, depth: depth + 1)
            if nested.isEmpty { continue }
            for line in nested.split(separator: "\n", omittingEmptySubsequences: false) {
                let text = String(line)
                if !text.isEmpty && !lines.contains(text) { lines.append(text) }
            }
        }
        return lines.joined(separator: "\n")
    }

    private static let idScanAttributes: CFArray = [
        kAXRoleAttribute,
        "AXIdentifier",
        kAXChildrenAttribute,
    ] as CFArray

    private func findIdentifier(_ target: String, in element: AXUIElement, maxDepth: Int, depth: Int = 0) -> AXUIElement? {
        if depth > maxDepth { return nil }
        guard let values = axCopyMultiple(element, attributes: Self.idScanAttributes), values.count == 3 else { return nil }
        let identifier = values[1] as? String ?? ""
        if identifier == target { return element }
        let role = values[0] as? String ?? ""
        if role == "AXRow" || role == "AXOutline" || role == "AXMenu" || role == "AXMenuBar" { return nil }
        let children = values[2] as? [AXUIElement] ?? []
        for child in children {
            if let found = findIdentifier(target, in: child, maxDepth: maxDepth, depth: depth + 1) {
                return found
            }
        }
        return nil
    }

    private func findStopFast(in window: AXUIElement, content: AXUIElement) -> AXUIElement? {
        if let cached = cache.stopButton {
            let status = axAttrStatus(cached, "AXIdentifier", timeout: 0.4)
            if status.error == .success, (status.value as? String) == "stop_button" {
                return cached
            }
            cache.stopButton = nil
        }
        if let container = cache.composerContainer, axIsValid(container),
           let local = findIdentifier("stop_button", in: container, maxDepth: 6) {
            cache.stopButton = local
            return local
        }
        if let found = findIdentifier("stop_button", in: content, maxDepth: 18) {
            cache.stopButton = found
            if cache.composerContainer == nil {
                cache.composerContainer = composerParentContainer(from: found)
            }
            return found
        }
        return nil
    }

    private struct ScrollSearch {
        var item: AXUIElement?
        var scrolled: Bool
        var before: Double?
    }

    private func findConversation(_ chatUUID: String, application: AXUIElement) -> ScrollSearch {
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

    private func restoreScroll(application: AXUIElement, search: ScrollSearch) {
        guard search.scrolled, let before = search.before, let window = GeminiAX.mainWindow(in: application) else { return }
        _ = setSidebarScroll(window, before)
    }

    private func sidebarButton(_ window: AXUIElement, chatUUID: String) -> AXUIElement? {
        let root = GeminiAX.sidebarContainer(in: window) ?? window
        return axFind(root, maxDepth: 14, where: { element in
            axString(element, kAXRoleAttribute) == "AXButton"
                && ProbeLogic.sidebarSuffix(axString(element, "AXIdentifier")) == chatUUID
        })
    }

    private func sidebarScrollArea(_ window: AXUIElement) -> AXUIElement? {
        let root = GeminiAX.sidebarContainer(in: window) ?? window
        return axFind(root, maxDepth: 8, where: { axString($0, kAXRoleAttribute) == "AXScrollArea" })
    }

    private func sidebarScrollbar(_ window: AXUIElement) -> AXUIElement? {
        guard let area = sidebarScrollArea(window) else { return nil }
        if let value = axAttr(area, kAXVerticalScrollBarAttribute) {
            return (value as! AXUIElement)
        }
        return axFind(area, maxDepth: 3, where: {
            axString($0, kAXRoleAttribute) == "AXScrollBar"
                && axString($0, kAXOrientationAttribute) == "AXVerticalOrientation"
        })
    }

    private func sidebarScroll(_ window: AXUIElement) -> Double? {
        guard let bar = sidebarScrollbar(window) else { return nil }
        return axDouble(bar, kAXValueAttribute)
    }

    private func setSidebarScroll(_ window: AXUIElement, _ value: Double) -> Bool {
        guard let bar = sidebarScrollbar(window) else { return false }
        let clamped = min(1, max(0, value))
        return axSet(bar, kAXValueAttribute, NSNumber(value: clamped) as CFTypeRef) == .success
    }

    private func sidebarLabel(_ button: AXUIElement) -> String {
        TitlePrefix.preferredSidebarLabel(
            title: axString(button, kAXTitleAttribute),
            description: axString(button, kAXDescriptionAttribute),
            value: axString(button, kAXValueAttribute)
        )
    }

    private func openConversationMenu(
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

    private func waitForRenameMenu(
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

    private func siblingConversationMenu(button: AXUIElement, chatUUID: String) -> AXUIElement? {
        guard let parent = axParent(button) else { return nil }
        for child in axChildren(parent) where axString(child, kAXRoleAttribute) == "AXMenu" {
            let menuID = axString(child, "AXIdentifier")
            if !menuID.isEmpty && !menuIdentifies(menuID, chatUUID: chatUUID) { continue }
            if renameMenuItem(in: child) != nil { return child }
        }
        return nil
    }

    private func visibleRenameMenu(application: AXUIElement, chatUUID: String) -> AXUIElement? {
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

    private func menuIdentifies(_ menuID: String, chatUUID: String) -> Bool {
        if menuID.isEmpty { return false }
        if menuID == chatUUID { return true }
        let full = "sidebar.conversation.\(chatUUID)"
        return menuID == full || (menuID.hasPrefix("sidebar.conversation.") && menuID.hasSuffix(chatUUID))
    }

    private func sidebarMoreButton(_ button: AXUIElement) -> AXUIElement? {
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

    private func renameMenuItem(in menu: AXUIElement) -> AXUIElement? {
        var items: [AXUIElement] = []
        axFindAll(menu, maxDepth: 8, where: { axString($0, kAXRoleAttribute) == "AXMenuItem" }, into: &items)
        return items.first { item in
            let title = axString(item, kAXTitleAttribute)
            let description = axString(item, kAXDescriptionAttribute)
            let blob = (title + " " + description).lowercased()
            return title.contains("重命名") || description.contains("重命名") || blob.contains("rename")
        }
    }

    private struct RenameField {
        var element: AXUIElement
        var container: AXUIElement
    }

    private func waitForRenameField(application: AXUIElement) -> RenameField? {
        var found: RenameField?
        let ok = waitUntil(2) {
            found = locateRenameField(application: application)
            return found != nil
        }
        return ok ? found : nil
    }

    private func locateRenameField(application: AXUIElement) -> RenameField? {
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

    private func confirmRename(_ field: RenameField) -> Bool {
        if let button = axFind(field.container, maxDepth: 8, where: isRenameConfirmButton),
           axPress(button) == .success {
            return true
        }
        AXUIElementSetMessagingTimeout(field.element, 1.5)
        return AXUIElementPerformAction(field.element, kAXConfirmAction as CFString) == .success
    }

    private func isRenameConfirmButton(_ element: AXUIElement) -> Bool {
        guard axString(element, kAXRoleAttribute) == "AXButton" else { return false }
        if axBool(element, kAXEnabledAttribute) == false { return false }
        let identifier = axString(element, "AXIdentifier").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if identifier == "tab_stop_确认" || identifier == "tab_stop_confirm" || identifier == "tab_stop_save" {
            return true
        }
        let title = axString(element, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
        let description = axString(element, kAXDescriptionAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
        let exact: Set<String> = ["确认", "重命名", "确定", "保存", "完成", "confirm", "rename", "ok", "save", "done"]
        return exact.contains(title) || exact.contains(title.lowercased())
            || exact.contains(description) || exact.contains(description.lowercased())
    }

    private func log(_ message: String) {
        let line = Data(("\(Product.name): " + message + "\n").utf8)
        line.withUnsafeBytes { raw in
            _ = Darwin.write(STDERR_FILENO, raw.baseAddress, raw.count)
        }
    }

    private func waitUntil(_ timeout: TimeInterval, intervalUs: useconds_t = 30_000, _ body: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if body() { return true }
            usleep(intervalUs)
        }
        return body()
    }
}

final class MockAgentDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.04
    private let lock = NSLock()
    private var chatUUID = ""
    private var shown = ""
    private var pending: [String] = []
    private var nextChunk = Date()
    private var holdStopUntil = Date()
    private var stopVisible = false
    private var pendingApproval: ApprovalRequest?
    private var stallUntil: Date?
    private var folder = false
    private var bytes = 0
    private var streaming = false
    private var phase = 0
    private var sidebarTitle = "Listing projects"
    private var renameError = ""
    private(set) var observationError: String?
    private(set) var renames: [(chatUUID: String, title: String)] = []
    private(set) var submissions: [(mountDir: String, prompt: String)] = []
    private(set) var prewarms: [(mountDir: String, model: String)] = []
    private(set) var sessionPreparations: [(existingChatUUID: String, mountDir: String, model: String)] = []
    private var mockModels: [String] = ["Neon", "Hydrogen"]
    private var mockCurrentModel: String? = "Neon"

    func health() -> EnvironmentReport {
        var report = EnvironmentReport()
        report.accessibilityTrusted = true
        report.geminiInstalled = true
        report.geminiRunning = true
        report.mainWindow = true
        report.geminiSignedIn = true
        report.alias = "mock"
        report.aliasSource = "mock"
        report.storePath = "mock"
        report.storeReadable = true
        report.model = "Neon"
        report.notes.append("mock driver")
        return report
    }

    func currentModelName() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return mockCurrentModel
    }

    func availableModels() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return mockModels
    }

    func setMockModels(available: [String], current: String?) {
        lock.lock()
        mockModels = available
        mockCurrentModel = current
        lock.unlock()
    }

    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        lock.lock()
        defer { lock.unlock() }
        submissions.append((mountDir: mountDir, prompt: prompt))
        if existingChatUUID.isEmpty {
            chatUUID = "c_" + String(UUID().uuidString.prefix(8)).lowercased()
        } else {
            chatUUID = existingChatUUID
        }
        shown = ""
        bytes = 1
        stopVisible = true
        streaming = true
        phase = 0
        stallUntil = nil
        folder = false
        if prompt.contains("[mock-folders]") {
            folder = true
            stopVisible = false
            pendingApproval = ApprovalRequest(
                kind: "folder",
                title: "Allow access to /Users/carlzuo/Projects/AI",
                target: "/Users/carlzuo/Projects/AI",
                identity: "folder:/Users/carlzuo/Projects/AI"
            )
            pending = []
            holdStopUntil = Date().addingTimeInterval(30)
        } else if prompt.contains("[mock-approval]") {
            pendingApproval = ApprovalRequest(
                kind: "execute",
                title: "要运行 \"echo hi\" 吗？",
                target: "echo hi",
                identity: "execute:echo hi"
            )
            pending = []
            holdStopUntil = Date().addingTimeInterval(30)
        } else if prompt.contains("[mock-stall]") {
            pendingApproval = nil
            pending = []
            holdStopUntil = Date().addingTimeInterval(3600)
        } else {
            pendingApproval = nil
            pending = Array(canned(prompt)).map { String($0) }
            nextChunk = Date()
            holdStopUntil = Date().addingTimeInterval(1)
        }
        return chatUUID
    }

    func prepareNewTask(mountDir: String, model: String) {
        _ = prepareSession(existingChatUUID: "", mountDir: mountDir, model: model)
    }

    func prepareSession(existingChatUUID: String, mountDir: String, model: String) -> SessionPreparationResult {
        lock.lock()
        sessionPreparations.append((existingChatUUID: existingChatUUID, mountDir: mountDir, model: model))
        if existingChatUUID.isEmpty {
            prewarms.append((mountDir: mountDir, model: model))
        }
        let result = SessionPreparationResult(availableModels: mockModels, currentModel: mockCurrentModel)
        lock.unlock()
        return result
    }

    func setObservationError(_ message: String?) {
        lock.lock()
        observationError = message
        lock.unlock()
    }

    func observation(chatUUID: String) -> TurnObservation {
        lock.lock()
        defer { lock.unlock() }
        if let observationError {
            return TurnObservation(markdown: "", stopVisible: false, byteSize: 0, error: observationError)
        }
        if let pendingApproval, streaming {
            return TurnObservation(
                thoughtText: folder
                    ? "Locating your ai folder to list your local engineering projects\n查找电脑上名为 ai 的文件夹"
                    : "Thinking it through",
                markdown: "",
                hasCopyResponse: folder,
                stopVisible: !folder,
                byteSize: bytes,
                approval: pendingApproval,
                error: nil
            )
        }
        if let stallUntil, Date() < stallUntil {
            return TurnObservation(
                thoughtText: "Locating your ai folder to list your local engineering projects",
                markdown: "",
                hasCopyResponse: true,
                stopVisible: false,
                byteSize: bytes,
                error: nil
            )
        }
        if stallUntil != nil {
            self.stallUntil = nil
            stopVisible = true
            nextChunk = Date()
            holdStopUntil = Date().addingTimeInterval(0.35)
        }
        if streaming, pendingApproval == nil, phase < 2, !folder {
            phase += 1
            let step = phase == 1 ? "Thinking it through" : "Listing your T3 files..."
            return TurnObservation(thoughtText: step, markdown: "", hasCopyResponse: false, stopVisible: true, byteSize: bytes, error: nil)
        }
        if streaming, pendingApproval == nil, Date() >= nextChunk, !pending.isEmpty {
            shown += pending.removeFirst()
            bytes += 1
            nextChunk = Date().addingTimeInterval(0.05)
        }
        if streaming && pendingApproval == nil && pending.isEmpty && Date() >= holdStopUntil {
            streaming = false
            stopVisible = false
        }
        return TurnObservation(
            thoughtText: folder ? "Checking project folders in the AI directory" : "Listing your T3 files...",
            markdown: shown,
            hasCopyResponse: !shown.isEmpty && !stopVisible,
            stopVisible: stopVisible,
            byteSize: bytes,
            error: nil
        )
    }

    func resolveToolCard(allow: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let name = pendingApproval?.target ?? "tool"
        let wasFolder = folder
        pendingApproval = nil
        if wasFolder {
            let text = allow ? "AI projects: gemini-task-acp" : "Skipped folder access."
            pending = Array(text).map { String($0) }
            shown = ""
            streaming = true
            stopVisible = false
            stallUntil = Date().addingTimeInterval(0.25)
            phase = 2
            return true
        }
        shown = allow ? "approved \(name)" : "declined \(name)"
        pending = []
        streaming = false
        stopVisible = false
        bytes += 4
        return true
    }

    func stopGeneration() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        pending = []
        streaming = false
        stopVisible = false
        pendingApproval = nil
        stallUntil = nil
        return true
    }

    func stopConversation(chatUUID: String) -> Bool {
        _ = chatUUID
        return stopGeneration()
    }

    func focusConversation(chatUUID: String) throws {
        lock.lock()
        self.chatUUID = chatUUID
        lock.unlock()
    }

    func conversationTitle(chatUUID: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        guard !chatUUID.isEmpty else { return "" }
        return sidebarTitle
    }

    func renameConversation(chatUUID: String, title: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !chatUUID.isEmpty, !trimmed.isEmpty else {
            renameError = "标题或会话 id 为空"
            return false
        }
        renameError = ""
        renames.append((chatUUID: chatUUID, title: trimmed))
        sidebarTitle = trimmed
        return true
    }

    func renameFailure() -> String {
        lock.lock()
        defer { lock.unlock() }
        return renameError
    }

    func recordedSubmissions() -> [(mountDir: String, prompt: String)] {
        lock.lock()
        defer { lock.unlock() }
        return submissions
    }

    func recordedPrewarms() -> [(mountDir: String, model: String)] {
        lock.lock()
        defer { lock.unlock() }
        return prewarms
    }

    func recordedSessionPreparations() -> [(existingChatUUID: String, mountDir: String, model: String)] {
        lock.lock()
        defer { lock.unlock() }
        return sessionPreparations
    }

    private func canned(_ prompt: String) -> String {
        if prompt.contains("pong") { return "pong" }
        return "ok"
    }
}
