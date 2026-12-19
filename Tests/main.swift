import Foundation

runSection("ProbeLogic") { try ProbeLogicTests().runAll() }
runSection("FolderAuth") { try FolderAuthTests().runAll() }
runSection("StreamingDiff") { try StreamingDiffTests().runAll() }
runSection("MessageExtractor") { try MessageExtractorTests().runAll() }
runSection("TitleSync") { try TitleSyncTests().runAll() }
runSection("ClientAdapter") { try ClientAdapterTests().runAll() }
runSection("AcpServer") { try AcpServerTests().runAll() }
runSection("ArgoCrypt") { try ArgoCryptTests().runAll() }
runSection("ArgoKeystore") { try ArgoKeystoreTests().runAll() }
runSection("ChatStoreReader") { try ChatStoreReaderTests().runAll() }
runSection("DBReplySource") { try DBReplySourceTests().runAll() }
runSection("LightweightAXControl") { try LightweightAXControlTests().runAll() }
runSection("TurnLog") { try TurnLogTests().runAll() }
runSection("TurnTrace") { try TurnTraceTests().runAll() }

if TestLog.failures > 0 {
    FileHandle.standardError.write(Data("\(TestLog.failures) assertion(s) failed\n".utf8))
    exit(1)
}
FileHandle.standardError.write(Data("all tests passed\n".utf8))
