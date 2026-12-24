import Foundation

final class L10nTests {
    func runAll() throws {
        testLocaleResolution()
        testLocalePrecedence()
        testLanguageVariable()
        testAppleLanguagesIgnored()
        testPick()
        testDriverErrorKind()
    }

    private func testLocaleResolution() {
        XCTAssertEqual(L10n.resolve(environment: [:]), .en)
        XCTAssertEqual(L10n.resolve(environment: ["LANG": ""]), .en)
        XCTAssertEqual(L10n.resolve(environment: ["LANG": "zh_CN.UTF-8"]), .zhHans)
        XCTAssertEqual(L10n.resolve(environment: ["LANG": "zh-Hans"]), .zhHans)
        XCTAssertEqual(L10n.resolve(environment: ["LANG": "zh_SG.UTF-8"]), .zhHans)
        XCTAssertEqual(L10n.resolve(environment: ["LANG": "zh"]), .zhHans)
        XCTAssertEqual(L10n.resolve(environment: ["LANG": "zh_CN.GB18030@euro"]), .zhHans)
        XCTAssertEqual(L10n.resolve(environment: ["LANG": "C"]), .en)
        XCTAssertEqual(L10n.resolve(environment: ["LANG": "POSIX"]), .en)
        XCTAssertEqual(L10n.resolve(environment: ["LANG": "fr_FR.UTF-8"]), .en)
        XCTAssertEqual(L10n.resolve(environment: ["LANG": "en_US.UTF-8"]), .en)
        XCTAssertEqual(L10n.resolve(environment: ["LANG": "  zh_CN.UTF-8  "]), .zhHans)
    }

    private func testLocalePrecedence() {
        XCTAssertEqual(
            L10n.resolve(environment: ["LC_ALL": "zh_CN.UTF-8", "LC_MESSAGES": "en_US.UTF-8", "LANG": "en_US.UTF-8"]),
            .zhHans
        )
        XCTAssertEqual(
            L10n.resolve(environment: ["LC_ALL": "", "LC_MESSAGES": "zh_CN.UTF-8", "LANG": "en_US.UTF-8"]),
            .zhHans
        )
        XCTAssertEqual(
            L10n.resolve(environment: ["LC_ALL": "", "LC_MESSAGES": "", "LANG": "zh_CN.UTF-8"]),
            .zhHans
        )
        XCTAssertEqual(
            L10n.resolve(environment: ["LC_ALL": "fr_FR.UTF-8", "LANG": "zh_CN.UTF-8"]),
            .en
        )
    }

    private func testAppleLanguagesIgnored() {
        XCTAssertEqual(
            L10n.resolve(environment: ["AppleLanguages": "zh-Hans", "AppleLocale": "zh_CN"]),
            .en
        )
    }

    private func testLanguageVariable() {
        XCTAssertEqual(
            L10n.resolve(environment: ["LANGUAGE": "zh_CN:en", "LANG": "en_US.UTF-8"]),
            .zhHans
        )
        XCTAssertEqual(
            L10n.resolve(environment: ["LANGUAGE": "zh", "LANG": "en_US.UTF-8"]),
            .zhHans
        )
        XCTAssertEqual(
            L10n.resolve(environment: ["LANGUAGE": "en:zh", "LANG": "zh_CN.UTF-8"]),
            .en
        )
        XCTAssertEqual(
            L10n.resolve(environment: ["LANGUAGE": "fr:zh_CN", "LANG": "en_US.UTF-8"]),
            .zhHans
        )
        XCTAssertEqual(
            L10n.resolve(environment: ["LANGUAGE": "fr", "LANG": "zh_CN.UTF-8"]),
            .en
        )
        XCTAssertEqual(
            L10n.resolve(environment: ["LANGUAGE": "zh_CN", "LANG": "fr_FR.UTF-8"]),
            .zhHans
        )
        XCTAssertEqual(
            L10n.resolve(environment: ["LANGUAGE": "zh_CN", "LC_ALL": "C", "LANG": "en_US.UTF-8"]),
            .en
        )
        XCTAssertEqual(
            L10n.resolve(environment: ["LANGUAGE": "zh_CN", "LC_ALL": "POSIX", "LANG": "en_US.UTF-8"]),
            .en
        )
        XCTAssertEqual(
            L10n.resolve(environment: ["LANGUAGE": "zh_CN", "LC_ALL": "C.UTF-8", "LANG": "en_US.UTF-8"]),
            .en
        )
        XCTAssertEqual(
            L10n.resolve(environment: ["LANGUAGE": "zh_CN", "LC_ALL": "", "LANG": "en_US.UTF-8"]),
            .zhHans
        )
        XCTAssertEqual(
            L10n.resolve(environment: ["LANGUAGE": "", "LANG": "zh_CN.UTF-8"]),
            .zhHans
        )
        XCTAssertEqual(
            L10n.resolve(environment: ["LANGUAGE": "zh_CN"]),
            .en
        )
        XCTAssertEqual(
            L10n.resolve(environment: ["LANGUAGE": "xx_YY:zh_CN", "LANG": "en_US.UTF-8"]),
            .zhHans
        )
        XCTAssertEqual(
            L10n.resolve(environment: ["LANGUAGE": ":", "LANG": "zh_CN.UTF-8"]),
            .zhHans
        )
        XCTAssertEqual(
            L10n.resolve(environment: ["LANGUAGE": "::", "LANG": "en_US.UTF-8"]),
            .en
        )
        XCTAssertEqual(
            L10n.resolve(environment: ["LANGUAGE": ":", "LANG": "zh_CN.UTF-8", "LC_ALL": "C"]),
            .en
        )
    }

    private func testPick() {
        XCTAssertEqual(L10n.pick(.en, en: "a", zh: "b"), "a")
        XCTAssertEqual(L10n.pick(.zhHans, en: "a", zh: "b"), "b")
    }

    private func testDriverErrorKind() {
        let plain = DriverError(message: "x")
        XCTAssertNil(plain.kind)
        XCTAssertEqual(plain.description, "x")

        let tagged = DriverError(message: "y", kind: .notSignedIn)
        XCTAssertEqual(tagged.kind, .notSignedIn)
        XCTAssertEqual(tagged.description, "y")
    }
}
