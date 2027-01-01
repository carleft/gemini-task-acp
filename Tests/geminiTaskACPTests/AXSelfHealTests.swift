import ApplicationServices
import Foundation
import SQLite3

private final class MaybeSentTestDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.01
    let fastPollInterval: TimeInterval = 0.01
    var submitError: Error

    init(submitError: Error) {
        self.submitError = submitError
    }

    func health() -> EnvironmentReport { EnvironmentReport() }
    func currentModelName() -> String? { "Pro" }
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        _ = existingChatUUID
        _ = mountDir
        _ = model
        _ = prompt
        throw submitError
    }
    func observation(chatUUID: String) -> TurnObservation {
        _ = chatUUID
        return TurnObservation(markdown: "", stopVisible: false, byteSize: 0)
    }
    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
        _ = chatUUID
        _ = allow
        _ = expected
        return .success
    }
    func stopConversation(chatUUID: String) -> Bool {
        _ = chatUUID
        return true
    }
}

final class AXSelfHealTests {
    func testToolResolveCoordinatorMatchesImmediatelyWithoutFocus() {
        var invalidated = 0
        var focused = 0
        var waited = 0
        let outcome = ToolResolveCoordinator.ensureTargetChatActive(
            isAlreadyMatched: { true },
            invalidateSidebarCache: { invalidated += 1 },
            focusTarget: { focused += 1; return true },
            waitUntilMatched: { waited += 1; return true }
        )
        XCTAssertEqual(outcome, .matchedImmediately)
        XCTAssertEqual(invalidated, 0)
        XCTAssertEqual(focused, 0)
        XCTAssertEqual(waited, 0)
    }

    func testToolResolveCoordinatorSelfHealsOnMismatch() {
        var steps: [String] = []
        let outcome = ToolResolveCoordinator.ensureTargetChatActive(
            isAlreadyMatched: {
                steps.append("check")
                return false
            },
            invalidateSidebarCache: {
                steps.append("invalidate")
            },
            focusTarget: {
                steps.append("focus")
                return true
            },
            waitUntilMatched: {
                steps.append("wait")
                return true
            }
        )
        XCTAssertEqual(outcome, .focusedAndMatched)
        XCTAssertEqual(steps, ["check", "invalidate", "focus", "wait"])
    }

    func testToolResolveCoordinatorReportsFocusFailureAndStillMismatched() {
        var waited = 0
        let failed = ToolResolveCoordinator.ensureTargetChatActive(
            isAlreadyMatched: { false },
            invalidateSidebarCache: {},
            focusTarget: { false },
            waitUntilMatched: { waited += 1; return true }
        )
        XCTAssertEqual(failed, .focusFailed)
        XCTAssertEqual(waited, 0)

        let mismatched = ToolResolveCoordinator.ensureTargetChatActive(
            isAlreadyMatched: { false },
            invalidateSidebarCache: {},
            focusTarget: { true },
            waitUntilMatched: { false }
        )
        XCTAssertEqual(mismatched, .stillMismatched)
    }

    func testAXCacheClearWindowRefsPreservesLastKnownChatUUID() {
        var cache = LiveGeminiAXDriver.AXCache()
        let dummy = AXUIElementCreateSystemWide()
        cache.window = dummy
        cache.composer = dummy
        cache.modelButton = dummy
        cache.setSelectedChat("c_1111222233334444", button: dummy)

        cache.clearWindowRefs()
        XCTAssertNil(cache.window)
        XCTAssertNil(cache.composer)
        XCTAssertNil(cache.modelButton)
        XCTAssertNil(cache.selectedSidebarButton)
        XCTAssertEqual(cache.selectedChatUUID, "")
        XCTAssertEqual(cache.lastKnownSelectedChatUUID, "c_1111222233334444")

        // Explicit clearLastKnown clears it (e.g. after confirmed new-task transition).
        cache.clearSelectedChat(clearLastKnown: true)
        XCTAssertEqual(cache.lastKnownSelectedChatUUID, "")
    }

    func testNewTaskTransitionResolvePreviousChatStateAndUnknownGuard() {
        // Live selected UUID resolves to .known and is the only basis allowed for .different.
        let liveKnown = NewTaskTransitionEvaluator.resolvePreviousChatState(
            liveSelection: .selected("c_live111122223333"),
            cachedSelectedUUID: "c_stale_cached",
            lastKnownSelectedUUID: "c_stale_last",
            sidebarVisibility: .visible,
            sidebarReadable: true
        )
        XCTAssertEqual(liveKnown.uuid, "c_live111122223333")
        XCTAssertEqual(liveKnown.state, .known)

        // Whitespace-only .selected("   ") MUST resolve to .unknown (neither .known nor .confirmedBlank).
        let whitespaceSelected = NewTaskTransitionEvaluator.resolvePreviousChatState(
            liveSelection: .selected("   "),
            cachedSelectedUUID: "",
            lastKnownSelectedUUID: "",
            sidebarVisibility: .visible,
            sidebarReadable: true
        )
        XCTAssertNil(whitespaceSelected.uuid)
        XCTAssertEqual(whitespaceSelected.state, .unknown)

        // Visible sidebar whose live read failed (.unreadable) MUST NOT fall back to
        // lastKnownSelectedUUID/cachedSelectedUUID as .known (stale ID could falsely pass .different)
        // and MUST NOT resolve to .confirmedBlank.
        let liveFailedWithLastKnown = NewTaskTransitionEvaluator.resolvePreviousChatState(
            liveSelection: .unreadable,
            cachedSelectedUUID: "",
            lastKnownSelectedUUID: "c_aaaabbbbccccdddd",
            sidebarVisibility: .visible,
            sidebarReadable: true
        )
        XCTAssertNil(liveFailedWithLastKnown.uuid)
        XCTAssertEqual(liveFailedWithLastKnown.state, .unknown)

        let liveFailedWithEmptyCaches = NewTaskTransitionEvaluator.resolvePreviousChatState(
            liveSelection: .unreadable,
            cachedSelectedUUID: "",
            lastKnownSelectedUUID: "",
            sidebarVisibility: .visible,
            sidebarReadable: true
        )
        XCTAssertNil(liveFailedWithEmptyCaches.uuid)
        XCTAssertEqual(liveFailedWithEmptyCaches.state, .unknown)

        // Live scan completed with .noneSelected, but lastKnownSelectedUUID is non-empty:
        // active chat may be scrolled off-screen, so resolve to .unknown (neither .known nor .confirmedBlank).
        let noneSelectedWithHistory = NewTaskTransitionEvaluator.resolvePreviousChatState(
            liveSelection: .noneSelected,
            cachedSelectedUUID: "",
            lastKnownSelectedUUID: "c_aaaabbbbccccdddd",
            sidebarVisibility: .visible,
            sidebarReadable: true
        )
        XCTAssertNil(noneSelectedWithHistory.uuid)
        XCTAssertEqual(noneSelectedWithHistory.state, .unknown)

        // Collapsed sidebar must resolve to .unknown even if cached IDs exist.
        let collapsed = NewTaskTransitionEvaluator.resolvePreviousChatState(
            liveSelection: .unreadable,
            cachedSelectedUUID: "c_cached",
            lastKnownSelectedUUID: "c_last",
            sidebarVisibility: .collapsed,
            sidebarReadable: false
        )
        XCTAssertNil(collapsed.uuid)
        XCTAssertEqual(collapsed.state, .unknown)

        // Visible sidebar that failed to provide a container must resolve to .unknown.
        let unreadableContainer = NewTaskTransitionEvaluator.resolvePreviousChatState(
            liveSelection: .noneSelected,
            cachedSelectedUUID: "",
            lastKnownSelectedUUID: "",
            sidebarVisibility: .visible,
            sidebarReadable: false
        )
        XCTAssertNil(unreadableContainer.uuid)
        XCTAssertEqual(unreadableContainer.state, .unknown)

        // Visible & readable sidebar with confirmed .noneSelected and no cached IDs resolves to .confirmedBlank.
        let blank = NewTaskTransitionEvaluator.resolvePreviousChatState(
            liveSelection: .noneSelected,
            cachedSelectedUUID: "",
            lastKnownSelectedUUID: "",
            sidebarVisibility: .visible,
            sidebarReadable: true
        )
        XCTAssertNil(blank.uuid)
        XCTAssertEqual(blank.state, .confirmedBlank)
    }

    func testNewTaskTransitionPreventsStaleTaskModePassAndUnknownSidebar() {
        // Old task mode + empty composer + still selected old chat MUST NOT pass even after 350ms or 2.0s.
        XCTAssertEqual(
            NewTaskTransitionEvaluator.evaluate(
                foundAssignButton: false,
                inTaskModeNow: true,
                wasInTaskModeBefore: true,
                previousComposerStillSameAndValid: true,
                previousChatState: .known,
                sidebarVisibility: .visible,
                sidebarSelection: .same,
                elapsedSincePress: 0.05,
                unknownSidebarElapsed: 0,
                composerEmptyAndNoStop: true
            ),
            .keepWaiting
        )
        XCTAssertEqual(
            NewTaskTransitionEvaluator.evaluate(
                foundAssignButton: false,
                inTaskModeNow: true,
                wasInTaskModeBefore: true,
                previousComposerStillSameAndValid: true,
                previousChatState: .known,
                sidebarVisibility: .visible,
                sidebarSelection: .same,
                elapsedSincePress: 2.0,
                unknownSidebarElapsed: 0,
                composerEmptyAndNoStop: true
            ),
            .keepWaiting
        )
        // Unknown prior chat state + valid reused composer MUST NOT pass via 350ms fallback.
        XCTAssertEqual(
            NewTaskTransitionEvaluator.evaluate(
                foundAssignButton: false,
                inTaskModeNow: true,
                wasInTaskModeBefore: true,
                previousComposerStillSameAndValid: true,
                previousChatState: .unknown,
                sidebarVisibility: .visible,
                sidebarSelection: .unknown,
                elapsedSincePress: 0.80,
                unknownSidebarElapsed: 0.80,
                composerEmptyAndNoStop: true
            ),
            .keepWaiting
        )
        // Composer replacement alone does NOT prove a new chat; sidebar must switch.
        XCTAssertEqual(
            NewTaskTransitionEvaluator.evaluate(
                foundAssignButton: false,
                inTaskModeNow: true,
                wasInTaskModeBefore: true,
                previousComposerStillSameAndValid: false,
                previousChatState: .known,
                sidebarVisibility: .visible,
                sidebarSelection: .same,
                elapsedSincePress: 0.05,
                unknownSidebarElapsed: 0,
                composerEmptyAndNoStop: false
            ),
            .keepWaiting
        )
        // Passes once sidebar selection explicitly switches to a different confirmed chat.
        XCTAssertEqual(
            NewTaskTransitionEvaluator.evaluate(
                foundAssignButton: false,
                inTaskModeNow: true,
                wasInTaskModeBefore: true,
                previousComposerStillSameAndValid: true,
                previousChatState: .known,
                sidebarVisibility: .visible,
                sidebarSelection: .different,
                elapsedSincePress: 0.05,
                unknownSidebarElapsed: 0,
                composerEmptyAndNoStop: false
            ),
            .ready
        )
        // Passes immediately when assign button appears (blank non-task landing).
        XCTAssertEqual(
            NewTaskTransitionEvaluator.evaluate(
                foundAssignButton: true,
                inTaskModeNow: false,
                wasInTaskModeBefore: true,
                previousComposerStillSameAndValid: true,
                previousChatState: .known,
                sidebarVisibility: .visible,
                sidebarSelection: .same,
                elapsedSincePress: 0.01,
                unknownSidebarElapsed: 0,
                composerEmptyAndNoStop: false
            ),
            .ready
        )
        // Passes after 350ms settle fallback ONLY when confirmed blank before press.
        XCTAssertEqual(
            NewTaskTransitionEvaluator.evaluate(
                foundAssignButton: false,
                inTaskModeNow: true,
                wasInTaskModeBefore: true,
                previousComposerStillSameAndValid: true,
                previousChatState: .confirmedBlank,
                sidebarVisibility: .visible,
                sidebarSelection: .unknown,
                elapsedSincePress: 0.36,
                unknownSidebarElapsed: 0,
                composerEmptyAndNoStop: true
            ),
            .ready
        )
    }

    func testNewTaskTransitionFailFastOnPersistentUnknownSidebar() {
        // Known prior chat + sidebar collapsed + reused composer fails fast at 1.5s instead of spinning 5s.
        XCTAssertEqual(
            NewTaskTransitionEvaluator.evaluate(
                foundAssignButton: false,
                inTaskModeNow: true,
                wasInTaskModeBefore: true,
                previousComposerStillSameAndValid: true,
                previousChatState: .known,
                sidebarVisibility: .collapsed,
                sidebarSelection: .unknown,
                elapsedSincePress: 1.55,
                unknownSidebarElapsed: 1.55,
                composerEmptyAndNoStop: true
            ),
            .failFast(reason: "sidebar_collapsed_composer_reused")
        )
        // Known prior chat + visible sidebar read failure + reused composer fails fast with distinct reason.
        XCTAssertEqual(
            NewTaskTransitionEvaluator.evaluate(
                foundAssignButton: false,
                inTaskModeNow: true,
                wasInTaskModeBefore: true,
                previousComposerStillSameAndValid: true,
                previousChatState: .known,
                sidebarVisibility: .visible,
                sidebarSelection: .unknown,
                elapsedSincePress: 1.55,
                unknownSidebarElapsed: 1.55,
                composerEmptyAndNoStop: true
            ),
            .failFast(reason: "sidebar_selection_unreadable_composer_reused")
        )
        // Known prior chat + visible sidebar with .noneSelected keeps waiting before 1.5s,
        // then fails fast with sidebar_none_selected_composer_reused (distinct from unreadable).
        XCTAssertEqual(
            NewTaskTransitionEvaluator.evaluate(
                foundAssignButton: false,
                inTaskModeNow: true,
                wasInTaskModeBefore: true,
                previousComposerStillSameAndValid: true,
                previousChatState: .known,
                sidebarVisibility: .visible,
                sidebarSelection: .noneSelected,
                elapsedSincePress: 1.0,
                unknownSidebarElapsed: 1.0,
                composerEmptyAndNoStop: true
            ),
            .keepWaiting
        )
        XCTAssertEqual(
            NewTaskTransitionEvaluator.evaluate(
                foundAssignButton: false,
                inTaskModeNow: true,
                wasInTaskModeBefore: true,
                previousComposerStillSameAndValid: true,
                previousChatState: .known,
                sidebarVisibility: .visible,
                sidebarSelection: .noneSelected,
                elapsedSincePress: 1.55,
                unknownSidebarElapsed: 1.55,
                composerEmptyAndNoStop: true
            ),
            .failFast(reason: "sidebar_none_selected_composer_reused")
        )
        // Unknown prior chat + reused composer also fails fast instead of waiting 5s.
        XCTAssertEqual(
            NewTaskTransitionEvaluator.evaluate(
                foundAssignButton: false,
                inTaskModeNow: true,
                wasInTaskModeBefore: true,
                previousComposerStillSameAndValid: true,
                previousChatState: .unknown,
                sidebarVisibility: .collapsed,
                sidebarSelection: .unknown,
                elapsedSincePress: 1.55,
                unknownSidebarElapsed: 1.55,
                composerEmptyAndNoStop: true
            ),
            .failFast(reason: "previous_chat_unknown_sidebar_collapsed")
        )
    }

    func testNoDirectAxIsValidOutsideAXPrimitives() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let driverDir = root.appendingPathComponent("Sources/GeminiTaskACPKit/Driver")
        let files = try FileManager.default.contentsOfDirectory(at: driverDir, includingPropertiesForKeys: nil)
        for file in files where file.pathExtension == "swift" && file.lastPathComponent != "AXPrimitives.swift" {
            let source = try String(contentsOf: file, encoding: .utf8)
            XCTAssertFalse(
                source.contains("axIsValid("),
                "\(file.lastPathComponent) must use axIsLiveElement(..., requireVisibleFrame: true) instead of raw axIsValid("
            )
        }
    }

    func testNewTaskSidebarRelationUsesCandidateIDs() {
        let candidates = SidebarLocate.seedCandidateIDs("c_1234567890abcdef")
        XCTAssertEqual(
            NewTaskTransitionEvaluator.sidebarRelation(previousCandidateIDs: candidates, currentSelectedUUID: "1234567890abcdef"),
            .same
        )
        XCTAssertEqual(
            NewTaskTransitionEvaluator.sidebarRelation(previousCandidateIDs: candidates, currentSelectedUUID: "c_1234567890abcdef"),
            .same
        )
        XCTAssertEqual(
            NewTaskTransitionEvaluator.sidebarRelation(previousCandidateIDs: candidates, currentSelectedUUID: "c_ffffffffffffffff"),
            .different
        )
        XCTAssertEqual(
            NewTaskTransitionEvaluator.sidebarRelation(previousCandidateIDs: candidates, currentSelectedUUID: nil),
            .unknown
        )
        XCTAssertEqual(
            NewTaskTransitionEvaluator.sidebarRelation(previousCandidateIDs: candidates, currentSelectedUUID: "   "),
            .unknown
        )
        // Selection-result overload distinguishes .noneSelected from .unreadable and whitespace-only .selected.
        XCTAssertEqual(
            NewTaskTransitionEvaluator.sidebarRelation(previousCandidateIDs: candidates, selectionResult: .selected("1234567890abcdef")),
            .same
        )
        XCTAssertEqual(
            NewTaskTransitionEvaluator.sidebarRelation(previousCandidateIDs: candidates, selectionResult: .selected("c_ffffffffffffffff")),
            .different
        )
        XCTAssertEqual(
            NewTaskTransitionEvaluator.sidebarRelation(previousCandidateIDs: candidates, selectionResult: .selected("   ")),
            .unknown
        )
        XCTAssertEqual(
            NewTaskTransitionEvaluator.sidebarRelation(previousCandidateIDs: candidates, selectionResult: .noneSelected),
            .noneSelected
        )
        XCTAssertEqual(
            NewTaskTransitionEvaluator.sidebarRelation(previousCandidateIDs: candidates, selectionResult: .unreadable),
            .unknown
        )
    }

    func testStaleDialogPolicyNeverDismissesApprovalSheets() throws {
        XCTAssertTrue(StaleDialogPolicy.shouldDismiss(role: "AXWindow", identifier: GeminiAX.sidebarSearchSheetID))
        XCTAssertTrue(StaleDialogPolicy.shouldDismiss(role: "AXWindow", identifier: "open-panel"))
        XCTAssertTrue(StaleDialogPolicy.shouldDismiss(role: "AXMenu", identifier: ""))
        // Approval / confirmation AXSheets MUST NOT be dismissed.
        XCTAssertFalse(StaleDialogPolicy.shouldDismiss(role: "AXSheet", identifier: ""))
        XCTAssertFalse(StaleDialogPolicy.shouldDismiss(role: "AXSheet", identifier: "action-button-2"))
        XCTAssertFalse(StaleDialogPolicy.shouldDismiss(role: "AXDialog", identifier: "tool-approval"))

        // Source-level regression guard: dismissStaleDialogs must not touch AXSheet.
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sessionFile = root.appendingPathComponent("Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+Session.swift")
        let source = try String(contentsOf: sessionFile, encoding: .utf8)
        guard let fnRange = source.range(of: "func dismissStaleDialogs("),
              let nextRange = source.range(of: "private func startNewTaskImpl(", range: fnRange.upperBound..<source.endIndex) else {
            XCTAssertTrue(false, "Expected dismissStaleDialogs and startNewTaskImpl in GeminiAXDriver+Session.swift")
            return
        }
        let body = String(source[fnRange.lowerBound..<nextRange.lowerBound])
        XCTAssertFalse(body.contains("\"AXSheet\""), "dismissStaleDialogs must not cancel AXSheet approval dialogs")
        XCTAssertFalse(body.contains("action-button-2"), "dismissStaleDialogs must not press approval cancel/deny buttons")
    }

    func testFocusSelectionCoordinatorRestoresOnFailureAndDoesNotMutateCache() {
        // deferRestore=true + selection timeout => must NOT update cache, MUST restore sidebar.
        var cacheUpdated = 0
        var restored = 0
        let failed = LiveGeminiAXDriver.FocusSelectionCoordinator.pressAndConfirm(
            deferRestore: true,
            press: { 0 },
            waitUntilSelected: { false },
            updateCache: { cacheUpdated += 1 },
            restoreArtifacts: { restored += 1 }
        )
        XCTAssertEqual(failed, .failed(0))
        XCTAssertEqual(cacheUpdated, 0)
        XCTAssertEqual(restored, 1)

        // deferRestore=true + selection confirmed => updates cache, defers restore to caller.
        cacheUpdated = 0
        restored = 0
        let succeededDeferred = LiveGeminiAXDriver.FocusSelectionCoordinator.pressAndConfirm(
            deferRestore: true,
            press: { 0 },
            waitUntilSelected: { true },
            updateCache: { cacheUpdated += 1 },
            restoreArtifacts: { restored += 1 }
        )
        XCTAssertEqual(succeededDeferred, .selected)
        XCTAssertEqual(cacheUpdated, 1)
        XCTAssertEqual(restored, 0)

        // deferRestore=false + selection confirmed => updates cache AND restores immediately.
        cacheUpdated = 0
        restored = 0
        _ = LiveGeminiAXDriver.FocusSelectionCoordinator.pressAndConfirm(
            deferRestore: false,
            press: { 0 },
            waitUntilSelected: { true },
            updateCache: { cacheUpdated += 1 },
            restoreArtifacts: { restored += 1 }
        )
        XCTAssertEqual(cacheUpdated, 1)
        XCTAssertEqual(restored, 1)
    }

    func testResolveToolImplUsesRequireAppAndAvoidsNestedFocusGuard() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let toolCardFile = root.appendingPathComponent("Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+ToolCard.swift")
        let source = try String(contentsOf: toolCardFile, encoding: .utf8)
        guard let fnRange = source.range(of: "func resolveToolImpl("),
              let nextRange = source.range(of: "func pressDecisionSheet(", range: fnRange.upperBound..<source.endIndex) else {
            XCTAssertTrue(false, "Expected resolveToolImpl and pressDecisionSheet in GeminiAXDriver+ToolCard.swift")
            return
        }
        let body = String(source[fnRange.lowerBound..<nextRange.lowerBound])
        XCTAssertTrue(body.contains("try requireApp()"), "resolveToolImpl must go through requireApp() for display wake")
        XCTAssertTrue(body.contains("focusImplWithoutFocusGuard("), "resolveToolImpl must not nest FocusGuard via focusImpl")
        XCTAssertTrue(body.contains("pressDecisionSheetImpl("), "resolveToolImpl must not nest FocusGuard via pressDecisionSheet")
        XCTAssertFalse(body.contains("self.focusImpl("), "resolveToolImpl must not call focusImpl directly")
    }

    func testComposerWriteCoordinatorRetriesWithCacheInvalidation() {
        var sleeps: [TimeInterval] = []
        var invalidations = 0
        let result = ComposerWriteCoordinator.writeWithRetry(
            maxAttempts: 3,
            backoffSeconds: [0.10, 0.20],
            sleep: { sleeps.append($0) },
            invalidateCache: { invalidations += 1 },
            attemptWrite: { attempt in
                if attempt == 0 {
                    return .init(succeeded: false, axErrorRaw: AXError.invalidUIElement.rawValue, readBackLen: 0)
                }
                return .init(succeeded: true, axErrorRaw: 0, readBackLen: 42)
            }
        )
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(result.attempts, 2)
        XCTAssertEqual(result.lastErrorRaw, 0)
        XCTAssertEqual(result.lastReadBackLen, 42)
        XCTAssertEqual(invalidations, 1)
        XCTAssertEqual(sleeps, [0.10])
    }

    func testComposerWriteCoordinatorReadBackMatchesVerification() {
        XCTAssertTrue(ComposerWriteCoordinator.readBackMatches(expected: "hello", actual: "hello"))
        XCTAssertTrue(ComposerWriteCoordinator.readBackMatches(expected: "  hello \n", actual: "hello"))
        XCTAssertFalse(ComposerWriteCoordinator.readBackMatches(expected: "hello", actual: "stale draft"))
        XCTAssertFalse(ComposerWriteCoordinator.readBackMatches(expected: "hello", actual: ""))

        // Expected empty: only empty (or whitespace-only) actual matches.
        XCTAssertTrue(ComposerWriteCoordinator.readBackMatches(expected: "", actual: ""))
        XCTAssertTrue(ComposerWriteCoordinator.readBackMatches(expected: "   \n", actual: "\t"))
        XCTAssertFalse(ComposerWriteCoordinator.readBackMatches(expected: "", actual: "leftover"))

        // Line endings (CRLF/CR -> LF) and Unicode NFC/NFD normalization.
        XCTAssertTrue(ComposerWriteCoordinator.readBackMatches(expected: "line1\r\nline2\rline3", actual: "line1\nline2\nline3"))
        XCTAssertTrue(ComposerWriteCoordinator.readBackMatches(expected: "caf\u{00E9}", actual: "cafe\u{0301}"))
        XCTAssertEqual(ComposerWriteCoordinator.normalize("  a\r\nb\rcaf\u{0065}\u{0301}  "), "a\nb\ncaf\u{00E9}")

        // Strict equality after normalization: reject truncation, trailing leftovers, and middle tampering.
        let longPrompt = "Please analyze the AX self-healing architecture and verify all edge cases."
        XCTAssertTrue(ComposerWriteCoordinator.readBackMatches(expected: longPrompt, actual: longPrompt))
        XCTAssertFalse(ComposerWriteCoordinator.readBackMatches(expected: longPrompt, actual: "Please analyze the AX"))
        // 90%+ same-prefix truncation must fail (no 80% fuzzy match).
        let truncated90 = String(longPrompt.dropLast(5))
        XCTAssertFalse(ComposerWriteCoordinator.readBackMatches(expected: longPrompt, actual: truncated90))
        // Same prefix + leftover suffix must fail.
        XCTAssertFalse(ComposerWriteCoordinator.readBackMatches(expected: longPrompt, actual: longPrompt + " leftover"))
        // Same prefix & same length with middle character tampered must fail.
        let tamperedMiddle = longPrompt.replacingOccurrences(of: "architecture", with: "architecturX")
        XCTAssertEqual(tamperedMiddle.count, longPrompt.count)
        XCTAssertFalse(ComposerWriteCoordinator.readBackMatches(expected: longPrompt, actual: tamperedMiddle))
        XCTAssertFalse(ComposerWriteCoordinator.readBackMatches(expected: longPrompt, actual: "Different leftover text that happens to be long enough to fool a naive check."))
    }

    func testComposerWriteCoordinatorExhaustsAndReportsError() {
        var sleeps: [TimeInterval] = []
        var invalidations = 0
        let result = ComposerWriteCoordinator.writeWithRetry(
            maxAttempts: 3,
            backoffSeconds: [0.10, 0.20],
            sleep: { sleeps.append($0) },
            invalidateCache: { invalidations += 1 },
            attemptWrite: { _ in
                .init(succeeded: false, axErrorRaw: AXError.cannotComplete.rawValue, readBackLen: 0)
            }
        )
        XCTAssertFalse(result.succeeded)
        XCTAssertEqual(result.attempts, 3)
        XCTAssertEqual(result.lastErrorRaw, AXError.cannotComplete.rawValue)
        XCTAssertEqual(invalidations, 2)
        XCTAssertEqual(sleeps, [0.10, 0.20])
    }

    func testFollowupSendConfirmCoordinatorAvoidsFalsePositiveMaybeSent() {
        var dbChecks = 0
        XCTAssertEqual(
            FollowupSendConfirmCoordinator.evaluate(axConfirmed: true, waitDBConfirmed: { dbChecks += 1; return false }),
            .confirmedByAX
        )
        XCTAssertEqual(dbChecks, 0)

        XCTAssertEqual(
            FollowupSendConfirmCoordinator.evaluate(axConfirmed: false, waitDBConfirmed: { dbChecks += 1; return true }),
            .confirmedByDB
        )
        XCTAssertEqual(dbChecks, 1)

        XCTAssertEqual(
            FollowupSendConfirmCoordinator.evaluate(axConfirmed: false, waitDBConfirmed: { dbChecks += 1; return false }),
            .maybeSent
        )
        XCTAssertEqual(dbChecks, 2)
    }

    func testSendButtonPressCoordinatorNeverDoubleClicksAfterSuccess() {
        var refreshCalls = 0
        var pressCount = 0
        let ok = SendButtonPressCoordinator.pressOnce(
            initial: 1, refresh: { refreshCalls += 1; return 2 }, validate: {}, press: { _ in pressCount += 1; return 0 }
        )
        XCTAssertEqual(ok, .pressedOnce)
        XCTAssertEqual(refreshCalls, 1)
        XCTAssertEqual(pressCount, 1)

        pressCount = 0
        refreshCalls = 0
        let failed = SendButtonPressCoordinator.pressOnce(
            initial: 1, refresh: { refreshCalls += 1; return 2 }, validate: {},
            press: { _ in pressCount += 1; return AXError.cannotComplete.rawValue }
        )
        XCTAssertEqual(failed, .failed(AXError.cannotComplete.rawValue))
        XCTAssertEqual(pressCount, 1)
        XCTAssertEqual(refreshCalls, 1)
    }

    func testSendSelectionGuardBeforeEachPress() throws {
        let followup = SendSelectionGuard.Target.followup(exactChatUUID: "c_target")
        let known = SendSelectionGuard.Target.newTask(initial: .selected("c_target"))
        let blank = SendSelectionGuard.Target.newTask(initial: .noneSelected)

        func exercise(
            _ target: SendSelectionGuard.Target,
            current: SidebarSelectionReadResult,
            afterRefresh: SidebarSelectionReadResult? = nil,
            expectedPresses: [Int],
            rejected: Bool
        ) throws {
            var selection = current
            var cached = true
            var reads = 0
            var presses: [Int] = []
            let check = SendSelectionGuard(
                target: target,
                clearCachedSelection: { cached = false },
                readSelection: {
                    XCTAssertFalse(cached, "A stale selected UUID must not authorize a click")
                    reads += 1
                    return selection
                }
            )
            do {
                let result = try SendButtonPressCoordinator.pressOnce(
                    initial: 1,
                    refresh: {
                        guard let afterRefresh else { return nil }
                        cached = true
                        selection = afterRefresh
                        return 2
                    },
                    validate: check.validate,
                    press: { button in
                        presses.append(button)
                        return 0
                    }
                )
                XCTAssertFalse(rejected)
                XCTAssertEqual(result, .pressedOnce)
            } catch let error as DriverError {
                XCTAssertTrue(rejected)
                XCTAssertEqual(error.message, "Selected conversation changed before sending; aborted to avoid sending to the wrong chat.")
            }
            if rejected && presses.isEmpty {
                XCTAssertEqual(reads, afterRefresh == nil ? 1 : 2)
            } else {
                XCTAssertEqual(reads, 2)
            }
            XCTAssertEqual(presses, expectedPresses)
        }

        for drift in [SidebarSelectionReadResult.selected("other"), .noneSelected, .unreadable] {
            try exercise(followup, current: drift, expectedPresses: [], rejected: true)
            try exercise(followup, current: .selected("c_target"), afterRefresh: drift, expectedPresses: [], rejected: true)
        }
        try exercise(followup, current: .selected("alias"), expectedPresses: [], rejected: true)
        try exercise(followup, current: .selected("c_target"), expectedPresses: [1], rejected: false)
        try exercise(followup, current: .selected("c_target"), afterRefresh: .selected("c_target"), expectedPresses: [2], rejected: false)
        try exercise(known, current: .selected("other"), expectedPresses: [], rejected: true)
        try exercise(known, current: .noneSelected, expectedPresses: [], rejected: true)
        try exercise(known, current: .selected("target"), expectedPresses: [1], rejected: false)
        try exercise(blank, current: .selected("other"), expectedPresses: [], rejected: true)
        try exercise(blank, current: .noneSelected, afterRefresh: .selected("other"), expectedPresses: [], rejected: true)
        try exercise(blank, current: .noneSelected, expectedPresses: [1], rejected: false)
        try exercise(known, current: .unreadable, expectedPresses: [], rejected: true)
        let unreadable = SendSelectionGuard.Target.newTask(initial: .unreadable)
        for first in [SidebarSelectionReadResult.noneSelected, .selected("target"), .unreadable] {
            try exercise(unreadable, current: first, expectedPresses: [], rejected: true)
        }
        try exercise(blank, current: .noneSelected, afterRefresh: .unreadable, expectedPresses: [], rejected: true)
        try exercise(known, current: .selected("target"), afterRefresh: .unreadable, expectedPresses: [], rejected: true)
    }

    func testStopRequiresLiveSelection() {
        for (selection, allowed) in [(SidebarSelectionReadResult.unreadable, false), (.noneSelected, false),
                                     (.selected("other"), false), (.selected("target"), true), (.selected("c_alias"), true)] {
            var presses = 0
            let stopped = StopConversationCoordinator.pressIfSelected(
                candidateIDs: ["c_target", "alias"], selection: selection,
                press: { presses += 1; return true }
            )
            XCTAssertEqual(stopped, allowed)
            XCTAssertEqual(presses, allowed ? 1 : 0)
        }
    }

    func testDisplayWakeCoordinatorRespectsLockScreenAndWakesAsleep() {
        var wakeCalls = 0
        let locked = DisplayWakeCoordinator.ensureDisplayReady(
            isLocked: { true },
            isAsleep: { true },
            wake: { wakeCalls += 1 },
            waitUntilAwake: { true }
        )
        XCTAssertEqual(locked, .screenLocked)
        XCTAssertEqual(wakeCalls, 0)

        let woke = DisplayWakeCoordinator.ensureDisplayReady(
            isLocked: { false },
            isAsleep: { true },
            wake: { wakeCalls += 1 },
            waitUntilAwake: { true }
        )
        XCTAssertEqual(woke, .wokeUp)
        XCTAssertEqual(wakeCalls, 1)

        let ready = DisplayWakeCoordinator.ensureDisplayReady(
            isLocked: { false },
            isAsleep: { false },
            wake: { wakeCalls += 1 },
            waitUntilAwake: { true }
        )
        XCTAssertEqual(ready, .ready)
        XCTAssertEqual(wakeCalls, 1)
    }

    func testAXTimeoutErrorAndHealthTracker() {
        for timeoutErr: AXError in [.cannotComplete, .failure, .notImplemented] {
            XCTAssertTrue(axIsTimeoutError(timeoutErr), "Expected timeout error for \(timeoutErr)")
        }
        for nonTimeoutErr: AXError in [
            .success,
            .invalidUIElement,
            .apiDisabled,
            .attributeUnsupported,
            .actionUnsupported,
            .noValue,
            .parameterizedAttributeUnsupported,
            .illegalArgument,
            .invalidUIElementObserver,
            .notificationUnsupported,
            .notificationAlreadyRegistered,
            .notificationNotRegistered,
            .notEnoughPrecision,
        ] {
            XCTAssertFalse(axIsTimeoutError(nonTimeoutErr), "Expected non-timeout error for \(nonTimeoutErr)")
        }

        var tracker = AXHealthTracker(slowThresholdMs: 5_000, slowStreakThreshold: 2)
        XCTAssertEqual(tracker.record(elapsedMs: 1_200, timedOut: false), .none)
        XCTAssertEqual(tracker.record(elapsedMs: 5_500, timedOut: false), .none)
        XCTAssertEqual(tracker.record(elapsedMs: 6_000, timedOut: false), .clearCacheAndWarn(streak: 2))
        XCTAssertEqual(tracker.record(elapsedMs: 300, timedOut: false), .none)
        XCTAssertEqual(tracker.consecutiveSlowOrTimeout, 0)
        XCTAssertEqual(tracker.record(elapsedMs: 1_000, timedOut: true), .clearCacheAndWarn(streak: 1))
    }

    func testSendConfirmSignalEvaluatorRejectsGhostComposerWithoutExtraEvidence() {
        // stop_button or DB new user row always confirms immediately.
        XCTAssertTrue(SendConfirmSignalEvaluator.isConfirmed(
            stopButtonVisible: true,
            dbNewUserRowConfirmed: false,
            hasText: true,
            hasAttachments: false,
            attachmentChipsDropped: false,
            composerStatus: .emptyPotentiallyGhost,
            sendButtonDisabled: false
        ))
        XCTAssertTrue(SendConfirmSignalEvaluator.isConfirmed(
            stopButtonVisible: false,
            dbNewUserRowConfirmed: true,
            hasText: true,
            hasAttachments: false,
            attachmentChipsDropped: false,
            composerStatus: .unreadable,
            sendButtonDisabled: false
        ))

        // Pure attachment send confirms when attachment chips drop.
        XCTAssertTrue(SendConfirmSignalEvaluator.isConfirmed(
            stopButtonVisible: false,
            dbNewUserRowConfirmed: false,
            hasText: false,
            hasAttachments: true,
            attachmentChipsDropped: true,
            composerStatus: .unreadable,
            sendButtonDisabled: false
        ))
        XCTAssertFalse(SendConfirmSignalEvaluator.isConfirmed(
            stopButtonVisible: false,
            dbNewUserRowConfirmed: false,
            hasText: false,
            hasAttachments: true,
            attachmentChipsDropped: false,
            composerStatus: .emptyAttachedVerified,
            sendButtonDisabled: true
        ))

        // Ghost composer or unreadable composer MUST NOT confirm even if send button looks disabled.
        XCTAssertFalse(SendConfirmSignalEvaluator.isConfirmed(
            stopButtonVisible: false,
            dbNewUserRowConfirmed: false,
            hasText: true,
            hasAttachments: false,
            attachmentChipsDropped: false,
            composerStatus: .emptyPotentiallyGhost,
            sendButtonDisabled: true
        ))
        XCTAssertFalse(SendConfirmSignalEvaluator.isConfirmed(
            stopButtonVisible: false,
            dbNewUserRowConfirmed: false,
            hasText: true,
            hasAttachments: false,
            attachmentChipsDropped: false,
            composerStatus: .unreadable,
            sendButtonDisabled: true
        ))
        XCTAssertFalse(SendConfirmSignalEvaluator.isConfirmed(
            stopButtonVisible: false,
            dbNewUserRowConfirmed: false,
            hasText: true,
            hasAttachments: false,
            attachmentChipsDropped: false,
            composerStatus: .nonEmpty,
            sendButtonDisabled: true
        ))

        // Attached verified empty composer alone (send button still enabled) must NOT confirm.
        XCTAssertFalse(SendConfirmSignalEvaluator.isConfirmed(
            stopButtonVisible: false,
            dbNewUserRowConfirmed: false,
            hasText: true,
            hasAttachments: false,
            attachmentChipsDropped: false,
            composerStatus: .emptyAttachedVerified,
            sendButtonDisabled: false
        ))
        // Attached verified empty composer + send button disabled confirms.
        XCTAssertTrue(SendConfirmSignalEvaluator.isConfirmed(
            stopButtonVisible: false,
            dbNewUserRowConfirmed: false,
            hasText: true,
            hasAttachments: false,
            attachmentChipsDropped: false,
            composerStatus: .emptyAttachedVerified,
            sendButtonDisabled: true
        ))
    }

    func testNewChatSendConfirmSemanticsWithStore() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ax-selfheal-newchat-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let storeURL = tmpDir.appendingPathComponent("ChatInfo2.store")
        func execSQL(_ sql: String) throws {
            var db: OpaquePointer?
            guard sqlite3_open(storeURL.path, &db) == SQLITE_OK, let db else {
                if let db { sqlite3_close(db) }
                throw NSError(domain: "AXSelfHealTests", code: 1)
            }
            defer { sqlite3_close(db) }
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
                throw NSError(domain: "AXSelfHealTests", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db)),
                ])
            }
        }

        let nowRef = Date().timeIntervalSinceReferenceDate
        try execSQL("""
        PRAGMA journal_mode=WAL;
        CREATE TABLE ZCHATINFOSTOREDMODEL (
          Z_PK INTEGER PRIMARY KEY,
          Z_ENT INTEGER,
          Z_OPT INTEGER,
          ZLASTUPDATEDTIME REAL,
          ZCHATUUID TEXT,
          ZROBINCONVERSATIONID TEXT,
          ZENCRYPTEDPROTOBYTES BLOB
        );
        CREATE TABLE ZCHATMESSAGESTOREDMODEL (
          Z_PK INTEGER PRIMARY KEY,
          Z_OPT INTEGER,
          ZCHATUUID TEXT,
          ZISUSERTURN INTEGER,
          ZMESSAGEINDEX INTEGER,
          ZBYTESIZE INTEGER,
          ZMESSAGEUUID TEXT,
          ZHASTASKARTIFACTS INTEGER,
          ZCREATEDTIME REAL,
          ZENCRYPTEDPROTOBYTES BLOB
        );
        INSERT INTO ZCHATINFOSTOREDMODEL (Z_PK, Z_ENT, Z_OPT, ZLASTUPDATEDTIME, ZCHATUUID, ZROBINCONVERSATIONID)
          VALUES (1, 1, 2, \(nowRef - 100), 'c_old_nonempty', '');
        INSERT INTO ZCHATINFOSTOREDMODEL (Z_PK, Z_ENT, Z_OPT, ZLASTUPDATEDTIME, ZCHATUUID, ZROBINCONVERSATIONID)
          VALUES (2, 1, 1, \(nowRef - 50), 'c_empty_placeholder', '');
        INSERT INTO ZCHATMESSAGESTOREDMODEL
          (Z_PK, Z_OPT, ZCHATUUID, ZISUSERTURN, ZMESSAGEINDEX, ZBYTESIZE, ZMESSAGEUUID, ZHASTASKARTIFACTS, ZCREATEDTIME, ZENCRYPTEDPROTOBYTES)
          VALUES (10, 1, 'c_old_nonempty', 1, 0, 1, 'm10', 0, \(nowRef - 100), X'01');
        """)

        let chatStore = PersistentChatStore(pathProvider: { storeURL.path })
        let driver = LiveGeminiAXDriver(chatStore: chatStore)
        let beforeSnapshot = try driver.snapshotStoreBeforeNewChat().bindingSnapshot
        let sendStartedAt = Date()
        let minCreated = NewChatBindingSupport.minCreatedTimestamp(turnStartedAt: sendStartedAt)

        // 1. axConfirmed == true -> confirmedByAX without waiting on DB.
        var dbChecks = 0
        let axOK = FollowupSendConfirmCoordinator.evaluate(axConfirmed: true) {
            dbChecks += 1
            return driver.hasNewEligibleUserRow(before: beforeSnapshot, minCreatedTimestamp: minCreated)
        }
        XCTAssertEqual(axOK, .confirmedByAX)
        XCTAssertEqual(dbChecks, 0)

        // 2. axConfirmed == false + no new user row -> DB timeout -> maybeSent.
        let timedOutOutcome = FollowupSendConfirmCoordinator.evaluate(axConfirmed: false) {
            driver.hasNewEligibleUserRow(before: beforeSnapshot, minCreatedTimestamp: minCreated)
        }
        XCTAssertEqual(timedOutOutcome, .maybeSent)

        // 3. axConfirmed == false + new user row ONLY on old non-empty chat -> still ineligible -> maybeSent.
        try execSQL("""
        INSERT INTO ZCHATMESSAGESTOREDMODEL
          (Z_PK, Z_OPT, ZCHATUUID, ZISUSERTURN, ZMESSAGEINDEX, ZBYTESIZE, ZMESSAGEUUID, ZHASTASKARTIFACTS, ZCREATEDTIME, ZENCRYPTEDPROTOBYTES)
          VALUES (11, 1, 'c_old_nonempty', 1, 1, 1, 'm11', 0, \(nowRef), X'01');
        """)
        XCTAssertFalse(driver.hasNewEligibleUserRow(before: beforeSnapshot, minCreatedTimestamp: minCreated))
        let oldChatOnlyOutcome = FollowupSendConfirmCoordinator.evaluate(axConfirmed: false) {
            driver.hasNewEligibleUserRow(before: beforeSnapshot, minCreatedTimestamp: minCreated)
        }
        XCTAssertEqual(oldChatOnlyOutcome, .maybeSent)

        // 4. axConfirmed == false + DB hits pre-existing empty placeholder chat -> confirmedByDB.
        try execSQL("""
        INSERT INTO ZCHATMESSAGESTOREDMODEL
          (Z_PK, Z_OPT, ZCHATUUID, ZISUSERTURN, ZMESSAGEINDEX, ZBYTESIZE, ZMESSAGEUUID, ZHASTASKARTIFACTS, ZCREATEDTIME, ZENCRYPTEDPROTOBYTES)
          VALUES (12, 1, 'c_empty_placeholder', 1, 0, 1, 'm12', 0, \(nowRef), X'01');
        """)
        XCTAssertTrue(driver.hasNewEligibleUserRow(before: beforeSnapshot, minCreatedTimestamp: minCreated))
        let placeholderOutcome = FollowupSendConfirmCoordinator.evaluate(axConfirmed: false) {
            driver.hasNewEligibleUserRow(before: beforeSnapshot, minCreatedTimestamp: minCreated)
        }
        XCTAssertEqual(placeholderOutcome, .confirmedByDB)

        // 5. axConfirmed == false + DB hits brand-new chat row -> confirmedByDB.
        let beforeBrandNew = try driver.snapshotStoreBeforeNewChat().bindingSnapshot
        XCTAssertFalse(driver.hasNewEligibleUserRow(before: beforeBrandNew, minCreatedTimestamp: minCreated))
        try execSQL("""
        INSERT INTO ZCHATINFOSTOREDMODEL (Z_PK, Z_ENT, Z_OPT, ZLASTUPDATEDTIME, ZCHATUUID, ZROBINCONVERSATIONID)
          VALUES (3, 1, 2, \(nowRef), 'c_brand_new', '');
        INSERT INTO ZCHATMESSAGESTOREDMODEL
          (Z_PK, Z_OPT, ZCHATUUID, ZISUSERTURN, ZMESSAGEINDEX, ZBYTESIZE, ZMESSAGEUUID, ZHASTASKARTIFACTS, ZCREATEDTIME, ZENCRYPTEDPROTOBYTES)
          VALUES (13, 1, 'c_brand_new', 1, 0, 1, 'm13', 0, \(nowRef), X'01');
        """)
        XCTAssertTrue(driver.hasNewEligibleUserRow(before: beforeBrandNew, minCreatedTimestamp: minCreated))
        let brandNewOutcome = FollowupSendConfirmCoordinator.evaluate(axConfirmed: false) {
            driver.hasNewEligibleUserRow(before: beforeBrandNew, minCreatedTimestamp: minCreated)
        }
        XCTAssertEqual(brandNewOutcome, .confirmedByDB)
    }

    private static let fastToolCardTimings = ToolCardResolveTimings(
        matchTimeout: 0.05,
        matchIntervalUs: 2_000,
        cardRenderTimeout: 0.05,
        cardRenderIntervalUs: 2_000,
        buttonEnableTimeout: 0.05,
        buttonEnableIntervalUs: 2_000
    )

    private static func testWaitUntil(_ timeout: TimeInterval, intervalUs: useconds_t, body: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if body() { return true }
            usleep(intervalUs)
        }
        return body()
    }

    func testToolCardResolveRunnerFullSelfHealFlow() {
        var events: [String] = []
        var matchPollCount = 0
        var cardPollCount = 0
        var enablePollCount = 0
        var healthReports: [(elapsedMs: Int, timedOut: Bool)] = []
        var cacheSelectedUUID = "c_other"

        let ops = ToolCardResolveOps<String, String>(
            isChatMatched: { uuid in
                events.append("isChatMatched:\(uuid)")
                return false
            },
            invalidateSidebarCache: {
                events.append("invalidateSidebarCache")
                cacheSelectedUUID = ""
            },
            focusTarget: { uuid in
                events.append("focusTarget:\(uuid)")
                return (true, "scroll-artifact-1")
            },
            refreshAndCheckChatMatched: { uuid in
                matchPollCount += 1
                events.append("refreshMatch:\(matchPollCount)")
                if matchPollCount >= 2 {
                    cacheSelectedUUID = uuid
                    return true
                }
                return false
            },
            refreshWindowAfterMatch: {
                events.append("refreshWindowAfterMatch")
            },
            isAgentViewActive: { false },
            scanCards: {
                events.append("scanCards")
                return ToolCardScanOutcome(hasCard: false, allowButton: nil, denyButton: nil, detail: "card-not-found:s0/c0/o0")
            },
            refreshAndScanCards: {
                cardPollCount += 1
                events.append("refreshScanCards:\(cardPollCount)")
                if cardPollCount >= 2 {
                    return ToolCardScanOutcome(hasCard: true, allowButton: "allow-btn", denyButton: "deny-btn", detail: "ok")
                }
                return ToolCardScanOutcome(hasCard: false, allowButton: nil, denyButton: nil, detail: "card-not-found:s0/c0/o0")
            },
            isButtonEnabled: { btn in
                enablePollCount += 1
                events.append("isEnabled:\(btn):\(enablePollCount)")
                return enablePollCount >= 2
            },
            pressButton: { btn in
                events.append("press:\(btn)")
                return .success
            },
            pressDecisionSheet: {
                events.append("pressDecisionSheet")
            },
            restoreFocusArtifacts: { artifact in
                events.append("restore:\(artifact)")
            },
            recordHealth: { elapsedMs, timedOut in
                healthReports.append((elapsedMs, timedOut))
                events.append("recordHealth:timedOut=\(timedOut)")
            },
            waitUntil: Self.testWaitUntil
        )

        let result = ToolCardResolveRunner.run(
            chatUUID: "c_target",
            allow: true,
            timings: Self.fastToolCardTimings,
            ops: ops
        )
        XCTAssertEqual(result, .success)
        XCTAssertEqual(cacheSelectedUUID, "c_target")
        XCTAssertEqual(healthReports.count, 1)
        XCTAssertEqual(healthReports[0].timedOut, false)
        // Verify strict ordering: invalidate BEFORE focus, restore AFTER pressDecisionSheet.
        XCTAssertEqual(events, [
            "isChatMatched:c_target",
            "invalidateSidebarCache",
            "focusTarget:c_target",
            "refreshMatch:1",
            "refreshMatch:2",
            "refreshWindowAfterMatch",
            "scanCards",
            "refreshScanCards:1",
            "refreshScanCards:2",
            "isEnabled:allow-btn:1",
            "isEnabled:allow-btn:2",
            "press:allow-btn",
            "pressDecisionSheet",
            "restore:scroll-artifact-1",
            "recordHealth:timedOut=false",
        ])
    }

    func testToolCardResolveRunnerFocusFailureAndWaitUntilMatchedTimeout() {
        // 1. focusTarget fails -> returns chat-mismatch:focus-failed, no wait, no scan, no restore, no cache write.
        var events: [String] = []
        var cacheSelectedUUID = "c_old"
        let focusFailedOps = ToolCardResolveOps<String, String>(
            isChatMatched: { _ in events.append("check"); return false },
            invalidateSidebarCache: { events.append("invalidate"); cacheSelectedUUID = "" },
            focusTarget: { _ in events.append("focus"); return (false, nil) },
            refreshAndCheckChatMatched: { _ in events.append("wait"); return false },
            refreshWindowAfterMatch: { events.append("refreshWin") },
            isAgentViewActive: { false },
            scanCards: { events.append("scan"); return ToolCardScanOutcome(hasCard: false, allowButton: nil, denyButton: nil, detail: "none") },
            refreshAndScanCards: { nil },
            isButtonEnabled: { _ in true },
            pressButton: { _ in .success },
            pressDecisionSheet: { events.append("sheet") },
            restoreFocusArtifacts: { _ in events.append("restore") },
            recordHealth: { _, _ in events.append("health") },
            waitUntil: Self.testWaitUntil
        )
        XCTAssertEqual(
            ToolCardResolveRunner.run(chatUUID: "c_target", allow: true, timings: Self.fastToolCardTimings, ops: focusFailedOps),
            .failure("chat-mismatch:focus-failed")
        )
        XCTAssertEqual(cacheSelectedUUID, "")
        XCTAssertEqual(events, ["check", "invalidate", "focus", "health"])

        // 2. waitUntilMatched times out -> restores sidebar artifacts, does NOT update cache.
        events = []
        var restoredCount = 0
        let waitTimeoutOps = ToolCardResolveOps<String, String>(
            isChatMatched: { _ in false },
            invalidateSidebarCache: { cacheSelectedUUID = "" },
            focusTarget: { _ in (true, "artifact-timeout") },
            refreshAndCheckChatMatched: { _ in false },
            refreshWindowAfterMatch: {},
            isAgentViewActive: { false },
            scanCards: { events.append("scan"); return ToolCardScanOutcome(hasCard: false, allowButton: nil, denyButton: nil, detail: "none") },
            refreshAndScanCards: { nil },
            isButtonEnabled: { _ in true },
            pressButton: { _ in .success },
            pressDecisionSheet: {},
            restoreFocusArtifacts: { _ in restoredCount += 1; events.append("restore") },
            recordHealth: { _, _ in events.append("health") },
            waitUntil: Self.testWaitUntil
        )
        XCTAssertEqual(
            ToolCardResolveRunner.run(chatUUID: "c_target", allow: true, timings: Self.fastToolCardTimings, ops: waitTimeoutOps),
            .failure("chat-mismatch")
        )
        XCTAssertEqual(cacheSelectedUUID, "")
        XCTAssertEqual(restoredCount, 1)
        XCTAssertEqual(events, ["restore", "health"])

        // 3. waitUntilMatched times out while agent view is active -> chat-mismatch:agent-view.
        var agentViewOps = waitTimeoutOps
        agentViewOps.isAgentViewActive = { true }
        XCTAssertEqual(
            ToolCardResolveRunner.run(chatUUID: "c_target", allow: true, timings: Self.fastToolCardTimings, ops: agentViewOps),
            .failure("chat-mismatch:agent-view")
        )
        XCTAssertEqual(restoredCount, 2)
    }

    func testToolCardResolveRunnerCardMissingButtonDisabledAndPressErrors() {
        // 1. Card missing after chat switch -> waits cardRenderTimeout then fails & restores.
        var restored = 0
        var refreshScans = 0
        let missingCardOps = ToolCardResolveOps<String, String>(
            isChatMatched: { _ in false },
            invalidateSidebarCache: {},
            focusTarget: { _ in (true, "art") },
            refreshAndCheckChatMatched: { _ in true },
            refreshWindowAfterMatch: {},
            isAgentViewActive: { false },
            scanCards: { ToolCardScanOutcome(hasCard: false, allowButton: nil, denyButton: nil, detail: "card-not-found:s0/c0/o0") },
            refreshAndScanCards: {
                refreshScans += 1
                return ToolCardScanOutcome(hasCard: false, allowButton: nil, denyButton: nil, detail: "card-not-found:s0/c0/o0")
            },
            isButtonEnabled: { _ in true },
            pressButton: { _ in .success },
            pressDecisionSheet: {},
            restoreFocusArtifacts: { _ in restored += 1 },
            recordHealth: { _, _ in },
            waitUntil: Self.testWaitUntil
        )
        XCTAssertEqual(
            ToolCardResolveRunner.run(chatUUID: "c_target", allow: true, timings: Self.fastToolCardTimings, ops: missingCardOps),
            .failure("card-not-found:s0/c0/o0")
        )
        XCTAssertGreaterThan(refreshScans, 0)
        XCTAssertEqual(restored, 1)

        // 2. Button remains disabled -> returns button-disabled without pressing, restores artifacts.
        var pressed = 0
        var disabledOps = missingCardOps
        disabledOps.scanCards = { ToolCardScanOutcome(hasCard: true, allowButton: "allow", denyButton: "deny", detail: "ok") }
        disabledOps.isButtonEnabled = { _ in false }
        disabledOps.pressButton = { _ in pressed += 1; return .success }
        XCTAssertEqual(
            ToolCardResolveRunner.run(chatUUID: "c_target", allow: false, timings: Self.fastToolCardTimings, ops: disabledOps),
            .failure("button-disabled")
        )
        XCTAssertEqual(pressed, 0)
        XCTAssertEqual(restored, 2)

        // 3. Press timeout (.cannotComplete / .failure) -> reports timedOut=true, skips decisionSheet, restores.
        var decisionSheets = 0
        var recordedTimedOut: [Bool] = []
        var pressTimeoutOps = disabledOps
        pressTimeoutOps.isButtonEnabled = { _ in true }
        pressTimeoutOps.pressButton = { _ in .cannotComplete }
        pressTimeoutOps.pressDecisionSheet = { decisionSheets += 1 }
        pressTimeoutOps.recordHealth = { _, timedOut in recordedTimedOut.append(timedOut) }
        XCTAssertEqual(
            ToolCardResolveRunner.run(chatUUID: "c_target", allow: true, timings: Self.fastToolCardTimings, ops: pressTimeoutOps),
            ToolCardResolveResult(
                ok: false,
                reason: "ax-press-failed:axErr=\(AXError.cannotComplete.rawValue)",
                pressAttempted: true
            )
        )
        XCTAssertEqual(decisionSheets, 0)
        XCTAssertEqual(recordedTimedOut, [true])
        XCTAssertEqual(restored, 3)

        // 4. Press non-timeout error (.actionUnsupported) -> reports timedOut=false, skips decisionSheet, restores.
        pressTimeoutOps.pressButton = { _ in .actionUnsupported }
        XCTAssertEqual(
            ToolCardResolveRunner.run(chatUUID: "c_target", allow: true, timings: Self.fastToolCardTimings, ops: pressTimeoutOps),
            ToolCardResolveResult(
                ok: false,
                reason: "ax-press-failed:axErr=\(AXError.actionUnsupported.rawValue)",
                pressAttempted: true
            )
        )
        XCTAssertEqual(decisionSheets, 0)
        XCTAssertEqual(recordedTimedOut, [true, false])
        XCTAssertEqual(restored, 4)
    }

    func testToolCardResolveRunnerAlreadyMatchedFastPath() {
        var events: [String] = []
        let fastOps = ToolCardResolveOps<String, String>(
            isChatMatched: { _ in events.append("isChatMatched"); return true },
            invalidateSidebarCache: { events.append("invalidate") },
            focusTarget: { _ in events.append("focus"); return (true, "art") },
            refreshAndCheckChatMatched: { _ in events.append("refreshMatch"); return true },
            refreshWindowAfterMatch: { events.append("refreshWin") },
            isAgentViewActive: { false },
            scanCards: {
                events.append("scanCards")
                return ToolCardScanOutcome(hasCard: true, allowButton: "allow", denyButton: "deny", detail: "ok")
            },
            refreshAndScanCards: { events.append("refreshScan"); return nil },
            isButtonEnabled: { _ in true },
            pressButton: { btn in events.append("press:\(btn)"); return .success },
            pressDecisionSheet: { events.append("pressDecisionSheet") },
            restoreFocusArtifacts: { _ in events.append("restore") },
            recordHealth: { _, timedOut in events.append("health:\(timedOut)") },
            waitUntil: Self.testWaitUntil
        )
        XCTAssertEqual(
            ToolCardResolveRunner.run(chatUUID: "c_target", allow: false, timings: Self.fastToolCardTimings, ops: fastOps),
            .success
        )
        XCTAssertEqual(events, ["isChatMatched", "scanCards", "press:deny", "pressDecisionSheet", "health:false"])

        // Fast path with missing card must NOT spin refreshAndScanCards since didSwitchChat == false.
        events = []
        var missingFastOps = fastOps
        missingFastOps.scanCards = {
            events.append("scanCards")
            return ToolCardScanOutcome(hasCard: false, allowButton: nil, denyButton: nil, detail: "card-not-found:s0/c0/o0")
        }
        XCTAssertEqual(
            ToolCardResolveRunner.run(chatUUID: "c_target", allow: true, timings: Self.fastToolCardTimings, ops: missingFastOps),
            .failure("card-not-found:s0/c0/o0")
        )
        XCTAssertEqual(events, ["isChatMatched", "scanCards", "health:false"])
    }

    func testFocusGuardRestoresKeyboardFocusAndGeminiVisibility() {
        let prev: pid_t = 10
        let gemini: pid_t = 42
        let guardr = FocusGuard(enabled: true)
        var activated: [pid_t] = []
        var restoredFocusCount = 0
        var restoredGeminiStates: [(pid_t, GeminiWindowVisibilityState)] = []
        let dummyFocused = AXUIElementCreateSystemWide()
        var lookups = 0
        guardr.frontmostPIDProvider = {
            lookups += 1
            if lookups == 1 { return prev }
            return lookups == 2 ? gemini : prev
        }
        guardr.activatePIDHandler = { activated.append($0) }
        guardr.focusedElementProvider = { pid in pid == prev ? dummyFocused : nil }
        guardr.restoreFocusedElementHandler = { _ in restoredFocusCount += 1 }
        guardr.geminiWindowStateProvider = { _ in GeminiWindowVisibilityState(wasHidden: false, wasMinimized: true) }
        guardr.restoreGeminiWindowStateHandler = { pid, state in restoredGeminiStates.append((pid, state)) }

        guardr.withPreservedFocus(geminiPID: gemini, label: "t", settleMs: 0) {}

        XCTAssertEqual(activated, [prev])
        XCTAssertEqual(restoredFocusCount, 1)
        XCTAssertEqual(restoredGeminiStates.count, 1)
        XCTAssertEqual(restoredGeminiStates[0].0, gemini)
        XCTAssertEqual(restoredGeminiStates[0].1, GeminiWindowVisibilityState(wasHidden: false, wasMinimized: true))
    }

    func testAcpServerSurfacesMaybeSentInJsonRpcErrorData() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("acp-maybesent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = SessionStore(directory: tmpDir.appendingPathComponent("state"), environment: [:])
        let transport = RecordingTransport()
        let driver = MaybeSentTestDriver(
            submitError: DriverError(message: "MAYBE_SENT: unconfirmed follow-up", maybeSent: true)
        )
        let server = AcpSessionServer(driver: driver, sessions: store, mock: true, transport: transport, environment: [:])
        server.handle(["id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
        server.handle(["id": 2, "method": "session/new", "params": ["cwd": tmpDir.path]])
        guard let newRes = transport.response(id: 2)?["result"] as? [String: Any],
              let sessionId = newRes["sessionId"] as? String else {
            XCTAssertTrue(false, "Expected sessionId from session/new")
            return
        }
        server.handle([
            "id": 3,
            "method": "session/prompt",
            "params": [
                "sessionId": sessionId,
                "prompt": [["type": "text", "text": "hello"]],
            ],
        ])
        guard let errResp = transport.waitForResponse(id: 3, timeout: 3.0),
              let errorObj = errResp["error"] as? [String: Any],
              let dataObj = errorObj["data"] as? [String: Any] else {
            XCTAssertTrue(false, "Expected JSON-RPC error with structured data for MAYBE_SENT")
            return
        }
        XCTAssertEqual(errorObj["code"] as? Int, -32603)
        XCTAssertEqual(dataObj["maybeSent"] as? Bool, true)
        XCTAssertEqual(dataObj["code"] as? String, "MAYBE_SENT")

        server.handle(["id": 5, "method": "session/new", "params": ["cwd": tmpDir.path]])
        guard let fresh = (transport.response(id: 5)?["result"] as? [String: Any])?["sessionId"] as? String
        else { XCTFail("missing fresh session"); return }
        // A non-maybeSent error must NOT attach maybeSent data.
        driver.submitError = DriverError(message: "写入任务输入框失败 (axErr=-25204)", maybeSent: false)
        server.handle([
            "id": 4,
            "method": "session/prompt",
            "params": [
                "sessionId": fresh,
                "prompt": [["type": "text", "text": "hello again"]],
            ],
        ])
        guard let plainResp = transport.waitForResponse(id: 4, timeout: 3.0),
              let plainError = plainResp["error"] as? [String: Any] else {
            XCTAssertTrue(false, "Expected JSON-RPC error for normal failure")
            return
        }
        XCTAssertNil(plainError["data"])
    }

    func testDriverErrorMaybeSentDefaultAndExplicit() {
        let normal = DriverError(message: "plain")
        XCTAssertFalse(normal.maybeSent)
        let maybe = DriverError(message: "MAYBE_SENT: unconfirmed", maybeSent: true)
        XCTAssertTrue(maybe.maybeSent)
    }

    func testCachedComposerValidationRejectsGhostAndSupportsWindowFallback() {
        // 1. Live cached composer belonging to content and matching current composer hits cache without clearing.
        var cleared = 0
        var stored: [String] = []
        let hit = CachedAXValidation.resolveComposer(
            cached: "composer-live",
            contentIsWindow: false,
            isLive: { _ in true },
            belongsToContent: { $0 == "composer-live" },
            belongsToWindow: { _ in true },
            findInContent: { "composer-live" },
            findInWindow: { "composer-window" },
            isSame: ==,
            clearCache: { cleared += 1 },
            storeCache: { stored.append($0) }
        )
        XCTAssertEqual(hit, "composer-live")
        XCTAssertEqual(cleared, 0)
        XCTAssertEqual(stored, [])

        // 2. Live ghost composer (visible frame, but detached from content) is rejected, cache cleared, and new node stored.
        cleared = 0
        stored = []
        let ghostReplaced = CachedAXValidation.resolveComposer(
            cached: "composer-ghost",
            contentIsWindow: false,
            isLive: { _ in true },
            belongsToContent: { $0 == "composer-real" },
            belongsToWindow: { _ in false },
            findInContent: { "composer-real" },
            findInWindow: { nil },
            isSame: ==,
            clearCache: { cleared += 1 },
            storeCache: { stored.append($0) }
        )
        XCTAssertEqual(ghostReplaced, "composer-real")
        XCTAssertEqual(cleared, 1)
        XCTAssertEqual(stored, ["composer-real"])

        // 3. Fallback branch (content != window, content has no composer): valid window composer hits cache.
        cleared = 0
        stored = []
        let fallbackHit = CachedAXValidation.resolveComposer(
            cached: "composer-win",
            contentIsWindow: false,
            isLive: { _ in true },
            belongsToContent: { _ in false },
            belongsToWindow: { $0 == "composer-win" },
            findInContent: { nil },
            findInWindow: { "composer-win" },
            isSame: ==,
            clearCache: { cleared += 1 },
            storeCache: { stored.append($0) }
        )
        XCTAssertEqual(fallbackHit, "composer-win")
        XCTAssertEqual(cleared, 0)
        XCTAssertEqual(stored, [])

        // 4. Fallback branch with ghost node: clears cache and returns current window composer.
        cleared = 0
        stored = []
        let fallbackGhost = CachedAXValidation.resolveComposer(
            cached: "composer-ghost",
            contentIsWindow: false,
            isLive: { _ in true },
            belongsToContent: { _ in false },
            belongsToWindow: { $0 == "composer-win" },
            findInContent: { nil },
            findInWindow: { "composer-win" },
            isSame: ==,
            clearCache: { cleared += 1 },
            storeCache: { stored.append($0) }
        )
        XCTAssertEqual(fallbackGhost, "composer-win")
        XCTAssertEqual(cleared, 1)
        XCTAssertEqual(stored, ["composer-win"])

        // 5. content == window and no composer found: does not call findInWindow, clears cache, returns nil.
        cleared = 0
        stored = []
        var windowScans = 0
        let missing = CachedAXValidation.resolveComposer(
            cached: "composer-ghost",
            contentIsWindow: true,
            isLive: { _ in true },
            belongsToContent: { _ in true },
            belongsToWindow: { _ in true },
            findInContent: { nil },
            findInWindow: { windowScans += 1; return "composer-win" },
            isSame: ==,
            clearCache: { cleared += 1 },
            storeCache: { stored.append($0) }
        )
        XCTAssertNil(missing)
        XCTAssertEqual(windowScans, 0)
        XCTAssertEqual(cleared, 1)
        XCTAssertEqual(stored, [])
    }

    func testFindStopFastValidationRejectsGhostOutsideContent() {
        // 1. Valid cached stop button in content subtree hits cache without rescanning.
        var stopClears = 0
        var containerClears = 0
        var containerScans = 0
        var contentScans = 0
        let hit = CachedAXValidation.resolveStopButton(
            cached: "stop-live",
            isCachedValidStopInContent: { $0 == "stop-live" },
            clearCachedStop: { stopClears += 1 },
            composerContainer: "container-live",
            isContainerValidInContent: { _ in true },
            clearComposerContainer: { containerClears += 1 },
            findInContainer: { _ in containerScans += 1; return "stop-local" },
            findInContent: { contentScans += 1; return "stop-content" },
            storeStop: { _ in },
            storeContainerIfNil: { _ in }
        )
        XCTAssertEqual(hit, "stop-live")
        XCTAssertEqual(stopClears, 0)
        XCTAssertEqual(containerScans, 0)
        XCTAssertEqual(contentScans, 0)

        // 2. Ghost stop button outside content clears cache and re-discovers nil when no real stop exists.
        stopClears = 0
        var storedStops: [String] = []
        let ghostCleared = CachedAXValidation.resolveStopButton(
            cached: "stop-ghost",
            isCachedValidStopInContent: { _ in false },
            clearCachedStop: { stopClears += 1 },
            composerContainer: "container-live",
            isContainerValidInContent: { _ in true },
            clearComposerContainer: { containerClears += 1 },
            findInContainer: { _ in containerScans += 1; return nil },
            findInContent: { contentScans += 1; return nil },
            storeStop: { storedStops.append($0) },
            storeContainerIfNil: { _ in }
        )
        XCTAssertNil(ghostCleared)
        XCTAssertEqual(stopClears, 1)
        XCTAssertEqual(containerScans, 1)
        XCTAssertEqual(contentScans, 1)
        XCTAssertEqual(storedStops, [])

        // 3. Detached composerContainer outside content is cleared and skipped, falling back to content scan.
        stopClears = 0
        containerClears = 0
        containerScans = 0
        contentScans = 0
        storedStops = []
        var storedContainers: [String] = []
        let recoveredFromContent = CachedAXValidation.resolveStopButton(
            cached: "stop-ghost",
            isCachedValidStopInContent: { _ in false },
            clearCachedStop: { stopClears += 1 },
            composerContainer: "container-ghost",
            isContainerValidInContent: { _ in false },
            clearComposerContainer: { containerClears += 1 },
            findInContainer: { _ in containerScans += 1; return "stop-ghost-local" },
            findInContent: { contentScans += 1; return "stop-real" },
            storeStop: { storedStops.append($0) },
            storeContainerIfNil: { storedContainers.append($0) }
        )
        XCTAssertEqual(recoveredFromContent, "stop-real")
        XCTAssertEqual(stopClears, 1)
        XCTAssertEqual(containerClears, 1)
        XCTAssertEqual(containerScans, 0)
        XCTAssertEqual(contentScans, 1)
        XCTAssertEqual(storedStops, ["stop-real"])
        XCTAssertEqual(storedContainers, ["stop-real"])
    }

    func testCachedComposerContainerRootAndSendButtonValidationRejectsGhostOutsideContent() {
        // 1. resolveComposerContainerRoot keeps live container inside content without clearing.
        var containerClears = 0
        let keptRoot = CachedAXValidation.resolveComposerContainerRoot(
            cachedContainer: "container-live",
            content: "content-root",
            isValidInContent: { $0 == "container-live" },
            clearContainer: { containerClears += 1 }
        )
        XCTAssertEqual(keptRoot, "container-live")
        XCTAssertEqual(containerClears, 0)

        // 2. resolveComposerContainerRoot clears detached ghost container and falls back to content.
        let fallbackRoot = CachedAXValidation.resolveComposerContainerRoot(
            cachedContainer: "container-ghost",
            content: "content-root",
            isValidInContent: { _ in false },
            clearContainer: { containerClears += 1 }
        )
        XCTAssertEqual(fallbackRoot, "content-root")
        XCTAssertEqual(containerClears, 1)

        // 3. resolveSendButton hits cache when cached send_button is live inside content.
        var sendClears = 0
        var sendContainerClears = 0
        var containerScans = 0
        var contentScans = 0
        var storedButtons: [String] = []
        let hit = CachedAXValidation.resolveSendButton(
            cached: "send-live",
            isCachedValidInContent: { $0 == "send-live" },
            clearCached: { sendClears += 1 },
            composerContainer: "container-live",
            isContainerValidInContent: { _ in true },
            clearComposerContainer: { sendContainerClears += 1 },
            findInContainer: { _ in containerScans += 1; return "send-local" },
            findInContent: { contentScans += 1; return "send-content" },
            storeSendButton: { storedButtons.append($0) }
        )
        XCTAssertEqual(hit, "send-live")
        XCTAssertEqual(sendClears, 0)
        XCTAssertEqual(containerScans, 0)
        XCTAssertEqual(contentScans, 0)
        XCTAssertEqual(storedButtons, [])

        // 4. Ghost cached send_button outside content is cleared and re-discovered from valid composerContainer.
        let rediscoveredLocal = CachedAXValidation.resolveSendButton(
            cached: "send-ghost",
            isCachedValidInContent: { _ in false },
            clearCached: { sendClears += 1 },
            composerContainer: "container-live",
            isContainerValidInContent: { $0 == "container-live" },
            clearComposerContainer: { sendContainerClears += 1 },
            findInContainer: { _ in containerScans += 1; return "send-local" },
            findInContent: { contentScans += 1; return "send-content" },
            storeSendButton: { storedButtons.append($0) }
        )
        XCTAssertEqual(rediscoveredLocal, "send-local")
        XCTAssertEqual(sendClears, 1)
        XCTAssertEqual(sendContainerClears, 0)
        XCTAssertEqual(containerScans, 1)
        XCTAssertEqual(contentScans, 0)
        XCTAssertEqual(storedButtons, ["send-local"])

        // 5. Detached composerContainer outside content is cleared and skipped, falling back to content scan.
        sendClears = 0
        sendContainerClears = 0
        containerScans = 0
        contentScans = 0
        storedButtons = []
        let rediscoveredContent = CachedAXValidation.resolveSendButton(
            cached: "send-ghost",
            isCachedValidInContent: { _ in false },
            clearCached: { sendClears += 1 },
            composerContainer: "container-ghost",
            isContainerValidInContent: { _ in false },
            clearComposerContainer: { sendContainerClears += 1 },
            findInContainer: { _ in containerScans += 1; return "send-ghost-local" },
            findInContent: { contentScans += 1; return "send-real" },
            storeSendButton: { storedButtons.append($0) }
        )
        XCTAssertEqual(rediscoveredContent, "send-real")
        XCTAssertEqual(sendClears, 1)
        XCTAssertEqual(sendContainerClears, 1)
        XCTAssertEqual(containerScans, 0)
        XCTAssertEqual(contentScans, 1)
        XCTAssertEqual(storedButtons, ["send-real"])
    }

    func testConfirmedUserRowRejectsInvalidAndUnarmedBaseline() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ax-selfheal-baseline-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let storeURL = tmpDir.appendingPathComponent("ChatInfo2.store")
        func execSQL(_ sql: String) throws {
            var db: OpaquePointer?
            guard sqlite3_open(storeURL.path, &db) == SQLITE_OK, let db else {
                if let db { sqlite3_close(db) }
                throw NSError(domain: "AXSelfHealTests", code: 10)
            }
            defer { sqlite3_close(db) }
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
                throw NSError(domain: "AXSelfHealTests", code: 11, userInfo: [
                    NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db)),
                ])
            }
        }

        let nowDate = Date()
        let nowRef = nowDate.timeIntervalSinceReferenceDate
        let nowEpoch = nowDate.timeIntervalSince1970
        try execSQL("""
        PRAGMA journal_mode=WAL;
        CREATE TABLE ZCHATINFOSTOREDMODEL (
          Z_PK INTEGER PRIMARY KEY,
          Z_ENT INTEGER,
          Z_OPT INTEGER,
          ZLASTUPDATEDTIME REAL,
          ZCHATUUID TEXT,
          ZROBINCONVERSATIONID TEXT,
          ZENCRYPTEDPROTOBYTES BLOB
        );
        CREATE TABLE ZCHATMESSAGESTOREDMODEL (
          Z_PK INTEGER PRIMARY KEY,
          Z_OPT INTEGER,
          ZCHATUUID TEXT,
          ZISUSERTURN INTEGER,
          ZMESSAGEINDEX INTEGER,
          ZBYTESIZE INTEGER,
          ZMESSAGEUUID TEXT,
          ZHASTASKARTIFACTS INTEGER,
          ZCREATEDTIME REAL,
          ZENCRYPTEDPROTOBYTES BLOB
        );
        INSERT INTO ZCHATINFOSTOREDMODEL (Z_PK, Z_ENT, Z_OPT, ZLASTUPDATEDTIME, ZCHATUUID, ZROBINCONVERSATIONID)
          VALUES (1, 1, 2, \(nowRef - 10), 'c_existing', '');
        INSERT INTO ZCHATMESSAGESTOREDMODEL
          (Z_PK, Z_OPT, ZCHATUUID, ZISUSERTURN, ZMESSAGEINDEX, ZBYTESIZE, ZMESSAGEUUID, ZHASTASKARTIFACTS, ZCREATEDTIME, ZENCRYPTEDPROTOBYTES)
          VALUES (10, 1, 'c_existing', 1, 0, 1, 'm10', 0, \(nowRef - 10), X'01');
        """)

        let chatStore = PersistentChatStore(pathProvider: { storeURL.path })
        let driver = LiveGeminiAXDriver(chatStore: chatStore)

        // 1. Invalid baseline (dbBaselineValid == false, dbUserPK == nil) MUST NOT confirm historical row
        //    even when the row's ZCREATEDTIME falls inside the 60s backfill tolerance window.
        let invalidBaseline = TurnBaseline(
            assistantByteSize: 0,
            dbAssistantIndex: nil,
            dbAssistantPK: nil,
            dbUserIndex: nil,
            dbUserPK: nil,
            requireNewUserRow: true,
            turnStartedAt: nowEpoch,
            dbBaselineValid: false
        )
        XCTAssertFalse(driver.confirmedUserRow(chatUUID: "c_existing", baseline: invalidBaseline))

        // 2. Unarmed .empty baseline (dbUserPK == nil, turnStartedAt == nil) MUST NOT confirm historical row.
        XCTAssertFalse(driver.confirmedUserRow(chatUUID: "c_existing", baseline: .empty))

        // 3. Valid baseline with dbUserPK == nil and only turnStartedAt MUST NOT treat a recent historical
        //    user row (nowRef - 10) as new send evidence. Two raw rows are ambiguous.
        let turnStartedOnlyBaseline = TurnBaseline(
            assistantByteSize: 0,
            dbAssistantIndex: nil,
            dbAssistantPK: nil,
            dbUserIndex: nil,
            dbUserPK: nil,
            requireNewUserRow: true,
            turnStartedAt: nowEpoch,
            dbBaselineValid: true
        )
        XCTAssertFalse(driver.confirmedUserRow(chatUUID: "c_existing", baseline: turnStartedOnlyBaseline))

        // 4. Valid baseline anchored at dbUserPK == 10 rejects pk 10, then confirms pk 11.
        let validBaseline = TurnBaseline(
            assistantByteSize: 0,
            dbAssistantIndex: nil,
            dbAssistantPK: nil,
            dbUserIndex: 0,
            dbUserPK: 10,
            requireNewUserRow: true,
            turnStartedAt: nowEpoch,
            dbBaselineValid: true
        )
        XCTAssertFalse(driver.confirmedUserRow(chatUUID: "c_existing", baseline: validBaseline))
        try execSQL("""
        INSERT INTO ZCHATMESSAGESTOREDMODEL
          (Z_PK, Z_OPT, ZCHATUUID, ZISUSERTURN, ZMESSAGEINDEX, ZBYTESIZE, ZMESSAGEUUID, ZHASTASKARTIFACTS, ZCREATEDTIME, ZENCRYPTEDPROTOBYTES)
          VALUES (11, 1, 'c_existing', 1, 1, 1, 'm11', 0, \(nowRef + 1), X'01');
        """)
        XCTAssertFalse(driver.confirmedUserRow(chatUUID: "c_existing", baseline: turnStartedOnlyBaseline))
        XCTAssertTrue(driver.confirmedUserRow(chatUUID: "c_existing", baseline: validBaseline))
        // Invalid baseline still rejects even after pk 11 exists.
        XCTAssertFalse(driver.confirmedUserRow(chatUUID: "c_existing", baseline: invalidBaseline))
    }

    func testCachedModelButtonValidationRejectsGhostAndKeepsWindowFallback() {
        // 1. Live cached modelButton inside content hits cache without clearing or scanning.
        var modelClears = 0
        var containerClears = 0
        var rootExactScans: [String] = []
        var windowExactScans = 0
        var fallbackScans: [String] = []
        var stored: [String?] = []
        let hit = CachedAXValidation.resolveModelButton(
            cached: "model-live",
            isCachedValidInContent: { $0 == "model-live" },
            clearCached: { modelClears += 1 },
            composerContainer: "container-live",
            content: "content-root",
            isContainerValidInContent: { _ in true },
            clearComposerContainer: { containerClears += 1 },
            findExactInRoot: { rootExactScans.append($0); return "model-root" },
            findExactInWindow: { windowExactScans += 1; return "model-win" },
            findFallbackInRoot: { fallbackScans.append($0); return "model-fallback" },
            storeModelButton: { stored.append($0) }
        )
        XCTAssertEqual(hit, "model-live")
        XCTAssertEqual(modelClears, 0)
        XCTAssertEqual(containerClears, 0)
        XCTAssertEqual(rootExactScans, [])
        XCTAssertEqual(windowExactScans, 0)
        XCTAssertEqual(fallbackScans, [])
        XCTAssertEqual(stored.count, 0)

        // 2. Ghost cached modelButton outside content is cleared and re-discovered from valid composerContainer.
        let rediscoveredLocal = CachedAXValidation.resolveModelButton(
            cached: "model-ghost",
            isCachedValidInContent: { _ in false },
            clearCached: { modelClears += 1 },
            composerContainer: "container-live",
            content: "content-root",
            isContainerValidInContent: { $0 == "container-live" },
            clearComposerContainer: { containerClears += 1 },
            findExactInRoot: { rootExactScans.append($0); return "model-local" },
            findExactInWindow: { windowExactScans += 1; return "model-win" },
            findFallbackInRoot: { fallbackScans.append($0); return "model-fallback" },
            storeModelButton: { stored.append($0) }
        )
        XCTAssertEqual(rediscoveredLocal, "model-local")
        XCTAssertEqual(modelClears, 1)
        XCTAssertEqual(containerClears, 0)
        XCTAssertEqual(rootExactScans, ["container-live"])
        XCTAssertEqual(windowExactScans, 0)
        XCTAssertEqual(fallbackScans, [])
        XCTAssertEqual(stored, ["model-local"])

        // 3. Detached composerContainer is cleared, falls back to content root, and window exact fallback still caches.
        modelClears = 0
        containerClears = 0
        rootExactScans = []
        windowExactScans = 0
        fallbackScans = []
        stored = []
        let windowFallback = CachedAXValidation.resolveModelButton(
            cached: "model-ghost",
            isCachedValidInContent: { _ in false },
            clearCached: { modelClears += 1 },
            composerContainer: "container-ghost",
            content: "content-root",
            isContainerValidInContent: { _ in false },
            clearComposerContainer: { containerClears += 1 },
            findExactInRoot: { rootExactScans.append($0); return nil },
            findExactInWindow: { windowExactScans += 1; return "model-window" },
            findFallbackInRoot: { fallbackScans.append($0); return "model-fallback" },
            storeModelButton: { stored.append($0) }
        )
        XCTAssertEqual(windowFallback, "model-window")
        XCTAssertEqual(modelClears, 1)
        XCTAssertEqual(containerClears, 1)
        XCTAssertEqual(rootExactScans, ["content-root"])
        XCTAssertEqual(windowExactScans, 1)
        XCTAssertEqual(fallbackScans, [])
        XCTAssertEqual(stored, ["model-window"])

        // 4. When both exact scans miss, falls back to role/description search in resolved searchRoot and caches result.
        rootExactScans = []
        windowExactScans = 0
        fallbackScans = []
        stored = []
        let roleFallback = CachedAXValidation.resolveModelButton(
            cached: nil,
            isCachedValidInContent: { _ in false },
            clearCached: { modelClears += 1 },
            composerContainer: "container-ghost",
            content: "content-root",
            isContainerValidInContent: { _ in false },
            clearComposerContainer: { containerClears += 1 },
            findExactInRoot: { rootExactScans.append($0); return nil },
            findExactInWindow: { windowExactScans += 1; return nil },
            findFallbackInRoot: { fallbackScans.append($0); return "model-fallback" },
            storeModelButton: { stored.append($0) }
        )
        XCTAssertEqual(roleFallback, "model-fallback")
        XCTAssertEqual(rootExactScans, ["content-root"])
        XCTAssertEqual(windowExactScans, 1)
        XCTAssertEqual(fallbackScans, ["content-root"])
        XCTAssertEqual(stored, ["model-fallback"])
    }

    func testConfirmedUserRowRetainsBackfillToleranceWhenAnchoredByUserPK() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ax-selfheal-backfill-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let storeURL = tmpDir.appendingPathComponent("ChatInfo2.store")
        func execSQL(_ sql: String) throws {
            var db: OpaquePointer?
            guard sqlite3_open(storeURL.path, &db) == SQLITE_OK, let db else {
                if let db { sqlite3_close(db) }
                throw NSError(domain: "AXSelfHealTests", code: 20)
            }
            defer { sqlite3_close(db) }
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
                throw NSError(domain: "AXSelfHealTests", code: 21, userInfo: [
                    NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db)),
                ])
            }
        }

        let nowDate = Date()
        let nowRef = nowDate.timeIntervalSinceReferenceDate
        let nowEpoch = nowDate.timeIntervalSince1970
        try execSQL("""
        PRAGMA journal_mode=WAL;
        CREATE TABLE ZCHATINFOSTOREDMODEL (
          Z_PK INTEGER PRIMARY KEY,
          Z_ENT INTEGER,
          Z_OPT INTEGER,
          ZLASTUPDATEDTIME REAL,
          ZCHATUUID TEXT,
          ZROBINCONVERSATIONID TEXT,
          ZENCRYPTEDPROTOBYTES BLOB
        );
        CREATE TABLE ZCHATMESSAGESTOREDMODEL (
          Z_PK INTEGER PRIMARY KEY,
          Z_OPT INTEGER,
          ZCHATUUID TEXT,
          ZISUSERTURN INTEGER,
          ZMESSAGEINDEX INTEGER,
          ZBYTESIZE INTEGER,
          ZMESSAGEUUID TEXT,
          ZHASTASKARTIFACTS INTEGER,
          ZCREATEDTIME REAL,
          ZENCRYPTEDPROTOBYTES BLOB
        );
        INSERT INTO ZCHATINFOSTOREDMODEL (Z_PK, Z_ENT, Z_OPT, ZLASTUPDATEDTIME, ZCHATUUID, ZROBINCONVERSATIONID)
          VALUES (1, 1, 2, \(nowRef - 100), 'c_backfill', '');
        INSERT INTO ZCHATMESSAGESTOREDMODEL
          (Z_PK, Z_OPT, ZCHATUUID, ZISUSERTURN, ZMESSAGEINDEX, ZBYTESIZE, ZMESSAGEUUID, ZHASTASKARTIFACTS, ZCREATEDTIME, ZENCRYPTEDPROTOBYTES)
          VALUES (10, 1, 'c_backfill', 1, 0, 1, 'm10', 0, \(nowRef - 100), X'01');
        """)

        let chatStore = PersistentChatStore(pathProvider: { storeURL.path })
        let driver = LiveGeminiAXDriver(chatStore: chatStore)

        let anchoredBaseline = TurnBaseline(
            assistantByteSize: 0,
            dbAssistantIndex: nil,
            dbAssistantPK: nil,
            dbUserIndex: 0,
            dbUserPK: 10,
            requireNewUserRow: true,
            turnStartedAt: nowEpoch,
            dbBaselineValid: true
        )
        let unanchoredBaseline = TurnBaseline(
            assistantByteSize: 0,
            dbAssistantIndex: nil,
            dbAssistantPK: nil,
            dbUserIndex: nil,
            dbUserPK: nil,
            requireNewUserRow: true,
            turnStartedAt: nowEpoch,
            dbBaselineValid: true
        )

        // Row with pk > dbUserPK but older than the 60s backfill window is still rejected.
        try execSQL("""
        INSERT INTO ZCHATMESSAGESTOREDMODEL
          (Z_PK, Z_OPT, ZCHATUUID, ZISUSERTURN, ZMESSAGEINDEX, ZBYTESIZE, ZMESSAGEUUID, ZHASTASKARTIFACTS, ZCREATEDTIME, ZENCRYPTEDPROTOBYTES)
          VALUES (11, 1, 'c_backfill', 1, 1, 1, 'm11', 0, \(nowRef - 90), X'01');
        """)
        XCTAssertFalse(driver.confirmedUserRow(chatUUID: "c_backfill", baseline: anchoredBaseline))

        // New user row with pk > dbUserPK whose timestamp is within 60s before turnStartedAt
        // is confirmed when anchored by dbUserPK, while unanchored (dbUserPK == nil) still rejects it.
        try execSQL("""
        INSERT INTO ZCHATMESSAGESTOREDMODEL
          (Z_PK, Z_OPT, ZCHATUUID, ZISUSERTURN, ZMESSAGEINDEX, ZBYTESIZE, ZMESSAGEUUID, ZHASTASKARTIFACTS, ZCREATEDTIME, ZENCRYPTEDPROTOBYTES)
          VALUES (12, 1, 'c_backfill', 1, 2, 1, 'm12', 0, \(nowRef - 30), X'01');
        """)
        XCTAssertFalse(driver.confirmedUserRow(chatUUID: "c_backfill", baseline: anchoredBaseline))
        var latestAnchor = anchoredBaseline
        latestAnchor.dbUserPK = 11
        XCTAssertTrue(driver.confirmedUserRow(chatUUID: "c_backfill", baseline: latestAnchor))
        XCTAssertFalse(driver.confirmedUserRow(chatUUID: "c_backfill", baseline: unanchoredBaseline))
    }

    func testHostLevelAllowBlockedAndDenyChecksSecondaryDialog() throws {
        // Runtime guard: calling resolveToolImpl directly with allow == true for host-level
        // consent (actionField 4/8/10) must be blocked before touching AX / requireApp().
        let driver = LiveGeminiAXDriver()
        let cases: [(UInt64, ToolConsentActionSemantics)] = [
            (4, .showConsentDialog),
            (8, .connectExternalApp),
            (10, .updateSettings),
        ]
        for (field, semantics) in cases {
            let approval = ApprovalRequest(
                kind: "tool",
                title: "Connect Tool",
                target: "Tool",
                identity: "db-action-card:f13:guard_\(field)",
                stableIdentity: "db-action-card:f13:guard_\(field)",
                allowActionField: field,
                actionSemantics: semantics
            )
            let blocked = driver.resolveToolImpl(chatUUID: nil, allow: true, expected: approval)
            XCTAssertFalse(blocked.ok)
            XCTAssertEqual(blocked.reason, "host-level-allow-blocked")
            XCTAssertEqual(blocked.allowActionField, field)
            XCTAssertEqual(blocked.actionSemantics, semantics.rawValue)
        }

        // ToolCardResolveRunner must directly reject allow == true for host-level consent semantics.
        var runnerScans = 0
        var runnerPresses = 0
        let runnerGuardOps = ToolCardResolveOps<String, String>(
            isChatMatched: { _ in true },
            invalidateSidebarCache: {},
            focusTarget: { _ in (true, nil) },
            refreshAndCheckChatMatched: { _ in true },
            refreshWindowAfterMatch: {},
            isAgentViewActive: { false },
            scanCards: {
                runnerScans += 1
                return ToolCardScanOutcome(hasCard: true, allowButton: "allow", denyButton: "deny", detail: "ok")
            },
            refreshAndScanCards: { nil },
            isButtonEnabled: { _ in true },
            pressButton: { _ in runnerPresses += 1; return .success },
            pressDecisionSheet: {},
            restoreFocusArtifacts: { _ in },
            recordHealth: { _, _ in },
            waitUntil: Self.testWaitUntil
        )
        for (field, semantics) in cases {
            let runnerBlocked = ToolCardResolveRunner.run(
                chatUUID: "c_host",
                allow: true,
                allowActionField: field,
                actionSemantics: semantics.rawValue,
                timings: Self.fastToolCardTimings,
                ops: runnerGuardOps
            )
            XCTAssertFalse(runnerBlocked.ok)
            XCTAssertEqual(runnerBlocked.reason, "host-level-allow-blocked")
            XCTAssertEqual(runnerBlocked.allowActionField, field)
            XCTAssertEqual(runnerBlocked.actionSemantics, semantics.rawValue)
        }
        XCTAssertEqual(runnerScans, 0)
        XCTAssertEqual(runnerPresses, 0)

        // ToolCardResolveRunner must preserve allowActionField/actionSemantics on early failures.
        let earlyFailOps = ToolCardResolveOps<String, String>(
            isChatMatched: { _ in true },
            invalidateSidebarCache: {},
            focusTarget: { _ in (true, nil) },
            refreshAndCheckChatMatched: { _ in true },
            refreshWindowAfterMatch: {},
            isAgentViewActive: { false },
            scanCards: {
                ToolCardScanOutcome(hasCard: false, allowButton: nil, denyButton: nil, detail: "card-not-found:s0/c0/o0")
            },
            refreshAndScanCards: { nil },
            isButtonEnabled: { _ in true },
            pressButton: { _ in .success },
            pressDecisionSheet: {},
            restoreFocusArtifacts: { _ in },
            recordHealth: { _, _ in },
            waitUntil: Self.testWaitUntil
        )
        let earlyFail = ToolCardResolveRunner.run(
            chatUUID: "c_host",
            allow: false,
            allowActionField: 8,
            actionSemantics: ToolConsentActionSemantics.connectExternalApp.rawValue,
            timings: Self.fastToolCardTimings,
            ops: earlyFailOps
        )
        XCTAssertFalse(earlyFail.ok)
        XCTAssertEqual(earlyFail.reason, "card-not-found:s0/c0/o0")
        XCTAssertEqual(earlyFail.allowActionField, 8)
        XCTAssertEqual(earlyFail.actionSemantics, ToolConsentActionSemantics.connectExternalApp.rawValue)

        // ToolCardResolveRunner must still check secondary dialog snapshot/polling when allow == false.
        var snapshots = 0
        var secondaryChecks = 0
        let ops = ToolCardResolveOps<String, String>(
            isChatMatched: { _ in true },
            invalidateSidebarCache: {},
            focusTarget: { _ in (true, nil) },
            refreshAndCheckChatMatched: { _ in true },
            refreshWindowAfterMatch: {},
            isAgentViewActive: { false },
            scanCards: {
                ToolCardScanOutcome(
                    hasCard: true,
                    allowButton: "allow",
                    denyButton: "deny",
                    detail: "ok",
                    allowButtonID: "ToolConsentActionButton_1",
                    denyButtonID: "ToolConsentActionButton_0",
                    allowMatchPriority: 4,
                    denyMatchPriority: 4
                )
            },
            refreshAndScanCards: { nil },
            isButtonEnabled: { _ in true },
            pressButton: { _ in .success },
            pressDecisionSheet: { secondaryChecks += 1 },
            captureSecondaryDialogSnapshot: { snapshots += 1 },
            pressDecisionSheetWithOutcome: {
                secondaryChecks += 1
                return .unexpectedDialogCancelNotFound
            },
            restoreFocusArtifacts: { _ in },
            recordHealth: { _, _ in },
            waitUntil: Self.testWaitUntil
        )
        let result = ToolCardResolveRunner.run(
            chatUUID: "c_host",
            allow: false,
            allowActionField: 8,
            actionSemantics: ToolConsentActionSemantics.connectExternalApp.rawValue,
            timings: Self.fastToolCardTimings,
            ops: ops
        )
        XCTAssertTrue(result.ok)
        XCTAssertEqual(result.secondaryDialogOutcome, .unexpectedDialogCancelNotFound)
        XCTAssertTrue(result.secondaryChecked)
        XCTAssertEqual(result.allowActionField, 8)
        XCTAssertEqual(result.actionSemantics, ToolConsentActionSemantics.connectExternalApp.rawValue)
        XCTAssertEqual(result.clickedButtonID, "ToolConsentActionButton_0")
        XCTAssertEqual(result.clickedMatchPriority, 4)
        XCTAssertEqual(snapshots, 1)
        XCTAssertEqual(secondaryChecks, 1)
    }

    func testHostLevelDenyBlindIDBlocked() {
        var presses = 0
        var snapshots = 0
        var secondaryChecks = 0
        let blindOps = ToolCardResolveOps<String, String>(
            isChatMatched: { _ in true },
            invalidateSidebarCache: {},
            focusTarget: { _ in (true, nil) },
            refreshAndCheckChatMatched: { _ in true },
            refreshWindowAfterMatch: {},
            isAgentViewActive: { false },
            scanCards: {
                ToolCardScanOutcome(
                    hasCard: true,
                    allowButton: "allow",
                    denyButton: "deny",
                    detail: "ok",
                    allowButtonID: "ToolConsentActionButton_1",
                    denyButtonID: "ToolConsentActionButton_0",
                    allowMatchPriority: 2,
                    denyMatchPriority: 2,
                    denyButtonTextEmpty: true
                )
            },
            refreshAndScanCards: { nil },
            isButtonEnabled: { _ in true },
            pressButton: { _ in presses += 1; return .success },
            pressDecisionSheet: { secondaryChecks += 1 },
            captureSecondaryDialogSnapshot: { snapshots += 1 },
            pressDecisionSheetWithOutcome: {
                secondaryChecks += 1
                return .none
            },
            restoreFocusArtifacts: { _ in },
            recordHealth: { _, _ in },
            waitUntil: Self.testWaitUntil
        )
        let blocked = ToolCardResolveRunner.run(
            chatUUID: "c_host",
            allow: false,
            allowActionField: 8,
            actionSemantics: ToolConsentActionSemantics.connectExternalApp.rawValue,
            timings: Self.fastToolCardTimings,
            ops: blindOps
        )
        XCTAssertFalse(blocked.ok)
        XCTAssertEqual(blocked.reason, "host-level-deny-blind-id-blocked")
        XCTAssertEqual(blocked.clickedButtonID, "ToolConsentActionButton_0")
        XCTAssertEqual(blocked.clickedMatchPriority, 2)
        XCTAssertEqual(presses, 0)
        XCTAssertEqual(snapshots, 0)
        XCTAssertEqual(secondaryChecks, 0)

        // Blind-ID check must fire BEFORE waiting on isButtonEnabled.
        var enableChecks = 0
        var disabledBlindOps = blindOps
        disabledBlindOps.isButtonEnabled = { _ in enableChecks += 1; return false }
        let disabledBlocked = ToolCardResolveRunner.run(
            chatUUID: "c_host",
            allow: false,
            allowActionField: 8,
            actionSemantics: ToolConsentActionSemantics.connectExternalApp.rawValue,
            timings: Self.fastToolCardTimings,
            ops: disabledBlindOps
        )
        XCTAssertFalse(disabledBlocked.ok)
        XCTAssertEqual(disabledBlocked.reason, "host-level-deny-blind-id-blocked")
        XCTAssertEqual(enableChecks, 0)
        XCTAssertEqual(presses, 0)

        // When allow == false checks a host-level deny button with matchPrio == 2 but non-empty text, it proceeds normally.
        var textBackedHostOps = blindOps
        textBackedHostOps.scanCards = {
            ToolCardScanOutcome(
                hasCard: true,
                allowButton: "allow",
                denyButton: "deny",
                detail: "ok",
                allowButtonID: "ToolConsentActionButton_1",
                denyButtonID: "ToolConsentActionButton_0",
                allowMatchPriority: 2,
                denyMatchPriority: 2,
                denyButtonTextEmpty: false
            )
        }
        let allowedHostText = ToolCardResolveRunner.run(
            chatUUID: "c_host",
            allow: false,
            allowActionField: 8,
            actionSemantics: ToolConsentActionSemantics.connectExternalApp.rawValue,
            timings: Self.fastToolCardTimings,
            ops: textBackedHostOps
        )
        XCTAssertTrue(allowedHostText.ok)
        XCTAssertTrue(allowedHostText.secondaryChecked)
        XCTAssertEqual(presses, 1)
        XCTAssertEqual(snapshots, 1)
        XCTAssertEqual(secondaryChecks, 1)

        // When allow == false checks a non-host-level deny button, it proceeds normally.
        let allowedFallback = ToolCardResolveRunner.run(
            chatUUID: "c_in_task",
            allow: false,
            allowActionField: nil,
            actionSemantics: ToolConsentActionSemantics.inTaskTool.rawValue,
            timings: Self.fastToolCardTimings,
            ops: blindOps
        )
        XCTAssertTrue(allowedFallback.ok)
        XCTAssertTrue(allowedFallback.secondaryChecked)
        XCTAssertEqual(presses, 2)
        XCTAssertEqual(snapshots, 2)
        XCTAssertEqual(secondaryChecks, 2)
    }

    private func p04FakeClock(
        start: TimeInterval = 0
    ) -> (now: () -> Date, sleep: (useconds_t) -> Void) {
        var fakeNow = Date(timeIntervalSince1970: start)
        return (
            { fakeNow },
            { us in fakeNow = fakeNow.addingTimeInterval(Double(us) / 1_000_000.0) }
        )
    }

    func testP04SecondaryDialogRunnerFolderTargetAndSinglePressCap() {
        struct Dialog: Equatable { var id: Int; var isSheet: Bool; var text: String }
        let folderA = ApprovalRequest(kind: "folder", title: "Allow", target: "/tmp/A", identity: "fA")
        let clock = p04FakeClock()
        var presses = 0
        let matched = SecondaryDialogRunner.run(
            allow: true,
            expected: folderA,
            now: clock.now,
            sleep: clock.sleep,
            listNewDialogs: {
                [Dialog(id: 1, isSheet: true, text: "Allow access to /tmp/A?")]
            },
            isSameDialog: { $0.id == $1.id },
            sheetText: { $0.text },
            isFolderSheet: { $0.isSheet },
            findFolderButton: { _ in "allow" },
            findUnexpectedCancel: { _ in nil },
            pressButton: { _ in presses += 1; return .success },
            shouldCancel: { false }
        )
        XCTAssertEqual(matched, .pressedFolderSheet)
        XCTAssertEqual(presses, 1)
        presses = 0
        let mismatchedClock = p04FakeClock()
        let mismatched = SecondaryDialogRunner.run(
            allow: true,
            expected: folderA,
            now: mismatchedClock.now,
            sleep: mismatchedClock.sleep,
            listNewDialogs: {
                [Dialog(id: 2, isSheet: true, text: "Allow access to /tmp/B?")]
            },
            isSameDialog: { $0.id == $1.id },
            sheetText: { $0.text },
            isFolderSheet: { $0.isSheet },
            findFolderButton: { _ in "allow" },
            findUnexpectedCancel: { _ in nil },
            pressButton: { _ in presses += 1; return .success },
            shouldCancel: { false }
        )
        XCTAssertEqual(mismatched, .unexpectedDialogUntouched)
        XCTAssertEqual(presses, 0)
        var cancelPresses = 0
        let denyClock = p04FakeClock()
        let denyCannotComplete = SecondaryDialogRunner.run(
            allow: false,
            expected: folderA,
            now: denyClock.now,
            sleep: denyClock.sleep,
            listNewDialogs: {
                [Dialog(id: 3, isSheet: true, text: "Allow access to /tmp/A?")]
            },
            isSameDialog: { $0.id == $1.id },
            sheetText: { $0.text },
            isFolderSheet: { $0.isSheet },
            findFolderButton: { _ in "deny" },
            findUnexpectedCancel: { _ in nil },
            pressButton: { _ in cancelPresses += 1; return .cannotComplete },
            shouldCancel: { false }
        )
        XCTAssertEqual(denyCannotComplete, .unexpectedDialogUntouched)
        XCTAssertEqual(cancelPresses, 1)
    }

    func testP04SecondaryDialogRunnerCancelBeforePressAcrossPaths() {
        struct Dialog: Equatable { var id: Int; var isSheet: Bool; var text: String }
        let folderA = ApprovalRequest(kind: "folder", title: "Allow", target: "/tmp/A", identity: "fA")
        var cancelChecks = 0
        var folderAllowPresses = 0
        var cancelled = false
        let folderAllowClock = p04FakeClock()
        let folderAllow = SecondaryDialogRunner.run(
            allow: true,
            expected: folderA,
            now: folderAllowClock.now,
            sleep: folderAllowClock.sleep,
            listNewDialogs: {
                [Dialog(id: 1, isSheet: true, text: "Allow access to /tmp/A?")]
            },
            isSameDialog: { $0.id == $1.id },
            sheetText: { $0.text },
            isFolderSheet: { $0.isSheet },
            findFolderButton: { _ in
                cancelChecks += 1
                cancelled = true
                return "allow"
            },
            findUnexpectedCancel: { _ in nil },
            pressButton: { _ in folderAllowPresses += 1; return .success },
            shouldCancel: { cancelled }
        )
        XCTAssertEqual(folderAllow, .unexpectedDialogUntouched)
        XCTAssertEqual(folderAllowPresses, 0)
        XCTAssertGreaterThan(cancelChecks, 0)

        var folderDenyPresses = 0
        cancelled = false
        let folderDenyClock = p04FakeClock()
        let folderDeny = SecondaryDialogRunner.run(
            allow: false,
            expected: folderA,
            now: folderDenyClock.now,
            sleep: folderDenyClock.sleep,
            listNewDialogs: {
                [Dialog(id: 2, isSheet: true, text: "Allow access to /tmp/A?")]
            },
            isSameDialog: { $0.id == $1.id },
            sheetText: { $0.text },
            isFolderSheet: { $0.isSheet },
            findFolderButton: { _ in
                cancelled = true
                return "deny"
            },
            findUnexpectedCancel: { _ in nil },
            pressButton: { _ in folderDenyPresses += 1; return .success },
            shouldCancel: { cancelled }
        )
        XCTAssertEqual(folderDeny, .unexpectedDialogUntouched)
        XCTAssertEqual(folderDenyPresses, 0)

        var unexpectedPresses = 0
        cancelled = false
        let unexpectedClock = p04FakeClock()
        let unexpected = SecondaryDialogRunner.run(
            allow: true,
            expected: folderA,
            now: unexpectedClock.now,
            sleep: unexpectedClock.sleep,
            listNewDialogs: {
                [Dialog(id: 3, isSheet: false, text: "Extra dialog")]
            },
            isSameDialog: { $0.id == $1.id },
            sheetText: { $0.text },
            isFolderSheet: { _ in false },
            findFolderButton: { _ in nil },
            findUnexpectedCancel: { _ in
                cancelled = true
                return (button: "cancel", viaIdentifier: true)
            },
            pressButton: { _ in unexpectedPresses += 1; return .success },
            shouldCancel: { cancelled }
        )
        XCTAssertEqual(unexpected, .unexpectedDialogUntouched)
        XCTAssertEqual(unexpectedPresses, 0)

        var unexpectedCannotCompletePresses = 0
        let unexpectedFailClock = p04FakeClock()
        let unexpectedFail = SecondaryDialogRunner.run(
            allow: true,
            expected: folderA,
            now: unexpectedFailClock.now,
            sleep: unexpectedFailClock.sleep,
            listNewDialogs: {
                [Dialog(id: 4, isSheet: false, text: "Extra dialog")]
            },
            isSameDialog: { $0.id == $1.id },
            sheetText: { $0.text },
            isFolderSheet: { _ in false },
            findFolderButton: { _ in nil },
            findUnexpectedCancel: { _ in (button: "cancel", viaIdentifier: false) },
            pressButton: { _ in unexpectedCannotCompletePresses += 1; return .cannotComplete },
            shouldCancel: { false }
        )
        XCTAssertEqual(unexpectedFail, .unexpectedDialogUntouched)
        XCTAssertEqual(unexpectedCannotCompletePresses, 1)
    }

    func testSecondaryDialogBaselineGateBlocksUnexpectedCancel() {
        let baselineWindow = AXUIElementCreateApplication(10)
        let otherWindow = AXUIElementCreateApplication(11)
        let dialog = AXUIElementCreateApplication(12)
        let baseline = PreClickDialogBaseline(window: baselineWindow, elements: [], complete: true)
        let scan = GeminiAX.SecondaryDialogScanResult(
            candidates: [GeminiAX.SecondaryDialogCandidate(element: dialog, isSheet: false)],
            complete: true
        )
        XCTAssertTrue(GeminiAX.newSecondaryDialogs(
            scan: scan,
            baseline: baseline,
            currentMain: otherWindow,
            originalWindow: otherWindow
        ).isEmpty)
        var presses = 0
        let incomplete = SecondaryDialogRunner.run(
            allow: true,
            expected: nil,
            listNewDialogs: {
                GeminiAX.newSecondaryDialogs(
                    scan: scan,
                    baseline: PreClickDialogBaseline(window: baselineWindow, elements: [], complete: false),
                    currentMain: baselineWindow,
                    originalWindow: baselineWindow
                )
            },
            isSameDialog: { _, _ in true },
            sheetText: { _ in "Cancel?" },
            isFolderSheet: { _ in false },
            findFolderButton: { _ in nil },
            findUnexpectedCancel: { _ in (dialog, true) },
            pressButton: { _ in presses += 1; return .success },
            shouldCancel: { false }
        )
        XCTAssertEqual(incomplete, .none)
        XCTAssertEqual(presses, 0)
    }

    func testVerifyBeforePressHostLevelDenyBlindIDOnRescan() {
        var presses = 0
        var ops = ToolCardResolveOps<String, String>(
            isChatMatched: { _ in true },
            invalidateSidebarCache: {},
            focusTarget: { _ in (true, nil) },
            refreshAndCheckChatMatched: { _ in true },
            refreshWindowAfterMatch: {},
            isAgentViewActive: { false },
            scanCards: {
                ToolCardScanOutcome(
                    hasCard: true,
                    allowButton: "allow",
                    denyButton: "deny",
                    detail: "ok",
                    denyButtonID: "ToolConsentActionButton_0",
                    denyMatchPriority: 2,
                    denyButtonTextEmpty: false
                )
            },
            refreshAndScanCards: { nil },
            isButtonEnabled: { _ in true },
            pressButton: { _ in presses += 1; return .success },
            pressDecisionSheet: {},
            captureSecondaryDialogSnapshot: {},
            verifyBeforePress: { _ in "host-level-deny-blind-id-blocked" },
            restoreFocusArtifacts: { _ in },
            recordHealth: { _, _ in },
            waitUntil: Self.testWaitUntil
        )
        let blocked = ToolCardResolveRunner.run(
            chatUUID: "c_host",
            allow: false,
            allowActionField: 8,
            actionSemantics: ToolConsentActionSemantics.connectExternalApp.rawValue,
            timings: Self.fastToolCardTimings,
            ops: ops
        )
        XCTAssertEqual(blocked.reason, "host-level-deny-blind-id-blocked")
        XCTAssertEqual(presses, 0)
    }

    func testP04ToolCardResolveRunnerVerifyBeforePressAbortsWithoutPress() {
        var pressed = 0
        var ops = ToolCardResolveOps<String, String>(
            isChatMatched: { _ in true },
            invalidateSidebarCache: {},
            focusTarget: { _ in (true, nil) },
            refreshAndCheckChatMatched: { _ in true },
            refreshWindowAfterMatch: {},
            isAgentViewActive: { false },
            scanCards: {
                ToolCardScanOutcome(hasCard: true, allowButton: "ok", denyButton: "no", detail: "ok")
            },
            refreshAndScanCards: { nil },
            isButtonEnabled: { _ in true },
            pressButton: { _ in pressed += 1; return .success },
            pressDecisionSheet: {},
            verifyBeforePress: { _ in "chat-mismatch-before-press" },
            restoreFocusArtifacts: { _ in },
            recordHealth: { _, _ in },
            waitUntil: { _, _, body in body() }
        )
        let result = ToolCardResolveRunner.run(chatUUID: "c", allow: true, timings: Self.fastToolCardTimings, ops: ops)
        XCTAssertEqual(result.reason, "chat-mismatch-before-press")
        XCTAssertEqual(pressed, 0)
    }

    func runAll() throws {
        testToolResolveCoordinatorMatchesImmediatelyWithoutFocus()
        testToolResolveCoordinatorSelfHealsOnMismatch()
        testToolResolveCoordinatorReportsFocusFailureAndStillMismatched()
        testAXCacheClearWindowRefsPreservesLastKnownChatUUID()
        testNewTaskTransitionResolvePreviousChatStateAndUnknownGuard()
        testNewTaskTransitionPreventsStaleTaskModePassAndUnknownSidebar()
        testNewTaskTransitionFailFastOnPersistentUnknownSidebar()
        try testNoDirectAxIsValidOutsideAXPrimitives()
        testNewTaskSidebarRelationUsesCandidateIDs()
        try testStaleDialogPolicyNeverDismissesApprovalSheets()
        testFocusSelectionCoordinatorRestoresOnFailureAndDoesNotMutateCache()
        try testResolveToolImplUsesRequireAppAndAvoidsNestedFocusGuard()
        testComposerWriteCoordinatorRetriesWithCacheInvalidation()
        testComposerWriteCoordinatorReadBackMatchesVerification()
        testComposerWriteCoordinatorExhaustsAndReportsError()
        testFollowupSendConfirmCoordinatorAvoidsFalsePositiveMaybeSent()
        testSendButtonPressCoordinatorNeverDoubleClicksAfterSuccess()
        try testSendSelectionGuardBeforeEachPress()
        testStopRequiresLiveSelection()
        testDisplayWakeCoordinatorRespectsLockScreenAndWakesAsleep()
        testAXTimeoutErrorAndHealthTracker()
        testSendConfirmSignalEvaluatorRejectsGhostComposerWithoutExtraEvidence()
        try testNewChatSendConfirmSemanticsWithStore()
        testToolCardResolveRunnerFullSelfHealFlow()
        testToolCardResolveRunnerFocusFailureAndWaitUntilMatchedTimeout()
        testToolCardResolveRunnerCardMissingButtonDisabledAndPressErrors()
        testToolCardResolveRunnerAlreadyMatchedFastPath()
        testP04SecondaryDialogRunnerFolderTargetAndSinglePressCap()
        testP04SecondaryDialogRunnerCancelBeforePressAcrossPaths()
        testP04ToolCardResolveRunnerVerifyBeforePressAbortsWithoutPress()
        testFocusGuardRestoresKeyboardFocusAndGeminiVisibility()
        try testAcpServerSurfacesMaybeSentInJsonRpcErrorData()
        testDriverErrorMaybeSentDefaultAndExplicit()
        testCachedComposerValidationRejectsGhostAndSupportsWindowFallback()
        testFindStopFastValidationRejectsGhostOutsideContent()
        testCachedComposerContainerRootAndSendButtonValidationRejectsGhostOutsideContent()
        try testConfirmedUserRowRejectsInvalidAndUnarmedBaseline()
        testCachedModelButtonValidationRejectsGhostAndKeepsWindowFallback()
        try testConfirmedUserRowRetainsBackfillToleranceWhenAnchoredByUserPK()
        try testHostLevelAllowBlockedAndDenyChecksSecondaryDialog()
        testHostLevelDenyBlindIDBlocked()
        testSecondaryDialogBaselineGateBlocksUnexpectedCancel()
        testVerifyBeforePressHostLevelDenyBlindIDOnRescan()
    }
}
