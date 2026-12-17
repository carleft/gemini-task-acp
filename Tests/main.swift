import Foundation

runSection("ProbeLogic") { try ProbeLogicTests().runAll() }
runSection("MVP") { try MVPTests().runAll() }

if TestLog.failures > 0 {
    FileHandle.standardError.write(Data("\(TestLog.failures) assertion(s) failed\n".utf8))
    exit(1)
}
FileHandle.standardError.write(Data("all tests passed\n".utf8))
