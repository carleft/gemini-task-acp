import Darwin
import Foundation

enum PathCanonicalizer {
    enum Result: Equatable {
        case resolved(String)
        case ambiguous
    }

    static func canonical(_ raw: String) -> String {
        switch canonicalResult(raw) {
        case .resolved(let path):
            return path
        case .ambiguous:
            return raw
        }
    }

    static func canonicalResult(_ raw: String) -> Result {
        var text = raw
        while text.first?.isWhitespace == true {
            text.removeFirst()
        }
        while text.last == "\n" || text.last == "\r" {
            text.removeLast()
        }
        if text == "~" {
            text = NSHomeDirectory()
        } else if text.hasPrefix("~/") {
            text = NSHomeDirectory() + String(text.dropFirst(1))
        }
        if containsAmbiguousDotDot(in: text) {
            return .ambiguous
        }
        if let resolved = realpath(text, nil) {
            defer { free(resolved) }
            return .resolved(String(cString: resolved))
        }
        // Resolve the longest existing ancestor without lexically collapsing `..` across missing segments.
        let components = splitPath(text)
        guard !components.isEmpty else { return .resolved(text) }
        var prefixCount = components.count
        while prefixCount > 0 {
            let prefix = joinPath(components.prefix(prefixCount))
            if prefix.isEmpty { break }
            if FileManager.default.fileExists(atPath: prefix) {
                var base = prefix
                if let resolved = realpath(base, nil) {
                    base = String(cString: resolved)
                    free(resolved)
                }
                if prefixCount < components.count {
                    for component in components[prefixCount...] {
                        base = (base as NSString).appendingPathComponent(component)
                    }
                }
                return .resolved(base)
            }
            prefixCount -= 1
        }
        return .resolved(text)
    }

    private static func splitPath(_ path: String) -> [String] {
        var absolute = path
        if !absolute.hasPrefix("/") {
            absolute = (FileManager.default.currentDirectoryPath as NSString).appendingPathComponent(absolute)
        }
        var components: [String] = []
        for part in absolute.split(separator: "/", omittingEmptySubsequences: false) {
            if part == "." { continue }
            if part == ".." {
                if components.isEmpty {
                    components.append("..")
                } else if components.last == ".." {
                    components.append("..")
                } else {
                    components.removeLast()
                }
            } else {
                components.append(String(part))
            }
        }
        if absolute.hasPrefix("/") {
            return ["/"] + components
        }
        return components
    }

    private static func joinPath<S: Sequence>(_ parts: S) -> String where S.Element == String {
        var items = Array(parts)
        if items.first == "/" {
            items.removeFirst()
            return "/" + items.joined(separator: "/")
        }
        return items.joined(separator: "/")
    }

    private static func containsAmbiguousDotDot(in path: String) -> Bool {
        guard path.contains("..") else { return false }
        var absolute = path
        if !absolute.hasPrefix("/") {
            absolute = (FileManager.default.currentDirectoryPath as NSString).appendingPathComponent(absolute)
        }
        var components = absolute.split(separator: "/").map(String.init)
        if absolute.hasPrefix("/") {
            components.insert("/", at: 0)
        }
        for index in components.indices where components[index] == ".." {
            if index == 0 || components[index - 1] == "/" || components[index - 1] == ".." { continue }
            let parentPath = joinPath(components.prefix(index))
            var st = stat()
            if lstat(parentPath, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
                return true
            }
        }
        return false
    }
}