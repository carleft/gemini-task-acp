import Foundation

struct PromptPreparationResult: Equatable {
    var text: String
    var compactSkipReason: String? = nil
}

/// Per-client policy for folder auth, prompt preparation, and prompt summaries.
protocol ClientAdapter: AnyObject {
    var id: String { get }
    var promptModeLabel: String { get }
    func isFolderlessSession(cwd: String, environment: [String: String], home: String) -> Bool
    func extractPromptSummary(_ prompt: String, limit: Int) -> String
    func preparePrompt(_ text: String) -> String
    func preparePromptDetailed(_ text: String) -> PromptPreparationResult
    func makeTurnPresenter(turnTag: String, locale: AppLocale) -> TurnPresenter
    func makeTurnPresenter(
        turnTag: String,
        locale: AppLocale,
        mediaDirectory: String?,
        artifactDirectory: String?
    ) -> TurnPresenter
}

extension ClientAdapter {
    var promptModeLabel: String { "passthrough" }

    func preparePrompt(_ text: String) -> String {
        preparePromptDetailed(text).text
    }

    func preparePromptDetailed(_ text: String) -> PromptPreparationResult {
        PromptPreparationResult(text: text)
    }

    func makeTurnPresenter(turnTag: String) -> TurnPresenter {
        makeTurnPresenter(turnTag: turnTag, locale: L10n.current)
    }

    func makeTurnPresenter(
        turnTag: String,
        locale: AppLocale,
        mediaDirectory: String?,
        artifactDirectory: String?
    ) -> TurnPresenter {
        _ = mediaDirectory
        _ = artifactDirectory
        return makeTurnPresenter(turnTag: turnTag, locale: locale)
    }
}

/// Default adapter for Zed, JetBrains, Neovim, and other non-T3 ACP clients.
/// Does not watch `~/.t3` and does not treat T3 XML as a prompt envelope.
final class GenericClientAdapter: ClientAdapter {
    let id = "generic"
    static let scratchDirsKey = "GEMINI_TASK_ACP_SCRATCH_DIRS"

    func isFolderlessSession(cwd: String, environment: [String: String], home: String) -> Bool {
        _ = home
        return Self.matchesScratchDirs(cwd, environment: environment)
    }

    func extractPromptSummary(_ prompt: String, limit: Int) -> String {
        Self.promptSnippet(prompt, limit: limit)
    }

    func makeTurnPresenter(turnTag: String, locale: AppLocale) -> TurnPresenter {
        makeTurnPresenter(turnTag: turnTag, locale: locale, mediaDirectory: nil, artifactDirectory: nil)
    }

    func makeTurnPresenter(
        turnTag: String,
        locale: AppLocale,
        mediaDirectory: String?,
        artifactDirectory: String?
    ) -> TurnPresenter {
        GenericTurnPresenter(
            turnTag: turnTag,
            mediaDirectory: mediaDirectory,
            artifactDirectory: artifactDirectory,
            locale: locale
        )
    }

    static func promptSnippet(_ prompt: String, limit: Int = 24) -> String {
        let flat = prompt
            .replacingOccurrences(of: "\n", with: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if flat.isEmpty { return "" }
        return String(flat.prefix(limit)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func isTruthy(_ raw: String?) -> Bool {
        guard let value = RuntimeConfig.cleaned(raw)?.lowercased() else { return false }
        return value == "1" || value == "true" || value == "yes" || value == "on"
    }

    static func matchesScratchDirs(_ cwd: String, environment: [String: String]) -> Bool {
        guard let raw = RuntimeConfig.cleaned(environment[scratchDirsKey]) else { return false }
        guard case .resolved(let target) = PathCanonicalizer.canonicalResult(cwd), !target.isEmpty else {
            return false
        }
        for part in raw.split(separator: ":") {
            guard case .resolved(let entry) = PathCanonicalizer.canonicalResult(String(part)), !entry.isEmpty else {
                continue
            }
            if target == entry || target.hasPrefix(entry.hasSuffix("/") ? entry : entry + "/") {
                return true
            }
        }
        return false
    }
}

enum ClientAdapterRegistry {
    enum Role { case delegated, primary, generic }
    private static let delegatedPrefix = "thread:delegated-task:"

    static func hasDelegatedPrefix(_ id: String?) -> Bool {
        RuntimeConfig.cleaned(id)?.hasPrefix(delegatedPrefix) == true
    }

    static func delegatedThread(_ id: String?) -> Bool {
        guard let id = RuntimeConfig.cleaned(id), hasDelegatedPrefix(id) else { return false }
        return RuntimeConfig.cleaned(String(id.dropFirst(delegatedPrefix.count))) != nil
    }

    /// Persisted `sessions.json` delegated-kind marker plus thread identity.
    static func sessionMatchesDelegatedKind(_ kindMarksDelegated: Bool, threadId: String?) -> Bool {
        kindMarksDelegated && (threadId == nil || delegatedThread(threadId))
    }

    /// Mismatch between stored client kind and thread id delegation prefix rules.
    static func sessionHasConflictingIdentity(kindMarksDelegated: Bool, threadId: String?) -> Bool {
        if kindMarksDelegated {
            return !sessionMatchesDelegatedKind(kindMarksDelegated, threadId: threadId)
        }
        return hasDelegatedPrefix(threadId)
    }

    static func role(threadId: String?, adapterId: String) -> Role {
        guard adapterId == T3CodeClientAdapter().id else { return .generic }
        return delegatedThread(threadId) ? .delegated : .primary
    }

    static let overrideKey = "GEMINI_TASK_ACP_CLIENT_ADAPTER"
    static let threadEnvironmentKey = "T3CODE_THREAD_ID"
    static let homeEnvironmentKey = ScratchDirectoryMatcher.t3HomeEnvironmentKey

    static func select(
        clientTitle: String,
        clientName: String,
        environment: [String: String]
    ) -> ClientAdapter {
        if let forced = explicitOverride(environment: environment) {
            if forced == "generic" { return GenericClientAdapter() }
            if forced == "t3" { return T3CodeClientAdapter(environment: environment) }
        }
        if matchesT3(title: clientTitle, name: clientName) {
            return T3CodeClientAdapter(environment: environment)
        }
        // An explicit editor name wins over inherited T3CODE_* variables.
        if isExplicitNonT3(title: clientTitle, name: clientName) {
            return GenericClientAdapter()
        }
        if hasT3Environment(environment) {
            return T3CodeClientAdapter(environment: environment)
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
        return !isUnspecifiedClient(title: title, name: name)
    }

    /// Empty, or every supplied name is a placeholder such as `client` or `acp`.
    static func isUnspecifiedClient(title: String, name: String) -> Bool {
        let names = [title, name].map(shortName).filter { !$0.isEmpty }
        if names.isEmpty { return true }
        return names.allSatisfy(isGenericClient)
    }

    /// Non-sensitive adapter-specific environment variable names allowed in `bugreport` manifests.
    /// Kept inside `Adapters/` so client-specific env names never leak into `Support/`.
    static let safeDiagnosticEnvironmentKeys: [String] = [
        "GEMINI_TASK_ACP_T3_PROMPT_MODE",
    ]

    static func adapter(for id: String, environment: [String: String] = [:]) -> ClientAdapter {
        switch id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "t3":
            return T3CodeClientAdapter(environment: environment)
        default:
            return GenericClientAdapter()
        }
    }

    /// `generic` or `t3` when the process asked for a specific adapter. Anything else is ignored.
    static func explicitOverride(environment: [String: String]) -> String? {
        guard let raw = RuntimeConfig.cleaned(environment[overrideKey])?.lowercased() else { return nil }
        if raw == "generic" || raw == t3AdapterID { return raw }
        return nil
    }

    static let t3AdapterID = "t3"

    static func persistedInferredAdapterId(for adapter: ClientAdapter) -> String? {
        adapter.id == t3AdapterID ? t3AdapterID : nil
    }

    static func shouldRestoreStoredT3Adapter(
        storedInferredId: String?,
        processAdapterID: String,
        overrideLocked: Bool
    ) -> Bool {
        guard let stored = RuntimeConfig.cleaned(storedInferredId)?.lowercased(),
              stored == t3AdapterID else { return false }
        return !overrideLocked && processAdapterID != t3AdapterID
    }

    static func adapterForStoredInference(
        storedInferredId: String?,
        processAdapter: ClientAdapter,
        overrideLocked: Bool,
        environment: [String: String]
    ) -> ClientAdapter? {
        guard shouldRestoreStoredT3Adapter(
            storedInferredId: storedInferredId,
            processAdapterID: processAdapter.id,
            overrideLocked: overrideLocked
        ) else { return nil }
        return adapter(for: t3AdapterID, environment: environment)
    }

    static func inferredAdapterIdAfterPromotion(current: String?, scoped: ClientAdapter?) -> String? {
        guard current != t3AdapterID, let scoped, scoped.id == t3AdapterID else { return nil }
        return t3AdapterID
    }

    static func promoteInferredAdapterId(current: String?, scoped: ClientAdapter?) -> String? {
        inferredAdapterIdAfterPromotion(current: current, scoped: scoped)
    }

    /// Returns a T3 adapter for weak per-session/turn evidence only. Does not upgrade the
    /// process-wide adapter from `rememberClient` / explicit client identity.
    static func sessionScopedAdapter(
        processAdapterID: String,
        environment: [String: String],
        params: [String: Any],
        prompt: String,
        overrideLocked: Bool,
        clientTitle: String = "",
        clientName: String = ""
    ) -> ClientAdapter? {
        if overrideLocked || processAdapterID == "t3" { return nil }
        if isExplicitNonT3(title: clientTitle, name: clientName) { return nil }
        if select(clientTitle: "", clientName: "", environment: environment).id == "t3" {
            return T3CodeClientAdapter(environment: environment)
        }
        if !threadID(environment: environment, params: params).isEmpty {
            return T3CodeClientAdapter(environment: environment)
        }
        let folded = prompt.lowercased()
        if folded.contains("<t3_code_instructions>") || folded.contains("running in t3 code") {
            return T3CodeClientAdapter(environment: environment)
        }
        return nil
    }

    /// `params` is a `session/new` payload. The process environment is the channel T3 actually fills.
    static func threadID(environment: [String: String], params: [String: Any]?) -> String {
        if let params {
            if let direct = RuntimeConfig.cleaned(string(params["threadId"])) { return direct }
            if let meta = dictionary(params["_meta"]) {
                if let nested = RuntimeConfig.cleaned(string(meta["threadId"])) { return nested }
                if let nested = RuntimeConfig.cleaned(string(meta[threadEnvironmentKey])) { return nested }
            }
            if let nested = mcpThreadID(params["mcpServers"]) { return nested }
        }
        return RuntimeConfig.cleaned(environment[threadEnvironmentKey]) ?? ""
    }

    private static func hasT3Environment(_ environment: [String: String]) -> Bool {
        hasText(environment[threadEnvironmentKey])
            || hasText(environment[homeEnvironmentKey])
    }

    private static func hasText(_ raw: String?) -> Bool {
        RuntimeConfig.cleaned(raw) != nil
    }

    private static func shortName(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("["), text.hasSuffix("]"), text.count > 2 {
            text = String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let range = text.range(
            of: #"\s+v?\d+(?:\.\d+){0,3}$"#,
            options: [.regularExpression, .caseInsensitive]
        ) {
            text.removeSubrange(range)
        }
        text = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        if text.count > 24 {
            text = String(text.prefix(24)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }

    private static func isGenericClient(_ raw: String) -> Bool {
        let words = raw
            .lowercased()
            .replacingOccurrences(of: "[-_]+", with: " ", options: .regularExpression)
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        let joined = words.joined(separator: " ")
        if joined.isEmpty { return true }
        let generics: Set<String> = [
            "client",
            "acp",
            "acp client",
            "acpclient",
            "agent",
            "unknown",
            "generic",
            "default",
            "test",
            "user",
            "app",
            "application",
            "host",
        ]
        return generics.contains(joined) || generics.contains(words.joined())
    }

    private static func mcpThreadID(_ value: Any?) -> String? {
        for server in array(value) ?? [] {
            guard let fields = dictionary(server) else { continue }
            if let direct = RuntimeConfig.cleaned(string(fields["threadId"])) { return direct }
            if let env = dictionary(fields["env"]),
               let direct = RuntimeConfig.cleaned(string(env[threadEnvironmentKey])) {
                return direct
            }
            for entry in array(fields["env"]) ?? [] {
                guard let item = dictionary(entry) else { continue }
                let name = string(item["name"]) ?? ""
                guard name.caseInsensitiveCompare(threadEnvironmentKey) == .orderedSame else { continue }
                if let direct = RuntimeConfig.cleaned(string(item["value"])) { return direct }
            }
        }
        return nil
    }

    private static func string(_ value: Any?) -> String? {
        if let text = value as? String { return text }
        if let text = value as? NSString { return text as String }
        return nil
    }

    private static func dictionary(_ value: Any?) -> [String: Any]? {
        if let object = value as? [String: Any] { return object }
        guard let object = value as? NSDictionary else { return nil }
        var result: [String: Any] = [:]
        for (key, item) in object {
            guard let key = key as? String else { continue }
            result[key] = item
        }
        return result
    }

    private static func array(_ value: Any?) -> [Any]? {
        if let items = value as? [Any] { return items }
        if let items = value as? NSArray { return Array(items) }
        return nil
    }
}
