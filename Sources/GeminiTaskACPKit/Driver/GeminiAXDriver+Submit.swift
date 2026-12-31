import AppKit
import ApplicationServices
import Foundation

extension LiveGeminiAXDriver {
    func submitImpl(
        existingChatUUID: String,
        mountDir: String,
        model: String,
        prompt: String,
        attachments: [PromptAttachment] = [],
        shouldCancel: (() -> Bool)? = nil
    ) throws -> String {
        lastSubmitDiagnosticsValue = nil
        let startedAt = CFAbsoluteTimeGetCurrent()
        if shouldCancel?() == true {
            throw DriverError(
                message: L10n.Errors.renderKind(.axLockCancelled, locale: .en),
                kind: .axLockCancelled
            )
        }
        StderrLog.write("submit begin existing=\(existingChatUUID.isEmpty ? "new" : existingChatUUID) mounted=\(mountDir.isEmpty ? 0 : 1) attachments=\(attachments.count)")
        let context = try requireApp()
        guard clearOrphanedDeleteSheet(context) else {
            throw DriverError(message: "Cannot verify dismissal of the previous confirmation sheet.")
        }
        if signInScreenVisible(application: context.application, window: context.window) {
            throw DriverError(message: Self.signInMessage, kind: .notSignedIn)
        }
        ensureWALWatch()

        func liveSelection() -> SidebarSelectionReadResult {
            guard let window = GeminiAX.mainWindow(in: context.application) else { return .unreadable }
            return readSelectedSidebarChatUUID(in: window)
        }

        func selectionGuard(_ target: SendSelectionGuard.Target) -> SendSelectionGuard {
            SendSelectionGuard(
                target: target,
                clearCachedSelection: { self.cache.clearSelectedChat(clearLastKnown: false) },
                readSelection: liveSelection
            )
        }

        if existingChatUUID.isEmpty {
            let beforeStore = try snapshotStoreBeforeNewChat()
            if shouldCancel?() == true {
                throw DriverError(
                    message: L10n.Errors.renderKind(.axLockCancelled, locale: .en),
                    kind: .axLockCancelled
                )
            }
            let tNewTaskStart = CFAbsoluteTimeGetCurrent()
            try startNewTask(application: context.application, window: context.window)
            let initialSelection = liveSelection()
            let newTaskMs = Int(((CFAbsoluteTimeGetCurrent() - tNewTaskStart) * 1000).rounded())
            StderrLog.write("new task ready (\(newTaskMs)ms)")

            let tModelStart = CFAbsoluteTimeGetCurrent()
            let window = try refreshedWindow(context.app, context.application)
            refreshPickerCacheIfNeededLocked(application: context.application, window: window)
            try selectModelIfNeeded(application: context.application, window: window, target: model)
            let modelMs = Int(((CFAbsoluteTimeGetCurrent() - tModelStart) * 1000).rounded())

            // Brand new task starts empty — no prior assistant/user row to exclude,
            // but still bind replies to the new user row and reject stale backfills.
            armedBaseline = TurnBaseline(
                assistantByteSize: 0,
                requireNewUserRow: true,
                turnStartedAt: Date().timeIntervalSince1970,
                storePath: beforeStore.storePath
            )

            let tSendStart = CFAbsoluteTimeGetCurrent()
            var attachedRoots: [AXUIElement] = []
            var attachedBaseline = 0
            var attachmentChipBaseline = 0
            if !attachments.isEmpty {
                if let (_, window) = cachedWindow(for: context.app),
                   let composer = cachedComposer(in: window) {
                    attachedRoots = composerAttachmentRoots(from: composer)
                    attachedBaseline = countAttachmentChips(in: attachedRoots)
                }
                try attachImages(app: context.app, application: context.application, attachments: attachments)
                if !attachedRoots.isEmpty {
                    attachmentChipBaseline = countAttachmentChips(in: attachedRoots)
                }
            }
            let sendStartedAt = Date()
            let minCreated = NewChatBindingSupport.minCreatedTimestamp(turnStartedAt: sendStartedAt)
            if shouldCancel?() == true {
                throw DriverError(
                    message: L10n.Errors.renderKind(.axLockCancelled, locale: .en),
                    kind: .axLockCancelled
                )
            }
            StderrLog.write("sending prompt")
            let writeReport: WriteSendReport
            do {
                writeReport = try writeAndSend(
                    app: context.app,
                    application: context.application,
                    prompt: prompt,
                    hasAttachments: !attachments.isEmpty,
                    attachmentRoots: attachedRoots,
                    attachmentChipBaseline: attachmentChipBaseline,
                    dbNewUserRowCheck: {
                        self.hasNewEligibleUserRow(
                            before: beforeStore.bindingSnapshot,
                            minCreatedTimestamp: minCreated,
                            expectedStorePath: beforeStore.storePath
                        )
                    },
                    selectionGuard: selectionGuard(.newTask(initial: initialSelection))
                )
            } catch {
                if !attachments.isEmpty, !attachedRoots.isEmpty {
                    bestEffortRemoveAddedChips(
                        in: attachedRoots,
                        baselineAtStart: attachedBaseline,
                        count: attachments.count
                    )
                }
                throw error
            }
            let newChatOutcome = try FollowupSendConfirmCoordinator.evaluate(
                axConfirmed: writeReport.confirmed,
                waitDBConfirmed: {
                    let deadline = CFAbsoluteTimeGetCurrent() + 1.5
                    while CFAbsoluteTimeGetCurrent() < deadline {
                        if shouldCancel?() == true {
                            throw DriverError(
                                message: L10n.Errors.renderKind(.axLockCancelled, locale: .en),
                                kind: .axLockCancelled
                            )
                        }
                        let gen = self.eventMonitor.currentGeneration()
                        if self.hasNewEligibleUserRow(
                            before: beforeStore.bindingSnapshot,
                            minCreatedTimestamp: minCreated,
                            expectedStorePath: beforeStore.storePath
                        ) {
                            return true
                        }
                        let remaining = deadline - CFAbsoluteTimeGetCurrent()
                        if remaining <= 0 { break }
                        self.eventMonitor.wait(after: gen, timeout: min(0.08, remaining), coalesce: 0.01)
                    }
                    return self.hasNewEligibleUserRow(
                        before: beforeStore.bindingSnapshot,
                        minCreatedTimestamp: minCreated,
                        expectedStorePath: beforeStore.storePath
                    )
                }
            )
            var failedTurnRetried = false
            if newChatOutcome == .maybeSent {
                let maybeConfirm = writeReport.confirmReason ?? .unknown
                let probe = probeFailedTurnRetryCandidateLocked(
                    before: beforeStore.bindingSnapshot,
                    initialSelection: initialSelection,
                    minCreatedTimestamp: minCreated,
                    shouldCancel: shouldCancel
                )
                if let probe,
                   let clicked = clickFailedTurnRetryIfEligible(
                       using: probe,
                       before: beforeStore.bindingSnapshot,
                       initialSelection: initialSelection,
                       minCreated: minCreated,
                       confirm: maybeConfirm,
                       retryAttempted: false,
                       shouldCancel: shouldCancel,
                       phase: .writeSendFailedTurn,
                       elapsedBase: startedAt
                   ) {
                    failedTurnRetried = clicked
                } else {
                    let ctx = probe?.context
                    let selectionSafe = ctx.map {
                        FailedTurnRetryGuard.selectionSafe(
                            before: beforeStore.bindingSnapshot,
                            initialSelection: initialSelection,
                            liveSelection: $0.liveSelection,
                            selectedChatUUID: $0.resolvedSelectedChatUUID,
                            nonSpacerRowCount: $0.nonSpacerRowCount
                        )
                    } ?? false
                    if FailedTurnRetryGuard.shouldFailDefinitive(
                        dbUserDelta: ctx?.dbUserDelta,
                        failedCard: ctx?.failedCard,
                        stopAX: ctx?.stopAX,
                        signInVisible: ctx?.signInVisible,
                        selectionSafe: selectionSafe,
                        retryAttempted: false
                    ), ctx?.tryAgainEnabled == false {
                        try throwCaptureFailedTurnFinalOrMaybeSent(
                            using: probe,
                            before: beforeStore.bindingSnapshot,
                            initialSelection: initialSelection,
                            minCreated: minCreated,
                            confirm: maybeConfirm,
                            retryAttempted: false,
                            shouldCancel: shouldCancel,
                            startedAt: startedAt,
                            phase: .writeSendMaybeSent
                        )
                    }
                    let totalMs = Int(((CFAbsoluteTimeGetCurrent() - startedAt) * 1000).rounded())
                    recordSubmitTimeoutSnapshot(captureSubmitTimeoutSnapshot(
                        phase: .writeSendMaybeSent,
                        confirm: maybeConfirm,
                        elapsedMs: totalMs,
                        before: beforeStore.bindingSnapshot,
                        includeDBDeltas: true,
                        minCreatedTimestamp: minCreated,
                        axErr: writeReport.axErr,
                        shouldCancel: shouldCancel,
                        sidebarCandidateIDs: Set()
                    ))
                    StderrLog.write("new chat send unconfirmed MAYBE_SENT locateComposerMs=\(writeReport.locateComposerMs) writeMs=\(writeReport.writeMs) axErr=\(writeReport.axErr)")
                    recordAXOperationHealth(op: "submit_new", elapsedMs: totalMs, timedOut: writeReport.timedOut)
                    throw DriverError(
                        message: "MAYBE_SENT: New task send could not be confirmed (neither AX nor database confirmed). To avoid duplicate sending, it will not be retried automatically.",
                        maybeSent: true,
                        kind: .maybeSent
                    )
                }
            }
            let sendMs = Int(((CFAbsoluteTimeGetCurrent() - tSendStart) * 1000).rounded())

            let tUUIDStart = CFAbsoluteTimeGetCurrent()
            StderrLog.write("prompt sent, waiting for chat id")
            let captureConfirm: SubmitConfirmReason = newChatOutcome == .confirmedByDB
                ? .dbFallback
                : (writeReport.confirmReason ?? .unknown)
            let captured = try captureChatUUID(
                before: beforeStore.bindingSnapshot,
                previousLatest: beforeStore.latestUUID,
                turnStartedAt: sendStartedAt,
                shouldCancel: shouldCancel,
                confirm: captureConfirm,
                initialSelection: initialSelection,
                allowFailedCardRetry: !failedTurnRetried,
                alreadyRetried: failedTurnRetried,
                initialDeadlineSeconds: failedTurnRetried
                    ? FailedTurnRetryGuard.postRetryDeadlineSeconds
                    : 8.0,
                expectedStorePath: beforeStore.storePath
            )
            failedTurnRetried = captured.failedTurnRetried || failedTurnRetried
            let uuidMs = Int(((CFAbsoluteTimeGetCurrent() - tUUIDStart) * 1000).rounded())
            if let reused = beforeStore.latestUUID,
               !reused.isEmpty,
               captured.chatUUID == reused {
                applyReusedExistingChatBaseline(chatUUID: captured.chatUUID, preSend: beforeStore)
                let armed = armedBaseline ?? .empty
                lastSubmittedBaselineByChat[captured.chatUUID] = StopTurnBaseline(
                    userPK: armed.dbUserPK ?? 0,
                    assistantPK: armed.dbAssistantPK ?? 0,
                    valid: armed.dbBaselineValid
                )
            } else {
                lastSubmittedBaselineByChat[captured.chatUUID] = StopTurnBaseline(userPK: 0, assistantPK: 0)
            }
            let confirm: SubmitConfirmReason = newChatOutcome == .confirmedByDB
                ? .dbFallback
                : (writeReport.confirmReason ?? .unknown)
            let binding: SubmitBindingKind = captured.hasUserRow ? .newWithUser : .newWithoutUser
            lastSubmitDiagnosticsValue = SubmitDiagnostics(
                confirm: confirm,
                binding: binding,
                failedTurnRetried: failedTurnRetried
            )
            commitBaseline(chatUUID: captured.chatUUID)
            cache.clearConversationRefs()
            cache.setSelectedChat(captured.chatUUID, button: nil)
            let totalMs = Int(((CFAbsoluteTimeGetCurrent() - startedAt) * 1000).rounded())
            StderrLog.write("captured \(captured.chatUUID) timing total=\(totalMs)ms newTaskMs=\(newTaskMs) modelMs=\(modelMs) locateComposerMs=\(writeReport.locateComposerMs) writeMs=\(writeReport.writeMs) sendMs=\(sendMs) uuidMs=\(uuidMs) writeConfirmed=\(writeReport.confirmed ? 1 : 0) axErr=\(writeReport.axErr) confirm=\(confirm.rawValue) binding=\(binding.rawValue)")
            recordAXOperationHealth(op: "submit_new", elapsedMs: totalMs, timedOut: writeReport.timedOut)
            return captured.chatUUID
        }

        if shouldCancel?() == true {
            throw DriverError(
                message: L10n.Errors.renderKind(.axLockCancelled, locale: .en),
                kind: .axLockCancelled
            )
        }
        let tFocusStart = CFAbsoluteTimeGetCurrent()
        if !isSelectedChat(existingChatUUID, in: context.window) {
            try focusImpl(existingChatUUID)
        }
        let focusMs = Int(((CFAbsoluteTimeGetCurrent() - tFocusStart) * 1000).rounded())
        let focused = try refreshedWindow(context.app, context.application)
        let tModelStart = CFAbsoluteTimeGetCurrent()
        refreshPickerCacheIfNeededLocked(application: context.application, window: focused)
        try selectModelIfNeeded(application: context.application, window: focused, target: model)
        let modelMs = Int(((CFAbsoluteTimeGetCurrent() - tModelStart) * 1000).rounded())
        let tBaseStart = CFAbsoluteTimeGetCurrent()
        lastSubmittedBaselineByChat[existingChatUUID] = armBaseline(chatUUID: existingChatUUID)
        let baseMs = Int(((CFAbsoluteTimeGetCurrent() - tBaseStart) * 1000).rounded())
        let tSendStart = CFAbsoluteTimeGetCurrent()
        var attachedRoots: [AXUIElement] = []
        var attachedBaseline = 0
        var attachmentChipBaseline = 0
        if !attachments.isEmpty {
            if let (_, window) = cachedWindow(for: context.app),
               let composer = cachedComposer(in: window) {
                attachedRoots = composerAttachmentRoots(from: composer)
                attachedBaseline = countAttachmentChips(in: attachedRoots)
            }
            try attachImages(app: context.app, application: context.application, attachments: attachments)
            if !attachedRoots.isEmpty {
                attachmentChipBaseline = countAttachmentChips(in: attachedRoots)
            }
        }
        let armed = armedBaseline ?? .empty
        if shouldCancel?() == true {
            throw DriverError(
                message: L10n.Errors.renderKind(.axLockCancelled, locale: .en),
                kind: .axLockCancelled
            )
        }
        let writeReport: WriteSendReport
        do {
            writeReport = try writeAndSend(
                app: context.app,
                application: context.application,
                prompt: prompt,
                hasAttachments: !attachments.isEmpty,
                attachmentRoots: attachedRoots,
                attachmentChipBaseline: attachmentChipBaseline,
                dbNewUserRowCheck: {
                    self.confirmedUserRow(chatUUID: existingChatUUID, baseline: armed)
                },
                selectionGuard: selectionGuard(.followup(candidateIDs: locateCandidateIDs(existingChatUUID)))
            )
        } catch {
            if !attachments.isEmpty, !attachedRoots.isEmpty {
                bestEffortRemoveAddedChips(
                    in: attachedRoots,
                    baselineAtStart: attachedBaseline,
                    count: attachments.count
                )
            }
            throw error
        }
        let followupOutcome = try FollowupSendConfirmCoordinator.evaluate(
            axConfirmed: writeReport.confirmed,
            waitDBConfirmed: {
                let deadline = CFAbsoluteTimeGetCurrent() + 1.5
                while CFAbsoluteTimeGetCurrent() < deadline {
                    if shouldCancel?() == true {
                        throw DriverError(
                            message: L10n.Errors.renderKind(.axLockCancelled, locale: .en),
                            kind: .axLockCancelled
                        )
                    }
                    let gen = self.eventMonitor.currentGeneration()
                    if self.confirmedUserRow(chatUUID: existingChatUUID, baseline: armed) {
                        return true
                    }
                    let remaining = deadline - CFAbsoluteTimeGetCurrent()
                    if remaining <= 0 { break }
                    self.eventMonitor.wait(after: gen, timeout: min(0.08, remaining), coalesce: 0.01)
                }
                return self.confirmedUserRow(chatUUID: existingChatUUID, baseline: armed)
            }
        )
        if followupOutcome == .maybeSent {
            let totalMs = Int(((CFAbsoluteTimeGetCurrent() - startedAt) * 1000).rounded())
            let maybeConfirm = writeReport.confirmReason ?? .unknown
            recordSubmitTimeoutSnapshot(captureSubmitTimeoutSnapshot(
                phase: .writeSendMaybeSent,
                confirm: maybeConfirm,
                elapsedMs: totalMs,
                before: nil,
                includeDBDeltas: false,
                minCreatedTimestamp: nil,
                axErr: writeReport.axErr,
                shouldCancel: shouldCancel,
                sidebarCandidateIDs: locateCandidateIDs(existingChatUUID)
            ))
            StderrLog.write("followup send unconfirmed MAYBE_SENT chat=\(existingChatUUID) locateComposerMs=\(writeReport.locateComposerMs) writeMs=\(writeReport.writeMs) axErr=\(writeReport.axErr)")
            throw DriverError(
                message: "MAYBE_SENT: Follow-up send could not be confirmed (neither AX nor database confirmed). To avoid duplicate sending, it will not be retried automatically.",
                maybeSent: true,
                kind: .maybeSent
            )
        }
        let sendMs = Int(((CFAbsoluteTimeGetCurrent() - tSendStart) * 1000).rounded())
        let confirm: SubmitConfirmReason = followupOutcome == .confirmedByDB
            ? .dbFallback
            : (writeReport.confirmReason ?? .unknown)
        let binding: SubmitBindingKind = .existing
        lastSubmitDiagnosticsValue = SubmitDiagnostics(confirm: confirm, binding: binding)
        commitBaseline(chatUUID: existingChatUUID)
        let totalMs = Int(((CFAbsoluteTimeGetCurrent() - startedAt) * 1000).rounded())
        StderrLog.write("followup sent timing total=\(totalMs)ms focusMs=\(focusMs) modelMs=\(modelMs) baselineMs=\(baseMs) locateComposerMs=\(writeReport.locateComposerMs) writeMs=\(writeReport.writeMs) sendMs=\(sendMs) writeConfirmed=\(writeReport.confirmed ? 1 : 0) axErr=\(writeReport.axErr) confirm=\(confirm.rawValue) binding=\(binding.rawValue)")
        recordAXOperationHealth(op: "submit_followup", elapsedMs: totalMs, timedOut: writeReport.timedOut)
        return existingChatUUID
    }
}
