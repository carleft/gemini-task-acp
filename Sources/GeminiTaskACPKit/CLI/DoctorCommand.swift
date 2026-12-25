import Darwin
import Foundation

enum DoctorCommand {
    private struct Style {
        let colorEnabled: Bool

        func sgr(_ code: String, _ text: String) -> String {
            guard colorEnabled else { return text }
            return "\u{1B}[\(code)m\(text)\u{1B}[0m"
        }

        func bold(_ text: String) -> String { sgr("1", text) }
        func dim(_ text: String) -> String { sgr("2", text) }
        func heading(_ text: String) -> String { sgr("1;36", text) }

        func status(_ text: String) -> String {
            switch text.trimmingCharacters(in: .whitespaces) {
            case "PASS":
                return sgr("32", text)
            case "WARN":
                return sgr("33", text)
            case "FAIL":
                return sgr("31", text)
            case "INFO":
                return sgr("36", text)
            case "SKIP":
                return sgr("90", text)
            default:
                return text
            }
        }
    }

    static func helpText(locale: AppLocale = L10n.current) -> String {
        L10n.doctorHelpText(productName: Product.name, locale: locale)
    }

    static var helpText: String {
        helpText(locale: L10n.current)
    }

    static func run(_ arguments: [String]) -> Int32 {
        let locale = L10n.current
        if arguments.contains("--help") || arguments.contains("-h") {
            FileHandle.standardOutput.write(Data((helpText(locale: locale) + "\n").utf8))
            return 0
        }
        let sessions = SessionStore()
        let driver = LiveGeminiAXDriver(sessions: sessions)
        let chatStore = PersistentChatStore()
        return run(
            arguments,
            healthProvider: { driver.health() },
            decryptCheckProvider: { driver.checkDecrypt() },
            sessionCleanupProvider: {
                GCChatsCommand.inspectReclaimable(sessions: sessions, chatExists: { chatUUID in
                    guard let exists = try chatStore.withReader({ reader in
                        try reader.chatExists(chatUUID: chatUUID)
                    }) else {
                        throw DriverError(message: "cannot open ChatInfo2.store read-only")
                    }
                    return exists
                })
            },
            colorEnabled: defaultColorEnabled(),
            locale: locale,
            writeStdout: { FileHandle.standardOutput.write($0) }
        )
    }

    static func run(
        _ arguments: [String],
        healthProvider: @escaping () -> EnvironmentReport,
        decryptCheckProvider: @escaping () -> DecryptCheckReport,
        sessionCleanupProvider: (() -> SessionCleanupReport)? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = NSHomeDirectory(),
        colorEnabled: Bool = false,
        locale: AppLocale = L10n.current,
        writeStdout: @escaping (Data) -> Void
    ) -> Int32 {
        if arguments.contains("--help") || arguments.contains("-h") {
            writeStdout(Data((helpText(locale: locale) + "\n").utf8))
            return 0
        }
        var json = false
        var checkDecrypt = false
        var bundleMode = false
        var bundleOutPath: String? = nil
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "--json" {
                json = true
            } else if argument == "--check-decrypt" {
                checkDecrypt = true
            } else if argument == "--bundle" {
                bundleMode = true
                if index + 1 < arguments.count && !arguments[index + 1].hasPrefix("-") {
                    let next = arguments[index + 1]
                    guard let cleaned = RuntimeConfig.cleaned(next) else {
                        StderrLog.write(L10n.doctorErrorBundlePath(locale: locale), prefixed: false)
                        return 2
                    }
                    bundleOutPath = cleaned
                    index += 1
                }
            } else if argument.hasPrefix("--bundle=") {
                bundleMode = true
                let raw = String(argument.dropFirst("--bundle=".count))
                guard let cleaned = RuntimeConfig.cleaned(raw) else {
                    StderrLog.write(L10n.doctorErrorBundlePath(locale: locale), prefixed: false)
                    return 2
                }
                bundleOutPath = cleaned
            } else {
                StderrLog.write(L10n.doctorUnknownArgument(argument, locale: locale), prefixed: false)
                return 2
            }
            index += 1
        }
        if bundleMode {
            let bundleOptions = BugreportOptions(
                outPath: bundleOutPath,
                turnsCount: 5,
                checkDecrypt: checkDecrypt,
                outputDirectory: false,
                json: json,
                help: false
            )
            return BugreportCommand.execute(
                options: bundleOptions,
                healthProvider: healthProvider,
                decryptCheckProvider: decryptCheckProvider,
                sessionCleanupProvider: sessionCleanupProvider,
                environment: environment,
                homeDirectory: homeDirectory,
                locale: locale,
                writeStdout: writeStdout
            )
        }
        var report = healthProvider()
        if checkDecrypt {
            report.decryptCheck = decryptCheckProvider()
        }
        if let sessionCleanupProvider {
            report.sessionCleanup = sessionCleanupProvider()
        }
        if json {
            guard let data = try? JSONSerialization.data(
                withJSONObject: report.jsonObject(checkDecryptFailed: checkDecrypt && report.decryptCheck?.ok == false),
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            ) else {
                StderrLog.write("doctor failed to encode report")
                return 1
            }
            writeStdout(data)
            writeStdout(Data("\n".utf8))
        } else {
            writeStdout(Data((render(report, colorEnabled: colorEnabled, locale: locale) + "\n").utf8))
        }
        if checkDecrypt, report.decryptCheck?.ok == false {
            return 1
        }
        return 0
    }

    static func shouldUseColor(isTTY: Bool, environment: [String: String]) -> Bool {
        guard isTTY else { return false }
        if let noColor = environment["NO_COLOR"], !noColor.isEmpty { return false }
        if environment["TERM"] == "dumb" { return false }
        return true
    }

    private static func defaultColorEnabled() -> Bool {
        shouldUseColor(
            isTTY: isatty(STDOUT_FILENO) != 0,
            environment: ProcessInfo.processInfo.environment
        )
    }

    private static func render(
        _ report: EnvironmentReport,
        colorEnabled: Bool,
        locale: AppLocale = L10n.current
    ) -> String {
        let style = Style(colorEnabled: colorEnabled)
        return report.renderedLines(
            bold: style.bold,
            dim: style.dim,
            heading: style.heading,
            status: style.status,
            locale: locale
        ).joined(separator: "\n")
    }
}
