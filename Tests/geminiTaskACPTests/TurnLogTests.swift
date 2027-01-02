import Darwin
import Foundation

final class TurnLogTests {
    func runAll() throws {
        try testTimestampedLinesAndMirroredArchive()
        try testPruneKeepsMostRecentThirtyTurns()
        try testZeroPlaintextInvariant()
        try testSecurePermissionsAndSymlinkRejection()
        try testSmartRetentionKeepsBeginEndAndAnomalies()
        try testIncrementalAppendUnderLimitThenRetainRewrite()
        try testPerformBatchNestedFlushesOnlyAtOutermostEnd()
        try testPerformBatchRetentionOverLimitKeepsAllInArchive()
        try testPerformBatchBeginFlushesOldTurnWithoutLeakingToNewArchive()
        try testPerformBatchFlushesPendingWhenBodyThrows()
        try testPerformBatchAcceptsCrossThreadWritesUnderLockWithoutLoss()
        try testTurnExecutorEmitsStructuredEvents()
        try testTurnExecutorCompactsT3PromptAndLogsLengths()
        try testDelayedT3AdapterUpgradeCompactsFirstPrompt()
        testCompactSkippedIsPriority()
    }

    private func assertNoDuplicateKeys(_ log: String) {
        for line in log.components(separatedBy: "\n") where !line.isEmpty {
            let payload: String
            if let range = line.range(of: "ms ") {
                payload = String(line[range.upperBound...])
            } else {
                payload = line
            }
            var seen: Set<String> = []
            for part in payload.split(separator: " ") {
                let pair = part.split(separator: "=", maxSplits: 1)
                guard pair.count == 2 else { continue }
                let key = String(pair[0])
                XCTAssertTrue(seen.insert(key).inserted, "duplicate key \(key) in \(line)")
            }
        }
    }

    func testTimestampedLinesAndMirroredArchive() throws {
        let root = try makeTempDir("turnlog-stamp")
        defer { try? FileManager.default.removeItem(at: root) }
        let log = TurnLog(environment: [:], directory: root.path)
        log.begin(sessionId: "sess-stamp", chatUUID: "c_stamp", prompt: "PROMPT_BODY_SHOULD_NOT_APPEAR")
        log.layer("db", obsSeq: 1, event: "db_change", fields: "changed=1 src=db pk=- opt=- idx=- rows=- act=0 stop=1 comp=streaming signal=streaming deliv=- goal=unspecified answerLen=2 thLen=0 remyLines=0 remyChars=0 consent=0 elicit=0 wait=0 err=0")
        log.layer("acp", obsSeq: 1, event: "acp_send", fields: "kind=agent_message_chunk messageId=msg-t1 textLen=2 cumulativeLen=2 reflowed=0 source=-")
        let lastTurn = try String(contentsOfFile: log.path, encoding: .utf8)
        let archive = try String(contentsOfFile: log.archivePath, encoding: .utf8)
        XCTAssertEqual(lastTurn, archive, "last-turn.log and the per-turn archive must match")
        let lines = lastTurn.components(separatedBy: "\n").filter { !$0.isEmpty }
        XCTAssertGreaterThan(lines.count, 2)
        let pattern = try NSRegularExpression(
            pattern: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z \+\d{5}ms "#
        )
        for line in lines {
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            XCTAssertTrue(pattern.firstMatch(in: line, range: range) != nil, line)
        }
        XCTAssertTrue(lastTurn.contains("promptLen=29"), lastTurn)
        XCTAssertTrue(lastTurn.contains("pid=\(getpid())"), lastTurn)
        XCTAssertTrue(lastTurn.contains("[engine]"), lastTurn)
        XCTAssertTrue(lastTurn.contains("turnId="), lastTurn)
        XCTAssertTrue(lastTurn.contains("obsSeq="), lastTurn)
        XCTAssertFalse(lastTurn.contains("PROMPT_BODY_SHOULD_NOT_APPEAR"), lastTurn)
        XCTAssertTrue(FileManager.default.fileExists(atPath: log.archivePath))
        XCTAssertTrue(log.archivePath.contains("/turns/"), log.archivePath)
    }

    func testPruneKeepsMostRecentThirtyTurns() throws {
        let root = try makeTempDir("turnlog-prune")
        defer { try? FileManager.default.removeItem(at: root) }
        let log = TurnLog(environment: ["GEMINI_TASK_ACP_LOG_DIR": root.path])
        for index in 0..<35 {
            log.begin(sessionId: "sess-\(index)", chatUUID: "c_\(index)", prompt: "p\(index)")
            log.layer("db", obsSeq: index, event: "db_change", fields: "changed=1 src=db answerLen=\(index)")
            Thread.sleep(forTimeInterval: 0.002)
        }
        let turnsDir = root.appendingPathComponent("turns")
        let files = try FileManager.default.contentsOfDirectory(atPath: turnsDir.path)
            .filter { $0.hasSuffix(".log") }
            .sorted()
        XCTAssertEqual(files.count, 30, "turns/ must keep at most 30 archives, got \(files.count)")
        let lastTurn = try String(contentsOfFile: log.path, encoding: .utf8)
        XCTAssertTrue(lastTurn.contains("sessionId=sess-34"), lastTurn)
        XCTAssertFalse(lastTurn.contains("sessionId=sess-0 "), lastTurn)
    }

    func testZeroPlaintextInvariant() throws {
        let root = try makeTempDir("turnlog-redact")
        defer { try? FileManager.default.removeItem(at: root) }
        let prompt = "PROMPT_SENTINEL_7c1e_do_not_log"
        let answer = "ANSWER_SENTINEL_7c1e_do_not_log"
        let thought = "THOUGHT_SENTINEL_7c1e_do_not_log"
        let result = try runLoggedTurn(
            root: root,
            prompt: prompt,
            driver: SentinelTurnDriver(answer: answer, thought: thought)
        )
        XCTAssertTrue(result.finished, "sentinel turn should finish")
        XCTAssertEqual(result.emitted, answer)
        let combined = result.archive
        XCTAssertFalse(combined.contains(prompt), combined)
        XCTAssertFalse(combined.contains(answer), combined)
        XCTAssertFalse(combined.contains(thought), combined)
        XCTAssertTrue(combined.contains("promptLen=\(prompt.count)"), combined)
        XCTAssertTrue(combined.contains("answerLen=\(answer.count)"), combined)
        XCTAssertTrue(combined.contains("thLen=\(thought.count)"), combined)
        XCTAssertFalse(combined.contains(" db="), combined)
        assertNoDuplicateKeys(combined)
    }

    func testSecurePermissionsAndSymlinkRejection() throws {
        let root = try makeTempDir("turnlog-secure")
        defer { try? FileManager.default.removeItem(at: root) }
        let logDir = root.appendingPathComponent("logs")
        let log = TurnLog(environment: [:], directory: logDir.path)
        log.begin(sessionId: "sess-sec", chatUUID: "c_sec", prompt: "hello")
        log.layer("db", obsSeq: 1, event: "db_change", fields: "changed=1")

        var st = stat()
        XCTAssertEqual(lstat(logDir.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o700, "TurnLog dir must be 0700")
        XCTAssertEqual(lstat(log.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600, "last-turn.log must be 0600")
        XCTAssertEqual(lstat(log.archivePath, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600, "archive log must be 0600")
        let turnsDir = logDir.appendingPathComponent("turns").path
        XCTAssertEqual(lstat(turnsDir, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o700, "turns dir must be 0700")

        // Symlink last-turn.log must never be followed.
        let target = root.appendingPathComponent("victim.txt")
        try "SAFE".write(to: target, atomically: true, encoding: .utf8)
        let symLog = root.appendingPathComponent("sym-last-turn.log")
        try FileManager.default.createSymbolicLink(at: symLog, withDestinationURL: target)
        let symTurnLog = TurnLog(environment: ["GEMINI_TASK_ACP_LOG": symLog.path])
        symTurnLog.begin(sessionId: "sess-sym", chatUUID: "c_sym", prompt: "x")
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "SAFE")

        // Symlink logDir must never create turns/ or prune files inside symlink target.
        let victimDir = root.appendingPathComponent("victim-dir")
        let victimTurns = victimDir.appendingPathComponent("turns")
        try FileManager.default.createDirectory(at: victimTurns, withIntermediateDirectories: true)
        for index in 0..<35 {
            let file = victimTurns.appendingPathComponent(String(format: "20260101-000000-%03d-keep.log", index))
            try "KEEP".write(to: file, atomically: true, encoding: .utf8)
        }
        let symLogDir = root.appendingPathComponent("sym-log-dir")
        try FileManager.default.createSymbolicLink(at: symLogDir, withDestinationURL: victimDir)
        let symDirTurnLog = TurnLog(environment: ["GEMINI_TASK_ACP_LOG_DIR": symLogDir.path])
        symDirTurnLog.begin(sessionId: "sess-symdir", chatUUID: "c_symdir", prompt: "x")
        let remaining = try FileManager.default.contentsOfDirectory(atPath: victimTurns.path)
            .filter { $0.hasSuffix(".log") }
        XCTAssertEqual(remaining.count, 35, "symlinked logDir must not create or prune files in target turns/")

        // Symlink turns/ under a real logDir must not write or prune inside target.
        let realLogDir = root.appendingPathComponent("real-log-dir")
        try FileManager.default.createDirectory(at: realLogDir, withIntermediateDirectories: true)
        let symTurns = realLogDir.appendingPathComponent("turns")
        try FileManager.default.createSymbolicLink(at: symTurns, withDestinationURL: victimTurns)
        let symTurnsLog = TurnLog(environment: ["GEMINI_TASK_ACP_LOG_DIR": realLogDir.path])
        symTurnsLog.begin(sessionId: "sess-symturns", chatUUID: "c_symturns", prompt: "x")
        let remainingAfterTurnsSym = try FileManager.default.contentsOfDirectory(atPath: victimTurns.path)
            .filter { $0.hasSuffix(".log") }
        XCTAssertEqual(remainingAfterTurnsSym.count, 35, "symlinked turns/ must not write or prune inside target")

        // When both GEMINI_TASK_ACP_LOG_DIR and GEMINI_TASK_ACP_LOG (in a separate 0755 dir) are set,
        // the foreign parent directory of GEMINI_TASK_ACP_LOG must NOT be chmodded to 0700.
        let separateDir = root.appendingPathComponent("separate-shared")
        try FileManager.default.createDirectory(at: separateDir, withIntermediateDirectories: true)
        _ = chmod(separateDir.path, 0o755)
        let managedLogDir = root.appendingPathComponent("managed-logs")
        let foreignLog = separateDir.appendingPathComponent("debug-turn.log").path
        let splitLog = TurnLog(environment: [
            "GEMINI_TASK_ACP_LOG_DIR": managedLogDir.path,
            "GEMINI_TASK_ACP_LOG": foreignLog,
        ])
        splitLog.begin(sessionId: "sess-split", chatUUID: "c_split", prompt: "x")
        XCTAssertEqual(lstat(separateDir.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o755, "foreign parent dir of GEMINI_TASK_ACP_LOG must keep 0755")
        XCTAssertEqual(lstat(managedLogDir.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o700, "managed GEMINI_TASK_ACP_LOG_DIR must be 0700")
        XCTAssertEqual(lstat(foreignLog, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600, "foreign log file must be 0600")
    }

    func testSmartRetentionKeepsBeginEndAndAnomalies() throws {
        let root = try makeTempDir("turnlog-retain")
        defer { try? FileManager.default.removeItem(at: root) }
        let log = TurnLog(environment: [:], directory: root.path)
        log.begin(sessionId: "sess-retain", chatUUID: "c_retain", prompt: "retain")
        log.layer("engine", obsSeq: 1, event: "phase_change", fields: "from=pending to=thinking reason=thoughts")
        log.layer("engine", obsSeq: 2, event: "diff_decision", fields: "kind=hold stream=answer shared=1 prevEmitted=1 curLen=4 emittedLen=1 authLen=4 held=3 flushedChars=0 reason=hold reflow=0")
        for index in 0..<220 {
            log.layer("db", obsSeq: index + 3, event: "db_change", fields: "changed=1 src=db answerLen=\(index)")
        }
        log.layer("engine", obsSeq: 300, event: "end", fields: "stopReason=end_turn because=db-complete elapsedMs=1 polls=1 answerChunks=1 thoughtChunks=0 statusChunks=0 reflows=0 emittedLen=1 authLen=1 thoughtLen=0 src=db")
        let text = try String(contentsOfFile: log.path, encoding: .utf8)
        let lines = text.components(separatedBy: "\n").filter { !$0.isEmpty }
        XCTAssertEqual(lines.count, 200, "last-turn.log must keep at most 200 lines")
        XCTAssertTrue(lines.first?.contains(" begin ") == true, lines.first ?? "")
        XCTAssertTrue(lines.last?.contains(" end ") == true, lines.last ?? "")
        XCTAssertTrue(text.contains("phase_change"), text)
        XCTAssertTrue(text.contains("diff_decision kind=hold"), text)
        XCTAssertTrue(text.contains("answerLen=219"), text)
        let long = String(repeating: "a", count: 2100)
        XCTAssertEqual(TurnLog.flat(long, 2000).contains(" … "), true)
        XCTAssertTrue(TurnLog.flat(long, 2000).count <= 2000)
    }

    func testIncrementalAppendUnderLimitThenRetainRewrite() throws {
        let root = try makeTempDir("turnlog-append")
        defer { try? FileManager.default.removeItem(at: root) }
        let log = TurnLog(environment: [:], directory: root.path)
        log.begin(sessionId: "sess-append", chatUUID: "c_append", prompt: "append")
        log.layer("db", obsSeq: 1, event: "db_change", fields: "changed=1 src=db answerLen=1")
        let afterTwo = try String(contentsOfFile: log.path, encoding: .utf8)
        let twoLines = afterTwo.components(separatedBy: "\n").filter { !$0.isEmpty }
        XCTAssertEqual(twoLines.count, 2)
        log.layer("db", obsSeq: 2, event: "db_change", fields: "changed=1 src=db answerLen=2")
        let afterThree = try String(contentsOfFile: log.path, encoding: .utf8)
        XCTAssertTrue(afterThree.hasPrefix(afterTwo), "under-limit writes must append without rewriting earlier lines")
        XCTAssertEqual(afterThree.components(separatedBy: "\n").filter { !$0.isEmpty }.count, 3)
        for index in 0..<220 {
            log.layer("db", obsSeq: index + 3, event: "db_change", fields: "changed=1 src=db answerLen=\(index + 10)")
        }
        log.layer("engine", obsSeq: 400, event: "end", fields: "stopReason=end_turn because=db-complete elapsedMs=1 polls=1 answerChunks=1 thoughtChunks=0 statusChunks=0 reflows=0 emittedLen=1 authLen=1 thoughtLen=0 src=db")
        let retained = try String(contentsOfFile: log.path, encoding: .utf8)
        let retainedLines = retained.components(separatedBy: "\n").filter { !$0.isEmpty }
        XCTAssertEqual(retainedLines.count, 200, "exceeding the limit must retain+rewrite last-turn.log")
        XCTAssertTrue(retainedLines.first?.contains(" begin ") == true, retainedLines.first ?? "")
        XCTAssertTrue(retainedLines.last?.contains(" end ") == true, retainedLines.last ?? "")
        XCTAssertTrue(retained.contains("answerLen=229"), retained)
    }

    func testPerformBatchNestedFlushesOnlyAtOutermostEnd() throws {
        let root = try makeTempDir("turnlog-batch-nested")
        defer { try? FileManager.default.removeItem(at: root) }
        let log = TurnLog(environment: [:], directory: root.path)
        log.begin(sessionId: "sess-nested", chatUUID: "c_nested", prompt: "nested")
        let beforeLastTurn = try String(contentsOfFile: log.path, encoding: .utf8)
        let beforeArchive = try String(contentsOfFile: log.archivePath, encoding: .utf8)
        XCTAssertEqual(beforeLastTurn, beforeArchive)

        let result: String = try log.performBatch {
            log.layer("db", obsSeq: 1, event: "db_change", fields: "step=outer_before")
            XCTAssertEqual(try String(contentsOfFile: log.path, encoding: .utf8), beforeLastTurn)
            XCTAssertEqual(try String(contentsOfFile: log.archivePath, encoding: .utf8), beforeArchive)

            try log.performBatch {
                log.layer("presenter", obsSeq: 2, event: "presenter_emit", fields: "step=inner_1")
                log.layer("acp", obsSeq: 3, event: "acp_send", fields: "step=inner_2")
                XCTAssertEqual(try String(contentsOfFile: log.path, encoding: .utf8), beforeLastTurn)
                XCTAssertEqual(try String(contentsOfFile: log.archivePath, encoding: .utf8), beforeArchive)
            }

            XCTAssertEqual(
                try String(contentsOfFile: log.path, encoding: .utf8),
                beforeLastTurn,
                "inner performBatch exit must not flush while outer batch is active"
            )
            XCTAssertEqual(
                try String(contentsOfFile: log.archivePath, encoding: .utf8),
                beforeArchive,
                "inner performBatch exit must not flush archive while outer batch is active"
            )
            log.layer("engine", obsSeq: 4, event: "end", fields: "step=outer_after")
            XCTAssertEqual(try String(contentsOfFile: log.path, encoding: .utf8), beforeLastTurn)
            return "nested-ok"
        }

        XCTAssertEqual(result, "nested-ok")
        let afterLastTurn = try String(contentsOfFile: log.path, encoding: .utf8)
        let afterArchive = try String(contentsOfFile: log.archivePath, encoding: .utf8)
        XCTAssertEqual(afterLastTurn, afterArchive, "last-turn.log and turns archive must match after batch flush")
        let lines = afterLastTurn.components(separatedBy: "\n").filter { !$0.isEmpty }
        XCTAssertEqual(lines.count, 5)
        XCTAssertTrue(lines[0].contains(" begin "), lines[0])
        XCTAssertTrue(lines[1].contains("step=outer_before"), lines[1])
        XCTAssertTrue(lines[2].contains("step=inner_1"), lines[2])
        XCTAssertTrue(lines[3].contains("step=inner_2"), lines[3])
        XCTAssertTrue(lines[4].contains("step=outer_after"), lines[4])
    }

    func testPerformBatchRetentionOverLimitKeepsAllInArchive() throws {
        let root = try makeTempDir("turnlog-batch-retain")
        defer { try? FileManager.default.removeItem(at: root) }
        let log = TurnLog(environment: [:], directory: root.path)
        log.begin(sessionId: "sess-batch-retain", chatUUID: "c_batch_retain", prompt: "retain")

        log.performBatch {
            log.layer("engine", obsSeq: 1, event: "phase_change", fields: "from=pending to=thinking reason=thoughts")
            log.layer("engine", obsSeq: 2, event: "diff_decision", fields: "kind=hold stream=answer shared=1 prevEmitted=1 curLen=4 emittedLen=1 authLen=4 held=3 flushedChars=0 reason=hold reflow=0")
            for index in 0..<220 {
                log.layer("db", obsSeq: index + 3, event: "db_change", fields: "changed=1 src=db answerLen=\(index)")
            }
            log.layer("engine", obsSeq: 300, event: "end", fields: "stopReason=end_turn because=db-complete elapsedMs=1 polls=1 answerChunks=1 thoughtChunks=0 statusChunks=0 reflows=0 emittedLen=1 authLen=1 thoughtLen=0 src=db")
        }

        let lastTurn = try String(contentsOfFile: log.path, encoding: .utf8)
        let archive = try String(contentsOfFile: log.archivePath, encoding: .utf8)
        let lastTurnLines = lastTurn.components(separatedBy: "\n").filter { !$0.isEmpty }
        let archiveLines = archive.components(separatedBy: "\n").filter { !$0.isEmpty }

        XCTAssertEqual(lastTurnLines.count, 200, "last-turn.log must retain at most 200 lines after batch flush")
        XCTAssertTrue(lastTurnLines.first?.contains(" begin ") == true, lastTurnLines.first ?? "")
        XCTAssertTrue(lastTurnLines.last?.contains(" end ") == true, lastTurnLines.last ?? "")
        XCTAssertTrue(lastTurn.contains("phase_change"), lastTurn)
        XCTAssertTrue(lastTurn.contains("diff_decision kind=hold"), lastTurn)
        XCTAssertTrue(lastTurnLines.contains { $0.hasSuffix("answerLen=219") }, "newest lines must be retained")
        XCTAssertFalse(lastTurnLines.contains { $0.hasSuffix("answerLen=0") }, "oldest non-priority lines must be evicted from last-turn.log")

        XCTAssertEqual(archiveLines.count, 224, "turns archive must keep every line written during batch")
        XCTAssertTrue(archiveLines.first?.contains(" begin ") == true, archiveLines.first ?? "")
        XCTAssertTrue(archiveLines.last?.contains(" end ") == true, archiveLines.last ?? "")
        XCTAssertTrue(archiveLines.contains { $0.hasSuffix("answerLen=0") }, "archive must retain earliest lines")
        XCTAssertTrue(archiveLines.contains { $0.hasSuffix("answerLen=219") }, "archive must retain newest lines")
    }

    func testPerformBatchBeginFlushesOldTurnWithoutLeakingToNewArchive() throws {
        let root = try makeTempDir("turnlog-batch-begin")
        defer { try? FileManager.default.removeItem(at: root) }
        let log = TurnLog(environment: [:], directory: root.path)
        log.begin(
            sessionId: "sess-old",
            chatUUID: "c_old",
            prompt: "old",
            turnId: "oldturn1",
            replySource: "db",
            dbSettle: 1,
            dbCompleteSettle: 1
        )
        let oldArchivePath = log.archivePath
        var newArchivePath = ""

        try log.performBatch {
            log.layer("db", obsSeq: 1, event: "db_change", fields: "turn=old_pending_1")
            log.layer("acp", obsSeq: 2, event: "acp_send", fields: "turn=old_pending_2")
            let oldBeforeBegin = try String(contentsOfFile: oldArchivePath, encoding: .utf8)
            XCTAssertFalse(oldBeforeBegin.contains("turn=old_pending_1"), oldBeforeBegin)

            log.begin(
                sessionId: "sess-new",
                chatUUID: "c_new",
                prompt: "new",
                turnId: "newturn2",
                replySource: "db",
                dbSettle: 1,
                dbCompleteSettle: 1
            )
            newArchivePath = log.archivePath
            XCTAssertTrue(newArchivePath != oldArchivePath)

            let oldAfterBegin = try String(contentsOfFile: oldArchivePath, encoding: .utf8)
            XCTAssertTrue(oldAfterBegin.contains("turn=old_pending_1"), oldAfterBegin)
            XCTAssertTrue(oldAfterBegin.contains("turn=old_pending_2"), oldAfterBegin)
            XCTAssertFalse(oldAfterBegin.contains("sessionId=sess-new"), oldAfterBegin)

            log.layer("db", obsSeq: 1, event: "db_change", fields: "turn=new_pending_1")
        }

        let oldArchive = try String(contentsOfFile: oldArchivePath, encoding: .utf8)
        let newArchive = try String(contentsOfFile: newArchivePath, encoding: .utf8)
        let lastTurn = try String(contentsOfFile: log.path, encoding: .utf8)

        let oldLines = oldArchive.components(separatedBy: "\n").filter { !$0.isEmpty }
        XCTAssertEqual(oldLines.count, 3)
        XCTAssertTrue(oldArchive.contains("sessionId=sess-old"), oldArchive)
        XCTAssertTrue(oldArchive.contains("turn=old_pending_1"), oldArchive)
        XCTAssertTrue(oldArchive.contains("turn=old_pending_2"), oldArchive)
        XCTAssertFalse(oldArchive.contains("sessionId=sess-new"), oldArchive)
        XCTAssertFalse(oldArchive.contains("turn=new_pending_1"), oldArchive)

        let newLines = newArchive.components(separatedBy: "\n").filter { !$0.isEmpty }
        XCTAssertEqual(newLines.count, 2)
        XCTAssertTrue(newArchive.contains("sessionId=sess-new"), newArchive)
        XCTAssertTrue(newArchive.contains("turn=new_pending_1"), newArchive)
        XCTAssertFalse(newArchive.contains("sessionId=sess-old"), newArchive)
        XCTAssertFalse(newArchive.contains("turn=old_pending_1"), newArchive)
        XCTAssertFalse(newArchive.contains("turn=old_pending_2"), newArchive)
        XCTAssertEqual(lastTurn, newArchive)
    }

    func testPerformBatchFlushesPendingWhenBodyThrows() throws {
        enum BatchError: Error {
            case boom
        }

        let root = try makeTempDir("turnlog-batch-throw")
        defer { try? FileManager.default.removeItem(at: root) }
        let log = TurnLog(environment: [:], directory: root.path)
        log.begin(sessionId: "sess-throw", chatUUID: "c_throw", prompt: "throw")
        let beforeLastTurn = try String(contentsOfFile: log.path, encoding: .utf8)

        var caught = false
        do {
            try log.performBatch {
                log.layer("db", obsSeq: 1, event: "db_change", fields: "step=before_throw_1")
                log.layer("acp", obsSeq: 2, event: "acp_send", fields: "step=before_throw_2")
                XCTAssertEqual(try String(contentsOfFile: log.path, encoding: .utf8), beforeLastTurn)
                throw BatchError.boom
            }
        } catch BatchError.boom {
            caught = true
        }
        XCTAssertTrue(caught, "performBatch must rethrow error from body")

        let afterLastTurn = try String(contentsOfFile: log.path, encoding: .utf8)
        let afterArchive = try String(contentsOfFile: log.archivePath, encoding: .utf8)
        XCTAssertEqual(afterLastTurn, afterArchive)
        let lines = afterLastTurn.components(separatedBy: "\n").filter { !$0.isEmpty }
        XCTAssertEqual(lines.count, 3)
        XCTAssertTrue(lines[0].contains(" begin "), lines[0])
        XCTAssertTrue(lines[1].contains("step=before_throw_1"), lines[1])
        XCTAssertTrue(lines[2].contains("step=before_throw_2"), lines[2])

        log.layer("engine", obsSeq: 3, event: "end", fields: "step=after_throw")
        let afterNextWrite = try String(contentsOfFile: log.path, encoding: .utf8)
        XCTAssertTrue(afterNextWrite.contains("step=after_throw"), "batchDepth must return to 0 after throwing")
    }

    func testPerformBatchAcceptsCrossThreadWritesUnderLockWithoutLoss() throws {
        let root = try makeTempDir("turnlog-batch-thread")
        defer { try? FileManager.default.removeItem(at: root) }
        let log = TurnLog(environment: [:], directory: root.path)
        log.begin(sessionId: "sess-thread", chatUUID: "c_thread", prompt: "thread")
        let beforeLastTurn = try String(contentsOfFile: log.path, encoding: .utf8)
        let beforeArchive = try String(contentsOfFile: log.archivePath, encoding: .utf8)

        let worker = DispatchQueue(label: "turnlog.batch.cross-thread")
        let workerDone = DispatchSemaphore(value: 0)

        try log.performBatch {
            log.layer("db", obsSeq: 1, event: "db_change", fields: "writer=main_1")
            worker.async {
                log.event("[worker] turnId=x obsSeq=2 worker_event writer=bg_1", dedupe: false)
                log.layer("acp", obsSeq: 3, event: "acp_send", fields: "writer=bg_2")
                workerDone.signal()
            }
            XCTAssertTrue(workerDone.wait(timeout: .now() + 5) == .success)
            XCTAssertEqual(try String(contentsOfFile: log.path, encoding: .utf8), beforeLastTurn)
            XCTAssertEqual(try String(contentsOfFile: log.archivePath, encoding: .utf8), beforeArchive)
            log.layer("engine", obsSeq: 4, event: "end", fields: "writer=main_2")
        }

        let afterLastTurn = try String(contentsOfFile: log.path, encoding: .utf8)
        let afterArchive = try String(contentsOfFile: log.archivePath, encoding: .utf8)
        XCTAssertEqual(afterLastTurn, afterArchive)
        let lines = afterLastTurn.components(separatedBy: "\n").filter { !$0.isEmpty }
        XCTAssertEqual(lines.count, 5)
        XCTAssertTrue(lines[0].contains(" begin "), lines[0])
        XCTAssertTrue(lines[1].contains("writer=main_1"), lines[1])
        XCTAssertTrue(lines[2].contains("writer=bg_1"), lines[2])
        XCTAssertTrue(lines[3].contains("writer=bg_2"), lines[3])
        XCTAssertTrue(lines[4].contains("writer=main_2"), lines[4])
    }

    func testTurnExecutorEmitsStructuredEvents() throws {
        let root = try makeTempDir("turnlog-exec")
        defer { try? FileManager.default.removeItem(at: root) }
        let answer = "structured-answer-body-for-counts"
        let thought = "structured thought step"
        let result = try runLoggedTurn(
            root: root,
            prompt: "hello-structured",
            driver: SentinelTurnDriver(answer: answer, thought: thought)
        )
        XCTAssertTrue(result.finished, "structured turn should finish")
        let log = result.archive
        XCTAssertTrue(log.contains(" begin "), log)
        XCTAssertTrue(log.contains(" db_change "), log)
        XCTAssertTrue(log.contains(" presenter_emit "), log)
        XCTAssertTrue(log.contains(" acp_send "), log)
        XCTAssertTrue(log.contains(" diff_decision "), log)
        XCTAssertTrue(log.contains(" confirm_read "), log)
        XCTAssertTrue(log.contains(" end "), log)
        XCTAssertTrue(log.contains("[engine]"), log)
        XCTAssertTrue(log.contains("[db]"), log)
        XCTAssertTrue(log.contains("[presenter]"), log)
        XCTAssertTrue(log.contains("[acp]"), log)
        XCTAssertTrue(log.contains("obsSeq="), log)
        assertNoDuplicateKeys(log)
        XCTAssertTrue(log.contains("emittedLen=\(answer.count)"), log)
        XCTAssertTrue(log.contains("authLen=\(answer.count)"), log)
        XCTAssertTrue(result.lastTurn.contains(" end "), result.lastTurn)
        XCTAssertFalse(result.lastTurn.isEmpty)
        XCTAssertFalse(log.contains(answer), log)
        XCTAssertFalse(log.contains(thought), log)
        XCTAssertFalse(result.lastTurn.contains(answer), result.lastTurn)
        XCTAssertFalse(result.lastTurn.contains(thought), result.lastTurn)
    }

    func testTurnExecutorCompactsT3PromptAndLogsLengths() throws {
        let root = try makeTempDir("turnlog-t3-compact")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let rawT3Prompt = """
        <t3_code_instructions>
        ## T3 Code interaction mode: Default

        Prefer making reasonable assumptions and carrying out the user's request.

        ## T3 Code browser

        When browser work was asked, `preview_*` is the browser you share with the user.

        ## T3 Code orchestration

        Call `orchestrator_capabilities` before `delegate_task`.
        </t3_code_instructions>

        <user_request>
        PROMPT_SECRET_DO_NOT_LOG 请修复登录按钮样式
        </user_request>

        <runtime_info>In case you're asked: you are running in T3 Code through the acpRegistry harness, as Neon. No need to mention this otherwise. Link every other file you cite or produce by its absolute path, as in [http.ts:42](/abs/path/http.ts:42), so the user can open it in T3 Code's files viewer.</runtime_info>

        <pull_request_linking>
        Link each PR you create, take over, or push to: link_pull_request.
        </pull_request_linking>
        """
        let expectedCompacted = T3CodeClientAdapter(promptMode: .compact).preparePrompt(rawT3Prompt)
        XCTAssertTrue(expectedCompacted.count < rawT3Prompt.count)

        let compactDriver = SentinelTurnDriver(answer: "ok", thought: "")
        withEnvironment(
            [
                "T3CODE_HOME": root.appendingPathComponent("home").path,
                "GEMINI_TASK_ACP_LOG_DIR": root.path,
                "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
                "GEMINI_TASK_ACP_TURN_TIMEOUT": "5",
            ],
            clearing: ["GEMINI_TASK_ACP_T3_PROMPT_MODE", "GEMINI_TASK_ACP_CLIENT_ADAPTER"]
        ) {
            let transport = RecordingTransport()
            let server = AcpSessionServer(
                driver: compactDriver,
                sessions: SessionStore(directory: root.appendingPathComponent("state"), environment: [:]),
                mock: false,
                transport: transport
            )
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1, "clientInfo": ["name": "T3 Code"]]])
            server.handle(["jsonrpc": "2.0", "id": 2, "method": "session/new", "params": ["cwd": workspace.path, "mcpServers": []]])
            let sessionId = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
            server.handle(["jsonrpc": "2.0", "id": 3, "method": "session/prompt", "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": rawT3Prompt]]]])
            let finished = transport.waitForResponse(id: 3, timeout: 5)
            XCTAssertNotNil(finished)
            XCTAssertNil(finished?["error"])
        }

        let canonicalWorkspace = FolderAuthResolver.canonical(workspace.path)
        let submittedCompact = compactDriver.lastSubmittedPrompt
        XCTAssertTrue(submittedCompact.hasPrefix("[Working Directory: \(canonicalWorkspace)]\n\n"), submittedCompact)
        XCTAssertTrue(submittedCompact.hasSuffix(expectedCompacted), submittedCompact)
        XCTAssertFalse(submittedCompact.contains("## T3 Code browser"), submittedCompact)
        XCTAssertFalse(submittedCompact.contains("<pull_request_linking>"), submittedCompact)

        let compactLog = try String(contentsOfFile: root.appendingPathComponent("last-turn.log").path, encoding: .utf8)
        XCTAssertTrue(compactLog.contains("rawPromptLen=\(rawT3Prompt.count)"), compactLog)
        XCTAssertTrue(compactLog.contains("promptLen=\(expectedCompacted.count)"), compactLog)
        XCTAssertTrue(compactLog.contains("promptMode=compact"), compactLog)
        XCTAssertFalse(compactLog.contains("PROMPT_SECRET_DO_NOT_LOG"), compactLog)
        assertNoDuplicateKeys(compactLog)

        let rawDriver = SentinelTurnDriver(answer: "ok", thought: "")
        withEnvironment(
            [
                "T3CODE_HOME": root.appendingPathComponent("home").path,
                "GEMINI_TASK_ACP_T3_PROMPT_MODE": "raw",
                "GEMINI_TASK_ACP_LOG_DIR": root.path,
                "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
                "GEMINI_TASK_ACP_TURN_TIMEOUT": "5",
            ],
            clearing: ["GEMINI_TASK_ACP_CLIENT_ADAPTER"]
        ) {
            let transport = RecordingTransport()
            let server = AcpSessionServer(
                driver: rawDriver,
                sessions: SessionStore(directory: root.appendingPathComponent("state-raw"), environment: [:]),
                mock: false,
                transport: transport
            )
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1, "clientInfo": ["name": "T3 Code"]]])
            server.handle(["jsonrpc": "2.0", "id": 2, "method": "session/new", "params": ["cwd": workspace.path, "mcpServers": []]])
            let sessionId = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
            server.handle(["jsonrpc": "2.0", "id": 3, "method": "session/prompt", "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": rawT3Prompt]]]])
            let finished = transport.waitForResponse(id: 3, timeout: 5)
            XCTAssertNotNil(finished)
            XCTAssertNil(finished?["error"])
        }
        XCTAssertTrue(rawDriver.lastSubmittedPrompt.hasSuffix(rawT3Prompt))
        let rawLog = try String(contentsOfFile: root.appendingPathComponent("last-turn.log").path, encoding: .utf8)
        XCTAssertTrue(rawLog.contains("rawPromptLen=\(rawT3Prompt.count)"), rawLog)
        XCTAssertTrue(rawLog.contains("promptLen=\(rawT3Prompt.count)"), rawLog)
        XCTAssertTrue(rawLog.contains("promptMode=raw"), rawLog)
        assertNoDuplicateKeys(rawLog)
    }

    func testDelayedT3AdapterUpgradeCompactsFirstPrompt() throws {
        let root = try makeTempDir("turnlog-t3-delayed-upgrade")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let rawT3Prompt = """
        <t3_code_instructions>
        ## T3 Code interaction mode: Default

        Prefer making reasonable assumptions and carrying out the user's request.

        ## T3 Code browser

        When browser work was asked, `preview_*` is the browser you share with the user.
        </t3_code_instructions>

        <user_request>
        请修复登录按钮样式
        </user_request>

        <runtime_info>In case you're asked: you are running in T3 Code through the acpRegistry harness, as Neon. No need to mention this otherwise. Link every other file you cite or produce by its absolute path, as in [http.ts:42](/abs/path/http.ts:42), so the user can open it in T3 Code's files viewer.</runtime_info>

        <pull_request_linking>
        Link each PR you create, take over, or push to: link_pull_request.
        </pull_request_linking>
        """
        let expectedCompacted = T3CodeClientAdapter(promptMode: .compact).preparePrompt(rawT3Prompt)
        XCTAssertTrue(expectedCompacted.count < rawT3Prompt.count)

        let driver = SentinelTurnDriver(answer: "ok", thought: "")
        var adapterID = ""
        withEnvironment(
            [
                "GEMINI_TASK_ACP_LOG_DIR": root.path,
                "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
                "GEMINI_TASK_ACP_TURN_TIMEOUT": "5",
            ],
            clearing: [
                "T3CODE_HOME",
                "T3CODE_THREAD_ID",
                "GEMINI_TASK_ACP_CLIENT_ADAPTER",
                "GEMINI_TASK_ACP_T3_PROMPT_MODE",
            ]
        ) {
            let transport = RecordingTransport()
            let server = AcpSessionServer(
                driver: driver,
                sessions: SessionStore(directory: root.appendingPathComponent("state"), environment: [:]),
                mock: false,
                transport: transport
            )
            server.handle([
                "jsonrpc": "2.0", "id": 1, "method": "initialize",
                "params": ["protocolVersion": 1, "clientInfo": ["name": "acp"]],
            ])
            XCTAssertEqual(server.currentAdapter().id, "generic")
            server.handle([
                "jsonrpc": "2.0", "id": 2, "method": "session/new",
                "params": ["cwd": workspace.path, "mcpServers": []],
            ])
            let sessionId = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
            XCTAssertFalse(sessionId.isEmpty)
            XCTAssertEqual(server.currentAdapter().id, "generic")
            server.handle([
                "jsonrpc": "2.0", "id": 3, "method": "session/prompt",
                "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": rawT3Prompt]]],
            ])
            let finished = transport.waitForResponse(id: 3, timeout: 5)
            XCTAssertNotNil(finished)
            XCTAssertNil(finished?["error"])
            adapterID = server.currentAdapter().id
        }
        XCTAssertEqual(adapterID, "generic")

        let canonicalWorkspace = FolderAuthResolver.canonical(workspace.path)
        let submitted = driver.lastSubmittedPrompt
        XCTAssertTrue(submitted.hasPrefix("[Working Directory: \(canonicalWorkspace)]\n\n"), submitted)
        XCTAssertTrue(submitted.hasSuffix(expectedCompacted), submitted)
        XCTAssertFalse(submitted.contains("## T3 Code browser"), submitted)
        XCTAssertFalse(submitted.contains("<pull_request_linking>"), submitted)
        XCTAssertFalse(submitted.contains("acpRegistry harness"), submitted)

        let log = try String(contentsOfFile: root.appendingPathComponent("last-turn.log").path, encoding: .utf8)
        XCTAssertTrue(log.contains("rawPromptLen=\(rawT3Prompt.count)"), log)
        XCTAssertTrue(log.contains("promptLen=\(expectedCompacted.count)"), log)
        XCTAssertTrue(log.contains("promptMode=compact"), log)
        XCTAssertFalse(log.contains("请修复登录按钮样式"), log)
        assertNoDuplicateKeys(log)
    }

    private struct LoggedTurnResult {
        var finished: Bool
        var emitted: String
        var lastTurn: String
        var archive: String
    }

    private func runLoggedTurn(root: URL, prompt: String, driver: AgentDriver) throws -> LoggedTurnResult {
        let cwd = root.appendingPathComponent("home/scratch/turnlog")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        var result = LoggedTurnResult(finished: false, emitted: "", lastTurn: "", archive: "")
        withEnvironment([
            "T3CODE_HOME": root.appendingPathComponent("home").path,
            "GEMINI_TASK_ACP_LOG_DIR": root.path,
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
            "GEMINI_TASK_ACP_TURN_TIMEOUT": "5",
        ]) {
            let transport = RecordingTransport()
            let server = AcpSessionServer(
                driver: driver,
                sessions: SessionStore(directory: root.appendingPathComponent("state"), environment: [:]),
                mock: false,
                transport: transport
            )
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
            server.handle([
                "jsonrpc": "2.0",
                "id": 2,
                "method": "session/new",
                "params": ["cwd": cwd.path, "mcpServers": []],
            ])
            let sessionId = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
            server.handle([
                "jsonrpc": "2.0",
                "id": 3,
                "method": "session/prompt",
                "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": prompt]]],
            ])
            let finished = transport.waitForResponse(id: 3, timeout: 5)
            result.finished = finished != nil && finished?["error"] == nil
            result.emitted = transport.recordedMessageText()
            result.lastTurn = (try? String(contentsOfFile: root.appendingPathComponent("last-turn.log").path, encoding: .utf8)) ?? ""
            let turnsDir = root.appendingPathComponent("turns")
            let archives = ((try? FileManager.default.contentsOfDirectory(atPath: turnsDir.path)) ?? [])
                .filter { $0.hasSuffix(".log") }
                .sorted()
            if let name = archives.last {
                result.archive = (try? String(contentsOfFile: turnsDir.appendingPathComponent(name).path, encoding: .utf8)) ?? ""
            }
        }
        return result
    }

    func testCompactSkippedIsPriority() {
        let line = #"2026-01-01T00:00:00.000Z +00012ms [acp] turnId=abcd1234 obsSeq=0 compact_skipped reason=leading_non_tag_text rawPromptLen=900 promptLen=900"#
        XCTAssertTrue(TurnLog.isPriority(line))
    }

    private func makeTempDir(_ name: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}

/// Streams a thought, then a held answer tail, then settles. Bodies are sentinels for redaction checks.
private final class SentinelTurnDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.04
    let fastPollInterval: TimeInterval = 0.04
    private let lock = NSLock()
    private var observationCount = 0
    private var submittedPrompt = ""
    private let answer: String
    private let thought: String

    init(answer: String, thought: String) {
        self.answer = answer
        self.thought = thought
    }

    var lastSubmittedPrompt: String {
        lock.lock()
        defer { lock.unlock() }
        return submittedPrompt
    }

    func health() -> EnvironmentReport { EnvironmentReport() }
    func currentModelName() -> String? { "Neon" }
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        _ = mountDir
        _ = model
        lock.lock()
        submittedPrompt = prompt
        observationCount = 0
        lock.unlock()
        return existingChatUUID.isEmpty ? "c_turnlog" : existingChatUUID
    }
    func observation(chatUUID: String) -> TurnObservation {
        _ = chatUUID
        lock.lock()
        observationCount += 1
        let count = observationCount
        lock.unlock()
        if count <= 1 {
            return TurnObservation(
                thoughtText: thought,
                markdown: "",
                stopVisible: true,
                byteSize: 1,
                replyFromDB: true,
                dbCompletion: .streaming
            )
        }
        if count == 2 {
            return TurnObservation(
                thoughtText: thought,
                markdown: answer,
                stopVisible: true,
                byteSize: 8,
                replyFromDB: true,
                dbCompletion: .streaming
            )
        }
        return TurnObservation(
            thoughtText: thought,
            markdown: answer,
            stopVisible: false,
            byteSize: 8,
            replyFromDB: true,
            dbCompletion: .complete
        )
    }
    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
        _ = chatUUID
        _ = expected
        _ = allow
        return .success    }
    func stopConversation(chatUUID: String) -> Bool {
        _ = chatUUID
        return true
    }
}
