import Foundation

/// T3 Code client: scratch cwds, `<user_request>` summaries, and a read-only
/// watch of `userdata/statev2.sqlite`.
final class T3CodeClientAdapter: ClientAdapter {
    let id = "t3"

    func resolveTitlePrefix(
        environment: [String: String],
        clientTitle: String,
        clientName: String,
        prompt: String
    ) -> TitlePrefix.Choice {
        TitlePrefix.resolve(
            environment: environment,
            clientTitle: clientTitle,
            clientName: clientName,
            prompt: prompt
        )
    }

    func isFolderlessSession(cwd: String, environment: [String: String], home: String) -> Bool {
        Self.isScratchDirectory(cwd, home: home, environment: environment)
    }

    func extractPromptSummary(_ prompt: String, limit: Int) -> String {
        TitleSync.userRequestBody(prompt, limit: limit)
    }

    func isPromptEnvelope(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("[Working Directory:")
            || trimmed.hasPrefix("<t3_code_instructions>")
            || trimmed.hasPrefix("<user_request>") {
            return true
        }
        if trimmed.contains("<t3_code_instructions>") && trimmed.contains("</t3_code_instructions>") {
            return true
        }
        if trimmed.contains("<pull_request_linking>") && trimmed.contains("</pull_request_linking>") {
            return true
        }
        if trimmed.contains("<t3_context ") && trimmed.contains("</t3_context>") {
            return true
        }
        return false
    }

    func makeExternalTitleSource(environment: [String: String], homeDirectory: String) -> ExternalTitleSource? {
        T3SQLiteTitleSource(environment: environment, homeDirectory: homeDirectory)
    }

    func makeTurnPresenter(turnTag: String) -> TurnPresenter {
        T3CodeTurnPresenter(turnTag: turnTag)
    }

    /// `<T3CODE_HOME>/scratch` and its children. Other paths under `~/.t3` are real workspaces.
    static func isScratchDirectory(
        _ cwd: String,
        home: String = NSHomeDirectory(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard !cwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let t3Home = RuntimeConfig.cleaned(environment[TitleSync.homeEnvironmentKey])
            ?? (home as NSString).appendingPathComponent(".t3")
        let scratchRoot = FolderAuthResolver.canonical((t3Home as NSString).appendingPathComponent("scratch"))
        let target = FolderAuthResolver.canonical(cwd)
        return target == scratchRoot || target.hasPrefix(scratchRoot + "/")
    }
}

/// Read-only T3 thread titles. Owns the file watcher and never writes `~/.t3`.
final class T3SQLiteTitleSource: ExternalTitleSource {
    private let watcher = T3TitleFileWatcher()
    private let homeDirectory: String
    private let environment: [String: String]

    init(environment: [String: String], homeDirectory: String) {
        self.environment = environment
        self.homeDirectory = homeDirectory
    }

    func startWatching(onChange: @escaping () -> Void) {
        let path = TitleSync.databasePath(environment: environment, homeDirectory: homeDirectory)
        watcher.watch(databasePath: path, onChange: onChange)
    }

    func stopWatching() {
        watcher.stop()
    }

    /// Reads only the thread id stored on the session. A process-wide `T3CODE_THREAD_ID`
    /// must not rename a historical session that never captured one.
    func readTitle(for record: SessionRecord, environment: [String: String]) -> TitleSync.Read {
        let threadID = record.t3ThreadID
        guard !threadID.isEmpty else { return .unavailable }
        let path = TitleSync.databasePath(environment: environment, homeDirectory: homeDirectory)
        return T3ThreadTitleStore.read(threadID: threadID, databasePath: path)
    }

    /// `session/new` may fall back to `T3CODE_THREAD_ID`. `session/resume` must pass an
    /// environment without that key: a historical session only keeps a thread id that
    /// the resume params name explicitly.
    func captureMetadata(environment: [String: String], params: [String: Any]) -> [String: String] {
        let threadID = TitleSync.threadID(environment: environment, params: params)
        if threadID.isEmpty { return [:] }
        return ["t3ThreadID": threadID]
    }
}
