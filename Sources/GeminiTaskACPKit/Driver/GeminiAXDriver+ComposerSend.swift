import AppKit
import ApplicationServices
import Darwin
import Foundation

extension LiveGeminiAXDriver {
    @discardableResult
    func writeAndSend(
        app: NSRunningApplication,
        application: AXUIElement,
        prompt: String,
        hasAttachments: Bool = false,
        attachmentContext: SubmitInputAttachmentContext? = nil,
        attachmentRoots: [AXUIElement] = [],
        beforePress: () throws -> Void,
        dbNewUserRowCheck: (() -> Bool)? = nil,
        selectionGuard: SendSelectionGuard,
        shouldCancel: (() -> Bool)? = nil
    ) throws -> WriteSendReport {
        try preservingFocus("writeAndSend", settleMs: 40) {
            try writeAndSendImpl(
                app: app,
                application: application,
                prompt: prompt,
                hasAttachments: hasAttachments,
                attachmentContext: attachmentContext,
                attachmentRoots: attachmentRoots,
                beforePress: beforePress,
                dbNewUserRowCheck: dbNewUserRowCheck,
                selectionGuard: selectionGuard,
                shouldCancel: shouldCancel
            )
        }
    }

    private func attachmentGuardFailureMessage(_ failure: InputAttachmentSendGuard.Failure) -> String {
        switch failure {
        case .foreignClipboard:
            return "Clipboard changed after attachments were prepared; aborted send"
        case .uploadBusy:
            return "Attachment upload still in progress; send aborted"
        case .unexpectedPreexistingChip:
            return "Unexpected attachment chip in input box; send aborted"
        case .missingRequestedChip:
            return "Requested attachment chip missing before send; send aborted"
        case .extraChip:
            return "Unexpected extra attachment chip before send; send aborted"
        case .orderMismatch:
            return "Attachment chip order changed before send; send aborted"
        case .filenameEvidenceMissing:
            return "Attachment chip could not be matched to staged file; send aborted"
        case .composerChanged:
            return "Composer changed before send; send aborted"
        case .attachmentScanIncomplete:
            return "Attachment chip scan incomplete before send; send aborted"
        }
    }

    private func verifyInputAttachmentsBeforeSend(
        attachmentContext: SubmitInputAttachmentContext?,
        attachmentRoots: [AXUIElement],
        composer: AXUIElement
    ) throws {
        guard let scope = composerAttachmentScanTarget(from: composer) else {
            throw DriverError(message: "Cannot verify attachment container", stage: .imageAttachFailed)
        }
        let scrollMatches = attachmentContext?.pinnedComposerScroll == nil
            ? scope.composerScroll == nil
            : axSame(attachmentContext?.pinnedComposerScroll, scope.composerScroll)
        guard let attachmentContext, scope.hopLevel == attachmentContext.rootsHopLevel,
              scope.roots.count == 1, attachmentRoots.count == 1,
              axSame(scope.roots.first, attachmentRoots.first),
              scrollMatches else {
            throw DriverError(message: "Cannot verify attachment container", stage: .imageAttachFailed)
        }
        let scan: ComposerAttachmentScanResult
        do {
            scan = try scanComposerAttachments(in: attachmentRoots, composerScroll: scope.composerScroll, expectedComposer: composer)
        } catch {
            throw DriverError(message: attachmentGuardFailureMessage(.attachmentScanIncomplete), stage: .imageAttachFailed)
        }
        let clipboardCount = attachmentContext.postAttachClipboardChangeCount == nil
            ? nil
            : NSPasteboard.general.changeCount
        if let failure = InputAttachmentSendGuard.validateForSend(
            context: attachmentContext,
            currentChips: scan.chips,
            hasBusy: scan.hasBusy,
            clipboardChangeCount: clipboardCount,
            composer: composer
        ) {
            throw DriverError(message: attachmentGuardFailureMessage(failure), stage: .imageAttachFailed)
        }
    }

    @discardableResult
    func writeAndSendImpl(
        app: NSRunningApplication,
        application: AXUIElement,
        prompt: String,
        hasAttachments: Bool = false,
        attachmentContext: SubmitInputAttachmentContext? = nil,
        attachmentRoots: [AXUIElement] = [],
        beforePress: () throws -> Void,
        dbNewUserRowCheck: (() -> Bool)? = nil,
        selectionGuard: SendSelectionGuard,
        shouldCancel: (() -> Bool)? = nil
    ) throws -> WriteSendReport {
        armedSendPressedAt = nil
        let hasText = !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        func throwIfCancelled(afterPress: Bool) throws {
            guard shouldCancel?() == true else { return }
            if afterPress || submitSendPressAttempted {
                throw DriverError(
                    message: "MAYBE_SENT: Send was cancelled after the button was pressed; delivery could not be confirmed.",
                    maybeSent: true,
                    kind: .maybeSent
                )
            }
            throw DriverError(
                message: L10n.Errors.renderKind(.axLockCancelled, locale: .en),
                kind: .axLockCancelled
            )
        }
        try throwIfCancelled(afterPress: false)
        guard hasText || hasAttachments else {
            throw DriverError(message: "Both prompt and image attachments are empty", stage: .composerWriteFailed)
        }
        guard let (_, initialWindow) = cachedWindow(for: app) else {
            throw DriverError(message: "Gemini main window not found", kind: .noMainWindow)
        }
        if signInScreenVisible(application: application, window: initialWindow) {
            throw DriverError(message: Self.signInMessage, kind: .notSignedIn)
        }

        func checkComposer(_ composer: AXUIElement) throws {
            try throwIfCancelled(afterPress: false)
            try selectionGuard.validate()
            guard !isScreenLocked(), axSame(initialWindow, GeminiAX.mainWindow(in: application)),
                  axHasAncestor(composer, matching: initialWindow),
                  axIsLiveElement(composer, requireVisibleFrame: true) else {
                throw DriverError(message: "Composer or window changed before sending.", stage: .selectionDrifted)
            }
            try throwIfCancelled(afterPress: false)
        }
        var activeWindow = initialWindow
        var activeComposer: AXUIElement?
        var totalLocateMs = 0
        var totalWriteMs = 0
        var lastWriteErr: Int32 = 0
        var writeAttempts = 1
        var sawTimeout = false

        if hasText {
            var validationFailure: Error?
            let writeResult = ComposerWriteCoordinator.writeWithRetry(
                maxAttempts: 3,
                sleep: { seconds in
                    usleep(useconds_t((seconds * 1_000_000).rounded()))
                },
                invalidateCache: {
                    self.cache.composer = nil
                    self.cache.composerContainer = nil
                    self.cache.contentContainer = nil
                },
                attemptWrite: { attempt in
                    if validationFailure != nil || shouldCancel?() == true {
                        return ComposerWriteCoordinator.AttemptOutcome(
                            succeeded: false,
                            axErrorRaw: AXError.cannotComplete.rawValue,
                            readBackLen: 0
                        )
                    }
                    let tLocate = CFAbsoluteTimeGetCurrent()
                    guard let (_, refreshedWin) = self.cachedWindow(for: app), axSame(initialWindow, refreshedWin) else {
                        totalLocateMs += Int(((CFAbsoluteTimeGetCurrent() - tLocate) * 1000).rounded())
                        StderrLog.write("writeComposer attempt=\(attempt + 1) no_window")
                        return ComposerWriteCoordinator.AttemptOutcome(succeeded: false, axErrorRaw: AXError.invalidUIElement.rawValue, readBackLen: 0, windowFound: false, composerFound: false, composerEnabled: false)
                    }
                    activeWindow = refreshedWin
                    if attempt > 0 {
                        self.dismissStaleDialogs(application: application, window: refreshedWin)
                    }
                    guard let foundComposer = self.cachedComposer(in: refreshedWin) else {
                        totalLocateMs += Int(((CFAbsoluteTimeGetCurrent() - tLocate) * 1000).rounded())
                        StderrLog.write("writeComposer attempt=\(attempt + 1) composer_not_found")
                        return ComposerWriteCoordinator.AttemptOutcome(succeeded: false, axErrorRaw: AXError.invalidUIElement.rawValue, readBackLen: 0, composerFound: false, composerEnabled: false)
                    }
                    totalLocateMs += Int(((CFAbsoluteTimeGetCurrent() - tLocate) * 1000).rounded())
                    activeComposer = foundComposer

                    let tWrite = CFAbsoluteTimeGetCurrent()
                    if axBool(foundComposer, kAXEnabledAttribute) == false {
                        let becameEnabled = self.waitUntil(0.5, intervalUs: 25_000) {
                            axBool(foundComposer, kAXEnabledAttribute) != false
                        }
                        if !becameEnabled {
                            totalWriteMs += Int(((CFAbsoluteTimeGetCurrent() - tWrite) * 1000).rounded())
                            StderrLog.write("writeComposer attempt=\(attempt + 1) composer_disabled")
                            return ComposerWriteCoordinator.AttemptOutcome(succeeded: false, axErrorRaw: AXError.cannotComplete.rawValue, readBackLen: 0, composerFound: true, composerEnabled: false)
                        }
                    }
                    do { try checkComposer(foundComposer) } catch {
                        validationFailure = error
                        return ComposerWriteCoordinator.AttemptOutcome(succeeded: false, axErrorRaw: AXError.invalidUIElement.rawValue, readBackLen: 0)
                    }
                    let error = axSet(foundComposer, kAXValueAttribute, prompt as CFTypeRef)
                    if axIsTimeoutError(error) {
                        sawTimeout = true
                    }
                    var readBackLen = 0
                    if error == .success {
                        let confirmed = self.waitUntil(0.35, intervalUs: 15_000) {
                            let current = axString(foundComposer, kAXValueAttribute)
                            readBackLen = current.trimmingCharacters(in: .whitespacesAndNewlines).count
                            return ComposerWriteCoordinator.readBackMatches(expected: prompt, actual: current)
                        }
                        totalWriteMs += Int(((CFAbsoluteTimeGetCurrent() - tWrite) * 1000).rounded())
                        if confirmed {
                            return ComposerWriteCoordinator.AttemptOutcome(succeeded: true, axErrorRaw: 0, readBackLen: readBackLen)
                        }
                    } else {
                        totalWriteMs += Int(((CFAbsoluteTimeGetCurrent() - tWrite) * 1000).rounded())
                    }
                    let stillLive = axIsLiveElement(foundComposer, requireVisibleFrame: true)
                    StderrLog.write("writeComposer retry attempt=\(attempt + 1) axErr=\(error.rawValue) live=\(stillLive ? 1 : 0)")
                    return ComposerWriteCoordinator.AttemptOutcome(succeeded: false, axErrorRaw: error.rawValue, readBackLen: readBackLen)
                }
            )
            if let validationFailure { throw validationFailure }
            lastWriteErr = writeResult.lastErrorRaw
            writeAttempts = writeResult.attempts
            guard writeResult.succeeded else {
                if sawTimeout {
                    recordAXOperationHealth(op: "write_composer", elapsedMs: totalLocateMs + totalWriteMs, timedOut: true)
                }
                StderrLog.write("writeComposer failed attempts=\(writeResult.attempts) locateComposerMs=\(totalLocateMs) writeMs=\(totalWriteMs) axErr=\(writeResult.lastErrorRaw)")
                if !writeResult.lastWindowFound {
                    throw DriverError(message: "Gemini main window not found", kind: .noMainWindow)
                }
                if !writeResult.lastComposerFound {
                    throw DriverError(message: "Task input box not found", stage: .composerNotFound)
                }
                throw DriverError(
                    message: "Failed to write to task input box (axErr=\(writeResult.lastErrorRaw))",
                    stage: .composerWriteFailed
                )
            }
        } else {
            let tLocate = CFAbsoluteTimeGetCurrent()
            guard let foundComposer = cachedComposer(in: activeWindow) else {
                throw DriverError(message: "Task input box not found", stage: .composerNotFound)
            }
            totalLocateMs = Int(((CFAbsoluteTimeGetCurrent() - tLocate) * 1000).rounded())
            activeComposer = foundComposer
            let tWrite = CFAbsoluteTimeGetCurrent()
            try checkComposer(foundComposer)
            let clearErr = axSet(foundComposer, kAXValueAttribute, "" as CFTypeRef)
            if axIsTimeoutError(clearErr) {
                sawTimeout = true
                recordAXOperationHealth(op: "clear_composer", elapsedMs: totalLocateMs, timedOut: true)
            }
            guard clearErr == .success else {
                throw DriverError(
                    message: "Failed to clear task input box (axErr=\(clearErr.rawValue))",
                    stage: .composerWriteFailed
                )
            }
            let cleared = waitUntil(0.35, intervalUs: 15_000) {
                axString(foundComposer, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            totalWriteMs = Int(((CFAbsoluteTimeGetCurrent() - tWrite) * 1000).rounded())
            guard cleared else {
                throw DriverError(message: "Task input box still contains draft text", stage: .composerWriteFailed)
            }
        }

        guard let composerForSend = activeComposer else {
            throw DriverError(message: "Task input box not found", stage: .composerNotFound)
        }
        try verifyInputAttachmentsBeforeSend(
            attachmentContext: attachmentContext,
            attachmentRoots: attachmentRoots.isEmpty
                ? composerAttachmentRoots(from: composerForSend)
                : attachmentRoots,
            composer: composerForSend
        )
        var sendButton: AXUIElement?
        let content = cachedContentContainer(in: activeWindow)
        let sendWaitTimeout: TimeInterval = hasAttachments ? ImageInputSupport.sendEnableTimeoutSeconds : 3
        let sendDeadline = CFAbsoluteTimeGetCurrent() + sendWaitTimeout
        guard waitUntil(sendWaitTimeout, intervalUs: 20_000, {
            if shouldCancel?() == true { return true }
            guard let button = CachedAXValidation.resolveSendButton(
                cached: sendButton,
                isCachedValidInContent: {
                    axIsLiveElement($0, requireVisibleFrame: true)
                        && axHasAncestor($0, matching: content, maxHops: axDefaultAncestorMaxHops)
                },
                clearCached: { sendButton = nil },
                composerContainer: self.cache.composerContainer,
                isContainerValidInContent: {
                    axIsLiveElement($0, requireVisibleFrame: true)
                        && axHasAncestor($0, matching: content, maxHops: axDefaultAncestorMaxHops)
                },
                clearComposerContainer: { self.cache.composerContainer = nil },
                findInContainer: { self.findSendButton(in: $0, maxDepth: 8) },
                findInContent: { self.findSendButton(in: content, maxDepth: 18) },
                storeSendButton: { sendButton = $0 }
            ) else {
                return false
            }
            return axBool(button, kAXEnabledAttribute) ?? false
        }), let send = sendButton, shouldCancel?() != true else {
            if shouldCancel?() == true {
                try throwIfCancelled(afterPress: false)
            }
            throw DriverError(message: "Send button is unavailable", stage: .sendButtonUnavailable)
        }

        try throwIfCancelled(afterPress: false)
        try verifyInputAttachmentsBeforeSend(
            attachmentContext: attachmentContext,
            attachmentRoots: attachmentRoots.isEmpty
                ? composerAttachmentRoots(from: composerForSend)
                : attachmentRoots,
            composer: composerForSend
        )
        var refreshedButton: AXUIElement?
        let pressOutcome = try SendButtonPressCoordinator.pressOnce(
            initial: send,
            refresh: {
                guard let freshWin = GeminiAX.mainWindow(in: application), axSame(initialWindow, freshWin) else { return nil }
                self.updateCachedWindow(freshWin)
                activeWindow = freshWin
                self.cache.composer = nil
                self.cache.composerContainer = nil
                guard axSame(activeComposer, self.cachedComposer(in: freshWin)) else { return nil }
                let freshContent = self.cachedContentContainer(in: freshWin)
                guard let freshSend = self.findSendButton(in: freshContent, maxDepth: 18),
                      (axBool(freshSend, kAXEnabledAttribute) ?? false) else { return nil }
                refreshedButton = freshSend
                return freshSend
            },
            validate: selectionGuard.validate,
            press: { button in
                guard axSame(button, refreshedButton), let composer = activeComposer,
                      axHasAncestor(composer, matching: initialWindow),
                      case let .ok(actual) = axStringRead(composer, kAXValueAttribute),
                      ComposerWriteCoordinator.readBackMatches(expected: prompt, actual: actual),
                      axHasAncestor(button, matching: initialWindow),
                      axString(button, kAXRoleAttribute) == "AXButton",
                      let id = axStringReadValue(axStringRead(button, "AXIdentifier")),
                      let title = axStringReadValue(axStringRead(button, kAXTitleAttribute)),
                      let desc = axStringReadValue(axStringRead(button, kAXDescriptionAttribute)),
                      GeminiUICatalog.isSendButton(identifier: id, title: title, description: desc),
                      !GeminiUICatalog.isStopButton(identifier: "", title: title, description: desc),
                      axBool(button, kAXEnabledAttribute) == true, !isScreenLocked(),
                      axSame(initialWindow, GeminiAX.mainWindow(in: application)),
                      CFAbsoluteTimeGetCurrent() < sendDeadline else {
                    throw DriverError(message: "Send target could not be verified.", stage: .sendButtonUnavailable)
                }
                try throwIfCancelled(afterPress: false)
                return try selectionGuard.performValidatedAction(prepare: beforePress, verifyAttachments: {
                    try self.verifyInputAttachmentsBeforeSend(
                        attachmentContext: attachmentContext, attachmentRoots: attachmentRoots, composer: composer
                    )
                }) {
                    if let expected = attachmentContext?.postAttachClipboardChangeCount,
                       NSPasteboard.general.changeCount != expected {
                        throw DriverError(message: "Clipboard changed before Send", stage: .imageAttachFailed)
                    }
                    try throwIfCancelled(afterPress: false)
                    guard !isScreenLocked(), CFAbsoluteTimeGetCurrent() < sendDeadline else {
                        throw DriverError(message: "Send deadline or lock changed.", stage: .sendButtonUnavailable)
                    }
                    self.submitSendPressAttempted = true
                    self.armedSendPressedAt = Date().timeIntervalSince1970
                    let err = axPress(button)
                    if axIsTimeoutError(err) { sawTimeout = true }
                    return err.rawValue
                }
            }
        )
        if case .failed(let rawErr) = pressOutcome {
            if sawTimeout {
                recordAXOperationHealth(op: "press_send", elapsedMs: totalLocateMs + totalWriteMs, timedOut: true)
            }
            if let dbNewUserRowCheck, dbNewUserRowCheck() {
                return WriteSendReport(
                    confirmed: true,
                    locateComposerMs: totalLocateMs,
                    writeMs: totalWriteMs,
                    axErr: rawErr,
                    writeAttempts: writeAttempts,
                    timedOut: sawTimeout,
                    confirmReason: .dbUser
                )
            }
            try throwIfCancelled(afterPress: submitSendPressAttempted)
            if submitSendPressAttempted {
                throw DriverError(
                    message: "MAYBE_SENT: Send button press returned an error and could not be confirmed in the database.",
                    maybeSent: true,
                    kind: .maybeSent
                )
            }
            throw DriverError(message: "Failed to click send (axErr=\(rawErr))", stage: .sendClickFailed)
        }

        var confirmReason: SubmitConfirmReason?
        var lastDBCheckAt: CFAbsoluteTime = 0
        var lastDBCheckGen: UInt64 = eventMonitor.currentGeneration()
        let isSendConfirmed: () -> Bool = {
            let currentContent = self.cachedContentContainer(in: activeWindow)
            let stopButtonVisible = self.findStopFast(in: activeWindow, content: currentContent) != nil
            if stopButtonVisible {
                confirmReason = .stopAX
                return true
            }

            var attachmentChipsDropped = false
            if hasAttachments, let attachmentContext,
               let scope = self.composerAttachmentScanTarget(from: attachmentContext.composer),
               axSame(scope.roots.first, attachmentRoots.first),
               (attachmentContext.pinnedComposerScroll == nil ? scope.composerScroll == nil : axSame(attachmentContext.pinnedComposerScroll, scope.composerScroll)),
               axHasAncestor(attachmentContext.composer, matching: currentContent),
               let scan = try? self.scanComposerAttachments(in: attachmentRoots, composerScroll: scope.composerScroll, expectedComposer: attachmentContext.composer) {
                attachmentChipsDropped = InputAttachmentSendGuard.consumed(attachmentContext, scan: scan)
            }

            var composerStatus: SendConfirmSignalEvaluator.ComposerStatus = .unreadable
            if hasText {
                var liveComposer: AXUIElement?
                if let current = activeComposer,
                   axIsLiveElement(current, requireVisibleFrame: true),
                   axHasAncestor(current, matching: currentContent, maxHops: axDefaultAncestorMaxHops) {
                    liveComposer = current
                } else {
                    self.cache.composer = nil
                    self.cache.composerContainer = nil
                    activeComposer = nil
                    if let refreshed = self.cachedComposer(in: activeWindow),
                       axIsLiveElement(refreshed, requireVisibleFrame: true),
                       axHasAncestor(refreshed, matching: currentContent, maxHops: axDefaultAncestorMaxHops) {
                        liveComposer = refreshed
                        activeComposer = refreshed
                    }
                }
                if let liveComposer {
                    let status = axAttrStatus(liveComposer, kAXValueAttribute, timeout: 0.4)
                    if status.error == .success, let text = status.value as? String {
                        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            if let currentInContent = GeminiAX.composer(in: currentContent),
                               axSame(currentInContent, liveComposer) {
                                composerStatus = .emptyAttachedVerified
                            } else {
                                self.cache.composer = nil
                                self.cache.composerContainer = nil
                                activeComposer = nil
                                composerStatus = .emptyPotentiallyGhost
                            }
                        } else {
                            composerStatus = .nonEmpty
                        }
                    } else {
                        composerStatus = .unreadable
                    }
                } else {
                    composerStatus = .unreadable
                }
            }

            let sendButtonDisabled: Bool = {
                guard hasText else { return false }
                guard let button = CachedAXValidation.resolveSendButton(
                    cached: sendButton,
                    isCachedValidInContent: {
                        axIsLiveElement($0, requireVisibleFrame: true)
                            && axHasAncestor($0, matching: currentContent, maxHops: axDefaultAncestorMaxHops)
                    },
                    clearCached: { sendButton = nil },
                    composerContainer: self.cache.composerContainer,
                    isContainerValidInContent: {
                        axIsLiveElement($0, requireVisibleFrame: true)
                            && axHasAncestor($0, matching: currentContent, maxHops: axDefaultAncestorMaxHops)
                    },
                    clearComposerContainer: { self.cache.composerContainer = nil },
                    findInContainer: { self.findSendButton(in: $0, maxDepth: 8) },
                    findInContent: { self.findSendButton(in: currentContent, maxDepth: 18) },
                    storeSendButton: { sendButton = $0 }
                ) else {
                    return false
                }
                return axBool(button, kAXEnabledAttribute) == false
            }()

            var dbNewUserRowConfirmed = false
            if let dbNewUserRowCheck {
                let composerEmptyOrUnreadable = !hasText || composerStatus != .nonEmpty
                let now = CFAbsoluteTimeGetCurrent()
                let currentGen = self.eventMonitor.currentGeneration()
                if composerEmptyOrUnreadable
                    || (now - lastDBCheckAt >= 0.15)
                    || (currentGen != lastDBCheckGen) {
                    lastDBCheckAt = now
                    lastDBCheckGen = currentGen
                    dbNewUserRowConfirmed = dbNewUserRowCheck()
                }
            }

            let reason = SendConfirmSignalEvaluator.evaluate(
                stopButtonVisible: false,
                dbNewUserRowConfirmed: dbNewUserRowConfirmed,
                hasText: hasText,
                hasAttachments: hasAttachments,
                attachmentChipsDropped: attachmentChipsDropped,
                composerStatus: composerStatus,
                sendButtonDisabled: sendButtonDisabled
            )
            if let reason {
                confirmReason = reason
            }
            return reason != nil
        }
        let confirmed = SendConfirmCoordinator.confirmSend(
            waitPrimary: {
                let ok = self.waitUntil(4, intervalUs: 20_000) {
                    if shouldCancel?() == true { return true }
                    return isSendConfirmed()
                }
                if shouldCancel?() == true { return false }
                return ok
            },
            dismissBackup: {
                let content = self.cachedContentContainer(in: activeWindow)
                let sidebar = self.cachedSidebarContainer(in: activeWindow)
                return self.dismissBackupFailureAlert(
                    in: activeWindow,
                    content: content,
                    sidebar: sidebar,
                    shouldCancel: shouldCancel,
                    verifyBeforePress: { button in
                        guard let currentWin = GeminiAX.mainWindow(in: application), axSame(currentWin, activeWindow) else {
                            return "window-changed"
                        }
                        if (try? selectionGuard.validate()) == nil {
                            return "chat-changed-before-press"
                        }
                        guard axHasAncestor(button, matching: currentWin, maxHops: axDefaultAncestorMaxHops) else {
                            return "button-not-in-window"
                        }
                        let snap = self.buttonSnapshot(button)
                        guard GeminiUICatalog.isBackupFailureContinueButton(
                            id: snap.identifier,
                            title: snap.title,
                            description: snap.description,
                            help: snap.help
                        ) else {
                            return "button-changed-before-press"
                        }
                        return nil
                    }
                )
            },
            waitAfterDismiss: {
                self.waitUntil(1.5, intervalUs: 20_000) {
                    if shouldCancel?() == true { return true }
                    return isSendConfirmed()
                } && shouldCancel?() != true
            },
            isCancelled: { shouldCancel?() == true }
        )
        if shouldCancel?() == true {
            try throwIfCancelled(afterPress: true)
        }
        if !confirmed {
            StderrLog.write("send not confirmed hasText=\(hasText) hasAttachments=\(hasAttachments) locateComposerMs=\(totalLocateMs) writeMs=\(totalWriteMs)")
        }
        return WriteSendReport(
            confirmed: confirmed,
            locateComposerMs: totalLocateMs,
            writeMs: totalWriteMs,
            axErr: lastWriteErr,
            writeAttempts: writeAttempts,
            timedOut: sawTimeout,
            confirmReason: confirmReason
        )
    }

    /// Locates the send button by identifier first, then falls back to localized AXButton copy.
    /// Never lets copy override a known opposite identifier (`stop_button`).
    func findSendButton(in root: AXUIElement, maxDepth: Int) -> AXUIElement? {
        if let byID = findIdentifier("send_button", in: root, maxDepth: maxDepth) {
            return byID
        }
        return axFind(root, maxDepth: maxDepth, where: { element in
            guard axString(element, kAXRoleAttribute) == "AXButton" else { return false }
            return GeminiUICatalog.isSendButton(
                identifier: axString(element, "AXIdentifier"),
                title: axString(element, kAXTitleAttribute),
                description: axString(element, kAXDescriptionAttribute)
            )
        })
    }
}
