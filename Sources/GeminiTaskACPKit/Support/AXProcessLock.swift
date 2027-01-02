import Darwin
import Foundation

/// Read-only snapshot of cross-process `ax-ui.lock` contention for `doctor` and `bugreport`.
struct AXLockStatus: Equatable {
    var state: String // "idle" | "busy" | "error"
    var holderPID: Int? = nil
    var holderOp: String? = nil

    func jsonObject() -> [String: Any] {
        [
            "state": state,
            "holderPID": holderPID ?? NSNull(),
            "holderOp": holderOp ?? NSNull(),
        ]
    }
}

/// Priority level for cross-process `ax-ui.lock` ticket ordering.
enum AXLockPriority: Int, Comparable {
    /// Foreground / interactive operations: submit, permission card click, stop, probes, picker, export.
    case high = 0
    /// Background cleanup operations that should not cut ahead of interactive work.
    case low = 1

    static func < (lhs: AXLockPriority, rhs: AXLockPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Cross-process advisory lock at `<stateDir>/ax-ui.lock` using `Darwin.flock`
/// guarded by a two-level priority FCFS ticket queue at `<stateDir>/ax-ui.lock.queue/`.
/// Serializes logical AX critical sections across concurrent bridge processes while
/// keeping in-process threads serialized so macOS per-open-fd `flock` never deadlocks.
final class AXProcessLock {
    static let lockFileName = "ax-ui.lock"
    static let queueDirName = "ax-ui.lock.queue"
    static let maxTicketAgeSeconds: TimeInterval = 180
    static let orphanTempAgeSeconds: TimeInterval = 60
    private static let backoffMicros: [useconds_t] = [15_000, 25_000, 50_000]
    private static let szombStatus: UInt32 = 5 // Darwin SZOMB

    private static let inProcessCondition = NSCondition()
    private static var heldPaths: Set<String> = []
    private static var inProcessActiveTicketNames: Set<String> = []
    private static var nextTicketSeq: UInt64 = 0

    final class LockGuard {
        private let lock = NSLock()
        private var fd: Int32
        private let pathKey: String
        private var released = false

        var fileDescriptor: Int32 {
            lock.lock()
            defer { lock.unlock() }
            return released ? -1 : fd
        }

        init(fd: Int32, pathKey: String) {
            self.fd = fd
            self.pathKey = pathKey
        }

        func release() {
            lock.lock()
            if released {
                lock.unlock()
                return
            }
            released = true
            let fdToClose = fd
            fd = -1
            lock.unlock()

            if fdToClose >= 0 {
                _ = flock(fdToClose, LOCK_UN)
                close(fdToClose)
            }
            AXProcessLock.releaseInProcessSlot(pathKey: pathKey)
        }

        deinit {
            release()
        }
    }

    enum AcquireResult {
        case acquired(LockGuard, waitedMs: Int)
        case timedOut(waitedMs: Int)
        case cancelled
        case failed(errno: Int32)
    }

    let lockURL: URL
    let queueURL: URL
    private let pathKey: String
    private let onContention: (() -> Void)?

    init(directory: URL = RuntimeConfig.stateDirectory(), onContention: (() -> Void)? = nil) {
        self.onContention = onContention
        self.lockURL = directory.appendingPathComponent(Self.lockFileName)
        self.queueURL = directory.appendingPathComponent(Self.queueDirName, isDirectory: true)
        self.pathKey = self.lockURL.standardizedFileURL.path
    }

    func acquire(
        op: String,
        timeout: TimeInterval,
        priority: AXLockPriority = .high,
        shouldCancel: (() -> Bool)? = nil
    ) -> AcquireResult {
        let startedAt = CFAbsoluteTimeGetCurrent()
        let deadline = startedAt + max(0, timeout)

        if shouldCancel?() == true {
            return .cancelled
        }

        let lockDir = lockURL.deletingLastPathComponent().path
        guard let dirFD = BridgeLogStore.openSecureDirectoryFD(lockDir, enforceLeafMode0700: false) else {
            StderrLog.write("ax_lock_mkdir_failed op=\(op) errno=\(errno)")
            return .failed(errno: EIO)
        }
        var dirSt = stat()
        let dirStatRC = fstat(dirFD, &dirSt)
        guard dirStatRC == 0,
              (dirSt.st_mode & S_IFMT) == S_IFDIR,
              dirSt.st_uid == geteuid() else {
            let err: Int32 = dirStatRC == 0 ? EINVAL : (errno == 0 ? EINVAL : errno)
            close(dirFD)
            StderrLog.write("ax_lock_mkdir_failed op=\(op) errno=\(err)")
            return .failed(errno: err)
        }

        let openResult = SecureFileSupport.openSingleLinkRegularFile(
            dirFD: dirFD,
            name: Self.lockFileName,
            flags: O_CREAT | O_RDWR,
            enforceMode0600: true
        )
        guard openResult.fd >= 0 else {
            let err = openResult.errno
            close(dirFD)
            StderrLog.write("ax_lock_open_or_flock_failed op=\(op) errno=\(err)")
            return .failed(errno: err)
        }
        let fd = openResult.fd
        guard SessionTurnLease.matchingIdentity(fd: fd, dirfd: dirFD, name: Self.lockFileName) != nil else {
            let err = EINVAL
            close(fd)
            close(dirFD)
            StderrLog.write("ax_lock_invalid_file op=\(op) errno=\(err)")
            return .failed(errno: err)
        }
        close(dirFD)

        // Uncontended fast path: avoid ticket file I/O when no queue tickets exist and both
        // the in-process slot and kernel flock are immediately free. Re-check queue emptiness
        // after claiming the in-process slot so a .low caller cannot barge ahead of an in-flight
        // .high ticket creation (.tmp or .ticket).
        if isQueueEmpty(), Self.tryClaimInProcessSlot(pathKey: pathKey) {
            if isQueueEmpty() {
                if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                    return finalizeAcquire(
                        fd: fd,
                        pathKey: pathKey,
                        op: op,
                        priority: priority,
                        startedAt: startedAt,
                        deadline: deadline,
                        shouldCancel: shouldCancel
                    )
                }
                let err = errno
                Self.releaseInProcessSlot(pathKey: pathKey)
                if err != EINTR && err != EWOULDBLOCK && err != EAGAIN {
                    close(fd)
                    StderrLog.write("ax_lock_open_or_flock_failed op=\(op) errno=\(err)")
                    return .failed(errno: err)
                }
            } else {
                Self.releaseInProcessSlot(pathKey: pathKey)
            }
        }

        var ticket = createTicket(op: op, priority: priority)
        defer {
            if let remainingTicket = ticket {
                removeTicket(remainingTicket)
            }
        }

        var backoffIndex = 0
        while true {
            if shouldCancel?() == true {
                close(fd)
                return .cancelled
            }

            let isHead: Bool
            if let activeTicket = ticket {
                if let live = listLiveTicketsChecked(nowNs: clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) {
                    if !live.contains(where: { $0.name == activeTicket.name }) {
                        // Own ticket was reaped (e.g. TTL expiry) or disappeared: re-enqueue at the tail
                        // so a stalled .low waiter never jumps ahead of queued .high waiters.
                        removeTicket(activeTicket)
                        ticket = createTicket(op: op, priority: priority)
                        isHead = false
                    } else {
                        isHead = live.isEmpty || live[0].name == activeTicket.name
                    }
                } else {
                    isHead = (priority == .high)
                }
            } else {
                // Retry ticket creation if previously unavailable; never let .low silently bypass.
                if let recreated = createTicket(op: op, priority: priority) {
                    ticket = recreated
                    isHead = false
                } else {
                    isHead = (priority == .high)
                }
            }

            if isHead, Self.tryClaimInProcessSlot(pathKey: pathKey) {
                if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                    // Drop our ticket immediately once the kernel flock is held so the
                    // next waiter advances cleanly the moment we release (or get killed).
                    if let activeTicket = ticket {
                        removeTicket(activeTicket)
                        ticket = nil
                    }
                    return finalizeAcquire(
                        fd: fd,
                        pathKey: pathKey,
                        op: op,
                        priority: priority,
                        startedAt: startedAt,
                        deadline: deadline,
                        shouldCancel: shouldCancel
                    )
                }
                let err = errno
                Self.releaseInProcessSlot(pathKey: pathKey)
                if err == EINTR {
                    continue
                }
                if err != EWOULDBLOCK && err != EAGAIN {
                    close(fd)
                    StderrLog.write("ax_lock_open_or_flock_failed op=\(op) errno=\(err)")
                    return .failed(errno: err)
                }
            }

            if backoffIndex == 0 { onContention?() }
            if shouldCancel?() == true {
                close(fd)
                return .cancelled
            }
            let now = CFAbsoluteTimeGetCurrent()
            if now >= deadline {
                close(fd)
                let waitedMs = max(0, Int(((now - startedAt) * 1000).rounded()))
                return .timedOut(waitedMs: waitedMs)
            }
            let stepUs = Self.backoffMicros[min(backoffIndex, Self.backoffMicros.count - 1)]
            let remainingUs = useconds_t(max(1, min(Double(stepUs), (deadline - now) * 1_000_000)))
            usleep(remainingUs)
            backoffIndex = min(backoffIndex + 1, Self.backoffMicros.count - 1)
        }
    }

    private func finalizeAcquire(
        fd: Int32,
        pathKey: String,
        op: String,
        priority: AXLockPriority,
        startedAt: CFAbsoluteTime,
        deadline: CFAbsoluteTime,
        shouldCancel: (() -> Bool)?
    ) -> AcquireResult {
        if shouldCancel?() == true {
            _ = flock(fd, LOCK_UN)
            close(fd)
            Self.releaseInProcessSlot(pathKey: pathKey)
            return .cancelled
        }
        let now = CFAbsoluteTimeGetCurrent()
        if deadline > startedAt, now >= deadline {
            _ = flock(fd, LOCK_UN)
            close(fd)
            Self.releaseInProcessSlot(pathKey: pathKey)
            let waitedMs = max(0, Int(((now - startedAt) * 1000).rounded()))
            return .timedOut(waitedMs: waitedMs)
        }
        writeDiagnosticPayload(fd: fd, op: op)
        let waitedMs = max(0, Int(((now - startedAt) * 1000).rounded()))
        if waitedMs > 0 {
            StderrLog.write("ax_lock_acquired op=\(op) prio=\(priority.rawValue) waitedMs=\(waitedMs)")
        }
        return .acquired(LockGuard(fd: fd, pathKey: pathKey), waitedMs: waitedMs)
    }

    /// Non-blocking, side-effect-free check for whether any external live high-priority (`.high`)
    /// waiter is queued. Does not create directories, reap tickets, or acquire any lock.
    func hasPendingHighPriorityTicket() -> Bool {
        guard let live = listLiveTicketsChecked(
            nowNs: clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW),
            reap: false,
            excludeSelfPID: true
        ) else {
            return false
        }
        return live.contains(where: { $0.priority == .high })
    }

    func withLock<T>(
        op: String,
        timeout: TimeInterval,
        priority: AXLockPriority = .high,
        shouldCancel: (() -> Bool)? = nil,
        _ body: () throws -> T
    ) throws -> (result: AcquireResult, value: T?) {
        let acquired = acquire(op: op, timeout: timeout, priority: priority, shouldCancel: shouldCancel)
        switch acquired {
        case .acquired(let guardToken, _):
            defer { guardToken.release() }
            let value = try body()
            return (acquired, value)
        default:
            return (acquired, nil)
        }
    }

    /// Non-blocking, read-only inspection of whether another process (or another thread in this process)
    /// currently holds `ax-ui.lock`. Never creates the lock file and never blocks.
    func inspectStatus() -> AXLockStatus {
        Self.inProcessCondition.lock()
        let heldInProcess = Self.heldPaths.contains(pathKey)
        Self.inProcessCondition.unlock()
        if heldInProcess {
            let parsed = readDiagnosticPayload()
            return AXLockStatus(state: "busy", holderPID: parsed.pid ?? Int(getpid()), holderOp: parsed.op)
        }

        let lockDir = lockURL.deletingLastPathComponent().path
        guard let dirFD = BridgeLogStore.openSecureDirectoryFD(
            lockDir,
            enforceLeafMode0700: false,
            createMissing: false
        ) else {
            let err = errno
            if err == ENOENT {
                return AXLockStatus(state: "idle")
            }
            return AXLockStatus(state: "error")
        }
        defer { close(dirFD) }
        let fd = openat(dirFD, Self.lockFileName, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 {
            let err = errno
            if err == ENOENT {
                return AXLockStatus(state: "idle")
            }
            return AXLockStatus(state: "error")
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == geteuid(),
              st.st_nlink == 1 else {
            return AXLockStatus(state: "error")
        }

        var flockResult: Int32 = -1
        while true {
            flockResult = flock(fd, LOCK_SH | LOCK_NB)
            if flockResult == 0 || errno != EINTR { break }
        }
        if flockResult == 0 {
            _ = flock(fd, LOCK_UN)
            return AXLockStatus(state: "idle")
        }
        let err = errno
        if err == EWOULDBLOCK || err == EAGAIN {
            let parsed = parseDiagnosticPayload(from: fd)
            return AXLockStatus(state: "busy", holderPID: parsed.pid, holderOp: parsed.op)
        }
        return AXLockStatus(state: "error")
    }

    private func readDiagnosticPayload() -> (pid: Int?, op: String?) {
        let lockDir = lockURL.deletingLastPathComponent().path
        guard let dirFD = BridgeLogStore.openSecureDirectoryFD(
            lockDir,
            enforceLeafMode0700: false,
            createMissing: false
        ) else {
            return (nil, nil)
        }
        defer { close(dirFD) }
        let fd = openat(dirFD, Self.lockFileName, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return (nil, nil) }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == geteuid(),
              st.st_nlink == 1 else { return (nil, nil) }
        return parseDiagnosticPayload(from: fd)
    }

    private func parseDiagnosticPayload(from fd: Int32) -> (pid: Int?, op: String?) {
        var buf = [UInt8](repeating: 0, count: 256)
        var n: Int = -1
        while true {
            n = pread(fd, &buf, buf.count, 0)
            if n >= 0 || errno != EINTR { break }
        }
        guard n > 0, let text = String(bytes: buf.prefix(n), encoding: .utf8) else {
            return (nil, nil)
        }
        var pid: Int?
        var op: String?
        for token in text.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\r" || $0 == "\t" }) {
            let parts = token.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            if parts[0] == "pid" {
                pid = Int(parts[1])
            } else if parts[0] == "op" {
                let cleaned = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty { op = cleaned }
            }
        }
        return (pid, op)
    }

    private static func tryClaimInProcessSlot(pathKey: String) -> Bool {
        inProcessCondition.lock()
        defer { inProcessCondition.unlock() }
        if heldPaths.contains(pathKey) {
            return false
        }
        heldPaths.insert(pathKey)
        return true
    }

    private static func releaseInProcessSlot(pathKey: String) {
        inProcessCondition.lock()
        heldPaths.remove(pathKey)
        inProcessCondition.broadcast()
        inProcessCondition.unlock()
    }

    private struct TicketHandle {
        let name: String
        let path: String
    }

    private struct TicketEntry {
        let name: String
        let path: String
        let priority: AXLockPriority
        let pid: pid_t
    }

    private struct ParsedTicket {
        let priority: AXLockPriority
        let monotonicNs: UInt64
        let pid: pid_t
    }

    private static func allocateTicketSeq() -> UInt64 {
        inProcessCondition.lock()
        defer { inProcessCondition.unlock() }
        nextTicketSeq &+= 1
        return nextTicketSeq
    }

    private func isQueueEmpty() -> Bool {
        var lst = stat()
        if lstat(queueURL.path, &lst) != 0 {
            return errno == ENOENT
        }
        guard let fd = BridgeLogStore.openSecureDirectoryFD(
            queueURL.path,
            enforceLeafMode0700: true,
            createMissing: false,
            fchmodIfNeeded: false
        ) else {
            return false
        }
        guard let dir = fdopendir(fd) else {
            close(fd)
            return false
        }
        defer { closedir(dir) }
        while true {
            errno = 0
            guard let entry = readdir(dir) else {
                return errno == 0
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                    String(cString: $0)
                }
            }
            if (!name.hasPrefix(".") && name.hasSuffix(".ticket"))
                || (name.hasPrefix(".") && name.contains(".ticket.") && name.hasSuffix(".tmp")) {
                return false
            }
        }
    }

    private func ensureQueueDirectory() -> Bool {
        guard let fd = BridgeLogStore.openSecureDirectoryFD(queueURL.path, enforceLeafMode0700: true) else {
            return false
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == geteuid() else {
            return false
        }
        return true
    }

    private func createTicket(op: String, priority: AXLockPriority) -> TicketHandle? {
        guard let dirFD = BridgeLogStore.openSecureDirectoryFD(queueURL.path, enforceLeafMode0700: true) else {
            StderrLog.write("ax_lock_queue_unavailable op=\(op) errno=\(errno)")
            return nil
        }
        defer { close(dirFD) }
        var dirSt = stat()
        guard fstat(dirFD, &dirSt) == 0,
              (dirSt.st_mode & S_IFMT) == S_IFDIR,
              dirSt.st_uid == geteuid() else {
            StderrLog.write("ax_lock_queue_unavailable op=\(op) errno=\(EINVAL)")
            return nil
        }
        let pid = getpid()
        let nowNs = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
        let seq = Self.allocateTicketSeq()
        let name = String(format: "%d_%019llu_%d_%06llu.ticket", priority.rawValue, nowNs, pid, seq)
        let finalPath = queueURL.appendingPathComponent(name).path

        let fd = openat(
            dirFD,
            name,
            O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW,
            S_IRUSR | S_IWUSR
        )
        guard fd >= 0 else {
            StderrLog.write("ax_lock_ticket_create_failed op=\(op) errno=\(errno)")
            return nil
        }
        let payload = "pid=\(pid) op=\(op)\n"
        payload.utf8CString.withUnsafeBytes { buffer in
            let count = max(0, buffer.count - 1)
            if count > 0, let base = buffer.baseAddress {
                _ = write(fd, base, count)
            }
        }
        close(fd)

        Self.inProcessCondition.lock()
        Self.inProcessActiveTicketNames.insert(name)
        Self.inProcessCondition.unlock()
        return TicketHandle(name: name, path: finalPath)
    }

    private func removeTicket(_ ticket: TicketHandle) {
        _ = unlink(ticket.path)
        Self.inProcessCondition.lock()
        Self.inProcessActiveTicketNames.remove(ticket.name)
        Self.inProcessCondition.unlock()
    }

    private func listLiveTicketsChecked(
        nowNs: UInt64,
        reap: Bool = true,
        excludeSelfPID: Bool = false
    ) -> [TicketEntry]? {
        var lst = stat()
        if lstat(queueURL.path, &lst) != 0 {
            return errno == ENOENT ? [] : nil
        }
        guard let fd = BridgeLogStore.openSecureDirectoryFD(
            queueURL.path,
            enforceLeafMode0700: true,
            createMissing: false,
            fchmodIfNeeded: reap
        ) else {
            return nil
        }
        guard let dir = fdopendir(fd) else {
            close(fd)
            return nil
        }
        defer { closedir(dir) }
        var entries: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(dir) else {
                if errno != 0 { return nil }
                break
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                    String(cString: $0)
                }
            }
            if name != "." && name != ".." {
                entries.append(name)
            }
        }
        let myPID = getpid()
        Self.inProcessCondition.lock()
        let activeOwnTickets = Self.inProcessActiveTicketNames
        Self.inProcessCondition.unlock()
        let nowWall = Date().timeIntervalSince1970
        let maxAgeNs = UInt64(Self.maxTicketAgeSeconds * 1_000_000_000)
        var live: [TicketEntry] = []
        for name in entries {
            let path = queueURL.appendingPathComponent(name).path
            if name.hasPrefix(".") && name.contains(".ticket.") && name.hasSuffix(".tmp") {
                if reap {
                    if Self.reapOrphanTempTicketIfNeeded(name: name, path: path, myPID: myPID, nowWall: nowWall) {
                        continue
                    }
                }
                if let parsedTmp = Self.parseTempTicket(from: name) {
                    if parsedTmp.pid == myPID && excludeSelfPID {
                        continue
                    }
                    var st = stat()
                    guard lstat(path, &st) == 0 else { continue }
                    let mtime = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
                    let isLiveTmp = parsedTmp.pid == myPID
                        ? (nowWall - mtime < Self.orphanTempAgeSeconds)
                        : (Self.isValidLiveWaiterPID(parsedTmp.pid, ticketMtime: mtime) && (nowWall - mtime < Self.orphanTempAgeSeconds))
                    if isLiveTmp {
                        live.append(TicketEntry(name: parsedTmp.canonicalName, path: path, priority: parsedTmp.priority, pid: parsedTmp.pid))
                    }
                }
                continue
            }
            guard !name.hasPrefix("."), name.hasSuffix(".ticket"),
                  let parsed = Self.parseTicket(from: name) else { continue }
            if parsed.pid == myPID && excludeSelfPID {
                continue
            }
            let isActiveOwnWaiter = (parsed.pid == myPID && activeOwnTickets.contains(name))
            if !isActiveOwnWaiter {
                var st = stat()
                guard lstat(path, &st) == 0 else { continue }
                let mtime = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
                if parsed.pid != myPID && !Self.isValidLiveWaiterPID(parsed.pid, ticketMtime: mtime) {
                    if reap { _ = unlink(path) }
                    continue
                }
                let monotonicExpired = nowNs >= parsed.monotonicNs && (nowNs - parsed.monotonicNs) >= maxAgeNs
                let wallExpired = (nowWall - mtime) >= Self.maxTicketAgeSeconds
                if monotonicExpired || wallExpired {
                    if reap { _ = unlink(path) }
                    continue
                }
            }
            live.append(TicketEntry(name: name, path: path, priority: parsed.priority, pid: parsed.pid))
        }
        live.sort { $0.name < $1.name }
        return live
    }

    @discardableResult
    private static func reapOrphanTempTicketIfNeeded(name: String, path: String, myPID: pid_t, nowWall: TimeInterval) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return true }
        let mtime = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
        let stem = name.dropFirst().dropLast(".tmp".count)
        if let lastDot = stem.lastIndex(of: "."),
           let pidVal = Int32(stem[stem.index(after: lastDot)...]),
           pidVal > 0, pidVal != myPID,
           !isValidLiveWaiterPID(pidVal, ticketMtime: mtime) {
            _ = unlink(path)
            return true
        }
        if nowWall - mtime >= orphanTempAgeSeconds {
            _ = unlink(path)
            return true
        }
        return false
    }

    private static func parseTempTicket(from name: String) -> (canonicalName: String, priority: AXLockPriority, pid: pid_t)? {
        guard name.hasPrefix("."), name.hasSuffix(".tmp") else { return nil }
        let stem = name.dropFirst().dropLast(".tmp".count)
        guard let lastDot = stem.lastIndex(of: ".") else { return nil }
        let canonical = String(stem[..<lastDot])
        guard let parsed = parseTicket(from: canonical) else { return nil }
        return (canonical, parsed.priority, parsed.pid)
    }

    static func parseTicketPID(from name: String) -> pid_t? {
        parseTicket(from: name)?.pid
    }

    private static func parseTicket(from name: String) -> ParsedTicket? {
        guard name.hasSuffix(".ticket") else { return nil }
        let stem = name.dropLast(".ticket".count)
        let parts = stem.split(separator: "_", omittingEmptySubsequences: false)
        guard parts.count >= 4,
              let rawPriority = Int(parts[0]),
              let priority = AXLockPriority(rawValue: rawPriority),
              let monotonicNs = UInt64(parts[1]),
              let pidVal = Int32(parts[2]),
              pidVal > 0 else {
            return nil
        }
        return ParsedTicket(priority: priority, monotonicNs: monotonicNs, pid: pidVal)
    }

    /// Valid waiters always run as `geteuid()`, so any non-zero `kill(pid, 0)` (both `ESRCH` and
    /// `EPERM` from a foreign-UID PID reuse) is treated as dead/stale immediately. For live PIDs,
    /// reject zombies and processes started strictly after the ticket file was created (PID reuse).
    static func isValidLiveWaiterPID(_ pid: pid_t, ticketMtime: TimeInterval) -> Bool {
        guard pid > 0, kill(pid, 0) == 0 else {
            return false
        }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let result = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard result == size else {
            return false
        }
        if info.pbi_status == szombStatus {
            return false
        }
        let procStart = Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000.0
        if procStart > ticketMtime + 0.5 {
            return false
        }
        return true
    }

    private func writeDiagnosticPayload(fd: Int32, op: String) {
        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == geteuid(),
              st.st_nlink == 1 else {
            return
        }
        let payload = "pid=\(getpid()) op=\(op)\n"
        _ = ftruncate(fd, 0)
        payload.utf8CString.withUnsafeBytes { buffer in
            let count = max(0, buffer.count - 1)
            if count > 0, let base = buffer.baseAddress {
                _ = pwrite(fd, base, count, 0)
            }
        }
    }
}
