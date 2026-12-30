import Foundation

final class ModelPickerCacheTests {
    func runAll() throws {
        try testAtomicSaveAndLoadV2RoundTripWithPermissions()
        try testV1JSONRejectedAsMiss()
        try testSchemaAndAppVersionMismatchReturnsNil()
        try testAccountAliasIsolation()
        try testTTLExpiryReturnsNil()
        try testFutureProbedAtReturnsNil()
        try testCorruptJSONReturnsNil()
        try testInvalidateRemovesFile()
        try testSaveRejectsEmptyFieldsAndNonSwitchableModels()
        try testLoadRejectsEmptyExpectedAppVersionOrAccountAlias()
        testShouldAcceptWriteRules()
        try testSaveCrossProcessGuardPreservesFreshCycle()
        try testIsStalePopoverVsCycle()
        testPickerCycleCaptureReturningCycle()
        testPickerCycleCaptureNonReturningCycle()
        testPickerCycleCaptureThreeModelRingWithUnreachableInitial()
        testPickerCycleCaptureIgnoresEmptyAndNonSwitchableNames()
        testPickerCycleCapturePartialAndSingleModelStillInvalidate()
        testColdMemoryStalePopoverRecheckUnderLock()
        testScopedStaleDoesNotLeakAcrossAccountSwitch()
        try testPreserveFreshCycleWithEmptyScopeKeepsDiskCache()
        try testInvalidateSkipsDiskDeleteWhenAccountAliasEmpty()
        testMemoryFreshAdoptionWindowWithinDiskTTL()
        testPassiveCycleProbeSkipsAutoAndPlaceholders()
    }

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("model-picker-cache-\(label)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testAtomicSaveAndLoadV2RoundTripWithPermissions() throws {
        let dir = try makeTempDir("save-load-v2")
        defer { try? FileManager.default.removeItem(at: dir) }

        let cache = ModelPickerCache(directory: dir)
        let now = Date(timeIntervalSince1970: 1_766_580_000)

        XCTAssertTrue(
            cache.save(
                models: ["Helium", "Neon", "Carbon", "neon", "Auto"],
                appBundleVersion: "1.2.3 (456)",
                accountAlias: "user1",
                source: .popover,
                now: now
            )
        )
        let loadedPopover = cache.load(
            expectedAppVersion: "1.2.3 (456)",
            expectedAccountAlias: "user1",
            ttl: 3600,
            now: now.addingTimeInterval(120)
        )
        XCTAssertNotNil(loadedPopover)
        XCTAssertEqual(loadedPopover?.schemaVersion, 2)
        XCTAssertEqual(loadedPopover?.appBundleVersion, "1.2.3 (456)")
        XCTAssertEqual(loadedPopover?.accountAlias, "user1")
        XCTAssertEqual(loadedPopover?.source, .popover)
        XCTAssertEqual(loadedPopover?.models, ["Helium", "Neon", "Carbon"])

        let attrs = try FileManager.default.attributesOfItem(atPath: cache.fileURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o600)

        XCTAssertTrue(
            cache.save(
                models: ["Helium", "Neon"],
                appBundleVersion: "1.2.3 (456)",
                accountAlias: "user1",
                source: .cycle,
                now: now.addingTimeInterval(180)
            )
        )
        let loadedCycle = cache.load(
            expectedAppVersion: "1.2.3 (456)",
            expectedAccountAlias: "user1",
            ttl: 3600,
            now: now.addingTimeInterval(240)
        )
        XCTAssertNotNil(loadedCycle)
        XCTAssertEqual(loadedCycle?.schemaVersion, 2)
        XCTAssertEqual(loadedCycle?.accountAlias, "user1")
        XCTAssertEqual(loadedCycle?.source, .cycle)
        XCTAssertEqual(loadedCycle?.models, ["Helium", "Neon"])
    }

    func testV1JSONRejectedAsMiss() throws {
        let dir = try makeTempDir("v1-miss")
        defer { try? FileManager.default.removeItem(at: dir) }

        let cache = ModelPickerCache(directory: dir)
        let now = Date(timeIntervalSince1970: 1_766_580_000)
        let v1JSON = """
        {"schemaVersion":1,"appBundleVersion":"1.0.0 (100)","probedAt":"2025-12-24T12:40:00Z","models":["Helium","Neon"]}
        """
        try Data(v1JSON.utf8).write(to: cache.fileURL)
        XCTAssertNil(cache.load(expectedAppVersion: "1.0.0 (100)", expectedAccountAlias: "user1", now: now))
    }

    func testSchemaAndAppVersionMismatchReturnsNil() throws {
        let dir = try makeTempDir("version-mismatch")
        defer { try? FileManager.default.removeItem(at: dir) }

        let cache = ModelPickerCache(directory: dir)
        let now = Date(timeIntervalSince1970: 1_766_580_000)
        XCTAssertTrue(
            cache.save(
                models: ["Helium", "Neon"],
                appBundleVersion: "1.0.0 (100)",
                accountAlias: "user1",
                source: .cycle,
                now: now
            )
        )

        XCTAssertNil(cache.load(expectedAppVersion: "1.0.1 (101)", expectedAccountAlias: "user1", now: now))

        // Write a mismatched schemaVersion directly.
        let badSchema = """
        {"schemaVersion":999,"appBundleVersion":"1.0.0 (100)","accountAlias":"user1","source":"cycle","probedAt":"2025-12-24T12:40:00Z","models":["Helium"]}
        """
        try Data(badSchema.utf8).write(to: cache.fileURL)
        XCTAssertNil(cache.load(expectedAppVersion: "1.0.0 (100)", expectedAccountAlias: "user1", now: now))
    }

    func testAccountAliasIsolation() throws {
        let dir = try makeTempDir("account-isolation")
        defer { try? FileManager.default.removeItem(at: dir) }

        let cache = ModelPickerCache(directory: dir)
        let now = Date(timeIntervalSince1970: 1_766_580_000)
        XCTAssertTrue(
            cache.save(
                models: ["Helium", "Neon"],
                appBundleVersion: "1.0.0 (100)",
                accountAlias: "user1",
                source: .cycle,
                now: now
            )
        )
        XCTAssertNotNil(cache.load(expectedAppVersion: "1.0.0 (100)", expectedAccountAlias: "user1", now: now))
        XCTAssertNil(cache.load(expectedAppVersion: "1.0.0 (100)", expectedAccountAlias: "user2", now: now))
    }

    func testTTLExpiryReturnsNil() throws {
        let dir = try makeTempDir("ttl")
        defer { try? FileManager.default.removeItem(at: dir) }

        let cache = ModelPickerCache(directory: dir)
        let t0 = Date(timeIntervalSince1970: 1_766_580_000)
        XCTAssertTrue(
            cache.save(
                models: ["Helium", "Carbon"],
                appBundleVersion: "2.0.0 (200)",
                accountAlias: "user1",
                source: .cycle,
                now: t0
            )
        )

        XCTAssertNotNil(
            cache.load(
                expectedAppVersion: "2.0.0 (200)",
                expectedAccountAlias: "user1",
                ttl: ModelPickerCache.defaultDiskTTL,
                now: t0.addingTimeInterval(ModelPickerCache.defaultDiskTTL - 1)
            )
        )
        XCTAssertNil(
            cache.load(
                expectedAppVersion: "2.0.0 (200)",
                expectedAccountAlias: "user1",
                ttl: ModelPickerCache.defaultDiskTTL,
                now: t0.addingTimeInterval(ModelPickerCache.defaultDiskTTL + 1)
            )
        )
    }

    func testCorruptJSONReturnsNil() throws {
        let dir = try makeTempDir("corrupt")
        defer { try? FileManager.default.removeItem(at: dir) }

        let cache = ModelPickerCache(directory: dir)
        try Data("{not valid json".utf8).write(to: cache.fileURL)
        XCTAssertNil(cache.load(expectedAppVersion: "1.0.0 (100)", expectedAccountAlias: "user1"))
    }

    func testInvalidateRemovesFile() throws {
        let dir = try makeTempDir("invalidate")
        defer { try? FileManager.default.removeItem(at: dir) }

        let cache = ModelPickerCache(directory: dir)
        XCTAssertTrue(
            cache.save(
                models: ["Helium"],
                appBundleVersion: "1.0.0 (100)",
                accountAlias: "user1",
                source: .popover
            )
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: cache.fileURL.path))
        cache.invalidate()
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.fileURL.path))
    }

    func testFutureProbedAtReturnsNil() throws {
        let dir = try makeTempDir("future")
        defer { try? FileManager.default.removeItem(at: dir) }

        let cache = ModelPickerCache(directory: dir)
        let now = Date(timeIntervalSince1970: 1_766_580_000)
        XCTAssertTrue(
            cache.save(
                models: ["Helium", "Neon"],
                appBundleVersion: "1.0.0 (100)",
                accountAlias: "user1",
                source: .cycle,
                now: now
            )
        )
        XCTAssertNil(
            cache.load(
                expectedAppVersion: "1.0.0 (100)",
                expectedAccountAlias: "user1",
                now: now.addingTimeInterval(-1)
            )
        )
    }

    func testSaveRejectsEmptyFieldsAndNonSwitchableModels() throws {
        let dir = try makeTempDir("reject-save")
        defer { try? FileManager.default.removeItem(at: dir) }

        let cache = ModelPickerCache(directory: dir)
        XCTAssertFalse(cache.save(models: ["Helium"], appBundleVersion: "", accountAlias: "user1", source: .cycle))
        XCTAssertFalse(cache.save(models: ["Helium"], appBundleVersion: "1.0.0 (100)", accountAlias: "", source: .cycle))
        XCTAssertFalse(cache.save(models: [], appBundleVersion: "1.0.0 (100)", accountAlias: "user1", source: .cycle))
        XCTAssertFalse(
            cache.save(
                models: ["Auto", "default", "gpt-5", "openai/gpt-4o"],
                appBundleVersion: "1.0.0 (100)",
                accountAlias: "user1",
                source: .cycle
            )
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.fileURL.path))
    }

    func testLoadRejectsEmptyExpectedAppVersionOrAccountAlias() throws {
        let dir = try makeTempDir("empty-expected")
        defer { try? FileManager.default.removeItem(at: dir) }

        let cache = ModelPickerCache(directory: dir)
        XCTAssertTrue(
            cache.save(
                models: ["Helium"],
                appBundleVersion: "1.0.0 (100)",
                accountAlias: "user1",
                source: .cycle
            )
        )
        XCTAssertNil(cache.load(expectedAppVersion: "", expectedAccountAlias: "user1"))
        XCTAssertNil(cache.load(expectedAppVersion: "1.0.0 (100)", expectedAccountAlias: ""))
    }

    func testShouldAcceptWriteRules() {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let t0 = Date(timeIntervalSince1970: 1_766_580_000)
        let freshCycle = ModelPickerCacheEntry(
            schemaVersion: ModelPickerCache.currentSchemaVersion,
            appBundleVersion: "1.0.0 (100)",
            accountAlias: "user1",
            source: .cycle,
            probedAt: formatter.string(from: t0),
            models: ["Helium", "Neon"]
        )
        let freshPopover = ModelPickerCacheEntry(
            schemaVersion: ModelPickerCache.currentSchemaVersion,
            appBundleVersion: "1.0.0 (100)",
            accountAlias: "user1",
            source: .popover,
            probedAt: formatter.string(from: t0),
            models: ["Helium", "Neon", "Carbon"]
        )

        // Popover rejected over fresh cycle for same version + account.
        XCTAssertFalse(
            ModelPickerCache.shouldAcceptWrite(
                existing: freshCycle,
                incomingSource: .popover,
                expectedAppVersion: "1.0.0 (100)",
                expectedAccountAlias: "user1",
                now: t0.addingTimeInterval(60),
                ttl: 3600
            )
        )
        // Popover accepted after TTL expiry.
        XCTAssertTrue(
            ModelPickerCache.shouldAcceptWrite(
                existing: freshCycle,
                incomingSource: .popover,
                expectedAppVersion: "1.0.0 (100)",
                expectedAccountAlias: "user1",
                now: t0.addingTimeInterval(3601),
                ttl: 3600
            )
        )
        // Popover accepted after appBundleVersion change.
        XCTAssertTrue(
            ModelPickerCache.shouldAcceptWrite(
                existing: freshCycle,
                incomingSource: .popover,
                expectedAppVersion: "1.0.1 (101)",
                expectedAccountAlias: "user1",
                now: t0.addingTimeInterval(60),
                ttl: 3600
            )
        )
        // Popover accepted after accountAlias change.
        XCTAssertTrue(
            ModelPickerCache.shouldAcceptWrite(
                existing: freshCycle,
                incomingSource: .popover,
                expectedAppVersion: "1.0.0 (100)",
                expectedAccountAlias: "user2",
                now: t0.addingTimeInterval(60),
                ttl: 3600
            )
        )
        // Cycle always overwrites popover.
        XCTAssertTrue(
            ModelPickerCache.shouldAcceptWrite(
                existing: freshPopover,
                incomingSource: .cycle,
                expectedAppVersion: "1.0.0 (100)",
                expectedAccountAlias: "user1",
                now: t0.addingTimeInterval(60),
                ttl: 3600
            )
        )
        // Empty expected version or account rejected.
        XCTAssertFalse(
            ModelPickerCache.shouldAcceptWrite(
                existing: nil,
                incomingSource: .cycle,
                expectedAppVersion: "",
                expectedAccountAlias: "user1",
                now: t0
            )
        )
        XCTAssertFalse(
            ModelPickerCache.shouldAcceptWrite(
                existing: nil,
                incomingSource: .cycle,
                expectedAppVersion: "1.0.0 (100)",
                expectedAccountAlias: "",
                now: t0
            )
        )
    }

    func testSaveCrossProcessGuardPreservesFreshCycle() throws {
        let dir = try makeTempDir("cross-process-guard")
        defer { try? FileManager.default.removeItem(at: dir) }

        let cache = ModelPickerCache(directory: dir)
        let t0 = Date(timeIntervalSince1970: 1_766_580_000)

        XCTAssertTrue(
            cache.save(
                models: ["Helium", "Neon"],
                appBundleVersion: "1.0.0 (100)",
                accountAlias: "user1",
                source: .cycle,
                now: t0
            )
        )
        // A concurrent popover write must not overwrite the fresh cycle file on disk.
        XCTAssertFalse(
            cache.save(
                models: ["Helium", "Neon", "Carbon"],
                appBundleVersion: "1.0.0 (100)",
                accountAlias: "user1",
                source: .popover,
                now: t0.addingTimeInterval(60)
            )
        )
        let loaded = cache.load(
            expectedAppVersion: "1.0.0 (100)",
            expectedAccountAlias: "user1",
            now: t0.addingTimeInterval(120)
        )
        XCTAssertEqual(loaded?.source, .cycle)
        XCTAssertEqual(loaded?.models, ["Helium", "Neon"])
    }

    func testIsStalePopoverVsCycle() throws {
        let dir = try makeTempDir("stale-live")
        defer { try? FileManager.default.removeItem(at: dir) }

        let cache = ModelPickerCache(directory: dir)
        let t0 = Date(timeIntervalSince1970: 1_766_580_000)

        XCTAssertTrue(
            cache.save(
                models: ["Helium", "Neon"],
                appBundleVersion: "1.0.0 (100)",
                accountAlias: "user1",
                source: .popover,
                now: t0
            )
        )
        guard let popoverEntry = cache.load(
            expectedAppVersion: "1.0.0 (100)",
            expectedAccountAlias: "user1",
            now: t0.addingTimeInterval(60)
        ) else {
            XCTFail("expected popover disk entry to load")
            return
        }
        // Live AX model absent from a `.popover` entry -> stale so caller re-probes.
        XCTAssertTrue(ModelPickerCache.isStale(entry: popoverEntry, liveCurrent: "Carbon"))
        XCTAssertFalse(ModelPickerCache.isStale(entry: popoverEntry, liveCurrent: "neon"))
        XCTAssertFalse(ModelPickerCache.isStale(entry: popoverEntry, liveCurrent: "Auto"))
        XCTAssertFalse(ModelPickerCache.isStale(entry: popoverEntry, liveCurrent: "default"))
        XCTAssertFalse(ModelPickerCache.isStale(entry: popoverEntry, liveCurrent: nil))
        XCTAssertEqual(ModelPickerCache.probedAtReferenceInterval(popoverEntry), t0.timeIntervalSinceReferenceDate)

        // `.cycle` entries are never marked stale by passive live reads.
        XCTAssertTrue(
            cache.save(
                models: ["Helium", "Neon"],
                appBundleVersion: "1.0.0 (100)",
                accountAlias: "user1",
                source: .cycle,
                now: t0.addingTimeInterval(120)
            )
        )
        guard let cycleEntry = cache.load(
            expectedAppVersion: "1.0.0 (100)",
            expectedAccountAlias: "user1",
            now: t0.addingTimeInterval(180)
        ) else {
            XCTFail("expected cycle disk entry to load")
            return
        }
        XCTAssertFalse(ModelPickerCache.isStale(entry: cycleEntry, liveCurrent: "Carbon"))
        XCTAssertFalse(ModelPickerCache.isStale(entry: cycleEntry, liveCurrent: "Helium"))
    }

    func testPickerCycleCaptureReturningCycle() {
        var capture = PickerCycleCapture(initial: "Neon")
        XCTAssertEqual(capture.observe("Helium"), .continue)
        XCTAssertTrue(capture.shouldInvalidateOnFailure)
        XCTAssertEqual(
            capture.observe("Neon"),
            .closedCycle(ring: ["Neon", "Helium"], returnedToInitial: true)
        )
        XCTAssertTrue(capture.recordedFullCycle)
        XCTAssertFalse(capture.shouldInvalidateOnFailure)
    }

    func testPickerCycleCaptureNonReturningCycle() {
        var capture = PickerCycleCapture(initial: "Carbon")
        XCTAssertEqual(capture.observe("Neon"), .continue)
        XCTAssertEqual(capture.observe("Helium"), .continue)
        XCTAssertEqual(
            capture.observe("Neon"),
            .closedCycle(ring: ["Neon", "Helium"], returnedToInitial: false)
        )
        XCTAssertTrue(capture.recordedFullCycle)
        XCTAssertFalse(capture.shouldInvalidateOnFailure)
    }

    func testPickerCycleCaptureThreeModelRingWithUnreachableInitial() {
        var capture = PickerCycleCapture(initial: "Carbon")
        XCTAssertEqual(capture.observe("Helium"), .continue)
        XCTAssertEqual(capture.observe("Neon"), .continue)
        XCTAssertEqual(capture.observe("Argon"), .continue)
        XCTAssertEqual(
            capture.observe("Helium"),
            .closedCycle(ring: ["Helium", "Neon", "Argon"], returnedToInitial: false)
        )
        XCTAssertTrue(capture.recordedFullCycle)
        XCTAssertFalse(capture.shouldInvalidateOnFailure)
    }

    func testPickerCycleCaptureIgnoresEmptyAndNonSwitchableNames() {
        var capture = PickerCycleCapture(initial: "Auto")
        XCTAssertEqual(capture.observe(""), .continue)
        XCTAssertEqual(capture.observe("default"), .continue)
        XCTAssertEqual(capture.observe("Neon"), .continue)
        XCTAssertEqual(capture.observe("Auto"), .continue)
        XCTAssertEqual(capture.observe("Helium"), .continue)
        XCTAssertEqual(
            capture.observe("Neon"),
            .closedCycle(ring: ["Neon", "Helium"], returnedToInitial: false)
        )
    }

    func testPickerCycleCapturePartialAndSingleModelStillInvalidate() {
        var partial = PickerCycleCapture(initial: "Helium")
        XCTAssertEqual(partial.observe("Neon"), .continue)
        XCTAssertFalse(partial.recordedFullCycle)
        XCTAssertTrue(partial.shouldInvalidateOnFailure)

        var single = PickerCycleCapture(initial: "Helium")
        XCTAssertEqual(single.observe("Helium"), .continue)
        XCTAssertFalse(single.recordedFullCycle)
        XCTAssertTrue(single.shouldInvalidateOnFailure)
    }

    func testColdMemoryStalePopoverRecheckUnderLock() {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let t1 = formatter.string(from: Date(timeIntervalSince1970: 1_766_580_000))
        let t2 = formatter.string(from: Date(timeIntervalSince1970: 1_766_580_060))

        func entry(_ source: ModelPickerSource, _ probedAt: String) -> ModelPickerCacheEntry {
            ModelPickerCacheEntry(
                schemaVersion: ModelPickerCache.currentSchemaVersion,
                appBundleVersion: "1.0.0 (100)",
                accountAlias: "user1",
                source: source,
                probedAt: probedAt,
                models: ["Helium", "Neon"]
            )
        }

        let stalePopover = entry(.popover, t1)
        // Pre-lock with cold (not yet stale) memory: the disk `.popover` entry is adopted and
        // flagged stale relative to the live model.
        XCTAssertTrue(ModelPickerCache.canAdoptDiskEntryBeforeLock(entry: stalePopover, scopedStale: false))
        // Under lock after `invalidateCrossProcessUICache()` cleared the live model name, the exact
        // same stale `.popover` entry must NOT be re-adopted without probing.
        XCTAssertFalse(
            ModelPickerCache.canAdoptDiskEntryUnderLock(
                entry: stalePopover,
                scopedStale: true,
                rejectedStaleProbedAt: t1
            )
        )
        // `.cycle` is authoritative and is always re-adopted.
        XCTAssertTrue(
            ModelPickerCache.canAdoptDiskEntryUnderLock(
                entry: entry(.cycle, t1),
                scopedStale: true,
                rejectedStaleProbedAt: t1
            )
        )
        // A strictly newer `.popover` (e.g. written by another process) is re-adopted.
        XCTAssertTrue(
            ModelPickerCache.canAdoptDiskEntryUnderLock(
                entry: entry(.popover, t2),
                scopedStale: true,
                rejectedStaleProbedAt: t1
            )
        )
        // Non-stale scope: normal adoption of the `.popover` entry.
        XCTAssertTrue(
            ModelPickerCache.canAdoptDiskEntryUnderLock(
                entry: stalePopover,
                scopedStale: false,
                rejectedStaleProbedAt: nil
            )
        )
        // Stale scope with no captured rejected entry: probe instead of adopting a `.popover`.
        XCTAssertFalse(
            ModelPickerCache.canAdoptDiskEntryUnderLock(
                entry: stalePopover,
                scopedStale: true,
                rejectedStaleProbedAt: nil
            )
        )
    }

    func testScopedStaleDoesNotLeakAcrossAccountSwitch() {
        let cachedVersion = "1.0.0 (100)"
        let cachedAlias = "user1"
        let staleFlag = true

        // Same scope: stale applies (blocks the same scope's `.popover` disk entry).
        let staleForA = ModelPickerCache.scopedStale(
            cachedPickerStale: staleFlag,
            cachedAppVersion: cachedVersion,
            cachedAccountAlias: cachedAlias,
            expectedAppVersion: cachedVersion,
            expectedAccountAlias: "user1"
        )
        XCTAssertTrue(staleForA)

        // Same-process account switch: A's stale flag must not apply to B's scope.
        let staleForB = ModelPickerCache.scopedStale(
            cachedPickerStale: staleFlag,
            cachedAppVersion: cachedVersion,
            cachedAccountAlias: cachedAlias,
            expectedAppVersion: cachedVersion,
            expectedAccountAlias: "user2"
        )
        XCTAssertFalse(staleForB)

        // App version change: stale must not apply either.
        let staleForNewVersion = ModelPickerCache.scopedStale(
            cachedPickerStale: staleFlag,
            cachedAppVersion: cachedVersion,
            cachedAccountAlias: cachedAlias,
            expectedAppVersion: "1.0.1 (101)",
            expectedAccountAlias: "user1"
        )
        XCTAssertFalse(staleForNewVersion)

        // Transiently empty scope: never stale.
        XCTAssertFalse(
            ModelPickerCache.scopedStale(
                cachedPickerStale: staleFlag,
                cachedAppVersion: cachedVersion,
                cachedAccountAlias: cachedAlias,
                expectedAppVersion: "",
                expectedAccountAlias: "user1"
            )
        )
        XCTAssertFalse(
            ModelPickerCache.scopedStale(
                cachedPickerStale: staleFlag,
                cachedAppVersion: cachedVersion,
                cachedAccountAlias: cachedAlias,
                expectedAppVersion: cachedVersion,
                expectedAccountAlias: ""
            )
        )

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let probedAt = formatter.string(from: Date(timeIntervalSince1970: 1_766_580_000))
        let popoverB = ModelPickerCacheEntry(
            schemaVersion: ModelPickerCache.currentSchemaVersion,
            appBundleVersion: cachedVersion,
            accountAlias: "user2",
            source: .popover,
            probedAt: probedAt,
            models: ["Helium", "Neon"]
        )
        // B's fresh `.popover` disk entry is adopted (not rejected by A's stale flag).
        XCTAssertTrue(ModelPickerCache.canAdoptDiskEntryBeforeLock(entry: popoverB, scopedStale: staleForB))
        let popoverA = ModelPickerCacheEntry(
            schemaVersion: ModelPickerCache.currentSchemaVersion,
            appBundleVersion: cachedVersion,
            accountAlias: "user1",
            source: .popover,
            probedAt: probedAt,
            models: ["Helium", "Neon"]
        )
        // A's `.popover` disk entry is still rejected while A is stale.
        XCTAssertFalse(ModelPickerCache.canAdoptDiskEntryBeforeLock(entry: popoverA, scopedStale: staleForA))
    }

    func testPreserveFreshCycleWithEmptyScopeKeepsDiskCache() throws {
        // Transiently unreadable scope (`appVersion` or `accountAlias` empty): preserve disk cache.
        XCTAssertTrue(
            ModelPickerCache.shouldPreserveDiskCacheOnInvalidate(
                preserveFreshCycle: true,
                scopeAvailable: false
            )
        )
        // Available scope: normal path (may invalidate when no fresh `.cycle` exists).
        XCTAssertFalse(
            ModelPickerCache.shouldPreserveDiskCacheOnInvalidate(
                preserveFreshCycle: true,
                scopeAvailable: true
            )
        )
        // Explicit invalidation always clears the disk cache.
        XCTAssertFalse(
            ModelPickerCache.shouldPreserveDiskCacheOnInvalidate(
                preserveFreshCycle: false,
                scopeAvailable: false
            )
        )

        // On-disk check: a valid `.cycle` file survives when scope is transiently unavailable.
        let dir = try makeTempDir("preserve-empty-scope")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ModelPickerCache(directory: dir)
        let now = Date(timeIntervalSince1970: 1_766_580_000)
        XCTAssertTrue(
            cache.save(
                models: ["Helium", "Neon"],
                appBundleVersion: "1.0.0 (100)",
                accountAlias: "user1",
                source: .cycle,
                now: now
            )
        )
        // With empty scope the fresh cycle cannot be loaded...
        XCTAssertNil(cache.load(expectedAppVersion: "", expectedAccountAlias: ""))
        // ...so the preserve rule must skip `invalidate()` and the `.cycle` file remains readable.
        let preserveDisk = ModelPickerCache.shouldPreserveDiskCacheOnInvalidate(
            preserveFreshCycle: true,
            scopeAvailable: false
        )
        if !preserveDisk {
            cache.invalidate()
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: cache.fileURL.path))
        let loaded = cache.load(
            expectedAppVersion: "1.0.0 (100)",
            expectedAccountAlias: "user1",
            now: now.addingTimeInterval(60)
        )
        XCTAssertEqual(loaded?.source, .cycle)
        XCTAssertEqual(loaded?.models, ["Helium", "Neon"])
    }

    func testInvalidateSkipsDiskDeleteWhenAccountAliasEmpty() throws {
        let dir = try makeTempDir("picker-empty-alias")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ModelPickerCache(directory: dir)
        let now = Date(timeIntervalSince1970: 1_766_580_000)
        XCTAssertTrue(
            cache.save(
                models: ["Helium"],
                appBundleVersion: "9.0",
                accountAlias: "user1",
                source: .popover,
                now: now
            )
        )
        let path = cache.fileURL.path
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        let accountAlias = ""
        if accountAlias.isEmpty {
            // Mirrors LiveGeminiAXDriver.invalidatePickerCache guard before disk invalidate.
        } else {
            cache.invalidate(expectedAppVersion: "9.0", expectedAccountAlias: accountAlias)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        cache.invalidate(expectedAppVersion: "9.0", expectedAccountAlias: "user1")
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }

    func testMemoryFreshAdoptionWindowWithinDiskTTL() {
        let hour: TimeInterval = 3600
        let probedAt: CFAbsoluteTime = 1_000_000

        // Fresh initial probe at t=0: valid for [0, 6h), revalidates against disk at 6h.
        XCTAssertTrue(ModelPickerCache.isMemoryFresh(probedAt: probedAt, adoptedAt: probedAt, now: probedAt + 5 * hour))
        XCTAssertFalse(ModelPickerCache.isMemoryFresh(probedAt: probedAt, adoptedAt: probedAt, now: probedAt + 6 * hour))

        // Disk entry adopted at t=7h (probedAt=0, adoptedAt=7h): stays fresh in memory for [7h, 13h).
        let adopted7h = probedAt + 7 * hour
        XCTAssertTrue(ModelPickerCache.isMemoryFresh(probedAt: probedAt, adoptedAt: adopted7h, now: probedAt + 7 * hour + 1))
        XCTAssertTrue(ModelPickerCache.isMemoryFresh(probedAt: probedAt, adoptedAt: adopted7h, now: probedAt + 12 * hour))
        XCTAssertFalse(ModelPickerCache.isMemoryFresh(probedAt: probedAt, adoptedAt: adopted7h, now: probedAt + 13 * hour))

        // Disk entry adopted at t=20h (probedAt=0, adoptedAt=20h): fresh until 24h probe expiry, then expires at 24h.
        let adopted20h = probedAt + 20 * hour
        XCTAssertTrue(ModelPickerCache.isMemoryFresh(probedAt: probedAt, adoptedAt: adopted20h, now: probedAt + 23 * hour))
        XCTAssertFalse(
            ModelPickerCache.isMemoryFresh(probedAt: probedAt, adoptedAt: adopted20h, now: probedAt + 24 * hour),
            "memory cache must never outlive the 24h probe lifetime"
        )
    }

    func testPassiveCycleProbeSkipsAutoAndPlaceholders() {
        for skipped in ["", "   ", "Auto", "auto", "Used auto model selection", "default", "DEFAULT"] {
            XCTAssertTrue(
                ModelPickerCache.shouldSkipPassiveCycleProbe(initialModel: skipped),
                "passive cycle probe must skip \(skipped)"
            )
        }
        for allowed in ["Neon", "Helium", "Carbon", "Used Neon model"] {
            XCTAssertFalse(
                ModelPickerCache.shouldSkipPassiveCycleProbe(initialModel: allowed),
                "passive cycle probe should allow \(allowed)"
            )
        }
    }
}
