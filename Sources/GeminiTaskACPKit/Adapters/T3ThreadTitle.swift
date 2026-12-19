import Foundation
import SQLite3

/// How a finished turn chooses the Gemini sidebar title.
/// A T3 thread title wins. A placeholder is retried. The first user request is only a fallback.
enum TitleSync {
    static let threadEnvironmentKey = "T3CODE_THREAD_ID"
    static let databaseEnvironmentKey = "GEMINI_TASK_ACP_T3_STATE_DB"
    static let homeEnvironmentKey = "T3CODE_HOME"
    static let placeholderRetryDelay: TimeInterval = 2
    static let maxPlaceholderRechecks = 2

    enum Read: Equatable {
        case unavailable
        case placeholder
        /// `SQLITE_BUSY` or `SQLITE_LOCKED`. Retried like a placeholder, then the prompt fallback.
        case busy
        case title(String)
    }

    enum Step: Equatable {
        case skip(String)
        case rename(String, source: String)
        case recheck
    }

    static func databasePath(environment: [String: String], homeDirectory: String) -> String {
        if let override = RuntimeConfig.cleaned(environment[databaseEnvironmentKey]) {
            return override
        }
        let root = RuntimeConfig.cleaned(environment[homeEnvironmentKey])
            ?? (homeDirectory as NSString).appendingPathComponent(".t3")
        return (root as NSString).appendingPathComponent("userdata/statev2.sqlite")
    }

    /// `params` is a `session/new` payload. The process environment is the channel T3 actually fills.
    static func threadID(environment: [String: String], params: [String: Any]?) -> String {
        if let params {
            if let direct = RuntimeConfig.cleaned(string(params["threadId"])) { return direct }
            if let meta = dictionary(params["_meta"]) {
                if let nested = RuntimeConfig.cleaned(string(meta["threadId"])) { return nested }
                if let nested = RuntimeConfig.cleaned(string(meta[threadEnvironmentKey])) { return nested }
            }
            if let nested = mcpThreadID(params["mcpServers"]) { return nested }
        }
        return RuntimeConfig.cleaned(environment[threadEnvironmentKey]) ?? ""
    }

    static func isPlaceholder(_ raw: String) -> Bool {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if key.isEmpty || placeholders.contains(key) { return true }
        // Numbered defaults only. `Debug thread 2` is a title the user chose.
        return key.range(
            of: #"^(new|untitled|deleted)\s+thread\s+\d+$"#,
            options: .regularExpression
        ) != nil
    }

    /// Text inside `<user_request>`, otherwise the prompt itself. Whitespace is collapsed.
    static func userRequestBody(_ prompt: String, limit: Int = 24) -> String {
        let source = taggedSection(prompt, tag: "user_request") ?? prompt
        return TitlePrefix.promptSnippet(source, limit: limit)
    }

    static func step(
        prefix: TitlePrefix.Choice,
        pushed: String?,
        read: Read,
        prompt: String,
        lastSyncedTitle: String,
        rechecksLeft: Int
    ) -> Step {
        guard case .text(let mark) = prefix else { return .skip("disabled") }
        if pushed != nil {
            guard let body = usable(pushed) else { return .skip("placeholder") }
            return renameOrSkip(prefix: mark, body: body, lastSyncedTitle: lastSyncedTitle, source: "protocol")
        }
        switch read {
        case .title(let body):
            return renameOrSkip(prefix: mark, body: body, lastSyncedTitle: lastSyncedTitle, source: "t3")
        case .placeholder, .busy:
            if rechecksLeft > 0 { return .recheck }
            if !lastSyncedTitle.isEmpty {
                return .skip(read == .busy ? "busy" : "placeholder")
            }
            return fallback(prefix: mark, prompt: prompt, lastSyncedTitle: lastSyncedTitle)
        case .unavailable:
            if !lastSyncedTitle.isEmpty { return .skip("kept") }
            return fallback(prefix: mark, prompt: prompt, lastSyncedTitle: lastSyncedTitle)
        }
    }

    private static let placeholders: Set<String> = [
        "new thread",
        "untitled",
        "untitled thread",
        "deleted thread",
        "新线程",
        "新对话",
    ]

    private static func fallback(prefix: String, prompt: String, lastSyncedTitle: String) -> Step {
        renameOrSkip(
            prefix: prefix,
            body: userRequestBody(prompt),
            lastSyncedTitle: lastSyncedTitle,
            source: "prompt"
        )
    }

    private static func renameOrSkip(
        prefix: String,
        body: String,
        lastSyncedTitle: String,
        source: String
    ) -> Step {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .skip("empty") }
        let desired = carriesPrefix(trimmed, prefix: prefix) ? trimmed : prefix + trimmed
        if desired == lastSyncedTitle { return .skip("unchanged") }
        return .rename(desired, source: source)
    }

    /// True when `body` already starts with `prefix`, ignoring a trailing space and letter case.
    private static func carriesPrefix(_ body: String, prefix: String) -> Bool {
        if !prefix.isEmpty, body.hasPrefix(prefix) { return true }
        let mark = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        if mark.isEmpty { return false }
        return body.range(of: mark, options: [.anchored, .caseInsensitive]) != nil
    }

    private static func usable(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || isPlaceholder(trimmed) { return nil }
        return trimmed
    }

    private static func taggedSection(_ prompt: String, tag: String) -> String? {
        let pattern = "<\(tag)\\b[^>]*>\\s*([\\s\\S]*?)\\s*</\(tag)>"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(prompt.startIndex..., in: prompt)
        guard let match = regex.firstMatch(in: prompt, options: [], range: range),
              match.numberOfRanges > 1,
              let inner = Range(match.range(at: 1), in: prompt) else {
            return nil
        }
        return String(prompt[inner])
    }

    private static func mcpThreadID(_ value: Any?) -> String? {
        for server in array(value) ?? [] {
            guard let fields = dictionary(server) else { continue }
            if let direct = RuntimeConfig.cleaned(string(fields["threadId"])) { return direct }
            if let env = dictionary(fields["env"]),
               let direct = RuntimeConfig.cleaned(string(env[threadEnvironmentKey])) {
                return direct
            }
            for entry in array(fields["env"]) ?? [] {
                guard let item = dictionary(entry) else { continue }
                let name = string(item["name"]) ?? ""
                guard name.caseInsensitiveCompare(threadEnvironmentKey) == .orderedSame else { continue }
                if let direct = RuntimeConfig.cleaned(string(item["value"])) { return direct }
            }
        }
        return nil
    }

    private static func string(_ value: Any?) -> String? {
        if let text = value as? String { return text }
        if let text = value as? NSString { return text as String }
        return nil
    }

    private static func dictionary(_ value: Any?) -> [String: Any]? {
        if let object = value as? [String: Any] { return object }
        guard let object = value as? NSDictionary else { return nil }
        var result: [String: Any] = [:]
        for (key, item) in object {
            guard let key = key as? String else { continue }
            result[key] = item
        }
        return result
    }

    private static func array(_ value: Any?) -> [Any]? {
        if let items = value as? [Any] { return items }
        if let items = value as? NSArray { return Array(items) }
        return nil
    }
}

/// Read-only view of T3's `userdata/statev2.sqlite`.
/// Opens with `?mode=ro`, `PRAGMA busy_timeout = 1000`, and `PRAGMA query_only = ON`.
/// A locked database is `.busy` so the caller can retry. A missing file stays `.unavailable`.
/// Never writes `~/.t3`.
enum T3ThreadTitleStore {
    private enum ReadFailure: Error {
        case busy
    }

    static func read(threadID: String, databasePath: String) -> TitleSync.Read {
        let id = threadID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, FileManager.default.fileExists(atPath: databasePath) else {
            return .unavailable
        }
        do {
            let reader = try Reader(path: databasePath)
            guard let title = try reader.title(threadID: id) else { return .unavailable }
            if TitleSync.isPlaceholder(title) { return .placeholder }
            return .title(title)
        } catch ReadFailure.busy {
            return .busy
        } catch {
            return .unavailable
        }
    }

    static func rejectsWrites(databasePath: String) -> Bool {
        guard let reader = try? Reader(path: databasePath) else { return false }
        return reader.rejectsWrites()
    }

    static func uri(for path: String) -> String {
        ReadOnlySQLite.uri(for: path)
    }

    private final class Reader {
        private let sqlite: ReadOnlySQLite

        init(path: String) throws {
            do {
                sqlite = try ReadOnlySQLite(path: path)
            } catch let failure as SQLiteFailure where failure.isTransient {
                throw ReadFailure.busy
            }
        }

        func title(threadID: String) throws -> String? {
            let sql = """
            SELECT title FROM orchestration_v2_projection_threads WHERE thread_id = ?1 LIMIT 1
            """
            do {
                let statement = try sqlite.prepare(sql)
                defer { sqlite3_finalize(statement) }
                sqlite.bind(threadID, to: statement, at: 1)
                let step = sqlite3_step(statement)
                if step == SQLITE_DONE { return nil }
                guard step == SQLITE_ROW else {
                    if ReadOnlySQLite.isTransient(step) { throw ReadFailure.busy }
                    throw SQLiteFailure(code: step, message: sqlite.errorMessage)
                }
                return sqlite.columnText(statement, 0).trimmingCharacters(in: .whitespacesAndNewlines)
            } catch let failure as SQLiteFailure where failure.isTransient {
                throw ReadFailure.busy
            }
        }

        func rejectsWrites() -> Bool {
            do {
                try sqlite.exec("CREATE TABLE t3_write_probe (id INTEGER);")
                return false
            } catch {
                return true
            }
        }
    }
}

/// Read-only, debounced file-system watcher on T3's `statev2.sqlite` (and `-wal`).
/// Never writes to `~/.t3`. Coalesces rapid SQLite commits into one callback.
final class T3TitleFileWatcher {
    private let watcher: SQLiteFileWatcher

    init(debounceDelay: TimeInterval = 0.15) {
        watcher = SQLiteFileWatcher(label: "gemini-task-acp.t3-title-watcher", debounceDelay: debounceDelay)
    }

    func watch(databasePath: String, onChange: @escaping () -> Void) {
        watcher.watch(databasePath: databasePath, onChange: onChange)
    }

    func stop() {
        watcher.stop()
    }
}
