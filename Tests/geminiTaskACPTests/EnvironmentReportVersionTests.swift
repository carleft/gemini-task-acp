import Foundation

final class EnvironmentReportVersionTests {
    func runAll() throws {
        testReportWithoutVersionPreservesReadyAndTextAndJSON()
        testReportWithVersionFormatsEnAndZhAndJSONWithoutAffectingReady()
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
}
