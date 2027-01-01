import AppKit
import ApplicationServices
import Foundation

/// One strict attachment-area scan: chips and upload busy state come from the same walk.
struct ComposerAttachmentScanResult: Equatable {
    var chips: [AttachmentChipSnapshot]
    var hasBusy: Bool
}

/// Pure helpers for pure-background image attachment injection via composer `AXShowMenu` -> `Paste`.
enum ImageInputSupport {
    static let pasteMenuTimeoutSeconds: TimeInterval = 3.0
    static let pasteMenuMessagingTimeoutSeconds: TimeInterval = 3.0
    static let pasteMenuFinishWaitSeconds: TimeInterval = 3.5
    static let chipAppearTimeoutSeconds: TimeInterval = 3.0
    static let uploadSettleTimeoutSeconds: TimeInterval = 12.0
    static let sendEnableTimeoutSeconds: TimeInterval = 10.0
    static let pollIntervalSeconds: TimeInterval = 0.05

    static func isPasteMenuItem(identifier: String, title: String, description: String) -> Bool {
        GeminiUICatalog.isPasteMenuItem(identifier: identifier, title: title, description: description)
    }

    static func isAttachmentChip(
        role: String,
        description: String,
        actionNames: [String],
        actionDescriptions: [String] = []
    ) -> Bool {
        guard role == "AXButton" else { return false }
        return GeminiUICatalog.isAttachmentChip(
            description: description,
            actionNames: actionNames,
            actionDescriptions: actionDescriptions
        )
    }

    static func findRemoveAttachmentAction(actionNames: [String], descriptions: [String] = []) -> String? {
        GeminiUICatalog.findRemoveAttachmentAction(actionNames: actionNames, descriptions: descriptions)
    }

    static func isBusyIndicator(role: String) -> Bool {
        GeminiUICatalog.isBusyIndicatorRole(role)
    }

    static func shouldSkipSubtree(role: String) -> Bool {
        role == "AXMenu" || role == "AXMenuItem" || role == "AXMenuBar" || role == "AXRow" || role == "AXOutline"
    }


}

extension LiveGeminiAXDriver {
    func composerAttachmentScanTarget(from composer: AXUIElement) -> (roots: [AXUIElement], hopLevel: Int, composerScroll: AXUIElement?)? {
        var current: AXUIElement? = composer
        var hop2: AXUIElement?
        var hop2Role: String?
        var hop3: AXUIElement?
        var hop3Role: String?
        for hop in 1...3 {
            guard let parent = current.flatMap(axParent) else { break }
            let roleRead = axStringRead(parent, kAXRoleAttribute)
            switch roleRead {
            case .fault:
                return nil
            case .missing, .ok:
                break
            }
            guard var role = axStringReadValue(roleRead), !role.isEmpty else { return nil }
            if role == "AXGroup", axString(parent, kAXSubroleAttribute) == "AXHostingView" {
                role = "AXHostingView"
            }
            if ComposerAttachmentScope.terminalAncestorRoles.contains(role) { break }
            if hop == 2 {
                hop2 = parent
                hop2Role = role.isEmpty ? nil : role
            }
            if hop == 3 {
                hop3 = parent
                hop3Role = role.isEmpty ? nil : role
            }
            current = parent
        }
        guard let selected = ComposerAttachmentScope.selectAttachmentRoot(
            hop2Role: hop2Role,
            hop2: hop2,
            hop3Role: hop3Role,
            hop3: hop3,
            composer: composer
        ) else { return nil }
        return (selected.roots, selected.hopLevel, selected.hopLevel == 3 ? hop2 : nil)
    }

    func composerAttachmentRootsWithHop(from composer: AXUIElement) -> (roots: [AXUIElement], hopLevel: Int)? {
        composerAttachmentScanTarget(from: composer).map { ($0.roots, $0.hopLevel) }
    }

    /// Prefer composer's direct container (`hop 2`) before `hop 3` so unrelated timeline nodes are never scanned.
    func composerAttachmentRoots(from composer: AXUIElement) -> [AXUIElement] {
        composerAttachmentRootsWithHop(from: composer)?.roots ?? []
    }

    func scanComposerAttachments(
        in roots: [AXUIElement],
        composerScroll: AXUIElement? = nil,
        expectedComposer: AXUIElement? = nil
    ) throws -> ComposerAttachmentScanResult {
        try ComposerAttachmentScanner(
            children: attachmentChipChildren,
            composerContainerScroll: composerScroll,
            expectedComposer: expectedComposer
        ).scan(roots)
    }

    func checkedAttachmentChips(
        in roots: [AXUIElement],
        composerScroll: AXUIElement? = nil,
        expectedComposer: AXUIElement? = nil
    ) throws -> [AttachmentChipSnapshot] {
        try scanComposerAttachments(
            in: roots,
            composerScroll: composerScroll,
            expectedComposer: expectedComposer
        ).chips
    }

    func captureSubmitInputAttachmentContext(
        app: NSRunningApplication,
        attachments: [PromptAttachment],
        selectionGuard: SendSelectionGuard
    ) throws -> (SubmitInputAttachmentContext, [AXUIElement]) {
        try selectionGuard.validate()
        guard let (_, window) = cachedWindow(for: app) else {
            throw DriverError(message: "Gemini main window not found while preparing input attachments", kind: .noMainWindow)
        }
        guard let composer = cachedComposer(in: window) else {
            throw DriverError(message: "Task input box not found while preparing input attachments", stage: .composerNotFound)
        }
        guard let (roots, hopLevel, composerScroll) = composerAttachmentScanTarget(from: composer), hopLevel >= 2 else {
            throw attachmentChipScanFault()
        }
        let baseline = try scanComposerAttachments(in: roots, composerScroll: composerScroll, expectedComposer: composer)
        guard baseline.chips.isEmpty, !baseline.hasBusy else {
            throw DriverError(
                message: "Input box already contains attachment chips; aborted to avoid sending foreign attachments",
                stage: .imageAttachFailed
            )
        }
        let context = SubmitInputAttachmentContext(
            requestedCount: attachments.count,
            textOnly: attachments.isEmpty,
            baselineChips: [],
            addedRecords: [],
            rootsHopLevel: hopLevel,
            composer: composer,
            postAttachClipboardChangeCount: nil,
            pinnedRoots: roots,
            pinnedComposerScroll: composerScroll
        )
        return (context, roots)
    }

    func prepareInputAttachmentsForSend(
        app: NSRunningApplication,
        application: AXUIElement,
        attachments: [PromptAttachment],
        selectionGuard: SendSelectionGuard,
        shouldCancel: (() -> Bool)?
    ) throws -> (context: SubmitInputAttachmentContext, roots: [AXUIElement]) {
        var (context, roots) = try captureSubmitInputAttachmentContext(
            app: app, attachments: attachments, selectionGuard: selectionGuard
        )
        if !attachments.isEmpty {
            context = try attachImages(
                app: app,
                application: application,
                attachments: attachments,
                baseContext: context,
                selectionGuard: selectionGuard,
                shouldCancel: shouldCancel
            )
        }
        return (context, roots)
    }

    func attachImages(
        app: NSRunningApplication,
        application: AXUIElement,
        attachments: [PromptAttachment],
        baseContext: SubmitInputAttachmentContext,
        selectionGuard: SendSelectionGuard,
        shouldCancel: (() -> Bool)?
    ) throws -> SubmitInputAttachmentContext {
        guard !attachments.isEmpty else { return baseContext }
        let started = CFAbsoluteTimeGetCurrent()
        let updated = try preservingFocus("attachImages", settleMs: 40) {
            try self.attachImagesImpl(
                app: app,
                application: application,
                attachments: attachments,
                baseContext: baseContext,
                selectionGuard: selectionGuard,
                shouldCancel: shouldCancel
            )
        }
        let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - started) * 1000).rounded())
        StderrLog.write("image_input attached count=\(attachments.count) elapsedMs=\(elapsedMs)")
        return updated
    }

    private func attachImagesImpl(
        app: NSRunningApplication,
        application: AXUIElement,
        attachments: [PromptAttachment],
        baseContext: SubmitInputAttachmentContext,
        selectionGuard: SendSelectionGuard,
        shouldCancel: (() -> Bool)?
    ) throws -> SubmitInputAttachmentContext {
        ImageExportSupport.clipboardLock.lock()
        defer { ImageExportSupport.clipboardLock.unlock() }
        let failure = DriverError(message: "Cannot verify clipboard or input attachment ownership", stage: .imageAttachFailed)
        guard let clipboard = InputClipboard(.live(.general)),
              Set(attachments.map { $0.fileURL.lastPathComponent }).count == attachments.count
        else { throw failure }
        var context = baseContext
        var roots = baseContext.pinnedRoots
        var completed = false
        var pendingPaste = false
        defer {
            if !completed {
                defer { _ = clipboard.restore() }
                // A failed first scan cannot prove which element Paste created.
                // Never acquire a rollback target from a later snapshot.
                if pendingPaste {
                    StderrLog.write("image_input pending_paste leftover reason=unverified")
                }
                rollbackVerifiedAttachmentChips(
                    in: roots,
                    context: context,
                    selectionGuard: selectionGuard,
                    sendPressAttempted: false
                )
            }
        }

        func verifyComposer() throws {
            guard shouldCancel?() != true else { throw failure }
            try selectionGuard.validate()
            guard let (_, window) = cachedWindow(for: app),
                  let current = cachedComposer(in: window), axSame(current, context.composer)
            else { throw failure }
            guard let area = composerAttachmentScanTarget(from: current),
                  area.hopLevel == context.rootsHopLevel, area.roots.count == 1,
                  roots.isEmpty || axSame(roots.first, area.roots.first),
                  (context.pinnedComposerScroll == nil ? area.composerScroll == nil : axSame(context.pinnedComposerScroll, area.composerScroll))
            else { throw failure }
            roots = area.roots
        }

        for attachment in attachments {
            try verifyComposer()
            let composerScroll = context.pinnedComposerScroll
            let before = try checkedAttachmentChips(in: roots, composerScroll: composerScroll, expectedComposer: context.composer)
            guard before == context.addedRecords.map(\.chip),
                  clipboard.stage(attachment.fileURL) else { throw failure }
            let pasteDeadline = Date().addingTimeInterval(
                ImageInputSupport.pasteMenuTimeoutSeconds
                    + ImageInputSupport.pasteMenuFinishWaitSeconds
                    + ImageInputSupport.uploadSettleTimeoutSeconds
            )
            try pasteViaComposerContextMenu(
                application: application,
                composer: context.composer,
                absoluteDeadline: pasteDeadline,
                shouldCancel: shouldCancel,
                commit: { clipboard.ownsContents() },
                validateTarget: {
                    try verifyComposer()
                    let final = try self.scanComposerAttachments(in: roots, composerScroll: composerScroll, expectedComposer: context.composer)
                    guard final.chips == before, !final.hasBusy else { return false }
                    try selectionGuard.validateUI()
                    return clipboard.generationMatches
                },
                willPress: {
                    pendingPaste = true
                }
            ) {
                try verifyComposer()
                guard try self.checkedAttachmentChips(in: roots, composerScroll: composerScroll, expectedComposer: context.composer) == before,
                      shouldCancel?() != true, clipboard.ownsContents() else { throw failure }
            }
            guard clipboard.ownsContents() else { throw failure }
            let end = Date().addingTimeInterval(ImageInputSupport.uploadSettleTimeoutSeconds)
            while true {
                try verifyComposer()
                guard shouldCancel?() != true, Date() < pasteDeadline else { throw failure }
                let scan = try scanComposerAttachments(in: roots, composerScroll: composerScroll, expectedComposer: context.composer)
                let current = scan.chips
                guard clipboard.ownsContents() else { throw failure }
                guard InputAttachmentSendGuard.registerFirstChangeIfPending(
                    pendingPaste: &pendingPaste,
                    before: before,
                    current: current,
                    attachment: attachment,
                    context: &context
                ) else {
                    StderrLog.write("image_input pending_paste leftover reason=conflict")
                    throw failure
                }
                guard current == context.addedRecords.map(\.chip) else { throw failure }
                if !pendingPaste && !scan.hasBusy { break }
                guard Date() < end else { throw failure }
                Thread.sleep(forTimeInterval: ImageInputSupport.pollIntervalSeconds)
            }
        }
        guard waitUntil(ImageInputSupport.uploadSettleTimeoutSeconds, intervalUs: 50_000, {
            shouldCancel?() == true || (try? self.scanComposerAttachments(in: roots, composerScroll: context.pinnedComposerScroll, expectedComposer: context.composer).hasBusy) == false
        }) else { throw failure }
        try verifyComposer()
        guard try checkedAttachmentChips(in: roots, composerScroll: context.pinnedComposerScroll, expectedComposer: context.composer) == context.addedRecords.map(\.chip),
              let restored = clipboard.restore() else { throw failure }
        context.postAttachClipboardChangeCount = restored
        completed = true
        return context
    }

    private func pasteViaComposerContextMenu(
        application: AXUIElement,
        composer: AXUIElement,
        absoluteDeadline: Date,
        shouldCancel: (() -> Bool)?,
        commit: () -> Bool, validateTarget: () throws -> Bool, willPress: () -> Void, beforePress: () throws -> Void
    ) throws {
        func owned(_ menu: AXUIElement) -> Bool {
            if axHasAncestor(menu, matching: composer) { return true }
            guard let shown = axAttr(composer, "AXShownMenu"),
                  CFGetTypeID(shown) == AXUIElementGetTypeID() else { return false }
            return axSame((shown as! AXUIElement), menu)
        }
        let deadline = min(absoluteDeadline, Date().addingTimeInterval(ImageInputSupport.pasteMenuTimeoutSeconds))
        func active() -> Bool { shouldCancel?() != true && Date() < deadline && !isScreenLocked() }
        func menus() throws -> [AXUIElement] {
            // The floating menu belongs to the application or one of its windows.
            // Avoid traversing the entire timeline to find it.
            var result: [AXUIElement] = []
            for child in try attachmentChipChildren(of: application) {
                guard case let .ok(role) = axStringRead(child, kAXRoleAttribute) else { throw attachmentChipScanFault() }
                if role == "AXMenu" { result.append(child) }
                if role == "AXWindow" {
                    for entry in try attachmentChipChildren(of: child) {
                        guard case let .ok(kind) = axStringRead(entry, kAXRoleAttribute) else { throw attachmentChipScanFault() }
                        if kind == "AXMenu" { result.append(entry) }
                    }
                }
            }
            return result
        }
        func pasteItem(_ menu: AXUIElement) throws -> AXUIElement? {
            var candidates: [AXUIElement] = []
            var labels: [(identifier: String, title: String, description: String, enabled: Bool)] = []
            for item in try attachmentChipChildren(of: menu) {
                guard case let .ok(role) = axStringRead(item, kAXRoleAttribute) else { throw attachmentChipScanFault() }
                if role == "AXSeparator" { continue }
                guard role == "AXMenuItem",
                      let id = axStringReadValue(axStringRead(item, "AXIdentifier")),
                      let title = axStringReadValue(axStringRead(item, kAXTitleAttribute)),
                      let desc = axStringReadValue(axStringRead(item, kAXDescriptionAttribute))
                else { throw attachmentChipScanFault() }
                if ImageInputSupport.isPasteMenuItem(identifier: id, title: title, description: desc) {
                    guard axBool(item, kAXEnabledAttribute) == true else { return nil }
                    candidates.append(item)
                    labels.append((id, title, desc, true))
                }
            }
            return InputAttachmentSendGuard.selectUniquePasteMenuIndex(candidates: labels).map { candidates[$0] }
        }

        guard try menus().isEmpty, active() else { throw attachmentChipScanFault() }
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            AXUIElementSetMessagingTimeout(composer, Float(ImageInputSupport.pasteMenuMessagingTimeoutSeconds))
            _ = AXUIElementPerformAction(composer, kAXShowMenuAction as CFString)
            finished.signal()
        }
        var waited = false
        var menuToClose: AXUIElement?
        defer {
            if !waited || menuToClose != nil {
                let until = Date().addingTimeInterval(0.3)
                InputAttachmentSendGuard.cleanupMenu(
                    registered: menuToClose, observe: { try? menus() }, owned: owned,
                    retry: { Thread.sleep(forTimeInterval: 0.025); return Date() < until },
                    cancel: { _ = axCancel($0) }
                )
            }
            if !waited { _ = finished.wait(timeout: .now() + ImageInputSupport.pasteMenuFinishWaitSeconds) }
        }
        while active() {
            let current = try menus()
            if current.isEmpty { Thread.sleep(forTimeInterval: 0.025); continue }
            guard current.count == 1, let menu = current.first, owned(menu) else { throw attachmentChipScanFault() }
            menuToClose = menu
            guard let item = try pasteItem(menu) else { throw attachmentChipScanFault() }
            let status = try InputAttachmentSendGuard.pressPaste(
                prepare: beforePress,
                validateItem: {
                    let latest = try menus()
                    return try latest.count == 1 && axSame(latest.first, menu) && owned(menu)
                        && axHasAncestor(item, matching: menu) && axSame(try pasteItem(menu), item)
                },
                active: active, commit: commit, validateTarget: validateTarget, press: { willPress(); return axPress(item) }
            )
            guard status == .success else { throw attachmentChipScanFault() }
            waited = true
            guard finished.wait(timeout: .now() + ImageInputSupport.pasteMenuFinishWaitSeconds) == .success
            else { throw attachmentChipScanFault() }
            menuToClose = nil
            return
        }
        throw attachmentChipScanFault()
    }

    private func attachmentChipScanFault() -> DriverError {
        DriverError(message: "Attachment chip scan incomplete", stage: .imageAttachFailed)
    }

    private func attachmentChipChildren(of element: AXUIElement) throws -> [AXUIElement] {
        let status = axAttrStatus(element, kAXChildrenAttribute, timeout: 0.5)
        switch status.error {
        case .noValue, .attributeUnsupported:
            guard ["AXButton", "AXUnknown"].contains(axString(element, kAXRoleAttribute)) else { throw attachmentChipScanFault() }
            return []
        case .success:
            guard let children = status.value as? [AXUIElement] else { throw attachmentChipScanFault() }
            return children
        default:
            throw attachmentChipScanFault()
        }
    }

    private func removeVerifiedChip(
        _ chip: AttachmentChipSnapshot,
        in roots: [AXUIElement],
        context: SubmitInputAttachmentContext,
        selectionGuard: SendSelectionGuard
    ) {
        guard let area = composerAttachmentScanTarget(from: context.composer),
              axSame(area.roots.first, roots.first),
              (context.pinnedComposerScroll == nil ? area.composerScroll == nil : axSame(context.pinnedComposerScroll, area.composerScroll)),
              (try? selectionGuard.validate()) != nil,
              let current = try? checkedAttachmentChips(in: roots, composerScroll: area.composerScroll, expectedComposer: context.composer),
              let target = current.first(where: { axSame($0.element, chip.element) }),
              target.help == chip.help, !target.help.isEmpty,
              current.filter({ $0.help == target.help }).count == 1 else {
            StderrLog.write("image_input rollback skipped reason=ownership")
            return
        }
        let element = target.element
        let names = axActionNames(element)
        let descriptions = names.map { axActionDescription(element, $0) }
        guard let rawAction = ImageInputSupport.findRemoveAttachmentAction(
            actionNames: names, descriptions: descriptions
        ) else {
            StderrLog.write("image_input rollback skipped reason=no_remove_action")
            return
        }
        guard (try? selectionGuard.validateUI()) != nil, !isScreenLocked() else {
            StderrLog.write("image_input rollback skipped reason=target_changed")
            return
        }
        let status = AXUIElementPerformAction(element, rawAction as CFString)
        if status != .success {
            StderrLog.write("image_input rollback failed reason=remove_action axErr=\(status.rawValue)")
        }
        Thread.sleep(forTimeInterval: 0.05)
    }

    func rollbackVerifiedAttachmentChips(
        in roots: [AXUIElement],
        context: SubmitInputAttachmentContext,
        selectionGuard: SendSelectionGuard,
        sendPressAttempted: Bool
    ) {
        guard !sendPressAttempted, !submitSendPressAttempted, !context.addedRecords.isEmpty else { return }
        guard roots.count == 1, (try? selectionGuard.validate()) != nil else {
            StderrLog.write("image_input rollback skipped reason=target_changed")
            return
        }
        var scanFailed = false
        InputAttachmentSendGuard.performVerifiedRollback(
            context: context,
            sendPressAttempted: false,
            scan: {
                guard let current = try? self.checkedAttachmentChips(in: roots, composerScroll: context.pinnedComposerScroll, expectedComposer: context.composer) else {
                    scanFailed = true
                    return nil
                }
                return current
            },
            remove: { chip in
                self.removeVerifiedChip(chip, in: roots, context: context, selectionGuard: selectionGuard)
            }
        )
        if scanFailed {
            StderrLog.write("image_input rollback skipped reason=scan")
        }
    }

    func bestEffortRemoveAddedChips(
        in roots: [AXUIElement],
        context: SubmitInputAttachmentContext,
        selectionGuard: SendSelectionGuard,
        sendPressAttempted: Bool
    ) {
        rollbackVerifiedAttachmentChips(
            in: roots, context: context, selectionGuard: selectionGuard, sendPressAttempted: sendPressAttempted
        )
    }
}