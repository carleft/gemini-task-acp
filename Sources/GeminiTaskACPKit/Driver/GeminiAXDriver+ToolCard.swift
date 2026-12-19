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

    func resolveToolImpl(allow: Bool) -> Bool {
        preservingFocus("resolveToolImpl", settleMs: 40) {
            guard let app = GeminiAX.runningApplication() else { return false }
            guard let (application, window) = cachedWindow(for: app) else { return false }
            let card = findSheetToolCard(in: window) ?? findToolCard(in: window)
            guard let card else { return false }
            let button = allow ? card.allow : card.deny
            guard let button else { return false }
            guard axPress(button) == .success else { return false }
            pressDecisionSheet(application: application, allow: allow)
            return true
        }
    }
    /// A folder Allow can open a second AXSheet. Apply the same decision when that sheet shows up.
    func pressDecisionSheet(application: AXUIElement, allow: Bool) {
        preservingFocus("pressDecisionSheet", settleMs: 40) {
            pressDecisionSheetImpl(application: application, allow: allow)
        }
    }

    private func pressDecisionSheetImpl(application: AXUIElement, allow: Bool) {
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
                guard axString(element, kAXRoleAttribute) == "AXButton" else { return false }
                let id = axString(element, "AXIdentifier")
                let title = axString(element, kAXTitleAttribute)
                let description = axString(element, kAXDescriptionAttribute)
                return allow
                    ? ToolConfirmation.isAllow(id: id, title: title, description: description)
                    : ToolConfirmation.isDeny(id: id, title: title, description: description)
            }) else { return }
            _ = axPress(button)
            return
        }
    }
    func findSheetToolCard(in window: AXUIElement) -> ToolCard? {
        guard let sheet = axFind(window, maxDepth: 4, where: { axString($0, kAXRoleAttribute) == "AXSheet" }) else {
            return nil
        }
        var found: [ToolCard] = []
        collectCards(sheet, depth: 0, into: &found)
        return found.last
    }
    func findToolCard(inRows rows: [AXUIElement]) -> ToolCard? {
        guard !rows.isEmpty else { return nil }
        var found: [ToolCard] = []
        for row in rows {
            collectCards(row, depth: 0, into: &found)
        }
        return found.max { lhs, rhs in
            (axPositionY(lhs.anchor) ?? 0) < (axPositionY(rhs.anchor) ?? 0)
        }
    }
    func findToolCard(in window: AXUIElement) -> ToolCard? {
        let root = cachedContentContainer(in: window)
        var found: [ToolCard] = []
        collectCards(root, depth: 0, into: &found)
        return found.max { lhs, rhs in
            (axPositionY(lhs.anchor) ?? 0) < (axPositionY(rhs.anchor) ?? 0)
        }
    }
    func collectCards(_ element: AXUIElement, depth: Int, into found: inout [ToolCard]) {
        if depth > 24 { return }
        let role = axString(element, kAXRoleAttribute)
        if role == "AXOutline" || role == "AXMenu" || role == "AXMenuBar" { return }
        var nested = false
        for child in axChildren(element) {
            let before = found.count
            collectCards(child, depth: depth + 1, into: &found)
            if found.count > before { nested = true }
        }
        if nested { return }
        guard let card = card(from: element) else { return }
        found.append(card)
    }
    func card(from element: AXUIElement) -> ToolCard? {
        let role = axString(element, kAXRoleAttribute)
        guard role == "AXGroup" || role == "AXSheet" else { return nil }
        var buttons: [AXUIElement] = []
        axFindAll(element, maxDepth: 6, where: { axString($0, kAXRoleAttribute) == "AXButton" }, into: &buttons)
        var allow: AXUIElement?
        var deny: AXUIElement?
        for button in buttons {
            let identifier = axString(button, "AXIdentifier")
            let label = axString(button, kAXTitleAttribute)
            let description = axString(button, kAXDescriptionAttribute)
            if ToolConfirmation.isAllow(id: identifier, title: label, description: description) {
                allow = button
            } else if ToolConfirmation.isDeny(id: identifier, title: label, description: description) {
                deny = button
            }
        }
        guard allow != nil, deny != nil else { return nil }
        guard let request = ToolConfirmation.parseApproval(approvalText(element, depth: 0)) else { return nil }
        return ToolCard(request: request, allow: allow, deny: deny, anchor: element)
    }
    func approvalText(_ element: AXUIElement, depth: Int) -> String {
        if depth > 6 { return "" }
        let role = axString(element, kAXRoleAttribute)
        if role == "AXButton" || role == "AXLink" || role == "AXMenu" || role == "AXOutline" { return "" }
        var lines: [String] = []
        for raw in [axString(element, kAXTitleAttribute), axString(element, kAXDescriptionAttribute), axString(element, kAXValueAttribute)] {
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
