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

        func uiSelection() -> SidebarSelectionReadResult {
            guard !isScreenLocked(), let window = GeminiAX.mainWindow(in: context.application), axSame(window, context.window) else { return .unreadable }
            return readSelectedSidebarChatUUIDForAction(in: window)
        }

        func liveSelection() -> SidebarSelectionReadResult {
            let selection = uiSelection()
            if armedBaseline != nil && !verifyArmedStore() { return .unreadable }
            if let baseline = armedBaseline, case .selected(let id) = selection,
               !verifySubmitTarget(id, creating: existingChatUUID.isEmpty, expectedPath: baseline.storePath) {
                return .unreadable
            }
            return uiSelection() == selection ? selection : .unreadable
        }

        func selectionGuard(_ target: SendSelectionGuard.Target) -> SendSelectionGuard {
            SendSelectionGuard(
                target: target,
                clearCachedSelection: { self.cache.clearSelectedChat(clearLastKnown: false) },
                readSelection: liveSelection, readUI: uiSelection
            )
        }

        if existingChatUUID.isEmpty {
            defer { restorePendingNewTaskSidebarCollapse(application: context.application) }
            var beforeStore = try snapshotStoreBeforeNewChat()
            if shouldCancel?() == true {
                throw DriverError(
                    message: L10n.Errors.renderKind(.axLockCancelled, locale: .en),
                    kind: .axLockCancelled
                )
            }
            if inTaskMode(context.window) && isSidebarCollapsed(context.window) {
                guard expandSidebar(application: context.application, window: context.window) else {
                    throw DriverError(message: "Unable to open sidebar for selection verification.")
                }
                pendingNewTaskSidebarCollapse = true
                cache.sidebarContainer = nil
                guard waitUntil(1, intervalUs: 40_000, {
                    !self.isSidebarCollapsed(context.window)
                }) else { throw DriverError(message: "Sidebar expansion not confirmed.") }
            }
            let priorSelection = liveSelection()
            let tNewTaskStart = CFAbsoluteTimeGetCurrent()
            try startNewTask(application: context.application, window: context.window)
            let initialSelection = liveSelection()
            let verifiedTargetUUID: String?
            if case .selected(let id) = initialSelection {
                let (target, database) = try chatStore.verifiedSnapshot { reader -> String? in
                    guard let uuid = try reader.verifiedBindingInSnapshot(id).0,
                          try reader.messageCount(chatUUID: uuid) == 0 else { return nil }
                    return uuid
                }
                verifiedTargetUUID = database == beforeStore.database ? target : nil
            } else {
                verifiedTargetUUID = nil
            }
            guard SendSelectionGuard.newTaskReady(previous: priorSelection, current: initialSelection,
                                                  verifiedEmpty: verifiedTargetUUID != nil) else {
                throw DriverError(message: "Could not verify the new task target.", stage: .newChatTransitionFailed)
            }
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
            guard let pinned = beforeStore.database else { throw BindingError.unavailable }
            armedBaseline?.storeGeneration = pinned.generation
            armedBaseline?.storeDevice = pinned.device
            armedBaseline?.storeInode = pinned.inode
            guard verifyArmedStore() else { throw BindingError.unavailable }

            let tSendStart = CFAbsoluteTimeGetCurrent()
            let sendSelectionGuard = selectionGuard(.newTask(initial: initialSelection))
            var inputAttachmentContext: SubmitInputAttachmentContext?
            var attachmentRoots: [AXUIElement] = []
            defer {
                if !submitSendPressAttempted, let ctx = inputAttachmentContext {
                    let roots = attachmentRoots.isEmpty
                        ? composerAttachmentRoots(from: ctx.composer)
                        : attachmentRoots
                    if !roots.isEmpty {
                        bestEffortRemoveAddedChips(
                            in: roots, context: ctx, selectionGuard: sendSelectionGuard, sendPressAttempted: false
                        )
                    }
                }
            }
            do {
                let prepared = try prepareInputAttachmentsForSend(
                    app: context.app,
                    application: context.application,
                    attachments: attachments,
                    selectionGuard: sendSelectionGuard,
                    shouldCancel: shouldCancel
                )
                inputAttachmentContext = prepared.context
                attachmentRoots = prepared.roots
            } catch {
                if shouldCancel?() == true {
                    throw DriverError(
                        message: L10n.Errors.renderKind(.axLockCancelled, locale: .en),
                        kind: .axLockCancelled
                    )
                }
                throw error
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
            let armedNew = armedBaseline ?? .empty
            inFlightSubmittedBaseline = pinnedStopBaseline(from: armedNew)
            let writeReport: WriteSendReport
            do {
                writeReport = try writeAndSend(
                    app: context.app,
                    application: context.application,
                    prompt: prompt,
                    hasAttachments: !attachments.isEmpty,
                    attachmentContext: inputAttachmentContext,
                    attachmentRoots: attachmentRoots,
                    beforePress: {
                        beforeStore.maxMessagePK = try self.prepareNewChatPress(
                            before: beforeStore.bindingSnapshot, target: verifiedTargetUUID, minCreated: minCreated
                        )
                    },
                    dbNewUserRowCheck: {
                        self.hasNewEligibleUserRow(
                            before: beforeStore.bindingSnapshot,
                            minCreatedTimestamp: minCreated,
                            expectedStorePath: beforeStore.storePath,
                            verifiedTargetUUID: verifiedTargetUUID
                        )
                    },
                    selectionGuard: sendSelectionGuard,
                    shouldCancel: shouldCancel
                )
            } catch {
                clearInFlightSubmittedBaselineUnlessSendPressed()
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
                            expectedStorePath: beforeStore.storePath,
                            verifiedTargetUUID: verifiedTargetUUID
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
                        expectedStorePath: beforeStore.storePath,
                        verifiedTargetUUID: verifiedTargetUUID
                    )
                }
            )
            if newChatOutcome == .maybeSent {
                let maybeConfirm = writeReport.confirmReason ?? .unknown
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
            let sendMs = Int(((CFAbsoluteTimeGetCurrent() - tSendStart) * 1000).rounded())

            let tUUIDStart = CFAbsoluteTimeGetCurrent()
            StderrLog.write("prompt sent, waiting for chat id")
            let captureConfirm: SubmitConfirmReason = newChatOutcome == .confirmedByDB
                ? .dbFallback
                : (writeReport.confirmReason ?? .unknown)
            let captured = try captureChatUUID(
                before: beforeStore.bindingSnapshot,
                turnStartedAt: sendStartedAt,
                shouldCancel: shouldCancel,
                confirm: captureConfirm,
                initialDeadlineSeconds: 8.0,
                expectedStorePath: beforeStore.storePath,
                verifiedTargetUUID: verifiedTargetUUID
            )
            if let verifiedTargetUUID, captured.chatUUID != verifiedTargetUUID {
                throw DriverError(message: "New chat ownership could not be verified.", maybeSent: true, kind: .maybeSent)
            }
            guard verifyArmedStore(), verifySubmitTarget(captured.chatUUID, creating: true, expectedPath: beforeStore.storePath) else {
                throw DriverError(message: "New chat ownership could not be verified.", maybeSent: true, kind: .maybeSent)
            }
            inFlightSubmittedBaselineChat = captured.chatUUID
            let uuidMs = Int(((CFAbsoluteTimeGetCurrent() - tUUIDStart) * 1000).rounded())
            if let reused = beforeStore.latestUUID,
               !reused.isEmpty,
               captured.chatUUID == reused {
                applyReusedExistingChatBaseline(chatUUID: captured.chatUUID, preSend: beforeStore)
            }
            let confirm: SubmitConfirmReason = newChatOutcome == .confirmedByDB
                ? .dbFallback
                : (writeReport.confirmReason ?? .unknown)
            let binding: SubmitBindingKind = captured.hasUserRow ? .newWithUser : .newWithoutUser
            lastSubmitDiagnosticsValue = SubmitDiagnostics(confirm: confirm, binding: binding)
            let armedForStop = armedBaseline ?? .empty
            let stopBaseline: StopTurnBaseline
            if armedForStop.dbBaselineValid {
                stopBaseline = pinnedStopBaseline(from: armedForStop)
            } else {
                stopBaseline = StopTurnBaseline(userPK: 0, assistantPK: 0, valid: false)
            }
            commitBaseline(chatUUID: captured.chatUUID, stopBaseline: stopBaseline)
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
        var focusSearch: ScrollSearch?
        defer {
            if let focusSearch { restoreFocusArtifacts(application: context.application, search: focusSearch) }
        }
        if isSidebarCollapsed(context.window) || !isSelectedChat(existingChatUUID, in: context.window) {
            focusSearch = try focusImpl(existingChatUUID, deferRestore: true)
        }
        let focusMs = Int(((CFAbsoluteTimeGetCurrent() - tFocusStart) * 1000).rounded())
        let focused = try refreshedWindow(context.app, context.application)
        let tModelStart = CFAbsoluteTimeGetCurrent()
        refreshPickerCacheIfNeededLocked(application: context.application, window: focused)
        try selectModelIfNeeded(application: context.application, window: focused, target: model)
        let modelMs = Int(((CFAbsoluteTimeGetCurrent() - tModelStart) * 1000).rounded())
        let tBaseStart = CFAbsoluteTimeGetCurrent()
        let stopBaselineForTurn = armBaseline(chatUUID: existingChatUUID)
        guard let armedForSend = armedBaseline, armedForSend.dbBaselineValid else {
            armedBaseline = nil
            clearInFlightSubmittedBaselineUnlessSendPressed()
            throw DriverError(
                message: "Unable to read conversation database baseline before sending; aborted to avoid binding to the wrong turn.",
                stage: .dbBaselineArmFailed
            )
        }
        inFlightSubmittedBaseline = stopBaselineForTurn.valid ? stopBaselineForTurn : pinnedStopBaseline(from: armedForSend)
        inFlightSubmittedBaselineChat = existingChatUUID
        let baseMs = Int(((CFAbsoluteTimeGetCurrent() - tBaseStart) * 1000).rounded())
        let tSendStart = CFAbsoluteTimeGetCurrent()
        let sendSelectionGuard = selectionGuard(.followup(exactChatUUID: existingChatUUID))
        var inputAttachmentContext: SubmitInputAttachmentContext?
        var attachmentRoots: [AXUIElement] = []
        defer {
            if !submitSendPressAttempted, let ctx = inputAttachmentContext {
                let roots = attachmentRoots.isEmpty
                    ? composerAttachmentRoots(from: ctx.composer)
                    : attachmentRoots
                if !roots.isEmpty {
                    bestEffortRemoveAddedChips(
                        in: roots, context: ctx, selectionGuard: sendSelectionGuard, sendPressAttempted: false
                    )
                }
            }
        }
        do {
            let prepared = try prepareInputAttachmentsForSend(
                app: context.app,
                application: context.application,
                attachments: attachments,
                selectionGuard: sendSelectionGuard,
                shouldCancel: shouldCancel
            )
            inputAttachmentContext = prepared.context
            attachmentRoots = prepared.roots
        } catch {
            clearInFlightSubmittedBaselineUnlessSendPressed()
            if shouldCancel?() == true {
                throw DriverError(
                    message: L10n.Errors.renderKind(.axLockCancelled, locale: .en),
                    kind: .axLockCancelled
                )
            }
            throw error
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
                attachmentContext: inputAttachmentContext,
                attachmentRoots: attachmentRoots,
                beforePress: { try self.verifyFollowupPress(chatUUID: existingChatUUID, baseline: armed) },
                dbNewUserRowCheck: {
                    self.confirmedUserRow(chatUUID: existingChatUUID, baseline: armed)
                },
                selectionGuard: sendSelectionGuard,
                shouldCancel: shouldCancel
            )
        } catch {
            clearInFlightSubmittedBaselineUnlessSendPressed()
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
        guard verifyArmedStore() else {
            throw DriverError(message: "Database changed after Send.", maybeSent: true, kind: .maybeSent)
        }
        let committedStop = inFlightSubmittedBaseline ?? pinnedStopBaseline(from: armed)
        commitBaseline(chatUUID: existingChatUUID, stopBaseline: committedStop)
        let totalMs = Int(((CFAbsoluteTimeGetCurrent() - startedAt) * 1000).rounded())
        StderrLog.write("followup sent timing total=\(totalMs)ms focusMs=\(focusMs) modelMs=\(modelMs) baselineMs=\(baseMs) locateComposerMs=\(writeReport.locateComposerMs) writeMs=\(writeReport.writeMs) sendMs=\(sendMs) writeConfirmed=\(writeReport.confirmed ? 1 : 0) axErr=\(writeReport.axErr) confirm=\(confirm.rawValue) binding=\(binding.rawValue)")
        recordAXOperationHealth(op: "submit_followup", elapsedMs: totalMs, timedOut: writeReport.timedOut)
        return existingChatUUID
    }
}
