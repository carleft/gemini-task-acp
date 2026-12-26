import Darwin
import Foundation

final class AccessibilityPromptTests {
    func runAll() throws {
        testRequestParsingValidation()
        try testClaimRejectsUnsafeAndInvalidRequests()
        try testClaimSingleAndConcurrent()
        try testResultFieldsAndPermissions()
        testProcessAncestry()
        testPermissionWrapper()
        try testCoordinatorMockBypassAndNoRequest()
        try testCoordinatorConsumesValidRequest()
        try testCoordinatorCompletesSynchronouslyWithoutDispatch()
        try testCoordinatorSkipsWrongAncestry()
        try testCoordinatorAlreadyTrustedDoesNotPromptAgain()
        try testFutureExpiryCapAndExpiredReplacementRace()
    }

    private func makeStateDir(_ prefix: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        _ = chmod(url.path, 0o700)
        return url
    }

    private func writeRequest(
        _ dir: URL,
        nonce: String = "0123456789abcdef0123456789abcdef",
        expected: String = "/tmp/launcher",
        expiresAt: TimeInterval = Date().timeIntervalSince1970 + 600,
        mode: mode_t = 0o600
    ) throws -> URL {
        let payload: [String: Any] = [
            "schemaVersion": 1,
            "nonce": nonce,
            "expectedResponsibleExecutable": expected,
            "expiresAt": expiresAt,
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let url = dir.appendingPathComponent(AccessibilityPromptRequestStore.requestFileName)
        try data.write(to: url)
        _ = chmod(url.path, mode)
        return url
    }

    private func readJSON(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) else {
            return nil
        }
        return object as? [String: Any]
    }

    private func encoded(_ payload: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data()
    }

    private func testRequestParsingValidation() {
        let valid: [String: Any] = [
            "schemaVersion": 1,
            "nonce": "abcdef0123456789",
            "expectedResponsibleExecutable": "/Users/example/.t3/runtime/launcher/t3",
            "expiresAt": 2_000_000_000,
        ]
        let parsed = AccessibilityPromptRequest.parse(encoded(valid))
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.nonce, "abcdef0123456789")
        XCTAssertEqual(parsed?.expectedResponsibleExecutable, "/Users/example/.t3/runtime/launcher/t3")
        XCTAssertEqual(parsed?.expiresAt, 2_000_000_000)

        var unknownKey = valid
        unknownKey["extra"] = "x"
        XCTAssertNil(AccessibilityPromptRequest.parse(encoded(unknownKey)))

        var wrongVersion = valid
        wrongVersion["schemaVersion"] = 2
        XCTAssertNil(AccessibilityPromptRequest.parse(encoded(wrongVersion)))

        var boolVersion = valid
        boolVersion["schemaVersion"] = true
        XCTAssertNil(AccessibilityPromptRequest.parse(encoded(boolVersion)))

        for badNonce in ["short", "has space", "bad/slash", "bad.dot", String(repeating: "a", count: 129)] {
            var payload = valid
            payload["nonce"] = badNonce
            XCTAssertNil(AccessibilityPromptRequest.parse(encoded(payload)), "nonce \(badNonce) must be rejected")
        }

        for badPath in ["", "relative/path", "/tmp/bad\npath", "/tmp/bad\u{0}path"] {
            var payload = valid
            payload["expectedResponsibleExecutable"] = badPath
            XCTAssertNil(AccessibilityPromptRequest.parse(encoded(payload)), "path \(badPath) must be rejected")
        }

        for badExpiry in [0, -5, true] as [Any] {
            var payload = valid
            payload["expiresAt"] = badExpiry
            XCTAssertNil(AccessibilityPromptRequest.parse(encoded(payload)), "expiry \(badExpiry) must be rejected")
        }

        var missingExpiry = valid
        missingExpiry.removeValue(forKey: "expiresAt")
        XCTAssertNil(AccessibilityPromptRequest.parse(encoded(missingExpiry)))

        let oversized = Data(repeating: 0x20, count: AccessibilityPromptRequest.maxFileBytes + 1)
        XCTAssertNil(AccessibilityPromptRequest.parse(oversized))
        XCTAssertNil(AccessibilityPromptRequest.parse(Data()))
    }

    private func testClaimRejectsUnsafeAndInvalidRequests() throws {
        let requestName = AccessibilityPromptRequestStore.requestFileName

        // Wrong uid (injected) rejects and leaves the request untouched.
        let uidDir = try makeStateDir("acc-uid")
        defer { try? FileManager.default.removeItem(at: uidDir) }
        _ = try writeRequest(uidDir, expected: "/tmp/launcher")
        let wrongUidStore = AccessibilityPromptRequestStore(
            directory: uidDir,
            uid: geteuid() &+ 1,
            ancestorProvider: { ["/tmp/launcher"] }
        )
        XCTAssertNil(wrongUidStore.claimValidRequest())
        XCTAssertTrue(FileManager.default.fileExists(atPath: uidDir.appendingPathComponent(requestName).path))

        // Group/world-readable mode rejects.
        let modeDir = try makeStateDir("acc-mode")
        defer { try? FileManager.default.removeItem(at: modeDir) }
        _ = try writeRequest(modeDir, expected: "/tmp/launcher", mode: 0o644)
        let modeStore = AccessibilityPromptRequestStore(
            directory: modeDir,
            ancestorProvider: { ["/tmp/launcher"] }
        )
        XCTAssertNil(modeStore.claimValidRequest())
        XCTAssertTrue(FileManager.default.fileExists(atPath: modeDir.appendingPathComponent(requestName).path))

        // Symlink request rejects.
        let linkDir = try makeStateDir("acc-symlink")
        defer { try? FileManager.default.removeItem(at: linkDir) }
        let target = linkDir.appendingPathComponent("target.json")
        let payload = encoded([
            "schemaVersion": 1,
            "nonce": "abcdef0123456789",
            "expectedResponsibleExecutable": "/tmp/launcher",
            "expiresAt": Date().timeIntervalSince1970 + 600,
        ])
        try payload.write(to: target)
        _ = chmod(target.path, 0o600)
        try FileManager.default.createSymbolicLink(
            at: linkDir.appendingPathComponent(requestName),
            withDestinationURL: target
        )
        let linkStore = AccessibilityPromptRequestStore(
            directory: linkDir,
            ancestorProvider: { ["/tmp/launcher"] }
        )
        XCTAssertNil(linkStore.claimValidRequest())

        // Malformed JSON rejects.
        let malformedDir = try makeStateDir("acc-malformed")
        defer { try? FileManager.default.removeItem(at: malformedDir) }
        let malformedURL = malformedDir.appendingPathComponent(requestName)
        try Data("not json".utf8).write(to: malformedURL)
        _ = chmod(malformedURL.path, 0o600)
        let malformedStore = AccessibilityPromptRequestStore(
            directory: malformedDir,
            ancestorProvider: { ["/tmp/launcher"] }
        )
        XCTAssertNil(malformedStore.claimValidRequest())

        // Oversized request rejects.
        let oversizedDir = try makeStateDir("acc-oversized")
        defer { try? FileManager.default.removeItem(at: oversizedDir) }
        let oversizedURL = oversizedDir.appendingPathComponent(requestName)
        try Data(repeating: 0x20, count: AccessibilityPromptRequest.maxFileBytes + 1).write(to: oversizedURL)
        _ = chmod(oversizedURL.path, 0o600)
        let oversizedStore = AccessibilityPromptRequestStore(
            directory: oversizedDir,
            ancestorProvider: { ["/tmp/launcher"] }
        )
        XCTAssertNil(oversizedStore.claimValidRequest())

        // Expired request rejects and is removed.
        let expiredDir = try makeStateDir("acc-expired")
        defer { try? FileManager.default.removeItem(at: expiredDir) }
        let expiredURL = try writeRequest(
            expiredDir,
            expected: "/tmp/launcher",
            expiresAt: Date().timeIntervalSince1970 - 10
        )
        let expiredStore = AccessibilityPromptRequestStore(
            directory: expiredDir,
            ancestorProvider: { ["/tmp/launcher"] }
        )
        XCTAssertNil(expiredStore.claimValidRequest())
        XCTAssertFalse(FileManager.default.fileExists(atPath: expiredURL.path), "expired request should be removed")

        // Wrong ancestor rejects and leaves the request for the real provider tree.
        let ancestorDir = try makeStateDir("acc-wrong-ancestor")
        defer { try? FileManager.default.removeItem(at: ancestorDir) }
        let ancestorURL = try writeRequest(ancestorDir, expected: "/tmp/launcher")
        let ancestorStore = AccessibilityPromptRequestStore(
            directory: ancestorDir,
            ancestorProvider: { ["/usr/bin/other"] }
        )
        XCTAssertNil(ancestorStore.claimValidRequest())
        XCTAssertTrue(FileManager.default.fileExists(atPath: ancestorURL.path))

        // Missing request and missing directory return nil.
        let missingDir = try makeStateDir("acc-missing")
        defer { try? FileManager.default.removeItem(at: missingDir) }
        let missingStore = AccessibilityPromptRequestStore(directory: missingDir)
        XCTAssertNil(missingStore.claimValidRequest())
        let absentStore = AccessibilityPromptRequestStore(
            directory: missingDir.appendingPathComponent("does-not-exist", isDirectory: true)
        )
        XCTAssertNil(absentStore.claimValidRequest())

        // Symlink state directory rejects.
        let realDir = try makeStateDir("acc-dir-symlink-real")
        let linkParent = try makeStateDir("acc-dir-symlink-parent")
        defer {
            try? FileManager.default.removeItem(at: realDir)
            try? FileManager.default.removeItem(at: linkParent)
        }
        _ = try writeRequest(realDir, expected: "/tmp/launcher")
        let symlinkDir = linkParent.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: realDir)
        let symlinkDirStore = AccessibilityPromptRequestStore(
            directory: symlinkDir,
            ancestorProvider: { ["/tmp/launcher"] }
        )
        XCTAssertNil(symlinkDirStore.claimValidRequest())
    }

    private func testClaimSingleAndConcurrent() throws {
        let dir = try makeStateDir("acc-claim")
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = try writeRequest(dir, expected: "/tmp/launcher")
        let store = AccessibilityPromptRequestStore(
            directory: dir,
            ancestorProvider: { ["/usr/bin/parent", "/tmp/launcher"] }
        )
        let first = store.claimValidRequest()
        XCTAssertNotNil(first)
        XCTAssertNil(store.claimValidRequest(), "second claim must fail")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.requestURL.path))
        let remaining = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertFalse(
            remaining.contains { $0.hasPrefix(AccessibilityPromptRequestStore.claimFileNamePrefix) },
            "claimed file must be unlinked by the consumer"
        )

        let concurrentDir = try makeStateDir("acc-claim-concurrent")
        defer { try? FileManager.default.removeItem(at: concurrentDir) }
        _ = try writeRequest(concurrentDir, expected: "/tmp/launcher")
        let lock = NSLock()
        var successes = 0
        let group = DispatchGroup()
        for _ in 0..<8 {
            group.enter()
            DispatchQueue.global().async {
                let candidate = AccessibilityPromptRequestStore(
                    directory: concurrentDir,
                    ancestorProvider: { ["/tmp/launcher"] }
                )
                if candidate.claimValidRequest() != nil {
                    lock.lock()
                    successes += 1
                    lock.unlock()
                }
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(successes, 1, "exactly one concurrent consumer may claim the request")
        let concurrentRemaining = try FileManager.default.contentsOfDirectory(atPath: concurrentDir.path)
        XCTAssertFalse(
            concurrentRemaining.contains { $0.hasPrefix(AccessibilityPromptRequestStore.claimFileNamePrefix) },
            "no per-consumer claim files may remain after claims"
        )
    }

    private func testResultFieldsAndPermissions() throws {
        let dir = try makeStateDir("acc-result")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fixedDate = Date(timeIntervalSince1970: 1_760_000_000)
        let store = AccessibilityPromptRequestStore(directory: dir, now: { fixedDate })
        let nonce = "abcdef0123456789"

        XCTAssertTrue(store.writeResult(nonce: nonce, stage: .claimed, trusted: false, promptRequested: false))
        let claimed = readJSON(store.resultURL)
        XCTAssertEqual(claimed?["stage"] as? String, "claimed")
        XCTAssertEqual(claimed?["trusted"] as? Bool, false)
        XCTAssertEqual(claimed?["promptRequested"] as? Bool, false)
        XCTAssertEqual(claimed?["nonce"] as? String, nonce)
        XCTAssertEqual(claimed?["schemaVersion"] as? Int, 1)
        XCTAssertEqual(claimed?["updatedAt"] as? Int, 1_760_000_000)
        XCTAssertEqual(
            Set((claimed ?? [:]).keys),
            ["schemaVersion", "nonce", "stage", "trusted", "promptRequested", "updatedAt"]
        )

        var st = stat()
        XCTAssertEqual(lstat(store.resultURL.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600, "result file must be 0600")
        XCTAssertEqual(st.st_uid, geteuid())

        XCTAssertTrue(store.writeResult(nonce: nonce, stage: .complete, trusted: true, promptRequested: true))
        let complete = readJSON(store.resultURL)
        XCTAssertEqual(complete?["stage"] as? String, "complete")
        XCTAssertEqual(complete?["trusted"] as? Bool, true)
        XCTAssertEqual(complete?["promptRequested"] as? Bool, true)
        XCTAssertEqual(complete?["nonce"] as? String, nonce)

        let entries = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertFalse(entries.contains { $0.contains(".tmp.") }, "temporary result files must not remain")

        XCTAssertFalse(store.writeResult(nonce: "bad", stage: .complete, trusted: true, promptRequested: false))

        // Missing state directory is created with 0700.
        let nested = dir.appendingPathComponent("nested/state", isDirectory: true)
        let nestedStore = AccessibilityPromptRequestStore(directory: nested)
        XCTAssertTrue(nestedStore.writeResult(nonce: nonce, stage: .claimed, trusted: false, promptRequested: false))
        var nestedStat = stat()
        XCTAssertEqual(lstat(nested.path, &nestedStat), 0)
        XCTAssertEqual(nestedStat.st_mode & 0o077, 0, "state directory must not be group/world accessible")
    }

    private func testProcessAncestry() {
        let paths = ProcessAncestry.executablePaths()
        XCTAssertFalse(paths.isEmpty, "ancestry walk should include at least the current process")
        if let first = paths.first {
            XCTAssertTrue(first.hasPrefix("/"), "ancestry path must be absolute, got \(first)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: first), "ancestry path must exist: \(first)")
        }
        XCTAssertNotNil(ProcessAncestry.parentPID(pid: getpid()))
    }

    private func testPermissionWrapper() {
        var promptCalls = 0
        let untrustedNoPrompt = AccessibilityPermission.check(
            prompt: false,
            isTrusted: { false },
            promptTrust: { promptCalls += 1; return true }
        )
        XCTAssertEqual(untrustedNoPrompt, AccessibilityPermission.Outcome(trusted: false, promptRequested: false))
        XCTAssertEqual(promptCalls, 0, "prompt:false must never call the prompt API")

        let trustedWithPrompt = AccessibilityPermission.check(
            prompt: true,
            isTrusted: { true },
            promptTrust: { promptCalls += 1; return false }
        )
        XCTAssertEqual(trustedWithPrompt, AccessibilityPermission.Outcome(trusted: true, promptRequested: false))
        XCTAssertEqual(promptCalls, 0, "already-trusted processes must not be prompted")

        var isTrustedCalls = 0
        var promptTrustCalls = 0
        let untrustedPrompt = AccessibilityPermission.check(
            prompt: true,
            isTrusted: { isTrustedCalls += 1; return false },
            promptTrust: { promptTrustCalls += 1; return false }
        )
        XCTAssertEqual(untrustedPrompt, AccessibilityPermission.Outcome(trusted: false, promptRequested: true))
        XCTAssertEqual(isTrustedCalls, 1)
        XCTAssertEqual(promptTrustCalls, 1, "the prompt API must be called exactly once (no polling)")
    }

    private func testCoordinatorMockBypassAndNoRequest() throws {
        let dir = try makeStateDir("acc-coord-mock")
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = try writeRequest(dir, expected: "/tmp/launcher")
        let store = AccessibilityPromptRequestStore(directory: dir, ancestorProvider: { ["/tmp/launcher"] })
        var permissionCalls = 0
        let dispatched = AccessibilityPromptCoordinator.startIfNeeded(
            mock: true,
            store: store,
            checkPermission: { _ in
                permissionCalls += 1
                return AccessibilityPermission.Outcome(trusted: false, promptRequested: false)
            }
        )
        XCTAssertFalse(dispatched)
        XCTAssertEqual(permissionCalls, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.requestURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.resultURL.path))

        let emptyDir = try makeStateDir("acc-coord-empty")
        defer { try? FileManager.default.removeItem(at: emptyDir) }
        let emptyStore = AccessibilityPromptRequestStore(directory: emptyDir)
        let dispatchedEmpty = AccessibilityPromptCoordinator.startIfNeeded(
            mock: false,
            store: emptyStore,
            checkPermission: { _ in
                permissionCalls += 1
                return AccessibilityPermission.Outcome(trusted: false, promptRequested: false)
            }
        )
        XCTAssertFalse(dispatchedEmpty)
        XCTAssertEqual(permissionCalls, 0)
    }

    private func testCoordinatorConsumesValidRequest() throws {
        let dir = try makeStateDir("acc-coord-valid")
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = try writeRequest(dir, expected: "/tmp/launcher")
        let store = AccessibilityPromptRequestStore(directory: dir, ancestorProvider: { ["/tmp/launcher"] })
        var promptFlags: [Bool] = []
        let dispatched = AccessibilityPromptCoordinator.startIfNeeded(
            mock: false,
            store: store,
            checkPermission: { prompt in
                promptFlags.append(prompt)
                return prompt
                    ? AccessibilityPermission.Outcome(trusted: false, promptRequested: true)
                    : AccessibilityPermission.Outcome(trusted: false, promptRequested: false)
            }
        )
        XCTAssertTrue(dispatched)
        XCTAssertEqual(promptFlags, [false, true])
        let result = readJSON(store.resultURL)
        XCTAssertEqual(result?["nonce"] as? String, "0123456789abcdef0123456789abcdef")
        XCTAssertEqual(result?["stage"] as? String, "complete")
        XCTAssertEqual(result?["trusted"] as? Bool, false)
        XCTAssertEqual(result?["promptRequested"] as? Bool, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.requestURL.path))
        let entries = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertFalse(
            entries.contains { $0.hasPrefix(AccessibilityPromptRequestStore.claimFileNamePrefix) },
            "per-consumer claim file must be unlinked after verification"
        )
    }

    /// The one-shot request must finish claim + prompt + complete before returning to the caller,
    /// because a short-lived ACP probe exits right after `initialize` (no background dispatch).
    private func testCoordinatorCompletesSynchronouslyWithoutDispatch() throws {
        let dir = try makeStateDir("acc-coord-sync")
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = try writeRequest(dir, expected: "/tmp/launcher")
        let store = AccessibilityPromptRequestStore(directory: dir, ancestorProvider: { ["/tmp/launcher"] })
        var promptFlags: [Bool] = []
        let handled = AccessibilityPromptCoordinator.startIfNeeded(
            mock: false,
            store: store,
            checkPermission: { prompt in
                promptFlags.append(prompt)
                return prompt
                    ? AccessibilityPermission.Outcome(trusted: false, promptRequested: true)
                    : AccessibilityPermission.Outcome(trusted: false, promptRequested: false)
            }
        )
        XCTAssertTrue(handled)
        XCTAssertEqual(promptFlags, [false, true])
        // Read the result immediately: no dispatch, no polling, no waiting.
        let result = readJSON(store.resultURL)
        XCTAssertEqual(result?["stage"] as? String, "complete")
        XCTAssertEqual(result?["nonce"] as? String, "0123456789abcdef0123456789abcdef")
        XCTAssertEqual(result?["promptRequested"] as? Bool, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.requestURL.path))
        let entries = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertFalse(
            entries.contains { $0.hasPrefix(AccessibilityPromptRequestStore.claimFileNamePrefix) },
            "claim file must be gone before the coordinator returns"
        )
    }

    private func testFutureExpiryCapAndExpiredReplacementRace() throws {
        // A far-future expiresAt beyond the max TTL is rejected as corrupt and left untouched.
        let futureDir = try makeStateDir("acc-future-ttl")
        defer { try? FileManager.default.removeItem(at: futureDir) }
        let futureURL = try writeRequest(
            futureDir,
            expected: "/tmp/launcher",
            expiresAt: Date().timeIntervalSince1970 + 7200
        )
        let futureStore = AccessibilityPromptRequestStore(
            directory: futureDir,
            ancestorProvider: { ["/tmp/launcher"] }
        )
        XCTAssertNil(futureStore.claimValidRequest())
        XCTAssertTrue(FileManager.default.fileExists(atPath: futureURL.path))

        // An expired request that is replaced between read and unlink must not delete the new file.
        let raceDir = try makeStateDir("acc-expired-race")
        defer { try? FileManager.default.removeItem(at: raceDir) }
        let staleExpiry = Date().timeIntervalSince1970 - 10
        _ = try writeRequest(raceDir, expected: "/tmp/launcher", expiresAt: staleExpiry)
        let freshExpiry = Date().timeIntervalSince1970 + 600
        var nowCalls = 0
        let raceStore = AccessibilityPromptRequestStore(
            directory: raceDir,
            now: {
                nowCalls += 1
                if nowCalls == 1 {
                    let payload: [String: Any] = [
                        "schemaVersion": 1,
                        "nonce": "fedcba9876543210fedcba9876543210",
                        "expectedResponsibleExecutable": "/tmp/launcher",
                        "expiresAt": freshExpiry,
                    ]
                    if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) {
                        let url = raceDir.appendingPathComponent(AccessibilityPromptRequestStore.requestFileName)
                        let tmp = raceDir.appendingPathComponent("replacement.tmp")
                        if (try? data.write(to: tmp)) != nil {
                            _ = chmod(tmp.path, 0o600)
                            _ = rename(tmp.path, url.path)
                        }
                    }
                }
                return Date(timeIntervalSince1970: staleExpiry + 20)
            },
            ancestorProvider: { ["/tmp/launcher"] }
        )
        XCTAssertNil(raceStore.claimValidRequest(), "the expired snapshot is rejected")
        let freshURL = raceDir.appendingPathComponent(AccessibilityPromptRequestStore.requestFileName)
        let fresh = readJSON(freshURL)
        XCTAssertEqual(
            fresh?["nonce"] as? String,
            "fedcba9876543210fedcba9876543210",
            "a replacement request written after the read must not be unlinked"
        )
    }

    private func testCoordinatorSkipsWrongAncestry() throws {
        let dir = try makeStateDir("acc-coord-wrong")
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = try writeRequest(dir, expected: "/tmp/launcher")
        let store = AccessibilityPromptRequestStore(directory: dir, ancestorProvider: { ["/usr/bin/other"] })
        var permissionCalls = 0
        let dispatched = AccessibilityPromptCoordinator.startIfNeeded(
            mock: false,
            store: store,
            checkPermission: { _ in
                permissionCalls += 1
                return AccessibilityPermission.Outcome(trusted: false, promptRequested: false)
            }
        )
        XCTAssertTrue(dispatched)
        XCTAssertEqual(permissionCalls, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.resultURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.requestURL.path))
    }

    private func testCoordinatorAlreadyTrustedDoesNotPromptAgain() throws {
        let dir = try makeStateDir("acc-coord-trusted")
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = try writeRequest(dir, expected: "/tmp/launcher")
        let store = AccessibilityPromptRequestStore(directory: dir, ancestorProvider: { ["/tmp/launcher"] })
        var promptAPICalls = 0
        let dispatched = AccessibilityPromptCoordinator.startIfNeeded(
            mock: false,
            store: store,
            checkPermission: { prompt in
                AccessibilityPermission.check(
                    prompt: prompt,
                    isTrusted: { true },
                    promptTrust: { promptAPICalls += 1; return true }
                )
            }
        )
        XCTAssertTrue(dispatched)
        XCTAssertEqual(promptAPICalls, 0, "already-trusted process must not call the prompt API")
        let result = readJSON(store.resultURL)
        XCTAssertEqual(result?["trusted"] as? Bool, true)
        XCTAssertEqual(result?["promptRequested"] as? Bool, false)
    }
}
