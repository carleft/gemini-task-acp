import AppKit
import ApplicationServices
import Darwin
import Foundation

/// Pure decision helper for tool-card chat alignment & self-healing focus before clicking.
enum ToolResolveCoordinator {
    enum AlignmentOutcome: Equatable {
        case matchedImmediately
        case focusedAndMatched
        case focusFailed
        case stillMismatched
    }

    static func ensureTargetChatActive(
        isAlreadyMatched: () -> Bool,
        invalidateSidebarCache: () -> Void,
        focusTarget: () -> Bool,
        waitUntilMatched: () -> Bool
    ) -> AlignmentOutcome {
        if isAlreadyMatched() {
            return .matchedImmediately
        }
        invalidateSidebarCache()
        guard focusTarget() else {
            return .focusFailed
        }
        return waitUntilMatched() ? .focusedAndMatched : .stillMismatched
    }
}

struct ToolCardResolveTimings: Equatable {
    var matchTimeout: TimeInterval = 1.2
    var matchIntervalUs: useconds_t = 40_000
    var cardRenderTimeout: TimeInterval = 0.8
    var cardRenderIntervalUs: useconds_t = 50_000
    var buttonEnableTimeout: TimeInterval = 0.4
    var buttonEnableIntervalUs: useconds_t = 25_000

    static let `default` = ToolCardResolveTimings()
}

struct ToolCardScanOutcome<Button> {
    var hasCard: Bool
    var allowButton: Button?
    var denyButton: Button?
    var detail: String
}

struct ToolCardResolveOps<Button, FocusArtifact> {
    var isChatMatched: (String) -> Bool
    var invalidateSidebarCache: () -> Void
    var focusTarget: (String) -> (succeeded: Bool, artifact: FocusArtifact?)
    var refreshAndCheckChatMatched: (String) -> Bool
    var refreshWindowAfterMatch: () -> Void
    var isAgentViewActive: () -> Bool
    var scanCards: () -> ToolCardScanOutcome<Button>
    var refreshAndScanCards: () -> ToolCardScanOutcome<Button>?
    var isButtonEnabled: (Button) -> Bool
    var pressButton: (Button) -> AXError
    var pressDecisionSheet: () -> Void
    var restoreFocusArtifacts: (FocusArtifact) -> Void
    var recordHealth: (_ elapsedMs: Int, _ timedOut: Bool) -> Void
    var waitUntil: (_ timeout: TimeInterval, _ intervalUs: useconds_t, _ body: () -> Bool) -> Bool
}

enum ToolCardResolveRunner {
    static func run<Button, FocusArtifact>(
        chatUUID: String?,
        allow: Bool,
        timings: ToolCardResolveTimings = .default,
        ops: ToolCardResolveOps<Button, FocusArtifact>
    ) -> ToolCardResolveResult {
        let startedAt = CFAbsoluteTimeGetCurrent()
        var deferredArtifact: FocusArtifact?
        var didSwitchChat = false
        var timedOut = false
        defer {
            if let deferredArtifact {
                ops.restoreFocusArtifacts(deferredArtifact)
            }
            let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - startedAt) * 1000).rounded())
            ops.recordHealth(elapsedMs, timedOut)
        }

        if let chatUUID, !chatUUID.isEmpty {
            let alignment = ToolResolveCoordinator.ensureTargetChatActive(
                isAlreadyMatched: {
                    ops.isChatMatched(chatUUID)
                },
                invalidateSidebarCache: {
                    ops.invalidateSidebarCache()
                },
                focusTarget: {
                    let result = ops.focusTarget(chatUUID)
                    if result.succeeded {
                        deferredArtifact = result.artifact
                        didSwitchChat = true
                    }
                    return result.succeeded
                },
                waitUntilMatched: {
                    ops.waitUntil(timings.matchTimeout, timings.matchIntervalUs) {
                        ops.refreshAndCheckChatMatched(chatUUID)
                    }
                }
            )
            switch alignment {
            case .matchedImmediately:
                break
            case .focusedAndMatched:
                ops.refreshWindowAfterMatch()
            case .focusFailed:
                return .failure("chat-mismatch:focus-failed")
            case .stillMismatched:
                if ops.isAgentViewActive() {
                    return .failure("chat-mismatch:agent-view")
                }
                return .failure("chat-mismatch")
            }
        }

        var scan = ops.scanCards()
        if !scan.hasCard && didSwitchChat {
            // After switching conversations, give SwiftUI content pane a short window to render the card.
            _ = ops.waitUntil(timings.cardRenderTimeout, timings.cardRenderIntervalUs) {
                guard let refreshed = ops.refreshAndScanCards() else { return false }
                scan = refreshed
                return refreshed.hasCard
            }
        }
        guard scan.hasCard else {
            return .failure(scan.detail)
        }
        let button = allow ? scan.allowButton : scan.denyButton
        guard let button else { return .failure("missing-button") }
        if !ops.isButtonEnabled(button) {
            let becameEnabled = ops.waitUntil(timings.buttonEnableTimeout, timings.buttonEnableIntervalUs) {
                ops.isButtonEnabled(button)
            }
            if !becameEnabled {
                return .failure("button-disabled")
            }
        }
        let pressErr = ops.pressButton(button)
        guard pressErr == .success else {
            if axIsTimeoutError(pressErr) {
                timedOut = true
            }
            return .failure("ax-press-failed:axErr=\(pressErr.rawValue)")
        }
        ops.pressDecisionSheet()
        return .success
    }
}

extension LiveGeminiAXDriver {
    struct ToolCard {
        var request: ApprovalRequest
        var allow: AXUIElement?
        var deny: AXUIElement?
        var anchor: AXUIElement
    }

    func resolveToolImpl(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
        let context: AppContext
        do {
            context = try requireApp()
        } catch {
            if GeminiAX.runningApplication() == nil { return .failure("no-app") }
            if isScreenLocked() { return .failure("screen-locked") }
            if isDisplayAsleep() { return .failure("display-asleep") }
            StderrLog.write("resolveTool requireApp failed err=\(error)")
            return .failure("no-window")
        }
        return preservingFocus("resolveToolImpl", settleMs: 40) {
            let application = context.application
            var window = context.window

            func scanCards(in targetWindow: AXUIElement) -> ToolCardScanOutcome<AXUIElement> {
                let sidebar = cachedSidebarContainer(in: targetWindow)
                let content = cachedContentContainer(in: targetWindow)
                let overlaySkip = ToolCardTraversal.overlayScanSkip(content: content, sidebar: sidebar)
                let contentSkip = ToolCardTraversal.contentScanSkip(content: content, sidebar: sidebar)
                var sheetFound: [ToolCard] = []
                var contentFound: [ToolCard] = []
                var overlayFound: [ToolCard] = []
                if let sheet = axFind(targetWindow, maxDepth: 4, where: { axString($0, kAXRoleAttribute) == "AXSheet" }) {
                    collectCards(sheet, depth: 0, skip: overlaySkip, expected: expected, into: &sheetFound)
                }
                if sheetFound.isEmpty {
                    collectCards(content, depth: 0, skip: contentSkip, expected: expected, into: &contentFound)
                    if !axSame(content, targetWindow) {
                        collectWindowOverlayCards(
                            targetWindow,
                            sidebar: sidebar,
                            skip: overlaySkip,
                            expected: expected,
                            into: &overlayFound
                        )
                    }
                }
                let found = sheetFound + contentFound + overlayFound
                let detail = "card-not-found:s\(sheetFound.count)/c\(contentFound.count)/o\(overlayFound.count)"
                let selected = selectToolCard(from: found, expected: expected)
                return ToolCardScanOutcome(
                    hasCard: selected != nil,
                    allowButton: selected?.allow,
                    denyButton: selected?.deny,
                    detail: detail
                )
            }

            let ops = ToolCardResolveOps<AXUIElement, ScrollSearch>(
                isChatMatched: { targetUUID in
                    self.activeChatMatchesForExport(targetUUID, in: window)
                },
                invalidateSidebarCache: {
                    self.cache.clearSelectedChat(clearLastKnown: false)
                    self.cache.sidebarContainer = nil
                    self.cache.contentContainer = nil
                },
                focusTarget: { targetUUID in
                    do {
                        let search = try self.focusImplWithoutFocusGuard(
                            targetUUID,
                            application: application,
                            deferRestore: true
                        )
                        return (true, search)
                    } catch {
                        StderrLog.write("resolveTool focus failed chat=\(targetUUID) err=\(error)")
                        return (false, nil)
                    }
                },
                refreshAndCheckChatMatched: { targetUUID in
                    guard let current = GeminiAX.mainWindow(in: application) else { return false }
                    self.updateCachedWindow(current)
                    window = current
                    return self.activeChatMatchesForExport(targetUUID, in: current)
                },
                refreshWindowAfterMatch: {
                    if let current = GeminiAX.mainWindow(in: application) {
                        self.updateCachedWindow(current)
                        window = current
                    }
                },
                isAgentViewActive: {
                    if let current = GeminiAX.mainWindow(in: application) {
                        return self.agentViewIsActive(in: current)
                    }
                    return false
                },
                scanCards: {
                    scanCards(in: window)
                },
                refreshAndScanCards: {
                    guard let current = GeminiAX.mainWindow(in: application) else { return nil }
                    self.updateCachedWindow(current)
                    window = current
                    return scanCards(in: current)
                },
                isButtonEnabled: { button in
                    axBool(button, kAXEnabledAttribute) != false
                },
                pressButton: { button in
                    axPress(button)
                },
                pressDecisionSheet: {
                    self.pressDecisionSheetImpl(application: application, allow: allow, expected: expected)
                },
                restoreFocusArtifacts: { search in
                    self.restoreFocusArtifacts(application: application, search: search)
                },
                recordHealth: { elapsedMs, timedOut in
                    self.recordAXOperationHealth(op: "resolveTool", elapsedMs: elapsedMs, timedOut: timedOut)
                },
                waitUntil: { timeout, intervalUs, body in
                    self.waitUntil(timeout, intervalUs: intervalUs, body)
                }
            )
            return ToolCardResolveRunner.run(
                chatUUID: chatUUID,
                allow: allow,
                timings: .default,
                ops: ops
            )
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

    /// Window-level overlays outside the content pane, excluding the sidebar outline.
    private func collectWindowOverlayCards(
        _ window: AXUIElement,
        sidebar: AXUIElement?,
        skip: [AXUIElement],
        expected: ApprovalRequest?,
        into found: inout [ToolCard]
    ) {
        for child in axChildren(window) {
            if skip.contains(where: { axSame(child, $0) }) { continue }
            let role = axString(child, kAXRoleAttribute)
            if role == "AXOutline" || role == "AXMenu" || role == "AXMenuBar" { continue }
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
        let text = GeminiUICatalog.stripUnicodeBidiFormatting(approvalText(element, depth: 0))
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
        func norm(_ text: String) -> String {
            GeminiUICatalog.stripUnicodeBidiFormatting(text).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let expectedTitle = norm(expected.title)
        let requestTitle = norm(request.title)
        if !expectedTitle.isEmpty, requestTitle.contains(expectedTitle) || expectedTitle.contains(requestTitle) {
            return true
        }
        let target = norm(expected.target)
        let requestTarget = norm(request.target)
        if !target.isEmpty {
            if requestTarget == target || requestTarget.contains(target) || target.contains(requestTarget) {
                return true
            }
            let base = (target as NSString).lastPathComponent
            if !base.isEmpty, requestTarget.contains(base) || requestTitle.contains(base) {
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