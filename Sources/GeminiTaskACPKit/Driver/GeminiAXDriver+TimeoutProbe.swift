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
        return NoUserRowTimeoutDiagnostics.snapshot(
            selected: secondSel,
            stopAX: stopAX,
            sendEnabled: sendEnabled,
            composer: composerState,
            recentUser: recentUser
        )
    }
}
