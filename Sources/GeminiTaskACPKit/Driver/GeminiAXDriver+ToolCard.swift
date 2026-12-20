import AppKit
import ApplicationServices
import Darwin
import Foundation

extension LiveGeminiAXDriver {
    struct ToolCard {
        var request: ApprovalRequest
        var allow: AXUIElement?
        var deny: AXUIElement?
        var anchor: AXUIElement
    }

    func resolveToolImpl(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> Bool {
        preservingFocus("resolveToolImpl", settleMs: 40) {
            guard let app = GeminiAX.runningApplication() else { return false }
            guard let (application, window) = cachedWindow(for: app) else { return false }
            if let chatUUID, !activeChatMatchesForExport(chatUUID, in: window) { return false }
            let sidebar = cachedSidebarContainer(in: window)
            let content = cachedContentContainer(in: window)
            let skip = [content, sidebar].compactMap { $0 }
            var found: [ToolCard] = []
            if let sheet = axFind(window, maxDepth: 4, where: { axString($0, kAXRoleAttribute) == "AXSheet" }) {
                collectCards(sheet, depth: 0, skip: skip, expected: expected, into: &found)
            }
            if found.isEmpty {
                collectCards(content, depth: 0, skip: skip, expected: expected, into: &found)
                collectWindowOverlayCards(
                    window,
                    content: content,
                    sidebar: sidebar,
                    skip: skip,
                    expected: expected,
                    into: &found
                )
            }
            guard let card = selectToolCard(from: found, expected: expected) else { return false }
            let button = allow ? card.allow : card.deny
            guard let button else { return false }
            guard axPress(button) == .success else { return false }
            pressDecisionSheet(application: application, allow: allow, expected: expected)
            return true
        }
    }

    /// A folder Allow can open a second AXSheet. Apply the same decision when that sheet shows up.
    func pressDecisionSheet(application: AXUIElement, allow: Bool, expected: ApprovalRequest? = nil) {
        preservingFocus("pressDecisionSheet", settleMs: 40) {
            pressDecisionSheetImpl(application: application, allow: allow, expected: expected)
        }
    }

    private func pressDecisionSheetImpl(application: AXUIElement, allow: Bool, expected: ApprovalRequest?) {
        let deadline = Date().addingTimeInterval(1.0)
        var quiet = 0
        while Date() < deadline && quiet < 8 {
            guard let window = GeminiAX.mainWindow(in: application),
                  let sheet = axFind(window, maxDepth: 5, where: { axString($0, kAXRoleAttribute) == "AXSheet" }) else {
                quiet += 1
                usleep(50_000)
                continue
            }
            guard let button = axFind(sheet, maxDepth: 6, where: { element in
                buttonMatchesAllowDeny(element, allow: allow, expected: expected)
            }) else { return }
            _ = axPress(button)
            return
        }
    }

    func findSheetToolCard(in window: AXUIElement, expected: ApprovalRequest? = nil) -> ToolCard? {
        guard let sheet = axFind(window, maxDepth: 4, where: { axString($0, kAXRoleAttribute) == "AXSheet" }) else {
            return nil
        }
        let skip = overlaySkipElements(in: window)
        var found: [ToolCard] = []
        collectCards(sheet, depth: 0, skip: skip, expected: expected, into: &found)
        return selectToolCard(from: found, expected: expected)
    }

    func findToolCard(inRows rows: [AXUIElement], expected: ApprovalRequest? = nil) -> ToolCard? {
        guard !rows.isEmpty else { return nil }
        var found: [ToolCard] = []
        for row in rows {
            collectCards(row, depth: 0, skip: [], expected: expected, into: &found)
        }
        return selectToolCard(from: found, expected: expected)
    }

    func findToolCard(in window: AXUIElement, expected: ApprovalRequest? = nil) -> ToolCard? {
        let content = cachedContentContainer(in: window)
        let sidebar = cachedSidebarContainer(in: window)
        let skip = overlaySkipElements(in: window)
        var found: [ToolCard] = []
        collectCards(content, depth: 0, skip: skip, expected: expected, into: &found)
        if !axSame(content, window) {
            collectWindowOverlayCards(
                window,
                content: content,
                sidebar: sidebar,
                skip: skip,
                expected: expected,
                into: &found
            )
        }
        return selectToolCard(from: found, expected: expected)
    }

    private func overlaySkipElements(in window: AXUIElement) -> [AXUIElement] {
        let content = cachedContentContainer(in: window)
        let sidebar = cachedSidebarContainer(in: window)
        return [content, sidebar].compactMap { $0 }
    }

    /// Window-level overlays outside the content pane, excluding the sidebar outline.
    private func collectWindowOverlayCards(
        _ window: AXUIElement,
        content: AXUIElement,
        sidebar: AXUIElement?,
        skip: [AXUIElement],
        expected: ApprovalRequest?,
        into found: inout [ToolCard]
    ) {
        for child in axChildren(window) {
            if skip.contains(where: { axSame(child, $0) }) { continue }
            let role = axString(child, kAXRoleAttribute)
            if role == "AXOutline" || role == "AXMenu" || role == "AXMenuBar" { continue }
            if let sidebar, axSame(child, sidebar) { continue }
            if role == "AXDialog" || role == "AXPopover" || role == "AXSheet" || role == "AXGroup" {
                collectCards(child, depth: 0, skip: skip, expected: expected, into: &found)
            }
        }
    }

    func collectCards(
        _ element: AXUIElement,
        depth: Int,
        skip: [AXUIElement] = [],
        expected: ApprovalRequest? = nil,
        into found: inout [ToolCard]
    ) {
        if depth > 24 { return }
        for skipped in skip where axSame(element, skipped) { return }
        let role = axString(element, kAXRoleAttribute)
        if role == "AXOutline" || role == "AXMenu" || role == "AXMenuBar" { return }
        var nested = false
        for child in axChildren(element) {
            let before = found.count
            collectCards(child, depth: depth + 1, skip: skip, expected: expected, into: &found)
            if found.count > before { nested = true }
        }
        if nested { return }
        guard let card = card(from: element, expected: expected) else { return }
        found.append(card)
    }

    func card(from element: AXUIElement, expected: ApprovalRequest? = nil) -> ToolCard? {
        let role = axString(element, kAXRoleAttribute)
        guard role == "AXGroup" || role == "AXSheet" || role == "AXDialog" || role == "AXPopover" else {
            return nil
        }
        var buttons: [AXUIElement] = []
        axFindAll(element, maxDepth: 6, where: { axString($0, kAXRoleAttribute) == "AXButton" }, into: &buttons)
        var allow: AXUIElement?
        var deny: AXUIElement?
        for button in buttons {
            if buttonMatchesAllowDeny(button, allow: true, expected: expected) {
                allow = button
            } else if buttonMatchesAllowDeny(button, allow: false, expected: expected) {
                deny = button
            }
        }
        guard allow != nil, deny != nil else { return nil }
        let text = approvalText(element, depth: 0)
        let request = ToolConfirmation.parseApproval(text) ?? overlayConsentRequest(text)
        guard let request else { return nil }
        return ToolCard(request: request, allow: allow, deny: deny, anchor: element)
    }

    private func buttonMatchesAllowDeny(
        _ button: AXUIElement,
        allow: Bool,
        expected: ApprovalRequest?
    ) -> Bool {
        let identifier = axString(button, "AXIdentifier")
        let title = axString(button, kAXTitleAttribute)
        let description = axString(button, kAXDescriptionAttribute)
        let help = axString(button, "AXHelp")
        let strippedTitle = GeminiUICatalog.stripButtonShortcut(title)
        let strippedDescription = GeminiUICatalog.stripButtonShortcut(description)
        let strippedHelp = GeminiUICatalog.stripButtonShortcut(help)
        if allow, let label = expected?.allowLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            if strippedTitle == label || strippedDescription == label || strippedHelp == label {
                return true
            }
        }
        if !allow, let label = expected?.denyLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            if strippedTitle == label || strippedDescription == label || strippedHelp == label {
                return true
            }
        }
        return allow
            ? ToolConfirmation.isAllow(id: identifier, title: title, description: description)
            : ToolConfirmation.isDeny(id: identifier, title: title, description: description)
    }

    private func selectToolCard(from found: [ToolCard], expected: ApprovalRequest?) -> ToolCard? {
        guard !found.isEmpty else { return nil }
        let candidates: [ToolCard]
        if let expected {
            let matches = found.filter { requestMatchesExpected($0.request, expected: expected) }
            if matches.isEmpty { return nil }
            candidates = matches
        } else {
            candidates = found
        }
        return candidates.max { lhs, rhs in
            (axPositionY(lhs.anchor) ?? 0) < (axPositionY(rhs.anchor) ?? 0)
        }
    }

    private func requestMatchesExpected(_ request: ApprovalRequest, expected: ApprovalRequest) -> Bool {
        let expectedTitle = expected.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let requestTitle = request.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !expectedTitle.isEmpty, requestTitle.contains(expectedTitle) || expectedTitle.contains(requestTitle) {
            return true
        }
        let target = expected.target.trimmingCharacters(in: .whitespacesAndNewlines)
        if !target.isEmpty {
            if request.target == target || request.target.contains(target) || target.contains(request.target) {
                return true
            }
            let base = (target as NSString).lastPathComponent
            if !base.isEmpty, request.target.contains(base) || request.title.contains(base) {
                return true
            }
        }
        if expected.kind == "folder", ToolConfirmation.isFolderPrompt(request.title) {
            return true
        }
        if expected.kind == "command" || expected.kind == "execute",
           request.kind == "execute" || request.kind == "command" {
            return true
        }
        return request.dedupKey == expected.dedupKey
    }

    /// Click-only fallback when AX text is a localized consent card the catalog parser misses.
    private func overlayConsentRequest(_ text: String) -> ApprovalRequest? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lines = trimmed.split(whereSeparator: \.isNewline).map(String.init)
        let firstLine = lines.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let foldedFirst = firstLine.lowercased()
        let looksLikeFolder = GeminiUICatalog.isFolderPrompt(trimmed)
            || firstLine.contains("关联文件夹")
            || foldedFirst.hasPrefix("allow access to")
        let looksLikeCommand = firstLine.contains("运行命令")
            || foldedFirst.hasPrefix("run command")
        guard looksLikeFolder || looksLikeCommand else { return nil }
        if looksLikeFolder {
            let target = GeminiUICatalog.folderTarget(trimmed) ?? "folders"
            return ApprovalRequest(
                kind: "folder",
                title: firstLine.isEmpty ? trimmed : firstLine,
                target: target,
                identity: "folder:\(target)"
            )
        }
        return ApprovalRequest(
            kind: "execute",
            title: firstLine.isEmpty ? trimmed : firstLine,
            target: "command",
            identity: "execute:command"
        )
    }

    func approvalText(_ element: AXUIElement, depth: Int) -> String {
        if depth > 6 { return "" }
        let role = axString(element, kAXRoleAttribute)
        if role == "AXButton" || role == "AXLink" || role == "AXMenu" || role == "AXOutline" { return "" }
        var lines: [String] = []
        for raw in [
            axString(element, kAXTitleAttribute),
            axString(element, kAXDescriptionAttribute),
            axString(element, kAXValueAttribute),
            axString(element, "AXHelp"),
        ] {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty && !lines.contains(text) { lines.append(text) }
        }
        for child in axChildren(element) {
            let nested = approvalText(child, depth: depth + 1)
            if nested.isEmpty { continue }
            for line in nested.split(separator: "\n", omittingEmptySubsequences: false) {
                let text = String(line)
                if !text.isEmpty && !lines.contains(text) { lines.append(text) }
            }
        }
        return lines.joined(separator: "\n")
    }
}