import Foundation

public enum GeminiTaskACPCLI {
    public static func run(arguments: [String]) -> Int32 {
        if arguments.contains("--help") || arguments.contains("-h") {
            FileHandle.standardOutput.write(Data(helpText.utf8))
            return 0
        }
        let mock = arguments.contains("--mock")
        let args = arguments.filter { $0 != "--mock" }
        if args.isEmpty || args == ["acp"] {
            return AcpServer.run(mock: mock)
        }
        if args[0] == "--version" || args[0] == "-v" {
            FileHandle.standardOutput.write(Data((Product.cliVersionLine + "\n").utf8))
            return 0
        }
        switch args[0] {
        case "doctor":
            return DoctorCommand.run(Array(args.dropFirst()))
        case "probe-db":
            return ProbeDBCommand.run(Array(args.dropFirst()))
        case "gc-chats":
            return GCChatsCommand.run(Array(args.dropFirst()))
        default:
            StderrLog.write("Unknown command \(args[0]). \(usage)", prefixed: false)
            return 2
        }
    }
}

private let usage = "Usage: \(Product.name) [acp|--mock|doctor|probe-db|gc-chats|--version]"

private let helpText = """
\(usage)

\(Product.name)
\(Product.name) acp [--mock]
  Start the ACP v1 stdio server. Same as no arguments. --mock does not touch Gemini and is for protocol tests.
\(Product.name) --version
  Print \(Product.cliVersionLine).
\(Product.name) doctor [--json] [--check-decrypt]
  Check Accessibility, Gemini.app, account, ChatInfo2.store, authorized folders, current model, and session cleanup status.
  Does not access Keychain by default. --check-decrypt reads the key and decrypts the latest assistant message, printing metadata only.
  Exit codes: 0 ready (or no --check-decrypt), 1 --check-decrypt failed, 2 argument error.
\(Product.name) probe-db [--json] [--no-interaction] [--watch] [--samples N] [--interval-ms 250] [--chat <uuid>] [--pk <N>] [--dump-proto]
  Read-only sample of the decrypted metadata timeline for the latest assistant row in ChatInfo2.store; never prints body text.
  --pk checks only the given Z_PK; combine with --dump-proto to dump that row's decrypted protobuf structure (requires --pk).
  Exit codes: 0 success, 1 decryption or database failure, 2 argument error.
\(Product.name) gc-chats [--apply] [--delegated-only|--all] [--older-than <seconds>] [--json]
  Clean up expired empty session records and orphan Gemini conversations. Dry-run by default (preview only); only empty shells and explicitly marked delegated conversations by default.
  --older-than defaults to GEMINI_TASK_ACP_GC_MIN_AGE (default 3600 seconds).
  Exit codes: 0 success, 1 deletion or database read failure, 2 argument error.

"""
