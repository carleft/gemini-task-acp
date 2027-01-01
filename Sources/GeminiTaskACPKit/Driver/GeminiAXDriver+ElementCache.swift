import AppKit
import ApplicationServices
import Darwin
import Foundation

enum StopAXPressAttempt: Equatable {
    case pressed
    case noStopButton
    case notSelected
    case pressFailed
    case appUnavailable
}

extension LiveGeminiAXDriver {
    func stopImpl(chatUUID: String, verifyTurn: () -> Bool) -> StopAXPressAttempt {
        guard let app = GeminiAX.runningApplication() else { return .appUnavailable }
        let application = GeminiAX.applicationElement(pid: app.processIdentifier)
        guard let window = GeminiAX.mainWindow(in: application) else { return .appUnavailable }
        updateCachedWindow(window)
        let content = GeminiAX.contentContainer(in: window) ?? window
        guard let button = findStopFast(in: window, content: content) else { return .noStopButton }
        let selection = readSelectedSidebarChatUUIDForAction(in: window)
        guard case .selected(let id) = selection,
              ChatIDNormalizer.idsMatch(id, chatUUID) else {
            return .notSelected
        }
        guard verifyTurn(), !isScreenLocked(),
              case .selected(let current) = readSelectedSidebarChatUUIDForAction(in: window),
              ChatIDNormalizer.idsMatch(current, chatUUID),
              axHasAncestor(button, matching: window),
              axString(button, kAXRoleAttribute) == "AXButton",
              let identifier = axStringReadValue(axStringRead(button, "AXIdentifier")),
              let title = axStringReadValue(axStringRead(button, kAXTitleAttribute)),
              let desc = axStringReadValue(axStringRead(button, kAXDescriptionAttribute)),
              GeminiUICatalog.isStopButton(identifier: identifier, title: title, description: desc),
              !GeminiUICatalog.isSendButton(identifier: "", title: title, description: desc),
              axBool(button, kAXEnabledAttribute) == true,
              axSame(window, GeminiAX.mainWindow(in: application)) else { return .pressFailed }
        // An AX error can still have taken effect. Only the DB can confirm the outcome.
        _ = axPress(button)
        cache.stopButton = nil
        return .pressed
    }

    func requireApp() throws -> AppContext {
        guard AXIsProcessTrusted() else {
            throw DriverError(message: "Accessibility permission is not granted", kind: .accessibilityDenied)
        }
        let wakeOutcome = DisplayWakeCoordinator.ensureDisplayReady(
            isLocked: isScreenLocked,
            isAsleep: isDisplayAsleep,
            autoWakeEnabled: RuntimeConfig.autoWakeDisplay(),
            wake: wakeDisplayIfAsleep,
            waitUntilAwake: {
                self.waitUntil(2.0, intervalUs: 100_000) {
                    !isDisplayAsleep()
                }
            }
        )
        switch wakeOutcome {
        case .screenLocked:
            throw DriverError(message: windowUnavailableReason() ?? "Window unavailable", kind: .screenLocked)
        case .stillAsleep:
            throw DriverError(message: windowUnavailableReason() ?? "Window unavailable", kind: .displayAsleep)
        case .wokeUp:
            StderrLog.write("display woke via caffeinate")
            cache.clearWindowRefs()
        case .ready:
            break
        }
        guard let app = GeminiAX.runningApplication() else {
            throw DriverError(message: "Gemini.app is not running", kind: .appNotRunning)
        }
        if wakeOutcome == .wokeUp {
            _ = waitUntil(2.0, intervalUs: 100_000) {
                self.cachedWindow(for: app) != nil
            }
        }
        guard let (application, window) = cachedWindow(for: app) else {
            let application = cache.application ?? GeminiAX.applicationElement(pid: app.processIdentifier)
            if anySignInWindow(in: application) {
                throw DriverError(message: Self.signInMessage, kind: .notSignedIn)
            }
            if isScreenLocked() {
                throw DriverError(message: windowUnavailableReason() ?? "No Gemini main window", kind: .screenLocked)
            }
            if isDisplayAsleep() {
                throw DriverError(message: windowUnavailableReason() ?? "No Gemini main window", kind: .displayAsleep)
            }
            throw DriverError(message: "No Gemini main window", kind: .noMainWindow)
        }
        return AppContext(app: app, application: application, window: window)
    }

    func refreshedWindow(_ app: NSRunningApplication, _ application: AXUIElement) throws -> AXUIElement {
        if let (_, window) = cachedWindow(for: app) {
            return window
        }
        guard let window = GeminiAX.mainWindow(in: application) else {
            cache.clearWindowRefs()
            throw DriverError(message: "Main window disappeared during the operation", kind: .noMainWindow)
        }
        updateCachedWindow(window)
        return window
    }

    func updateCachedWindow(_ current: AXUIElement) {
        if let existing = cache.window, !axSame(existing, current) {
            cache.clearWindowRefs()
        }
        cache.window = current
    }

    func cachedWindow(for app: NSRunningApplication) -> (application: AXUIElement, window: AXUIElement)? {
        let pid = app.processIdentifier
        if cache.pid != pid {
            cache = AXCache()
            cache.pid = pid
            cache.application = GeminiAX.applicationElement(pid: pid)
        }
        let application = cache.application ?? GeminiAX.applicationElement(pid: pid)
        cache.application = application
        if let existing = cache.window, axIsLiveElement(existing, requireVisibleFrame: true) {
            if let main = GeminiAX.mainWindow(in: application), axSame(existing, main) {
                return (application, existing)
            }
            cache.clearWindowRefs()
        }
        cache.clearWindowRefs()
        guard let fresh = GeminiAX.mainWindow(in: application) else { return nil }
        cache.window = fresh
        return (application, fresh)
    }

    func cachedContentContainer(in window: AXUIElement) -> AXUIElement {
        if let cached = cache.contentContainer, axIsLiveElement(cached, requireVisibleFrame: true) {
            return cached
        }
        cache.contentContainer = nil
        if let found = GeminiAX.contentContainer(in: window) {
            cache.contentContainer = found
            return found
        }
        return window
    }

    func cachedSidebarContainer(in window: AXUIElement) -> AXUIElement? {
        if let cached = cache.sidebarContainer, axIsLiveElement(cached, requireVisibleFrame: true) {
            return cached
        }
        let found = GeminiAX.sidebarContainer(in: window)
        cache.sidebarContainer = found
        return found
    }

    func cachedScrollBar(in window: AXUIElement, content: AXUIElement) -> (area: AXUIElement?, bar: AXUIElement?) {
        if let area = cache.messageScrollArea, let bar = cache.verticalScrollBar,
           axIsLiveElement(area, requireVisibleFrame: true),
           axIsLiveElement(bar, requireVisibleFrame: true) {
            return (area, bar)
        }
        cache.messageScrollArea = nil
        cache.verticalScrollBar = nil
        let sidebar = cachedSidebarContainer(in: window)
        var areas: [AXUIElement] = []
        axFindAll(content, maxDepth: 8, where: { element in
            guard axString(element, kAXRoleAttribute) == "AXScrollArea" else { return false }
            if let sidebar, axSame(element, sidebar) || axHasAncestor(element, matching: sidebar) {
                return false
            }
            var outline: [AXUIElement] = []
            axFindAll(element, maxDepth: 4, where: { axString($0, kAXRoleAttribute) == "AXOutline" }, into: &outline)
            return outline.isEmpty
        }, into: &areas)
        guard let area = areas.max(by: { (axFrame($0)?.height ?? 0) < (axFrame($1)?.height ?? 0) }),
              (axFrame(area)?.height ?? 0) >= 120 else {
            cache.messageScrollArea = nil
            cache.verticalScrollBar = nil
            return (nil, nil)
        }
        let bar: AXUIElement?
        if let value = axAttr(area, kAXVerticalScrollBarAttribute) {
            bar = (value as! AXUIElement)
        } else {
            bar = axFind(area, maxDepth: 3, where: {
                axString($0, kAXRoleAttribute) == "AXScrollBar"
                    && axString($0, kAXOrientationAttribute) == "AXVerticalOrientation"
            })
        }
        cache.messageScrollArea = area
        cache.verticalScrollBar = bar
        return (area, bar)
    }

    func cachedComposer(in window: AXUIElement) -> AXUIElement? {
        let content = cachedContentContainer(in: window)
        let contentIsWindow = axSame(content, window)
        return CachedAXValidation.resolveComposer(
            cached: cache.composer,
            contentIsWindow: contentIsWindow,
            isLive: { axIsLiveElement($0, requireVisibleFrame: true) },
            belongsToContent: { axHasAncestor($0, matching: content, maxHops: axDefaultAncestorMaxHops) },
            belongsToWindow: { axHasAncestor($0, matching: window, maxHops: axDefaultAncestorMaxHops) },
            findInContent: { GeminiAX.composer(in: content) },
            findInWindow: { GeminiAX.composer(in: window) },
            isSame: { axSame($0, $1) },
            clearCache: {
                self.cache.composer = nil
                self.cache.composerContainer = nil
            },
            storeCache: { found in
                self.cache.composer = found
                self.cache.composerContainer = self.composerParentContainer(from: found)
            }
        )
    }

    func composerParentContainer(from composer: AXUIElement) -> AXUIElement? {
        var current: AXUIElement? = composer
        var best: AXUIElement? = composer
        for _ in 0..<4 {
            guard let parent = current.flatMap(axParent) else { break }
            let role = axString(parent, kAXRoleAttribute)
            if role == "AXWindow" || role == "AXSplitGroup" || role == "AXScrollArea" { break }
            best = parent
            current = parent
        }
        return best
    }

    static let idScanAttributes: CFArray = [
        kAXRoleAttribute,
        "AXIdentifier",
        kAXChildrenAttribute,
    ] as CFArray

    func findIdentifier(_ target: String, in element: AXUIElement, maxDepth: Int, depth: Int = 0) -> AXUIElement? {
        if depth > maxDepth { return nil }
        guard let values = axCopyMultiple(element, attributes: Self.idScanAttributes), values.count == 3 else { return nil }
        let identifier = values[1] as? String ?? ""
        if identifier == target { return element }
        let role = values[0] as? String ?? ""
        if role == "AXRow" || role == "AXOutline" || role == "AXMenu" || role == "AXMenuBar" { return nil }
        let children = values[2] as? [AXUIElement] ?? []
        for child in children {
            if let found = findIdentifier(target, in: child, maxDepth: maxDepth, depth: depth + 1) {
                return found
            }
        }
        return nil
    }

    func findStopFast(in window: AXUIElement, content: AXUIElement) -> AXUIElement? {
        _ = window
        return CachedAXValidation.resolveStopButton(
            cached: cache.stopButton,
            isCachedValidStopInContent: { cached in
                let status = axAttrStatus(cached, "AXIdentifier", timeout: 0.4)
                let identifier: String
                switch status.error {
                case .success:
                    identifier = status.value as? String ?? ""
                case .attributeUnsupported, .noValue:
                    identifier = ""
                default:
                    return false
                }
                let matches = identifier == "stop_button"
                    || GeminiUICatalog.isStopButton(
                        identifier: identifier,
                        title: axString(cached, kAXTitleAttribute),
                        description: axString(cached, kAXDescriptionAttribute)
                    )
                return matches
                    && axIsLiveElement(cached, requireVisibleFrame: true)
                    && axHasAncestor(cached, matching: content, maxHops: axDefaultAncestorMaxHops)
            },
            clearCachedStop: { self.cache.stopButton = nil },
            composerContainer: cache.composerContainer,
            isContainerValidInContent: { container in
                axIsLiveElement(container, requireVisibleFrame: true)
                    && axHasAncestor(container, matching: content, maxHops: axDefaultAncestorMaxHops)
            },
            clearComposerContainer: { self.cache.composerContainer = nil },
            findInContainer: { container in
                self.findStopButton(in: container, maxDepth: 6)
            },
            findInContent: {
                self.findStopButton(in: content, maxDepth: 18)
            },
            storeStop: { self.cache.stopButton = $0 },
            storeContainerIfNil: { found in
                if self.cache.composerContainer == nil {
                    self.cache.composerContainer = self.composerParentContainer(from: found)
                }
            }
        )
    }

    /// Locates the stop button by identifier first, then falls back to localized AXButton copy.
    /// Never lets copy override a known opposite identifier (`send_button`).
    func findStopButton(in root: AXUIElement, maxDepth: Int) -> AXUIElement? {
        if let byID = findIdentifier("stop_button", in: root, maxDepth: maxDepth) {
            return byID
        }
        return axFind(root, maxDepth: maxDepth, where: { element in
            guard axString(element, kAXRoleAttribute) == "AXButton" else { return false }
            return GeminiUICatalog.isStopButton(
                identifier: axString(element, "AXIdentifier"),
                title: axString(element, kAXTitleAttribute),
                description: axString(element, kAXDescriptionAttribute)
            )
        })
    }

    func waitUntil(_ timeout: TimeInterval, intervalUs: useconds_t = 30_000, _ body: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if body() { return true }
            usleep(intervalUs)
        }
        return body()
    }
}
