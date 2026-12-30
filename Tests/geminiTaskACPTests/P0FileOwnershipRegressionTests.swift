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
        try testPromptInputCleanupNormalizedPath()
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
        let victim = turns.appendingPathComponent("victim-managed.log")
        try "victim".write(to: victim, atomically: true, encoding: .utf8)
        link(victim.path, turns.appendingPathComponent("hardlink-managed.log").path)
        try FileManager.default.createSymbolicLink(atPath: turns.appendingPathComponent("link-managed.log").path, withDestinationPath: victim.path)
        let legacy = "20240101-120000-000-abcd1234.log"
        try "legacy\n".write(to: turns.appendingPathComponent(legacy), atomically: true, encoding: .utf8)
        for i in 0..<35 {
            let name = String(format: "20260102-120000-%03d-id%05d.log", i, i)
            try "a\n".write(to: turns.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        let log = TurnLog(environment: ["GEMINI_TASK_ACP_LOG_DIR": root.path])
        for _ in 0..<3 {
            log.begin(sessionId: "s", chatUUID: "c", prompt: "p")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: turns.appendingPathComponent("000_other.log").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: turns.appendingPathComponent("20260101-000000-000-dir.log").path))
        XCTAssertEqual(try String(contentsOf: victim, encoding: .utf8), "victim")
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
            XCTAssertTrue(err == EINVAL || err == ENOENT, "expected EINVAL for hardlinked lock, got \(err)")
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
        let stamp = "20260103-120000-000-turn01"
        try "ok\n".write(to: turns.appendingPathComponent("\(stamp).log"), atomically: true, encoding: .utf8)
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
        let doctor = try String(contentsOf: outDir.appendingPathComponent("doctor.json"), encoding: .utf8)
        XCTAssertFalse(doctor.contains("SECRET_TOKEN"))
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
        let dirA = try makeTempDir("p02-picker-a")
        let dirB = try makeTempDir("p02-picker-b")
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
        }
        let cacheA = ModelPickerCache(directory: dirA)
        let cacheB = ModelPickerCache(directory: dirB)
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
}