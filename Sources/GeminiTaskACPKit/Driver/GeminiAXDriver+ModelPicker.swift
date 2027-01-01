import AppKit
import ApplicationServices
import Foundation

extension LiveGeminiAXDriver {
    private enum PickerProbeOutcome {
        case hit([String])
        case skipped
        case failed
    }

    static func geminiAppBundleVersion(url: URL? = nil) -> String {
        let resolved = url ?? GeminiAX.runningApplication()?.bundleURL ?? GeminiAX.resolvedAppURL()
        guard let versionInfo = GeminiAppVersionInfo.readFromAppBundle(at: resolved) else {
            return ""
        }
        let short = versionInfo.version ?? ""
        let build = versionInfo.bundleVersion ?? ""
        if !short.isEmpty && !build.isEmpty {
            return "\(short) (\(build))"
        }
        return short.isEmpty ? build : short
    }

    func currentPickerAccountAlias() -> String {
        (AccountResolver.resolveStore().alias ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Returns Gemini.app Task-mode switchable model options using:
    /// 1. In-memory cache (6h TTL, keyed by app bundle version + account alias)
    /// 2. Cross-process disk cache (24h TTL, keyed by app bundle version + account alias)
    /// 3. Stealth idle `Next Model` cycle probe (only when `allowProbe == true`, not in backoff,
    ///    Gemini is running in Task mode, signed in, not frontmost, and not generating), falling
    ///    back to popover probe only if the `Next Model` menu item is missing.
    func pickerModelNames(allowProbe: Bool) -> [String] {
        let appVersion = Self.geminiAppBundleVersion()
        let accountAlias = currentPickerAccountAlias()
        let now = CFAbsoluteTimeGetCurrent()

        let cachedState: (hit: [String]?, fallback: [String], stale: Bool, inBackoff: Bool) = sync {
            let matchesScope = ModelPickerCache.matchesScope(
                cachedAppVersion: cache.cachedPickerAppVersion,
                cachedAccountAlias: cache.cachedPickerAccountAlias,
                expectedAppVersion: appVersion,
                expectedAccountAlias: accountAlias
            )
            let memoryFresh = matchesScope
                && !cache.cachedPickerModels.isEmpty
                && !cache.cachedPickerStale
                && ModelPickerCache.isMemoryFresh(
                    probedAt: cache.cachedPickerProbedAt,
                    adoptedAt: cache.cachedPickerAdoptedAt,
                    now: now
                )
            if memoryFresh {
                return (cache.cachedPickerModels, cache.cachedPickerModels, false, false)
            }
            let fallback = (matchesScope && !cache.cachedPickerModels.isEmpty) ? cache.cachedPickerModels : []
            let scopedStale = ModelPickerCache.scopedStale(
                cachedPickerStale: cache.cachedPickerStale,
                cachedAppVersion: cache.cachedPickerAppVersion,
                cachedAccountAlias: cache.cachedPickerAccountAlias,
                expectedAppVersion: appVersion,
                expectedAccountAlias: accountAlias
            )
            return (nil, fallback, scopedStale, now < cache.pickerProbeBackoffUntil)
        }
        if let hit = cachedState.hit {
            return hit
        }

        var diskFallback: [String] = []
        var rejectedStaleProbedAt: String?
        if !appVersion.isEmpty,
           !accountAlias.isEmpty,
           let diskEntry = pickerCache.load(expectedAppVersion: appVersion, expectedAccountAlias: accountAlias)
        {
            if ModelPickerCache.canAdoptDiskEntryBeforeLock(entry: diskEntry, scopedStale: cachedState.stale) {
                let stale = sync { () -> Bool in
                    let stale = ModelPickerCache.isStale(entry: diskEntry, liveCurrent: cache.cachedModelName)
                    adoptPickerDiskEntryLocked(diskEntry, stale: stale)
                    return stale
                }
                if !stale {
                    return diskEntry.models
                }
                rejectedStaleProbedAt = diskEntry.probedAt
                diskFallback = diskEntry.models
            } else {
                // Rejected pre-lock because the in-memory scope is stale; remember the exact
                // `.popover` entry so the under-lock re-check never re-adopts it without probing.
                rejectedStaleProbedAt = diskEntry.probedAt
            }
        }

        let fallback = diskFallback.isEmpty ? cachedState.fallback : diskFallback
        guard allowProbe, !cachedState.inBackoff, !appVersion.isEmpty, !accountAlias.isEmpty else {
            return fallback
        }

        let timeout = min(2.0, RuntimeConfig.axLockTimeout())
        let outcome: PickerProbeOutcome = tryWithAXLock(op: "pickerModels", timeout: timeout, priority: .low) {
            guard let app = GeminiAX.runningApplication(),
                  let (application, window) = cachedWindow(for: app)
            else {
                return .skipped
            }
            let scopedStale = ModelPickerCache.scopedStale(
                cachedPickerStale: cache.cachedPickerStale,
                cachedAppVersion: cache.cachedPickerAppVersion,
                cachedAccountAlias: cache.cachedPickerAccountAlias,
                expectedAppVersion: appVersion,
                expectedAccountAlias: accountAlias
            )
            if let diskEntry = pickerCache.load(expectedAppVersion: appVersion, expectedAccountAlias: accountAlias) {
                let stale = ModelPickerCache.isStale(entry: diskEntry, liveCurrent: cache.cachedModelName)
                if !stale,
                   ModelPickerCache.canAdoptDiskEntryUnderLock(
                       entry: diskEntry,
                       scopedStale: scopedStale,
                       rejectedStaleProbedAt: rejectedStaleProbedAt
                   )
                {
                    adoptPickerDiskEntryLocked(diskEntry, stale: false)
                    return .hit(diskEntry.models)
                }
            }
            guard inTaskMode(window),
                  !signInScreenVisible(application: application, window: window),
                  FocusGuard.shared.frontmostPID() != app.processIdentifier
            else {
                return .skipped
            }
            let content = cachedContentContainer(in: window)
            guard findStopFast(in: window, content: content) == nil else {
                return .skipped
            }
            if let probed = probeCycleOrFallbackLocked(
                application: application,
                window: window,
                appVersion: appVersion,
                accountAlias: accountAlias
            ), !probed.isEmpty {
                return .hit(probed)
            }
            return .failed
        } ?? .skipped

        switch outcome {
        case .hit(let probed):
            return probed
        case .skipped:
            return fallback
        case .failed:
            sync {
                cache.pickerProbeBackoffUntil = CFAbsoluteTimeGetCurrent() + ModelPickerCache.defaultFailureBackoff
            }
            return fallback
        }
    }

    /// Natural refresh point called inside `submitImpl` while already holding the AX lock
    /// on a Task-mode chat. Only probes when the cache is cold or marked stale and not in backoff.
    func refreshPickerCacheIfNeededLocked(application: AXUIElement, window: AXUIElement) {
        let appVersion = Self.geminiAppBundleVersion()
        let accountAlias = currentPickerAccountAlias()
        guard !appVersion.isEmpty, !accountAlias.isEmpty else { return }
        let now = CFAbsoluteTimeGetCurrent()
        let matchesScope = ModelPickerCache.matchesScope(
            cachedAppVersion: cache.cachedPickerAppVersion,
            cachedAccountAlias: cache.cachedPickerAccountAlias,
            expectedAppVersion: appVersion,
            expectedAccountAlias: accountAlias
        )
        let memoryStale = ModelPickerCache.scopedStale(
            cachedPickerStale: cache.cachedPickerStale,
            cachedAppVersion: cache.cachedPickerAppVersion,
            cachedAccountAlias: cache.cachedPickerAccountAlias,
            expectedAppVersion: appVersion,
            expectedAccountAlias: accountAlias
        )
        if matchesScope,
           !cache.cachedPickerModels.isEmpty,
           !memoryStale,
           ModelPickerCache.isMemoryFresh(
               probedAt: cache.cachedPickerProbedAt,
               adoptedAt: cache.cachedPickerAdoptedAt,
               now: now
           )
        {
            return
        }
        // `refreshPickerCacheIfNeededLocked` now runs before `selectModelIfNeeded`, so refresh the
        // live model name here (it may be cold/stale); `readModelName` also marks a stale popover.
        if let live = RuntimeConfig.cleaned(readModelName(window: window)) {
            cache.cachedModelName = live
            cache.cachedModelAt = now
        }
        let scopedStale = ModelPickerCache.scopedStale(
            cachedPickerStale: cache.cachedPickerStale,
            cachedAppVersion: cache.cachedPickerAppVersion,
            cachedAccountAlias: cache.cachedPickerAccountAlias,
            expectedAppVersion: appVersion,
            expectedAccountAlias: accountAlias
        )
        if let diskEntry = pickerCache.load(expectedAppVersion: appVersion, expectedAccountAlias: accountAlias) {
            if ModelPickerCache.canAdoptDiskEntryBeforeLock(entry: diskEntry, scopedStale: scopedStale) {
                let stale = ModelPickerCache.isStale(entry: diskEntry, liveCurrent: cache.cachedModelName)
                adoptPickerDiskEntryLocked(diskEntry, stale: stale)
                if !stale {
                    return
                }
            }
        }
        guard now >= cache.pickerProbeBackoffUntil else { return }
        guard inTaskMode(window),
              !signInScreenVisible(application: application, window: window)
        else {
            return
        }
        let content = cachedContentContainer(in: window)
        guard findStopFast(in: window, content: content) == nil else {
            return
        }
        if probeCycleOrFallbackLocked(
            application: application,
            window: window,
            appVersion: appVersion,
            accountAlias: accountAlias
        ) == nil {
            cache.pickerProbeBackoffUntil = CFAbsoluteTimeGetCurrent() + ModelPickerCache.defaultFailureBackoff
        }
    }

    func invalidatePickerCache(preserveFreshCycle: Bool = false) {
        if preserveFreshCycle {
            let appVersion = Self.geminiAppBundleVersion()
            let accountAlias = currentPickerAccountAlias()
            let scopeAvailable = !appVersion.isEmpty && !accountAlias.isEmpty
            if scopeAvailable {
                let keepMemory: Bool = sync {
                    let now = CFAbsoluteTimeGetCurrent()
                    return cache.cachedPickerSource == .cycle
                        && !cache.cachedPickerModels.isEmpty
                        && cache.cachedPickerAppVersion == appVersion
                        && cache.cachedPickerAccountAlias == accountAlias
                        && !cache.cachedPickerStale
                        && ModelPickerCache.isMemoryFresh(
                            probedAt: cache.cachedPickerProbedAt,
                            adoptedAt: cache.cachedPickerAdoptedAt,
                            now: now
                        )
                }
                if keepMemory {
                    return
                }
                if let diskEntry = pickerCache.load(
                    expectedAppVersion: appVersion,
                    expectedAccountAlias: accountAlias
                ), diskEntry.source == .cycle {
                    sync {
                        adoptPickerDiskEntryLocked(diskEntry, stale: false)
                    }
                    return
                }
            }
            if ModelPickerCache.shouldPreserveDiskCacheOnInvalidate(
                preserveFreshCycle: preserveFreshCycle,
                scopeAvailable: scopeAvailable
            ) {
                clearPickerMemoryFields()
                return
            }
        }
        clearPickerMemoryFields()
        let appVersion = Self.geminiAppBundleVersion()
        let accountAlias = currentPickerAccountAlias()
        guard !accountAlias.isEmpty else { return }
        pickerCache.invalidate(
            expectedAppVersion: appVersion.isEmpty ? nil : appVersion,
            expectedAccountAlias: accountAlias
        )
    }

    private func clearPickerMemoryFields() {
        sync {
            cache.cachedPickerModels = []
            cache.cachedPickerAppVersion = ""
            cache.cachedPickerAccountAlias = nil
            cache.cachedPickerSource = nil
            cache.cachedPickerProbedAt = 0
            cache.cachedPickerAdoptedAt = 0
            cache.cachedPickerStale = false
            cache.pickerProbeBackoffUntil = 0
        }
    }

    func markPickerCacheStaleIfUnknownModel(_ model: String) {
        let normalized = ModelNameNormalizer.normalizeRaw(model)
        guard ModelNameNormalizer.isSwitchable(normalized) else { return }
        let appVersion = Self.geminiAppBundleVersion()
        let accountAlias = currentPickerAccountAlias()
        sync {
            guard ModelPickerCache.matchesScope(
                cachedAppVersion: cache.cachedPickerAppVersion,
                cachedAccountAlias: cache.cachedPickerAccountAlias,
                expectedAppVersion: appVersion,
                expectedAccountAlias: accountAlias
            ) else { return }
            guard cache.cachedPickerSource != .cycle else { return }
            guard !cache.cachedPickerModels.isEmpty else { return }
            let known = cache.cachedPickerModels.contains {
                $0.caseInsensitiveCompare(normalized) == .orderedSame
            }
            if !known {
                cache.cachedPickerStale = true
            }
        }
    }

    /// Invalidates an existing `.cycle` cache when an interactive `Next Model` step reveals a
    /// switchable model outside the cached ring (e.g. user upgraded tiers).
    func invalidateCycleCacheIfModelExpandedLocked(_ seen: String) {
        let normalized = ModelNameNormalizer.normalizeRaw(seen)
        guard ModelNameNormalizer.isSwitchable(normalized) else { return }
        let appVersion = Self.geminiAppBundleVersion()
        let accountAlias = currentPickerAccountAlias()
        guard !appVersion.isEmpty, !accountAlias.isEmpty else { return }

        var cachedRing: [String]?
        if cache.cachedPickerSource == .cycle,
           cache.cachedPickerAppVersion == appVersion,
           cache.cachedPickerAccountAlias == accountAlias,
           !cache.cachedPickerModels.isEmpty
        {
            cachedRing = cache.cachedPickerModels
        } else if let diskEntry = pickerCache.load(
            expectedAppVersion: appVersion,
            expectedAccountAlias: accountAlias
        ), diskEntry.source == .cycle {
            cachedRing = diskEntry.models
        }
        guard let ring = cachedRing else { return }
        let known = ring.contains { $0.caseInsensitiveCompare(normalized) == .orderedSame }
        if !known {
            invalidatePickerCache(preserveFreshCycle: false)
        }
    }

    func recordPickerModels(
        _ models: [String],
        source: ModelPickerSource = .cycle,
        appVersion: String? = nil,
        accountAlias: String? = nil
    ) {
        let cleaned = ModelPickerCache.cleanModels(models)
        let resolvedVersion = appVersion ?? Self.geminiAppBundleVersion()
        let resolvedAlias = accountAlias ?? currentPickerAccountAlias()
        guard !cleaned.isEmpty, !resolvedVersion.isEmpty, !resolvedAlias.isEmpty else { return }
        if source == .popover {
            let existing = pickerCache.load(
                expectedAppVersion: resolvedVersion,
                expectedAccountAlias: resolvedAlias
            )
            if !ModelPickerCache.shouldAcceptWrite(
                existing: existing,
                incomingSource: .popover,
                expectedAppVersion: resolvedVersion,
                expectedAccountAlias: resolvedAlias
            ), let existing {
                sync {
                    adoptPickerDiskEntryLocked(existing, stale: false)
                }
                return
            }
        }
        sync {
            let now = CFAbsoluteTimeGetCurrent()
            cache.cachedPickerModels = cleaned
            cache.cachedPickerAppVersion = resolvedVersion
            cache.cachedPickerAccountAlias = resolvedAlias
            cache.cachedPickerSource = source
            cache.cachedPickerProbedAt = now
            cache.cachedPickerAdoptedAt = now
            cache.cachedPickerStale = false
            cache.pickerProbeBackoffUntil = 0
        }
        pickerCache.save(
            models: cleaned,
            appBundleVersion: resolvedVersion,
            accountAlias: resolvedAlias,
            source: source
        )
    }

    /// Presses `Next Model` once under `FocusGuard`, invalidates stale composer/model refs,
    /// and waits up to 1.2s for the model button to report a non-empty normalized name that
    /// differs case-insensitively from `before`.
    func stepNextModelLocked(
        application: AXUIElement,
        nextItem: AXUIElement,
        before: String,
        focusOp: String
    ) -> String? {
        let beforeNorm = ModelNameNormalizer.normalizeRaw(before)
        preservingFocus(focusOp, settleMs: 60) {
            _ = axPress(nextItem)
        }
        cache.cachedModelName = nil
        cache.composer = nil
        cache.composerContainer = nil
        cache.contentContainer = nil

        var updated: String?
        let changed = waitUntil(1.2, intervalUs: 25_000) {
            guard let win = self.cache.window ?? GeminiAX.mainWindow(in: application),
                  let name = self.readModelName(window: win)
            else {
                return false
            }
            let norm = ModelNameNormalizer.normalizeRaw(name)
            guard !norm.isEmpty else { return false }
            if norm.caseInsensitiveCompare(beforeNorm) != .orderedSame {
                updated = name
                return true
            }
            return false
        }
        return changed ? updated : nil
    }

    private func adoptPickerDiskEntryLocked(_ entry: ModelPickerCacheEntry, stale: Bool) {
        let now = CFAbsoluteTimeGetCurrent()
        cache.cachedPickerModels = entry.models
        cache.cachedPickerAppVersion = entry.appBundleVersion
        cache.cachedPickerAccountAlias = entry.accountAlias
        cache.cachedPickerSource = entry.source
        cache.cachedPickerProbedAt = ModelPickerCache.probedAtReferenceInterval(entry) ?? now
        cache.cachedPickerAdoptedAt = now
        cache.cachedPickerStale = stale
    }

    private func probeCycleOrFallbackLocked(
        application: AXUIElement,
        window: AXUIElement,
        appVersion: String,
        accountAlias: String
    ) -> [String]? {
        if let initialRaw = RuntimeConfig.cleaned(readModelName(window: window)),
           !ModelPickerCache.shouldSkipPassiveCycleProbe(initialModel: initialRaw),
           let nextItem = nextModelMenuItem(application: application)
        {
            return probeCycleModelsLocked(
                application: application,
                window: window,
                nextItem: nextItem,
                initialRaw: initialRaw,
                appVersion: appVersion,
                accountAlias: accountAlias
            )
        }
        return probePickerModelsLocked(
            application: application,
            window: window,
            appVersion: appVersion,
            accountAlias: accountAlias
        )
    }

    private func probeCycleModelsLocked(
        application: AXUIElement,
        window: AXUIElement,
        nextItem: AXUIElement,
        initialRaw: String,
        appVersion: String,
        accountAlias: String
    ) -> [String]? {
        guard inTaskMode(window) else { return nil }
        guard !signInScreenVisible(application: application, window: window) else { return nil }
        let initialNorm = ModelNameNormalizer.normalizeRaw(initialRaw)
        guard !ModelPickerCache.shouldSkipPassiveCycleProbe(initialModel: initialNorm) else { return nil }

        var before = initialRaw
        var stepsTaken = 0
        var cycleCapture = PickerCycleCapture(initial: initialRaw)
        for _ in 0..<8 {
            guard let after = stepNextModelLocked(
                application: application,
                nextItem: nextItem,
                before: before,
                focusOp: "pickerModels"
            ) else {
                if stepsTaken > 0 {
                    rollbackPartialCycleLocked(
                        application: application,
                        stepsTaken: stepsTaken,
                        initialNorm: initialNorm,
                        currentRaw: before
                    )
                }
                return nil
            }
            stepsTaken += 1
            before = after
            cache.cachedModelName = after
            cache.cachedModelAt = CFAbsoluteTimeGetCurrent()
            if case .closedCycle(let ring, let returnedToInitial) = cycleCapture.observe(after) {
                recordPickerModels(
                    ring,
                    source: .cycle,
                    appVersion: appVersion,
                    accountAlias: accountAlias
                )
                if !returnedToInitial {
                    StderrLog.write(
                        "picker_cycle initial=\(initialNorm) unreachable_not_restored ring=\(ring.joined(separator: ","))"
                    )
                }
                return ring
            }
        }
        if stepsTaken > 0 {
            rollbackPartialCycleLocked(
                application: application,
                stepsTaken: stepsTaken,
                initialNorm: initialNorm,
                currentRaw: before
            )
        }
        return nil
    }

    private func rollbackPartialCycleLocked(
        application: AXUIElement,
        stepsTaken: Int,
        initialNorm: String,
        currentRaw: String
    ) {
        guard let prevItem = previousModelMenuItem(application: application) else {
            cache.cachedModelName = nil
            return
        }
        var current = currentRaw
        for _ in 0..<stepsTaken {
            if ModelNameNormalizer.normalizeRaw(current).caseInsensitiveCompare(initialNorm) == .orderedSame {
                return
            }
            guard let after = stepNextModelLocked(
                application: application,
                nextItem: prevItem,
                before: current,
                focusOp: "pickerModelsRollback"
            ) else {
                cache.cachedModelName = nil
                return
            }
            current = after
            cache.cachedModelName = after
            cache.cachedModelAt = CFAbsoluteTimeGetCurrent()
        }
    }

    private func probePickerModelsLocked(
        application: AXUIElement,
        window: AXUIElement,
        appVersion: String,
        accountAlias: String
    ) -> [String]? {
        guard inTaskMode(window) else { return nil }
        guard !signInScreenVisible(application: application, window: window) else { return nil }
        guard let button = modelButton(window) else { return nil }

        let extracted: [String]? = preservingFocus("pickerModels", settleMs: 40) {
            guard axPress(button) == .success else { return nil }

            defer {
                if let popover = self.findPickerPopover(in: window, button: button) {
                    _ = axCancel(popover)
                }
                let closed = self.waitUntil(0.4, intervalUs: 25_000) {
                    self.findPickerPopover(in: window, button: button) == nil
                }
                if !closed, self.findPickerPopover(in: window, button: button) != nil {
                    _ = axPress(button)
                    _ = self.waitUntil(0.2, intervalUs: 25_000) {
                        self.findPickerPopover(in: window, button: button) == nil
                    }
                }
            }

            var optionButtons: [AXUIElement] = []
            guard self.waitUntil(1.0, intervalUs: 50_000, {
                guard let popover = self.findPickerPopover(in: window, button: button) else {
                    return false
                }
                var buttons: [AXUIElement] = []
                axFindAll(popover, maxDepth: 8, where: { element in
                    guard axString(element, kAXRoleAttribute) == "AXButton" else { return false }
                    return axBool(element, kAXEnabledAttribute) ?? true
                }, into: &buttons)
                guard !buttons.isEmpty else { return false }
                optionButtons = buttons
                return true
            }) else {
                return nil
            }

            var ordered: [String] = []
            for opt in optionButtons {
                let values = axCopyMultiple(opt, attributes: Self.pickerOptionAttributes)
                let desc = values?[0] as? String ?? ""
                let title = values?[1] as? String ?? ""
                guard let parsed = ModelNameNormalizer.parsePickerOptionName(description: desc, title: title) else {
                    continue
                }
                if ordered.contains(where: { $0.caseInsensitiveCompare(parsed) == .orderedSame }) {
                    continue
                }
                ordered.append(parsed)
            }
            return ordered.isEmpty ? nil : ordered
        }

        guard let extracted, !extracted.isEmpty else { return nil }
        let existing = pickerCache.load(
            expectedAppVersion: appVersion,
            expectedAccountAlias: accountAlias
        )
        if !ModelPickerCache.shouldAcceptWrite(
            existing: existing,
            incomingSource: .popover,
            expectedAppVersion: appVersion,
            expectedAccountAlias: accountAlias
        ), let existing {
            adoptPickerDiskEntryLocked(existing, stale: false)
            return existing.models
        }
        let now = CFAbsoluteTimeGetCurrent()
        cache.cachedPickerModels = extracted
        cache.cachedPickerAppVersion = appVersion
        cache.cachedPickerAccountAlias = accountAlias
        cache.cachedPickerSource = .popover
        cache.cachedPickerProbedAt = now
        cache.cachedPickerAdoptedAt = now
        cache.cachedPickerStale = false
        cache.pickerProbeBackoffUntil = 0
        pickerCache.save(
            models: extracted,
            appBundleVersion: appVersion,
            accountAlias: accountAlias,
            source: .popover
        )
        return extracted
    }

    private static let pickerOptionAttributes: CFArray = [
        kAXDescriptionAttribute,
        kAXTitleAttribute,
    ] as CFArray

    private func findPickerPopover(in window: AXUIElement, button: AXUIElement) -> AXUIElement? {
        if let onButton = axFind(button, maxDepth: 4, where: {
            axString($0, kAXRoleAttribute) == "AXPopover"
        }) {
            return onButton
        }
        if let inWindow = axFind(window, maxDepth: 10, where: {
            axString($0, kAXRoleAttribute) == "AXPopover"
        }) {
            return inWindow
        }
        return nil
    }
}
