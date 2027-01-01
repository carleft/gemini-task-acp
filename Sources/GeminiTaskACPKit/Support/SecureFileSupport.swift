import Darwin
import Foundation

/// POSIX helpers for owned, single-link regular files under an already-opened directory fd.
enum SecureFileSupport {
    static func isTimestampedArchiveName(_ name: String, suffix: String) -> Bool {
        guard !name.hasPrefix("."), name.hasSuffix(suffix) else { return false }
        let stem = String(name.dropLast(suffix.count))
        let leaf = (stem as NSString).lastPathComponent
        if leaf == "last-turn" || leaf == "last-trace" { return false }
        let parts = stem.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count >= 4 else { return false }
        let date = String(parts[0])
        let time = String(parts[1])
        let ms = String(parts[2])
        guard date.count == 8, time.count == 6, ms.count == 3 else { return false }
        guard date.allSatisfy({ $0.isASCII && $0.isNumber }),
              time.allSatisfy({ $0.isASCII && $0.isNumber }),
              ms.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return false
        }
        guard date != "00000000" else { return false }
        guard let month = Int(date.dropFirst(4).prefix(2)),
              let day = Int(date.suffix(2)),
              month >= 1, month <= 12, day >= 1, day <= 31 else {
            return false
        }
        guard let hour = Int(time.prefix(2)),
              let minute = Int(time.dropFirst(2).prefix(2)),
              let second = Int(time.suffix(2)),
              hour >= 0, hour <= 23, minute >= 0, minute <= 59, second >= 0, second <= 59 else {
            return false
        }
        let idPart = parts.dropFirst(3).joined(separator: "-")
        guard idPart.count == 8 else { return false }
        let hex = CharacterSet(charactersIn: "0123456789abcdef")
        return idPart.unicodeScalars.allSatisfy { hex.contains($0) }
    }

    static func openSingleLinkRegularFile(
        dirFD: Int32,
        name: String,
        flags: Int32,
        mode: mode_t = 0o600,
        enforceMode0600: Bool = true
    ) -> (fd: Int32, errno: Int32) {
        let fd = openat(dirFD, name, flags | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, mode)
        guard fd >= 0 else { return (-1, errno) }
        var st = stat()
        let statRC = fstat(fd, &st)
        guard statRC == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == geteuid(),
              st.st_nlink == 1 else {
            let err: Int32 = statRC == 0 ? EINVAL : (errno == 0 ? EINVAL : errno)
            close(fd)
            return (-1, err)
        }
        if enforceMode0600, fchmod(fd, 0o600) != 0 {
            let err = errno
            close(fd)
            return (-1, err)
        }
        return (fd, 0)
    }

    static func publishExclusive(dirFD: Int32, tempName: String, targetName: String) -> Bool {
        if renameatx_np(dirFD, tempName, dirFD, targetName, UInt32(RENAME_EXCL)) == 0 {
            return true
        }
        if errno == ENOTSUP {
            if linkat(dirFD, tempName, dirFD, targetName, 0) == 0 {
                _ = unlinkat(dirFD, tempName, 0)
                return true
            }
            return false
        }
        return false
    }

    static func unlinkSingleLinkRegularFile(
        dirFD: Int32,
        name: String,
        expectedIdentity: (dev: dev_t, ino: ino_t)? = nil
    ) -> Bool {
        var st = stat()
        guard fstatat(dirFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == geteuid(),
              st.st_nlink == 1 else {
            return false
        }
        if let expectedIdentity, (st.st_dev, st.st_ino) != expectedIdentity {
            return false
        }
        return unlinkat(dirFD, name, 0) == 0
    }

    static func readBoundedRegularFile(
        dirFD: Int32,
        name: String,
        maxBytes: Int,
        requireSingleLink: Bool = false
    ) -> (data: Data, identity: (dev: dev_t, ino: ino_t), mtimeSec: Int, mtimeNsec: Int)? {
        let fd = openat(dirFD, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == geteuid() else {
            return nil
        }
        if requireSingleLink, st.st_nlink != 1 { return nil }
        let size = st.st_size
        guard size >= 0, size <= off_t(maxBytes) else { return nil }
        let length = Int(size)
        guard length >= 0 else { return nil }
        if length == 0 {
            return (Data(), (st.st_dev, st.st_ino), Int(st.st_mtimespec.tv_sec), Int(st.st_mtimespec.tv_nsec))
        }
        guard lseek(fd, 0, SEEK_SET) == 0 else { return nil }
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
            return totalRead == length
        }
        guard ok else { return nil }
        return (buffer, (st.st_dev, st.st_ino), Int(st.st_mtimespec.tv_sec), Int(st.st_mtimespec.tv_nsec))
    }

    static func readRegularFilePrefix(
        dirFD: Int32,
        name: String,
        maxBytes: Int = 4096
    ) -> Data? {
        let cap = min(max(maxBytes, 1), 4096)
        let fd = openat(dirFD, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == geteuid(),
              st.st_nlink == 1 else {
            return nil
        }
        let toRead = min(Int(st.st_size), cap)
        guard toRead >= 0 else { return nil }
        if toRead == 0 { return Data() }
        guard lseek(fd, 0, SEEK_SET) == 0 else { return nil }
        var buffer = Data(count: toRead)
        var totalRead = 0
        let ok = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            while totalRead < toRead {
                let n = Darwin.read(fd, base.advanced(by: totalRead), toRead - totalRead)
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
            return totalRead > 0
        }
        guard ok else { return nil }
        buffer.count = totalRead
        return buffer
    }

    static func isTurnLogArchiveHeader(_ data: Data) -> Bool {
        guard let text = String(data: data, encoding: .utf8) else { return false }
        let line = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        guard line.contains("] turnId="), line.contains(" obsSeq=0 begin") else { return false }
        guard let open = line.firstIndex(of: "["),
              let close = line.firstIndex(of: "]"),
              open < close else {
            return false
        }
        let layer = line[line.index(after: open)..<close]
        return !layer.isEmpty
    }

    static func isTurnTraceArchiveHeader(_ data: Data) -> Bool {
        guard let text = String(data: data, encoding: .utf8) else { return false }
        let line = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        guard let lineData = line.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
              let type = object["type"] as? String,
              let version = object["v"] as? Int else {
            return false
        }
        return version == 1 && type == "turn_begin"
    }
}