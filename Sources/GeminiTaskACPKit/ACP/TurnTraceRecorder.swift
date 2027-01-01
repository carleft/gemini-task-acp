import Foundation

/// Records structured turn logs (`TurnLog`) and trace events (`TurnTrace`) for a turn.
struct TurnTraceRecorder {
    private let turnLog: TurnLog

    init(turnLog: TurnLog) {
        self.turnLog = turnLog
    }

    func recordEngineEvents(
        _ events: [TurnEvent],
        phase: TurnPhase,
        sample: TurnObservation,
        turnId: String,
        obsSeq: Int,
        trace: TurnTrace,
        counters: inout TurnDispatchCounters
    ) {
        for event in events {
            switch event {
            case .phaseChanged(let from, let to, let reason):
                turnLog.layer(
                    "engine",
                    turnId: turnId,
                    obsSeq: obsSeq,
                    event: "phase_change",
                    fields: "from=\(from.rawValue) to=\(to.rawValue) reason=\(reason)"
                )
                trace.recordEngineEvent(
                    event: "phase_change",
                    obsSeq: obsSeq,
                    fromPhase: from.rawValue,
                    toPhase: to.rawValue,
                    phase: to.rawValue,
                    reason: reason
                )
            case .diffDecision(let update):
                logDiffDecision(update: update, sample: sample, turnId: turnId, obsSeq: obsSeq)
                trace.recordDiffDecision(stream: "answer", update: update, obsSeq: obsSeq)
            case .permissionRequired:
                trace.recordEngineEvent(event: "permission_required", obsSeq: obsSeq, reason: "approval")
            case .turnEnded(let reason):
                trace.recordEngineEvent(
                    event: "turn_ended",
                    obsSeq: obsSeq,
                    phase: phase.rawValue,
                    reason: reason
                )
            case .answerDelta:
                break
            case .toolCall(let call, let isUpdate, let status, _, _):
                turnLog.layer(
                    "engine",
                    turnId: turnId,
                    obsSeq: obsSeq,
                    event: isUpdate ? "tool_call_update" : "tool_call",
                    fields: "kind=\(call.acpKind) status=\(status) tools=\(sample.remyToolCalls.count)"
                )
            case .imageGenerated(let image, _):
                turnLog.layer(
                    "engine",
                    turnId: turnId,
                    obsSeq: obsSeq,
                    event: "image",
                    fields: "imageKey=\(image.shortKey) mimeType=\(image.mimeType ?? "-") byteSize=\(image.byteSize) images=\(sample.generatedImages.count) block=\(image.blockSource)"
                )
            default:
                break
            }
        }
    }

    func logPermissionClick(
        allow: Bool,
        resolve: ToolCardResolveResult,
        turnId: String,
        obsSeq: Int,
        decisionOverride: String? = nil
    ) {
        let decision = decisionOverride ?? (allow ? "allow" : "reject")
        let actionFieldToken = resolve.allowActionField.map(String.init) ?? "none"
        let semanticsToken = sanitizeLogToken(resolve.actionSemantics)
        let buttonIDToken = resolve.clickedButtonID.map { sanitizeLogToken($0) }.flatMap { $0.isEmpty ? nil : $0 } ?? "-"
        let matchPriorityToken = resolve.clickedMatchPriority.map(String.init) ?? "-"
        var fields = "decision=\(decision) allow=\(allow ? 1 : 0) result=\(resolve.logResultToken) actionField=\(actionFieldToken) semantics=\(semanticsToken.isEmpty ? "-" : semanticsToken) buttonID=\(buttonIDToken) matchPrio=\(matchPriorityToken) secondary=\(resolve.secondaryDialogOutcome.logToken) secondaryChecked=\(resolve.secondaryChecked ? 1 : 0)"
        if !resolve.ok {
            fields += " reason=\(resolve.reason)"
        }
        turnLog.layer("ax", turnId: turnId, obsSeq: obsSeq, event: "click", fields: fields)
    }

    func logPostClickProbe(
        probe: PostClickAXProbe,
        turnId: String,
        obsSeq: Int
    ) {
        let fields = "postClickCard=\(probe.cardState.rawValue) postClickStopAX=\(probe.stopVisibleAX ? 1 : 0) secondary=\(probe.secondaryDialogOutcome.logToken) secondaryChecked=\(probe.secondaryChecked ? 1 : 0)"
        turnLog.layer("ax", turnId: turnId, obsSeq: obsSeq, event: "post_click_probe", fields: fields)
    }

    func logBaseline(chatUUID: String, sample: TurnObservation, turnId: String, obsSeq: Int) {
        let diagnostic = sample.dbDiagnostic
        let dbValid: String
        if diagnostic == "invalid-baseline" {
            dbValid = "0"
        } else if sample.replyFromDB || diagnostic != nil {
            dbValid = "1"
        } else {
            dbValid = "-"
        }
        let dbIdx = diagnosticValue(diagnostic, key: "idx")
        let dbPK = diagnosticValue(diagnostic, key: "pk")
        let axCount = diagnosticValue(diagnostic, key: "rows")
        turnLog.layer(
            "db",
            turnId: turnId,
            obsSeq: obsSeq,
            event: "baseline",
            fields: "chatUUID=\(chatUUID) dbValid=\(dbValid) dbIdx=\(dbIdx) dbPK=\(dbPK) axCount=\(axCount)"
        )
    }

    func logDBChange(
        sample: TurnObservation,
        turnId: String,
        obsSeq: Int,
        first: Bool,
        lastFingerprint: inout String
    ) {
        let diagnostic = sample.dbDiagnostic
        let source = TurnTrace.observationSource(sample)
        let pk = sample.latestRowPK.map(String.init) ?? diagnosticValue(diagnostic, key: "pk")
        let opt = diagnosticValue(diagnostic, key: "opt")
        let idx = diagnosticValue(diagnostic, key: "idx")
        let rows = sample.rowCount > 0 ? String(sample.rowCount) : diagnosticValue(diagnostic, key: "rows")
        let deliv = sample.deliveryStatus.map(String.init) ?? diagnosticValue(diagnostic, key: "deliv")
        let remyChars = sample.remyStatusLines.reduce(0) { $0 + $1.count }
        var fingerprintParts: [String] = [source, pk, opt, idx, rows]
        fingerprintParts.append(String(sample.activityBlockCount))
        fingerprintParts.append(sample.stopVisible ? "1" : "0")
        fingerprintParts.append(sample.dbCompletion.label)
        fingerprintParts.append(String(describing: sample.resultEvidence))
        fingerprintParts.append(sample.missingGeneratedImage ? "1" : "0")
        fingerprintParts.append(sample.controlPlaneTruncated ? "1" : "0")
        fingerprintParts.append(sample.wasStopped ? "1" : "0")
        fingerprintParts.append(deliv)
        fingerprintParts.append(sample.goalStatus.label)
        fingerprintParts.append(String(sample.markdown.count))
        fingerprintParts.append(String(sample.thoughtText.count))
        fingerprintParts.append(String(sample.remyStatusLines.count))
        fingerprintParts.append(String(remyChars))
        fingerprintParts.append(String(sample.remyToolCalls.count))
        fingerprintParts.append(String(sample.generatedImages.count))
        fingerprintParts.append(String(sample.actionCards.count))
        fingerprintParts.append(sample.pendingActionCard == nil ? "0" : "1")
        fingerprintParts.append(sample.hasToolConsentBlock ? "1" : "0")
        fingerprintParts.append(sample.hasElicitationsBlock ? "1" : "0")
        fingerprintParts.append(sample.waitingForInput ? "1" : "0")
        fingerprintParts.append(sample.error == nil ? "0" : "1")
        fingerprintParts.append(String(sample.followUpSuggestions?.items.count ?? 0))
        fingerprintParts.append(String(sample.documentArtifacts.count))
        fingerprintParts.append(String(sample.webSources.count))
        fingerprintParts.append(DecodedMediaSupport.unhandledFieldToken(sample.unhandledMessageTreeFields))
        let diagLabel = diagnostic.flatMap { value -> String? in
            value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : value
        } ?? "-"
        fingerprintParts.append(diagLabel)
        let fingerprint = fingerprintParts.joined(separator: "|")
        let diagToken: String
        if diagLabel != "-",
           diagLabel.unicodeScalars.allSatisfy({
               !CharacterSet.whitespacesAndNewlines.contains($0) && $0 != "="
           }) {
            diagToken = diagLabel
        } else {
            diagToken = "-"
        }
        let changed = fingerprint != lastFingerprint
        if !first && !changed && sample.error == nil { return }
        lastFingerprint = fingerprint
        turnLog.layer(
            "db",
            turnId: turnId,
            obsSeq: obsSeq,
            event: "db_change",
            fields: "changed=\(changed || first ? 1 : 0) src=\(source) diag=\(diagToken) pk=\(pk) opt=\(opt) idx=\(idx) rows=\(rows) act=\(sample.activityBlockCount) stop=\(sample.stopVisible ? 1 : 0) comp=\(sample.dbCompletion.label) res=\(sample.resultEvidence) missImg=\(sample.missingGeneratedImage ? 1 : 0) trunc=\(sample.controlPlaneTruncated ? 1 : 0) wasStopped=\(sample.wasStopped ? 1 : 0) signal=\(TurnTrace.completionSignal(sample)) deliv=\(deliv) goal=\(sample.goalStatus.label) answerLen=\(sample.markdown.count) thLen=\(sample.thoughtText.count) remyLines=\(sample.remyStatusLines.count) remyChars=\(remyChars) tools=\(sample.remyToolCalls.count) images=\(sample.generatedImages.count) actionCards=\(sample.actionCards.count) pendingCard=\(sample.pendingActionCard == nil ? 0 : 1) consent=\(sample.hasToolConsentBlock ? 1 : 0) elicit=\(sample.hasElicitationsBlock ? 1 : 0) wait=\(sample.waitingForInput ? 1 : 0) err=\(sample.error == nil ? 0 : 1) f52=\(sample.followUpSuggestions?.items.count ?? 0) f61=\(sample.documentArtifacts.count) sources=\(sample.webSources.count) unkF19=\(DecodedMediaSupport.unhandledFieldToken(sample.unhandledMessageTreeFields))"
        )
    }

    private func logDiffDecision(update: StreamUpdate, sample: TurnObservation, turnId: String, obsSeq: Int) {
        let kind: String
        if update.holding {
            kind = "hold"
        } else if update.ignoredGlitch {
            kind = "glitch"
        } else if update.reflowed {
            kind = "reflow"
        } else if update.resynced {
            kind = "resync"
        } else if update.holdbackFlushed > 0 {
            kind = "holdback_flush"
        } else if update.heldChars > 0 {
            kind = "holdback"
        } else {
            return
        }
        let reason = update.holdbackFlushReason.isEmpty ? kind : update.holdbackFlushReason
        turnLog.layer(
            "engine",
            turnId: turnId,
            obsSeq: obsSeq,
            event: "diff_decision",
            fields: "kind=\(kind) stream=answer shared=\(update.sharedPrefixCount) prevEmitted=\(update.previousEmittedCount) curLen=\(sample.markdown.count) emittedLen=\(update.emitted.count) authLen=\(update.authoritative.count) held=\(update.heldChars) flushedChars=\(update.holdbackFlushed) reason=\(reason) reflow=\(update.reflowed ? 1 : 0)"
        )
    }

    func logConfirmRead(sample: TurnObservation, update: StreamUpdate, turnId: String, obsSeq: Int, trace: TurnTrace) {
        turnLog.layer(
            "engine",
            turnId: turnId,
            obsSeq: obsSeq,
            event: "confirm_read",
            fields: "fromDB=\(sample.replyFromDB ? 1 : 0) comp=\(sample.dbCompletion.label) answerLen=\(sample.markdown.count) emittedLen=\(update.emitted.count) authLen=\(update.authoritative.count) reflowed=\(update.reflowed ? 1 : 0)"
        )
        trace.recordEngineEvent(
            event: "confirm_read",
            obsSeq: obsSeq,
            reason: sample.dbCompletion.label,
            emittedLen: update.emitted.count,
            authoritativeLen: update.authoritative.count,
            heldChars: update.heldChars,
            reflowed: update.reflowed
        )
    }

    func logEnd(
        trace: TurnTrace,
        turnId: String,
        obsSeq: Int,
        stopReason: String,
        because: String,
        sample: TurnObservation?,
        engine: TurnEngine?,
        polls: Int,
        counters: TurnDispatchCounters
    ) {
        let emittedLen = engine?.emittedAnswer.count ?? 0
        let authLen = engine?.authoritativeAnswer.count ?? 0
        let thoughtLen = max(trace.thoughtLen, sample?.thoughtText.count ?? 0)
        let src = sample.map { TurnTrace.observationSource($0) } ?? trace.source
        turnLog.layer(
            "engine",
            turnId: turnId,
            obsSeq: obsSeq,
            event: "end",
            fields: "stopReason=\(stopReason) because=\(because) elapsedMs=\(trace.elapsedMs()) polls=\(polls) answerChunks=\(counters.answerChunks) thoughtChunks=\(counters.thoughtChunks) statusChunks=\(counters.statusChunks) toolCalls=\(sample?.remyToolCalls.count ?? 0) images=\(sample?.generatedImages.count ?? 0) reflows=\(counters.reflows) emittedLen=\(emittedLen) authLen=\(authLen) thoughtLen=\(thoughtLen) src=\(src)"
        )
        trace.recordTurnEnd(stopReason: stopReason, because: because, sample: sample)
    }

    func logPromptIngress(
        turnId: String,
        attachments: [PromptAttachment],
        unhandledPromptBlocks: [UnhandledPromptBlock],
        trace: TurnTrace?,
        writeTurnLog: Bool = true
    ) {
        if !unhandledPromptBlocks.isEmpty {
            let types = unhandledPromptBlocks.map { sanitizeLogToken($0.type) }.joined(separator: ",")
            let hasDataCount = unhandledPromptBlocks.filter(\.hasData).count
            let hasURICount = unhandledPromptBlocks.filter(\.hasURI).count
            let mimeTypes = unhandledPromptBlocks
                .compactMap(\.mimeType)
                .map { sanitizeLogToken($0) }
                .filter { !$0.isEmpty }
                .joined(separator: ",")
            let fields = "count=\(unhandledPromptBlocks.count) types=\(types.isEmpty ? "-" : types) mimeTypes=\(mimeTypes.isEmpty ? "-" : mimeTypes) hasDataCount=\(hasDataCount) hasURICount=\(hasURICount)"
            if writeTurnLog {
                turnLog.layer("acp", turnId: turnId, obsSeq: 0, event: "unhandled_prompt_blocks", fields: fields)
            }
            trace?.recordEngineEvent(event: "unhandled_prompt_blocks", obsSeq: 0, reason: fields)
        }
        if !attachments.isEmpty {
            let mimeTypes = attachments.map { sanitizeLogToken($0.mimeType) }.joined(separator: ",")
            let totalBytes = attachments.reduce(0) { $0 + max(0, $1.byteCount) }
            let tempCount = attachments.filter(\.isTemporary).count
            let fields = "count=\(attachments.count) mimeTypes=\(mimeTypes.isEmpty ? "-" : mimeTypes) totalBytes=\(totalBytes) tempCount=\(tempCount)"
            if writeTurnLog {
                turnLog.layer("acp", turnId: turnId, obsSeq: 0, event: "prompt_attachments", fields: fields)
            }
            trace?.recordEngineEvent(event: "prompt_attachments", obsSeq: 0, reason: fields)
        }
    }

    private func sanitizeLogToken(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var cleaned = ""
        for scalar in trimmed.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) || scalar == "/" || scalar == "." || scalar == "-" || scalar == "_" {
                cleaned.unicodeScalars.append(scalar)
            }
            if cleaned.count >= 64 { break }
        }
        return cleaned
    }

    private func diagnosticValue(_ diagnostic: String?, key: String) -> String {
        guard let diagnostic, !diagnostic.isEmpty else { return "-" }
        for part in diagnostic.split(separator: " ") {
            let pair = part.split(separator: "=", maxSplits: 1)
            if pair.count == 2, pair[0] == key {
                return String(pair[1])
            }
        }
        return "-"
    }
}
