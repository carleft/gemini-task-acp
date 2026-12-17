import Foundation

enum FolderAuthResolver {
    static let bookmarkSuffix = "_connected_folders_bookmarks"

    static func plistPath(
        home: String = NSHomeDirectory(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        if let custom = RuntimeConfig.first(
            ["GEMINI_TASK_ACP_PLIST", "GEMDEX_PLIST", "GEMINI_APP_RUN_PLIST"],
            environment: environment
        ) {
            return canonical(custom.value)
        }
        return (home as NSString).appendingPathComponent("Library/Preferences/com.google.GeminiMacOS.plist")
    }

    static func connectedFolders(
        home: String = NSHomeDirectory(),
        environment: [String: String] = ProcessInfo.processInfo.environment,
        alias: String? = nil,
        plist path: String? = nil
    ) -> [String] {
        let file = path ?? plistPath(home: home, environment: environment)
        let customPlist = RuntimeConfig.first(
            ["GEMINI_TASK_ACP_PLIST", "GEMDEX_PLIST", "GEMINI_APP_RUN_PLIST"],
            environment: environment
        ) != nil
        guard let dict = NSDictionary(contentsOfFile: file) else { return [] }
        let resolvedAlias = alias ?? AccountResolver.resolveStore(home: home, environment: environment).alias
        var paths: Set<String> = []
        for bookmarks in bookmarkDicts(in: dict, alias: resolvedAlias) {
            for (_, data) in bookmarks {
                if let resolved = resolveBookmark(data) {
                    paths.insert(resolved)
                }
            }
        }
        if customPlist, let extras = dict["test_connected_folders"] as? [String] {
            for raw in extras {
                let folder = canonical(raw)
                if isAllowedRoot(folder) {
                    paths.insert(folder)
                }
            }
        }
        return paths.sorted()
    }

    /// Deepest authorized ancestor of `cwd`, including an exact match.
    static func bestMount(cwd: String, folders: [String]) -> String? {
        let target = canonical(cwd)
        var best: String?
        for raw in folders {
            let root = canonical(raw)
            guard isUnder(target: target, root: root) else { continue }
            if best == nil || root.count > best!.count {
                best = root
            }
        }
        return best
    }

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
        return URL(fileURLWithPath: text).standardizedFileURL.resolvingSymlinksInPath().path
    }

    static func isAllowedRoot(_ path: String) -> Bool {
        if path == "/" || path == "/Users" || path == "/Volumes" || path == "/tmp" || path == "/private/tmp" {
            return false
        }
        return path.hasPrefix("/")
    }

    static func isUnder(target: String, root: String) -> Bool {
        guard isAllowedRoot(root) else { return false }
        if target == root { return true }
        let prefix = root.hasSuffix("/") ? root : root + "/"
        return target.hasPrefix(prefix)
    }

    private static func bookmarkDicts(in dict: NSDictionary, alias: String?) -> [[String: Data]] {
        if let alias = cleaned(alias) {
            let key = alias + bookmarkSuffix
            if let bookmarks = dict[key] as? [String: Data] {
                return [bookmarks]
            }
            return []
        }
        var found: [[String: Data]] = []
        let keys = (dict.allKeys as? [String] ?? []).sorted()
        for key in keys {
            let isBookmarkKey = key == "connected_folders_bookmarks"
                || (key.count > bookmarkSuffix.count && key.hasSuffix(bookmarkSuffix))
            guard isBookmarkKey, let bookmarks = dict[key] as? [String: Data] else { continue }
            found.append(bookmarks)
        }
        return found
    }

    private static func resolveBookmark(_ data: Data) -> String? {
        var stale = false
        if let url = try? URL(
            resolvingBookmarkData: data,
            options: [.withoutUI, .withoutMounting],
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        ), !stale {
            let path = canonical(url.path)
            if isAllowedRoot(path) { return path }
        }
        if let values = URL.resourceValues(forKeys: [.pathKey], fromBookmarkData: data),
           let raw = values.path, !raw.isEmpty {
            let path = canonical(raw)
            if isAllowedRoot(path), FileManager.default.fileExists(atPath: path) {
                return path
            }
        }
        return nil
    }

    private static func cleaned(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
