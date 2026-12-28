import Darwin
import Foundation

// Prevent unit tests from writing into the user's real ~/.config/gemini-task-acp/
// unless a test explicitly overrides env vars via withEnvironment.
_ = setenv(BridgeLogStore.envKey, "off", 1)
let unitTestSandboxRoot = FileManager.default.temporaryDirectory
    .appendingPathComponent("gemini-task-acp-unit-\(getpid())-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: unitTestSandboxRoot, withIntermediateDirectories: true)
_ = setenv("GEMINI_TASK_ACP_STATE_DIR", unitTestSandboxRoot.path, 1)

func cleanupUnitTestSandbox() {
    try? FileManager.default.removeItem(at: unitTestSandboxRoot)
}

let suites: [(name: String, run: () throws -> Void)] = [
    ("FocusGuard", { try FocusGuardTests().runAll() }),
    ("FolderAuth", { try FolderAuthTests().runAll() }),
    ("StreamingDiff", { try StreamingDiffTests().runAll() }),
    ("MarkdownParagraphNormalizer", { try MarkdownParagraphNormalizerTests().runAll() }),
    ("ClientAdapter", { try ClientAdapterTests().runAll() }),
    ("AcpServer", { try AcpServerTests().runAll() }),
    ("ArgoCrypt", { try ArgoCryptTests().runAll() }),
    ("ArgoKeystore", { try ArgoKeystoreTests().runAll() }),
    ("ChatStoreReader", { try ChatStoreReaderTests().runAll() }),
    ("SidebarLocate", { try SidebarLocateTests().runAll() }),
    ("DBReplySource", { try DBReplySourceTests().runAll() }),
    ("NewChatBinding", { try NewChatBindingTests().runAll() }),
    ("TurnLog", { try TurnLogTests().runAll() }),
    ("TurnTrace", { try TurnTraceTests().runAll() }),
    ("TurnPipeline", { try TurnPipelineTests().runAll() }),
    ("TimeoutDiagnostics", { try TimeoutDiagnosticsTests().runAll() }),
    ("TurnTerminalOutcome", { try TurnTerminalOutcomeTests().runAll() }),
    ("ToolCallImage", { try ToolCallImageTests().runAll() }),
    ("DBConsentCard", { try DBConsentCardTests().runAll() }),
    ("RichMediaAndGuard", { try RichMediaAndGuardTests().runAll() }),
    ("ImageInputAndPromptGuard", { try ImageInputAndPromptGuardTests().runAll() }),
    ("ReduceAXOperations", { try ReduceAXOperationsTests().runAll() }),
    ("ChatHistoryCleanup", { try ChatHistoryCleanupTests().runAll() }),
    ("AXSelfHeal", { try AXSelfHealTests().runAll() }),
    ("L10n", { try L10nTests().runAll() }),
    ("CliLocalization", { try CliLocalizationTests().runAll() }),
    ("AcpLocalization", { try AcpLocalizationTests().runAll() }),
    ("GeminiUICatalogBilingual", { try GeminiUICatalogBilingualTests().runAll() }),
    ("ErrorLocalization", { try ErrorLocalizationTests().runAll() }),
    ("PermissionCancel", { try PermissionCancelTests().runAll() }),
    ("AXProcessLock", { try AXProcessLockTests().runAll() }),
    ("AccessibilityPrompt", { try AccessibilityPromptTests().runAll() }),
    ("ModelPickerCache", { try ModelPickerCacheTests().runAll() }),
    ("EnvironmentReportVersion", { try EnvironmentReportVersionTests().runAll() }),
    ("BridgeLog", { try BridgeLogTests().runAll() }),
    ("BugreportAndDrift", { try BugreportAndDriftTests().runAll() }),
    ("SetupConfigAndDoctor", { try SetupConfigAndDoctorTests().runAll() }),
]

private func writeStderr(_ text: String) {
    FileHandle.standardError.write(Data(text.utf8))
}

private func parseArgs(_ args: [String]) -> (listOnly: Bool, selectors: [String], filtered: Bool) {
    var listOnly = false
    var selectors: [String] = []
    var filtered = false
    var i = 0
    while i < args.count {
        let arg = args[i]
        if arg == "--list" {
            listOnly = true
        } else if arg == "--suite" {
            guard i + 1 < args.count else {
                writeStderr("error: --suite requires a value\n")
                exit(2)
            }
            i += 1
            filtered = true
            let parts = args[i].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            selectors.append(contentsOf: parts)
        } else if arg.hasPrefix("--suite=") {
            filtered = true
            let raw = String(arg.dropFirst("--suite=".count))
            let parts = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            selectors.append(contentsOf: parts)
        } else {
            writeStderr("error: unknown argument '\(arg)' (supported: --list, --suite <name|name1,name2>)\n")
            exit(2)
        }
        i += 1
    }
    return (listOnly, selectors, filtered)
}

let parsed = parseArgs(Array(CommandLine.arguments.dropFirst()))

if parsed.listOnly {
    for suite in suites {
        print(suite.name)
    }
    cleanupUnitTestSandbox()
    exit(0)
}

let selected: [(name: String, run: () throws -> Void)]
if parsed.filtered {
    if parsed.selectors.isEmpty {
        writeStderr("error: --suite requires at least one suite name\n")
        exit(2)
    }
    var matchedNames = Set<String>()
    for selector in parsed.selectors {
        let exact = suites.filter { $0.name == selector }
        if !exact.isEmpty {
            for s in exact { matchedNames.insert(s.name) }
        } else {
            let needle = selector.lowercased()
            for s in suites where s.name.lowercased().contains(needle) {
                matchedNames.insert(s.name)
            }
        }
    }
    selected = suites.filter { matchedNames.contains($0.name) }
    if selected.isEmpty {
        writeStderr("error: no test suites matched '\(parsed.selectors.joined(separator: ","))'\n")
        cleanupUnitTestSandbox()
        exit(2)
    }
} else {
    selected = suites
}

for suite in selected {
    runSection(suite.name, suite.run)
}

cleanupUnitTestSandbox()

if TestLog.failures > 0 {
    writeStderr("\(TestLog.failures) assertion(s) failed\n")
    exit(1)
}
if parsed.filtered {
    writeStderr("filtered tests passed (\(selected.count)/\(suites.count) sections)\n")
} else {
    writeStderr("all tests passed\n")
}
