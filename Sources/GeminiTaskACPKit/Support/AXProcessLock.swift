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

/// Cross-process advisory lock at `<stateDir>/ax-ui.lock` using `Darwin.flock`.
/// Serializes logical AX critical sections across concurrent bridge processes while
/// keeping in-process threads serialized so macOS per-open-fd `flock` never deadlocks.
final class AXProcessLock {
    static let lockFileName = "ax-ui.lock"
    private static let backoffMicros: [useconds_t] = [15_000, 25_000, 50_000]

    private static let inProcessCondition = NSCondition()
    private static var heldPaths: Set<String> = []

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
    private let pathKey: String
    private let onContention: (() -> Void)?

    init(directory: URL = RuntimeConfig.stateDirectory(), onContention: (() -> Void)? = nil) {
        self.onContention = onContention
        self.lockURL = directory.appendingPathComponent(Self.lockFileName)
        self.pathKey = self.lockURL.standardizedFileURL.path
    }

    func acquire(
        op: String,
        timeout: TimeInterval,
        shouldCancel: (() -> Bool)? = nil
    ) -> AcquireResult {
        let startedAt = CFAbsoluteTimeGetCurrent()
        let deadline = startedAt + max(0, timeout)

        if shouldCancel?() == true {
            return .cancelled
        }

        switch acquireInProcessSlot(deadline: deadline, shouldCancel: shouldCancel) {
        case .acquired:
            break
        case .cancelled:
            return .cancelled
        case .timedOut:
            let waitedMs = max(0, Int(((CFAbsoluteTimeGetCurrent() - startedAt) * 1000).rounded()))
            return .timedOut(waitedMs: waitedMs)
        }

        do {
            try FileManager.default.createDirectory(
                at: lockURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        } catch {
            Self.releaseInProcessSlot(pathKey: pathKey)
            StderrLog.write("ax_lock_mkdir_failed op=\(op) err=\(error)")
            return .failed(errno: EIO)
        }

        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            let err = errno
            Self.releaseInProcessSlot(pathKey: pathKey)
            StderrLog.write("ax_lock_open_or_flock_failed op=\(op) errno=\(err)")
            return .failed(errno: err)
        }

        var st = stat()
        let statResult = fstat(fd, &st)
        guard statResult == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            let err = statResult == 0 ? EINVAL : errno
            close(fd)
            Self.releaseInProcessSlot(pathKey: pathKey)
            StderrLog.write("ax_lock_invalid_file op=\(op) errno=\(err)")
            return .failed(errno: err)
        }

        var backoffIndex = 0
        while true {
            if shouldCancel?() == true {
                close(fd)
                Self.releaseInProcessSlot(pathKey: pathKey)
                return .cancelled
            }
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                writeDiagnosticPayload(fd: fd, op: op)
                let waitedMs = max(0, Int(((CFAbsoluteTimeGetCurrent() - startedAt) * 1000).rounded()))
                if waitedMs > 0 {
                    StderrLog.write("ax_lock_acquired op=\(op) waitedMs=\(waitedMs)")
                }
                return .acquired(LockGuard(fd: fd, pathKey: pathKey), waitedMs: waitedMs)
            }
            let err = errno
            if err == EINTR {
                continue
            }
            if err == EWOULDBLOCK || err == EAGAIN {
                if backoffIndex == 0 { onContention?() }
                if shouldCancel?() == true {
                    close(fd)
                    Self.releaseInProcessSlot(pathKey: pathKey)
                    return .cancelled
                }
                let now = CFAbsoluteTimeGetCurrent()
                if now >= deadline {
                    close(fd)
                    Self.releaseInProcessSlot(pathKey: pathKey)
                    let waitedMs = max(0, Int(((now - startedAt) * 1000).rounded()))
                    return .timedOut(waitedMs: waitedMs)
                }
                let stepUs = Self.backoffMicros[min(backoffIndex, Self.backoffMicros.count - 1)]
                let remainingUs = useconds_t(max(1, min(Double(stepUs), (deadline - now) * 1_000_000)))
                usleep(remainingUs)
                backoffIndex = min(backoffIndex + 1, Self.backoffMicros.count - 1)
                continue
            }
            close(fd)
            Self.releaseInProcessSlot(pathKey: pathKey)
            StderrLog.write("ax_lock_open_or_flock_failed op=\(op) errno=\(err)")
            return .failed(errno: err)
        }
    }

    func withLock<T>(
        op: String,
        timeout: TimeInterval,
        shouldCancel: (() -> Bool)? = nil,
        _ body: () throws -> T
    ) throws -> (result: AcquireResult, value: T?) {
        let acquired = acquire(op: op, timeout: timeout, shouldCancel: shouldCancel)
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

        let fd = open(lockURL.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 {
            let err = errno
            if err == ENOENT || err == ENOTDIR {
                return AXLockStatus(state: "idle")
            }
            return AXLockStatus(state: "error")
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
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
        let fd = open(lockURL.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return (nil, nil) }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return (nil, nil) }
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

    private enum InProcessSlotResult {
        case acquired
        case timedOut
        case cancelled
    }

    private func acquireInProcessSlot(
        deadline: CFAbsoluteTime,
        shouldCancel: (() -> Bool)?
    ) -> InProcessSlotResult {
        Self.inProcessCondition.lock()
        defer { Self.inProcessCondition.unlock() }

        var backoffIndex = 0
        while Self.heldPaths.contains(pathKey) {
            if shouldCancel?() == true {
                return .cancelled
            }
            let now = CFAbsoluteTimeGetCurrent()
            if now >= deadline {
                return .timedOut
            }
            let stepSec = Double(Self.backoffMicros[min(backoffIndex, Self.backoffMicros.count - 1)]) / 1_000_000.0
            let waitSec = min(stepSec, max(0.001, deadline - now))
            _ = Self.inProcessCondition.wait(until: Date(timeIntervalSinceNow: waitSec))
            backoffIndex = min(backoffIndex + 1, Self.backoffMicros.count - 1)
        }
        Self.heldPaths.insert(pathKey)
        return .acquired
    }

    private static func releaseInProcessSlot(pathKey: String) {
        inProcessCondition.lock()
        heldPaths.remove(pathKey)
        inProcessCondition.broadcast()
        inProcessCondition.unlock()
    }

    private func writeDiagnosticPayload(fd: Int32, op: String) {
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
