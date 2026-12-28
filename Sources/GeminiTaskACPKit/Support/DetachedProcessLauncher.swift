import Darwin
import Foundation
import MachO

/// Spawns short-lived detached helper subprocesses (e.g. `gc-chats --drain-pending`) using
/// `Darwin.posix_spawn` so they never inherit parent RPC stdio pipes, never hold open stale
/// locks/DB descriptors, and run in their own session (`POSIX_SPAWN_SETSID`).
enum DetachedProcessLauncher {
    static func currentExecutablePath() -> String? {
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        guard size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: Int(size))
        guard _NSGetExecutablePath(&buf, &size) == 0 else { return nil }
        guard let resolved = realpath(buf, nil) else {
            let fallback = String(cString: buf)
            return fallback.hasPrefix("/") ? fallback : nil
        }
        defer { free(resolved) }
        let path = String(cString: resolved)
        return path.isEmpty ? nil : path
    }

    @discardableResult
    static func launchDetachedSelf(
        arguments: [String],
        extraEnvironment: [String: String] = [:]
    ) -> pid_t? {
        guard let executable = currentExecutablePath() else {
            StderrLog.write("detached_launch: failed to resolve current executable path")
            return nil
        }
        return launchDetached(
            executablePath: executable,
            arguments: arguments,
            extraEnvironment: extraEnvironment
        )
    }

    @discardableResult
    static func launchDetached(
        executablePath: String,
        arguments: [String],
        extraEnvironment: [String: String] = [:]
    ) -> pid_t? {
        var fileActions: posix_spawn_file_actions_t? = nil
        guard posix_spawn_file_actions_init(&fileActions) == 0 else {
            StderrLog.write("detached_launch: posix_spawn_file_actions_init failed errno=\(errno)")
            return nil
        }
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        _ = posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        _ = posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
        _ = posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)

        var attr: posix_spawnattr_t? = nil
        guard posix_spawnattr_init(&attr) == 0 else {
            StderrLog.write("detached_launch: posix_spawnattr_init failed errno=\(errno)")
            return nil
        }
        defer { posix_spawnattr_destroy(&attr) }

        let flags = Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT)
        guard posix_spawnattr_setflags(&attr, flags) == 0 else {
            StderrLog.write("detached_launch: posix_spawnattr_setflags failed errno=\(errno)")
            return nil
        }

        let argvStrings = [executablePath] + arguments
        var argv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) }
        argv.append(nil)
        defer {
            for ptr in argv {
                if let ptr { free(ptr) }
            }
        }

        var mergedEnv = ProcessInfo.processInfo.environment
        for (key, value) in extraEnvironment {
            mergedEnv[key] = value
        }
        var envp: [UnsafeMutablePointer<CChar>?] = mergedEnv.map { strdup("\($0.key)=\($0.value)") }
        envp.append(nil)
        defer {
            for ptr in envp {
                if let ptr { free(ptr) }
            }
        }

        var childPID: pid_t = 0
        let spawnStatus = posix_spawn(&childPID, executablePath, &fileActions, &attr, &argv, &envp)
        guard spawnStatus == 0, childPID > 0 else {
            StderrLog.write("detached_launch: posix_spawn failed status=\(spawnStatus)")
            return nil
        }

        // Reap asynchronously if parent outlives the child so long-lived sessions leave no zombies.
        DispatchQueue.global(qos: .background).async {
            var status: Int32 = 0
            while waitpid(childPID, &status, 0) < 0 && errno == EINTR {}
        }
        return childPID
    }
}
