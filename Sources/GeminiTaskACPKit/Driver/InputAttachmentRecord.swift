import ApplicationServices
import Foundation

/// One composer attachment chip; identity is the retained `AXUIElement` (`CFEqual`), not AX text.
struct AttachmentChipSnapshot: Equatable {
    var element: AXUIElement
    var help: String
    var description: String

    static func == (lhs: AttachmentChipSnapshot, rhs: AttachmentChipSnapshot) -> Bool {
        axSame(lhs.element, rhs.element)
    }
}

/// One pasted attachment with the chip element observed at paste time.
struct InputAttachmentPasteRecord: Equatable {
    var attachment: PromptAttachment
    var chip: AttachmentChipSnapshot
}

/// Per-submit record from first input-area capture through Send verification.
struct SubmitInputAttachmentContext: Equatable {
    var requestedCount: Int
    var textOnly: Bool
    /// Empty when capture succeeded; send requires zero pre-existing chips for text-only and image submits.
    var baselineChips: [AttachmentChipSnapshot]
    var addedRecords: [InputAttachmentPasteRecord]
    var rootsHopLevel: Int
    var composer: AXUIElement
    var postAttachClipboardChangeCount: Int?
    var pinnedRoots: [AXUIElement] = []
    var pinnedComposerScroll: AXUIElement? = nil

    var expectedChipCount: Int {
        addedRecords.count
    }

    static func == (lhs: SubmitInputAttachmentContext, rhs: SubmitInputAttachmentContext) -> Bool {
        lhs.requestedCount == rhs.requestedCount
            && lhs.textOnly == rhs.textOnly
            && lhs.baselineChips == rhs.baselineChips
            && lhs.addedRecords == rhs.addedRecords
            && lhs.rootsHopLevel == rhs.rootsHopLevel
            && axSame(lhs.composer, rhs.composer)
            && lhs.postAttachClipboardChangeCount == rhs.postAttachClipboardChangeCount
    }
}

enum InputAttachmentSendGuard {
    enum Failure: Equatable, Sendable {
        case foreignClipboard
        case uploadBusy
        case unexpectedPreexistingChip
        case missingRequestedChip
        case extraChip
        case orderMismatch
        case filenameEvidenceMissing
        case composerChanged
        case attachmentScanIncomplete
    }

    static func canonicalPasteboardFileURL(for attachment: PromptAttachment) -> URL {
        attachment.fileURL.standardizedFileURL
    }

    /// Strict filename/path equality only; never substring/`contains` matching.
    static func attachmentFilenameEvidence(help: String, description: String, attachment: PromptAttachment) -> Bool {
        let canonical = canonicalPasteboardFileURL(for: attachment)
        let path = canonical.path
        let fileName = canonical.lastPathComponent
        if !attachment.isTemporary {
            return help == path
        }
        return help == path || help == fileName
    }

    static func pressPaste(
        prepare: () throws -> Void, validateItem: () throws -> Bool,
        active: () -> Bool, commit: () -> Bool, validateTarget: () throws -> Bool, press: () -> AXError
    ) throws -> AXError {
        try prepare()
        guard try validateItem(), active(), commit(), try validateTarget(), active() else { return .cannotComplete }
        return press()
    }

    static func selectUniquePasteMenuIndex(
        candidates: [(identifier: String, title: String, description: String, enabled: Bool)]
    ) -> Int? {
        let pasteIndexes = candidates.indices.filter { index in
            let row = candidates[index]
            return ImageInputSupport.isPasteMenuItem(
                identifier: row.identifier,
                title: row.title,
                description: row.description
            )
        }
        guard pasteIndexes.count == 1, candidates[pasteIndexes[0]].enabled else { return nil }
        return pasteIndexes[0]
    }

    static func consumed(_ context: SubmitInputAttachmentContext, scan: ComposerAttachmentScanResult) -> Bool {
        context.requestedCount > 0 && context.addedRecords.count == context.requestedCount
            && !scan.hasBusy && scan.chips.isEmpty
    }

    static func cleanupMenu(
        registered: AXUIElement?, observe: () -> [AXUIElement]?, owned: (AXUIElement) -> Bool,
        retry: () -> Bool, cancel: (AXUIElement) -> Void
    ) {
        repeat {
            guard let menus = observe(), menus.count <= 1 else { return }
            if let menu = menus.first {
                if (registered == nil || axSame(registered, menu)) && owned(menu) { cancel(menu) }
                return
            }
        } while retry()
    }

    static func containsChip(_ element: AXUIElement, in list: [AttachmentChipSnapshot]) -> Bool {
        list.contains { axSame($0.element, element) }
    }

    static func identifySingleNewChip(
        before: [AttachmentChipSnapshot],
        after: [AttachmentChipSnapshot],
        attachment: PromptAttachment
    ) -> InputAttachmentPasteRecord? {
        guard after.count == before.count + 1, after.starts(with: before) else { return nil }
        let fresh = after.filter { chip in
            !containsChip(chip.element, in: before)
        }
        guard fresh.count == 1, let chip = fresh.first else { return nil }
        guard attachmentFilenameEvidence(help: chip.help, description: chip.description, attachment: attachment) else {
            return nil
        }
        return InputAttachmentPasteRecord(attachment: attachment, chip: chip)
    }

    static func validateForSend(
        context: SubmitInputAttachmentContext,
        currentChips: [AttachmentChipSnapshot],
        hasBusy: Bool,
        clipboardChangeCount: Int?,
        composer: AXUIElement
    ) -> Failure? {
        if !axSame(context.composer, composer) {
            return .composerChanged
        }
        if !context.baselineChips.isEmpty {
            return .unexpectedPreexistingChip
        }
        if let expectedClipboard = context.postAttachClipboardChangeCount,
           clipboardChangeCount != expectedClipboard {
            return .foreignClipboard
        }
        if hasBusy { return .uploadBusy }

        guard context.requestedCount == context.addedRecords.count else { return .missingRequestedChip }
        if context.textOnly {
            return currentChips.isEmpty ? nil : .unexpectedPreexistingChip
        }

        if currentChips.count != context.expectedChipCount {
            return currentChips.count > context.expectedChipCount ? .extraChip : .missingRequestedChip
        }
        for (chip, record) in zip(currentChips, context.addedRecords) {
            if !axSame(chip.element, record.chip.element) {
                return containsChip(record.chip.element, in: currentChips) ? .orderMismatch : .missingRequestedChip
            }
            if !attachmentFilenameEvidence(help: chip.help, description: chip.description, attachment: record.attachment) {
                return .filenameEvidenceMissing
            }
        }
        return nil
    }

    static func registerFirstChangeIfPending(
        pendingPaste: inout Bool,
        before: [AttachmentChipSnapshot],
        current: [AttachmentChipSnapshot],
        attachment: PromptAttachment,
        context: inout SubmitInputAttachmentContext
    ) -> Bool {
        guard pendingPaste, current != before else { return true }
        // The first observed change is final evidence. Never re-claim a later replacement.
        pendingPaste = false
        guard let record = identifySingleNewChip(
            before: before, after: current, attachment: attachment
        ) else {
            return false
        }
        context.addedRecords.append(record)
        return true
    }

    static func performVerifiedRollback(
        context: SubmitInputAttachmentContext,
        sendPressAttempted: Bool,
        scan: () -> [AttachmentChipSnapshot]?,
        remove: (AttachmentChipSnapshot) -> Void
    ) {
        guard !sendPressAttempted, !context.addedRecords.isEmpty,
              let current = scan() else { return }
        let targets = rollbackChipElements(
            context: context, currentChips: current, sendPressAttempted: sendPressAttempted
        )
        for record in context.addedRecords.reversed() {
            guard targets.contains(where: { axSame($0, record.chip.element) }) else { continue }
            remove(record.chip)
        }
    }

    static func rollbackChipElements(
        context: SubmitInputAttachmentContext,
        currentChips: [AttachmentChipSnapshot],
        sendPressAttempted: Bool
    ) -> [AXUIElement] {
        guard !sendPressAttempted else { return [] }
        var removable: [AXUIElement] = []
        for record in context.addedRecords.reversed() {
            guard currentChips.contains(where: { axSame($0.element, record.chip.element) }) else {
                continue
            }
            removable.append(record.chip.element)
        }
        return removable
    }
}