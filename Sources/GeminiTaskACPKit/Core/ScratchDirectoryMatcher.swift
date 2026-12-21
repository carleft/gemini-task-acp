import Foundation

enum ScratchDirectoryMatcher {
    static let t3HomeEnvironmentKey = "T3CODE_HOME"

    /// `<T3CODE_HOME>/scratch` and its children. Other paths under `~/.t3` are real workspaces.
    static func isT3ScratchDirectory(
        _ cwd: String,
        home: String = NSHomeDirectory(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard !cwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let t3Home = RuntimeConfig.cleaned(environment[t3HomeEnvironmentKey])
            ?? (home as NSString).appendingPathComponent(".t3")
        let scratchRoot = PathCanonicalizer.canonical((t3Home as NSString).appendingPathComponent("scratch"))
        let target = PathCanonicalizer.canonical(cwd)
        return target == scratchRoot || target.hasPrefix(scratchRoot + "/")
    }
}
