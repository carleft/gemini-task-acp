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
        guard case .resolved(let scratchRoot) = PathCanonicalizer.canonicalResult(
            (t3Home as NSString).appendingPathComponent("scratch")
        ),
        case .resolved(let target) = PathCanonicalizer.canonicalResult(cwd) else {
            return false
        }
        return target == scratchRoot || target.hasPrefix(scratchRoot + "/")
    }
}
