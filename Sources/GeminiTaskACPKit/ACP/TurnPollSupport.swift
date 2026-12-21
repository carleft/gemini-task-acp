import Foundation

/// Tracks transient observation error grace window and terminal diagnostic bypass rules.
struct TurnErrorGraceTracker {
    private let graceInterval: TimeInterval
    private var errorSince: Date?

    init(graceInterval: TimeInterval) {
        self.graceInterval = graceInterval
    }

    mutating func reset() {
        errorSince = nil
    }

    mutating func evaluate(
        diagnostic: String?,
        now: Date = Date()
    ) -> (shouldFail: Bool, shouldStopConversation: Bool) {
        let since = errorSince ?? now
        if errorSince == nil { errorSince = since }
        let diag = diagnostic ?? ""
        let bypassErrorGrace = diag == "no-user-row-timeout"
            || diag == "no-assistant-row-timeout"
            || diag == "transient-timeout"
            || diag == "hard-failure"
        let shouldFail = bypassErrorGrace || now.timeIntervalSince(since) >= graceInterval
        return (shouldFail: shouldFail, shouldStopConversation: diag != "no-user-row-timeout")
    }
}

/// Pure polling/diff/formatting helpers shared by `TurnExecutor` and `TurnFinalizationCoordinator`.
enum TurnPollPolicy {
    static func hasMaterialChange(from previous: TurnObservation, to current: TurnObservation) -> Bool {
        current.markdown != previous.markdown
            || current.thoughtText != previous.thoughtText
            || current.dbCompletion != previous.dbCompletion
            || current.remyStatusLines != previous.remyStatusLines
            || current.remyToolCalls != previous.remyToolCalls
            || current.generatedImages != previous.generatedImages
            || current.followUpSuggestions != previous.followUpSuggestions
            || current.documentArtifacts != previous.documentArtifacts
            || current.webSources != previous.webSources
            || current.unhandledMessageTreeFields != previous.unhandledMessageTreeFields
    }

    static func pollTimeout(
        for sample: TurnObservation,
        fastInterval: TimeInterval,
        defaultInterval: TimeInterval
    ) -> TimeInterval {
        if sample.stopVisible || !sample.markdown.isEmpty || !sample.generatedImages.isEmpty {
            return fastInterval
        }
        return defaultInterval
    }

    static func timeoutLabel(_ seconds: TimeInterval) -> String {
        if seconds == seconds.rounded() { return String(Int(seconds)) }
        return String(format: "%g", seconds)
    }

    static func needsReconcile(_ update: StreamUpdate) -> Bool {
        !update.authoritative.isEmpty && update.emitted != update.authoritative
    }
}
