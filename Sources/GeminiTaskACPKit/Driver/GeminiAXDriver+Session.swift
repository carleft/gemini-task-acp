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

/// Relation between the previously selected sidebar chat and the current sidebar selection.
enum SidebarSelectionRelation: Equatable {
    case same
    case different
    case noneSelected
    case unknown
}

/// Pre-transition chat identity state sampled before clicking "New Chat".
enum PreviousChatState: Equatable {
    case known
    case confirmedBlank
    case unknown
}

/// Distinguishes a collapsed sidebar from a visible sidebar whose selection failed to read.
enum SidebarVisibility: Equatable {
    case visible
    case collapsed
}

/// Pure decision helper preventing `startNewTaskImpl` from passing on a stale task-mode view
/// before SwiftUI finishes tearing down the previous conversation, while avoiding a blind 5s spin
/// when sidebar selection stays unreadable and the old composer node is reused.
enum NewTaskTransitionEvaluator {
    static let unknownSidebarFailFastSeconds: TimeInterval = 1.5

    enum Decision: Equatable {
        case ready
        case keepWaiting
        case failFast(reason: String)
    }

    static func resolvePreviousChatState(
        liveSelection: SidebarSelectionReadResult,
        cachedSelectedUUID: String,
        lastKnownSelectedUUID: String,
        sidebarVisibility: SidebarVisibility,
        sidebarReadable: Bool
    ) -> (uuid: String?, state: PreviousChatState) {
        if case .selected(let live) = liveSelection {
            let trimmed = live.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return (trimmed, .known)
            }
        }
        // Never fall back to cachedSelectedUUID / lastKnownSelectedUUID as `.known` when
        // live sidebar read failed or returned empty: a stale UUID would falsely satisfy
        // `.different` if clicking New Chat did not take effect.
        // Also never treat an unreadable sidebar read as `.confirmedBlank`.
        guard sidebarVisibility == .visible, sidebarReadable, liveSelection == .noneSelected else {
            return (nil, .unknown)
        }
        let hasCachedHistory = !cachedSelectedUUID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !lastKnownSelectedUUID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if hasCachedHistory {
            return (nil, .unknown)
        }
        return (nil, .confirmedBlank)
    }

    static func sidebarRelation(
        previousCandidateIDs: Set<String>,
        currentSelectedUUID: String?
    ) -> SidebarSelectionRelation {
        guard let current = currentSelectedUUID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !current.isEmpty else {
            return .unknown
        }
        return SidebarLocate.matchesAny(current, candidateIDs: previousCandidateIDs) ? .same : .different
    }

    static func sidebarRelation(
        previousCandidateIDs: Set<String>,
        selectionResult: SidebarSelectionReadResult
    ) -> SidebarSelectionRelation {
        switch selectionResult {
        case .selected(let uuid):
            return sidebarRelation(previousCandidateIDs: previousCandidateIDs, currentSelectedUUID: uuid)
        case .noneSelected:
            return .noneSelected
        case .unreadable:
            return .unknown
        }
    }

    static func evaluate(
        foundAssignButton: Bool,
        inTaskModeNow: Bool,
        wasInTaskModeBefore: Bool,
        previousComposerStillSameAndValid: Bool,
        previousChatState: PreviousChatState,
        sidebarVisibility: SidebarVisibility,
        sidebarSelection: SidebarSelectionRelation,
        elapsedSincePress: TimeInterval,
        unknownSidebarElapsed: TimeInterval,
        composerEmptyAndNoStop: Bool
    ) -> Decision {
        if foundAssignButton { return .ready }
        guard inTaskModeNow else { return .keepWaiting }
        if !wasInTaskModeBefore { return .ready }
        if !previousComposerStillSameAndValid { return .ready }

        switch previousChatState {
        case .known:
            switch sidebarSelection {
            case .different:
                return .ready
            case .same:
                return .keepWaiting
            case .noneSelected:
                if unknownSidebarElapsed >= unknownSidebarFailFastSeconds {
                    let reason = sidebarVisibility == .collapsed
                        ? "sidebar_collapsed_composer_reused"
                        : "sidebar_none_selected_composer_reused"
                    return .failFast(reason: reason)
                }
                return .keepWaiting
            case .unknown:
                if unknownSidebarElapsed >= unknownSidebarFailFastSeconds {
                    let reason = sidebarVisibility == .collapsed
                        ? "sidebar_collapsed_composer_reused"
                        : "sidebar_selection_unreadable_composer_reused"
                    return .failFast(reason: reason)
                }
                return .keepWaiting
            }
        case .unknown:
            if unknownSidebarElapsed >= unknownSidebarFailFastSeconds {
                let reason = sidebarVisibility == .collapsed
                    ? "previous_chat_unknown_sidebar_collapsed"
                    : "previous_chat_unknown_sidebar_unreadable"
                return .failFast(reason: reason)
            }
            return .keepWaiting
        case .confirmedBlank:
            return (elapsedSincePress >= 0.35 && composerEmptyAndNoStop) ? .ready : .keepWaiting
        }
    }
}

/// Restricts `dismissStaleDialogs` to safe transient UI chrome.
/// Pending approval/confirmation `AXSheet`s must never be canceled on send/new-task paths.
enum StaleDialogPolicy {
    static func shouldDismiss(role: String, identifier: String) -> Bool {
        if identifier == GeminiAX.sidebarSearchSheetID { return true }
        if identifier == "open-panel" { return true }
        if role == "AXMenu" { return true }
        return false
    }
}

extension LiveGeminiAXDriver {
    func geminiVersionInfo() -> GeminiAppVersionInfo? {
        let resolved = GeminiAX.runningApplication()?.bundleURL ?? GeminiAX.resolvedAppURL()
        return GeminiAppVersionInfo.readFromAppBundle(at: resolved)
    }

    static func mapKeychainReadiness(_ error: KeystoreError) -> KeychainReadinessReport {
        switch error {
        case .interactionNotAllowed:
            return KeychainReadinessReport(state: "unauthorized", error: error.description)
        case .itemNotFound:
            return KeychainReadinessReport(state: "missing", error: error.description)
        case .keychainDenied:
            return KeychainReadinessReport(state: "denied", error: error.description)
        default:
            return KeychainReadinessReport(state: "error", error: error.description)
        }
    }

    func healthImpl() -> EnvironmentReport {
        let location = AccountResolver.resolveStore()
        let authStatus = AccountResolver.authStatus()
        var report = EnvironmentReport()
        report.accessibilityTrusted = AXIsProcessTrusted()
        let stateDir = sessions?.directory ?? RuntimeConfig.stateDirectory()
        if let axResult = AccessibilityPromptRequestStore(directory: stateDir).readResult() {
            report.hostAccessibility = HostAccessibilitySnapshot(
                trusted: axResult.trusted,
                promptRequested: axResult.promptRequested,
                updatedAt: axResult.updatedAt
            )
        }
        let geminiURL = GeminiAX.runningApplication()?.bundleURL ?? GeminiAX.resolvedAppURL()
        report.geminiInstalled = FileManager.default.fileExists(atPath: geminiURL.path)
        if report.geminiInstalled,
           let versionInfo = GeminiAppVersionInfo.readFromAppBundle(at: geminiURL) {
            report.geminiVersion = versionInfo.version
            report.geminiBundleVersion = versionInfo.bundleVersion
        }
        report.screenLocked = isScreenLocked()
        report.displayAsleep = isDisplayAsleep()
        if report.screenLocked {
            report.keychain = KeychainReadinessReport(state: "locked")
        } else {
            switch keystore.probeLoad(allowInteraction: false) {
            case .success(let versions):
                report.keychain = KeychainReadinessReport(state: "authorized", loadedKeyVersions: versions)
            case .failure(let error):
                report.keychain = Self.mapKeychainReadiness(error)
            }
        }
        report.binarySignature = CodeSignatureProbe.currentProcess()
        report.axLockStatus = axProcessLock.inspectStatus()
        report.alias = location.alias
        report.aliasSource = location.aliasSource
        report.storePath = location.path
        if location.isAmbiguous {
            report.storeReadable = false
            report.storeError =
                "Multiple Gemini account stores found (\(location.candidateAliases.joined(separator: ", "))) and active account is unresolved; set GEMINI_TASK_ACP_USER_ALIAS or GEMINI_TASK_ACP_CHAT_STORE"
            report.notes.append(report.storeError ?? "")
        }
        report.replySourceMode = "db"
        report.connectedFolders = FolderAuthResolver.connectedFolders()
        if !report.accessibilityTrusted {
            report.notes.append("Accessibility permission is not granted; AX reads and writes will fail.")
        }
        if !report.geminiInstalled {
            report.notes.append("\(geminiURL.path) was not found. \(Product.name) will not launch it.")
        }
        guard let app = GeminiAX.runningApplication() else {
            if report.geminiInstalled,
               let langInfo = GeminiUILanguage.detect(
                   appURL: geminiURL,
                   bundleID: GeminiAX.bundleID,
                   axPreferredLanguage: nil
               ) {
                report.geminiUILanguage = langInfo.language
                report.geminiUILanguageSource = langInfo.source
            }
            report.notes.append("Gemini.app is not running.")
            if case .signedOut = authStatus {
                report.geminiSignedIn = false
                report.notes.append("Gemini is not signed in. Sign in to Gemini.app before dispatching tasks.")
            }
            if !location.isAmbiguous {
                report.storeReadable = readableStore(location.path, into: &report)
            }
            return report
        }
        report.geminiRunning = true
        let application = GeminiAX.applicationElement(pid: app.processIdentifier)
        if report.geminiInstalled {
            let axLang = report.accessibilityTrusted ? axString(application, "AXPreferredLanguage") : nil
            if let langInfo = GeminiUILanguage.detect(
                appURL: geminiURL,
                bundleID: GeminiAX.bundleID,
                axPreferredLanguage: axLang
            ) {
                report.geminiUILanguage = langInfo.language
                report.geminiUILanguageSource = langInfo.source
            }
        }
        if let window = GeminiAX.mainWindow(in: application) {
            report.mainWindow = true
            report.model = RuntimeConfig.cleaned(readModelName(window: window))
            if signInScreenVisible(application: application, window: window) {
                report.geminiSignedIn = false
                report.notes.append("Gemini is not signed in. Sign in to Gemini.app before dispatching tasks.")
            } else {
                let fingerprint = captureAXControlFingerprint(in: window)
                report.axControlFingerprint = fingerprint
                if fingerprint.composer {
                    report.geminiSignedIn = true
                    report.taskMode = fingerprint.taskModeComposer || fingerprint.folderButton
                }
            }
        } else if case .signedOut = authStatus {
            report.geminiSignedIn = false
            report.notes.append("Gemini is not signed in. Sign in to Gemini.app before dispatching tasks.")
        } else if anySignInWindow(in: application) {
            report.geminiSignedIn = false
            report.notes.append("Gemini is not signed in. Sign in to Gemini.app before dispatching tasks.")
        } else if let reason = windowUnavailableReason() {
            report.notes.append(reason)
        } else {
            report.notes.append("Gemini is running, but no readable standard main window is available.")
        }
        if !location.isAmbiguous {
            report.storeReadable = readableStore(location.path, into: &report)
        }
        if report.connectedFolders.isEmpty {
            report.notes.append("No parent directories are authorized for the current account. The first turn will still include the Working Directory, and Gemini will prompt for folder access as needed.")
        }
        return report
    }

    /// Read-only boolean existence summary of key Gemini.app AX controls for drift detection.
    /// Searches the composer container first, avoids crawling message scroll areas, and never
    /// clicks, focuses, modifies UI state, or scrapes reply text.
    func captureAXControlFingerprint(in window: AXUIElement) -> AXControlFingerprint {
        let content = cachedContentContainer(in: window)
        let composer = cachedComposer(in: window)
        let hasComposer = composer != nil
        let isTaskComposer = composer.map {
            GeminiUICatalog.isTaskModeComposer(axString($0, kAXDescriptionAttribute))
        } ?? false
        let hasFolder = folderButton(window) != nil || removeFolderButton(window) != nil

        // Prefer the small composerContainer (populated by cachedComposer) before bounded content fallback.
        let composerContainer = cache.composerContainer
        let hasStopInContainer = composerContainer.flatMap { findStopButton(in: $0, maxDepth: 6) } != nil
        let hasSendInContainer = composerContainer.flatMap { findSendButton(in: $0, maxDepth: 6) } != nil
        let hasStop = hasStopInContainer || (!hasSendInContainer && findStopButton(in: content, maxDepth: 18) != nil)
        let hasSend = hasSendInContainer || (!hasStop && findSendButton(in: content, maxDepth: 18) != nil)

        let hasModel = modelButton(window) != nil
        let sidebar = cachedSidebarContainer(in: window)
        let hasSidebar = sidebar != nil
        let hasConsent = probeConsentCardPresenceFast(in: window, content: content, sidebar: sidebar)
        return AXControlFingerprint(
            composer: hasComposer,
            taskModeComposer: isTaskComposer,
            sendButton: hasSend,
            stopButton: hasStop,
            modelSelector: hasModel,
            sidebar: hasSidebar,
            folderButton: hasFolder,
            consentCard: hasConsent
        )
    }

    /// Lightweight, node-budgeted check for an active consent card or decision sheet without
    /// crawling message scroll areas or scraping reply text.
    private func probeConsentCardPresenceFast(
        in window: AXUIElement,
        content: AXUIElement,
        sidebar: AXUIElement?
    ) -> Bool {
        // 1. Check sheet/dialog overlays directly under the window (shallow, bounded).
        for child in axChildren(window) {
            let role = axString(child, kAXRoleAttribute)
            if role == "AXSheet" || role == "AXDialog" {
                if hasConsentDecisionButtonsFast(in: child, maxDepth: 6, budget: 80) {
                    return true
                }
            }
        }
        // 2. Bounded scan under content skipping sidebar and scroll-area message lists.
        return hasConsentDecisionButtonsFast(
            in: content,
            skip: sidebar,
            maxDepth: 10,
            budget: 250
        )
    }

    private func hasConsentDecisionButtonsFast(
        in root: AXUIElement,
        skip: AXUIElement? = nil,
        maxDepth: Int,
        budget: Int
    ) -> Bool {
        var remaining = budget
        var sawAllow = false
        var sawDeny = false
        var stack: [(element: AXUIElement, depth: Int)] = [(root, 0)]
        while let current = stack.popLast(), remaining > 0 {
            remaining -= 1
            if let skip, axSame(current.element, skip) { continue }
            let role = axString(current.element, kAXRoleAttribute)
            if role == "AXOutline" || role == "AXRow" || role == "AXMenu" || role == "AXMenuBar" {
                continue
            }
            if role == "AXButton" {
                let id = axString(current.element, "AXIdentifier")
                let title = axString(current.element, kAXTitleAttribute)
                let desc = axString(current.element, kAXDescriptionAttribute)
                if GeminiUICatalog.isAllow(id: id, title: title, description: desc) {
                    sawAllow = true
                } else if GeminiUICatalog.isDeny(id: id, title: title, description: desc) {
                    sawDeny = true
                }
                if sawAllow && sawDeny { return true }
                continue
            }
            if current.depth < maxDepth {
                for child in axChildren(current.element) {
                    stack.append((child, current.depth + 1))
                }
            }
        }
        return false
    }

    func readableStore(_ path: String, into report: inout EnvironmentReport) -> Bool {
        guard FileManager.default.isReadableFile(atPath: path) else {
            report.storeError = "ChatInfo2.store does not exist or is not readable"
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

    /// Lightweight cleanup of safe transient chrome (search sheet, open-panel, AXMenu)
    /// that can block New Chat or composer input. Never dismisses approval/confirmation AXSheets.
    func dismissStaleDialogs(application: AXUIElement, window: AXUIElement) {
        closeSidebarSearch(application: application, deadline: CFAbsoluteTimeGetCurrent() + 0.6)
        if let menu = axFind(window, maxDepth: 8, where: {
            StaleDialogPolicy.shouldDismiss(role: axString($0, kAXRoleAttribute), identifier: axString($0, "AXIdentifier"))
                && axString($0, kAXRoleAttribute) == "AXMenu"
        }) {
            _ = axCancel(menu)
            _ = waitUntil(0.4, intervalUs: 20_000) {
                axFind(window, maxDepth: 8, where: { axString($0, kAXRoleAttribute) == "AXMenu" }) == nil
            }
        }
        let windows = axAttr(application, kAXWindowsAttribute) as? [AXUIElement] ?? []
        for win in windows {
            let role = axString(win, kAXRoleAttribute)
            let identifier = axString(win, "AXIdentifier")
            guard identifier == "open-panel", StaleDialogPolicy.shouldDismiss(role: role, identifier: identifier) else {
                continue
            }
            if let cancel = axFind(win, maxDepth: 6, where: { axString($0, "AXIdentifier") == "CancelButton" }) {
                _ = axPress(cancel)
            } else {
                _ = axCancel(win)
            }
            _ = waitUntil(0.5, intervalUs: 25_000) {
                let current = axAttr(application, kAXWindowsAttribute) as? [AXUIElement] ?? []
                return !current.contains(where: { axString($0, "AXIdentifier") == "open-panel" })
            }
        }
    }

    private func startNewTaskImpl(application: AXUIElement, window: AXUIElement) throws {
        if signInScreenVisible(application: application, window: window) {
            throw DriverError(message: Self.signInMessage, kind: .notSignedIn)
        }
        dismissStaleDialogs(application: application, window: window)

        // Capture pre-transition fingerprint so an existing task-mode view cannot prematurely satisfy waitUntil.
        var activeWindow = window
        let wasInTaskModeBefore = inTaskMode(activeWindow)
        var expandedSidebarForTransition = false
        if wasInTaskModeBefore && isSidebarCollapsed(activeWindow) {
            let expandDeadline = CFAbsoluteTimeGetCurrent() + 1.0
            if expandSidebar(application: application, window: activeWindow, deadline: expandDeadline) {
                expandedSidebarForTransition = true
                cache.sidebarContainer = nil
                _ = waitUntil(1.0, intervalUs: 40_000) {
                    guard let current = GeminiAX.mainWindow(in: application) else { return false }
                    return !self.isSidebarCollapsed(current)
                }
                if let refreshed = GeminiAX.mainWindow(in: application) {
                    activeWindow = refreshed
                    updateCachedWindow(refreshed)
                }
            }
        }
        defer {
            if expandedSidebarForTransition,
               let current = GeminiAX.mainWindow(in: application),
               !isSidebarCollapsed(current) {
                _ = collapseSidebar(application: application, window: current)
                cache.sidebarContainer = nil
            }
        }

        let previousComposer = cache.composer ?? GeminiAX.composer(in: cachedContentContainer(in: activeWindow))
        let preSidebarVisibility: SidebarVisibility = isSidebarCollapsed(activeWindow) ? .collapsed : .visible
        let preSidebarContainer: AXUIElement? = preSidebarVisibility == .visible ? cachedSidebarContainer(in: activeWindow) : nil
        let sidebarReadable = preSidebarContainer != nil
        let liveSelection: SidebarSelectionReadResult
        if let preSidebarContainer {
            liveSelection = readSelectedSidebarChatUUID(
                in: activeWindow,
                sidebar: preSidebarContainer,
                deadline: CFAbsoluteTimeGetCurrent() + 0.15
            )
        } else {
            liveSelection = .unreadable
        }
        let previousChat = NewTaskTransitionEvaluator.resolvePreviousChatState(
            liveSelection: liveSelection,
            cachedSelectedUUID: cache.selectedChatUUID,
            lastKnownSelectedUUID: cache.lastKnownSelectedChatUUID,
            sidebarVisibility: preSidebarVisibility,
            sidebarReadable: sidebarReadable
        )
        let previousCandidateIDs: Set<String> = {
            guard let prev = previousChat.uuid, !prev.isEmpty else { return [] }
            return locateCandidateIDs(prev)
        }()

        var triggered = false
        if let button = axFind(activeWindow, maxDepth: 12, where: { element in
            guard axString(element, kAXRoleAttribute) == "AXButton" else { return false }
            return GeminiUICatalog.isNewChatLabel(axString(element, kAXDescriptionAttribute))
        }), axPress(button) == .success {
            triggered = true
        }
        if !triggered, let item = axFindTopLevelMenuItem(in: application, matching: { info in
            GeminiUICatalog.isNewChatMenuItem(
                title: info.title,
                cmdChar: info.cmdChar,
                cmdModifiers: info.cmdModifiers
            )
        }), axPress(item) == .success {
            triggered = true
        }
        guard triggered else { throw DriverError(message: "Could not find \"New Chat\"", kind: .newChatNotFound) }
        cache.clearConversationRefs()
        cache.contentContainer = nil
        cache.clearSelectedChat(clearLastKnown: false)

        let pressedAt = CFAbsoluteTimeGetCurrent()
        var assignButton: AXUIElement?
        var unknownSince: CFAbsoluteTime?
        var failFastReason: String?
        guard waitUntil(5, intervalUs: 50_000, {
            guard let current = GeminiAX.mainWindow(in: application) else { return false }
            self.updateCachedWindow(current)
            self.cache.composer = nil
            self.cache.composerContainer = nil
            let root = self.cachedContentContainer(in: current)
            if let task = self.findIdentifier("chat-input-mode-assign", in: root, maxDepth: 15) {
                assignButton = task
                return true
            }
            let inTaskNow = self.inTaskMode(current)
            guard inTaskNow else {
                unknownSince = nil
                return false
            }
            if !wasInTaskModeBefore {
                return true
            }
            let liveComposer = GeminiAX.composer(in: root)
            let previousStillSameAndValid: Bool = {
                guard let prev = previousComposer, axIsLiveElement(prev, requireVisibleFrame: true) else { return false }
                guard let live = liveComposer else { return true }
                return axSame(prev, live)
            }()
            if !previousStillSameAndValid {
                return true
            }
            let now = CFAbsoluteTimeGetCurrent()
            let elapsed = now - pressedAt
            let currentVisibility: SidebarVisibility = self.isSidebarCollapsed(current) ? .collapsed : .visible
            let sidebarSelection: SidebarSelectionRelation = {
                guard previousChat.state == .known, currentVisibility == .visible else { return .unknown }
                guard let sidebar = self.cachedSidebarContainer(in: current) else { return .unknown }
                let selectionResult = readSelectedSidebarChatUUID(
                    in: current,
                    sidebar: sidebar,
                    deadline: CFAbsoluteTimeGetCurrent() + 0.08
                )
                return NewTaskTransitionEvaluator.sidebarRelation(
                    previousCandidateIDs: previousCandidateIDs,
                    selectionResult: selectionResult
                )
            }()
            let sidebarUnresolved = sidebarSelection == .unknown || sidebarSelection == .noneSelected
            if previousChat.state != .confirmedBlank && sidebarUnresolved {
                if unknownSince == nil { unknownSince = now }
            } else {
                unknownSince = nil
            }
            let unknownElapsed = unknownSince.map { now - $0 } ?? 0
            let composerEmptyAndNoStop: Bool = {
                guard previousChat.state == .confirmedBlank, elapsed >= 0.35, let live = liveComposer else { return false }
                let empty = axString(live, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                return empty && self.findStopFast(in: current, content: root) == nil
            }()
            switch NewTaskTransitionEvaluator.evaluate(
                foundAssignButton: false,
                inTaskModeNow: inTaskNow,
                wasInTaskModeBefore: wasInTaskModeBefore,
                previousComposerStillSameAndValid: previousStillSameAndValid,
                previousChatState: previousChat.state,
                sidebarVisibility: currentVisibility,
                sidebarSelection: sidebarSelection,
                elapsedSincePress: elapsed,
                unknownSidebarElapsed: unknownElapsed,
                composerEmptyAndNoStop: composerEmptyAndNoStop
            ) {
            case .ready:
                return true
            case .keepWaiting:
                return false
            case .failFast(let reason):
                failFastReason = reason
                return true
            }
        }) else {
            if let current = cache.window ?? GeminiAX.mainWindow(in: application),
               signInScreenVisible(application: application, window: current) {
                throw DriverError(message: Self.signInMessage, kind: .notSignedIn)
            }
            throw DriverError(message: "New chat did not enter an editable state", stage: .newChatTransitionFailed)
        }
        if let failFastReason {
            let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - pressedAt) * 1000).rounded())
            StderrLog.write("newTask failFast reason=\(failFastReason) elapsedMs=\(elapsedMs)")
            throw DriverError(
                message: "Could not confirm new chat transition (\(failFastReason))",
                stage: .newChatTransitionFailed
            )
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
                    throw DriverError(message: Self.signInMessage, kind: .notSignedIn)
                }
                throw DriverError(message: "Did not switch to Task mode", stage: .newChatTransitionFailed)
            }
        }
        // Unconditionally clear stale conversation/composer references on exit so writeAndSend resolves fresh AX handles.
        cache.clearConversationRefs()
        cache.contentContainer = nil
        cache.clearSelectedChat(clearLastKnown: true)
        // Lightweight cleanup: clear any residual folder chip left on a new chat composer.
        if let current = cache.window ?? GeminiAX.mainWindow(in: application),
           let remove = removeFolderButton(current) {
            _ = axPress(remove)
            _ = waitUntil(1.5, intervalUs: 20_000) {
                guard let win = GeminiAX.mainWindow(in: application) else { return false }
                return self.removeFolderButton(win) == nil || self.folderButton(win) != nil
            }
            cache.clearConversationRefs()
        }
    }
    func nextModelMenuItem(application: AXUIElement) -> AXUIElement? {
        axFindTopLevelMenuItem(in: application, matching: { info in
            GeminiUICatalog.isNextModelMenuItem(
                title: info.title,
                cmdChar: info.cmdChar,
                cmdModifiers: info.cmdModifiers
            )
        })
    }
    func previousModelMenuItem(application: AXUIElement) -> AXUIElement? {
        axFindTopLevelMenuItem(in: application, matching: { info in
            GeminiUICatalog.isPreviousModelMenuItem(
                title: info.title,
                cmdChar: info.cmdChar,
                cmdModifiers: info.cmdModifiers
            )
        })
    }
    func selectModelIfNeeded(application: AXUIElement, window: AXUIElement, target: String) throws {
        try selectModelIfNeededImpl(application: application, window: window, target: target)
    }

    private func selectModelIfNeededImpl(application: AXUIElement, window: AXUIElement, target: String) throws {
        guard ModelCatalog.shouldDriveModelPicker(target) else { return }
        let now = CFAbsoluteTimeGetCurrent()
        let uiCurrent = RuntimeConfig.cleaned(readModelName(window: window))
        if let uiCurrent {
            cache.cachedModelName = uiCurrent
            cache.cachedModelAt = now
            if ModelCatalog.modelMatches(uiCurrent, target) {
                return
            }
        }
        guard inTaskMode(window) else {
            throw DriverError(
                message: "Cannot switch models: Gemini.app is not in Task mode",
                stage: .modelSwitchFailed
            )
        }
        guard !signInScreenVisible(application: application, window: window) else {
            throw DriverError(message: Self.signInMessage, kind: .notSignedIn)
        }
        let initialSeen = ModelNameNormalizer.normalizeRaw(uiCurrent ?? "")
        guard !initialSeen.isEmpty else {
            throw DriverError(
                message: "Cannot read current model before cycling; aborting Next Model switch.",
                stage: .modelSwitchFailed
            )
        }
        guard axAttr(application, kAXMenuBarAttribute) != nil else {
            throw DriverError(message: "No menu bar available to switch models", stage: .modelSwitchFailed)
        }
        guard let next = nextModelMenuItem(application: application) else {
            throw DriverError(message: "\"Next Model\" menu item not found", stage: .modelSwitchFailed)
        }
        var before = initialSeen
        var cycleCapture = PickerCycleCapture(initial: initialSeen)
        for _ in 0..<8 {
            guard let seen = stepNextModelLocked(
                application: application,
                nextItem: next,
                before: before,
                focusOp: "selectModelIfNeeded"
            ) else {
                break
            }
            before = seen
            invalidateCycleCacheIfModelExpandedLocked(seen)
            let step = cycleCapture.observe(seen)
            if ModelCatalog.modelMatches(seen, target) {
                cache.cachedModelName = seen
                cache.cachedModelAt = CFAbsoluteTimeGetCurrent()
                cache.composer = nil
                cache.composerContainer = nil
                return
            }
            if case .closedCycle(let ring, let returnedToInitial) = step {
                recordPickerModels(ring, source: .cycle)
                if !returnedToInitial {
                    StderrLog.write(
                        "selectModelIfNeeded cycle initial=\(initialSeen) unreachable_not_restored ring=\(ring.joined(separator: ","))"
                    )
                }
                break
            }
        }
        if cycleCapture.shouldInvalidateOnFailure {
            invalidatePickerCache(preserveFreshCycle: true)
        }
        throw DriverError(
            message: "Model \"\(target)\" is not in the model picker; current model is \"\(before)\"",
            unavailableModel: true,
            kind: .modelUnavailable(requested: target, current: before)
        )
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
        let parsed = GeminiUICatalog.stripModelSuffix(raw)
        if let parsed {
            markPickerCacheStaleIfUnknownModel(parsed)
        }
        return parsed
    }
    func modelButton(_ window: AXUIElement) -> AXUIElement? {
        let content = cachedContentContainer(in: window)
        return CachedAXValidation.resolveModelButton(
            cached: cache.modelButton,
            isCachedValidInContent: {
                axIsLiveElement($0, requireVisibleFrame: true)
                    && axHasAncestor($0, matching: content, maxHops: axDefaultAncestorMaxHops)
            },
            clearCached: { self.cache.modelButton = nil },
            composerContainer: cache.composerContainer,
            content: content,
            isContainerValidInContent: {
                axIsLiveElement($0, requireVisibleFrame: true)
                    && axHasAncestor($0, matching: content, maxHops: axDefaultAncestorMaxHops)
            },
            clearComposerContainer: { self.cache.composerContainer = nil },
            findExactInRoot: { self.findIdentifier("tab_stop_model_selector", in: $0, maxDepth: 14) },
            findExactInWindow: { self.findIdentifier("tab_stop_model_selector", in: window, maxDepth: 18) },
            findFallbackInRoot: { root in
                axFind(root, maxDepth: 16, where: { element in
                    let role = axString(element, kAXRoleAttribute)
                    guard role == "AXButton" || role == "AXPopUpButton" || role == "AXMenuButton" else { return false }
                    return GeminiUICatalog.isModelSelector(
                        description: axString(element, kAXDescriptionAttribute),
                        help: axString(element, kAXHelpAttribute)
                    )
                })
            },
            storeModelButton: { self.cache.modelButton = $0 }
        )
    }
}
