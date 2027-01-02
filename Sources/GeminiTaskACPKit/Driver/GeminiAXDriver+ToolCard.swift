import AppKit
import ApplicationServices
import Darwin
import Foundation

/// Pure AX-free matching and scoring helpers for tool consent cards.
enum ToolCardMatching {
    static let maxConsentCardTextLength = 420

    struct ButtonSnapshot: Equatable {
        var identifier: String
        var title: String
        var description: String
        var help: String = ""

        var hasTitleOrDescription: Bool {
            !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        var hasVisibleText: Bool {
            hasTitleOrDescription
                || !help.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// Fills empty `title`/`description`/`help` from shallow child `AXStaticText` values so
    /// `matchPriority` can still evaluate exact labels and reverse mutual exclusion.
    static func applyChildTextFallback(
        to snapshot: ButtonSnapshot,
        childTexts: [String]
    ) -> ButtonSnapshot {
        var updated = snapshot
        let cleaned = childTexts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var seen = Set<String>()
        var unique: [String] = []
        for text in cleaned where seen.insert(text).inserted {
            unique.append(text)
        }
        guard !unique.isEmpty else { return updated }
        if updated.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            updated.title = unique[0]
        }
        if updated.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           unique.count >= 2 {
            updated.description = unique[1]
        }
        if updated.help.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           unique.count >= 3 {
            updated.help = unique[2]
        }
        return updated
    }

    /// Classifies a post-click consent card observation for host-level deny convergence.
    /// Matches only button labels (exact after shortcut/bidi stripping), never arbitrary body substrings.
    static func classifyPostClickCardState(
        hasCard: Bool,
        denyEnabled: Bool?,
        buttonLabels: [String]
    ) -> PostClickCardState {
        guard hasCard else { return .gone }
        if denyEnabled == false {
            return .declined
        }
        for raw in buttonLabels where isPostClickDeclinedLabel(raw) {
            return .declined
        }
        return .present
    }

    /// Exact post-click status label match: shortcut/bidi stripped, trimmed, lowercased.
    /// Never performs body substring matching.
    static func isPostClickDeclinedLabel(_ raw: String) -> Bool {
        let normalized = GeminiUICatalog.stripButtonShortcut(raw)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return normalized == "declined" || normalized == "已拒绝"
    }

    /// Post-click-only residual card classification. After a deny, Gemini may remove the
    /// Allow button and leave only a disabled button or an exact "Declined"/"已拒绝" button
    /// (often without an AXIdentifier). Pre-click gating (`collectCards` / `card(from:)`)
    /// stays strict and never calls this.
    static func residualPostClickCardState(
        buttonLabels: [String],
        buttonEnabledStates: [Bool]
    ) -> PostClickCardState? {
        guard !buttonEnabledStates.isEmpty else { return nil }
        if buttonLabels.contains(where: isPostClickDeclinedLabel) {
            return .declined
        }
        if buttonEnabledStates.allSatisfy({ !$0 }) {
            return .declined
        }
        return nil
    }

    /// Returns match priority with reverse mutual exclusion:
    /// 4 = AXIdentifier + expectedLabel, 3 = expectedLabel exact, 2 = AXIdentifier, 1 = catalog fallback, 0 = none/conflict.
    static func matchPriority(
        button: ButtonSnapshot,
        allow: Bool,
        expected: ApprovalRequest?
    ) -> Int {
        if GeminiUICatalog.isExpandedScopeAllow(
            id: button.identifier,
            title: button.title,
            description: button.description,
            help: button.help
        ) {
            return 0
        }
        let trimmedIdentifier = button.identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let strippedTitle = GeminiUICatalog.stripButtonShortcut(button.title)
        let strippedDescription = GeminiUICatalog.stripButtonShortcut(button.description)
        let strippedHelp = GeminiUICatalog.stripButtonShortcut(button.help)

        func labelMatches(_ rawLabel: String?) -> Bool {
            guard let label = rawLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty else {
                return false
            }
            return strippedTitle == label || strippedDescription == label || strippedHelp == label
        }

        // Reverse mutual-exclusion gate: never match an opposite-polarity button even if AXIdentifier collides.
        let oppositeLabel = allow ? expected?.denyLabel : expected?.allowLabel
        let oppositeCatalogMatched = allow
            ? ToolConfirmation.isDeny(id: button.identifier, title: button.title, description: button.description)
            : ToolConfirmation.isAllow(id: button.identifier, title: button.title, description: button.description)
        let forbiddenHostPositive = !allow && GeminiUICatalog.isForbiddenHostPositiveButton(
            title: button.title,
            description: button.description,
            help: button.help
        )
        if labelMatches(oppositeLabel) || oppositeCatalogMatched || forbiddenHostPositive {
            return 0
        }

        let expectedID = (allow ? expected?.allowButtonID : expected?.denyButtonID)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let idMatched = !expectedID.isEmpty && trimmedIdentifier == expectedID
        let expectedLabel = allow ? expected?.allowLabel : expected?.denyLabel
        let exactLabelMatched = labelMatches(expectedLabel)

        if idMatched && exactLabelMatched {
            return 4
        }
        if exactLabelMatched {
            return 3
        }
        if idMatched {
            return 2
        }
        let catalogMatched = allow
            ? ToolConfirmation.isAllow(id: button.identifier, title: button.title, description: button.description)
            : ToolConfirmation.isDeny(id: button.identifier, title: button.title, description: button.description)
        return catalogMatched ? 1 : 0
    }

    /// Selects a unique explicit Cancel button inside an unexpected secondary dialog.
    /// Returns nil when no clear cancel button exists or multiple buttons tie at the top priority.
    static func selectUnexpectedDialogCancelButton(
        buttons: [ButtonSnapshot]
    ) -> (index: Int, viaIdentifier: Bool)? {
        var bestPriority = 0
        var bestIndices: [Int] = []
        for (index, button) in buttons.enumerated() {
            let priority = GeminiUICatalog.dialogCancelMatchPriority(
                id: button.identifier,
                title: button.title,
                description: button.description,
                help: button.help
            )
            if priority == 0 { continue }
            if priority > bestPriority {
                bestPriority = priority
                bestIndices = [index]
            } else if priority == bestPriority {
                bestIndices.append(index)
            }
        }
        guard bestIndices.count == 1, let chosen = bestIndices.first else {
            return nil
        }
        return (chosen, bestPriority == 2)
    }

    /// Selects the highest-priority allow and deny buttons so weaker matches never overwrite exact IDs.
    static func selectBestButtons(
        buttons: [ButtonSnapshot],
        expected: ApprovalRequest?
    ) -> (allowIndex: Int?, denyIndex: Int?) {
        var bestAllow: (index: Int, priority: Int)?
        var bestDeny: (index: Int, priority: Int)?
        for (index, button) in buttons.enumerated() {
            let allowPriority = matchPriority(button: button, allow: true, expected: expected)
            let denyPriority = matchPriority(button: button, allow: false, expected: expected)
            if allowPriority > 0, allowPriority >= denyPriority {
                if bestAllow == nil || allowPriority > bestAllow!.priority {
                    bestAllow = (index, allowPriority)
                }
            } else if denyPriority > 0 {
                if bestDeny == nil || denyPriority > bestDeny!.priority {
                    bestDeny = (index, denyPriority)
                }
            }
        }
        return (bestAllow?.index, bestDeny?.index)
    }

    static func toolConsentCardMatches(text: String, expected: ApprovalRequest) -> Bool {
        let normText = GeminiUICatalog.stripUnicodeBidiFormatting(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normText.isEmpty, normText.count <= maxConsentCardTextLength else { return false }
        let expectedTitle = GeminiUICatalog.stripUnicodeBidiFormatting(expected.title).trimmingCharacters(in: .whitespacesAndNewlines)
        let expectedTarget = GeminiUICatalog.stripUnicodeBidiFormatting(expected.target).trimmingCharacters(in: .whitespacesAndNewlines)
        let expectedHasConcreteTarget = !isPlaceholderTarget(expectedTarget, kind: expected.kind)
        if expectedHasConcreteTarget {
            if expectedTarget.hasPrefix("/") {
                if let folder = GeminiUICatalog.folderTarget(normText), folder != "folders" {
                    return targetsAreCompatible(
                        requestTarget: folder,
                        requestKind: "folder",
                        expectedTarget: expectedTarget,
                        expectedKind: expected.kind == "folder" ? "folder" : expected.kind
                    )
                }
                return GeminiUICatalog.absolutePaths(normText).contains { path in
                    targetsAreCompatible(
                        requestTarget: path,
                        requestKind: "folder",
                        expectedTarget: expectedTarget,
                        expectedKind: expected.kind == "folder" ? "folder" : expected.kind
                    )
                }
            }
            return containsWholeTargetToken(normText, target: expectedTarget)
        }
        return !expectedTitle.isEmpty && normText.contains(expectedTitle)
    }

    static func containsWholeTargetToken(_ haystack: String, target: String) -> Bool {
        guard !target.isEmpty else { return false }
        var searchRange = haystack.startIndex..<haystack.endIndex
        while let found = haystack.range(of: target, range: searchRange) {
            let beforeOK: Bool
            if found.lowerBound > haystack.startIndex {
                let ch = haystack[haystack.index(before: found.lowerBound)]
                beforeOK = !isTargetTokenChar(ch)
            } else {
                beforeOK = true
            }
            let afterOK: Bool
            if found.upperBound < haystack.endIndex {
                let ch = haystack[found.upperBound]
                afterOK = !isTargetTokenChar(ch)
            } else {
                afterOK = true
            }
            if beforeOK && afterOK { return true }
            searchRange = haystack.index(after: found.lowerBound)..<haystack.endIndex
        }
        return false
    }

    private static func isTargetTokenChar(_ ch: Character) -> Bool {
        ch.isLetter || ch.isNumber || ch == "_" || ch == "/" || ch == "-" || ch == "." || ch == ":"
    }

    /// When DB already identified a structured `f13` tool consent card (`kind == "tool"`),
    /// prefer it over legacy `parseApproval` so phrases like "Allow Gemini to use..." or
    /// "Allow access to..." don't misclassify it into `browser`/`folder`.
    static func resolveCardRequest(
        text: String,
        expected: ApprovalRequest?,
        fallbackParse: (String) -> ApprovalRequest?
    ) -> ApprovalRequest? {
        if let expected, expected.kind == "tool", toolConsentCardMatches(text: text, expected: expected) {
            return expected
        }
        if let expected {
            var excludedTargetLines = Set<String>()
            for line in expected.target.split(separator: "\n", omittingEmptySubsequences: false) {
                let trimmed = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { excludedTargetLines.insert(trimmed) }
            }
            var allowed = Set<String>()
            for raw in [expected.body, expected.warningText ?? ""] {
                for line in raw.split(separator: "\n", omittingEmptySubsequences: false) {
                    let trimmed = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty, !excludedTargetLines.contains(trimmed) { allowed.insert(trimmed) }
                }
            }
            if let parsed = GeminiUICatalog.parse(text, allowedPreLabelLines: allowed) {
                return parsed
            }
        }
        return fallbackParse(text)
    }

    enum CardSelection<Card> {
        case unique(Card)
        case none
        case ambiguous(count: Int)
    }

    static func selectUniqueCard<Card>(
        from found: [Card],
        isSameAnchor: (Card, Card) -> Bool,
        request: (Card) -> ApprovalRequest,
        expected: ApprovalRequest?
    ) -> CardSelection<Card> {
        var deduped: [Card] = []
        for card in found {
            if deduped.contains(where: { isSameAnchor($0, card) }) { continue }
            deduped.append(card)
        }
        if let expected {
            let matches = deduped.filter { requestMatchesExpected(request($0), expected: expected) }
            if matches.count == 1 { return .unique(matches[0]) }
            if matches.count > 1 { return .ambiguous(count: matches.count) }
            return .none
        }
        if deduped.count == 1 { return .unique(deduped[0]) }
        if deduped.count > 1 { return .ambiguous(count: deduped.count) }
        return .none
    }

    static func collectApprovalText(nodeAttributes: [String], childTexts: [String]) -> String {
        var own: [String] = []
        var seenOwn = Set<String>()
        for raw in nodeAttributes {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, seenOwn.insert(text).inserted else { continue }
            own.append(text)
        }
        let childSet = Set(childTexts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        let childJoined = childTexts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        own.removeAll { line in
            childSet.contains(line) || (!childJoined.isEmpty && line == childJoined)
        }
        var lines = own
        lines.append(contentsOf: childTexts)
        return lines.joined(separator: "\n")
    }

    static func folderSecondarySheetMatches(sheetText: String, expected: ApprovalRequest) -> Bool {
        let normalized = GeminiUICatalog.stripUnicodeBidiFormatting(sheetText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return false }
        guard !isPlaceholderTarget(expected.target, kind: expected.kind) else { return false }
        let parsedApproval = ToolConfirmation.parseApproval(normalized)
        let sheetTarget: String?
        if let parsedApproval {
            guard parsedApproval.kind == "folder" else { return false }
            sheetTarget = parsedApproval.target
        } else {
            guard GeminiUICatalog.isFolderPrompt(normalized) else { return false }
            guard let path = GeminiUICatalog.folderTarget(normalized), path.hasPrefix("/") else { return false }
            sheetTarget = path
        }
        guard let sheetTarget, !isPlaceholderTarget(sheetTarget, kind: "folder") else { return false }
        return targetsAreCompatible(
            requestTarget: sheetTarget,
            requestKind: "folder",
            expectedTarget: expected.target,
            expectedKind: "folder"
        )
    }

    private static func normalizeCardText(_ text: String) -> String {
        GeminiUICatalog.stripUnicodeBidiFormatting(text).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalizePathForComparison(_ path: String) -> String {
        var out = path.trimmingCharacters(in: .whitespacesAndNewlines)
        while out.count > 1 && out.hasSuffix("/") {
            out.removeLast()
        }
        return out
    }

    private static func isPlaceholderTarget(_ target: String, kind: String) -> Bool {
        let lower = target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.isEmpty { return true }
        if kind == "folder", lower == "folders" { return true }
        if (kind == "command" || kind == "execute"), lower == "command" { return true }
        return false
    }

    private static func isFolderKind(_ kind: String) -> Bool {
        kind == "folder"
    }

    private static func isCommandKind(_ kind: String) -> Bool {
        kind == "command" || kind == "execute"
    }

    private static func targetsAreCompatible(
        requestTarget rawRequestTarget: String,
        requestKind: String,
        expectedTarget rawExpectedTarget: String,
        expectedKind: String
    ) -> Bool {
        let requestTarget = ApprovalRequest.unwrapEnclosingCodeSpan(rawRequestTarget)
        let expectedTarget = ApprovalRequest.unwrapEnclosingCodeSpan(rawExpectedTarget)
        if isFolderKind(expectedKind) || isFolderKind(requestKind) {
            let normReq = normalizePathForComparison(requestTarget)
            let normExp = normalizePathForComparison(expectedTarget)
            guard !normReq.isEmpty, !normExp.isEmpty else { return false }
            guard normReq.hasPrefix("/"), normExp.hasPrefix("/") else { return false }
            return normReq == normExp
        }
        if requestTarget == expectedTarget { return true }
        if isCommandKind(expectedKind) || isCommandKind(requestKind) {
            return requestTarget == expectedTarget
        }
        let normReq = normalizePathForComparison(requestTarget)
        let normExp = normalizePathForComparison(expectedTarget)
        if normReq.hasPrefix("/") && normExp.hasPrefix("/") {
            return normReq == normExp
        }
        return requestTarget == expectedTarget
    }

    /// Strict AX-to-DB card matcher. When both sides carry concrete non-placeholder targets,
    /// any target conflict fails closed immediately without falling back to title/kind/dedupKey.
    static func requestMatchesExpected(_ request: ApprovalRequest, expected: ApprovalRequest) -> Bool {
        let expectedTitle = normalizeCardText(expected.title)
        let requestTitle = normalizeCardText(request.title)
        let expectedTarget = normalizeCardText(expected.target)
        let requestTarget = normalizeCardText(request.target)

        let expectedHasConcreteTarget = !isPlaceholderTarget(expectedTarget, kind: expected.kind)
        let requestHasConcreteTarget = !isPlaceholderTarget(requestTarget, kind: request.kind)
        if expectedHasConcreteTarget {
            guard requestHasConcreteTarget else {
                // Never accept an unverified placeholder card ("command" / "folders") when DB named a concrete target.
                return false
            }
            guard targetsAreCompatible(
                requestTarget: requestTarget,
                requestKind: request.kind,
                expectedTarget: expectedTarget,
                expectedKind: expected.kind
            ) else {
                return false
            }
            let kindsCompatible = expected.kind == request.kind
                || (isCommandKind(expected.kind) && isCommandKind(request.kind))
                || expected.kind == "tool"
                || request.kind == "tool"
            return kindsCompatible
        }

        // P0-2: Commands and folders without a concrete, non-placeholder target must never
        // match another card via kind/title/prompt fallbacks (e.g. literal "command" vs "pwd").
        if isCommandKind(expected.kind) || isFolderKind(expected.kind) {
            return false
        }
        guard expected.kind == request.kind else { return false }
        if !expectedTitle.isEmpty, requestTitle == expectedTitle {
            return true
        }
        return false
    }
}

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
    var allowButtonID: String? = nil
    var denyButtonID: String? = nil
    var allowMatchPriority: Int? = nil
    var denyMatchPriority: Int? = nil
    var denyButtonTextEmpty: Bool = false
    var hasExpandedScopeAllowOnly: Bool = false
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
    var captureSecondaryDialogSnapshot: () -> Void = {}
    var pressDecisionSheetWithOutcome: (() -> SecondaryDialogOutcome)? = nil
    var verifyBeforePress: ((Button) -> String?)? = nil
    var restoreFocusArtifacts: (FocusArtifact) -> Void
    var recordHealth: (_ elapsedMs: Int, _ timedOut: Bool) -> Void
    var dismissBackupAlert: (() -> Bool)? = nil
    var shouldCancel: () -> Bool = { false }
    var waitUntil: (_ timeout: TimeInterval, _ intervalUs: useconds_t, _ body: () -> Bool) -> Bool
}

enum ToolCardResolveRunner {
    static func run<Button, FocusArtifact>(
        chatUUID: String?,
        allow: Bool,
        expected: ApprovalRequest? = nil,
        allowActionField: UInt64? = nil,
        actionSemantics: String = ToolConsentActionSemantics.inTaskTool.rawValue,
        timings: ToolCardResolveTimings = .default,
        ops: ToolCardResolveOps<Button, FocusArtifact>
    ) -> ToolCardResolveResult {
        func fail(_ reason: String, clickedButtonID: String? = nil, clickedMatchPriority: Int? = nil) -> ToolCardResolveResult {
            ToolCardResolveResult(
                ok: false,
                reason: reason,
                allowActionField: allowActionField,
                actionSemantics: actionSemantics,
                clickedButtonID: clickedButtonID,
                clickedMatchPriority: clickedMatchPriority
            )
        }
        if allow, ToolConsentActionSemantics(rawValue: actionSemantics)?.isHostLevelConsent == true {
            return fail("host-level-allow-blocked")
        }
        if allow, let expected,
           GeminiUICatalog.isExpandedScopeAllow(
            id: expected.allowButtonID ?? "",
            title: expected.allowLabel ?? "",
            description: expected.allowLabel ?? ""
           ) {
            return fail("expanded-scope-allow-blocked")
        }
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
                return fail("chat-mismatch:focus-failed")
            case .stillMismatched:
                if ops.isAgentViewActive() {
                    return fail("chat-mismatch:agent-view")
                }
                return fail("chat-mismatch")
            }
        }
        if ops.shouldCancel() {
            return fail("ax-lock-cancelled")
        }

        var scan = ops.scanCards()
        if !scan.hasCard && didSwitchChat {
            // After switching conversations, give SwiftUI content pane a short window to render the card.
            _ = ops.waitUntil(timings.cardRenderTimeout, timings.cardRenderIntervalUs) {
                if ops.shouldCancel() { return true }
                guard let refreshed = ops.refreshAndScanCards() else { return false }
                scan = refreshed
                return refreshed.hasCard
            }
        }
        if ops.shouldCancel() {
            return fail("ax-lock-cancelled")
        }
        guard scan.hasCard else {
            if allow,
               ToolConsentActionSemantics(rawValue: actionSemantics)?.isHostLevelConsent != true,
               scan.detail == "card-not-found:s0/c0/o0",
               !ops.shouldCancel(),
               ops.dismissBackupAlert?() == true {
                return fail("backup-alert-dismissed")
            }
            return fail(scan.detail)
        }
        if allow, scan.allowButton == nil, scan.hasExpandedScopeAllowOnly {
            return fail("expanded-scope-allow-blocked")
        }
        let button = allow ? scan.allowButton : scan.denyButton
        guard let button else {
            return fail("missing-button")
        }
        let clickedButtonID = allow ? scan.allowButtonID : scan.denyButtonID
        let clickedMatchPriority = allow ? scan.allowMatchPriority : scan.denyMatchPriority
        let isHostLevel = ToolConsentActionSemantics(rawValue: actionSemantics)?.isHostLevelConsent == true
        if isHostLevel && !allow && clickedMatchPriority == 2 && scan.denyButtonTextEmpty {
            return fail(
                "host-level-deny-blind-id-blocked",
                clickedButtonID: clickedButtonID,
                clickedMatchPriority: clickedMatchPriority
            )
        }
        if !ops.isButtonEnabled(button) {
            let becameEnabled = ops.waitUntil(timings.buttonEnableTimeout, timings.buttonEnableIntervalUs) {
                ops.shouldCancel() || ops.isButtonEnabled(button)
            }
            if ops.shouldCancel() {
                return fail("ax-lock-cancelled")
            }
            if !becameEnabled {
                return fail("button-disabled")
            }
        }
        ops.captureSecondaryDialogSnapshot()
        if ops.shouldCancel() {
            return fail("ax-lock-cancelled")
        }
        if let abortReason = ops.verifyBeforePress?(button) {
            return fail(abortReason, clickedButtonID: clickedButtonID, clickedMatchPriority: clickedMatchPriority)
        }
        if ops.shouldCancel() {
            return fail("ax-lock-cancelled")
        }
        let pressErr = ops.pressButton(button)
        guard pressErr == .success else {
            if axIsTimeoutError(pressErr) {
                timedOut = true
            }
            return ToolCardResolveResult(
                ok: false,
                reason: "ax-press-failed:axErr=\(pressErr.rawValue)",
                allowActionField: allowActionField,
                actionSemantics: actionSemantics,
                clickedButtonID: clickedButtonID,
                clickedMatchPriority: clickedMatchPriority,
                pressAttempted: true
            )
        }
        let secondaryOutcome: SecondaryDialogOutcome
        let secondaryChecked: Bool
        if let withOutcome = ops.pressDecisionSheetWithOutcome {
            secondaryOutcome = withOutcome()
            secondaryChecked = true
        } else {
            ops.pressDecisionSheet()
            secondaryOutcome = .none
            secondaryChecked = false
        }
        return ToolCardResolveResult(
            ok: true,
            reason: "ok",
            secondaryDialogOutcome: secondaryOutcome,
            secondaryChecked: secondaryChecked,
            allowActionField: allowActionField,
            actionSemantics: actionSemantics,
            clickedButtonID: clickedButtonID,
            clickedMatchPriority: clickedMatchPriority
        )
    }
}

extension LiveGeminiAXDriver {
    struct ToolCard {
        var request: ApprovalRequest
        var allow: AXUIElement?
        var deny: AXUIElement?
        var anchor: AXUIElement
        var allowButtonID: String? = nil
        var denyButtonID: String? = nil
        var allowMatchPriority: Int? = nil
        var denyMatchPriority: Int? = nil
        var denyButtonTextEmpty: Bool = false
        var hasExpandedScopeAllowOnly: Bool = false
    }

    func resolveToolImpl(
        chatUUID: String?,
        allow: Bool,
        expected: ApprovalRequest?,
        shouldCancel: (() -> Bool)? = nil,
        allowBackupAlertDismiss: Bool = true
    ) -> ToolCardResolveResult {
        let actionField = expected?.allowActionField
        let semantics = expected?.actionSemantics.rawValue ?? ToolConsentActionSemantics.inTaskTool.rawValue
        func fail(_ reason: String) -> ToolCardResolveResult {
            ToolCardResolveResult(
                ok: false,
                reason: reason,
                allowActionField: actionField,
                actionSemantics: semantics
            )
        }
        if allow, expected?.isHostLevelConsent == true {
            return fail("host-level-allow-blocked")
        }
        if allow, let expected,
           GeminiUICatalog.isExpandedScopeAllow(
            id: expected.allowButtonID ?? "",
            title: expected.allowLabel ?? "",
            description: expected.allowLabel ?? ""
           ) {
            return fail("expanded-scope-allow-blocked")
        }
        let context: AppContext
        do {
            context = try requireApp()
        } catch {
            if GeminiAX.runningApplication() == nil { return fail("no-app") }
            if isScreenLocked() { return fail("screen-locked") }
            if isDisplayAsleep() { return fail("display-asleep") }
            let errKind = (error as? DriverError)?.kind?.logToken ?? (error as? DriverError)?.stage?.rawValue ?? "unknown"
            StderrLog.write("resolveTool requireApp failed errKind=\(errKind)")
            return fail("no-window")
        }
        return preservingFocus("resolveToolImpl", settleMs: 40) {
            let application = context.application
            if let chatUUID, !chatUUID.isEmpty, let expected {
                let obs = self.observationImpl(chatUUID: chatUUID)
                if !obs.isFreshAssistantObservation || obs.approval == nil {
                    return fail("card-not-found:db-stale-under-lock")
                }
                if obs.approval != expected {
                    let reason = obs.approval?.dedupKey == expected.dedupKey
                        ? "permission-context-changed"
                        : "card-not-found:db-replaced-under-lock"
                    return fail(reason)
                }
            }
            var window = GeminiAX.mainWindow(in: application) ?? context.window
            updateCachedWindow(window)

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
                let baseDetail = "card-not-found:s\(sheetFound.count)/c\(contentFound.count)/o\(overlayFound.count)"
                switch ToolCardMatching.selectUniqueCard(
                    from: found,
                    isSameAnchor: { axSame($0.anchor, $1.anchor) },
                    request: { $0.request },
                    expected: expected
                ) {
                case .unique(let selected):
                    return ToolCardScanOutcome(
                        hasCard: true,
                        allowButton: selected.allow,
                        denyButton: selected.deny,
                        detail: baseDetail,
                        allowButtonID: selected.allowButtonID,
                        denyButtonID: selected.denyButtonID,
                        allowMatchPriority: selected.allowMatchPriority,
                        denyMatchPriority: selected.denyMatchPriority,
                        denyButtonTextEmpty: selected.denyButtonTextEmpty,
                        hasExpandedScopeAllowOnly: selected.hasExpandedScopeAllowOnly
                    )
                case .ambiguous(let count):
                    return ToolCardScanOutcome(
                        hasCard: false,
                        allowButton: nil,
                        denyButton: nil,
                        detail: "ambiguous-card-match:n=\(count)"
                    )
                case .none:
                    return ToolCardScanOutcome(
                        hasCard: false,
                        allowButton: nil,
                        denyButton: nil,
                        detail: baseDetail
                    )
                }
            }

            var preClickDialogBaseline: PreClickDialogBaseline?
            let toolActionSemantics = expected?.actionSemantics.rawValue
                ?? ToolConsentActionSemantics.inTaskTool.rawValue

            let ops = ToolCardResolveOps<AXUIElement, ScrollSearch>(
                isChatMatched: { targetUUID in
                    self.strictChatMatchesForApproval(targetUUID, in: window)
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
                        let errKind = (error as? DriverError)?.kind?.logToken ?? (error as? DriverError)?.stage?.rawValue ?? "unknown"
                        StderrLog.write("resolveTool focus failed chat=\(targetUUID) errKind=\(errKind)")
                        return (false, nil)
                    }
                },
                refreshAndCheckChatMatched: { targetUUID in
                    guard let current = GeminiAX.mainWindow(in: application) else { return false }
                    self.updateCachedWindow(current)
                    window = current
                    return self.strictChatMatchesForApproval(targetUUID, in: current)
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
                pressDecisionSheet: {},
                captureSecondaryDialogSnapshot: {
                    let scan = GeminiAX.secondaryDialogCandidatesWithStatus(
                        in: application,
                        mainWindow: window,
                        requireWindowOwnership: true
                    )
                    let baseline = PreClickDialogBaseline(
                        window: window,
                        elements: scan.candidates.map(\.element),
                        complete: scan.complete
                    )
                    preClickDialogBaseline = baseline
                    self.setPreClickDialogBaseline(baseline, for: chatUUID ?? "")
                },
                pressDecisionSheetWithOutcome: {
                    self.pressDecisionSheetImpl(
                        application: application,
                        originalWindow: window,
                        chatUUID: chatUUID,
                        allow: allow,
                        expected: expected,
                        preClickDialogBaseline: preClickDialogBaseline,
                        shouldCancel: shouldCancel
                    )
                },
                verifyBeforePress: { button in
                    guard let currentWin = GeminiAX.mainWindow(in: application), axSame(currentWin, window) else {
                        return "chat-mismatch-before-press"
                    }
                    if let chatUUID, !chatUUID.isEmpty,
                       !self.strictChatMatchesForApproval(chatUUID, in: currentWin) {
                        return "chat-mismatch-before-press"
                    }
                    let snap = self.buttonSnapshot(button)
                    let rescanPriority = ToolCardMatching.matchPriority(button: snap, allow: allow, expected: expected)
                    let isHostLevel = ToolConsentActionSemantics(rawValue: toolActionSemantics)?.isHostLevelConsent == true
                    if isHostLevel && !allow && rescanPriority == 2 && !snap.hasTitleOrDescription {
                        return "host-level-deny-blind-id-blocked"
                    }
                    guard axIsLiveElement(button, requireVisibleFrame: true),
                          axString(button, kAXRoleAttribute) == "AXButton",
                          axHasAncestor(button, matching: currentWin, maxHops: axDefaultAncestorMaxHops),
                          rescanPriority > 0 else {
                        return "button-changed-before-press"
                    }
                    if expected != nil {
                        let rescan = scanCards(in: currentWin)
                        guard rescan.hasCard else { return "card-not-found:rescan-before-press" }
                        let matchedButton = allow ? rescan.allowButton : rescan.denyButton
                        guard let matchedButton, axSame(matchedButton, button) else {
                            return "button-changed-before-press"
                        }
                    }
                    if let chatUUID, !chatUUID.isEmpty, let expected {
                        let obs = self.observationImpl(chatUUID: chatUUID)
                        if !obs.isFreshAssistantObservation || obs.approval == nil {
                            return "card-not-found:db-stale-before-press"
                        }
                        if obs.approval != expected {
                            return obs.approval?.dedupKey == expected.dedupKey
                                ? "permission-context-changed"
                                : "card-not-found:db-replaced-before-press"
                        }
                    }
                    return nil
                },
                restoreFocusArtifacts: { search in
                    self.restoreFocusArtifacts(application: application, search: search)
                },
                recordHealth: { elapsedMs, timedOut in
                    self.recordAXOperationHealth(op: "resolveTool", elapsedMs: elapsedMs, timedOut: timedOut)
                },
                dismissBackupAlert: allowBackupAlertDismiss ? {
                    let sidebar = self.cachedSidebarContainer(in: window)
                    let content = self.cachedContentContainer(in: window)
                    return self.dismissBackupFailureAlert(
                        in: window,
                        content: content,
                        sidebar: sidebar,
                        shouldCancel: shouldCancel,
                        verifyBeforePress: { button in
                            guard let currentWin = GeminiAX.mainWindow(in: application), axSame(currentWin, window) else {
                                return "chat-mismatch-before-press"
                            }
                            if let chatUUID, !chatUUID.isEmpty,
                               !self.strictChatMatchesForApproval(chatUUID, in: currentWin) {
                                return "chat-mismatch-before-press"
                            }
                            guard axHasAncestor(button, matching: currentWin, maxHops: axDefaultAncestorMaxHops) else {
                                return "button-changed-before-press"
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
                            if let chatUUID, !chatUUID.isEmpty, let expected {
                                let obs = self.observationImpl(chatUUID: chatUUID)
                                if !obs.isFreshAssistantObservation || obs.approval == nil {
                                    return "card-not-found:db-stale-before-press"
                                }
                                if obs.approval != expected {
                                    return obs.approval?.dedupKey == expected.dedupKey
                                        ? "permission-context-changed"
                                        : "card-not-found:db-replaced-before-press"
                                }
                            }
                            return nil
                        }
                    )
                } : nil,
                shouldCancel: { shouldCancel?() == true },
                waitUntil: { timeout, intervalUs, body in
                    self.waitUntil(timeout, intervalUs: intervalUs, body)
                }
            )
            return ToolCardResolveRunner.run(
                chatUUID: chatUUID,
                allow: allow,
                expected: expected,
                allowActionField: expected?.allowActionField,
                actionSemantics: toolActionSemantics,
                timings: .default,
                ops: ops
            )
        }
    }

    private func strictChatMatchesForApproval(_ chatUUID: String, in window: AXUIElement) -> Bool {
        guard case .selected(let selectedID) = readSelectedSidebarChatUUIDForAction(in: window) else {
            return false
        }
        return ChatIDNormalizer.idsMatch(selectedID, chatUUID)
    }

    /// A folder Allow can open a second AXSheet. Apply the same decision when that sheet shows up.
    func pressDecisionSheet(application: AXUIElement, allow: Bool, expected: ApprovalRequest? = nil) {
        preservingFocus("pressDecisionSheet", settleMs: 40) {
            let mainWin = GeminiAX.mainWindow(in: application)
            _ = pressDecisionSheetImpl(
                application: application,
                originalWindow: mainWin,
                allow: allow,
                expected: expected,
                preClickDialogBaseline: nil
            )
        }
    }

    private func pressDecisionSheetImpl(
        application: AXUIElement,
        originalWindow: AXUIElement?,
        chatUUID: String? = nil,
        allow: Bool,
        expected: ApprovalRequest?,
        preClickDialogBaseline: PreClickDialogBaseline?,
        shouldCancel: (() -> Bool)? = nil
    ) -> SecondaryDialogOutcome {
        SecondaryDialogRunner.run(
            allow: allow,
            expected: expected,
            listNewDialogs: { () -> [GeminiAX.SecondaryDialogCandidate] in
                guard let originalWindow,
                      let currentMain = GeminiAX.mainWindow(in: application),
                      axSame(currentMain, originalWindow) else {
                    return []
                }
                if let chatUUID, !chatUUID.isEmpty,
                   !self.strictChatMatchesForApproval(chatUUID, in: currentMain) {
                    return []
                }
                let scan = GeminiAX.secondaryDialogCandidatesWithStatus(
                    in: application,
                    mainWindow: originalWindow,
                    requireWindowOwnership: true
                )
                return GeminiAX.newSecondaryDialogs(
                    scan: scan,
                    baseline: preClickDialogBaseline,
                    currentMain: currentMain,
                    originalWindow: originalWindow
                )
            },
            isSameDialog: { lhs, rhs in axSame(lhs.element, rhs.element) },
            sheetText: { dialog in
                approvalText(dialog.element, depth: 0)
            },
            isFolderSheet: { $0.isSheet },
            findFolderButton: { dialog in
                axFind(dialog.element, maxDepth: 6, where: { element in
                    buttonMatchesAllowDeny(element, allow: allow, expected: expected)
                })
            },
            findUnexpectedCancel: { dialog in
                var buttons: [AXUIElement] = []
                axFindAll(dialog.element, maxDepth: 8, where: { axString($0, kAXRoleAttribute) == "AXButton" }, into: &buttons)
                guard !buttons.isEmpty else { return nil }
                let snapshots = buttons.map(buttonSnapshot)
                guard let match = ToolCardMatching.selectUnexpectedDialogCancelButton(buttons: snapshots) else {
                    return nil
                }
                return (buttons[match.index], match.viaIdentifier)
            },
            pressButton: { axPress($0) },
            shouldCancel: { shouldCancel?() == true }
        )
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
        let snapshots = buttons.map(buttonSnapshot)
        let matched = ToolCardMatching.selectBestButtons(buttons: snapshots, expected: expected)
        let allowIndex = matched.allowIndex
        let denyIndex = matched.denyIndex
        let denyPriority = denyIndex.map {
            ToolCardMatching.matchPriority(button: snapshots[$0], allow: false, expected: expected)
        }
        // For host-level consent cards, allow inline deny even if the allow button label localized differently,
        // provided the deny button matched with high confidence (priority >= 3).
        let allowHostDenyOnly = expected?.isHostLevelConsent == true && denyIndex != nil && (denyPriority ?? 0) >= 3
        let hasExpandedScopeAllowOnly = (allowIndex == nil)
            && snapshots.contains {
                GeminiUICatalog.isExpandedScopeAllow(
                    id: $0.identifier,
                    title: $0.title,
                    description: $0.description,
                    help: $0.help
                )
            }
        guard allowHostDenyOnly
            || (hasExpandedScopeAllowOnly && denyIndex != nil)
            || (allowIndex != nil && denyIndex != nil) else {
            return nil
        }
        let allow = allowIndex.map { buttons[$0] }
        let deny = denyIndex.map { buttons[$0] }
        let allowSnapshot = allowIndex.map { snapshots[$0] }
        let denySnapshot = denyIndex.map { snapshots[$0] }
        let text = GeminiUICatalog.stripUnicodeBidiFormatting(approvalText(element, depth: 0))
        guard let request = ToolCardMatching.resolveCardRequest(
            text: text,
            expected: expected,
            fallbackParse: { ToolConfirmation.parseApproval($0) ?? self.overlayConsentRequest($0) }
        ) else {
            return nil
        }
        return ToolCard(
            request: request,
            allow: allow,
            deny: deny,
            anchor: element,
            allowButtonID: allowSnapshot.flatMap { $0.identifier.isEmpty ? nil : $0.identifier },
            denyButtonID: denySnapshot.flatMap { $0.identifier.isEmpty ? nil : $0.identifier },
            allowMatchPriority: allowSnapshot.map { ToolCardMatching.matchPriority(button: $0, allow: true, expected: expected) },
            denyMatchPriority: denyPriority,
            denyButtonTextEmpty: denySnapshot.map { !$0.hasTitleOrDescription } ?? false,
            hasExpandedScopeAllowOnly: hasExpandedScopeAllowOnly
        )
    }

    func buttonSnapshot(_ button: AXUIElement) -> ToolCardMatching.ButtonSnapshot {
        let base = ToolCardMatching.ButtonSnapshot(
            identifier: axString(button, "AXIdentifier"),
            title: axString(button, kAXTitleAttribute),
            description: axString(button, kAXDescriptionAttribute),
            help: axString(button, "AXHelp")
        )
        guard !base.hasTitleOrDescription else {
            return base
        }
        var staticTexts: [AXUIElement] = []
        axFindAll(
            button,
            maxDepth: 3,
            where: { axString($0, kAXRoleAttribute) == "AXStaticText" },
            into: &staticTexts
        )
        var childTexts: [String] = []
        for node in staticTexts {
            for attr in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] {
                let value = axString(node, attr).trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty {
                    childTexts.append(value)
                }
            }
        }
        return ToolCardMatching.applyChildTextFallback(to: base, childTexts: childTexts)
    }

    func probePostClickStateImpl(
        chatUUID: String,
        expected: ApprovalRequest,
        allowDefensiveCancel: Bool = true
    ) -> PostClickAXProbe? {
        guard let application = GeminiAX.runningApplication(),
              let cached = cachedWindow(for: application) else {
            return nil
        }
        let axApp = cached.application
        guard let window = GeminiAX.mainWindow(in: axApp) else { return nil }
        updateCachedWindow(window)
        guard chatUUID.isEmpty || strictChatMatchesForApproval(chatUUID, in: window) else {
            return nil
        }
        let preClickBaseline = preClickDialogBaseline(for: chatUUID)
        var secondaryOutcome: SecondaryDialogOutcome = .none
        let scan = GeminiAX.secondaryDialogCandidatesWithStatus(
            in: axApp,
            mainWindow: window,
            requireWindowOwnership: true
        )
        let newDialogs = GeminiAX.newSecondaryDialogs(
            scan: scan,
            baseline: preClickBaseline,
            currentMain: window,
            originalWindow: window
        )
        if !newDialogs.isEmpty {
            var sawUnexpectedDialog = false
            var sawFailedCancelPress = false
            for dialog in newDialogs {
                if expected.kind == "folder", dialog.isSheet { continue }
                sawUnexpectedDialog = true
                if !allowDefensiveCancel { continue }
                var buttons: [AXUIElement] = []
                axFindAll(dialog.element, maxDepth: 8, where: { axString($0, kAXRoleAttribute) == "AXButton" }, into: &buttons)
                if buttons.isEmpty { continue }
                let snapshots = buttons.map(buttonSnapshot)
                if allowDefensiveCancel,
                   let match = ToolCardMatching.selectUnexpectedDialogCancelButton(buttons: snapshots) {
                    let pressErr = preservingFocus("probePostClickCancel", settleMs: 40) {
                        axPress(buttons[match.index])
                    }
                    if pressErr == .success {
                        secondaryOutcome = .defensiveCancelledUnexpectedDialog(viaIdentifier: match.viaIdentifier)
                        break
                    }
                    sawFailedCancelPress = true
                }
            }
            if secondaryOutcome == .none, sawUnexpectedDialog {
                if allowDefensiveCancel {
                    secondaryOutcome = sawFailedCancelPress ? .unexpectedDialogUntouched : .unexpectedDialogCancelNotFound
                } else {
                    secondaryOutcome = .unexpectedDialogUntouched
                }
            }
        }

        let sidebar = cachedSidebarContainer(in: window)
        let content = cachedContentContainer(in: window)
        let stopVisibleAX = findStopFast(in: window, content: content) != nil

        let overlaySkip = ToolCardTraversal.overlayScanSkip(content: content, sidebar: sidebar)
        let contentSkip = ToolCardTraversal.contentScanSkip(content: content, sidebar: sidebar)
        var found: [ToolCard] = []
        if let sheet = axFind(window, maxDepth: 4, where: { axString($0, kAXRoleAttribute) == "AXSheet" }) {
            collectCards(sheet, depth: 0, skip: overlaySkip, expected: expected, into: &found)
        }
        if found.isEmpty {
            collectCards(content, depth: 0, skip: contentSkip, expected: expected, into: &found)
            if !axSame(content, window) {
                collectWindowOverlayCards(window, sidebar: sidebar, skip: overlaySkip, expected: expected, into: &found)
            }
        }
        let selected = selectToolCard(from: found, expected: expected)
        let cardState: PostClickCardState
        if let selected {
            let denyEnabled = selected.deny.map { axBool($0, kAXEnabledAttribute) != false }
            var cardButtons: [AXUIElement] = []
            axFindAll(selected.anchor, maxDepth: 6, where: { axString($0, kAXRoleAttribute) == "AXButton" }, into: &cardButtons)
            var buttonLabels: [String] = []
            if let denyButton = selected.deny {
                let snap = buttonSnapshot(denyButton)
                buttonLabels.append(contentsOf: [snap.title, snap.description, snap.help])
            }
            for btn in cardButtons {
                if let denyButton = selected.deny, axSame(btn, denyButton) { continue }
                let snap = buttonSnapshot(btn)
                buttonLabels.append(contentsOf: [snap.title, snap.description, snap.help])
            }
            cardState = ToolCardMatching.classifyPostClickCardState(
                hasCard: true,
                denyEnabled: denyEnabled,
                buttonLabels: buttonLabels
            )
        } else {
            cardState = probeResidualPostClickCardState(
                window: window,
                content: content,
                overlaySkip: overlaySkip,
                contentSkip: contentSkip,
                expected: expected
            ) ?? .gone
        }
        return PostClickAXProbe(
            cardState: cardState,
            stopVisibleAX: stopVisibleAX,
            secondaryDialogOutcome: secondaryOutcome,
            secondaryChecked: true
        )
    }

    /// Lightweight post-click-only residual card scan. Gemini may remove the Allow button
    /// after a deny and leave only a disabled or exact "Declined"/"已拒绝" button (often
    /// without an AXIdentifier). Pre-click gating (`collectCards` / `card(from:)`) is
    /// intentionally untouched.
    private func probeResidualPostClickCardState(
        window: AXUIElement,
        content: AXUIElement,
        overlaySkip: [AXUIElement],
        contentSkip: [AXUIElement],
        expected: ApprovalRequest
    ) -> PostClickCardState? {
        var states: [PostClickCardState] = []
        if let sheet = axFind(window, maxDepth: 4, where: { axString($0, kAXRoleAttribute) == "AXSheet" }) {
            collectResidualPostClickCardStates(sheet, depth: 0, skip: overlaySkip, expected: expected, into: &states)
        }
        if states.isEmpty {
            // Skip the content root itself so unrelated disabled chrome buttons never look like a card.
            for child in axChildren(content) {
                collectResidualPostClickCardStates(child, depth: 0, skip: contentSkip, expected: expected, into: &states)
            }
            if !axSame(content, window) {
                for child in axChildren(window) {
                    if overlaySkip.contains(where: { axSame(child, $0) }) { continue }
                    let role = axString(child, kAXRoleAttribute)
                    if role == "AXOutline" || role == "AXMenu" || role == "AXMenuBar" { continue }
                    if role == "AXDialog" || role == "AXPopover" || role == "AXSheet" || role == "AXGroup" {
                        collectResidualPostClickCardStates(child, depth: 0, skip: overlaySkip, expected: expected, into: &states)
                    }
                }
            }
        }
        return states.first
    }

    private func collectResidualPostClickCardStates(
        _ element: AXUIElement,
        depth: Int,
        skip: [AXUIElement],
        expected: ApprovalRequest,
        into found: inout [PostClickCardState]
    ) {
        if depth > 24 { return }
        for skipped in skip where axSame(element, skipped) { return }
        let role = axString(element, kAXRoleAttribute)
        if role == "AXOutline" || role == "AXMenu" || role == "AXMenuBar" { return }
        var nested = false
        for child in axChildren(element) {
            let before = found.count
            collectResidualPostClickCardStates(child, depth: depth + 1, skip: skip, expected: expected, into: &found)
            if found.count > before { nested = true }
        }
        if nested { return }
        if let state = residualPostClickCardState(from: element, expected: expected) {
            found.append(state)
        }
    }

    private func residualPostClickCardState(
        from element: AXUIElement,
        expected: ApprovalRequest
    ) -> PostClickCardState? {
        let role = axString(element, kAXRoleAttribute)
        guard role == "AXGroup" || role == "AXSheet" || role == "AXDialog" || role == "AXPopover" else {
            return nil
        }
        var buttons: [AXUIElement] = []
        axFindAll(element, maxDepth: 6, where: { axString($0, kAXRoleAttribute) == "AXButton" }, into: &buttons)
        guard !buttons.isEmpty else { return nil }
        var labels: [String] = []
        var enabledStates: [Bool] = []
        for button in buttons {
            let snap = buttonSnapshot(button)
            labels.append(contentsOf: [snap.title, snap.description, snap.help])
            enabledStates.append(axBool(button, kAXEnabledAttribute) != false)
        }
        guard let state = ToolCardMatching.residualPostClickCardState(
            buttonLabels: labels,
            buttonEnabledStates: enabledStates
        ) else {
            return nil
        }
        // Only treat it as our residual card when the container still names the expected request.
        let text = GeminiUICatalog.stripUnicodeBidiFormatting(approvalText(element, depth: 0))
        guard let request = ToolCardMatching.resolveCardRequest(
            text: text,
            expected: expected,
            fallbackParse: { ToolConfirmation.parseApproval($0) ?? self.overlayConsentRequest($0) }
        ), requestMatchesExpected(request, expected: expected) else {
            return nil
        }
        return state
    }

    private func buttonMatchesAllowDeny(
        _ button: AXUIElement,
        allow: Bool,
        expected: ApprovalRequest?
    ) -> Bool {
        ToolCardMatching.matchPriority(button: buttonSnapshot(button), allow: allow, expected: expected) > 0
    }

    private func selectToolCard(from found: [ToolCard], expected: ApprovalRequest?) -> ToolCard? {
        switch ToolCardMatching.selectUniqueCard(
            from: found,
            isSameAnchor: { axSame($0.anchor, $1.anchor) },
            request: { $0.request },
            expected: expected
        ) {
        case .unique(let card):
            return card
        case .none, .ambiguous:
            return nil
        }
    }

    private func requestMatchesExpected(_ request: ApprovalRequest, expected: ApprovalRequest) -> Bool {
        ToolCardMatching.requestMatchesExpected(request, expected: expected)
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
        let nodeAttributes = [
            axString(element, kAXTitleAttribute),
            axString(element, kAXDescriptionAttribute),
            axString(element, kAXValueAttribute),
            axString(element, "AXHelp"),
        ]
        var childTexts: [String] = []
        for child in axChildren(element) {
            let nested = approvalText(child, depth: depth + 1)
            if !nested.isEmpty {
                childTexts.append(nested)
            }
        }
        return ToolCardMatching.collectApprovalText(nodeAttributes: nodeAttributes, childTexts: childTexts)
    }
}
