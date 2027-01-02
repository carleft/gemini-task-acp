import CoreFoundation
import Darwin
import Foundation

/// One-shot Accessibility prompt request written by external setup tooling and consumed by a
/// launched ACP provider process. The request names the expected responsible executable so a
/// prompt is only requested when this process is a descendant of that executable.
struct AccessibilityPromptRequest: Equatable {
    static let schemaVersion = 1
    static let maxFileBytes = 16 * 1024
    static let minNonceLength = 8
    static let maxNonceLength = 128
    static let maxPathLength = 4096

    let nonce: String
    let expectedResponsibleExecutable: String
    let expiresAt: TimeInterval

    static func isValidNonce(_ nonce: String) -> Bool {
        guard nonce.count >= minNonceLength, nonce.count <= maxNonceLength else { return false }
        return nonce.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 48...57, 65...90, 97...122, 45, 95:
                return true
            default:
                return false
            }
        }
    }

    static func isValidExecutablePath(_ raw: String) -> Bool {
        guard !raw.isEmpty, raw.count <= maxPathLength, raw.hasPrefix("/") else { return false }
        return !raw.unicodeScalars.contains { $0.value == 0 || $0.value == 10 || $0.value == 13 }
    }

    static func parse(_ data: Data) -> AccessibilityPromptRequest? {
        guard !data.isEmpty, data.count <= maxFileBytes else { return nil }
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? [String: Any] else {
            return nil
        }
        let allowedKeys: Set<String> = [
            "schemaVersion",
            "nonce",
            "expectedResponsibleExecutable",
            "expiresAt",
        ]
        guard Set(dictionary.keys) == allowedKeys else { return nil }
        guard let version = integerValue(dictionary["schemaVersion"]), version == schemaVersion else {
            return nil
        }
        guard let nonce = dictionary["nonce"] as? String, isValidNonce(nonce) else { return nil }
        guard let expected = dictionary["expectedResponsibleExecutable"] as? String,
              isValidExecutablePath(expected) else {
            return nil
        }
        guard let expiresAt = timeIntervalValue(dictionary["expiresAt"]) else { return nil }
        return AccessibilityPromptRequest(
            nonce: nonce,
            expectedResponsibleExecutable: expected,
            expiresAt: expiresAt
        )
    }

    private static func integerValue(_ raw: Any?) -> Int? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return nil
        }
        let value = number.doubleValue
        guard value.isFinite, value == value.rounded(),
              value >= Double(Int.min), value <= Double(Int.max) else {
            return nil
        }
        return number.intValue
    }

    private static func timeIntervalValue(_ raw: Any?) -> TimeInterval? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return nil
        }
        let value = number.doubleValue
        guard value.isFinite, value > 0 else { return nil }
        return value
    }
}

/// Read-only process ancestry via public libproc APIs. Used to confirm the expected responsible
/// executable is an ancestor of the current process before requesting a TCC prompt.
enum ProcessAncestry {
    static let defaultMaxHops = 64

    static func executablePaths(
        startPID: pid_t = getpid(),
        maxHops: Int = defaultMaxHops
    ) -> [String] {
        var paths: [String] = []
        var current = startPID
        var visited = Set<pid_t>()
        let hops = max(1, maxHops)
        for _ in 0..<hops {
            guard current > 0, !visited.contains(current) else { break }
            visited.insert(current)
            if let path = executablePath(pid: current) {
                paths.append(path)
            }
            guard let parent = parentPID(pid: current), parent > 0, parent != current else { break }
            current = parent
        }
        return paths
    }

    static func executablePath(pid: pid_t) -> String? {
        let capacity = 4 * Int(MAXPATHLEN)
        var buffer = [CChar](repeating: 0, count: capacity)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        let path = String(cString: buffer)
        return path.isEmpty ? nil : path
    }

    static func parentPID(pid: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let result = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard result == size else { return nil }
        return pid_t(info.pbi_ppid)
    }
}

/// Secure read/claim/result handling for the one-shot Accessibility prompt request file.
/// Writes only non-sensitive state (nonce, stage, trust booleans, timestamp).
final class AccessibilityPromptRequestStore {
    enum ResultStage: String {
        case claimed
        case complete
    }

    struct Result: Equatable {
        let nonce: String
        let stage: ResultStage
        let trusted: Bool
        let promptRequested: Bool
        let updatedAt: TimeInterval

        func jsonObject() -> [String: Any] {
            let updatedField: Any = BoundedTime.unixTimestampSeconds(updatedAt) ?? NSNull()
            return [
                "schemaVersion": AccessibilityPromptRequest.schemaVersion,
                "nonce": nonce,
                "stage": stage.rawValue,
                "trusted": trusted,
                "promptRequested": promptRequested,
                "updatedAt": updatedField,
            ]
        }
    }

    static let requestFileName = "accessibility-prompt-request.json"
    static let claimFileNamePrefix = "accessibility-prompt-request.claimed."
    static let resultFileName = "accessibility-prompt-result.json"
    /// Maximum accepted future expiry window; requests further out than this are rejected as corrupt.
    static let maxFutureTTL: TimeInterval = 3600

    let directory: URL
    private let uid: uid_t
    private let now: () -> Date
    private let ancestorProvider: () -> [String]

    init(
        directory: URL,
        uid: uid_t = geteuid(),
        now: @escaping () -> Date = Date.init,
        ancestorProvider: @escaping () -> [String] = { ProcessAncestry.executablePaths() }
    ) {
        self.directory = directory
        self.uid = uid
        self.now = now
        self.ancestorProvider = ancestorProvider
    }

    var requestURL: URL { directory.appendingPathComponent(Self.requestFileName) }
    var resultURL: URL { directory.appendingPathComponent(Self.resultFileName) }

    /// Unique per-consumer claim filename so concurrent claims or replacements can never collide.
    static func makeClaimFileName() -> String {
        "\(claimFileNamePrefix)\(getpid()).\(UUID().uuidString).json"
    }

    /// Cheap existence check: one `lstat`, no directory walk and no content read.
    func hasPendingRequest() -> Bool {
        var st = stat()
        return lstat(requestURL.path, &st) == 0
    }

    /// Validates and atomically claims the pending request. Returns nil when the request is
    /// missing, unsafe, expired, malformed, already claimed, or not addressed to this process tree.
    func claimValidRequest() -> AccessibilityPromptRequest? {
        guard let dirfd = openStateDirectory(create: false) else { return nil }
        defer { close(dirfd) }

        let loaded = readRequest(dirfd: dirfd, name: Self.requestFileName)
        if loaded.expired {
            removeRequestIfUnchanged(dirfd: dirfd, identity: loaded.identity)
            return nil
        }
        guard let request = loaded.request else { return nil }
        guard matchesAncestor(expectedExecutable: request.expectedResponsibleExecutable) else {
            StderrLog.write("accessibility_request skipped reason=ancestor_mismatch")
            return nil
        }

        let claimName = Self.makeClaimFileName()
        guard renameat(dirfd, Self.requestFileName, dirfd, claimName) == 0 else {
            return nil
        }
        guard let claimed = readParsedRequest(dirfd: dirfd, name: claimName),
              claimed == request else {
            restoreUnmatchedClaim(dirfd: dirfd, claimName: claimName)
            return nil
        }
        _ = unlinkat(dirfd, claimName, 0)
        return claimed
    }

    /// Read-only lookup of the last ACP-host Accessibility prompt result snapshot.
    func readResult() -> Result? {
        guard let dirfd = openStateDirectory(create: false) else { return nil }
        defer { close(dirfd) }
        guard case .ok(let data, _) = readRegularFile(dirfd: dirfd, name: Self.resultFileName) else {
            return nil
        }
        return Self.parseResult(data)
    }

    static func parseResult(_ data: Data) -> Result? {
        guard !data.isEmpty, data.count <= AccessibilityPromptRequest.maxFileBytes else { return nil }
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any],
              let versionNum = dict["schemaVersion"] as? NSNumber,
              CFGetTypeID(versionNum) != CFBooleanGetTypeID(),
              versionNum.intValue == AccessibilityPromptRequest.schemaVersion,
              let nonce = dict["nonce"] as? String,
              AccessibilityPromptRequest.isValidNonce(nonce),
              let stageRaw = dict["stage"] as? String,
              let stage = ResultStage(rawValue: stageRaw),
              let trustedNum = dict["trusted"] as? NSNumber,
              CFGetTypeID(trustedNum) == CFBooleanGetTypeID(),
              let promptNum = dict["promptRequested"] as? NSNumber,
              CFGetTypeID(promptNum) == CFBooleanGetTypeID(),
              let updatedNum = dict["updatedAt"] as? NSNumber,
              CFGetTypeID(updatedNum) != CFBooleanGetTypeID(),
              let updatedAt = BoundedTime.unixTimestampSeconds(updatedNum.doubleValue) else {
            return nil
        }
        return Result(
            nonce: nonce,
            stage: stage,
            trusted: trustedNum.boolValue,
            promptRequested: promptNum.boolValue,
            updatedAt: TimeInterval(updatedAt)
        )
    }

    @discardableResult
    func writeResult(
        nonce: String,
        stage: ResultStage,
        trusted: Bool,
        promptRequested: Bool
    ) -> Bool {
        guard AccessibilityPromptRequest.isValidNonce(nonce) else { return false }
        guard let dirfd = openStateDirectory(create: true) else { return false }
        defer { close(dirfd) }

        let result = Result(
            nonce: nonce,
            stage: stage,
            trusted: trusted,
            promptRequested: promptRequested,
            updatedAt: now().timeIntervalSince1970
        )
        guard let payload = try? JSONSerialization.data(
            withJSONObject: result.jsonObject(),
            options: [.sortedKeys]
        ) else {
            return false
        }

        let tempName = ".\(Self.resultFileName).tmp.\(getpid()).\(UUID().uuidString)"
        let fd = openat(
            dirfd,
            tempName,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            mode_t(0o600)
        )
        guard fd >= 0 else { return false }
        var renamed = false
        defer {
            close(fd)
            if !renamed {
                _ = unlinkat(dirfd, tempName, 0)
            }
        }

        guard fchmod(fd, 0o600) == 0 else { return false }
        var data = payload
        data.append(0x0A)
        let wrote = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < raw.count {
                let written = write(fd, base.advanced(by: offset), raw.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        guard wrote, fsync(fd) == 0 else { return false }
        guard renameat(dirfd, tempName, dirfd, Self.resultFileName) == 0 else { return false }
        renamed = true
        return true
    }

    // MARK: - Private

    private struct FileIdentity: Equatable {
        let dev: dev_t
        let ino: ino_t

        init(_ st: stat) {
            dev = st.st_dev
            ino = st.st_ino
        }
    }

    private func matchesAncestor(expectedExecutable: String) -> Bool {
        guard case .resolved(let expected) = PathCanonicalizer.canonicalResult(expectedExecutable),
              !expected.isEmpty else { return false }
        return ancestorProvider().contains { candidate in
            guard case .resolved(let path) = PathCanonicalizer.canonicalResult(candidate) else { return false }
            return path == expected
        }
    }

    private func restoreUnmatchedClaim(dirfd: Int32, claimName: String) {
        var st = stat()
        let requestExists = fstatat(dirfd, Self.requestFileName, &st, AT_SYMLINK_NOFOLLOW) == 0
        if !requestExists {
            _ = renameat(dirfd, claimName, dirfd, Self.requestFileName)
        } else {
            _ = unlinkat(dirfd, claimName, 0)
        }
    }

    /// Removes an expired request only when the file on disk is still the one we read, so a
    /// freshly written replacement request can never be deleted by a stale expiry check.
    private func removeRequestIfUnchanged(dirfd: Int32, identity: FileIdentity?) {
        guard let identity else { return }
        var st = stat()
        guard fstatat(dirfd, Self.requestFileName, &st, AT_SYMLINK_NOFOLLOW) == 0,
              FileIdentity(st) == identity else {
            return
        }
        _ = unlinkat(dirfd, Self.requestFileName, 0)
    }

    private func openStateDirectory(create: Bool) -> Int32? {
        var st = stat()
        if lstat(directory.path, &st) != 0 {
            guard create, errno == ENOENT else { return nil }
            do {
                try FileManager.default.createDirectory(
                    at: directory.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try FileManager.default.createDirectory(
                    at: directory,
                    withIntermediateDirectories: false,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch {
                return nil
            }
            _ = chmod(directory.path, 0o700)
            guard lstat(directory.path, &st) == 0 else { return nil }
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == uid,
              (st.st_mode & 0o022) == 0 else {
            return nil
        }
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var fst = stat()
        guard fstat(fd, &fst) == 0,
              (fst.st_mode & S_IFMT) == S_IFDIR,
              fst.st_uid == uid,
              (fst.st_mode & 0o022) == 0 else {
            close(fd)
            return nil
        }
        return fd
    }

    private enum FileReadOutcome {
        case ok(Data, FileIdentity)
        case missing
        case invalid
    }

    private func readRequest(
        dirfd: Int32,
        name: String
    ) -> (request: AccessibilityPromptRequest?, expired: Bool, identity: FileIdentity?) {
        guard case .ok(let data, let identity) = readRegularFile(dirfd: dirfd, name: name),
              let request = AccessibilityPromptRequest.parse(data) else {
            return (nil, false, nil)
        }
        let nowEpoch = now().timeIntervalSince1970
        if request.expiresAt > nowEpoch + Self.maxFutureTTL {
            return (nil, false, nil)
        }
        if nowEpoch > request.expiresAt {
            return (nil, true, identity)
        }
        return (request, false, identity)
    }

    private func readParsedRequest(dirfd: Int32, name: String) -> AccessibilityPromptRequest? {
        guard case .ok(let data, _) = readRegularFile(dirfd: dirfd, name: name) else { return nil }
        return AccessibilityPromptRequest.parse(data)
    }

    private func readRegularFile(dirfd: Int32, name: String) -> FileReadOutcome {
        let fd = openat(dirfd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            return errno == ENOENT ? .missing : .invalid
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == uid,
              (st.st_mode & 0o077) == 0,
              st.st_size > 0,
              st.st_size <= Int64(AccessibilityPromptRequest.maxFileBytes) else {
            return .invalid
        }

        var data = Data(count: Int(st.st_size))
        let total = data.count
        var offset = 0
        while offset < total {
            let remaining = total - offset
            let readCount = data.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return pread(fd, base.advanced(by: offset), remaining, off_t(offset))
            }
            if readCount < 0 {
                if errno == EINTR { continue }
                return .invalid
            }
            if readCount == 0 { break }
            offset += readCount
        }
        if offset < total {
            data.removeSubrange(offset..<total)
        }
        return .ok(data, FileIdentity(st))
    }
}
