import Foundation

/// One instance per turn, driven only by the normal poll and confirmation reads.
struct TurnStallWatchdog {
    struct Expiry {
        let window: TimeInterval
        let elapsed: TimeInterval
        let origin: TurnObservationOrigin
    }

    private let timeout: TimeInterval
    private let clock: () -> TimeInterval
    private(set) var didReset = false
    private var accumulatedActive: TimeInterval = 0
    private var segmentStart: TimeInterval?
    private var firstRepeatAt: TimeInterval?
    private var paused = false
    private var lastAssistant: TurnObservation?
    private var highestPK: Int64 = 0
    private var activities = 0
    private var operations = 0
    private var rows = 0

    init(timeout: TimeInterval, clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.timeout = timeout
        self.clock = clock
    }

    /// Flush any running active segment and stay paused while a permission reverse request blocks the turn loop.
    mutating func suspendForPermissionReverseRequest(at now: TimeInterval) {
        if let segmentStart {
            accumulatedActive += max(0, now - segmentStart)
            self.segmentStart = nil
            firstRepeatAt = nil
        }
        paused = true
        didReset = true
    }

    mutating func observe(
        _ sample: TurnObservation, waiting: Bool = false, minimumWindow: TimeInterval = 0
    ) -> Expiry? {
        didReset = false
        guard sample.error == nil else { return nil }
        var skipSettlingRepeatAnchor = false
        if sample.origin == .assistant {
            let advanced = recordHighs(sample)
            if advanced || (lastAssistant.map { Self.changed(from: $0, to: sample) } ?? true) {
                resetActiveClock(at: clock())
                skipSettlingRepeatAnchor = true
            }
            lastAssistant = sample
        }
        let userWait = sample.waitingForInput && !TurnEngine.hasCardlessConsent(sample)
        let browserWait = sample.browserWaitingForUser
        let retrying = sample.resultEvidence == .retrying
        let shouldPause = waiting || sample.approval != nil
            || (!retrying && (userWait || browserWait))
        if shouldPause {
            enterPause(at: clock())
            return nil
        }
        if paused {
            leavePause(at: clock())
        }
        guard sample.origin != .none else { return nil }
        let now = clock()
        if segmentStart == nil {
            didReset = true
            segmentStart = now
            firstRepeatAt = nil
            return nil
        }
        var window = Self.isActive(lastAssistant ?? sample) ? timeout * 3 : timeout
        if minimumWindow.isFinite && minimumWindow > 0, let segmentStart, !skipSettlingRepeatAnchor {
            if firstRepeatAt == nil { firstRepeatAt = now }
            let delay = sample.dbCompletion == .streaming ? 0 : (firstRepeatAt ?? now) - segmentStart
            window = max(window, delay + minimumWindow)
        }
        let elapsed = accumulatedActive + (now - (segmentStart ?? now))
        guard elapsed >= window else { return nil }
        return Expiry(window: window, elapsed: elapsed, origin: sample.origin)
    }

    private mutating func enterPause(at now: TimeInterval) {
        guard !paused else { return }
        if let segmentStart {
            accumulatedActive += max(0, now - segmentStart)
        }
        segmentStart = nil
        firstRepeatAt = nil
        paused = true
        didReset = true
    }

    private mutating func leavePause(at now: TimeInterval) {
        paused = false
        segmentStart = now
        firstRepeatAt = nil
        didReset = true
    }

    private mutating func resetActiveClock(at now: TimeInterval) {
        accumulatedActive = 0
        segmentStart = now
        firstRepeatAt = nil
        paused = false
        didReset = true
    }

    private mutating func recordHighs(_ sample: TurnObservation) -> Bool {
        let pk = sample.latestRowPK ?? 0
        let advanced = pk > highestPK || sample.activityBlockCount > activities
            || sample.operationCount > operations || sample.rowCount > rows
        highestPK = max(highestPK, pk)
        activities = max(activities, sample.activityBlockCount)
        operations = max(operations, sample.operationCount)
        rows = max(rows, sample.rowCount)
        return advanced
    }

    private static func changed(from previous: TurnObservation, to current: TurnObservation) -> Bool {
        TurnPollPolicy.hasMaterialChange(from: previous, to: current, includeUnhandledFields: false)
            || previous.thoughts != current.thoughts
            || previous.goalStatus != current.goalStatus
            || previous.deliveryStatus != current.deliveryStatus
            || previous.remyTaskComplete != current.remyTaskComplete
            || previous.hasTaskArtifacts != current.hasTaskArtifacts
    }

    private static func isActive(_ sample: TurnObservation) -> Bool {
        guard sample.dbCompletion == .streaming else { return false }
        let unfinishedTools = !sample.remyToolCalls.isEmpty && !sample.remyTaskComplete
            && sample.goalStatus != .done && sample.goalStatus != .failed
        return sample.goalStatus == .running || unfinishedTools || sample.deliveryStatus == 1
    }
}