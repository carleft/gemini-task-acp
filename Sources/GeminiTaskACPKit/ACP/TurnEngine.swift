import Foundation

enum TurnPhase: String, Equatable {
    case pending
    case thinking
    case streaming
    case waitingPermission
    case waitingUser
    case settling
    case complete
    case stopped
    case failed
}

enum TurnInterrupt: String, Equatable {
    case approval
    case waitingForUser
    case clientCancel
    case observationError
}

enum TurnEvent: Equatable {
    case phaseChanged(from: TurnPhase, to: TurnPhase, reason: String)
    case thoughtDelta(line: String, isAppend: Bool)
    case activityStatus(lines: [String], goalStatus: RemyGoalStatus)
    case toolCall(call: DecodedToolCall, isUpdate: Bool, status: String, obsSeq: Int)
    case imageGenerated(image: DecodedGeneratedImage, obsSeq: Int)
    case followUpSuggestions(DecodedFollowUpSuggestions)
    case documentArtifacts([DecodedDocumentArtifact])
    case webSources(sources: [DecodedWebSource], answerMarkdown: String)
    case unknownF19Note(fields: [UnhandledMessageTreeField])
    case answerDelta(text: String, reflowed: Bool, update: StreamUpdate)
    case diffDecision(StreamUpdate)
    case permissionRequired(ApprovalRequest)
    case turnEnded(reason: String)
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
}

/// Client-independent turn state machine. Owns thought dedup, answer diffs, and settle.
final class TurnEngine {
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
        emptyWait: TimeInterval = 6
    ) {
        thoughts = ThoughtStream(idPrefix: thoughtPrefix, dedupAcrossTurn: true)
        answer = StreamingDiffEngine()
        gate = TurnEndGate(emptyWait: emptyWait)
        self.dbSettle = dbSettle
        self.dbCompleteSettle = dbCompleteSettle
        lastUpdate = StreamUpdate(
            delta: "",
            emitted: "",
            authoritative: "",
            finished: false,
            ignoredGlitch: false
        )
    }

    var emittedAnswer: String { answer.emitted }
    var authoritativeAnswer: String { answer.authoritative }
    var thoughtHistory: String { thoughts.history }

    func process(_ input: TurnEngineInput) -> TurnEngineOutput {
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

        let update = pushAnswer(sample, now: input.now, commitFinal: input.commitFinal, forceFlush: shouldFlush(sample, interrupt: input.interrupt))
        lastUpdate = update
        emitDiff(update, into: &events)
        if !update.delta.isEmpty {
            events.append(.answerDelta(text: update.delta, reflowed: update.reflowed, update: update))
        }
        emitImages(sample, obsSeq: input.obsSeq, into: &events)

        let answerTextStarted = !sample.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if sample.remyTaskComplete
            || (sample.dbCompletion == .complete && !sample.stopVisible)
            || answerTextStarted {
            completeOpenToolCalls(status: "completed", obsSeq: input.obsSeq, into: &events)
        }

        let next = nextPhase(sample: sample, update: update, interrupt: input.interrupt)
        if next != phase {
            events.append(.phaseChanged(from: phase, to: next, reason: phaseReason(sample: sample, interrupt: input.interrupt, next: next)))
            phase = next
        }
        if next == .waitingUser {
            emitFollowUpIfNeeded(into: &events)
        }

        let reconcile = needsReconcile(update)
        let ready = readyToFinish(sample, update: update, now: input.now)
        let because = finishBecause(sample)
        return TurnEngineOutput(
            phase: phase,
            events: events,
            update: update,
            readyToFinish: ready,
            needsReconcile: reconcile,
            needsConfirmRead: ready && !input.commitFinal,
            canFinish: input.commitFinal && ready && !reconcile,
            because: because
        )
    }

    func finish(_ input: TurnEngineInput) -> TurnEngineOutput {
        var committed = input
        committed.commitFinal = true
        var output = process(committed)
        if hasEnded {
            output.phase = .complete
            return output
        }
        if output.canFinish {
            completeOpenToolCalls(status: "completed", obsSeq: input.obsSeq, into: &output.events)
            emitFollowUpIfNeeded(into: &output.events)
            emitFinalRichMediaIfNeeded(into: &output.events)
            let previousPhase = phase
            let reason = output.because
            if previousPhase != .complete {
                output.events.append(.phaseChanged(from: previousPhase, to: .complete, reason: reason))
            }
            phase = .complete
            output.phase = .complete
            if !hasEnded {
                output.events.append(.turnEnded(reason: reason))
                hasEnded = true
            }
        }
        return output
    }

    func markStopped(reason: String) -> TurnEngineOutput {
        if hasEnded || phase == .complete {
            return frozenTerminalOutput()
        }
        let previousPhase = phase
        phase = .stopped
        return terminalOutput(reason: reason, phase: .stopped, previousPhase: previousPhase, toolStatus: "cancelled")
    }

    func markFailed(reason: String) -> TurnEngineOutput {
        if hasEnded || phase == .complete {
            return frozenTerminalOutput()
        }
        let previousPhase = phase
        phase = .failed
        return terminalOutput(reason: reason, phase: .failed, previousPhase: previousPhase, toolStatus: "failed")
    }

    private func frozenTerminalOutput() -> TurnEngineOutput {
        TurnEngineOutput(
            phase: .complete,
            events: [],
            update: lastUpdate,
            readyToFinish: false,
            needsReconcile: needsReconcile(lastUpdate),
            needsConfirmRead: false,
            canFinish: false,
            because: "complete"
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
            because: reason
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

    private func completeOpenToolCalls(status: String, obsSeq: Int, into events: inout [TurnEvent]) {
        for id in toolCallOrder {
            guard var tracked = trackedToolCalls[id], tracked.open else { continue }
            tracked.open = false
            tracked.status = status
            trackedToolCalls[id] = tracked
            events.append(.toolCall(call: tracked.call, isUpdate: true, status: status, obsSeq: obsSeq))
        }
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
            if let urlKey = image.urlKey, emittedImageURLKeys.contains(urlKey) { continue }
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

    private func shouldFlush(_ sample: TurnObservation, interrupt: TurnInterrupt?) -> Bool {
        if sample.approval != nil || sample.waitingForInput { return true }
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
        forceFlush: Bool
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
        return answer.push(
            StreamSample(
                text: sample.markdown,
                stopVisible: sample.stopVisible || (answerEmpty && !hasMedia) || sample.approval != nil,
                byteSize: sample.byteSize,
                now: now,
                isStreaming: (sample.stopVisible || sample.dbCompletion == .streaming)
                    && sample.approval == nil
                    && !sample.waitingForInput,
                flushTail: forceFlush
            ),
            settle: settle,
            commitFinal: commitFinal
        )
    }

    private func emitDiff(_ update: StreamUpdate, into events: inout [TurnEvent]) {
        if update.holding || update.ignoredGlitch || update.reflowed || update.resynced || update.holdbackFlushed > 0 || update.heldChars > 0 {
            events.append(.diffDecision(update))
        }
    }

    private func needsReconcile(_ update: StreamUpdate) -> Bool {
        !update.authoritative.isEmpty && update.emitted != update.authoritative
    }

    private func readyToFinish(_ sample: TurnObservation, update: StreamUpdate, now: TimeInterval) -> Bool {
        if needsReconcile(update) { return false }
        if sample.waitingForInput
            && !sample.browserWaitingForUser
            && sample.hasElicitationsBlock
            && !sample.hasToolConsentBlock
            && sample.approval == nil,
            let suggestions = sample.followUpSuggestions,
            !suggestions.isEmpty {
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
        if phase == .complete || phase == .stopped || phase == .failed {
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
            if hasMedia && answerEmpty { return .settling }
            return update.finished && sample.dbCompletion == .complete ? .complete : .settling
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

    private func finishBecause(_ sample: TurnObservation) -> String {
        if sample.waitingForInput
            && !sample.browserWaitingForUser
            && sample.hasElicitationsBlock
            && !sample.hasToolConsentBlock
            && sample.approval == nil {
            return "waitingForUser"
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
