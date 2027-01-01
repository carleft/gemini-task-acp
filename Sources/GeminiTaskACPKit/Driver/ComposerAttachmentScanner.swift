import ApplicationServices
import Foundation

/// One traversal supplies both identity and upload state. A failed read invalidates the entire scan.
struct ComposerAttachmentScanner {
    var read: (AXUIElement, String) -> AXStringRead = axStringRead
    var actions: (AXUIElement) throws -> ([String], [String]) = { element in
        var actions: CFArray?
        guard AXUIElementCopyActionNames(element, &actions) == .success,
              let names = actions as? [String] else { throw DriverError(message: "Attachment action scan incomplete", stage: .imageAttachFailed) }
        let descriptions = try names.map { action -> String in
            var value: CFString?
            let error = AXUIElementCopyActionDescription(element, action as CFString, &value)
            guard error == .success || error == .noValue || error == .attributeUnsupported else {
                throw DriverError(message: "Attachment action scan incomplete", stage: .imageAttachFailed)
            }
            return (value as String?) ?? ""
        }
        return (names, descriptions)
    }
    let children: (AXUIElement) throws -> [AXUIElement]
    /// Exact hop-2 composer container `AXScrollArea` in New Task mode (`hopLevel == 3`).
    /// Only matched at `depth == 1` so nested attachment-strip scroll areas remain strictly fail-closed.
    var composerContainerScroll: AXUIElement? = nil
    /// Expected composer `AXTextArea` element; when `composerContainerScroll` is pinned,
    /// the downward walk must visit both the container scroll area (exactly once) and this composer.
    var expectedComposer: AXUIElement? = nil

    private func attachmentChipScanFault() -> DriverError {
        DriverError(message: "Attachment chip scan incomplete", stage: .imageAttachFailed)
    }

    func scan(_ roots: [AXUIElement]) throws -> ComposerAttachmentScanResult {
        guard roots.count == 1 else { throw attachmentChipScanFault() }
        var chips: [AttachmentChipSnapshot] = []
        var busy = false
        var sawContainerScroll = false
        var sawExpectedComposer = false
        try walkAttachmentChips(
            roots[0],
            depth: 0,
            maxDepth: 10,
            into: &chips,
            busy: &busy,
            insidePinnedContainer: false,
            sawContainerScroll: &sawContainerScroll,
            sawExpectedComposer: &sawExpectedComposer
        )
        if composerContainerScroll != nil {
            guard sawContainerScroll else { throw attachmentChipScanFault() }
        }
        if expectedComposer != nil {
            guard sawExpectedComposer else { throw attachmentChipScanFault() }
        }
        return ComposerAttachmentScanResult(chips: chips, hasBusy: busy)
    }

    private func walkAttachmentChips(
        _ element: AXUIElement,
        depth: Int,
        maxDepth: Int,
        into output: inout [AttachmentChipSnapshot],
        busy: inout Bool,
        inScroll: Bool = false,
        insidePinnedContainer: Bool = false,
        sawContainerScroll: inout Bool,
        sawExpectedComposer: inout Bool
    ) throws {
        guard depth <= maxDepth else { throw attachmentChipScanFault() }
        guard case let .ok(role) = read(element, kAXRoleAttribute), !role.isEmpty
        else { throw attachmentChipScanFault() }
        if ImageInputSupport.shouldSkipSubtree(role: role) {
            if inScroll { throw attachmentChipScanFault() }
            return
        }
        if ImageInputSupport.isBusyIndicator(role: role) {
            busy = true
            return
        }
        if role == "AXButton" {
            let descriptionRead = read(element, kAXDescriptionAttribute)
            switch descriptionRead {
            case .fault:
                throw attachmentChipScanFault()
            case .missing, .ok:
                break
            }
            let description = axStringReadValue(descriptionRead) ?? ""
            let helpRead = read(element, kAXHelpAttribute)
            switch helpRead {
            case .fault:
                throw attachmentChipScanFault()
            case .missing, .ok:
                break
            }
            let help = axStringReadValue(helpRead) ?? ""
            if GeminiUICatalog.isRemoveFolder(help: help, description: description)
                || ["remove", "移除"].contains(description.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) {
                throw attachmentChipScanFault()
            }
            let (names, descriptions) = try actions(element)
            if ImageInputSupport.isAttachmentChip(
                role: role,
                description: description,
                actionNames: names,
                actionDescriptions: descriptions
            ) {
                output.append(AttachmentChipSnapshot(element: element, help: help, description: description))
                for child in try children(element) {
                    try walkAttachmentChips(
                        child,
                        depth: depth + 1,
                        maxDepth: maxDepth,
                        into: &output,
                        busy: &busy,
                        inScroll: true,
                        insidePinnedContainer: insidePinnedContainer,
                        sawContainerScroll: &sawContainerScroll,
                        sawExpectedComposer: &sawExpectedComposer
                    )
                }
                return
            }
            // The hosting view also contains Send and ordinary controls outside the strip.
            guard !inScroll else { throw attachmentChipScanFault() }
            return
        }
        if role == "AXTextArea" {
            if let expectedComposer, CFEqual(element, expectedComposer) {
                if composerContainerScroll == nil || insidePinnedContainer {
                    sawExpectedComposer = true
                }
            }
            return
        }
        if role == "AXScrollBar" { return }
        if inScroll && !["AXGroup", "AXScrollArea", "AXHostingView"].contains(role) {
            throw attachmentChipScanFault()
        }
        if !inScroll && ["AXStaticText", "AXImage", "AXTextField", "AXPopUpButton"].contains(role) { return }
        let children = try children(element)
        let isComposerContainerScroll = role == "AXScrollArea"
            && !inScroll
            && depth == 1
            && composerContainerScroll.map { CFEqual(element, $0) } == true
        if isComposerContainerScroll {
            if sawContainerScroll { throw attachmentChipScanFault() }
            sawContainerScroll = true
        }
        if role == "AXScrollArea", !inScroll, !isComposerContainerScroll {
            // The message timeline shares the hosting view with the composer.
            // Filter inert AXScrollBar siblings (throwing on role faults) before matching
            // the documented content column and turn rows (directly or inside one AXGroup).
            var nonBarChildren: [AXUIElement] = []
            nonBarChildren.reserveCapacity(children.count)
            for child in children {
                let roleRead = read(child, kAXRoleAttribute)
                if roleRead == .fault { throw attachmentChipScanFault() }
                if roleRead == .ok("AXScrollBar") { continue }
                nonBarChildren.append(child)
            }
            let timelineChildren: [AXUIElement]
            if nonBarChildren.count == 1, read(nonBarChildren[0], kAXRoleAttribute) == .ok("AXGroup") {
                guard depth + 1 <= maxDepth else { throw attachmentChipScanFault() }
                var innerChildren: [AXUIElement] = []
                for child in try self.children(nonBarChildren[0]) {
                    let roleRead = read(child, kAXRoleAttribute)
                    if roleRead == .fault { throw attachmentChipScanFault() }
                    if roleRead == .ok("AXScrollBar") { continue }
                    innerChildren.append(child)
                }
                timelineChildren = innerChildren
            } else {
                timelineChildren = nonBarChildren
            }
            if isDocumentedMessageTimeline(timelineChildren) { return }
        }
        let nextInsidePinned = insidePinnedContainer || isComposerContainerScroll
        let nextInScroll = inScroll || (role == "AXScrollArea" && !isComposerContainerScroll)
        for child in children {
            try walkAttachmentChips(
                child,
                depth: depth + 1,
                maxDepth: maxDepth,
                into: &output,
                busy: &busy,
                inScroll: nextInScroll,
                insidePinnedContainer: nextInsidePinned,
                sawContainerScroll: &sawContainerScroll,
                sawExpectedComposer: &sawExpectedComposer
            )
        }
    }

    private func isDocumentedMessageTimeline(_ items: [AXUIElement]) -> Bool {
        var columns = 0
        var rows = 0
        for child in items {
            let roleRead = read(child, kAXRoleAttribute)
            if roleRead == .ok("AXColumn"),
               read(child, "AXIdentifier") == .ok("content") {
                columns += 1
            } else if roleRead == .ok("AXRow") {
                let subroleRead = read(child, kAXSubroleAttribute)
                if subroleRead == .ok("AXTableRow") || subroleRead == .missing {
                    rows += 1
                }
            }
        }
        return columns == 1 && rows + columns == items.count
    }

}
