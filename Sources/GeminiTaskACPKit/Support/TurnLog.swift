import Foundation

/// Timestamped turn diagnostics in `last-turn.log` plus a per-turn archive under `turns/`.
/// `GEMINI_TASK_ACP_LOG` overrides the last-turn path. `GEMINI_TASK_ACP_LOG_DIR` overrides the directory.
/// Nothing here is written to stdout. Logging failures never throw into a turn.
final class TurnLog {
    let path: String
    let logDir: String
    private(set) var archivePath = ""
    private var previous = ""
    private var turnStartedAt: Date?
    private var currentTurnId = "-"
    private var lastTurnLines: [String] = []
    private let limit = 200
    private let archiveKeep = 30
    private let gate = NSLock()
    private let isoFormatter: ISO8601DateFormatter
    private var batchDepth = 0
    private var pendingLastTurnRewrite = false
    private var pendingLastTurnAppends: [String] = []
    private var pendingArchiveTruncate = false
    private var pendingArchiveLines: [String] = []

    init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        directory: String? = nil
    ) {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        isoFormatter = formatter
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
    /// Prompt text is never written; only `rawPromptLen` and `promptLen` are recorded.
    func begin(sessionId: String, chatUUID: String, prompt: String) {
        begin(
            sessionId: sessionId,
            chatUUID: chatUUID,
            prompt: prompt,
            rawPromptLen: nil,
            promptMode: nil,
            turnId: String(UUID().uuidString.prefix(8)).lowercased(),
            replySource: "db",
            dbSettle: RuntimeConfig.dbSettleInterval(),
            dbCompleteSettle: RuntimeConfig.dbCompleteSettleInterval()
        )
    }

    func begin(
        sessionId: String,
        chatUUID: String,
        prompt: String,
        rawPromptLen: Int? = nil,
        promptMode: String? = nil,
        turnId: String,
        replySource: String,
        dbSettle: TimeInterval,
        dbCompleteSettle: TimeInterval,
        startedAt: Date = Date()
    ) {
        gate.lock()
        defer { gate.unlock() }
        if batchDepth > 0 {
            flushPendingLocked()
        }
        previous = ""
        lastTurnLines = []
        turnStartedAt = startedAt
        let shortId = Self.shortTurnId(turnId)
        currentTurnId = shortId
        let stamp = Self.archiveStamp(turnStartedAt ?? Date())
        let turnsDir = (logDir as NSString).appendingPathComponent("turns")
        archivePath = (turnsDir as NSString).appendingPathComponent("\(stamp)-\(shortId).log")
        let rawLen = rawPromptLen ?? prompt.count
        var fields = "session/prompt sessionId=\(sessionId) chatUUID=\(chatUUID) rawPromptLen=\(rawLen) promptLen=\(prompt.count)"
        if let mode = RuntimeConfig.cleaned(promptMode) {
            fields += " promptMode=\(mode)"
        }
        fields += " replySource=\(replySource) buffering=line dbSettle=\(Self.seconds(dbSettle)) dbCompleteSettle=\(Self.seconds(dbCompleteSettle))"
        let line = Self.layerLine(
            layer: "engine",
            turnId: shortId,
            obsSeq: 0,
            event: "begin",
            fields: fields
        )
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

    func layer(
        _ layer: String,
        turnId: String? = nil,
        obsSeq: Int,
        event: String,
        fields: String = "",
        dedupe: Bool = false
    ) {
        let id = turnId ?? currentTurnId
        self.event(Self.layerLine(layer: layer, turnId: id, obsSeq: obsSeq, event: event, fields: fields), dedupe: dedupe)
    }

    /// Coalesces disk flushes across a burst of log writes without changing line order or retention.
    func performBatch<T>(_ body: () throws -> T) rethrows -> T {
        gate.lock()
        batchDepth += 1
        gate.unlock()
        defer {
            gate.lock()
            batchDepth = max(0, batchDepth - 1)
            if batchDepth == 0 {
                flushPendingLocked()
            }
            gate.unlock()
        }
        return try body()
    }

    static func layerLine(layer: String, turnId: String, obsSeq: Int, event: String, fields: String) -> String {
        let id = turnId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "-" : turnId
        if fields.isEmpty {
            return "[\(layer)] turnId=\(id) obsSeq=\(obsSeq) \(event)"
        }
        return "[\(layer)] turnId=\(id) obsSeq=\(obsSeq) \(event) \(fields)"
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
        if batchDepth > 0 {
            if truncate {
                lastTurnLines = [stamped]
                pendingLastTurnRewrite = true
                pendingLastTurnAppends.removeAll(keepingCapacity: true)
                if !archivePath.isEmpty {
                    pendingArchiveTruncate = true
                    pendingArchiveLines = [stamped]
                }
            } else {
                lastTurnLines.append(stamped)
                if lastTurnLines.count > limit {
                    pendingLastTurnRewrite = true
                    pendingLastTurnAppends.removeAll(keepingCapacity: true)
                } else if !pendingLastTurnRewrite {
                    pendingLastTurnAppends.append(stamped)
                }
                if !archivePath.isEmpty {
                    pendingArchiveLines.append(stamped)
                }
            }
            return
        }
        lastTurnLines.append(stamped)
        if truncate {
            lastTurnLines = [stamped]
            rewriteLastTurn()
        } else if lastTurnLines.count > limit {
            lastTurnLines = Self.retain(lastTurnLines, limit: limit)
            rewriteLastTurn()
        } else {
            appendLastTurn(stamped)
        }
        if !archivePath.isEmpty {
            let payload = Data((stamped + "\n").utf8)
            writeFile(path: archivePath, payload: payload, truncate: truncate)
        }
    }

    private func flushPendingLocked() {
        if pendingLastTurnRewrite {
            if lastTurnLines.count > limit {
                lastTurnLines = Self.retain(lastTurnLines, limit: limit)
            }
            rewriteLastTurn()
        } else if !pendingLastTurnAppends.isEmpty {
            appendLastTurn(pendingLastTurnAppends.joined(separator: "\n"))
        }
        pendingLastTurnRewrite = false
        pendingLastTurnAppends.removeAll(keepingCapacity: false)

        if !archivePath.isEmpty, (pendingArchiveTruncate || !pendingArchiveLines.isEmpty) {
            let body = pendingArchiveLines.joined(separator: "\n") + (pendingArchiveLines.isEmpty ? "" : "\n")
            writeFile(path: archivePath, payload: Data(body.utf8), truncate: pendingArchiveTruncate)
        }
        pendingArchiveTruncate = false
        pendingArchiveLines.removeAll(keepingCapacity: false)
    }

    private func rewriteLastTurn() {
        let body = lastTurnLines.joined(separator: "\n") + (lastTurnLines.isEmpty ? "" : "\n")
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(body.utf8).write(to: url, options: .atomic)
    }

    private func appendLastTurn(_ stamped: String) {
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let payload = Data((stamped + "\n").utf8)
        if !FileManager.default.fileExists(atPath: path) {
            rewriteLastTurn()
            return
        }
        if needsLastTurnNewlineRepair() {
            rewriteLastTurn()
            return
        }
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(payload)
            try? handle.synchronize()
            try? handle.close()
        } else {
            rewriteLastTurn()
        }
    }

    private func needsLastTurnNewlineRepair() -> Bool {
        guard FileManager.default.fileExists(atPath: path) else { return false }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attrs[.size] as? Int, size > 0 else {
            return false
        }
        guard let handle = FileHandle(forReadingAtPath: path) else { return true }
        defer { try? handle.close() }
        handle.seek(toFileOffset: UInt64(max(0, size - 1)))
        let tail = handle.readData(ofLength: 1)
        return tail.first != 0x0A
    }

    private func writeFile(path: String, payload: Data, truncate: Bool) {
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if truncate || !FileManager.default.fileExists(atPath: path) {
            try? payload.write(to: url, options: .atomic)
            return
        }
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(payload)
            try? handle.synchronize()
            try? handle.close()
        } else {
            try? payload.write(to: url, options: .atomic)
        }
    }

    /// Keep begin + end, reserve anomaly/milestone slots, then fill with newest remaining lines.
    static func retain(_ lines: [String], limit: Int) -> [String] {
        guard lines.count > limit else { return lines }
        var reserved = Set<Int>()
        if let begin = lines.firstIndex(where: { $0.contains(" begin ") || $0.hasSuffix(" begin") || $0.contains("] ") && $0.contains(" begin ") }) {
            reserved.insert(begin)
        } else if !lines.isEmpty {
            reserved.insert(0)
        }
        if let end = lines.lastIndex(where: { $0.contains(" end ") }) {
            reserved.insert(end)
        }
        var priority: [Int] = []
        for (index, line) in lines.enumerated() where !reserved.contains(index) && isPriority(line) {
            priority.append(index)
        }
        let priorityBudget = max(0, limit - reserved.count)
        let keptPriority: [Int]
        if priority.count > min(198, priorityBudget) {
            keptPriority = Array(priority.suffix(min(198, priorityBudget)))
        } else {
            keptPriority = priority
        }
        reserved.formUnion(keptPriority)
        if reserved.count < limit {
            for index in stride(from: lines.count - 1, through: 0, by: -1) where !reserved.contains(index) {
                reserved.insert(index)
                if reserved.count >= limit { break }
            }
        }
        let picked = reserved.sorted().prefix(limit)
        return picked.map { lines[$0] }
    }

    static func isPriority(_ line: String) -> Bool {
        if line.contains("stopReason=failure") { return true }
        if line.contains("stopReason=cancelled") { return true }
        if line.contains(" cancel ") { return true }
        if line.contains("diff_decision kind=hold") { return true }
        if line.contains("diff_decision kind=reflow") { return true }
        if line.contains("diff_decision kind=resync") { return true }
        if line.contains("presenter_drop") { return true }
        if line.contains("permission_res") { return true }
        if line.contains("confirm_read") { return true }
        if line.contains("send_prompt") && line.contains("ok=0") { return true }
        if line.contains("reconcile_pending") { return true }
        if line.contains("phase_change") { return true }
        return false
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
        return "\(isoFormatter.string(from: now)) +\(String(format: "%05d", elapsed))ms \(line)"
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

    static func shortTurnId(_ turnId: String) -> String {
        let trimmed = turnId.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return String(UUID().uuidString.prefix(8)).lowercased() }
        return String(trimmed.prefix(8)).lowercased()
    }

    private static func seconds(_ value: TimeInterval) -> String {
        if value == value.rounded() { return String(Int(value)) }
        return String(format: "%g", value)
    }

    static func flat(_ text: String, _ limit: Int) -> String {
        let one = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard limit > 0 else { return "" }
        if one.count <= limit { return one }
        let ellipsis = " … "
        let tailBudget = min(700, max(0, (limit - ellipsis.count) / 3))
        let headBudget = max(0, limit - ellipsis.count - tailBudget)
        let prefix = String(one.prefix(headBudget))
        let suffix = String(one.suffix(tailBudget))
        return prefix + ellipsis + suffix
    }
}
