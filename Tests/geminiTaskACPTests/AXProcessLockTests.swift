import Darwin
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

final class AXProcessLockTests {
    func runAll() throws {
        try testCrossProcessContentionQueuesAndWaits()
        try testCancelableWaitReturnsCancelledQuickly()
        try testTimeoutWaitReturnsTimedOutWithinBounds()
        try testInProcessTwoThreadContentionAndReentrancyNoDeadlock()
        try testCloexecAndReleaseOnThrow()
        try testRejectsSymlinkAndNonRegularFileWithoutLeakingSlot()
        testRuntimeConfigStateDirAutoWakeAndAXLockTimeout()
        testDisplayWakeCoordinatorAutoWakeOptOut()
        testAXLockErrorLocalization()
        try testTurnSubmissionCoordinatorHandlesAXLockCancelled()
        try testSessionTurnLeaseAcquireReleaseAndSweep()
        try testSessionTurnLeaseRejectsUnsafePaths()
        try testSessionTurnLeaseStaleInodeRejected()
        try testSessionStoreGetFreshAndCoordinatorFreshRead()
        try testCancelDuringFirstSendStopsDespitePersistenceFailure()
        try testResolveToolCardCancelsDuringAXLockContention()
        try testP04WithAXLockCancelsWhileWaitingOnDriverQueueSync()
        try testResolveToolCardRespectsLockTimeoutCap()
        try testTurnPermissionFlowPassesCancelAndDeadlineToResolveToolCard()
        try testTicketQueuePriorityAndFCFSOrdering()
        try testTicketQueueReapsDeadPIDAndCleansUpTickets()
        try testTicketQueueInProcessPriorityAndFastPath()
    }

    private func makeTempDir(_ prefix: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Spawns a child python3 process that acquires `flock(LOCK_EX)` on `lockURL` for `holdSeconds`
    /// and prints "LOCKED\n" once held. Returns the running `Process` once the child holds the lock.
    private func spawnFlockHolder(lockURL: URL, holdSeconds: Double) throws -> Process {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = [
            "-c",
            """
            import fcntl, os, sys, time
            path = sys.argv[1]
            hold = float(sys.argv[2])
            fd = os.open(path, os.O_CREAT | os.O_RDWR, 0o600)
            fcntl.flock(fd, fcntl.LOCK_EX)
            sys.stdout.write("LOCKED\\n")
            sys.stdout.flush()
            time.sleep(hold)
            fcntl.flock(fd, fcntl.LOCK_UN)
            os.close(fd)
            """,
            lockURL.path,
            String(format: "%.3f", holdSeconds),
        ]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        try proc.run()

        // Wait until child prints "LOCKED\n".
        let handle = pipe.fileHandleForReading
        var buffer = Data()
        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)
            if String(data: buffer, encoding: .utf8)?.contains("LOCKED") == true {
                return proc
            }
        }
        proc.terminate()
        throw NSError(domain: "AXProcessLockTests", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "Child flock holder failed to report LOCKED",
        ])
    }

    private func testCrossProcessContentionQueuesAndWaits() throws {
        let dir = try makeTempDir("ax-lock-crossproc")
        defer { try? FileManager.default.removeItem(at: dir) }

        let lock = AXProcessLock(directory: dir)
        let holder = try spawnFlockHolder(lockURL: lock.lockURL, holdSeconds: 0.30)
        defer {
            if holder.isRunning { holder.terminate() }
            holder.waitUntilExit()
        }

        let started = CFAbsoluteTimeGetCurrent()
        let result = lock.acquire(op: "cross_proc_test", timeout: 3.0)
        let elapsed = CFAbsoluteTimeGetCurrent() - started

        switch result {
        case .acquired(let guardToken, let waitedMs):
            defer { guardToken.release() }
            XCTAssertGreaterThan(waitedMs, 0, "Expected waitedMs > 0 under cross-process contention")
            XCTAssertGreaterThan(elapsed, 0.15, "Expected caller to block until child released flock")
            let content = (try? String(contentsOf: lock.lockURL, encoding: .utf8)) ?? ""
            XCTAssertTrue(content.contains("pid=\(getpid())"), "Expected diagnostic pid payload, got '\(content)'")
            XCTAssertTrue(content.contains("op=cross_proc_test"), "Expected diagnostic op payload, got '\(content)'")
        default:
            XCTAssertTrue(false, "Expected .acquired after child released flock, got \(result)")
        }
    }

    private func testCancelableWaitReturnsCancelledQuickly() throws {
        let dir = try makeTempDir("ax-lock-cancel")
        defer { try? FileManager.default.removeItem(at: dir) }

        let lock = AXProcessLock(directory: dir)
        let holder = try spawnFlockHolder(lockURL: lock.lockURL, holdSeconds: 3.0)
        defer {
            if holder.isRunning { holder.terminate() }
            holder.waitUntilExit()
        }

        let cancelLock = NSLock()
        var cancelled = false
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.08) {
            cancelLock.lock()
            cancelled = true
            cancelLock.unlock()
        }

        let started = CFAbsoluteTimeGetCurrent()
        let result = lock.acquire(op: "cancel_test", timeout: 10.0) {
            cancelLock.lock()
            defer { cancelLock.unlock() }
            return cancelled
        }
        let elapsed = CFAbsoluteTimeGetCurrent() - started

        if case .cancelled = result {
            XCTAssertTrue(elapsed < 0.5, "Expected cancelable wait to exit in < 0.5s, took \(elapsed)s")
        } else {
            XCTAssertTrue(false, "Expected .cancelled, got \(result)")
        }
    }

    private func testTimeoutWaitReturnsTimedOutWithinBounds() throws {
        let dir = try makeTempDir("ax-lock-timeout")
        defer { try? FileManager.default.removeItem(at: dir) }

        let lock = AXProcessLock(directory: dir)
        let holder = try spawnFlockHolder(lockURL: lock.lockURL, holdSeconds: 3.0)
        defer {
            if holder.isRunning { holder.terminate() }
            holder.waitUntilExit()
        }

        let started = CFAbsoluteTimeGetCurrent()
        let result = lock.acquire(op: "timeout_test", timeout: 0.15)
        let elapsed = CFAbsoluteTimeGetCurrent() - started

        if case .timedOut(let waitedMs) = result {
            XCTAssertGreaterThan(waitedMs, 80, "Expected timedOut waitedMs > 80, got \(waitedMs)")
            XCTAssertTrue(elapsed < 0.8, "Expected timedOut within bounded time, took \(elapsed)s")
        } else {
            XCTAssertTrue(false, "Expected .timedOut, got \(result)")
        }
    }

    private func testInProcessTwoThreadContentionAndReentrancyNoDeadlock() throws {
        let dir = try makeTempDir("ax-lock-inproc")
        defer { try? FileManager.default.removeItem(at: dir) }

        // Two distinct AXProcessLock instances pointing to the same file on two threads must serialize
        // via the in-process condition without opening competing flock fds (no macOS deadlock).
        let lockA = AXProcessLock(directory: dir)
        let lockB = AXProcessLock(directory: dir)

        guard case .acquired(let guardA, _) = lockA.acquire(op: "threadA", timeout: 2.0) else {
            XCTAssertTrue(false, "Expected lockA to acquire immediately")
            return
        }

        let done = DispatchSemaphore(value: 0)
        var threadBResult: AXProcessLock.AcquireResult?
        DispatchQueue.global().async {
            threadBResult = lockB.acquire(op: "threadB", timeout: 2.0)
            if case .acquired(let guardB, _) = threadBResult {
                guardB.release()
            }
            done.signal()
        }

        usleep(120_000)
        guardA.release()

        XCTAssertEqual(done.wait(timeout: .now() + 2.0), .success, "Second thread deadlocked waiting for in-process lock")
        if case .acquired(_, let waitedMs) = threadBResult {
            XCTAssertGreaterThan(waitedMs, 50, "Expected threadB to wait for threadA, waitedMs=\(waitedMs)")
        } else {
            XCTAssertTrue(false, "Expected threadB to acquire lock after threadA released, got \(String(describing: threadBResult))")
        }

        // Verify LiveGeminiAXDriver.withAXLock re-entrancy on driver.queue does not deadlock.
        let driver = LiveGeminiAXDriver(axProcessLock: lockA)
        let nestedResult = try driver.withAXLock(op: "outer", timeout: 2.0) {
            try driver.withAXLock(op: "inner", timeout: 2.0) {
                42
            }
        }
        XCTAssertEqual(nestedResult, 42)
    }

    private func testCloexecAndReleaseOnThrow() throws {
        let dir = try makeTempDir("ax-lock-cloexec")
        defer { try? FileManager.default.removeItem(at: dir) }

        let lock = AXProcessLock(directory: dir)
        guard case .acquired(let token, _) = lock.acquire(op: "cloexec_check", timeout: 1.0) else {
            XCTAssertTrue(false, "Expected acquire to succeed")
            return
        }
        let fd = token.fileDescriptor
        XCTAssertTrue(fd >= 0, "Expected valid file descriptor, got \(fd)")
        let flags = fcntl(fd, F_GETFD)
        XCTAssertNotEqual(flags, -1)
        XCTAssertNotEqual(flags & FD_CLOEXEC, 0, "Expected O_CLOEXEC to be set on lock fd")
        token.release()
        XCTAssertEqual(token.fileDescriptor, -1)

        // Verify release on throw via withLock.
        struct Boom: Error {}
        var threw = false
        do {
            _ = try lock.withLock(op: "throw_test", timeout: 1.0) { () -> Int in
                throw Boom()
            }
        } catch is Boom {
            threw = true
        }
        XCTAssertTrue(threw)

        // Lock must be immediately re-acquirable after throwing.
        if case .acquired(let afterThrow, _) = lock.acquire(op: "after_throw", timeout: 0.2) {
            afterThrow.release()
        } else {
            XCTAssertTrue(false, "Expected lock to be released after throwing")
        }
    }

    private func testRejectsSymlinkAndNonRegularFileWithoutLeakingSlot() throws {
        let dir = try makeTempDir("ax-lock-type")
        defer { try? FileManager.default.removeItem(at: dir) }
        let lock = AXProcessLock(directory: dir)
        func replaceAndAcquire() throws {
            try FileManager.default.removeItem(at: lock.lockURL)
            guard case .acquired(let token, _) = lock.acquire(op: "regular", timeout: 0) else {
                XCTAssertTrue(false, "Failed opens and validation must release the in-process slot")
                return
            }
            token.release()
        }

        let sentinel = dir.appendingPathComponent("sentinel")
        let payload = Data("unchanged".utf8)
        try payload.write(to: sentinel)
        try FileManager.default.createSymbolicLink(at: lock.lockURL, withDestinationURL: sentinel)
        if case .failed(let code) = lock.acquire(op: "symlink", timeout: 0) {
            XCTAssertEqual(code, ELOOP)
        } else {
            XCTAssertTrue(false, "A symlink must fail before writing diagnostics")
        }
        let after = try Data(contentsOf: sentinel)
        XCTAssertEqual(after, payload)
        try replaceAndAcquire()
        try FileManager.default.removeItem(at: lock.lockURL)

        XCTAssertEqual(mkfifo(lock.lockURL.path, S_IRUSR | S_IWUSR), 0)
        if case .failed(let code) = lock.acquire(op: "fifo", timeout: 0) {
            XCTAssertEqual(code, EINVAL)
        } else {
            XCTAssertTrue(false, "A non-regular descriptor must fail validation")
        }
        try replaceAndAcquire()
    }

    private func testRuntimeConfigStateDirAutoWakeAndAXLockTimeout() {
        // stateDirectory precedence: GEMINI_TASK_ACP_STATE_DIR > ~/.config/gemini-task-acp
        XCTAssertEqual(
            RuntimeConfig.stateDirectory(environment: [
                "GEMINI_TASK_ACP_STATE_DIR": "/tmp/custom-primary",
            ]).path,
            "/tmp/custom-primary"
        )
        XCTAssertTrue(
            RuntimeConfig.stateDirectory(environment: [:]).path.hasSuffix("/.config/gemini-task-acp")
        )

        // autoWakeDisplay
        XCTAssertTrue(RuntimeConfig.autoWakeDisplay(environment: [:]))
        XCTAssertTrue(RuntimeConfig.autoWakeDisplay(environment: ["GEMINI_TASK_ACP_AUTO_WAKE": "1"]))
        XCTAssertTrue(RuntimeConfig.autoWakeDisplay(environment: ["GEMINI_TASK_ACP_AUTO_WAKE": "true"]))
        XCTAssertTrue(RuntimeConfig.autoWakeDisplay(environment: ["GEMINI_TASK_ACP_AUTO_WAKE": "yes"]))
        XCTAssertFalse(RuntimeConfig.autoWakeDisplay(environment: ["GEMINI_TASK_ACP_AUTO_WAKE": "0"]))
        XCTAssertFalse(RuntimeConfig.autoWakeDisplay(environment: ["GEMINI_TASK_ACP_AUTO_WAKE": "false"]))
        XCTAssertFalse(RuntimeConfig.autoWakeDisplay(environment: ["GEMINI_TASK_ACP_AUTO_WAKE": "NO"]))
        XCTAssertFalse(RuntimeConfig.autoWakeDisplay(environment: ["GEMINI_TASK_ACP_AUTO_WAKE": "  False \n"]))

        // axLockTimeout
        XCTAssertEqual(RuntimeConfig.axLockTimeout(environment: [:]), 30.0)
        XCTAssertEqual(RuntimeConfig.axLockTimeout(environment: ["GEMINI_TASK_ACP_AX_LOCK_TIMEOUT": "12.5"]), 12.5)
        XCTAssertEqual(RuntimeConfig.axLockTimeout(environment: ["GEMINI_TASK_ACP_AX_LOCK_TIMEOUT": "0"]), 30.0)
        XCTAssertEqual(RuntimeConfig.axLockTimeout(environment: ["GEMINI_TASK_ACP_AX_LOCK_TIMEOUT": "-5"]), 30.0)
        XCTAssertEqual(RuntimeConfig.axLockTimeout(environment: ["GEMINI_TASK_ACP_AX_LOCK_TIMEOUT": "abc"]), 30.0)
        XCTAssertEqual(RuntimeConfig.axLockTimeout(environment: ["GEMINI_TASK_ACP_AX_LOCK_TIMEOUT": "nan"]), 30.0)
        XCTAssertEqual(RuntimeConfig.axLockTimeout(environment: ["GEMINI_TASK_ACP_AX_LOCK_TIMEOUT": "inf"]), 30.0)
    }

    private func testDisplayWakeCoordinatorAutoWakeOptOut() {
        var wakeCalls = 0
        var waitCalls = 0
        let outcome = DisplayWakeCoordinator.ensureDisplayReady(
            isLocked: { false },
            isAsleep: { true },
            autoWakeEnabled: false,
            wake: { wakeCalls += 1 },
            waitUntilAwake: { waitCalls += 1; return true }
        )
        XCTAssertEqual(outcome, .stillAsleep)
        XCTAssertEqual(wakeCalls, 0, "wake() must be skipped when autoWakeEnabled is false")
        XCTAssertEqual(waitCalls, 0, "waitUntilAwake() must be skipped when autoWakeEnabled is false")
    }

    private func testAXLockErrorLocalization() {
        let timeoutEn = L10n.Errors.renderKind(.axLockTimeout(seconds: 30), locale: .en)
        let timeoutZh = L10n.Errors.renderKind(.axLockTimeout(seconds: 30), locale: .zhHans)
        XCTAssertTrue(timeoutEn.contains("30s"), "Expected EN timeout message to include 30s, got '\(timeoutEn)'")
        XCTAssertTrue(timeoutZh.contains("30"), "Expected ZH timeout message to include 30, got '\(timeoutZh)'")
        XCTAssertTrue(timeoutZh.contains("超时"), "Expected ZH timeout message to include 超时, got '\(timeoutZh)'")

        let cancelEn = L10n.Errors.renderKind(.axLockCancelled, locale: .en)
        let cancelZh = L10n.Errors.renderKind(.axLockCancelled, locale: .zhHans)
        XCTAssertTrue(cancelEn.lowercased().contains("cancelled"), "Expected EN cancel message, got '\(cancelEn)'")
        XCTAssertTrue(cancelZh.contains("取消"), "Expected ZH cancel message, got '\(cancelZh)'")
    }

    private func testTurnSubmissionCoordinatorHandlesAXLockCancelled() throws {
        final class CancelSubmitDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.01
            var receivedShouldCancel = false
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
                receivedShouldCancel = shouldCancel != nil
                throw DriverError(
                    message: L10n.Errors.renderKind(.axLockCancelled, locale: .en),
                    kind: .axLockCancelled
                )
            }
            func observation(chatUUID: String) -> TurnObservation {
                TurnObservation(markdown: "", stopVisible: false, byteSize: 0)
            }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
                .success
            }
            func stopConversation(chatUUID: String) -> Bool { true }
        }
        final class NoopHost: TurnExecutionHost {
            func currentAdapter() -> ClientAdapter { GenericClientAdapter() }
            func beginTurnLifecycle(sessionId: String) {}
            func recordTurnChatUUID(sessionId: String, chatUUID: String) {}
            func completeTurnLifecycle(sessionId: String) -> (shouldRelease: Bool, trackedChatUUID: String) { (false, "") }
        }

        let dir = try makeTempDir("ax-lock-coord")
        defer { try? FileManager.default.removeItem(at: dir) }

        let driver = CancelSubmitDriver()
        let sessions = SessionStore(directory: dir, environment: [:])
        let turnLog = TurnLog()
        let coordinator = TurnSubmissionCoordinator(
            driver: driver,
            sessions: sessions,
            turnLog: turnLog,
            recorder: TurnTraceRecorder(turnLog: turnLog)
        )
        let now = Date().timeIntervalSince1970
        let record = SessionRecord(
            sessionId: "sess-cancel",
            chatUUID: "",
            cwd: "/tmp",
            mountDir: nil,
            model: "Pro",
            title: "",
            createdAt: now,
            updatedAt: now,
            turnCount: 0
        )
        sessions.upsert(record)
        let result = coordinator.submit(
            host: NoopHost(),
            record: record,
            text: "hello",
            control: TurnControl(),
            adapter: GenericClientAdapter(),
            attachments: [],
            unhandledPromptBlocks: [],
            environment: [:]
        )
        XCTAssertTrue(driver.receivedShouldCancel, "TurnSubmissionCoordinator must pass shouldCancel to driver.submit")
        if case .finished(let outcome) = result {
            XCTAssertEqual(outcome.stopReason, "cancelled")
            XCTAssertNil(outcome.failure)
        } else {
            XCTAssertTrue(false, "Expected .finished(.stop(\"cancelled\")), got submitted")
        }
    }

    private func stateDirectory(for dir: URL) -> URL {
        dir.appendingPathComponent("state", isDirectory: true)
    }

    private func testSessionTurnLeaseAcquireReleaseAndSweep() throws {
        let root = try makeTempDir("session-lease")
        defer { try? FileManager.default.removeItem(at: root) }
        let state = stateDirectory(for: root)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)

        let longID = String(repeating: "a", count: 300)
        let pathLike = "/tmp/../../etc/passwd"
        let nfc = "caf\u{00E9}"
        let nfd = "cafe\u{0301}"
        XCTAssertEqual(SessionTurnLease.lockFileName(for: nfc), SessionTurnLease.lockFileName(for: nfd))
        XCTAssertNotEqual(SessionTurnLease.lockFileName(for: "ABC"), SessionTurnLease.lockFileName(for: "abc"))

        for sessionId in [longID, pathLike, nfc] {
            switch SessionTurnLease.tryAcquire(directory: state, sessionId: sessionId) {
            case .acquired(let lease):
                let fd = lease.fileDescriptor
                XCTAssertTrue(fd >= 0)
                let flags = fcntl(fd, F_GETFD)
                XCTAssertNotEqual(flags, -1)
                XCTAssertEqual(flags & FD_CLOEXEC, FD_CLOEXEC)
                var st = stat()
                XCTAssertEqual(fstat(fd, &st), 0)
                XCTAssertEqual(st.st_mode & 0o777, 0o600)
                let leaseDir = state.appendingPathComponent(SessionTurnLease.leasesDirectoryName)
                var dst = stat()
                XCTAssertEqual(lstat(leaseDir.path, &dst), 0)
                XCTAssertEqual(dst.st_mode & 0o7777, 0o700)
                XCTAssertEqual(st.st_mode & 0o7777, 0o600)
                lease.release()
                lease.release()
            default:
                XCTFail("expected acquire for \(sessionId)")
            }
        }

        let wideDir = root.appendingPathComponent("wide-parent/leaf")
        try FileManager.default.createDirectory(at: wideDir, withIntermediateDirectories: true)
        let parentDir = wideDir.deletingLastPathComponent()
        XCTAssertEqual(chmod(parentDir.path, 0o755), 0)
        XCTAssertEqual(chmod(wideDir.path, 0o755), 0)
        if let fd = BridgeLogStore.openSecureDirectoryFD(wideDir.path, enforceLeafMode0700: true) {
            close(fd)
        } else {
            XCTFail("expected openSecureDirectoryFD to tighten wide leaf directory")
        }
        var leafStat = stat()
        XCTAssertEqual(lstat(wideDir.path, &leafStat), 0)
        XCTAssertEqual(leafStat.st_mode & 0o7777, 0o700)
        var parentStat = stat()
        XCTAssertEqual(lstat(parentDir.path, &parentStat), 0)
        XCTAssertEqual(parentStat.st_mode & 0o7777, 0o755)
        if chflags(wideDir.path, UInt32(UF_IMMUTABLE)) == 0 {
            defer { _ = chflags(wideDir.path, 0) }
            XCTAssertNil(BridgeLogStore.openSecureDirectoryFD(wideDir.path, enforceLeafMode0700: true))
        }

        let staleName = SessionTurnLease.lockFileName(for: "sweep-me")
        let stalePath = state
            .appendingPathComponent(SessionTurnLease.leasesDirectoryName)
            .appendingPathComponent(staleName)
        try FileManager.default.createDirectory(
            at: stalePath.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let orphanFD = open(stalePath.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        XCTAssertTrue(orphanFD >= 0)
        close(orphanFD)
        SessionTurnLease.sweepStale(directory: state)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stalePath.path))

        switch SessionTurnLease.tryAcquire(directory: state, sessionId: "holder") {
        case .acquired(let holder):
            switch SessionTurnLease.tryAcquire(directory: state, sessionId: "holder") {
            case .busy:
                holder.release()
            default:
                holder.release()
                XCTFail("expected busy while session lease is already held")
            }
        default:
            XCTFail("expected local holder")
        }
    }

    private func testSessionTurnLeaseRejectsUnsafePaths() throws {
        let root = try makeTempDir("session-lease-unsafe")
        defer { try? FileManager.default.removeItem(at: root) }
        let state = stateDirectory(for: root)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        let leaseDir = state.appendingPathComponent(SessionTurnLease.leasesDirectoryName)
        try FileManager.default.createDirectory(at: leaseDir, withIntermediateDirectories: true)
        let name = SessionTurnLease.lockFileName(for: "unsafe")

        try FileManager.default.createSymbolicLink(
            at: leaseDir.appendingPathComponent(name),
            withDestinationURL: leaseDir.appendingPathComponent("target")
        )
        switch SessionTurnLease.tryAcquire(directory: state, sessionId: "unsafe") {
        case .failed:
            break
        default:
            XCTFail("symlink lock file must be rejected")
        }

        let fifoPath = leaseDir.appendingPathComponent(SessionTurnLease.lockFileName(for: "fifo"))
        try? FileManager.default.removeItem(at: fifoPath)
        XCTAssertEqual(mkfifo(fifoPath.path, 0o600), 0)
        switch SessionTurnLease.tryAcquire(directory: state, sessionId: "fifo") {
        case .failed:
            break
        default:
            XCTFail("fifo lock file must be rejected")
        }
    }

    private func testSessionTurnLeaseStaleInodeRejected() throws {
        let root = try makeTempDir("session-lease-inode")
        defer { try? FileManager.default.removeItem(at: root) }
        let state = stateDirectory(for: root)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        let leaseDir = state.appendingPathComponent(SessionTurnLease.leasesDirectoryName)
        try FileManager.default.createDirectory(at: leaseDir, withIntermediateDirectories: true)
        let name = SessionTurnLease.lockFileName(for: "race")
        let path = leaseDir.appendingPathComponent(name)

        let oldFD = open(path.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        XCTAssertTrue(oldFD >= 0)
        while flock(oldFD, LOCK_EX | LOCK_NB) != 0 {
            if errno == EINTR { continue }
            XCTFail("failed to lock old fd")
            return
        }
        try FileManager.default.removeItem(at: path)
        let newFD = open(path.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        XCTAssertTrue(newFD >= 0)
        defer { close(newFD) }

        let leaseDirFD = dirfdForLeaseDir(leaseDir)
        defer { close(leaseDirFD) }
        XCTAssertNil(SessionTurnLease.matchingIdentity(fd: oldFD, dirfd: leaseDirFD, name: name))

        switch SessionTurnLease.tryAcquire(directory: state, sessionId: "race") {
        case .acquired(let lease):
            lease.release()
        case .busy:
            break
        default:
            XCTFail("expected acquire of new inode or busy with stale holder")
        }
        flock(oldFD, LOCK_UN)
        close(oldFD)
    }

    private func dirfdForLeaseDir(_ leaseDir: URL) -> Int32 {
        let fd = open(leaseDir.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY)
        XCTAssertTrue(fd >= 0)
        return fd
    }

    private func testCancelDuringFirstSendStopsDespitePersistenceFailure() throws {
        let root = try makeTempDir("cancel-submit-stop")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(directory: root, environment: [:])
        let now = Date().timeIntervalSince1970
        XCTAssertEqual(
            store.upsert(SessionRecord(
                sessionId: "sess_cancel_send",
                chatUUID: "",
                cwd: "/tmp/work",
                model: "Neon",
                title: "",
                createdAt: now,
                updatedAt: now,
                turnCount: 0
            )),
            .written
        )
        let control = TurnControl()
        let driver = CancelBeforeReturnUUIDDriver(control: control, storeDir: root)
        let turnLog = TurnLog()
        let coordinator = TurnSubmissionCoordinator(
            driver: driver,
            sessions: store,
            turnLog: turnLog,
            recorder: TurnTraceRecorder(turnLog: turnLog)
        )
        let record = store.get("sess_cancel_send")!
        let result = coordinator.submit(
            host: NoopHostForFresh(),
            record: record,
            text: "hello",
            control: control,
            adapter: GenericClientAdapter(),
            attachments: [],
            unhandledPromptBlocks: [],
            environment: [:]
        )
        if case .finished(let outcome) = result {
            XCTAssertEqual(outcome.errorData?["code"] as? String, "PERSISTENCE_FAILED")
            XCTAssertEqual(outcome.errorData?["maybeSent"] as? Bool, true)
        } else {
            XCTFail("expected persistence failure after cancelled submit, got \(result)")
        }
        XCTAssertEqual(driver.submitCount, 1)
        XCTAssertEqual(driver.stopTargets, ["chat-cancel-submit-u"])
    }

    private func testSessionStoreGetFreshAndCoordinatorFreshRead() throws {
        let dir = try makeTempDir("session-fresh-read")
        defer { try? FileManager.default.removeItem(at: dir) }
        let storeA = SessionStore(directory: dir, environment: [:])
        let now = Date().timeIntervalSince1970
        var record = SessionRecord(
            sessionId: "fresh-bind",
            chatUUID: "",
            cwd: "/tmp",
            mountDir: nil,
            model: "Pro",
            title: "",
            createdAt: now,
            updatedAt: now,
            turnCount: 0
        )
        storeA.upsert(record)

        let storeB = SessionStore(directory: dir, environment: [:])
        record.chatUUID = "bound-uuid-from-b"
        storeB.upsert(record)

        var stale = record
        stale.chatUUID = ""
        XCTAssertEqual(stale.chatUUID, "")

        let driver = CancelSubmitDriverForFresh()
        let turnLog = TurnLog()
        let coordinator = TurnSubmissionCoordinator(
            driver: driver,
            sessions: storeA,
            turnLog: turnLog,
            recorder: TurnTraceRecorder(turnLog: turnLog)
        )
        let result = coordinator.submit(
            host: NoopHostForFresh(),
            record: stale,
            text: "hello",
            control: TurnControl(),
            adapter: GenericClientAdapter(),
            attachments: [],
            unhandledPromptBlocks: [],
            environment: [:]
        )
        if case .submitted(let submitted) = result {
            XCTAssertEqual(submitted.chatUUID, driver.submittedExistingUUID)
        } else {
            XCTFail("expected submitted turn using fresh store binding")
        }

        let corrupt = dir.appendingPathComponent("sessions.json")
        try Data("not-json".utf8).write(to: corrupt)
        let storeC = SessionStore(directory: dir, environment: [:])
        do {
            _ = try storeC.getFresh("fresh-bind")
            XCTFail("expected unreadable store")
        } catch SessionStoreReadError.unreadable {
            XCTAssertTrue(true)
        }
    }
}

private final class CancelBeforeReturnUUIDDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.01
    let control: TurnControl
    let storeDir: URL
    var submitCount = 0
    var stopTargets: [String] = []
    init(control: TurnControl, storeDir: URL) {
        self.control = control
        self.storeDir = storeDir
    }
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
        control.cancel()
        let sessionsURL = storeDir.appendingPathComponent("sessions.json")
        try? FileManager.default.removeItem(at: sessionsURL)
        try? FileManager.default.createDirectory(at: sessionsURL, withIntermediateDirectories: true)
        return "chat-cancel-submit-u"
    }
    func observation(chatUUID: String) -> TurnObservation {
        TurnObservation(markdown: "", stopVisible: false, byteSize: 0)
    }
    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
        .success
    }
    func stopConversation(chatUUID: String) -> Bool {
        stopTargets.append(chatUUID)
        return true
    }
}

private final class CancelSubmitDriverForFresh: AgentDriver {
    let pollInterval: TimeInterval = 0.01
    var submittedExistingUUID = ""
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
        submittedExistingUUID = existingChatUUID
        return existingChatUUID.isEmpty ? "new-chat" : existingChatUUID
    }
    func observation(chatUUID: String) -> TurnObservation {
        TurnObservation(markdown: "", stopVisible: false, byteSize: 0)
    }
    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
        .success
    }
    func stopConversation(chatUUID: String) -> Bool { true }
}

private final class NoopHostForFresh: TurnExecutionHost {
    func currentAdapter() -> ClientAdapter { GenericClientAdapter() }
    func beginTurnLifecycle(sessionId: String) {}
    func recordTurnChatUUID(sessionId: String, chatUUID: String) {}
    func completeTurnLifecycle(sessionId: String) -> (shouldRelease: Bool, trackedChatUUID: String) { (false, "") }
}

extension AXProcessLockTests {
    private final class StubKeystoreForResolveLock: KeyProviding {
        func key(keyID: UInt32, version: UInt32, allowReload: Bool) throws -> SymmetricKey {
            throw KeystoreError.missingKeyVersion(version)
        }
        func status() -> KeystoreStatus {
            KeystoreStatus(state: "unloaded", loadedVersions: [], failureReason: nil)
        }
        func probeLoad(allowInteraction: Bool) -> Result<[UInt32], KeystoreError> {
            .success([])
        }
    }

    private final class SpyResolveLockDriver: AgentDriver {
        let pollInterval: TimeInterval = 0.01
        var calls = 0
        var receivedShouldCancel: (() -> Bool)?
        var receivedLockTimeout: TimeInterval?
        var shouldCancelDuringCall: Bool?
        var onResolve: (() -> ToolCardResolveResult)?
        var stubObservation: TurnObservation?

        func health() -> EnvironmentReport { EnvironmentReport() }
        func currentModelName() -> String? { nil }
        func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
            throw DriverError(message: "unexpected")
        }
        func observation(chatUUID: String) -> TurnObservation {
            stubObservation ?? TurnObservation(markdown: "", stopVisible: false, byteSize: 0)
        }
        func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
            XCTAssertTrue(false, "Expected 5-arg resolveToolCard with shouldCancel and lockTimeout to be dispatched")
            return .failure("wrong-overload")
        }
        func resolveToolCard(
            chatUUID: String?,
            allow: Bool,
            expected: ApprovalRequest?,
            shouldCancel: (() -> Bool)?,
            lockTimeout: TimeInterval?
        ) -> ToolCardResolveResult {
            calls += 1
            receivedShouldCancel = shouldCancel
            receivedLockTimeout = lockTimeout
            let result = onResolve?() ?? .failure("ax-lock-cancelled")
            shouldCancelDuringCall = shouldCancel?()
            return result
        }
        func stopConversation(chatUUID: String) -> Bool { true }
    }

    private final class AllowOnceTransportForResolveLock: AcpTransport {
        var outputClosed: Bool { false }
        func readMessage() -> [String: Any]? { nil }
        func deliverIfResponse(_ message: [String: Any]) -> Bool { false }
        @discardableResult func respond(id: Any, result: Any) -> FrameWriteResult { .complete }
        @discardableResult func respondError(id: Any, code: Int, message: String) -> FrameWriteResult { .complete }
        @discardableResult func notify(method: String, params: [String: Any]) -> FrameWriteResult { .complete }
        func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval) -> [String: Any]? {
            guard method == "session/request_permission" else { return nil }
            return ["result": ["outcome": ["outcome": "selected", "optionId": "allow-once"]]]
        }

        @discardableResult func respondError(id: Any, code: Int, message: String, data: [String: Any]?) -> FrameWriteResult { respondError(id: id, code: code, message: message) }

        func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval, control: TurnControl?, onWritten: (() -> Void)?) -> [String: Any]? { onWritten?(); return sendReverseRequest(method: method, params: params, timeout: timeout) }
}

    private func testP04WithAXLockCancelsWhileWaitingOnDriverQueueSync() throws {
        let dir = try makeTempDir("ax-lock-queue-sync-cancel")
        defer { try? FileManager.default.removeItem(at: dir) }

        let lock = AXProcessLock(directory: dir)
        let driver = LiveGeminiAXDriver(axProcessLock: lock)
        let holderStarted = DispatchSemaphore(value: 0)
        let releaseHolder = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            do {
                try driver.withAXLock(op: "holder", timeout: 2.0) {
                    holderStarted.signal()
                    _ = releaseHolder.wait(timeout: .now() + 2.0)
                    usleep(20_000)
                }
            } catch {
                XCTFail("holder withAXLock failed: \(error)")
            }
        }
        XCTAssertEqual(holderStarted.wait(timeout: .now() + 2.0), .success)

        let cancelLock = NSLock()
        var cancelled = false
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
            cancelLock.lock()
            cancelled = true
            cancelLock.unlock()
            releaseHolder.signal()
        }

        var bodyRan = false
        do {
            try driver.withAXLock(op: "waiter", timeout: 2.0, shouldCancel: {
                cancelLock.lock()
                defer { cancelLock.unlock() }
                return cancelled
            }) {
                bodyRan = true
            }
            XCTFail("expected ax-lock-cancelled throw")
        } catch let error as DriverError {
            XCTAssertEqual(error.kind, .axLockCancelled)
        }
        XCTAssertFalse(bodyRan)

        var tryBodyRan = false
        let tryResult = driver.tryWithAXLock(op: "try_waiter", timeout: 2.0, shouldCancel: {
            cancelLock.lock()
            defer { cancelLock.unlock() }
            return cancelled
        }) {
            tryBodyRan = true
            return 1
        }
        XCTAssertNil(tryResult)
        XCTAssertFalse(tryBodyRan)
    }

    private func testResolveToolCardCancelsDuringAXLockContention() throws {
        let dir = try makeTempDir("ax-lock-resolve-cancel")
        defer { try? FileManager.default.removeItem(at: dir) }

        let lock = AXProcessLock(directory: dir)
        let driver: AgentDriver = LiveGeminiAXDriver(
            keystore: StubKeystoreForResolveLock(),
            chatStore: PersistentChatStore(),
            axProcessLock: lock
        )
        let holder = try spawnFlockHolder(lockURL: lock.lockURL, holdSeconds: 3.0)
        defer {
            if holder.isRunning { holder.terminate() }
            holder.waitUntilExit()
        }

        let flagLock = NSLock()
        var cancelled = false
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.08) {
            flagLock.lock()
            cancelled = true
            flagLock.unlock()
        }

        let started = CFAbsoluteTimeGetCurrent()
        let result = driver.resolveToolCard(
            chatUUID: "chat-test",
            allow: true,
            expected: nil,
            shouldCancel: {
                flagLock.lock()
                defer { flagLock.unlock() }
                return cancelled
            },
            lockTimeout: 3.0
        )
        let elapsed = CFAbsoluteTimeGetCurrent() - started
        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.reason, "ax-lock-cancelled")
        XCTAssertTrue(elapsed < 1.5, "Expected resolveToolCard to cancel promptly, elapsed=\(elapsed)s")
    }

    private func testResolveToolCardRespectsLockTimeoutCap() throws {
        let dir = try makeTempDir("ax-lock-resolve-timeout")
        defer { try? FileManager.default.removeItem(at: dir) }

        let lock = AXProcessLock(directory: dir)
        let driver: AgentDriver = LiveGeminiAXDriver(
            keystore: StubKeystoreForResolveLock(),
            chatStore: PersistentChatStore(),
            axProcessLock: lock
        )
        let holder = try spawnFlockHolder(lockURL: lock.lockURL, holdSeconds: 3.0)
        defer {
            if holder.isRunning { holder.terminate() }
            holder.waitUntilExit()
        }

        let started = CFAbsoluteTimeGetCurrent()
        let result = driver.resolveToolCard(
            chatUUID: "chat-test",
            allow: true,
            expected: nil,
            shouldCancel: nil,
            lockTimeout: 0.08
        )
        let elapsed = CFAbsoluteTimeGetCurrent() - started
        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.reason, "ax-lock-timeout")
        XCTAssertTrue(elapsed < 1.5, "Expected resolveToolCard to honor short lockTimeout, elapsed=\(elapsed)s")
    }

    private func testTurnPermissionFlowPassesCancelAndDeadlineToResolveToolCard() throws {
        let approval = ApprovalRequest(
            kind: "tool",
            title: "Run Tool",
            target: "Tool",
            identity: "db-action-card:f13:lock-cancel",
            stableIdentity: "db-action-card:f13:lock-cancel",
            allowLabel: "Allow",
            denyLabel: "Deny"
        )
        let sample = TurnObservation(
            markdown: "",
            stopVisible: true,
            byteSize: 0,
            approval: approval,
            replyFromDB: true,
            origin: .assistant
        )

        // Case 1: active deadline is clamped and forwarded; cancel mid-call finishes as client cancel.
        let spyCancel = SpyResolveLockDriver()
        spyCancel.stubObservation = sample
        let control = TurnControl()
        spyCancel.onResolve = {
            control.cancel()
            return .failure("ax-lock-cancelled")
        }
        let log = TurnLog()
        let flowCancel = TurnPermissionFlow(
            driver: spyCancel,
            transport: AllowOnceTransportForResolveLock(),
            turnLog: log,
            recorder: TurnTraceRecorder(turnLog: log)
        )
        var permissionsCancel = PermissionGate()
        var approvalClickCancel = ApprovalClickCoordinator(policy: .instant)
        let cancelDeadline = Date().addingTimeInterval(0.5)
        var clientCancelFinished = false
        let step1 = flowCancel.handleApprovalPoll(
            approval: approval,
            sample: sample,
            sessionId: "s",
            chatUUID: "c",
            turnId: "t",
            obsSeq: 1,
            turnDeadline: cancelDeadline,
            trace: TurnTrace(logDir: NSTemporaryDirectory(), env: [:]),
            control: control,
            permissions: &permissionsCancel,
            approvalClick: &approvalClickCancel,
            convergenceTimeout: 12,
            allowConvergenceTimeout: 45,
            fastSettleCalmPeriod: 0,
            finishClientCancel: {
                clientCancelFinished = true
                return .stop("cancelled")
            },
            finishPermissionCancel: { .stop("cancelled") },
            failPermissionClick: { .failure($0) },
            finishConvergenceTimeout: { _ in .stop("end_turn") }
        )
        XCTAssertEqual(spyCancel.calls, 1)
        XCTAssertTrue(spyCancel.receivedShouldCancel != nil, "Expected shouldCancel closure to be forwarded")
        XCTAssertTrue(spyCancel.shouldCancelDuringCall == true, "Expected shouldCancel to reflect TurnControl.cancel()")
        if let forwarded = spyCancel.receivedLockTimeout {
            XCTAssertTrue(forwarded > 0 && forwarded <= 0.55, "Expected clamped lockTimeout <= 0.55s, got \(forwarded)")
        } else {
            XCTAssertTrue(false, "Expected non-nil lockTimeout when turnDeadline is set")
        }
        XCTAssertTrue(clientCancelFinished)
        if case .finish(let outcome) = step1 {
            XCTAssertEqual(outcome.stopReason, "cancelled")
        } else {
            XCTAssertTrue(false, "Expected .finish(cancelled)")
        }

        // Case 2: deadline expiring during resolve returns continueLoop(skipDriverPollWait: true) without failing turn.
        let spyDeadline = SpyResolveLockDriver()
        spyDeadline.stubObservation = sample
        let deadlineBox = Date().addingTimeInterval(0.08)
        spyDeadline.onResolve = {
            Thread.sleep(forTimeInterval: 0.12)
            return .failure("ax-lock-cancelled")
        }
        let flowDeadline = TurnPermissionFlow(
            driver: spyDeadline,
            transport: AllowOnceTransportForResolveLock(),
            turnLog: log,
            recorder: TurnTraceRecorder(turnLog: log)
        )
        var permissionsDeadline = PermissionGate()
        var approvalClickDeadline = ApprovalClickCoordinator(policy: .instant)
        var failedPermissionClick = false
        let step2 = flowDeadline.handleApprovalPoll(
            approval: approval,
            sample: sample,
            sessionId: "s",
            chatUUID: "c",
            turnId: "t",
            obsSeq: 1,
            turnDeadline: deadlineBox,
            trace: TurnTrace(logDir: NSTemporaryDirectory(), env: [:]),
            control: TurnControl(),
            permissions: &permissionsDeadline,
            approvalClick: &approvalClickDeadline,
            convergenceTimeout: 12,
            allowConvergenceTimeout: 45,
            fastSettleCalmPeriod: 0,
            finishClientCancel: { .stop("cancelled") },
            finishPermissionCancel: { .stop("cancelled") },
            failPermissionClick: {
                failedPermissionClick = true
                return .failure($0)
            },
            finishConvergenceTimeout: { _ in .stop("end_turn") }
        )
        XCTAssertEqual(spyDeadline.calls, 1)
        XCTAssertFalse(failedPermissionClick, "Expired turnDeadline must not fail via permission-click")
        if case .continueLoop(let skipWait) = step2 {
            XCTAssertTrue(skipWait, "Expected skipDriverPollWait=true so TurnExecutor handles deadline immediately")
        } else {
            XCTAssertTrue(false, "Expected .continueLoop(skipDriverPollWait: true)")
        }
    }

    private func testTicketQueuePriorityAndFCFSOrdering() throws {
        let dir = try makeTempDir("ax-lock-ticket-order")
        defer { try? FileManager.default.removeItem(at: dir) }

        let lock = AXProcessLock(directory: dir)
        let queueDir = lock.queueURL
        try FileManager.default.createDirectory(at: queueDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        // Use a live child process PID (not our own) as an earlier waiter.
        let waiterProc = Process()
        waiterProc.executableURL = URL(fileURLWithPath: "/bin/sleep")
        waiterProc.arguments = ["30"]
        try waiterProc.run()
        defer {
            if waiterProc.isRunning { waiterProc.terminate() }
            waiterProc.waitUntilExit()
        }

        let nowNs = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
        let earlierNs = nowNs > 1_000_000_000 ? nowNs - 1_000_000_000 : 0
        let lowTicket = queueDir.appendingPathComponent(
            String(format: "%d_%019llu_%d_%06llu.ticket", AXLockPriority.low.rawValue, earlierNs, waiterProc.processIdentifier, 1)
        )
        try "pid=\(waiterProc.processIdentifier) op=deleteConversation\n".write(to: lowTicket, atomically: true, encoding: .utf8)
        XCTAssertFalse(lock.hasPendingHighPriorityTicket())

        // Same low priority created later must wait behind the earlier live low ticket (FCFS).
        let lowResult = lock.acquire(op: "delete_later", timeout: 0.2, priority: .low)
        switch lowResult {
        case .timedOut:
            break
        default:
            XCTAssertTrue(false, "Expected later low-priority waiter to queue behind earlier live low ticket, got \(lowResult)")
        }

        // High priority must jump ahead of the waiting low-priority ticket immediately.
        let highResult = lock.acquire(op: "submit_urgent", timeout: 0.5, priority: .high)
        switch highResult {
        case .acquired(let token, _):
            token.release()
        default:
            XCTAssertTrue(false, "Expected high-priority waiter to jump ahead of low-priority ticket, got \(highResult)")
        }

        // Verify hasPendingHighPriorityTicket() ignores self-PID high tickets and does not reap files.
        let selfHigh = queueDir.appendingPathComponent(
            String(format: "%d_%019llu_%d_%06llu.ticket", AXLockPriority.high.rawValue, nowNs, getpid(), 99)
        )
        try "pid=\(getpid()) op=self_high\n".write(to: selfHigh, atomically: true, encoding: .utf8)
        let deadTicket = queueDir.appendingPathComponent(
            String(format: "%d_%019llu_%d_%06llu.ticket", AXLockPriority.high.rawValue, nowNs, 999_999, 98)
        )
        try "pid=999999 op=dead\n".write(to: deadTicket, atomically: true, encoding: .utf8)
        XCTAssertFalse(lock.hasPendingHighPriorityTicket(), "read-only probe must ignore self-PID and dead tickets")
        XCTAssertTrue(FileManager.default.fileExists(atPath: deadTicket.path), "read-only probe must not unlink dead tickets")
        try? FileManager.default.removeItem(at: selfHigh)
        try? FileManager.default.removeItem(at: deadTicket)

        // Existing external low ticket must still be intact; our own tickets must be cleaned up.
        let remaining = (try? FileManager.default.contentsOfDirectory(atPath: queueDir.path)) ?? []
        XCTAssertEqual(remaining, [lowTicket.lastPathComponent], "Expected only external low ticket to remain, got \(remaining)")

        // Now verify FCFS within high priority: an earlier live high ticket blocks a later high ticket.
        let earlierHigh = queueDir.appendingPathComponent(
            String(format: "%d_%019llu_%d_%06llu.ticket", AXLockPriority.high.rawValue, earlierNs, waiterProc.processIdentifier, 2)
        )
        try "pid=\(waiterProc.processIdentifier) op=submit_first\n".write(to: earlierHigh, atomically: true, encoding: .utf8)
        XCTAssertTrue(lock.hasPendingHighPriorityTicket())
        let highSecond = lock.acquire(op: "submit_second", timeout: 0.2, priority: .high)
        switch highSecond {
        case .timedOut:
            break
        default:
            XCTAssertTrue(false, "Expected later high-priority waiter to wait behind earlier high ticket (FCFS), got \(highSecond)")
        }
    }

    private func testTicketQueueReapsDeadPIDAndCleansUpTickets() throws {
        let dir = try makeTempDir("ax-lock-ticket-reap")
        defer { try? FileManager.default.removeItem(at: dir) }

        let lock = AXProcessLock(directory: dir)
        let queueDir = lock.queueURL
        try FileManager.default.createDirectory(at: queueDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        // Obtain a guaranteed-dead PID by spawning and waiting on /usr/bin/true.
        let deadProc = Process()
        deadProc.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try deadProc.run()
        deadProc.waitUntilExit()
        let deadPID = deadProc.processIdentifier

        // No 0.5s grace delay needed: a freshly written dead-PID ticket is reaped immediately.
        let nowNs = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
        let staleTicket = queueDir.appendingPathComponent(
            String(format: "%d_%019llu_%d_%06llu.ticket", AXLockPriority.high.rawValue, nowNs, deadPID, 1)
        )
        try "pid=\(deadPID) op=submit_crashed\n".write(to: staleTicket, atomically: true, encoding: .utf8)

        // Foreign-UID PID (root pid=1) or recycled PID (ticket mtime older than process start) must be rejected.
        XCTAssertFalse(AXProcessLock.isValidLiveWaiterPID(1, ticketMtime: Date().timeIntervalSince1970))
        XCTAssertFalse(AXProcessLock.isValidLiveWaiterPID(getpid(), ticketMtime: Date().timeIntervalSince1970 - 86_400 * 365))

        // Orphan temp ticket from dead PID must also be reaped.
        let orphanTmp = queueDir.appendingPathComponent(".0_\(nowNs)_\(deadPID)_000001.ticket.\(deadPID).tmp")
        try "partial".write(to: orphanTmp, atomically: true, encoding: .utf8)

        // Max-age safety ceiling reaps even a live waiter whose ticket is stale.
        let liveWaiter = Process()
        liveWaiter.executableURL = URL(fileURLWithPath: "/bin/sleep")
        liveWaiter.arguments = ["30"]
        try liveWaiter.run()
        defer {
            if liveWaiter.isRunning { liveWaiter.terminate() }
            liveWaiter.waitUntilExit()
        }
        // Verify monotonic TTL ceiling reaps even a live waiter (and a stray non-active own-PID ticket)
        // with a fresh mtime (falls back to wall-clock aging only if the host booted <180s ago).
        let ttlNs = UInt64((AXProcessLock.maxTicketAgeSeconds + 10) * 1_000_000_000)
        let canTestMonotonicTTL = nowNs > ttlNs
        let expiredMonotonicNs = canTestMonotonicTTL ? nowNs - ttlNs : 0
        let expiredTicket = queueDir.appendingPathComponent(
            String(format: "%d_%019llu_%d_%06llu.ticket", AXLockPriority.high.rawValue, expiredMonotonicNs, liveWaiter.processIdentifier, 2)
        )
        try "pid=\(liveWaiter.processIdentifier) op=expired\n".write(to: expiredTicket, atomically: true, encoding: .utf8)
        let strayOwnTicket = queueDir.appendingPathComponent(
            String(format: "%d_%019llu_%d_%06llu.ticket", AXLockPriority.high.rawValue, expiredMonotonicNs, getpid(), 3)
        )
        try "pid=\(getpid()) op=stray_own\n".write(to: strayOwnTicket, atomically: true, encoding: .utf8)
        if !canTestMonotonicTTL {
            let aged = Date(timeIntervalSinceNow: -(AXProcessLock.maxTicketAgeSeconds + 10))
            try FileManager.default.setAttributes([.modificationDate: aged], ofItemAtPath: expiredTicket.path)
            try FileManager.default.setAttributes([.modificationDate: aged], ofItemAtPath: strayOwnTicket.path)
        }

        let acquired = lock.acquire(op: "delete_after_crash", timeout: 0.5, priority: .low)
        switch acquired {
        case .acquired(let token, _):
            token.release()
        default:
            XCTAssertTrue(false, "Expected stale dead/expired/tmp/own tickets to be reaped, got \(acquired)")
        }

        let remaining = (try? FileManager.default.contentsOfDirectory(atPath: queueDir.path)) ?? []
        XCTAssertTrue(remaining.isEmpty, "Expected queue dir empty after reap and acquire, got \(remaining)")

        // In-flight high-priority .tmp ticket from a live waiter must block a slow-path .low acquire.
        let inFlightHighTmp = queueDir.appendingPathComponent(
            String(format: ".%d_%019llu_%d_%06llu.ticket.%d.tmp", AXLockPriority.high.rawValue, nowNs, liveWaiter.processIdentifier, 4, liveWaiter.processIdentifier)
        )
        try "pid=\(liveWaiter.processIdentifier) op=inflight_high\n".write(to: inFlightHighTmp, atomically: true, encoding: .utf8)
        let blockedLow = lock.acquire(op: "low_vs_inflight_tmp", timeout: 0.15, priority: .low)
        try? FileManager.default.removeItem(at: inFlightHighTmp)
        switch blockedLow {
        case .timedOut:
            break
        default:
            XCTFail("Expected .low waiter to wait behind live .high .tmp ticket, got \(blockedLow)")
        }

        // Verify mid-contention cancel (after ticket creation on disk) leaves no stray ticket behind.
        let holder = try spawnFlockHolder(lockURL: lock.lockURL, holdSeconds: 2.0)
        defer {
            if holder.isRunning { holder.terminate() }
            holder.waitUntilExit()
        }
        let cancelFlag = NSLock()
        var shouldStop = false
        var sawTicketOnDisk = false
        let cancelingLock = AXProcessLock(directory: dir, onContention: {
            let entries = (try? FileManager.default.contentsOfDirectory(atPath: queueDir.path)) ?? []
            cancelFlag.lock()
            sawTicketOnDisk = entries.contains(where: { $0.hasSuffix(".ticket") })
            shouldStop = true
            cancelFlag.unlock()
        })
        let cancelled = cancelingLock.acquire(op: "cancel_cleanup", timeout: 1.5, priority: .high, shouldCancel: {
            cancelFlag.lock()
            defer { cancelFlag.unlock() }
            return shouldStop
        })
        switch cancelled {
        case .cancelled:
            break
        default:
            XCTAssertTrue(false, "Expected .cancelled after contention, got \(cancelled)")
        }
        XCTAssertTrue(sawTicketOnDisk, "Expected ticket to exist on disk before mid-wait cancellation")
        let afterCancel = (try? FileManager.default.contentsOfDirectory(atPath: queueDir.path)) ?? []
        XCTAssertTrue(afterCancel.isEmpty, "Expected no leftover tickets after mid-wait cancel, got \(afterCancel)")
    }

    private func testTicketQueueInProcessPriorityAndFastPath() throws {
        let dir = try makeTempDir("ax-lock-ticket-fastpath")
        defer { try? FileManager.default.removeItem(at: dir) }

        // Fast path on uncontended lock must not even create the queue directory.
        let lock = AXProcessLock(directory: dir)
        switch lock.acquire(op: "fast_submit", timeout: 0.5, priority: .high) {
        case .acquired(let token, _):
            token.release()
        default:
            XCTAssertTrue(false, "Expected uncontended fast path acquire")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: lock.queueURL.path), "Expected fast path to skip queue dir creation")

        // In-process priority inversion fix: a .high thread must preempt a waiting .low thread.
        let holder = try spawnFlockHolder(lockURL: lock.lockURL, holdSeconds: 10.0)
        defer {
            if holder.isRunning { holder.terminate() }
            holder.waitUntilExit()
        }
        let orderLock = NSLock()
        var order: [String] = []
        var nonAcquired: [String] = []
        let lowStarted = DispatchSemaphore(value: 0)
        let highContended = DispatchSemaphore(value: 0)
        let stopFlag = NSLock()
        var timedOut = false
        let shouldCancelWait: () -> Bool = {
            stopFlag.lock()
            defer { stopFlag.unlock() }
            return timedOut
        }
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global(qos: .utility).async {
            let lowLock = AXProcessLock(directory: dir, onContention: { lowStarted.signal() })
            let result = lowLock.acquire(op: "bg_delete", timeout: 5.0, priority: .low, shouldCancel: shouldCancelWait)
            switch result {
            case .acquired(let token, _):
                orderLock.lock()
                order.append("low")
                orderLock.unlock()
                usleep(40_000)
                token.release()
            default:
                orderLock.lock()
                nonAcquired.append("low:\(result)")
                orderLock.unlock()
            }
            group.leave()
        }

        XCTAssertEqual(lowStarted.wait(timeout: .now() + 2.0), .success)
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let highLock = AXProcessLock(directory: dir, onContention: { highContended.signal() })
            let result = highLock.acquire(op: "fg_submit", timeout: 5.0, priority: .high, shouldCancel: shouldCancelWait)
            switch result {
            case .acquired(let token, _):
                orderLock.lock()
                order.append("high")
                orderLock.unlock()
                token.release()
            default:
                orderLock.lock()
                nonAcquired.append("high:\(result)")
                orderLock.unlock()
            }
            group.leave()
        }

        XCTAssertEqual(highContended.wait(timeout: .now() + 2.0), .success)
        // Wait until the .high ticket is actually on disk before releasing the holder.
        let ticketDeadline = Date().addingTimeInterval(2.0)
        var sawHighTicket = false
        while Date() < ticketDeadline {
            let items = (try? FileManager.default.contentsOfDirectory(atPath: lock.queueURL.path)) ?? []
            if items.contains(where: { $0.hasPrefix("0_") && $0.hasSuffix(".ticket") }) {
                sawHighTicket = true
                break
            }
            usleep(10_000)
        }
        XCTAssertTrue(sawHighTicket, "Expected .high ticket to appear on disk before releasing holder")
        if holder.isRunning { holder.terminate() }
        holder.waitUntilExit()

        if group.wait(timeout: .now() + 5.0) != .success {
            stopFlag.lock()
            timedOut = true
            stopFlag.unlock()
            _ = group.wait(timeout: .now() + 2.0)
            XCTFail("Timed out waiting for in-process priority waiters")
        }
        XCTAssertTrue(nonAcquired.isEmpty, "Unexpected non-acquired results: \(nonAcquired)")
        XCTAssertEqual(order, ["high", "low"], "Expected in-process .high waiter to preempt waiting .low waiter, got \(order)")

        // Symlinked queue directory must never be bypassed by .low fast-path or listLiveTickets.
        let symDir = try makeTempDir("ax-lock-ticket-symlink")
        defer { try? FileManager.default.removeItem(at: symDir) }
        let realTarget = try makeTempDir("ax-lock-real-target")
        defer { try? FileManager.default.removeItem(at: realTarget) }
        let symLock = AXProcessLock(directory: symDir)
        try FileManager.default.createSymbolicLink(at: symLock.queueURL, withDestinationURL: realTarget)
        let symLow = symLock.acquire(op: "sym_low", timeout: 0.2, priority: .low)
        switch symLow {
        case .timedOut:
            break
        default:
            XCTFail("Expected .low waiter to refuse bypassing symlinked queue dir, got \(symLow)")
        }
        XCTAssertFalse(symLock.hasPendingHighPriorityTicket())
    }
}
