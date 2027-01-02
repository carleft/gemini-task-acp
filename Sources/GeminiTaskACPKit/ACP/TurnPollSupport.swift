import Foundation

/// Tracks transient observation error grace window and terminal diagnostic bypass rules.
struct TurnErrorGraceTracker {
    private let graceInterval: TimeInterval
    private var errorSince: TimeInterval?

    init(graceInterval: TimeInterval) {
        self.graceInterval = graceInterval
    }

    mutating func reset() {
        errorSince = nil
    }

    mutating func evaluate(
        diagnostic: String?,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> (shouldFail: Bool, shouldStopConversation: Bool) {
        let since = errorSince ?? now
        if errorSince == nil { errorSince = since }
        let diag = diagnostic ?? ""
        let unsafeToStop = diag == "no-user-row-timeout"
            || diag == TurnDBDiagnostics.storeIdentityMismatch
            || diag == TurnDBDiagnostics.ambiguousUserRow
        let bypassErrorGrace = unsafeToStop
            || diag == "no-assistant-row-timeout"
            || diag == "transient-timeout"
            || diag == "hard-failure"
        let shouldFail = bypassErrorGrace || now - since >= graceInterval
        return (shouldFail: shouldFail, shouldStopConversation: !unsafeToStop)
    }
}

/// Pure polling/diff/formatting helpers shared by `TurnExecutor` and `TurnFinalizationCoordinator`.
enum TurnPollPolicy {
    static func hasMaterialChange(
        from previous: TurnObservation, to current: TurnObservation, includeUnhandledFields: Bool = true
    ) -> Bool {
        current.markdown != previous.markdown
            || current.thoughtText != previous.thoughtText
            || current.dbCompletion != previous.dbCompletion
            || current.resultEvidence != previous.resultEvidence
            || current.missingGeneratedImage != previous.missingGeneratedImage
            || current.controlPlaneTruncated != previous.controlPlaneTruncated
            || current.wasStopped != previous.wasStopped
            || current.abortReason != previous.abortReason
            || current.remyStatusLines != previous.remyStatusLines
            || current.remyToolCalls != previous.remyToolCalls
            || current.generatedImages != previous.generatedImages
            || current.followUpSuggestions != previous.followUpSuggestions
            || current.documentArtifacts != previous.documentArtifacts
            || current.webSources != previous.webSources
            // Unknown fields carry only wire metadata and byte counts. Reconfirm
            // changes at finish, but do not use size jitter as a progress signal.
            || (includeUnhandledFields && current.unhandledMessageTreeFields != previous.unhandledMessageTreeFields)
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
        if let integer = Int(exactly: seconds) { return String(integer) }
        return String(format: "%g", seconds)
    }

    static func needsReconcile(_ update: StreamUpdate) -> Bool {
        update.pendingShorterPrefix
            || (!update.authoritative.isEmpty && update.emitted != update.authoritative)
    }
}
