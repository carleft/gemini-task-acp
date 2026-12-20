import Darwin
import Foundation

/// Writes canvas / document artifacts to a local directory for T3 `file://` rendering.
enum DocumentArtifactStore {
    static let defaultDirectory: String = {
        (NSHomeDirectory() as NSString).appendingPathComponent(".config/gemini-task-acp/artifacts")
    }()

    /// Test override. When set, presenter writes here instead of the default artifacts directory.
    static var directoryOverride: String?

    static func resolvedDirectory(_ override: String? = nil) -> String {
        if let override, !override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return override
        }
        if let directoryOverride, !directoryOverride.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return directoryOverride
        }
        return defaultDirectory
    }

    static let allowedExtensions: Set<String> = [
        "html", "svg", "txt", "md", "json", "csv", "xml", "css",
        "js", "mjs", "ts", "tsx", "jsx", "py", "sh", "sql",
        "yaml", "yml", "toml", "mmd", "swift", "go", "rs",
        "java", "kt", "c", "cpp", "h", "rb", "php",
    ]

    private static let extensionAliases: [String: String] = [
        "htm": "html",
        "markdown": "md",
        "mermaid": "mmd",
        "python": "py",
        "python3": "py",
        "javascript": "js",
        "typescript": "ts",
        "bash": "sh",
        "zsh": "sh",
        "shell": "sh",
        "svg+xml": "svg",
        "image/svg+xml": "svg",
        "text/html": "html",
        "text/markdown": "md",
        "text/plain": "txt",
        "application/json": "json",
    ]

    private static let managedFilenameRegex: NSRegularExpression? = {
        let exts = allowedExtensions.sorted().joined(separator: "|")
        return try? NSRegularExpression(pattern: "^[0-9a-f]{16}\\.(\(exts))$")
    }()

    /// Atomically writes `content` as `<sha256-16>.<ext>` with `0600` permissions.
    /// Returns an absolute filesystem path, or `nil` on failure.
    static func save(
        content: String,
        isHTML: Bool,
        fileExtension explicitExtension: String? = nil,
        directory: String? = nil
    ) -> String? {
        let data = Data(content.utf8)
        guard !data.isEmpty, data.count <= DecodedMediaSupport.maxArtifactBytes else { return nil }
        let dir = resolvedDirectory(directory)
        var dirStat = stat()
        if lstat(dir, &dirStat) == 0 {
            if (dirStat.st_mode & S_IFMT) != S_IFDIR {
                return nil
            }
        } else {
            let fm = FileManager.default
            do {
                try fm.createDirectory(
                    atPath: dir,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch {
                return nil
            }
        }
        _ = chmod(dir, 0o700)

        let ext = fileExtension(content: content, isHTML: isHTML, hint: explicitExtension)
        let name = DecodedMediaSupport.sha256Hex16(data) + "." + ext
        let path = (dir as NSString).appendingPathComponent(name)
        if isRegularFile(path) {
            _ = chmod(path, 0o600)
            prune(in: dir)
            return path
        }
        let temp = path + ".tmp-" + UUID().uuidString
        let flags = O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW
        let fd = open(temp, flags, 0o600)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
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
            unlink(temp)
            return nil
        }
        guard fsync(fd) == 0 else {
            unlink(temp)
            return nil
        }
        guard rename(temp, path) == 0 else {
            unlink(temp)
            return nil
        }
        _ = chmod(path, 0o600)
        prune(in: dir)
        return path
    }

    static func prune(in directory: String, keep: Int = DecodedMediaSupport.maxArtifactFiles) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory) else { return }
        let pattern = managedFilenameRegex
        let files = names.filter { name in
            guard !name.hasPrefix("."), !name.contains(".tmp-") else { return false }
            guard let pattern else { return false }
            let range = NSRange(name.startIndex..<name.endIndex, in: name)
            return pattern.firstMatch(in: name, range: range) != nil
        }
        guard files.count > keep else { return }
        let ranked = files.compactMap { name -> (String, Date)? in
            let path = (directory as NSString).appendingPathComponent(name)
            guard isRegularFile(path) else { return nil }
            let attrs = try? fm.attributesOfItem(atPath: path)
            let date = (attrs?[.modificationDate] as? Date) ?? .distantPast
            return (path, date)
        }.sorted { $0.1 < $1.1 }
        let extra = ranked.count - keep
        guard extra > 0 else { return }
        for item in ranked.prefix(extra) {
            try? fm.removeItem(atPath: item.0)
        }
    }

    static func fileURL(for path: String) -> String {
        URL(fileURLWithPath: path).absoluteString
    }

    /// Strictly validates an extension/language hint against `allowedExtensions`.
    /// Rejects path separators, traversal sequences, whitespace, control characters, and unknown tokens.
    static func sanitizedExtension(for raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.contains("..") { return nil }
        var token = trimmed.lowercased()
        while token.hasPrefix(".") {
            token.removeFirst()
        }
        if let mapped = extensionAliases[token] {
            return allowedExtensions.contains(mapped) ? mapped : nil
        }
        for scalar in trimmed.unicodeScalars {
            if scalar == "/" || scalar == "\\"
                || scalar.value < 0x20 || scalar.value == 0x7F
                || CharacterSet.whitespacesAndNewlines.contains(scalar) {
                return nil
            }
        }
        guard !token.isEmpty,
              token.unicodeScalars.allSatisfy({
                  ($0.value >= 0x61 && $0.value <= 0x7A) || ($0.value >= 0x30 && $0.value <= 0x39)
              }) else {
            return nil
        }
        return allowedExtensions.contains(token) ? token : nil
    }

    static func fileExtension(content: String, isHTML: Bool, hint: String? = nil) -> String {
        if isHTML { return "html" }
        if DecodedMediaSupport.looksLikeSVG(content) {
            return "svg"
        }
        if let safeHint = sanitizedExtension(for: hint) {
            return safeHint
        }
        if DecodedMediaSupport.looksLikeHTML(content) {
            return "html"
        }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("\n#") || trimmed.hasPrefix("#") || trimmed.contains("```") {
            return "md"
        }
        return "txt"
    }

    private static func isRegularFile(_ path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        let mode = st.st_mode & S_IFMT
        return mode == S_IFREG
    }
}
