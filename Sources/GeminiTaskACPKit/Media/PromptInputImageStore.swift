import Darwin
import Foundation

/// Securely materializes inline prompt images to `0600` temp files inside a `0700` directory
/// and passes local image `resource_link` files through untouched.
final class PromptInputImageStore {
    static let shared = PromptInputImageStore()

    static var defaultDirectory: String {
        defaultDirectory(environment: ProcessInfo.processInfo.environment)
    }

    static func defaultDirectory(environment: [String: String]) -> String {
        (RuntimeConfig.stateDirectory(environment: environment).path as NSString)
            .appendingPathComponent("tmp-input")
    }

    private let explicitBaseDirectory: String?

    var baseDirectory: String {
        explicitBaseDirectory ?? Self.defaultDirectory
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
                    try ensureSecureDirectory()
                    let ext = DecodedMediaSupport.fileExtension(for: mimeType)
                    let uuid8 = String(UUID().uuidString.prefix(8)).lowercased()
                    let sha16 = DecodedMediaSupport.sha256Hex16(data)
                    let filename = "input-\(uuid8)-\(sha16).\(ext)"
                    let path = (baseDirectory as NSString).appendingPathComponent(filename)
                    try writeSecureNewFile(data: data, path: path)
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
        let dirPrefix = baseDirectory.hasSuffix("/") ? baseDirectory : baseDirectory + "/"
        for attachment in attachments where attachment.isTemporary {
            let path = attachment.fileURL.path
            guard path.hasPrefix(dirPrefix) else { continue }
            var st = stat()
            guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { continue }
            _ = unlink(path)
        }
    }

    func sweepStaleTempFiles(olderThan: TimeInterval = 3600) {
        var dirStat = stat()
        guard lstat(baseDirectory, &dirStat) == 0,
              (dirStat.st_mode & S_IFMT) == S_IFDIR else {
            return
        }
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: baseDirectory) else { return }
        let pattern = try? NSRegularExpression(pattern: "^input-[0-9a-f]{8}-[0-9a-f]{16}\\.(png|jpg|webp|gif)$")
        let cutoff = Date().addingTimeInterval(-olderThan)
        for name in names {
            guard let pattern else { continue }
            let range = NSRange(name.startIndex..<name.endIndex, in: name)
            guard pattern.firstMatch(in: name, range: range) != nil else { continue }
            let path = (baseDirectory as NSString).appendingPathComponent(name)
            var st = stat()
            guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { continue }
            let attrs = try? fm.attributesOfItem(atPath: path)
            let mtime = (attrs?[.modificationDate] as? Date) ?? .distantPast
            if mtime < cutoff {
                _ = unlink(path)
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

    private func ensureSecureDirectory() throws {
        var st = stat()
        if lstat(baseDirectory, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFDIR else {
                let detail = "Temporary image directory is not safe (symlink rejected)"
                throw DriverError(message: detail, kind: .imageInputInvalid(detail: detail))
            }
        } else {
            do {
                try FileManager.default.createDirectory(
                    atPath: baseDirectory,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch {
                let detail = "Unable to create temporary image directory"
                throw DriverError(message: detail, kind: .imageInputInvalid(detail: detail))
            }
        }
        var after = stat()
        guard lstat(baseDirectory, &after) == 0,
              (after.st_mode & S_IFMT) == S_IFDIR else {
            let detail = "Temporary image directory validation failed"
            throw DriverError(message: detail, kind: .imageInputInvalid(detail: detail))
        }
        let dirFD = open(baseDirectory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard dirFD >= 0 else {
            let detail = "Unable to open temporary image directory"
            throw DriverError(message: detail, kind: .imageInputInvalid(detail: detail))
        }
        defer { close(dirFD) }
        _ = fchmod(dirFD, 0o700)
    }

    private func writeSecureNewFile(data: Data, path: String) throws {
        let flags = O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW
        let fd = open(path, flags, 0o600)
        guard fd >= 0 else {
            let detail = "Unable to create temporary image file"
            throw DriverError(message: detail, kind: .imageInputInvalid(detail: detail))
        }
        var closed = false
        defer {
            if !closed { close(fd) }
        }
        let wrote = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < data.count {
                let n = write(fd, base.advanced(by: offset), data.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                offset += n
            }
            return true
        }
        guard wrote else {
            unlink(path)
            let detail = "Failed to write temporary image file"
            throw DriverError(message: detail, kind: .imageInputInvalid(detail: detail))
        }
        guard fsync(fd) == 0 else {
            unlink(path)
            let detail = "Failed to sync temporary image file"
            throw DriverError(message: detail, kind: .imageInputInvalid(detail: detail))
        }
        close(fd)
        closed = true
        _ = chmod(path, 0o600)
    }
}
