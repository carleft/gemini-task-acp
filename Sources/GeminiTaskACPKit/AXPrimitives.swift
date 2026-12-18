import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

func axAttr(_ element: AXUIElement, _ name: String) -> AnyObject? {
    // Bound every AX message. A modal folder menu can otherwise stall a query until the menu closes.
    AXUIElementSetMessagingTimeout(element, 1.5)
    var value: AnyObject?
    let error = AXUIElementCopyAttributeValue(element, name as CFString, &value)
    return error == .success ? value : nil
}

func axString(_ element: AXUIElement, _ name: String) -> String {
    axAttr(element, name) as? String ?? ""
}

func axBool(_ element: AXUIElement, _ name: String) -> Bool? {
    if let value = axAttr(element, name) as? Bool { return value }
    if let number = axAttr(element, name) as? NSNumber { return number.boolValue }
    return nil
}

func axChildren(_ element: AXUIElement) -> [AXUIElement] {
    axAttr(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
}

func axParent(_ element: AXUIElement) -> AXUIElement? {
    guard let value = axAttr(element, kAXParentAttribute) else { return nil }
    return (value as! AXUIElement)
}

/// Normalized alpha of the first character's `AXForegroundColor`, or nil when
/// the parameterized attribute is missing. Call this only for text leaves.
func axForegroundAlpha(_ element: AXUIElement) -> Double? {
    var range = CFRange(location: 0, length: 1)
    guard let parameter = AXValueCreate(.cfRange, &range) else { return nil }
    AXUIElementSetMessagingTimeout(element, 1.5)
    var value: CFTypeRef?
    let error = AXUIElementCopyParameterizedAttributeValue(
        element,
        kAXAttributedStringForRangeParameterizedAttribute as CFString,
        parameter,
        &value
    )
    guard error == .success, let value else { return nil }
    guard let attributed = value as? NSAttributedString, attributed.length > 0 else { return nil }
    let name = kAXForegroundColorTextAttribute.takeUnretainedValue() as String
    let key = NSAttributedString.Key(name)
    guard let raw = attributed.attribute(key, at: 0, effectiveRange: nil) else { return nil }
    if let color = raw as? NSColor {
        return Double(color.cgColor.alpha)
    }
    let object = raw as CFTypeRef
    guard CFGetTypeID(object) == CGColor.typeID else { return nil }
    return Double((object as! CGColor).alpha)
}

func axFrame(_ element: AXUIElement) -> CGRect? {
    var origin = CGPoint.zero
    var size = CGSize.zero
    guard let position = axAttr(element, kAXPositionAttribute),
          let extent = axAttr(element, kAXSizeAttribute),
          AXValueGetValue(position as! AXValue, .cgPoint, &origin),
          AXValueGetValue(extent as! AXValue, .cgSize, &size) else {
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
func axPress(_ element: AXUIElement) -> AXError {
    AXUIElementSetMessagingTimeout(element, 1.5)
    return AXUIElementPerformAction(element, kAXPressAction as CFString)
}

@discardableResult
func axCancel(_ element: AXUIElement) -> AXError {
    AXUIElementPerformAction(element, kAXCancelAction as CFString)
}

@discardableResult
func axSet(_ element: AXUIElement, _ name: String, _ value: CFTypeRef) -> AXError {
    AXUIElementSetAttributeValue(element, name as CFString, value)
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

func isScreenLocked() -> Bool {
    guard let raw = CGSessionCopyCurrentDictionary() else { return false }
    let dict = raw as NSDictionary
    if let locked = dict["CGSSessionScreenIsLocked"] as? Bool { return locked }
    if let locked = dict["CGSSessionScreenIsLocked"] as? NSNumber { return locked.boolValue }
    return false
}

func isDisplayAsleep() -> Bool {
    CGDisplayIsAsleep(CGMainDisplayID()) != 0
}

func windowUnavailableReason() -> String? {
    if isScreenLocked() {
        return "macOS 正在锁屏，WindowServer 不会把主窗口交给辅助功能。"
    }
    if isDisplayAsleep() {
        return "显示器正在休眠，主窗口暂时不可读。"
    }
    return nil
}

enum GeminiAX {
    static let bundleID = "com.google.GeminiMacOS"
    static let appPath = "/Applications/Gemini.app"
    static let minimumWindowHeight: CGFloat = 200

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
        let candidates = windows.filter { window in
            let subrole = axString(window, kAXSubroleAttribute)
            let identifier = axString(window, "AXIdentifier")
            if subrole != "AXStandardWindow" || identifier == "open-panel" { return false }
            if let frame = axFrame(window), frame.height < minimumWindowHeight { return false }
            return true
        }
        if let main = candidates.first(where: { axBool($0, kAXMainAttribute) == true }) {
            return main
        }
        if let titled = candidates.first(where: { window in
            let title = axString(window, kAXTitleAttribute)
            return title == "Gemini" || title.hasPrefix("Gemini ")
        }) {
            return titled
        }
        if let listed = candidates.first { return listed }
        if let main = axAttr(application, kAXMainWindowAttribute) {
            return (main as! AXUIElement)
        }
        if let focused = axAttr(application, kAXFocusedWindowAttribute) {
            return (focused as! AXUIElement)
        }
        return nil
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
        let description = axString(element, kAXDescriptionAttribute)
        let help = axString(element, kAXHelpAttribute)
        let folded = description.lowercased()
        return description.contains("分配任务") || description.contains("接下来做什么") || description.contains("问问")
            || folded.contains("assign") || folded.contains("ask") || folded.contains("what's next")
            || help.contains("Gemini")
    }
}

struct SidebarHit {
    var identifier: String
    var description: String
    var selected: Bool
    var reason: String
}

func sidebarHits(in window: AXUIElement) -> [SidebarHit] {
    let root = GeminiAX.sidebarContainer(in: window) ?? window
    let depth = GeminiAX.sidebarContainer(in: window) == nil ? 16 : 12
    var buttons: [AXUIElement] = []
    axFindAll(root, maxDepth: depth, where: { element in
        axString(element, kAXRoleAttribute) == "AXButton"
            && axString(element, "AXIdentifier").hasPrefix("sidebar.conversation.")
    }, into: &buttons)
    return buttons.map { button in
        let selected = selectionState(button)
        let flagged = selected.button || selected.value || selected.row
        let reason: String
        if selected.row {
            reason = "row"
        } else if selected.button {
            reason = "button"
        } else if selected.value {
            reason = "value"
        } else {
            reason = "none"
        }
        return SidebarHit(
            identifier: axString(button, "AXIdentifier"),
            description: axString(button, kAXDescriptionAttribute),
            selected: flagged,
            reason: reason
        )
    }
}

func chosenSidebar(_ hits: [SidebarHit]) -> SidebarHit? {
    let selected = hits.filter(\.selected)
    if let row = selected.first(where: { $0.reason == "row" }) { return row }
    return selected.first
}

private func selectionState(_ button: AXUIElement) -> (button: Bool, value: Bool, row: Bool) {
    let buttonSelected = axBool(button, kAXSelectedAttribute) == true
    let valueSelected = axBool(button, kAXValueAttribute) == true || axString(button, kAXValueAttribute) == "1"
    var rowSelected = false
    var current: AXUIElement? = button
    for _ in 0..<6 {
        guard let parent = current.flatMap(axParent) else { break }
        let role = axString(parent, kAXRoleAttribute)
        if role == "AXRow" || role == "AXCell" || role == "AXGroup" {
            if axBool(parent, kAXSelectedAttribute) == true {
                rowSelected = true
                break
            }
        }
        if role == "AXOutline" || role == "AXScrollArea" { break }
        current = parent
    }
    return (buttonSelected, valueSelected, rowSelected)
}
