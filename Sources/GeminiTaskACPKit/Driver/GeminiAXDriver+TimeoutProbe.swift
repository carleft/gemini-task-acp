import ApplicationServices
import Foundation

extension LiveGeminiAXDriver {
    func probeNoUserRowTimeoutState(chatUUID: String, shouldCancel: (() -> Bool)?) -> NoUserRowTimeoutSnapshot? {
        let recentUser = computeTimeoutRecentUser(chatUUID: chatUUID)
        if shouldCancel?() == true { return nil }
        guard !isScreenLocked(), !isDisplayAsleep(), AXIsProcessTrusted() else {
            return NoUserRowTimeoutSnapshot(
                selected: .unknown,
                stopAX: nil,
                sendEnabled: nil,
                composer: nil,
                recentUser: recentUser
            )
        }
        let timeout = min(1.5, RuntimeConfig.axLockTimeout())
        let snapshot = tryWithAXLock(
            op: "probeNoUserRowTimeoutState",
            timeout: timeout,
            shouldCancel: shouldCancel
        ) {
            self.probeNoUserRowTimeoutStateLocked(chatUUID: chatUUID, recentUser: recentUser)
        }
        guard let snapshot else {
            if shouldCancel?() == true { return nil }
            return NoUserRowTimeoutSnapshot(
                selected: .unknown,
                stopAX: nil,
                sendEnabled: nil,
                composer: nil,
                recentUser: recentUser
            )
        }
        return snapshot
    }

    private func computeTimeoutRecentUser(chatUUID: String) -> TimeoutRecentUserState {
        sync {
            guard !chatUUID.isEmpty,
                  let baseline = baselines[chatUUID],
                  baseline.dbBaselineValid,
                  let started = baseline.turnStartedAt else {
                return .unknown
            }
            let startedRef = Date(timeIntervalSince1970: started).timeIntervalSinceReferenceDate
            let candidateIDs = locateCandidateIDs(chatUUID)
            do {
                guard let chats = try chatStore.withReader({ reader in
                    try reader.newUserMessageChats(
                        afterMessagePK: baseline.dbUserPK ?? 0,
                        minCreatedTimestamp: startedRef
                    )
                }) else {
                    return .unknown
                }
                return NoUserRowTimeoutDiagnostics.classifyRecentUser(candidateIDs: candidateIDs, chats: chats)
            } catch {
                return .unknown
            }
        }
    }

    private func probeNoUserRowTimeoutStateLocked(
        chatUUID: String,
        recentUser: TimeoutRecentUserState
    ) -> NoUserRowTimeoutSnapshot {
        guard let app = GeminiAX.runningApplication(),
              let (_, window) = cachedWindow(for: app) else {
            return NoUserRowTimeoutSnapshot(
                selected: .unknown,
                stopAX: nil,
                sendEnabled: nil,
                composer: nil,
                recentUser: recentUser
            )
        }
        let candidateIDs = locateCandidateIDs(chatUUID)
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
        if firstSel != .match {
            return NoUserRowTimeoutSnapshot(
                selected: firstSel,
                stopAX: nil,
                sendEnabled: nil,
                composer: nil,
                recentUser: recentUser
            )
        }

        let content = cachedContentContainer(in: window)
        let stopAX = findStopFast(in: window, content: content) != nil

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

        let secondSel = readSelectionState()
        if secondSel != .match {
            return NoUserRowTimeoutSnapshot(
                selected: secondSel,
                stopAX: nil,
                sendEnabled: nil,
                composer: nil,
                recentUser: recentUser
            )
        }

        return NoUserRowTimeoutSnapshot(
            selected: .match,
            stopAX: stopAX,
            sendEnabled: sendEnabled,
            composer: composerState,
            recentUser: recentUser
        )
    }
}
