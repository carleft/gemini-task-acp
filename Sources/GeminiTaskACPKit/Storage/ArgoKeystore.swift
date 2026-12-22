import CryptoKit
import Darwin
import Foundation
import LocalAuthentication
import Security

enum KeystoreError: Error, Equatable, CustomStringConvertible {
    case disallowedKeyID(UInt32)
    case keychainDenied(OSStatus)
    case interactionNotAllowed(OSStatus)
    case itemNotFound
    case keychainError(OSStatus)
    case invalidMagic(UInt64)
    case malformedKeystore(String)
    case noUserDataKey
    case missingKeyVersion(UInt32)
    case disabled

    var description: String {
        switch self {
        case .disallowedKeyID(let keyID):
            return "keystore key_id \(keyID) is not allowed"
        case .keychainDenied(let status):
            return "Keychain access denied (\(status))"
        case .interactionNotAllowed(let status):
            return "Keychain interaction not allowed (\(status))"
        case .itemNotFound:
            return "Keychain item not found"
        case .keychainError(let status):
            return "Keychain error (\(status))"
        case .invalidMagic(let magic):
            return String(format: "invalid keystore magic 0x%llX", magic)
        case .malformedKeystore(let reason):
            return "malformed keystore: \(reason)"
        case .noUserDataKey:
            return "keystore has no user-data key"
        case .missingKeyVersion(let version):
            return "missing key version \(version)"
        case .disabled:
            return "keystore disabled"
        }
    }
}

struct KeystoreStatus: Equatable {
    var state: String
    var loadedVersions: [UInt32]
    var failureReason: String?
}

protocol KeychainSecretFetching: AnyObject {
    func fetchGeminiKeysBlob(allowInteraction: Bool) throws -> Data
}

protocol KeyProviding: AnyObject {
    func key(keyID: UInt32, version: UInt32, allowReload: Bool) throws -> SymmetricKey
    func status() -> KeystoreStatus
    func probeLoad(allowInteraction: Bool) -> Result<[UInt32], KeystoreError>
    /// Non-interactive, non-latching read-only load; short-circuits when keys are already loaded.
    func loadNonInteractiveIfNeeded() -> Result<[UInt32], KeystoreError>
    func setInteractionHandler(_ handler: ((KeychainInteractionPhase) -> Void)?)
}

extension KeyProviding {
    func loadNonInteractiveIfNeeded() -> Result<[UInt32], KeystoreError> {
        let current = status()
        if current.state == "loaded", !current.loadedVersions.isEmpty {
            return .success(current.loadedVersions)
        }
        return probeLoad(allowInteraction: false)
    }

    func setInteractionHandler(_ handler: ((KeychainInteractionPhase) -> Void)?) {
        _ = handler
    }
}

final class SystemKeychainSecretFetcher: KeychainSecretFetching {
    static let service = "Gemini Safe Storage"
    static let account = "Gemini Keys"

    func fetchGeminiKeysBlob(allowInteraction: Bool) throws -> Data {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account,
            kSecReturnData as String: kCFBooleanTrue!,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        if !allowInteraction {
            let context = LAContext()
            context.interactionNotAllowed = true
            query[kSecUseAuthenticationContext as String] = context
        }

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        defer { item = nil }

        switch status {
        case errSecSuccess:
            guard let cfData = item, CFGetTypeID(cfData) == CFDataGetTypeID() else {
                throw KeystoreError.keychainError(errSecDecode)
            }
            let dataRef = cfData as! CFData
            let length = CFDataGetLength(dataRef)
            guard length > 0 else {
                throw KeystoreError.malformedKeystore("empty keystore blob")
            }
            var buffer = Data(count: length)
            let copied: Bool = buffer.withUnsafeMutableBytes { dest in
                guard let destBase = dest.baseAddress else { return false }
                guard let src = CFDataGetBytePtr(dataRef) else { return false }
                memcpy(destBase, src, length)
                return true
            }
            guard copied else {
                throw KeystoreError.keychainError(errSecDecode)
            }
            defer {
                buffer.withUnsafeMutableBytes { raw in
                    if let base = raw.baseAddress {
                        _ = memset_s(base, raw.count, 0, raw.count)
                    }
                }
            }
            return buffer
        case errSecItemNotFound:
            throw KeystoreError.itemNotFound
        case errSecUserCanceled, errSecAuthFailed:
            throw KeystoreError.keychainDenied(status)
        case errSecInteractionNotAllowed:
            throw KeystoreError.interactionNotAllowed(status)
        default:
            throw KeystoreError.keychainError(status)
        }
    }
}

final class ArgoKeystore: KeyProviding {
    static let userDataKeyID: UInt32 = 2
    static let expectedMagic: UInt64 = 0xDEADBEEE

    private enum LoadState {
        case unloaded
        case loaded
        case failed(KeystoreError)
    }

    private let fetcher: KeychainSecretFetching
    private let reloadCooldown: TimeInterval
    private let allowInteraction: Bool
    private let isScreenLockedCheck: () -> Bool
    private let now: () -> TimeInterval
    private let interactionNotificationDelay: TimeInterval
    private let lock = NSLock()

    private var loadState: LoadState = .unloaded
    private var keys: [UInt32: SymmetricKey] = [:]
    private var latchedFailure: KeystoreError?
    private var lastReloadAttempt: TimeInterval?
    private var interactionHandler: ((KeychainInteractionPhase) -> Void)?

    init(
        fetcher: KeychainSecretFetching = SystemKeychainSecretFetcher(),
        reloadCooldown: TimeInterval = 60,
        allowInteraction: Bool = true,
        isScreenLockedCheck: @escaping () -> Bool = { isScreenLocked() },
        now: @escaping () -> TimeInterval = { CFAbsoluteTimeGetCurrent() },
        interactionNotificationDelay: TimeInterval = 0.3,
        interactionHandler: ((KeychainInteractionPhase) -> Void)? = nil
    ) {
        self.fetcher = fetcher
        self.reloadCooldown = reloadCooldown
        self.allowInteraction = allowInteraction
        self.isScreenLockedCheck = isScreenLockedCheck
        self.now = now
        self.interactionNotificationDelay = interactionNotificationDelay
        self.interactionHandler = interactionHandler
    }

    func setInteractionHandler(_ handler: ((KeychainInteractionPhase) -> Void)?) {
        lock.lock()
        interactionHandler = handler
        lock.unlock()
    }

    func key(keyID: UInt32, version: UInt32, allowReload: Bool) throws -> SymmetricKey {
        guard keyID == Self.userDataKeyID else {
            throw KeystoreError.disallowedKeyID(keyID)
        }

        lock.lock()
        defer { lock.unlock() }

        if let latchedFailure {
            throw latchedFailure
        }

        switch loadState {
        case .loaded:
            if let key = keys[version] {
                return key
            }
            guard allowReload else {
                throw KeystoreError.missingKeyVersion(version)
            }
            let current = now()
            if let last = lastReloadAttempt, current - last < reloadCooldown {
                throw KeystoreError.missingKeyVersion(version)
            }
            lastReloadAttempt = current
            let reloadResult = performLoadLocked(
                allowInteraction: allowInteraction,
                isAutoLoad: true,
                latchOnFailure: false
            )
            switch reloadResult {
            case .success(let reloaded):
                keys = reloaded
                if let key = keys[version] {
                    return key
                }
                throw KeystoreError.missingKeyVersion(version)
            case .failure:
                throw KeystoreError.missingKeyVersion(version)
            }
        case .unloaded:
            let startedAt = now()
            let result = performLoadLocked(
                allowInteraction: allowInteraction,
                isAutoLoad: true,
                latchOnFailure: true
            )
            switch result {
            case .success(let loaded):
                keys = loaded
                lastReloadAttempt = startedAt
                guard let key = keys[version] else {
                    throw KeystoreError.missingKeyVersion(version)
                }
                return key
            case .failure(let error):
                throw error
            }
        case .failed(let error):
            throw error
        }
    }

    func status() -> KeystoreStatus {
        lock.lock()
        defer { lock.unlock() }
        switch loadState {
        case .unloaded:
            return KeystoreStatus(state: "unloaded", loadedVersions: [], failureReason: nil)
        case .loaded:
            return KeystoreStatus(state: "loaded", loadedVersions: keys.keys.sorted(), failureReason: nil)
        case .failed(let error):
            return KeystoreStatus(state: "failed", loadedVersions: keys.keys.sorted(), failureReason: error.description)
        }
    }

    func probeLoad(allowInteraction: Bool) -> Result<[UInt32], KeystoreError> {
        lock.lock()
        defer { lock.unlock() }

        let latchOnFailure: Bool
        switch loadState {
        case .unloaded, .failed:
            latchOnFailure = true
        case .loaded:
            latchOnFailure = false
        }

        let result = performLoadLocked(
            allowInteraction: allowInteraction,
            isAutoLoad: false,
            latchOnFailure: latchOnFailure
        )
        switch result {
        case .success(let loaded):
            latchedFailure = nil
            lastReloadAttempt = now()
            return .success(loaded.keys.sorted())
        case .failure(let error):
            return .failure(error)
        }
    }

    func loadNonInteractiveIfNeeded() -> Result<[UInt32], KeystoreError> {
        lock.lock()
        defer { lock.unlock() }

        if case .loaded = loadState {
            return .success(keys.keys.sorted())
        }
        if let latchedFailure {
            return .failure(latchedFailure)
        }
        let result = performLoadLocked(
            allowInteraction: false,
            isAutoLoad: false,
            latchOnFailure: false
        )
        switch result {
        case .success(let loaded):
            latchedFailure = nil
            lastReloadAttempt = now()
            return .success(loaded.keys.sorted())
        case .failure(let error):
            return .failure(error)
        }
    }

    private func performLoadLocked(
        allowInteraction: Bool,
        isAutoLoad: Bool,
        latchOnFailure: Bool
    ) -> Result<[UInt32: SymmetricKey], KeystoreError> {
        if isScreenLockedCheck() {
            return .failure(.interactionNotAllowed(errSecInteractionNotAllowed))
        }

        let waitNotifier: KeychainWaitNotifier?
        if allowInteraction, let interactionHandler {
            let notifier = KeychainWaitNotifier(
                handler: interactionHandler,
                delay: interactionNotificationDelay
            )
            notifier.start()
            waitNotifier = notifier
        } else {
            waitNotifier = nil
        }

        do {
            let blob = try fetcher.fetchGeminiKeysBlob(allowInteraction: allowInteraction)
            waitNotifier?.finish(granted: true)
            var scrub = blob
            defer {
                scrub.withUnsafeMutableBytes { raw in
                    if let base = raw.baseAddress {
                        _ = memset_s(base, raw.count, 0, raw.count)
                    }
                }
            }
            let loaded = try Self.parseUserDataKeys(from: scrub)
            keys = loaded
            loadState = .loaded
            return .success(loaded)
        } catch let error as KeystoreError {
            if latchOnFailure && Self.isLatchable(error, screenLocked: false) {
                latchedFailure = error
                loadState = .failed(error)
            }
            waitNotifier?.finish(granted: false)
            return .failure(error)
        } catch {
            let mapped = KeystoreError.keychainError(errSecInternalError)
            if latchOnFailure {
                latchedFailure = mapped
                loadState = .failed(mapped)
            }
            waitNotifier?.finish(granted: false)
            return .failure(mapped)
        }
    }

    private static func isLatchable(_ error: KeystoreError, screenLocked: Bool) -> Bool {
        if screenLocked {
            return false
        }
        switch error {
        case .interactionNotAllowed:
            return false
        case .keychainDenied, .itemNotFound, .invalidMagic, .malformedKeystore, .noUserDataKey, .keychainError:
            return true
        case .disallowedKeyID, .missingKeyVersion, .disabled:
            return false
        }
    }

    static let maxKeyEntries = 32

    static func parseUserDataKeys(from blob: Data) throws -> [UInt32: SymmetricKey] {
        let count = blob.count
        guard count > 0 else {
            throw KeystoreError.malformedKeystore("empty keystore")
        }

        let buffer = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: count)
        defer {
            if let base = buffer.baseAddress {
                _ = memset_s(base, count, 0, count)
            }
            buffer.deallocate()
        }
        blob.withUnsafeBytes { raw in
            if let source = raw.baseAddress {
                memcpy(buffer.baseAddress, source, count)
            }
        }

        guard let base = buffer.baseAddress else {
            throw KeystoreError.malformedKeystore("empty keystore")
        }
        let readBuffer = UnsafeBufferPointer(start: UnsafePointer(base), count: count)

        var magic: UInt64?
        var entries: [Range<Int>] = []
        do {
            try ProtobufWireReader.parse(readBuffer) { fieldNumber, value in
                switch (fieldNumber, value) {
                case (1, .varint(let value)):
                    magic = value
                case (2, .bytes(let range)):
                    entries.append(range)
                case (1, _):
                    throw KeystoreError.malformedKeystore("magic field is not a varint")
                case (2, _):
                    throw KeystoreError.malformedKeystore("key entry is not length-delimited")
                default:
                    break
                }
            }
        } catch let error as KeystoreError {
            throw error
        } catch {
            throw KeystoreError.malformedKeystore("invalid protobuf wire data")
        }

        guard let magic else {
            throw KeystoreError.malformedKeystore("missing magic")
        }
        guard magic == expectedMagic else {
            throw KeystoreError.invalidMagic(magic)
        }
        guard entries.count <= maxKeyEntries else {
            throw KeystoreError.malformedKeystore("too many key entries")
        }

        var extracted: [UInt32: SymmetricKey] = [:]
        for range in entries {
            let entry = UnsafeBufferPointer(rebasing: readBuffer[range])
            var keyID: UInt32?
            var version: UInt32?
            var payloadRange: Range<Int>?
            var invalid = false

            do {
                try ProtobufWireReader.parse(entry) { fieldNumber, value in
                    switch (fieldNumber, value) {
                    case (1, .varint(let value)):
                        if let parsed = UInt32(exactly: value) {
                            keyID = parsed
                        } else {
                            invalid = true
                        }
                    case (2, .varint(let value)):
                        if let parsed = UInt32(exactly: value) {
                            version = parsed
                        } else {
                            invalid = true
                        }
                    case (3, .varint):
                        break
                    case (4, .bytes(let range)):
                        payloadRange = range
                    case (1, _), (2, _), (3, _), (4, _):
                        invalid = true
                    default:
                        break
                    }
                }
            } catch {
                throw KeystoreError.malformedKeystore("invalid key entry")
            }

            guard !invalid,
                  let keyID,
                  keyID == Self.userDataKeyID,
                  let version,
                  let payloadRange,
                  payloadRange.count == 32 else {
                continue
            }

            guard let entryBase = entry.baseAddress else {
                continue
            }
            let payload = Data(bytes: entryBase.advanced(by: payloadRange.lowerBound), count: 32)
            extracted[version] = SymmetricKey(data: payload)
        }

        guard !extracted.isEmpty else {
            throw KeystoreError.noUserDataKey
        }
        return extracted
    }

    static func encodeKeystoreForTesting(
        keys: [(keyID: UInt32, version: UInt32, payload: Data)],
        magic: UInt64 = expectedMagic,
        creationTime: UInt64 = 1_700_000_000
    ) -> Data {
        var blob = Data()
        appendVarintField(&blob, field: 1, value: magic)
        for key in keys {
            var entry = Data()
            appendVarintField(&entry, field: 1, value: UInt64(key.keyID))
            appendVarintField(&entry, field: 2, value: UInt64(key.version))
            appendVarintField(&entry, field: 3, value: creationTime)
            appendBytesField(&entry, field: 4, value: key.payload)
            appendBytesField(&blob, field: 2, value: entry)
        }
        return blob
    }

    private static func appendVarintField(_ data: inout Data, field: UInt64, value: UInt64) {
        appendVarint((field << 3) | 0, to: &data)
        appendVarint(value, to: &data)
    }

    private static func appendBytesField(_ data: inout Data, field: UInt64, value: Data) {
        appendVarint((field << 3) | 2, to: &data)
        appendVarint(UInt64(value.count), to: &data)
        data.append(value)
    }

    private static func appendVarint(_ value: UInt64, to data: inout Data) {
        var remaining = value
        while remaining >= 0x80 {
            data.append(UInt8((remaining & 0x7F) | 0x80))
            remaining >>= 7
        }
        data.append(UInt8(remaining))
    }
}

/// Reports an interactive Keychain wait only after the fetch has actually been
/// blocked for `delay`, so an already-authorized fetch stays silent.
private final class KeychainWaitNotifier {
    private let handler: (KeychainInteractionPhase) -> Void
    private let delay: TimeInterval
    private let lock = NSLock()
    private var workItem: DispatchWorkItem?
    private var fired = false
    private var finished = false

    init(handler: @escaping (KeychainInteractionPhase) -> Void, delay: TimeInterval) {
        self.handler = handler
        self.delay = delay
    }

    func start() {
        guard delay > 0 else {
            fireIfNeeded()
            return
        }
        let item = DispatchWorkItem { [weak self] in self?.fireIfNeeded() }
        lock.lock()
        workItem = item
        lock.unlock()
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func fireIfNeeded() {
        lock.lock()
        defer { lock.unlock() }
        guard !finished, !fired else { return }
        fired = true
        handler(.waitingForUser)
    }

    func finish(granted: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return }
        finished = true
        workItem?.cancel()
        if fired {
            handler(granted ? .authorized : .denied)
        }
    }
}
