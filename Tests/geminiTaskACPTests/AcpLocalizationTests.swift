import Foundation

final class AcpLocalizationTests {
    func runAll() throws {
        testAcpServerMessagesAndNotices()
        testAcpCodecImageErrors()
        testConsentFailureDetailsPreserveMachinePrefixes()
        testJsonRpcErrorCodesAndDataInvariance()
        testAcpServerHonorsEnvironmentOverrideLocale()
        testBaseTurnPresenterReplyChrome()
        testAdapterInjectsLocaleIntoTurnPresenter()
    }

    private func testAcpServerMessagesAndNotices() {
        XCTAssertEqual(L10n.acpListSeparator(locale: .en), "; ")
        XCTAssertEqual(L10n.acpListSeparator(locale: .zhHans), "；")

        XCTAssertTrue(L10n.acpAuthenticateUnsupported(locale: .en).contains("authMethods is empty"))
        XCTAssertTrue(L10n.acpAuthenticateUnsupported(locale: .zhHans).contains("authMethods 为空"))

        XCTAssertTrue(L10n.acpLoadSessionUnsupported(locale: .en).contains("loadSession is false"))
        XCTAssertTrue(L10n.acpLoadSessionUnsupported(locale: .zhHans).contains("loadSession 为 false"))

        XCTAssertEqual(L10n.acpRequireInitialized(locale: .en), "Call initialize first")
        XCTAssertEqual(L10n.acpRequireInitialized(locale: .zhHans), "请先调用 initialize")

        XCTAssertTrue(L10n.acpKeychainWaiting(locale: .en).contains("Keychain access"))
        XCTAssertTrue(L10n.acpKeychainWaiting(locale: .zhHans).contains("Keychain 访问权限"))
        XCTAssertTrue(L10n.acpKeychainAuthorized(locale: .en).contains("Keychain access granted"))
        XCTAssertTrue(L10n.acpKeychainAuthorized(locale: .zhHans).contains("已获得 Keychain 访问权限"))
        XCTAssertTrue(L10n.acpKeychainDenied(locale: .en).contains("Keychain access was not granted"))
        XCTAssertTrue(L10n.acpKeychainDenied(locale: .zhHans).contains("Keychain 访问未授权"))

        XCTAssertEqual(L10n.acpUnknownSession(locale: .en), "Unknown session")
        XCTAssertEqual(L10n.acpUnknownSession(locale: .zhHans), "未知会话")

        XCTAssertTrue(L10n.acpTurnTimeout(seconds: "30", locale: .en).contains("30 seconds"))
        XCTAssertTrue(L10n.acpTurnTimeout(seconds: "30", locale: .zhHans).contains("30 秒"))

        XCTAssertTrue(L10n.acpProcessInputImageFailed(nil, locale: .en).contains("unknown error"))
        XCTAssertTrue(L10n.acpProcessInputImageFailed(nil, locale: .zhHans).contains("未知错误"))
        XCTAssertTrue(L10n.acpProcessInputImageFailed("boom", locale: .en).contains("boom"))
        XCTAssertTrue(L10n.acpProcessInputImageFailed("boom", locale: .zhHans).contains("boom"))
    }

    private func testAcpCodecImageErrors() {
        let missingDataEn = AcpCodec.parsePrompt([["type": "image"]], locale: .en)
        XCTAssertEqual(missingDataEn.imageErrors.count, 1)
        XCTAssertTrue(missingDataEn.imageErrors[0].contains("missing the data field"))

        let missingDataZh = AcpCodec.parsePrompt([["type": "image"]], locale: .zhHans)
        XCTAssertEqual(missingDataZh.imageErrors.count, 1)
        XCTAssertTrue(missingDataZh.imageErrors[0].contains("缺少 data 字段"))

        let emptyDataEn = AcpCodec.parsePrompt([["type": "image", "data": "   "]], locale: .en)
        XCTAssertTrue(emptyDataEn.imageErrors.first?.contains("empty") == true)

        let emptyDataZh = AcpCodec.parsePrompt([["type": "image", "data": "   "]], locale: .zhHans)
        XCTAssertTrue(emptyDataZh.imageErrors.first?.contains("为空") == true)

        let badBase64En = AcpCodec.parsePrompt([["type": "image", "data": "%%%"]], locale: .en)
        XCTAssertTrue(badBase64En.imageErrors.first?.contains("Invalid base64") == true)

        let badBase64Zh = AcpCodec.parsePrompt([["type": "image", "data": "%%%"]], locale: .zhHans)
        XCTAssertTrue(badBase64Zh.imageErrors.first?.contains("base64 数据无效") == true)

        let multiEn = AcpCodec.parsePrompt([["type": "image"], ["type": "image", "data": ""]], locale: .en)
        XCTAssertEqual(multiEn.imageErrors.count, 2)
        XCTAssertTrue(multiEn.imageErrors.joined(separator: L10n.acpListSeparator(locale: .en)).contains("; "))

        let multiZh = AcpCodec.parsePrompt([["type": "image"], ["type": "image", "data": ""]], locale: .zhHans)
        XCTAssertEqual(multiZh.imageErrors.count, 2)
        XCTAssertTrue(multiZh.imageErrors.joined(separator: L10n.acpListSeparator(locale: .zhHans)).contains("；"))
    }

    private func testConsentFailureDetailsPreserveMachinePrefixes() {
        for locale in [AppLocale.en, .zhHans] {
            XCTAssertTrue(L10n.acpSecondaryDialogCancelledDetail(locale: locale).hasPrefix("requires-user-consent: "))
            XCTAssertTrue(L10n.acpSecondaryDialogCancelNotFoundDetail(locale: locale).hasPrefix("requires-user-consent: "))
            XCTAssertTrue(L10n.acpSecondaryDialogUntouchedDetail(locale: locale).hasPrefix("requires-user-consent: "))
            XCTAssertTrue(L10n.acpHostDenyUserConsentDetail(locale: locale).hasPrefix("requires-user-consent: "))
            XCTAssertTrue(L10n.acpHostDenyConnectExternalAppDetail(locale: locale).hasPrefix("app-connection-required: "))
            XCTAssertTrue(L10n.acpPermissionNotConvergedDetail(locale: locale).hasPrefix("permission-not-converged: "))
        }
        XCTAssertTrue(L10n.acpUnresolvedConsentToolFailureReason(locale: .en).contains("Waiting for app authorization"))
        XCTAssertTrue(L10n.acpUnresolvedConsentToolFailureReason(locale: .zhHans).contains("等待应用授权"))
        XCTAssertTrue(L10n.acpUnresolvedConsentNotice(locale: .en).contains("Gemini.app"))
        XCTAssertTrue(L10n.acpUnresolvedConsentNotice(locale: .zhHans).contains("Gemini 应用"))
    }

    private func testJsonRpcErrorCodesAndDataInvariance() {
        final class RecordingTransport: AcpTransport {
            var outputClosed: Bool { false }
            var errors: [(code: Int, message: String, data: [String: Any]?)] = []
            func readMessage() -> [String: Any]? { nil }
            func deliverIfResponse(_ message: [String: Any]) -> Bool { false }
            @discardableResult func respond(id: Any, result: Any) -> FrameWriteResult { .complete }
            @discardableResult func respondError(id: Any, code: Int, message: String) -> FrameWriteResult {
                errors.append((code: code, message: message, data: nil))
                return .complete
            }
            @discardableResult func respondError(id: Any, code: Int, message: String, data: [String: Any]?) -> FrameWriteResult {
                errors.append((code: code, message: message, data: data))
                return .complete
            }
            @discardableResult func notify(method: String, params: [String: Any]) -> FrameWriteResult { .complete }
            func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval) -> [String: Any]? { nil }

            func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval, control: TurnControl?, onWritten: (() -> Void)?) -> [String: Any]? { onWritten?(); return sendReverseRequest(method: method, params: params, timeout: timeout) }
}

        let transport = RecordingTransport()
        let sessions = SessionStore(
            directory: URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("acp-l10n-\(UUID().uuidString)"),
            environment: [:]
        )
        let server = AcpSessionServer(
            driver: MockAgentDriver(),
            sessions: sessions,
            mock: true,
            transport: transport
        )

        server.handle(["id": 1, "method": "session/new", "params": ["cwd": "/tmp"]])
        server.handle(["id": 2, "method": "initialize", "params": ["protocolVersion": 1]])
        server.handle(["id": 3, "method": "authenticate", "params": [:]])
        server.handle(["id": 4, "method": "session/load", "params": [:]])
        server.handle(["id": 5, "method": "session/resume", "params": ["sessionId": "missing"]])
        server.handle(["id": 6, "method": "session/new", "params": ["cwd": "relative/path"]])

        XCTAssertEqual(transport.errors.map(\.code), [-32600, -32601, -32601, -32002, -32602])
        XCTAssertTrue(transport.errors.allSatisfy { !$0.message.isEmpty })
    }

    private func testAcpServerHonorsEnvironmentOverrideLocale() {
        final class RecordingTransport: AcpTransport {
            var outputClosed: Bool { false }
            var errors: [(code: Int, message: String)] = []
            func readMessage() -> [String: Any]? { nil }
            func deliverIfResponse(_ message: [String: Any]) -> Bool { false }
            @discardableResult func respond(id: Any, result: Any) -> FrameWriteResult { .complete }
            @discardableResult func respondError(id: Any, code: Int, message: String) -> FrameWriteResult {
                errors.append((code: code, message: message))
                return .complete
            }
            @discardableResult func respondError(id: Any, code: Int, message: String, data: [String: Any]?) -> FrameWriteResult {
                errors.append((code: code, message: message))
                return .complete
            }
            @discardableResult func notify(method: String, params: [String: Any]) -> FrameWriteResult { .complete }
            func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval) -> [String: Any]? { nil }

            func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval, control: TurnControl?, onWritten: (() -> Void)?) -> [String: Any]? { onWritten?(); return sendReverseRequest(method: method, params: params, timeout: timeout) }
}

        let cases: [([String: String], String, String)] = [
            (["LC_ALL": "zh_CN.UTF-8"], "请先调用 initialize", "未知会话"),
            (["LC_ALL": "en_US.UTF-8"], "Call initialize first", "Unknown session"),
        ]
        for (env, expectedInit, expectedMissing) in cases {
            let transport = RecordingTransport()
            let sessions = SessionStore(
                directory: URL(fileURLWithPath: NSTemporaryDirectory())
                    .appendingPathComponent("acp-env-l10n-\(UUID().uuidString)"),
                environment: [:]
            )
            let server = AcpSessionServer(
                driver: MockAgentDriver(),
                sessions: sessions,
                mock: true,
                transport: transport,
                environment: env
            )
            server.handle(["id": 1, "method": "session/new", "params": ["cwd": "/tmp"]])
            server.handle(["id": 2, "method": "initialize", "params": ["protocolVersion": 1]])
            server.handle(["id": 3, "method": "session/resume", "params": ["sessionId": "missing"]])
            XCTAssertEqual(transport.errors.map(\.message), [expectedInit, expectedMissing])
        }
    }

    private func testBaseTurnPresenterReplyChrome() {
        let artifact = DecodedDocumentArtifact(
            artifactID: "art-1",
            title: "",
            category: "docs",
            inlineContent: "",
            contentByteCount: 0,
            isHTML: false,
            fileExtension: nil,
            externalURL: "https://gemini.google.com/app/test"
        )

        let extEn = BaseTurnPresenter.externalArtifactNotice(artifact, locale: .en)
        XCTAssertTrue(extEn.contains("Untitled document"))
        XCTAssertTrue(extEn.contains("Category: docs"))
        XCTAssertTrue(extEn.contains("Open in Gemini"))

        let extZh = BaseTurnPresenter.externalArtifactNotice(artifact, locale: .zhHans)
        XCTAssertTrue(extZh.contains("未命名文档"))
        XCTAssertTrue(extZh.contains("分类：docs"))
        XCTAssertTrue(extZh.contains("在 Gemini 中打开"))

        let saveFailEn = BaseTurnPresenter.inlineArtifactSaveFailedNotice(artifact, locale: .en)
        XCTAssertTrue(saveFailEn.contains("Untitled document"))
        XCTAssertTrue(saveFailEn.contains("Failed to save locally"))

        let saveFailZh = BaseTurnPresenter.inlineArtifactSaveFailedNotice(artifact, locale: .zhHans)
        XCTAssertTrue(saveFailZh.contains("未命名文档"))
        XCTAssertTrue(saveFailZh.contains("本地保存失败"))

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("acp-l10n-presenter-\(UUID().uuidString)", isDirectory: true)
            .path
        defer { try? FileManager.default.removeItem(atPath: tempDir) }
        let htmlArtifact = DecodedDocumentArtifact(
            artifactID: "art-html",
            title: "Demo",
            category: "html",
            inlineContent: "<html><body>hi</body></html>",
            contentByteCount: 28,
            isHTML: true,
            fileExtension: "html",
            externalURL: "https://gemini.google.com/app/html"
        )
        let presenter = BaseTurnPresenter(turnTag: "t1", artifactDirectory: tempDir)
        let htmlEn = presenter.renderArtifactMarkdown(htmlArtifact, locale: .en)
        XCTAssertTrue(htmlEn.contains("[Open locally](file:"))
        XCTAssertTrue(htmlEn.contains("[Open in Gemini](https://"))
        XCTAssertTrue(htmlEn.contains("Category: html"))

        let htmlZh = presenter.renderArtifactMarkdown(htmlArtifact, locale: .zhHans)
        XCTAssertTrue(htmlZh.contains("[在本地打开](file:"))
        XCTAssertTrue(htmlZh.contains("[在 Gemini 中打开](https://"))
        XCTAssertTrue(htmlZh.contains("分类：html"))

        let followUp = DecodedFollowUpSuggestions(
            header: "Next steps",
            items: [DecodedSuggestionItem(label: "Option A", prompt: "Do A", description: "")],
            isMultiSelect: true
        )
        XCTAssertTrue(BaseTurnPresenter.renderFollowUpMarkdown(followUp, locale: .en).contains("**Next steps** (multi-select)"))
        XCTAssertTrue(BaseTurnPresenter.renderFollowUpMarkdown(followUp, locale: .zhHans).contains("**Next steps**（可多选）"))

        let sources = [DecodedWebSource(title: "Example", url: "https://example.com", siteName: "", domain: "example.com")]
        XCTAssertTrue(BaseTurnPresenter.renderWebSourcesMarkdown(sources, answerMarkdown: "", locale: .en).contains("**Sources:**"))
        XCTAssertTrue(BaseTurnPresenter.renderWebSourcesMarkdown(sources, answerMarkdown: "", locale: .zhHans).contains("**参考来源：**"))

        let unknownFields = [UnhandledMessageTreeField(fieldNumber: 38, wireType: 2, byteSize: 12)]
        XCTAssertTrue(BaseTurnPresenter.renderUnknownF19Note(unknownFields, locale: .en).contains("not yet supported (type: f19.f38)"))
        XCTAssertTrue(BaseTurnPresenter.renderUnknownF19Note(unknownFields, locale: .zhHans).contains("尚未适配的 Gemini 富媒体内容（type: f19.f38）"))
    }

    private func testAdapterInjectsLocaleIntoTurnPresenter() {
        let unknownFields = [UnhandledMessageTreeField(fieldNumber: 38, wireType: 2, byteSize: 12)]
        let adapters: [ClientAdapter] = [GenericClientAdapter(), T3CodeClientAdapter()]
        for adapter in adapters {
            let enPresenter = adapter.makeTurnPresenter(turnTag: "t-en", locale: .en)
            let enOutput = enPresenter.present([.unknownF19Note(fields: unknownFields)], obsSeq: 1)
            let enTexts = enOutput.events.compactMap { event -> String? in
                if case .richMedia(let text, _, _, _) = event { return text }
                return nil
            }
            XCTAssertTrue(
                enTexts.contains { $0.contains("not yet supported (type: f19.f38)") },
                "\(adapter.id) did not inject .en locale into presenter"
            )

            let zhPresenter = adapter.makeTurnPresenter(turnTag: "t-zh", locale: .zhHans)
            let zhOutput = zhPresenter.present([.unknownF19Note(fields: unknownFields)], obsSeq: 1)
            let zhTexts = zhOutput.events.compactMap { event -> String? in
                if case .richMedia(let text, _, _, _) = event { return text }
                return nil
            }
            XCTAssertTrue(
                zhTexts.contains { $0.contains("尚未适配的 Gemini 富媒体内容（type: f19.f38）") },
                "\(adapter.id) did not inject .zhHans locale into presenter"
            )
        }
    }
}
