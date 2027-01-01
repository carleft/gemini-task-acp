import Darwin
import Foundation

/// Persistent read-only SQLite handle to `ChatInfo2.store`, avoiding per-poll open/close
/// and repeated `account_config` reads. Reopens automatically if the path or inode changes.
final class PersistentChatStore {
    private let lock = NSLock()
    private var resolvedLocation = StoreLocation(alias: nil, aliasSource: "", path: "")
    private var resolvedAt: TimeInterval = 0
    private var reader: ChatStoreReader?
    private var storeDevice: UInt64 = 0
    private var storeInode: UInt64 = 0
    private var openGeneration: UInt64 = 0
    private let pathRefreshInterval: TimeInterval
    private let locationProvider: () -> StoreLocation

    var generation: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return openGeneration
    }

    init(
        pathProvider: @escaping () -> String,
        pathRefreshInterval: TimeInterval = 0
    ) {
        self.locationProvider = {
            let path = pathProvider()
            return StoreLocation(alias: nil, aliasSource: "path-provider", path: path)
        }
        self.pathRefreshInterval = pathRefreshInterval
    }

    init(
        locationProvider: @escaping () -> StoreLocation,
        pathRefreshInterval: TimeInterval = 0
    ) {
        self.locationProvider = locationProvider
        self.pathRefreshInterval = pathRefreshInterval
    }

    convenience init() {
        self.init(locationProvider: { AccountResolver.resolveStore() }, pathRefreshInterval: 0)
    }

    func currentPath(forceRefresh: Bool = false) -> String {
        lock.lock()
        defer { lock.unlock() }
        return resolveLocationLocked(forceRefresh: forceRefresh).path
    }

    private func checkedDatabase(_ reader: ChatStoreReader) throws -> ChatDatabase {
        let file = fileIdentity(reader.path)
        let current = locationProvider()
        guard !current.isAmbiguous, file.device != 0, file.inode != 0,
              file.device == storeDevice, file.inode == storeInode,
              current.path == reader.path else { throw BindingError.unavailable }
        return ChatDatabase(store: self, path: reader.path, generation: openGeneration,
                            device: file.device, inode: file.inode)
    }

    func verifiedSnapshot<T>(_ body: (ChatStoreReader) throws -> T) throws -> (T, ChatDatabase) {
        guard let pair = try withReaderWithGeneration({ reader in
            let value = try reader.withReadSnapshot { try body(reader) }
            return (value, try checkedDatabase(reader))
        }) else { throw BindingError.unavailable }
        return pair.value
    }

    func binding(_ id: String) throws -> ChatBinding {
        guard let result = try withReaderWithGeneration({ reader in
            let row = try reader.verifiedBinding(id)
            return ChatBinding(database: try checkedDatabase(reader), uuid: row.0, aliases: row.1)
        }) else { throw BindingError.unavailable }
        return result.value
    }

    func disappeared(_ target: ChatBinding) -> Bool {
        (try? confirmedAbsent(target.aliases, database: target.database)) == true
    }

    func confirmedAbsent(_ aliases: Set<String>, database: ChatDatabase) throws -> Bool {
        guard database.store === self, !aliases.isEmpty,
              let result = try withReaderWithGeneration(expectedPath: database.path, { reader in
            let empty = try reader.withReadSnapshot {
                try aliases.allSatisfy { try reader.chats(matching: $0).isEmpty }
            }
            guard try checkedDatabase(reader) == database else { throw BindingError.unavailable }
            return empty
        }) else { throw BindingError.unavailable }
        return result.value
    }

    private func rejectUnlessPinned(
        expectedStorePin: TurnStoreReadPin?,
        generation: UInt64,
        device: UInt64,
        inode: UInt64
    ) throws {
        guard let expectedStorePin,
              !expectedStorePin.accepts(
                actualGeneration: generation,
                device: device,
                inode: inode
              ) else { return }
        throw StoreError.storeChanged(TurnDBDiagnostics.storeIdentityMismatch)
    }

    func withReaderWithGeneration<T>(
        expectedPath: String? = nil,
        expectedStorePin: TurnStoreReadPin? = nil,
        _ body: (ChatStoreReader) throws -> T
    ) throws -> (value: T, generation: UInt64, path: String, device: UInt64, inode: UInt64)? {
        lock.lock()
        let location = resolveLocationLocked(forceRefresh: false)
        if location.isAmbiguous {
            reader = nil
            storeDevice = 0
            storeInode = 0
            lock.unlock()
            throw StoreError.ambiguousStore(
                "Multiple Gemini account stores found and active account is unresolved"
            )
        }
        if let expected = expectedPath, !expected.isEmpty, location.path != expected {
            lock.unlock()
            throw StoreError.storeChanged("chat store switched during operation")
        }
        let initialPath = location.path
        do {
            guard let active = try openReaderLocked(location: location, forceReopen: false) else {
                lock.unlock()
                return nil
            }
            let generation = openGeneration
            let device = storeDevice
            let inode = storeInode
            try rejectUnlessPinned(
                expectedStorePin: expectedStorePin,
                generation: generation,
                device: device,
                inode: inode
            )
            let value = try body(active)
            lock.unlock()
            return (value, generation, active.path, device, inode)
        } catch {
            let transient = (error as? StoreError)?.isTransient == true
                || (error as? SQLiteFailure)?.isTransient == true
            let isStoreChanged = (error as? StoreError).map {
                if case .storeChanged = $0 { return true }
                return false
            } ?? false
            if (error is StoreError || error is SQLiteFailure) && !isStoreChanged {
                reader = nil
                storeDevice = 0
                storeInode = 0
            }
            if !transient {
                lock.unlock()
                throw error
            }
            lock.unlock()
            usleep(20_000)
            lock.lock()
            defer { lock.unlock() }
            let reopenedLocation = resolveLocationLocked(forceRefresh: true)
            if reopenedLocation.isAmbiguous {
                reader = nil
                storeDevice = 0
                storeInode = 0
                throw StoreError.ambiguousStore(
                    "Multiple Gemini account stores found and active account is unresolved"
                )
            }
            if reopenedLocation.path != initialPath
                || (expectedPath.map { !$0.isEmpty && reopenedLocation.path != $0 } ?? false) {
                reader = nil
                storeDevice = 0
                storeInode = 0
                throw StoreError.storeChanged("chat store changed during transient retry")
            }
            guard let reopened = try openReaderLocked(location: reopenedLocation, forceReopen: true) else {
                return nil
            }
            try rejectUnlessPinned(
                expectedStorePin: expectedStorePin,
                generation: openGeneration,
                device: storeDevice,
                inode: storeInode
            )
            let value = try body(reopened)
            return (value, openGeneration, reopened.path, storeDevice, storeInode)
        }
    }

    func withReader<T>(
        expectedPath: String? = nil,
        _ body: (ChatStoreReader) throws -> T
    ) throws -> T? {
        try withReaderWithGeneration(expectedPath: expectedPath, body)?.value
    }

    private func resolveLocationLocked(forceRefresh: Bool) -> StoreLocation {
        let now = CFAbsoluteTimeGetCurrent()
        if !forceRefresh, !resolvedLocation.path.isEmpty, now - resolvedAt < pathRefreshInterval {
            return resolvedLocation
        }
        let location = locationProvider()
        if location.isAmbiguous {
            return location
        }
        resolvedLocation = location
        resolvedAt = now
        return location
    }

    private func openReaderLocked(location: StoreLocation, forceReopen: Bool) throws -> ChatStoreReader? {
        let path = location.path
        guard !path.isEmpty, FileManager.default.isReadableFile(atPath: path) else {
            reader = nil
            storeDevice = 0
            storeInode = 0
            return nil
        }
        let identity = fileIdentity(path)
        if !forceReopen,
           let existing = reader,
           existing.path == path,
           identity.device != 0,
           identity.device == storeDevice,
           identity.inode == storeInode {
            return existing
        }
        let opened = try ChatStoreReader(path: path)
        reader = opened
        storeDevice = identity.device
        storeInode = identity.inode
        openGeneration &+= 1
        return opened
    }

    private func fileIdentity(_ path: String) -> (device: UInt64, inode: UInt64) {
        var info = stat()
        guard stat(path, &info) == 0 else { return (0, 0) }
        return (UInt64(info.st_dev), UInt64(info.st_ino))
    }
}

/// Zero-UI-cost file-system watcher on `ChatInfo2.store-wal` (and `ChatInfo2.store`).
/// Wakes listeners immediately when Gemini commits a new chat or message bytes.
final class WALWatcher {
    private let watcher: SQLiteFileWatcher
    private let onChange: () -> Void

    init(onChange: @escaping () -> Void) {
        self.onChange = onChange
        watcher = SQLiteFileWatcher(label: "gemini-task-acp.wal", debounceDelay: 0)
    }

    func watch(storePath: String) {
        watcher.watch(databasePath: storePath) { [weak self] in
            self?.onChange()
        }
    }

    func stop() {
        watcher.stop()
    }
}

/// Thread-safe wakeup signal for WAL commits and explicit turn events.
final class WALEventSignal {
    private let condition = NSCondition()
    private var generation: UInt64 = 0
    private var stopped = false

    func currentGeneration() -> UInt64 {
        condition.lock()
        defer { condition.unlock() }
        return generation
    }

    func signal() {
        condition.lock()
        generation &+= 1
        condition.broadcast()
        condition.unlock()
    }

    /// Wait until a new WAL/event arrives or `timeout` expires.
    /// Returns `true` when woken by an event, `false` on timeout.
    @discardableResult
    func wait(after seen: UInt64, timeout: TimeInterval, coalesce: TimeInterval = 0.025) -> Bool {
        guard timeout > 0 else { return false }
        let deadline = Date(timeIntervalSinceNow: timeout)
        condition.lock()
        while generation == seen && !stopped {
            if !condition.wait(until: deadline) {
                break
            }
        }
        let woke = generation != seen && !stopped
        condition.unlock()
        if woke && coalesce > 0 {
            let cap = min(coalesce, timeout)
            usleep(useconds_t(cap * 1_000_000))
        }
        return woke
    }

    func stop() {
        condition.lock()
        stopped = true
        condition.broadcast()
        condition.unlock()
    }
}