import Darwin
import Foundation

/// Thread-safe, cross-process persistent metadata log at `<logDir>/bridge.log`.
/// Captures out-of-turn diagnostics (startup, Keychain, AX, lock, session lifecycle)
/// with fixed size rotation, `0o700`/`0o600` permissions, and `O_NOFOLLOW` symlink safety.
/// Never writes to stdout, never throws, and never persists chat plaintext or secrets.
enum BridgeLogStore {
    static let envKey = "GEMINI_TASK_ACP_BRIDGE_LOG"
    static let fileName = "bridge.log"
    static let defaultMaxBytes = 256 * 1024
    static let defaultRetainBytes = 128 * 1024
    static let maxLineChars = 2000

    private static let lock = NSLock()
    private static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()

    /// Resolves the target `bridge.log` path and whether its parent directory is app-managed
    /// (eligible for `0o700` permission enforcement on pre-existing dirs), or `nil` when disabled.
    static func resolveTarget(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> (path: String, enforceParentMode0700: Bool)? {
        if let explicit = RuntimeConfig.cleaned(environment[envKey]) {
            switch explicit.lowercased() {
            case "0", "false", "no", "off", "none":
                return nil
            default:
                return (normalizedPath(explicit), false)
            }
        }
        if let logDir = RuntimeConfig.cleaned(environment["GEMINI_TASK_ACP_LOG_DIR"]) {
            let base = normalizedPath(logDir)
            return ((base as NSString).appendingPathComponent(fileName), true)
        }
        if let overrideLog = RuntimeConfig.cleaned(environment["GEMINI_TASK_ACP_LOG"]) {
            let normalized = normalizedPath(overrideLog)
            let parent = (normalized as NSString).deletingLastPathComponent
            if !parent.isEmpty {
                return ((parent as NSString).appendingPathComponent(fileName), false)
            }
        }
        let stateDir = normalizedPath(RuntimeConfig.stateDirectory(environment: environment).path)
        return ((stateDir as NSString).appendingPathComponent(fileName), true)
    }

    /// Resolves the target `bridge.log` path, or `nil` when explicitly disabled.
    /// Precedence:
    /// 1. `GEMINI_TASK_ACP_BRIDGE_LOG` (`0`/`false`/`no`/`off`/`none` disables persistence)
    /// 2. `<GEMINI_TASK_ACP_LOG_DIR>/bridge.log`
    /// 3. `<dirname(GEMINI_TASK_ACP_LOG)>/bridge.log`
    /// 4. `<GEMINI_TASK_ACP_STATE_DIR>/bridge.log`
    /// 5. `~/.config/gemini-task-acp/bridge.log`
    static func resolvedPath(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        resolveTarget(environment: environment)?.path
    }

    /// Resolves relative paths against cwd and canonicalizes ONLY:
    /// 1. macOS root-owned top-level system symlinks (`/tmp -> /private/tmp`, `/var -> /private/var`, `/etc -> /private/etc`), and
    /// 2. the user's own home / XDG config root (`~` or `~/.config`) when managed via dotfiles symlinks
    ///    owned by the current effective UID (or root), strictly for paths *inside* that root.
    /// App-managed leaf directories (`gemini-task-acp`, `turns`, `bugreports`) and all target files remain
    /// unresolved so `O_NOFOLLOW` rejects symlinked targets.
    static func normalizedPath(_ rawPath: String, homeDirectory: String = NSHomeDirectory()) -> String {
        let expanded: String
        if rawPath == "~" {
            expanded = homeDirectory
        } else if rawPath.hasPrefix("~/") {
            expanded = (homeDirectory as NSString).appendingPathComponent(String(rawPath.dropFirst(2)))
        } else {
            expanded = (rawPath as NSString).expandingTildeInPath
        }
        let standardized = URL(fileURLWithPath: expanded).standardizedFileURL.path
        let systemCanonical = canonicalizeRootSystemPrefix(standardized)
        return canonicalizeTrustedUserConfigPrefix(systemCanonical, homeDirectory: homeDirectory)
    }

    private static func canonicalizeRootSystemPrefix(_ path: String) -> String {
        let prefixes: [(alias: String, target: String)] = [
            ("/tmp", "/private/tmp"),
            ("/var", "/private/var"),
            ("/etc", "/private/etc"),
        ]
        for entry in prefixes {
            guard path == entry.alias || path.hasPrefix(entry.alias + "/") else { continue }
            var st = stat()
            guard lstat(entry.alias, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFLNK,
                  st.st_uid == 0 else {
                continue
            }
            let suffix = String(path.dropFirst(entry.alias.count))
            return entry.target + suffix
        }
        return path
    }

    private static func canonicalizeTrustedUserConfigPrefix(_ path: String, homeDirectory: String) -> String {
        guard !homeDirectory.isEmpty else { return path }
        let cleanHome = canonicalizeRootSystemPrefix(
            URL(fileURLWithPath: homeDirectory).standardizedFileURL.path
        )
        guard cleanHome.hasPrefix("/"), cleanHome != "/" else { return path }
        let euid = geteuid()
        func isTrustedOwner(_ uid: uid_t) -> Bool {
            uid == euid || uid == 0
        }

        let xdgRoot = (cleanHome as NSString).appendingPathComponent(".config")
        for candidate in [xdgRoot, cleanHome] {
            guard path.hasPrefix(candidate + "/") else { continue }
            var homeStat = stat()
            guard lstat(cleanHome, &homeStat) == 0, isTrustedOwner(homeStat.st_uid) else {
                continue
            }
            var candidateStat = stat()
            guard lstat(candidate, &candidateStat) == 0, isTrustedOwner(candidateStat.st_uid) else {
                continue
            }
            guard let resolvedPtr = Darwin.realpath(candidate, nil) else {
                continue
            }
            let resolved = String(cString: resolvedPtr)
            free(resolvedPtr)
            var resolvedStat = stat()
            guard lstat(resolved, &resolvedStat) == 0,
                  (resolvedStat.st_mode & S_IFMT) == S_IFDIR,
                  isTrustedOwner(resolvedStat.st_uid) else {
                continue
            }
            if resolved == candidate {
                return path
            }
            let suffix = String(path.dropFirst(candidate.count))
            return resolved + suffix
        }
        return path
    }

    static func append(
        message: String,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        maxBytes: Int = defaultMaxBytes,
        retainBytes: Int = defaultRetainBytes
    ) {
        guard let target = resolveTarget(environment: environment) else { return }
        append(
            message: message,
            toPath: target.path,
            enforceParentMode0700: target.enforceParentMode0700,
            maxBytes: maxBytes,
            retainBytes: retainBytes
        )
    }

    static func append(
        message: String,
        toPath rawPath: String,
        enforceParentMode0700: Bool = false,
        maxBytes: Int = defaultMaxBytes,
        retainBytes: Int = defaultRetainBytes,
        now: Date = Date(),
        pid: pid_t = getpid()
    ) {
        let flat = TurnLog.flat(message, maxLineChars)
        guard !flat.isEmpty else { return }

        let path = normalizedPath(rawPath)
        let dir = (path as NSString).deletingLastPathComponent
        let baseName = (path as NSString).lastPathComponent
        guard !dir.isEmpty, !baseName.isEmpty, baseName != "/", baseName != ".", baseName != ".." else {
            return
        }

        lock.lock()
        let stamp = isoFormatter.string(from: now)
        let line = "\(stamp) pid=\(pid) \(flat)\n"
        let payload = Data(line.utf8)

        guard let dirFD = openSecureDirectoryFD(dir, enforceLeafMode0700: enforceParentMode0700) else {
            lock.unlock()
            return
        }
        defer { close(dirFD) }

        let lockName = baseName + ".lock"
        let currentSize = appendPayloadLocked(
            payload,
            dirFD: dirFD,
            fileName: baseName,
            lockName: lockName
        )
        if let currentSize, maxBytes > 0, currentSize > maxBytes {
            rotateIfNeededLocked(
                dirFD: dirFD,
                fileName: baseName,
                lockName: lockName,
                maxBytes: maxBytes,
                retainBytes: max(1, min(retainBytes, maxBytes))
            )
        }
        lock.unlock()
    }

    /// Walks every path component from `/` using `openat(..., O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)`
    /// so intermediate symlinks can never be traversed. Missing components are created with `mkdirat`
    /// and `fchmod(0o700)`. Pre-existing directories are only `fchmod`ed to `0o700` at the leaf when
    /// `enforceLeafMode0700` is true (never mutating shared parents like `/private/tmp` or `~`).
    static func openSecureDirectoryFD(
        _ rawDir: String,
        enforceLeafMode0700: Bool,
        createMissing: Bool = true,
        fchmodIfNeeded: Bool = true
    ) -> Int32? {
        guard !rawDir.isEmpty else { return nil }
        let dir = normalizedPath(rawDir)
        guard dir.hasPrefix("/") else { return nil }

        let components = dir.split(separator: "/").map(String.init)
        var currentFD = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard currentFD >= 0 else { return nil }

        if components.isEmpty {
            return currentFD
        }

        for (index, component) in components.enumerated() {
            if component.isEmpty || component == "." { continue }
            if component == ".." {
                close(currentFD)
                return nil
            }
            let isLeaf = (index == components.count - 1)
            var created = false
            var nextFD = openat(currentFD, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if nextFD < 0, errno == ENOENT, createMissing {
                if mkdirat(currentFD, component, 0o700) == 0 {
                    created = true
                    nextFD = openat(currentFD, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                } else if errno == EEXIST {
                    nextFD = openat(currentFD, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                }
            }
            close(currentFD)
            guard nextFD >= 0 else { return nil }
            if created || (isLeaf && enforceLeafMode0700) {
                if fchmodIfNeeded {
                    if fchmod(nextFD, 0o700) != 0 {
                        let savedErrno = errno
                        close(nextFD)
                        errno = savedErrno
                        return nil
                    }
                } else {
                    var st = stat()
                    errno = 0
                    let fstatRC = fstat(nextFD, &st)
                    guard fstatRC == 0,
                          (st.st_mode & S_IFMT) == S_IFDIR,
                          st.st_uid == geteuid(),
                          (st.st_mode & 0o077) == 0 else {
                        let savedErrno = fstatRC == 0 ? EACCES : errno
                        close(nextFD)
                        errno = savedErrno
                        return nil
                    }
                }
            }
            currentFD = nextFD
        }
        return currentFD
    }

    static func ensureSecureDirectory(_ rawDir: String, enforceLeafMode0700: Bool = false) -> Bool {
        guard let fd = openSecureDirectoryFD(rawDir, enforceLeafMode0700: enforceLeafMode0700) else {
            return false
        }
        close(fd)
        return true
    }

    private static func acquireLockFile(dirFD: Int32, lockName: String, mode: Int32) -> Int32? {
        let fd = openat(dirFD, lockName, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { return nil }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            close(fd)
            return nil
        }
        _ = fchmod(fd, 0o600)
        while flock(fd, mode) != 0 {
            if errno == EINTR { continue }
            close(fd)
            return nil
        }
        return fd
    }

    private static func releaseLockFile(_ fd: Int32?) {
        guard let fd else { return }
        _ = flock(fd, LOCK_UN)
        close(fd)
    }

    private static func appendPayloadLocked(
        _ payload: Data,
        dirFD: Int32,
        fileName: String,
        lockName: String
    ) -> Int? {
        guard let lockFD = acquireLockFile(dirFD: dirFD, lockName: lockName, mode: LOCK_SH) else {
            return nil
        }
        defer { releaseLockFile(lockFD) }

        let fd = openat(dirFD, fileName, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            return nil
        }
        _ = fchmod(fd, 0o600)

        guard writeAll(fd: fd, data: payload) else {
            return nil
        }
        var after = stat()
        guard fstat(fd, &after) == 0 else { return nil }
        return Int(after.st_size)
    }

    private static func rotateIfNeededLocked(
        dirFD: Int32,
        fileName: String,
        lockName: String,
        maxBytes: Int,
        retainBytes: Int
    ) {
        guard let lockFD = acquireLockFile(dirFD: dirFD, lockName: lockName, mode: LOCK_EX | LOCK_NB) else {
            return
        }
        defer { releaseLockFile(lockFD) }

        let readFD = openat(dirFD, fileName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard readFD >= 0 else { return }
        defer { close(readFD) }

        var st = stat()
        guard fstat(readFD, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return }
        let fileSize = Int(st.st_size)
        guard fileSize > maxBytes else { return }

        guard let retained = readRetainedTail(
            fd: readFD,
            fileSize: fileSize,
            maxBytes: maxBytes,
            retainBytes: retainBytes
        ) else {
            return
        }

        let tempName = "\(fileName).tmp.\(getpid()).\(UUID().uuidString)"
        let tempFD = openat(dirFD, tempName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard tempFD >= 0 else { return }
        var tempClosed = false
        defer {
            if !tempClosed { close(tempFD) }
        }
        guard fchmod(tempFD, 0o600) == 0,
              writeAll(fd: tempFD, data: retained),
              fsync(tempFD) == 0 else {
            _ = unlinkat(dirFD, tempName, 0)
            return
        }
        close(tempFD)
        tempClosed = true

        guard renameat(dirFD, tempName, dirFD, fileName) == 0 else {
            _ = unlinkat(dirFD, tempName, 0)
            return
        }
    }

    /// Reads an aligned, complete-line tail within `retainBytes` (falling back to the last complete
    /// line if it fits in `maxBytes`, or empty data if even a single line exceeds `maxBytes`).
    /// Never emits a mid-line fragment or split UTF-8 sequence.
    private static func readRetainedTail(
        fd: Int32,
        fileSize: Int,
        maxBytes: Int,
        retainBytes: Int
    ) -> Data? {
        let tailLen = min(fileSize, retainBytes)
        let tailOffset = fileSize - tailLen
        guard let tail = readExact(fd: fd, offset: off_t(tailOffset), length: tailLen) else {
            return nil
        }
        if tailOffset == 0 {
            return tail
        }
        if let newlineIndex = tail.firstIndex(of: 0x0A) {
            let nextIndex = tail.index(after: newlineIndex)
            if nextIndex < tail.endIndex {
                return Data(tail[nextIndex...])
            }
        }
        // The newest single line is >= retainBytes. Scan up to maxBytes to keep the last complete line
        // if it fits cleanly within maxBytes; otherwise truncate cleanly to empty.
        let wideLen = min(fileSize, maxBytes)
        let wideOffset = fileSize - wideLen
        guard let wide = readExact(fd: fd, offset: off_t(wideOffset), length: wideLen) else {
            return nil
        }
        if wideOffset == 0 {
            return wide
        }
        // Drop any trailing newline while searching for the preceding line boundary.
        let searchEnd = (wide.last == 0x0A) ? wide.index(before: wide.endIndex) : wide.endIndex
        if let prevNewline = wide[..<searchEnd].lastIndex(of: 0x0A) {
            let lineStart = wide.index(after: prevNewline)
            if lineStart < wide.endIndex {
                return Data(wide[lineStart...])
            }
        }
        return Data()
    }

    private static func readExact(fd: Int32, offset: off_t, length: Int) -> Data? {
        guard length >= 0 else { return nil }
        if length == 0 { return Data() }
        guard lseek(fd, offset, SEEK_SET) == offset else { return nil }
        var buffer = Data(count: length)
        var totalRead = 0
        let ok = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            while totalRead < length {
                let n = Darwin.read(fd, base.advanced(by: totalRead), length - totalRead)
                if n > 0 {
                    totalRead += n
                } else if n == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        guard ok else { return nil }
        return Data(buffer.prefix(totalRead))
    }

    static func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < raw.count {
                let wrote = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if wrote > 0 {
                    offset += wrote
                } else if wrote < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }
}
