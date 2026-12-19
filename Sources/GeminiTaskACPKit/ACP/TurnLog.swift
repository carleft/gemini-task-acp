import Foundation

/// Timestamped turn diagnostics in `last-turn.log` plus a per-turn archive under `turns/`.
/// `GEMINI_TASK_ACP_LOG` overrides the last-turn path. `GEMINI_TASK_ACP_LOG_DIR` overrides the directory.
/// Nothing here is written to stdout. Logging failures never throw into a turn.
final class TurnLog {
    let path: String
    let logDir: String
    private(set) var archivePath = ""
    private var previous = ""
    private var lineCount = 0
    private var turnStartedAt: Date?
    private let limit = 200
    private let archiveKeep = 30
    private let gate = NSLock()

    init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        directory: String? = nil
    ) {
        let overrideLog = RuntimeConfig.cleaned(environment["GEMINI_TASK_ACP_LOG"])
        let overrideDir = RuntimeConfig.cleaned(directory) ?? RuntimeConfig.cleaned(environment["GEMINI_TASK_ACP_LOG_DIR"])
        if let overrideDir {
            logDir = overrideDir
        } else if let overrideLog {
            logDir = (overrideLog as NSString).deletingLastPathComponent
        } else {
            logDir = (NSHomeDirectory() as NSString).appendingPathComponent(".config/gemini-task-acp")
        }
        if let overrideLog {
            path = overrideLog
        } else {
            path = (logDir as NSString).appendingPathComponent("last-turn.log")
        }
    }

    /// Starts a turn by replacing `last-turn.log` and opening a new archive file.
    /// Prompt text is never written; only `promptLen` is recorded.
    func begin(sessionId: String, chatUUID: String, prompt: String) {
        begin(
            sessionId: sessionId,
            chatUUID: chatUUID,
            prompt: prompt,
            turnId: String(UUID().uuidString.prefix(8)).lowercased(),
            replySource: RuntimeConfig.replySource().rawValue,
            tailHoldback: 24,
            dbSettle: RuntimeConfig.dbSettleInterval(),
            dbCompleteSettle: RuntimeConfig.dbCompleteSettleInterval(),
            dbThoughts: RuntimeConfig.dbThoughtsEnabled()
        )
    }

    func begin(
        sessionId: String,
        chatUUID: String,
        prompt: String,
        turnId: String,
        replySource: String,
        tailHoldback: Int,
        dbSettle: TimeInterval,
        dbCompleteSettle: TimeInterval,
        dbThoughts: Bool,
        startedAt: Date = Date()
    ) {
        gate.lock()
        defer { gate.unlock() }
        previous = ""
        turnStartedAt = startedAt
        let shortId = Self.shortTurnId(turnId)
        let stamp = Self.archiveStamp(turnStartedAt ?? Date())
        let turnsDir = (logDir as NSString).appendingPathComponent("turns")
        archivePath = (turnsDir as NSString).appendingPathComponent("\(stamp)-\(shortId).log")
        let thoughts = dbThoughts ? 1 : 0
        let line = "begin session/prompt turnId=\(shortId) sessionId=\(sessionId) chatUUID=\(chatUUID) promptLen=\(prompt.count) replySource=\(replySource) tailHoldback=\(tailHoldback) dbSettle=\(Self.seconds(dbSettle)) dbCompleteSettle=\(Self.seconds(dbCompleteSettle)) dbThoughts=\(thoughts)"
        write(line, truncate: true)
        pruneArchives(in: turnsDir)
    }

    func event(_ line: String) {
        event(line, dedupe: true)
    }

    /// Writes one diagnostic line. `dedupe` keeps identical consecutive payloads out of the file.
    func event(_ line: String, dedupe: Bool) {
        gate.lock()
        defer { gate.unlock() }
        let flat = Self.flat(line, 2000)
        if flat.isEmpty { return }
        if dedupe && flat == previous { return }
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
        let stamped = stamp(line)
        let payload = Data((stamped + "\n").utf8)
        writeFile(path: path, payload: payload, truncate: truncate, capLastTurn: true)
        if !archivePath.isEmpty {
            writeFile(path: archivePath, payload: payload, truncate: truncate, capLastTurn: false)
        }
    }

    private func writeFile(path: String, payload: Data, truncate: Bool, capLastTurn: Bool) {
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if truncate || !FileManager.default.fileExists(atPath: path) {
            try? payload.write(to: url, options: .atomic)
            if capLastTurn { lineCount = 1 }
            return
        }
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(payload)
            try? handle.synchronize()
            try? handle.close()
            if capLastTurn { lineCount += 1 }
        } else {
            try? payload.write(to: url, options: .atomic)
            if capLastTurn { lineCount = 1 }
            return
        }
        if capLastTurn && lineCount > limit {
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
        let keptLines: [String]
        if let first = lines.first, lines.count > 1 {
            keptLines = [first] + Array(lines.suffix(limit - 1))
        } else {
            keptLines = Array(lines.suffix(limit))
        }
        let kept = keptLines.joined(separator: "\n") + "\n"
        try? Data(kept.utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
        lineCount = keptLines.count
    }

    private func pruneArchives(in turnsDir: String) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: turnsDir) else { return }
        let logs = names.filter { $0.hasSuffix(".log") }.sorted()
        guard logs.count > archiveKeep else { return }
        for name in logs.prefix(logs.count - archiveKeep) {
            try? fm.removeItem(atPath: (turnsDir as NSString).appendingPathComponent(name))
        }
    }

    private func stamp(_ line: String) -> String {
        let now = Date()
        let started = turnStartedAt ?? now
        let elapsed = max(0, Int((now.timeIntervalSince(started) * 1000).rounded()))
        return "\(Self.isoTimestamp(now)) +\(String(format: "%05d", elapsed))ms \(line)"
    }

    private static func isoTimestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    private static func archiveStamp(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? TimeZone(identifier: "GMT")!
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second, .nanosecond], from: date)
        let ms = (parts.nanosecond ?? 0) / 1_000_000
        return String(
            format: "%04d%02d%02d-%02d%02d%02d-%03d",
            parts.year ?? 0,
            parts.month ?? 0,
            parts.day ?? 0,
            parts.hour ?? 0,
            parts.minute ?? 0,
            parts.second ?? 0,
            ms
        )
    }

    private static func shortTurnId(_ turnId: String) -> String {
        let trimmed = turnId.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return String(UUID().uuidString.prefix(8)).lowercased() }
        return String(trimmed.prefix(8)).lowercased()
    }

    private static func seconds(_ value: TimeInterval) -> String {
        if value == value.rounded() { return String(Int(value)) }
        return String(format: "%g", value)
    }

    private static func flat(_ text: String, _ limit: Int) -> String {
        let one = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        if one.count <= limit { return one }
        return String(one.prefix(limit))
    }
}
