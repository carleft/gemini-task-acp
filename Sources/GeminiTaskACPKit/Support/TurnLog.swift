import Darwin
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
    private var lastTurnGeneration: UInt64 = 0
    private var lastTurnIdentity: (dev: dev_t, ino: ino_t)?
    private var allowUnboundLastTurnWrite = false
    private var lastTurnPublishDisabled = false
    private var pendingFinalizeBeginPublication = false

    private struct SharedLastTurnSlot {
        var generation: UInt64
        var identity: (dev: dev_t, ino: ino_t)?
    }

    private static let sharedLastTurnGate = NSLock()
    private static var sharedLastTurnSlots: [String: SharedLastTurnSlot] = [:]

    init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        directory: String? = nil,
        fallbackStateDirectory: String? = nil
    ) {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        isoFormatter = formatter
        let overrideLog = RuntimeConfig.cleaned(environment["GEMINI_TASK_ACP_LOG"])
        let overrideDir = RuntimeConfig.cleaned(directory) ?? RuntimeConfig.cleaned(environment["GEMINI_TASK_ACP_LOG_DIR"])
        if let overrideDir {
            logDir = BridgeLogStore.normalizedPath(overrideDir)
        } else if let explicitState = RuntimeConfig.cleaned(environment["GEMINI_TASK_ACP_STATE_DIR"]) {
            logDir = BridgeLogStore.normalizedPath(explicitState)
        } else if let fallbackState = RuntimeConfig.cleaned(fallbackStateDirectory) {
            logDir = BridgeLogStore.normalizedPath(fallbackState)
        } else if overrideLog != nil,
                  RuntimeConfig.cleaned(environment["HOME"]) == nil {
            logDir = ""
        } else {
            logDir = BridgeLogStore.normalizedPath(
                RuntimeConfig.stateDirectory(environment: environment).path
            )
        }
        if let overrideLog {
            path = BridgeLogStore.normalizedPath(overrideLog)
        } else {
            path = (logDir as NSString).appendingPathComponent("last-turn.log")
        }
    }

    static func isManagedArchiveName(_ name: String) -> Bool {
        SecureFileSupport.isTimestampedArchiveName(name, suffix: ".log")
    }

    static func isManagedArchiveFile(dirFD: Int32, name: String) -> Bool {
        guard isManagedArchiveName(name) else { return false }
        guard let prefix = SecureFileSupport.readRegularFilePrefix(dirFD: dirFD, name: name) else {
            return false
        }
        return SecureFileSupport.isTurnLogArchiveHeader(prefix)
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
        lastTurnGeneration = Self.claimLastTurnGeneration(for: path)
        lastTurnIdentity = nil
        allowUnboundLastTurnWrite = true
        lastTurnPublishDisabled = false
        let shortId = Self.shortTurnId(turnId)
        currentTurnId = shortId
        let stamp = Self.archiveStamp(turnStartedAt ?? Date())
        let turnsDir = (logDir as NSString).appendingPathComponent("turns")
        if !logDir.isEmpty,
           BridgeLogStore.ensureSecureDirectory(logDir, enforceLeafMode0700: false) {
            archivePath = (turnsDir as NSString).appendingPathComponent("\(stamp)-\(shortId).log")
        } else {
            archivePath = ""
        }
        let rawLen = rawPromptLen ?? prompt.count
        var fields = "session/prompt pid=\(getpid()) sessionId=\(sessionId) chatUUID=\(chatUUID) rawPromptLen=\(rawLen) promptLen=\(prompt.count)"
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
        if batchDepth == 0 {
            finalizeBeginPublicationState()
        } else {
            pendingFinalizeBeginPublication = true
        }
        if !archivePath.isEmpty {
            pruneArchives()
        }
    }

    private func finalizeBeginPublicationState() {
        allowUnboundLastTurnWrite = false
        if lastTurnIdentity == nil {
            lastTurnPublishDisabled = true
        }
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
        if pendingFinalizeBeginPublication {
            finalizeBeginPublicationState()
            pendingFinalizeBeginPublication = false
        }

        if !archivePath.isEmpty, (pendingArchiveTruncate || !pendingArchiveLines.isEmpty) {
            let body = pendingArchiveLines.joined(separator: "\n") + (pendingArchiveLines.isEmpty ? "" : "\n")
            writeFile(path: archivePath, payload: Data(body.utf8), truncate: pendingArchiveTruncate)
        }
        pendingArchiveTruncate = false
        pendingArchiveLines.removeAll(keepingCapacity: false)
    }

    private static let lastTurnLockFileName = "last-turn.log.lock"

    private func rewriteLastTurn() {
        guard mayRewriteLastTurn() else { return }
        let body = lastTurnLines.joined(separator: "\n") + (lastTurnLines.isEmpty ? "" : "\n")
        _ = withLastTurnPublishLock {
            guard mayRewriteLastTurn() else { return }
            if publishAtomicLastTurn(payload: Data(body.utf8)) {
                bindSharedLastTurnIdentityFromPublished()
            }
        }
    }

    private func withLastTurnPublishLock<R>(_ body: () throws -> R) rethrows -> R? {
        let dir = (path as NSString).deletingLastPathComponent
        let logName = (path as NSString).lastPathComponent
        guard !logName.isEmpty,
              let dirFD = BridgeLogStore.openSecureDirectoryFD(dir, enforceLeafMode0700: false) else {
            return nil
        }
        defer { close(dirFD) }
        let opened = SecureFileSupport.openSingleLinkRegularFile(
            dirFD: dirFD,
            name: Self.lastTurnLockFileName,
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
        return try body()
    }

    @discardableResult
    private func publishAtomicLastTurn(payload: Data) -> Bool {
        let dir = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        guard !name.isEmpty,
              let dirFD = BridgeLogStore.openSecureDirectoryFD(dir, enforceLeafMode0700: false) else {
            return false
        }
        defer { close(dirFD) }
        return publishAtomicRegularFile(dirFD: dirFD, name: name, payload: payload, capturePublishedIdentity: true)
    }

    private func bindSharedLastTurnIdentityFromPublished() {
        guard let identity = lastTurnIdentity else { return }
        Self.sharedLastTurnGate.lock()
        if var slot = Self.sharedLastTurnSlots[path], slot.generation == lastTurnGeneration {
            slot.identity = identity
            Self.sharedLastTurnSlots[path] = slot
        }
        Self.sharedLastTurnGate.unlock()
    }

    private func mayRewriteLastTurn() -> Bool {
        guard mayWriteLastTurn() else { return false }
        return onDiskLastTurnMatchesBoundIdentity()
    }

    private func onDiskLastTurnMatchesBoundIdentity() -> Bool {
        guard let expected = lastTurnIdentity else {
            return allowUnboundLastTurnWrite
        }
        guard let onDisk = statLastTurnIdentity(path: path) else { return false }
        return onDisk.dev == expected.dev && onDisk.ino == expected.ino
    }

    private func matchesBoundLastTurnIdentity(st: stat) -> Bool {
        guard let expected = lastTurnIdentity else {
            return allowUnboundLastTurnWrite
        }
        return st.st_dev == expected.dev && st.st_ino == expected.ino
    }

    private func appendLastTurn(_ stamped: String) {
        guard mayWriteLastTurn() else { return }
        let payload = Data((stamped + "\n").utf8)
        let dir = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        guard let dirFD = BridgeLogStore.openSecureDirectoryFD(dir, enforceLeafMode0700: false) else {
            return
        }
        defer { close(dirFD) }

        var st = stat()
        if fstatat(dirFD, name, &st, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT {
                rewriteLastTurn()
            }
            return
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            return
        }
        guard matchesBoundLastTurnIdentity(st: st) else { return }
        if needsLastTurnNewlineRepair(dirFD: dirFD, name: name) {
            rewriteLastTurn()
            return
        }
        if !appendSecure(dirFD: dirFD, name: name, payload: payload, expectedIdentity: lastTurnIdentity) {
            rewriteLastTurn()
        }
    }

    private func needsLastTurnNewlineRepair(dirFD: Int32, name: String) -> Bool {
        let fd = openat(dirFD, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return false }
        let size = st.st_size
        guard size > 0 else { return false }
        var tail: UInt8 = 0
        let n = pread(fd, &tail, 1, size - 1)
        guard n == 1 else { return true }
        return tail != 0x0A
    }

    private func writeFile(path: String, payload: Data, truncate: Bool) {
        let dir = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        guard let dirFD = BridgeLogStore.openSecureDirectoryFD(dir, enforceLeafMode0700: false) else {
            return
        }
        defer { close(dirFD) }

        if truncate {
            writeAtomicSecure(dirFD: dirFD, name: name, payload: payload)
            return
        }
        var st = stat()
        if fstatat(dirFD, name, &st, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT {
                writeAtomicSecure(dirFD: dirFD, name: name, payload: payload)
            }
            return
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return }
        _ = appendSecure(dirFD: dirFD, name: name, payload: payload)
    }

    private func writeAtomicSecure(path: String, payload: Data, enforceDirMode0700: Bool) {
        let dir = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        guard !name.isEmpty,
              let dirFD = BridgeLogStore.openSecureDirectoryFD(dir, enforceLeafMode0700: enforceDirMode0700) else {
            return
        }
        defer { close(dirFD) }
        writeAtomicSecure(dirFD: dirFD, name: name, payload: payload)
    }

    private func writeAtomicSecure(dirFD: Int32, name: String, payload: Data) {
        _ = publishAtomicRegularFile(dirFD: dirFD, name: name, payload: payload, capturePublishedIdentity: false)
    }

    @discardableResult
    private func publishAtomicRegularFile(
        dirFD: Int32,
        name: String,
        payload: Data,
        capturePublishedIdentity: Bool
    ) -> Bool {
        var existing = stat()
        if fstatat(dirFD, name, &existing, AT_SYMLINK_NOFOLLOW) == 0 {
            if (existing.st_mode & S_IFMT) != S_IFREG || existing.st_uid != geteuid() {
                return false
            }
        }
        let tempName = "\(name).tmp.\(getpid()).\(UUID().uuidString)"
        let fd = openat(dirFD, tempName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        var closed = false
        defer {
            if !closed { close(fd) }
        }
        guard fchmod(fd, 0o600) == 0,
              BridgeLogStore.writeAll(fd: fd, data: payload),
              fsync(fd) == 0 else {
            _ = unlinkat(dirFD, tempName, 0)
            return false
        }
        var publishedStat = stat()
        let capturedIdentity: (dev: dev_t, ino: ino_t)?
        if capturePublishedIdentity {
            guard fstat(fd, &publishedStat) == 0 else {
                _ = unlinkat(dirFD, tempName, 0)
                return false
            }
            capturedIdentity = (publishedStat.st_dev, publishedStat.st_ino)
        } else {
            capturedIdentity = nil
        }
        close(fd)
        closed = true
        guard renameat(dirFD, tempName, dirFD, name) == 0 else {
            _ = unlinkat(dirFD, tempName, 0)
            return false
        }
        if let capturedIdentity {
            lastTurnIdentity = capturedIdentity
        }
        return true
    }

    private func appendSecure(
        dirFD: Int32,
        name: String,
        payload: Data,
        expectedIdentity: (dev: dev_t, ino: ino_t)? = nil
    ) -> Bool {
        let fd = openat(dirFD, name, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == geteuid(),
              st.st_nlink == 1 else { return false }
        if let expectedIdentity, (st.st_dev, st.st_ino) != expectedIdentity { return false }
        _ = fchmod(fd, 0o600)
        guard BridgeLogStore.writeAll(fd: fd, data: payload) else { return false }
        _ = fsync(fd)
        return true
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
        if line.contains("compact_skipped") { return true }
        if line.contains("submit_timeout_snapshot") { return true }
        if line.contains("failed_turn_retry") { return true }
        return false
    }

    private func pruneArchives() {
        guard !logDir.isEmpty,
              let parentFD = BridgeLogStore.openSecureDirectoryFD(
            logDir,
            enforceLeafMode0700: false,
            createMissing: false
        ) else {
            return
        }
        defer { close(parentFD) }

        let turnsFD = openat(parentFD, "turns", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard turnsFD >= 0 else { return }
        let scanFD = fcntl(turnsFD, F_DUPFD_CLOEXEC, 0)
        guard scanFD >= 0 else {
            close(turnsFD)
            return
        }
        guard let dir = fdopendir(scanFD) else {
            close(scanFD)
            close(turnsFD)
            return
        }
        defer {
            closedir(dir)
            close(turnsFD)
        }

        var logs: [String] = []
        while let entry = readdir(dir) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { cstr in
                    String(cString: cstr)
                }
            }
            guard Self.isManagedArchiveFile(dirFD: turnsFD, name: name) else { continue }
            logs.append(name)
        }
        logs.sort()
        guard logs.count > archiveKeep else { return }
        for name in logs.prefix(logs.count - archiveKeep) {
            _ = SecureFileSupport.unlinkSingleLinkRegularFile(dirFD: turnsFD, name: name)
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
        BoundedTime.logSeconds(value)
    }

    private static func claimLastTurnGeneration(for path: String) -> UInt64 {
        sharedLastTurnGate.lock()
        defer { sharedLastTurnGate.unlock() }
        var slot = sharedLastTurnSlots[path] ?? SharedLastTurnSlot(generation: 0, identity: nil)
        slot.generation &+= 1
        slot.identity = nil
        sharedLastTurnSlots[path] = slot
        return slot.generation
    }

    private func bindSharedLastTurnIdentity() {
        guard let identity = statLastTurnIdentity(path: path) else {
            lastTurnIdentity = nil
            Self.sharedLastTurnGate.lock()
            if var slot = Self.sharedLastTurnSlots[path], slot.generation == lastTurnGeneration {
                slot.identity = nil
                Self.sharedLastTurnSlots[path] = slot
            }
            Self.sharedLastTurnGate.unlock()
            return
        }
        lastTurnIdentity = identity
        Self.sharedLastTurnGate.lock()
        if var slot = Self.sharedLastTurnSlots[path], slot.generation == lastTurnGeneration {
            slot.identity = identity
            Self.sharedLastTurnSlots[path] = slot
        }
        Self.sharedLastTurnGate.unlock()
    }

    private func mayWriteLastTurn() -> Bool {
        if lastTurnPublishDisabled { return false }
        guard lastTurnGeneration > 0 else {
            return allowUnboundLastTurnWrite
        }
        Self.sharedLastTurnGate.lock()
        defer { Self.sharedLastTurnGate.unlock() }
        guard let slot = Self.sharedLastTurnSlots[path], slot.generation == lastTurnGeneration else {
            return false
        }
        guard let expected = lastTurnIdentity else {
            return allowUnboundLastTurnWrite && slot.identity == nil
        }
        guard let current = slot.identity else { return false }
        return current.dev == expected.dev && current.ino == expected.ino
    }

    private func statLastTurnIdentity(path: String) -> (dev: dev_t, ino: ino_t)? {
        let dir = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        guard let dirFD = BridgeLogStore.openSecureDirectoryFD(dir, enforceLeafMode0700: false, createMissing: false) else {
            return nil
        }
        defer { close(dirFD) }
        var st = stat()
        guard fstatat(dirFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0,
              (st.st_mode & S_IFMT) == S_IFREG else {
            return nil
        }
        return (st.st_dev, st.st_ino)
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
