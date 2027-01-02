import Darwin
import Foundation

/// Writes generated image bytes to a local media directory for T3 `file://` rendering.
enum GeneratedImageMediaStore {
    private static let protectLock = NSLock()
    private static var turnProtectedPaths: Set<String> = []
    private static var turnProtectionActive = false

    static func beginTurnProtection() {
        protectLock.lock()
        turnProtectionActive = true
        protectLock.unlock()
    }

    static func protectForActiveTurn(_ path: String) {
        let normalized = BridgeLogStore.normalizedPath(path)
        guard !normalized.isEmpty else { return }
        protectLock.lock()
        turnProtectionActive = true
        turnProtectedPaths.insert(normalized)
        protectLock.unlock()
    }

    private static func registerPublishedPathIfTurnActive(_ path: String) {
        protectLock.lock()
        if turnProtectionActive {
            turnProtectedPaths.insert(BridgeLogStore.normalizedPath(path))
        }
        protectLock.unlock()
    }

    private static func touchPublishedFile(dirFD: Int32, name: String) {
        var now = timespec()
        clock_gettime(CLOCK_REALTIME, &now)
        var times = [now, now]
        _ = utimensat(dirFD, name, &times, AT_SYMLINK_NOFOLLOW)
    }

    static func clearTurnProtection() {
        protectLock.lock()
        turnProtectionActive = false
        turnProtectedPaths.removeAll()
        protectLock.unlock()
    }

    static var defaultDirectory: String {
        defaultDirectory(environment: ProcessInfo.processInfo.environment)
    }

    static func defaultDirectory(environment: [String: String]) -> String {
        (RuntimeConfig.stateDirectory(environment: environment).path as NSString)
            .appendingPathComponent("media")
    }

    /// Test override. When set, T3 presenter writes here instead of the default media directory.
    static var directoryOverride: String?

    static func resolvedDirectory(
        _ override: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        if let override, !override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return override
        }
        if let directoryOverride, !directoryOverride.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return directoryOverride
        }
        return defaultDirectory(environment: environment)
    }

    /// Atomically writes `data` as `<sha256-16>.<ext>` with `0600` permissions.
    /// Returns an absolute filesystem path, or `nil` on failure.
    static func save(
        data: Data,
        mimeType: String?,
        directory: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        guard !data.isEmpty, data.count <= DecodedMediaSupport.maxImageBytes else { return nil }
        let dir = resolvedDirectory(directory, environment: environment)
        guard let dirFD = BridgeLogStore.openSecureDirectoryFD(dir, enforceLeafMode0700: false) else {
            return nil
        }
        defer { close(dirFD) }
        var dirSt = stat()
        guard fstat(dirFD, &dirSt) == 0,
              (dirSt.st_mode & S_IFMT) == S_IFDIR,
              dirSt.st_uid == geteuid() else {
            return nil
        }

        let ext = DecodedMediaSupport.fileExtension(for: mimeType ?? DecodedMediaSupport.sniffMIME(data))
        let name = DecodedMediaSupport.sha256Hex16(data) + "." + ext
        let path = BridgeLogStore.normalizedPath((dir as NSString).appendingPathComponent(name))

        var probe = stat()
        if fstatat(dirFD, name, &probe, AT_SYMLINK_NOFOLLOW) == 0 {
            if let match = SecureFileSupport.readBoundedRegularFile(
                dirFD: dirFD,
                name: name,
                maxBytes: DecodedMediaSupport.maxImageBytes,
                requireSingleLink: true
            ), match.data == data {
                registerPublishedPathIfTurnActive(path)
                touchPublishedFile(dirFD: dirFD, name: name)
                prune(in: dir, keep: DecodedMediaSupport.maxMediaFiles)
                return path
            }
            return nil
        }

        let tempName = ".\(name).tmp.\(getpid()).\(UUID().uuidString)"
        let fd = openat(dirFD, tempName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        var closed = false
        defer {
            if !closed { close(fd) }
        }
        guard fchmod(fd, 0o600) == 0,
              BridgeLogStore.writeAll(fd: fd, data: data),
              fsync(fd) == 0 else {
            _ = unlinkat(dirFD, tempName, 0)
            return nil
        }
        close(fd)
        closed = true
        guard SecureFileSupport.publishExclusive(dirFD: dirFD, tempName: tempName, targetName: name) else {
            _ = unlinkat(dirFD, tempName, 0)
            if let match = SecureFileSupport.readBoundedRegularFile(
                dirFD: dirFD,
                name: name,
                maxBytes: DecodedMediaSupport.maxImageBytes,
                requireSingleLink: true
            ), match.data == data {
                registerPublishedPathIfTurnActive(path)
                touchPublishedFile(dirFD: dirFD, name: name)
                prune(in: dir, keep: DecodedMediaSupport.maxMediaFiles)
                return path
            }
            return nil
        }
        registerPublishedPathIfTurnActive(path)
        touchPublishedFile(dirFD: dirFD, name: name)
        prune(in: dir, keep: DecodedMediaSupport.maxMediaFiles)
        return path
    }

    static func prune(in directory: String, keep: Int = DecodedMediaSupport.maxMediaFiles) {
        guard let dirFD = BridgeLogStore.openSecureDirectoryFD(
            directory,
            enforceLeafMode0700: false,
            createMissing: false
        ) else {
            return
        }
        let scanFD = fcntl(dirFD, F_DUPFD_CLOEXEC, 0)
        guard scanFD >= 0 else {
            close(dirFD)
            return
        }
        guard let dir = fdopendir(scanFD) else {
            close(scanFD)
            close(dirFD)
            return
        }
        defer {
            closedir(dir)
            close(dirFD)
        }
        let pattern = try? NSRegularExpression(pattern: "^[0-9a-f]{16}\\.(png|jpg|webp|gif)$")
        protectLock.lock()
        let protected = turnProtectedPaths
        protectLock.unlock()
        var ranked: [(name: String, mtime: timespec, identity: (dev: dev_t, ino: ino_t))] = []
        while let entry = readdir(dir) {
            let entryName = withUnsafePointer(to: &entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { cstr in
                    String(cString: cstr)
                }
            }
            guard !entryName.hasPrefix("."), !entryName.contains(".tmp.") else { continue }
            guard let pattern else { continue }
            let range = NSRange(entryName.startIndex..<entryName.endIndex, in: entryName)
            guard pattern.firstMatch(in: entryName, range: range) != nil else { continue }
            let hexStem = (entryName as NSString).deletingPathExtension
            guard hexStem.count == 16 else { continue }
            var st = stat()
            guard fstatat(dirFD, entryName, &st, AT_SYMLINK_NOFOLLOW) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG,
                  st.st_uid == geteuid(),
                  st.st_nlink == 1 else { continue }
            guard let read = SecureFileSupport.readBoundedRegularFile(
                dirFD: dirFD,
                name: entryName,
                maxBytes: DecodedMediaSupport.maxImageBytes,
                requireSingleLink: true
            ), DecodedMediaSupport.sha256Hex16(read.data) == hexStem else {
                continue
            }
            let fullPath = BridgeLogStore.normalizedPath((directory as NSString).appendingPathComponent(entryName))
            if protected.contains(fullPath) { continue }
            ranked.append((entryName, st.st_mtimespec, read.identity))
        }
        guard ranked.count > keep else { return }
        ranked.sort {
            if $0.mtime.tv_sec != $1.mtime.tv_sec { return $0.mtime.tv_sec < $1.mtime.tv_sec }
            return $0.mtime.tv_nsec < $1.mtime.tv_nsec
        }
        let extra = ranked.count - keep
        for item in ranked.prefix(extra) {
            _ = SecureFileSupport.unlinkSingleLinkRegularFile(
                dirFD: dirFD,
                name: item.name,
                expectedIdentity: item.identity
            )
        }
    }

    static func fileURL(for path: String) -> String {
        URL(fileURLWithPath: path).absoluteString
    }
}

enum MarkdownImageEscape {
    static func alt(_ raw: String?) -> String {
        let text = (raw ?? "image")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = text.isEmpty ? "image" : text
        return fallback
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "[", with: "\\[")
            .replacingOccurrences(of: "]", with: "\\]")
    }

    static func url(_ raw: String) -> String {
        DecodedMediaSupport.escapeMarkdownLinkURL(raw)
    }
}