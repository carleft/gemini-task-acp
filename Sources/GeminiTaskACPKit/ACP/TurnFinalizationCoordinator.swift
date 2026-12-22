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
        permissions: inout PermissionGate,
        dispatch: (TurnEngineOutput) -> Void,
        finishClientCancel: () -> TurnExecutor.TurnOutcome,
        finishEnded: (String) -> TurnExecutor.TurnOutcome
    ) -> TurnFinalizationStep {
        let changed = TurnPollPolicy.hasMaterialChange(from: previousSample, to: finalSample)
        let wasUnresolvedConsentReady = engine.isUnresolvedConsentBlockReady(sample: previousSample, now: finalNow)
        let unresolvedConsentFinish = engine.isUnresolvedConsentBlockReady(sample: finalSample, now: finalNow)
        if finalSample.blocksFinish
            || finalSample.approval != nil
            || finalSample.pendingActionCard != nil
            || (finalSample.waitingForInput && !unresolvedConsentFinish)
            || permissions.blocksFinish(
                cardVisible: finalSample.approval != nil,
                stopVisible: finalSample.stopVisible,
                answer: finalSample.markdown,
                byteSize: finalSample.byteSize,
                now: finalNow
            ) {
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
        var finalOutput = engine.finish(TurnEngineInput(
            observation: finalSample,
            obsSeq: obsSeq,
            now: finalNow,
            commitFinal: true
        ))
        dispatch(finalOutput)
        if finalOutput.needsReconcile {
            finalOutput = engine.finish(TurnEngineInput(
                observation: finalSample,
                obsSeq: obsSeq,
                now: Date().timeIntervalSince1970,
                commitFinal: true
            ))
            dispatch(finalOutput)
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
        if finalOutput.update.reflowed
            && finalSample.replyFromDB
            && finalSample.dbCompletion != .streaming
            && !finalSample.stopVisible
            && !finalSample.blocksFinish
            && finalSample.approval == nil
            && !finalSample.waitingForInput
            && !permissions.blocksFinish(
                cardVisible: false,
                stopVisible: finalSample.stopVisible,
                answer: finalSample.markdown,
                byteSize: finalSample.byteSize,
                now: finalNow
            ) {
            if control.isCancelled() {
                return .finish(finishClientCancel())
            }
            recorder.logConfirmRead(sample: finalSample, update: finalOutput.update, turnId: turnId, obsSeq: obsSeq, trace: trace)
            return .finish(finishEnded("reflow"))
        }
        if changed || !finalOutput.readyToFinish {
            return .continuePolling
        }
        if control.isCancelled() {
            return .finish(finishClientCancel())
        }
        recorder.logConfirmRead(sample: finalSample, update: finalOutput.update, turnId: turnId, obsSeq: obsSeq, trace: trace)
        return .finish(finishEnded(finalOutput.because))
    }
}
