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

        let next = nextPhase(sample: sample, update: update, interrupt: input.interrupt)
        if next != phase {
            events.append(.phaseChanged(from: phase, to: next, reason: phaseReason(sample: sample, interrupt: input.interrupt, next: next)))
            phase = next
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
        if hasEnded || phase == .complete {
            output.phase = .complete
            return output
        }
        if output.canFinish {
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
        return terminalOutput(reason: reason, phase: .stopped, previousPhase: previousPhase)
    }

    func markFailed(reason: String) -> TurnEngineOutput {
        if hasEnded || phase == .complete {
            return frozenTerminalOutput()
        }
        let previousPhase = phase
        phase = .failed
        return terminalOutput(reason: reason, phase: .failed, previousPhase: previousPhase)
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

    private func terminalOutput(reason: String, phase: TurnPhase, previousPhase: TurnPhase) -> TurnEngineOutput {
        var events: [TurnEvent] = []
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
                stopVisible: sample.stopVisible || answerEmpty || sample.approval != nil,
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
        if update.holding || update.ignoredGlitch || update.reflowed || update.holdbackFlushed > 0 || update.heldChars > 0 {
            events.append(.diffDecision(update))
        }
    }

    private func needsReconcile(_ update: StreamUpdate) -> Bool {
        !update.authoritative.isEmpty && update.emitted != update.authoritative
    }

    private func readyToFinish(_ sample: TurnObservation, update: StreamUpdate, now: TimeInterval) -> Bool {
        if needsReconcile(update) { return false }
        let empty = sample.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return gate.ready(
            stopVisible: sample.stopVisible,
            answerEmpty: empty,
            waiting: sample.waitingForInput,
            approving: sample.approval != nil,
            updateFinished: update.finished,
            now: now
        )
    }

    private func nextPhase(sample: TurnObservation, update: StreamUpdate, interrupt: TurnInterrupt?) -> TurnPhase {
        if phase == .complete || phase == .stopped || phase == .failed {
            return phase
        }
        if interrupt == .clientCancel { return .stopped }
        if sample.approval != nil || interrupt == .approval { return .waitingPermission }
        if sample.waitingForInput || interrupt == .waitingForUser { return .waitingUser }
        let answerEmpty = sample.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if !answerEmpty && (sample.stopVisible || sample.dbCompletion == .streaming) {
            return .streaming
        }
        if !answerEmpty && !sample.stopVisible {
            return update.finished && sample.dbCompletion == .complete ? .complete : .settling
        }
        if !sample.thoughtText.isEmpty || !sample.thoughts.isEmpty || !sample.remyStatusLines.isEmpty {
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
        if sample.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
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
