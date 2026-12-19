import Darwin
import Foundation

/// Persistent read-only SQLite handle to `ChatInfo2.store`, avoiding per-poll open/close
/// and repeated `account_config` reads. Reopens automatically if the path or inode changes.
final class PersistentChatStore {
    private let lock = NSLock()
    private var resolvedPath = ""
    private var resolvedAt: TimeInterval = 0
    private var reader: ChatStoreReader?
    private var storeInode: UInt64 = 0
    private var openGeneration: UInt64 = 0
    private let pathRefreshInterval: TimeInterval
    private let pathProvider: () -> String

    var generation: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return openGeneration
    }

    init(
        pathProvider: @escaping () -> String = { AccountResolver.resolveStore().path },
        pathRefreshInterval: TimeInterval = 15
    ) {
        self.pathProvider = pathProvider
        self.pathRefreshInterval = pathRefreshInterval
    }

    func currentPath(forceRefresh: Bool = false) -> String {
        lock.lock()
        defer { lock.unlock() }
        return resolvePathLocked(forceRefresh: forceRefresh)
    }

    func withReader<T>(_ body: (ChatStoreReader) throws -> T) throws -> T? {
        lock.lock()
        do {
            guard let active = try openReaderLocked(forceReopen: false) else {
                lock.unlock()
                return nil
            }
            let value = try body(active)
            lock.unlock()
            return value
        } catch {
            let transient = (error as? StoreError)?.isTransient == true
                || (error as? SQLiteFailure)?.isTransient == true
            reader = nil
            storeInode = 0
            lock.unlock()
            if transient {
                usleep(20_000)
            }
            lock.lock()
            defer { lock.unlock() }
            guard let reopened = try openReaderLocked(forceReopen: true) else { return nil }
            return try body(reopened)
        }
    }

    private func resolvePathLocked(forceRefresh: Bool) -> String {
        let now = CFAbsoluteTimeGetCurrent()
        if !forceRefresh && !resolvedPath.isEmpty && now - resolvedAt < pathRefreshInterval {
            return resolvedPath
        }
        resolvedPath = pathProvider()
        resolvedAt = now
        return resolvedPath
    }

    private func openReaderLocked(forceReopen: Bool) throws -> ChatStoreReader? {
        let path = resolvePathLocked(forceRefresh: forceReopen)
        guard FileManager.default.isReadableFile(atPath: path) else {
            reader = nil
            storeInode = 0
            return nil
        }
        let inode = currentInode(path)
        if !forceReopen, let existing = reader, existing.path == path, inode != 0, inode == storeInode {
            return existing
        }
        let opened = try ChatStoreReader(path: path)
        reader = opened
        storeInode = inode
        openGeneration &+= 1
        return opened
    }

    private func currentInode(_ path: String) -> UInt64 {
        var info = stat()
        guard stat(path, &info) == 0 else { return 0 }
        return UInt64(info.st_ino)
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

    func detach() {}

    func stop() {
        condition.lock()
        stopped = true
        condition.broadcast()
        condition.unlock()
    }
}

/// Compatibility alias so existing call sites can keep a monitor-shaped wakeup API.
typealias AXEventMonitor = WALEventSignal
