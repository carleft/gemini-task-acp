import Foundation

final class CliLocalizationTests {
    func runAll() throws {
        testTopLevelHelpAndUnknownCommand()
        testDisplayWidthAndPadding()
        testDoctorHelpAndReportLocalization()
        testDoctorCJKColumnAlignment()
        testDoctorJSONInvariance()
        testGCChatsLocalization()
        testProbeDBLocalization()
    }

    private func testTopLevelHelpAndUnknownCommand() {
        let enHelp = GeminiTaskACPCLI.helpText(locale: .en)
        XCTAssertTrue(enHelp.contains("Usage:"))
        XCTAssertTrue(enHelp.contains("Commands:"))
        XCTAssertTrue(enHelp.contains("Exit codes:"))
        XCTAssertTrue(enHelp.contains("config [key] [value]"))
        XCTAssertTrue(enHelp.contains("doctor [--json]"))
        XCTAssertTrue(enHelp.contains("help"))
        XCTAssertFalse(enHelp.contains("list|get|set|unset"))
        XCTAssertFalse(enHelp.contains("setup"))
        XCTAssertFalse(enHelp.contains("uninstall"))
        XCTAssertFalse(enHelp.contains("bugreport"))
        XCTAssertFalse(enHelp.contains("gc-chats"))
        XCTAssertFalse(enHelp.contains("authorize-keychain"))
        XCTAssertFalse(enHelp.contains("probe-db"))

        let zhHelp = GeminiTaskACPCLI.helpText(locale: .zhHans)
        XCTAssertTrue(zhHelp.contains("用法:"))
        XCTAssertTrue(zhHelp.contains("命令:"))
        XCTAssertTrue(zhHelp.contains("退出码:"))
        XCTAssertTrue(zhHelp.contains("config [key] [value]"))
        XCTAssertTrue(zhHelp.contains("doctor [--json]"))
        XCTAssertTrue(zhHelp.contains("help"))
        XCTAssertFalse(zhHelp.contains("list|get|set|unset"))
        XCTAssertFalse(zhHelp.contains("setup"))
        XCTAssertFalse(zhHelp.contains("uninstall"))
        XCTAssertFalse(zhHelp.contains("bugreport"))
        XCTAssertFalse(zhHelp.contains("gc-chats"))
        XCTAssertFalse(zhHelp.contains("authorize-keychain"))
        XCTAssertFalse(zhHelp.contains("probe-db"))

        XCTAssertTrue(
            L10n.cliUnknownCommand("bogus", productName: Product.name, locale: .en)
                .contains("Unknown command 'bogus'")
        )
        XCTAssertTrue(
            L10n.cliUnknownCommand("bogus", productName: Product.name, locale: .zhHans)
                .contains("未知命令 'bogus'")
        )
    }

    private func testDisplayWidthAndPadding() {
        XCTAssertEqual(L10n.displayWidth("abc"), 3)
        XCTAssertEqual(L10n.displayWidth("状态"), 4)
        XCTAssertEqual(L10n.displayWidth("辅助功能"), 8)
        XCTAssertEqual(L10n.displayWidth("Gemini 进程"), 11)
        XCTAssertEqual(L10n.displayWidth("e\u{0301}"), 1) // combining acute accent
        XCTAssertEqual(L10n.displayWidth("（只读）"), 8)

        let padded = ReportLayout.pad("辅助功能", to: ReportLayout.labelWidth)
        XCTAssertEqual(L10n.displayWidth(padded), ReportLayout.labelWidth)
        XCTAssertEqual(padded.count, 4 + (ReportLayout.labelWidth - 8))

        let paddedASCII = ReportLayout.pad("status", to: ReportLayout.labelWidth)
        XCTAssertEqual(L10n.displayWidth(paddedASCII), ReportLayout.labelWidth)
    }

    private func makeSampleReport() -> EnvironmentReport {
        EnvironmentReport(
            accessibilityTrusted: true,
            geminiInstalled: true,
            geminiRunning: true,
            mainWindow: true,
            geminiSignedIn: true,
            alias: "demo",
            aliasSource: "env",
            storePath: "/tmp/demo.store",
            storeReadable: true,
            keychain: KeychainReadinessReport(state: "authorized"),
            connectedFolders: ["/tmp/work"],
            model: "Neon",
            replySourceMode: "db",
            decryptCheck: DecryptCheckReport(
                ok: true,
                mode: "db",
                alias: "demo",
                storePath: "/tmp/demo.store",
                keystoreState: "loaded",
                loadedKeyVersions: [1],
                pk: 42,
                messageIndex: 1,
                keyVersion: 1,
                cipherBytes: 100,
                plainBytes: 80,
                textChars: 20,
                activityBlockCount: 1,
                topLevelVarints: [32: 2]
            ),
            sessionCleanup: SessionCleanupReport(
                totalSessions: 2,
                reclaimableEmptyShells: 1,
                staleRegistryCount: 0,
                reclaimableDelegatedChats: 1,
                unverifiedDelegatedChats: 0,
                dbReadable: true,
                minAgeSeconds: 3600
            )
        )
    }

    private func testDoctorHelpAndReportLocalization() {
        let enHelp = DoctorCommand.helpText(locale: .en)
        let zhHelp = DoctorCommand.helpText(locale: .zhHans)
        XCTAssertTrue(enHelp.contains("Usage:"))
        XCTAssertTrue(zhHelp.contains("用法:"))
        XCTAssertTrue(zhHelp.contains("退出码:"))

        let report = makeSampleReport()
        let enText = report.text(locale: .en)
        XCTAssertTrue(enText.contains("(read-only)"))
        XCTAssertTrue(enText.contains("Runtime"))
        XCTAssertTrue(enText.contains("Account & Store"))
        XCTAssertTrue(enText.contains("Model & Reply"))
        XCTAssertTrue(enText.contains("Session Cleanup"))
        XCTAssertTrue(enText.contains("Decrypt Check"))
        XCTAssertTrue(enText.contains("Summary: ready"))
        XCTAssertTrue(enText.contains("Next step: run `\(Product.name) gc-chats`"))
        XCTAssertTrue(enText.contains("PASS"))
        XCTAssertTrue(enText.contains("INFO"))

        let zhText = report.text(locale: .zhHans)
        XCTAssertTrue(zhText.contains("（只读）"))
        XCTAssertTrue(zhText.contains("运行环境"))
        XCTAssertTrue(zhText.contains("账号与存储"))
        XCTAssertTrue(zhText.contains("模型与回复"))
        XCTAssertTrue(zhText.contains("会话清理"))
        XCTAssertTrue(zhText.contains("解密检查"))
        XCTAssertTrue(zhText.contains("摘要: 就绪"))
        XCTAssertTrue(zhText.contains("下一步: 运行 `\(Product.name) gc-chats` 预览会话清理。"))
        XCTAssertTrue(zhText.contains("PASS"))
        XCTAssertTrue(zhText.contains("INFO"))
        XCTAssertTrue(zhText.contains("pk=42"))
        XCTAssertTrue(zhText.contains("versions=1"))
        XCTAssertFalse(zhText.contains("Summary:"))
        XCTAssertFalse(zhText.contains("Next step:"))
    }

    private func testDoctorCJKColumnAlignment() {
        let report = makeSampleReport()
        let zhLines = report.renderedLines(locale: .zhHans)
        var statusStartColumns: [Int] = []
        for line in zhLines {
            for badge in ["PASS", "WARN", "FAIL", "INFO", "SKIP"] {
                if let range = line.range(of: " \(badge)") {
                    let prefix = String(line[..<range.lowerBound])
                    statusStartColumns.append(L10n.displayWidth(prefix))
                    break
                }
            }
        }
        XCTAssertTrue(statusStartColumns.count >= 10)
        // Leading "  " (2) + labelWidth (18) = 20 columns before the separating space.
        let expected = 2 + ReportLayout.labelWidth
        for col in statusStartColumns {
            XCTAssertEqual(col, expected)
        }
    }

    private func testDoctorJSONInvariance() {
        let report = makeSampleReport()
        var enOut = Data()
        var zhOut = Data()
        let enCode = DoctorCommand.run(
            ["--json"],
            healthProvider: { report },
            sessionCleanupProvider: { report.sessionCleanup! },
            locale: .en,
            writeStdout: { enOut.append($0) }
        )
        let zhCode = DoctorCommand.run(
            ["--json"],
            healthProvider: { report },
            sessionCleanupProvider: { report.sessionCleanup! },
            locale: .zhHans,
            writeStdout: { zhOut.append($0) }
        )
        XCTAssertEqual(enCode, 0)
        XCTAssertEqual(zhCode, 0)
        XCTAssertEqual(enOut, zhOut)
    }

    private func testGCChatsLocalization() {
        XCTAssertTrue(GCChatsCommand.helpText(locale: .en).contains("Usage:"))
        XCTAssertTrue(GCChatsCommand.helpText(locale: .zhHans).contains("用法:"))

        let summary = GCChatsSummary(
            apply: false,
            scope: "delegated-only",
            olderThanSeconds: 3600,
            totalSessions: 4,
            emptyShellCount: 1,
            staleRegistryCount: 1,
            liveChatCount: 1,
            failedCount: 0,
            skippedRecentCount: 1
        )
        let enText = summary.text(locale: .en)
        XCTAssertTrue(enText.contains("dry-run (preview only, no changes)"))
        XCTAssertTrue(enText.contains("scope: delegated-only"))
        XCTAssertTrue(enText.contains("Tip: pass --apply"))

        let zhText = summary.text(locale: .zhHans)
        XCTAssertTrue(zhText.contains("dry-run（仅预览，未修改）"))
        XCTAssertTrue(zhText.contains("范围: delegated-only"))
        XCTAssertTrue(zhText.contains("提示: 确认无误后附加 --apply 执行清理。"))

        XCTAssertTrue(GCChatsCommand.helpText(locale: .en).contains("later of updatedAt and closedAt"))
        XCTAssertTrue(GCChatsCommand.helpText(locale: .zhHans).contains("较晚者"))
        switch GCChatsCommand.parseArguments(["--older-than", "-1"], locale: .en) {
        case .failure(let error):
            XCTAssertTrue(error.description.contains("non-negative"))
        case .success:
            TestLog.fail("expected failure for negative --older-than")
        }
        switch GCChatsCommand.parseArguments(["--older-than", "-1"], locale: .zhHans) {
        case .failure(let error):
            XCTAssertTrue(error.description.contains("非负秒数"))
        case .success:
            TestLog.fail("expected failure for negative --older-than")
        }
        switch GCChatsCommand.parseArguments(["--delegated-only", "--all"], locale: .en) {
        case .failure(let error):
            XCTAssertTrue(error.description.contains("cannot be specified together"))
        case .success:
            TestLog.fail("expected failure for conflicting flags")
        }
        switch GCChatsCommand.parseArguments(["--delegated-only", "--all"], locale: .zhHans) {
        case .failure(let error):
            XCTAssertTrue(error.description.contains("不能同时指定"))
        case .success:
            TestLog.fail("expected failure for conflicting flags")
        }
    }

    private func testProbeDBLocalization() {
        switch ProbeDBCommand.parseArguments(["--bogus"], locale: .en) {
        case .failure(let error):
            XCTAssertTrue(error.description.contains("unrecognized argument --bogus"))
        case .success:
            TestLog.fail("expected failure for --bogus")
        }
        switch ProbeDBCommand.parseArguments(["--bogus"], locale: .zhHans) {
        case .failure(let error):
            XCTAssertTrue(error.description.contains("无法识别的参数 --bogus"))
        case .success:
            TestLog.fail("expected failure for --bogus")
        }
        switch ProbeDBCommand.parseArguments(["--dump-proto"], locale: .en) {
        case .failure(let error):
            XCTAssertTrue(error.description.contains("--dump-proto requires --pk"))
        case .success:
            TestLog.fail("expected failure for --dump-proto without --pk")
        }
        switch ProbeDBCommand.parseArguments(["--dump-proto"], locale: .zhHans) {
        case .failure(let error):
            XCTAssertTrue(error.description.contains("--dump-proto 需要同时指定 --pk"))
        case .success:
            TestLog.fail("expected failure for --dump-proto without --pk")
        }

        let sample = ProbeDBSample(
            sample: 0,
            elapsedMs: 12,
            pk: 99,
            opt: 3,
            messageIndex: 1,
            byteSize: 64,
            rowCount: 1,
            cipherBytes: 64,
            plainBytes: 48,
            textChars: 10,
            activityBlockCount: 0,
            thought19Count: 0,
            thought21Count: 0,
            topLevelVarints: [:]
        )
        let status = KeystoreStatus(state: "loaded", loadedVersions: [1], failureReason: nil)
        let enReport = ProbeDBCommand.renderReportText(
            chatUUID: "chat-1",
            storePath: "/tmp/a.store",
            keystoreStatus: status,
            keystoreError: nil,
            samples: [sample],
            locale: .en
        )
        let zhReport = ProbeDBCommand.renderReportText(
            chatUUID: "chat-1",
            storePath: "/tmp/a.store",
            keystoreStatus: status,
            keystoreError: nil,
            samples: [sample],
            locale: .zhHans
        )
        XCTAssertTrue(enReport.contains("store: /tmp/a.store"))
        XCTAssertTrue(enReport.contains("chat: chat-1"))
        XCTAssertTrue(enReport.contains("keystore: loaded versions=1"))
        XCTAssertTrue(enReport.contains("pk=99 opt=3"))

        XCTAssertTrue(zhReport.contains("存储: /tmp/a.store"))
        XCTAssertTrue(zhReport.contains("会话: chat-1"))
        XCTAssertTrue(zhReport.contains("密钥库: loaded versions=1"))
        XCTAssertTrue(zhReport.contains("pk=99 opt=3"))
    }
}
