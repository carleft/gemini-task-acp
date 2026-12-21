import AppKit
import Darwin
import Foundation

/// Restores the user's frontmost app when Gemini AX work steals focus.
final class FocusGuard {
    static let shared = FocusGuard()

    private let lock = NSLock()
    var frontmostPIDProvider: () -> pid_t? = {
        NSWorkspace.shared.frontmostApplication?.processIdentifier
    }
    var activatePIDHandler: (pid_t) -> Void = { pid in
        _ = NSRunningApplication(processIdentifier: pid)?.activate()
    }
    var enabled: Bool

    init(enabled: Bool? = nil) {
        if let enabled {
            self.enabled = enabled
        } else {
            let raw = ProcessInfo.processInfo.environment["GEMINI_TASK_ACP_FOCUS_GUARD"]?.lowercased() ?? ""
            self.enabled = !["0", "false", "no", "off"].contains(raw)
        }
    }

    func withPreservedFocus<T>(
        geminiPID: pid_t,
        label: String,
        settleMs: UInt32 = 25,
        _ body: () throws -> T
    ) rethrows -> T {
        if !enabled {
            return try body()
        }
        let prevPID = frontmostPIDProvider()
        let skipRestore = prevPID == nil || prevPID == geminiPID
        defer {
            if !skipRestore, let prevPID {
                restoreIfGeminiStoleFocus(geminiPID: geminiPID, prevPID: prevPID, settleMs: settleMs)
            }
        }
        return try body()
    }

    /// Temporarily activates `geminiPID` for an AX operation that requires a frontmost window
    /// (such as sidebar `AXShowMenu`). When `FocusGuard` is enabled, the previous frontmost app
    /// is restored on exit only if Gemini is still frontmost; if the user switched elsewhere, it is left alone.
    func withTemporaryActivation<T>(
        geminiPID: pid_t,
        label: String,
        settleMs: UInt32 = 60,
        _ body: () throws -> T
    ) rethrows -> T {
        return try withPreservedFocus(geminiPID: geminiPID, label: label, settleMs: settleMs) {
            lock.lock()
            let activate = activatePIDHandler
            lock.unlock()
            activate(geminiPID)
            return try body()
        }
    }

    private func restoreIfGeminiStoleFocus(geminiPID: pid_t, prevPID: pid_t, settleMs: UInt32) {
        lock.lock()
        let frontmost = frontmostPIDProvider
        let activate = activatePIDHandler
        lock.unlock()

        func maybeRestore() {
            guard let nowFront = frontmost() else { return }
            if nowFront == geminiPID {
                activate(prevPID)
            }
        }
        maybeRestore()
        if settleMs > 0 {
            usleep(settleMs * 1000)
            maybeRestore()
        }
    }
}

extension LiveGeminiAXDriver {
    func preservingFocus<T>(
        _ label: String,
        settleMs: UInt32 = 25,
        _ body: () throws -> T
    ) rethrows -> T {
        let pid: pid_t
        if cache.pid != 0 {
            pid = cache.pid
        } else if let running = GeminiAX.runningApplication() {
            pid = running.processIdentifier
        } else {
            return try body()
        }
        return try FocusGuard.shared.withPreservedFocus(
            geminiPID: pid,
            label: label,
            settleMs: settleMs,
            body
        )
    }

    func withTemporaryActivation<T>(
        _ label: String,
        settleMs: UInt32 = 60,
        _ body: () throws -> T
    ) rethrows -> T {
        let pid: pid_t
        if cache.pid != 0 {
            pid = cache.pid
        } else if let running = GeminiAX.runningApplication() {
            pid = running.processIdentifier
        } else {
            return try body()
        }
        return try FocusGuard.shared.withTemporaryActivation(
            geminiPID: pid,
            label: label,
            settleMs: settleMs,
            body
        )
    }
}
