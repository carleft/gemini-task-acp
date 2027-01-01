import Darwin
import Foundation

final class P13RemediationTests {
    func runAll() throws {
        try testConfigResolveInvalidShowsEffectiveDefault()
        try testUserConfigWriteRejectsOversizedPayload()
        testBoundedRuntimeSecondsRejectExtremeValues()
        testTurnLogSecondsNeverTraps()
        try testInterleavedTurnLogDoesNotPolluteLastTurn()
        try testSessionRegistryStatusTaxonomy()
        try testPathCanonicalizerPreservesTrailingSpaces()
    }

    private func makeTempDir(_ name: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    func testConfigResolveInvalidShowsEffectiveDefault() throws {
        let dir = try makeTempDir("p13-config")
        defer { try? FileManager.default.removeItem(at: dir) }
        let env = ["GEMINI_TASK_ACP_STATE_DIR": dir.path]
        let cfgURL = dir.appendingPathComponent(UserConfig.fileName)
        try UserConfig.save(UserConfig(values: ["delete-on-close": "typo", "auto-wake": "maybe"]), to: cfgURL)

        let deleteDetail = UserConfig.resolveDetail(key: .deleteOnClose, environment: env)
        XCTAssertFalse(deleteDetail.isValid)
        XCTAssertEqual(deleteDetail.effectiveValue, "off")
        XCTAssertEqual(deleteDetail.rawValue, "typo")

        let wakeDetail = UserConfig.resolveDetail(key: .autoWake, environment: env)
        XCTAssertFalse(wakeDetail.isValid)
        XCTAssertEqual(wakeDetail.effectiveValue, "true")

        var stdout = Data()
        XCTAssertEqual(ConfigCommand.run([], environment: env, locale: .en, writeStdout: { stdout.append($0) }, writeStderr: { _ in }), 0)
        let listed = String(data: stdout, encoding: .utf8) ?? ""
        XCTAssertTrue(listed.contains("delete-on-close  off  (config; raw=typo; invalid)"))
        XCTAssertTrue(listed.contains("auto-wake        true  (config; raw=maybe; invalid)"))
    }

    func testUserConfigWriteRejectsOversizedPayload() throws {
        let dir = try makeTempDir("p13-config-size")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent(UserConfig.fileName)

        func payloadSize(keyCount: Int) throws -> Int {
            var values: [String: String] = [:]
            for index in 0..<keyCount {
                values["pad-\(index)"] = String(repeating: "x", count: 96)
            }
            var data = try JSONSerialization.data(withJSONObject: values, options: [.prettyPrinted, .sortedKeys])
            data.append(0x0A)
            return data.count
        }

        var lo = 1
        var hi = 10_000
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if try payloadSize(keyCount: mid) <= UserConfig.maxFileBytes {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        let atLimit = lo

        var atValues: [String: String] = [:]
        for index in 0..<atLimit {
            atValues["pad-\(index)"] = String(repeating: "x", count: 96)
        }
        try UserConfig.save(UserConfig(values: atValues), to: url)
        var before = stat()
        guard lstat(url.path, &before) == 0 else {
            XCTFail("seed config missing")
            return
        }

        var overValues = atValues
        overValues["pad-\(atLimit)"] = String(repeating: "y", count: 96)
        do {
            try UserConfig.save(UserConfig(values: overValues), to: url)
            XCTFail("expected oversized write to fail")
        } catch UserConfigError.fileTooLarge {
            // expected
        } catch {
            XCTFail("unexpected error \(error)")
        }

        var after = stat()
        guard lstat(url.path, &after) == 0 else {
            XCTFail("config file removed")
            return
        }
        XCTAssertEqual(before.st_ino, after.st_ino)
        XCTAssertEqual(Int(before.st_size), Int(after.st_size))
    }

    func testBoundedRuntimeSecondsRejectExtremeValues() {
        let env = [
            "GEMINI_TASK_ACP_TURN_TIMEOUT": "inf",
            "GEMINI_TASK_ACP_DB_SETTLE": "1e100",
            "GEMINI_TASK_ACP_ERROR_GRACE": "nan",
        ]
        XCTAssertNil(RuntimeConfig.turnTimeout(environment: env))
        XCTAssertEqual(RuntimeConfig.dbSettleInterval(environment: env), 2.0)
        XCTAssertEqual(RuntimeConfig.errorGrace(environment: env), 15)
        XCTAssertEqual(TurnLog.layerLine(layer: "x", turnId: "t", obsSeq: 0, event: "e", fields: "dbSettle=\(BoundedTime.logSeconds(1e100))"), "[x] turnId=t obsSeq=0 e dbSettle=1e+100")
    }

    func testTurnLogSecondsNeverTraps() {
        XCTAssertEqual(BoundedTime.logSeconds(.infinity), "inf")
        XCTAssertEqual(BoundedTime.logSeconds(Double(Int.max) + 100), String(format: "%g", Double(Int.max) + 100))
    }

    func testInterleavedTurnLogDoesNotPolluteLastTurn() throws {
        let dir = try makeTempDir("p13-turnlog")
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = TurnLog(environment: [:], directory: dir.path)
        let second = TurnLog(environment: [:], directory: dir.path)
        first.begin(sessionId: "s1", chatUUID: "c1", prompt: "one", turnId: "turn-one", replySource: "db", dbSettle: 2, dbCompleteSettle: 0.15)
        first.event("turn-one-marker", dedupe: false)
        second.begin(sessionId: "s2", chatUUID: "c2", prompt: "two", turnId: "turn-two", replySource: "db", dbSettle: 2, dbCompleteSettle: 0.15)
        first.event("turn-one-after-begin", dedupe: false)
        let lastTurn = try String(contentsOfFile: dir.appendingPathComponent("last-turn.log").path, encoding: .utf8)
        XCTAssertFalse(lastTurn.contains("turn-one-marker"))
        XCTAssertFalse(lastTurn.contains("turn-one-after-begin"))
        XCTAssertTrue(lastTurn.contains("turn-two"))
    }

    func testSessionRegistryStatusTaxonomy() throws {
        let dir = try makeTempDir("p13-sessions")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SessionStore(directory: dir, environment: [:])
        XCTAssertEqual(store.registryLoadStatus(), .missing)

        try Data("[]".utf8).write(to: dir.appendingPathComponent("sessions.json"))
        let empty = SessionStore(directory: dir, environment: [:])
        XCTAssertEqual(empty.registryLoadStatus(), .empty)

        try Data("{".utf8).write(to: dir.appendingPathComponent("sessions.json"))
        let corrupt = SessionStore(directory: dir, environment: [:])
        XCTAssertEqual(corrupt.registryLoadStatus(), .corrupt)

        let partialJSON = """
        [{"sessionId":"good","chatUUID":"c","cwd":"/tmp","model":"m","title":"","createdAt":1,"updatedAt":1,"turnCount":0},{"bad":true}]
        """.data(using: .utf8)!
        try partialJSON.write(to: dir.appendingPathComponent("sessions.json"))
        let partial = SessionStore(directory: dir, environment: [:])
        XCTAssertEqual(partial.registryLoadStatus(), .partial(loaded: 1, skipped: 1))
    }

    func testPathCanonicalizerPreservesTrailingSpaces() throws {
        let root = try makeTempDir("p13-path")
        defer { try? FileManager.default.removeItem(at: root) }
        let spaced = root.appendingPathComponent("trail ").path
        try Data().write(to: URL(fileURLWithPath: spaced))
        let canonicalSpaced = PathCanonicalizer.canonical(spaced)
        XCTAssertTrue(canonicalSpaced.hasSuffix("trail ") || canonicalSpaced.hasSuffix("trail"))
        XCTAssertNotEqual(PathCanonicalizer.canonical(spaced), PathCanonicalizer.canonical(spaced.trimmingCharacters(in: .whitespaces)))
    }
}