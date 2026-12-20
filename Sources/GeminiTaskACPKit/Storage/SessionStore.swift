import Foundation

struct SessionRecord: Codable, Equatable {
    var sessionId: String
    var chatUUID: String
    var cwd: String
    var mountDir: String?
    var model: String
    var title: String
    var createdAt: Double
    var updatedAt: Double
    var turnCount: Int

    init(
        sessionId: String,
        chatUUID: String,
        cwd: String,
        mountDir: String? = nil,
        model: String,
        title: String,
        createdAt: Double,
        updatedAt: Double,
        turnCount: Int
    ) {
        self.sessionId = sessionId
        self.chatUUID = chatUUID
        self.cwd = cwd
        self.mountDir = mountDir
        self.model = model
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.turnCount = turnCount
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try container.decode(String.self, forKey: .sessionId)
        chatUUID = try container.decode(String.self, forKey: .chatUUID)
        cwd = try container.decode(String.self, forKey: .cwd)
        mountDir = try container.decodeIfPresent(String.self, forKey: .mountDir)
        model = try container.decode(String.self, forKey: .model)
        createdAt = try container.decode(Double.self, forKey: .createdAt)
        updatedAt = try container.decode(Double.self, forKey: .updatedAt)
        turnCount = try container.decode(Int.self, forKey: .turnCount)
        var decodedTitle = try container.decode(String.self, forKey: .title)
        if decodedTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let legacy = try container.decodeIfPresent(String.self, forKey: .lastSyncedTitle) {
            let promoted = legacy.trimmingCharacters(in: .whitespacesAndNewlines)
            if !promoted.isEmpty {
                decodedTitle = promoted
            }
        }
        title = decodedTitle
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(sessionId, forKey: .sessionId)
        try container.encode(chatUUID, forKey: .chatUUID)
        try container.encode(cwd, forKey: .cwd)
        try container.encodeIfPresent(mountDir, forKey: .mountDir)
        try container.encode(model, forKey: .model)
        try container.encode(title, forKey: .title)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(updatedAt, forKey: .updatedAt)
        try container.encode(turnCount, forKey: .turnCount)
    }

    private enum CodingKeys: String, CodingKey {
        case sessionId
        case chatUUID
        case cwd
        case mountDir
        case model
        case title
        case createdAt
        case updatedAt
        case turnCount
        case lastSyncedTitle
    }
}

/// Thread-safe `sessionId` map.
/// `GEMINI_TASK_ACP_STATE_DIR` overrides the directory, then `GEMDEX_STATE_DIR`,
/// otherwise `~/.config/gemini-task-acp`. Writes `sessions.json` by replacing a temp file.
final class SessionStore {
    let directory: URL
    private let lock = NSLock()
    private var sessions: [String: SessionRecord] = [:]

    init(directory: URL? = nil, environment: [String: String] = ProcessInfo.processInfo.environment) {
        if let directory {
            self.directory = directory
        } else if let override = RuntimeConfig.first(
            ["GEMINI_TASK_ACP_STATE_DIR", "GEMDEX_STATE_DIR"],
            environment: environment
        ) {
            self.directory = URL(fileURLWithPath: override.value, isDirectory: true)
        } else {
            self.directory = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent(".config/gemini-task-acp", isDirectory: true)
        }
        load()
    }

    func get(_ sessionId: String) -> SessionRecord? {
        lock.lock()
        defer { lock.unlock() }
        return sessions[sessionId]
    }

    /// Stored local session title for a chat id, if a session already stored one.
    func title(matchingChatUUID chatUUID: String) -> String? {
        let needle = chatUUID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        var best: SessionRecord?
        for record in sessions.values {
            guard SidebarLocate.idsMatch(record.chatUUID, needle) else { continue }
            guard let current = best else {
                best = record
                continue
            }
            if record.updatedAt > current.updatedAt {
                best = record
            } else if record.updatedAt == current.updatedAt && record.sessionId < current.sessionId {
                best = record
            }
        }
        guard let match = best else { return nil }
        let trimmed = match.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func all() -> [SessionRecord] {
        lock.lock()
        defer { lock.unlock() }
        return sessions.values.sorted { lhs, rhs in
            if lhs.updatedAt == rhs.updatedAt { return lhs.sessionId < rhs.sessionId }
            return lhs.updatedAt > rhs.updatedAt
        }
    }

    /// Inserts a new session or updates an existing one from a caller-held snapshot.
    ///
    /// A non-empty stored `title` is write-once here: `upsert` never replaces it with an
    /// empty title or a stale snapshot (for example a turn that started before
    /// `session/set_title`). Use `mutate(_:_:)` for explicit title updates.
    func upsert(_ record: SessionRecord) {
        lock.lock()
        defer { lock.unlock() }
        var incoming = record
        if let existing = sessions[record.sessionId] {
            let storedTitle = existing.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !storedTitle.isEmpty {
                incoming.title = existing.title
            }
        }
        sessions[incoming.sessionId] = incoming
        saveLocked()
    }

    /// Explicit in-place update path, including title changes.
    func mutate(_ sessionId: String, _ body: (inout SessionRecord) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard var record = sessions[sessionId] else { return }
        body(&record)
        sessions[sessionId] = record
        saveLocked()
    }

    func remove(_ sessionId: String) {
        lock.lock()
        sessions.removeValue(forKey: sessionId)
        saveLocked()
        lock.unlock()
    }

    private func load() {
        let url = directory.appendingPathComponent("sessions.json")
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([SessionRecord].self, from: data) else {
            return
        }
        for record in decoded {
            sessions[record.sessionId] = record
        }
    }

    private func saveLocked() {
        let records = sessions.values.sorted { $0.sessionId < $1.sessionId }
        guard let data = try? JSONEncoder().encode(records) else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let destination = directory.appendingPathComponent("sessions.json")
            let temporary = directory.appendingPathComponent("sessions.json.\(UUID().uuidString).tmp")
            try data.write(to: temporary, options: .atomic)
            if FileManager.default.fileExists(atPath: destination.path) {
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporary)
            } else {
                try FileManager.default.moveItem(at: temporary, to: destination)
            }
        } catch {
            StderrLog.write("写入 sessions.json 失败 \(error)")
        }
    }
}
