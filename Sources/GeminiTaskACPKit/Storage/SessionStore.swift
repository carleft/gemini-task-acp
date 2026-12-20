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
    /// Client-specific ids captured at `session/new`. `t3ThreadID` is one entry.
    var clientMetadata: [String: String]
    /// Short fallback taken from the first prompt. Later prompts do not replace it.
    var titleSeed: String
    /// Prefix resolved for this session, such as `[T3] `. Later turns reuse it.
    /// A set `GEMINI_TASK_ACP_TITLE_PREFIX` still overrides this.
    var titlePrefix: String

    /// T3 thread id captured from the process environment or `session/new`.
    /// Stored in `clientMetadata` so older `sessions.json` files still decode.
    var t3ThreadID: String {
        get { clientMetadata["t3ThreadID"] ?? "" }
        set {
            if newValue.isEmpty {
                clientMetadata.removeValue(forKey: "t3ThreadID")
            } else {
                clientMetadata["t3ThreadID"] = newValue
            }
        }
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
        case renamed
        case lastSyncedTitle
        case t3ThreadID
        case clientMetadata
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
        titlePrefix: String = "",
        clientMetadata: [String: String] = [:]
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
        self.titleSeed = titleSeed
        self.titlePrefix = titlePrefix
        var metadata = clientMetadata
        if !t3ThreadID.isEmpty {
            metadata["t3ThreadID"] = t3ThreadID
        }
        self.clientMetadata = metadata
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
        titleSeed = try container.decodeIfPresent(String.self, forKey: .titleSeed) ?? ""
        titlePrefix = try container.decodeIfPresent(String.self, forKey: .titlePrefix) ?? ""
        var metadata = try container.decodeIfPresent([String: String].self, forKey: .clientMetadata) ?? [:]
        if let legacy = try container.decodeIfPresent(String.self, forKey: .t3ThreadID), !legacy.isEmpty {
            if (metadata["t3ThreadID"] ?? "").isEmpty {
                metadata["t3ThreadID"] = legacy
            }
        }
        clientMetadata = metadata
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
        try container.encode(clientMetadata, forKey: .clientMetadata)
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

    /// Known sidebar title for a chat id, if a session already stored one.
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
        for candidate in [match.lastSyncedTitle, match.title] {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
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
    /// A rename/synced title is write-once here: `upsert` never overwrites a stored
    /// `lastSyncedTitle`, and once the stored record has `renamed == true` (or a synced
    /// title) the stored `title`/`renamed` pair is preserved so a stale snapshot cannot
    /// undo a sidebar rename. Empty `t3ThreadID`, `titleSeed`, and `titlePrefix` are
    /// filled from the stored record.
    ///
    /// Use `mutate(_:_:)` as the explicit path for title updates and other in-place edits.
    func upsert(_ record: SessionRecord) {
        lock.lock()
        defer { lock.unlock() }
        var incoming = record
        if let existing = sessions[record.sessionId] {
            let hasSyncedTitle = !existing.lastSyncedTitle.isEmpty
            if hasSyncedTitle {
                incoming.lastSyncedTitle = existing.lastSyncedTitle
            }
            if existing.renamed || hasSyncedTitle {
                incoming.renamed = true
                incoming.title = existing.title
            }
            if incoming.t3ThreadID.isEmpty {
                incoming.t3ThreadID = existing.t3ThreadID
            }
            for (key, value) in existing.clientMetadata where incoming.clientMetadata[key] == nil {
                incoming.clientMetadata[key] = value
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
    }

    /// Explicit in-place update path, including title / `lastSyncedTitle` / `renamed` changes.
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
