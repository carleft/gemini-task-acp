import Foundation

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

/// Pure decision helper for composer write retries with cache invalidation and bounded backoff.
enum ComposerWriteCoordinator {
    struct AttemptOutcome: Equatable {
        var succeeded: Bool
        var axErrorRaw: Int32 = 0
        var readBackLen: Int = 0
        var composerFound: Bool = true
        var composerEnabled: Bool = true
    }

    struct Result: Equatable {
        var succeeded: Bool
        var attempts: Int
        var lastErrorRaw: Int32
        var lastReadBackLen: Int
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
            if outcome.succeeded {
                return Result(succeeded: true, attempts: attempt + 1, lastErrorRaw: 0, lastReadBackLen: outcome.readBackLen)
            }
        }
        return Result(succeeded: false, attempts: total, lastErrorRaw: lastErr, lastReadBackLen: lastLen)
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
        waitDBConfirmed: () -> Bool
    ) -> Outcome {
        if axConfirmed { return .confirmedByAX }
        return waitDBConfirmed() ? .confirmedByDB : .maybeSent
    }
}

/// Pure decision helper preventing visible detached ("ghost") SwiftUI composer nodes
/// from falsely confirming a send without `stop_button`, a DB user row, or verified button state.
enum SendConfirmSignalEvaluator {
    enum ComposerStatus: Equatable {
        case unreadable
        case nonEmpty
        case emptyAttachedVerified
        case emptyPotentiallyGhost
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
        if stopButtonVisible || dbNewUserRowConfirmed {
            return true
        }
        if !hasText && hasAttachments {
            return attachmentChipsDropped
        }
        if hasText {
            switch composerStatus {
            case .emptyAttachedVerified:
                return sendButtonDisabled
            case .unreadable, .nonEmpty, .emptyPotentiallyGhost:
                return false
            }
        }
        return false
    }
}

/// Read the live sidebar only after the button is located, including on retry.
final class SendSelectionGuard {
    enum Target {
        case followup(candidateIDs: Set<String>)
        case newTask(initial: SidebarSelectionReadResult)
    }

    private var target: Target
    private let clearCachedSelection: () -> Void
    private let readSelection: () -> SidebarSelectionReadResult

    init(target: Target, clearCachedSelection: @escaping () -> Void, readSelection: @escaping () -> SidebarSelectionReadResult) {
        self.target = target
        self.clearCachedSelection = clearCachedSelection
        self.readSelection = readSelection
    }

    func validate() throws {
        clearCachedSelection()
        let current = readSelection()
        let matches: Bool
        switch (target, current) {
        case (.followup(let ids), .selected(let id)):
            matches = SidebarLocate.matchesAny(id, candidateIDs: ids)
        case (.followup, _):
            matches = false
        case (.newTask(.unreadable), _):
            // Pin the first readable identity (including a blank task) for the retry.
            target = .newTask(initial: current)
            matches = true
        case (.newTask, .unreadable):
            // A collapsed sidebar or a task without a readable identity still relies on startNewTask.
            matches = true
        case (.newTask(.noneSelected), .noneSelected):
            matches = true
        case (.newTask(.selected(let initial)), .selected(let id)):
            matches = SidebarLocate.idsMatch(initial, id)
        default:
            matches = false
        }
        guard matches else {
            StderrLog.write("writeAndSend aborted: selected chat drifted before send")
            throw DriverError(message: "Selected conversation changed before sending; aborted to avoid sending to the wrong chat.")
        }
    }
}

/// Pure decision helper for send-button press: refreshes the button ONLY when the AXPress call itself
/// failed, and never performs a second press after a successful AXPress.
enum SendButtonPressCoordinator {
    enum Outcome: Equatable {
        case pressedFirstTry
        case pressedAfterRefresh
        case failed(Int32)
    }

    static func pressOnceOrRefreshOnError<Button>(
        initial: Button,
        refresh: () -> Button?,
        validate: () throws -> Void,
        press: (Button) -> Int32
    ) rethrows -> Outcome {
        try validate()
        let first = press(initial)
        if first == 0 { return .pressedFirstTry }
        guard let refreshed = refresh() else { return .failed(first) }
        try validate()
        let second = press(refreshed)
        return second == 0 ? .pressedAfterRefresh : .failed(second)
    }
}

struct WriteSendReport: Equatable {
    var confirmed: Bool
    var locateComposerMs: Int = 0
    var writeMs: Int = 0
    var axErr: Int32 = 0
    var writeAttempts: Int = 1
    var timedOut: Bool = false
}
