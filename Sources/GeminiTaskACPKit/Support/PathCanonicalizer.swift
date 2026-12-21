import Darwin
import Foundation

enum PathCanonicalizer {
    static func canonical(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text == "~" {
            text = NSHomeDirectory()
        } else if text.hasPrefix("~/") {
            text = NSHomeDirectory() + String(text.dropFirst(1))
        }
        if let resolved = realpath(text, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        // Resolve the longest existing ancestor so a not-yet-created child under a
        // symlinked prefix (for example `/var` -> `/private/var`) matches its parent.
        var cursor = URL(fileURLWithPath: text).standardizedFileURL
        var missing: [String] = []
        while !FileManager.default.fileExists(atPath: cursor.path) {
            let parent = cursor.deletingLastPathComponent()
            if parent.path == cursor.path { break }
            missing.append(cursor.lastPathComponent)
            cursor = parent
        }
        var base = cursor.path
        if let resolved = realpath(base, nil) {
            base = String(cString: resolved)
            free(resolved)
        }
        for component in missing.reversed() {
            base = (base as NSString).appendingPathComponent(component)
        }
        return base
    }
}
