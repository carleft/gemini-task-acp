import Foundation

enum TurnInterrupt: String, Equatable {
    case approval
    case waitingForUser
    case clientCancel
    case observationError
}

struct TurnEngineInput: Equatable {
    var observation: TurnObservation
    var obsSeq: Int
    var now: TimeInterval
    var commitFinal: Bool = false
    var interrupt: TurnInterrupt? = nil
}

struct TurnEngineOutput: Equatable {
    var phase: TurnPhase
    var events: [TurnEvent]
    var update: StreamUpdate
    var readyToFinish: Bool
    var needsReconcile: Bool
    var needsConfirmRead: Bool
    var canFinish: Bool
    var because: String
    var terminal: TurnTerminalOutcome?
}

/// Client-independent turn state machine. Owns thought dedup, answer diffs, and settle.
final class TurnEngine {
    static let unresolvedConsentBlockReason = "unresolved-consent-block"
    static var unresolvedConsentToolFailureReason: String { L10n.acpUnresolvedConsentToolFailureReason() }
    static var unresolvedConsentNotice: String { L10n.acpUnresolvedConsentNotice() }

    private let locale: AppLocale
    private var localizedUnresolvedConsentToolFailureReason: String {
        L10n.acpUnresolvedConsentToolFailureReason(locale: locale)
    }
    private var localizedUnresolvedConsentNotice: String {
        L10n.acpUnresolvedConsentNotice(locale: locale)
    }

    private(set) var phase: TurnPhase = .pending
    private var hasEnded = false
    private var thoughts: ThoughtStream
    private var answer: StreamingDiffEngine
    private var gate: TurnEndGate
    private var lastRemyStatusLines: [String] = []
    private var lastGoalStatus: RemyGoalStatus = .unspecified
    private var lastApprovalIdentity: String?
    private let dbSettle: TimeInterval
    private let dbCompleteSettle: TimeInterval
    private let unresolvedConsentGrace: TimeInterval
    private var unresolvedConsentSince: TimeInterval?
    private var unresolvedConsentFingerprint = ""
    private var emittedConsentNotice = false
    private var lastUpdate: StreamUpdate
    private var lastObsSeq = 0
    private var trackedToolCalls: [String: TrackedToolCall] = [:]
    private var toolCallOrder: [String] = []
    private var toolCallAliases: [String: String] = [:]
    private var toolCallProvisionalExec: [String: String] = [:]
    private var toolCallProvisionalFallbackExec: [String: [String]] = [:]
    private var concreteExecOwners: [String: [String]] = [:]
    private var emittedImageKeys: Set<String> = []
    private var emittedImageURLKeys: Set<String> = []
    private(set) var hasEmittedImages = false
    private var lastMediaFingerprint = ""
    private var mediaCalmSince: TimeInterval = -1
    private var lastFollowUp: DecodedFollowUpSuggestions?
    private var lastArtifacts: [DecodedDocumentArtifact] = []
    private var lastSources: [DecodedWebSource] = []
    private var lastUnhandled: [UnhandledMessageTreeField] = []
    private var lastAnswerMarkdown = ""
    private var emittedFollowUp = false
    private var emittedFinalRichMedia = false

    private struct TrackedToolCall: Equatable {
        var call: DecodedToolCall
        var status: String
        var open: Bool
    }

    init(
        thoughtPrefix: String = "thought",
        dbSettle: TimeInterval = RuntimeConfig.dbSettleInterval(),
        dbCompleteSettle: TimeInterval = RuntimeConfig.dbCompleteSettleInterval(),
        emptyWait: TimeInterval = 6,
        unresolvedConsentGrace: TimeInterval = RuntimeConfig.unresolvedConsentGrace(),
        locale: AppLocale = L10n.current
    ) {
        thoughts = ThoughtStream(idPrefix: thoughtPrefix, dedupAcrossTurn: true)
        answer = StreamingDiffEngine(
            revisionNotice: L10n.streamingEarlierTextRevisionNotice(locale: locale),
            failureRevisionNotice: L10n.streamingEarlierTextFailureNotice(locale: locale)
        )
        gate = TurnEndGate(emptyWait: emptyWait)
        self.dbSettle = dbSettle
        self.dbCompleteSettle = dbCompleteSettle
        self.unresolvedConsentGrace = unresolvedConsentGrace
        self.locale = locale
        lastUpdate = StreamUpdate(
            delta: "",
            emitted: "",
            authoritative: "",
            finished: false,
            ignoredGlitch: false
        )
    }

    var emittedAnswer: String { emittedConsentNotice ? lastUpdate.emitted : answer.emitted }
    var authoritativeAnswer: String { emittedConsentNotice ? lastUpdate.authoritative : answer.authoritative }
    var thoughtHistory: String { thoughts.history }

    func resetShorterPrefixEvidence() {
        answer.resetShorterPrefixEvidence()
    }

    func process(_ input: TurnEngineInput) -> TurnEngineOutput {
        if hasEnded {
            return frozenTerminalOutput()
        }
        var events: [TurnEvent] = []
        let sample = input.observation
        lastObsSeq = input.obsSeq
        rememberRichMedia(sample)
        emitToolCalls(sample, obsSeq: input.obsSeq, into: &events)
        emitThoughts(sample, into: &events)
        emitStatus(sample, into: &events)
        if let approval = sample.approval {
            if lastApprovalIdentity != approval.identity {
                lastApprovalIdentity = approval.identity
                events.append(.permissionRequired(approval))
            }
        } else {
            lastApprovalIdentity = nil
        }

        let consentFP = isUnresolvedConsentBlocked(sample) ? consentBlockProgressFingerprint(sample) : nil
        updateUnresolvedConsentTimer(fingerprint: consentFP, now: input.now)
        let consentReady = isUnresolvedConsentBlockReady(fingerprint: consentFP, now: input.now)
        let update = pushAnswer(
            sample,
            now: input.now,
            commitFinal: input.commitFinal,
            forceFlush: shouldFlush(sample, interrupt: input.interrupt, consentReady: consentReady)
        )
        lastUpdate = update
        emitDiff(update, into: &events)
        if !update.delta.isEmpty {
            events.append(.answerDelta(text: update.delta, reflowed: update.reflowed, update: update))
        }
        emitImages(sample, obsSeq: input.obsSeq, into: &events)

        let next = nextPhase(sample: sample, update: update, interrupt: input.interrupt)
        if next != phase {
            events.append(.phaseChanged(from: phase, to: next, reason: phaseReason(sample: sample, interrupt: input.interrupt, next: next)))
            phase = next
        }
        if next == .waitingUser {
            emitFollowUpIfNeeded(into: &events)
        }

        let reconcile = needsReconcile(update)
        let ready = readyToFinish(sample, update: update, now: input.now, consentReady: consentReady)

        let because = finishBecause(sample, consentReady: consentReady)
        return TurnEngineOutput(
            phase: phase,
            events: events,
            update: update,
            readyToFinish: ready,
            needsReconcile: reconcile,
            needsConfirmRead: ready && !input.commitFinal,
            canFinish: input.commitFinal && ready && !reconcile,
            because: because,
            terminal: nil
        )
    }

    func finish(_ input: TurnEngineInput) -> TurnEngineOutput {
        if hasEnded {
            return frozenTerminalOutput()
        }
        var committed = input
        committed.commitFinal = true
        var output = process(committed)
        if output.canFinish {
            let terminal = TurnTerminalOutcome.fromFinishBecause(output.because)
            output.terminal = terminal
            if output.because == Self.unresolvedConsentBlockReason {
                emitUnresolvedConsentNoticeIfNeeded(update: &output.update, into: &output.events)
            }
            completeOpenToolCalls(
                status: terminal.openToolStatus,
                obsSeq: input.obsSeq,
                failureReason: terminal.openToolStatus == "failed"
                    ? localizedUnresolvedConsentToolFailureReason
                    : nil,
                into: &output.events
            )
            emitFollowUpIfNeeded(into: &output.events)
            emitFinalRichMediaIfNeeded(into: &output.events)
            let previousPhase = phase
            let reason = terminal.because
            if previousPhase != terminal.phase {
                output.events.append(.phaseChanged(from: previousPhase, to: terminal.phase, reason: reason))
            }
            phase = terminal.phase
            output.phase = terminal.phase
            if !hasEnded {
                output.events.append(.turnEnded(reason: reason))
                hasEnded = true
            }
        }
        return output
    }

    /// Commits a failed turn: flushes trailing answer/media from the same frame, closes open tools as `failed`,
    /// emits a single `turnEnded`, and blocks further `process` / `finish` / `finishFailure` events.
    func finishFailure(
        _ input: TurnEngineInput,
        reason: String,
        terminal: TurnTerminalOutcome? = nil
    ) -> TurnEngineOutput {
        if hasEnded {
            return frozenTerminalOutput()
        }
        let terminal = terminal ?? TurnTerminalOutcome.failure(reason: reason)
        let sample = input.observation
        lastObsSeq = input.obsSeq
        var events: [TurnEvent] = []
        lastFollowUp = nil
        lastArtifacts = []
        lastSources = []
        lastApprovalIdentity = nil
        emitToolCalls(sample, obsSeq: input.obsSeq, into: &events)
        emitThoughts(sample, into: &events)
        emitStatus(sample, into: &events)
        var answerSample = sample
        if sample.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !answer.authoritative.isEmpty {
            answerSample.markdown = answer.authoritative
        }
        let update = pushAnswer(
            answerSample,
            now: input.now,
            commitFinal: true,
            forceFlush: true,
            failedTurn: true
        )
        lastUpdate = update
        emitDiff(update, into: &events)
        if !update.delta.isEmpty {
            events.append(.answerDelta(text: update.delta, reflowed: update.reflowed, update: update))
        }
        emitImages(sample, obsSeq: input.obsSeq, into: &events)
        completeOpenToolCalls(status: "failed", obsSeq: input.obsSeq, failureReason: reason, into: &events)
        let previousPhase = phase
        if previousPhase != terminal.phase {
            events.append(.phaseChanged(from: previousPhase, to: terminal.phase, reason: terminal.because))
        }
        phase = terminal.phase
        if !hasEnded {
            events.append(.turnEnded(reason: terminal.because))
            hasEnded = true
        }
        return TurnEngineOutput(
            phase: terminal.phase,
            events: events,
            update: update,
            readyToFinish: false,
            needsReconcile: false,
            needsConfirmRead: false,
            canFinish: false,
            because: terminal.because,
            terminal: terminal
        )
    }

    var turnHasEnded: Bool { hasEnded }

    func markStopped(reason: String) -> TurnEngineOutput {
        if hasEnded {
            return frozenTerminalOutput()
        }
        let previousPhase = phase
        phase = .stopped
        return terminalOutput(reason: reason, phase: .stopped, previousPhase: previousPhase, toolStatus: "cancelled")
    }

    func markFailed(reason: String) -> TurnEngineOutput {
        // process() can report .complete before the confirmation read commits the turn.
        if hasEnded {
            return frozenTerminalOutput()
        }
        let terminal = TurnTerminalOutcome.failure(reason: reason)
        lastFollowUp = nil
        lastArtifacts = []
        lastSources = []
        lastApprovalIdentity = nil
        var events: [TurnEvent] = []
        completeOpenToolCalls(status: "failed", obsSeq: lastObsSeq, failureReason: reason, into: &events)
        let previousPhase = phase
        if previousPhase != terminal.phase {
            events.append(.phaseChanged(from: previousPhase, to: terminal.phase, reason: reason))
        }
        phase = terminal.phase
        if !hasEnded {
            events.append(.turnEnded(reason: terminal.because))
            hasEnded = true
        }
        return TurnEngineOutput(
            phase: terminal.phase,
            events: events,
            update: lastUpdate,
            readyToFinish: false,
            needsReconcile: false,
            needsConfirmRead: false,
            canFinish: false,
            because: terminal.because,
            terminal: terminal
        )
    }

    /// Controlled completion when post-click convergence times out (e.g. host-level deny or unexpected dialog).
    /// Marks open tool calls as `failed` with a structured reason, appends a clear user-facing notice,
    /// and completes the turn with `.complete` so ACP returns `stopReason: "end_turn"` instead of `-32603`.
    func finishWithControlledConsentFailure(
        obsSeq: Int,
        reason: String,
        failureReason: String,
        notice: String
    ) -> TurnEngineOutput {
        if hasEnded {
            return frozenTerminalOutput()
        }
        lastObsSeq = obsSeq
        var events: [TurnEvent] = []
        completeOpenToolCalls(
            status: "failed",
            obsSeq: obsSeq,
            failureReason: failureReason,
            into: &events
        )
        var update = lastUpdate
        emitConsentNoticeIfNeeded(notice, update: &update, into: &events)
        emitFollowUpIfNeeded(into: &events)
        emitFinalRichMediaIfNeeded(into: &events)
        let previousPhase = phase
        if previousPhase != .complete {
            events.append(.phaseChanged(from: previousPhase, to: .complete, reason: reason))
        }
        phase = .complete
        if !hasEnded {
            events.append(.turnEnded(reason: reason))
            hasEnded = true
        }
        let terminal = TurnTerminalOutcome.fromFinishBecause(reason)
        return TurnEngineOutput(
            phase: .complete,
            events: events,
            update: update,
            readyToFinish: false,
            needsReconcile: false,
            needsConfirmRead: false,
            canFinish: false,
            because: reason,
            terminal: terminal
        )
    }

    /// Controlled terminal completion when post-click convergence observes new reply text on the
    /// same row and then stalls while `sample.approval` remains non-nil.
    /// Flushes any trailing reply verbatim without appending an error notice, closes open tool
    /// calls as `failed` (since the approval never cleared), and transitions to `.complete`.
    func finishPostClickReplySettled(
        observation: TurnObservation,
        obsSeq: Int,
        now: TimeInterval,
        reason: String,
        openToolFailureReason: String
    ) -> TurnEngineOutput {
        if hasEnded {
            return frozenTerminalOutput()
        }
        lastObsSeq = obsSeq
        rememberRichMedia(observation)
        var events: [TurnEvent] = []
        emitImages(observation, obsSeq: obsSeq, into: &events)
        let update = pushAnswer(observation, now: now, commitFinal: true, forceFlush: true)
        lastUpdate = update
        emitDiff(update, into: &events)
        if !update.delta.isEmpty {
            events.append(.answerDelta(text: update.delta, reflowed: update.reflowed, update: update))
        }
        completeOpenToolCalls(
            status: "failed",
            obsSeq: obsSeq,
            failureReason: openToolFailureReason,
            into: &events
        )
        emitFollowUpIfNeeded(into: &events)
        emitFinalRichMediaIfNeeded(into: &events)
        let previousPhase = phase
        if previousPhase != .complete {
            events.append(.phaseChanged(from: previousPhase, to: .complete, reason: reason))
        }
        phase = .complete
        if !hasEnded {
            events.append(.turnEnded(reason: reason))
            hasEnded = true
        }
        return TurnEngineOutput(
            phase: .complete,
            events: events,
            update: update,
            readyToFinish: false,
            needsReconcile: false,
            needsConfirmRead: false,
            canFinish: false,
            because: reason,
            terminal: TurnTerminalOutcome.fromFinishBecause(reason)
        )
    }

    private func frozenTerminalOutput() -> TurnEngineOutput {
        TurnEngineOutput(
            phase: phase,
            events: [],
            update: lastUpdate,
            readyToFinish: false,
            needsReconcile: needsReconcile(lastUpdate),
            needsConfirmRead: false,
            canFinish: false,
            because: "complete",
            terminal: nil
        )
    }

    private func terminalOutput(
        reason: String,
        phase: TurnPhase,
        previousPhase: TurnPhase,
        toolStatus: String
    ) -> TurnEngineOutput {
        var events: [TurnEvent] = []
        completeOpenToolCalls(status: toolStatus, obsSeq: lastObsSeq, into: &events)
        emitFollowUpIfNeeded(into: &events)
        emitFinalRichMediaIfNeeded(into: &events)
        if previousPhase != phase {
            events.append(.phaseChanged(from: previousPhase, to: phase, reason: reason))
        }
        if !hasEnded {
            events.append(.turnEnded(reason: reason))
            hasEnded = true
        }
        return TurnEngineOutput(
            phase: phase,
            events: events,
            update: lastUpdate,
            readyToFinish: false,
            needsReconcile: needsReconcile(lastUpdate),
            needsConfirmRead: false,
            canFinish: false,
            because: reason,
            terminal: nil
        )
    }

    private func emitThoughts(_ sample: TurnObservation, into events: inout [TurnEvent]) {
        let text: String
        if !sample.thoughts.isEmpty {
            text = sample.thoughts.joined(separator: "\n")
        } else {
            text = sample.thoughtText
        }
        for delta in thoughts.pushDeltas(text) {
            events.append(.thoughtDelta(line: delta.line, isAppend: delta.isAppend))
        }
    }

    private func emitStatus(_ sample: TurnObservation, into events: inout [TurnEvent]) {
        if sample.remyStatusLines != lastRemyStatusLines || sample.goalStatus != lastGoalStatus {
            lastRemyStatusLines = sample.remyStatusLines
            lastGoalStatus = sample.goalStatus
            events.append(.activityStatus(lines: sample.remyStatusLines, goalStatus: sample.goalStatus))
        }
    }

    private func emitToolCalls(_ sample: TurnObservation, obsSeq: Int, into events: inout [TurnEvent]) {
        for call in sample.remyToolCalls {
            guard let id = canonicalToolCallID(for: call) else { continue }
            if var tracked = trackedToolCalls[id] {
                let merged = wireToolCall(tracked.call.merging(call), canonicalID: id)
                if tracked.open && Self.toolCallChanged(tracked.call, merged) {
                    tracked.call = merged
                    trackedToolCalls[id] = tracked
                    events.append(.toolCall(call: merged, isUpdate: true, status: "in_progress", obsSeq: obsSeq))
                } else if tracked.open {
                    tracked.call = merged
                    trackedToolCalls[id] = tracked
                }
            } else {
                let wired = wireToolCall(call, canonicalID: id)
                trackedToolCalls[id] = TrackedToolCall(call: wired, status: "in_progress", open: true)
                toolCallOrder.append(id)
                events.append(.toolCall(call: wired, isUpdate: false, status: "in_progress", obsSeq: obsSeq))
            }
        }
    }

    private func wireToolCall(_ call: DecodedToolCall, canonicalID: String) -> DecodedToolCall {
        var wired = call
        guard !canonicalID.isEmpty else { return wired }
        let toolID = call.toolCallId.trimmingCharacters(in: .whitespacesAndNewlines)
        let execution = call.toolExecutionId.trimmingCharacters(in: .whitespacesAndNewlines)
        if canonicalID.hasPrefix("fallback:") {
            if !execution.isEmpty {
                wired.toolCallId = canonicalID
            }
            return wired
        }
        if !toolID.isEmpty {
            wired.toolCallId = canonicalID
        } else if execution.isEmpty || canonicalID != execution {
            wired.toolCallId = canonicalID
        }
        return wired
    }

    private func canonicalToolCallID(for call: DecodedToolCall) -> String? {
        let toolID = call.toolCallId.trimmingCharacters(in: .whitespacesAndNewlines)
        let execution = call.toolExecutionId.trimmingCharacters(in: .whitespacesAndNewlines)
        let execKey = execution.isEmpty ? nil : "exec:\(execution)"

        if !toolID.isEmpty {
            if let canon = toolCallAliases["call:\(toolID)"] {
                return canon
            }
            if toolID.hasPrefix("fallback:") {
                let canon = toolID
                toolCallAliases["call:\(toolID)"] = canon
                if let execKey {
                    recordProvisionalFallbackExec(execKey: execKey, canon: canon)
                }
                return canon
            }
            if let execKey {
                if let provCanon = toolCallProvisionalExec[execKey],
                   let tracked = trackedToolCalls[provCanon] {
                    let storedCallID = tracked.call.toolCallId.trimmingCharacters(in: .whitespacesAndNewlines)
                    if storedCallID.isEmpty,
                       tracked.open,
                       DecodedMediaSupport.compatibleToolCallNames(tracked.call.name, call.name) {
                        toolCallAliases["call:\(toolID)"] = provCanon
                        toolCallProvisionalExec.removeValue(forKey: execKey)
                        recordConcreteExecOwner(execKey: execKey, canon: provCanon)
                        return provCanon
                    }
                }
                if var fbList = toolCallProvisionalFallbackExec[execKey],
                   let matchIndex = fbList.firstIndex(where: { fbCanon in
                       guard let tracked = trackedToolCalls[fbCanon] else { return false }
                       return tracked.open
                           && DecodedMediaSupport.compatibleToolCallNames(tracked.call.name, call.name)
                   }) {
                    let fbCanon = fbList.remove(at: matchIndex)
                    if fbList.isEmpty {
                        toolCallProvisionalFallbackExec.removeValue(forKey: execKey)
                    } else {
                        toolCallProvisionalFallbackExec[execKey] = fbList
                    }
                    toolCallAliases["call:\(toolID)"] = fbCanon
                    recordConcreteExecOwner(execKey: execKey, canon: fbCanon)
                    return fbCanon
                }
            }
            let canon = toolID
            toolCallAliases["call:\(toolID)"] = canon
            if let execKey {
                recordConcreteExecOwner(execKey: execKey, canon: canon)
            }
            return canon
        }

        if let execKey {
            if let provCanon = toolCallProvisionalExec[execKey],
               let tracked = trackedToolCalls[provCanon],
               tracked.open,
               DecodedMediaSupport.compatibleToolCallNames(tracked.call.name, call.name) {
                return provCanon
            }
            let owners = concreteExecOwners[execKey] ?? []
            if owners.count == 1,
               let owner = owners.first,
               let tracked = trackedToolCalls[owner],
               tracked.open,
               DecodedMediaSupport.compatibleToolCallNames(tracked.call.name, call.name) {
                return owner
            }
            if owners.isEmpty,
               toolCallProvisionalExec[execKey] == nil,
               (toolCallProvisionalFallbackExec[execKey]?.isEmpty ?? true),
               trackedToolCalls[execution] == nil {
                let canon = execution
                toolCallProvisionalExec[execKey] = canon
                return canon
            }
            let existingOwners: [DecodedToolCall]
            if !owners.isEmpty {
                existingOwners = owners.compactMap { trackedToolCalls[$0]?.call }
            } else if let provCanon = toolCallProvisionalExec[execKey], let provCall = trackedToolCalls[provCanon]?.call {
                existingOwners = [provCall]
            } else if let execCall = trackedToolCalls[execution]?.call {
                existingOwners = [execCall]
            } else {
                existingOwners = []
            }
            switch DecodedMediaSupport.resolveSharedExecEmptyCall(call, existingOwners: existingOwners) {
            case .dropStub:
                return nil
            case .fallback(let disambiguator):
                let canon = DecodedMediaSupport.sharedExecFallbackID(for: call, disambiguator: disambiguator)
                toolCallAliases["call:\(canon)"] = canon
                if !(concreteExecOwners[execKey]?.contains(canon) ?? false) {
                    recordProvisionalFallbackExec(execKey: execKey, canon: canon)
                }
                return canon
            }
        }

        let fb = DecodedMediaSupport.toolCallFallbackKey(for: call)
        if let canon = toolCallAliases[fb] {
            return canon
        }
        let canon = call.stableID
        toolCallAliases[fb] = canon
        return canon
    }

    private func recordProvisionalFallbackExec(execKey: String, canon: String) {
        var list = toolCallProvisionalFallbackExec[execKey, default: []]
        if !list.contains(canon) {
            list.append(canon)
        }
        toolCallProvisionalFallbackExec[execKey] = list
    }

    private func recordConcreteExecOwner(execKey: String, canon: String) {
        var owners = concreteExecOwners[execKey, default: []]
        if !owners.contains(canon) {
            owners.append(canon)
        }
        concreteExecOwners[execKey] = owners
    }

    private func completeOpenToolCalls(
        status: String,
        obsSeq: Int,
        failureReason: String? = nil,
        into events: inout [TurnEvent]
    ) {
        for id in toolCallOrder {
            guard var tracked = trackedToolCalls[id], tracked.open else { continue }
            tracked.open = false
            tracked.status = status
            if tracked.call.toolCallId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                tracked.call.toolCallId = id
            }
            trackedToolCalls[id] = tracked
            events.append(.toolCall(
                call: tracked.call,
                isUpdate: true,
                status: status,
                obsSeq: obsSeq,
                failureReason: failureReason
            ))
        }
    }

    private func isF52Elicitation(_ sample: TurnObservation, requireSuggestions: Bool = false) -> Bool {
        guard sample.waitingForInput,
              !sample.browserWaitingForUser,
              sample.hasElicitationsBlock,
              !sample.hasToolConsentBlock,
              sample.approval == nil else {
            return false
        }
        if requireSuggestions {
            return !(sample.followUpSuggestions?.isEmpty ?? true)
        }
        return true
    }

    static func controlPlaneBlocksFinish(_ sample: TurnObservation) -> Bool {
        guard sample.controlPlaneTruncated else { return false }
        if sample.wasStopped && sample.dbCompletion == .stopped { return false }
        return true
    }

    func isUnresolvedConsentBlocked(_ sample: TurnObservation) -> Bool {
        guard !sample.controlPlaneTruncated else { return false }
        return !sample.blocksFinish && Self.hasCardlessConsent(sample)
    }

    // A hold retains the consent wait bit, but cannot itself authorize completion.
    static func hasCardlessConsent(_ sample: TurnObservation) -> Bool {
        guard !sample.browserWaitingForUser else { return false }
        guard sample.pendingActionCard == nil && sample.approval == nil else { return false }
        return sample.hasToolConsentBlock && !sample.remyTaskComplete && !sample.wasStopped
            && sample.goalStatus != .running && sample.goalStatus != .done
    }

    /// Give a fresh candidate its normal settling time even with a very short idle timeout.
    func minimumFinishWindow(for sample: TurnObservation) -> TimeInterval {
        guard !sample.blocksFinish else { return 0 }
        if isUnresolvedConsentBlocked(sample) { return unresolvedConsentGrace }
        guard sample.dbCompletion != .streaming else { return 0 }
        if sample.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           sample.generatedImages.isEmpty, !hasEmittedImages {
            return gate.emptyWait
        }
        return sample.dbCompletion == .unknown ? dbSettle : dbCompleteSettle
    }

    private func consentBlockProgressFingerprint(_ sample: TurnObservation) -> String {
        let toolSig = sample.remyToolCalls.map {
            "\($0.toolCallId)|\($0.toolExecutionId)|\($0.name)|\($0.displayTitle)|\($0.summary)|\($0.explanation)|\($0.action)|\($0.toolCallType)|\($0.sourceURLs.joined(separator: ","))|\($0.phaseId)|\($0.permissionNamespace ?? "")|\($0.permissionName ?? "")"
        }.joined(separator: ";")
        let mediaSig = sample.generatedImages.map {
            let dataHash = $0.data.map { DecodedMediaSupport.sha256Hex16($0) } ?? ""
            return "\($0.dedupKey)|\($0.url ?? "")|\($0.mimeType ?? "")|\(dataHash)|\($0.altText ?? "")|\($0.widthPx.map(String.init) ?? "")|\($0.heightPx.map(String.init) ?? "")|\($0.blockSource)|\($0.urlKey ?? "")|\($0.localSlotKey ?? "")|\($0.slotKey ?? "")|\($0.blockOrdinal.map(String.init) ?? "")|\($0.itemIndex.map(String.init) ?? "")"
        }.joined(separator: ";")
        let followUpSig = sample.followUpSuggestions.map { suggestions in
            let items = suggestions.items.map { "\($0.label)|\($0.prompt)|\($0.description)" }.joined(separator: ",")
            return "\(suggestions.dedupKey)|\(suggestions.header)|\(suggestions.isMultiSelect ? "1" : "0")|\(items)"
        } ?? ""
        let artifactSig = sample.documentArtifacts.map {
            "\($0.dedupKey)|\($0.artifactID)|\($0.title)|\($0.category)|\($0.contentByteCount)|\($0.inlineContent.count)|\($0.isHTML ? "1" : "0")|\($0.statusCode.map(String.init) ?? "")|\($0.fileExtension ?? "")|\($0.externalURL ?? "")"
        }.joined(separator: ";")
        let sourceSig = sample.webSources.map {
            "\($0.dedupKey)|\($0.url)|\($0.title)|\($0.siteName)|\($0.domain)"
        }.joined(separator: ";")
        let unhandledSig = sample.unhandledMessageTreeFields.map {
            "\($0.fieldNumber):\($0.wireType):\($0.byteSize)"
        }.joined(separator: ";")
        return [
            sample.markdown,
            sample.thoughtText,
            sample.thoughts.joined(separator: "\n"),
            sample.dbCompletion.rawValue,
            sample.goalStatus.label,
            sample.hasToolConsentBlock ? "1" : "0",
            sample.remyStatusLines.joined(separator: "\n"),
            toolSig,
            mediaSig,
            followUpSig,
            artifactSig,
            sourceSig,
            unhandledSig,
        ].joined(separator: "\u{1E}")
    }

    private func updateUnresolvedConsentTimer(fingerprint: String?, now: TimeInterval) {
        guard let fp = fingerprint else {
            unresolvedConsentSince = nil
            unresolvedConsentFingerprint = ""
            return
        }
        if unresolvedConsentSince == nil || fp != unresolvedConsentFingerprint {
            unresolvedConsentSince = now
            unresolvedConsentFingerprint = fp
        }
    }

    private func isUnresolvedConsentBlockReady(fingerprint: String?, now: TimeInterval) -> Bool {
        guard let fp = fingerprint, let since = unresolvedConsentSince else { return false }
        guard fp == unresolvedConsentFingerprint else { return false }
        return now - since >= unresolvedConsentGrace
    }

    func isUnresolvedConsentBlockReady(sample: TurnObservation, now: TimeInterval) -> Bool {
        let fp = isUnresolvedConsentBlocked(sample) ? consentBlockProgressFingerprint(sample) : nil
        return isUnresolvedConsentBlockReady(fingerprint: fp, now: now)
    }

    private func emitUnresolvedConsentNoticeIfNeeded(update: inout StreamUpdate, into events: inout [TurnEvent]) {
        emitConsentNoticeIfNeeded(localizedUnresolvedConsentNotice, update: &update, into: &events)
    }

    private func emitConsentNoticeIfNeeded(
        _ notice: String,
        update: inout StreamUpdate,
        into events: inout [TurnEvent]
    ) {
        guard !emittedConsentNotice else { return }
        emittedConsentNotice = true
        guard !update.emitted.contains(notice) else { return }
        let prefix = update.emitted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : "\n\n"
        let noticeText = prefix + notice
        var synthetic = update
        synthetic.delta = noticeText
        synthetic.emitted += noticeText
        synthetic.authoritative = synthetic.emitted
        synthetic.finished = true
        synthetic.reflowed = false
        update = synthetic
        lastUpdate = synthetic
        events.append(.answerDelta(text: noticeText, reflowed: false, update: synthetic))
    }

    private func rememberRichMedia(_ sample: TurnObservation) {
        if let suggestions = sample.followUpSuggestions, !suggestions.isEmpty {
            lastFollowUp = suggestions
        }
        if !sample.documentArtifacts.isEmpty {
            lastArtifacts = DecodedMediaSupport.mergeDocumentArtifacts(lastArtifacts, sample.documentArtifacts)
        }
        if !sample.webSources.isEmpty {
            lastSources = sample.webSources
        }
        if !sample.unhandledMessageTreeFields.isEmpty {
            lastUnhandled = sample.unhandledMessageTreeFields
        }
        let trimmed = sample.markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            lastAnswerMarkdown = sample.markdown
        }
    }

    private func emitFollowUpIfNeeded(into events: inout [TurnEvent]) {
        guard !emittedFollowUp, let suggestions = lastFollowUp, !suggestions.isEmpty else { return }
        emittedFollowUp = true
        events.append(.followUpSuggestions(suggestions))
    }

    private func emitFinalRichMediaIfNeeded(into events: inout [TurnEvent]) {
        guard !emittedFinalRichMedia else { return }
        emittedFinalRichMedia = true
        if !lastArtifacts.isEmpty {
            events.append(.documentArtifacts(lastArtifacts))
        }
        if !lastSources.isEmpty {
            events.append(.webSources(sources: lastSources, answerMarkdown: lastAnswerMarkdown))
        }
        if !lastUnhandled.isEmpty {
            events.append(.unknownF19Note(fields: lastUnhandled))
        }
    }

    private func emitImages(_ sample: TurnObservation, obsSeq: Int, into events: inout [TurnEvent]) {
        for image in sample.generatedImages {
            if emittedImageKeys.contains(image.dedupKey) { continue }
            if let urlKey = image.urlKey {
                if image.slotKey == nil && emittedImageURLKeys.contains(urlKey) { continue }
            }
            emittedImageKeys.insert(image.dedupKey)
            if let urlKey = image.urlKey {
                emittedImageURLKeys.insert(urlKey)
            }
            hasEmittedImages = true
            events.append(.imageGenerated(image: image, obsSeq: obsSeq))
        }
    }

    private static func toolCallChanged(_ previous: DecodedToolCall, _ merged: DecodedToolCall) -> Bool {
        let prevID = previous.toolCallId.trimmingCharacters(in: .whitespacesAndNewlines)
        let mergedID = merged.toolCallId.trimmingCharacters(in: .whitespacesAndNewlines)
        return previous.displayTitle != merged.displayTitle
            || previous.name != merged.name
            || prevID != mergedID
            || previous.summary != merged.summary
            || previous.explanation != merged.explanation
            || previous.action != merged.action
            || previous.sourceURLs != merged.sourceURLs
    }

    private func shouldFlush(_ sample: TurnObservation, interrupt: TurnInterrupt?, consentReady: Bool) -> Bool {
        if sample.approval != nil || sample.waitingForInput { return true }
        if consentReady { return true }
        switch interrupt {
        case .approval, .waitingForUser, .clientCancel, .observationError:
            return true
        case .none:
            return false
        }
    }

    private func pushAnswer(
        _ sample: TurnObservation,
        now: TimeInterval,
        commitFinal: Bool,
        forceFlush: Bool,
        failedTurn: Bool = false
    ) -> StreamUpdate {
        let answerEmpty = sample.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasMedia = !sample.generatedImages.isEmpty || hasEmittedImages
        let protoFinished = sample.dbCompletion == .complete || sample.dbCompletion == .stopped
        let reconciled = answer.emitted == answer.authoritative
        let settle: TimeInterval
        if protoFinished && reconciled && !sample.stopVisible && !sample.waitingForInput && sample.approval == nil {
            settle = dbCompleteSettle
        } else {
            settle = dbSettle
        }
        let dbReplyComplete = sample.dbCompletion == .complete || sample.dbCompletion == .stopped
        let diagnostic = sample.dbDiagnostic ?? ""
        let countsTowardShorterPrefix = sample.origin != .heldAfterAssistant
            && sample.resultEvidence != .retrying
            && diagnostic != "transient-error"
            && diagnostic != "transient-timeout"
            && diagnostic != "hard-failure"
        return answer.push(
            StreamSample(
                text: sample.markdown,
                stopVisible: sample.stopVisible || (answerEmpty && !hasMedia) || sample.approval != nil,
                byteSize: sample.byteSize,
                now: now,
                isStreaming: (sample.stopVisible || sample.dbCompletion == .streaming)
                    && sample.approval == nil
                    && !sample.waitingForInput,
                flushTail: forceFlush,
                dbReplyComplete: dbReplyComplete,
                dbReplyStopped: sample.dbCompletion == .stopped,
                countsTowardShorterPrefix: countsTowardShorterPrefix,
                obsSeq: lastObsSeq
            ),
            settle: settle,
            commitFinal: commitFinal,
            failedTurn: failedTurn
        )
    }

    private func emitDiff(_ update: StreamUpdate, into events: inout [TurnEvent]) {
        if update.holding || update.ignoredGlitch || update.reflowed || update.resynced || update.holdbackFlushed > 0 || update.heldChars > 0 {
            events.append(.diffDecision(update))
        }
    }

    private func needsReconcile(_ update: StreamUpdate) -> Bool {
        if update.substantiveRevision { return true }
        if update.pendingShorterPrefix { return true }
        return !update.authoritative.isEmpty && update.emitted != update.authoritative
    }

    private func readyToFinish(
        _ sample: TurnObservation,
        update: StreamUpdate,
        now: TimeInterval,
        consentReady: Bool
    ) -> Bool {
        if Self.controlPlaneBlocksFinish(sample) || sample.blocksFinish || sample.resultEvidence != .none { return false }
        if needsReconcile(update) { return false }
        if isF52Elicitation(sample, requireSuggestions: true) {
            return true
        }
        if consentReady {
            return true
        }
        let empty = sample.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasMedia = !sample.generatedImages.isEmpty || hasEmittedImages
        if empty && hasMedia {
            guard mediaSettled(sample: sample, now: now) else { return false }
            if sample.stopVisible { return false }
            if sample.dbCompletion == .complete || sample.dbCompletion == .stopped {
                return true
            }
            return update.finished
        }
        return gate.ready(
            stopVisible: sample.stopVisible,
            answerEmpty: empty,
            waiting: sample.waitingForInput,
            approving: sample.approval != nil,
            updateFinished: update.finished,
            now: now,
            hasMediaOutput: hasMedia
        )
    }

    private func mediaSettled(sample: TurnObservation, now: TimeInterval) -> Bool {
        let fingerprint = sample.generatedImages.map(\.dedupKey).joined(separator: "|")
            + "|\(sample.dbCompletion.rawValue)"
        if fingerprint != lastMediaFingerprint {
            lastMediaFingerprint = fingerprint
            mediaCalmSince = now
            return false
        }
        if mediaCalmSince < 0 {
            mediaCalmSince = now
            return false
        }
        let protoFinished = sample.dbCompletion == .complete || sample.dbCompletion == .stopped
        let settle = protoFinished ? dbCompleteSettle : dbSettle
        return now - mediaCalmSince >= settle
    }

    private func nextPhase(sample: TurnObservation, update: StreamUpdate, interrupt: TurnInterrupt?) -> TurnPhase {
        if hasEnded || phase == .stopped || phase == .failed {
            return phase
        }
        if interrupt == .clientCancel { return .stopped }
        if sample.approval != nil || interrupt == .approval { return .waitingPermission }
        if sample.waitingForInput || interrupt == .waitingForUser { return .waitingUser }
        let answerEmpty = sample.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasMedia = !sample.generatedImages.isEmpty || hasEmittedImages
        if (!answerEmpty || hasMedia) && (sample.stopVisible || sample.dbCompletion == .streaming) {
            return .streaming
        }
        if (!answerEmpty || hasMedia) && !sample.stopVisible {
            return .settling
        }
        if !sample.thoughtText.isEmpty || !sample.thoughts.isEmpty || !sample.remyStatusLines.isEmpty
            || !sample.remyToolCalls.isEmpty {
            return .thinking
        }
        if sample.dbCompletion == .stopped { return .stopped }
        return .pending
    }

    private func phaseReason(sample: TurnObservation, interrupt: TurnInterrupt?, next: TurnPhase) -> String {
        if let interrupt { return interrupt.rawValue }
        if sample.approval != nil { return "approval" }
        if sample.waitingForInput { return "waitingForUser" }
        switch next {
        case .thinking: return "thoughts"
        case .streaming: return "answer"
        case .settling: return "settle"
        case .pending: return "pending"
        case .waitingPermission: return "approval"
        case .waitingUser: return "waitingForUser"
        case .complete: return "complete"
        case .stopped: return "stopped"
        case .failed: return "failed"
        }
    }

    private func finishBecause(_ sample: TurnObservation, consentReady: Bool) -> String {
        if isF52Elicitation(sample) {
            return "waitingForUser"
        }
        if consentReady {
            return Self.unresolvedConsentBlockReason
        }
        let emptyMarkdown = sample.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasMedia = !sample.generatedImages.isEmpty || hasEmittedImages
        if emptyMarkdown && !hasMedia {
            if sample.dbCompletion == .stopped {
                return "db-stopped-empty"
            }
            return "empty-settled"
        }
        switch sample.dbCompletion {
        case .complete:
            return "db-complete"
        case .stopped:
            return "db-stopped"
        case .streaming, .unknown:
            return "db-settled"
        }
    }
}
