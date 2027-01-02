import Darwin
import Foundation

/// Securely materializes inline prompt images to `0600` temp files inside a `0700` directory
/// and passes local image `resource_link` files through untouched.
final class PromptInputImageStore {
    static let shared = PromptInputImageStore()

    private let identityLock = NSLock()
    private var materializedIdentities: [String: (dev: dev_t, ino: ino_t)] = [:]

    static var defaultDirectory: String {
        defaultDirectory(environment: ProcessInfo.processInfo.environment)
    }

    static func defaultDirectory(environment: [String: String]) -> String {
        (RuntimeConfig.stateDirectory(environment: environment).path as NSString)
            .appendingPathComponent("tmp-input")
    }

    private let explicitBaseDirectory: String?

    var baseDirectory: String {
        if let explicitBaseDirectory {
            return BridgeLogStore.normalizedPath(explicitBaseDirectory)
        }
        return BridgeLogStore.normalizedPath(Self.defaultDirectory)
    }

    init(baseDirectory: String? = nil) {
        self.explicitBaseDirectory = baseDirectory
    }

    func materialize(_ inputs: [PromptImageInput]) throws -> [PromptAttachment] {
        guard !inputs.isEmpty else { return [] }
        var created: [PromptAttachment] = []
        do {
            for input in inputs {
                switch input {
                case .localFile(let url, let mimeType, let byteCount, let displayName):
                    created.append(
                        PromptAttachment(
                            fileURL: url,
                            mimeType: mimeType,
                            displayName: displayName,
                            byteCount: byteCount,
                            isTemporary: false
                        )
                    )
                case .inline(let data, let mimeType, let byteCount):
                    guard !data.isEmpty,
                          data.count <= DecodedMediaSupport.maxImageBytes,
                          data.count == byteCount else {
                        let detail = "Invalid inline image byte count"
                        throw DriverError(message: detail, kind: .imageInputInvalid(detail: detail))
                    }
                    let dirFD = try openSecureBaseDirFD(createMissing: true)
                    defer { close(dirFD) }
                    let ext = DecodedMediaSupport.fileExtension(for: mimeType)
                    let uuid8 = String(UUID().uuidString.prefix(8)).lowercased()
                    let sha16 = DecodedMediaSupport.sha256Hex16(data)
                    let filename = "input-\(uuid8)-\(sha16).\(ext)"
                    let identity = try writeSecureNewFile(data: data, dirFD: dirFD, filename: filename)
                    recordMaterializedIdentity(filename: filename, identity: identity)
                    let path = (baseDirectory as NSString).appendingPathComponent(filename)
                    created.append(
                        PromptAttachment(
                            fileURL: URL(fileURLWithPath: path),
                            mimeType: mimeType,
                            displayName: filename,
                            byteCount: data.count,
                            isTemporary: true
                        )
                    )
                }
            }
            return created
        } catch {
            cleanup(created)
            throw error
        }
    }

    func cleanup(_ attachments: [PromptAttachment]) {
        let normalizedBase = BridgeLogStore.normalizedPath(baseDirectory)
        guard let dirFD = try? openSecureBaseDirFD(createMissing: false) else {
            return
        }
        defer { close(dirFD) }
        let pattern = try? NSRegularExpression(pattern: "^input-[0-9a-f]{8}-[0-9a-f]{16}\\.(png|jpg|webp|gif)$")
        for attachment in attachments where attachment.isTemporary {
            let path = BridgeLogStore.normalizedPath(attachment.fileURL.path)
            let parent = BridgeLogStore.normalizedPath((path as NSString).deletingLastPathComponent)
            let name = (path as NSString).lastPathComponent
            guard parent == normalizedBase else { continue }
            guard let pattern else { continue }
            let range = NSRange(name.startIndex..<name.endIndex, in: name)
            guard pattern.firstMatch(in: name, range: range) != nil else { continue }
            guard let expectedIdentity = materializedIdentity(for: name) else { continue }
            defer { forgetMaterializedIdentity(name) }
            guard verifyNamedTempFile(dirFD: dirFD, name: name, expectedIdentity: expectedIdentity) else {
                continue
            }
            _ = SecureFileSupport.unlinkSingleLinkRegularFile(
                dirFD: dirFD, name: name, expectedIdentity: expectedIdentity
            )
        }
    }

    func sweepStaleTempFiles(olderThan: TimeInterval = 3600) {
        guard let dirFD = try? openSecureBaseDirFD(createMissing: false) else {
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
        let pattern = try? NSRegularExpression(pattern: "^input-[0-9a-f]{8}-[0-9a-f]{16}\\.(png|jpg|webp|gif)$")
        let cutoff = Date().addingTimeInterval(-olderThan).timeIntervalSince1970
        while let entry = readdir(dir) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { cstr in
                    String(cString: cstr)
                }
            }
            guard let pattern else { continue }
            let range = NSRange(name.startIndex..<name.endIndex, in: name)
            guard pattern.firstMatch(in: name, range: range) != nil else { continue }
            var st = stat()
            guard fstatat(dirFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG,
                  st.st_uid == geteuid(),
                  st.st_nlink == 1 else { continue }
            let mtime = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
            if mtime < cutoff {
                let identity = (st.st_dev, st.st_ino)
                guard verifyNamedTempFile(dirFD: dirFD, name: name, expectedIdentity: identity) else {
                    continue
                }
                _ = SecureFileSupport.unlinkSingleLinkRegularFile(
                    dirFD: dirFD, name: name, expectedIdentity: identity
                )
            }
        }
    }

    static func unhandledPromptPlaceholder(for blocks: [UnhandledPromptBlock]) -> String {
        guard !blocks.isEmpty else { return "" }
        var seen: Set<String> = []
        var types: [String] = []
        for block in blocks {
            let safe = PromptBlockSanitizer.sanitizeBlockType(block.type)
            if seen.insert(safe).inserted {
                types.append(safe)
            }
        }
        let joined = types.joined(separator: ", ")
        return "[Note: client sent currently unsupported content blocks (type: \(joined)); not passed to Gemini]"
    }

    private func recordMaterializedIdentity(filename: String, identity: (dev: dev_t, ino: ino_t)) {
        identityLock.lock()
        materializedIdentities[filename] = identity
        identityLock.unlock()
    }

    private func materializedIdentity(for filename: String) -> (dev: dev_t, ino: ino_t)? {
        identityLock.lock()
        defer { identityLock.unlock() }
        return materializedIdentities[filename]
    }

    private func forgetMaterializedIdentity(_ filename: String) {
        identityLock.lock()
        materializedIdentities.removeValue(forKey: filename)
        identityLock.unlock()
    }

    private func sha256PrefixFromFilename(_ name: String) -> String? {
        guard let pattern = try? NSRegularExpression(pattern: "^input-[0-9a-f]{8}-([0-9a-f]{16})\\.(png|jpg|webp|gif)$") else {
            return nil
        }
        let nsRange = NSRange(name.startIndex..<name.endIndex, in: name)
        guard let match = pattern.firstMatch(in: name, range: nsRange), match.numberOfRanges >= 2,
              let hashRange = Range(match.range(at: 1), in: name) else { return nil }
        return String(name[hashRange])
    }

    private func verifyNamedTempFile(
        dirFD: Int32,
        name: String,
        expectedIdentity: (dev: dev_t, ino: ino_t)
    ) -> Bool {
        guard let expectedHash = sha256PrefixFromFilename(name) else { return false }
        guard let read = SecureFileSupport.readBoundedRegularFile(
            dirFD: dirFD,
            name: name,
            maxBytes: DecodedMediaSupport.maxImageBytes,
            requireSingleLink: true
        ) else { return false }
        let data = read.data
        let identity = read.identity
        if identity != expectedIdentity { return false }
        return DecodedMediaSupport.sha256Hex16(data) == expectedHash
    }

    private func openSecureBaseDirFD(createMissing: Bool) throws -> Int32 {
        guard let fd = BridgeLogStore.openSecureDirectoryFD(
            baseDirectory,
            enforceLeafMode0700: false,
            createMissing: createMissing
        ) else {
            let detail = "Unable to open temporary image directory"
            throw DriverError(message: detail, kind: .imageInputInvalid(detail: detail))
        }
        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == geteuid() else {
            close(fd)
            let detail = "Temporary image directory validation failed"
            throw DriverError(message: detail, kind: .imageInputInvalid(detail: detail))
        }
        return fd
    }

    private func writeSecureNewFile(
        data: Data,
        dirFD: Int32,
        filename: String
    ) throws -> (dev: dev_t, ino: ino_t) {
        let fd = openat(dirFD, filename, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            let detail = "Unable to create temporary image file"
            throw DriverError(message: detail, kind: .imageInputInvalid(detail: detail))
        }
        var closed = false
        defer {
            if !closed { close(fd) }
        }
        var createdIdentity: (dev: dev_t, ino: ino_t)?
        var st = stat()
        if fstat(fd, &st) == 0 {
            createdIdentity = (st.st_dev, st.st_ino)
        }
        guard fchmod(fd, 0o600) == 0,
              BridgeLogStore.writeAll(fd: fd, data: data),
              fsync(fd) == 0 else {
            if let createdIdentity {
                var onDisk = stat()
                if fstatat(dirFD, filename, &onDisk, AT_SYMLINK_NOFOLLOW) == 0,
                   onDisk.st_dev == createdIdentity.dev,
                   onDisk.st_ino == createdIdentity.ino {
                    _ = unlinkat(dirFD, filename, 0)
                }
            }
            let detail = "Failed to write temporary image file"
            throw DriverError(message: detail, kind: .imageInputInvalid(detail: detail))
        }
        if createdIdentity == nil {
            var afterWrite = stat()
            guard fstat(fd, &afterWrite) == 0 else {
                let detail = "Failed to stat temporary image file"
                throw DriverError(message: detail, kind: .imageInputInvalid(detail: detail))
            }
            createdIdentity = (afterWrite.st_dev, afterWrite.st_ino)
        }
        close(fd)
        closed = true
        guard let createdIdentity else {
            let detail = "Failed to record temporary image identity"
            throw DriverError(message: detail, kind: .imageInputInvalid(detail: detail))
        }
        return createdIdentity
    }
}