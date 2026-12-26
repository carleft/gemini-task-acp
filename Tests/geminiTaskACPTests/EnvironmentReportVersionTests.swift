import Foundation

final class EnvironmentReportVersionTests {
    func runAll() throws {
        testReportWithoutVersionPreservesReadyAndTextAndJSON()
        testReportWithVersionFormatsEnAndZhAndJSONWithoutAffectingReady()
        testUILanguageClassification()
        try testUILanguageResolutionPrecedenceAndBundleLprojScan()
        testReportWithSupportedAndUnsupportedUILanguage()
    }

    private func makeReadyReport(geminiVersion: String? = nil) -> EnvironmentReport {
        var report = EnvironmentReport()
        report.accessibilityTrusted = true
        report.geminiInstalled = true
        report.geminiVersion = geminiVersion
        report.geminiRunning = true
        report.mainWindow = true
        report.geminiSignedIn = true
        report.screenLocked = false
        report.displayAsleep = false
        report.storeReadable = true
        report.keychain = KeychainReadinessReport(state: "authorized")
        return report
    }

    private func testReportWithoutVersionPreservesReadyAndTextAndJSON() {
        let report = makeReadyReport(geminiVersion: nil)
        XCTAssertTrue(report.ready)
        XCTAssertTrue(report.overallOK)

        let json = report.jsonObject()
        XCTAssertTrue(json["geminiVersion"] is NSNull, "Expected NSNull for nil geminiVersion in JSON")

        let enText = report.text(locale: .en)
        XCTAssertTrue(enText.contains("installed"), "Expected EN text to contain installed")
        XCTAssertFalse(enText.contains("installed (v"), "Expected EN text without version not to contain (v...)")

        let zhText = report.text(locale: .zhHans)
        XCTAssertTrue(zhText.contains("已安装"), "Expected ZH text to contain 已安装")
        XCTAssertFalse(zhText.contains("已安装 (v"), "Expected ZH text without version not to contain (v...)")
    }

    private func testReportWithVersionFormatsEnAndZhAndJSONWithoutAffectingReady() {
        let report = makeReadyReport(geminiVersion: "1.2.3")
        XCTAssertTrue(report.ready)
        XCTAssertTrue(report.overallOK)

        let json = report.jsonObject()
        XCTAssertEqual(json["geminiVersion"] as? String, "1.2.3")

        let enText = report.text(locale: .en)
        XCTAssertTrue(enText.contains("installed (v1.2.3)"), "Expected EN text to contain 'installed (v1.2.3)'")

        let zhText = report.text(locale: .zhHans)
        XCTAssertTrue(zhText.contains("已安装 (v1.2.3)"), "Expected ZH text to contain '已安装 (v1.2.3)'")

        // When not installed, geminiVersion does not make ready true and row still says not installed.
        var notInstalled = makeReadyReport(geminiVersion: "1.2.3")
        notInstalled.geminiInstalled = false
        XCTAssertFalse(notInstalled.ready)
        XCTAssertFalse(notInstalled.overallOK)
        XCTAssertTrue(notInstalled.text(locale: .en).contains("not installed"))
        XCTAssertTrue(notInstalled.text(locale: .zhHans).contains("未安装"))
    }

    private func testUILanguageClassification() {
        for tag in ["en", "EN", "en-US", "en_GB", "en-CN", "zh-Hans", "zh-Hans-CN", "zh-Hans-HK", "zh_CN", "zh-SG", "zh_SG.UTF-8"] {
            XCTAssertEqual(GeminiUILanguage.classify(tag), .supported, "Expected \(tag) to be supported")
        }
        for tag in [
            "zh-Hant", "zh-Hant-TW", "zh-Hant-x-hans", "zh-u-rg-cnzzzz", "zh-Latn-CN",
            "zh_TW", "zh_HK", "zh-MO", "zh", "ja", "ja-JP", "ko", "de_DE", "fr",
        ] {
            XCTAssertEqual(GeminiUILanguage.classify(tag), .unsupported, "Expected \(tag) to be unsupported")
        }
        XCTAssertEqual(GeminiUILanguage.classify(nil), .unknown)
        XCTAssertEqual(GeminiUILanguage.classify(""), .unknown)
        XCTAssertEqual(GeminiUILanguage.classify("   "), .unknown)
    }

    private func testUILanguageResolutionPrecedenceAndBundleLprojScan() throws {
        // AXPreferredLanguage always takes precedence over defaults.
        let axWin = GeminiUILanguage.resolveEffectiveLanguage(
            axPreferredLanguage: "en",
            appPreferredLanguages: ["ja-JP"],
            systemPreferredLanguages: ["de-DE"],
            availableLocalizations: ["en", "ja", "de"]
        )
        XCTAssertEqual(axWin, GeminiUILanguageInfo(language: "en", source: "ax"))

        // App-level AppleLanguages takes precedence over system preferences and maps against bundle localizations.
        let appWin = GeminiUILanguage.resolveEffectiveLanguage(
            axPreferredLanguage: nil,
            appPreferredLanguages: ["zh-Hant-TW", "en-US"],
            systemPreferredLanguages: ["en-US"],
            availableLocalizations: ["en", "zh_CN", "zh_TW", "ja"]
        )
        XCTAssertEqual(appWin?.source, "app_defaults")
        XCTAssertEqual(appWin?.support, .unsupported)

        // Unsupported primary system language falls through to available localization when bundle lacks it.
        let sysResolved = GeminiUILanguage.resolveEffectiveLanguage(
            axPreferredLanguage: "  ",
            appPreferredLanguages: nil,
            systemPreferredLanguages: ["xx-ZZ", "en-US"],
            availableLocalizations: ["en", "zh_CN", "ja"]
        )
        XCTAssertEqual(sysResolved, GeminiUILanguageInfo(language: "en", source: "system_defaults"))

        // Verify availableBundleLocalizations reads Contents/Resources/*.lproj directly without Bundle(url:).
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("gemini-ui-lang-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let resources = tmp.appendingPathComponent("Contents/Resources")
        try FileManager.default.createDirectory(at: resources.appendingPathComponent("en.lproj"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: resources.appendingPathComponent("zh_CN.lproj"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: resources.appendingPathComponent("ja.lproj"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: resources.appendingPathComponent("Base.lproj"), withIntermediateDirectories: true)
        let scanned = GeminiUILanguage.availableBundleLocalizations(at: tmp)
        XCTAssertEqual(scanned, ["en", "ja", "zh_CN"])
    }

    private func testReportWithSupportedAndUnsupportedUILanguage() {
        var supported = makeReadyReport(geminiVersion: "1.159.5.1849")
        supported.geminiUILanguage = "en"
        supported.geminiUILanguageSource = "ax"
        XCTAssertTrue(supported.ready)
        XCTAssertEqual(supported.geminiUILanguageSupport, .supported)
        let supportedJSON = supported.jsonObject()
        XCTAssertEqual(supportedJSON["geminiUILanguage"] as? String, "en")
        XCTAssertEqual(supportedJSON["geminiUILanguageSource"] as? String, "ax")
        XCTAssertEqual(supportedJSON["geminiUILanguageSupport"] as? String, "supported")
        XCTAssertTrue(supported.text(locale: .en).contains("ui language"))
        XCTAssertTrue(supported.text(locale: .zhHans).contains("界面语言"))
        XCTAssertEqual(supported.nextStep(locale: .en), "none.")

        var unsupported = makeReadyReport(geminiVersion: "1.159.5.1849")
        unsupported.geminiUILanguage = "ja"
        unsupported.geminiUILanguageSource = "ax"
        XCTAssertTrue(unsupported.ready, "Unsupported UI language should WARN, not mark ready=false")
        XCTAssertTrue(unsupported.overallOK)
        XCTAssertEqual(unsupported.geminiUILanguageSupport, .unsupported)
        let unsupportedJSON = unsupported.jsonObject()
        XCTAssertEqual(unsupportedJSON["geminiUILanguage"] as? String, "ja")
        XCTAssertEqual(unsupportedJSON["geminiUILanguageSupport"] as? String, "unsupported")
        let enText = unsupported.text(locale: .en)
        XCTAssertTrue(enText.contains("WARN"))
        XCTAssertTrue(enText.contains(GeminiUILanguage.overrideEnglishCommand))
        XCTAssertTrue(unsupported.nextStep(locale: .en).contains(GeminiUILanguage.overrideEnglishCommand))
        let zhText = unsupported.text(locale: .zhHans)
        XCTAssertTrue(zhText.contains("界面语言"))
        XCTAssertTrue(zhText.contains(GeminiUILanguage.overrideEnglishCommand))
        XCTAssertTrue(unsupported.nextStep(locale: .zhHans).contains(GeminiUILanguage.overrideEnglishCommand))

        // When Gemini.app is not installed, UI language support stays unknown and row is omitted.
        var notInstalled = unsupported
        notInstalled.geminiInstalled = false
        XCTAssertEqual(notInstalled.geminiUILanguageSupport, .unknown)
        XCTAssertFalse(notInstalled.text(locale: .en).contains("ui language"))
    }
}
