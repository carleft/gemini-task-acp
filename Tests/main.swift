import Foundation

runSection("FocusGuard") { try FocusGuardTests().runAll() }
runSection("FolderAuth") { try FolderAuthTests().runAll() }
runSection("StreamingDiff") { try StreamingDiffTests().runAll() }
runSection("MarkdownParagraphNormalizer") { try MarkdownParagraphNormalizerTests().runAll() }
runSection("ClientAdapter") { try ClientAdapterTests().runAll() }
runSection("AcpServer") { try AcpServerTests().runAll() }
runSection("ArgoCrypt") { try ArgoCryptTests().runAll() }
runSection("ArgoKeystore") { try ArgoKeystoreTests().runAll() }
runSection("ChatStoreReader") { try ChatStoreReaderTests().runAll() }
runSection("SidebarLocate") { try SidebarLocateTests().runAll() }
runSection("DBReplySource") { try DBReplySourceTests().runAll() }
runSection("NewChatBinding") { try NewChatBindingTests().runAll() }
runSection("TurnLog") { try TurnLogTests().runAll() }
runSection("TurnTrace") { try TurnTraceTests().runAll() }
runSection("TurnPipeline") { try TurnPipelineTests().runAll() }
runSection("ToolCallImage") { try ToolCallImageTests().runAll() }
runSection("DBConsentCard") { try DBConsentCardTests().runAll() }
runSection("RichMediaAndGuard") { try RichMediaAndGuardTests().runAll() }
runSection("ImageInputAndPromptGuard") { try ImageInputAndPromptGuardTests().runAll() }
runSection("ReduceAXOperations") { try ReduceAXOperationsTests().runAll() }
runSection("ChatHistoryCleanup") { try ChatHistoryCleanupTests().runAll() }
runSection("AXSelfHeal") { try AXSelfHealTests().runAll() }
runSection("L10n") { try L10nTests().runAll() }
runSection("CliLocalization") { try CliLocalizationTests().runAll() }
runSection("AcpLocalization") { try AcpLocalizationTests().runAll() }
runSection("GeminiUICatalogBilingual") { try GeminiUICatalogBilingualTests().runAll() }
runSection("ErrorLocalization") { try ErrorLocalizationTests().runAll() }

if TestLog.failures > 0 {
    FileHandle.standardError.write(Data("\(TestLog.failures) assertion(s) failed\n".utf8))
    exit(1)
}
FileHandle.standardError.write(Data("all tests passed\n".utf8))
