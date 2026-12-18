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

protocol AgentDriver: AnyObject {
    var pollInterval: TimeInterval { get }
    func health() -> EnvironmentReport
    /// The model label currently shown in Gemini. Does not press Next Model.
    func currentModelName() -> String?
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String
    func observation(chatUUID: String) -> TurnObservation
    func resolveToolCard(allow: Bool) -> Bool
    func stopGeneration() -> Bool
    func stopConversation(chatUUID: String) -> Bool
    func focusConversation(chatUUID: String) throws
    func conversationTitle(chatUUID: String) -> String
    func renameConversation(chatUUID: String, title: String) -> Bool
    func renameFailure() -> String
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
    let pollInterval: TimeInterval = 0.25
    private let queue = DispatchQueue(label: "gemini-task-acp.ax")
    private let marker = DispatchSpecificKey<Bool>()
    private var baselines: [String: TurnBaseline] = [:]
    private var followUps: [String: FollowUpGate] = [:]
    private var armedBaseline: TurnBaseline?
    private var renameError = ""

    init() {
        queue.setSpecific(key: marker, value: true)
    }

    func health() -> EnvironmentReport {
        sync { healthImpl() }
    }

    func currentModelName() -> String? {
        sync {
            guard AXIsProcessTrusted(), let app = GeminiAX.runningApplication() else { return nil }
            let application = GeminiAX.applicationElement(pid: app.processIdentifier)
            guard let window = GeminiAX.mainWindow(in: application) else { return nil }
            return readModelName(window: window)
        }
    }

    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        try sync { try submitImpl(existingChatUUID: existingChatUUID, mountDir: mountDir, model: model, prompt: prompt) }
    }

    func observation(chatUUID: String) -> TurnObservation {
        sync { observationImpl(chatUUID: chatUUID) }
    }

    func resolveToolCard(allow: Bool) -> Bool {
        sync { resolveToolImpl(allow: allow) }
    }

    func stopGeneration() -> Bool {
        sync { stopImpl() }
    }

    func stopConversation(chatUUID: String) -> Bool {
        sync {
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
        log("submit begin existing=\(existingChatUUID.isEmpty ? "new" : existingChatUUID) mount=\(mountDir)")
        let context = try requireApp()
        if existingChatUUID.isEmpty {
            let before = try knownChatIDs(window: context.window)
            log("known chats \(before.count)")
            let previousLatest = try? openReader()?.latestChatUUID()
            let previousCount = previousLatest.flatMap { id in try? openReader()?.messageCount(chatUUID: id) } ?? 0
            try startNewTask(application: context.application, window: context.window)
            log("new task ready")
            if !mountDir.isEmpty {
                let window = try refreshedWindow(context.application)
                if folderChipPresent(window, mountDir: mountDir) {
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
            let window = try refreshedWindow(context.application)
            try selectModelIfNeeded(application: context.application, window: window, target: model)
            armBaseline(application: context.application, chatUUID: "")
            log("sending prompt")
            try writeAndSend(application: context.application, prompt: prompt)
            log("prompt sent, waiting for chat id")
            let captured = try captureChatUUID(before: before, previousLatest: previousLatest, previousCount: previousCount)
            commitBaseline(chatUUID: captured)
            log("captured \(captured)")
            return captured
        }
        try focusImpl(existingChatUUID)
        let focused = try refreshedWindow(context.application)
        try selectModelIfNeeded(application: context.application, window: focused, target: model)
        armBaseline(application: context.application, chatUUID: existingChatUUID)
        try writeAndSend(application: context.application, prompt: prompt)
        commitBaseline(chatUUID: existingChatUUID)
        return existingChatUUID
    }

    private func observationImpl(chatUUID: String) -> TurnObservation {
        guard AXIsProcessTrusted(), let app = GeminiAX.runningApplication() else {
            return TurnObservation(markdown: "", stopVisible: false, byteSize: 0, error: "Gemini 不可用")
        }
        let application = GeminiAX.applicationElement(pid: app.processIdentifier)
        guard let window = GeminiAX.mainWindow(in: application) else {
            return TurnObservation(markdown: "", stopVisible: false, byteSize: 0, error: "没有主窗口")
        }
        if !chatUUID.isEmpty && selectedChat(in: window) != chatUUID {
            _ = try? focusImpl(chatUUID)
        }
        guard var visible = GeminiAX.mainWindow(in: application) else {
            return TurnObservation(markdown: "", stopVisible: false, byteSize: 0, error: "没有主窗口")
        }
        _ = dismissBackup(in: visible)
        if scrollContentToBottom(visible) {
            usleep(80_000)
            visible = GeminiAX.mainWindow(in: application) ?? visible
        }
        let snap = MessageExtractor.snapshot(in: visible)
        let meta = assistantMeta(chatUUID)
        let stopVisible = snap.turn.hasStopButton || findStop(in: visible) != nil
        let baseline = baselines[chatUUID] ?? .empty
        var gate = followUps[chatUUID] ?? FollowUpGate()
        let view = gate.observe(baseline: baseline, sample: FollowUpSample(
            answerText: snap.turn.answerText,
            thoughtText: snap.turn.thoughtText,
            rowCount: snap.rowCount,
            assistantIndex: meta.index,
            assistantByteSize: meta.byteSize,
            stopVisible: stopVisible,
            hasCopyResponse: snap.turn.hasCopyResponse,
            copyRowCount: snap.copyRowCount
        ))
        if !chatUUID.isEmpty {
            followUps[chatUUID] = gate
        }
        let approval = findToolCard(in: visible)?.request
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
    private func armBaseline(application: AXUIElement, chatUUID: String) {
        guard var window = GeminiAX.mainWindow(in: application) else {
            armedBaseline = .empty
            return
        }
        if scrollContentToBottom(window) {
            usleep(80_000)
            window = GeminiAX.mainWindow(in: application) ?? window
        }
        let snap = MessageExtractor.snapshot(in: window)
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
        log("baseline rows=\(baseline.rowCount) copy=\(baseline.copyRowCount) answer=\(baseline.answerText.count) index=\(baseline.assistantIndex) bytes=\(baseline.assistantByteSize)")
    }

    private func commitBaseline(chatUUID: String) {
        baselines[chatUUID] = armedBaseline ?? .empty
        followUps[chatUUID] = FollowUpGate()
        armedBaseline = nil
    }

    /// The message list is the tall scroll area in the content pane. `1.0` loads the newest rows.
    private func scrollContentToBottom(_ window: AXUIElement) -> Bool {
        let root = GeminiAX.contentContainer(in: window) ?? window
        var areas: [AXUIElement] = []
        axFindAll(root, maxDepth: 8, where: { axString($0, kAXRoleAttribute) == "AXScrollArea" }, into: &areas)
        guard let area = areas.max(by: { (axFrame($0)?.height ?? 0) < (axFrame($1)?.height ?? 0) }),
              (axFrame(area)?.height ?? 0) >= 120 else { return false }
        let bar: AXUIElement?
        if let value = axAttr(area, kAXVerticalScrollBarAttribute) {
            bar = (value as! AXUIElement)
        } else {
            bar = axFind(area, maxDepth: 3, where: {
                axString($0, kAXRoleAttribute) == "AXScrollBar"
                    && axString($0, kAXOrientationAttribute) == "AXVerticalOrientation"
            })
        }
        guard let bar else { return false }
        guard MessageExtractor.contentNeedsTailScroll(axDouble(bar, kAXValueAttribute)) else { return false }
        return axSet(bar, kAXValueAttribute, NSNumber(value: 1.0) as CFTypeRef) == .success
    }

    private func resolveToolImpl(allow: Bool) -> Bool {
        guard let app = GeminiAX.runningApplication() else { return false }
        let application = GeminiAX.applicationElement(pid: app.processIdentifier)
        guard let window = GeminiAX.mainWindow(in: application),
              let card = findToolCard(in: window) else { return false }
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
        let application = GeminiAX.applicationElement(pid: app.processIdentifier)
        guard let window = GeminiAX.mainWindow(in: application),
              let button = findStop(in: window) else { return true }
        guard axPress(button) == .success else { return false }
        return waitUntil(3) {
            guard let current = GeminiAX.mainWindow(in: application) else { return false }
            return findStop(in: current) == nil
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
        let application = GeminiAX.applicationElement(pid: app.processIdentifier)
        guard let window = GeminiAX.mainWindow(in: application) else {
            throw DriverError(message: windowUnavailableReason() ?? "没有 Gemini 主窗口")
        }
        return AppContext(app: app, application: application, window: window)
    }

    private func refreshedWindow(_ application: AXUIElement) throws -> AXUIElement {
        guard let window = GeminiAX.mainWindow(in: application) else {
            throw DriverError(message: "主窗口在操作过程中消失了")
        }
        return window
    }

    private func openReader() throws -> ChatStoreReader? {
        let path = AccountResolver.resolveStore().path
        guard FileManager.default.isReadableFile(atPath: path) else { return nil }
        return try ChatStoreReader(path: path)
    }

    private func knownChatIDs(window: AXUIElement) throws -> Set<String> {
        var ids = Set(conversationIDs(in: window))
        if let reader = try openReader() {
            ids.formUnion(try reader.recentChats(limit: 200).map(\.chatUUID))
        }
        return ids
    }

    private func assistantMeta(_ chatUUID: String) -> (index: Int, byteSize: Int) {
        guard !chatUUID.isEmpty, let reader = try? openReader(),
              let assistant = try? reader.latestTurns(chatUUID: chatUUID).assistant else {
            return (0, 0)
        }
        return (assistant.index, assistant.byteSize)
    }

    private func captureChatUUID(before: Set<String>, previousLatest: String?, previousCount: Int) throws -> String {
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            if let app = GeminiAX.runningApplication() {
                let application = GeminiAX.applicationElement(pid: app.processIdentifier)
                if let window = GeminiAX.mainWindow(in: application) {
                    for identifier in conversationIDs(in: window) where !before.contains(identifier) {
                        if let reader = try? openReader(),
                           let rows = try? reader.chats(matching: identifier),
                           rows.contains(where: { $0.chatUUID == identifier }) {
                            return identifier
                        }
                    }
                }
            }
            if let reader = try? openReader(), let latest = try? reader.latestChatUUID(), !before.contains(latest) {
                return latest
            }
            usleep(150_000)
        }
        if let previousLatest, let reader = try? openReader(),
           let count = try? reader.messageCount(chatUUID: previousLatest), count > previousCount {
            return previousLatest
        }
        throw DriverError(message: "发送后没有看到新的 ZCHATUUID。为避免重复发送，没有再点一次发送。")
    }

    private func selectedChat(in window: AXUIElement) -> String? {
        guard let hit = chosenSidebar(sidebarHits(in: window)) else { return nil }
        let suffix = ProbeLogic.sidebarSuffix(hit.identifier)
        return suffix.isEmpty ? nil : suffix
    }

    private func conversationIDs(in window: AXUIElement) -> [String] {
        sidebarHits(in: window).compactMap { hit in
            let suffix = ProbeLogic.sidebarSuffix(hit.identifier)
            return suffix.isEmpty ? nil : suffix
        }
    }

    private func startNewTask(application: AXUIElement, window: AXUIElement) throws {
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
        guard waitUntil(5, {
            guard let current = GeminiAX.mainWindow(in: application) else { return false }
            return inTaskMode(current) || axFind(current, maxDepth: 15, where: {
                axString($0, "AXIdentifier") == "chat-input-mode-assign"
            }) != nil
        }) else {
            throw DriverError(message: "新建对话后没有进入可输入状态")
        }
        if let current = GeminiAX.mainWindow(in: application), !inTaskMode(current) {
            if let task = axFind(current, maxDepth: 15, where: { axString($0, "AXIdentifier") == "chat-input-mode-assign" }) {
                _ = axPress(task)
            }
            guard waitUntil(4, {
                guard let window = GeminiAX.mainWindow(in: application) else { return false }
                return inTaskMode(window)
            }) else {
                throw DriverError(message: "没有切到任务模式")
            }
        }
        if let current = GeminiAX.mainWindow(in: application), let remove = removeFolderButton(current) {
            _ = axPress(remove)
            _ = waitUntil(1.5) {
                guard let window = GeminiAX.mainWindow(in: application) else { return false }
                return folderButton(window) != nil
            }
        }
    }

    private func inTaskMode(_ window: AXUIElement) -> Bool {
        if folderButton(window) != nil || removeFolderButton(window) != nil { return true }
        if let composer = GeminiAX.composer(in: window) {
            let description = axString(composer, kAXDescriptionAttribute).lowercased()
            if description.contains("分配任务") || description.contains("assign") || description.contains("task") {
                return true
            }
        }
        return false
    }

    private func folderButton(_ window: AXUIElement) -> AXUIElement? {
        if let composer = GeminiAX.composer(in: window) {
            var node: AXUIElement? = composer
            for _ in 0..<6 {
                guard let current = node else { break }
                if let found = axFind(current, maxDepth: 3, where: isFolderButton) {
                    return found
                }
                node = axParent(current)
            }
        }
        return axFind(window, maxDepth: 8, where: isFolderButton)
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
        axFind(window, maxDepth: 15, where: { element in
            guard axString(element, kAXRoleAttribute) == "AXButton" else { return false }
            let help = axString(element, kAXHelpAttribute)
            let description = axString(element, kAXDescriptionAttribute)
            return help == "移除此选择" || help == "Remove this selection" || (description == "移除" && help.contains("选择"))
        })
    }

    private func folderChipPresent(_ window: AXUIElement, mountDir: String) -> Bool {
        let name = URL(fileURLWithPath: mountDir).lastPathComponent
        guard !name.isEmpty else { return false }
        return axFind(window, maxDepth: 15, where: { element in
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
        let window = try refreshedWindow(application)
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
        let appeared = waitUntil(6) {
            var menus: [AXUIElement] = []
            if let current = GeminiAX.mainWindow(in: application) {
                collectQuickMenus(current, depth: 0, into: &menus)
            }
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
        _ = waitUntil(2) {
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

    private func selectModelIfNeeded(application: AXUIElement, window: AXUIElement, target: String) throws {
        guard shouldDriveModelPicker(target) else { return }
        let current = readModelName(window: window) ?? ""
        if modelMatches(current, target) { return }
        guard let menuBar = axAttr(application, kAXMenuBarAttribute) else {
            throw DriverError(message: "没有菜单栏，不能切换模型")
        }
        let bar = menuBar as! AXUIElement
        guard let next = axFind(bar, maxDepth: 6, where: {
            let title = axString($0, kAXTitleAttribute)
            return title == "下一个模型" || title == "Next Model"
        }) else {
            throw DriverError(message: "菜单栏没有「下一个模型」")
        }
        var seen = current
        for _ in 0..<8 {
            _ = axPress(next)
            var updated = seen
            _ = waitUntil(1.2) {
                guard let window = GeminiAX.mainWindow(in: application),
                      let name = readModelName(window: window),
                      !name.isEmpty else { return false }
                updated = name
                return name != seen
            }
            seen = updated
            if modelMatches(seen, target) { return }
            if seen == current { break }
        }
        throw DriverError(message: "模型选择器里没有「\(target)」，当前是「\(seen)」")
    }

    private func readModelName(window: AXUIElement) -> String? {
        guard let button = modelButton(window) else { return nil }
        let raw = [axString(button, kAXDescriptionAttribute), axString(button, kAXTitleAttribute), axString(button, kAXValueAttribute)]
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? ""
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
        if let exact = axFind(window, maxDepth: 18, where: { axString($0, "AXIdentifier") == "tab_stop_model_selector" }) {
            return exact
        }
        return axFind(window, maxDepth: 18, where: { element in
            let role = axString(element, kAXRoleAttribute)
            guard role == "AXButton" || role == "AXPopUpButton" || role == "AXMenuButton" else { return false }
            let description = axString(element, kAXDescriptionAttribute).lowercased()
            let help = axString(element, kAXHelpAttribute).lowercased()
            return description.contains("选择模型") || description.contains("select model")
                || help.contains("下一个模型") || help.contains("next model")
        })
    }

    private func modelMatches(_ actual: String, _ target: String) -> Bool {
        let left = actual.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let right = target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if left.isEmpty || right.isEmpty { return false }
        return left == right || left.contains(right) || right.contains(left)
    }

    private func writeAndSend(application: AXUIElement, prompt: String) throws {
        guard let window = GeminiAX.mainWindow(in: application),
              let composer = GeminiAX.composer(in: window) else {
            throw DriverError(message: "没有找到任务输入框")
        }
        var wrote = false
        for _ in 0..<2 {
            let error = axSet(composer, kAXValueAttribute, prompt as CFTypeRef)
            usleep(180_000)
            let readback = axString(composer, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
            if error == .success && !readback.isEmpty {
                wrote = true
                break
            }
            usleep(120_000)
        }
        guard wrote else { throw DriverError(message: "写入任务输入框失败") }
        guard waitUntil(3, {
            guard let window = GeminiAX.mainWindow(in: application),
                  let send = axFind(window, maxDepth: 18, where: { axString($0, "AXIdentifier") == "send_button" }) else {
                return false
            }
            return axBool(send, kAXEnabledAttribute) ?? false
        }), let window = GeminiAX.mainWindow(in: application),
           let send = axFind(window, maxDepth: 18, where: { axString($0, "AXIdentifier") == "send_button" }) else {
            throw DriverError(message: "发送按钮不可用")
        }
        guard axPress(send) == .success else { throw DriverError(message: "点击发送失败") }
        usleep(200_000)
        if let current = GeminiAX.mainWindow(in: application) {
            _ = dismissBackup(in: current)
        }
        _ = waitUntil(4) {
            guard let current = GeminiAX.mainWindow(in: application) else { return false }
            if findStop(in: current) != nil { return true }
            if let composer = GeminiAX.composer(in: current) {
                return axString(composer, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            return true
        }
        if let current = GeminiAX.mainWindow(in: application) {
            _ = dismissBackup(in: current)
        }
    }

    private func dismissBackup(in window: AXUIElement) -> Bool {
        guard let button = findBackupContinue(in: window) else { return false }
        guard axPress(button) == .success else { return false }
        return true
    }

    private func findBackupContinue(in window: AXUIElement) -> AXUIElement? {
        axFind(window, maxDepth: 18, where: { element in
            guard axString(element, kAXRoleAttribute) == "AXButton" else { return false }
            let identifier = axString(element, "AXIdentifier")
            let description = axString(element, kAXDescriptionAttribute)
            if identifier == "tab_stop_继续" || identifier == "tab_stop_Continue" {
                return backupTextNearby(element)
            }
            let continueLabel = description == "继续" || description == "Continue"
                || description.hasPrefix("继续，") || description.hasPrefix("Continue,")
            return continueLabel && backupTextNearby(element)
        })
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

    private func findToolCard(in window: AXUIElement) -> ToolCard? {
        let root = GeminiAX.contentContainer(in: window) ?? window
        var found: [ToolCard] = []
        collectCards(root, depth: 0, into: &found)
        return found.max { lhs, rhs in
            (axFrame(lhs.anchor)?.minY ?? 0) < (axFrame(rhs.anchor)?.minY ?? 0)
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

    private func findStop(in window: AXUIElement) -> AXUIElement? {
        let root = GeminiAX.contentContainer(in: window) ?? window
        return findStopNode(root, depth: 0)
    }

    private func findStopNode(_ element: AXUIElement, depth: Int) -> AXUIElement? {
        if depth > 18 { return nil }
        if axString(element, "AXIdentifier") == "stop_button" { return element }
        let role = axString(element, kAXRoleAttribute)
        if role == "AXRow" || role == "AXOutline" { return nil }
        for child in axChildren(element) {
            if let found = findStopNode(child, depth: depth + 1) { return found }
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

    private func waitUntil(_ timeout: TimeInterval, _ body: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if body() { return true }
            usleep(40_000)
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
    private(set) var renames: [(chatUUID: String, title: String)] = []

    func health() -> EnvironmentReport {
        var report = EnvironmentReport()
        report.accessibilityTrusted = true
        report.geminiInstalled = true
        report.geminiRunning = true
        report.mainWindow = true
        report.alias = "mock"
        report.aliasSource = "mock"
        report.storePath = "mock"
        report.storeReadable = true
        report.model = "Neon"
        report.notes.append("mock driver")
        return report
    }

    func currentModelName() -> String? {
        "Neon"
    }

    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        lock.lock()
        defer { lock.unlock() }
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
        } else {
            pendingApproval = nil
            pending = Array(canned(prompt)).map { String($0) }
            nextChunk = Date()
            holdStopUntil = Date().addingTimeInterval(1)
        }
        return chatUUID
    }

    func observation(chatUUID: String) -> TurnObservation {
        lock.lock()
        defer { lock.unlock() }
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

    private func canned(_ prompt: String) -> String {
        if prompt.contains("pong") { return "pong" }
        return "ok"
    }
}
