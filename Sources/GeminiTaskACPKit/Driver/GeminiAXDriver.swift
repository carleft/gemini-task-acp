import AppKit
import ApplicationServices
import Darwin
import Foundation

/// Pre-submit DB row cursors for one chat. Used by cancel decisions so the previous
/// turn's completed assistant row cannot be mistaken for the new turn's terminal row.
struct StopTurnBaseline: Equatable {
    var userPK: Int64
    var assistantPK: Int64
    var valid: Bool = true
}

enum StopConversationCoordinator {
    /// P2.1: Pure decision helper for whether a conversation is already in a DB-confirmed
    /// terminal state so `stopConversation` can skip AX focus + stop.
    ///
    /// When `baseline` is present (this process submitted the current turn), the DB must
    /// show progress past that baseline: a newer user row landed and a newer assistant row
    /// reached a terminal state. Otherwise the previous turn's completed assistant row
    /// would look terminal while the new user row is still waiting to flush.
    static func isDBTerminal(
        latestUserMeta: MessageMeta?,
        latestAssistantMeta: AssistantMessageMeta?,
        latestAssistantResult: DBReplyReadResult,
        baseline: StopTurnBaseline? = nil
    ) -> Bool {
        guard let assistant = latestAssistantMeta else { return false }
        if let baseline {
            guard baseline.valid else { return false }
            guard let user = latestUserMeta, user.pk > baseline.userPK else { return false }
            guard assistant.pk > baseline.assistantPK, assistant.pk > user.pk else { return false }
        }
        if let user = latestUserMeta {
            if user.messageIndex > assistant.messageIndex
                || (user.messageIndex == assistant.messageIndex && user.pk > assistant.pk) {
                return false
            }
        }
        guard case .decrypted(let snapshot) = latestAssistantResult else {
            return false
        }
        guard snapshot.pk == assistant.pk else { return false }
        let terminalSignal = snapshot.completionSignal == .complete
            || snapshot.completionSignal == .stopped
            || snapshot.wasStopped
        return terminalSignal
            && snapshot.pendingActionCard == nil
            && !snapshot.waitingForUser
            && !snapshot.hasToolConsentBlock
    }

    static func shouldSkipAXStop(
        chatUUID: String,
        chatStore: PersistentChatStore,
        decryptor: ChatMessageDecryptor,
        baseline: StopTurnBaseline? = nil
    ) -> Bool {
        guard !chatUUID.isEmpty else { return false }
        guard let pair = try? chatStore.withReader({ reader -> (assistant: AssistantMessageMeta?, user: MessageMeta?) in
            let assistant = try reader.latestAssistantMeta(chatUUID: chatUUID)
            let user = try reader.latestUserMeta(chatUUID: chatUUID)
            return (assistant, user)
        }) else {
            return false
        }
        guard let assistant = pair.assistant else { return false }
        let result = decryptor.readLatestAssistantSnapshot(chatUUID: chatUUID)
        return isDBTerminal(
            latestUserMeta: pair.user,
            latestAssistantMeta: assistant,
            latestAssistantResult: result,
            baseline: baseline
        )
    }

    static func stop(
        chatUUID: String,
        isAlreadyTerminal: () -> Bool,
        performAXStop: () -> Bool
    ) -> Bool {
        if !chatUUID.isEmpty && isAlreadyTerminal() {
            return true
        }
        return performAXStop()
    }
}

enum SendConfirmCoordinator {
    /// P2.2: Wait for send confirmation without scanning for backup popups on the happy path.
    /// Only if initial confirmation times out, attempt `dismissBackup` once and run a short
    /// post-dismiss confirmation wait.
    @discardableResult
    static func confirmSend(
        waitPrimary: () -> Bool,
        dismissBackup: () -> Bool,
        waitAfterDismiss: () -> Bool
    ) -> Bool {
        if waitPrimary() {
            return true
        }
        if dismissBackup() {
            return waitAfterDismiss()
        }
        return false
    }
}

final class LiveGeminiAXDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.20
    let fastPollInterval: TimeInterval = 0.10
    var supportsAXImageExport: Bool { true }
    static let signInMessage = "Gemini.app 尚未登录。请先打开 Gemini 并登录，再重试。"
    let queue = DispatchQueue(label: "gemini-task-acp.ax")
    let marker = DispatchSpecificKey<Bool>()
    let keystore: KeyProviding
    let chatStore: PersistentChatStore
    let decryptor: ChatMessageDecryptor
    let sessions: SessionStore?
    let eventMonitor = WALEventSignal()
    lazy var walWatcher = WALWatcher { [weak self] in
        self?.eventMonitor.signal()
    }
    var watchedStorePath = ""
    var baselines: [String: TurnBaseline] = [:]
    var lastSubmittedBaselineByChat: [String: StopTurnBaseline] = [:]
    var turnReplyStates: [String: TurnReplyState] = [:]
    var sessionRecency: [String] = []
    static let maxCachedSessions = 64
    var armedBaseline: TurnBaseline?
    var lastObservedGeneration: UInt64 = 0
    var cache = AXCache()
    var lastImageExportDiagnostics = ""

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
        var selectedChatUUID = ""
        var selectedSidebarButton: AXUIElement?
        var warnedHidden = false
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
        }

        mutating func clearConversationRefs() {
            messageScrollArea = nil
            verticalScrollBar = nil
            composer = nil
            composerContainer = nil
            stopButton = nil
            modelButton = nil
            cachedModelName = nil
            warnedHidden = false
        }
    }

    init(
        keystore: KeyProviding = ArgoKeystore(allowInteraction: RuntimeConfig.keychainInteractionAllowed()),
        chatStore: PersistentChatStore = PersistentChatStore(),
        sessions: SessionStore? = nil
    ) {
        self.keystore = keystore
        self.chatStore = chatStore
        self.sessions = sessions
        self.decryptor = ChatMessageDecryptor(
            chatStore: chatStore,
            keystore: keystore,
            aliasProvider: { AccountResolver.resolveStore().alias }
        )
        queue.setSpecific(key: marker, value: true)
    }

    deinit {
        walWatcher.stop()
        eventMonitor.stop()
    }

    func health() -> EnvironmentReport {
        sync { healthImpl() }
    }

    func setKeychainInteractionHandler(_ handler: ((KeychainInteractionPhase) -> Void)?) {
        keystore.setInteractionHandler(handler)
    }

    func currentModelName() -> String? {
        let plistModel = ModelCatalog.currentModelFromPlist()
        if let exact = RuntimeConfig.cleaned(plistModel) { return exact }
        return sync {
            let now = CFAbsoluteTimeGetCurrent()
            var readFromAX = false
            let resolved = ModelCatalog.resolveLiveModel(
                plistModel: nil,
                cachedModel: cache.cachedModelName,
                cachedAge: now - cache.cachedModelAt,
                readAX: {
                    readFromAX = true
                    guard let app = GeminiAX.runningApplication(),
                          let (_, window) = self.cachedWindow(for: app) else {
                        return nil
                    }
                    return self.readModelName(window: window)
                }
            )
            if readFromAX, let live = RuntimeConfig.cleaned(resolved) {
                cache.cachedModelName = live
                cache.cachedModelAt = CFAbsoluteTimeGetCurrent()
            }
            return resolved
        }
    }

    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        try submit(existingChatUUID: existingChatUUID, mountDir: mountDir, model: model, prompt: prompt, attachments: [])
    }

    func submit(
        existingChatUUID: String,
        mountDir: String,
        model: String,
        prompt: String,
        attachments: [PromptAttachment]
    ) throws -> String {
        try sync {
            try submitImpl(
                existingChatUUID: existingChatUUID,
                mountDir: mountDir,
                model: model,
                prompt: prompt,
                attachments: attachments
            )
        }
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
        }
    }

    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
        sync { resolveToolImpl(chatUUID: chatUUID, allow: allow, expected: expected) }
    }

    func stopConversation(chatUUID: String) -> Bool {
        eventMonitor.signal()
        return sync {
            StopConversationCoordinator.stop(
                chatUUID: chatUUID,
                isAlreadyTerminal: {
                    let skip = StopConversationCoordinator.shouldSkipAXStop(
                        chatUUID: chatUUID,
                        chatStore: self.chatStore,
                        decryptor: self.decryptor,
                        baseline: self.lastSubmittedBaselineByChat[chatUUID]
                    )
                    if skip {
                        StderrLog.write("stopConversation skipped AX (db already terminal) chat=\(chatUUID)")
                    }
                    return skip
                },
                performAXStop: {
                    if !chatUUID.isEmpty {
                        _ = try? self.focusImpl(chatUUID)
                    }
                    return self.preservingFocus("stopConversation") { self.stopImpl() }
                }
            )
        }
    }

    func exportGeneratedImage(
        chatUUID: String,
        image: DecodedGeneratedImage,
        excludedCardIdentifiers: Set<String>,
        shouldCancel: @escaping () -> Bool
    ) -> ExportedGeneratedImage? {
        exportGeneratedImage(
            chatUUID: chatUUID,
            image: image,
            excludedCardIdentifiers: excludedCardIdentifiers,
            address: nil,
            minConversationImageIndex: 0,
            shouldCancel: shouldCancel
        )
    }

    func exportGeneratedImage(
        chatUUID: String,
        image: DecodedGeneratedImage,
        excludedCardIdentifiers: Set<String>,
        address: DBImageAddress?,
        minConversationImageIndex: Int,
        shouldCancel: @escaping () -> Bool
    ) -> ExportedGeneratedImage? {
        sync {
            exportGeneratedImageImpl(
                chatUUID: chatUUID,
                image: image,
                excludedCardIdentifiers: excludedCardIdentifiers,
                address: address,
                minConversationImageIndex: minConversationImageIndex,
                shouldCancel: shouldCancel
            )
        }
    }

    func computeImageAddress(chatUUID: String, messagePK: Int64, imageSlotKey: String) -> DBImageAddress? {
        sync { decryptor.computeImageAddress(chatUUID: chatUUID, messagePK: messagePK, imageSlotKey: imageSlotKey) }
    }

    func conversationImageCount(chatUUID: String, upToInclusivePK: Int64?) -> Int? {
        sync { decryptor.conversationImageCount(chatUUID: chatUUID, upToInclusivePK: upToInclusivePK) }
    }

    func turnBaselineAssistantPK(chatUUID: String) -> Int64? {
        sync { baselines[chatUUID]?.dbAssistantPK }
    }

    func lastImageExportLogFields() -> String {
        sync { lastImageExportDiagnostics }
    }

    func releaseSession(chatUUID: String) {
        guard !chatUUID.isEmpty else { return }
        sync {
            baselines.removeValue(forKey: chatUUID)
            lastSubmittedBaselineByChat.removeValue(forKey: chatUUID)
            turnReplyStates.removeValue(forKey: chatUUID)
            decryptor.release(chatUUID: chatUUID)
            sessionRecency.removeAll { $0 == chatUUID }
            if cache.selectedChatUUID == chatUUID {
                cache.selectedChatUUID = ""
                cache.selectedSidebarButton = nil
            }
        }
    }

    func sync<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: marker) == true {
            return try body()
        }
        return try queue.sync(execute: body)
    }

    func submitImpl(
        existingChatUUID: String,
        mountDir: String,
        model: String,
        prompt: String,
        attachments: [PromptAttachment] = []
    ) throws -> String {
        let startedAt = CFAbsoluteTimeGetCurrent()
        StderrLog.write("submit begin existing=\(existingChatUUID.isEmpty ? "new" : existingChatUUID) mount=\(mountDir) attachments=\(attachments.count)")
        let context = try requireApp()
        if signInScreenVisible(application: context.application, window: context.window) {
            throw DriverError(message: Self.signInMessage)
        }
        ensureWALWatch()

        if existingChatUUID.isEmpty {
            let beforeStore = try snapshotStoreBeforeNewChat()
            let tNewTaskStart = CFAbsoluteTimeGetCurrent()
            try startNewTask(application: context.application, window: context.window)
            let newTaskMs = Int(((CFAbsoluteTimeGetCurrent() - tNewTaskStart) * 1000).rounded())
            StderrLog.write("new task ready (\(newTaskMs)ms)")

            let tModelStart = CFAbsoluteTimeGetCurrent()
            let window = try refreshedWindow(context.app, context.application)
            try selectModelIfNeeded(application: context.application, window: window, target: model)
            let modelMs = Int(((CFAbsoluteTimeGetCurrent() - tModelStart) * 1000).rounded())

            // Brand new task starts empty — no prior assistant/user row to exclude,
            // but still bind replies to the new user row and reject stale backfills.
            armedBaseline = TurnBaseline(
                assistantByteSize: 0,
                requireNewUserRow: true,
                turnStartedAt: Date().timeIntervalSince1970
            )

            let tSendStart = CFAbsoluteTimeGetCurrent()
            var attachedRoots: [AXUIElement] = []
            var attachedBaseline = 0
            var attachmentChipBaseline = 0
            if !attachments.isEmpty {
                if let (_, window) = cachedWindow(for: context.app),
                   let composer = cachedComposer(in: window) {
                    attachedRoots = composerAttachmentRoots(from: composer)
                    attachedBaseline = countAttachmentChips(in: attachedRoots)
                }
                try attachImages(app: context.app, application: context.application, attachments: attachments)
                if !attachedRoots.isEmpty {
                    attachmentChipBaseline = countAttachmentChips(in: attachedRoots)
                }
            }
            StderrLog.write("sending prompt")
            do {
                try writeAndSend(
                    app: context.app,
                    application: context.application,
                    prompt: prompt,
                    hasAttachments: !attachments.isEmpty,
                    attachmentRoots: attachedRoots,
                    attachmentChipBaseline: attachmentChipBaseline
                )
            } catch {
                if !attachments.isEmpty, !attachedRoots.isEmpty {
                    bestEffortRemoveAddedChips(
                        in: attachedRoots,
                        baselineAtStart: attachedBaseline,
                        count: attachments.count
                    )
                }
                throw error
            }
            let sendMs = Int(((CFAbsoluteTimeGetCurrent() - tSendStart) * 1000).rounded())

            let tUUIDStart = CFAbsoluteTimeGetCurrent()
            StderrLog.write("prompt sent, waiting for chat id")
            let captured = try captureChatUUID(
                before: beforeStore.bindingSnapshot,
                previousLatest: beforeStore.latestUUID,
                turnStartedAt: Date()
            )
            let uuidMs = Int(((CFAbsoluteTimeGetCurrent() - tUUIDStart) * 1000).rounded())
            if let reused = beforeStore.latestUUID,
               !reused.isEmpty,
               captured == reused {
                applyReusedExistingChatBaseline(chatUUID: captured, preSend: beforeStore)
                let armed = armedBaseline ?? .empty
                lastSubmittedBaselineByChat[captured] = StopTurnBaseline(
                    userPK: armed.dbUserPK ?? 0,
                    assistantPK: armed.dbAssistantPK ?? 0,
                    valid: armed.dbBaselineValid
                )
            } else {
                lastSubmittedBaselineByChat[captured] = StopTurnBaseline(userPK: 0, assistantPK: 0)
            }
            commitBaseline(chatUUID: captured)
            cache.clearConversationRefs()
            cache.selectedChatUUID = captured
            cache.selectedSidebarButton = nil
            let totalMs = Int(((CFAbsoluteTimeGetCurrent() - startedAt) * 1000).rounded())
            StderrLog.write("captured \(captured) timing total=\(totalMs)ms newTask=\(newTaskMs)ms model=\(modelMs)ms send=\(sendMs)ms uuid=\(uuidMs)ms")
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
        lastSubmittedBaselineByChat[existingChatUUID] = armBaseline(chatUUID: existingChatUUID)
        let baseMs = Int(((CFAbsoluteTimeGetCurrent() - tBaseStart) * 1000).rounded())
        let tSendStart = CFAbsoluteTimeGetCurrent()
        var attachedRoots: [AXUIElement] = []
        var attachedBaseline = 0
        var attachmentChipBaseline = 0
        if !attachments.isEmpty {
            if let (_, window) = cachedWindow(for: context.app),
               let composer = cachedComposer(in: window) {
                attachedRoots = composerAttachmentRoots(from: composer)
                attachedBaseline = countAttachmentChips(in: attachedRoots)
            }
            try attachImages(app: context.app, application: context.application, attachments: attachments)
            if !attachedRoots.isEmpty {
                attachmentChipBaseline = countAttachmentChips(in: attachedRoots)
            }
        }
        do {
            try writeAndSend(
                app: context.app,
                application: context.application,
                prompt: prompt,
                hasAttachments: !attachments.isEmpty,
                attachmentRoots: attachedRoots,
                attachmentChipBaseline: attachmentChipBaseline
            )
        } catch {
            if !attachments.isEmpty, !attachedRoots.isEmpty {
                bestEffortRemoveAddedChips(
                    in: attachedRoots,
                    baselineAtStart: attachedBaseline,
                    count: attachments.count
                )
            }
            throw error
        }
        let sendMs = Int(((CFAbsoluteTimeGetCurrent() - tSendStart) * 1000).rounded())
        commitBaseline(chatUUID: existingChatUUID)
        let totalMs = Int(((CFAbsoluteTimeGetCurrent() - startedAt) * 1000).rounded())
        StderrLog.write("followup sent timing total=\(totalMs)ms focus=\(focusMs)ms model=\(modelMs)ms baseline=\(baseMs)ms send=\(sendMs)ms")
        return existingChatUUID
    }

    func observationImpl(chatUUID: String) -> TurnObservation {
        lastObservedGeneration = eventMonitor.currentGeneration()
        ensureWALWatch()
        guard GeminiAX.runningApplication() != nil else {
            return TurnObservation(markdown: "", stopVisible: false, byteSize: 0, error: "Gemini.app 没有在运行")
        }
        let observation = dbAwareObservation(chatUUID: chatUUID)
        if !chatUUID.isEmpty {
            touchSession(chatUUID)
        }
        return observation
    }

    func checkDecrypt(
        chatUUID: String? = nil,
        allowInteraction: Bool = RuntimeConfig.keychainInteractionAllowed()
    ) -> DecryptCheckReport {
        decryptor.checkDecrypt(chatUUID: chatUUID, allowInteraction: allowInteraction)
    }

    func ensureWALWatch() {
        let path = chatStore.currentPath()
        if path != watchedStorePath {
            watchedStorePath = path
            walWatcher.watch(storePath: path)
        }
    }

    func dbAwareObservation(chatUUID: String) -> TurnObservation {
        var state = turnReplyStates[chatUUID] ?? TurnReplyState()
        let baseline = baselines[chatUUID] ?? .empty
        if !baseline.dbBaselineValid {
            let err = TurnObservation(
                markdown: "",
                stopVisible: true,
                byteSize: baseline.assistantByteSize,
                blocksFinish: true,
                error: "DB 基线无效，无法安全读取会话历史",
                replyFromDB: true,
                dbDiagnostic: "invalid-baseline",
                dbCompletion: .streaming
            )
            if !chatUUID.isEmpty {
                turnReplyStates[chatUUID] = state
            }
            return err
        }
        let result = decryptor.readLatestReply(
            chatUUID: chatUUID,
            afterIndex: baseline.dbAssistantIndex,
            excludingPK: baseline.dbAssistantPK,
            afterUserIndex: baseline.dbUserIndex,
            excludingUserPK: baseline.dbUserPK,
            requireNewUserRow: baseline.requireNewUserRow,
            turnStartedAt: baseline.turnStartedAt
        )
        let readUserRowConfirmed: Bool
        if case .noNewRow(let confirmed) = result {
            readUserRowConfirmed = confirmed
        } else {
            readUserRowConfirmed = false
        }
        let userRowConfirmed = state.userRowConfirmed
            || readUserRowConfirmed
            || confirmedUserRow(chatUUID: chatUUID, baseline: baseline)
        let turnStartedAtAbsolute = baseline.turnStartedAt.map {
            $0 - Date.timeIntervalBetween1970AndReferenceDate
        }
        let observation = DBTurnCoordinator.observation(
            state: &state,
            result: result,
            baselineByteSize: baseline.assistantByteSize,
            userRowConfirmed: userRowConfirmed,
            turnStartedAt: turnStartedAtAbsolute
        )
        if !chatUUID.isEmpty {
            turnReplyStates[chatUUID] = state
        }
        return observation
    }

    /// Record the last assistant and user store cursors. Zero AX calls and zero scrolling.
    /// Returns the fresh pre-send DB cursors (invalid when the DB read failed).
    @discardableResult
    func armBaseline(chatUUID: String) -> StopTurnBaseline {
        let meta = assistantMeta(chatUUID)
        let prior = baselines[chatUUID]
        var dbIndex: Int?
        var dbPK: Int64?
        var dbUserIndex: Int?
        var dbUserPK: Int64?
        var dbValid = true
        var submittedBaseline = StopTurnBaseline(userPK: 0, assistantPK: 0, valid: false)
        switch latestTurnDBMetas(chatUUID) {
        case .success(let pair):
            dbIndex = pair.assistant?.messageIndex
            dbPK = pair.assistant?.pk
            dbUserIndex = pair.user?.messageIndex
            dbUserPK = pair.user?.pk
            submittedBaseline = StopTurnBaseline(
                userPK: pair.user?.pk ?? 0,
                assistantPK: pair.assistant?.pk ?? 0
            )
        case .failure:
            if let prior, prior.dbBaselineValid {
                dbIndex = prior.dbAssistantIndex
                dbPK = prior.dbAssistantPK
                dbUserIndex = prior.dbUserIndex
                dbUserPK = prior.dbUserPK
                dbValid = true
            } else {
                dbValid = false
            }
        }
        let baseline = TurnBaseline(
            assistantByteSize: meta.byteSize,
            dbAssistantIndex: dbIndex,
            dbAssistantPK: dbPK,
            dbUserIndex: dbUserIndex,
            dbUserPK: dbUserPK,
            requireNewUserRow: true,
            turnStartedAt: Date().timeIntervalSince1970,
            dbBaselineValid: dbValid
        )
        armedBaseline = baseline
        StderrLog.write("baseline bytes=\(baseline.assistantByteSize) dbIndex=\(baseline.dbAssistantIndex.map(String.init) ?? "-") dbPK=\(baseline.dbAssistantPK.map(String.init) ?? "-") userIndex=\(baseline.dbUserIndex.map(String.init) ?? "-") userPK=\(baseline.dbUserPK.map(String.init) ?? "-")")
        return submittedBaseline
    }

    func latestTurnDBMetas(_ chatUUID: String) -> Result<(assistant: AssistantMessageMeta?, user: MessageMeta?), Error> {
        guard !chatUUID.isEmpty else { return .success((nil, nil)) }
        do {
            guard let pair = try chatStore.withReader({ reader -> (AssistantMessageMeta?, MessageMeta?) in
                let assistant = try reader.latestAssistantMeta(chatUUID: chatUUID)
                let user = try reader.latestUserMeta(chatUUID: chatUUID)
                return (assistant, user)
            }) else {
                return .failure(StoreError.open("chat store unavailable"))
            }
            return .success(pair)
        } catch {
            return .failure(error)
        }
    }

    func latestAssistantDBMeta(_ chatUUID: String) -> Result<AssistantMessageMeta?, Error> {
        latestTurnDBMetas(chatUUID).map(\.assistant)
    }

    func applyReusedExistingChatBaseline(chatUUID: String, preSend: StoreSnapshot) {
        var baseline = armedBaseline ?? .empty
        guard preSend.latestAssistantMetaValid, preSend.latestUserMetaValid, preSend.latestUUID == chatUUID else {
            baseline.dbBaselineValid = false
            armedBaseline = baseline
            return
        }
        baseline.dbAssistantIndex = preSend.latestAssistantMeta?.messageIndex
        baseline.dbAssistantPK = preSend.latestAssistantMeta?.pk
        baseline.dbUserIndex = preSend.latestUserMeta?.messageIndex
        baseline.dbUserPK = preSend.latestUserMeta?.pk
        baseline.requireNewUserRow = true
        baseline.turnStartedAt = baseline.turnStartedAt ?? Date().timeIntervalSince1970
        baseline.dbBaselineValid = true
        armedBaseline = baseline
    }

    func commitBaseline(chatUUID: String) {
        decryptor.release(chatUUID: chatUUID)
        baselines[chatUUID] = armedBaseline ?? .empty
        var replyState = TurnReplyState()
        replyState.noNewRowWaitStartedAt = CFAbsoluteTimeGetCurrent()
        turnReplyStates[chatUUID] = replyState
        touchSession(chatUUID)
        armedBaseline = nil
    }

    /// Keeps per-conversation caches bounded so long-running processes never retain
    /// unbounded decrypt/baseline state.
    func touchSession(_ chatUUID: String) {
        guard !chatUUID.isEmpty else { return }
        sessionRecency.removeAll { $0 == chatUUID }
        sessionRecency.append(chatUUID)
        let overflow = sessionRecency.count - Self.maxCachedSessions
        guard overflow > 0 else { return }
        for key in sessionRecency.prefix(overflow) {
            baselines.removeValue(forKey: key)
            lastSubmittedBaselineByChat.removeValue(forKey: key)
            turnReplyStates.removeValue(forKey: key)
            decryptor.release(chatUUID: key)
        }
        sessionRecency.removeFirst(overflow)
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
        let sidebar = cachedSidebarContainer(in: window)
        var areas: [AXUIElement] = []
        axFindAll(content, maxDepth: 8, where: { element in
            guard axString(element, kAXRoleAttribute) == "AXScrollArea" else { return false }
            if let sidebar, axSame(element, sidebar) || axHasAncestor(element, matching: sidebar) {
                return false
            }
            var outline: [AXUIElement] = []
            axFindAll(element, maxDepth: 4, where: { axString($0, kAXRoleAttribute) == "AXOutline" }, into: &outline)
            return outline.isEmpty
        }, into: &areas)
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
        var latestUserMeta: MessageMeta? = nil
        var latestUserMetaValid: Bool = true
        var maxMessagePK: Int64 = 0
        var emptyChatUUIDs: Set<String> = []

        var bindingSnapshot: NewChatStoreSnapshot {
            NewChatStoreSnapshot(
                maxChatRowID: maxRowID,
                allChatUUIDs: recentIDs,
                maxMessagePK: maxMessagePK,
                emptyChatUUIDs: emptyChatUUIDs
            )
        }
    }

    func snapshotStoreBeforeNewChat(binding: NewChatStoreSnapshot? = nil) throws -> StoreSnapshot {
        guard let snapshot = try chatStore.withReader({ reader -> StoreSnapshot in
            let captured = try binding ?? reader.newChatStoreSnapshot()
            let latest = try? reader.latestChatUUID()
            let count = latest.flatMap { id in try? reader.messageCount(chatUUID: id) } ?? 0
            var assistantMeta: AssistantMessageMeta?
            var assistantMetaValid = true
            var userMeta: MessageMeta?
            var userMetaValid = true
            if let latest, !latest.isEmpty {
                do {
                    assistantMeta = try reader.latestAssistantMeta(chatUUID: latest)
                    assistantMetaValid = true
                } catch {
                    assistantMetaValid = false
                }
                do {
                    userMeta = try reader.latestUserMeta(chatUUID: latest)
                    userMetaValid = true
                } catch {
                    userMetaValid = false
                }
            }
            return StoreSnapshot(
                maxRowID: captured.maxChatRowID,
                recentIDs: captured.allChatUUIDs,
                latestUUID: latest,
                latestCount: count,
                latestAssistantMeta: assistantMeta,
                latestAssistantMetaValid: assistantMetaValid,
                latestUserMeta: userMeta,
                latestUserMetaValid: userMetaValid,
                maxMessagePK: captured.maxMessagePK,
                emptyChatUUIDs: captured.emptyChatUUIDs
            )
        }) else {
            throw DriverError(message: "无法读取 Gemini 会话数据库快照。")
        }
        return snapshot
    }

    func confirmedUserRow(chatUUID: String, baseline: TurnBaseline) -> Bool {
        guard !chatUUID.isEmpty else { return false }
        let afterPK = baseline.dbUserPK ?? 0
        let minCreated: Double?
        if let started = baseline.turnStartedAt {
            minCreated = Date(timeIntervalSince1970: started).timeIntervalSinceReferenceDate
                - NewChatBindingSupport.backfillToleranceSeconds
        } else {
            minCreated = nil
        }
        let found: Bool = (try? chatStore.withReader { reader in
            let rows = try reader.newUserMessageChats(
                afterMessagePK: afterPK,
                minCreatedTimestamp: minCreated
            )
            return rows.contains(where: { $0.chatUUID == chatUUID })
        }) ?? false
        return found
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
        before: NewChatStoreSnapshot,
        previousLatest: String?,
        turnStartedAt: Date
    ) throws -> String {
        let startedAt = CFAbsoluteTimeGetCurrent()
        let deadline = startedAt + 8
        var lastSidebarCheck = startedAt
        let minCreated = NewChatBindingSupport.minCreatedTimestamp(turnStartedAt: turnStartedAt)
        while CFAbsoluteTimeGetCurrent() < deadline {
            let gen = eventMonitor.currentGeneration()
            let now = CFAbsoluteTimeGetCurrent()
            let elapsed = now - startedAt
            let remaining = deadline - now
            let allowPriority2 = elapsed >= 0.45
            let allowPriority2WithoutMessages = remaining <= 0.6
            let allowSidebarFallback = elapsed >= 0.45 && now - lastSidebarCheck >= 0.25
            if allowSidebarFallback {
                lastSidebarCheck = now
            }
            if let chosen = selectCapturedChatUUID(
                before: before,
                minCreatedTimestamp: minCreated,
                allowPriority2: allowPriority2,
                allowPriority2WithoutMessages: allowPriority2WithoutMessages,
                allowSidebarFallback: allowSidebarFallback,
                allowAmbiguousFallback: false,
                performSidebarAX: true,
                deadline: deadline
            ) {
                return chosen
            }
            if remaining <= 0 { break }
            eventMonitor.wait(after: gen, timeout: min(0.05, remaining), coalesce: 0.005)
        }
        if let chosen = selectCapturedChatUUID(
            before: before,
            minCreatedTimestamp: minCreated,
            allowPriority2: true,
            allowPriority2WithoutMessages: true,
            allowSidebarFallback: true,
            allowAmbiguousFallback: true,
            performSidebarAX: false,
            deadline: deadline
        ) {
            return chosen
        }
        if let previousLatest,
           before.emptyChatUUIDs.contains(previousLatest) {
            let recentUser: Bool = (try? chatStore.withReader { reader in
                try reader.newUserMessageChats(
                    afterMessagePK: before.maxMessagePK,
                    minCreatedTimestamp: minCreated
                ).contains(where: { $0.chatUUID == previousLatest })
            }) ?? false
            if recentUser {
                return previousLatest
            }
        }
        throw DriverError(message: "发送后没有看到新的 ZCHATUUID。为避免重复发送，没有再点一次发送。")
    }

    func selectCapturedChatUUID(
        before: NewChatStoreSnapshot,
        minCreatedTimestamp: Double,
        allowPriority2: Bool,
        allowPriority2WithoutMessages: Bool,
        allowSidebarFallback: Bool,
        allowAmbiguousFallback: Bool,
        performSidebarAX: Bool,
        deadline: CFAbsoluteTime
    ) -> String? {
        let loaded: (
            messages: [NewUserMessageCandidate],
            rows: [NewChatRowCandidate]
        )? = try? chatStore.withReader { reader in
            (
                try reader.newUserMessageChats(
                    afterMessagePK: before.maxMessagePK,
                    minCreatedTimestamp: minCreatedTimestamp
                ),
                try reader.chats(afterRowID: before.maxChatRowID)
            )
        }
        let messages = loaded?.messages ?? []
        let rows = loaded?.rows ?? []
        let messageChatUUIDs = Set(messages.map(\.chatUUID))
        let bindingCandidateUUIDs: Set<String> = {
            var ids = messageChatUUIDs
            for row in rows where row.chatRowID > before.maxChatRowID {
                ids.insert(row.chatUUID)
            }
            return ids
        }()
        let axPlan = NewChatBindingSupport.captureAXRequirement(
            before: before,
            newUserMessages: messages,
            newChatRows: rows,
            prewarmedPlaceholderUUID: nil,
            allowPriority2: allowPriority2,
            allowPriority2WithoutMessages: allowPriority2WithoutMessages,
            allowSidebarFallback: allowSidebarFallback
        )

        func dbOnly(selectedSidebarUUID: String?) -> String? {
            NewChatBindingSupport.selectNewChatUUID(
                before: before,
                newUserMessages: messages,
                newChatRows: rows,
                sidebar: [],
                prewarmedPlaceholderUUID: nil,
                selectedSidebarUUID: selectedSidebarUUID,
                allowPriority2: allowPriority2,
                allowPriority2WithoutMessages: allowPriority2WithoutMessages,
                allowSidebarFallback: false,
                allowAmbiguousFallback: allowAmbiguousFallback
            )
        }

        if axPlan == .none {
            return dbOnly(selectedSidebarUUID: nil)
        }

        if !performSidebarAX {
            return dbOnly(selectedSidebarUUID: nil)
        }

        guard let app = GeminiAX.runningApplication(),
              let (_, window) = cachedWindow(for: app) else {
            return nil
        }
        let container = cachedSidebarContainer(in: window)

        switch axPlan {
        case .none:
            return dbOnly(selectedSidebarUUID: nil)

        case .selectedUUIDOnly:
            var selectedSidebarUUID = selectedSidebarChatUUID(
                in: window,
                sidebar: container,
                deadline: deadline
            )
            if let rawSelected = selectedSidebarUUID, !bindingCandidateUUIDs.contains(rawSelected),
               let map = try? chatStore.withReader({ try $0.sidebarChatMetas(matching: [rawSelected]) }),
               let resolved = map[rawSelected]?.chatUUID, !resolved.isEmpty {
                selectedSidebarUUID = resolved
            }
            return dbOnly(selectedSidebarUUID: selectedSidebarUUID)

        case .fullSidebarScan:
            guard allowSidebarFallback else { return nil }
            let snapshot = collectSidebarButtonSnapshot(in: window, sidebar: container, deadline: deadline)
            let identifiers = snapshot.conversationIDs
            let metas: [String: ChatStoreReader.SidebarChatMeta]
            do {
                guard let loaded = try chatStore.withReader({ try $0.sidebarChatMetas(matching: identifiers) })
                else { return nil }
                metas = loaded
            } catch {
                return nil
            }
            var bindingRows: [NewChatBindingSupport.SidebarBindingRow] = []
            bindingRows.reserveCapacity(snapshot.entries.count)
            for entry in snapshot.entries {
                let suffix = GeminiAX.sidebarSuffix(entry.identifier)
                guard !suffix.isEmpty else { continue }
                let meta = metas[suffix] ?? metas[entry.identifier]
                let chatUUID = meta?.chatUUID ?? suffix
                bindingRows.append(NewChatBindingSupport.SidebarBindingRow(
                    identifier: suffix,
                    chatUUID: chatUUID,
                    isSelected: entry.isSelected,
                    chatRowID: meta?.rowID,
                    messageCount: meta?.messageCount ?? 0,
                    hasRecentUserMessage: messageChatUUIDs.contains(chatUUID)
                ))
            }
            let built = NewChatBindingSupport.sidebarCandidates(from: bindingRows)
            return NewChatBindingSupport.selectNewChatUUID(
                before: before,
                newUserMessages: messages,
                newChatRows: rows,
                sidebar: built.candidates,
                prewarmedPlaceholderUUID: nil,
                selectedSidebarUUID: built.selectedChatUUID,
                allowPriority2: allowPriority2,
                allowPriority2WithoutMessages: allowPriority2WithoutMessages,
                allowSidebarFallback: true,
                allowAmbiguousFallback: allowAmbiguousFallback
            )
        }
    }

    func writeAndSend(
        app: NSRunningApplication,
        application: AXUIElement,
        prompt: String,
        hasAttachments: Bool = false,
        attachmentRoots: [AXUIElement] = [],
        attachmentChipBaseline: Int = 0
    ) throws {
        try preservingFocus("writeAndSend", settleMs: 40) {
            try writeAndSendImpl(
                app: app,
                application: application,
                prompt: prompt,
                hasAttachments: hasAttachments,
                attachmentRoots: attachmentRoots,
                attachmentChipBaseline: attachmentChipBaseline
            )
        }
    }

    func writeAndSendImpl(
        app: NSRunningApplication,
        application: AXUIElement,
        prompt: String,
        hasAttachments: Bool = false,
        attachmentRoots: [AXUIElement] = [],
        attachmentChipBaseline: Int = 0
    ) throws {
        guard let (_, window) = cachedWindow(for: app) else {
            throw DriverError(message: "没有找到任务输入框")
        }
        if signInScreenVisible(application: application, window: window) {
            throw DriverError(message: Self.signInMessage)
        }
        guard let composer = cachedComposer(in: window) else {
            throw DriverError(message: "没有找到任务输入框")
        }
        let hasText = !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if hasText {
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
        } else if hasAttachments {
            guard axSet(composer, kAXValueAttribute, "" as CFTypeRef) == .success else {
                throw DriverError(message: "清空任务输入框失败")
            }
            let cleared = waitUntil(0.35, intervalUs: 15_000) {
                axString(composer, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            guard cleared else { throw DriverError(message: "任务输入框仍包含草稿文本") }
        } else {
            throw DriverError(message: "提示词和图片附件均为空")
        }
        var sendButton: AXUIElement?
        let content = cachedContentContainer(in: window)
        let composerRoot = cache.composerContainer.flatMap { axIsValid($0) ? $0 : nil } ?? content
        let sendWaitTimeout: TimeInterval = hasAttachments ? ImageInputSupport.sendEnableTimeoutSeconds : 3
        guard waitUntil(sendWaitTimeout, intervalUs: 20_000, {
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
        let isSendConfirmed: () -> Bool = {
            if self.findStopFast(in: window, content: content) != nil { return true }
            if !hasText && hasAttachments {
                if !attachmentRoots.isEmpty {
                    let chips = self.countAttachmentChips(in: attachmentRoots)
                    if chips == 0 || chips < attachmentChipBaseline { return true }
                }
                return false
            }
            if hasText && axIsValid(composer) {
                return axString(composer, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            return false
        }
        let confirmed = SendConfirmCoordinator.confirmSend(
            waitPrimary: { self.waitUntil(4, intervalUs: 20_000, isSendConfirmed) },
            dismissBackup: { self.dismissBackupFast(in: content) },
            waitAfterDismiss: { self.waitUntil(1.5, intervalUs: 20_000, isSendConfirmed) }
        )
        if !confirmed {
            StderrLog.write("send not confirmed hasText=\(hasText) hasAttachments=\(hasAttachments)")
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
