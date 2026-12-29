import ApplicationServices
import Foundation

extension LiveGeminiAXDriver {
    func probeNoUserRowTimeoutState(chatUUID: String, shouldCancel: (() -> Bool)?) -> NoUserRowTimeoutSnapshot? {
        let context = computeTimeoutRecentUser(chatUUID: chatUUID)
        if shouldCancel?() == true { return nil }
        guard !isScreenLocked(), !isDisplayAsleep(), AXIsProcessTrusted() else {
            return NoUserRowTimeoutDiagnostics.snapshot(
                selected: .unknown,
                stopAX: nil,
                sendEnabled: nil,
                composer: nil,
                recentUser: context.recentUser
            )
        }
        let timeout = min(1.5, RuntimeConfig.axLockTimeout())
        var cancelledInLock = false
        let snapshot = tryWithAXLock(
            op: "probeNoUserRowTimeoutState",
            timeout: timeout,
            shouldCancel: shouldCancel
        ) {
            let lockedResult = self.probeNoUserRowTimeoutStateLocked(
                chatUUID: chatUUID,
                recentUser: context.recentUser,
                candidateIDs: context.candidateIDs,
                shouldCancel: shouldCancel
            )
            if lockedResult == nil {
                cancelledInLock = true
            }
            return lockedResult
        }
        if cancelledInLock || shouldCancel?() == true { return nil }
        guard let outer = snapshot, let inner = outer else {
            return NoUserRowTimeoutDiagnostics.snapshot(
                selected: .unknown,
                stopAX: nil,
                sendEnabled: nil,
                composer: nil,
                recentUser: context.recentUser
            )
        }
        return inner
    }

    private func computeTimeoutRecentUser(chatUUID: String) -> (recentUser: TimeoutRecentUserState, candidateIDs: Set<String>) {
        sync {
            let candidateIDs = chatUUID.isEmpty ? Set<String>() : locateCandidateIDs(chatUUID)
            guard !chatUUID.isEmpty,
                  let baseline = baselines[chatUUID],
                  baseline.dbBaselineValid,
                  let cutoff = sendPressedAtByChat[chatUUID] ?? baseline.turnStartedAt else {
                return (.unknown, candidateIDs)
            }
            let cutoffRef = Date(timeIntervalSince1970: cutoff).timeIntervalSinceReferenceDate
            do {
                guard let chats = try chatStore.withReader({ reader in
                    try reader.newUserMessageChats(
                        afterMessagePK: baseline.dbUserPK ?? 0,
                        minCreatedTimestamp: cutoffRef
                    )
                }) else {
                    return (.unknown, candidateIDs)
                }
                return (NoUserRowTimeoutDiagnostics.classifyRecentUser(candidateIDs: candidateIDs, chats: chats), candidateIDs)
            } catch {
                return (.unknown, candidateIDs)
            }
        }
    }

    private func probeNoUserRowTimeoutStateLocked(
        chatUUID: String,
        recentUser: TimeoutRecentUserState,
        candidateIDs: Set<String>,
        shouldCancel: (() -> Bool)?
    ) -> NoUserRowTimeoutSnapshot? {
        if shouldCancel?() == true { return nil }
        guard !isScreenLocked(), !isDisplayAsleep(),
              let app = GeminiAX.runningApplication(),
              let (_, window) = cachedWindow(for: app) else {
            return NoUserRowTimeoutDiagnostics.snapshot(
                selected: .unknown,
                stopAX: nil,
                sendEnabled: nil,
                composer: nil,
                recentUser: recentUser
            )
        }
        func readSelectionState() -> TimeoutSelectedChatState {
            if agentViewIsActive(in: window) { return .other }
            let sidebar = cachedSidebarContainer(in: window)
            switch readSelectedSidebarChatUUID(
                in: window,
                sidebar: sidebar,
                deadline: CFAbsoluteTimeGetCurrent() + 0.5
            ) {
            case .selected(let id):
                return SidebarLocate.matchesAny(id, candidateIDs: candidateIDs) ? .match : .other
            case .noneSelected:
                return .none
            case .unreadable:
                return .unknown
            }
        }

        let firstSel = readSelectionState()
        if shouldCancel?() == true { return nil }
        guard !isScreenLocked(), !isDisplayAsleep() else {
            return NoUserRowTimeoutDiagnostics.snapshot(
                selected: .unknown,
                stopAX: nil,
                sendEnabled: nil,
                composer: nil,
                recentUser: recentUser
            )
        }
        if firstSel != .match {
            return NoUserRowTimeoutDiagnostics.snapshot(
                selected: firstSel,
                stopAX: nil,
                sendEnabled: nil,
                composer: nil,
                recentUser: recentUser
            )
        }

        let content = cachedContentContainer(in: window)
        let stopAX = findStopFast(in: window, content: content) != nil

        if shouldCancel?() == true { return nil }
        var cachedSendButton: AXUIElement?
        let sendEnabled: Bool? = {
            guard let button = CachedAXValidation.resolveSendButton(
                cached: cachedSendButton,
                isCachedValidInContent: {
                    axIsLiveElement($0, requireVisibleFrame: true)
                        && axHasAncestor($0, matching: content, maxHops: axDefaultAncestorMaxHops)
                },
                clearCached: { cachedSendButton = nil },
                composerContainer: cache.composerContainer,
                isContainerValidInContent: {
                    axIsLiveElement($0, requireVisibleFrame: true)
                        && axHasAncestor($0, matching: content, maxHops: axDefaultAncestorMaxHops)
                },
                clearComposerContainer: { cache.composerContainer = nil },
                findInContainer: { findSendButton(in: $0, maxDepth: 8) },
                findInContent: { findSendButton(in: content, maxDepth: 18) },
                storeSendButton: { cachedSendButton = $0 }
            ) else {
                return nil
            }
            return axBool(button, kAXEnabledAttribute)
        }()

        if shouldCancel?() == true { return nil }
        let composerState: TimeoutComposerState? = {
            guard let composer = cachedComposer(in: window),
                  axIsLiveElement(composer, requireVisibleFrame: true),
                  axHasAncestor(composer, matching: content, maxHops: axDefaultAncestorMaxHops),
                  GeminiAX.composer(in: content).map({ axSame($0, composer) }) == true else {
                return .unknown
            }
            let status = axAttrStatus(composer, kAXValueAttribute, timeout: 0.4)
            if status.error == .success, let text = status.value as? String {
                return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .empty : .nonempty
            }
            return .unknown
        }()

        if shouldCancel?() == true { return nil }
        guard !isScreenLocked(), !isDisplayAsleep() else {
            return NoUserRowTimeoutDiagnostics.snapshot(
                selected: .unknown,
                stopAX: nil,
                sendEnabled: nil,
                composer: nil,
                recentUser: recentUser
            )
        }
        let secondSel = readSelectionState()
        var failedCard: Bool?
        if secondSel == .match {
            var cardBudget = SubmitTimeoutProbeBudget(deadline: CFAbsoluteTimeGetCurrent() + 0.25, nodesRemaining: 120)
            let cardProbe = probeFailedTurnErrorCardBounded(in: content, budget: &cardBudget)
            failedCard = cardProbe.cardPresent
        }
        return NoUserRowTimeoutDiagnostics.snapshot(
            selected: secondSel,
            stopAX: stopAX,
            sendEnabled: sendEnabled,
            composer: composerState,
            recentUser: recentUser,
            failedCard: failedCard
        )
    }
}

struct FailedTurnCardProbeResult {
    var cardPresent: Bool?
    var tryAgainButton: AXUIElement?
    var nonSpacerRowCount: Int
    var truncated: Bool
}

struct FailedTurnRetryProbeContext: Equatable {
    var dbChatDelta: Int?
    var dbUserDelta: Int?
    var signInVisible: Bool?
    var stopAX: Bool?
    var failedCard: Bool?
    var tryAgainEnabled: Bool
    var nonSpacerRowCount: Int
    var liveSelection: SidebarSelectionReadResult
    var resolvedSelectedChatUUID: String?
    var truncated: Bool
}

struct SubmitTimeoutProbeBudget {
    let deadline: CFAbsoluteTime
    var nodesRemaining: Int
    var truncated = false

    mutating func callTimeout() -> Float {
        let remaining = deadline - CFAbsoluteTimeGetCurrent()
        guard remaining > 0 else {
            truncated = true
            return 0.05
        }
        return Float(min(0.25, max(0.05, remaining)))
    }

    mutating func consumeNode() -> Bool {
        guard nodesRemaining > 0 else {
            truncated = true
            return false
        }
        nodesRemaining -= 1
        return true
    }

    mutating func hasTime() -> Bool {
        if CFAbsoluteTimeGetCurrent() >= deadline {
            truncated = true
            return false
        }
        return true
    }
}

extension LiveGeminiAXDriver {
    func recordSubmitTimeoutSnapshot(_ snapshot: SubmitTimeoutSnapshot) {
        lastSubmitTimeoutSnapshotValue = snapshot
    }

    func computeSubmitTimeoutDBDeltas(
        before: NewChatStoreSnapshot?,
        minCreatedTimestamp: Double?
    ) -> (chat: Int?, user: Int?) {
        guard let before else { return (nil, nil) }
        do {
            guard let loaded = try chatStore.withReader({ reader -> (Int, Int) in
                let rows = try reader.chats(afterRowID: before.maxChatRowID)
                let chatDelta = rows.filter { $0.chatRowID > before.maxChatRowID }.count
                let messages = try reader.newUserMessageChats(
                    afterMessagePK: before.maxMessagePK,
                    minCreatedTimestamp: minCreatedTimestamp
                )
                return (chatDelta, messages.count)
            }) else {
                return (nil, nil)
            }
            return loaded
        } catch {
            return (nil, nil)
        }
    }

    func captureSubmitTimeoutSnapshot(
        phase: SubmitTimeoutPhase,
        confirm: SubmitConfirmReason,
        elapsedMs: Int,
        before: NewChatStoreSnapshot?,
        includeDBDeltas: Bool,
        minCreatedTimestamp: Double?,
        axErr: Int32,
        shouldCancel: (() -> Bool)?,
        sidebarCandidateIDs: Set<String>,
        retryClicked: Bool? = nil
    ) -> SubmitTimeoutSnapshot {
        let probeStart = CFAbsoluteTimeGetCurrent()
        let dbDeltas: (Int?, Int?) = includeDBDeltas
            ? computeSubmitTimeoutDBDeltas(before: before, minCreatedTimestamp: minCreatedTimestamp)
            : (nil, nil)
        if shouldCancel?() == true || isScreenLocked() || isDisplayAsleep() || !AXIsProcessTrusted() {
            return SubmitTimeoutSnapshot(
                phase: phase,
                confirm: confirm,
                elapsedMs: elapsedMs,
                sheets: nil,
                auxWindows: nil,
                popovers: nil,
                signIn: nil,
                taskMode: nil,
                stopAX: nil,
                sendEnabled: nil,
                composerState: .unknown,
                composerEnabled: nil,
                sidebarState: .skipped,
                dbChatDelta: dbDeltas.0,
                dbUserDelta: dbDeltas.1,
                probeMs: Int(((CFAbsoluteTimeGetCurrent() - probeStart) * 1000).rounded()),
                truncated: false,
                axErr: axErr,
                retryClicked: retryClicked
            )
        }
        guard let running = GeminiAX.runningApplication(),
              let (application, window) = cachedWindow(for: running) else {
            return SubmitTimeoutSnapshot(
                phase: phase,
                confirm: confirm,
                elapsedMs: elapsedMs,
                sheets: nil,
                auxWindows: nil,
                popovers: nil,
                signIn: nil,
                taskMode: nil,
                stopAX: nil,
                sendEnabled: nil,
                composerState: .unknown,
                composerEnabled: nil,
                sidebarState: .unreadable,
                dbChatDelta: dbDeltas.0,
                dbUserDelta: dbDeltas.1,
                probeMs: Int(((CFAbsoluteTimeGetCurrent() - probeStart) * 1000).rounded()),
                truncated: false,
                axErr: axErr,
                retryClicked: retryClicked
            )
        }
        var budget = SubmitTimeoutProbeBudget(deadline: probeStart + 0.5, nodesRemaining: 260)
        let plane = captureSubmitTimeoutControlPlaneLocked(
            application: application,
            window: window,
            budget: &budget,
            sidebarCandidateIDs: sidebarCandidateIDs
        )
        return SubmitTimeoutSnapshot(
            phase: phase,
            confirm: confirm,
            elapsedMs: elapsedMs,
            sheets: plane.sheets,
            auxWindows: plane.auxWindows,
            popovers: plane.popovers,
            signIn: plane.signIn,
            taskMode: plane.taskMode,
            stopAX: plane.stopAX,
            sendEnabled: plane.sendEnabled,
            composerState: plane.composerState,
            composerEnabled: plane.composerEnabled,
            sidebarState: plane.sidebarState,
            dbChatDelta: dbDeltas.0,
            dbUserDelta: dbDeltas.1,
            probeMs: Int(((CFAbsoluteTimeGetCurrent() - probeStart) * 1000).rounded()),
            truncated: budget.truncated,
            axErr: axErr,
            failedCard: plane.failedCard,
            retryClicked: retryClicked
        )
    }

    func boundedSignInVisibleForCaptureTimeout(
        shouldCancel: (() -> Bool)?
    ) -> Bool? {
        if shouldCancel?() == true || isScreenLocked() || isDisplayAsleep() || !AXIsProcessTrusted() {
            return nil
        }
        guard let running = GeminiAX.runningApplication(),
              let (application, window) = cachedWindow(for: running) else {
            return nil
        }
        var budget = SubmitTimeoutProbeBudget(deadline: CFAbsoluteTimeGetCurrent() + 0.4, nodesRemaining: 200)
        return probeSignInVisibleBounded(application: application, mainWindow: window, budget: &budget)
    }

    private struct SubmitTimeoutControlPlane {
        var sheets: Int?
        var auxWindows: Int?
        var popovers: Int?
        var signIn: Bool?
        var taskMode: Bool?
        var stopAX: Bool?
        var sendEnabled: Bool?
        var composerState: TimeoutComposerState = .unknown
        var composerEnabled: Bool?
        var sidebarState: TimeoutSidebarState = .unreadable
        var failedCard: Bool?
    }

    private func captureSubmitTimeoutControlPlaneLocked(
        application: AXUIElement,
        window: AXUIElement,
        budget: inout SubmitTimeoutProbeBudget,
        sidebarCandidateIDs: Set<String>
    ) -> SubmitTimeoutControlPlane {
        var plane = SubmitTimeoutControlPlane()
        plane.sheets = probeSheetCount(window: window, budget: &budget)
        plane.auxWindows = probeAuxWindowCount(application: application, mainWindow: window, budget: &budget)
        let content = cachedContentContainer(in: window)
        let composerElement = probeFindRoleBounded("AXTextArea", in: content, maxDepth: 14, budget: &budget)
        if let composerElement, let composer = probeComposerAttributes(composerElement, budget: &budget) {
            plane.composerState = composer.state
            plane.composerEnabled = composer.enabled
        }
        plane.stopAX = probeStopVisibleBounded(content: content, budget: &budget)
        if let send = probeSendButtonBounded(content: content, budget: &budget) {
            plane.sendEnabled = send.enabled
        }
        plane.taskMode = probeTaskModeBounded(content: content, composer: composerElement, budget: &budget)
        plane.sidebarState = probeSidebarStateBounded(window: window, candidateIDs: sidebarCandidateIDs, budget: &budget)
        let failedTurnProbe = probeFailedTurnErrorCardBounded(in: content, budget: &budget)
        plane.failedCard = failedTurnProbe.cardPresent
        plane.popovers = probePopoverCount(window: window, budget: &budget)
        plane.signIn = probeSignInVisibleBounded(
            application: application,
            mainWindow: window,
            knownHasComposer: composerElement != nil,
            budget: &budget
        )
        return plane
    }

    private func probeSheetCount(window: AXUIElement, budget: inout SubmitTimeoutProbeBudget) -> Int? {
        guard budget.hasTime(), budget.consumeNode() else { return nil }
        let status = axAttrStatus(window, "AXSheets", timeout: budget.callTimeout())
        guard status.error == .success, let sheets = status.value as? [AXUIElement] else {
            return status.error == .success ? 0 : nil
        }
        return sheets.count
    }

    private func probeAuxWindowCount(
        application: AXUIElement,
        mainWindow: AXUIElement,
        budget: inout SubmitTimeoutProbeBudget
    ) -> Int? {
        guard budget.hasTime(), budget.consumeNode() else { return nil }
        let status = axAttrStatus(application, kAXWindowsAttribute, timeout: budget.callTimeout())
        guard status.error == .success, let windows = status.value as? [AXUIElement] else { return nil }
        var count = 0
        for window in windows {
            guard budget.hasTime(), budget.consumeNode() else { budget.truncated = true; break }
            if axSame(window, mainWindow) { continue }
            guard let values = axCopyMultiple(
                window,
                attributes: submitTimeoutWindowAttrs,
                timeout: budget.callTimeout()
            ), values.count == 4 else { continue }
            let subrole = values[0] as? String ?? ""
            let identifier = values[1] as? String ?? ""
            if subrole == "AXSystemDialog" || subrole == "AXStandardWindow" { continue }
            if identifier == "open-panel" || identifier == GeminiAX.sidebarSearchSheetID { continue }
            if let size = axExtractSizeFromProbe(values[3]),
               size.width > 1, size.height > 1 {
                count += 1
            }
        }
        return count
    }

    private func probePopoverCount(window: AXUIElement, budget: inout SubmitTimeoutProbeBudget) -> Int? {
        var count = 0
        var stack: [(AXUIElement, Int)] = [(window, 0)]
        while let (element, depth) = stack.popLast() {
            guard budget.hasTime(), budget.consumeNode() else { budget.truncated = true; break }
            guard depth <= 4 else { continue }
            guard let values = axCopyMultiple(
                element,
                attributes: submitTimeoutNodeAttrs,
                timeout: budget.callTimeout()
            ), values.count == 2 else { continue }
            let role = values[0] as? String ?? ""
            if role == "AXPopover" { count += 1 }
            if depth < 4, let children = values[1] as? [AXUIElement] {
                let skip = role == "AXScrollArea" || role == "AXOutline"
                if !skip {
                    for child in children { stack.append((child, depth + 1)) }
                }
            }
        }
        return count
    }

    private func probeTaskModeBounded(
        content: AXUIElement,
        composer: AXUIElement?,
        budget: inout SubmitTimeoutProbeBudget
    ) -> Bool? {
        if probeFindIdentifierBounded("chat-input-mode-assign", in: content, maxDepth: 8, budget: &budget) != nil {
            return true
        }
        if let composer {
            guard budget.hasTime(), budget.consumeNode() else { return nil }
            let status = axAttrStatus(composer, kAXDescriptionAttribute, timeout: budget.callTimeout())
            if status.error == .success, let description = status.value as? String {
                return GeminiUICatalog.isTaskModeComposer(description)
            }
        }
        return budget.truncated ? nil : false
    }

    private func probeStopVisibleBounded(content: AXUIElement, budget: inout SubmitTimeoutProbeBudget) -> Bool? {
        let wasTruncated = budget.truncated
        if probeFindIdentifierBounded("stop_button", in: content, maxDepth: 14, budget: &budget) != nil {
            return true
        }
        return (!wasTruncated && budget.truncated) ? nil : false
    }

    private struct BoundedSendProbe {
        var enabled: Bool
    }

    private func probeSendButtonBounded(
        content: AXUIElement,
        budget: inout SubmitTimeoutProbeBudget
    ) -> BoundedSendProbe? {
        guard let button = probeFindIdentifierBounded("send_button", in: content, maxDepth: 16, budget: &budget) else {
            return nil
        }
        guard budget.hasTime(), budget.consumeNode() else { return nil }
        let status = axAttrStatus(button, kAXEnabledAttribute, timeout: budget.callTimeout())
        switch status.error {
        case .success:
            if let value = status.value as? Bool { return BoundedSendProbe(enabled: value) }
            if let number = status.value as? NSNumber { return BoundedSendProbe(enabled: number.boolValue) }
            return nil
        default:
            return nil
        }
    }

    private struct BoundedComposerProbe {
        var state: TimeoutComposerState
        var enabled: Bool?
    }

    private func probeComposerAttributes(
        _ composer: AXUIElement,
        budget: inout SubmitTimeoutProbeBudget
    ) -> BoundedComposerProbe? {
        guard budget.hasTime(), budget.consumeNode() else { return nil }
        let valueStatus = axAttrStatus(composer, kAXValueAttribute, timeout: budget.callTimeout())
        let enabledStatus = axAttrStatus(composer, kAXEnabledAttribute, timeout: budget.callTimeout())
        let state: TimeoutComposerState
        if valueStatus.error == .success, let text = valueStatus.value as? String {
            state = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .empty : .nonempty
        } else {
            state = .unknown
        }
        let enabled: Bool?
        switch enabledStatus.error {
        case .success:
            if let value = enabledStatus.value as? Bool { enabled = value }
            else if let number = enabledStatus.value as? NSNumber { enabled = number.boolValue }
            else { enabled = nil }
        default:
            enabled = nil
        }
        return BoundedComposerProbe(state: state, enabled: enabled)
    }

    private func probeSidebarStateBounded(
        window: AXUIElement,
        candidateIDs: Set<String>,
        budget: inout SubmitTimeoutProbeBudget
    ) -> TimeoutSidebarState {
        guard !candidateIDs.isEmpty else { return .skipped }
        guard budget.hasTime() else { return .unreadable }
        if agentViewIsActive(in: window) { return .mismatch }
        guard budget.hasTime() else { return .unreadable }
        let sidebar = cachedSidebarContainer(in: window)
        let deadline = budget.deadline
        switch readSelectedSidebarChatUUID(in: window, sidebar: sidebar, deadline: deadline) {
        case .selected(let id):
            return SidebarLocate.matchesAny(id, candidateIDs: candidateIDs) ? .match : .mismatch
        case .noneSelected:
            return .none
        case .unreadable:
            return .unreadable
        }
    }

    private func probeSignInVisibleBounded(
        application: AXUIElement,
        mainWindow: AXUIElement,
        knownHasComposer: Bool? = nil,
        budget: inout SubmitTimeoutProbeBudget
    ) -> Bool? {
        guard budget.hasTime() else { return nil }
        let hasComposer: Bool
        if let knownHasComposer {
            hasComposer = knownHasComposer
        } else {
            let content = cachedContentContainer(in: mainWindow)
            hasComposer = probeFindRoleBounded("AXTextArea", in: content, maxDepth: 10, budget: &budget) != nil
        }
        let authStatus = AccountResolver.authStatus()
        return SignedOutDetector.isSignedOut(authStatus: authStatus, hasComposer: hasComposer) {
            if probeIsSignInWindowBounded(mainWindow, budget: &budget, composerChecked: true) { return true }
            guard budget.hasTime(), budget.consumeNode() else { return false }
            let status = axAttrStatus(application, kAXWindowsAttribute, timeout: budget.callTimeout())
            guard status.error == .success, let windows = status.value as? [AXUIElement] else { return false }
            for window in windows where !axSame(window, mainWindow) {
                if probeIsSignInWindowBounded(window, budget: &budget, composerChecked: false) { return true }
            }
            return false
        }
    }

    private func probeIsSignInWindowBounded(
        _ window: AXUIElement,
        budget: inout SubmitTimeoutProbeBudget,
        composerChecked: Bool
    ) -> Bool {
        if !composerChecked {
            let content = cachedContentContainer(in: window)
            if probeFindRoleBounded("AXTextArea", in: content, maxDepth: 6, budget: &budget) != nil {
                return false
            }
        }
        guard budget.hasTime(), budget.consumeNode() else { return false }
        let titleStatus = axAttrStatus(window, kAXTitleAttribute, timeout: budget.callTimeout())
        let title = titleStatus.value as? String ?? ""
        var texts: [String] = []
        var buttons: [String] = []
        var stack: [(AXUIElement, Int)] = [(window, 0)]
        while let (element, depth) = stack.popLast() {
            guard budget.hasTime(), budget.consumeNode() else { break }
            guard depth <= 6 else { continue }
            guard let values = axCopyMultiple(
                element,
                attributes: submitTimeoutSignInAttrs,
                timeout: budget.callTimeout()
            ), values.count == 5 else { continue }
            let role = values[0] as? String ?? ""
            if role == "AXScrollArea" || role == "AXOutline" { continue }
            if role == "AXStaticText" || role == "AXHeading" {
                for raw in [values[1], values[2], values[3]] {
                    if let text = raw as? String, !text.isEmpty { texts.append(text) }
                }
            } else if role == "AXButton" {
                for raw in [values[1], values[3], values[2]] {
                    if let text = raw as? String, !text.isEmpty { buttons.append(text) }
                }
            }
            if depth < 6, let children = values[4] as? [AXUIElement] {
                for child in children { stack.append((child, depth + 1)) }
            }
        }
        return GeminiUICatalog.isSignInScreen(
            windowTitle: title,
            texts: texts,
            buttons: buttons,
            hasComposer: false
        )
    }

    func probeFailedTurnRetryCandidateLocked(
        before: NewChatStoreSnapshot,
        initialSelection: SidebarSelectionReadResult,
        minCreatedTimestamp: Double,
        shouldCancel: (() -> Bool)?
    ) -> (context: FailedTurnRetryProbeContext, button: AXUIElement?)? {
        if shouldCancel?() == true || isScreenLocked() || isDisplayAsleep() || !AXIsProcessTrusted() {
            return nil
        }
        guard let running = GeminiAX.runningApplication(),
              let (application, window) = cachedWindow(for: running) else {
            return nil
        }
        let deltas = computeSubmitTimeoutDBDeltas(before: before, minCreatedTimestamp: minCreatedTimestamp)
        let content = cachedContentContainer(in: window)
        var budget = SubmitTimeoutProbeBudget(deadline: CFAbsoluteTimeGetCurrent() + 0.35, nodesRemaining: 150)
        let stopAX = probeStopVisibleBounded(content: content, budget: &budget)
        let signIn = probeSignInVisibleBounded(
            application: application,
            mainWindow: window,
            knownHasComposer: nil,
            budget: &budget
        )
        let cardProbe = probeFailedTurnErrorCardBounded(in: content, budget: &budget)
        let tryAgainEnabled = cardProbe.tryAgainButton != nil
        let sidebar = cachedSidebarContainer(in: window)
        let live = readSelectedSidebarChatUUID(in: window, sidebar: sidebar, deadline: CFAbsoluteTimeGetCurrent() + 0.35)
        var resolvedID: String?
        if case .selected(let raw) = live {
            resolvedID = raw
            if let map = try? chatStore.withReader({ try $0.sidebarChatMetas(matching: [raw]) }),
               let resolved = map[raw]?.chatUUID, !resolved.isEmpty {
                resolvedID = resolved
            }
        }
        let context = FailedTurnRetryProbeContext(
            dbChatDelta: deltas.0,
            dbUserDelta: deltas.1,
            signInVisible: signIn,
            stopAX: stopAX,
            failedCard: cardProbe.cardPresent,
            tryAgainEnabled: tryAgainEnabled,
            nonSpacerRowCount: cardProbe.nonSpacerRowCount,
            liveSelection: live,
            resolvedSelectedChatUUID: resolvedID,
            truncated: budget.truncated || cardProbe.truncated
        )
        return (context, cardProbe.tryAgainButton)
    }

    func probeFailedTurnErrorCardBounded(
        in content: AXUIElement,
        budget: inout SubmitTimeoutProbeBudget
    ) -> FailedTurnCardProbeResult {
        var result = FailedTurnCardProbeResult(cardPresent: false, tryAgainButton: nil, nonSpacerRowCount: 0, truncated: false)
        guard let scroll = locateTranscriptScrollArea(in: content, budget: &budget) else {
            if budget.truncated { result.cardPresent = nil }
            result.truncated = budget.truncated
            return result
        }
        let rows = collectTranscriptRows(in: scroll, budget: &budget)
        let nonSpacer = rows.filter { !isTranscriptSpacerRow($0, budget: &budget) }
        result.nonSpacerRowCount = min(3, nonSpacer.count)
        guard let targetRow = nonSpacer.last else {
            if budget.truncated { result.cardPresent = nil }
            result.truncated = budget.truncated
            return result
        }
        inspectFailedTurnRow(targetRow, budget: &budget, into: &result)
        result.truncated = budget.truncated
        if result.cardPresent == nil && !budget.truncated { result.cardPresent = false }
        return result
    }

    private func locateTranscriptScrollArea(
        in content: AXUIElement,
        budget: inout SubmitTimeoutProbeBudget,
        depth: Int = 0
    ) -> AXUIElement? {
        guard depth <= 3, budget.hasTime(), budget.consumeNode() else { return nil }
        guard let values = axCopyMultiple(
            content,
            attributes: submitTimeoutNodeAttrs,
            timeout: budget.callTimeout()
        ), values.count == 2 else { return nil }
        let role = values[0] as? String ?? ""
        if role == "AXOutline" || role == "AXRow" || role == "AXMenu" || role == "AXMenuBar" {
            return nil
        }
        if role == "AXScrollArea" {
            if transcriptScrollAreaLooksLikeTranscript(content, budget: &budget) {
                return content
            }
            return nil
        }
        let children = values[1] as? [AXUIElement] ?? []
        for child in children {
            if let found = locateTranscriptScrollArea(in: child, budget: &budget, depth: depth + 1) {
                return found
            }
            if !budget.hasTime() { break }
        }
        return nil
    }

    private func transcriptScrollAreaLooksLikeTranscript(
        _ scroll: AXUIElement,
        budget: inout SubmitTimeoutProbeBudget
    ) -> Bool {
        guard budget.hasTime(), budget.consumeNode() else { return false }
        guard let values = axCopyMultiple(scroll, attributes: submitTimeoutNodeAttrs, timeout: budget.callTimeout()),
              values.count == 2 else { return false }
        let children = values[1] as? [AXUIElement] ?? []
        for child in children {
            guard budget.consumeNode() else { return false }
            guard let childVals = axCopyMultiple(child, attributes: submitTimeoutIDScanAttrs, timeout: budget.callTimeout()),
                  childVals.count == 3 else { continue }
            let childRole = childVals[0] as? String ?? ""
            if childRole == "AXTextArea" || childRole == "AXOutline" { return false }
        }
        return hasTranscriptRowDescendant(scroll, depth: 0, budget: &budget)
    }

    private func hasTranscriptRowDescendant(
        _ element: AXUIElement,
        depth: Int,
        budget: inout SubmitTimeoutProbeBudget
    ) -> Bool {
        guard depth <= 2, budget.hasTime(), budget.consumeNode() else { return false }
        guard let values = axCopyMultiple(element, attributes: submitTimeoutIDScanAttrs, timeout: budget.callTimeout()),
              values.count == 3 else { return false }
        let role = values[0] as? String ?? ""
        if role == "AXRow" { return true }
        if role == "AXColumn" { return false }
        let children = values[2] as? [AXUIElement] ?? []
        for child in children {
            if hasTranscriptRowDescendant(child, depth: depth + 1, budget: &budget) { return true }
        }
        return false
    }

    private func collectTranscriptRows(
        in scroll: AXUIElement,
        budget: inout SubmitTimeoutProbeBudget
    ) -> [AXUIElement] {
        // Walk children in reverse (bottom-to-top) and cap at the last 6 rows so long
        // follow-up transcripts stay O(6) instead of starving the node budget from row 0.
        var tailRowsReversed: [AXUIElement] = []
        var stack: [(AXUIElement, Int)] = [(scroll, 0)]
        while let (element, depth) = stack.popLast() {
            if tailRowsReversed.count >= 6 { break }
            guard budget.hasTime(), budget.consumeNode() else { budget.truncated = true; break }
            guard depth <= 4 else { continue }
            guard let values = axCopyMultiple(element, attributes: submitTimeoutIDScanAttrs, timeout: budget.callTimeout()),
                  values.count == 3 else { continue }
            let role = values[0] as? String ?? ""
            let id = values[1] as? String ?? ""
            if role == "AXColumn", id == "content" { continue }
            if role == "AXRow" {
                tailRowsReversed.append(element)
                continue
            }
            let children = values[2] as? [AXUIElement] ?? []
            for child in children { stack.append((child, depth + 1)) }
        }
        return tailRowsReversed.reversed()
    }

    private func isTranscriptSpacerRow(_ row: AXUIElement, budget: inout SubmitTimeoutProbeBudget) -> Bool {
        return transcriptRowLeafCount(row, depth: 0, budget: &budget) == 0
    }

    private func transcriptRowLeafCount(
        _ element: AXUIElement,
        depth: Int,
        budget: inout SubmitTimeoutProbeBudget
    ) -> Int {
        // Any non-empty container deeper than 3 is not a spacer row (fail closed).
        guard depth <= 3 else { return 1 }
        guard budget.hasTime(), budget.consumeNode() else {
            budget.truncated = true
            return 1
        }
        guard let values = axCopyMultiple(
            element,
            attributes: failedTurnRowScanAttrs,
            timeout: budget.callTimeout()
        ), values.count == 6 else { return 1 }
        let role = values[0] as? String ?? ""
        let children = values[5] as? [AXUIElement] ?? []
        if role == "AXStaticText" || role == "AXButton" || role == "AXHeading" || role == "AXImage" {
            return 1
        }
        if children.isEmpty { return 0 }
        var count = 0
        for child in children {
            count += transcriptRowLeafCount(child, depth: depth + 1, budget: &budget)
            if count > 0 { return count }
        }
        return count
    }

    private func inspectFailedTurnRow(
        _ row: AXUIElement,
        budget: inout SubmitTimeoutProbeBudget,
        into result: inout FailedTurnCardProbeResult
    ) {
        var stack: [(AXUIElement, Int)] = [(row, 0)]
        while let (element, depth) = stack.popLast() {
            guard depth <= 5 else { continue }
            guard budget.hasTime(), budget.consumeNode() else {
                budget.truncated = true
                result.truncated = true
                if result.cardPresent != true {
                    result.cardPresent = nil
                }
                return
            }
            guard let values = axCopyMultiple(
                element,
                attributes: failedTurnRowScanAttrs,
                timeout: budget.callTimeout()
            ), values.count == 6 else { continue }
            let role = values[0] as? String ?? ""
            let identifier = values[1] as? String ?? ""
            let title = values[2] as? String ?? ""
            let description = values[3] as? String ?? ""
            let enabled = probeBoolValue(values[4]) ?? false
            if identifier == GeminiUICatalog.failedTurnErrorViewID {
                result.cardPresent = true
            }
            if GeminiUICatalog.isFailedTurnTryAgainButton(
                identifier: identifier,
                role: role,
                title: title,
                description: description
            ), enabled, result.tryAgainButton == nil {
                result.tryAgainButton = element
            }
            if let children = values[5] as? [AXUIElement] {
                for child in children.reversed() { stack.append((child, depth + 1)) }
            }
        }
    }

    private func probeBoolValue(_ raw: AnyObject?) -> Bool? {
        if let value = raw as? Bool { return value }
        if let number = raw as? NSNumber { return number.boolValue }
        return nil
    }

    private var failedTurnRowScanAttrs: CFArray {
        [
            kAXRoleAttribute,
            "AXIdentifier",
            kAXTitleAttribute,
            kAXDescriptionAttribute,
            kAXEnabledAttribute,
            kAXChildrenAttribute,
        ] as CFArray
    }

    private func probeFindIdentifierBounded(
        _ target: String,
        in element: AXUIElement,
        maxDepth: Int,
        depth: Int = 0,
        budget: inout SubmitTimeoutProbeBudget
    ) -> AXUIElement? {
        guard depth <= maxDepth, budget.hasTime(), budget.consumeNode() else { return nil }
        guard let values = axCopyMultiple(
            element,
            attributes: submitTimeoutIDScanAttrs,
            timeout: budget.callTimeout()
        ), values.count == 3 else { return nil }
        let identifier = values[1] as? String ?? ""
        if identifier == target { return element }
        let role = values[0] as? String ?? ""
        if role == "AXRow" || role == "AXOutline" || role == "AXMenu" || role == "AXMenuBar" { return nil }
        let children = values[2] as? [AXUIElement] ?? []
        for child in children {
            if let found = probeFindIdentifierBounded(target, in: child, maxDepth: maxDepth, depth: depth + 1, budget: &budget) {
                return found
            }
        }
        return nil
    }

    private func probeFindRoleBounded(
        _ targetRole: String,
        in element: AXUIElement,
        maxDepth: Int,
        depth: Int = 0,
        budget: inout SubmitTimeoutProbeBudget
    ) -> AXUIElement? {
        guard depth <= maxDepth, budget.hasTime(), budget.consumeNode() else { return nil }
        guard let values = axCopyMultiple(
            element,
            attributes: submitTimeoutIDScanAttrs,
            timeout: budget.callTimeout()
        ), values.count == 3 else { return nil }
        let role = values[0] as? String ?? ""
        if role == targetRole { return element }
        if role == "AXRow" || role == "AXOutline" || role == "AXMenu" || role == "AXMenuBar" { return nil }
        let children = values[2] as? [AXUIElement] ?? []
        for child in children {
            if let found = probeFindRoleBounded(targetRole, in: child, maxDepth: maxDepth, depth: depth + 1, budget: &budget) {
                return found
            }
        }
        return nil
    }

    private var submitTimeoutWindowAttrs: CFArray {
        [
            kAXSubroleAttribute,
            "AXIdentifier",
            kAXPositionAttribute,
            kAXSizeAttribute,
        ] as CFArray
    }

    private var submitTimeoutNodeAttrs: CFArray {
        [kAXRoleAttribute, kAXChildrenAttribute] as CFArray
    }

    private var submitTimeoutIDScanAttrs: CFArray {
        [kAXRoleAttribute, "AXIdentifier", kAXChildrenAttribute] as CFArray
    }

    private var submitTimeoutSignInAttrs: CFArray {
        [
            kAXRoleAttribute,
            kAXTitleAttribute,
            kAXValueAttribute,
            kAXDescriptionAttribute,
            kAXChildrenAttribute,
        ] as CFArray
    }

    private func axExtractSizeFromProbe(_ raw: AnyObject?) -> CGSize? {
        guard let raw else { return nil }
        let ref = raw as CFTypeRef
        guard CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
        var size = CGSize.zero
        return AXValueGetValue(ref as! AXValue, .cgSize, &size) ? size : nil
    }
}
