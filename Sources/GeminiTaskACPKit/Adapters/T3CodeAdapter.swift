import Foundation

/// T3 Code client: scratch cwds and `<user_request>` summaries.
final class T3CodeClientAdapter: ClientAdapter {
    let id = "t3"

    func isFolderlessSession(cwd: String, environment: [String: String], home: String) -> Bool {
        Self.isScratchDirectory(cwd, home: home, environment: environment)
    }

    func extractPromptSummary(_ prompt: String, limit: Int) -> String {
        let source = taggedSection(prompt, tag: "user_request") ?? prompt
        return GenericClientAdapter.promptSnippet(source, limit: limit)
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
        let t3Home = RuntimeConfig.cleaned(environment[ClientAdapterRegistry.homeEnvironmentKey])
            ?? (home as NSString).appendingPathComponent(".t3")
        let scratchRoot = FolderAuthResolver.canonical((t3Home as NSString).appendingPathComponent("scratch"))
        let target = FolderAuthResolver.canonical(cwd)
        return target == scratchRoot || target.hasPrefix(scratchRoot + "/")
    }

    private func taggedSection(_ prompt: String, tag: String) -> String? {
        let pattern = "<\(tag)\\b[^>]*>\\s*([\\s\\S]*?)\\s*</\(tag)>"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(prompt.startIndex..., in: prompt)
        guard let match = regex.firstMatch(in: prompt, options: [], range: range),
              match.numberOfRanges > 1,
              let inner = Range(match.range(at: 1), in: prompt) else {
            return nil
        }
        return String(prompt[inner])
    }
}
