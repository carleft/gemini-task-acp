import Darwin
import Foundation

private var unitTestSandboxRoot: URL = {
    let env = ProcessInfo.processInfo.environment
    let parentPath = env["TMPDIR"].flatMap { raw -> String? in
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: trimmed, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }
        return trimmed
    }
    let parent = parentPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
        ?? FileManager.default.temporaryDirectory
    let root = parent
        .appendingPathComponent("gemini-task-acp-unit-\(getpid())-\(UUID().uuidString)", isDirectory: true)
        .resolvingSymlinksInPath()
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    for sub in ["home", "tmp", "state", "gemini"] {
        let url = root.appendingPathComponent(sub, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    return root
}()

func cleanupUnitTestSandbox() {
    try? FileManager.default.removeItem(at: unitTestSandboxRoot)
}

atexit(cleanupUnitTestSandbox)

for key in Array(ProcessInfo.processInfo.environment.keys)
where key.hasPrefix("GEMINI_TASK_ACP_") || key.hasPrefix("T3CODE_") {
    unsetenv(key)
}

let unitHome = unitTestSandboxRoot.appendingPathComponent("home", isDirectory: true).path
let unitTmp = unitTestSandboxRoot.appendingPathComponent("tmp", isDirectory: true).path
let unitState = unitTestSandboxRoot.appendingPathComponent("state", isDirectory: true).path
let unitGemini = unitTestSandboxRoot.appendingPathComponent("gemini", isDirectory: true).path

_ = setenv("HOME", unitHome, 1)
_ = setenv("CFFIXED_USER_HOME", unitHome, 1)
_ = setenv("TMPDIR", unitTmp, 1)
_ = setenv("GEMINI_TASK_ACP_STATE_DIR", unitState, 1)
_ = setenv(BridgeLogStore.envKey, "off", 1)
_ = setenv("GEMINI_TASK_ACP_AUTO_WAKE", "0", 1)
_ = setenv("GEMINI_TASK_ACP_KEYCHAIN_INTERACTION", "0", 1)
_ = setenv("GEMINI_TASK_ACP_TRACE_CONTENT", "0", 1)
_ = setenv("GEMINI_TASK_ACP_ACCOUNT_CONFIG", unitGemini + "/account_config", 1)
_ = setenv("GEMINI_TASK_ACP_CHAT_STORE", unitGemini + "/ChatInfo2.store", 1)
_ = setenv("GEMINI_TASK_ACP_PLIST", unitGemini + "/com.google.GeminiMacOS.plist", 1)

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
    ("DeleteControlFlow", { try DeleteControlFlowTests().runAll() }),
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
    ("P0FileOwnership", { try P0FileOwnershipRegressionTests().runAll() }),
    ("P06Send", { try P06SendTests().runAll() }),
    ("P06Stop", { try P06StopTests().runAll() }),
    ("P06Isolation", { try P06IsolationTests().runAll() }),
    ("P11Remediation", { try P11RemediationTests().runAll() }),
    ("P12Remediation", { try P12RemediationTests().runAll() }),
    ("P13Remediation", { try P13RemediationTests().runAll() }),
    ("P14Remediation", { try P14RemediationTests().runAll() }),
    ("TransportWrite", { try TransportWriteTests().runAll() }),
    ("V060Blocker", { try V060BlockerTests().runAll() }),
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
        exit(2)
    }
} else {
    selected = suites
}

for suite in selected {
    runSection(suite.name, suite.run)
}

if TestLog.failures > 0 {
    writeStderr("\(TestLog.failures) assertion(s) failed\n")
    exit(1)
}
if parsed.filtered {
    writeStderr("filtered tests passed (\(selected.count)/\(suites.count) sections)\n")
} else {
    writeStderr("all tests passed\n")
}