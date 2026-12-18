import ApplicationServices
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
    private let pathRefreshInterval: TimeInterval = 15

    func currentPath(forceRefresh: Bool = false) -> String {
        lock.lock()
        defer { lock.unlock() }
        return resolvePathLocked(forceRefresh: forceRefresh)
    }

    func withReader<T>(_ body: (ChatStoreReader) throws -> T) throws -> T? {
        lock.lock()
        defer { lock.unlock() }
        guard let active = try openReaderLocked(forceReopen: false) else { return nil }
        do {
            return try body(active)
        } catch {
            // Retry once with a freshly opened connection in case Gemini recreated or checkpointed the store.
            reader = nil
            guard let reopened = try openReaderLocked(forceReopen: true) else { return nil }
            return try body(reopened)
        }
    }

    private func resolvePathLocked(forceRefresh: Bool) -> String {
        let now = CFAbsoluteTimeGetCurrent()
        if !forceRefresh && !resolvedPath.isEmpty && now - resolvedAt < pathRefreshInterval {
            return resolvedPath
        }
        resolvedPath = AccountResolver.resolveStore().path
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
    private enum SourceKind {
        case wal
        case db
        case dir
    }

    private let queue = DispatchQueue(label: "gemini-task-acp.wal")
    private let queueMarker = DispatchSpecificKey<Bool>()
    private let onChange: () -> Void
    private var storePath = ""
    private var walSource: DispatchSourceFileSystemObject?
    private var dbSource: DispatchSourceFileSystemObject?
    private var dirSource: DispatchSourceFileSystemObject?
    private var stopped = false

    init(onChange: @escaping () -> Void) {
        self.onChange = onChange
        queue.setSpecific(key: queueMarker, value: true)
    }

    deinit {
        stop()
    }

    func watch(storePath: String) {
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            if self.storePath == storePath && (self.walSource != nil || self.dbSource != nil) {
                return
            }
            self.cancelSourcesLocked()
            self.storePath = storePath
            guard !storePath.isEmpty else { return }
            self.armLocked()
        }
    }

    func stop() {
        syncOnQueue {
            stopped = true
            cancelSourcesLocked()
        }
    }

    private func syncOnQueue(_ body: () -> Void) {
        if DispatchQueue.getSpecific(key: queueMarker) == true {
            body()
        } else {
            queue.sync(execute: body)
        }
    }

    private func armLocked() {
        let walPath = storePath + "-wal"
        walSource = makeSource(path: walPath, kind: .wal, rearmOnDelete: true)
        dbSource = makeSource(path: storePath, kind: .db, rearmOnDelete: true)
        if walSource == nil {
            let dir = (storePath as NSString).deletingLastPathComponent
            dirSource = makeSource(path: dir, kind: .dir, rearmOnDelete: false)
        }
    }

    private func activeSource(for kind: SourceKind) -> DispatchSourceFileSystemObject? {
        switch kind {
        case .wal:
            return walSource
        case .db:
            return dbSource
        case .dir:
            return dirSource
        }
    }

    private func makeSource(path: String, kind: SourceKind, rearmOnDelete: Bool) -> DispatchSourceFileSystemObject? {
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        let mask: DispatchSource.FileSystemEvent = [.write, .extend, .attrib, .rename, .delete]
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: mask, queue: queue)
        // Do not capture `source` strongly inside its own handler to avoid a retain cycle.
        source.setEventHandler { [weak self] in
            guard let self, !self.stopped else { return }
            let flags = self.activeSource(for: kind)?.data ?? []
            self.onChange()
            if rearmOnDelete && (flags.contains(.delete) || flags.contains(.rename)) {
                self.cancelSourcesLocked()
                self.armLocked()
            } else if self.walSource == nil && FileManager.default.fileExists(atPath: self.storePath + "-wal") {
                self.cancelSourcesLocked()
                self.armLocked()
            }
        }
        source.setCancelHandler {
            close(fd)
        }
        source.resume()
        return source
    }

    private func cancelSourcesLocked() {
        walSource?.cancel()
        walSource = nil
        dbSource?.cancel()
        dbSource = nil
        dirSource?.cancel()
        dirSource = nil
    }
}

/// Thread-safe wakeup signal shared between `AXEventMonitor` and `AXObserverRunner`.
/// Retained by `AXObserverRunner` until the `AXObserver` is removed from its `CFRunLoop`,
/// so AX callbacks can never dereference a deallocated object even during `deinit`.
private final class AXSignalBox {
    let condition = NSCondition()
    var generation: UInt64 = 0
    var stopped = false

    func signal() {
        condition.lock()
        generation &+= 1
        condition.broadcast()
        condition.unlock()
    }
}

/// Owns the dedicated `CFRunLoop` thread and `AXObserver` state independently of `AXEventMonitor`,
/// so `AXEventMonitor.deinit` can tear down cleanly without depending on `[weak self]`.
private final class AXObserverRunner {
    let signalBox: AXSignalBox
    var started = false
    var runLoop: CFRunLoop?
    var thread: Thread?

    private var observedPID: pid_t = 0
    private var observer: AXObserver?
    private var observedApp: AXUIElement?
    private var observedWindow: AXUIElement?
    private var observedScrollArea: AXUIElement?
    private var observedStopButton: AXUIElement?

    init(signalBox: AXSignalBox) {
        self.signalBox = signalBox
    }

    func ensureStarted() {
        signalBox.condition.lock()
        if started || signalBox.stopped {
            signalBox.condition.unlock()
            return
        }
        started = true
        signalBox.condition.unlock()

        let ready = DispatchSemaphore(value: 0)
        // Strongly retain `self` for the lifetime of the thread so `runLoop` and `signalBox`
        // remain alive until `teardownObserverOnRunLoop()` completes and `CFRunLoopRun()` exits.
        let worker = Thread { [self] in
            let current = CFRunLoopGetCurrent()!
            var sourceContext = CFRunLoopSourceContext()
            if let source = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &sourceContext) {
                CFRunLoopAddSource(current, source, .defaultMode)
            }
            self.signalBox.condition.lock()
            if self.signalBox.stopped {
                self.signalBox.condition.unlock()
                ready.signal()
                return
            }
            self.runLoop = current
            self.signalBox.condition.unlock()
            ready.signal()
            CFRunLoopRun()
            self.teardownObserverOnRunLoop()
        }
        worker.name = "gemini-task-acp.ax-observer"
        worker.qualityOfService = .userInitiated
        signalBox.condition.lock()
        thread = worker
        signalBox.condition.unlock()
        worker.start()
        _ = ready.wait(timeout: .now() + 1)
    }

    func updateTargets(
        pid: pid_t,
        application: AXUIElement,
        window: AXUIElement?,
        scrollArea: AXUIElement?,
        stopButton: AXUIElement?
    ) {
        ensureStarted()
        signalBox.condition.lock()
        let activeLoop = signalBox.stopped ? nil : runLoop
        signalBox.condition.unlock()
        guard let loop = activeLoop else { return }
        CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { [self] in
            guard !self.signalBox.stopped else { return }
            self.applyTargetsOnRunLoop(
                pid: pid,
                application: application,
                window: window,
                scrollArea: scrollArea,
                stopButton: stopButton
            )
        }
        CFRunLoopWakeUp(loop)
    }

    func detach() {
        signalBox.condition.lock()
        let loop = runLoop
        signalBox.condition.unlock()
        guard let loop else { return }
        CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { [self] in
            self.teardownObserverOnRunLoop()
        }
        CFRunLoopWakeUp(loop)
    }

    func stop() {
        signalBox.condition.lock()
        if signalBox.stopped {
            signalBox.condition.unlock()
            return
        }
        signalBox.stopped = true
        let loop = runLoop
        let worker = thread
        signalBox.condition.broadcast()
        signalBox.condition.unlock()
        if let loop {
            if Thread.current === worker {
                teardownObserverOnRunLoop()
                CFRunLoopStop(loop)
            } else {
                let done = DispatchSemaphore(value: 0)
                // Capture `self` strongly (not weak) so teardown always runs even during `AXEventMonitor.deinit`.
                CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { [self] in
                    self.teardownObserverOnRunLoop()
                    CFRunLoopStop(loop)
                    done.signal()
                }
                CFRunLoopWakeUp(loop)
                _ = done.wait(timeout: .now() + 1)
            }
        }
    }

    private func applyTargetsOnRunLoop(
        pid: pid_t,
        application: AXUIElement,
        window: AXUIElement?,
        scrollArea: AXUIElement?,
        stopButton: AXUIElement?
    ) {
        if observedPID != pid || observer == nil {
            teardownObserverOnRunLoop()
            var created: AXObserver?
            let err = AXObserverCreate(pid, axObserverCallback, &created)
            guard err == .success, let created else { return }
            observer = created
            observedPID = pid
            CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(created), .defaultMode)
        }
        guard let observer else { return }
        let refcon = Unmanaged.passUnretained(signalBox).toOpaque()

        if !axSame(observedApp, application) {
            removeNotifications(from: observer, element: observedApp, names: [kAXSheetCreatedNotification])
            addNotifications(to: observer, element: application, names: [kAXSheetCreatedNotification], refcon: refcon)
            observedApp = application
        }
        if !axSame(observedWindow, window) {
            removeNotifications(from: observer, element: observedWindow, names: [kAXSheetCreatedNotification])
            if let window {
                addNotifications(to: observer, element: window, names: [kAXSheetCreatedNotification], refcon: refcon)
            }
            observedWindow = window
        }
        if !axSame(observedScrollArea, scrollArea) {
            let names = [
                kAXValueChangedNotification,
                kAXLayoutChangedNotification,
                kAXUIElementDestroyedNotification,
            ]
            removeNotifications(from: observer, element: observedScrollArea, names: names)
            if let scrollArea {
                addNotifications(to: observer, element: scrollArea, names: names, refcon: refcon)
            }
            observedScrollArea = scrollArea
        }
        if !axSame(observedStopButton, stopButton) {
            let names = [kAXUIElementDestroyedNotification]
            removeNotifications(from: observer, element: observedStopButton, names: names)
            if let stopButton {
                addNotifications(to: observer, element: stopButton, names: names, refcon: refcon)
            }
            observedStopButton = stopButton
        }
    }

    private func teardownObserverOnRunLoop() {
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(observer), .defaultMode)
        }
        observer = nil
        observedPID = 0
        observedApp = nil
        observedWindow = nil
        observedScrollArea = nil
        observedStopButton = nil
    }

    private func addNotifications(to observer: AXObserver, element: AXUIElement, names: [String], refcon: UnsafeMutableRawPointer) {
        for name in names {
            _ = AXObserverAddNotification(observer, element, name as CFString, refcon)
        }
    }

    private func removeNotifications(from observer: AXObserver, element: AXUIElement?, names: [String]) {
        guard let element else { return }
        for name in names {
            _ = AXObserverRemoveNotification(observer, element, name as CFString)
        }
    }
}

/// Hybrid AXObserver + external wakeup signaler.
/// Runs `AXObserver` on a dedicated background `CFRunLoop` thread and exposes a
/// coalesced `wait(after:timeout:coalesce:)` so callers wake immediately on AX/WAL
/// events while retaining a bounded fallback poll timeout.
final class AXEventMonitor {
    private let signalBox: AXSignalBox
    private let runner: AXObserverRunner

    init() {
        let box = AXSignalBox()
        self.signalBox = box
        self.runner = AXObserverRunner(signalBox: box)
    }

    deinit {
        stop()
    }

    func currentGeneration() -> UInt64 {
        signalBox.condition.lock()
        defer { signalBox.condition.unlock() }
        return signalBox.generation
    }

    func signal() {
        signalBox.signal()
    }

    /// Wait until a new AX/WAL event arrives or `timeout` expires.
    /// Returns `true` when woken by an event, `false` on timeout.
    @discardableResult
    func wait(after seen: UInt64, timeout: TimeInterval, coalesce: TimeInterval = 0.025) -> Bool {
        guard timeout > 0 else { return false }
        let deadline = Date(timeIntervalSinceNow: timeout)
        signalBox.condition.lock()
        while signalBox.generation == seen && !signalBox.stopped {
            if !signalBox.condition.wait(until: deadline) {
                break
            }
        }
        let woke = signalBox.generation != seen && !signalBox.stopped
        signalBox.condition.unlock()
        if woke && coalesce > 0 {
            let cap = min(coalesce, timeout)
            usleep(useconds_t(cap * 1_000_000))
        }
        return woke
    }

    /// Update the set of observed elements for `pid`. Non-blocking: schedules registration
    /// onto the dedicated run loop thread.
    func updateTargets(
        pid: pid_t,
        application: AXUIElement,
        window: AXUIElement?,
        scrollArea: AXUIElement?,
        stopButton: AXUIElement?
    ) {
        runner.updateTargets(
            pid: pid,
            application: application,
            window: window,
            scrollArea: scrollArea,
            stopButton: stopButton
        )
    }

    func detach() {
        runner.detach()
    }

    func stop() {
        runner.stop()
    }
}

private func axObserverCallback(
    _ observer: AXObserver,
    _ element: AXUIElement,
    _ notification: CFString,
    _ refcon: UnsafeMutableRawPointer?
) {
    _ = observer
    _ = element
    _ = notification
    guard let refcon else { return }
    let box = Unmanaged<AXSignalBox>.fromOpaque(refcon).takeUnretainedValue()
    box.signal()
}
