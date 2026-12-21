import AppKit
import ApplicationServices
import Darwin
import Foundation

/// Captures whether Gemini was hidden or minimized before an AX operation.
struct GeminiWindowVisibilityState: Equatable {
    var wasHidden: Bool = false
    var wasMinimized: Bool = false
}

/// Restores the user's frontmost app, keyboard focus element, and Gemini window visibility when AX work disturbs them.
final class FocusGuard {
    static let shared = FocusGuard()

    private let lock = NSLock()
    var frontmostPIDProvider: () -> pid_t? = {
        NSWorkspace.shared.frontmostApplication?.processIdentifier
    }
    var activatePIDHandler: (pid_t) -> Void = { pid in
        _ = NSRunningApplication(processIdentifier: pid)?.activate()
    }
    var focusedElementProvider: (pid_t) -> AXUIElement? = { pid in
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.3)
        var raw: AnyObject?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &raw) == .success,
              let raw else { return nil }
        return (raw as! AXUIElement)
    }
    var restoreFocusedElementHandler: (AXUIElement) -> Void = { element in
        AXUIElementSetMessagingTimeout(element, 0.3)
        _ = AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    }
    var geminiWindowStateProvider: (pid_t) -> GeminiWindowVisibilityState = { pid in
        let running = NSRunningApplication(processIdentifier: pid)
        let isHidden = running?.isHidden ?? false
        var isMinimized = false
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.3)
        if let window = GeminiAX.mainWindow(in: appEl) {
            isMinimized = axBool(window, kAXMinimizedAttribute) ?? false
        }
        return GeminiWindowVisibilityState(wasHidden: isHidden, wasMinimized: isMinimized)
    }
    var restoreGeminiWindowStateHandler: (pid_t, GeminiWindowVisibilityState) -> Void = { pid, state in
        if state.wasHidden {
            _ = NSRunningApplication(processIdentifier: pid)?.hide()
            return
        }
        if state.wasMinimized {
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, 0.3)
            if let window = GeminiAX.mainWindow(in: appEl),
               axBool(window, kAXMinimizedAttribute) != true {
                _ = AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
            }
        }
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
        lock.lock()
        let frontmost = frontmostPIDProvider
        let focusedProvider = focusedElementProvider
        let geminiStateProvider = geminiWindowStateProvider
        lock.unlock()

        let prevPID = frontmost()
        let skipRestore = prevPID == nil || prevPID == geminiPID
        let prevFocused: AXUIElement? = (!skipRestore && prevPID != nil) ? focusedProvider(prevPID!) : nil
        let prevGeminiState: GeminiWindowVisibilityState = !skipRestore
            ? geminiStateProvider(geminiPID)
            : GeminiWindowVisibilityState()
        defer {
            if !skipRestore, let prevPID {
                restoreIfGeminiStoleFocus(
                    geminiPID: geminiPID,
                    prevPID: prevPID,
                    prevFocused: prevFocused,
                    prevGeminiState: prevGeminiState,
                    settleMs: settleMs
                )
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

    private func restoreIfGeminiStoleFocus(
        geminiPID: pid_t,
        prevPID: pid_t,
        prevFocused: AXUIElement?,
        prevGeminiState: GeminiWindowVisibilityState,
        settleMs: UInt32
    ) {
        lock.lock()
        let frontmost = frontmostPIDProvider
        let activate = activatePIDHandler
        let restoreFocus = restoreFocusedElementHandler
        let restoreGemini = restoreGeminiWindowStateHandler
        lock.unlock()

        func maybeRestore() {
            guard let nowFront = frontmost() else { return }
            if nowFront == geminiPID {
                if prevGeminiState.wasHidden || prevGeminiState.wasMinimized {
                    restoreGemini(geminiPID, prevGeminiState)
                }
                activate(prevPID)
                if let prevFocused {
                    restoreFocus(prevFocused)
                }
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
