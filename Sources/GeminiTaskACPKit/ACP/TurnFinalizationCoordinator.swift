import Foundation

enum TurnFinalizationStep {
    case finish(TurnExecutor.TurnOutcome)
    case continuePolling
}

/// Evaluates the confirmation-read observation, reconciliation pass, reflow fast-path, and final commit decision.
struct TurnFinalizationCoordinator {
    private let turnLog: TurnLog
    private let recorder: TurnTraceRecorder

    init(turnLog: TurnLog, recorder: TurnTraceRecorder) {
        self.turnLog = turnLog
        self.recorder = recorder
    }

    func confirmAndFinalize(
        previousSample: TurnObservation,
        finalSample: TurnObservation,
        finalNow: TimeInterval,
        engine: TurnEngine,
        trace: TurnTrace,
        turnId: String,
        obsSeq: Int,
        control: TurnControl,
        recovering: Bool,
        dispatch: (TurnEngineOutput) -> Void,
        finishClientCancel: () -> TurnExecutor.TurnOutcome,
        finishDeliveryClosed: (() -> TurnExecutor.TurnOutcome)? = nil,
        finishEnded: (String) -> TurnExecutor.TurnOutcome
    ) -> TurnFinalizationStep {
        let changed = TurnPollPolicy.hasMaterialChange(from: previousSample, to: finalSample)
        let wasUnresolvedConsentReady = engine.isUnresolvedConsentBlockReady(sample: previousSample, now: finalNow)
        let unresolvedConsentFinish = engine.isUnresolvedConsentBlockReady(sample: finalSample, now: finalNow)
        if finalSample.blocksFinish
            || TurnEngine.controlPlaneBlocksFinish(finalSample)
            || finalSample.approval != nil
            || finalSample.pendingActionCard != nil
            || (finalSample.waitingForInput && !unresolvedConsentFinish)
            || recovering {
            return .continuePolling
        }
        if (wasUnresolvedConsentReady || unresolvedConsentFinish) && (changed || !unresolvedConsentFinish) {
            let stepOutput = engine.process(TurnEngineInput(
                observation: finalSample,
                obsSeq: obsSeq,
                now: finalNow,
                interrupt: finalSample.waitingForInput ? .waitingForUser : nil
            ))
            dispatch(stepOutput)
            return .continuePolling
        }
        if changed {
            let stepOutput = engine.process(TurnEngineInput(
                observation: finalSample,
                obsSeq: obsSeq,
                now: finalNow,
                interrupt: finalSample.waitingForInput ? .waitingForUser : nil
            ))
            dispatch(stepOutput)
            return .continuePolling
        }
        if control.isOutputClosed(), let finishDeliveryClosed {
            return .finish(finishDeliveryClosed())
        }
        if control.isCancelled() {
            return .finish(finishClientCancel())
        }
        var finalOutput = engine.finish(TurnEngineInput(
            observation: finalSample,
            obsSeq: obsSeq,
            now: finalNow,
            commitFinal: true
        ))
        dispatch(finalOutput)
        if control.isOutputClosed(), let finishDeliveryClosed {
            return .finish(finishDeliveryClosed())
        }
        if finalOutput.needsReconcile {
            if control.isCancelled() {
                if engine.turnHasEnded {
                    recorder.logConfirmRead(sample: finalSample, update: finalOutput.update, turnId: turnId, obsSeq: obsSeq, trace: trace)
                    return .finish(finishEnded(finalOutput.because))
                }
                return .finish(finishClientCancel())
            }
            finalOutput = engine.finish(TurnEngineInput(
                observation: finalSample,
                obsSeq: obsSeq,
                now: Date().timeIntervalSince1970,
                commitFinal: true
            ))
            dispatch(finalOutput)
        }
        if control.isOutputClosed(), let finishDeliveryClosed {
            return .finish(finishDeliveryClosed())
        }
        if finalOutput.needsReconcile {
            turnLog.layer(
                "engine",
                turnId: turnId,
                obsSeq: obsSeq,
                event: "reconcile_pending",
                fields: "emittedLen=\(finalOutput.update.emitted.count) authLen=\(finalOutput.update.authoritative.count)"
            )
            return .continuePolling
        }
        if !finalOutput.canFinish && (changed || !finalOutput.readyToFinish) {
            return .continuePolling
        }
        if !finalOutput.canFinish && !engine.turnHasEnded {
            return .continuePolling
        }
        if control.isCancelled() {
            if engine.turnHasEnded {
                recorder.logConfirmRead(sample: finalSample, update: finalOutput.update, turnId: turnId, obsSeq: obsSeq, trace: trace)
                return .finish(finishEnded(finalOutput.because))
            }
            return .finish(finishClientCancel())
        }
        guard engine.turnHasEnded else {
            return .continuePolling
        }
        recorder.logConfirmRead(sample: finalSample, update: finalOutput.update, turnId: turnId, obsSeq: obsSeq, trace: trace)
        return .finish(finishEnded(finalOutput.because))
    }
}