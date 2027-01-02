import AppKit
import ApplicationServices
import Foundation

final class LiveGeminiAXDriver: AgentDriver {
    typealias AXCache = GeminiAXCache
    typealias AppContext = GeminiAppContext
    typealias StoreSnapshot = GeminiStoreSnapshot

    let pollInterval: TimeInterval = 0.20
    let fastPollInterval: TimeInterval = 0.10
    // No independent byte provenance for native Copy. Both export overloads default to nil.
    var supportsAXImageExport: Bool { false }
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
    var inFlightSubmittedBaseline: StopTurnBaseline? = nil
    var inFlightSubmittedBaselineChat: String? = nil
    var turnReplyStates: [String: TurnReplyState] = [:]
    var sessionRecency: [String] = []
    static let maxCachedSessions = 64
    var armedBaseline: TurnBaseline?
    /// Set immediately before the single Send `AXPress` for the current submit; cleared when the submit ends.
    var submitSendPressAttempted = false
    var newChatPress: (before: NewChatStoreSnapshot, target: String?, minCreated: Double)?
    var armedSendPressedAt: TimeInterval?
    var sendPressedAtByChat: [String: TimeInterval] = [:]
    var lastObservedGeneration: UInt64 = 0
    var cache = AXCache()
    var healthTracker = AXHealthTracker()
    var lastSubmitDiagnosticsValue: SubmitDiagnostics?
    var lastSubmitTimeoutSnapshotValue: SubmitTimeoutSnapshot?
    var lastStopEvidenceValue: StopTurnEvidence = .notAttempted
    var pendingDeleteBatchFocusSnapshot: FocusSnapshot?
    var pendingDeleteBatchGeminiPID: pid_t = 0
    var pendingDeleteBatchWindow: AXUIElement?
    /// New-task path expanded a collapsed sidebar; collapse after send-side selection review.
    var pendingNewTaskSidebarCollapse = false
    private let preClickDialogsLock = NSLock()
    private var preClickDialogsByChat: [String: PreClickDialogBaseline] = [:]

    func setPreClickDialogBaseline(_ baseline: PreClickDialogBaseline, for chatUUID: String) {
        let key = chatUUID.isEmpty ? "__default__" : chatUUID
        preClickDialogsLock.lock()
        preClickDialogsByChat[key] = baseline
        preClickDialogsLock.unlock()
    }

    func preClickDialogBaseline(for chatUUID: String) -> PreClickDialogBaseline? {
        let key = chatUUID.isEmpty ? "__default__" : chatUUID
        preClickDialogsLock.lock()
        let baseline = preClickDialogsByChat[key]
        preClickDialogsLock.unlock()
        return baseline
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
            submitSendPressAttempted = false
            armedBaseline = nil
            inFlightSubmittedBaseline = nil
            inFlightSubmittedBaselineChat = nil
            defer {
                // Preserve one uncertain Send through ACP marker registration.
                // The next serialized submit resets it before arming a new turn.
                newChatPress = nil
                clearInFlightSubmittedBaselineUnlessSendPressed()
                submitSendPressAttempted = false
                armedBaseline = nil
            }
            do {
                return try performSubmit()
            } catch {
                if submitSendPressAttempted, shouldCancel?() == true,
                   let recovered = recoverCancelledSend(existingChatUUID: existingChatUUID) {
                    return recovered
                }
                guard submitSendPressAttempted, (error as? DriverError)?.maybeSent != true else { throw error }
                // A failure in confirmation or UUID capture cannot prove that Send failed.
                throw DriverError(message: L10n.Errors.renderKind(.maybeSent, locale: .en),
                                  maybeSent: true, kind: .maybeSent)
            }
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
        resolveToolCard(
            chatUUID: chatUUID,
            allow: allow,
            expected: expected,
            shouldCancel: shouldCancel,
            lockTimeout: lockTimeout,
            allowBackupAlertDismiss: true
        )
    }

    func resolveToolCard(
        chatUUID: String?,
        allow: Bool,
        expected: ApprovalRequest?,
        shouldCancel: (() -> Bool)?,
        lockTimeout: TimeInterval?,
        allowBackupAlertDismiss: Bool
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
                return resolveToolImpl(
                    chatUUID: chatUUID,
                    allow: allow,
                    expected: expected,
                    shouldCancel: shouldCancel,
                    allowBackupAlertDismiss: allowBackupAlertDismiss
                )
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

    func lastStopEvidence() -> StopTurnEvidence? {
        sync { lastStopEvidenceValue }
    }

    func stopSelectedConversation(chatUUID: String) -> Bool {
        stopConversation(chatUUID: chatUUID, allowFocus: false)
    }

    func stopConversation(chatUUID: String) -> Bool {
        stopConversation(chatUUID: chatUUID, allowFocus: true)
    }

    private func stopConversation(chatUUID: String, allowFocus: Bool) -> Bool {
        guard !chatUUID.isEmpty else {
            sync { lastStopEvidenceValue = .notAttempted }
            return false
        }
        eventMonitor.signal()
        let baseline = sync { lastSubmittedBaselineByChat[chatUUID] }
        let turnBaseline = sync { baselines[chatUUID] }
        let confirmBudget = min(8.0, RuntimeConfig.axLockTimeout())
        let stopStarted = CFAbsoluteTimeGetCurrent()
        var axAttempt: StopAXPressAttempt?
        let result = StopConversationCoordinator.stopTurn(
            chatUUID: chatUUID,
            preflight: { self.stopPreflightEvidence(chatUUID: chatUUID, baseline: baseline, turnBaseline: turnBaseline) },
            performAXStop: {
                let timeout = min(5.0, RuntimeConfig.axLockTimeout())
                let attempt = self.tryWithAXLock(op: "stopConversation", timeout: timeout) {
                    guard self.verifyStopStoreIdentity(chatUUID: chatUUID, turnBaseline: turnBaseline) else {
                        return StopAXPressAttempt.pressFailed
                    }
                    var focusSearch: ScrollSearch?
                    defer {
                        if let focusSearch, let ctx = try? self.requireApp() {
                            self.restoreFocusArtifacts(application: ctx.application, search: focusSearch)
                        }
                    }
                    if allowFocus {
                        do {
                            focusSearch = try self.focusImpl(chatUUID, deferRestore: true)
                        } catch {
                            return .pressFailed
                        }
                    }
                    guard self.verifyStopStoreIdentity(chatUUID: chatUUID, turnBaseline: turnBaseline) else {
                        return .pressFailed
                    }
                    return self.preservingFocus("stopConversation") {
                        self.stopImpl(chatUUID: chatUUID) {
                            self.stopPreflightEvidence(chatUUID: chatUUID, baseline: baseline, turnBaseline: turnBaseline) == nil
                        }
                    }
                }
                axAttempt = attempt
                return attempt == .pressed
            },
            confirmAfterAX: {
                StopConversationCoordinator.waitForDBTerminalConfirmation(
                    chatUUID: chatUUID,
                    chatStore: self.chatStore,
                    decryptor: self.decryptor,
                    baseline: baseline,
                    timeout: confirmBudget
                )
            },
            postTerminalCheck: {
                StopConversationCoordinator.shouldSkipAXStop(
                    chatUUID: chatUUID,
                    chatStore: self.chatStore,
                    decryptor: self.decryptor,
                    baseline: baseline
                )
            }
        )
        let evidence: StopTurnEvidence
        if result.evidence.outcome == .axPressFailed, let axAttempt {
            switch axAttempt {
            case .noStopButton:
                evidence = StopConversationCoordinator.evidence(
                    for: false,
                    outcome: .skippedNoStopButton,
                    axPressed: false
                )
            case .notSelected:
                evidence = StopConversationCoordinator.evidence(
                    for: false,
                    outcome: .skippedNotSelected,
                    axPressed: false
                )
            default:
                evidence = result.evidence
            }
        } else {
            evidence = result.evidence
        }
        sync { lastStopEvidenceValue = evidence }
        let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - stopStarted) * 1000).rounded())
        StderrLog.write("stop_turn outcome=\(evidence.outcome.rawValue) confirmed=\(evidence.stopConfirmed ? 1 : 0) axPressed=\(evidence.axPressed ? 1 : 0) elapsedMs=\(elapsedMs) budgetMs=\(Int(confirmBudget * 1000))")
        return evidence.stopConfirmed
            || evidence.outcome == .skippedAlreadyTerminal
    }

    private func stopPreflightEvidence(
        chatUUID: String,
        baseline: StopTurnBaseline?,
        turnBaseline: TurnBaseline?
    ) -> StopTurnEvidence? {
        sync {
            guard let baseline, baseline.generation != nil,
                  verifyStopStoreIdentity(chatUUID: chatUUID, turnBaseline: turnBaseline) else {
                return .notAttempted
            }
            switch StopConversationCoordinator.turnState(chatUUID: chatUUID, chatStore: chatStore,
                                                         decryptor: decryptor, baseline: baseline) {
            case .unknown:
                return StopConversationCoordinator.evidence(for: false, outcome: .skippedNoEligibleUserRow, axPressed: false)
            case .terminal:
                return StopConversationCoordinator.evidence(for: true, outcome: .skippedAlreadyTerminal, axPressed: false)
            case .active:
                return nil
            }
        }
    }

    private func verifyStopStoreIdentity(chatUUID: String, turnBaseline: TurnBaseline?) -> Bool {
        guard let turnBaseline, turnBaseline.dbBaselineValid, let expected = turnBaseline.storePath,
              let binding = try? chatBinding(chatUUID), binding.database.path == expected,
              binding.uuid == chatUUID else { return false }
        if turnBaseline.storeDevice != 0 || turnBaseline.storeInode != 0 {
            guard binding.database.device == turnBaseline.storeDevice,
                  binding.database.inode == turnBaseline.storeInode else { return false }
        }
        if let pinnedGen = turnBaseline.storeGeneration {
            guard binding.database.generation == pinnedGen else { return false }
        }
        return true
    }

    func clearInFlightSubmittedBaselineUnlessSendPressed() {
        guard !submitSendPressAttempted else { return }
        inFlightSubmittedBaseline = nil
        inFlightSubmittedBaselineChat = nil
    }

    private func imageBaseline(_ chatUUID: String) -> (TurnBaseline, TurnStoreReadPin)? {
        guard let baseline = baselines[chatUUID], baseline.dbBaselineValid,
              baseline.requireNewUserRow, baseline.storePath?.isEmpty == false,
              let generation = baseline.storeGeneration,
              baseline.storeDevice != 0, baseline.storeInode != 0,
              (baseline.dbAssistantPK == nil) == (baseline.dbAssistantIndex == nil)
        else { return nil }
        return (baseline, TurnStoreReadPin(
            generation: generation, device: baseline.storeDevice, inode: baseline.storeInode
        ))
    }

    func imageExportBaseline(chatUUID: String) -> ImageExportBaseline {
        sync {
            guard let (baseline, _) = imageBaseline(chatUUID) else { return .unknown }
            guard let pk = baseline.dbAssistantPK else { return .verifiedEmpty }
            return pk > 0 ? .assistantPK(pk) : .unknown
        }
    }

    func computeImageAddress(chatUUID: String, messagePK: Int64, imageSlotKey: String) -> DBImageAddress? {
        sync {
            guard let (baseline, pin) = imageBaseline(chatUUID) else { return nil }
            return decryptor.computeImageAddress(
                chatUUID: chatUUID, messagePK: messagePK, imageSlotKey: imageSlotKey,
                expectedStorePath: baseline.storePath, expectedStorePin: pin,
                afterAssistantPK: baseline.dbAssistantPK
            )
        }
    }

    func conversationImageCount(chatUUID: String, upToInclusivePK: Int64?) -> Int? {
        sync {
            guard let (baseline, pin) = imageBaseline(chatUUID),
                  let pk = upToInclusivePK, pk == baseline.dbAssistantPK else { return nil }
            return decryptor.conversationImageCount(
                chatUUID: chatUUID, upToInclusivePK: pk,
                expectedStorePath: baseline.storePath, expectedStorePin: pin
            )
        }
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
