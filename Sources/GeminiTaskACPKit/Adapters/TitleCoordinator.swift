import AppKit
import Foundation

/// Sidebar title sync for one ACP server.
/// Epochs come from a process-wide counter so closing and resuming a session
/// cannot reuse a number that an in-flight rename still holds.
/// A nil external source means the active client has no title database.
final class TitleCoordinator {
    enum ExplicitTitleResult {
        case rename(String)
        case skip(String)
    }

    private let sessions: SessionStore
    private let driver: AgentDriver
    private let mock: Bool
    private let lock = NSLock()
    /// Physical sidebar renames run one at a time, in the order they were accepted.
    private let renameQueue = DispatchQueue(label: "gemini-task-acp.rename")
    private var clientTitle = ""
    private var clientName = ""
    private var adapter: ClientAdapter = GenericClientAdapter()
    private var externalSource: ExternalTitleSource?
    private var syncEpoch: [String: Int] = [:]
    private var nextEpoch = 0
    private var watcherLastAttemptedTitle: [String: String] = [:]
    private var explicitRenameInFlight: Set<String> = []
    /// Monotonic token for an in-flight explicit rename. Closed sessions drop their entry.
    private var nextExplicitGeneration = 0
    private var explicitTokens: [String: Int] = [:]
    private var closedSessions: Set<String> = []
    private var retryTokens: [String: UUID] = [:]
    private var retryDelays: [String: TimeInterval] = [:]
    private var retryLogged: Set<String> = []
    private var pendingRetryBodies: [String: () -> Void] = [:]
    private var stopped = false
    /// Bumped under `lock` on every `configure` so an older call cannot install its watcher.
    private var configureGeneration: UInt64 = 0
    private var isRenameBlocked: () -> Bool = { false }
    private var noteLine: (String) -> Void = { StderrLog.write($0) }
    private var allowBackgroundAutoRename: () -> Bool = TitleCoordinator.defaultAllowBackgroundAutoRename
    private var isGeminiFrontmost: () -> Bool = TitleCoordinator.defaultIsGeminiFrontmost
    private var geminiIsRunning: () -> Bool = TitleCoordinator.defaultGeminiIsRunning

    init(sessions: SessionStore, driver: AgentDriver, mock: Bool) {
        self.sessions = sessions
        self.driver = driver
        self.mock = mock
        // Fake drivers used by unit tests never touch Gemini AX, so they must not
        // inherit the live background-rename focus gate or query the running app.
        if !(driver is LiveGeminiAXDriver) {
            allowBackgroundAutoRename = { true }
        }
    }

    /// Unit tests can inject background-rename policy without env vars.
    func configureBackgroundRename(
        allowBackgroundAutoRename: (() -> Bool)? = nil,
        isGeminiFrontmost: (() -> Bool)? = nil,
        geminiIsRunning: (() -> Bool)? = nil
    ) {
        if let allowBackgroundAutoRename {
            self.allowBackgroundAutoRename = allowBackgroundAutoRename
        }
        if let isGeminiFrontmost {
            self.isGeminiFrontmost = isGeminiFrontmost
        }
        if let geminiIsRunning {
            self.geminiIsRunning = geminiIsRunning
        }
    }

    private static func defaultAllowBackgroundAutoRename() -> Bool {
        let raw = ProcessInfo.processInfo.environment["GEMINI_TASK_ACP_AUTO_RENAME"]?.lowercased() ?? ""
        switch raw {
        case "1", "true", "yes", "on":
            return true
        default:
            return false
        }
    }

    private static func defaultIsGeminiFrontmost() -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication else { return false }
        return front.bundleIdentifier == GeminiAX.bundleID
    }

    private static func defaultGeminiIsRunning() -> Bool {
        GeminiAX.runningApplication() != nil
    }

    private func shouldAllowBackgroundRename() -> Bool {
        if allowBackgroundAutoRename() { return true }
        if isGeminiFrontmost() { return true }
        if !geminiIsRunning() { return true }
        return false
    }

    deinit {
        externalSource?.stopWatching()
    }

    func bind(isRenameBlocked: @escaping () -> Bool, note: @escaping (String) -> Void) {
        self.isRenameBlocked = isRenameBlocked
        self.noteLine = note
    }

    var adapterID: String {
        lock.lock()
        defer { lock.unlock() }
        return adapter.id
    }

    func updateClient(title: String, name: String) {
        lock.lock()
        clientTitle = title
        clientName = name
        lock.unlock()
    }

    func configure(adapter: ClientAdapter) {
        let previous: ExternalTitleSource?
        let generation: UInt64
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        configureGeneration &+= 1
        generation = configureGeneration
        self.adapter = adapter
        previous = externalSource
        externalSource = nil
        lock.unlock()
        previous?.stopWatching()
        let source = adapter.makeExternalTitleSource(
            environment: ProcessInfo.processInfo.environment,
            homeDirectory: NSHomeDirectory()
        )
        lock.lock()
        if stopped || configureGeneration != generation {
            lock.unlock()
            source?.stopWatching()
            return
        }
        externalSource = source
        lock.unlock()
        source?.startWatching { [weak self] in
            self?.scheduleExternalSweep()
        }
        lock.lock()
        let drop = stopped || configureGeneration != generation
        if drop && configureGeneration == generation {
            externalSource = nil
        }
        lock.unlock()
        if drop {
            source?.stopWatching()
        }
    }

    func stop() {
        let source: ExternalTitleSource?
        lock.lock()
        stopped = true
        source = externalSource
        externalSource = nil
        lock.unlock()
        source?.stopWatching()
    }

    func sessionClosed(_ sessionId: String) {
        lock.lock()
        closedSessions.insert(sessionId)
        syncEpoch[sessionId] = nil
        watcherLastAttemptedTitle[sessionId] = nil
        explicitRenameInFlight.remove(sessionId)
        explicitTokens[sessionId] = nil
        retryTokens[sessionId] = nil
        retryDelays[sessionId] = nil
        retryLogged.remove(sessionId)
        pendingRetryBodies[sessionId] = nil
        lock.unlock()
    }

    func sessionResumed(_ sessionId: String) {
        lock.lock()
        closedSessions.remove(sessionId)
        lock.unlock()
    }

    func isClosed(_ sessionId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return closedSessions.contains(sessionId)
    }

    func hasTitleSyncState(_ sessionId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return syncEpoch[sessionId] != nil || watcherLastAttemptedTitle[sessionId] != nil
    }

    func isFolderlessSession(_ cwd: String) -> Bool {
        adapterSnapshot().isFolderlessSession(
            cwd: cwd,
            environment: ProcessInfo.processInfo.environment,
            home: NSHomeDirectory()
        )
    }

    func promptSummary(_ prompt: String, limit: Int = 24) -> String {
        adapterSnapshot().extractPromptSummary(prompt, limit: limit)
    }

    func captureMetadata(environment: [String: String], params: [String: Any]) -> [String: String] {
        let source = sourceSnapshot()
        return source?.captureMetadata(environment: environment, params: params) ?? [:]
    }

    /// Prefix for this session. `remember` writes a newly resolved mark onto the record.
    func stickyPrefix(record: SessionRecord, prompt: String, remember: Bool) -> TitlePrefix.Choice {
        let resolved = resolveSticky(record: record, prompt: prompt)
        if remember, !resolved.remember.isEmpty {
            sessions.mutate(record.sessionId) { stored in
                if stored.titlePrefix.isEmpty {
                    stored.titlePrefix = resolved.remember
                }
            }
        }
        return resolved.choice
    }

    /// The mark to store on the session, without writing it. Empty when nothing new should be kept.
    func rememberedPrefix(record: SessionRecord, prompt: String) -> String {
        resolveSticky(record: record, prompt: prompt).remember
    }

    func handleExplicitTitle(sessionId: String, rawTitle: String) -> ExplicitTitleResult {
        guard let record = sessions.get(sessionId) else {
            return .skip(rawTitle)
        }
        if isClosed(sessionId) {
            return .skip(displayedTitle(record, fallback: rawTitle))
        }
        let decision = TitleSync.step(
            prefix: stickyPrefix(record: record, prompt: rawTitle, remember: false),
            pushed: rawTitle,
            read: .unavailable,
            prompt: record.titleSeed,
            lastSyncedTitle: record.lastSyncedTitle,
            rechecksLeft: 0
        )
        switch decision {
        case .rename(let title, _):
            guard let begun = beginExplicitRename(sessionId) else {
                return .skip(displayedTitle(record, fallback: rawTitle))
            }
            DispatchQueue.global(qos: .utility).async { [weak self] in
                self?.syncTitle(
                    sessionId: sessionId,
                    prompt: record.titleSeed,
                    pushed: rawTitle,
                    rechecksLeft: 0,
                    epoch: begun.epoch,
                    fromWatcher: false,
                    explicitToken: begun.token
                )
            }
            return .rename(title)
        case .skip(let reason):
            note("rename skipped reason=\(reason)")
            return .skip(displayedTitle(record, fallback: rawTitle))
        case .recheck:
            // An explicit title is applied or skipped. `step` does not recheck it.
            return .skip(displayedTitle(record, fallback: rawTitle))
        }
    }

    func schedulePostTurnSync(sessionId: String, prompt: String) {
        guard let epoch = beginPostTurnSync(sessionId) else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.syncTitle(
                sessionId: sessionId,
                prompt: prompt,
                pushed: nil,
                rechecksLeft: TitleSync.maxPlaceholderRechecks,
                epoch: epoch,
                fromWatcher: false,
                explicitToken: 0
            )
        }
    }

    /// Hops off `turnQueue` and off the file watcher's queue before any SQLite read.
    func checkExternalTitleAsync(sessionId: String) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.checkExternalTitle(sessionId: sessionId)
        }
    }

    /// Wakes rename retries that were waiting out a submit or an approval.
    func renameMayProceed() {
        let fires: [() -> Void]
        lock.lock()
        fires = Array(pendingRetryBodies.values)
        pendingRetryBodies.removeAll()
        lock.unlock()
        for fire in fires {
            DispatchQueue.global(qos: .utility).async(execute: fire)
        }
    }

    private func displayedTitle(_ record: SessionRecord, fallback: String) -> String {
        let current = record.lastSyncedTitle.isEmpty ? record.title : record.lastSyncedTitle
        return current.isEmpty ? fallback : current
    }

    private func scheduleExternalSweep() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let halted = self.stopped
            self.lock.unlock()
            if halted { return }
            for record in self.sessions.all() {
                if record.t3ThreadID.isEmpty { continue }
                if self.isClosed(record.sessionId) { continue }
                self.checkExternalTitle(sessionId: record.sessionId)
            }
        }
    }

    private func checkExternalTitle(sessionId: String) {
        if isClosed(sessionId) || isExplicitRenameInFlight(sessionId) { return }
        guard sourceSnapshot() != nil else { return }
        guard let record = sessions.get(sessionId), !record.chatUUID.isEmpty else { return }
        guard !record.t3ThreadID.isEmpty else { return }
        let read = readExternal(record)
        guard case .title = read else { return }
        let decision = TitleSync.step(
            prefix: stickyPrefix(record: record, prompt: record.titleSeed, remember: false),
            pushed: nil,
            read: read,
            prompt: record.titleSeed,
            lastSyncedTitle: record.lastSyncedTitle,
            rechecksLeft: 0
        )
        guard case .rename(let desired, _) = decision else { return }
        guard let epoch = claimAndBumpIfOpen(sessionId, desired: desired) else { return }
        syncTitle(
            sessionId: sessionId,
            prompt: record.titleSeed,
            pushed: nil,
            rechecksLeft: 0,
            epoch: epoch,
            fromWatcher: true,
            explicitToken: 0
        )
    }

    private func syncTitle(
        sessionId: String,
        prompt: String,
        pushed: String?,
        rechecksLeft: Int,
        epoch: Int,
        fromWatcher: Bool,
        explicitToken: Int
    ) {
        if isStopped() {
            if fromWatcher { clearWatcherAttempt(sessionId) }
            finishExplicit(sessionId, explicitToken)
            return
        }
        if isClosed(sessionId) {
            finishExplicit(sessionId, explicitToken)
            return
        }
        if fromWatcher && isExplicitRenameInFlight(sessionId) {
            clearWatcherAttempt(sessionId)
            return
        }
        guard epochCurrent(sessionId, epoch) else {
            finishExplicit(sessionId, explicitToken)
            return
        }
        if !mock && isRenameBlocked() {
            scheduleBlockedRetry(
                sessionId: sessionId,
                prompt: prompt,
                pushed: pushed,
                rechecksLeft: rechecksLeft,
                epoch: epoch,
                fromWatcher: fromWatcher,
                explicitToken: explicitToken
            )
            return
        }
        clearRetryBackoff(sessionId)
        guard let record = sessions.get(sessionId), !record.chatUUID.isEmpty else {
            if !fromWatcher {
                note("rename skipped reason=no-chat")
            }
            finishExplicit(sessionId, explicitToken)
            return
        }
        let bodyPrompt = record.titleSeed.isEmpty ? prompt : record.titleSeed
        let read: TitleSync.Read = pushed == nil ? readExternal(record) : .unavailable
        if fromWatcher && pushed == nil {
            guard case .title = read else {
                clearWatcherAttempt(sessionId)
                finishExplicit(sessionId, explicitToken)
                return
            }
        }
        let decision = TitleSync.step(
            prefix: stickyPrefix(record: record, prompt: prompt, remember: !fromWatcher),
            pushed: pushed,
            read: read,
            prompt: bodyPrompt,
            lastSyncedTitle: record.lastSyncedTitle,
            rechecksLeft: rechecksLeft
        )
        switch decision {
        case .recheck:
            if isStopped() {
                finishExplicit(sessionId, explicitToken)
                return
            }
            let reason = read == .busy ? "busy" : "placeholder"
            note("rename recheck reason=\(reason) session=\(sessionId)")
            let delay = TitleSync.placeholderRetryDelay
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.syncTitle(
                    sessionId: sessionId,
                    prompt: prompt,
                    pushed: nil,
                    rechecksLeft: rechecksLeft - 1,
                    epoch: epoch,
                    fromWatcher: false,
                    explicitToken: explicitToken
                )
            }
        case .skip(let reason):
            if !fromWatcher {
                note("rename skipped reason=\(reason)")
            }
            finishExplicit(sessionId, explicitToken)
        case .rename(let title, let source):
            guard sessions.get(sessionId)?.lastSyncedTitle != title else {
                if !fromWatcher {
                    note("rename skipped reason=unchanged")
                }
                finishExplicit(sessionId, explicitToken)
                return
            }
            if explicitToken == 0, !shouldAllowBackgroundRename() {
                if fromWatcher {
                    clearWatcherAttempt(sessionId)
                } else {
                    note("rename skipped reason=background-guard")
                }
                finishExplicit(sessionId, explicitToken)
                return
            }
            if isStopped() {
                if fromWatcher { clearWatcherAttempt(sessionId) }
                finishExplicit(sessionId, explicitToken)
                return
            }
            let chatUUID = record.chatUUID
            renameQueue.async { [weak self] in
                self?.performRename(
                    sessionId: sessionId,
                    chatUUID: chatUUID,
                    title: title,
                    source: source,
                    epoch: epoch,
                    fromWatcher: fromWatcher,
                    explicitToken: explicitToken
                )
            }
        }
    }

    /// Re-checks close, epoch, and explicit precedence on the rename queue, then renames.
    private func performRename(
        sessionId: String,
        chatUUID: String,
        title: String,
        source: String,
        epoch: Int,
        fromWatcher: Bool,
        explicitToken: Int
    ) {
        guard !isStopped() else {
            if fromWatcher { clearWatcherAttempt(sessionId) }
            finishExplicit(sessionId, explicitToken)
            return
        }
        guard renameStillCurrent(sessionId: sessionId, epoch: epoch, fromWatcher: fromWatcher, explicitToken: explicitToken) else {
            finishExplicit(sessionId, explicitToken)
            return
        }
        let ok = driver.renameConversation(chatUUID: chatUUID, title: title)
        guard !isStopped() else {
            if fromWatcher { clearWatcherAttempt(sessionId) }
            finishExplicit(sessionId, explicitToken)
            return
        }
        guard renameStillCurrent(sessionId: sessionId, epoch: epoch, fromWatcher: fromWatcher, explicitToken: explicitToken) else {
            note("rename skipped reason=stale")
            finishExplicit(sessionId, explicitToken)
            return
        }
        if ok {
            clearWatcherAttempt(sessionId)
            sessions.mutate(sessionId) { stored in
                stored.title = title
                stored.lastSyncedTitle = title
                stored.renamed = true
                stored.updatedAt = Date().timeIntervalSince1970
            }
            note("rename applied chat=\(chatUUID) source=\(source) titleLen=\(title.count)")
        } else {
            if fromWatcher {
                clearWatcherAttempt(sessionId)
            }
            let detail = driver.renameFailure()
            note("rename failed reason=\(detail.isEmpty ? "unknown" : detail)")
        }
        finishExplicit(sessionId, explicitToken)
    }

    /// `false` drops the physical rename. A watcher attempt that lost the race can be retried.
    private func renameStillCurrent(
        sessionId: String,
        epoch: Int,
        fromWatcher: Bool,
        explicitToken: Int
    ) -> Bool {
        let closed = isClosed(sessionId)
        let current = epochCurrent(sessionId, epoch)
        let preempted = explicitToken == 0 && isExplicitRenameInFlight(sessionId)
        if fromWatcher && (preempted || !current || closed) {
            clearWatcherAttempt(sessionId)
        }
        return !closed && current && !preempted
    }

    private func scheduleBlockedRetry(
        sessionId: String,
        prompt: String,
        pushed: String?,
        rechecksLeft: Int,
        epoch: Int,
        fromWatcher: Bool,
        explicitToken: Int
    ) {
        let token = UUID()
        let fire = { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let current = self.retryTokens[sessionId]
            if current == token {
                self.retryTokens[sessionId] = nil
                self.pendingRetryBodies[sessionId] = nil
            }
            self.lock.unlock()
            guard current == token else { return }
            self.syncTitle(
                sessionId: sessionId,
                prompt: prompt,
                pushed: pushed,
                rechecksLeft: rechecksLeft,
                epoch: epoch,
                fromWatcher: fromWatcher,
                explicitToken: explicitToken
            )
        }
        lock.lock()
        if stopped {
            lock.unlock()
            finishExplicit(sessionId, explicitToken)
            return
        }
        let open = !closedSessions.contains(sessionId) && syncEpoch[sessionId] == epoch
        var delay: TimeInterval = 0
        var shouldLog = false
        if open {
            let previous = retryDelays[sessionId] ?? 0.25
            let next = min(max(previous * 2, 0.5), 5)
            retryDelays[sessionId] = next
            delay = next
            shouldLog = retryLogged.insert(sessionId).inserted
            retryTokens[sessionId] = token
            pendingRetryBodies[sessionId] = fire
        }
        lock.unlock()
        guard open else { return }
        if shouldLog {
            note("rename deferred reason=submit-or-approval")
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: fire)
    }

    private func clearRetryBackoff(_ sessionId: String) {
        lock.lock()
        retryDelays[sessionId] = nil
        retryLogged.remove(sessionId)
        lock.unlock()
    }

    private func readExternal(_ record: SessionRecord) -> TitleSync.Read {
        guard let source = sourceSnapshot() else { return .unavailable }
        return source.readTitle(for: record, environment: ProcessInfo.processInfo.environment)
    }

    private func resolveSticky(
        record: SessionRecord,
        prompt: String
    ) -> (choice: TitlePrefix.Choice, remember: String) {
        let environment = ProcessInfo.processInfo.environment
        let (title, name) = clientSnapshot()
        let current = adapterSnapshot()
        if environment[TitlePrefix.environmentKey] != nil {
            return (
                current.resolveTitlePrefix(
                    environment: environment,
                    clientTitle: title,
                    clientName: name,
                    prompt: prompt
                ),
                ""
            )
        }
        if !record.titlePrefix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (.text(record.titlePrefix), "")
        }
        let choice = current.resolveTitlePrefix(
            environment: environment,
            clientTitle: title,
            clientName: name,
            prompt: prompt
        )
        if case .text(let mark) = choice, !mark.isEmpty {
            return (choice, mark)
        }
        return (choice, "")
    }

    private func adapterSnapshot() -> ClientAdapter {
        lock.lock()
        defer { lock.unlock() }
        return adapter
    }

    private func sourceSnapshot() -> ExternalTitleSource? {
        lock.lock()
        defer { lock.unlock() }
        return externalSource
    }

    private func clientSnapshot() -> (String, String) {
        lock.lock()
        defer { lock.unlock() }
        return (clientTitle, clientName)
    }

    /// Clears the watcher dedupe and takes the next epoch only while the session is open
    /// and no explicit rename is already in flight.
    private func beginPostTurnSync(_ sessionId: String) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        if closedSessions.contains(sessionId) || explicitRenameInFlight.contains(sessionId) {
            return nil
        }
        watcherLastAttemptedTitle[sessionId] = nil
        nextEpoch += 1
        syncEpoch[sessionId] = nextEpoch
        return nextEpoch
    }

    /// Claims a watcher rename and bumps the epoch without racing `sessionClosed`.
    private func claimAndBumpIfOpen(_ sessionId: String, desired: String) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        if closedSessions.contains(sessionId) || explicitRenameInFlight.contains(sessionId) { return nil }
        if watcherLastAttemptedTitle[sessionId] == desired { return nil }
        watcherLastAttemptedTitle[sessionId] = desired
        nextEpoch += 1
        syncEpoch[sessionId] = nextEpoch
        return nextEpoch
    }

    private func epochCurrent(_ sessionId: String, _ epoch: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return syncEpoch[sessionId] == epoch
    }

    /// Marks an explicit rename and bumps the epoch. A closed session is left untouched.
    private func beginExplicitRename(_ sessionId: String) -> (token: Int, epoch: Int)? {
        lock.lock()
        defer { lock.unlock() }
        if closedSessions.contains(sessionId) { return nil }
        nextExplicitGeneration += 1
        let token = nextExplicitGeneration
        explicitTokens[sessionId] = token
        explicitRenameInFlight.insert(sessionId)
        watcherLastAttemptedTitle[sessionId] = nil
        nextEpoch += 1
        syncEpoch[sessionId] = nextEpoch
        return (token, nextEpoch)
    }

    private func finishExplicit(_ sessionId: String, _ token: Int) {
        guard token > 0 else { return }
        lock.lock()
        if explicitTokens[sessionId] == token {
            explicitTokens[sessionId] = nil
            explicitRenameInFlight.remove(sessionId)
        }
        lock.unlock()
    }

    private func isExplicitRenameInFlight(_ sessionId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return explicitRenameInFlight.contains(sessionId)
    }

    private func clearWatcherAttempt(_ sessionId: String) {
        lock.lock()
        watcherLastAttemptedTitle[sessionId] = nil
        lock.unlock()
    }

    private func note(_ line: String) {
        noteLine(line)
    }

    private func isStopped() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }
}
