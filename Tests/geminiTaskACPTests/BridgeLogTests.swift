import Darwin
import Foundation

final class BridgeLogTests {
    func runAll() throws {
        try testPathResolutionPrecedenceAndDisable()
        try testAppendCreatesSecurePermissionsAndFormatsLine()
        try testRotationRetainsNewestAlignedTail()
        try testRotationWithSingleLineExceedingRetainBytesPreservesValidUTF8()
        try testRejectsSymlinkFileDirectoryAndLockFile()
        try testDotfilesSymlinkedXDGConfigWorksWhileAppLeafSymlinkRejected()
        try testTmpAndRelativePathsWorkWithoutMutatingSharedParents()
        try testStderrLogPersistsOutOfTurnErrors()
        try testConcurrentAppendsAndActiveRotationStayValid()
        try testSessionStoreCrossInstanceReadSync()
        try testSessionStoreRejectsSymlinkLockAndPreservesCorruptWithoutSpam()
        try testSessionStoreConcurrentReadWriteConsistency()
        try testSessionStoreWriteResultsAndRollbackOnSaveFailure()
        try testSessionStoreDuplicateSessionIdIsolation()
        try testAcpSessionNewFailsWhenSessionsUnreadable()
        try testAcpSetTitleFailsWhenSessionLockUnavailable()
        try testPostSubmitPersistenceFailureSurfacesMaybeSent()
        try testFullServerRecoversUnresolvedLocalChatBindingAfterPersistenceFailure()
        try testTurnExecutorEndedDoesNotRecreateMissingSessionRow()
    }

    private func makeTempDir(_ name: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func posixMode(_ path: String) -> mode_t? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        return st.st_mode & 0o777
    }

    func testPathResolutionPrecedenceAndDisable() throws {
        XCTAssertNil(BridgeLogStore.resolvedPath(environment: ["GEMINI_TASK_ACP_BRIDGE_LOG": "off"]))
        XCTAssertNil(BridgeLogStore.resolvedPath(environment: ["GEMINI_TASK_ACP_BRIDGE_LOG": "0"]))
        XCTAssertNil(BridgeLogStore.resolvedPath(environment: ["GEMINI_TASK_ACP_BRIDGE_LOG": "FALSE"]))
        XCTAssertNil(BridgeLogStore.resolvedPath(environment: ["GEMINI_TASK_ACP_BRIDGE_LOG": "none"]))

        XCTAssertEqual(
            BridgeLogStore.resolvedPath(environment: [
                "GEMINI_TASK_ACP_BRIDGE_LOG": "/tmp/custom-bridge.log",
                "GEMINI_TASK_ACP_LOG_DIR": "/tmp/logs",
            ]),
            "/private/tmp/custom-bridge.log"
        )
        XCTAssertEqual(
            BridgeLogStore.resolvedPath(environment: [
                "GEMINI_TASK_ACP_LOG_DIR": "/tmp/logs",
                "GEMINI_TASK_ACP_LOG": "/tmp/other/last-turn.log",
            ]),
            "/private/tmp/logs/bridge.log"
        )
        XCTAssertEqual(
            BridgeLogStore.resolvedPath(environment: [
                "GEMINI_TASK_ACP_LOG": "/tmp/other/last-turn.log",
                "GEMINI_TASK_ACP_STATE_DIR": "/tmp/state",
            ]),
            "/private/tmp/state/bridge.log"
        )
        XCTAssertEqual(
            BridgeLogStore.resolvedPath(environment: [
                "GEMINI_TASK_ACP_STATE_DIR": "/tmp/state",
            ]),
            "/private/tmp/state/bridge.log"
        )
    }

    func testAppendCreatesSecurePermissionsAndFormatsLine() throws {
        let root = try makeTempDir("bridgelog-perms")
        defer { try? FileManager.default.removeItem(at: root) }
        let logDir = root.appendingPathComponent("secure-dir")
        let logPath = logDir.appendingPathComponent("bridge.log").path

        BridgeLogStore.append(
            message: "startup ok\nsecond line",
            toPath: logPath,
            enforceParentMode0700: true,
            pid: 4242
        )

        XCTAssertEqual(posixMode(logDir.path), 0o700, "bridge log directory must be 0700")
        XCTAssertEqual(posixMode(logPath), 0o600, "bridge.log must be 0600")
        let content = try String(contentsOfFile: logPath, encoding: .utf8)
        let lines = content.components(separatedBy: "\n").filter { !$0.isEmpty }
        XCTAssertEqual(lines.count, 1)
        let line = lines[0]
        let pattern = try NSRegularExpression(
            pattern: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z pid=4242 startup ok second line$"#
        )
        let range = NSRange(line.startIndex..<line.endIndex, in: line)
        XCTAssertTrue(pattern.firstMatch(in: line, range: range) != nil, line)
    }

    func testRotationRetainsNewestAlignedTail() throws {
        let root = try makeTempDir("bridgelog-rotate")
        defer { try? FileManager.default.removeItem(at: root) }
        let logPath = root.appendingPathComponent("bridge.log").path

        for index in 0..<80 {
            BridgeLogStore.append(
                message: String(format: "event-%03d payload=%@", index, String(repeating: "x", count: 40)),
                toPath: logPath,
                maxBytes: 2048,
                retainBytes: 1024,
                pid: 99
            )
        }

        let data = try Data(contentsOf: URL(fileURLWithPath: logPath))
        XCTAssertTrue(data.count <= 2048, "rotated bridge.log must stay <= maxBytes, got \(data.count)")
        XCTAssertEqual(posixMode(logPath), 0o600, "rotated bridge.log must stay 0600")
        let text = try String(contentsOfFile: logPath, encoding: .utf8)
        let lines = text.components(separatedBy: "\n").filter { !$0.isEmpty }
        XCTAssertGreaterThan(lines.count, 5)
        XCTAssertTrue(text.contains("event-079"), "newest event must survive rotation")
        XCTAssertFalse(text.contains("event-000"), "oldest event must be rotated out")
        let timestampPrefix = try NSRegularExpression(
            pattern: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z pid=99 event-\d{3} "#
        )
        for line in lines {
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            XCTAssertTrue(timestampPrefix.firstMatch(in: line, range: range) != nil, "line misaligned after rotation: \(line)")
        }
    }

    func testRotationWithSingleLineExceedingRetainBytesPreservesValidUTF8() throws {
        let root = try makeTempDir("bridgelog-long-utf8")
        defer { try? FileManager.default.removeItem(at: root) }
        let logPath = root.appendingPathComponent("bridge.log").path

        // Write one small line, then one multibyte UTF-8 line larger than retainBytes (128B)
        // so rotation triggers with the newest line spanning > retainBytes.
        BridgeLogStore.append(message: "first-line", toPath: logPath, maxBytes: 512, retainBytes: 128, pid: 7)
        let wideLine = "中文日志-" + String(repeating: "测", count: 80) // ~250 bytes, < maxBytes (512)
        BridgeLogStore.append(message: wideLine, toPath: logPath, maxBytes: 512, retainBytes: 128, pid: 7)
        BridgeLogStore.append(message: wideLine, toPath: logPath, maxBytes: 512, retainBytes: 128, pid: 7)

        let data = try Data(contentsOf: URL(fileURLWithPath: logPath))
        XCTAssertTrue(data.count <= 512, "rotated size must stay <= maxBytes, got \(data.count)")
        let decoded = String(data: data, encoding: .utf8)
        XCTAssertNotNil(decoded, "rotated bridge.log must remain valid UTF-8")
        if let decoded, !decoded.isEmpty {
            let lines = decoded.components(separatedBy: "\n").filter { !$0.isEmpty }
            for line in lines {
                XCTAssertTrue(line.contains(" pid=7 中文日志-"), "expected complete aligned UTF-8 line, got: \(line)")
            }
        }
    }

    func testRejectsSymlinkFileDirectoryAndLockFile() throws {
        let root = try makeTempDir("bridgelog-symlink")
        defer { try? FileManager.default.removeItem(at: root) }
        let targetFile = root.appendingPathComponent("real-target.txt")
        try "UNCHANGED".write(to: targetFile, atomically: true, encoding: .utf8)

        let symlinkFile = root.appendingPathComponent("bridge.log")
        try FileManager.default.createSymbolicLink(at: symlinkFile, withDestinationURL: targetFile)
        BridgeLogStore.append(message: "should_not_follow_file", toPath: symlinkFile.path)
        XCTAssertEqual(try String(contentsOf: targetFile, encoding: .utf8), "UNCHANGED")

        let realDir = root.appendingPathComponent("real-dir")
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
        let symlinkDir = root.appendingPathComponent("link-dir")
        try FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: realDir)
        let underSymlinkDir = symlinkDir.appendingPathComponent("nested/bridge.log").path
        BridgeLogStore.append(message: "should_not_follow_intermediate_dir", toPath: underSymlinkDir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: realDir.appendingPathComponent("nested").path))

        // Symlink lock file must cause append to fail closed (not write unlocked).
        let lockTestDir = root.appendingPathComponent("lock-sym")
        try FileManager.default.createDirectory(at: lockTestDir, withIntermediateDirectories: true)
        let lockSymlink = lockTestDir.appendingPathComponent("bridge.log.lock")
        try FileManager.default.createSymbolicLink(at: lockSymlink, withDestinationURL: targetFile)
        let guardedLog = lockTestDir.appendingPathComponent("bridge.log").path
        BridgeLogStore.append(message: "should_not_write_when_lock_is_symlink", toPath: guardedLog)
        XCTAssertFalse(FileManager.default.fileExists(atPath: guardedLog))
        XCTAssertEqual(try String(contentsOf: targetFile, encoding: .utf8), "UNCHANGED")
    }

    func testDotfilesSymlinkedXDGConfigWorksWhileAppLeafSymlinkRejected() throws {
        let root = try makeTempDir("bridgelog-dotfiles")
        defer { try? FileManager.default.removeItem(at: root) }

        let fakeHome = root.appendingPathComponent("home")
        let dotfilesConfig = fakeHome.appendingPathComponent("dotfiles/.config")
        try FileManager.default.createDirectory(at: dotfilesConfig, withIntermediateDirectories: true)
        let xdgSymlink = fakeHome.appendingPathComponent(".config")
        try FileManager.default.createSymbolicLink(at: xdgSymlink, withDestinationURL: dotfilesConfig)

        // 1. Paths under ~/.config/gemini-task-acp resolve the user-owned ~/.config symlink and succeed.
        let rawManagedLog = fakeHome.appendingPathComponent(".config/gemini-task-acp/bridge.log").path
        let normalized = BridgeLogStore.normalizedPath(rawManagedLog, homeDirectory: fakeHome.path)
        XCTAssertTrue(normalized.contains("/dotfiles/.config/gemini-task-acp/bridge.log"), normalized)
        BridgeLogStore.append(
            message: "dotfiles_ok",
            toPath: normalized,
            enforceParentMode0700: true,
            pid: 313
        )
        let expectedLeafDir = dotfilesConfig.appendingPathComponent("gemini-task-acp")
        let expectedLog = expectedLeafDir.appendingPathComponent("bridge.log")
        XCTAssertEqual(posixMode(expectedLeafDir.path), 0o700)
        XCTAssertEqual(posixMode(expectedLog.path), 0o600)
        XCTAssertTrue((try String(contentsOf: expectedLog, encoding: .utf8)).contains("dotfiles_ok"))

        // 2. If the app-managed leaf ~/.config/gemini-task-acp itself is replaced with a symlink, O_NOFOLLOW still rejects it.
        try FileManager.default.removeItem(at: expectedLeafDir)
        let victimDir = root.appendingPathComponent("victim-app-dir")
        try FileManager.default.createDirectory(at: victimDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: expectedLeafDir, withDestinationURL: victimDir)

        let rawEvilLeafLog = fakeHome.appendingPathComponent(".config/gemini-task-acp/bridge.log").path
        let normalizedEvilLeaf = BridgeLogStore.normalizedPath(rawEvilLeafLog, homeDirectory: fakeHome.path)
        BridgeLogStore.append(message: "must_not_follow_leaf_symlink", toPath: normalizedEvilLeaf)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: victimDir.appendingPathComponent("bridge.log").path),
            "app-managed leaf directory symlink must still be rejected by O_NOFOLLOW"
        )
    }

    func testTmpAndRelativePathsWorkWithoutMutatingSharedParents() throws {
        // Explicit /tmp/... path works on macOS where /tmp -> private/tmp.
        let tmpName = "gemini-task-acp-bridgelog-\(UUID().uuidString).log"
        let tmpPath = "/tmp/\(tmpName)"
        let tmpLock = "/private/tmp/\(tmpName).lock"
        defer {
            try? FileManager.default.removeItem(atPath: tmpPath)
            try? FileManager.default.removeItem(atPath: tmpLock)
        }
        BridgeLogStore.append(message: "tmp_path_ok", toPath: tmpPath, pid: 12)
        let tmpText = try String(contentsOfFile: tmpPath, encoding: .utf8)
        XCTAssertTrue(tmpText.contains("tmp_path_ok"), tmpText)

        // Pre-existing parent with 0755 must NOT be chmodded to 0700 on direct file override.
        let root = try makeTempDir("bridgelog-shared-parent")
        defer { try? FileManager.default.removeItem(at: root) }
        let sharedDir = root.appendingPathComponent("shared")
        try FileManager.default.createDirectory(at: sharedDir, withIntermediateDirectories: true)
        _ = chmod(sharedDir.path, 0o755)
        let directLog = sharedDir.appendingPathComponent("direct.log").path
        withEnvironment(["GEMINI_TASK_ACP_BRIDGE_LOG": directLog]) {
            BridgeLogStore.append(message: "direct_override_ok")
        }
        XCTAssertEqual(posixMode(sharedDir.path), 0o755, "pre-existing shared parent dir permissions must not be mutated")
        XCTAssertEqual(posixMode(directLog), 0o600)
        XCTAssertTrue((try String(contentsOfFile: directLog, encoding: .utf8)).contains("direct_override_ok"))

        // Bare relative filename resolves against cwd and appends without dropping writes.
        let relDir = root.appendingPathComponent("rel-cwd")
        try FileManager.default.createDirectory(at: relDir, withIntermediateDirectories: true)
        _ = chmod(relDir.path, 0o755)
        let savedCwd = FileManager.default.currentDirectoryPath
        XCTAssertTrue(FileManager.default.changeCurrentDirectoryPath(relDir.path))
        defer { _ = FileManager.default.changeCurrentDirectoryPath(savedCwd) }
        withEnvironment(["GEMINI_TASK_ACP_BRIDGE_LOG": "bare-bridge.log"]) {
            BridgeLogStore.append(message: "bare_relative_ok")
        }
        let relLogPath = relDir.appendingPathComponent("bare-bridge.log").path
        XCTAssertTrue(FileManager.default.fileExists(atPath: relLogPath), "bare relative bridge.log must be written")
        XCTAssertTrue((try String(contentsOfFile: relLogPath, encoding: .utf8)).contains("bare_relative_ok"))
        XCTAssertEqual(posixMode(relDir.path), 0o755, "cwd parent dir must not be chmodded to 0700")
    }

    func testStderrLogPersistsOutOfTurnErrors() throws {
        let root = try makeTempDir("bridgelog-acp-out-of-turn")
        defer { try? FileManager.default.removeItem(at: root) }
        let bridgePath = root.appendingPathComponent("bridge.log").path

        withEnvironment(["GEMINI_TASK_ACP_BRIDGE_LOG": bridgePath]) {
            let transport = RecordingTransport()
            let server = AcpSessionServer(
                driver: MockAgentDriver(),
                sessions: SessionStore(directory: root.appendingPathComponent("state"), environment: [:]),
                mock: true,
                transport: transport
            )
            server.handle(["jsonrpc": "2.0", "id": 0, "method": "session/new", "params": ["cwd": "/tmp"]])
            server.handle([
                "jsonrpc": "2.0", "id": 1, "method": "initialize",
                "params": ["protocolVersion": 1],
            ])
            server.handle([
                "jsonrpc": "2.0", "id": 2, "method": "session/new",
                "params": ["cwd": "relative/not-allowed", "mcpServers": []],
            ])
            server.handle([
                "jsonrpc": "2.0", "id": 3, "method": "session/resume",
                "params": ["sessionId": "sess_missing"],
            ])
            server.handle([
                "jsonrpc": "2.0", "id": 4, "method": "session/set_title",
                "params": ["sessionId": "sess_missing", "title": "hi"],
            ])
            StderrLog.write("cli usage message not persisted", prefixed: false)
        }

        let content = try String(contentsOfFile: bridgePath, encoding: .utf8)
        XCTAssertTrue(content.contains("session/new error code=-32600 reason=not_initialized"), content)
        XCTAssertTrue(content.contains("session/new error code=-32602 reason=cwd_not_absolute"), content)
        XCTAssertTrue(content.contains("session/resume error code=-32002 reason=unknown_session"), content)
        XCTAssertTrue(content.contains("session/set_title error code=-32002 reason=unknown_session"), content)
        XCTAssertFalse(content.contains("cli usage message not persisted"), content)
    }

    func testConcurrentAppendsAndActiveRotationStayValid() throws {
        let root = try makeTempDir("bridgelog-concurrent-rotate")
        defer { try? FileManager.default.removeItem(at: root) }
        let logPath = root.appendingPathComponent("bridge.log").path
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "bridgelog.concurrent", attributes: .concurrent)

        // Small maxBytes forces multiple concurrent rotations during parallel writes.
        for worker in 0..<4 {
            group.enter()
            queue.async {
                for index in 0..<60 {
                    BridgeLogStore.append(
                        message: "worker=\(worker) idx=\(index) pad=\(String(repeating: "a", count: 32))",
                        toPath: logPath,
                        maxBytes: 2048,
                        retainBytes: 1024,
                        pid: pid_t(1000 + worker)
                    )
                }
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 10), .success)
        let data = try Data(contentsOf: URL(fileURLWithPath: logPath))
        XCTAssertTrue(data.count <= 2048, "concurrent rotated file must stay <= maxBytes, got \(data.count)")
        let text = String(data: data, encoding: .utf8)
        XCTAssertNotNil(text)
        let lines = (text ?? "").components(separatedBy: "\n").filter { !$0.isEmpty }
        XCTAssertGreaterThan(lines.count, 5)
        let pattern = try NSRegularExpression(
            pattern: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z pid=100[0-3] worker=[0-3] idx=\d+ pad=a+$"#
        )
        for line in lines {
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            XCTAssertTrue(pattern.firstMatch(in: line, range: range) != nil, "corrupted line: \(line)")
        }
    }

    func testSessionStoreCrossInstanceReadSync() throws {
        let root = try makeTempDir("sessionstore-sync")
        defer { try? FileManager.default.removeItem(at: root) }
        let storeA = SessionStore(directory: root, environment: [:])
        let storeB = SessionStore(directory: root, environment: [:])

        XCTAssertNil(storeB.get("sess_cross_1"))
        XCTAssertEqual(storeB.all().count, 0)

        let now = Date().timeIntervalSince1970
        let record = SessionRecord(
            sessionId: "sess_cross_1",
            chatUUID: "c_cross_1",
            cwd: "/tmp/work",
            mountDir: nil,
            model: "Neon",
            title: "Initial Title",
            createdAt: now,
            updatedAt: now,
            turnCount: 1
        )
        storeA.upsert(record)

        let fetched = storeB.get("sess_cross_1")
        XCTAssertEqual(fetched?.chatUUID, "c_cross_1")
        XCTAssertEqual(storeB.all().map(\.sessionId), ["sess_cross_1"])
        XCTAssertEqual(storeB.title(matchingChatUUID: "c_cross_1"), "Initial Title")

        storeA.mutate("sess_cross_1") { item in
            item.title = "Renamed Title"
            item.updatedAt = now + 5
        }
        XCTAssertEqual(storeB.get("sess_cross_1")?.title, "Renamed Title")
        XCTAssertEqual(storeB.title(matchingChatUUID: "c_cross_1"), "Renamed Title")

        storeA.remove("sess_cross_1")
        XCTAssertNil(storeB.get("sess_cross_1"))
        XCTAssertEqual(storeB.all().count, 0)

        let sessionsPath = root.appendingPathComponent("sessions.json").path
        XCTAssertEqual(posixMode(sessionsPath), 0o600)
    }

    func testSessionStoreRejectsSymlinkLockAndPreservesCorruptWithoutSpam() throws {
        let root = try makeTempDir("sessionstore-guards")
        defer { try? FileManager.default.removeItem(at: root) }
        let bridgePath = root.appendingPathComponent("bridge.log").path

        // 1. Corrupt sessions.json preserves in-memory state and only logs warning once per file fingerprint.
        let store = SessionStore(directory: root, environment: [:])
        let now = Date().timeIntervalSince1970
        store.upsert(SessionRecord(
            sessionId: "sess_keep",
            chatUUID: "c_keep",
            cwd: "/tmp/work",
            model: "Neon",
            title: "Keep Me",
            createdAt: now,
            updatedAt: now,
            turnCount: 1
        ))
        let sessionsPath = root.appendingPathComponent("sessions.json")
        try "{not valid json".write(to: sessionsPath, atomically: true, encoding: .utf8)

        withEnvironment(["GEMINI_TASK_ACP_BRIDGE_LOG": bridgePath]) {
            XCTAssertEqual(store.get("sess_keep")?.title, "Keep Me")
            XCTAssertEqual(store.all().count, 1)
            XCTAssertEqual(store.get("sess_keep")?.title, "Keep Me")
        }
        let logText = (try? String(contentsOfFile: bridgePath, encoding: .utf8)) ?? ""
        let warningLines = logText.components(separatedBy: "\n").filter { $0.contains("sessions.json could not be parsed") }
        XCTAssertEqual(warningLines.count, 1, "corrupt sessions.json warning must not spam on repeated reads")

        // 2. Symlink sessions.lock must fail closed (refuse mutation).
        let lockDir = root.appendingPathComponent("symlink-lock-state")
        try FileManager.default.createDirectory(at: lockDir, withIntermediateDirectories: true)
        let victim = root.appendingPathComponent("victim-lock.txt")
        try "SAFE".write(to: victim, atomically: true, encoding: .utf8)
        let symLock = lockDir.appendingPathComponent("sessions.lock")
        try FileManager.default.createSymbolicLink(at: symLock, withDestinationURL: victim)
        let guardedStore = SessionStore(directory: lockDir, environment: [:])
        let blocked = guardedStore.upsert(SessionRecord(
            sessionId: "sess_blocked",
            chatUUID: "c_blocked",
            cwd: "/tmp/work",
            model: "Neon",
            title: "Blocked",
            createdAt: now,
            updatedAt: now,
            turnCount: 0
        ))
        XCTAssertEqual(blocked, .failed(.lockUnavailable))
        XCTAssertFalse(FileManager.default.fileExists(atPath: lockDir.appendingPathComponent("sessions.json").path))
        XCTAssertEqual(try String(contentsOf: victim, encoding: .utf8), "SAFE")
    }

    func testSessionStoreConcurrentReadWriteConsistency() throws {
        let root = try makeTempDir("sessionstore-concurrent")
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = SessionStore(directory: root, environment: [:])
        let reader = SessionStore(directory: root, environment: [:])
        let group = DispatchGroup()
        let writeQueue = DispatchQueue(label: "sessionstore.writer")
        let readQueue = DispatchQueue(label: "sessionstore.reader")

        let iterations = 40
        group.enter()
        writeQueue.async {
            for i in 0..<iterations {
                let now = Date().timeIntervalSince1970
                writer.upsert(SessionRecord(
                    sessionId: "sess_rw",
                    chatUUID: "c_\(i)",
                    cwd: "/tmp/work",
                    model: "Neon",
                    title: "",
                    createdAt: now,
                    updatedAt: now + Double(i),
                    turnCount: i
                ))
            }
            group.leave()
        }
        group.enter()
        readQueue.async {
            for _ in 0..<iterations {
                _ = reader.get("sess_rw")
                _ = reader.all()
            }
            group.leave()
        }
        XCTAssertEqual(group.wait(timeout: .now() + 10), .success)
        // After writer finishes, reader must converge on the final write (never stuck on stale cache).
        let final = reader.get("sess_rw")
        XCTAssertEqual(final?.chatUUID, "c_\(iterations - 1)")
        XCTAssertEqual(final?.turnCount, iterations - 1)
    }

    func testSessionStoreWriteResultsAndRollbackOnSaveFailure() throws {
        let root = try makeTempDir("sessionstore-rollback")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(directory: root, environment: [:])
        let now = Date().timeIntervalSince1970
        XCTAssertEqual(
            store.upsert(SessionRecord(
                sessionId: "sess_roll",
                chatUUID: "c1",
                cwd: "/tmp/work",
                model: "Neon",
                title: "T1",
                createdAt: now,
                updatedAt: now,
                turnCount: 1
            )),
            .written
        )
        _ = chmod(root.path, 0o555)
        let blocked = store.mutate("sess_roll") { $0.title = "T2" }
        _ = chmod(root.path, 0o700)
        guard case .failed = blocked else {
            XCTFail("expected failed session write, got \(blocked)")
            return
        }
        XCTAssertEqual(store.get("sess_roll")?.title, "T1")
    }

    func testSessionStoreDuplicateSessionIdIsolation() throws {
        let root = try makeTempDir("sessionstore-dup")
        defer { try? FileManager.default.removeItem(at: root) }
        let sessionsPath = root.appendingPathComponent("sessions.json")
        let json = """
        [
          {"sessionId":"sess_ok","chatUUID":"c_ok","cwd":"/tmp","model":"Neon","title":"OK","createdAt":1,"updatedAt":1,"turnCount":1},
          {"sessionId":"sess_dup","chatUUID":"c_A","cwd":"/tmp","model":"Neon","title":"A","createdAt":1,"updatedAt":1,"turnCount":1},
          {"sessionId":"sess_dup","chatUUID":"c_B","cwd":"/tmp","model":"Neon","title":"B","createdAt":2,"updatedAt":2,"turnCount":1}
        ]
        """
        try json.write(to: sessionsPath, atomically: true, encoding: .utf8)
        let store = SessionStore(directory: root, environment: [:])
        XCTAssertNil(store.get("sess_dup"))
        XCTAssertEqual(store.get("sess_ok")?.chatUUID, "c_ok")
        do {
            _ = try store.getFresh("sess_dup")
            XCTFail("expected conflicted read")
        } catch SessionStoreReadError.conflicted {
        } catch {
            XCTFail("expected conflicted, got \(error)")
        }
        let now = Date().timeIntervalSince1970
        XCTAssertEqual(
            store.upsert(SessionRecord(
                sessionId: "sess_dup",
                chatUUID: "c_new",
                cwd: "/tmp",
                model: "Neon",
                title: "N",
                createdAt: now,
                updatedAt: now,
                turnCount: 1
            )),
            .failed(.conflicted)
        )
        XCTAssertEqual(store.mutate("sess_dup") { $0.title = "X" }, .failed(.conflicted))
        XCTAssertEqual(store.remove("sess_dup"), .failed(.conflicted))
        do {
            _ = try store.allFreshStrict()
            XCTFail("expected unreadable strict load")
        } catch SessionStoreReadError.unreadable {
        } catch {
            XCTFail("expected unreadable, got \(error)")
        }
        XCTAssertEqual(store.mutate("sess_ok") { $0.title = "Still OK" }, .written)
        XCTAssertEqual(store.get("sess_ok")?.title, "Still OK")
        let disk = try String(contentsOf: sessionsPath, encoding: .utf8)
        XCTAssertTrue(disk.contains("sess_dup"))
        XCTAssertTrue(disk.contains("c_A"))
        XCTAssertTrue(disk.contains("c_B"))
    }

    func testAcpSessionNewFailsWhenSessionsUnreadable() throws {
        let root = try makeTempDir("session-new-corrupt")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        try Data("{not-json".utf8).write(to: stateDir.appendingPathComponent("sessions.json"))
        let cwd = root.appendingPathComponent("proj")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        let transport = RecordingTransport()
        let server = AcpSessionServer(
            driver: MockAgentDriver(),
            sessions: SessionStore(directory: stateDir, environment: [:]),
            mock: true,
            transport: transport
        )
        server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
        server.handle([
            "jsonrpc": "2.0",
            "id": 2,
            "method": "session/new",
            "params": ["cwd": cwd.path, "mcpServers": []],
        ])
        let response = transport.response(id: 2)
        XCTAssertEqual((response?["error"] as? [String: Any])?["code"] as? Int, -32603)
        XCTAssertNil((response?["result"] as? [String: Any])?["sessionId"])
    }

    func testAcpSetTitleFailsWhenSessionLockUnavailable() throws {
        let root = try makeTempDir("session-title-lock")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        let store = SessionStore(directory: stateDir, environment: [:])
        let now = Date().timeIntervalSince1970
        XCTAssertEqual(
            store.upsert(SessionRecord(
                sessionId: "sess_title",
                chatUUID: "",
                cwd: "/tmp/work",
                model: "Neon",
                title: "Before",
                createdAt: now,
                updatedAt: now,
                turnCount: 0
            )),
            .written
        )
        let victim = root.appendingPathComponent("victim-lock.txt")
        try "SAFE".write(to: victim, atomically: true, encoding: .utf8)
        let symLock = stateDir.appendingPathComponent("sessions.lock")
        try FileManager.default.removeItem(at: symLock)
        try FileManager.default.createSymbolicLink(at: symLock, withDestinationURL: victim)
        let transport = RecordingTransport()
        let server = AcpSessionServer(
            driver: MockAgentDriver(),
            sessions: store,
            mock: true,
            transport: transport
        )
        server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
        server.handle([
            "jsonrpc": "2.0",
            "id": 2,
            "method": "session/set_title",
            "params": ["sessionId": "sess_title", "title": "After"],
        ])
        let response = transport.response(id: 2)
        XCTAssertEqual((response?["error"] as? [String: Any])?["code"] as? Int, -32603)
        XCTAssertEqual(store.get("sess_title")?.title, "Before")
    }

    func testPostSubmitPersistenceFailureSurfacesMaybeSent() throws {
        let root = try makeTempDir("post-submit-maybe-sent")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(directory: root, environment: [:])
        let now = Date().timeIntervalSince1970
        let record = SessionRecord(
            sessionId: "sess_maybe",
            chatUUID: "",
            cwd: "/tmp/work",
            model: "Neon",
            title: "",
            createdAt: now,
            updatedAt: now,
            turnCount: 0
        )
        XCTAssertEqual(store.upsert(record), .written)
        let host = TrackingTurnHost()
        let driver = BreakStoreOnSubmitDriver(storeDir: root)
        let turnLog = TurnLog()
        let coordinator = TurnSubmissionCoordinator(
            driver: driver,
            sessions: store,
            turnLog: turnLog,
            recorder: TurnTraceRecorder(turnLog: turnLog)
        )
        let result = coordinator.submit(
            host: host,
            record: record,
            text: "hello",
            control: TurnControl(),
            adapter: GenericClientAdapter(),
            attachments: [],
            unhandledPromptBlocks: [],
            environment: [:]
        )
        guard case .finished(let outcome) = result else {
            XCTFail("expected finished persistence failure, got \(result)")
            return
        }
        XCTAssertEqual(outcome.errorData?["code"] as? String, "PERSISTENCE_FAILED")
        XCTAssertEqual(outcome.errorData?["maybeSent"] as? Bool, true)
        XCTAssertEqual(host.trackedChatUUID, "chat-bound-after-send")
        XCTAssertEqual(driver.submitCount, 1)
        XCTAssertEqual(store.get("sess_maybe")?.chatUUID, "")
    }

    func testFullServerRecoversUnresolvedLocalChatBindingAfterPersistenceFailure() throws {
        let root = try makeTempDir("full-server-maybe-sent-recovery")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(directory: root, environment: [:])
        let now = Date().timeIntervalSince1970
        let baseRecord = SessionRecord(
            sessionId: "sess_maybe",
            chatUUID: "",
            cwd: "/tmp/work",
            model: "Neon",
            title: "",
            createdAt: now,
            updatedAt: now,
            turnCount: 0
        )
        XCTAssertEqual(store.upsert(baseRecord), .written)
        let driver = MaybeSentFullServerDriver(storeDir: root)
        let transport = RecordingTransport()
        let server = AcpSessionServer(
            driver: driver,
            sessions: store,
            mock: true,
            transport: transport,
            environment: [
                "GEMINI_TASK_ACP_DB_SETTLE": "0",
                "GEMINI_TASK_ACP_DB_COMPLETE_SETTLE": "0",
            ]
        )
        server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
        server.handle([
            "jsonrpc": "2.0",
            "id": 2,
            "method": "session/prompt",
            "params": ["sessionId": "sess_maybe", "prompt": [["type": "text", "text": "one"]]],
        ])
        let first = transport.waitForResponse(id: 2, timeout: 5)
        XCTAssertNotNil((first?["error"] as? [String: Any])?["data"] as? [String: Any])
        let errData = (first?["error"] as? [String: Any])?["data"] as? [String: Any]
        XCTAssertEqual(errData?["maybeSent"] as? Bool, true)
        XCTAssertEqual(driver.submitCount, 1)
        XCTAssertEqual(store.get("sess_maybe")?.chatUUID, "")
        guard case .busy = SessionTurnLease.tryAcquire(directory: store.directory, sessionId: "sess_maybe") else {
            XCTFail("memory-only isolation must hold lease"); return
        }

        try restoreBrokenSessionsJSON(store: store, record: baseRecord)
        driver.breakPersistenceOnSubmit = false
        let broken = root.appendingPathComponent("sessions.json")
        try? FileManager.default.removeItem(at: broken)
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        server.handle([
            "jsonrpc": "2.0",
            "id": 4,
            "method": "session/prompt",
            "params": ["sessionId": "sess_maybe", "prompt": [["type": "text", "text": "blocked"]]],
        ])
        let blockedPrompt = transport.waitForResponse(id: 4, timeout: 3)
        XCTAssertNotNil(blockedPrompt?["error"])
        XCTAssertEqual(driver.submitCount, 1)

        try restoreBrokenSessionsJSON(
            store: store,
            record: SessionRecord(
                sessionId: "sess_maybe",
                chatUUID: "chat-other",
                cwd: "/tmp/work",
                model: "Neon",
                title: "",
                createdAt: now,
                updatedAt: now,
                turnCount: 0
            )
        )
        server.handle([
            "jsonrpc": "2.0",
            "id": 5,
            "method": "session/prompt",
            "params": ["sessionId": "sess_maybe", "prompt": [["type": "text", "text": "conflict"]]],
        ])
        let conflictResp = transport.waitForResponse(id: 5, timeout: 3)
        XCTAssertEqual((conflictResp?["error"] as? [String: Any])?["code"] as? Int, -32603)
        XCTAssertEqual(driver.submitCount, 1)

        try restoreBrokenSessionsJSON(store: store, record: baseRecord)
        server.handle(["jsonrpc": "2.0", "id": 10, "method": "session/close", "params": ["sessionId": "sess_maybe"]])
        let close1 = transport.waitForResponse(id: 10, timeout: 3)
        XCTAssertNotNil(close1)
        XCTAssertNil(close1?["error"])
        XCTAssertEqual(store.get("sess_maybe")?.chatUUID, driver.boundChatUUID)
        XCTAssertNil(store.get("sess_maybe")?.closedAt)

        server.handle(["jsonrpc": "2.0", "id": 11, "method": "session/close", "params": ["sessionId": "sess_maybe"]])
        let close2 = transport.waitForResponse(id: 11, timeout: 3)
        XCTAssertNotNil(close2)
        XCTAssertNil(close2?["error"])

        try waitUntilSessionTurnLeaseFree(directory: store.directory, sessionId: "sess_maybe", timeout: 5)
        XCTAssertNotNil(store.get("sess_maybe")?.unsettledTurn)
        driver.lateTerminal = true
        server.handle(["id": 12, "method": "session/prompt",
                       "params": ["sessionId": "sess_maybe", "prompt": [["type": "text", "text": "reuse-uuid"]]]])
        let resumed = transport.waitForResponse(id: 12, timeout: 5)
        XCTAssertNotNil(resumed?["result"])
        XCTAssertNil(store.get("sess_maybe")?.unsettledTurn)
        guard let recovered = store.get("sess_maybe") else {
            XCTFail("expected session after close recovery")
            return
        }
        XCTAssertEqual(recovered.chatUUID, driver.boundChatUUID)
        XCTAssertEqual(driver.submitCount, 2)
        XCTAssertEqual(driver.submittedExistingUUIDs.last, driver.boundChatUUID)
    }

    private func waitUntilSessionTurnLeaseFree(directory: URL, sessionId: String, timeout: TimeInterval) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            switch SessionTurnLease.tryAcquire(directory: directory, sessionId: sessionId) {
            case .acquired(let lease):
                lease.release()
                return
            case .busy, .failed:
                usleep(20_000)
            }
        }
        XCTFail("session lease did not become free within \(timeout)s")
    }

    private func restoreBrokenSessionsJSON(store: SessionStore, record: SessionRecord) throws {
        let broken = store.directory.appendingPathComponent("sessions.json")
        if FileManager.default.fileExists(atPath: broken.path) {
            try? FileManager.default.removeItem(at: broken)
        }
        XCTAssertEqual(store.upsert(record), .written)
    }

    func testTurnExecutorEndedDoesNotRecreateMissingSessionRow() throws {
        let root = try makeTempDir("turn-end-missing-row")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(directory: root, environment: [:])
        let now = Date().timeIntervalSince1970
        var record = SessionRecord(
            sessionId: "sess_missing",
            chatUUID: "c_gone",
            cwd: "/tmp/work",
            model: "Neon",
            title: "",
            createdAt: now,
            updatedAt: now,
            turnCount: 1
        )
        XCTAssertEqual(store.upsert(record), .written)
        XCTAssertEqual(store.remove("sess_missing"), .written)
        let executor = TurnExecutor(
            driver: MockAgentDriver(),
            sessions: store,
            transport: RecordingTransport(),
            turnLog: TurnLog()
        )
        let trace = TurnTrace(env: [:])
        _ = executor.ended(
            &record,
            because: "end_turn",
            sample: TurnObservation(markdown: "ok", stopVisible: true, byteSize: 2, dbCompletion: .complete),
            engine: TurnEngine(thoughtPrefix: "thought-end", dbSettle: 0, dbCompleteSettle: 0),
            trace: trace,
            turnId: "t1",
            obsSeq: 1,
            polls: 1,
            counters: TurnDispatchCounters()
        )
        XCTAssertNil(store.get("sess_missing"))
    }
}

private final class TrackingTurnHost: TurnExecutionHost {
    var trackedChatUUID = ""
    func currentAdapter() -> ClientAdapter { GenericClientAdapter() }
    func beginTurnLifecycle(sessionId: String) {}
    func recordTurnChatUUID(sessionId: String, chatUUID: String) { trackedChatUUID = chatUUID }
    func completeTurnLifecycle(sessionId: String) -> (shouldRelease: Bool, trackedChatUUID: String) {
        (false, trackedChatUUID)
    }
}

private final class MaybeSentFullServerDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.01
    let storeDir: URL
    let boundChatUUID = "chat-bound-after-send"
    var submitCount = 0
    var submittedExistingUUIDs: [String] = []
    var lateTerminal = false
    func confirmUnsettledTurnTerminal(chatUUID: String, marker: UnsettledTurnMarker) -> Bool {
        lateTerminal && chatUUID == boundChatUUID && marker.chatUUID == boundChatUUID
    }
    var breakPersistenceOnSubmit = true
    private var observationCalls = 0

    init(storeDir: URL) { self.storeDir = storeDir }

    func health() -> EnvironmentReport { EnvironmentReport() }
    func currentModelName() -> String? { nil }
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        try submit(
            existingChatUUID: existingChatUUID,
            mountDir: mountDir,
            model: model,
            prompt: prompt,
            attachments: []
        )
    }
    func submit(
        existingChatUUID: String,
        mountDir: String,
        model: String,
        prompt: String,
        attachments: [PromptAttachment],
        shouldCancel: (() -> Bool)?
    ) throws -> String {
        submitCount += 1
        submittedExistingUUIDs.append(existingChatUUID)
        if breakPersistenceOnSubmit {
            let sessionsURL = storeDir.appendingPathComponent("sessions.json")
            try? FileManager.default.removeItem(at: sessionsURL)
            try FileManager.default.createDirectory(at: sessionsURL, withIntermediateDirectories: true)
        }
        return boundChatUUID
    }
    func observation(chatUUID: String) -> TurnObservation {
        observationCalls += 1
        let text = "ok"
        return TurnObservation(
            markdown: text,
            stopVisible: false,
            byteSize: text.utf8.count,
            replyFromDB: true,
            dbCompletion: .complete
        )
    }
    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult { .success }
    func stopConversation(chatUUID: String) -> Bool { true }
    func deleteConversation(chatUUID: String, timeout: TimeInterval) -> Bool { true }
    func releaseSession(chatUUID: String) {}
}

private final class BreakStoreOnSubmitDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.01
    let storeDir: URL
    var submitCount = 0
    init(storeDir: URL) { self.storeDir = storeDir }
    func health() -> EnvironmentReport { EnvironmentReport() }
    func currentModelName() -> String? { nil }
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        throw DriverError(message: "unexpected")
    }
    func submit(
        existingChatUUID: String,
        mountDir: String,
        model: String,
        prompt: String,
        attachments: [PromptAttachment],
        shouldCancel: (() -> Bool)?
    ) throws -> String {
        submitCount += 1
        let sessionsURL = storeDir.appendingPathComponent("sessions.json")
        try? FileManager.default.removeItem(at: sessionsURL)
        try FileManager.default.createDirectory(at: sessionsURL, withIntermediateDirectories: true)
        return "chat-bound-after-send"
    }
    func observation(chatUUID: String) -> TurnObservation {
        TurnObservation(markdown: "", stopVisible: false, byteSize: 0)
    }
    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
        .success
    }
    func stopConversation(chatUUID: String) -> Bool { true }
}
