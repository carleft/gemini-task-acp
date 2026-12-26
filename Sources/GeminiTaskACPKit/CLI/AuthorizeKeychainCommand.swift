import Foundation

struct KeychainAuthorizationResult: Equatable {
    var keychainAuthorized: Bool
    var decryptVerified: Bool
    var keystoreState: String
    var error: String?

    func jsonObject() -> [String: Any] {
        [
            "keychainAuthorized": keychainAuthorized,
            "decryptVerified": decryptVerified,
            "keystoreState": keystoreState,
            "error": error ?? NSNull(),
        ]
    }

    func renderedText() -> String {
        var lines = [
            "keychainAuthorized: \(keychainAuthorized)",
            "decryptVerified: \(decryptVerified)",
            "keystoreState: \(keystoreState)",
        ]
        if let error, !error.isEmpty {
            lines.append("error: \(error)")
        }
        return lines.joined(separator: "\n")
    }
}

/// Unlisted helper command invoked by setup tooling to perform an explicit,
/// interactive Keychain authorization and metadata-only decrypt check.
/// Never prints key material or chat plaintext.
enum AuthorizeKeychainCommand {
    static func helpText(locale: AppLocale = L10n.current) -> String {
        L10n.authorizeKeychainHelpText(productName: Product.name, locale: locale)
    }

    static func run(_ arguments: [String]) -> Int32 {
        let locale = L10n.current
        let sessions = SessionStore()
        let driver = LiveGeminiAXDriver(sessions: sessions)
        return run(
            arguments,
            checkProvider: {
                let report = driver.checkDecrypt(allowInteraction: true)
                return result(from: report)
            },
            locale: locale,
            writeStdout: { FileHandle.standardOutput.write($0) },
            writeStderr: { StderrLog.write($0, prefixed: false) }
        )
    }

    static func result(from report: DecryptCheckReport) -> KeychainAuthorizationResult {
        let authorized = report.keystoreState == "loaded" || !report.loadedKeyVersions.isEmpty
        return KeychainAuthorizationResult(
            keychainAuthorized: authorized,
            decryptVerified: authorized && report.ok,
            keystoreState: report.keystoreState,
            error: report.error
        )
    }

    static func run(
        _ arguments: [String],
        checkProvider: @escaping () -> KeychainAuthorizationResult,
        locale: AppLocale = L10n.current,
        writeStdout: @escaping (Data) -> Void,
        writeStderr: @escaping (String) -> Void = { StderrLog.write($0, prefixed: false) }
    ) -> Int32 {
        if arguments.contains("--help") || arguments.contains("-h") {
            writeStdout(Data((helpText(locale: locale) + "\n").utf8))
            return 0
        }
        var json = false
        for arg in arguments {
            if arg == "--json" {
                json = true
            } else {
                writeStderr(L10n.authorizeKeychainUnknownArgument(arg, locale: locale))
                return 2
            }
        }

        let outcome = checkProvider()
        if json {
            guard let data = try? JSONSerialization.data(
                withJSONObject: outcome.jsonObject(),
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            ) else {
                writeStderr("authorize-keychain failed to encode JSON")
                return 1
            }
            writeStdout(data)
            writeStdout(Data("\n".utf8))
        } else {
            writeStdout(Data((outcome.renderedText() + "\n").utf8))
        }
        return outcome.keychainAuthorized ? 0 : 1
    }
}
