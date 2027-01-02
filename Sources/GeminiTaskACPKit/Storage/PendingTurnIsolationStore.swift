import CryptoKit
import Darwin
import Foundation

struct PendingTurnRecoveryEntry: Codable, Equatable {
    var sessionId: String
    var marker: UnsettledTurnMarker
    var recordedAt: Double
}

/// Durable sidecar for post-send `unsettledTurn` evidence when `sessions.json` persistence fails (P1.1).
final class PendingTurnIsolationStore {
    static let fileName = "pending-turn-isolation.json"
    static let lockFileName = "pending-turn-isolation.lock"
    static let maxFileBytes = 256 * 1024

    enum LoadResult: Equatable {
        case missing
        case loaded([PendingTurnRecoveryEntry])
        case unreadable(String)
    }

    private let directory: URL
    private let lock = NSLock()

    init(directory: URL) {
        self.directory = directory
    }

    static func markerDigest(_ marker: UnsettledTurnMarker) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(marker) else { return "" }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func loadResult() -> LoadResult {
        lock.lock()
        defer { lock.unlock() }
        return loadResultUnlocked()
    }

    func loadEntries() -> [PendingTurnRecoveryEntry] {
        switch loadResult() {
        case .missing, .unreadable:
            return []
        case .loaded(let entries):
            return entries
        }
    }

    @discardableResult
    func upsert(sessionId: String, marker: UnsettledTurnMarker, now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        let trimmedSession = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedChat = marker.chatUUID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSession.isEmpty, !trimmedChat.isEmpty else { return false }
        guard withSidecarFileLock({ upsertUnlocked(sessionId: trimmedSession, marker: marker, now: now) }) == true else {
            return false
        }
        return true
    }

    @discardableResult
    func clear(sessionId: String, matching marker: UnsettledTurnMarker) -> Bool {
        withSidecarFileLock { clearUnlocked(sessionId: sessionId, matching: marker) } == true
    }

    @discardableResult
    private func upsertUnlocked(sessionId: String, marker: UnsettledTurnMarker, now: TimeInterval) -> Bool {
        let existing = loadResultUnlocked()
        if case .unreadable = existing { return false }
        var entries = entriesFromLoadResult(existing)
        if let index = entries.firstIndex(where: { $0.sessionId == sessionId }) {
            if entries[index].marker != marker {
                StderrLog.write("pending turn recovery conflict sessionId=\(sessionId)")
                return false
            }
            return true
        }
        entries.append(PendingTurnRecoveryEntry(sessionId: sessionId, marker: marker, recordedAt: now))
        return persistEntriesUnlocked(entries)
    }

    @discardableResult
    private func clearUnlocked(sessionId: String, matching marker: UnsettledTurnMarker) -> Bool {
        switch loadResultUnlocked() {
        case .unreadable:
            return false
        case .missing:
            return true
        case .loaded(var entries):
            guard let index = entries.firstIndex(where: { $0.sessionId == sessionId }) else { return true }
            guard entries[index].marker == marker else { return false }
            entries.remove(at: index)
            return persistEntriesUnlocked(entries)
        }
    }

    private func entriesFromLoadResult(_ result: LoadResult) -> [PendingTurnRecoveryEntry] {
        switch result {
        case .missing:
            return []
        case .loaded(let entries):
            return entries
        case .unreadable:
            return []
        }
    }

    private struct Envelope: Codable {
        var version: Int = 1
        var entries: [PendingTurnRecoveryEntry]
    }

    private func loadResultUnlocked() -> LoadResult {
        var dirIsDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &dirIsDir), dirIsDir.boolValue else {
            return .missing
        }
        guard let dirFD = openVerifiedDirectoryFD() else {
            return .unreadable("state_dir")
        }
        defer { close(dirFD) }
        var st = stat()
        let statRC = fstatat(dirFD, Self.fileName, &st, AT_SYMLINK_NOFOLLOW)
        if statRC != 0 {
            if errno == ENOENT { return .missing }
            return .unreadable("stat errno=\(errno)")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == geteuid(),
              st.st_nlink == 1 else {
            return .unreadable("unsafe file type or ownership")
        }
        guard let loaded = SecureFileSupport.readBoundedRegularFile(
            dirFD: dirFD,
            name: Self.fileName,
            maxBytes: Self.maxFileBytes,
            requireSingleLink: true
        ) else {
            return .unreadable("read failed")
        }
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: loaded.data) else {
            StderrLog.write("pending-turn-isolation.json ignored (corrupt json)")
            return .unreadable("corrupt json")
        }
        guard envelope.version == 1 else {
            StderrLog.write("pending-turn-isolation.json ignored (unsupported version)")
            return .unreadable("unsupported version")
        }
        return .loaded(envelope.entries.filter { !$0.sessionId.isEmpty && !$0.marker.chatUUID.isEmpty })
    }

    private func persistEntriesUnlocked(_ entries: [PendingTurnRecoveryEntry]) -> Bool {
        guard let dirFD = openVerifiedDirectoryFD(createMissing: true) else { return false }
        defer { close(dirFD) }
        if entries.isEmpty {
            var existing = stat()
            if fstatat(dirFD, Self.fileName, &existing, AT_SYMLINK_NOFOLLOW) == 0 {
                guard SecureFileSupport.unlinkSingleLinkRegularFile(dirFD: dirFD, name: Self.fileName) else {
                    return false
                }
            } else if errno != ENOENT {
                return false
            }
            return fsyncDirectory(dirFD)
        }
        let envelope = Envelope(entries: entries.sorted { $0.sessionId < $1.sessionId })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let payload = try? encoder.encode(envelope) else { return false }
        guard payload.count <= Self.maxFileBytes else {
            StderrLog.write("pending-turn-isolation.json would exceed byte cap count=\(payload.count)")
            return false
        }
        let tempName = ".\(Self.fileName).tmp.\(getpid()).\(UUID().uuidString)"
        let flags = O_WRONLY | O_CREAT | O_EXCL | O_TRUNC
        let opened = SecureFileSupport.openSingleLinkRegularFile(
            dirFD: dirFD,
            name: tempName,
            flags: flags,
            mode: 0o600,
            enforceMode0600: true
        )
        guard opened.fd >= 0 else { return false }
        let fd = opened.fd
        defer { close(fd) }
        guard BridgeLogStore.writeAll(fd: fd, data: payload), fsync(fd) == 0 else {
            _ = SecureFileSupport.unlinkSingleLinkRegularFile(dirFD: dirFD, name: tempName)
            return false
        }
        var existing = stat()
        if fstatat(dirFD, Self.fileName, &existing, AT_SYMLINK_NOFOLLOW) == 0 {
            guard (existing.st_mode & S_IFMT) == S_IFREG,
                  existing.st_uid == geteuid(),
                  existing.st_nlink == 1 else {
                _ = SecureFileSupport.unlinkSingleLinkRegularFile(dirFD: dirFD, name: tempName)
                return false
            }
        } else if errno != ENOENT {
            _ = SecureFileSupport.unlinkSingleLinkRegularFile(dirFD: dirFD, name: tempName)
            return false
        }
        guard renameat(dirFD, tempName, dirFD, Self.fileName) == 0 else {
            _ = SecureFileSupport.unlinkSingleLinkRegularFile(dirFD: dirFD, name: tempName)
            return false
        }
        return fsyncDirectory(dirFD)
    }

    private func fsyncDirectory(_ dirFD: Int32) -> Bool {
        #if os(macOS)
        return fsync(dirFD) == 0
        #else
        return fsync(dirFD) == 0
        #endif
    }

    private func withSidecarFileLock<R>(_ body: () -> R) -> R? {
        lock.lock()
        defer { lock.unlock() }
        guard let dirFD = openVerifiedDirectoryFD(createMissing: true) else { return nil }
        defer { close(dirFD) }
        let opened = SecureFileSupport.openSingleLinkRegularFile(
            dirFD: dirFD,
            name: Self.lockFileName,
            flags: O_RDWR | O_CREAT,
            mode: 0o600,
            enforceMode0600: true
        )
        guard opened.fd >= 0 else { return nil }
        let lockFD = opened.fd
        defer {
            _ = flock(lockFD, LOCK_UN)
            close(lockFD)
        }
        while flock(lockFD, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            return nil
        }
        return body()
    }

    private func openVerifiedDirectoryFD(createMissing: Bool = false) -> Int32? {
        BridgeLogStore.openSecureDirectoryFD(
            directory.path,
            enforceLeafMode0700: false,
            createMissing: createMissing,
            fchmodIfNeeded: false
        )
    }
}