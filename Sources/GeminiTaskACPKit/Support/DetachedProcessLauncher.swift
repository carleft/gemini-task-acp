import Darwin
import Foundation
import MachO

/// Spawns short-lived detached helper subprocesses (e.g. `gc-chats --drain-pending`) using
/// `Darwin.posix_spawn` so they never inherit parent RPC stdio pipes, never hold open stale
/// locks/DB descriptors, and run in their own session (`POSIX_SPAWN_SETSID`).
enum DetachedProcessLauncher {
    private static let reaperLock = NSLock()
    private static var activeReapers: [UUID: DispatchSourceProcess] = [:]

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
        let faInitRC = posix_spawn_file_actions_init(&fileActions)
        guard faInitRC == 0 else {
            StderrLog.write("detached_launch: posix_spawn_file_actions_init failed rc=\(faInitRC)")
            return nil
        }
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        for (targetFD, mode) in [(STDIN_FILENO, O_RDONLY), (STDOUT_FILENO, O_WRONLY), (STDERR_FILENO, O_WRONLY)] {
            let addRC = posix_spawn_file_actions_addopen(&fileActions, targetFD, "/dev/null", mode, 0)
            guard addRC == 0 else {
                StderrLog.write("detached_launch: addopen fd=\(targetFD) failed rc=\(addRC)")
                return nil
            }
        }

        var attr: posix_spawnattr_t? = nil
        let attrInitRC = posix_spawnattr_init(&attr)
        guard attrInitRC == 0 else {
            StderrLog.write("detached_launch: posix_spawnattr_init failed rc=\(attrInitRC)")
            return nil
        }
        defer { posix_spawnattr_destroy(&attr) }

        let flags = Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT)
        let setFlagsRC = posix_spawnattr_setflags(&attr, flags)
        guard setFlagsRC == 0 else {
            StderrLog.write("detached_launch: posix_spawnattr_setflags failed rc=\(setFlagsRC)")
            return nil
        }

        let argvStrings = [executablePath] + arguments
        var argv: [UnsafeMutablePointer<CChar>?] = []
        argv.reserveCapacity(argvStrings.count + 1)
        defer {
            for ptr in argv {
                if let ptr { free(ptr) }
            }
        }
        for s in argvStrings {
            guard let dup = strdup(s) else {
                StderrLog.write("detached_launch: strdup argv failed")
                return nil
            }
            argv.append(dup)
        }
        argv.append(nil)

        var mergedEnv = ProcessInfo.processInfo.environment
        for (key, value) in extraEnvironment {
            mergedEnv[key] = value
        }
        var envp: [UnsafeMutablePointer<CChar>?] = []
        envp.reserveCapacity(mergedEnv.count + 1)
        defer {
            for ptr in envp {
                if let ptr { free(ptr) }
            }
        }
        for (key, value) in mergedEnv {
            guard let dup = strdup("\(key)=\(value)") else {
                StderrLog.write("detached_launch: strdup envp failed")
                return nil
            }
            envp.append(dup)
        }
        envp.append(nil)

        var childPID: pid_t = 0
        let spawnStatus = posix_spawn(&childPID, executablePath, &fileActions, &attr, &argv, &envp)
        guard spawnStatus == 0, childPID > 0 else {
            StderrLog.write("detached_launch: posix_spawn failed status=\(spawnStatus)")
            return nil
        }

        // Reap through a single serial queue so the event handler and post-resume check share one state.
        let token = UUID()
        let reaperQueue = DispatchQueue(label: "gemini-task-acp.detached-reaper.\(childPID)")
        let source = DispatchSource.makeProcessSource(
            identifier: childPID,
            eventMask: .exit,
            queue: reaperQueue
        )
        var completed = false
        let tryReap: (_ block: Bool) -> Void = { block in
            guard !completed else { return }
            let options: Int32 = block ? 0 : WNOHANG
            var status: Int32 = 0
            while true {
                let reaped = waitpid(childPID, &status, options)
                if reaped == childPID || (reaped < 0 && errno == ECHILD) {
                    completed = true
                    source.cancel()
                    return
                }
                if reaped < 0 && errno == EINTR {
                    continue
                }
                if reaped < 0 {
                    StderrLog.write("detached_launch: waitpid failed pid=\(childPID) errno=\(errno)")
                }
                return
            }
        }
        source.setEventHandler {
            tryReap(true)
        }
        source.setCancelHandler {
            reaperLock.lock()
            activeReapers.removeValue(forKey: token)
            reaperLock.unlock()
        }
        reaperLock.lock()
        activeReapers[token] = source
        reaperLock.unlock()
        source.resume()
        reaperQueue.async {
            tryReap(false)
        }
        return childPID
    }
}
