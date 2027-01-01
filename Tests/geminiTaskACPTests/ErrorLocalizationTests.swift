import Foundation

final class ErrorLocalizationTests {
    func runAll() throws {
        testAllRuntimeErrorKindsRenderEnAndZh()
        testAccessibilityDeniedContainsRequiredZhPhrase()
        testDriverErrorConformsToLocalizedRuntimeError()
        testRenderMessageExactAndInterpolatedAndPassthrough()
        testRenderErrorPrefersSpecificZhExactMessageOverGenericKind()
        testDoctorNotesInvariantInJSONAndLocalizedInSections()
        testTurnExecutorLocalizesObservationErrorFromEnvironment()
    }

    private func testAllRuntimeErrorKindsRenderEnAndZh() {
        let cases: [(RuntimeErrorKind, String, String)] = [
            (.accessibilityDenied, "Accessibility permission is not granted", "没有辅助功能权限"),
            (.notSignedIn, "Gemini.app is not signed in", "尚未登录"),
            (.appNotRunning, "Gemini.app is not running", "没有在运行"),
            (.noMainWindow, "No Gemini main window", "没有 Gemini 主窗口"),
            (.screenLocked, "macOS is locked", "正在锁屏"),
            (.displayAsleep, "display is asleep", "正在休眠"),
            (.newChatNotFound, "New Chat", "发起新对话"),
            (.modelUnavailable(requested: "Pro", current: "Flash"), "Pro", "模型选择器里没有"),
            (.maybeSent, "MAYBE_SENT", "MAYBE_SENT"),
            (.dbSendFailed, "Gemini message send/response failed", "消息发送/返回失败"),
            (.dbReplyUnavailable(reason: "database is locked"), "database is locked", "DB 回复暂不可用: database is locked"),
            (.dbReplyReadFailed(reason: "decryption failed"), "decryption failed", "DB 回复读取失败: decryption failed"),
            (.dbBaselineInvalid, "DB baseline is invalid", "DB 基线无效"),
            (.imageInputInvalid(detail: "Invalid inline image byte count"), "Invalid inline image byte count", "内联图片字节数无效"),
            (.failedTurnError(retried: true), "Try again", "重试"),
            (.failedTurnError(retried: false), "could not be retried", "无法自动点击"),
        ]
        XCTAssertEqual(RuntimeErrorKind.failedTurnError(retried: true).logToken, "failedTurnError")
        XCTAssertFalse(GeminiRuntimeDriftHint.isDriftPlausible(kind: .failedTurnError(retried: true), invariantMessage: nil))
        for (kind, enSub, zhSub) in cases {
            let en = L10n.Errors.renderKind(kind, locale: .en)
            let zh = L10n.Errors.renderKind(kind, locale: .zhHans)
            XCTAssertTrue(en.contains(enSub), "EN renderKind(\(kind)) expected '\(enSub)', got '\(en)'")
            XCTAssertTrue(zh.contains(zhSub), "ZH renderKind(\(kind)) expected '\(zhSub)', got '\(zh)'")
        }
    }

    private func testAccessibilityDeniedContainsRequiredZhPhrase() {
        let error = DriverError(message: "Accessibility permission is not granted", kind: .accessibilityDenied)
        let en = L10n.Errors.render(error, locale: .en)
        let zh = L10n.Errors.render(error, locale: .zhHans)
        XCTAssertEqual(en, "Accessibility permission is not granted")
        XCTAssertTrue(zh.contains("没有辅助功能权限"), "Expected zh accessibility error to contain 没有辅助功能权限, got '\(zh)'")
    }

    private func testDriverErrorConformsToLocalizedRuntimeError() {
        let err = DriverError(message: "Custom invariant error", kind: .appNotRunning)
        XCTAssertEqual(L10n.Errors.render(err, locale: .en), "Custom invariant error")
        XCTAssertEqual(L10n.Errors.render(err, locale: .zhHans), "Gemini.app 没有在运行")

        let untagged = DriverError(message: "Task input box not found")
        XCTAssertEqual(L10n.Errors.render(untagged, locale: .en), "Task input box not found")
        XCTAssertEqual(L10n.Errors.render(untagged, locale: .zhHans), "没有找到任务输入框")
    }

    private func testRenderMessageExactAndInterpolatedAndPassthrough() {
        XCTAssertEqual(
            L10n.Errors.renderMessage("Task input box not found", locale: .zhHans),
            "没有找到任务输入框"
        )
        XCTAssertEqual(
            L10n.Errors.renderMessage("DB reply temporarily unavailable: busy", locale: .zhHans),
            "DB 回复暂不可用: busy"
        )
        XCTAssertEqual(
            L10n.Errors.renderMessage("DB reply read failed: keystore disabled", locale: .zhHans),
            "DB 回复读取失败: keystore disabled"
        )
        XCTAssertEqual(
            L10n.Errors.renderMessage("Failed to click send (axErr=-25204)", locale: .zhHans),
            "点击发送失败 (axErr=-25204)"
        )
        XCTAssertEqual(
            L10n.Errors.renderMessage("Failed to write to task input box (axErr=-25200)", locale: .zhHans),
            "写入任务输入框失败 (axErr=-25200)"
        )
        XCTAssertEqual(
            L10n.Errors.renderMessage("Failed to clear task input box (axErr=-25200)", locale: .zhHans),
            "清空任务输入框失败 (axErr=-25200)"
        )
        XCTAssertEqual(
            L10n.Errors.renderMessage("Failed to select conversation in sidebar (axErr=-25204)", locale: .zhHans),
            "侧栏选中会话失败 (axErr=-25204)"
        )
        XCTAssertEqual(
            L10n.Errors.renderMessage("Conversation not found in sidebar: chat-123", locale: .zhHans),
            "侧栏没有会话 chat-123"
        )
        XCTAssertEqual(
            L10n.Errors.renderMessage("Could not confirm new chat transition (sidebar_collapsed_composer_reused)", locale: .zhHans),
            "新建对话过渡无法确认（sidebar_collapsed_composer_reused）"
        )
        XCTAssertEqual(
            L10n.Errors.renderMessage("No attachment chip detected after pasting image (1/2)", locale: .zhHans),
            "粘贴图片后未检测到附件 chip（第 1/2 张）"
        )

        let unknown = "Some brand new untranslated error message"
        XCTAssertEqual(L10n.Errors.renderMessage(unknown, locale: .en), unknown)
        XCTAssertEqual(L10n.Errors.renderMessage(unknown, locale: .zhHans), unknown)
    }

    private func testDoctorNotesInvariantInJSONAndLocalizedInSections() {
        var report = EnvironmentReport()
        let knownNote = "Gemini.app is not running."
        let unknownNote = "Custom diagnostic note kept verbatim."
        report.notes = [knownNote, unknownNote]

        let jsonNotes = report.jsonObject()["notes"] as? [String] ?? []
        XCTAssertEqual(jsonNotes, [knownNote, unknownNote])

        let zhSections = report.sections(locale: .zhHans)
        let zhNoteValues = zhSections.flatMap(\.rows).map(\.detail)
        XCTAssertTrue(zhNoteValues.contains("Gemini.app 未在运行。"), "Expected localized doctor note, got \(zhNoteValues)")
        XCTAssertTrue(zhNoteValues.contains(unknownNote), "Expected unknown doctor note passthrough, got \(zhNoteValues)")
        XCTAssertEqual(report.notes, [knownNote, unknownNote], "EnvironmentReport.notes must remain invariant English")

        report.storeError = "ChatInfo2.store does not exist or is not readable"
        XCTAssertEqual(report.jsonObject()["storeError"] as? String, "ChatInfo2.store does not exist or is not readable")
        let zhStoreRows = report.sections(locale: .zhHans).flatMap(\.rows).map(\.detail)
        XCTAssertTrue(zhStoreRows.contains("ChatInfo2.store 不存在或不可读"), "Expected localized storeError, got \(zhStoreRows)")
        XCTAssertEqual(report.storeError, "ChatInfo2.store does not exist or is not readable")
    }

    private func testRenderErrorPrefersSpecificZhExactMessageOverGenericKind() {
        let specificMaybeSent = [
            (
                "MAYBE_SENT: No new ZCHATUUID was observed after sending. To avoid duplicate sending, send was not clicked again.",
                "MAYBE_SENT: 发送后没有看到新的 ZCHATUUID。为避免重复发送，没有再点一次发送。"
            ),
            (
                "MAYBE_SENT: New task send could not be confirmed (neither AX nor database confirmed). To avoid duplicate sending, it will not be retried automatically.",
                "MAYBE_SENT: 新建任务点击发送后未确认发出（AX 与数据库均未确认），为避免重复发送不会自动重发。"
            ),
            (
                "MAYBE_SENT: Follow-up send could not be confirmed (neither AX nor database confirmed). To avoid duplicate sending, it will not be retried automatically.",
                "MAYBE_SENT: 续聊点击发送后未确认发出（AX 与数据库均未确认），为避免重复发送不会自动重发。"
            ),
        ]
        for (en, zh) in specificMaybeSent {
            let err = DriverError(message: en, maybeSent: true, kind: .maybeSent)
            XCTAssertEqual(L10n.Errors.render(err, locale: .en), en)
            XCTAssertEqual(L10n.Errors.render(err, locale: .zhHans), zh)
        }

        let mainWindowDisappeared = DriverError(
            message: "Main window disappeared during the operation",
            kind: .noMainWindow
        )
        XCTAssertEqual(
            L10n.Errors.render(mainWindowDisappeared, locale: .zhHans),
            "主窗口在操作过程中消失了"
        )

        let imageAttachNoWindow = DriverError(
            message: "Gemini main window not found while attaching images",
            kind: .noMainWindow
        )
        XCTAssertEqual(
            L10n.Errors.render(imageAttachNoWindow, locale: .zhHans),
            "附加图片时找不到 Gemini 主窗口"
        )

        let genericMaybeSent = DriverError(message: "unmapped maybe sent detail", maybeSent: true, kind: .maybeSent)
        XCTAssertEqual(
            L10n.Errors.render(genericMaybeSent, locale: .zhHans),
            L10n.Errors.renderKind(.maybeSent, locale: .zhHans)
        )

        let unsupportedAttachments = DriverError(message: "prompt attachments are not supported by this driver")
        XCTAssertEqual(
            L10n.Errors.render(unsupportedAttachments, locale: .zhHans),
            "当前驱动不支持提示词附件"
        )
    }

    private func testTurnExecutorLocalizesObservationErrorFromEnvironment() {
        final class NoopTransport: AcpTransport {
            var outputClosed: Bool { false }
            func readMessage() -> [String: Any]? { nil }
            func deliverIfResponse(_ message: [String: Any]) -> Bool { false }
            @discardableResult func respond(id: Any, result: Any) -> FrameWriteResult { .complete }
            @discardableResult func respondError(id: Any, code: Int, message: String) -> FrameWriteResult { .complete }
            @discardableResult func respondError(id: Any, code: Int, message: String, data: [String: Any]?) -> FrameWriteResult { respondError(id: id, code: code, message: message) }
            @discardableResult func notify(method: String, params: [String: Any]) -> FrameWriteResult { .complete }
            func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval) -> [String: Any]? { nil }

            func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval, control: TurnControl?, onWritten: (() -> Void)?) -> [String: Any]? { onWritten?(); return sendReverseRequest(method: method, params: params, timeout: timeout) }
}
        final class NoopHost: TurnExecutionHost {
            func currentAdapter() -> ClientAdapter { GenericClientAdapter() }
            func beginTurnLifecycle(sessionId: String) {}
            func recordTurnChatUUID(sessionId: String, chatUUID: String) {}
            func completeTurnLifecycle(sessionId: String) -> (shouldRelease: Bool, trackedChatUUID: String) { (false, "") }
        }

        let obsError = "DB reply read failed: keystore disabled"
        for (env, expected) in [
            (["LC_ALL": "zh_CN.UTF-8"], "DB 回复读取失败: keystore disabled"),
            (["LC_ALL": "en_US.UTF-8"], obsError),
        ] {
            let driver = MockAgentDriver()
            driver.setObservationError(obsError)
            let sessions = SessionStore(
                directory: URL(fileURLWithPath: NSTemporaryDirectory())
                    .appendingPathComponent("turn-exec-l10n-\(UUID().uuidString)"),
                environment: [:]
            )
            var fullEnv = env
            fullEnv["GEMINI_TASK_ACP_ERROR_GRACE"] = "0"
            let executor = TurnExecutor(
                driver: driver,
                sessions: sessions,
                transport: NoopTransport(),
                turnLog: TurnLog(),
                environmentOverride: fullEnv
            )
            let now = Date().timeIntervalSince1970
            let record = SessionRecord(
                sessionId: "sess-\(UUID().uuidString)",
                chatUUID: "chat-1",
                cwd: "/tmp",
                mountDir: nil,
                model: "Neon",
                title: "",
                createdAt: now,
                updatedAt: now,
                turnCount: 0
            )
            sessions.upsert(record)
            let outcome = executor.runTurn(
                host: NoopHost(),
                record: record,
                text: "hi",
                control: TurnControl()
            )
            XCTAssertEqual(outcome.failure, expected)
        }
    }
}
