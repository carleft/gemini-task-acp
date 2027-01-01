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
    private var progressAt: TimeInterval?
    private var firstRepeatAt: TimeInterval?
    private var lastAssistant: TurnObservation?
    private var highestPK: Int64 = 0
    private var activities = 0
    private var operations = 0
    private var rows = 0

    init(timeout: TimeInterval, clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.timeout = timeout
        self.clock = clock
    }

    mutating func observe(
        _ sample: TurnObservation, waiting: Bool = false, minimumWindow: TimeInterval = 0
    ) -> Expiry? {
        didReset = false
        guard sample.error == nil else { return nil }
        if sample.origin == .assistant {
            let advanced = recordHighs(sample)
            if advanced || (lastAssistant.map { Self.changed(from: $0, to: sample) } ?? true) {
                progressAt = nil
            }
            lastAssistant = sample
        }
        // Approval includes the synchronous reverse request, click retries and convergence.
        // Discard the clock, so the first eligible read after a wait starts a fresh window.
        let userWait = sample.waitingForInput && !TurnEngine.hasCardlessConsent(sample)
        let browserWait = sample.browserWaitingForUser
        let retrying = sample.resultEvidence == .retrying
        let pauseProgress = waiting || sample.approval != nil
            || (!retrying && (userWait || browserWait))
        if pauseProgress {
            didReset = true
            progressAt = nil
            return nil
        }
        guard sample.origin != .none else { return nil }
        let now = clock()
        guard let progressAt else {
            didReset = true
            self.progressAt = now
            firstRepeatAt = nil
            return nil
        }
        // Expiry is provisional until the engine has tried to finish this read.
        var window = Self.isActive(lastAssistant ?? sample) ? timeout * 3 : timeout
        if minimumWindow.isFinite && minimumWindow > 0 {
            // StreamingDiff begins settling on the first unchanged read. Allow that
            // delay once, even if a slow DB read already consumed a very short T.
            if firstRepeatAt == nil { firstRepeatAt = now }
            let delay = sample.dbCompletion == .streaming ? 0 : (firstRepeatAt ?? now) - progressAt
            window = max(window, delay + minimumWindow)
        }
        let elapsed = now - progressAt
        guard elapsed >= window else { return nil }
        return Expiry(window: window, elapsed: elapsed, origin: sample.origin)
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
