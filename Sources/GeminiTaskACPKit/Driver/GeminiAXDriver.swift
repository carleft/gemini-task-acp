import AppKit
import ApplicationServices
import Foundation

final class LiveGeminiAXDriver: AgentDriver {
    typealias AXCache = GeminiAXCache
    typealias AppContext = GeminiAppContext
    typealias StoreSnapshot = GeminiStoreSnapshot

    let pollInterval: TimeInterval = 0.20
    let fastPollInterval: TimeInterval = 0.10
    var supportsAXImageExport: Bool { true }
    static let signInMessage = "Gemini.app is not signed in. Open Gemini, sign in, and try again."
    let queue = DispatchQueue(label: "gemini-task-acp.ax")
    let marker = DispatchSpecificKey<Bool>()
    let axProcessLock: AXProcessLock
    private var axLockDepth = 0
    let keystore: KeyProviding
    let chatStore: PersistentChatStore
    let decryptor: ChatMessageDecryptor
    let sessions: SessionStore?
    let pickerCache: ModelPickerCache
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
    var armedSendPressedAt: TimeInterval?
    var sendPressedAtByChat: [String: TimeInterval] = [:]
    var lastObservedGeneration: UInt64 = 0
    var cache = AXCache()
    var healthTracker = AXHealthTracker()
    var lastImageExportDiagnostics = ""
    var lastSubmitDiagnosticsValue: SubmitDiagnostics?
    var lastSubmitTimeoutSnapshotValue: SubmitTimeoutSnapshot?
    var pendingDeleteBatchFocusSnapshot: FocusSnapshot?
    var pendingDeleteBatchGeminiPID: pid_t = 0
    var pendingDeleteBatchSidebarWasCollapsed = false
    private let preClickDialogsLock = NSLock()
    private var preClickDialogsByChat: [String: [AXUIElement]] = [:]

    func setPreClickDialogs(_ dialogs: [AXUIElement], for chatUUID: String) {
        let key = chatUUID.isEmpty ? "__default__" : chatUUID
        preClickDialogsLock.lock()
        preClickDialogsByChat[key] = dialogs
        preClickDialogsLock.unlock()
    }

    func preClickDialogs(for chatUUID: String) -> [AXUIElement] {
        let key = chatUUID.isEmpty ? "__default__" : chatUUID
        preClickDialogsLock.lock()
        let dialogs = preClickDialogsByChat[key] ?? []
        preClickDialogsLock.unlock()
        return dialogs
    }

    func removePreClickDialogs(for chatUUID: String) {
        let key = chatUUID.isEmpty ? "__default__" : chatUUID
        preClickDialogsLock.lock()
        preClickDialogsByChat.removeValue(forKey: key)
        preClickDialogsLock.unlock()
    }

    func recordAXOperationHealth(op: String, elapsedMs: Int, timedOut: Bool) {
        switch healthTracker.record(elapsedMs: elapsedMs, timedOut: timedOut) {
        case .none:
            break
        case .clearCacheAndWarn(let streak):
            cache.clearWindowRefs()
            StderrLog.write("ax_slow op=\(op) elapsedMs=\(elapsedMs) timedOut=\(timedOut ? 1 : 0) streak=\(streak) action=cleared_cache hint=consider_restarting_gemini_app")
        }
    }

    init(
        keystore: KeyProviding = ArgoKeystore(allowInteraction: RuntimeConfig.keychainInteractionAllowed()),
        chatStore: PersistentChatStore = PersistentChatStore(),
        sessions: SessionStore? = nil,
        axProcessLock: AXProcessLock? = nil,
        pickerCache: ModelPickerCache? = nil
    ) {
        let stateDir = sessions?.directory ?? RuntimeConfig.stateDirectory()
        self.keystore = keystore
        self.chatStore = chatStore
        self.sessions = sessions
        self.axProcessLock = axProcessLock ?? AXProcessLock(directory: stateDir)
        self.pickerCache = pickerCache ?? ModelPickerCache(directory: stateDir)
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
        let cached: String? = sync {
            let now = CFAbsoluteTimeGetCurrent()
            if let name = RuntimeConfig.cleaned(cache.cachedModelName),
               now - cache.cachedModelAt < 5 {
                return name
            }
            return nil
        }
        if let cached {
            return cached
        }
        let timeout = min(0.3, RuntimeConfig.axLockTimeout())
        return tryWithAXLock(op: "currentModelName", timeout: timeout) {
            guard let app = GeminiAX.runningApplication(),
                  let (_, window) = cachedWindow(for: app),
                  let live = RuntimeConfig.cleaned(readModelName(window: window)) else {
                return nil
            }
            cache.cachedModelName = live
            cache.cachedModelAt = CFAbsoluteTimeGetCurrent()
            return live
        } ?? nil
    }

    func latestModelName(chatUUID: String?, allowFallback: Bool) -> String? {
        sync { decryptor.latestModelName(chatUUID: chatUUID, allowFallback: allowFallback, allowInteraction: false) }
    }

    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        try submit(existingChatUUID: existingChatUUID, mountDir: mountDir, model: model, prompt: prompt, attachments: [], shouldCancel: nil)
    }

    func submit(
        existingChatUUID: String,
        mountDir: String,
        model: String,
        prompt: String,
        attachments: [PromptAttachment]
    ) throws -> String {
        try submit(
            existingChatUUID: existingChatUUID,
            mountDir: mountDir,
            model: model,
            prompt: prompt,
            attachments: attachments,
            shouldCancel: nil
        )
    }

    func submit(
        existingChatUUID: String,
        mountDir: String,
        model: String,
        prompt: String,
        attachments: [PromptAttachment],
        shouldCancel: (() -> Bool)?
    ) throws -> String {
        try submit(
            existingChatUUID: existingChatUUID,
            mountDir: mountDir,
            model: model,
            prompt: prompt,
            attachments: attachments,
            shouldCancel: shouldCancel,
            performSubmit: {
                try self.submitImpl(
                    existingChatUUID: existingChatUUID,
                    mountDir: mountDir,
                    model: model,
                    prompt: prompt,
                    attachments: attachments,
                    shouldCancel: shouldCancel
                )
            }
        )
    }

    func submit(
        existingChatUUID: String,
        mountDir: String,
        model: String,
        prompt: String,
        attachments: [PromptAttachment],
        shouldCancel: (() -> Bool)?,
        performSubmit: () throws -> String
    ) throws -> String {
        sync {
            lastSubmitDiagnosticsValue = nil
            lastSubmitTimeoutSnapshotValue = nil
        }
        return try withAXLock(op: "submit", timeout: AXProcessLock.submitTimeout, shouldCancel: shouldCancel) {
            if shouldCancel?() == true {
                throw DriverError(
                    message: L10n.Errors.renderKind(.axLockCancelled, locale: .en),
                    kind: .axLockCancelled
                )
            }
            return try performSubmit()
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
        resolveToolCard(chatUUID: chatUUID, allow: allow, expected: expected, shouldCancel: nil)
    }

    func resolveToolCard(
        chatUUID: String?,
        allow: Bool,
        expected: ApprovalRequest?,
        shouldCancel: (() -> Bool)?
    ) -> ToolCardResolveResult {
        resolveToolCard(
            chatUUID: chatUUID,
            allow: allow,
            expected: expected,
            shouldCancel: shouldCancel,
            lockTimeout: nil
        )
    }

    func resolveToolCard(
        chatUUID: String?,
        allow: Bool,
        expected: ApprovalRequest?,
        shouldCancel: (() -> Bool)?,
        lockTimeout: TimeInterval?
    ) -> ToolCardResolveResult {
        let actionField = expected?.allowActionField
        let semantics = expected?.actionSemantics.rawValue ?? ToolConsentActionSemantics.inTaskTool.rawValue
        if allow, expected?.isHostLevelConsent == true {
            return ToolCardResolveResult(
                ok: false,
                reason: "host-level-allow-blocked",
                allowActionField: actionField,
                actionSemantics: semantics
            )
        }
        if allow, let expected,
           GeminiUICatalog.isExpandedScopeAllow(
            id: expected.allowButtonID ?? "",
            title: expected.allowLabel ?? "",
            description: expected.allowLabel ?? ""
           ) {
            return ToolCardResolveResult(
                ok: false,
                reason: "expanded-scope-allow-blocked",
                allowActionField: actionField,
                actionSemantics: semantics
            )
        }
        let baseTimeout = RuntimeConfig.axLockTimeout()
        let effectiveTimeout = lockTimeout.map { min(baseTimeout, max(0, $0)) } ?? baseTimeout
        do {
            return try withAXLock(op: "resolveToolCard", timeout: effectiveTimeout, shouldCancel: shouldCancel) {
                if shouldCancel?() == true {
                    return ToolCardResolveResult(
                        ok: false,
                        reason: "ax-lock-cancelled",
                        allowActionField: actionField,
                        actionSemantics: semantics
                    )
                }
                return resolveToolImpl(chatUUID: chatUUID, allow: allow, expected: expected, shouldCancel: shouldCancel)
            }
        } catch let error as DriverError {
            let reason: String
            switch error.kind {
            case .axLockCancelled:
                reason = "ax-lock-cancelled"
            case .axLockTimeout:
                reason = "ax-lock-timeout"
            default:
                reason = "ax-lock-failed"
            }
            return ToolCardResolveResult(
                ok: false,
                reason: reason,
                allowActionField: actionField,
                actionSemantics: semantics
            )
        } catch {
            return ToolCardResolveResult(
                ok: false,
                reason: "ax-lock-failed",
                allowActionField: actionField,
                actionSemantics: semantics
            )
        }
    }

    func probePostClickState(chatUUID: String, expected: ApprovalRequest) -> PostClickAXProbe? {
        let timeout = min(1.5, RuntimeConfig.axLockTimeout())
        return tryWithAXLock(op: "probePostClickState", timeout: timeout) {
            probePostClickStateImpl(chatUUID: chatUUID, expected: expected, allowDefensiveCancel: true)
        } ?? nil
    }

    func probePostClickStateReadOnly(chatUUID: String, expected: ApprovalRequest) -> PostClickAXProbe? {
        let timeout = min(1.5, RuntimeConfig.axLockTimeout())
        return tryWithAXLock(op: "probePostClickStateReadOnly", timeout: timeout) {
            probePostClickStateImpl(chatUUID: chatUUID, expected: expected, allowDefensiveCancel: false)
        } ?? nil
    }

    func lastSubmitDiagnostics() -> SubmitDiagnostics? {
        sync { lastSubmitDiagnosticsValue }
    }

    func lastSubmitTimeoutSnapshot() -> SubmitTimeoutSnapshot? {
        sync { lastSubmitTimeoutSnapshotValue }
    }

    func stopSelectedConversation(chatUUID: String) -> Bool {
        stopConversation(chatUUID: chatUUID, allowFocus: false)
    }

    func stopConversation(chatUUID: String) -> Bool {
        stopConversation(chatUUID: chatUUID, allowFocus: true)
    }

    private func stopConversation(chatUUID: String, allowFocus: Bool) -> Bool {
        guard !chatUUID.isEmpty else { return false }
        eventMonitor.signal()
        return StopConversationCoordinator.stop(
            chatUUID: chatUUID,
            isAlreadyTerminal: {
                self.sync {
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
                }
            },
            performAXStop: {
                let timeout = min(5.0, RuntimeConfig.axLockTimeout())
                return self.tryWithAXLock(op: "stopConversation", timeout: timeout) {
                    if allowFocus {
                        do { try self.focusImpl(chatUUID) } catch { return false }
                    }
                    let ids = self.locateCandidateIDs(chatUUID)
                    return self.preservingFocus("stopConversation") { self.stopImpl(candidateIDs: ids) }
                } ?? false
            }
        )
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
        tryWithAXLock(
            op: "exportGeneratedImage",
            timeout: RuntimeConfig.axLockTimeout(),
            shouldCancel: shouldCancel
        ) {
            exportGeneratedImageImpl(
                chatUUID: chatUUID,
                image: image,
                excludedCardIdentifiers: excludedCardIdentifiers,
                address: address,
                minConversationImageIndex: minConversationImageIndex,
                shouldCancel: shouldCancel
            )
        } ?? nil
    }

    func computeImageAddress(chatUUID: String, messagePK: Int64, imageSlotKey: String) -> DBImageAddress? {
        sync {
            decryptor.computeImageAddress(
                chatUUID: chatUUID,
                messagePK: messagePK,
                imageSlotKey: imageSlotKey,
                expectedStorePath: baselines[chatUUID]?.storePath
            )
        }
    }

    func conversationImageCount(chatUUID: String, upToInclusivePK: Int64?) -> Int? {
        sync {
            decryptor.conversationImageCount(
                chatUUID: chatUUID,
                upToInclusivePK: upToInclusivePK,
                expectedStorePath: baselines[chatUUID]?.storePath
            )
        }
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
            sendPressedAtByChat.removeValue(forKey: chatUUID)
            lastSubmittedBaselineByChat.removeValue(forKey: chatUUID)
            turnReplyStates.removeValue(forKey: chatUUID)
            removePreClickDialogs(for: chatUUID)
            decryptor.release(chatUUID: chatUUID)
            sessionRecency.removeAll { $0 == chatUUID }
            if cache.selectedChatUUID == chatUUID {
                cache.clearSelectedChat(clearLastKnown: false)
            }
            if cache.lastKnownSelectedChatUUID == chatUUID {
                cache.lastKnownSelectedChatUUID = ""
            }
        }
    }

    func withAXLock<T>(
        op: String,
        timeout: TimeInterval? = nil,
        priority: AXLockPriority = .high,
        shouldCancel: (() -> Bool)? = nil,
        _ body: () throws -> T
    ) throws -> T {
        if DispatchQueue.getSpecific(key: marker) == true && axLockDepth > 0 {
            axLockDepth += 1
            defer { axLockDepth -= 1 }
            return try body()
        }
        let effectiveTimeout = timeout ?? RuntimeConfig.axLockTimeout()
        let acquiredGuard = try axProcessLock.acquireForDriver(
            op: op, timeout: effectiveTimeout, priority: priority, shouldCancel: shouldCancel
        )
        defer { acquiredGuard.release() }
        return try sync {
            axLockDepth += 1
            defer { axLockDepth -= 1 }
            invalidateCrossProcessUICache()
            if shouldCancel?() == true {
                throw DriverError(
                    message: L10n.Errors.renderKind(.axLockCancelled, locale: .en),
                    kind: .axLockCancelled
                )
            }
            return try body()
        }
    }

    func tryWithAXLock<T>(
        op: String,
        timeout: TimeInterval,
        priority: AXLockPriority = .high,
        shouldCancel: (() -> Bool)? = nil,
        _ body: () -> T
    ) -> T? {
        if DispatchQueue.getSpecific(key: marker) == true && axLockDepth > 0 {
            axLockDepth += 1
            defer { axLockDepth -= 1 }
            return body()
        }
        guard case .acquired(let token, _) = axProcessLock.acquire(
            op: op,
            timeout: timeout,
            priority: priority,
            shouldCancel: shouldCancel
        ) else {
            return nil
        }
        defer { token.release() }
        return sync {
            axLockDepth += 1
            defer { axLockDepth -= 1 }
            invalidateCrossProcessUICache()
            if shouldCancel?() == true { return nil }
            return body()
        }
    }

    private func invalidateCrossProcessUICache() {
        cache.clearSelectedChat(clearLastKnown: false)
        cache.cachedModelName = nil
    }

    func sync<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: marker) == true {
            return try body()
        }
        return try queue.sync(execute: body)
    }
}

extension AXProcessLock {
    static var submitTimeout: TimeInterval {
        let baseTimeout = RuntimeConfig.axLockTimeout()
        return RuntimeConfig.turnTimeout().map { min(baseTimeout, $0) } ?? baseTimeout
    }

    func acquireForDriver(
        op: String,
        timeout: TimeInterval,
        priority: AXLockPriority = .high,
        shouldCancel: (() -> Bool)?
    ) throws -> LockGuard {
        switch acquire(op: op, timeout: timeout, priority: priority, shouldCancel: shouldCancel) {
        case .acquired(let token, _):
            return token
        case .cancelled:
            throw DriverError(
                message: L10n.Errors.renderKind(.axLockCancelled, locale: .en),
                kind: .axLockCancelled
            )
        case .timedOut:
            let seconds = max(1, Int(timeout.rounded()))
            throw DriverError(
                message: L10n.Errors.renderKind(.axLockTimeout(seconds: seconds), locale: .en),
                kind: .axLockTimeout(seconds: seconds)
            )
        case .failed(let code):
            throw DriverError(message: "Failed to acquire AX process lock (errno=\(code))", stage: .axLockFailed)
        }
    }
}
