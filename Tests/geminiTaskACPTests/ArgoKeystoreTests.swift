import CryptoKit
import Foundation

private final class MockKeychainFetcher: KeychainSecretFetching {
    var fetchCount = 0
    var result: Result<Data, KeystoreError>

    init(result: Result<Data, KeystoreError>) {
        self.result = result
    }

    func fetchGeminiKeysBlob(allowInteraction: Bool) throws -> Data {
        fetchCount += 1
        return try result.get()
    }
}

private final class BlockingKeychainFetcher: KeychainSecretFetching {
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    var fetchCount = 0
    var result: Result<Data, KeystoreError>

    init(result: Result<Data, KeystoreError>) {
        self.result = result
    }

    func fetchGeminiKeysBlob(allowInteraction: Bool) throws -> Data {
        fetchCount += 1
        entered.signal()
        _ = release.wait(timeout: .now() + 5)
        return try result.get()
    }
}

private final class KeychainPhaseRecorder {
    private let lock = NSLock()
    private var recorded: [KeychainInteractionPhase] = []

    func record(_ phase: KeychainInteractionPhase) {
        lock.lock()
        recorded.append(phase)
        lock.unlock()
    }

    var phases: [KeychainInteractionPhase] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
}

final class ArgoKeystoreTests {
    func runAll() throws {
        testInitIsLazy()
        try testValidKeystoreSelectsOnlyUserDataKeys()
        try testInvalidMagic()
        try testNoUserDataKey()
        try testNegativeCaching()
        try testScreenLockedBlocksFetch()
        try testReloadAfterCooldown()
        try testProbeLoadReturnsSortedVersions()
        try testNonInteractiveLoadDoesNotLatchAndShortCircuitsWhenLoaded()
        try testScreenLockRecoversWithoutLatch()
        try testKeychainErrorLatchesUntilProbeClears()
        try testTooManyKeyEntriesRejected()
        try testKeyDataSchemaWithCreationTime()
        try testKeyDataRejectsPayloadAtFieldThree()
        try testInteractiveWaitNotifiesThenAuthorizes()
        try testInteractiveWaitNotifiesDenied()
        try testFastFetchDoesNotNotify()
        try testNonInteractiveFetchDoesNotNotify()
        try testInteractionHandlerCanBeInstalledAfterInit()
    }

    private func keyBytes(_ key: SymmetricKey) -> Data {
        key.withUnsafeBytes { Data($0) }
    }

    private func expectError<T>(
        _ expected: KeystoreError,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () throws -> T
    ) {
        do {
            _ = try body()
            TestLog.fail("\(file):\(line) expected \(expected) but succeeded")
        } catch let error as KeystoreError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            TestLog.fail("\(file):\(line) unexpected error \(error)")
        }
    }

    func testInitIsLazy() {
        let fetcher = MockKeychainFetcher(result: .success(Data()))
        let keystore = ArgoKeystore(fetcher: fetcher, isScreenLockedCheck: { false })
        XCTAssertEqual(fetcher.fetchCount, 0)
        XCTAssertEqual(
            keystore.status(),
            KeystoreStatus(state: "unloaded", loadedVersions: [], failureReason: nil)
        )
    }

    func testValidKeystoreSelectsOnlyUserDataKeys() throws {
        let credentials = Data(repeating: 0xAA, count: 32)
        let v1 = Data(repeating: 0x11, count: 32)
        let v2 = Data(repeating: 0x22, count: 32)
        let blob = ArgoKeystore.encodeKeystoreForTesting(keys: [
            (keyID: 1, version: 1, payload: credentials),
            (keyID: 2, version: 1, payload: v1),
            (keyID: 2, version: 2, payload: v2),
        ])
        let fetcher = MockKeychainFetcher(result: .success(blob))
        let keystore = ArgoKeystore(fetcher: fetcher, isScreenLockedCheck: { false })

        XCTAssertEqual(keyBytes(try keystore.key(keyID: 2, version: 1, allowReload: false)), v1)
        XCTAssertEqual(keyBytes(try keystore.key(keyID: 2, version: 2, allowReload: false)), v2)
        expectError(.disallowedKeyID(1)) {
            try keystore.key(keyID: 1, version: 1, allowReload: false)
        }
        XCTAssertEqual(fetcher.fetchCount, 1)
    }

    func testInvalidMagic() throws {
        let blob = ArgoKeystore.encodeKeystoreForTesting(
            keys: [(keyID: 2, version: 1, payload: Data(repeating: 0x11, count: 32))],
            magic: 0x1234
        )
        expectError(.invalidMagic(0x1234)) {
            try ArgoKeystore.parseUserDataKeys(from: blob)
        }
    }

    func testNoUserDataKey() throws {
        let credentialsOnly = ArgoKeystore.encodeKeystoreForTesting(keys: [
            (keyID: 1, version: 1, payload: Data(repeating: 0xAA, count: 32)),
        ])
        expectError(.noUserDataKey) {
            try ArgoKeystore.parseUserDataKeys(from: credentialsOnly)
        }

        let wrongSize = ArgoKeystore.encodeKeystoreForTesting(keys: [
            (keyID: 2, version: 1, payload: Data(repeating: 0x11, count: 16)),
        ])
        expectError(.noUserDataKey) {
            try ArgoKeystore.parseUserDataKeys(from: wrongSize)
        }
    }

    func testNegativeCaching() throws {
        let errors: [KeystoreError] = [
            .keychainDenied(-128),
            .itemNotFound,
            .keychainError(-999),
        ]
        for error in errors {
            let fetcher = MockKeychainFetcher(result: .failure(error))
            let keystore = ArgoKeystore(fetcher: fetcher, isScreenLockedCheck: { false })

            expectError(error) {
                try keystore.key(keyID: 2, version: 1, allowReload: true)
            }
            expectError(error) {
                try keystore.key(keyID: 2, version: 1, allowReload: true)
            }
            XCTAssertEqual(fetcher.fetchCount, 1)
            XCTAssertEqual(keystore.status().state, "failed")
        }
    }

    func testScreenLockedBlocksFetch() throws {
        let blob = ArgoKeystore.encodeKeystoreForTesting(keys: [
            (keyID: 2, version: 1, payload: Data(repeating: 0x11, count: 32)),
        ])
        let fetcher = MockKeychainFetcher(result: .success(blob))
        let keystore = ArgoKeystore(
            fetcher: fetcher,
            allowInteraction: true,
            isScreenLockedCheck: { true }
        )

        expectError(.interactionNotAllowed(-25308)) {
            try keystore.key(keyID: 2, version: 1, allowReload: false)
        }
        XCTAssertEqual(fetcher.fetchCount, 0)
    }

    func testReloadAfterCooldown() throws {
        var clock: TimeInterval = 1000
        let v1 = Data(repeating: 0x11, count: 32)
        let v2 = Data(repeating: 0x22, count: 32)
        let fetcher = MockKeychainFetcher(result: .success(ArgoKeystore.encodeKeystoreForTesting(keys: [
            (keyID: 2, version: 1, payload: v1),
        ])))
        let keystore = ArgoKeystore(
            fetcher: fetcher,
            reloadCooldown: 60,
            isScreenLockedCheck: { false },
            now: { clock }
        )

        XCTAssertEqual(keyBytes(try keystore.key(keyID: 2, version: 1, allowReload: false)), v1)
        expectError(.missingKeyVersion(2)) {
            try keystore.key(keyID: 2, version: 2, allowReload: true)
        }
        XCTAssertEqual(fetcher.fetchCount, 1)

        clock += 61
        fetcher.result = .success(ArgoKeystore.encodeKeystoreForTesting(keys: [
            (keyID: 2, version: 1, payload: v1),
            (keyID: 2, version: 2, payload: v2),
        ]))
        XCTAssertEqual(keyBytes(try keystore.key(keyID: 2, version: 2, allowReload: true)), v2)
        XCTAssertEqual(fetcher.fetchCount, 2)
        XCTAssertEqual(keyBytes(try keystore.key(keyID: 2, version: 1, allowReload: false)), v1)

        clock += 61
        fetcher.result = .failure(.keychainDenied(-128))
        expectError(.missingKeyVersion(3)) {
            try keystore.key(keyID: 2, version: 3, allowReload: true)
        }
        XCTAssertEqual(keyBytes(try keystore.key(keyID: 2, version: 2, allowReload: false)), v2)
        XCTAssertEqual(keystore.status().state, "loaded")
    }

    func testProbeLoadReturnsSortedVersions() throws {
        let v1 = Data(repeating: 0x11, count: 32)
        let v2 = Data(repeating: 0x22, count: 32)
        let blob = ArgoKeystore.encodeKeystoreForTesting(keys: [
            (keyID: 2, version: 2, payload: v2),
            (keyID: 2, version: 1, payload: v1),
        ])
        let fetcher = MockKeychainFetcher(result: .success(blob))
        let keystore = ArgoKeystore(fetcher: fetcher, isScreenLockedCheck: { false })

        switch keystore.probeLoad(allowInteraction: false) {
        case .success(let versions):
            XCTAssertEqual(versions, [1, 2])
        case .failure(let error):
            TestLog.fail("probeLoad failed: \(error)")
        }
        XCTAssertEqual(keystore.status().state, "loaded")
        XCTAssertEqual(keystore.status().loadedVersions, [1, 2])
        XCTAssertEqual(fetcher.fetchCount, 1)
    }

    func testNonInteractiveLoadDoesNotLatchAndShortCircuitsWhenLoaded() throws {
        let v1 = Data(repeating: 0x11, count: 32)
        let blob = ArgoKeystore.encodeKeystoreForTesting(keys: [
            (keyID: 2, version: 1, payload: v1),
        ])
        var locked = false
        let fetcher = MockKeychainFetcher(result: .failure(.keychainDenied(-25293)))
        let keystore = ArgoKeystore(
            fetcher: fetcher,
            allowInteraction: true,
            isScreenLockedCheck: { locked }
        )

        // Non-interactive denial must NOT latch so a later interactive load still succeeds.
        switch keystore.loadNonInteractiveIfNeeded() {
        case .success:
            TestLog.fail("expected non-interactive load failure")
        case .failure(let error):
            XCTAssertEqual(error, .keychainDenied(-25293))
        }
        XCTAssertEqual(keystore.status().state, "unloaded")
        XCTAssertEqual(fetcher.fetchCount, 1)

        // Subsequent interactive load succeeds.
        fetcher.result = .success(blob)
        XCTAssertEqual(keyBytes(try keystore.key(keyID: 2, version: 1, allowReload: false)), v1)
        XCTAssertEqual(fetcher.fetchCount, 2)
        XCTAssertEqual(keystore.status().state, "loaded")

        // Once loaded, loadNonInteractiveIfNeeded short-circuits without Keychain IPC even under screen lock.
        locked = true
        fetcher.result = .failure(.keychainDenied(-128))
        switch keystore.loadNonInteractiveIfNeeded() {
        case .success(let versions):
            XCTAssertEqual(versions, [1])
        case .failure(let error):
            TestLog.fail("expected loaded short-circuit, got \(error)")
        }
        XCTAssertEqual(fetcher.fetchCount, 2)
    }

    func testScreenLockRecoversWithoutLatch() throws {
        let v1 = Data(repeating: 0x11, count: 32)
        let blob = ArgoKeystore.encodeKeystoreForTesting(keys: [
            (keyID: 2, version: 1, payload: v1),
        ])
        let fetcher = MockKeychainFetcher(result: .success(blob))
        var locked = true
        let keystore = ArgoKeystore(
            fetcher: fetcher,
            allowInteraction: true,
            isScreenLockedCheck: { locked }
        )
        expectError(.interactionNotAllowed(-25308)) {
            try keystore.key(keyID: 2, version: 1, allowReload: false)
        }
        XCTAssertEqual(fetcher.fetchCount, 0)
        XCTAssertEqual(keystore.status().state, "unloaded")

        locked = false
        XCTAssertEqual(keyBytes(try keystore.key(keyID: 2, version: 1, allowReload: false)), v1)
        XCTAssertEqual(fetcher.fetchCount, 1)
    }

    func testKeychainErrorLatchesUntilProbeClears() throws {
        let fetcher = MockKeychainFetcher(result: .failure(.keychainError(-999)))
        let keystore = ArgoKeystore(fetcher: fetcher, isScreenLockedCheck: { false })
        expectError(.keychainError(-999)) {
            try keystore.key(keyID: 2, version: 1, allowReload: true)
        }
        expectError(.keychainError(-999)) {
            try keystore.key(keyID: 2, version: 1, allowReload: true)
        }
        XCTAssertEqual(fetcher.fetchCount, 1)

        let v1 = Data(repeating: 0x11, count: 32)
        fetcher.result = .success(ArgoKeystore.encodeKeystoreForTesting(keys: [
            (keyID: 2, version: 1, payload: v1),
        ]))
        switch keystore.probeLoad(allowInteraction: false) {
        case .success(let versions):
            XCTAssertEqual(versions, [1])
        case .failure(let error):
            TestLog.fail("probeLoad should clear latch: \(error)")
        }
        XCTAssertEqual(keyBytes(try keystore.key(keyID: 2, version: 1, allowReload: false)), v1)
        XCTAssertEqual(fetcher.fetchCount, 2)
    }

    func testKeyDataSchemaWithCreationTime() throws {
        let payload = Data(repeating: 0x33, count: 32)
        let blob = ArgoKeystore.encodeKeystoreForTesting(
            keys: [(keyID: 2, version: 1, payload: payload)],
            creationTime: 1_735_000_000
        )
        let versions = try ArgoKeystore.parseUserDataKeys(from: blob)
        XCTAssertEqual(versions.count, 1)
        XCTAssertEqual(keyBytes(versions[1]!), payload)
    }

    func testKeyDataRejectsPayloadAtFieldThree() throws {
        let blob = encodeLegacyBuggyKeystore(payload: Data(repeating: 0x11, count: 32))
        expectError(.noUserDataKey) {
            try ArgoKeystore.parseUserDataKeys(from: blob)
        }
    }

    private func blobForTests() -> Data {
        ArgoKeystore.encodeKeystoreForTesting(keys: [
            (keyID: 2, version: 1, payload: Data(repeating: 0x11, count: 32)),
        ])
    }

    private func waitForPhase(
        _ phase: KeychainInteractionPhase,
        recorder: KeychainPhaseRecorder,
        timeout: TimeInterval = 2
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if recorder.phases.contains(phase) { return true }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return recorder.phases.contains(phase)
    }

    func testInteractiveWaitNotifiesThenAuthorizes() throws {
        let fetcher = BlockingKeychainFetcher(result: .success(blobForTests()))
        let recorder = KeychainPhaseRecorder()
        let keystore = ArgoKeystore(
            fetcher: fetcher,
            allowInteraction: true,
            isScreenLockedCheck: { false },
            interactionNotificationDelay: 0.05,
            interactionHandler: { recorder.record($0) }
        )
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            _ = try? keystore.key(keyID: 2, version: 1, allowReload: false)
            done.signal()
        }
        XCTAssertEqual(fetcher.entered.wait(timeout: .now() + 2), .success)
        XCTAssertTrue(waitForPhase(.waitingForUser, recorder: recorder))
        fetcher.release.signal()
        XCTAssertEqual(done.wait(timeout: .now() + 2), .success)
        XCTAssertTrue(waitForPhase(.authorized, recorder: recorder))
        XCTAssertEqual(recorder.phases, [.waitingForUser, .authorized])
    }

    func testInteractiveWaitNotifiesDenied() throws {
        let fetcher = BlockingKeychainFetcher(result: .failure(.keychainDenied(-128)))
        let recorder = KeychainPhaseRecorder()
        let keystore = ArgoKeystore(
            fetcher: fetcher,
            allowInteraction: true,
            isScreenLockedCheck: { false },
            interactionNotificationDelay: 0.05,
            interactionHandler: { recorder.record($0) }
        )
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            _ = try? keystore.key(keyID: 2, version: 1, allowReload: false)
            done.signal()
        }
        XCTAssertEqual(fetcher.entered.wait(timeout: .now() + 2), .success)
        XCTAssertTrue(waitForPhase(.waitingForUser, recorder: recorder))
        fetcher.release.signal()
        XCTAssertEqual(done.wait(timeout: .now() + 2), .success)
        XCTAssertTrue(waitForPhase(.denied, recorder: recorder))
        XCTAssertEqual(recorder.phases, [.waitingForUser, .denied])
    }

    func testFastFetchDoesNotNotify() throws {
        let recorder = KeychainPhaseRecorder()
        let keystore = ArgoKeystore(
            fetcher: MockKeychainFetcher(result: .success(blobForTests())),
            allowInteraction: true,
            isScreenLockedCheck: { false },
            interactionNotificationDelay: 0.2,
            interactionHandler: { recorder.record($0) }
        )
        _ = try keystore.key(keyID: 2, version: 1, allowReload: false)
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(recorder.phases, [])
    }

    func testNonInteractiveFetchDoesNotNotify() throws {
        let fetcher = BlockingKeychainFetcher(result: .success(blobForTests()))
        let recorder = KeychainPhaseRecorder()
        let keystore = ArgoKeystore(
            fetcher: fetcher,
            allowInteraction: false,
            isScreenLockedCheck: { false },
            interactionNotificationDelay: 0.05,
            interactionHandler: { recorder.record($0) }
        )
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            _ = try? keystore.key(keyID: 2, version: 1, allowReload: false)
            done.signal()
        }
        XCTAssertEqual(fetcher.entered.wait(timeout: .now() + 2), .success)
        Thread.sleep(forTimeInterval: 0.15)
        XCTAssertEqual(recorder.phases, [])
        fetcher.release.signal()
        XCTAssertEqual(done.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(recorder.phases, [])
    }

    func testInteractionHandlerCanBeInstalledAfterInit() throws {
        let fetcher = BlockingKeychainFetcher(result: .success(blobForTests()))
        let recorder = KeychainPhaseRecorder()
        let keystore = ArgoKeystore(
            fetcher: fetcher,
            allowInteraction: true,
            isScreenLockedCheck: { false },
            interactionNotificationDelay: 0.05
        )
        keystore.setInteractionHandler { recorder.record($0) }
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            _ = try? keystore.key(keyID: 2, version: 1, allowReload: false)
            done.signal()
        }
        XCTAssertEqual(fetcher.entered.wait(timeout: .now() + 2), .success)
        XCTAssertTrue(waitForPhase(.waitingForUser, recorder: recorder))
        fetcher.release.signal()
        XCTAssertEqual(done.wait(timeout: .now() + 2), .success)
        XCTAssertTrue(waitForPhase(.authorized, recorder: recorder))
    }

    private func encodeLegacyBuggyKeystore(payload: Data) -> Data {
        var entry = Data()
        appendTestVarintField(&entry, field: 1, value: 2)
        appendTestVarintField(&entry, field: 2, value: 1)
        appendTestBytesField(&entry, field: 3, value: payload)
        var blob = Data()
        appendTestVarintField(&blob, field: 1, value: 0xDEADBEEE)
        appendTestBytesField(&blob, field: 2, value: entry)
        return blob
    }

    private func appendTestVarintField(_ data: inout Data, field: UInt64, value: UInt64) {
        appendTestVarint((field << 3) | 0, to: &data)
        appendTestVarint(value, to: &data)
    }

    private func appendTestBytesField(_ data: inout Data, field: UInt64, value: Data) {
        appendTestVarint((field << 3) | 2, to: &data)
        appendTestVarint(UInt64(value.count), to: &data)
        data.append(value)
    }

    private func appendTestVarint(_ value: UInt64, to data: inout Data) {
        var remaining = value
        while remaining >= 0x80 {
            data.append(UInt8((remaining & 0x7F) | 0x80))
            remaining >>= 7
        }
        data.append(UInt8(remaining))
    }

    func testTooManyKeyEntriesRejected() throws {
        var keys: [(keyID: UInt32, version: UInt32, payload: Data)] = []
        for version in 1...33 {
            keys.append((keyID: 2, version: UInt32(version), payload: Data(repeating: UInt8(version), count: 32)))
        }
        let blob = ArgoKeystore.encodeKeystoreForTesting(keys: keys)
        expectError(.malformedKeystore("too many key entries")) {
            try ArgoKeystore.parseUserDataKeys(from: blob)
        }
    }
}
