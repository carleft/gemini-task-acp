import Foundation

/// One line per state change in `~/.config/gemini-task-acp/last-turn.log`.
/// `GEMINI_TASK_ACP_LOG` overrides the path. Nothing here is written to stdout.
/// `begin` and `event` share one lock, so a delayed title recheck can log beside the next turn.
final class TurnLog {
    let path: String
    private var previous = ""
    private var lineCount = 0
    private let limit = 200
    private let gate = NSLock()

    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        if let override = RuntimeConfig.cleaned(environment["GEMINI_TASK_ACP_LOG"]) {
            path = override
        } else {
            path = (NSHomeDirectory() as NSString).appendingPathComponent(".config/gemini-task-acp/last-turn.log")
        }
    }

    /// Starts a turn by replacing the file, then keeps at most 200 lines.
    func begin(sessionId: String, chatUUID: String, prompt: String) {
        gate.lock()
        defer { gate.unlock() }
        previous = ""
        let line = "session/prompt session=\(sessionId) chat=\(chatUUID) prompt=\(Self.flat(prompt, 180))"
        write(line, truncate: true)
    }

    func event(_ line: String) {
        gate.lock()
        defer { gate.unlock() }
        let flat = Self.flat(line, 500)
        if flat.isEmpty || flat == previous { return }
        previous = flat
        write(flat, truncate: false)
    }

    static func json(_ value: Any?) -> String {
        guard let value, JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return "null"
        }
        return text
    }

    private func write(_ line: String, truncate: Bool) {
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let payload = Data((line + "\n").utf8)
        if truncate || !FileManager.default.fileExists(atPath: path) {
            try? payload.write(to: url, options: .atomic)
            lineCount = 1
            return
        } else if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(payload)
            try? handle.close()
            lineCount += 1
        } else {
            try? payload.write(to: url, options: .atomic)
            lineCount = 1
            return
        }
        if lineCount > limit {
            trim()
        }
    }

    private func trim() {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return }
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        guard lines.count > limit else {
            lineCount = lines.count
            return
        }
        let kept = lines.suffix(limit).joined(separator: "\n") + "\n"
        try? Data(kept.utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
        lineCount = limit
    }

    private static func flat(_ text: String, _ limit: Int) -> String {
        let one = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        if one.count <= limit { return one }
        return String(one.prefix(limit))
    }
}
