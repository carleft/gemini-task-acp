import Foundation

enum TestLog {
    static var failures = 0

    static func fail(_ message: String) {
        failures += 1
        FileHandle.standardError.write(Data(("FAIL " + message + "\n").utf8))
    }
}

func XCTFail(_ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
    TestLog.fail("\(file):\(line) \(message)")
}

func XCTAssertEqual<T: Equatable>(
    _ lhs: T,
    _ rhs: T,
    _ message: String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    if lhs != rhs {
        TestLog.fail("\(file):\(line) \(lhs) != \(rhs) \(message)")
    }
}

func XCTAssertNotEqual<T: Equatable>(
    _ lhs: T,
    _ rhs: T,
    _ message: String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    if lhs == rhs {
        TestLog.fail("\(file):\(line) \(lhs) == \(rhs) \(message)")
    }
}

func XCTAssertTrue(_ condition: Bool, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
    if !condition {
        TestLog.fail("\(file):\(line) expected true \(message)")
    }
}

func XCTAssertFalse(_ condition: Bool, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
    if condition {
        TestLog.fail("\(file):\(line) expected false \(message)")
    }
}

func XCTAssertNil(_ value: Any?, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
    if value != nil {
        TestLog.fail("\(file):\(line) expected nil, got \(String(describing: value)) \(message)")
    }
}

func XCTAssertNotNil(_ value: Any?, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
    if value == nil {
        TestLog.fail("\(file):\(line) expected non-nil \(message)")
    }
}

func XCTAssertGreaterThan<T: Comparable>(
    _ lhs: T,
    _ rhs: T,
    _ message: String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    if lhs <= rhs {
        TestLog.fail("\(file):\(line) \(lhs) <= \(rhs) \(message)")
    }
}

func runSection(_ name: String, _ body: () throws -> Void) {
    do {
        try body()
        FileHandle.standardError.write(Data(("ok \(name)\n").utf8))
    } catch {
        TestLog.fail("\(name) threw \(error)")
    }
}
