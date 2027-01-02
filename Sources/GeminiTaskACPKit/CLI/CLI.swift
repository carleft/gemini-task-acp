import Foundation

public enum GeminiTaskACPCLI {
    public static func isAcpEntryArguments(_ arguments: [String]) -> Bool {
        let args = arguments.filter { $0 != "--mock" }
        return args.isEmpty || args == ["--acp"]
    }

    public static func run(arguments: [String]) -> Int32 {
        let mock = arguments.contains("--mock")
        let args = arguments.filter { $0 != "--mock" }
        if isAcpEntryArguments(arguments) {
            return AcpServer.run(mock: mock)
        }
        switch args[0] {
        case "--help", "-h":
            FileHandle.standardOutput.write(Data(helpText().utf8))
            return 0
        case "help":
            if args.count > 1 {
                StderrLog.write(
                    L10n.cliHelpUnexpectedArg(args[1], productName: Product.name),
                    prefixed: false
                )
                return 2
            }
            FileHandle.standardOutput.write(Data(helpText().utf8))
            return 0
        case "--version", "-v", "-V":
            FileHandle.standardOutput.write(Data((Product.cliVersionLine + "\n").utf8))
            return 0
        case "config":
            return ConfigCommand.run(Array(args.dropFirst()))
        case "doctor":
            return DoctorCommand.run(Array(args.dropFirst()))
        case "authorize-keychain":
            return AuthorizeKeychainCommand.run(Array(args.dropFirst()))
        case "bugreport":
            return BugreportCommand.run(Array(args.dropFirst()))
        case "probe-db":
            return ProbeDBCommand.run(Array(args.dropFirst()))
        case "gc-chats":
            return GCChatsCommand.run(Array(args.dropFirst()))
        case "recover-turn":
            return RecoverTurnCommand.run(Array(args.dropFirst()))
        default:
            StderrLog.write(
                L10n.cliUnknownCommand(args[0], productName: Product.name),
                prefixed: false
            )
            return 2
        }
    }

    static func helpText(locale: AppLocale = L10n.current) -> String {
        L10n.cliHelpText(productName: Product.name, versionLine: Product.cliVersionLine, locale: locale)
    }
}
