import AppKit
import ApplicationServices
import Darwin
import Foundation

/// Captures whether Gemini was hidden or minimized before an AX operation.
struct GeminiWindowVisibilityState: Equatable {
    var wasHidden: Bool = false
    var wasMinimized: Bool = false
}

struct FocusSnapshot {
    let previousPID: pid_t
    let focusedElement: AXUIElement?
    let geminiWindowState: GeminiWindowVisibilityState
}

/// Restores the user's frontmost app, keyboard focus element, and Gemini window visibility when AX work disturbs them.
final class FocusGuard {
    static let shared = FocusGuard()

    private let lock = NSLock()
    static func defaultSetAXFrontmost(_ pid: pid_t) -> Bool {
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.3)
        return AXUIElementSetAttributeValue(appEl, kAXFrontmostAttribute as CFString, kCFBooleanTrue) == .success
    }

    static func defaultFrontmostPID() -> pid_t? {
        liveFrontmostPID()
    }

    /// Queries the live focused application PID without spawning subprocesses by reading
    /// `kAXFocusedApplicationAttribute` from the system-wide AX element, falling back to
    /// `lsappinfo` when AX is unavailable, returns no focused app, or reports a non-regular
    /// overlay/accessory app (e.g. Spotlight, Raycast, ControlCenter, menu-bar popovers).
    /// Avoids `NSWorkspace.shared.frontmostApplication`, whose cache goes stale in headless
    /// CLI processes without an AppKit RunLoop.
    static func liveFrontmostPID(
        axProvider: () -> pid_t? = axFrontmostPID,
        isRegularPID: (pid_t) -> Bool = isRegularApplicationPID,
        fallbackProvider: () -> pid_t? = lsappinfoFrontPID
    ) -> pid_t? {
        if let pid = axProvider(), pid > 0, isRegularPID(pid) {
            return pid
        }
        if let pid = fallbackProvider(), pid > 0 {
            return pid
        }
        return nil
    }

    static func isRegularApplicationPID(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        return NSRunningApplication(processIdentifier: pid)?.activationPolicy == .regular
    }

    static func axFrontmostPID() -> pid_t? {
        // Do NOT call AXUIElementSetMessagingTimeout on systemWide: Apple's SDK documents
        // that setting timeout on AXUIElementCreateSystemWide() mutates the process-global
        // default AX timeout for all elements without an explicit per-element timeout.
        let systemWide = AXUIElementCreateSystemWide()
        var raw: AnyObject?
        let err = AXUIElementCopyAttributeValue(
            systemWide,
            kAXFocusedApplicationAttribute as CFString,
            &raw
        )
        guard err == .success, let raw else { return nil }
        let ref = raw as CFTypeRef
        guard CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        let appEl = ref as! AXUIElement
        var pid: pid_t = 0
        guard AXUIElementGetPid(appEl, &pid) == .success, pid > 0 else { return nil }
        return pid
    }

    static func lsappinfoFrontPID() -> pid_t? {
        guard let asn = runCommand("/usr/bin/lsappinfo", ["front"])?
            .trimmingCharacters(in: .whitespacesAndNewlines), !asn.isEmpty else { return nil }
        guard let info = runCommand("/usr/bin/lsappinfo", ["info", "-only", "pid", asn]) else { return nil }
        for token in info.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "=" }) {
            if let pid = pid_t(token), pid > 0 { return pid }
        }
        return nil
    }

    private static func runCommand(_ path: String, _ args: [String]) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return String(data: data, encoding: .utf8)
    }

    static func defaultActivateApp(_ pid: pid_t) {
        _ = NSRunningApplication(processIdentifier: pid)?.activate()
    }

    static func activatePID(
        _ pid: pid_t,
        setAXFrontmost: (pid_t) -> Bool = defaultSetAXFrontmost,
        frontmostPID: () -> pid_t? = defaultFrontmostPID,
        confirmTimeoutMs: UInt32 = 40,
        confirmIntervalMs: UInt32 = 5,
        activateApp: (pid_t) -> Void = defaultActivateApp
    ) {
        if setAXFrontmost(pid) {
            if frontmostPID() == pid {
                return
            }
            if confirmTimeoutMs > 0 {
                let intervalUs = max(1, confirmIntervalMs) * 1000
                let deadline = CFAbsoluteTimeGetCurrent() + Double(confirmTimeoutMs) / 1000.0
                while CFAbsoluteTimeGetCurrent() < deadline {
                    usleep(intervalUs)
                    if frontmostPID() == pid {
                        return
                    }
                }
            }
        }
        activateApp(pid)
    }

    var frontmostPIDProvider: () -> pid_t? = {
        FocusGuard.liveFrontmostPID()
    }
    var activatePIDHandler: (pid_t) -> Void = { pid in
        FocusGuard.activatePID(pid)
    }
    var restoreConfirmTimeoutMs: UInt32 = 100
    var restoreConfirmIntervalMs: UInt32 = 10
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

    func frontmostPID() -> pid_t? {
        lock.lock()
        let provider = frontmostPIDProvider
        lock.unlock()
        return provider()
    }

    func captureSnapshot(geminiPID: pid_t) -> FocusSnapshot? {
        guard enabled else { return nil }
        lock.lock()
        let frontmost = frontmostPIDProvider
        let focusedProvider = focusedElementProvider
        let geminiStateProvider = geminiWindowStateProvider
        lock.unlock()
        guard let prevPID = frontmost(), prevPID != geminiPID else { return nil }
        return FocusSnapshot(
            previousPID: prevPID,
            focusedElement: focusedProvider(prevPID),
            geminiWindowState: geminiStateProvider(geminiPID)
        )
    }

    func restoreIfGeminiStoleFocus(
        geminiPID: pid_t,
        snapshot: FocusSnapshot,
        label: String,
        settleMs: UInt32 = 60
    ) {
        restoreIfGeminiStoleFocus(
            geminiPID: geminiPID,
            prevPID: snapshot.previousPID,
            prevFocused: snapshot.focusedElement,
            prevGeminiState: snapshot.geminiWindowState,
            label: label,
            settleMs: settleMs,
            watchMs: 0
        )
    }

    func withPreservedFocus<T>(
        geminiPID: pid_t,
        label: String,
        settleMs: UInt32 = 25,
        watchMs: UInt32 = 0,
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
                    label: label,
                    settleMs: settleMs,
                    watchMs: watchMs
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
        label: String,
        settleMs: UInt32,
        watchMs: UInt32 = 0
    ) {
        lock.lock()
        let frontmost = frontmostPIDProvider
        let activate = activatePIDHandler
        let restoreFocus = restoreFocusedElementHandler
        let restoreGemini = restoreGeminiWindowStateHandler
        let confirmTimeoutMs = restoreConfirmTimeoutMs
        let confirmIntervalMs = restoreConfirmIntervalMs
        lock.unlock()

        func maybeRestore() {
            guard let nowFront = frontmost() else { return }
            if nowFront == geminiPID {
                if prevGeminiState.wasHidden || prevGeminiState.wasMinimized {
                    restoreGemini(geminiPID, prevGeminiState)
                }
                activate(prevPID)
                var currentFront = frontmost()
                if currentFront != prevPID && confirmTimeoutMs > 0 {
                    let intervalUs = max(1, confirmIntervalMs) * 1000
                    let deadline = CFAbsoluteTimeGetCurrent() + Double(confirmTimeoutMs) / 1000.0
                    while currentFront != prevPID && CFAbsoluteTimeGetCurrent() < deadline {
                        if let pid = currentFront, pid != geminiPID {
                            break
                        }
                        usleep(intervalUs)
                        currentFront = frontmost()
                    }
                }
                if currentFront == prevPID, let prevFocused {
                    restoreFocus(prevFocused)
                }
            }
        }
        maybeRestore()
        if watchMs > 0, frontmost() == prevPID {
            let watchDeadline = CFAbsoluteTimeGetCurrent() + Double(watchMs) / 1000.0
            while CFAbsoluteTimeGetCurrent() < watchDeadline {
                usleep(50_000)
                guard let now = frontmost(), now == prevPID else { break }
            }
            maybeRestore()
        }
        if settleMs > 0 {
            usleep(settleMs * 1000)
            maybeRestore()
        }
        if frontmost() == geminiPID {
            StderrLog.write(
                "focus_guard: restore incomplete label=\(label) prevPID=\(prevPID) geminiPID=\(geminiPID)"
            )
        }
    }
}

extension LiveGeminiAXDriver {
    func preservingFocus<T>(
        _ label: String,
        settleMs: UInt32 = 25,
        watchMs: UInt32 = 0,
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
            watchMs: watchMs,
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
