import Darwin
import Foundation

enum SessionClientKind: String, Codable, Equatable {
    case t3Delegated = "t3-delegated"
    case t3Main = "t3-main"
    case generic = "generic"

    static let delegatedThreadPrefix = "thread:delegated-task:"

    static func isDelegatedThreadID(_ threadId: String?) -> Bool {
        guard let cleaned = RuntimeConfig.cleaned(threadId) else { return false }
        return cleaned.hasPrefix(delegatedThreadPrefix)
    }

    static func classify(threadId: String?, adapterId: String) -> SessionClientKind {
        if isDelegatedThreadID(threadId) {
            return .t3Delegated
        }
        if adapterId == "t3" {
            return .t3Main
        }
        return .generic
    }
}

struct SessionRecord: Codable, Equatable {
    var sessionId: String
    var chatUUID: String
    var cwd: String
    var mountDir: String?
    var model: String
    var requestedModel: String? = nil
    var title: String
    var createdAt: Double
    var updatedAt: Double
    var turnCount: Int
    var threadId: String? = nil
    var clientKind: SessionClientKind? = nil
    var closedAt: Double? = nil

    var isDelegated: Bool {
        clientKind == .t3Delegated || SessionClientKind.isDelegatedThreadID(threadId)
    }

    init(
        sessionId: String,
        chatUUID: String,
        cwd: String,
        mountDir: String? = nil,
        model: String,
        requestedModel: String? = nil,
        title: String,
        createdAt: Double,
        updatedAt: Double,
        turnCount: Int,
        threadId: String? = nil,
        clientKind: SessionClientKind? = nil,
        closedAt: Double? = nil
    ) {
        self.sessionId = sessionId
        self.chatUUID = chatUUID
        self.cwd = cwd
        self.mountDir = mountDir
        self.model = model
        self.requestedModel = RuntimeConfig.cleaned(requestedModel)
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.turnCount = turnCount
        self.threadId = RuntimeConfig.cleaned(threadId)
        self.clientKind = clientKind
        self.closedAt = closedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try container.decode(String.self, forKey: .sessionId)
        chatUUID = try container.decode(String.self, forKey: .chatUUID)
        cwd = try container.decode(String.self, forKey: .cwd)
        mountDir = try container.decodeIfPresent(String.self, forKey: .mountDir)
        model = try container.decode(String.self, forKey: .model)
        requestedModel = RuntimeConfig.cleaned(try container.decodeIfPresent(String.self, forKey: .requestedModel))
        createdAt = try container.decode(Double.self, forKey: .createdAt)
        updatedAt = try container.decode(Double.self, forKey: .updatedAt)
        turnCount = try container.decode(Int.self, forKey: .turnCount)
        threadId = RuntimeConfig.cleaned(try container.decodeIfPresent(String.self, forKey: .threadId))
        // Unknown clientKind values from newer builds decode as nil (legacy unmarked) instead of
        // failing the whole record.
        if let rawClientKind = (try? container.decodeIfPresent(String.self, forKey: .clientKind)) ?? nil {
            clientKind = SessionClientKind(rawValue: rawClientKind)
        } else {
            clientKind = nil
        }
        closedAt = try container.decodeIfPresent(Double.self, forKey: .closedAt)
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
        try container.encodeIfPresent(RuntimeConfig.cleaned(requestedModel), forKey: .requestedModel)
        try container.encode(title, forKey: .title)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(updatedAt, forKey: .updatedAt)
        try container.encode(turnCount, forKey: .turnCount)
        try container.encodeIfPresent(RuntimeConfig.cleaned(threadId), forKey: .threadId)
        try container.encodeIfPresent(clientKind, forKey: .clientKind)
        try container.encodeIfPresent(closedAt, forKey: .closedAt)
    }

    private enum CodingKeys: String, CodingKey {
        case sessionId
        case chatUUID
        case cwd
        case mountDir
        case model
        case requestedModel
        case title
        case createdAt
        case updatedAt
        case turnCount
        case lastSyncedTitle
        case threadId
        case clientKind
        case closedAt
    }
}

/// Thread-safe `sessionId` map.
/// `GEMINI_TASK_ACP_STATE_DIR` overrides the directory, then `GEMDEX_STATE_DIR`,
/// otherwise `~/.config/gemini-task-acp`. Writes `sessions.json` by replacing a temp file.
final class SessionStore {
    let directory: URL
    private let lock = NSLock()
    private var sessions: [String: SessionRecord] = [:]

    private var sessionsURL: URL { directory.appendingPathComponent("sessions.json") }
    private var lockURL: URL { directory.appendingPathComponent("sessions.lock") }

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
        _ = reloadFromDisk()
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
            guard ChatIDNormalizer.idsMatch(record.chatUUID, needle) else { continue }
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
        let fileLock = acquireFileLock()
        defer { releaseFileLock(fileLock) }
        guard reloadFromDisk() else { return }
        var incoming = record
        incoming.requestedModel = RuntimeConfig.cleaned(incoming.requestedModel)
        incoming.threadId = RuntimeConfig.cleaned(incoming.threadId)
        if let existing = sessions[record.sessionId] {
            let storedTitle = existing.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !storedTitle.isEmpty {
                incoming.title = existing.title
            }
            if incoming.threadId == nil, let existingThreadId = RuntimeConfig.cleaned(existing.threadId) {
                incoming.threadId = existingThreadId
            }
            if incoming.clientKind == nil, let existingKind = existing.clientKind {
                incoming.clientKind = existingKind
            }
        }
        sessions[incoming.sessionId] = incoming
        saveLocked()
    }

    /// Explicit in-place update path, including title changes.
    func mutate(_ sessionId: String, _ body: (inout SessionRecord) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        let fileLock = acquireFileLock()
        defer { releaseFileLock(fileLock) }
        guard reloadFromDisk() else { return }
        guard let existing = sessions[sessionId] else { return }
        var record = existing
        body(&record)
        guard record != existing else { return }
        sessions[sessionId] = record
        saveLocked()
    }

    func remove(_ sessionId: String) {
        lock.lock()
        defer { lock.unlock() }
        let fileLock = acquireFileLock()
        defer { releaseFileLock(fileLock) }
        guard reloadFromDisk() else { return }
        sessions.removeValue(forKey: sessionId)
        saveLocked()
    }

    /// Reloads `sessions.json` from disk. A single malformed record is skipped rather than
    /// discarding every valid record; an unparseable top-level file keeps the in-memory state
    /// and returns `false` so callers skip writing over it.
    @discardableResult
    private func reloadFromDisk() -> Bool {
        let url = sessionsURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            sessions = [:]
            return true
        }
        guard let data = try? Data(contentsOf: url) else {
            return false
        }
        guard let raw = try? JSONSerialization.jsonObject(with: data),
              let array = raw as? [[String: Any]] else {
            StderrLog.write("sessions.json could not be parsed; keeping in-memory session table")
            return false
        }
        var loaded: [String: SessionRecord] = [:]
        let decoder = JSONDecoder()
        for object in array {
            guard let recordData = try? JSONSerialization.data(withJSONObject: object),
                  let record = try? decoder.decode(SessionRecord.self, from: recordData) else {
                continue
            }
            loaded[record.sessionId] = record
        }
        sessions = loaded
        return true
    }

    private func acquireFileLock() -> Int32? {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            StderrLog.write("failed to create session directory \(error)")
            return nil
        }
        let fd = open(lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            StderrLog.write("failed to open sessions.lock errno=\(errno)")
            return nil
        }
        while flock(fd, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            StderrLog.write("failed to lock sessions.lock errno=\(errno)")
            close(fd)
            return nil
        }
        return fd
    }

    private func releaseFileLock(_ fd: Int32?) {
        guard let fd else { return }
        _ = flock(fd, LOCK_UN)
        close(fd)
    }

    private func saveLocked() {
        let records = sessions.values.sorted { $0.sessionId < $1.sessionId }
        guard let data = try? JSONEncoder().encode(records) else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let destination = sessionsURL
            let temporary = directory.appendingPathComponent("sessions.json.\(UUID().uuidString).tmp")
            try data.write(to: temporary, options: .atomic)
            if FileManager.default.fileExists(atPath: destination.path) {
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporary)
            } else {
                try FileManager.default.moveItem(at: temporary, to: destination)
            }
        } catch {
            StderrLog.write("failed to write sessions.json \(error)")
        }
    }
}

extension DeleteOnClosePolicy {
    func shouldDelete(record: SessionRecord) -> Bool {
        switch self {
        case .off:
            return false
        case .all:
            return true
        case .delegated:
            return record.isDelegated
        }
    }
}
