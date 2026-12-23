import Foundation

public enum GeminiTaskACPCLI {
    public static func run(arguments: [String]) -> Int32 {
        let mock = arguments.contains("--mock")
        let args = arguments.filter { $0 != "--mock" }
        if args.isEmpty {
            return AcpServer.run(mock: mock)
        }
        switch args[0] {
        case "--help", "-h":
            FileHandle.standardOutput.write(Data(helpText.utf8))
            return 0
        case "--version", "-v", "-V":
            FileHandle.standardOutput.write(Data((Product.cliVersionLine + "\n").utf8))
            return 0
        case "doctor":
            return DoctorCommand.run(Array(args.dropFirst()))
        case "probe-db":
            return ProbeDBCommand.run(Array(args.dropFirst()))
        case "gc-chats":
            return GCChatsCommand.run(Array(args.dropFirst()))
        default:
            StderrLog.write(
                "Unknown command '\(args[0])'. Run '\(Product.name) --help' for usage.",
                prefixed: false
            )
            return 2
        }
    }
}

private let helpText = """
\(Product.cliVersionLine)
macOS ACP v1 stdio server for local Gemini.app (Task mode).

Usage:
  \(Product.name)                     Start the ACP v1 stdio server (default)
  \(Product.name) <command> [options]

Commands:
  doctor [--json] [--check-decrypt]   Check Accessibility, Gemini.app, store, and cleanup status
  gc-chats [--apply] [options]        Preview or clean up expired/orphan Gemini sessions (dry-run by default)

Options:
  -h, --help                          Show this help message
  -v, -V, --version                   Print version information

Run '\(Product.name) <command> --help' for command-specific options.
Exit codes: 0 success, 1 runtime/check failure, 2 invalid arguments.

"""
