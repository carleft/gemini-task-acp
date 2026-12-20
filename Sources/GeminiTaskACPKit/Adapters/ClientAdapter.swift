import Foundation

/// Optional external title feed. Generic ACP clients leave this unimplemented
/// so the server never opens a client-specific database.
protocol ExternalTitleSource: AnyObject {
    func startWatching(onChange: @escaping () -> Void)
    func stopWatching()
    func readTitle(for record: SessionRecord, environment: [String: String]) -> TitleSync.Read
    func captureMetadata(environment: [String: String], params: [String: Any]) -> [String: String]
}

/// Per-client policy for folder auth, prompt summaries, and sidebar prefixes.
protocol ClientAdapter: AnyObject {
    var id: String { get }
    func resolveTitlePrefix(environment: [String: String], clientTitle: String, clientName: String, prompt: String) -> TitlePrefix.Choice
    func isFolderlessSession(cwd: String, environment: [String: String], home: String) -> Bool
    func extractPromptSummary(_ prompt: String, limit: Int) -> String
    func isPromptEnvelope(_ text: String) -> Bool
    func makeExternalTitleSource(environment: [String: String], homeDirectory: String) -> ExternalTitleSource?
    func makeTurnPresenter(turnTag: String) -> TurnPresenter
}

/// Default adapter for Zed, JetBrains, Neovim, and other non-T3 ACP clients.
/// Does not watch `~/.t3` and does not treat T3 XML as a prompt envelope.
final class GenericClientAdapter: ClientAdapter {
    let id = "generic"
    static let folderlessKey = "GEMINI_TASK_ACP_ALLOW_FOLDERLESS"
    static let scratchDirsKey = "GEMINI_TASK_ACP_SCRATCH_DIRS"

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
            prompt: prompt,
            sniffT3Prompt: false
        )
    }

    func isFolderlessSession(cwd: String, environment: [String: String], home: String) -> Bool {
        if Self.matchesScratchDirs(cwd, environment: environment) {
            return true
        }
        guard Self.isTruthy(environment[Self.folderlessKey]) else { return false }
        let folders = FolderAuthResolver.connectedFolders(home: home, environment: environment)
        return FolderAuthResolver.bestMount(cwd: cwd, folders: folders) == nil
    }

    func extractPromptSummary(_ prompt: String, limit: Int) -> String {
        TitlePrefix.promptSnippet(prompt, limit: limit)
    }

    func isPromptEnvelope(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[Working Directory:")
    }

    func makeExternalTitleSource(environment: [String: String], homeDirectory: String) -> ExternalTitleSource? {
        _ = environment
        _ = homeDirectory
        return nil
    }

    func makeTurnPresenter(turnTag: String) -> TurnPresenter {
        GenericTurnPresenter(turnTag: turnTag)
    }

    static func isTruthy(_ raw: String?) -> Bool {
        guard let value = RuntimeConfig.cleaned(raw)?.lowercased() else { return false }
        return value == "1" || value == "true" || value == "yes" || value == "on"
    }

    static func matchesScratchDirs(_ cwd: String, environment: [String: String]) -> Bool {
        guard let raw = RuntimeConfig.cleaned(environment[scratchDirsKey]) else { return false }
        let target = FolderAuthResolver.canonical(cwd)
        guard !target.isEmpty else { return false }
        for part in raw.split(separator: ":") {
            let entry = FolderAuthResolver.canonical(String(part))
            if entry.isEmpty { continue }
            if target == entry || target.hasPrefix(entry.hasSuffix("/") ? entry : entry + "/") {
                return true
            }
        }
        return false
    }
}

enum ClientAdapterRegistry {
    static let overrideKey = "GEMINI_TASK_ACP_CLIENT_ADAPTER"

    static func select(
        clientTitle: String,
        clientName: String,
        environment: [String: String]
    ) -> ClientAdapter {
        if let forced = explicitOverride(environment: environment) {
            if forced == "generic" { return GenericClientAdapter() }
            if forced == "t3" { return T3CodeClientAdapter() }
        }
        if matchesT3(title: clientTitle, name: clientName) {
            return T3CodeClientAdapter()
        }
        // An explicit editor name wins over inherited T3CODE_* variables.
        if isExplicitNonT3(title: clientTitle, name: clientName) {
            return GenericClientAdapter()
        }
        if hasT3Environment(environment) {
            return T3CodeClientAdapter()
        }
        return GenericClientAdapter()
    }

    /// `t3 code`, `t3code`, `t3-code`, `t3_code`, or a standalone `t3` token.
    /// `chat3`, `git3`, `chat3code`, and `git3-code` do not match.
    static func matchesT3(title: String, name: String) -> Bool {
        let blob = (title + "\n" + name).lowercased()
        if blob.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
        return blob.range(
            of: #"(?<![a-z0-9])t3(?:[\s\-_]?code)?(?![a-z0-9])"#,
            options: .regularExpression
        ) != nil
    }

    /// Initialize named a real client that is not T3. Empty and generic names stay unpinned.
    static func isExplicitNonT3(title: String, name: String) -> Bool {
        if matchesT3(title: title, name: name) { return false }
        return !TitlePrefix.isUnspecifiedClient(title: title, name: name)
    }

    /// `generic` or `t3` when the process asked for a specific adapter. Anything else is ignored.
    static func explicitOverride(environment: [String: String]) -> String? {
        guard let raw = RuntimeConfig.cleaned(environment[overrideKey])?.lowercased() else { return nil }
        if raw == "generic" || raw == "t3" { return raw }
        return nil
    }

    /// Moves an unknown client onto the T3 adapter when `session/new` or the prompt
    /// identifies T3. A named non-T3 client stays pinned, even when the prompt quotes
    /// T3 instructions or the process inherited `T3CODE_*`.
    static func upgradeIfNeeded(
        currentID: String,
        environment: [String: String],
        params: [String: Any],
        prompt: String,
        overrideLocked: Bool,
        clientTitle: String = "",
        clientName: String = ""
    ) -> ClientAdapter? {
        if overrideLocked || currentID == "t3" { return nil }
        if isExplicitNonT3(title: clientTitle, name: clientName) { return nil }
        if select(clientTitle: "", clientName: "", environment: environment).id == "t3" {
            return T3CodeClientAdapter()
        }
        if !TitleSync.threadID(environment: environment, params: params).isEmpty {
            return T3CodeClientAdapter()
        }
        let folded = prompt.lowercased()
        if folded.contains("<t3_code_instructions>") || folded.contains("running in t3 code") {
            return T3CodeClientAdapter()
        }
        return nil
    }

    private static func hasT3Environment(_ environment: [String: String]) -> Bool {
        hasText(environment[TitleSync.threadEnvironmentKey])
            || hasText(environment[TitleSync.homeEnvironmentKey])
            || hasText(environment[TitleSync.databaseEnvironmentKey])
    }

    private static func hasText(_ raw: String?) -> Bool {
        RuntimeConfig.cleaned(raw) != nil
    }
}
