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

    func all() -> [SessionRecord] {
        lock.lock()
        defer { lock.unlock() }
        return sessions.values.sorted { lhs, rhs in
            if lhs.updatedAt == rhs.updatedAt { return lhs.sessionId < rhs.sessionId }
            return lhs.updatedAt > rhs.updatedAt
        }
    }

    func upsert(_ record: SessionRecord) {
        lock.lock()
        sessions[record.sessionId] = record
        saveLocked()
        lock.unlock()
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
            let line = Data("\(Product.name): 写入 sessions.json 失败 \(error)\n".utf8)
            FileHandle.standardError.write(line)
        }
    }
}
