import Darwin
import Foundation

final class BugreportAndDriftTests {
    func runAll() throws {
        try testGeminiCompatibilityBaselineEvaluation()
        try testEnvironmentReportDriftAndNewSignals()
        try testProtoUnknownTopLevelFieldsAndProbeDBOutput()
        try testAXProcessLockInspectStatusIncludingCrossProcessAndSymlink()
        try testPathRedactorBoundariesCaseInsensitiveAndSigningPII()
        try testBugreportDirExcludesSensitiveFilesAndRedactsPII()
        try testBugreportLargeLogTruncationAndNoNewlineGuard()
        try testBugreportZipAndHermeticDoctorBundleAlias()
        try testBugreportRejectsSymlinksOverwritesAndInvalidArguments()
        try testGeminiAppVersionInfoBundleReadAndDisplay()
        try testRuntimeDriftHintPlausibilityAndFormatting()
        try testTurnExecutorRuntimeDriftHintEndToEnd()
    }

    private func makeTempDir(_ name: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    func testGeminiCompatibilityBaselineEvaluation() throws {
        XCTAssertEqual(GeminiCompatibilityBaseline.evaluate(version: "1.159.4.1815"), .verified)
        XCTAssertEqual(GeminiCompatibilityBaseline.evaluate(version: "1.159.5.1849"), .verified)
        XCTAssertEqual(GeminiCompatibilityBaseline.evaluate(version: "v1.159.5.1849-rc1"), .verified)
        XCTAssertEqual(GeminiCompatibilityBaseline.evaluate(version: "1.159.5.1850"), .newer)
        XCTAssertEqual(GeminiCompatibilityBaseline.evaluate(version: "1.160.0"), .newer)
        XCTAssertEqual(GeminiCompatibilityBaseline.evaluate(version: "2.0.0"), .newer)
        XCTAssertEqual(GeminiCompatibilityBaseline.evaluate(version: "1.159.4.1814"), .older)
        XCTAssertEqual(GeminiCompatibilityBaseline.evaluate(version: "1.2.3"), .older)
        // Fallback when short version is nil or unparseable, and prefer finer bundleVersion extension.
        XCTAssertEqual(GeminiCompatibilityBaseline.evaluate(version: nil, bundleVersion: "1.159.5.1849"), .verified)
        XCTAssertEqual(GeminiCompatibilityBaseline.evaluate(version: "dev-build", bundleVersion: "1.159.5.1849"), .verified)
        XCTAssertEqual(GeminiCompatibilityBaseline.evaluate(version: "1.159.4", bundleVersion: "1.159.4.1815"), .verified)
        XCTAssertEqual(GeminiCompatibilityBaseline.evaluate(version: nil, bundleVersion: nil), .unknown)
        XCTAssertEqual(GeminiCompatibilityBaseline.evaluate(version: "dev-build"), .unknown)
    }

    func testEnvironmentReportDriftAndNewSignals() throws {
        // CodeSignatureProbe.classify distinguishes signed (TeamIdentifier), self-signed, adhoc, unknown.
        XCTAssertEqual(CodeSignatureProbe.classify(isAdhoc: true, teamIdentifier: "TEAM123", authority: "Cert"), .adhoc)
        XCTAssertEqual(CodeSignatureProbe.classify(isAdhoc: false, teamIdentifier: "TEAM123", authority: "Apple Development: Test"), .signed)
        XCTAssertEqual(CodeSignatureProbe.classify(isAdhoc: false, teamIdentifier: nil, authority: "Local Self Signed"), .selfSigned)
        XCTAssertEqual(CodeSignatureProbe.classify(isAdhoc: false, teamIdentifier: nil, authority: nil), .unknown)

        var report = EnvironmentReport()
        report.accessibilityTrusted = true
        report.geminiInstalled = true
        report.geminiVersion = "1.160.0.9999"
        report.geminiBundleVersion = "1.160.0.9999"
        report.geminiRunning = true
        report.mainWindow = true
        report.taskMode = false
        report.geminiSignedIn = true
        report.storeReadable = true
        report.keychain = KeychainReadinessReport(state: "authorized")
        report.binarySignature = CodeSignatureInfo(status: .selfSigned, identifier: "gemini-task-acp", authority: "Local Self Signed")
        report.axLockStatus = AXLockStatus(state: "busy", holderPID: 7777, holderOp: "submit")
        report.axControlFingerprint = AXControlFingerprint(
            composer: true,
            taskModeComposer: false,
            sendButton: true,
            stopButton: false,
            modelSelector: true,
            sidebar: true,
            folderButton: false,
            consentCard: false
        )
        report.decryptCheck = DecryptCheckReport(
            ok: true,
            mode: "db",
            alias: "user1",
            storePath: "/Users/alice/Library/Caches/com.google.GeminiMacOS/Gemini/user1/ChatInfo2.store",
            keystoreState: "loaded",
            loadedKeyVersions: [1],
            pk: 10,
            messageIndex: 2,
            keyVersion: 1,
            cipherBytes: 100,
            plainBytes: 80,
            textChars: 12,
            activityBlockCount: 1,
            topLevelVarints: [2: 2],
            error: nil,
            topLevelFieldNumbers: [1, 2, 3, 55],
            unknownTopLevelFields: [55],
            unhandledMessageTreeFields: ["f99:w2:16B"]
        )

        XCTAssertTrue(report.ready)
        XCTAssertTrue(report.overallOK)
        XCTAssertEqual(report.geminiVersionCompatibility, .newer)

        let json = report.jsonObject()
        XCTAssertEqual(json["geminiVersionCompatibility"] as? String, "newer")
        XCTAssertEqual(json["taskMode"] as? Bool, false)
        XCTAssertEqual((json["binarySignature"] as? [String: Any])?["status"] as? String, "self-signed")
        XCTAssertEqual((json["axLockStatus"] as? [String: Any])?["state"] as? String, "busy")
        XCTAssertEqual((json["axLockStatus"] as? [String: Any])?["holderPID"] as? Int, 7777)
        XCTAssertEqual((json["axControlFingerprint"] as? [String: Any])?["composer"] as? Bool, true)
        XCTAssertEqual((json["axControlFingerprint"] as? [String: Any])?["folderButton"] as? Bool, false)
        let decryptJSON = json["decryptCheck"] as? [String: Any]
        XCTAssertEqual((decryptJSON?["unknownTopLevelFields"] as? [NSNumber])?.map(\.uint64Value), [55])
        XCTAssertEqual(decryptJSON?["unhandledMessageTreeFields"] as? [String], ["f99:w2:16B"])

        let en = report.text(locale: .en)
        XCTAssertTrue(en.contains("newer than verified baseline"), en)
        XCTAssertTrue(en.contains("switch Gemini.app to Task mode"), en)
        XCTAssertTrue(en.contains("self-signed without TeamIdentifier"), en)
        XCTAssertTrue(en.contains("pid=7777 op=submit"), en)
        XCTAssertTrue(en.contains("top=[55]"), en)
        XCTAssertTrue(en.contains("f19=[f99:w2:16B]"), en)

        let zh = report.text(locale: .zhHans)
        XCTAssertTrue(zh.contains("高于已验证基线"), zh)
        XCTAssertTrue(zh.contains("切换到任务模式"), zh)
        XCTAssertTrue(zh.contains("自签名证书且无 TeamIdentifier"), zh)
        XCTAssertTrue(zh.contains("pid=7777 op=submit"), zh)
        XCTAssertTrue(zh.contains("协议字段漂移"), zh)
    }

    func testProtoUnknownTopLevelFieldsAndProbeDBOutput() throws {
        let knownOnly: [UInt64] = [1, 2, 3, 4, 5, 9, 10, 13, 16, 19, 21, 22, 25, 26, 27, 28, 29, 31, 32, 38, 39, 41, 46, 47]
        XCTAssertEqual(ChatMessageProto.unknownTopLevelFields(from: knownOnly), [])
        XCTAssertEqual(ChatMessageProto.unknownTopLevelFields(from: [1, 3, 77, 50, 77]), [50, 77])

        let sample = ProbeDBSample(
            sample: 0,
            elapsedMs: 5,
            pk: 12,
            opt: 1,
            messageIndex: 2,
            byteSize: 100,
            rowCount: 1,
            cipherBytes: 90,
            plainBytes: 80,
            textChars: 10,
            activityBlockCount: 0,
            thought19Count: 1,
            thought21Count: 0,
            topLevelVarints: [2: 2],
            error: nil,
            topLevelFieldNumbers: [1, 2, 3, 88],
            unknownTopLevelFields: [88],
            unhandledMessageTreeFields: ["f91:w2:24B"]
        )
        let text = sample.text()
        XCTAssertTrue(text.contains("unkTop=88"), text)
        XCTAssertTrue(text.contains("unkF19=f91:w2:24B"), text)
        let json = sample.jsonObject()
        XCTAssertEqual((json["unknownTopLevelFields"] as? [NSNumber])?.map(\.uint64Value), [88])
        XCTAssertEqual(json["unhandledMessageTreeFields"] as? [String], ["f91:w2:24B"])
    }

    func testAXProcessLockInspectStatusIncludingCrossProcessAndSymlink() throws {
        let root = try makeTempDir("axlock-inspect")
        defer { try? FileManager.default.removeItem(at: root) }
        let lock = AXProcessLock(directory: root)

        // 1. Missing lock file reports idle without creating the lock file.
        let initial = lock.inspectStatus()
        XCTAssertEqual(initial.state, "idle")
        XCTAssertFalse(FileManager.default.fileExists(atPath: lock.lockURL.path))

        // 2. Same-process lock acquisition reports busy.
        let acquired = lock.acquire(op: "unit_probe", timeout: 2)
        guard case .acquired(let guardToken, _) = acquired else {
            XCTFail("expected lock acquisition to succeed")
            return
        }
        let busyInProc = lock.inspectStatus()
        XCTAssertEqual(busyInProc.state, "busy")
        XCTAssertEqual(busyInProc.holderPID, Int(getpid()))
        XCTAssertEqual(busyInProc.holderOp, "unit_probe")
        guardToken.release()
        XCTAssertEqual(lock.inspectStatus().state, "idle")

        // 3. Independent open fd holding LOCK_EX exercises cross-process EWOULDBLOCK + payload parsing.
        let externalFD = open(lock.lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        XCTAssertTrue(externalFD >= 0)
        defer {
            if externalFD >= 0 {
                _ = flock(externalFD, LOCK_UN)
                close(externalFD)
            }
        }
        XCTAssertEqual(flock(externalFD, LOCK_EX | LOCK_NB), 0)
        _ = ftruncate(externalFD, 0)
        let diag = Data("pid=98765 op=external_submit\n".utf8)
        XCTAssertTrue(BridgeLogStore.writeAll(fd: externalFD, data: diag))

        let busyCross = lock.inspectStatus()
        XCTAssertEqual(busyCross.state, "busy")
        XCTAssertEqual(busyCross.holderPID, 98765)
        XCTAssertEqual(busyCross.holderOp, "external_submit")

        _ = flock(externalFD, LOCK_UN)
        XCTAssertEqual(lock.inspectStatus().state, "idle")

        // 4. Symlinked ax-ui.lock returns error without following symlink.
        let symDir = root.appendingPathComponent("sym-lock")
        try FileManager.default.createDirectory(at: symDir, withIntermediateDirectories: true)
        let target = root.appendingPathComponent("target.txt")
        try "pid=1 op=fake\n".write(to: target, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(
            at: symDir.appendingPathComponent(AXProcessLock.lockFileName),
            withDestinationURL: target
        )
        let symLock = AXProcessLock(directory: symDir)
        XCTAssertEqual(symLock.inspectStatus().state, "error")
    }

    func testPathRedactorBoundariesCaseInsensitiveAndSigningPII() throws {
        // Boundary check: home=/Users/al must NOT turn /Users/alice/proj into ~ice/proj!
        let shortHome = "/Users/al"
        let boundaryText = "home=/Users/al/work other=/Users/alice/proj upper=/USERS/Alice/doc enc=file%3A%2F%2F%2FUsers%2Fbob%2Fapp"
        let redactedBoundary = PathRedactor.redactText(boundaryText, homeDirectory: shortHome)
        XCTAssertFalse(redactedBoundary.contains("alice"), redactedBoundary)
        XCTAssertFalse(redactedBoundary.contains("Alice"), redactedBoundary)
        XCTAssertFalse(redactedBoundary.contains("bob"), redactedBoundary)
        XCTAssertFalse(redactedBoundary.contains("~ice"), redactedBoundary)
        XCTAssertTrue(redactedBoundary.contains("home=~/work"), redactedBoundary)
        XCTAssertTrue(redactedBoundary.contains("other=/Users/<USER>/proj"), redactedBoundary)
        XCTAssertTrue(redactedBoundary.contains("upper=/Users/<USER>/doc"), redactedBoundary)
        XCTAssertTrue(redactedBoundary.contains("%2FUsers%2F<USER>%2Fapp"), redactedBoundary)

        // Broad case-insensitive store/data alias redaction + extraAliases.
        let aliasText = "cache=/Users/alice/Library/Caches/com.google.geminimacos/gemini/acct_99 data=/Users/alice/Library/Application Support/com.google.GeminiMacOS/Data/acct_99/auth custom=/tmp/acct_99/db"
        let redactedAlias = PathRedactor.redactText(aliasText, homeDirectory: "/Users/alice", extraAliases: ["acct_99"])
        XCTAssertFalse(redactedAlias.contains("alice"), redactedAlias)
        XCTAssertFalse(redactedAlias.contains("acct_99"), redactedAlias)
        XCTAssertTrue(redactedAlias.contains("com.google.geminimacos/gemini/<ALIAS>"), redactedAlias)
        XCTAssertTrue(redactedAlias.contains("com.google.GeminiMacOS/Data/<ALIAS>/auth"), redactedAlias)

        // Signing authority and teamIdentifier PII redaction in JSON.
        XCTAssertEqual(
            PathRedactor.redactSigningAuthority("Apple Development: Jane Doe (jane@example.com)"),
            "Apple Development: <REDACTED>"
        )
        XCTAssertEqual(
            PathRedactor.redactSigningAuthority("Developer ID Application: Acme Corp (ABC1234567)"),
            "Developer ID Application: <REDACTED>"
        )
        XCTAssertEqual(
            PathRedactor.redactSigningAuthority("My Personal Local Cert"),
            "<REDACTED>"
        )
        let rawJSON: [String: Any] = [
            "alias": "acct_99",
            "connectedFolders": ["/Users/alice/Projects/SecretClient", "/Volumes/Work/Deal2027"],
            "binarySignature": [
                "status": "signed",
                "authority": "Apple Development: Jane Doe (ABC1234567)",
                "teamIdentifier": "ABC1234567",
                "identifier": "gemini-task-acp",
            ],
        ]
        let redactedJSON = PathRedactor.redactJSON(rawJSON, homeDirectory: "/Users/alice") as? [String: Any]
        XCTAssertEqual(redactedJSON?["alias"] as? String, "<ALIAS>")
        XCTAssertEqual(
            redactedJSON?["connectedFolders"] as? [String],
            ["<AUTHORIZED_DIR_1>", "<AUTHORIZED_DIR_2>"]
        )
        let sigJSON = redactedJSON?["binarySignature"] as? [String: Any]
        XCTAssertEqual(sigJSON?["authority"] as? String, "Apple Development: <REDACTED>")
        XCTAssertEqual(sigJSON?["teamIdentifier"] as? String, "<TEAM_ID>")

        // Safe environment allowlist excludes secrets and includes adapter extra keys when supplied.
        let env: [String: String] = [
            "GEMINI_TASK_ACP_LOG_DIR": "/Users/alice/my-logs",
            "GEMINI_TASK_ACP_T3_PROMPT_MODE": "compact",
            "OPENAI_API_KEY": "sk-secret-do-not-capture",
            "GITHUB_TOKEN": "ghp_secret",
            "LANG": "zh_CN.UTF-8",
        ]
        let safeBase = PathRedactor.safeEnvironmentSnapshot(environment: env, homeDirectory: "/Users/alice")
        XCTAssertNil(safeBase["GEMINI_TASK_ACP_T3_PROMPT_MODE"], "Support allowlist must stay client-agnostic")
        XCTAssertNil(safeBase["OPENAI_API_KEY"])
        XCTAssertNil(safeBase["GITHUB_TOKEN"])

        let safeWithAdapter = PathRedactor.safeEnvironmentSnapshot(
            environment: env,
            homeDirectory: "/Users/alice",
            extraAllowedKeys: ClientAdapterRegistry.safeDiagnosticEnvironmentKeys
        )
        XCTAssertEqual(safeWithAdapter["GEMINI_TASK_ACP_LOG_DIR"], "~/my-logs")
        XCTAssertEqual(safeWithAdapter["GEMINI_TASK_ACP_T3_PROMPT_MODE"], "compact")
        XCTAssertEqual(safeWithAdapter["LANG"], "zh_CN.UTF-8")
    }

    func testBugreportDirExcludesSensitiveFilesAndRedactsPII() throws {
        let root = try makeTempDir("bugreport-dir")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state")
        let turnsDir = stateDir.appendingPathComponent("turns")
        let tracesDir = stateDir.appendingPathComponent("traces")
        let mediaDir = stateDir.appendingPathComponent("media")
        let artifactsDir = stateDir.appendingPathComponent("artifacts")
        let tmpInputDir = stateDir.appendingPathComponent("tmp-input")
        for d in [stateDir, turnsDir, tracesDir, mediaDir, artifactsDir, tmpInputDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }

        let bridgeFile = stateDir.appendingPathComponent("bridge.log")
        try "2026-12-25T00:00:00.000Z pid=10 failed path=/Users/alice/workspace\n".write(to: bridgeFile, atomically: true, encoding: .utf8)
        let lastTurnFile = stateDir.appendingPathComponent("last-turn.log")
        try "2026-12-25T00:00:01.000Z +00001ms [engine] turnId=abc obsSeq=0 begin cwd=/Users/alice/proj\n".write(to: lastTurnFile, atomically: true, encoding: .utf8)
        for i in 1...7 {
            let f = turnsDir.appendingPathComponent(String(format: "20261225-00000%d-000-%08x.log", i, i))
            let body = TurnLog.layerLine(
                layer: "engine",
                turnId: String(format: "%08x", i),
                obsSeq: 0,
                event: "begin",
                fields: "session/prompt pid=1 sessionId=s-\(i) chatUUID=c rawPromptLen=0 promptLen=0 replySource=db buffering=line dbSettle=0.0 dbCompleteSettle=0.0"
            )
            try "2026-12-25T00:00:0\(i).000Z +00000ms \(body)\n".write(to: f, atomically: true, encoding: .utf8)
        }

        // Sensitive files that MUST NEVER be included in the bundle.
        try "SECRET_TRACE_PLAINTEXT".write(to: tracesDir.appendingPathComponent("t1.jsonl"), atomically: true, encoding: .utf8)
        try "SECRET_LAST_TRACE".write(to: stateDir.appendingPathComponent("last-trace.jsonl"), atomically: true, encoding: .utf8)
        try "[{\"title\":\"SECRET_CHAT_TITLE\"}]".write(to: stateDir.appendingPathComponent("sessions.json"), atomically: true, encoding: .utf8)
        try "SECRET_IMAGE_BYTES".write(to: mediaDir.appendingPathComponent("deadbeef12345678.png"), atomically: true, encoding: .utf8)
        try "<html>SECRET_ARTIFACT</html>".write(to: artifactsDir.appendingPathComponent("deadbeef12345678.html"), atomically: true, encoding: .utf8)
        try "SECRET_TMP_INPUT".write(to: tmpInputDir.appendingPathComponent("input-12345678-deadbeef12345678.png"), atomically: true, encoding: .utf8)
        try "{\"models\":[\"SECRET_CACHE\"]}".write(to: stateDir.appendingPathComponent("model-picker-cache.json"), atomically: true, encoding: .utf8)

        let outDir = root.appendingPathComponent("out-bundle")
        var decryptCalled = false
        var stdoutData = Data()
        let report = Self.sampleReport(home: "/Users/alice")
        let env: [String: String] = [
            "GEMINI_TASK_ACP_STATE_DIR": stateDir.path,
            "GEMINI_TASK_ACP_LOG_DIR": stateDir.path,
            "GEMINI_TASK_ACP_BRIDGE_LOG": bridgeFile.path,
            "SUPER_SECRET_TOKEN": "tok-should-never-appear",
        ]

        let code = BugreportCommand.run(
            ["--dir", "--turns", "3", "--out", outDir.path, "--json"],
            healthProvider: { report },
            decryptCheckProvider: {
                decryptCalled = true
                return Self.sampleDecryptReport()
            },
            environment: env,
            homeDirectory: "/Users/alice",
            locale: .en,
            writeStdout: { stdoutData.append($0) }
        )

        XCTAssertEqual(code, 0)
        XCTAssertFalse(decryptCalled, "bugreport must NOT touch Keychain unless --check-decrypt is passed")

        // Verify directory and file permissions on --dir output.
        var st = stat()
        XCTAssertEqual(lstat(outDir.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o700)
        XCTAssertEqual(lstat(outDir.appendingPathComponent("doctor.json").path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)
        XCTAssertEqual(lstat(outDir.appendingPathComponent("turns").path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o700)

        let summaryJSON = try JSONSerialization.jsonObject(with: stdoutData) as? [String: Any]
        XCTAssertEqual(summaryJSON?["ok"] as? Bool, true)
        XCTAssertEqual(summaryJSON?["format"] as? String, "dir")
        let included = (summaryJSON?["included"] as? [String]) ?? []
        let includedTurns = included.filter { $0.hasPrefix("turns/") }
        XCTAssertEqual(includedTurns.count, 3)

        let enumerator = FileManager.default.enumerator(atPath: outDir.path)
        var allRelativePaths: [String] = []
        while let rel = enumerator?.nextObject() as? String {
            allRelativePaths.append(rel)
            let full = outDir.appendingPathComponent(rel)
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: full.path, isDirectory: &isDir), !isDir.boolValue {
                let text = try String(contentsOf: full, encoding: .utf8)
                XCTAssertFalse(text.contains("alice"), "username leaked in \(rel): \(text)")
                XCTAssertFalse(text.contains("alias_real_user"), "alias leaked in \(rel): \(text)")
                XCTAssertFalse(text.contains("my-app"), "authorized workspace name leaked in \(rel): \(text)")
                XCTAssertFalse(text.contains("Jane Doe"), "signing authority PII leaked in \(rel): \(text)")
                XCTAssertFalse(text.contains("TEAM123"), "teamIdentifier leaked in \(rel): \(text)")
                XCTAssertFalse(text.contains("SECRET_"), "excluded secret leaked in \(rel): \(text)")
                XCTAssertFalse(text.contains("tok-should-never-appear"), "env secret leaked in \(rel): \(text)")
            }
        }
        XCTAssertFalse(allRelativePaths.contains { $0.contains("traces") || $0.contains("sessions.json") || $0.contains("media") || $0.contains("artifacts") })
    }

    func testBugreportLargeLogTruncationAndNoNewlineGuard() throws {
        let root = try makeTempDir("bugreport-large-log")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)

        // Case 1: >512 KiB with newlines keeps aligned redacted tail.
        let bigBridge = stateDir.appendingPathComponent("bridge.log")
        var lines = ""
        for i in 0..<8000 {
            lines += "2026-12-25T00:00:00.000Z pid=1 line=\(i) path=/Users/alice/dir\(i) " + String(repeating: "x", count: 40) + "\n"
        }
        XCTAssertTrue(lines.utf8.count > BugreportCommand.maxSingleLogReadBytes)
        try lines.write(to: bigBridge, atomically: true, encoding: .utf8)

        // Case 2: >512 KiB single line with NO newline emits safe static notice (never raw mid-UTF-8 / unredacted slice).
        let bigNoNewline = stateDir.appendingPathComponent("last-turn.log")
        let hugeLine = String(repeating: "/Users/alice/测", count: 45_000)
        XCTAssertTrue(hugeLine.utf8.count > BugreportCommand.maxSingleLogReadBytes)
        try hugeLine.write(to: bigNoNewline, atomically: true, encoding: .utf8)

        let outDir = root.appendingPathComponent("out-large")
        let code = BugreportCommand.run(
            ["--dir", "--out", outDir.path, "--json"],
            healthProvider: { Self.sampleReport(home: "/Users/alice") },
            decryptCheckProvider: { Self.sampleDecryptReport() },
            environment: [
                "GEMINI_TASK_ACP_STATE_DIR": stateDir.path,
                "GEMINI_TASK_ACP_LOG_DIR": stateDir.path,
                "GEMINI_TASK_ACP_BRIDGE_LOG": bigBridge.path,
            ],
            homeDirectory: "/Users/alice",
            writeStdout: { _ in }
        )
        XCTAssertEqual(code, 0)

        let bridgeOut = try String(contentsOf: outDir.appendingPathComponent("bridge.log"), encoding: .utf8)
        XCTAssertFalse(bridgeOut.contains("alice"), "username leaked in truncated bridge.log")
        XCTAssertTrue(bridgeOut.hasPrefix("2026-12-25T00:00:00.000Z pid=1 line="), "truncated bridge.log must start on clean line boundary")
        XCTAssertTrue(bridgeOut.contains("line=7999"), "newest line must survive truncation")

        let turnOut = try String(contentsOf: outDir.appendingPathComponent("last-turn.log"), encoding: .utf8)
        XCTAssertEqual(turnOut, BugreportCommand.truncatedLineNotice)
        XCTAssertFalse(turnOut.contains("alice"))
    }

    func testBugreportZipAndHermeticDoctorBundleAlias() throws {
        let root = try makeTempDir("bugreport-zip")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        let zipOut = root.appendingPathComponent("diag.zip")

        let hermeticEnv: [String: String] = [
            "GEMINI_TASK_ACP_STATE_DIR": stateDir.path,
            "GEMINI_TASK_ACP_LOG_DIR": stateDir.path,
            "GEMINI_TASK_ACP_BRIDGE_LOG": "off",
        ]

        var decryptCalled = false
        var stdoutData = Data()
        let code = BugreportCommand.run(
            ["--out", zipOut.path, "--check-decrypt"],
            healthProvider: { Self.sampleReport(home: "/Users/alice") },
            decryptCheckProvider: {
                decryptCalled = true
                return Self.sampleDecryptReport()
            },
            environment: hermeticEnv,
            homeDirectory: "/Users/alice",
            locale: .zhHans,
            writeStdout: { stdoutData.append($0) }
        )
        XCTAssertEqual(code, 0)
        XCTAssertTrue(decryptCalled)
        XCTAssertTrue(FileManager.default.fileExists(atPath: zipOut.path))

        var st = stat()
        XCTAssertEqual(lstat(zipOut.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600, "zip bundle must be 0600")

        let outText = String(data: stdoutData, encoding: .utf8) ?? ""
        XCTAssertTrue(outText.contains("已包含"), outText)
        XCTAssertTrue(outText.contains("已排除"), outText)

        // Extract zip and verify no __MACOSX AppleDouble entries and redacted doctor.json.
        let extracted = root.appendingPathComponent("extracted")
        try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", zipOut.path, extracted.path]
        try ditto.run()
        ditto.waitUntilExit()
        XCTAssertEqual(ditto.terminationStatus, 0)

        let topDirs = try FileManager.default.contentsOfDirectory(atPath: extracted.path)
        XCTAssertFalse(topDirs.contains("__MACOSX"), "ditto --norsrc must not emit __MACOSX")
        XCTAssertEqual(topDirs.count, 1)
        let inner = extracted.appendingPathComponent(topDirs[0])
        let doctorText = try String(contentsOf: inner.appendingPathComponent("doctor.json"), encoding: .utf8)
        XCTAssertTrue(doctorText.contains("\"unknownTopLevelFields\""), doctorText)
        XCTAssertFalse(doctorText.contains("alice"), doctorText)
        XCTAssertFalse(doctorText.contains("Jane Doe"), doctorText)
        XCTAssertFalse(doctorText.contains("TEAM123"), doctorText)

        // Pure `doctor` rejects removed `--bundle` flag with exit code 2 without creating a file.
        let aliasZip = root.appendingPathComponent("from-doctor.zip")
        let aliasCode = DoctorCommand.run(
            ["--bundle", aliasZip.path, "--json"],
            healthProvider: { Self.sampleReport(home: "/Users/alice") },
            environment: hermeticEnv,
            homeDirectory: "/Users/alice",
            locale: .en,
            writeStdout: { _ in }
        )
        XCTAssertEqual(aliasCode, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: aliasZip.path))
    }

    func testBugreportRejectsSymlinksOverwritesAndInvalidArguments() throws {
        let root = try makeTempDir("bugreport-guards")
        defer { try? FileManager.default.removeItem(at: root) }
        let env = ["GEMINI_TASK_ACP_BRIDGE_LOG": "off", "GEMINI_TASK_ACP_STATE_DIR": root.path]

        // Invalid bugreport and doctor --bundle arguments return exit code 2.
        XCTAssertEqual(
            BugreportCommand.run(
                ["--turns", "99"],
                healthProvider: { EnvironmentReport() },
                decryptCheckProvider: { Self.sampleDecryptReport() },
                environment: env,
                writeStdout: { _ in }
            ),
            2
        )
        XCTAssertEqual(
            BugreportCommand.run(
                ["--unknown"],
                healthProvider: { EnvironmentReport() },
                decryptCheckProvider: { Self.sampleDecryptReport() },
                environment: env,
                writeStdout: { _ in }
            ),
            2
        )
        XCTAssertEqual(
            BugreportCommand.run(
                ["--out", "--json"],
                healthProvider: { EnvironmentReport() },
                decryptCheckProvider: { Self.sampleDecryptReport() },
                environment: env,
                writeStdout: { _ in }
            ),
            2
        )
        XCTAssertEqual(
            DoctorCommand.run(
                ["--bundle="],
                healthProvider: { EnvironmentReport() },
                environment: env,
                writeStdout: { _ in }
            ),
            2
        )
        XCTAssertEqual(
            DoctorCommand.run(
                ["--bundle", "   "],
                healthProvider: { EnvironmentReport() },
                environment: env,
                writeStdout: { _ in }
            ),
            2
        )

        // Symlink output zip target must be rejected without touching the victim file.
        let victim = root.appendingPathComponent("victim.txt")
        try "DO_NOT_OVERWRITE".write(to: victim, atomically: true, encoding: .utf8)
        let symZip = root.appendingPathComponent("evil.zip")
        try FileManager.default.createSymbolicLink(at: symZip, withDestinationURL: victim)
        let code = BugreportCommand.run(
            ["--out", symZip.path],
            healthProvider: { EnvironmentReport() },
            decryptCheckProvider: { Self.sampleDecryptReport() },
            environment: env,
            writeStdout: { _ in }
        )
        XCTAssertEqual(code, 1)
        XCTAssertEqual(try String(contentsOf: victim, encoding: .utf8), "DO_NOT_OVERWRITE")

        // --dir must refuse to overwrite an existing regular file or symlink.
        let existingFile = root.appendingPathComponent("already-exists")
        try "KEEP_ME".write(to: existingFile, atomically: true, encoding: .utf8)
        XCTAssertEqual(
            BugreportCommand.run(
                ["--dir", "--out", existingFile.path],
                healthProvider: { EnvironmentReport() },
                decryptCheckProvider: { Self.sampleDecryptReport() },
                environment: env,
                writeStdout: { _ in }
            ),
            1
        )
        XCTAssertEqual(try String(contentsOf: existingFile, encoding: .utf8), "KEEP_ME")

        let symDir = root.appendingPathComponent("sym-out-dir")
        try FileManager.default.createSymbolicLink(at: symDir, withDestinationURL: victim)
        XCTAssertEqual(
            BugreportCommand.run(
                ["--dir", "--out", symDir.path],
                healthProvider: { EnvironmentReport() },
                decryptCheckProvider: { Self.sampleDecryptReport() },
                environment: env,
                writeStdout: { _ in }
            ),
            1
        )
        XCTAssertEqual(try String(contentsOf: victim, encoding: .utf8), "DO_NOT_OVERWRITE")

        // Symlinked bridge.log is skipped cleanly without leaking symlink target.
        let stateDir = root.appendingPathComponent("sym-state")
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        let symBridge = stateDir.appendingPathComponent("bridge.log")
        try FileManager.default.createSymbolicLink(at: symBridge, withDestinationURL: victim)
        let outDir = root.appendingPathComponent("sym-out")
        let symCode = BugreportCommand.run(
            ["--dir", "--out", outDir.path, "--json"],
            healthProvider: { EnvironmentReport() },
            decryptCheckProvider: { Self.sampleDecryptReport() },
            environment: [
                "GEMINI_TASK_ACP_STATE_DIR": stateDir.path,
                "GEMINI_TASK_ACP_LOG_DIR": stateDir.path,
                "GEMINI_TASK_ACP_BRIDGE_LOG": symBridge.path,
            ],
            writeStdout: { _ in }
        )
        XCTAssertEqual(symCode, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: outDir.appendingPathComponent("bridge.log").path))
    }

    func testGeminiAppVersionInfoBundleReadAndDisplay() throws {
        // displayVersion avoids redundant duplication when build extends short version.
        XCTAssertEqual(
            GeminiAppVersionInfo(version: "1.160.0", bundleVersion: "1.160.0.1234").displayVersion,
            "1.160.0.1234"
        )
        XCTAssertEqual(
            GeminiAppVersionInfo(version: "1.160.0.1234", bundleVersion: "1.160.0.1234").displayVersion,
            "1.160.0.1234"
        )
        XCTAssertEqual(
            GeminiAppVersionInfo(version: "1.160.0", bundleVersion: "9999").displayVersion,
            "1.160.0 (9999)"
        )
        // Delimiter boundary check: "1.160.10" does NOT extend "1.160.1".
        XCTAssertEqual(
            GeminiAppVersionInfo(version: "1.160.1", bundleVersion: "1.160.10").displayVersion,
            "1.160.1 (1.160.10)"
        )
        XCTAssertEqual(
            GeminiAppVersionInfo(version: "1.160.0", bundleVersion: nil).displayVersion,
            "1.160.0"
        )
        XCTAssertEqual(
            GeminiAppVersionInfo(version: nil, bundleVersion: "1.160.0.1234").displayVersion,
            "1.160.0.1234"
        )

        // readFromAppBundle observes in-place Info.plist changes without Bundle cache staleness.
        let root = try makeTempDir("gemini-bundle-info")
        defer { try? FileManager.default.removeItem(at: root) }
        let appURL = root.appendingPathComponent("Gemini.app")
        let contentsURL = appURL.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contentsURL, withIntermediateDirectories: true)
        let plistURL = contentsURL.appendingPathComponent("Info.plist")

        let initialPlist: [String: Any] = [
            "CFBundleShortVersionString": "1.159.5",
            "CFBundleVersion": "1.159.5.1849",
        ]
        try PropertyListSerialization.data(fromPropertyList: initialPlist, format: .xml, options: 0)
            .write(to: plistURL)
        let first = GeminiAppVersionInfo.readFromAppBundle(at: appURL)
        XCTAssertEqual(first?.version, "1.159.5")
        XCTAssertEqual(first?.bundleVersion, "1.159.5.1849")
        XCTAssertEqual(first?.compatibility, .verified)

        let upgradedPlist: [String: Any] = [
            "CFBundleShortVersionString": "1.160.1",
            "CFBundleVersion": "1.160.1.2000",
        ]
        try PropertyListSerialization.data(fromPropertyList: upgradedPlist, format: .xml, options: 0)
            .write(to: plistURL)
        let second = GeminiAppVersionInfo.readFromAppBundle(at: appURL)
        XCTAssertEqual(second?.version, "1.160.1")
        XCTAssertEqual(second?.bundleVersion, "1.160.1.2000")
        XCTAssertEqual(second?.compatibility, .newer)

        // Removing Info.plist returns nil even if Foundation's Bundle cache was populated earlier.
        _ = Bundle(url: appURL)?.infoDictionary
        try FileManager.default.removeItem(at: plistURL)
        XCTAssertNil(GeminiAppVersionInfo.readFromAppBundle(at: appURL))
    }

    func testRuntimeDriftHintPlausibilityAndFormatting() throws {
        // Non-drift environment/user/input errors should never get a version drift warning.
        let nonDriftKinds: [RuntimeErrorKind] = [
            .accessibilityDenied,
            .notSignedIn,
            .appNotRunning,
            .noMainWindow,
            .screenLocked,
            .displayAsleep,
            .imageInputInvalid(detail: "bad image"),
            .axLockTimeout(seconds: 30),
            .axLockCancelled,
        ]
        for kind in nonDriftKinds {
            XCTAssertFalse(
                GeminiRuntimeDriftHint.isDriftPlausible(kind: kind, invariantMessage: nil),
                "expected \(kind) to be non-drift"
            )
        }
        XCTAssertFalse(
            GeminiRuntimeDriftHint.isDriftPlausible(kind: nil, invariantMessage: "Both prompt and image attachments are empty")
        )
        XCTAssertFalse(
            GeminiRuntimeDriftHint.isDriftPlausible(
                kind: nil,
                invariantMessage: "permission click blocked (host-level-allow-blocked); please handle it manually in Gemini.app"
            )
        )
        // Local Keychain denial / unavailability and AX lock errno failures are NOT drift-plausible.
        for localMsg in [
            "DB reply read failed: Keychain access denied (-128)",
            "DB reply read failed: Keychain interaction not allowed (-25308)",
            "DB reply read failed: Keychain item not found",
            "DB reply read failed: Keychain error (-25293)",
            "DB reply temporarily unavailable: keystore disabled",
            "Failed to acquire AX process lock (errno=13)",
            "Failed to write image file URL to clipboard",
        ] {
            XCTAssertFalse(
                GeminiRuntimeDriftHint.isDriftPlausible(kind: nil, invariantMessage: localMsg),
                "expected non-drift for: \(localMsg)"
            )
        }
        XCTAssertFalse(GeminiRuntimeDriftHint.isDriftPlausible(kind: .dbReplyReadFailed(reason: "Keychain access denied (-128)"), invariantMessage: nil))
        XCTAssertFalse(GeminiRuntimeDriftHint.isDriftPlausible(kind: .dbReplyUnavailable(reason: "Keychain interaction not allowed (-25308)"), invariantMessage: nil))
        // Keystore wire-format errors remain drift-plausible.
        XCTAssertTrue(GeminiRuntimeDriftHint.isDriftPlausible(kind: .dbReplyReadFailed(reason: "malformed keystore"), invariantMessage: nil))
        XCTAssertTrue(GeminiRuntimeDriftHint.isDriftPlausible(kind: nil, invariantMessage: "DB reply read failed: invalid keystore magic"))
        // Local-state permission click resolve reasons are NOT drift-plausible; AX UI reasons ARE.
        for nonDriftReason in ["no-app", "screen-locked", "display-asleep", "no-window", "ax-lock-timeout", "ax-lock-failed", "host-level-allow-blocked"] {
            XCTAssertFalse(GeminiRuntimeDriftHint.isDriftPlausiblePermissionClickReason(nonDriftReason))
        }
        XCTAssertTrue(GeminiRuntimeDriftHint.isDriftPlausiblePermissionClickReason("card-not-found"))
        XCTAssertTrue(GeminiRuntimeDriftHint.isDriftPlausiblePermissionClickReason("button-not-found"))

        // Log token sanitizer flattens spaces, tabs, newlines, and control chars.
        XCTAssertEqual(TurnFailureAnnotator.sanitizeLogToken("1.160.0\n(9999)\t\r"), "1.160.0_(9999)")

        // AX control, DB/protobuf, and send-binding errors ARE drift-plausible.
        let driftKinds: [RuntimeErrorKind] = [
            .newChatNotFound,
            .modelUnavailable(requested: "Pro", current: "Flash"),
            .maybeSent,
            .dbSendFailed,
            .dbReplyUnavailable(reason: "decrypt"),
            .dbReplyReadFailed(reason: "proto"),
            .dbBaselineInvalid,
        ]
        for kind in driftKinds {
            XCTAssertTrue(
                GeminiRuntimeDriftHint.isDriftPlausible(kind: kind, invariantMessage: nil),
                "expected \(kind) to be drift-plausible"
            )
        }
        XCTAssertTrue(GeminiRuntimeDriftHint.isDriftPlausible(kind: nil, invariantMessage: "Task input box not found"))
        XCTAssertTrue(GeminiRuntimeDriftHint.isDriftPlausible(kind: nil, invariantMessage: "Timed out waiting for first assistant response row in Gemini DB (no-assistant-row-timeout)"))

        // Verified and unknown versions produce no annotation.
        XCTAssertNil(GeminiRuntimeDriftHint.annotate(
            message: "Task input box not found",
            errorData: nil,
            versionInfo: GeminiAppVersionInfo(version: "1.159.5.1849", bundleVersion: nil),
            locale: .en
        ))
        XCTAssertNil(GeminiRuntimeDriftHint.annotate(
            message: "Task input box not found",
            errorData: nil,
            versionInfo: GeminiAppVersionInfo(version: "dev-build", bundleVersion: nil),
            locale: .en
        ))

        // Newer version produces EN + ZH hint and preserves existing errorData keys.
        let newer = GeminiAppVersionInfo(version: "1.160.0", bundleVersion: "1.160.0.2100")
        let enNewer = GeminiRuntimeDriftHint.annotate(
            message: "MAYBE_SENT: failed",
            errorData: ["code": "MAYBE_SENT", "maybeSent": true],
            versionInfo: newer,
            locale: .en
        )
        XCTAssertEqual(enNewer?.compatibility, .newer)
        XCTAssertTrue(enNewer?.message.contains("MAYBE_SENT: failed") == true)
        XCTAssertTrue(enNewer?.message.contains("1.160.0.2100") == true)
        XCTAssertTrue(enNewer?.message.contains("newer than the verified baseline") == true)
        XCTAssertTrue(enNewer?.message.contains("\(Product.name) bugreport") == true)
        XCTAssertEqual(enNewer?.errorData?["code"] as? String, "MAYBE_SENT")
        XCTAssertEqual(enNewer?.errorData?["maybeSent"] as? Bool, true)
        let driftDict = enNewer?.errorData?["geminiVersionDrift"] as? [String: Any]
        XCTAssertEqual(driftDict?["compatibility"] as? String, "newer")
        XCTAssertEqual(driftDict?["installedVersion"] as? String, "1.160.0.2100")
        XCTAssertEqual(driftDict?["verifiedBaseline"] as? String, GeminiCompatibilityBaseline.verifiedRangeLabel)

        let zhNewer = GeminiRuntimeDriftHint.annotate(
            message: "没有找到任务输入框",
            errorData: nil,
            versionInfo: newer,
            locale: .zhHans
        )
        XCTAssertTrue(zhNewer?.message.contains("高于已验证基线") == true)
        XCTAssertTrue(zhNewer?.message.contains("\(Product.name) bugreport") == true)

        // Older version produces older-version hint.
        let older = GeminiAppVersionInfo(version: "1.158.0.100", bundleVersion: nil)
        let enOlder = GeminiRuntimeDriftHint.annotate(
            message: "Task input box not found",
            errorData: nil,
            versionInfo: older,
            locale: .en
        )
        XCTAssertEqual(enOlder?.compatibility, .older)
        XCTAssertTrue(enOlder?.message.contains("older than the verified baseline") == true)
        let zhOlder = GeminiRuntimeDriftHint.annotate(
            message: "没有找到任务输入框",
            errorData: nil,
            versionInfo: older,
            locale: .zhHans
        )
        XCTAssertTrue(zhOlder?.message.contains("低于已验证基线") == true)
    }

    func testTurnExecutorRuntimeDriftHintEndToEnd() throws {
        final class DriftStubDriver: AgentDriver {
            let pollInterval: TimeInterval = 0.01
            var versionInfo: GeminiAppVersionInfo?
            var submitError: Error?
            var nextObservation: TurnObservation = TurnObservation(markdown: "", stopVisible: true, byteSize: 0)
            var resolveResult: ToolCardResolveResult = .failure("card-not-found")

            func health() -> EnvironmentReport { EnvironmentReport() }
            func geminiVersionInfo() -> GeminiAppVersionInfo? { versionInfo }
            func currentModelName() -> String? { "Neon" }
            func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
                if let submitError { throw submitError }
                return existingChatUUID.isEmpty ? "chat-drift-test" : existingChatUUID
            }
            func observation(chatUUID: String) -> TurnObservation { nextObservation }
            func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
                resolveResult
            }
            func stopConversation(chatUUID: String) -> Bool { true }
        }

        final class NullTransport: AcpTransport {
            var outputClosed: Bool { false }
            var permissionReply: [String: Any]? = nil
            func readMessage() -> [String: Any]? { nil }
            func deliverIfResponse(_ message: [String: Any]) -> Bool { false }
            @discardableResult func respond(id: Any, result: Any) -> FrameWriteResult { .complete }
            @discardableResult func respondError(id: Any, code: Int, message: String) -> FrameWriteResult { .complete }
            @discardableResult func respondError(id: Any, code: Int, message: String, data: [String: Any]?) -> FrameWriteResult { respondError(id: id, code: code, message: message) }
            @discardableResult func notify(method: String, params: [String: Any]) -> FrameWriteResult { .complete }
            func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval) -> [String: Any]? {
                permissionReply
            }

            func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval, control: TurnControl?, onWritten: (() -> Void)?) -> [String: Any]? { onWritten?(); return sendReverseRequest(method: method, params: params, timeout: timeout) }
}

        final class StubHost: TurnExecutionHost {
            func currentAdapter() -> ClientAdapter { GenericClientAdapter() }
            func beginTurnLifecycle(sessionId: String) {}
            func recordTurnChatUUID(sessionId: String, chatUUID: String) {}
            func completeTurnLifecycle(sessionId: String) -> (shouldRelease: Bool, trackedChatUUID: String) { (false, "") }
        }

        let root = try makeTempDir("runtime-drift-e2e")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state")
        let logDir = root.appendingPathComponent("logs")
        let sessions = SessionStore(directory: stateDir, environment: [:])
        let turnLog = TurnLog(environment: [:], directory: logDir.path)
        let record = SessionRecord(
            sessionId: "sess-drift",
            chatUUID: "",
            cwd: "/tmp",
            mountDir: nil,
            model: "",
            requestedModel: nil,
            title: "",
            createdAt: 0,
            updatedAt: 0,
            turnCount: 0
        )
        sessions.upsert(record)
        let host = StubHost()

        // 1. Send failure with drift-plausible AX error + newer Gemini.app -> annotated + logged.
        do {
            let driver = DriftStubDriver()
            driver.versionInfo = GeminiAppVersionInfo(version: "1.160.0", bundleVersion: "1.160.0.9999")
            driver.submitError = DriverError(message: "Task input box not found", maybeSent: true, kind: .maybeSent)
            let executor = TurnExecutor(
                driver: driver,
                sessions: sessions,
                transport: NullTransport(),
                turnLog: turnLog,
                environmentOverride: ["LANG": "en_US.UTF-8"]
            )
            let outcome = executor.runTurn(host: host, record: record, text: "hello", control: TurnControl())
            XCTAssertTrue(outcome.failure?.contains("Task input box not found") == true)
            XCTAssertTrue(outcome.failure?.contains("1.160.0.9999") == true)
            XCTAssertTrue(outcome.failure?.contains("newer than the verified baseline") == true)
            XCTAssertEqual(outcome.errorData?["code"] as? String, "MAYBE_SENT")
            let drift = outcome.errorData?["geminiVersionDrift"] as? [String: Any]
            XCTAssertEqual(drift?["compatibility"] as? String, "newer")
            let logText = (try? String(contentsOfFile: turnLog.path, encoding: .utf8)) ?? ""
            XCTAssertTrue(logText.contains("version_drift_hint "), logText)
            XCTAssertTrue(logText.contains("failure=send_prompt"), logText)
        }

        // 2. Send failure with non-drift error (accessibilityDenied) + newer Gemini.app -> NO hint.
        do {
            let driver = DriftStubDriver()
            driver.versionInfo = GeminiAppVersionInfo(version: "1.160.0.9999", bundleVersion: nil)
            driver.submitError = DriverError(message: "Accessibility permission is not granted", kind: .accessibilityDenied)
            let executor = TurnExecutor(
                driver: driver,
                sessions: sessions,
                transport: NullTransport(),
                turnLog: turnLog,
                environmentOverride: ["LANG": "en_US.UTF-8"]
            )
            let outcome = executor.runTurn(host: host, record: record, text: "hello", control: TurnControl())
            XCTAssertEqual(outcome.failure, "Accessibility permission is not granted")
            XCTAssertNil(outcome.errorData?["geminiVersionDrift"])
        }

        // 3. Observation DB decrypt error + newer Gemini.app in zh-Hans -> localized ZH drift hint.
        do {
            let driver = DriftStubDriver()
            driver.versionInfo = GeminiAppVersionInfo(version: "1.160.2.100", bundleVersion: nil)
            driver.nextObservation = TurnObservation(
                markdown: "",
                stopVisible: false,
                byteSize: 0,
                error: "DB reply read failed: bad proto"
            )
            let executor = TurnExecutor(
                driver: driver,
                sessions: sessions,
                transport: NullTransport(),
                turnLog: turnLog,
                environmentOverride: ["LANG": "zh_CN.UTF-8", "GEMINI_TASK_ACP_ERROR_GRACE": "0"]
            )
            let outcome = executor.runTurn(host: host, record: record, text: "hello", control: TurnControl())
            XCTAssertTrue(outcome.failure?.contains("DB 回复读取失败: bad proto") == true, outcome.failure ?? "nil")
            XCTAssertTrue(outcome.failure?.contains("高于已验证基线") == true, outcome.failure ?? "nil")
            XCTAssertEqual((outcome.errorData?["geminiVersionDrift"] as? [String: Any])?["compatibility"] as? String, "newer")
        }

        // 4. Observation error + verified Gemini.app -> NO drift hint.
        do {
            let driver = DriftStubDriver()
            driver.versionInfo = GeminiAppVersionInfo(version: "1.159.5.1849", bundleVersion: nil)
            driver.nextObservation = TurnObservation(
                markdown: "",
                stopVisible: false,
                byteSize: 0,
                error: "DB reply read failed: bad proto"
            )
            let executor = TurnExecutor(
                driver: driver,
                sessions: sessions,
                transport: NullTransport(),
                turnLog: turnLog,
                environmentOverride: ["LANG": "en_US.UTF-8", "GEMINI_TASK_ACP_ERROR_GRACE": "0"]
            )
            let outcome = executor.runTurn(host: host, record: record, text: "hello", control: TurnControl())
            XCTAssertEqual(outcome.failure, "DB reply read failed: bad proto")
            XCTAssertNil(outcome.errorData)
        }

        // 5. Turn timeout + older Gemini.app -> older-version drift hint.
        do {
            let driver = DriftStubDriver()
            driver.versionInfo = GeminiAppVersionInfo(version: "1.158.1.500", bundleVersion: nil)
            driver.nextObservation = TurnObservation(markdown: "", stopVisible: true, byteSize: 0)
            let executor = TurnExecutor(
                driver: driver,
                sessions: sessions,
                transport: NullTransport(),
                turnLog: turnLog,
                environmentOverride: ["LANG": "en_US.UTF-8", "GEMINI_TASK_ACP_TURN_TIMEOUT": "0.05"]
            )
            let outcome = executor.runTurn(host: host, record: record, text: "hello", control: TurnControl())
            XCTAssertTrue(outcome.failure?.contains("older than the verified baseline") == true, outcome.failure ?? "nil")
            XCTAssertEqual((outcome.errorData?["geminiVersionDrift"] as? [String: Any])?["compatibility"] as? String, "older")
        }

        // 6. Permission click failure + newer Gemini.app -> drift hint attached.
        do {
            let driver = DriftStubDriver()
            driver.versionInfo = GeminiAppVersionInfo(version: "1.161.0.1", bundleVersion: nil)
            let approval = ApprovalRequest(
                kind: "tool",
                title: "Run tool",
                target: "test-tool",
                identity: "approval-1",
                allowLabel: "Allow",
                denyLabel: "Deny"
            )
            driver.nextObservation = TurnObservation(
                markdown: "",
                stopVisible: true,
                byteSize: 0,
                approval: approval,
                origin: .assistant
            )
            driver.resolveResult = .failure("card-not-found")
            let transport = NullTransport()
            transport.permissionReply = ["result": ["outcome": ["outcome": "selected", "optionId": "allow-once"]]]
            let executor = TurnExecutor(
                driver: driver,
                sessions: sessions,
                transport: transport,
                turnLog: turnLog,
                environmentOverride: ["LANG": "en_US.UTF-8"]
            )
            let fastRetry = ApprovalClickRetryPolicy(
                maxPollRounds: 1,
                pollBackoff: 0,
                intraRoundAttempts: 1,
                intraRoundDelay: 0
            )
            let outcome = executor.runTurn(
                host: host,
                record: record,
                text: "hello",
                control: TurnControl(),
                approvalClickRetryPolicy: fastRetry
            )
            XCTAssertTrue(outcome.failure?.contains("failed to click the allow button") == true, outcome.failure ?? "nil")
            XCTAssertTrue(outcome.failure?.contains("newer than the verified baseline") == true, outcome.failure ?? "nil")
            XCTAssertEqual((outcome.errorData?["geminiVersionDrift"] as? [String: Any])?["compatibility"] as? String, "newer")
        }

        // 7. Permission click failure caused by local state (screen-locked) + newer Gemini.app -> NO drift hint.
        do {
            let driver = DriftStubDriver()
            driver.versionInfo = GeminiAppVersionInfo(version: "1.161.0.1", bundleVersion: nil)
            let approval = ApprovalRequest(
                kind: "tool",
                title: "Run tool",
                target: "test-tool",
                identity: "approval-2",
                allowLabel: "Allow",
                denyLabel: "Deny"
            )
            driver.nextObservation = TurnObservation(
                markdown: "",
                stopVisible: true,
                byteSize: 0,
                approval: approval,
                origin: .assistant
            )
            driver.resolveResult = .failure("screen-locked")
            let transport = NullTransport()
            transport.permissionReply = ["result": ["outcome": ["outcome": "selected", "optionId": "allow-once"]]]
            let executor = TurnExecutor(
                driver: driver,
                sessions: sessions,
                transport: transport,
                turnLog: turnLog,
                environmentOverride: ["LANG": "en_US.UTF-8"]
            )
            let fastRetry = ApprovalClickRetryPolicy(
                maxPollRounds: 1,
                pollBackoff: 0,
                intraRoundAttempts: 1,
                intraRoundDelay: 0
            )
            let outcome = executor.runTurn(
                host: host,
                record: record,
                text: "hello",
                control: TurnControl(),
                approvalClickRetryPolicy: fastRetry
            )
            XCTAssertTrue(outcome.failure?.contains("failed to click the allow button") == true, outcome.failure ?? "nil")
            XCTAssertFalse(outcome.failure?.contains("verified baseline") == true, outcome.failure ?? "nil")
            XCTAssertEqual(outcome.errorData?["code"] as? String, "STOP_UNCONFIRMED")
            XCTAssertEqual(outcome.errorData?["stopConfirmed"] as? Bool, false)
            XCTAssertNil(outcome.errorData?["geminiVersionDrift"])
        }

        // 8. Observation error caused by Keychain denial + newer Gemini.app -> NO drift hint.
        do {
            let driver = DriftStubDriver()
            driver.versionInfo = GeminiAppVersionInfo(version: "1.161.0.1", bundleVersion: nil)
            driver.nextObservation = TurnObservation(
                markdown: "",
                stopVisible: false,
                byteSize: 0,
                error: "DB reply read failed: Keychain access denied (-128)"
            )
            let executor = TurnExecutor(
                driver: driver,
                sessions: sessions,
                transport: NullTransport(),
                turnLog: turnLog,
                environmentOverride: ["LANG": "en_US.UTF-8", "GEMINI_TASK_ACP_ERROR_GRACE": "0"]
            )
            let outcome = executor.runTurn(host: host, record: record, text: "hello", control: TurnControl())
            XCTAssertEqual(outcome.failure, "DB reply read failed: Keychain access denied (-128)")
            XCTAssertNil(outcome.errorData)
        }

        // 9. Permission click failure in zh-Hans + newer Gemini.app -> both message and drift hint are localized Chinese.
        do {
            let driver = DriftStubDriver()
            driver.versionInfo = GeminiAppVersionInfo(version: "1.161.0.1", bundleVersion: nil)
            let approval = ApprovalRequest(
                kind: "tool",
                title: "Run tool",
                target: "test-tool",
                identity: "approval-zh",
                allowLabel: "Allow",
                denyLabel: "Deny"
            )
            driver.nextObservation = TurnObservation(
                markdown: "",
                stopVisible: true,
                byteSize: 0,
                approval: approval,
                origin: .assistant
            )
            driver.resolveResult = .failure("card-not-found")
            let transport = NullTransport()
            transport.permissionReply = ["result": ["outcome": ["outcome": "selected", "optionId": "allow-once"]]]
            let executor = TurnExecutor(
                driver: driver,
                sessions: sessions,
                transport: transport,
                turnLog: turnLog,
                environmentOverride: ["LANG": "zh_CN.UTF-8"]
            )
            let fastRetry = ApprovalClickRetryPolicy(
                maxPollRounds: 1,
                pollBackoff: 0,
                intraRoundAttempts: 1,
                intraRoundDelay: 0
            )
            let outcome = executor.runTurn(
                host: host,
                record: record,
                text: "hello",
                control: TurnControl(),
                approvalClickRetryPolicy: fastRetry
            )
            XCTAssertTrue(outcome.failure?.contains("在 Gemini.app 中尝试 1 次点击「允许」按钮均失败") == true, outcome.failure ?? "nil")
            XCTAssertTrue(outcome.failure?.contains("高于已验证基线") == true, outcome.failure ?? "nil")
            XCTAssertFalse(outcome.failure?.contains("failed to click") == true, outcome.failure ?? "nil")
        }
        XCTAssertEqual(
            L10n.Errors.renderMessage("Cannot switch models: Gemini.app is not in Task mode", locale: .zhHans),
            "无法切换模型：Gemini.app 当前不在任务模式"
        )
        XCTAssertEqual(
            L10n.Errors.renderMessage("Cannot read current model before cycling; aborting Next Model switch.", locale: .zhHans),
            "切换前无法读取当前模型，已中止「下一个模型」切换。"
        )
    }

    private static func sampleReport(home: String) -> EnvironmentReport {
        var r = EnvironmentReport()
        r.accessibilityTrusted = true
        r.geminiInstalled = true
        r.geminiVersion = "1.159.5.1849"
        r.geminiBundleVersion = "1.159.5.1849"
        r.geminiRunning = true
        r.mainWindow = true
        r.taskMode = true
        r.geminiSignedIn = true
        r.storeReadable = true
        r.keychain = KeychainReadinessReport(state: "authorized")
        r.alias = "alias_real_user"
        r.storePath = "\(home)/Library/Caches/com.google.GeminiMacOS/Gemini/alias_real_user/ChatInfo2.store"
        r.connectedFolders = ["\(home)/Projects/my-app"]
        r.binarySignature = CodeSignatureInfo(
            status: .signed,
            identifier: "gemini-task-acp",
            teamIdentifier: "TEAM123",
            authority: "Apple Development: Jane Doe (TEAM123)"
        )
        r.axLockStatus = AXLockStatus(state: "idle")
        return r
    }

    private static func sampleDecryptReport() -> DecryptCheckReport {
        DecryptCheckReport(
            ok: true,
            mode: "db",
            alias: "alias_real_user",
            storePath: "/Users/alice/Library/Caches/com.google.GeminiMacOS/Gemini/alias_real_user/ChatInfo2.store",
            keystoreState: "loaded",
            loadedKeyVersions: [1],
            pk: 42,
            messageIndex: 4,
            keyVersion: 1,
            cipherBytes: 200,
            plainBytes: 150,
            textChars: 30,
            activityBlockCount: 1,
            topLevelVarints: [2: 2],
            error: nil,
            topLevelFieldNumbers: [1, 2, 3, 60],
            unknownTopLevelFields: [60],
            unhandledMessageTreeFields: []
        )
    }
}
