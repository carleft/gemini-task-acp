import Darwin
import Foundation

/// P0.2 file-ownership and privacy regression coverage (L8.2, L8.4–L8.7).
final class P0FileOwnershipRegressionTests {
    func runAll() throws {
        try testTurnLogHermeticSingleFileDoesNotTouchTurns()
        try testTurnLogManagedPrunePreservesForeignEntries()
        try testBridgeLogNoLogParentFallbackAnd0755Dir()
        try testBridgeLogHardlinkRejected()
        try testAXLockHardlinkNotTruncated()
        try testAXLockInspectHardlinkError()
        try testTurnTraceHermeticLeavesSiblingTraces()
        try testTurnTraceHardlinkedLastTraceNotTruncated()
        try testTurnTraceWorldWritableDirRefused()
        try testBugreportExcludesExternalTurnLogs()
        try testBugreportRefusesExistingZip()
        try testGCLockSymlinkAndHardlinkRejected()
        try testModelPickerCacheDirectoryAndScopedInvalidate()
        try testMediaIsolatedHomesAndExternalFiles()
        try testMediaStoresMixedPrune()
        try testTurnTraceMixedPrune()
        try testAXLockSymlinkedParentDirectory()
        try testModelPickerCacheHardlinkRefused()
        try testPromptInputCleanupNormalizedPath()
        try testPromptInputCleanupDefaultBaseWithTmpStateDir()
        try testBugreportSingleFileLogInSharedDir()
        testTimestampedArchiveNameRequiresEightHexTurnId()
        try testPromptInputStoreRejectsReplacedAndMismatchedStaleFiles()
        try testSessionStoreRejectsHardlinkedLockWithoutChmodVictim()
    }

    private func makeTempDir(_ name: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func mode(_ path: String) -> mode_t? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        return st.st_mode & 0o777
    }

    func testTurnLogHermeticSingleFileDoesNotTouchTurns() throws {
        let shared = try makeTempDir("p02-turnlog-hermetic")
        defer { try? FileManager.default.removeItem(at: shared) }
        chmod(shared.path, 0o755)
        let turns = shared.appendingPathComponent("turns")
        try FileManager.default.createDirectory(at: turns, withIntermediateDirectories: true)
        chmod(turns.path, 0o755)
        for i in 1...30 {
            try "x".write(to: turns.appendingPathComponent(String(format: "000_other_%02d.log", i)), atomically: true, encoding: .utf8)
        }
        let logPath = shared.appendingPathComponent("only-last-turn.log").path
        let log = TurnLog(environment: ["GEMINI_TASK_ACP_LOG": logPath])
        XCTAssertEqual(log.logDir, "")
        log.begin(sessionId: "s", chatUUID: "c", prompt: "p")
        log.event("line")
        XCTAssertEqual(mode(shared.path), 0o755)
        XCTAssertEqual(mode(turns.path), 0o755)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: turns.path).count, 30)
    }

    func testTurnLogManagedPrunePreservesForeignEntries() throws {
        let root = try makeTempDir("p02-turnlog-mixed")
        defer { try? FileManager.default.removeItem(at: root) }
        chmod(root.path, 0o755)
        let turns = root.appendingPathComponent("turns")
        try FileManager.default.createDirectory(at: turns, withIntermediateDirectories: true)
        chmod(turns.path, 0o755)
        try "secret".write(to: turns.appendingPathComponent("000_other.log"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: turns.appendingPathComponent("20260101-000000-000-dir.log"), withIntermediateDirectories: true)
        let victim = turns.appendingPathComponent("20260102-120000-000-victim.log")
        try "victim".write(to: victim, atomically: true, encoding: .utf8)
        link(victim.path, turns.appendingPathComponent("20260102-120000-001-victimhard.log").path)
        try FileManager.default.createSymbolicLink(
            atPath: turns.appendingPathComponent("20260102-120000-002-victimlink.log").path,
            withDestinationPath: victim.path
        )
        let legacy = "20240101-120000-000-abcd1234.log"
        try "legacy\n".write(to: turns.appendingPathComponent(legacy), atomically: true, encoding: .utf8)
        for i in 0..<35 {
            let name = String(format: "20260102-120000-%03d-%08x.log", i, i)
            try "a\n".write(to: turns.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        try "forged-shape\n".write(
            to: turns.appendingPathComponent("20260105-120000-000-deadbeef.log"),
            atomically: true,
            encoding: .utf8
        )
        let log = TurnLog(environment: ["GEMINI_TASK_ACP_LOG_DIR": root.path])
        for _ in 0..<3 {
            log.begin(sessionId: "s", chatUUID: "c", prompt: "p")
        }
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: turns.appendingPathComponent("20260105-120000-000-deadbeef.log").path
        ))
        XCTAssertTrue(FileManager.default.fileExists(atPath: turns.appendingPathComponent("000_other.log").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: turns.appendingPathComponent("20260101-000000-000-dir.log").path))
        XCTAssertEqual(try String(contentsOf: victim, encoding: .utf8), "victim")
        XCTAssertTrue(FileManager.default.fileExists(atPath: turns.appendingPathComponent(legacy).path))
        let turnsFD = open(turns.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThan(turnsFD, 0)
        defer { close(turnsFD) }
        let managedArchives = try FileManager.default.contentsOfDirectory(atPath: turns.path).filter { name in
            TurnLog.isManagedArchiveFile(dirFD: turnsFD, name: name)
        }
        XCTAssertEqual(managedArchives.count, 3)
        XCTAssertEqual(mode(turns.path), 0o755)
    }

    func testBridgeLogNoLogParentFallbackAnd0755Dir() throws {
        let resolved = BridgeLogStore.resolvedPath(environment: ["GEMINI_TASK_ACP_LOG": "/tmp/x/last-turn.log"])
        XCTAssertFalse(resolved?.contains("/x/bridge.log") ?? true, "single-file log must not relocate bridge.log")
        XCTAssertTrue(resolved?.hasSuffix("/bridge.log") ?? false)
        let root = try makeTempDir("p02-bridge-0755")
        defer { try? FileManager.default.removeItem(at: root) }
        chmod(root.path, 0o755)
        let logPath = (root.path as NSString).appendingPathComponent("bridge.log")
        BridgeLogStore.append(message: "ping", toPath: logPath, enforceParentMode0700: false, pid: 1)
        XCTAssertEqual(mode(root.path), 0o755)
        XCTAssertEqual(mode(logPath), 0o600)
    }

    func testBridgeLogHardlinkRejected() throws {
        let root = try makeTempDir("p02-bridge-hardlink")
        defer { try? FileManager.default.removeItem(at: root) }
        let logPath = root.appendingPathComponent("bridge.log")
        try "KEEP\n".write(to: logPath, atomically: true, encoding: .utf8)
        link(logPath.path, root.appendingPathComponent("bridge.hard").path)
        BridgeLogStore.append(message: "mutate", toPath: logPath.path, enforceParentMode0700: false, pid: 1)
        let text = try String(contentsOf: logPath, encoding: .utf8)
        XCTAssertEqual(text, "KEEP\n")
    }

    func testAXLockHardlinkNotTruncated() throws {
        let root = try makeTempDir("p02-ax-hardlink")
        defer { try? FileManager.default.removeItem(at: root) }
        let lock = root.appendingPathComponent("ax-ui.lock")
        try "PRESERVE_BYTES".write(to: lock, atomically: true, encoding: .utf8)
        link(lock.path, root.appendingPathComponent("ax-ui.link").path)
        let axLock = AXProcessLock(directory: root)
        let result = axLock.acquire(op: "test", timeout: 0.1, priority: .high)
        if case .failed(let err) = result {
            XCTAssertEqual(err, EINVAL)
        } else {
            XCTFail("expected failure for hardlinked lock")
        }
        XCTAssertEqual(try String(contentsOf: lock, encoding: .utf8), "PRESERVE_BYTES")
    }

    func testAXLockInspectHardlinkError() throws {
        let root = try makeTempDir("p02-ax-inspect")
        defer { try? FileManager.default.removeItem(at: root) }
        let lock = root.appendingPathComponent("ax-ui.lock")
        try "x".write(to: lock, atomically: true, encoding: .utf8)
        link(lock.path, root.appendingPathComponent("ax-ui.hard").path)
        let axLock = AXProcessLock(directory: root)
        XCTAssertEqual(axLock.inspectStatus().state, "error")
    }

    func testTurnTraceHermeticLeavesSiblingTraces() throws {
        let shared = try makeTempDir("p02-trace-hermetic")
        defer { try? FileManager.default.removeItem(at: shared) }
        chmod(shared.path, 0o755)
        let traces = shared.appendingPathComponent("traces")
        try FileManager.default.createDirectory(at: traces, withIntermediateDirectories: true)
        try "note".write(to: traces.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        let state = try makeTempDir("p02-trace-state")
        defer { try? FileManager.default.removeItem(at: state) }
        let env: [String: String] = [
            "GEMINI_TASK_ACP_LOG": shared.appendingPathComponent("last-turn.log").path,
            "GEMINI_TASK_ACP_STATE_DIR": state.path,
            "GEMINI_TASK_ACP_TRACE_CONTENT": "1",
        ]
        let tracer = TurnTrace(env: env)
        tracer.begin(sessionId: "s", chatUUID: "c", prompt: "p", turnId: "t1")
        tracer.recordTurnEnd(stopReason: "end_turn", because: "x", sample: nil)
        XCTAssertEqual(mode(shared.path), 0o755)
        XCTAssertFalse(FileManager.default.fileExists(atPath: traces.appendingPathComponent("last-trace.jsonl").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: state.appendingPathComponent("traces").path))
    }

    func testTurnTraceHardlinkedLastTraceNotTruncated() throws {
        let root = try makeTempDir("p02-trace-hard-last")
        defer { try? FileManager.default.removeItem(at: root) }
        let victim = root.appendingPathComponent("victim.jsonl")
        try "KEEP_TRACE".write(to: victim, atomically: true, encoding: .utf8)
        let last = root.appendingPathComponent("last-trace.jsonl")
        link(victim.path, last.path)
        let tracer = TurnTrace(logDir: root.path, env: ["GEMINI_TASK_ACP_TRACE_CONTENT": "1"])
        tracer.begin(sessionId: "s", chatUUID: "c", prompt: "p", turnId: "t2")
        XCTAssertEqual(try String(contentsOf: victim, encoding: .utf8), "KEEP_TRACE")
    }

    func testTurnTraceWorldWritableDirRefused() throws {
        let root = try makeTempDir("p02-trace-0777")
        defer { try? FileManager.default.removeItem(at: root) }
        chmod(root.path, 0o777)
        let traces = root.appendingPathComponent("traces")
        try FileManager.default.createDirectory(at: traces, withIntermediateDirectories: true)
        chmod(traces.path, 0o777)
        let tracer = TurnTrace(logDir: root.path, env: ["GEMINI_TASK_ACP_TRACE_CONTENT": "1"])
        tracer.begin(sessionId: "s", chatUUID: "c", prompt: "p", turnId: "t3")
        XCTAssertEqual(mode(traces.path), 0o777)
        XCTAssertEqual(mode(root.path), 0o777)
    }

    func testBugreportExcludesExternalTurnLogs() throws {
        let root = try makeTempDir("p02-bugreport")
        defer { try? FileManager.default.removeItem(at: root) }
        let turns = root.appendingPathComponent("turns")
        try FileManager.default.createDirectory(at: turns, withIntermediateDirectories: true)
        try "SECRET_TOKEN".write(to: turns.appendingPathComponent("other-app.log"), atomically: true, encoding: .utf8)
        let stamp = "20260103-120000-000-00000001"
        let managedHeader = TurnLog.layerLine(
            layer: "engine",
            turnId: "00000001",
            obsSeq: 0,
            event: "begin",
            fields: "session/prompt pid=1 sessionId=s chatUUID=c rawPromptLen=0 promptLen=0 replySource=db buffering=line dbSettle=0.0 dbCompleteSettle=0.0"
        )
        try "2026-01-03T00:00:00.000Z +00000ms \(managedHeader)\n".write(
            to: turns.appendingPathComponent("\(stamp).log"),
            atomically: true,
            encoding: .utf8
        )
        try "forged\n".write(
            to: turns.appendingPathComponent("20260105-120000-000-deadbeef.log"),
            atomically: true,
            encoding: .utf8
        )
        let outDir = root.appendingPathComponent("bundle")
        let env: [String: String] = [
            "GEMINI_TASK_ACP_STATE_DIR": root.path,
            "GEMINI_TASK_ACP_LOG_DIR": root.path,
        ]
        let rc = BugreportCommand.run(
            ["--dir", "--out", outDir.path, "--turns", "5", "--json"],
            healthProvider: { EnvironmentReport() },
            decryptCheckProvider: {
                DecryptCheckReport(
                    ok: false, mode: "off", alias: nil, storePath: "", keystoreState: "off",
                    loadedKeyVersions: [], pk: nil, messageIndex: nil, keyVersion: nil,
                    cipherBytes: nil, plainBytes: nil, textChars: nil, activityBlockCount: nil,
                    topLevelVarints: [:], error: nil
                )
            },
            environment: env,
            homeDirectory: "/Users/tester",
            locale: .en,
            writeStdout: { _ in }
        )
        XCTAssertEqual(rc, 0)
        let bundleTurns = outDir.appendingPathComponent("turns")
        XCTAssertFalse(FileManager.default.fileExists(atPath: bundleTurns.appendingPathComponent("other-app.log").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundleTurns.appendingPathComponent("\(stamp).log").path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: bundleTurns.appendingPathComponent("20260105-120000-000-deadbeef.log").path
        ))
        let manifest = try String(contentsOf: outDir.appendingPathComponent("manifest.json"), encoding: .utf8)
        XCTAssertFalse(manifest.contains("other-app.log"))
        XCTAssertFalse(manifest.contains("deadbeef.log"))
        XCTAssertTrue(manifest.contains("turns/\(stamp).log"))
    }

    func testBugreportRefusesExistingZip() throws {
        let root = try makeTempDir("p02-bugreport-zip")
        defer { try? FileManager.default.removeItem(at: root) }
        let zip = root.appendingPathComponent("out.zip")
        try "ORIGINAL".write(to: zip, atomically: true, encoding: .utf8)
        let rc = BugreportCommand.run(
            ["--out", zip.path, "--turns", "0", "--json"],
            healthProvider: { EnvironmentReport() },
            decryptCheckProvider: {
                DecryptCheckReport(
                    ok: false, mode: "off", alias: nil, storePath: "", keystoreState: "off",
                    loadedKeyVersions: [], pk: nil, messageIndex: nil, keyVersion: nil,
                    cipherBytes: nil, plainBytes: nil, textChars: nil, activityBlockCount: nil,
                    topLevelVarints: [:], error: nil
                )
            },
            environment: ["GEMINI_TASK_ACP_STATE_DIR": root.path],
            homeDirectory: "/Users/tester",
            locale: .en,
            writeStdout: { _ in }
        )
        XCTAssertEqual(rc, 1)
        XCTAssertEqual(try String(contentsOf: zip, encoding: .utf8), "ORIGINAL")
    }

    func testGCLockSymlinkAndHardlinkRejected() throws {
        let symlinkParent = try makeTempDir("p02-gc-symlink-parent")
        defer { try? FileManager.default.removeItem(at: symlinkParent) }
        let symlinkRoot = try makeTempDir("p02-gc-symlink-root")
        defer { try? FileManager.default.removeItem(at: symlinkRoot) }
        try FileManager.default.createSymbolicLink(atPath: symlinkRoot.appendingPathComponent("link").path, withDestinationPath: symlinkParent.path)
        XCTAssertNil(GCChatsCommand.tryAcquireGCLock(directory: symlinkRoot.appendingPathComponent("link"), timeout: 0))

        let hardRoot = try makeTempDir("p02-gc-hard-root")
        defer { try? FileManager.default.removeItem(at: hardRoot) }
        chmod(hardRoot.path, 0o755)
        let lock = hardRoot.appendingPathComponent("gc.lock")
        try "x".write(to: lock, atomically: true, encoding: .utf8)
        link(lock.path, hardRoot.appendingPathComponent("gc.hard").path)
        XCTAssertNil(GCChatsCommand.tryAcquireGCLock(directory: hardRoot, timeout: 0))

        let okRoot = try makeTempDir("p02-gc-ok-root")
        defer { try? FileManager.default.removeItem(at: okRoot) }
        chmod(okRoot.path, 0o755)
        guard let fd = GCChatsCommand.tryAcquireGCLock(directory: okRoot, timeout: 0) else {
            return XCTFail("expected normal gc.lock acquire")
        }
        GCChatsCommand.releaseGCLock(fd)
        XCTAssertEqual(mode(okRoot.appendingPathComponent("gc.lock").path), 0o600)
        XCTAssertEqual(mode(okRoot.path), 0o755)
    }

    func testModelPickerCacheDirectoryAndScopedInvalidate() throws {
        let root = try makeTempDir("p02-picker-cache")
        defer { try? FileManager.default.removeItem(at: root) }
        let cachePath = root.appendingPathComponent("model-picker-cache.json")
        try FileManager.default.createDirectory(at: cachePath, withIntermediateDirectories: true)
        let inner = cachePath.appendingPathComponent("inner.json")
        try "{}".write(to: inner, atomically: true, encoding: .utf8)
        let cache = ModelPickerCache(directory: root)
        cache.invalidate()
        XCTAssertTrue(FileManager.default.fileExists(atPath: inner.path))
        let shared = try makeTempDir("p02-picker-shared")
        defer { try? FileManager.default.removeItem(at: shared) }
        let cacheA = ModelPickerCache(directory: shared)
        let cacheB = ModelPickerCache(directory: shared)
        XCTAssertTrue(cacheA.save(models: ["m1"], appBundleVersion: "1", accountAlias: "a", source: .popover))
        XCTAssertTrue(cacheB.save(models: ["m2"], appBundleVersion: "1", accountAlias: "b", source: .popover))
        cacheA.invalidate(expectedAppVersion: "1", expectedAccountAlias: "a")
        XCTAssertNil(cacheA.load(expectedAppVersion: "1", expectedAccountAlias: "a"))
        XCTAssertNotNil(cacheB.load(expectedAppVersion: "1", expectedAccountAlias: "b"))
    }

    func testMediaIsolatedHomesAndExternalFiles() throws {
        let homeA = try makeTempDir("p02-home-a")
        let homeB = try makeTempDir("p02-home-b")
        defer {
            try? FileManager.default.removeItem(at: homeA)
            try? FileManager.default.removeItem(at: homeB)
        }
        let dirA = DocumentArtifactStore.defaultDirectory(environment: ["HOME": homeA.path])
        let dirB = DocumentArtifactStore.defaultDirectory(environment: ["HOME": homeB.path, "GEMINI_TASK_ACP_STATE_DIR": homeB.path])
        XCTAssertNotEqual(dirA, dirB)
        try FileManager.default.createDirectory(atPath: dirA, withIntermediateDirectories: true)
        chmod(dirA, 0o755)
        let content = "other"
        let name = DecodedMediaSupport.sha256Hex16(Data(content.utf8)) + ".txt"
        let external = (dirA as NSString).appendingPathComponent(name)
        try "not ours".write(toFile: external, atomically: true, encoding: .utf8)
        XCTAssertNil(DocumentArtifactStore.save(content: content, isHTML: false, directory: dirA))
        XCTAssertEqual(try String(contentsOfFile: external, encoding: .utf8), "not ours")
        XCTAssertEqual(mode(dirA), 0o755)
    }

    func testPromptInputCleanupNormalizedPath() throws {
        let base = try makeTempDir("p02-input-base")
        defer { try? FileManager.default.removeItem(at: base) }
        let nested = base.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let slashy = nested.path.replacingOccurrences(of: "/sub", with: "//sub")
        let store = PromptInputImageStore(baseDirectory: slashy)
        let data = Data([0x89, 0x50, 0x4E, 0x47]) + Data(repeating: 0, count: 8)
        let attachments = try store.materialize([.inline(data: data, mimeType: "image/png", byteCount: data.count)])
        XCTAssertEqual(attachments.count, 1)
        store.cleanup(attachments)
        XCTAssertFalse(FileManager.default.fileExists(atPath: attachments[0].fileURL.path))
    }

    func testPromptInputCleanupDefaultBaseWithTmpStateDir() throws {
        let tmpState = "/tmp/gemini-task-acp-p02-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: tmpState, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: tmpState) }
        setenv("GEMINI_TASK_ACP_STATE_DIR", tmpState, 1)
        defer { unsetenv("GEMINI_TASK_ACP_STATE_DIR") }
        let store = PromptInputImageStore()
        let data = Data([0x89, 0x50, 0x4E, 0x47]) + Data(repeating: 0, count: 8)
        let attachments = try store.materialize([.inline(data: data, mimeType: "image/png", byteCount: data.count)])
        XCTAssertEqual(attachments.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: attachments[0].fileURL.path))
        store.cleanup(attachments)
        XCTAssertFalse(FileManager.default.fileExists(atPath: attachments[0].fileURL.path))
    }

    func testBugreportSingleFileLogInSharedDir() throws {
        let root = try makeTempDir("p02-bugreport-single")
        defer { try? FileManager.default.removeItem(at: root) }
        let turns = root.appendingPathComponent("turns")
        try FileManager.default.createDirectory(at: turns, withIntermediateDirectories: true)
        try "LEAK".write(to: turns.appendingPathComponent("foreign.log"), atomically: true, encoding: .utf8)
        let managed = "20260104-120000-000-deadbeef.log"
        let managedBody = TurnLog.layerLine(
            layer: "engine",
            turnId: "deadbeef",
            obsSeq: 0,
            event: "begin",
            fields: "session/prompt pid=1 sessionId=s chatUUID=c rawPromptLen=0 promptLen=0 replySource=db buffering=line dbSettle=0.0 dbCompleteSettle=0.0"
        )
        try "2026-01-04T00:00:00.000Z +00000ms \(managedBody)\n".write(
            to: turns.appendingPathComponent(managed),
            atomically: true,
            encoding: .utf8
        )
        let logPath = root.appendingPathComponent("shared-last-turn.log").path
        let outDir = root.appendingPathComponent("bundle2")
        let env: [String: String] = [
            "GEMINI_TASK_ACP_STATE_DIR": root.path,
            "GEMINI_TASK_ACP_LOG": logPath,
        ]
        let rc = BugreportCommand.run(
            ["--dir", "--out", outDir.path, "--turns", "3", "--json"],
            healthProvider: { EnvironmentReport() },
            decryptCheckProvider: {
                DecryptCheckReport(
                    ok: false, mode: "off", alias: nil, storePath: "", keystoreState: "off",
                    loadedKeyVersions: [], pk: nil, messageIndex: nil, keyVersion: nil,
                    cipherBytes: nil, plainBytes: nil, textChars: nil, activityBlockCount: nil,
                    topLevelVarints: [:], error: nil
                )
            },
            environment: env,
            homeDirectory: "/Users/tester",
            locale: .en,
            writeStdout: { _ in }
        )
        XCTAssertEqual(rc, 0)
        let bundleTurns = outDir.appendingPathComponent("turns")
        XCTAssertFalse(FileManager.default.fileExists(atPath: bundleTurns.appendingPathComponent("foreign.log").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundleTurns.appendingPathComponent(managed).path))
    }

    func testAXLockSymlinkedParentDirectory() throws {
        let realParent = try makeTempDir("p02-ax-real-parent")
        defer { try? FileManager.default.removeItem(at: realParent) }
        let linkRoot = try makeTempDir("p02-ax-link-root")
        defer { try? FileManager.default.removeItem(at: linkRoot) }
        let linkPath = linkRoot.appendingPathComponent("state-link").path
        try FileManager.default.createSymbolicLink(atPath: linkPath, withDestinationPath: realParent.path)
        let lockDir = URL(fileURLWithPath: linkPath, isDirectory: true)
        let axLock = AXProcessLock(directory: lockDir)
        let acquire = axLock.acquire(op: "test", timeout: 0.1, priority: .high)
        if case .failed = acquire {
        } else {
            XCTFail("expected acquire failure for symlinked state directory parent")
        }
        XCTAssertEqual(axLock.inspectStatus().state, "error")
    }

    func testModelPickerCacheHardlinkRefused() throws {
        let root = try makeTempDir("p02-picker-hardlink")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = ModelPickerCache(directory: root)
        XCTAssertTrue(cache.save(models: ["m1"], appBundleVersion: "1", accountAlias: "a", source: .popover))
        let cacheFile = root.appendingPathComponent("model-picker-cache.json")
        link(cacheFile.path, root.appendingPathComponent("model-picker-cache.hard").path)
        XCTAssertNil(cache.load(expectedAppVersion: "1", expectedAccountAlias: "a"))
    }

    func testTurnTraceMixedPrune() throws {
        let root = try makeTempDir("p02-trace-mixed-prune")
        defer { try? FileManager.default.removeItem(at: root) }
        chmod(root.path, 0o700)
        let traces = root.appendingPathComponent("traces")
        try FileManager.default.createDirectory(at: traces, withIntermediateDirectories: true)
        chmod(traces.path, 0o700)
        try FileManager.default.createDirectory(
            at: traces.appendingPathComponent("00000000-aaaaaa-bbb-keep.jsonl"),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: traces.appendingPathComponent("20260105-120000-000-dir.jsonl"),
            withIntermediateDirectories: true
        )
        let victim = traces.appendingPathComponent("20260105-120000-000-victim.jsonl")
        try "victim".write(to: victim, atomically: true, encoding: .utf8)
        link(victim.path, traces.appendingPathComponent("20260105-120000-001-victimhard.jsonl").path)
        try FileManager.default.createSymbolicLink(
            atPath: traces.appendingPathComponent("20260105-120000-002-victimlink.jsonl").path,
            withDestinationPath: victim.path
        )
        for i in 0..<25 {
            let name = String(format: "20260106-120000-%03d-%08x.jsonl", i, i + 0x2000)
            try "x\n".write(to: traces.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        let tracer = TurnTrace(logDir: root.path, env: ["GEMINI_TASK_ACP_TRACE_CONTENT": "1"])
        tracer.begin(sessionId: "s", chatUUID: "c", prompt: "p", turnId: "abcd1234")
        tracer.recordTurnEnd(stopReason: "end_turn", because: "x", sample: nil)
        let names = try FileManager.default.contentsOfDirectory(atPath: traces.path)
        let tracesFD = open(traces.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThan(tracesFD, 0)
        defer { close(tracesFD) }
        let managedArchives = names.filter { name in
            TurnTrace.isManagedArchiveFile(dirFD: tracesFD, name: name)
        }
        XCTAssertEqual(managedArchives.count, 1)
        XCTAssertEqual(names.filter { $0.hasPrefix("20260106-120000-") }.count, 25)
        XCTAssertTrue(names.contains(where: { $0 == "00000000-aaaaaa-bbb-keep.jsonl" }))
        XCTAssertTrue(FileManager.default.fileExists(atPath: victim.path))
    }

    func testMediaStoresMixedPrune() throws {
        let root = try makeTempDir("p02-media-mixed")
        defer { try? FileManager.default.removeItem(at: root) }
        chmod(root.path, 0o755)
        let media = root.appendingPathComponent("media")
        let artifacts = root.appendingPathComponent("artifacts")
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: artifacts, withIntermediateDirectories: true)
        chmod(media.path, 0o755)
        chmod(artifacts.path, 0o755)

        func seedMixed(dir: URL, ext: String, isHTML: Bool) {
            let wrongName = DecodedMediaSupport.sha256Hex16(Data("expected".utf8)) + ".\(ext)"
            try? Data("wrong-bytes".utf8).write(to: dir.appendingPathComponent(wrongName))
            let dirTrap = dir.appendingPathComponent(DecodedMediaSupport.sha256Hex16(Data("trap".utf8)) + ".\(ext)")
            try? FileManager.default.createDirectory(at: dirTrap, withIntermediateDirectories: true)
            for i in 0..<55 {
                let data = Data("blob\(i)".utf8)
                let name = DecodedMediaSupport.sha256Hex16(data) + ".\(ext)"
                try? data.write(to: dir.appendingPathComponent(name))
            }
            let victimData = Data("victim".utf8)
            let victimName = DecodedMediaSupport.sha256Hex16(victimData) + ".\(ext)"
            let victim = dir.appendingPathComponent(victimName)
            try? victimData.write(to: victim)
            let bogusHex = DecodedMediaSupport.sha256Hex16(Data("bogus".utf8)) + ".\(ext)"
            link(victim.path, dir.appendingPathComponent(bogusHex).path)
            try? FileManager.default.createSymbolicLink(
                atPath: dir.appendingPathComponent(DecodedMediaSupport.sha256Hex16(Data("link".utf8)) + ".\(ext)").path,
                withDestinationPath: victim.path
            )
        }

        seedMixed(dir: media, ext: "png", isHTML: false)
        seedMixed(dir: artifacts, ext: "txt", isHTML: false)

        GeneratedImageMediaStore.prune(in: media.path, keep: 50)
        DocumentArtifactStore.prune(in: artifacts.path, keep: DecodedMediaSupport.maxArtifactFiles)

        let mediaNames = try FileManager.default.contentsOfDirectory(atPath: media.path)
        let artifactNames = try FileManager.default.contentsOfDirectory(atPath: artifacts.path)
        let wrongStem = DecodedMediaSupport.sha256Hex16(Data("expected".utf8)) + ".png"
        XCTAssertTrue(mediaNames.contains(wrongStem))
        XCTAssertTrue(mediaNames.contains(DecodedMediaSupport.sha256Hex16(Data("trap".utf8)) + ".png"))
        XCTAssertFalse(mediaNames.contains(DecodedMediaSupport.sha256Hex16(Data("blob0".utf8)) + ".png"))
        XCTAssertFalse(artifactNames.contains(DecodedMediaSupport.sha256Hex16(Data("blob0".utf8)) + ".txt"))
        XCTAssertTrue(mediaNames.contains(DecodedMediaSupport.sha256Hex16(Data("blob54".utf8)) + ".png"))
    }

    func testTimestampedArchiveNameRequiresEightHexTurnId() {
        XCTAssertFalse(
            SecureFileSupport.isTimestampedArchiveName("20260105-120000-000-family-backup.log", suffix: ".log")
        )
        XCTAssertTrue(
            SecureFileSupport.isTimestampedArchiveName("20260105-120000-000-a1b2c3d4.log", suffix: ".log")
        )
    }

    func testPromptInputStoreRejectsReplacedAndMismatchedStaleFiles() throws {
        let base = try makeTempDir("p02-input-identity")
        defer { try? FileManager.default.removeItem(at: base) }
        let store = PromptInputImageStore(baseDirectory: base.path)
        let data = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let attachments = try store.materialize([.inline(data: data, mimeType: "image/png", byteCount: data.count)])
        let path = attachments[0].fileURL.path
        try Data("replaced".utf8).write(to: URL(fileURLWithPath: path))
        store.cleanup(attachments)
        XCTAssertEqual(try String(contentsOf: URL(fileURLWithPath: path), encoding: .utf8), "replaced")

        let wrongHashName = "input-12345678-0000000000000000.png"
        let wrongPath = base.appendingPathComponent(wrongHashName)
        try data.write(to: wrongPath)
        let old = Date().addingTimeInterval(-7200)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: wrongPath.path)
        store.sweepStaleTempFiles(olderThan: 3600)
        XCTAssertTrue(FileManager.default.fileExists(atPath: wrongPath.path), "hash mismatch must block stale unlink")
    }

    func testSessionStoreRejectsHardlinkedLockWithoutChmodVictim() throws {
        let root = try makeTempDir("p02-session-lock-hard")
        defer { try? FileManager.default.removeItem(at: root) }
        let victim = root.appendingPathComponent("victim-lock.txt")
        try "safe".write(to: victim, atomically: true, encoding: .utf8)
        chmod(victim.path, 0o644)
        let lockPath = root.appendingPathComponent("sessions.lock")
        link(victim.path, lockPath.path)
        XCTAssertEqual(mode(victim.path), 0o644)
        let store = SessionStore(directory: root, environment: [:])
        let now = Date().timeIntervalSince1970
        let result = store.upsert(SessionRecord(
            sessionId: "sess_lock",
            chatUUID: "c_lock",
            cwd: "/tmp",
            model: "Neon",
            title: "t",
            createdAt: now,
            updatedAt: now,
            turnCount: 0
        ))
        XCTAssertEqual(result, .failed(.lockUnavailable))
        XCTAssertEqual(mode(victim.path), 0o644)
        XCTAssertEqual(try String(contentsOf: victim, encoding: .utf8), "safe")
    }
}