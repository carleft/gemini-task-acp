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
    var healthTracker = AXHealthTracker()
    var lastImageExportDiagnostics = ""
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
        sync {
            let now = CFAbsoluteTimeGetCurrent()
            if let cached = RuntimeConfig.cleaned(cache.cachedModelName),
               now - cache.cachedModelAt < 5 {
                return cached
            }
            guard let app = GeminiAX.runningApplication(),
                  let (_, window) = cachedWindow(for: app),
                  let live = RuntimeConfig.cleaned(readModelName(window: window)) else {
                return nil
            }
            cache.cachedModelName = live
            cache.cachedModelAt = CFAbsoluteTimeGetCurrent()
            return live
        }
    }

    func latestModelName(chatUUID: String?, allowFallback: Bool) -> String? {
        sync { decryptor.latestModelName(chatUUID: chatUUID, allowFallback: allowFallback, allowInteraction: false) }
    }

    func recentModelNames(limit: Int) -> [String] {
        sync { decryptor.recentModelNames(limit: limit, allowInteraction: false) }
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

    func probePostClickState(chatUUID: String, expected: ApprovalRequest) -> PostClickAXProbe? {
        sync { probePostClickStateImpl(chatUUID: chatUUID, expected: expected) }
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

    func sync<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: marker) == true {
            return try body()
        }
        return try queue.sync(execute: body)
    }
}
