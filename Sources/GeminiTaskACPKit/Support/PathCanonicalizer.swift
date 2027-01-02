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
        let resolved = resolveByExistingPrefix(text)
        if case .resolved(let path) = resolved, let physical = realpath(path, nil) {
            defer { free(physical) }
            return .resolved(String(cString: physical))
        }
        return resolved
    }

    /// Resolves step-by-step without lexically collapsing `..` across symlinks or missing segments.
    private static func resolveByExistingPrefix(_ text: String) -> Result {
        let (isAbsolute, components) = rawComponents(text)
        guard !components.isEmpty else {
            return .resolved(isAbsolute ? "/" : FileManager.default.currentDirectoryPath)
        }

        var base = isAbsolute ? "/" : (canonicalCWD() ?? FileManager.default.currentDirectoryPath)
        var index = 0
        var crossedSymlink = false

        while index < components.count {
            let component = components[index]
            if component == "." {
                index += 1
                continue
            }
            if component == ".." {
                if crossedSymlink { return .ambiguous }
                if isAbsolutePathRoot(base) {
                    index += 1
                    continue
                }
                guard let parent = parentDirectory(base) else { return .ambiguous }
                base = parent
                crossedSymlink = false
                index += 1
                continue
            }

            let candidate = (base as NSString).appendingPathComponent(component)
            if !FileManager.default.fileExists(atPath: candidate) {
                break
            }
            var st = stat()
            if lstat(candidate, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
                crossedSymlink = true
            }
            if let resolved = realpath(candidate, nil) {
                base = String(cString: resolved)
                free(resolved)
            } else {
                base = candidate
            }
            index += 1
        }

        guard index < components.count else {
            return .resolved(base)
        }

        return appendRemainingTail(
            base: base,
            components: Array(components[index...]),
            crossedSymlink: crossedSymlink
        )
    }

    private static func appendRemainingTail(
        base: String,
        components: [String],
        crossedSymlink: Bool
    ) -> Result {
        var current = base
        var crossed = crossedSymlink
        var missingSeen = false

        for component in components {
            if component == "." { continue }
            if component == ".." {
                if crossed || missingSeen { return .ambiguous }
                guard let parent = parentDirectory(current) else { return .ambiguous }
                current = parent
                crossed = false
                continue
            }
            let next = (current as NSString).appendingPathComponent(component)
            if !FileManager.default.fileExists(atPath: next) {
                current = next
                missingSeen = true
                crossed = false
                continue
            }
            var st = stat()
            if lstat(next, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
                crossed = true
            } else {
                crossed = false
            }
            if let resolved = realpath(next, nil) {
                current = String(cString: resolved)
                free(resolved)
            } else {
                current = next
            }
        }
        return .resolved(current)
    }

    private static func rawComponents(_ path: String) -> (absolute: Bool, components: [String]) {
        var absolute = path
        let relative = !absolute.hasPrefix("/")
        if relative {
            absolute = (FileManager.default.currentDirectoryPath as NSString).appendingPathComponent(absolute)
        }
        var components: [String] = []
        for part in absolute.split(separator: "/", omittingEmptySubsequences: true) {
            components.append(String(part))
        }
        return (!relative || absolute.hasPrefix("/"), components)
    }

    private static func canonicalCWD() -> String? {
        guard let resolved = realpath(FileManager.default.currentDirectoryPath, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func parentDirectory(_ path: String) -> String? {
        if isAbsolutePathRoot(path) { return path }
        let parent = (path as NSString).deletingLastPathComponent
        if parent.isEmpty || parent == "." {
            return "/"
        }
        return parent
    }

    private static func isAbsolutePathRoot(_ path: String) -> Bool {
        path == "/"
    }
}