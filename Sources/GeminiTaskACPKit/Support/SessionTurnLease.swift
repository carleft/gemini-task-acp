import CryptoKit
import Darwin
import Foundation

/// Cross-process per-session turn lease at `<stateDir>/session-leases/<sha256(sessionId)>.lock`.
final class SessionTurnLease {
    static let leasesDirectoryName = "session-leases"
    private static let lockSuffix = ".lock"
    private static let maxAcquireAttempts = 3
    private static let digestHexLength = 64

    enum AcquireResult {
        case acquired(SessionTurnLease)
        case busy
        case failed(errno: Int32)
    }

    private let lock = NSLock()
    private var dirfd: Int32
    private var fd: Int32
    private let fileName: String
    private var released = false
    private var lockedIdentity: (dev: dev_t, ino: ino_t)?

    private init(dirfd: Int32, fd: Int32, fileName: String, identity: (dev: dev_t, ino: ino_t)) {
        self.dirfd = dirfd
        self.fd = fd
        self.fileName = fileName
        self.lockedIdentity = identity
    }

    deinit {
        release()
    }

    static func lockFileName(for sessionId: String) -> String {
        let data = Data(sessionId.precomposedStringWithCanonicalMapping.utf8)
        let digest = SHA256.hash(data: data)
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return hex + lockSuffix
    }

    static func tryAcquire(directory: URL, sessionId: String) -> AcquireResult {
        let fileName = lockFileName(for: sessionId)
        guard isValidDigestLockName(fileName) else {
            return .failed(errno: EINVAL)
        }
        let leaseDir = directory.appendingPathComponent(leasesDirectoryName).path
        guard let dirfd = BridgeLogStore.openSecureDirectoryFD(leaseDir, enforceLeafMode0700: true) else {
            return .failed(errno: errno == 0 ? EIO : errno)
        }
        guard directoryFDLooksSecure(dirfd) else {
            let err = errno == 0 ? EINVAL : errno
            close(dirfd)
            return .failed(errno: err)
        }

        for _ in 0..<maxAcquireAttempts {
            switch tryOpenAndLock(dirfd: dirfd, fileName: fileName, create: true) {
            case .acquired(let fd, let identity):
                return .acquired(SessionTurnLease(dirfd: dirfd, fd: fd, fileName: fileName, identity: identity))
            case .busy:
                close(dirfd)
                return .busy
            case .retry:
                continue
            case .failed(let err):
                close(dirfd)
                return .failed(errno: err)
            }
        }
        close(dirfd)
        return .failed(errno: EIO)
    }

    static func sweepStale(directory: URL) {
        let leaseDir = directory.appendingPathComponent(leasesDirectoryName).path
        guard let dirfd = BridgeLogStore.openSecureDirectoryFD(
            leaseDir,
            enforceLeafMode0700: true,
            createMissing: false
        ) else {
            return
        }
        defer { close(dirfd) }
        guard directoryFDLooksSecure(dirfd) else { return }

        var names: [String] = []
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: leaseDir) else { return }
        for name in entries where isValidDigestLockName(name) {
            names.append(name)
        }
        for name in names {
            sweepOne(dirfd: dirfd, fileName: name)
        }
    }

    func release() {
        lock.lock()
        if released {
            lock.unlock()
            return
        }
        released = true
        let dirToClose = dirfd
        let fdToUnlock = fd
        let name = fileName
        let identity = lockedIdentity
        dirfd = -1
        fd = -1
        lockedIdentity = nil
        lock.unlock()

        guard fdToUnlock >= 0 else {
            if dirToClose >= 0 { close(dirToClose) }
            return
        }

        Self.unlinkIfMatchingIdentityAndUnlock(
            dirfd: dirToClose,
            fd: fdToUnlock,
            name: name,
            identity: identity
        )
        if dirToClose >= 0 {
            close(dirToClose)
        }
    }

    var fileDescriptor: Int32 {
        lock.lock()
        defer { lock.unlock() }
        return released ? -1 : fd
    }

    // MARK: - Private helpers

    private static func isValidDigestLockName(_ name: String) -> Bool {
        guard name.hasSuffix(lockSuffix) else { return false }
        let hex = String(name.dropLast(lockSuffix.count))
        guard hex.count == digestHexLength else { return false }
        return hex.unicodeScalars.allSatisfy { scalar in
            ("0"..."9").contains(scalar) || ("a"..."f").contains(scalar)
        }
    }

    private static func directoryFDLooksSecure(_ dirfd: Int32) -> Bool {
        var st = stat()
        guard fstat(dirfd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == geteuid(),
              (st.st_mode & 0o7777) == 0o700
        else {
            return false
        }
        return true
    }

    private enum OpenLockOutcome {
        case acquired(fd: Int32, identity: (dev: dev_t, ino: ino_t))
        case busy
        case retry
        case failed(errno: Int32)
    }

    private static func tryOpenAndLock(dirfd: Int32, fileName: String, create: Bool) -> OpenLockOutcome {
        let flags = (create ? O_CREAT : 0) | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
        let fd = openat(dirfd, fileName, flags, 0o600)
        if fd < 0 {
            let err = errno
            if !create, err == ENOENT { return .failed(errno: err) }
            if err == EWOULDBLOCK || err == EAGAIN { return .busy }
            return .failed(errno: err)
        }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            let err = errno
            close(fd)
            return .failed(errno: err)
        }
        let isRegular = (st.st_mode & S_IFMT) == S_IFREG
        let owned = st.st_uid == geteuid()
        if !isRegular || !owned {
            close(fd)
            return .failed(errno: EINVAL)
        }
        if st.st_nlink == 0 {
            close(fd)
            return .retry
        }
        if st.st_nlink != 1 {
            close(fd)
            return .failed(errno: EINVAL)
        }
        guard fchmod(fd, 0o600) == 0 else {
            let err = errno
            close(fd)
            return .failed(errno: err == 0 ? EIO : err)
        }
        guard fstat(fd, &st) == 0, (st.st_mode & 0o7777) == 0o600 else {
            close(fd)
            return .failed(errno: EINVAL)
        }

        while true {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { break }
            let err = errno
            if err == EINTR { continue }
            if err == EWOULDBLOCK || err == EAGAIN {
                close(fd)
                return .busy
            }
            close(fd)
            return .failed(errno: err)
        }

        guard let identity = matchingIdentity(fd: fd, dirfd: dirfd, name: fileName) else {
            _ = flock(fd, LOCK_UN)
            close(fd)
            return .retry
        }
        return .acquired(fd: fd, identity: identity)
    }

    static func matchingIdentity(fd: Int32, dirfd: Int32, name: String) -> (dev: dev_t, ino: ino_t)? {
        var fdStat = stat()
        var nameStat = stat()
        guard fstat(fd, &fdStat) == 0,
              fstatat(dirfd, name, &nameStat, AT_SYMLINK_NOFOLLOW) == 0,
              (fdStat.st_mode & S_IFMT) == S_IFREG,
              (nameStat.st_mode & S_IFMT) == S_IFREG,
              fdStat.st_dev == nameStat.st_dev,
              fdStat.st_ino == nameStat.st_ino,
              nameStat.st_nlink > 0
        else {
            return nil
        }
        return (fdStat.st_dev, fdStat.st_ino)
    }

    private static func identityStillMatches(
        dirfd: Int32,
        fd: Int32,
        name: String,
        identity: (dev: dev_t, ino: ino_t)
    ) -> Bool {
        guard let current = matchingIdentity(fd: fd, dirfd: dirfd, name: name) else { return false }
        return current.dev == identity.dev && current.ino == identity.ino
    }

    private static func unlinkIfMatchingIdentityAndUnlock(
        dirfd: Int32,
        fd: Int32,
        name: String,
        identity: (dev: dev_t, ino: ino_t)?
    ) {
        if let identity, dirfd >= 0, identityStillMatches(dirfd: dirfd, fd: fd, name: name, identity: identity) {
            _ = unlinkat(dirfd, name, 0)
        }
        _ = flock(fd, LOCK_UN)
        close(fd)
    }

    private static func sweepOne(dirfd: Int32, fileName: String) {
        switch tryOpenAndLock(dirfd: dirfd, fileName: fileName, create: false) {
        case .acquired(let fd, let identity):
            let lease = SessionTurnLease(dirfd: -1, fd: fd, fileName: fileName, identity: identity)
            lease.releaseSweepFile(dirfd: dirfd)
        case .busy, .retry, .failed:
            break
        }
    }

    private func releaseSweepFile(dirfd: Int32) {
        lock.lock()
        if released {
            lock.unlock()
            return
        }
        released = true
        let fdToUnlock = fd
        let name = fileName
        let identity = lockedIdentity
        fd = -1
        lockedIdentity = nil
        lock.unlock()

        guard fdToUnlock >= 0 else { return }
        Self.unlinkIfMatchingIdentityAndUnlock(
            dirfd: dirfd,
            fd: fdToUnlock,
            name: name,
            identity: identity
        )
    }
}