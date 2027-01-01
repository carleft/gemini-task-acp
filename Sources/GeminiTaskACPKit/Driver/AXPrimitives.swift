import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

struct AXNodeValues {
    var role: String
    var identifier: String
    var title: String
    var description: String
    var value: String
    var frame: CGRect?
    var children: [AXUIElement]
}

struct PreClickDialogBaseline {
    var window: AXUIElement
    var elements: [AXUIElement]
    var complete: Bool
}

private let batchedNodeAttributes: CFArray = [
    kAXRoleAttribute,
    "AXIdentifier",
    kAXTitleAttribute,
    kAXDescriptionAttribute,
    kAXValueAttribute,
    kAXPositionAttribute,
    kAXSizeAttribute,
    kAXChildrenAttribute,
] as CFArray

private let frameAttributes: CFArray = [
    kAXPositionAttribute,
    kAXSizeAttribute,
] as CFArray

private let windowAttributes: CFArray = [
    kAXSubroleAttribute,
    "AXIdentifier",
    kAXPositionAttribute,
    kAXSizeAttribute,
    kAXMainAttribute,
    kAXTitleAttribute,
] as CFArray

private let menuItemShortcutAttributes: CFArray = [
    kAXRoleAttribute,
    kAXTitleAttribute,
    kAXMenuItemCmdCharAttribute,
    kAXMenuItemCmdModifiersAttribute,
] as CFArray

struct AXMenuItemShortcutInfo {
    var role: String
    var title: String
    var cmdChar: String
    var cmdModifiers: Int?
}

func axMenuItemShortcut(_ element: AXUIElement) -> AXMenuItemShortcutInfo {
    guard let values = axCopyMultiple(element, attributes: menuItemShortcutAttributes),
          values.count == 4 else {
        return AXMenuItemShortcutInfo(
            role: axString(element, kAXRoleAttribute),
            title: axString(element, kAXTitleAttribute),
            cmdChar: "",
            cmdModifiers: nil
        )
    }
    return AXMenuItemShortcutInfo(
        role: values[0] as? String ?? "",
        title: values[1] as? String ?? "",
        cmdChar: values[2] as? String ?? "",
        cmdModifiers: (values[3] as? NSNumber)?.intValue
    )
}

/// Finds a direct top-level menu item (`AXMenuBar` -> `AXMenuBarItem` -> `AXMenu` -> `AXMenuItem`),
/// skipping the leading Apple menu (index 0) and never descending into nested submenus such as
/// `Recent Items` or `Services`.
func axFindTopLevelMenuItem(
    in application: AXUIElement,
    deadline: CFAbsoluteTime? = nil,
    matching predicate: (AXMenuItemShortcutInfo) -> Bool
) -> AXUIElement? {
    if let deadline, CFAbsoluteTimeGetCurrent() >= deadline { return nil }
    guard let menuBar = axAttr(application, kAXMenuBarAttribute) else { return nil }
    let bar = menuBar as! AXUIElement
    let barItems = axChildren(bar)
    guard barItems.count > 1 else { return nil }
    for barItem in barItems.dropFirst() {
        if let deadline, CFAbsoluteTimeGetCurrent() >= deadline { return nil }
        for menu in axChildren(barItem) {
            if let deadline, CFAbsoluteTimeGetCurrent() >= deadline { return nil }
            guard axString(menu, kAXRoleAttribute) == "AXMenu" else { continue }
            for item in axChildren(menu) {
                if let deadline, CFAbsoluteTimeGetCurrent() >= deadline { return nil }
                let info = axMenuItemShortcut(item)
                guard info.role == "AXMenuItem" else { continue }
                if predicate(info) {
                    return item
                }
            }
        }
    }
    return nil
}

private func isAXErrorValue(_ object: AnyObject) -> Bool {
    let ref = object as CFTypeRef
    guard CFGetTypeID(ref) == AXValueGetTypeID() else { return false }
    return AXValueGetType(ref as! AXValue) == .axError
}

func axCopyMultiple(_ element: AXUIElement, attributes: CFArray, timeout: Float = 1.5, strict: Bool = false) -> [AnyObject?]? {
    AXUIElementSetMessagingTimeout(element, timeout)
    var values: CFArray?
    let error = AXUIElementCopyMultipleAttributeValues(element, attributes, [], &values)
    guard error == .success, let array = values as? [AnyObject] else { return nil }
    if strict {
        for item in array where isAXErrorValue(item) {
            var failure = AXError.failure
            guard AXValueGetValue(item as! AXValue, .axError, &failure),
                  failure == .attributeUnsupported || failure == .noValue else { return nil }
        }
    }
    return array.map { item in isAXErrorValue(item) ? nil : item }
}

func axNodeValues(_ element: AXUIElement, timeout: Float = 1.5) -> AXNodeValues? {
    guard let values = axCopyMultiple(element, attributes: batchedNodeAttributes, timeout: timeout),
          values.count == 8 else { return nil }
    let role = values[0] as? String ?? ""
    let identifier = values[1] as? String ?? ""
    let title = values[2] as? String ?? ""
    let description = values[3] as? String ?? ""
    let value = values[4] as? String ?? ""
    var frame: CGRect?
    if let origin = axExtractPoint(values[5]), let size = axExtractSize(values[6]) {
        frame = CGRect(origin: origin, size: size)
    }
    let children = values[7] as? [AXUIElement] ?? []
    return AXNodeValues(
        role: role,
        identifier: identifier,
        title: title,
        description: description,
        value: value,
        frame: frame,
        children: children
    )
}

func axIsValid(_ element: AXUIElement, timeout: Float = 0.5) -> Bool {
    AXUIElementSetMessagingTimeout(element, timeout)
    var value: AnyObject?
    let error = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value)
    return error == .success
}

/// Rejects detached SwiftUI/AppKit ghost nodes whose AXRole still responds but whose layout frame is gone.
func axIsLiveElement(_ element: AXUIElement, requireVisibleFrame: Bool = false, timeout: Float = 0.5) -> Bool {
    guard axIsValid(element, timeout: timeout) else { return false }
    if !requireVisibleFrame { return true }
    guard let frame = axFrame(element) else { return false }
    guard frame.origin.x.isFinite, frame.origin.y.isFinite,
          frame.size.width.isFinite, frame.size.height.isFinite else { return false }
    return frame.width > 1 && frame.height > 1
}

func axPositionY(_ element: AXUIElement) -> CGFloat? {
    guard let raw = axAttr(element, kAXPositionAttribute),
          let origin = axExtractPoint(raw) else { return nil }
    return origin.y
}

private func axExtractPoint(_ raw: AnyObject?) -> CGPoint? {
    guard let raw else { return nil }
    let ref = raw as CFTypeRef
    guard CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
    var point = CGPoint.zero
    return AXValueGetValue(ref as! AXValue, .cgPoint, &point) ? point : nil
}

private func axExtractSize(_ raw: AnyObject?) -> CGSize? {
    guard let raw else { return nil }
    let ref = raw as CFTypeRef
    guard CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
    var size = CGSize.zero
    return AXValueGetValue(ref as! AXValue, .cgSize, &size) ? size : nil
}

func axAttr(_ element: AXUIElement, _ name: String) -> AnyObject? {
    // Bound every AX message. A modal folder menu can otherwise stall a query until the menu closes.
    AXUIElementSetMessagingTimeout(element, 1.5)
    var value: AnyObject?
    let error = AXUIElementCopyAttributeValue(element, name as CFString, &value)
    return error == .success ? value : nil
}

func axAttrStatus(_ element: AXUIElement, _ name: String, timeout: Float = 1.5) -> (error: AXError, value: AnyObject?) {
    AXUIElementSetMessagingTimeout(element, timeout)
    var value: AnyObject?
    let error = AXUIElementCopyAttributeValue(element, name as CFString, &value)
    return (error, error == .success ? value : nil)
}

func axString(_ element: AXUIElement, _ name: String) -> String {
    axAttr(element, name) as? String ?? ""
}

enum AXStringRead: Equatable {
    case ok(String)
    case missing
    case fault
}

func axStringRead(_ element: AXUIElement, _ name: String) -> AXStringRead {
    let result = axAttrStatus(element, name)
    switch result.error {
    case .success:
        guard let value = result.value as? String else { return .fault }
        return .ok(value)
    case .noValue, .attributeUnsupported:
        return .missing
    default:
        return .fault
    }
}

func axStringReadValue(_ read: AXStringRead) -> String? {
    switch read {
    case .ok(let value):
        return value
    case .missing:
        return ""
    case .fault:
        return nil
    }
}

func axBool(_ element: AXUIElement, _ name: String) -> Bool? {
    if let value = axAttr(element, name) as? Bool { return value }
    if let number = axAttr(element, name) as? NSNumber { return number.boolValue }
    return nil
}

func axChildren(_ element: AXUIElement) -> [AXUIElement] {
    axAttr(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
}

func axActionNames(_ element: AXUIElement) -> [String] {
    AXUIElementSetMessagingTimeout(element, 1.5)
    var names: CFArray?
    let error = AXUIElementCopyActionNames(element, &names)
    guard error == .success, let array = names as? [String] else { return [] }
    return array
}

func axActionDescription(_ element: AXUIElement, _ action: String) -> String {
    AXUIElementSetMessagingTimeout(element, 1.5)
    var description: CFString?
    let error = AXUIElementCopyActionDescription(element, action as CFString, &description)
    guard error == .success, let description else { return "" }
    return description as String
}

func axParent(_ element: AXUIElement) -> AXUIElement? {
    guard let value = axAttr(element, kAXParentAttribute) else { return nil }
    return (value as! AXUIElement)
}


func axFrame(_ element: AXUIElement) -> CGRect? {
    guard let values = axCopyMultiple(element, attributes: frameAttributes),
          values.count == 2,
          let origin = axExtractPoint(values[0]),
          let size = axExtractSize(values[1]) else {
        return nil
    }
    return CGRect(origin: origin, size: size)
}

func axSame(_ lhs: AXUIElement?, _ rhs: AXUIElement?) -> Bool {
    switch (lhs, rhs) {
    case let (left?, right?):
        return CFEqual(left, right)
    default:
        return false
    }
}

/// Default ancestor-walk hop limit shared across composer, send_button, stop_button, and folder ownership checks.
let axDefaultAncestorMaxHops = 24

func axHasAncestor(_ element: AXUIElement, matching ancestor: AXUIElement, maxHops: Int = axDefaultAncestorMaxHops) -> Bool {
    var current: AXUIElement? = element
    for _ in 0..<maxHops {
        guard let node = current else { return false }
        if axSame(node, ancestor) { return true }
        current = axParent(node)
    }
    return false
}

func axFindAll(
    _ element: AXUIElement,
    maxDepth: Int,
    depth: Int = 0,
    where predicate: (AXUIElement) -> Bool,
    into output: inout [AXUIElement]
) {
    if predicate(element) {
        output.append(element)
    }
    if depth >= maxDepth { return }
    for child in axChildren(element) {
        axFindAll(child, maxDepth: maxDepth, depth: depth + 1, where: predicate, into: &output)
    }
}

@discardableResult
func axPress(_ element: AXUIElement, timeout: Float = 1.5) -> AXError {
    AXUIElementSetMessagingTimeout(element, timeout)
    return AXUIElementPerformAction(element, kAXPressAction as CFString)
}

@discardableResult
func axCancel(_ element: AXUIElement) -> AXError {
    AXUIElementSetMessagingTimeout(element, 1.5)
    return AXUIElementPerformAction(element, kAXCancelAction as CFString)
}

@discardableResult
func axSet(_ element: AXUIElement, _ name: String, _ value: CFTypeRef, timeout: Float = 1.5) -> AXError {
    AXUIElementSetMessagingTimeout(element, timeout)
    return AXUIElementSetAttributeValue(element, name as CFString, value)
}

/// Returns true when an AXError indicates a messaging timeout, IPC failure, or unresponsive target process.
func axIsTimeoutError(_ error: AXError) -> Bool {
    switch error {
    case .cannotComplete, .failure, .notImplemented:
        return true
    case .success,
         .invalidUIElement,
         .apiDisabled,
         .attributeUnsupported,
         .actionUnsupported,
         .noValue,
         .parameterizedAttributeUnsupported,
         .illegalArgument,
         .invalidUIElementObserver,
         .notificationUnsupported,
         .notificationAlreadyRegistered,
         .notificationNotRegistered,
         .notEnoughPrecision:
        return false
    @unknown default:
        return false
    }
}

func axDouble(_ element: AXUIElement, _ name: String) -> Double? {
    (axAttr(element, name) as? NSNumber)?.doubleValue
}

func axFind(
    _ element: AXUIElement,
    maxDepth: Int,
    depth: Int = 0,
    where predicate: (AXUIElement) -> Bool
) -> AXUIElement? {
    if predicate(element) { return element }
    if depth >= maxDepth { return nil }
    for child in axChildren(element) {
        if let found = axFind(child, maxDepth: maxDepth, depth: depth + 1, where: predicate) {
            return found
        }
    }
    return nil
}

/// Pure decision helper for display wake-up: never wakes a locked screen, wakes an asleep unlocked display.
enum DisplayWakeCoordinator {
    enum Outcome: Equatable {
        case ready
        case screenLocked
        case wokeUp
        case stillAsleep
    }

    static func ensureDisplayReady(
        isLocked: () -> Bool,
        isAsleep: () -> Bool,
        autoWakeEnabled: Bool = true,
        wake: () -> Void,
        waitUntilAwake: () -> Bool
    ) -> Outcome {
        if isLocked() { return .screenLocked }
        if !isAsleep() { return .ready }
        if !autoWakeEnabled { return .stillAsleep }
        wake()
        return waitUntilAwake() ? .wokeUp : .stillAsleep
    }
}

func wakeDisplayIfAsleep() {
    guard !isScreenLocked(), isDisplayAsleep() else { return }
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
    proc.arguments = ["-u", "-t", "2"]
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice
    do {
        try proc.run()
        // Wait briefly for user-activity assertion to take effect without blocking for full 2s.
        let deadline = Date().addingTimeInterval(0.4)
        while proc.isRunning && Date() < deadline && isDisplayAsleep() {
            usleep(40_000)
        }
    } catch {
        StderrLog.write("caffeinate wake failed: \(error)")
    }
}

func windowUnavailableReason() -> String? {
    if isScreenLocked() {
        return "macOS is locked; WindowServer will not expose the main window to Accessibility."
    }
    if isDisplayAsleep() {
        return "The display is asleep; the main window is temporarily unreadable."
    }
    return nil
}

enum GeminiAX {
    static let bundleID = "com.google.GeminiMacOS"
    static let appPath = "/Applications/Gemini.app"
    static let minimumWindowHeight: CGFloat = 200
    static let sidebarSearchSheetID = "janus.sidebarSearchSheet"

    static func isSearchSheetWindow(_ window: AXUIElement) -> Bool {
        axString(window, "AXIdentifier") == sidebarSearchSheetID
    }

    static func resolvedAppURL() -> URL {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
            ?? URL(fileURLWithPath: appPath)
    }

    static func sidebarSuffix(_ identifier: String) -> String {
        let prefix = "sidebar.conversation."
        if identifier.hasPrefix(prefix) {
            return String(identifier.dropFirst(prefix.count))
        }
        return identifier
    }

    static func runningApplication() -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
    }

    static func applicationElement(pid: pid_t) -> AXUIElement {
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, 1.5)
        return element
    }

    static func mainWindow(in application: AXUIElement) -> AXUIElement? {
        let windows = axAttr(application, kAXWindowsAttribute) as? [AXUIElement] ?? []
        var candidates: [(element: AXUIElement, main: Bool, title: String)] = []
        candidates.reserveCapacity(windows.count)
        for window in windows {
            guard let values = axCopyMultiple(window, attributes: windowAttributes), values.count == 6 else {
                continue
            }
            let subrole = values[0] as? String ?? ""
            let identifier = values[1] as? String ?? ""
            if subrole != "AXStandardWindow" || identifier == "open-panel" { continue }
            if identifier == sidebarSearchSheetID { continue }
            if let size = axExtractSize(values[3]), size.height < minimumWindowHeight { continue }
            let isMain = (values[4] as? Bool) ?? ((values[4] as? NSNumber)?.boolValue ?? false)
            let title = values[5] as? String ?? ""
            candidates.append((window, isMain, title))
        }
        if let main = candidates.first(where: \.main) {
            return main.element
        }
        if let titled = candidates.first(where: { $0.title == "Gemini" || $0.title.hasPrefix("Gemini ") }) {
            return titled.element
        }
        if let listed = candidates.first { return listed.element }
        if let main = axAttr(application, kAXMainWindowAttribute) {
            let window = main as! AXUIElement
            if !isSearchSheetWindow(window) { return window }
        }
        if let focused = axAttr(application, kAXFocusedWindowAttribute) {
            let window = focused as! AXUIElement
            if !isSearchSheetWindow(window) { return window }
        }
        return nil
    }

    struct SecondaryDialogCandidate {
        var element: AXUIElement
        var isSheet: Bool
    }

    struct SecondaryDialogScanResult {
        var candidates: [SecondaryDialogCandidate]
        var complete: Bool
    }

    /// Enumerates visible secondary dialogs: AXSheets attached to `mainWindow` and
    /// independent visible windows (e.g. `NSPanel` like `BundledMcpConsentWindow`).
    static func secondaryDialogCandidates(
        in application: AXUIElement,
        mainWindow: AXUIElement?,
        requireWindowOwnership: Bool = false
    ) -> [SecondaryDialogCandidate] {
        secondaryDialogCandidatesWithStatus(
            in: application,
            mainWindow: mainWindow,
            requireWindowOwnership: requireWindowOwnership
        ).candidates
    }

    static func secondaryDialogCandidatesWithStatus(
        in application: AXUIElement,
        mainWindow: AXUIElement?,
        requireWindowOwnership: Bool = false
    ) -> SecondaryDialogScanResult {
        var candidates: [SecondaryDialogCandidate] = []
        if let mainWindow,
           let sheet = axFind(mainWindow, maxDepth: 5, where: { axString($0, kAXRoleAttribute) == "AXSheet" }) {
            candidates.append(SecondaryDialogCandidate(element: sheet, isSheet: true))
        }
        guard let windowsRaw = axAttr(application, kAXWindowsAttribute),
              let windows = windowsRaw as? [AXUIElement] else {
            return SecondaryDialogScanResult(candidates: candidates, complete: false)
        }
        if requireWindowOwnership, let mainWindow, axParent(mainWindow) == nil {
            return SecondaryDialogScanResult(candidates: candidates, complete: false)
        }
        for window in windows {
            if let mainWindow, axSame(window, mainWindow) { continue }
            let identifier = axString(window, "AXIdentifier")
            if identifier == "open-panel" || identifier == sidebarSearchSheetID { continue }
            if axString(window, kAXSubroleAttribute) == "AXStandardWindow" { continue }
            if requireWindowOwnership {
                guard let mainWindow else { continue }
                guard let parent = axParent(window) else {
                    return SecondaryDialogScanResult(candidates: candidates, complete: false)
                }
                guard axSame(parent, mainWindow) else { continue }
            }
            guard let frame = axFrame(window),
                  frame.size.width.isFinite, frame.size.height.isFinite,
                  frame.size.width > 1, frame.size.height > 1 else {
                continue
            }
            candidates.append(SecondaryDialogCandidate(element: window, isSheet: false))
        }
        return SecondaryDialogScanResult(candidates: candidates, complete: true)
    }

    /// Filters secondary dialogs that appeared after a trusted pre-click baseline.
    static func newSecondaryDialogs(
        scan: SecondaryDialogScanResult,
        baseline: PreClickDialogBaseline?,
        currentMain: AXUIElement?,
        originalWindow: AXUIElement?
    ) -> [SecondaryDialogCandidate] {
        guard let baseline, baseline.complete,
              let currentMain, let originalWindow,
              axSame(currentMain, originalWindow),
              axSame(currentMain, baseline.window),
              scan.complete else {
            return []
        }
        return scan.candidates.filter { candidate in
            !baseline.elements.contains(where: { axSame($0, candidate.element) })
        }
    }

    static func splitPanes(in window: AXUIElement) -> [AXUIElement] {
        var splits: [AXUIElement] = []
        axFindAll(window, maxDepth: 4, where: { axString($0, kAXRoleAttribute) == "AXSplitGroup" }, into: &splits)
        guard let split = splits.first else { return [] }
        return axChildren(split).filter { axString($0, kAXRoleAttribute) != "AXSplitter" }
    }

    static func sidebarContainer(in window: AXUIElement) -> AXUIElement? {
        let panes = splitPanes(in: window)
        if panes.count >= 2 { return panes[0] }
        if let only = panes.first, containsOutline(only) { return only }
        return nil
    }

    static func contentContainer(in window: AXUIElement) -> AXUIElement? {
        let panes = splitPanes(in: window)
        if panes.count >= 2 { return panes.last }
        if let only = panes.first, !containsOutline(only) { return only }
        return nil
    }

    static func composer(in root: AXUIElement) -> AXUIElement? {
        var areas: [AXUIElement] = []
        axFindAll(root, maxDepth: 20, where: { axString($0, kAXRoleAttribute) == "AXTextArea" }, into: &areas)
        if let matched = areas.first(where: isComposer) {
            return matched
        }
        return areas.max { lhs, rhs in
            (axFrame(lhs)?.maxY ?? 0) < (axFrame(rhs)?.maxY ?? 0)
        }
    }

    private static func containsOutline(_ element: AXUIElement) -> Bool {
        var found: [AXUIElement] = []
        axFindAll(element, maxDepth: 4, where: {
            axString($0, kAXRoleAttribute) == "AXOutline" || axString($0, "AXIdentifier") == "sidebar_toggle"
        }, into: &found)
        return !found.isEmpty
    }

    private static func isComposer(_ element: AXUIElement) -> Bool {
        GeminiUICatalog.isComposerField(
            description: axString(element, kAXDescriptionAttribute),
            help: axString(element, kAXHelpAttribute)
        )
    }
}


func sidebarSelectedButton(
    in window: AXUIElement,
    sidebar: AXUIElement? = nil,
    candidateIDs: Set<String> = [],
    preferredChatUUID: String? = nil
) -> (chatUUID: String, button: AXUIElement)? {
    let container = sidebar ?? GeminiAX.sidebarContainer(in: window)
    let root = container ?? window
    let depth = container == nil ? 16 : 12
    var buttons: [(element: AXUIElement, identifier: String, description: String)] = []
    collectSidebarButtons(root, maxDepth: depth, depth: 0, into: &buttons)
    let preferredIDs: Set<String>
    if !candidateIDs.isEmpty {
        preferredIDs = candidateIDs
    } else if let preferredChatUUID {
        preferredIDs = SidebarLocate.seedCandidateIDs(preferredChatUUID)
    } else {
        preferredIDs = []
    }
    if !preferredIDs.isEmpty,
       let match = buttons.first(where: {
           SidebarLocate.sidebarButtonMatches(identifier: $0.identifier, candidateIDs: preferredIDs)
       }) {
        let state = selectionState(match.element)
        if state.row || state.button || state.value {
            return (GeminiAX.sidebarSuffix(match.identifier), match.element)
        }
    }
    var fallback: (chatUUID: String, button: AXUIElement)?
    for entry in buttons {
        let suffix = GeminiAX.sidebarSuffix(entry.identifier)
        guard !suffix.isEmpty else { continue }
        if !preferredIDs.isEmpty,
           SidebarLocate.sidebarButtonMatches(identifier: entry.identifier, candidateIDs: preferredIDs) {
            continue
        }
        let state = selectionState(entry.element)
        if state.row {
            return (suffix, entry.element)
        }
        if fallback == nil && (state.button || state.value) {
            fallback = (suffix, entry.element)
        }
    }
    return fallback
}

struct SidebarButtonSnapshot {
    var entries: [(element: AXUIElement, identifier: String, description: String, isSelected: Bool)]
    var scanComplete: Bool = true
    /// Action reads set this when a parent-row probe failed on a non-self-selected button.
    var hasIndeterminateSelection: Bool = false

    var conversationIDs: [String] {
        entries.compactMap { entry in
            let suffix = GeminiAX.sidebarSuffix(entry.identifier)
            return suffix.isEmpty ? nil : suffix
        }
    }

    var selectedChatUUID: String? {
        for entry in entries {
            let suffix = GeminiAX.sidebarSuffix(entry.identifier)
            guard !suffix.isEmpty, entry.isSelected else { continue }
            return suffix
        }
        return nil
    }
}

/// Surface selectors such as Agent are siblings of the scroll area.
enum SidebarActionScope {
    static func outline<Node>(in pane: Node, read: (Node) -> (role: String, children: [Node])?) -> Node? {
        var found: Node?
        func visit(_ node: Node, depth: Int, inScroll: Bool) -> Bool {
            guard depth <= 12, let (role, children) = read(node) else { return false }
            if role == "AXOutline" {
                guard inScroll, found == nil else { return false }
                found = node
                return true
            }
            if role == "AXButton" || role == "AXMenuButton" { return true }
            return children.allSatisfy { visit($0, depth: depth + 1, inScroll: inScroll || role == "AXScrollArea") }
        }
        return visit(pane, depth: 0, inScroll: false) ? found : nil
    }
}

func collectSidebarButtonSnapshot(
    in window: AXUIElement,
    sidebar: AXUIElement? = nil,
    deadline: CFAbsoluteTime = .infinity,
    forAction: Bool = false
) -> SidebarButtonSnapshot {
    guard let pane = sidebar ?? GeminiAX.sidebarContainer(in: window) else {
        return SidebarButtonSnapshot(entries: [], scanComplete: false)
    }
    let root: AXUIElement
    if forAction {
        guard let outline = SidebarActionScope.outline(in: pane, read: { node -> (String, [AXUIElement])? in
            guard CFAbsoluteTimeGetCurrent() < deadline,
                  let attrs = axCopyMultiple(node, attributes: sidebarScanAttributes, strict: true),
                  attrs.count == 6, let role = attrs[0] as? String else { return nil }
            return (role, attrs[3] as? [AXUIElement] ?? [])
        }) else { return SidebarButtonSnapshot(entries: [], scanComplete: false) }
        root = outline
    } else {
        root = pane
    }
    var scanned: [SidebarButtonScanEntry] = []
    var scanComplete = true
    var unidentifiedSelected = false
    collectSidebarButtons(
        root,
        maxDepth: 12,
        depth: 0,
        deadline: deadline,
        into: &scanned,
        forAction: forAction,
        scanComplete: &scanComplete,
        unidentifiedSelected: &unidentifiedSelected
    )
    let mapped = mapSidebarScanEntries(scanned, forAction: forAction)
    return SidebarButtonSnapshot(
        entries: mapped.entries,
        scanComplete: scanComplete,
        hasIndeterminateSelection: mapped.indeterminate || unidentifiedSelected
    )
}

/// Test hook: synthesize action snapshot from injected per-node AX reads (button/value/parent-row).
func sidebarActionSnapshotFromNodeReads(
    _ nodes: [(identifier: String, buttonSelected: Bool, valueSelected: Bool, rowSelected: Bool?)],
    scanComplete: Bool = true
) -> SidebarButtonSnapshot {
    let stub = AXUIElementCreateApplication(0)
    let scanned = nodes.map { node in
        SidebarButtonScanEntry(element: stub, identifier: node.identifier.hasPrefix("sidebar.conversation.")
            ? node.identifier : "sidebar.conversation." + node.identifier, description: "",
            buttonSelected: node.buttonSelected, valueSelected: node.valueSelected)
    }
    let mapped = mapSidebarScanEntries(scanned, forAction: true) { index, _ in nodes[index].rowSelected }
    return SidebarButtonSnapshot(entries: mapped.entries, scanComplete: scanComplete,
                                 hasIndeterminateSelection: mapped.indeterminate)
}

/// Test hook: same collection rules as production action scans (no `sidebar.conversation.` prefix injection).
func sidebarActionSnapshotFromRawAttributeReads(
    _ nodes: [(identifier: String, buttonSelected: Bool, valueSelected: Bool, rowSelected: Bool?)],
    scanComplete: Bool = true
) -> SidebarButtonSnapshot {
    let stub = AXUIElementCreateApplication(0)
    var unidentifiedSelected = false
    var scanned: [SidebarButtonScanEntry] = []
    var rowByScannedIndex: [Bool?] = []
    for node in nodes {
        if node.identifier.hasPrefix("sidebar.conversation.") {
            scanned.append(SidebarButtonScanEntry(
                element: stub,
                identifier: node.identifier,
                description: "",
                buttonSelected: node.buttonSelected,
                valueSelected: node.valueSelected
            ))
            rowByScannedIndex.append(node.rowSelected)
        } else if node.buttonSelected || node.valueSelected || node.rowSelected == true {
            unidentifiedSelected = true
        }
    }
    let mapped = mapSidebarScanEntries(scanned, forAction: true) { index, _ in rowByScannedIndex[index] }
    return SidebarButtonSnapshot(
        entries: mapped.entries,
        scanComplete: scanComplete,
        hasIndeterminateSelection: mapped.indeterminate || unidentifiedSelected
    )
}

private func mapSidebarScanEntries(
    _ scanned: [SidebarButtonScanEntry],
    forAction: Bool,
    readRow: (Int, AXUIElement) -> Bool? = { _, button in selectionRowStateCertain(button) }
) -> (entries: [(element: AXUIElement, identifier: String, description: String, isSelected: Bool)], indeterminate: Bool) {
    var indeterminate = false
    let anySelfSelected = forAction ? false : scanned.contains { $0.buttonSelected || $0.valueSelected }
    let entries = scanned.enumerated().map { index, entry -> (
        element: AXUIElement,
        identifier: String,
        description: String,
        isSelected: Bool
    ) in
        let selfSelected = entry.buttonSelected || entry.valueSelected
        let isSelected: Bool
        if forAction {
            if let row = readRow(index, entry.element) {
                isSelected = selfSelected || row
            } else if selfSelected {
                isSelected = true
            } else {
                indeterminate = true
                isSelected = false
            }
        } else if anySelfSelected {
            isSelected = selfSelected
        } else {
            isSelected = selfSelected || selectionRowState(entry.element)
        }
        return (entry.element, entry.identifier, entry.description, isSelected)
    }
    return (entries, indeterminate)
}

enum SidebarSelectionReadResult: Equatable {
    case selected(String)
    case noneSelected
    case unreadable
}

func readSelectedSidebarChatUUID(
    in window: AXUIElement,
    sidebar: AXUIElement? = nil,
    deadline: CFAbsoluteTime = .infinity
) -> SidebarSelectionReadResult {
    guard let root = sidebar ?? GeminiAX.sidebarContainer(in: window) else { return .unreadable }
    guard CFAbsoluteTimeGetCurrent() < deadline else { return .unreadable }
    if let early = collectSidebarSelectedEarly(
        root,
        maxDepth: 12,
        depth: 0,
        deadline: deadline
    ) {
        return .selected(early)
    }
    var scanned: [SidebarButtonScanEntry] = []
    var scanComplete = true
    var unusedUnidentified = false
    collectSidebarButtons(
        root,
        maxDepth: 12,
        depth: 0,
        deadline: deadline,
        into: &scanned,
        scanComplete: &scanComplete,
        unidentifiedSelected: &unusedUnidentified
    )
    for entry in scanned {
        guard CFAbsoluteTimeGetCurrent() < deadline else { return .unreadable }
        let suffix = GeminiAX.sidebarSuffix(entry.identifier)
        guard !suffix.isEmpty else { continue }
        if selectionRowState(entry.element) {
            return .selected(suffix)
        }
    }
    return scanComplete ? .noneSelected : .unreadable
}

/// Full sidebar scan for send/focus actions: rejects ambiguous multi-select and truncated scans.
func readSelectedSidebarChatUUIDForAction(
    in window: AXUIElement,
    sidebar: AXUIElement? = nil,
    deadline: CFAbsoluteTime = .infinity
) -> SidebarSelectionReadResult {
    guard let root = sidebar ?? GeminiAX.sidebarContainer(in: window) else { return .unreadable }
    guard CFAbsoluteTimeGetCurrent() < deadline else { return .unreadable }
    let snapshot = collectSidebarButtonSnapshot(
        in: window,
        sidebar: root,
        deadline: deadline,
        forAction: true
    )
    guard CFAbsoluteTimeGetCurrent() < deadline else { return .unreadable }
    return SidebarSelectionActionRead.fromSnapshot(snapshot)
}

enum SidebarSelectionActionRead {
    static func fromSnapshot(_ snapshot: SidebarButtonSnapshot) -> SidebarSelectionReadResult {
        guard snapshot.scanComplete else { return .unreadable }
        if snapshot.hasIndeterminateSelection { return .unreadable }
        var selected: [String] = []
        for entry in snapshot.entries where entry.isSelected {
            let suffix = GeminiAX.sidebarSuffix(entry.identifier)
            guard !suffix.isEmpty else { return .unreadable }
            selected.append(suffix)
        }
        if selected.count > 1 { return .unreadable }
        if let only = selected.first { return .selected(only) }
        return .noneSelected
    }
}

func selectedSidebarChatUUID(
    in window: AXUIElement,
    sidebar: AXUIElement? = nil,
    deadline: CFAbsoluteTime = .infinity
) -> String? {
    if case .selected(let uuid) = readSelectedSidebarChatUUID(in: window, sidebar: sidebar, deadline: deadline) {
        return uuid
    }
    return nil
}


func isSidebarButtonSelected(_ button: AXUIElement, expectedChatUUID: String) -> Bool? {
    isSidebarButtonSelected(button, candidateIDs: SidebarLocate.seedCandidateIDs(expectedChatUUID))
}

func isSidebarButtonSelected(_ button: AXUIElement, candidateIDs: Set<String>) -> Bool? {
    guard let state = selectionStateWithIdentifier(button) else { return nil }
    guard SidebarLocate.sidebarButtonMatches(identifier: state.identifier, candidateIDs: candidateIDs) else {
        return nil
    }
    return state.row || state.button || state.value
}

private struct SidebarButtonScanEntry {
    var element: AXUIElement
    var identifier: String
    var description: String
    var buttonSelected: Bool
    var valueSelected: Bool
}

private let sidebarScanAttributes: CFArray = [
    kAXRoleAttribute,
    "AXIdentifier",
    kAXDescriptionAttribute,
    kAXChildrenAttribute,
    kAXSelectedAttribute,
    kAXValueAttribute,
] as CFArray

private func collectSidebarSelectedEarly(
    _ element: AXUIElement,
    maxDepth: Int,
    depth: Int,
    deadline: CFAbsoluteTime
) -> String? {
    guard CFAbsoluteTimeGetCurrent() < deadline else { return nil }
    guard let values = axCopyMultiple(element, attributes: sidebarScanAttributes), values.count == 6 else {
        return nil
    }
    let role = values[0] as? String ?? ""
    let identifier = values[1] as? String ?? ""
    if role == "AXButton", identifier.hasPrefix("sidebar.conversation.") {
        let buttonSelected = asBool(values[4])
        let valueSelected = asBool(values[5]) || (values[5] as? String == "1")
        if buttonSelected || valueSelected {
            let suffix = GeminiAX.sidebarSuffix(identifier)
            return suffix.isEmpty ? nil : suffix
        }
        return nil
    }
    if depth >= maxDepth || role == "AXMenu" || role == "AXMenuBar" { return nil }
    let children = values[3] as? [AXUIElement] ?? []
    for child in children {
        if let found = collectSidebarSelectedEarly(child, maxDepth: maxDepth, depth: depth + 1, deadline: deadline) {
            return found
        }
    }
    return nil
}

private func selectionRowState(_ button: AXUIElement) -> Bool {
    selectionRowStateCertain(button) ?? false
}

/// Parent AXRow selection; `nil` when the parent walk failed (distinct from “not selected”).
private func selectionRowStateCertain(_ button: AXUIElement) -> Bool? {
    guard let initial = axCopyMultiple(button, attributes: buttonSelectAttributes, strict: true),
          initial.count == 4 else { return nil }
    var nextParent: AXUIElement? = initial[2].map { $0 as! AXUIElement }
    for _ in 0..<6 {
        guard let parent = nextParent else { return nil }
        guard let values = axCopyMultiple(parent, attributes: parentSelectAttributes, strict: true), values.count == 3 else {
            return nil
        }
        let role = values[0] as? String ?? ""
        if role == "AXRow" || role == "AXCell" || role == "AXGroup" {
            if asBool(values[1]) { return true }
        }
        if role == "AXOutline" || role == "AXScrollArea" { return false }
        nextParent = values[2].map { $0 as! AXUIElement }
    }
    return nil
}

private func collectSidebarButtons(
    _ element: AXUIElement,
    maxDepth: Int,
    depth: Int,
    deadline: CFAbsoluteTime,
    into output: inout [SidebarButtonScanEntry],
    forAction: Bool = false,
    scanComplete: inout Bool,
    unidentifiedSelected: inout Bool
) {
    guard CFAbsoluteTimeGetCurrent() < deadline else {
        scanComplete = false
        return
    }
    guard let values = axCopyMultiple(element, attributes: sidebarScanAttributes, strict: forAction), values.count == 6 else {
        scanComplete = false
        return
    }
    let role = values[0] as? String ?? ""
    let identifier = values[1] as? String ?? ""
    if role == "AXButton" {
        let buttonSelected = asBool(values[4])
        let valueSelected = asBool(values[5]) || (values[5] as? String == "1")
        if identifier.hasPrefix("sidebar.conversation.") {
            output.append(SidebarButtonScanEntry(
                element: element,
                identifier: identifier,
                description: values[2] as? String ?? "",
                buttonSelected: buttonSelected,
                valueSelected: valueSelected
            ))
            return
        }
        if forAction && (buttonSelected || valueSelected) {
            unidentifiedSelected = true
        }
    }
    if role == "AXMenu" || role == "AXMenuBar" { return }
    if forAction && (role.isEmpty || ((depth == 0 || ["AXOutline", "AXRow", "AXScrollArea"].contains(role))
        && !(values[3] is [AXUIElement]))) { scanComplete = false; return }
    let start = output.count
    defer {
        if forAction && role == "AXRow" && asBool(values[4]) && start == output.count {
            unidentifiedSelected = true
        }
    }
    let children = values[3] as? [AXUIElement] ?? []
    if depth >= maxDepth {
        if !children.isEmpty { scanComplete = false }
        return
    }
    for child in children {
        collectSidebarButtons(
            child,
            maxDepth: maxDepth,
            depth: depth + 1,
            deadline: deadline,
            into: &output,
            forAction: forAction,
            scanComplete: &scanComplete,
            unidentifiedSelected: &unidentifiedSelected
        )
    }
}

private func collectSidebarButtons(
    _ element: AXUIElement,
    maxDepth: Int,
    depth: Int,
    deadline: CFAbsoluteTime,
    into output: inout [SidebarButtonScanEntry]
) {
    var unusedComplete = true
    var unusedUnidentified = false
    collectSidebarButtons(
        element,
        maxDepth: maxDepth,
        depth: depth,
        deadline: deadline,
        into: &output,
        scanComplete: &unusedComplete,
        unidentifiedSelected: &unusedUnidentified
    )
}

private func collectSidebarButtons(
    _ element: AXUIElement,
    maxDepth: Int,
    depth: Int,
    into output: inout [(element: AXUIElement, identifier: String, description: String)]
) {
    var entries: [SidebarButtonScanEntry] = []
    collectSidebarButtons(element, maxDepth: maxDepth, depth: depth, deadline: .infinity, into: &entries)
    output.append(contentsOf: entries.map { ($0.element, $0.identifier, $0.description) })
}

private let buttonSelectAttributes: CFArray = [
    kAXSelectedAttribute,
    kAXValueAttribute,
    kAXParentAttribute,
    "AXIdentifier",
] as CFArray

private let parentSelectAttributes: CFArray = [
    kAXRoleAttribute,
    kAXSelectedAttribute,
    kAXParentAttribute,
] as CFArray

private func asBool(_ value: AnyObject?) -> Bool {
    if let b = value as? Bool { return b }
    if let n = value as? NSNumber { return n.boolValue }
    return false
}

private func selectionState(_ button: AXUIElement) -> (button: Bool, value: Bool, row: Bool) {
    guard let state = selectionStateWithIdentifier(button) else {
        return (false, false, false)
    }
    return (state.button, state.value, state.row)
}

private func selectionStateWithIdentifier(
    _ button: AXUIElement
) -> (button: Bool, value: Bool, row: Bool, identifier: String)? {
    guard let initial = axCopyMultiple(button, attributes: buttonSelectAttributes),
          initial.count == 4 else { return nil }
    let buttonSelected = asBool(initial[0])
    let valueSelected = asBool(initial[1]) || (initial[1] as? String == "1")
    let identifier = initial[3] as? String ?? ""
    var rowSelected = false
    var nextParent: AXUIElement? = initial[2].map { $0 as! AXUIElement }
    for _ in 0..<6 {
        guard let parent = nextParent else { break }
        guard let values = axCopyMultiple(parent, attributes: parentSelectAttributes), values.count == 3 else { break }
        let role = values[0] as? String ?? ""
        if role == "AXRow" || role == "AXCell" || role == "AXGroup" {
            if asBool(values[1]) {
                rowSelected = true
                break
            }
        }
        if role == "AXOutline" || role == "AXScrollArea" { break }
        nextParent = values[2].map { $0 as! AXUIElement }
    }
    return (buttonSelected, valueSelected, rowSelected, identifier)
}
