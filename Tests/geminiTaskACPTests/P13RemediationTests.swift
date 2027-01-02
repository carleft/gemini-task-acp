import Darwin
import Foundation

final class P13RemediationTests {
    func runAll() throws {
        try testConfigResolveInvalidShowsEffectiveDefault()
        try testUserConfigWriteRejectsOversizedPayload()
        testBoundedRuntimeSecondsRejectExtremeValues()
        testBoundedUnixTimestampSeconds()
        testTurnLogSecondsNeverTraps()
        try testInterleavedTurnLogDoesNotPolluteLastTurn()
        try testPreBeginTurnLogDoesNotOverwriteForeignLastTurn()
        try testFailedBeginPublishDoesNotTouchLaterLastTurn()
        try testStaleTurnCompactionDoesNotOverwriteNewerLastTurn()
        try testSessionRegistryStatusTaxonomy()
        try testSessionStoreRegistryEverLoadedAndPartialSave()
        try testSessionStoreRejectsHardlinkAndSymlink()
        try testPathCanonicalizerPreservesTrailingSpaces()
        try testPathCanonicalizerAmbiguousDotDot()
        try testAccessibilityPromptFractionalUpdatedAtRoundTrip()
        try testAXProcessLockFinalizeRecheckAfterContendedAcquire()
    }

    private func makeTempDir(_ name: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func sampleSession(id: String = "s1") -> SessionRecord {
        SessionRecord(
            sessionId: id,
            chatUUID: "chat-\(id)",
            cwd: "/tmp",
            model: "m",
            title: "",
            createdAt: 1,
            updatedAt: 1,
            turnCount: 0
        )
    }

    func testConfigResolveInvalidShowsEffectiveDefault() throws {
        let dir = try makeTempDir("p13-config")
        defer { try? FileManager.default.removeItem(at: dir) }
        let env = ["GEMINI_TASK_ACP_STATE_DIR": dir.path]
        let cfgURL = dir.appendingPathComponent(UserConfig.fileName)
        try UserConfig.save(UserConfig(values: ["delete-on-close": "typo", "auto-wake": "maybe"]), to: cfgURL)

        let deleteDetail = UserConfig.resolveDetail(key: .deleteOnClose, environment: env)
        XCTAssertFalse(deleteDetail.isValid)
        XCTAssertEqual(deleteDetail.effectiveValue, "off")
        XCTAssertEqual(deleteDetail.rawValue, "typo")

        let wakeDetail = UserConfig.resolveDetail(key: .autoWake, environment: env)
        XCTAssertFalse(wakeDetail.isValid)
        XCTAssertEqual(wakeDetail.effectiveValue, "true")

        var stdout = Data()
        XCTAssertEqual(ConfigCommand.run([], environment: env, locale: .en, writeStdout: { stdout.append($0) }, writeStderr: { _ in }), 0)
        let listed = String(data: stdout, encoding: .utf8) ?? ""
        XCTAssertTrue(listed.contains("delete-on-close  off  (config; raw=typo; invalid)"))
        XCTAssertTrue(listed.contains("auto-wake        true  (config; raw=maybe; invalid)"))
    }

    func testUserConfigWriteRejectsOversizedPayload() throws {
        let dir = try makeTempDir("p13-config-size")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent(UserConfig.fileName)

        func payloadSize(keyCount: Int) throws -> Int {
            var values: [String: String] = [:]
            for index in 0..<keyCount {
                values["pad-\(index)"] = String(repeating: "x", count: 96)
            }
            var data = try JSONSerialization.data(withJSONObject: values, options: [.prettyPrinted, .sortedKeys])
            data.append(0x0A)
            return data.count
        }

        var lo = 1
        var hi = 10_000
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if try payloadSize(keyCount: mid) <= UserConfig.maxFileBytes {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        let atLimit = lo

        var atValues: [String: String] = [:]
        for index in 0..<atLimit {
            atValues["pad-\(index)"] = String(repeating: "x", count: 96)
        }
        try UserConfig.save(UserConfig(values: atValues), to: url)
        var before = stat()
        guard lstat(url.path, &before) == 0 else {
            XCTFail("seed config missing")
            return
        }

        var overValues = atValues
        overValues["pad-\(atLimit)"] = String(repeating: "y", count: 96)
        do {
            try UserConfig.save(UserConfig(values: overValues), to: url)
            XCTFail("expected oversized write to fail")
        } catch UserConfigError.fileTooLarge {
            // expected
        } catch {
            XCTFail("unexpected error \(error)")
        }

        var after = stat()
        guard lstat(url.path, &after) == 0 else {
            XCTFail("config file removed")
            return
        }
        XCTAssertEqual(before.st_ino, after.st_ino)
        XCTAssertEqual(Int(before.st_size), Int(after.st_size))
    }

    func testBoundedRuntimeSecondsRejectExtremeValues() {
        let env = [
            "GEMINI_TASK_ACP_TURN_TIMEOUT": "inf",
            "GEMINI_TASK_ACP_DB_SETTLE": "1e100",
            "GEMINI_TASK_ACP_ERROR_GRACE": "nan",
            "GEMINI_TASK_ACP_STALL_TIMEOUT": "1e100",
            "GEMINI_TASK_ACP_AX_LOCK_TIMEOUT": String(Double(Int.max)),
        ]
        XCTAssertNil(RuntimeConfig.turnTimeout(environment: env))
        XCTAssertEqual(RuntimeConfig.dbSettleInterval(environment: env), 2.0)
        XCTAssertEqual(RuntimeConfig.errorGrace(environment: env), 15)
        XCTAssertEqual(RuntimeConfig.stallTimeout(environment: env), 600)
        XCTAssertEqual(RuntimeConfig.axLockTimeout(environment: env), 30.0)
        XCTAssertEqual(TurnLog.layerLine(layer: "x", turnId: "t", obsSeq: 0, event: "e", fields: "dbSettle=\(BoundedTime.logSeconds(1e100))"), "[x] turnId=t obsSeq=0 e dbSettle=1e+100")
    }

    func testBoundedUnixTimestampSeconds() {
        let fractional = Date(timeIntervalSince1970: 1_700_000_000.75)
        XCTAssertEqual(BoundedTime.unixTimestampSeconds(fractional.timeIntervalSince1970), 1_700_000_000)
        XCTAssertNil(BoundedTime.unixTimestampSeconds(.infinity))
        XCTAssertNil(BoundedTime.unixTimestampSeconds(1e100))
        XCTAssertNil(BoundedTime.unixTimestampSeconds(Double(Int.max)))
    }

    func testTurnLogSecondsNeverTraps() {
        XCTAssertEqual(BoundedTime.logSeconds(.infinity), "inf")
        XCTAssertEqual(BoundedTime.logSeconds(Double(Int.max) + 100), String(format: "%g", Double(Int.max) + 100))
    }

    func testFailedBeginPublishDoesNotTouchLaterLastTurn() throws {
        let dir = try makeTempDir("p13-failed-begin")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        let logPath = dir.appendingPathComponent("last-turn.log").path
        let turnA = TurnLog(environment: ["GEMINI_TASK_ACP_LOG": logPath])
        turnA.begin(
            sessionId: "a", chatUUID: "c1", prompt: "one", turnId: "turn-a",
            replySource: "db", dbSettle: 2, dbCompleteSettle: 0.15
        )
        turnA.event("archive-only", dedupe: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        let turnB = TurnLog(environment: ["GEMINI_TASK_ACP_LOG": logPath])
        turnB.begin(
            sessionId: "b", chatUUID: "c2", prompt: "two", turnId: "turn-b",
            replySource: "db", dbSettle: 2, dbCompleteSettle: 0.15
        )
        turnA.event("stale-after-b", dedupe: false)
        let lastTurn = try String(contentsOfFile: logPath, encoding: .utf8)
        XCTAssertFalse(lastTurn.contains("stale-after-b"))
        XCTAssertTrue(lastTurn.contains("turn-b"))
        let turnsDir = dir.appendingPathComponent("turns")
        if FileManager.default.fileExists(atPath: turnsDir.path) {
            let archives = try FileManager.default.contentsOfDirectory(at: turnsDir, includingPropertiesForKeys: nil)
            let turnAArchive = try archives
                .map { try String(contentsOf: $0, encoding: .utf8) }
                .first { $0.contains("archive-only") } ?? ""
            XCTAssertTrue(turnAArchive.contains("archive-only"))
        }
    }

    func testPreBeginTurnLogDoesNotOverwriteForeignLastTurn() throws {
        let dir = try makeTempDir("p13-turnlog-prebegin")
        defer { try? FileManager.default.removeItem(at: dir) }
        let established = TurnLog(environment: [:], directory: dir.path)
        established.begin(
            sessionId: "s1", chatUUID: "c1", prompt: "one", turnId: "turn-one",
            replySource: "db", dbSettle: 2, dbCompleteSettle: 0.15
        )
        established.event("established-marker", dedupe: false)
        let preBegin = TurnLog(environment: [:], directory: dir.path)
        preBegin.event("pre-begin-leak", dedupe: false)
        let lastTurn = try String(contentsOfFile: dir.appendingPathComponent("last-turn.log").path, encoding: .utf8)
        XCTAssertFalse(lastTurn.contains("pre-begin-leak"))
        XCTAssertTrue(lastTurn.contains("established-marker"))
    }

    func testInterleavedTurnLogDoesNotPolluteLastTurn() throws {
        let dir = try makeTempDir("p13-turnlog")
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = TurnLog(environment: [:], directory: dir.path)
        let second = TurnLog(environment: [:], directory: dir.path)
        first.begin(sessionId: "s1", chatUUID: "c1", prompt: "one", turnId: "turn-one", replySource: "db", dbSettle: 2, dbCompleteSettle: 0.15)
        first.event("turn-one-marker", dedupe: false)
        second.begin(sessionId: "s2", chatUUID: "c2", prompt: "two", turnId: "turn-two", replySource: "db", dbSettle: 2, dbCompleteSettle: 0.15)
        first.event("turn-one-after-begin", dedupe: false)
        let lastTurn = try String(contentsOfFile: dir.appendingPathComponent("last-turn.log").path, encoding: .utf8)
        XCTAssertFalse(lastTurn.contains("turn-one-marker"))
        XCTAssertFalse(lastTurn.contains("turn-one-after-begin"))
        XCTAssertTrue(lastTurn.contains("turn-two"))
    }

    func testStaleTurnCompactionDoesNotOverwriteNewerLastTurn() throws {
        let dir = try makeTempDir("p13-turnlog-compact")
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = TurnLog(environment: [:], directory: dir.path)
        let second = TurnLog(environment: [:], directory: dir.path)
        first.begin(sessionId: "s1", chatUUID: "c1", prompt: "one", turnId: "turn-one", replySource: "db", dbSettle: 2, dbCompleteSettle: 0.15)
        second.begin(sessionId: "s2", chatUUID: "c2", prompt: "two", turnId: "turn-two", replySource: "db", dbSettle: 2, dbCompleteSettle: 0.15)
        for index in 0..<205 {
            first.event("stale-\(index)", dedupe: false)
        }
        let lastTurn = try String(contentsOfFile: dir.appendingPathComponent("last-turn.log").path, encoding: .utf8)
        XCTAssertFalse(lastTurn.contains("stale-"))
        XCTAssertTrue(lastTurn.contains("turn-two"))
    }

    func testSessionRegistryStatusTaxonomy() throws {
        let dir = try makeTempDir("p13-sessions")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SessionStore(directory: dir, environment: [:])
        XCTAssertEqual(store.registryLoadStatus(), .missing)

        try Data("[]".utf8).write(to: dir.appendingPathComponent("sessions.json"))
        let empty = SessionStore(directory: dir, environment: [:])
        XCTAssertEqual(empty.registryLoadStatus(), .empty)

        try Data("{".utf8).write(to: dir.appendingPathComponent("sessions.json"))
        let corrupt = SessionStore(directory: dir, environment: [:])
        XCTAssertEqual(corrupt.registryLoadStatus(), .corrupt)

        let partialJSON = """
        [{"sessionId":"good","chatUUID":"c","cwd":"/tmp","model":"m","title":"","createdAt":1,"updatedAt":1,"turnCount":0},{"bad":true}]
        """.data(using: .utf8)!
        try partialJSON.write(to: dir.appendingPathComponent("sessions.json"))
        let partial = SessionStore(directory: dir, environment: [:])
        XCTAssertEqual(partial.registryLoadStatus(), .partial(loaded: 1, skipped: 1))
    }

    func testSessionStoreRegistryEverLoadedAndPartialSave() throws {
        let dir = try makeTempDir("p13-sessions-everloaded")
        defer { try? FileManager.default.removeItem(at: dir) }

        let fresh = SessionStore(directory: dir, environment: [:])
        XCTAssertEqual(fresh.upsert(sampleSession()), .written)
        try FileManager.default.removeItem(at: dir.appendingPathComponent("sessions.json"))
        do {
            _ = try fresh.allFreshStrict()
            XCTFail("expected unreadable after sessions.json removed")
        } catch SessionStoreReadError.unreadable {
            // expected
        }

        try Data("{".utf8).write(to: dir.appendingPathComponent("sessions.json"))
        let corrupt = SessionStore(directory: dir, environment: [:])
        XCTAssertEqual(corrupt.registryLoadStatus(), .corrupt)
        do {
            _ = try corrupt.allFreshStrict()
            XCTFail("expected unreadable for corrupt registry")
        } catch SessionStoreReadError.unreadable {
            // expected
        }

        let partialJSON = """
        [{"sessionId":"good","chatUUID":"c","cwd":"/tmp","model":"m","title":"","createdAt":1,"updatedAt":1,"turnCount":0},{"bad":true}]
        """.data(using: .utf8)!
        try partialJSON.write(to: dir.appendingPathComponent("sessions.json"))
        let partial = SessionStore(directory: dir, environment: [:])
        XCTAssertEqual(partial.registryLoadStatus(), .partial(loaded: 1, skipped: 1))
        XCTAssertEqual(partial.upsert(sampleSession(id: "s2")), .written)
        XCTAssertEqual(partial.registryLoadStatus(), .partial(loaded: 2, skipped: 1))
    }

    func testSessionStoreRejectsHardlinkAndSymlink() throws {
        let dir = try makeTempDir("p13-sessions-link")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SessionStore(directory: dir, environment: [:])
        XCTAssertEqual(store.upsert(sampleSession()), .written)
        let sessionsPath = dir.appendingPathComponent("sessions.json")
        link(sessionsPath.path, dir.appendingPathComponent("sessions-hard.json").path)
        XCTAssertEqual(store.upsert(sampleSession(id: "s2")), .failed(.unreadable))

        try FileManager.default.removeItem(at: sessionsPath)
        try FileManager.default.createSymbolicLink(at: sessionsPath, withDestinationURL: dir.appendingPathComponent("sessions-hard.json"))
        XCTAssertEqual(store.upsert(sampleSession(id: "s3")), .failed(.unreadable))
    }

    func testPathCanonicalizerPreservesTrailingSpaces() throws {
        let root = try makeTempDir("p13-path")
        defer { try? FileManager.default.removeItem(at: root) }
        let spaced = root.appendingPathComponent("trail ").path
        try Data().write(to: URL(fileURLWithPath: spaced))
        let canonicalSpaced = PathCanonicalizer.canonical(spaced)
        XCTAssertTrue(canonicalSpaced.hasSuffix("trail ") || canonicalSpaced.hasSuffix("trail"))
        XCTAssertNotEqual(PathCanonicalizer.canonical(spaced), PathCanonicalizer.canonical(spaced.trimmingCharacters(in: .whitespaces)))
    }

    func testPathCanonicalizerAmbiguousDotDot() throws {
        let root = try makeTempDir("p13-path-ambiguous")
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let link = root.appendingPathComponent("symlink").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target.path)
        try FileManager.default.createDirectory(at: target.appendingPathComponent("sub"), withIntermediateDirectories: true)

        XCTAssertEqual(PathCanonicalizer.canonicalResult("\(link)/./.."), .ambiguous)
        XCTAssertEqual(PathCanonicalizer.canonicalResult("\(link)/sub/../.."), .ambiguous)
        XCTAssertEqual(PathCanonicalizer.canonicalResult("\(link)/missing/.."), .ambiguous)

        let ambiguousPath = "\(link)/./.."
        let storeDir = try makeTempDir("p13-ancestor")
        defer { try? FileManager.default.removeItem(at: storeDir) }
        chmod(storeDir.path, 0o700)
        try writeAccessibilityRequest(directory: storeDir, expectedExecutable: ambiguousPath)
        let store = AccessibilityPromptRequestStore(
            directory: storeDir,
            ancestorProvider: { [ambiguousPath] }
        )
        XCTAssertNil(store.claimValidRequest())
    }

    private func writeAccessibilityRequest(directory: URL, expectedExecutable: String) throws {
        let payload: [String: Any] = [
            "schemaVersion": AccessibilityPromptRequest.schemaVersion,
            "nonce": "testnonce12",
            "expectedResponsibleExecutable": expectedExecutable,
            "expiresAt": Date().timeIntervalSince1970 + 600,
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        try data.write(to: directory.appendingPathComponent(AccessibilityPromptRequestStore.requestFileName))
    }

    func testAccessibilityPromptFractionalUpdatedAtRoundTrip() throws {
        let dir = try makeTempDir("p13-access-prompt")
        defer { try? FileManager.default.removeItem(at: dir) }
        chmod(dir.path, 0o700)
        let fixed = Date(timeIntervalSince1970: 1_700_000_123.456)
        let store = AccessibilityPromptRequestStore(directory: dir, now: { fixed }, ancestorProvider: { ["/tmp/launcher"] })
        let nonce = "abc12345"
        XCTAssertTrue(store.writeResult(nonce: nonce, stage: .complete, trusted: true, promptRequested: true))
        guard let read = store.readResult() else {
            XCTFail("readResult nil")
            return
        }
        XCTAssertEqual(read.updatedAt, 1_700_000_123.0)
    }

    func testAXProcessLockFinalizeRecheckAfterContendedAcquire() throws {
        let dir = try makeTempDir("p13-ax-finalize")
        defer { try? FileManager.default.removeItem(at: dir) }
        let lock = AXProcessLock(directory: dir)
        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        holder.arguments = [
            "-c",
            """
            import fcntl, os, sys, time
            fd = os.open(sys.argv[1], os.O_CREAT | os.O_RDWR, 0o600)
            fcntl.flock(fd, fcntl.LOCK_EX)
            sys.stdout.write("LOCKED\\n")
            sys.stdout.flush()
            time.sleep(30)
            """,
            lock.lockURL.path,
        ]
        let pipe = Pipe()
        holder.standardOutput = pipe
        try holder.run()
        defer {
            if holder.isRunning { holder.terminate() }
            holder.waitUntilExit()
        }
        var ready = false
        for _ in 0..<50 {
            let data = pipe.fileHandleForReading.availableData
            if String(data: data, encoding: .utf8)?.contains("LOCKED") == true {
                ready = true
                break
            }
            usleep(20_000)
        }
        XCTAssertTrue(ready, "holder failed to acquire flock")
        var shouldCancel = false
        let waiter = AXProcessLock(directory: dir, onContention: { shouldCancel = true })
        let result = waiter.acquire(
            op: "finalize_recheck",
            timeout: 0.2,
            priority: .high,
            shouldCancel: { shouldCancel }
        )
        switch result {
        case .timedOut, .cancelled:
            break
        default:
            XCTFail("expected timedOut or cancelled after post-flock recheck, got \(result)")
        }
    }
}