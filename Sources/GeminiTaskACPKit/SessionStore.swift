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
    /// Set once a sidebar rename has been applied.
    var renamed: Bool
    /// Last title written to the Gemini sidebar. Empty until the first successful rename.
    var lastSyncedTitle: String
    /// T3 thread id captured from the process environment or `session/new`.
    var t3ThreadID: String
    /// Short fallback taken from the first prompt. Later prompts do not replace it.
    var titleSeed: String
    /// Prefix resolved for this session, such as `[T3] `. Later turns reuse it.
    /// A set `GEMINI_TASK_ACP_TITLE_PREFIX` still overrides this.
    var titlePrefix: String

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
        case renamed
        case lastSyncedTitle
        case t3ThreadID
        case titleSeed
        case titlePrefix
    }

    init(
        sessionId: String,
        chatUUID: String,
        cwd: String,
        mountDir: String?,
        model: String,
        title: String,
        createdAt: Double,
        updatedAt: Double,
        turnCount: Int,
        renamed: Bool = false,
        lastSyncedTitle: String = "",
        t3ThreadID: String = "",
        titleSeed: String = "",
        titlePrefix: String = ""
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
        self.renamed = renamed
        self.lastSyncedTitle = lastSyncedTitle
        self.t3ThreadID = t3ThreadID
        self.titleSeed = titleSeed
        self.titlePrefix = titlePrefix
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try container.decode(String.self, forKey: .sessionId)
        chatUUID = try container.decode(String.self, forKey: .chatUUID)
        cwd = try container.decode(String.self, forKey: .cwd)
        mountDir = try container.decodeIfPresent(String.self, forKey: .mountDir)
        model = try container.decode(String.self, forKey: .model)
        title = try container.decode(String.self, forKey: .title)
        createdAt = try container.decode(Double.self, forKey: .createdAt)
        updatedAt = try container.decode(Double.self, forKey: .updatedAt)
        turnCount = try container.decode(Int.self, forKey: .turnCount)
        renamed = try container.decodeIfPresent(Bool.self, forKey: .renamed) ?? false
        lastSyncedTitle = try container.decodeIfPresent(String.self, forKey: .lastSyncedTitle) ?? ""
        t3ThreadID = try container.decodeIfPresent(String.self, forKey: .t3ThreadID) ?? ""
        titleSeed = try container.decodeIfPresent(String.self, forKey: .titleSeed) ?? ""
        titlePrefix = try container.decodeIfPresent(String.self, forKey: .titlePrefix) ?? ""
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
        try container.encode(renamed, forKey: .renamed)
        try container.encode(lastSyncedTitle, forKey: .lastSyncedTitle)
        try container.encode(t3ThreadID, forKey: .t3ThreadID)
        try container.encode(titleSeed, forKey: .titleSeed)
        try container.encode(titlePrefix, forKey: .titlePrefix)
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
        var incoming = record
        if let existing = sessions[record.sessionId] {
            if !existing.lastSyncedTitle.isEmpty {
                incoming.lastSyncedTitle = existing.lastSyncedTitle
                incoming.title = existing.title
                incoming.renamed = true
            } else if existing.renamed {
                incoming.renamed = true
                incoming.title = existing.title
            }
            if incoming.t3ThreadID.isEmpty {
                incoming.t3ThreadID = existing.t3ThreadID
            }
            if incoming.titleSeed.isEmpty {
                incoming.titleSeed = existing.titleSeed
            }
            if incoming.titlePrefix.isEmpty {
                incoming.titlePrefix = existing.titlePrefix
            }
        }
        sessions[incoming.sessionId] = incoming
        saveLocked()
        lock.unlock()
    }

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
            let line = Data("\(Product.name): 写入 sessions.json 失败 \(error)\n".utf8)
            FileHandle.standardError.write(line)
        }
    }
}
