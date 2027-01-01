import Foundation

enum SendConfirmCoordinator {
    /// P2.2: Wait for send confirmation without scanning for backup popups on the happy path.
    /// Only if initial confirmation times out, attempt `dismissBackup` once and run a short
    /// post-dismiss confirmation wait.
    @discardableResult
    static func confirmSend(
        waitPrimary: () -> Bool,
        dismissBackup: () -> Bool,
        waitAfterDismiss: () -> Bool,
        isCancelled: () -> Bool = { false }
    ) -> Bool {
        if isCancelled() { return false }
        if waitPrimary() {
            return !isCancelled()
        }
        if isCancelled() { return false }
        if dismissBackup() {
            if isCancelled() { return false }
            return waitAfterDismiss() && !isCancelled()
        }
        return false
    }
}

/// Pure decision helper for composer write retries with cache invalidation and bounded backoff.
enum ComposerWriteCoordinator {
    struct AttemptOutcome: Equatable {
        var succeeded: Bool
        var axErrorRaw: Int32 = 0
        var readBackLen: Int = 0
        var windowFound: Bool = true
        var composerFound: Bool = true
        var composerEnabled: Bool = true
    }

    struct Result: Equatable {
        var succeeded: Bool
        var attempts: Int
        var lastErrorRaw: Int32
        var lastReadBackLen: Int
        var lastWindowFound: Bool = true
        var lastComposerFound: Bool = true
    }

    static let defaultBackoffSeconds: [TimeInterval] = [0.10, 0.20]

    static func normalize(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .precomposedStringWithCanonicalMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Verifies that composer readback strictly matches `expected` after normalization
    /// (CRLF/CR -> LF, Unicode NFC, leading/trailing trim).
    static func readBackMatches(expected: String, actual: String) -> Bool {
        let exp = normalize(expected)
        let act = normalize(actual)
        if exp.isEmpty { return act.isEmpty }
        guard !act.isEmpty else { return false }
        return act == exp
    }

    static func writeWithRetry(
        maxAttempts: Int = 3,
        backoffSeconds: [TimeInterval] = defaultBackoffSeconds,
        sleep: (TimeInterval) -> Void,
        invalidateCache: () -> Void,
        attemptWrite: (Int) -> AttemptOutcome
    ) -> Result {
        let total = max(1, maxAttempts)
        var lastErr: Int32 = 0
        var lastLen = 0
        var lastWindowFound = true
        var lastComposerFound = true
        for attempt in 0..<total {
            if attempt > 0 {
                let idx = min(attempt - 1, max(0, backoffSeconds.count - 1))
                let delay = backoffSeconds.isEmpty ? 0 : backoffSeconds[idx]
                if delay > 0 { sleep(delay) }
                invalidateCache()
            }
            let outcome = attemptWrite(attempt)
            lastErr = outcome.axErrorRaw
            lastLen = outcome.readBackLen
            lastWindowFound = outcome.windowFound
            lastComposerFound = outcome.composerFound
            if outcome.succeeded {
                return Result(succeeded: true, attempts: attempt + 1, lastErrorRaw: 0, lastReadBackLen: outcome.readBackLen)
            }
        }
        return Result(
            succeeded: false,
            attempts: total,
            lastErrorRaw: lastErr,
            lastReadBackLen: lastLen,
            lastWindowFound: lastWindowFound,
            lastComposerFound: lastComposerFound
        )
    }
}

/// Pure decision helper unifying AX and DB send confirmation so already-sent follow-ups
/// are not falsely reported as `MAYBE_SENT`.
enum FollowupSendConfirmCoordinator {
    enum Outcome: Equatable {
        case confirmedByAX
        case confirmedByDB
        case maybeSent
    }

    static func evaluate(
        axConfirmed: Bool,
        waitDBConfirmed: () throws -> Bool
    ) rethrows -> Outcome {
        if axConfirmed { return .confirmedByAX }
        return try waitDBConfirmed() ? .confirmedByDB : .maybeSent
    }
}

/// Pure decision helper preventing visible detached ("ghost") SwiftUI composer nodes
/// from falsely confirming a send without `stop_button`, a DB user row, or verified button state.
enum SubmitConfirmReason: String, Equatable, Sendable {
    case stopAX
    case dbUser
    case emptyAndDisabled
    case chipsDropped
    case dbFallback
    case unknown
}

enum SubmitBindingKind: String, Equatable, Sendable {
    case existing
    case newWithUser
    case newWithoutUser
    case unknown
}

struct SubmitDiagnostics: Equatable, Sendable {
    var confirm: SubmitConfirmReason
    var binding: SubmitBindingKind
    var failedTurnRetried: Bool = false
}

enum TimeoutSelectedChatState: String, Equatable, Sendable {
    case match
    case other
    case none
    case unknown
}

enum TimeoutComposerState: String, Equatable, Sendable {
    case empty
    case nonempty
    case unknown
}

enum SubmitTimeoutPhase: String, Equatable, Sendable {
    case writeSendMaybeSent
    case writeSendFailedTurn
    case captureChatUUIDTimeout
    case captureChatUUIDSignIn
    case captureChatUUIDFailedTurn
    case noUserRowTimeout
}

enum TimeoutSidebarState: String, Equatable, Sendable {
    case match
    case mismatch
    case unreadable
    case skipped
    case none
}

struct SubmitTimeoutSnapshot: Equatable, Sendable {
    var phase: SubmitTimeoutPhase
    var confirm: SubmitConfirmReason
    var elapsedMs: Int
    var sheets: Int?
    var auxWindows: Int?
    var popovers: Int?
    var signIn: Bool?
    var taskMode: Bool?
    var stopAX: Bool?
    var sendEnabled: Bool?
    var composerState: TimeoutComposerState
    var composerEnabled: Bool?
    var sidebarState: TimeoutSidebarState
    var dbChatDelta: Int?
    var dbUserDelta: Int?
    var probeMs: Int
    var truncated: Bool
    var axErr: Int32
    var failedCard: Bool? = nil
    var retryClicked: Bool? = nil

    func logFields() -> String {
        [
            "phase=\(phase.rawValue)",
            "confirm=\(confirm.rawValue)",
            "elapsedMs=\(elapsedMs)",
            "sheets=\(optionalIntToken(sheets))",
            "auxWindows=\(optionalIntToken(auxWindows))",
            "popovers=\(optionalIntToken(popovers))",
            "signIn=\(optionalBoolToken(signIn))",
            "taskMode=\(optionalBoolToken(taskMode))",
            "stopAX=\(optionalBoolToken(stopAX))",
            "sendEnabled=\(optionalBoolToken(sendEnabled))",
            "composerState=\(composerState.rawValue)",
            "composerEnabled=\(optionalBoolToken(composerEnabled))",
            "sidebarState=\(sidebarState.rawValue)",
            "dbChatDelta=\(optionalIntToken(dbChatDelta))",
            "dbUserDelta=\(optionalIntToken(dbUserDelta))",
            "probeMs=\(probeMs)",
            "truncated=\(truncated ? 1 : 0)",
            "axErr=\(axErr)",
            "failedCard=\(optionalBoolToken(failedCard))",
            "retryClicked=\(optionalBoolToken(retryClicked))",
        ].joined(separator: " ")
    }

    private func optionalIntToken(_ value: Int?) -> String {
        guard let value else { return "-" }
        return String(value)
    }

    private func optionalBoolToken(_ value: Bool?) -> String {
        guard let value else { return "-" }
        return value ? "1" : "0"
    }
}

enum SubmitTimeoutSignInGuard {
    static func shouldFailSignedOut(signInVisible: Bool, dbChatDelta: Int?, dbUserDelta: Int?) -> Bool {
        signInVisible && dbChatDelta == 0 && dbUserDelta == 0
    }
}

enum TimeoutRecentUserState: String, Equatable, Sendable {
    case bound
    case otherOnly
    case none
    case unknown
}

struct NoUserRowTimeoutSnapshot: Equatable, Sendable {
    var selected: TimeoutSelectedChatState
    var stopAX: Bool?
    var sendEnabled: Bool?
    var composer: TimeoutComposerState?
    var recentUser: TimeoutRecentUserState = .unknown
    var failedCard: Bool? = nil
}

enum NoUserRowTimeoutDiagnostics {
    static func classifyRecentUser(
        candidateIDs: Set<String>,
        chats: [NewUserMessageCandidate]
    ) -> TimeoutRecentUserState {
        if chats.isEmpty { return .none }
        if chats.contains(where: { SidebarLocate.matchesAny($0.chatUUID, candidateIDs: candidateIDs) }) {
            return .bound
        }
        return .otherOnly
    }

    static func logFields(snapshot: NoUserRowTimeoutSnapshot?) -> String {
        guard let snapshot else {
            return "probe=unavailable selected=unknown stopAX=- sendEnabled=- composer=- recentUser=unknown"
        }
        return [
            "selected=\(snapshot.selected.rawValue)",
            "stopAX=\(boolToken(snapshot.stopAX))",
            "sendEnabled=\(boolToken(snapshot.sendEnabled))",
            "composer=\(optionalComposerToken(snapshot.composer))",
            "recentUser=\(snapshot.recentUser.rawValue)",
            "failedCard=\(boolToken(snapshot.failedCard))",
        ].joined(separator: " ")
    }

    static func snapshot(
        selected: TimeoutSelectedChatState,
        stopAX: Bool?,
        sendEnabled: Bool?,
        composer: TimeoutComposerState?,
        recentUser: TimeoutRecentUserState,
        failedCard: Bool? = nil
    ) -> NoUserRowTimeoutSnapshot {
        guard selected == .match else {
            return NoUserRowTimeoutSnapshot(
                selected: selected,
                stopAX: nil,
                sendEnabled: nil,
                composer: nil,
                recentUser: recentUser,
                failedCard: nil
            )
        }
        return NoUserRowTimeoutSnapshot(
            selected: .match,
            stopAX: stopAX,
            sendEnabled: sendEnabled,
            composer: composer,
            recentUser: recentUser,
            failedCard: failedCard
        )
    }

    static func controlsNilUnlessSelectedMatch(_ snapshot: NoUserRowTimeoutSnapshot) -> Bool {
        snapshot.selected == .match
            || (snapshot.stopAX == nil && snapshot.sendEnabled == nil && snapshot.composer == nil && snapshot.failedCard == nil)
    }

    private static func boolToken(_ value: Bool?) -> String {
        guard let value else { return "-" }
        return value ? "1" : "0"
    }

    private static func optionalComposerToken(_ value: TimeoutComposerState?) -> String {
        guard let value else { return "-" }
        return value.rawValue
    }
}

enum SendConfirmSignalEvaluator {
    enum ComposerStatus: Equatable {
        case unreadable
        case nonEmpty
        case emptyAttachedVerified
        case emptyPotentiallyGhost
    }

    static func evaluate(
        stopButtonVisible: Bool,
        dbNewUserRowConfirmed: Bool,
        hasText: Bool,
        hasAttachments: Bool,
        attachmentChipsDropped: Bool,
        composerStatus: ComposerStatus,
        sendButtonDisabled: Bool
    ) -> SubmitConfirmReason? {
        if stopButtonVisible { return .stopAX }
        if dbNewUserRowConfirmed { return .dbUser }
        if !hasText && hasAttachments {
            return attachmentChipsDropped ? .chipsDropped : nil
        }
        if hasText, composerStatus == .emptyAttachedVerified, sendButtonDisabled {
            return .emptyAndDisabled
        }
        return nil
    }

    static func isConfirmed(
        stopButtonVisible: Bool,
        dbNewUserRowConfirmed: Bool,
        hasText: Bool,
        hasAttachments: Bool,
        attachmentChipsDropped: Bool,
        composerStatus: ComposerStatus,
        sendButtonDisabled: Bool
    ) -> Bool {
        evaluate(
            stopButtonVisible: stopButtonVisible,
            dbNewUserRowConfirmed: dbNewUserRowConfirmed,
            hasText: hasText,
            hasAttachments: hasAttachments,
            attachmentChipsDropped: attachmentChipsDropped,
            composerStatus: composerStatus,
            sendButtonDisabled: sendButtonDisabled
        ) != nil
    }
}

/// Read the live sidebar only after the button is located, including on retry.
final class SendSelectionGuard {
    static func newTaskReady(previous: SidebarSelectionReadResult, current: SidebarSelectionReadResult,
                             verifiedEmpty: Bool) -> Bool {
        switch current {
        case .noneSelected: return true
        case .unreadable: return false
        case .selected(let id):
            guard verifiedEmpty, previous != .unreadable else { return false }
            if case .selected(let prior) = previous { return !SidebarLocate.idsMatch(prior, id) }
            return true
        }
    }

    enum Target {
        case followup(exactChatUUID: String)
        case newTask(initial: SidebarSelectionReadResult)
    }

    private let target: Target
    private let clearCachedSelection: () -> Void
    private let readSelection: () -> SidebarSelectionReadResult
    private let readUI: () -> SidebarSelectionReadResult

    init(target: Target, clearCachedSelection: @escaping () -> Void, readSelection: @escaping () -> SidebarSelectionReadResult, readUI: (() -> SidebarSelectionReadResult)? = nil) {
        self.target = target
        self.clearCachedSelection = clearCachedSelection
        self.readSelection = readSelection
        self.readUI = readUI ?? readSelection
    }

    func validate() throws {
        clearCachedSelection()
        try requireTarget(readSelection())
    }

    func validateUI() throws {
        clearCachedSelection()
        try requireTarget(readUI())
    }

    func performValidatedAction<T>(
        prepare: () throws -> Void, verifyAttachments: () throws -> Void, action: () throws -> T
    ) throws -> T {
        try validate()
        try prepare()
        try verifyAttachments()
        try validateUI()
        return try action()
    }

    private func requireTarget(_ current: SidebarSelectionReadResult) throws {
        let matches: Bool
        switch (target, current) {
        case (.followup(let exact), .selected(let id)):
            matches = SidebarLocate.idsMatch(exact, id)
        case (.followup, _):
            matches = false
        case (.newTask(.unreadable), _), (.newTask, .unreadable):
            matches = false
        case (.newTask(.noneSelected), .noneSelected):
            matches = true
        case (.newTask(.selected(let initial)), .selected(let id)):
            matches = SidebarLocate.idsMatch(initial, id)
        default:
            matches = false
        }
        guard matches else {
            StderrLog.write("writeAndSend aborted: selected chat drifted before send")
            throw DriverError(
                message: "Selected conversation changed before sending; aborted to avoid sending to the wrong chat.",
                stage: .selectionDrifted
            )
        }
    }
}

/// Pure decision helper for send-button press: re-locates the button once before the only `AXPress`.
enum SendButtonPressCoordinator {
    enum Outcome: Equatable {
        case pressedOnce
        case failed(Int32)
    }

    static func pressOnce<Button>(
        initial: Button,
        refresh: () -> Button?,
        validate: () throws -> Void,
        onBeforeFirstPress: (() -> Void)? = nil,
        press: (Button) throws -> Int32
    ) rethrows -> Outcome {
        try validate()
        let button = refresh() ?? initial
        try validate()
        onBeforeFirstPress?()
        let err = try press(button)
        return err == 0 ? .pressedOnce : .failed(err)
    }
}

struct WriteSendReport: Equatable {
    var confirmed: Bool
    var locateComposerMs: Int = 0
    var writeMs: Int = 0
    var axErr: Int32 = 0
    var writeAttempts: Int = 1
    var timedOut: Bool = false
    var confirmReason: SubmitConfirmReason? = nil
}

/// Pure guards for auto-retrying `chat.failedTurnErrorView` once on new-chat submit.
enum FailedTurnRetryGuard {
    static let maxRetries = 1
    static let postRetryDeadlineSeconds: TimeInterval = 6.0
    static let captureChatUUIDWallCapSeconds: TimeInterval = 14.5

    struct RetryEligibility: Equatable {
        var retryAttempted: Bool
        var confirm: SubmitConfirmReason
        var dbUserDelta: Int?
        var signInVisible: Bool?
        var stopAX: Bool?
        var failedCard: Bool?
        var tryAgainEnabled: Bool
        var selectionSafe: Bool
        var cancelledOrLocked: Bool
    }

    static func selectionSafe(
        before: NewChatStoreSnapshot,
        initialSelection: SidebarSelectionReadResult,
        liveSelection: SidebarSelectionReadResult,
        selectedChatUUID: String?,
        nonSpacerRowCount: Int
    ) -> Bool {
        switch liveSelection {
        case .selected(let rawID):
            let resolved = selectedChatUUID ?? rawID
            if !before.allChatUUIDs.contains(rawID) && !before.allChatUUIDs.contains(resolved) {
                return true
            }
            if before.emptyChatUUIDs.contains(resolved),
               case .selected(let initID) = initialSelection,
               SidebarLocate.idsMatch(initID, rawID) {
                return true
            }
            if before.allChatUUIDs.contains(resolved) || before.allChatUUIDs.contains(rawID) {
                return false
            }
            return true
        case .noneSelected, .unreadable:
            return nonSpacerRowCount <= 2
        }
    }

    static func shouldAttemptRetry(_ input: RetryEligibility) -> Bool {
        guard !input.cancelledOrLocked else { return false }
        guard !input.retryAttempted else { return false }
        guard input.confirm != .dbUser, input.confirm != .dbFallback else { return false }
        guard input.dbUserDelta == 0 else { return false }
        guard input.signInVisible != true else { return false }
        guard input.stopAX == false else { return false }
        guard input.failedCard == true else { return false }
        guard input.tryAgainEnabled else { return false }
        return input.selectionSafe
    }

    static func shouldFailDefinitive(
        dbUserDelta: Int?,
        failedCard: Bool?,
        stopAX: Bool?,
        signInVisible: Bool?,
        selectionSafe: Bool,
        retryAttempted: Bool
    ) -> Bool {
        _ = retryAttempted
        return dbUserDelta == 0
            && failedCard == true
            && stopAX == false
            && signInVisible != true
            && selectionSafe
    }

    /// After a failed-turn retry, suppress premature empty-chat binding until the tail window.
    static func permitsEmptyChatBindingAfterRetry(
        retryAttempted: Bool,
        remaining: TimeInterval,
        failedCardPresent: Bool?
    ) -> Bool {
        guard retryAttempted else { return true }
        guard remaining <= 0.6 else { return false }
        if failedCardPresent == true { return false }
        return true
    }
}
