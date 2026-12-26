import Darwin
import Foundation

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
}
