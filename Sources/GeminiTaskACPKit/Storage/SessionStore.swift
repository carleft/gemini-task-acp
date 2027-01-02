import Darwin
import Foundation

enum SessionClientKind: String, Codable, Equatable {
    case t3Delegated = "t3-delegated"
    case t3Main = "t3-main"
    case generic = "generic"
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
    /// Adapter selected at `session/new` or first inference; reused for plain follow-ups.
    var inferredAdapterId: String? = nil
    var closedAt: Double? = nil
    var pendingDeleteAt: Double? = nil {
        didSet { if pendingDeleteAt != oldValue { pendingDeleteAll = nil } }
    }
    var pendingDeleteAll: Bool?

    var deleteAttempt: DeleteAttempt?
    /// Blocks further submits on this session and alias-linked siblings until read-only DB clears it.
    var unsettledTurn: UnsettledTurnMarker? = nil
    var deletionBlocked: Bool { pendingDeleteAt != nil || deleteAttempt != nil }
    var hasUnsettledTurn: Bool { unsettledTurn != nil }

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
        inferredAdapterId: String? = nil,
        closedAt: Double? = nil,
        pendingDeleteAt: Double? = nil,
        deleteAttempt: DeleteAttempt? = nil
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
        self.inferredAdapterId = RuntimeConfig.cleaned(inferredAdapterId)
        self.closedAt = closedAt
        self.pendingDeleteAt = pendingDeleteAt
        self.deleteAttempt = deleteAttempt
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
        inferredAdapterId = RuntimeConfig.cleaned(
            try container.decodeIfPresent(String.self, forKey: .inferredAdapterId)
        )
        // Unknown clientKind values from newer builds decode as nil (legacy unmarked) instead of
        // failing the whole record.
        if let rawClientKind = try container.decodeIfPresent(String.self, forKey: .clientKind) {
            clientKind = SessionClientKind(rawValue: rawClientKind)
        } else {
            clientKind = nil
        }
        closedAt = try container.decodeIfPresent(Double.self, forKey: .closedAt)
        pendingDeleteAt = try container.decodeIfPresent(Double.self, forKey: .pendingDeleteAt)
        pendingDeleteAll = try container.decodeIfPresent(Bool.self, forKey: .pendingDeleteAll)
        deleteAttempt = try container.decodeIfPresent(DeleteAttempt.self, forKey: .deleteAttempt)
        unsettledTurn = try container.decodeIfPresent(UnsettledTurnMarker.self, forKey: .unsettledTurn)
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
        try container.encodeIfPresent(RuntimeConfig.cleaned(inferredAdapterId), forKey: .inferredAdapterId)
        try container.encodeIfPresent(closedAt, forKey: .closedAt)
        try container.encodeIfPresent(deleteAttempt, forKey: .deleteAttempt)
        try container.encodeIfPresent(pendingDeleteAt, forKey: .pendingDeleteAt)
        try container.encodeIfPresent(pendingDeleteAll, forKey: .pendingDeleteAll)
        try container.encodeIfPresent(unsettledTurn, forKey: .unsettledTurn)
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
        case inferredAdapterId
        case closedAt
        case pendingDeleteAt, pendingDeleteAll, deleteAttempt
        case unsettledTurn
    }
}

enum SessionStoreReadError: Error {
    case unreadable
    case conflicted
}

enum SessionRegistryLoadStatus: Equatable {
    case missing
    case empty
    case ok(Int)
    case unreadable
    case corrupt
    case partial(loaded: Int, skipped: Int)

    func allowsStrictRead(fileEverLoaded: Bool) -> Bool {
        switch self {
        case .ok, .empty:
            return true
        case .missing:
            return !fileEverLoaded
        case .unreadable, .corrupt, .partial:
            return false
        }
    }

    var label: String {
        switch self {
        case .missing: return "missing"
        case .empty: return "empty"
        case .ok: return "ok"
        case .unreadable: return "unreadable"
        case .corrupt: return "corrupt"
        case .partial: return "partial"
        }
    }

    func jsonObject() -> [String: Any] {
        switch self {
        case .missing, .empty, .unreadable, .corrupt:
            return ["state": label]
        case .ok(let count):
            return ["state": label, "recordCount": count]
        case .partial(let loaded, let skipped):
            return ["state": label, "loadedCount": loaded, "skippedCount": skipped]
        }
    }
}

enum SessionStoreWriteResult: Equatable {
    case written
    case unchanged
    case notFound
    case failed(SessionStoreWriteFailure)
}

enum SessionStoreWriteFailure: Equatable {
    case lockUnavailable
    case unreadable
    case saveFailed
    case conflicted
}

/// Thread-safe `sessionId` map.
/// `GEMINI_TASK_ACP_STATE_DIR` overrides the directory; otherwise `~/.config/gemini-task-acp`.
/// Writes `sessions.json` by replacing a temp file.
final class SessionStore {
    private struct FileFingerprint: Equatable {
        var dev: dev_t
        var ino: ino_t
        var size: off_t
        var mtimeSec: Int
        var mtimeNsec: Int

        init(stat st: stat) {
            self.dev = st.st_dev
            self.ino = st.st_ino
            self.size = st.st_size
            self.mtimeSec = st.st_mtimespec.tv_sec
            self.mtimeNsec = st.st_mtimespec.tv_nsec
        }

        init(dev: dev_t, ino: ino_t, size: off_t, mtimeSec: Int = 0, mtimeNsec: Int = 0) {
            self.dev = dev
            self.ino = ino
            self.size = size
            self.mtimeSec = mtimeSec
            self.mtimeNsec = mtimeNsec
        }
    }

    private enum DiskState: Equatable {
        case missing
        case present(FileFingerprint)
    }

    private enum DiskStatResult {
        case missing
        case present(FileFingerprint)
        case error(Int32)
    }

    let directory: URL
    private let lock = NSLock()
    private var sessions: [String: SessionRecord] = [:]
    private var sawRegistry = false
    private var lastLoadedState: DiskState?
    private var lastParseFailureFingerprint: FileFingerprint?
    private var lastReloadHadCorruptEntry = false
    private var preservedCorruptRawObjects: [Any] = []
    private var conflictedSessionIDs: Set<String> = []
    private var lastRegistryStatus: SessionRegistryLoadStatus = .missing
    private var registryFileEverLoaded = false
    private static let registryMaxBytes = 16 * 1024 * 1024

    private struct SessionDirectoryLock {
        let dirFD: Int32
        let lockFD: Int32

        func release() {
            _ = flock(lockFD, LOCK_UN)
            close(lockFD)
            close(dirFD)
        }
    }

    private var sessionsURL: URL { directory.appendingPathComponent("sessions.json") }
    private var lockURL: URL { directory.appendingPathComponent("sessions.lock") }

    init(directory: URL? = nil, environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.directory = directory ?? RuntimeConfig.stateDirectory(environment: environment)
        _ = reloadFromDisk(createMissing: true)
    }

    /// Reloads `sessions.json` when possible so `registryLoadStatus()` reflects on-disk state.
    func refreshRegistryFromDisk() {
        lock.lock()
        defer { lock.unlock() }
        _ = reloadFromDisk(createMissing: false)
    }

    func get(_ sessionId: String) -> SessionRecord? {
        lock.lock()
        defer { lock.unlock() }
        reloadIfChangedOnDiskLocked()
        if conflictedSessionIDs.contains(sessionId) { return nil }
        return sessions[sessionId]
    }

    /// Reloads from disk and returns the row only when the store read succeeds.
    func getFresh(_ sessionId: String) throws -> SessionRecord? {
        lock.lock()
        defer { lock.unlock() }
        guard reloadFromDisk(createMissing: false) else {
            throw SessionStoreReadError.unreadable
        }
        if conflictedSessionIDs.contains(sessionId) {
            throw SessionStoreReadError.conflicted
        }
        return sessions[sessionId]
    }

    /// Stored local session title for a chat id, if a session already stored one.
    func title(matchingChatUUID chatUUID: String) -> String? {
        let needle = chatUUID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        reloadIfChangedOnDiskLocked()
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
        reloadIfChangedOnDiskLocked()
        return sessions.values.sorted { lhs, rhs in
            if lhs.updatedAt == rhs.updatedAt { return lhs.sessionId < rhs.sessionId }
            return lhs.updatedAt > rhs.updatedAt
        }
    }

    /// Reloads from disk and returns all rows only when the store read succeeds.
    func allFresh() throws -> [SessionRecord] {
        lock.lock()
        defer { lock.unlock() }
        guard reloadFromDisk(createMissing: false) else {
            throw SessionStoreReadError.unreadable
        }
        return sessions.values.sorted { lhs, rhs in
            if lhs.updatedAt == rhs.updatedAt { return lhs.sessionId < rhs.sessionId }
            return lhs.updatedAt > rhs.updatedAt
        }
    }

    /// Reloads from disk and returns all rows only when the store read succeeds with zero skipped corrupt rows.
    func allFreshStrict() throws -> [SessionRecord] {
        lock.lock()
        defer { lock.unlock() }
        guard reloadFromDisk(createMissing: false),
              lastRegistryStatus.allowsStrictRead(fileEverLoaded: registryFileEverLoaded),
              !lastReloadHadCorruptEntry else {
            throw SessionStoreReadError.unreadable
        }
        return sessions.values.sorted { lhs, rhs in
            if lhs.updatedAt == rhs.updatedAt { return lhs.sessionId < rhs.sessionId }
            return lhs.updatedAt > rhs.updatedAt
        }
    }

    func registryLoadStatus() -> SessionRegistryLoadStatus {
        lock.lock()
        defer { lock.unlock() }
        return lastRegistryStatus
    }

    /// Inserts a new session or updates an existing one from a caller-held snapshot.
    ///
    /// A non-empty stored `title` is write-once here: `upsert` never replaces it with an
    /// empty title or a stale snapshot (for example a turn that started before
    /// `session/set_title`). Use `mutate(_:_:)` for explicit title updates.
    func upsert(_ record: SessionRecord) -> SessionStoreWriteResult {
        lock.lock()
        defer { lock.unlock() }
        guard let fileLock = acquireDirectoryLock() else { return .failed(.lockUnavailable) }
        defer { fileLock.release() }
        guard reloadFromDisk(dirFD: fileLock.dirFD) else { return .failed(.unreadable) }
        if conflictedSessionIDs.contains(record.sessionId) {
            return .failed(.conflicted)
        }
        var incoming = record
        incoming.requestedModel = RuntimeConfig.cleaned(incoming.requestedModel)
        incoming.threadId = RuntimeConfig.cleaned(incoming.threadId)
        if let existing = sessions[record.sessionId] {
            guard existing.deleteAttempt == nil else { return .failed(.conflicted) }
            // Only conditional mutation may clear or replace unsettled evidence.
            if let marker = existing.unsettledTurn {
                guard incoming.chatUUID == existing.chatUUID,
                      incoming.unsettledTurn == nil || incoming.unsettledTurn == marker else {
                    return .failed(.conflicted)
                }
                incoming.unsettledTurn = marker
            }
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
            if incoming.inferredAdapterId == nil,
               let existingAdapter = RuntimeConfig.cleaned(existing.inferredAdapterId) {
                incoming.inferredAdapterId = existingAdapter
            }
        }
        let snapshot = sessions
        sessions[incoming.sessionId] = incoming
        guard saveLocked(dirFD: fileLock.dirFD) else {
            sessions = snapshot
            return .failed(.saveFailed)
        }
        return .written
    }

    /// Explicit in-place update path, including title changes.
    func mutate(_ sessionId: String, requireActive: Bool = false, _ body: (inout SessionRecord) -> Void) -> SessionStoreWriteResult {
        lock.lock()
        defer { lock.unlock() }
        guard let fileLock = acquireDirectoryLock() else { return .failed(.lockUnavailable) }
        defer { fileLock.release() }
        guard reloadFromDisk(dirFD: fileLock.dirFD) else { return .failed(.unreadable) }
        if conflictedSessionIDs.contains(sessionId) {
            return .failed(.conflicted)
        }
        guard let existing = sessions[sessionId] else { return .notFound }
        guard !requireActive || !existing.deletionBlocked else { return .failed(.conflicted) }
        var record = existing
        body(&record)
        guard existing.deleteAttempt == nil || record == existing else { return .failed(.conflicted) }
        guard record != existing else { return .unchanged }
        let snapshot = sessions
        sessions[sessionId] = record
        guard saveLocked(dirFD: fileLock.dirFD) else {
            sessions = snapshot
            return .failed(.saveFailed)
        }
        return .written
    }

    /// Compare the entire group under sessions.lock. No DB or AX work runs here.
    func replaceGroup(_ expected: [SessionRecord], aliases: Set<String>, with replacements: [SessionRecord]) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let fileLock = acquireDirectoryLock() else { return false }
        defer { fileLock.release() }
        guard reloadFromDisk(dirFD: fileLock.dirFD),
              lastRegistryStatus.allowsStrictRead(fileEverLoaded: registryFileEverLoaded),
              !lastReloadHadCorruptEntry,
              !expected.isEmpty,
              SessionRecord.group(Array(sessions.values), id: expected[0].sessionId, aliases: aliases) == expected
        else { return false }
        let snapshot = sessions
        for row in expected { sessions.removeValue(forKey: row.sessionId) }
        for row in replacements { sessions[row.sessionId] = row }
        guard saveLocked(dirFD: fileLock.dirFD) else { sessions = snapshot; return false }
        return true
    }

    func remove(_ sessionId: String) -> SessionStoreWriteResult {
        lock.lock()
        defer { lock.unlock() }
        guard let fileLock = acquireDirectoryLock() else { return .failed(.lockUnavailable) }
        defer { fileLock.release() }
        guard reloadFromDisk(dirFD: fileLock.dirFD) else { return .failed(.unreadable) }
        if conflictedSessionIDs.contains(sessionId) {
            return .failed(.conflicted)
        }
        guard let row = sessions[sessionId] else { return .notFound }
        guard row.deleteAttempt == nil else { return .failed(.conflicted) }
        let snapshot = sessions
        sessions.removeValue(forKey: sessionId)
        guard saveLocked(dirFD: fileLock.dirFD) else {
            sessions = snapshot
            return .failed(.saveFailed)
        }
        return .written
    }

    private func statDisk() -> DiskStatResult {
        var st = stat()
        if lstat(sessionsURL.path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFREG else {
                return .error(ELOOP)
            }
            return .present(FileFingerprint(stat: st))
        }
        let err = errno
        if err == ENOENT {
            return .missing
        }
        return .error(err)
    }

    private func reloadIfChangedOnDiskLocked() {
        switch statDisk() {
        case .error:
            return
        case .missing:
            if lastLoadedState == .missing { return }
            _ = reloadFromDisk(createMissing: false)
        case .present(let fp):
            if lastLoadedState == .present(fp) || lastParseFailureFingerprint == fp {
                return
            }
            _ = reloadFromDisk(createMissing: false)
        }
    }

    /// Reloads `sessions.json` from disk using a single fd (`O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK`)
    /// so the recorded fingerprint is strictly bound to the inode and bytes actually decoded.
    /// A single malformed record is skipped rather than discarding every valid record;
    /// an unparseable top-level file or I/O error keeps the in-memory state and returns `false`
    /// so callers skip writing over it.
    @discardableResult
    private func reloadFromDisk(dirFD providedDirFD: Int32? = nil, createMissing: Bool = true) -> Bool {
        let dirFD: Int32
        let shouldCloseDir: Bool
        if let providedDirFD {
            dirFD = providedDirFD
            shouldCloseDir = false
        } else {
            guard let opened = openOwnedStateDirectory(createMissing: createMissing) else {
                lastRegistryStatus = .unreadable
                return false
            }
            dirFD = opened
            shouldCloseDir = true
        }
        defer { if shouldCloseDir { close(dirFD) } }

        guard let loaded = SecureFileSupport.readBoundedRegularFile(
            dirFD: dirFD,
            name: "sessions.json",
            maxBytes: Self.registryMaxBytes,
            requireSingleLink: true
        ) else {
            var st = stat()
            if fstatat(dirFD, "sessions.json", &st, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT {
                sawRegistry = true
                sessions = [:]
                preservedCorruptRawObjects = []
                conflictedSessionIDs = []
                lastLoadedState = .missing
                lastParseFailureFingerprint = nil
                lastReloadHadCorruptEntry = false
                lastRegistryStatus = .missing
                return true
            }
            lastRegistryStatus = .unreadable
            return false
        }

        sawRegistry = true
        let fp = FileFingerprint(
            dev: loaded.identity.dev,
            ino: loaded.identity.ino,
            size: off_t(loaded.data.count),
            mtimeSec: loaded.mtimeSec,
            mtimeNsec: loaded.mtimeNsec
        )

        guard let raw = try? JSONSerialization.jsonObject(with: loaded.data),
              let array = raw as? [[String: Any]] else {
            if lastParseFailureFingerprint != fp {
                StderrLog.write("sessions.json could not be parsed; keeping in-memory session table")
                lastParseFailureFingerprint = fp
            }
            lastRegistryStatus = .corrupt
            return false
        }
        registryFileEverLoaded = true
        var loadedSessions: [String: SessionRecord] = [:]
        var preservedRaw: [Any] = []
        var hadCorruptEntry = false
        let decoder = JSONDecoder()
        var idCounts: [String: Int] = [:]
        for object in array {
            if let rawID = object["sessionId"] as? String {
                idCounts[rawID, default: 0] += 1
            }
            if let recordData = try? JSONSerialization.data(withJSONObject: object),
               let record = try? decoder.decode(SessionRecord.self, from: recordData) {
                let rawID = object["sessionId"] as? String
                if rawID != record.sessionId {
                    idCounts[record.sessionId, default: 0] += 1
                }
            }
        }
        let conflicted = Set(idCounts.filter { $0.value > 1 }.map(\.key))
        for object in array {
            let rawID = object["sessionId"] as? String
            guard let recordData = try? JSONSerialization.data(withJSONObject: object),
                  let record = try? decoder.decode(SessionRecord.self, from: recordData) else {
                hadCorruptEntry = true
                preservedRaw.append(object)
                continue
            }
            if conflicted.contains(record.sessionId) || (rawID.map { conflicted.contains($0) } ?? false) {
                hadCorruptEntry = true
                preservedRaw.append(object)
                continue
            }
            loadedSessions[record.sessionId] = record
        }
        sessions = loadedSessions
        conflictedSessionIDs = conflicted
        preservedCorruptRawObjects = preservedRaw
        lastReloadHadCorruptEntry = hadCorruptEntry
        lastParseFailureFingerprint = nil
        lastLoadedState = .present(fp)
        if hadCorruptEntry {
            lastRegistryStatus = .partial(loaded: loadedSessions.count, skipped: preservedRaw.count)
        } else if loadedSessions.isEmpty {
            lastRegistryStatus = .empty
        } else {
            lastRegistryStatus = .ok(loadedSessions.count)
        }
        return true
    }

    private func openOwnedStateDirectory(createMissing: Bool) -> Int32? {
        guard let dirFD = BridgeLogStore.openSecureDirectoryFD(
            directory.path,
            enforceLeafMode0700: false,
            createMissing: createMissing,
            fchmodIfNeeded: false
        ) else {
            return nil
        }
        var st = stat()
        guard fstat(dirFD, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == geteuid() else {
            close(dirFD)
            return nil
        }
        return dirFD
    }

    private func acquireDirectoryLock() -> SessionDirectoryLock? {
        guard let dirFD = openOwnedStateDirectory(createMissing: true) else {
            StderrLog.write("failed to open session directory securely errno=\(errno)")
            return nil
        }
        let openResult = SecureFileSupport.openSingleLinkRegularFile(
            dirFD: dirFD,
            name: "sessions.lock",
            flags: O_CREAT | O_RDWR,
            enforceMode0600: true
        )
        guard openResult.fd >= 0 else {
            let err = openResult.errno
            close(dirFD)
            StderrLog.write("failed to open sessions.lock errno=\(err)")
            return nil
        }
        let lockFD = openResult.fd
        while flock(lockFD, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            StderrLog.write("failed to lock sessions.lock errno=\(errno)")
            close(lockFD)
            close(dirFD)
            return nil
        }
        return SessionDirectoryLock(dirFD: dirFD, lockFD: lockFD)
    }

    @discardableResult
    private func saveLocked(dirFD: Int32) -> Bool {
        let records = sessions.values.sorted { $0.sessionId < $1.sessionId }
        guard let encoded = try? JSONEncoder().encode(records) else { return false }
        let data: Data
        if preservedCorruptRawObjects.isEmpty {
            data = encoded
        } else {
            guard var array = (try? JSONSerialization.jsonObject(with: encoded)) as? [Any] else {
                return false
            }
            array.append(contentsOf: preservedCorruptRawObjects)
            guard let merged = try? JSONSerialization.data(withJSONObject: array) else {
                return false
            }
            data = merged
        }
        guard data.count <= Self.registryMaxBytes else {
            StderrLog.write("sessions.json would exceed registry byte cap count=\(data.count)")
            return false
        }

        var existing = stat()
        if fstatat(dirFD, "sessions.json", &existing, AT_SYMLINK_NOFOLLOW) == 0 {
            guard (existing.st_mode & S_IFMT) == S_IFREG,
                  existing.st_uid == geteuid(),
                  existing.st_nlink == 1 else {
                StderrLog.write("refusing to replace sessions.json with unsafe destination")
                return false
            }
        }

        let tempName = "sessions.json.\(getpid()).\(UUID().uuidString).tmp"
        let fd = openat(
            dirFD,
            tempName,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            0o600
        )
        guard fd >= 0 else {
            StderrLog.write("failed to open temp sessions.json errno=\(errno)")
            return false
        }
        var closed = false
        defer {
            if !closed { close(fd) }
        }
        guard fchmod(fd, 0o600) == 0,
              BridgeLogStore.writeAll(fd: fd, data: data),
              fsync(fd) == 0 else {
            let err = errno
            _ = unlinkat(dirFD, tempName, 0)
            StderrLog.write("failed to write temp sessions.json errno=\(err)")
            return false
        }
        var writtenStat = stat()
        let gotStat = (fstat(fd, &writtenStat) == 0)
        close(fd)
        closed = true

        guard renameat(dirFD, tempName, dirFD, "sessions.json") == 0 else {
            let err = errno
            _ = unlinkat(dirFD, tempName, 0)
            StderrLog.write("failed to replace sessions.json errno=\(err)")
            return false
        }
        _ = fsync(dirFD)
        lastParseFailureFingerprint = nil
        sawRegistry = true
        registryFileEverLoaded = true
        lastLoadedState = gotStat ? .present(FileFingerprint(stat: writtenStat)) : nil
        if !preservedCorruptRawObjects.isEmpty {
            lastRegistryStatus = .partial(loaded: sessions.count, skipped: preservedCorruptRawObjects.count)
        } else if sessions.isEmpty {
            lastRegistryStatus = .empty
        } else {
            lastRegistryStatus = .ok(sessions.count)
        }
        return true
    }
}

extension SessionRecord {
    static func group(_ rows: [SessionRecord], id: String, aliases: Set<String>) -> [SessionRecord] {
        rows.filter {
            $0.sessionId == id || ChatIDNormalizer.matchesAny($0.chatUUID, candidateIDs: aliases)
                || ChatIDNormalizer.matchesAny($0.unsettledTurn?.chatUUID ?? "", candidateIDs: aliases)
                || $0.deleteAttempt?.aliases.isDisjoint(with: aliases) == false
        }.sorted { $0.sessionId < $1.sessionId }
    }
}
