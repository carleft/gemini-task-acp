import Darwin
import Foundation

/// Writes generated image bytes to a local media directory for T3 `file://` rendering.
enum GeneratedImageMediaStore {
    static let defaultDirectory: String = {
        (NSHomeDirectory() as NSString).appendingPathComponent(".config/gemini-task-acp/media")
    }()

    /// Test override. When set, T3 presenter writes here instead of the default media directory.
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

    /// Atomically writes `data` as `<sha256-16>.<ext>` with `0600` permissions.
    /// Returns an absolute filesystem path, or `nil` on failure.
    static func save(
        data: Data,
        mimeType: String?,
        directory: String? = nil
    ) -> String? {
        guard !data.isEmpty, data.count <= DecodedMediaSupport.maxImageBytes else { return nil }
        let dir = resolvedDirectory(directory)
        var dirStat = stat()
        if lstat(dir, &dirStat) == 0 {
            if (dirStat.st_mode & S_IFMT) != S_IFDIR || (dirStat.st_mode & S_IFLNK) != 0 {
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

        let ext = DecodedMediaSupport.fileExtension(for: mimeType ?? DecodedMediaSupport.sniffMIME(data))
        let name = DecodedMediaSupport.sha256Hex16(data) + "." + ext
        let path = (dir as NSString).appendingPathComponent(name)
        if isRegularFile(path) {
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
                if n <= 0 { return false }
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

    static func prune(in directory: String, keep: Int = DecodedMediaSupport.maxMediaFiles) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory) else { return }
        let pattern = try? NSRegularExpression(pattern: "^[0-9a-f]{16}\\.(png|jpg|webp|gif)$")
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

    private static func isRegularFile(_ path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        let mode = st.st_mode & S_IFMT
        return mode == S_IFREG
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
        var output = ""
        for scalar in raw.unicodeScalars {
            switch scalar {
            case "(":
                output += "%28"
            case ")":
                output += "%29"
            case " ":
                output += "%20"
            case "\t":
                output += "%09"
            case "\n":
                output += "%0A"
            case "<":
                output += "%3C"
            case ">":
                output += "%3E"
            case "\"":
                output += "%22"
            default:
                output.unicodeScalars.append(scalar)
            }
        }
        return output
    }
}