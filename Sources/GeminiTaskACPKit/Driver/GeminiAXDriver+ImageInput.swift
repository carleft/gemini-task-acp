import AppKit
import ApplicationServices
import Foundation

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

    static func pasteboardObjects(for attachment: PromptAttachment) -> [NSPasteboardWriting] {
        [NSURL(fileURLWithPath: attachment.fileURL.path)]
    }

    static func shouldSkipSubtree(role: String) -> Bool {
        role == "AXMenu" || role == "AXMenuItem" || role == "AXMenuBar" || role == "AXRow" || role == "AXOutline"
    }
}

extension LiveGeminiAXDriver {
    func attachImages(
        app: NSRunningApplication,
        application: AXUIElement,
        attachments: [PromptAttachment]
    ) throws {
        guard !attachments.isEmpty else { return }
        let started = CFAbsoluteTimeGetCurrent()
        try preservingFocus("attachImages", settleMs: 40) {
            try attachImagesImpl(app: app, application: application, attachments: attachments)
        }
        let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - started) * 1000).rounded())
        StderrLog.write("image_input attached count=\(attachments.count) elapsedMs=\(elapsedMs)")
    }

    private func attachImagesImpl(
        app: NSRunningApplication,
        application: AXUIElement,
        attachments: [PromptAttachment]
    ) throws {
        ImageExportSupport.clipboardLock.lock()
        defer { ImageExportSupport.clipboardLock.unlock() }
        let pasteboard = NSPasteboard.general
        let snapshot = ImageExportSupport.snapshotPasteboard(pasteboard)
        let snapshotChangeCount = pasteboard.changeCount
        var lastExpectedChangeCount: Int?
        var foreignClipboardMutation = false
        defer {
            if !foreignClipboardMutation,
               ImageExportSupport.shouldRestorePasteboard(
                   snapshot: snapshot,
                   mutatedByCopyChangeCount: lastExpectedChangeCount,
                   currentChangeCount: pasteboard.changeCount
               ) {
                ImageExportSupport.restorePasteboard(pasteboard, snapshot: snapshot)
            }
        }

        var baselineAtStart = 0
        var addedChipCount = 0
        var lastRoots: [AXUIElement] = []

        do {
            for (index, attachment) in attachments.enumerated() {
                guard let (_, window) = cachedWindow(for: app) else {
                    throw DriverError(message: "Gemini main window not found while attaching images", kind: .noMainWindow)
                }
                guard let composer = cachedComposer(in: window) else {
                    throw DriverError(message: "Task input box not found while attaching images", stage: .composerNotFound)
                }
                let roots = composerAttachmentRoots(from: composer)
                lastRoots = roots
                let baselineChips = countAttachmentChips(in: roots)
                if index == 0 {
                    baselineAtStart = baselineChips
                }

                let expectedBefore = lastExpectedChangeCount ?? snapshotChangeCount
                if pasteboard.changeCount != expectedBefore {
                    foreignClipboardMutation = true
                    throw DriverError(
                        message: "Clipboard was modified by another app; aborted image paste to avoid overwriting it",
                        stage: .imageAttachFailed
                    )
                }
                pasteboard.clearContents()
                let afterClearCount = pasteboard.changeCount
                let objects = ImageInputSupport.pasteboardObjects(for: attachment)
                let wrote = pasteboard.writeObjects(objects)
                if wrote {
                    lastExpectedChangeCount = pasteboard.changeCount
                } else {
                    if pasteboard.changeCount == afterClearCount {
                        ImageExportSupport.restorePasteboard(pasteboard, snapshot: snapshot)
                    }
                    foreignClipboardMutation = true
                    throw DriverError(message: "Failed to write image file URL to clipboard", stage: .imageAttachFailed)
                }

                try pasteViaComposerContextMenu(application: application, composer: composer)

                let appeared = waitForNewAttachmentChip(
                    roots: roots,
                    baselineCount: baselineChips,
                    chipTimeout: ImageInputSupport.chipAppearTimeoutSeconds,
                    settleTimeout: ImageInputSupport.uploadSettleTimeoutSeconds
                )
                guard appeared else {
                    throw DriverError(
                        message: "No attachment chip detected after pasting image (\(index + 1)/\(attachments.count))",
                        stage: .imageAttachFailed
                    )
                }
                addedChipCount += 1
            }

            if !lastRoots.isEmpty {
                let settled = waitUntil(ImageInputSupport.uploadSettleTimeoutSeconds, intervalUs: 50_000) {
                    !self.hasBusyIndicator(in: lastRoots)
                }
                guard settled else {
                    throw DriverError(
                        message: "Image attachment upload indicator did not disappear within the timeout",
                        stage: .imageAttachFailed
                    )
                }
            }
        } catch {
            if addedChipCount > 0, !lastRoots.isEmpty {
                bestEffortRemoveAddedChips(in: lastRoots, baselineAtStart: baselineAtStart, count: addedChipCount)
            }
            throw error
        }
    }

    /// Prefer composer's direct container (`hop 2`) before `hop 3` so unrelated timeline nodes are never scanned.
    func composerAttachmentRoots(from composer: AXUIElement) -> [AXUIElement] {
        var current: AXUIElement? = composer
        var hop2: AXUIElement?
        var hop3: AXUIElement?
        for hop in 1...3 {
            guard let parent = current.flatMap(axParent) else { break }
            let role = axString(parent, kAXRoleAttribute)
            if role == "AXWindow" || role == "AXSplitGroup" { break }
            if hop == 2 { hop2 = parent }
            if hop == 3 { hop3 = parent }
            current = parent
        }
        if let hop2 { return [hop2] }
        if let hop3 { return [hop3] }
        return [composer]
    }

    private func pasteViaComposerContextMenu(application: AXUIElement, composer: AXUIElement) throws {
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            AXUIElementSetMessagingTimeout(composer, Float(ImageInputSupport.pasteMenuMessagingTimeoutSeconds))
            _ = AXUIElementPerformAction(composer, kAXShowMenuAction as CFString)
            finished.signal()
        }

        var foundMenu: AXUIElement?
        var foundPasteItem: AXUIElement?
        let appeared = waitUntil(ImageInputSupport.pasteMenuTimeoutSeconds, intervalUs: 25_000) {
            var menus: [AXUIElement] = []
            self.collectQuickMenus(application, depth: 0, into: &menus)
            for menu in menus {
                var items: [AXUIElement] = []
                self.collectQuickItems(menu, depth: 0, into: &items)
                if let match = items.first(where: { item in
                    ImageInputSupport.isPasteMenuItem(
                        identifier: self.quickString(item, "AXIdentifier"),
                        title: self.quickString(item, kAXTitleAttribute),
                        description: self.quickString(item, kAXDescriptionAttribute)
                    )
                }) {
                    foundMenu = menu
                    foundPasteItem = match
                    return true
                }
                if foundMenu == nil {
                    foundMenu = menu
                }
            }
            return false
        }

        let finishWait = ImageInputSupport.pasteMenuFinishWaitSeconds
        guard appeared, let menu = foundMenu else {
            _ = finished.wait(timeout: .now() + finishWait)
            throw DriverError(message: "Input box context menu did not appear; cannot paste image", stage: .imageAttachFailed)
        }
        guard let pasteItem = foundPasteItem else {
            _ = axCancel(menu)
            _ = finished.wait(timeout: .now() + finishWait)
            throw DriverError(message: "Paste menu item not found in input box context menu", stage: .imageAttachFailed)
        }
        if axBool(pasteItem, kAXEnabledAttribute) == false {
            _ = axCancel(menu)
            _ = finished.wait(timeout: .now() + finishWait)
            throw DriverError(message: "Paste menu item in input box context menu is disabled", stage: .imageAttachFailed)
        }
        let pressStatus = axPress(pasteItem)
        if pressStatus != .success {
            _ = axCancel(menu)
        }
        guard finished.wait(timeout: .now() + finishWait) == .success else {
            _ = axCancel(menu)
            throw DriverError(message: "Input box context menu did not close within the timeout", stage: .imageAttachFailed)
        }
        guard pressStatus == .success else {
            throw DriverError(message: "Failed to press Paste menu item in input box context menu", stage: .imageAttachFailed)
        }
    }

    private func waitForNewAttachmentChip(
        roots: [AXUIElement],
        baselineCount: Int,
        chipTimeout: TimeInterval,
        settleTimeout: TimeInterval
    ) -> Bool {
        let chipDeadline = Date().addingTimeInterval(chipTimeout)
        var sawBusy = false
        while Date() < chipDeadline {
            if countAttachmentChips(in: roots) > baselineCount {
                return true
            }
            if hasBusyIndicator(in: roots) {
                sawBusy = true
                break
            }
            Thread.sleep(forTimeInterval: ImageInputSupport.pollIntervalSeconds)
        }
        if sawBusy {
            let settleDeadline = Date().addingTimeInterval(settleTimeout)
            while Date() < settleDeadline {
                if countAttachmentChips(in: roots) > baselineCount {
                    return true
                }
                Thread.sleep(forTimeInterval: ImageInputSupport.pollIntervalSeconds)
            }
        }
        return countAttachmentChips(in: roots) > baselineCount
    }

    func collectAttachmentChips(in roots: [AXUIElement]) -> [AXUIElement] {
        var chips: [AXUIElement] = []
        for root in roots {
            walkAttachmentChips(root, depth: 0, maxDepth: 10, into: &chips)
        }
        return chips
    }

    func countAttachmentChips(in roots: [AXUIElement]) -> Int {
        collectAttachmentChips(in: roots).count
    }

    private func walkAttachmentChips(_ element: AXUIElement, depth: Int, maxDepth: Int, into output: inout [AXUIElement]) {
        if depth > maxDepth { return }
        let role = axString(element, kAXRoleAttribute)
        if ImageInputSupport.shouldSkipSubtree(role: role) { return }
        if role == "AXButton" {
            let description = axString(element, kAXDescriptionAttribute)
            let names = axActionNames(element)
            let descriptions = names.map { axActionDescription(element, $0) }
            if ImageInputSupport.isAttachmentChip(
                role: role,
                description: description,
                actionNames: names,
                actionDescriptions: descriptions
            ) {
                output.append(element)
                return
            }
        }
        for child in axChildren(element) {
            walkAttachmentChips(child, depth: depth + 1, maxDepth: maxDepth, into: &output)
        }
    }

    func hasBusyIndicator(in roots: [AXUIElement]) -> Bool {
        for root in roots {
            if findBusyIndicator(root, depth: 0, maxDepth: 10) {
                return true
            }
        }
        return false
    }

    private func findBusyIndicator(_ element: AXUIElement, depth: Int, maxDepth: Int) -> Bool {
        if depth > maxDepth { return false }
        let role = axString(element, kAXRoleAttribute)
        if ImageInputSupport.shouldSkipSubtree(role: role) { return false }
        if ImageInputSupport.isBusyIndicator(role: role) { return true }
        for child in axChildren(element) {
            if findBusyIndicator(child, depth: depth + 1, maxDepth: maxDepth) {
                return true
            }
        }
        return false
    }

    private func quickString(_ element: AXUIElement, _ name: String) -> String {
        AXUIElementSetMessagingTimeout(element, 0.3)
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return "" }
        return value as? String ?? ""
    }

    private func collectQuickMenus(_ element: AXUIElement, depth: Int, into menus: inout [AXUIElement]) {
        if depth > 10 { return }
        let role = quickString(element, kAXRoleAttribute)
        if role == "AXMenu" {
            menus.append(element)
            return
        }
        if role == "AXMenuBar" || role == "AXRow" || role == "AXOutline" { return }
        for child in axChildren(element) {
            collectQuickMenus(child, depth: depth + 1, into: &menus)
        }
    }

    private func collectQuickItems(_ element: AXUIElement, depth: Int, into items: inout [AXUIElement]) {
        if depth > 6 { return }
        if quickString(element, kAXRoleAttribute) == "AXMenuItem" {
            items.append(element)
        }
        for child in axChildren(element) {
            collectQuickItems(child, depth: depth + 1, into: &items)
        }
    }

    func bestEffortRemoveAddedChips(in roots: [AXUIElement], baselineAtStart: Int, count: Int) {
        let chips = collectAttachmentChips(in: roots)
        guard chips.count > baselineAtStart else { return }
        let removeCount = min(count, chips.count - baselineAtStart)
        for chip in chips.suffix(removeCount).reversed() {
            let names = axActionNames(chip)
            let descriptions = names.map { axActionDescription(chip, $0) }
            guard let rawAction = ImageInputSupport.findRemoveAttachmentAction(actionNames: names, descriptions: descriptions) else {
                continue
            }
            _ = AXUIElementPerformAction(chip, rawAction as CFString)
            Thread.sleep(forTimeInterval: 0.05)
        }
    }
}