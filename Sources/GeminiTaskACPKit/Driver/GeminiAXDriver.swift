import AppKit
import ApplicationServices
import Darwin
import Foundation

final class LiveGeminiAXDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.20
    let fastPollInterval: TimeInterval = 0.10
    static let signInMessage = "Gemini.app 尚未登录。请先打开 Gemini 并登录，再重试。"
    static let modelProbeTTL: TimeInterval = 5
    let tailRowLimit = 4
    let queue = DispatchQueue(label: "gemini-task-acp.ax")
    let marker = DispatchSpecificKey<Bool>()
    let replySourceMode: ReplySourceMode
    let dbThoughtsEnabled: Bool
    let keystore: KeyProviding
    let chatStore: PersistentChatStore
    let decryptor: ChatMessageDecryptor
    let eventMonitor = AXEventMonitor()
    lazy var walWatcher = WALWatcher { [weak self] in
        self?.eventMonitor.signal()
    }
    var watchedStorePath = ""
    var baselines: [String: TurnBaseline] = [:]
    var baselineRows: [String: AXUIElement] = [:]
    var followUps: [String: FollowUpGate] = [:]
    var turnReplyStates: [String: TurnReplyState] = [:]
    var submittedPrompts: [String: [String]] = [:]
    var sessionRecency: [String] = []
    static let maxCachedSessions = 64
    var armedBaseline: TurnBaseline?
    var armedBaselineRow: AXUIElement?
    var renameError = ""
    var lastObservedGeneration: UInt64 = 0
    var promptEnvelope: (String) -> Bool = MessageExtractor.defaultPromptEnvelope
    var cache = AXCache()
    var sidebarFocusCooldownAt: TimeInterval = 0
    var sidebarFocusRetriesLeft = 2
    var sidebarFocusRetryChat = ""

    struct AXCache {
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

    init(
        replySourceMode: ReplySourceMode = RuntimeConfig.replySource(),
        keystore: KeyProviding = ArgoKeystore(allowInteraction: RuntimeConfig.keychainInteractionAllowed()),
        chatStore: PersistentChatStore = PersistentChatStore(),
        dbThoughtsEnabled: Bool = RuntimeConfig.dbThoughtsEnabled()
    ) {
        self.replySourceMode = replySourceMode
        self.dbThoughtsEnabled = dbThoughtsEnabled
        self.keystore = keystore
        self.chatStore = chatStore
        self.decryptor = ChatMessageDecryptor(
            chatStore: chatStore,
            keystore: keystore,
            aliasProvider: { AccountResolver.resolveStore().alias },
            dbThoughtsEnabled: dbThoughtsEnabled
        )
        queue.setSpecific(key: marker, value: true)
    }

    /// Lightweight AX is only safe once DB thoughts can replace the AX thought scrape.
    static func shouldUseLightweightAX(
        mode: ReplySourceMode,
        dbThoughtsEnabled: Bool,
        baselineValid: Bool,
        emittedFromDB: Bool
    ) -> Bool {
        guard dbThoughtsEnabled, baselineValid else { return false }
        switch mode {
        case .db:
            return true
        case .auto:
            return emittedFromDB
        case .ax:
            return false
        }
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

    func prepareSession(existingChatUUID: String, mountDir: String, model: String) -> SessionPreparationResult {
        sync {
            prepareSessionImpl(existingChatUUID: existingChatUUID, mountDir: mountDir, model: model)
        }
    }

    func resolveToolCard(allow: Bool) -> Bool {
        sync { resolveToolImpl(allow: allow) }
    }

    func setPromptEnvelopeMatcher(_ matcher: @escaping (String) -> Bool) {
        sync { promptEnvelope = matcher }
    }

    func stopConversation(chatUUID: String) -> Bool {
        eventMonitor.signal()
        return sync {
            if !chatUUID.isEmpty {
                _ = try? focusImpl(chatUUID)
            }
            return preservingFocus("stopConversation") { stopImpl() }
        }
    }

    func renameConversation(chatUUID: String, title: String) -> Bool {
        sync {
            preservingFocus("renameConversation", settleMs: 60) {
                renameImpl(chatUUID: chatUUID, title: title)
            }
        }
    }

    func renameFailure() -> String {
        sync { renameError }
    }

    func releaseSession(chatUUID: String) {
        guard !chatUUID.isEmpty else { return }
        sync {
            baselines.removeValue(forKey: chatUUID)
            baselineRows.removeValue(forKey: chatUUID)
            followUps.removeValue(forKey: chatUUID)
            turnReplyStates.removeValue(forKey: chatUUID)
            decryptor.release(chatUUID: chatUUID)
            submittedPrompts.removeValue(forKey: chatUUID)
            sessionRecency.removeAll { $0 == chatUUID }
            if cache.selectedChatUUID == chatUUID {
                cache.selectedChatUUID = ""
                cache.selectedSidebarButton = nil
                cache.lastTailRows = []
            }
        }
    }

    func sync<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: marker) == true {
            return try body()
        }
        return try queue.sync(execute: body)
    }

    func submitImpl(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        let startedAt = CFAbsoluteTimeGetCurrent()
        StderrLog.write("submit begin existing=\(existingChatUUID.isEmpty ? "new" : existingChatUUID) mount=\(mountDir)")
        let context = try requireApp()
        if signInScreenVisible(application: context.application, window: context.window) {
            throw DriverError(message: Self.signInMessage)
        }
        ensureWALWatch()

        if existingChatUUID.isEmpty {
            let beforeStore = snapshotStoreBeforeNewChat()
            let tNewTaskStart = CFAbsoluteTimeGetCurrent()
            let reusedPrewarm = isPrewarmReusable(window: context.window)
            if reusedPrewarm {
                StderrLog.write("reusing prewarmed blank task")
                cache.prewarmedAt = 0
                try ensureTaskFolderMatch(window: context.window, mountDir: mountDir)
            } else {
                try startNewTask(application: context.application, window: context.window, mountDir: mountDir)
            }
            let newTaskMs = Int(((CFAbsoluteTimeGetCurrent() - tNewTaskStart) * 1000).rounded())
            StderrLog.write("new task ready (\(newTaskMs)ms prewarm=\(reusedPrewarm))")

            let tFolderStart = CFAbsoluteTimeGetCurrent()
            if !mountDir.isEmpty {
                let window = try refreshedWindow(context.app, context.application)
                if canReuseFolderChip(window, mountDir: mountDir) {
                    StderrLog.write("folder chip already present")
                } else if folderButton(window) == nil {
                    // The directory is already authorized. If this Gemini build has no folder
                    // button on the new-task composer, keep going with the working-directory line.
                    StderrLog.write("no folder button; sending with working directory only")
                } else {
                    StderrLog.write("connecting folder")
                    try connectFolder(app: context.app, application: context.application, mountDir: mountDir)
                    StderrLog.write("folder connected")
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
            StderrLog.write("sending prompt")
            try writeAndSend(app: context.app, application: context.application, prompt: prompt)
            let sendMs = Int(((CFAbsoluteTimeGetCurrent() - tSendStart) * 1000).rounded())

            let tUUIDStart = CFAbsoluteTimeGetCurrent()
            StderrLog.write("prompt sent, waiting for chat id")
            let captured = try captureChatUUID(
                beforeRowID: beforeStore.maxRowID,
                beforeIDs: beforeStore.recentIDs,
                previousLatest: beforeStore.latestUUID,
                previousCount: beforeStore.latestCount
            )
            let uuidMs = Int(((CFAbsoluteTimeGetCurrent() - tUUIDStart) * 1000).rounded())
            if let reused = beforeStore.latestUUID,
               !reused.isEmpty,
               captured == reused {
                applyReusedExistingChatBaseline(chatUUID: captured, preSend: beforeStore)
            }
            commitBaseline(chatUUID: captured)
            recordSubmittedPrompt(prompt, chatUUID: captured)
            cache.clearConversationRefs()
            cache.selectedChatUUID = captured
            cache.selectedSidebarButton = nil
            let totalMs = Int(((CFAbsoluteTimeGetCurrent() - startedAt) * 1000).rounded())
            StderrLog.write("captured \(captured) timing total=\(totalMs)ms newTask=\(newTaskMs)ms folder=\(folderMs)ms model=\(modelMs)ms send=\(sendMs)ms uuid=\(uuidMs)ms")
            return captured
        }

        let tFocusStart = CFAbsoluteTimeGetCurrent()
        if !isSelectedChat(existingChatUUID, in: context.window) {
            try focusImpl(existingChatUUID)
        }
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
        StderrLog.write("followup sent timing total=\(totalMs)ms focus=\(focusMs)ms model=\(modelMs)ms baseline=\(baseMs)ms send=\(sendMs)ms")
        return existingChatUUID
    }

    func observationImpl(chatUUID: String) -> TurnObservation {
        let obsStart = CFAbsoluteTimeGetCurrent()
        lastObservedGeneration = eventMonitor.currentGeneration()
        ensureWALWatch()
        guard AXIsProcessTrusted(), let app = GeminiAX.runningApplication() else {
            return TurnObservation(markdown: "", stopVisible: false, byteSize: 0, error: "Gemini 不可用")
        }
        guard var (application, visible) = cachedWindow(for: app) else {
            return TurnObservation(markdown: "", stopVisible: false, byteSize: 0, error: "没有主窗口")
        }
        if (app.isHidden || axBool(visible, kAXMinimizedAttribute) == true) && !cache.warnedHidden {
            cache.warnedHidden = true
            StderrLog.write("warning: Gemini window is hidden or minimized; AX updates may stall")
        }
        if !chatUUID.isEmpty && !isSelectedChat(chatUUID, in: visible) {
            let now = CFAbsoluteTimeGetCurrent()
            if chatUUID != sidebarFocusRetryChat {
                sidebarFocusRetryChat = chatUUID
                sidebarFocusRetriesLeft = 2
                sidebarFocusCooldownAt = 0
            }
            if sidebarFocusRetriesLeft > 0, now - sidebarFocusCooldownAt >= 3.0 {
                sidebarFocusRetriesLeft -= 1
                sidebarFocusCooldownAt = now
                _ = try? focusImpl(chatUUID)
            }
            if let refreshed = cachedWindow(for: app) {
                application = refreshed.application
                visible = refreshed.window
            }
        } else if !chatUUID.isEmpty {
            sidebarFocusRetryChat = chatUUID
            sidebarFocusRetriesLeft = 2
            sidebarFocusCooldownAt = 0
        }
        let content = cachedContentContainer(in: visible)
        if cache.backupChecksRemaining > 0 {
            cache.backupChecksRemaining -= 1
            _ = dismissBackupFast(in: content)
        }

        let baseline = baselines[chatUUID] ?? .empty
        let replyState = turnReplyStates[chatUUID] ?? TurnReplyState()
        if Self.shouldUseLightweightAX(
            mode: replySourceMode,
            dbThoughtsEnabled: dbThoughtsEnabled,
            baselineValid: baseline.dbBaselineValid,
            emittedFromDB: replyState.emittedFromDB
        ) {
            return observationLightweight(
                chatUUID: chatUUID,
                app: app,
                application: application,
                visible: visible,
                content: content,
                obsStart: obsStart
            )
        }

        if !cache.didInitialScroll {
            if scrollContentToBottomFast(window: visible, content: content) {
                usleep(40_000)
            }
            cache.didInitialScroll = true
        }

        let ignoredPrompts = submittedPrompts[chatUUID] ?? []
        let envelope = promptEnvelope
        var live = MessageExtractor.liveTailSnapshot(
            in: visible,
            content: content,
            tailLimit: tailRowLimit,
            checkStop: false,
            ignoredPrompts: ignoredPrompts,
            promptEnvelope: envelope
        )
        if cache.lastRowCount >= 0 && live.snapshot.rowCount != cache.lastRowCount {
            if scrollContentToBottomFast(window: visible, content: content) {
                usleep(40_000)
                live = MessageExtractor.liveTailSnapshot(
                    in: visible,
                    content: content,
                    tailLimit: tailRowLimit,
                    checkStop: false,
                    ignoredPrompts: ignoredPrompts,
                    promptEnvelope: envelope
                )
            }
        }
        cache.lastRowCount = live.snapshot.rowCount
        cache.lastTailRows = live.tailRowElements

        let snap = live.snapshot
        let stopElement = findStopFast(in: visible, content: content)
        let stopVisible = stopElement != nil
        let meta = assistantMeta(chatUUID)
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
            touchSession(chatUUID)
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
            StderrLog.write("observe ms=\(obsMs) rows=\(snap.rowCount) parsed=\(live.parsedRowCount) stop=\(stopVisible) copy=\(snap.turn.hasCopyResponse)")
        }

        let axObservation = TurnObservation(
            thoughtText: view.thoughtText,
            markdown: view.markdown,
            hasCopyResponse: snap.turn.hasCopyResponse,
            stopVisible: stopVisible,
            byteSize: meta.byteSize,
            approval: approval,
            waitingForInput: snap.turn.waitingForInput,
            blocksFinish: view.blocksFinish,
            error: nil,
            replyFromDB: false,
            dbDiagnostic: nil
        )
        return dbAwareObservation(
            chatUUID: chatUUID,
            axObservation: axObservation,
            thoughtText: view.thoughtText,
            stopVisible: stopVisible,
            approval: approval,
            waitingForInput: snap.turn.waitingForInput,
            metaByteSize: meta.byteSize
        )
    }

    /// DB-backed control plane: skip Markdown/fold AX parsing and feed only stop/approval/waiting.
    private func observationLightweight(
        chatUUID: String,
        app: NSRunningApplication,
        application: AXUIElement,
        visible: AXUIElement,
        content: AXUIElement,
        obsStart: TimeInterval
    ) -> TurnObservation {
        let previousConsent = turnReplyStates[chatUUID]?.lastDBSnapshot?.hasToolConsentBlock == true
        if !cache.didInitialScroll || previousConsent {
            if scrollContentToBottomFast(window: visible, content: content) {
                usleep(40_000)
            }
            cache.didInitialScroll = true
        }

        var control = lightweightControlSnapshot(
            in: visible,
            content: content,
            tailLimit: tailRowLimit
        )
        if cache.lastRowCount >= 0 && control.rowCount != cache.lastRowCount {
            if scrollContentToBottomFast(window: visible, content: content) {
                usleep(40_000)
            }
            control = lightweightControlSnapshot(
                in: visible,
                content: content,
                tailLimit: tailRowLimit
            )
        }
        cache.lastRowCount = control.rowCount
        cache.lastTailRows = control.tailRowElements

        let stopElement = findStopFast(in: visible, content: content)
        let stopVisible = stopElement != nil
        let meta = assistantMeta(chatUUID)
        if !chatUUID.isEmpty {
            touchSession(chatUUID)
        }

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
            StderrLog.write("observe ms=\(obsMs) rows=\(control.rowCount) parsed=0 stop=\(stopVisible) copy=false lightweight=1")
        }

        var approval = control.approval
        if approval == nil && previousConsent {
            approval = findToolCard(in: visible)?.request
        }

        let axObservation = TurnObservation(
            thoughtText: "",
            markdown: "",
            hasCopyResponse: false,
            stopVisible: stopVisible,
            byteSize: meta.byteSize,
            approval: approval,
            waitingForInput: control.waitingForInput,
            blocksFinish: false,
            error: nil,
            replyFromDB: false,
            dbDiagnostic: nil,
            lightweightAX: true
        )
        let observation = dbAwareObservation(
            chatUUID: chatUUID,
            axObservation: axObservation,
            thoughtText: "",
            stopVisible: stopVisible,
            approval: approval,
            waitingForInput: control.waitingForInput,
            metaByteSize: meta.byteSize
        )
        if observation.approval == nil {
            let currentConsent = turnReplyStates[chatUUID]?.lastDBSnapshot?.hasToolConsentBlock == true
            if previousConsent || currentConsent, let fallback = findToolCard(in: visible)?.request {
                return TurnObservation(
                    thoughtText: observation.thoughtText,
                    markdown: observation.markdown,
                    hasCopyResponse: observation.hasCopyResponse,
                    stopVisible: observation.stopVisible,
                    byteSize: observation.byteSize,
                    approval: fallback,
                    waitingForInput: observation.waitingForInput,
                    blocksFinish: observation.blocksFinish,
                    error: observation.error,
                    replyFromDB: observation.replyFromDB,
                    dbDiagnostic: observation.dbDiagnostic,
                    dbCompletion: observation.dbCompletion,
                    lightweightAX: observation.lightweightAX,
                    thoughts: observation.thoughts,
                    deliveryStatus: observation.deliveryStatus,
                    wasStopped: observation.wasStopped,
                    abortReason: observation.abortReason,
                    activityBlockCount: observation.activityBlockCount,
                    operationCount: observation.operationCount,
                    hasToolConsentBlock: observation.hasToolConsentBlock,
                    hasTaskArtifacts: observation.hasTaskArtifacts,
                    rowCount: observation.rowCount,
                    latestRowPK: observation.latestRowPK,
                    unknownVarints: observation.unknownVarints
                )
            }
        }
        return observation
    }

    func checkDecrypt(
        chatUUID: String? = nil,
        allowInteraction: Bool = RuntimeConfig.keychainInteractionAllowed()
    ) -> DecryptCheckReport {
        decryptor.checkDecrypt(chatUUID: chatUUID, mode: replySourceMode, allowInteraction: allowInteraction)
    }

    func ensureWALWatch() {
        let path = chatStore.currentPath()
        if path != watchedStorePath {
            watchedStorePath = path
            walWatcher.watch(storePath: path)
        }
    }

    func dbAwareObservation(
        chatUUID: String,
        axObservation: TurnObservation,
        thoughtText: String,
        stopVisible: Bool,
        approval: ApprovalRequest?,
        waitingForInput: Bool,
        metaByteSize: Int
    ) -> TurnObservation {
        var state = turnReplyStates[chatUUID] ?? TurnReplyState()
        if replySourceMode == .ax || state.lockedToAX {
            if !chatUUID.isEmpty {
                turnReplyStates[chatUUID] = state
            }
            return axObservation
        }
        let baseline = baselines[chatUUID] ?? .empty
        if !baseline.dbBaselineValid {
            if replySourceMode == .auto && !state.lockedToAX {
                state.lockedToAX = true
                if !chatUUID.isEmpty {
                    turnReplyStates[chatUUID] = state
                }
                return axObservation
            }
            if replySourceMode == .db {
                let err = TurnObservation(
                    thoughtText: thoughtText,
                    markdown: "",
                    hasCopyResponse: axObservation.hasCopyResponse,
                    stopVisible: stopVisible,
                    byteSize: baseline.assistantByteSize,
                    approval: approval,
                    waitingForInput: waitingForInput,
                    blocksFinish: true,
                    error: "DB 基线无效，无法安全读取会话历史",
                    replyFromDB: true,
                    dbDiagnostic: "invalid-baseline"
                )
                if !chatUUID.isEmpty {
                    turnReplyStates[chatUUID] = state
                }
                return err
            }
        }
        let result = decryptor.readLatestReply(
            chatUUID: chatUUID,
            afterIndex: baseline.dbAssistantIndex,
            excludingPK: baseline.dbAssistantPK
        )
        let observation = DBTurnCoordinator.observation(
            mode: replySourceMode,
            state: &state,
            result: result,
            thoughtText: thoughtText,
            stopVisible: stopVisible,
            approval: approval,
            waitingForInput: waitingForInput,
            metaByteSize: metaByteSize,
            baselineByteSize: baseline.assistantByteSize,
            axFallback: axObservation,
            dbThoughtsEnabled: dbThoughtsEnabled
        )
        if !chatUUID.isEmpty {
            turnReplyStates[chatUUID] = state
        }
        return observation
    }

    /// Scroll the message list to the tail, then record the last assistant reply and the store cursor.
    func armBaseline(app: NSRunningApplication, application: AXUIElement, chatUUID: String) {
        guard let (_, window) = cachedWindow(for: app) else {
            armedBaseline = .empty
            armedBaselineRow = nil
            return
        }
        let content = cachedContentContainer(in: window)
        if scrollContentToBottomFast(window: window, content: content) {
            usleep(40_000)
        }
        let skipAXSnapshot = replySourceMode == .db && dbThoughtsEnabled
        let live: LiveMessageSnapshot?
        if skipAXSnapshot {
            live = nil
        } else {
            live = MessageExtractor.liveTailSnapshot(
                in: window,
                content: content,
                tailLimit: tailRowLimit,
                checkStop: false,
                ignoredPrompts: submittedPrompts[chatUUID] ?? [],
                promptEnvelope: promptEnvelope
            )
        }
        let snap = live?.snapshot
        let meta = assistantMeta(chatUUID)
        let prior = baselines[chatUUID]
        var dbIndex: Int?
        var dbPK: Int64?
        var dbValid = true
        switch latestAssistantDBMeta(chatUUID) {
        case .success(let dbMeta):
            dbIndex = dbMeta?.messageIndex
            dbPK = dbMeta?.pk
        case .failure:
            if let prior, prior.dbBaselineValid {
                dbIndex = prior.dbAssistantIndex
                dbPK = prior.dbAssistantPK
                dbValid = true
            } else {
                dbValid = false
            }
        }
        let baseline = TurnBaseline(
            answerText: (replySourceMode == .db || skipAXSnapshot) ? "" : (snap?.turn.answerText ?? ""),
            thoughtText: skipAXSnapshot ? "" : (snap?.turn.thoughtText ?? ""),
            rowCount: snap?.rowCount ?? 0,
            assistantIndex: meta.index,
            assistantByteSize: meta.byteSize,
            copyRowCount: snap?.copyRowCount ?? 0,
            dbAssistantIndex: dbIndex,
            dbAssistantPK: dbPK,
            dbBaselineValid: dbValid
        )
        armedBaseline = baseline
        armedBaselineRow = live?.latestRowElement
        cache.lastRowCount = snap?.rowCount ?? cache.lastRowCount
        StderrLog.write("baseline rows=\(baseline.rowCount) copy=\(baseline.copyRowCount) answer=\(baseline.answerText.count) index=\(baseline.assistantIndex) bytes=\(baseline.assistantByteSize) dbIndex=\(baseline.dbAssistantIndex.map(String.init) ?? "-") dbPK=\(baseline.dbAssistantPK.map(String.init) ?? "-")")
    }

    func latestAssistantDBMeta(_ chatUUID: String) -> Result<AssistantMessageMeta?, Error> {
        guard !chatUUID.isEmpty else { return .success(nil) }
        do {
            guard let meta = try chatStore.withReader({
                try $0.latestAssistantMeta(chatUUID: chatUUID)
            }) else {
                return .failure(StoreError.open("chat store unavailable"))
            }
            return .success(meta)
        } catch {
            return .failure(error)
        }
    }

    func applyReusedExistingChatBaseline(chatUUID: String, preSend: StoreSnapshot) {
        var baseline = armedBaseline ?? .empty
        guard preSend.latestAssistantMetaValid, preSend.latestUUID == chatUUID else {
            baseline.dbBaselineValid = false
            armedBaseline = baseline
            return
        }
        baseline.dbAssistantIndex = preSend.latestAssistantMeta?.messageIndex
        baseline.dbAssistantPK = preSend.latestAssistantMeta?.pk
        baseline.dbBaselineValid = true
        armedBaseline = baseline
    }

    func recordSubmittedPrompt(_ prompt: String, chatUUID: String) {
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
            touchSession(chatUUID)
        }
    }

    func commitBaseline(chatUUID: String) {
        decryptor.release(chatUUID: chatUUID)
        baselines[chatUUID] = armedBaseline ?? .empty
        if let row = armedBaselineRow {
            baselineRows[chatUUID] = row
        } else {
            baselineRows.removeValue(forKey: chatUUID)
        }
        followUps[chatUUID] = FollowUpGate()
        turnReplyStates[chatUUID] = TurnReplyState()
        touchSession(chatUUID)
        armedBaseline = nil
        armedBaselineRow = nil
    }

    /// Keeps per-conversation caches bounded so long-running processes never retain
    /// unbounded `AXUIElement` references.
    func touchSession(_ chatUUID: String) {
        guard !chatUUID.isEmpty else { return }
        sessionRecency.removeAll { $0 == chatUUID }
        sessionRecency.append(chatUUID)
        let overflow = sessionRecency.count - Self.maxCachedSessions
        guard overflow > 0 else { return }
        for key in sessionRecency.prefix(overflow) {
            baselines.removeValue(forKey: key)
            baselineRows.removeValue(forKey: key)
            followUps.removeValue(forKey: key)
            turnReplyStates.removeValue(forKey: key)
            decryptor.release(chatUUID: key)
            submittedPrompts.removeValue(forKey: key)
        }
        sessionRecency.removeFirst(overflow)
    }

    /// The message list is the tall scroll area in the content pane. `1.0` loads the newest rows.
    func scrollContentToBottomFast(window: AXUIElement, content: AXUIElement) -> Bool {
        guard let bar = cachedScrollBar(in: window, content: content).bar else { return false }
        guard MessageExtractor.contentNeedsTailScroll(axDouble(bar, kAXValueAttribute)) else { return false }
        return axSet(bar, kAXValueAttribute, NSNumber(value: 1.0) as CFTypeRef) == .success
    }

    func stopImpl() -> Bool {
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

    struct AppContext {
        var app: NSRunningApplication
        var application: AXUIElement
        var window: AXUIElement
    }

    func requireApp() throws -> AppContext {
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

    func refreshedWindow(_ app: NSRunningApplication, _ application: AXUIElement) throws -> AXUIElement {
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

    func updateCachedWindow(_ current: AXUIElement) {
        if let existing = cache.window, !axSame(existing, current) {
            cache.clearWindowRefs()
        }
        cache.window = current
    }

    func cachedWindow(for app: NSRunningApplication) -> (application: AXUIElement, window: AXUIElement)? {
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

    func cachedContentContainer(in window: AXUIElement) -> AXUIElement {
        if let cached = cache.contentContainer, axIsValid(cached) {
            return cached
        }
        if let found = GeminiAX.contentContainer(in: window) {
            cache.contentContainer = found
            return found
        }
        return window
    }

    func cachedSidebarContainer(in window: AXUIElement) -> AXUIElement? {
        if let cached = cache.sidebarContainer, axIsValid(cached) {
            return cached
        }
        let found = GeminiAX.sidebarContainer(in: window)
        cache.sidebarContainer = found
        return found
    }

    func cachedScrollBar(in window: AXUIElement, content: AXUIElement) -> (area: AXUIElement?, bar: AXUIElement?) {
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

    func cachedComposer(in window: AXUIElement) -> AXUIElement? {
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

    func composerParentContainer(from composer: AXUIElement) -> AXUIElement? {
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

    struct StoreSnapshot {
        var maxRowID: Int64
        var recentIDs: Set<String>
        var latestUUID: String?
        var latestCount: Int
        var latestAssistantMeta: AssistantMessageMeta?
        var latestAssistantMetaValid: Bool
    }

    func snapshotStoreBeforeNewChat() -> StoreSnapshot {
        let result: StoreSnapshot? = try? chatStore.withReader { reader in
            let maxID = (try? reader.maxChatRowID()) ?? 0
            let recent = Set(((try? reader.recentChats(limit: 200)) ?? []).map(\.chatUUID))
            let latest = try? reader.latestChatUUID()
            let count = latest.flatMap { id in try? reader.messageCount(chatUUID: id) } ?? 0
            var assistantMeta: AssistantMessageMeta?
            var assistantMetaValid = true
            if let latest, !latest.isEmpty {
                do {
                    assistantMeta = try reader.latestAssistantMeta(chatUUID: latest)
                    assistantMetaValid = true
                } catch {
                    assistantMetaValid = false
                }
            }
            return StoreSnapshot(
                maxRowID: maxID,
                recentIDs: recent,
                latestUUID: latest,
                latestCount: count,
                latestAssistantMeta: assistantMeta,
                latestAssistantMetaValid: assistantMetaValid
            )
        }
        return result ?? StoreSnapshot(
            maxRowID: 0,
            recentIDs: [],
            latestUUID: nil,
            latestCount: 0,
            latestAssistantMeta: nil,
            latestAssistantMetaValid: false
        )
    }

    func assistantMeta(_ chatUUID: String) -> (index: Int, byteSize: Int) {
        guard !chatUUID.isEmpty else { return (0, 0) }
        let meta: (Int, Int)? = try? chatStore.withReader { reader in
            guard let assistant = try reader.latestTurns(chatUUID: chatUUID).assistant else {
                return (0, 0)
            }
            return (assistant.index, assistant.byteSize)
        }
        return meta ?? (0, 0)
    }

    func captureChatUUID(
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

    func writeAndSend(app: NSRunningApplication, application: AXUIElement, prompt: String) throws {
        try preservingFocus("writeAndSend", settleMs: 40) {
            try writeAndSendImpl(app: app, application: application, prompt: prompt)
        }
    }

    func writeAndSendImpl(app: NSRunningApplication, application: AXUIElement, prompt: String) throws {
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

    static let idScanAttributes: CFArray = [
        kAXRoleAttribute,
        "AXIdentifier",
        kAXChildrenAttribute,
    ] as CFArray

    func findIdentifier(_ target: String, in element: AXUIElement, maxDepth: Int, depth: Int = 0) -> AXUIElement? {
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

    func findStopFast(in window: AXUIElement, content: AXUIElement) -> AXUIElement? {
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

    func waitUntil(_ timeout: TimeInterval, intervalUs: useconds_t = 30_000, _ body: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if body() { return true }
            usleep(intervalUs)
        }
        return body()
    }
}
