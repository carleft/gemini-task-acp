import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

struct CopyButtonLive {
    var kind: CopyKind
    var identifier: String
    var label: String
    var frame: CGRect
    var element: AXUIElement
    var rowIndex: Int?
}

struct RichCopyTarget {
    var rowIndex: Int
    var codeCharacters: Int
    var embeddedFenceMarkers: Int
    var tableLines: Int
    var indentedLines: Int
    var element: AXUIElement
    var label: String
}

struct AXProbeSnapshot {
    var pid: pid_t
    var windowTitle: String
    var frontmost: String?
    var sidebar: [SidebarHit]
    var selected: SidebarHit?
    var contentFrame: CGRect
    var atoms: [TextAtom]
    var composerExcluded: Bool
    var stopButton: Bool
    var copyButtons: [CopyButtonLive]
    var outline: [String]
    var roleCounts: [String: Int]
    var walkMs: Double
    var latestText: String
    var latestReason: String
    var messageRows: [MessageRowSummary]
    var embeddedFenceMarkers: Int
    var conversationCodeCharacters: Int
    var conversationCodeFences: Int
    var conversationEmbeddedFences: Int
    var richCopy: RichCopyTarget?
}

struct MessageRowSummary {
    var index: Int
    var minY: Double?
    var headingCharacters: Int
    var bodyCharacters: Int
    var codeCharacters: Int
    var fenceMarkers: Int
    var embeddedFenceMarkers: Int
    var hasCopyResponse: Bool
}

enum GeminiAXProbe {
    static func snapshot(outline: Bool) throws -> AXProbeSnapshot {
        guard AXIsProcessTrusted() else { throw AXProbeError.notTrusted }
        guard let app = GeminiAX.runningApplication() else { throw AXProbeError.notRunning }
        let application = GeminiAX.applicationElement(pid: app.processIdentifier)
        guard let window = GeminiAX.mainWindow(in: application) else {
            throw AXProbeError.noWindow(windowUnavailableReason() ?? "Gemini 在运行，但没有可读的标准主窗口。")
        }
        let started = CFAbsoluteTimeGetCurrent()
        let sidebar = GeminiAX.sidebarContainer(in: window)
        let content = GeminiAX.contentContainer(in: window) ?? window
        let composer = GeminiAX.composer(in: content)
        let collector = TreeCollector.collect(
            content: content,
            composer: composer,
            sidebar: sidebar,
            includeOutline: outline
        )
        let elapsed = (CFAbsoluteTimeGetCurrent() - started) * 1000
        return AXProbeSnapshot(
            pid: app.processIdentifier,
            windowTitle: axString(window, kAXTitleAttribute),
            frontmost: NSWorkspace.shared.frontmostApplication?.localizedName,
            sidebar: sidebarHits(in: window),
            selected: nil,
            contentFrame: axFrame(content) ?? .null,
            atoms: collector.atoms,
            composerExcluded: composer != nil,
            stopButton: collector.stopButton,
            copyButtons: collector.copyButtons,
            outline: collector.outline,
            roleCounts: collector.roleCounts,
            walkMs: (elapsed * 10).rounded() / 10,
            latestText: collector.latest.text,
            latestReason: collector.latest.reason,
            messageRows: collector.rowSummaries,
            embeddedFenceMarkers: collector.latest.embeddedFences,
            conversationCodeCharacters: collector.conversationCodeCharacters,
            conversationCodeFences: collector.conversationCodeFences,
            conversationEmbeddedFences: collector.conversationEmbeddedFences,
            richCopy: collector.richCopy
        ).selectingSidebar()
    }
}

enum AXProbeError: Error, CustomStringConvertible {
    case notTrusted
    case notRunning
    case noWindow(String)

    var description: String {
        switch self {
        case .notTrusted:
            return "没有辅助功能权限。请在系统设置 > 隐私与安全性 > 辅助功能里允许运行 \(Product.name) 的终端。"
        case .notRunning:
            return "Gemini.app 没有在运行。这次探针不会把它拉起来。"
        case .noWindow(let message):
            return message
        }
    }

    var exitCode: Int32 {
        switch self {
        case .notTrusted:
            return 10
        case .notRunning, .noWindow:
            return 11
        }
    }
}

private struct TreeCollector {
    var composer: AXUIElement?
    var sidebar: AXUIElement?
    var includeOutline: Bool
    var atoms: [TextAtom] = []

    init(composer: AXUIElement?, sidebar: AXUIElement?, includeOutline: Bool) {
        self.composer = composer
        self.sidebar = sidebar
        self.includeOutline = includeOutline
    }

    static func collect(
        content: AXUIElement,
        composer: AXUIElement?,
        sidebar: AXUIElement?,
        includeOutline: Bool
    ) -> TreeCollector {
        var collector = TreeCollector(composer: composer, sidebar: sidebar, includeOutline: includeOutline)
        collector.walk(content, depth: 0)
        return collector
    }
    var copyButtons: [CopyButtonLive] = []
    var outline: [String] = []
    var roleCounts: [String: Int] = [:]
    var stopButton = false
    private var rows: [RowCapture] = []
    private var order = 0
    private let maxDepth = 25
    private let outlineDepth = 12
    private let outlineLimit = 140

    var latest: (text: String, reason: String, embeddedFences: Int) {
        let assistants = rows.filter(\.hasCopyResponse)
        let pool = assistants.isEmpty ? rows.filter { !$0.body.isEmpty || !$0.code.isEmpty } : assistants
        guard let row = pool.max(by: { !isLater($0, than: $1) }) else {
            return ("", "no-message-row", 0)
        }
        let text = (row.body + row.code).filter { !$0.isEmpty }.joined(separator: "\n")
        let reason = row.hasCopyResponse ? "last-copy-response-row" : "last-text-row"
        return (text, reason, row.embeddedFenceMarkers)
    }

    var conversationCodeCharacters: Int {
        rows.reduce(0) { $0 + $1.code.joined().count }
    }

    var conversationEmbeddedFences: Int {
        rows.reduce(0) { $0 + $1.embeddedFenceMarkers }
    }

    var conversationCodeFences: Int {
        rows.reduce(0) { total, row in
            total + ProbeLogic.textStats(row.code.joined(separator: "\n")).fenceMarkers
        }
    }

    var richCopy: RichCopyTarget? {
        let candidates = rows.filter { row in
            row.messageCopy != nil && (
                row.embeddedFenceMarkers > 0 || row.code.joined().count > 80 || row.codeWidgets > 0 || row.tableCopies > 0
            )
        }
        guard let best = candidates.max(by: { score($0) < score($1) }), let element = best.messageCopy else {
            return nil
        }
        let stats = ProbeLogic.textStats((best.body + best.code).joined(separator: "\n"))
        return RichCopyTarget(
            rowIndex: best.index,
            codeCharacters: best.code.joined().count,
            embeddedFenceMarkers: best.embeddedFenceMarkers,
            tableLines: stats.tableLines,
            indentedLines: stats.indentedLines,
            element: element,
            label: best.messageCopyLabel
        )
    }

    private func score(_ row: RowCapture) -> Int {
        row.embeddedFenceMarkers * 1_000_000 + row.codeWidgets * 10_000 + row.tableCopies * 5_000 + row.code.joined().count
    }

    var rowSummaries: [MessageRowSummary] {
        rows.suffix(8).map { row in
            let text = (row.body + row.code).joined(separator: "\n")
            return MessageRowSummary(
                index: row.index,
                minY: row.hasFrame ? Double(row.minY) : nil,
                headingCharacters: row.heading.count,
                bodyCharacters: row.body.joined().count,
                codeCharacters: row.code.joined().count,
                fenceMarkers: ProbeLogic.textStats(text).fenceMarkers,
                embeddedFenceMarkers: row.embeddedFenceMarkers,
                hasCopyResponse: row.hasCopyResponse
            )
        }
    }

    mutating func walk(_ element: AXUIElement, depth: Int, row: Int? = nil, inCode: Bool = false) {
        if depth > maxDepth { return }
        if axSame(element, composer) || axSame(element, sidebar) { return }
        let role = axString(element, kAXRoleAttribute)
        if role == "AXOutline" || role == "AXMenu" || role == "AXMenuBar" { return }
        roleCounts[role.isEmpty ? "(none)" : role, default: 0] += 1
        recordOutline(element, role: role, depth: depth)

        if role == "AXRow" {
            let frame = axFrame(element)
            rows.append(RowCapture(index: rows.count, minY: frame?.minY ?? 0, hasFrame: frame != nil))
            let index = rows.count - 1
            for child in axChildren(element) {
                walk(child, depth: depth + 1, row: index, inCode: false)
            }
            return
        }

        if role == "AXButton" {
            noteButton(element, row: row)
            return
        }

        let children = axChildren(element)
        let marksCode = inCode || children.contains { axString($0, "AXIdentifier").contains("code-widget") }
        let textRoles: Set<String> = ["AXStaticText", "AXHeading", "AXTextField", "AXTextArea"]
        if textRoles.contains(role) {
            let childHasText = children.contains { textRoles.contains(axString($0, kAXRoleAttribute)) }
            if !childHasText {
                noteText(element, role: role, row: row, inCode: marksCode)
            }
            if role == "AXStaticText" { return }
        }

        for child in children {
            walk(child, depth: depth + 1, row: row, inCode: marksCode)
        }
    }

    private mutating func noteButton(_ element: AXUIElement, row: Int?) {
        let identifier = axString(element, "AXIdentifier")
        if identifier == "stop_button" {
            stopButton = true
        }
        let title = axString(element, kAXTitleAttribute)
        let description = axString(element, kAXDescriptionAttribute)
        let help = axString(element, kAXHelpAttribute)
        if let row, description.contains("```") {
            rows[row].embeddedFenceMarkers += ProbeLogic.textStats(description).fenceMarkers
        }
        guard let kind = ProbeLogic.classifyCopyControl(
            identifier: identifier,
            title: title,
            description: description,
            help: help
        ) else { return }
        let label = [title, description, help].first { !$0.isEmpty && $0.count <= 80 } ?? kind.rawValue
        let pressable = ProbeLogic.isPressableCopy(identifier: identifier, label: label)
        if let row, pressable {
            if kind == .message {
                rows[row].hasCopyResponse = true
                rows[row].messageCopy = element
                rows[row].messageCopyLabel = label
            } else if kind == .codeBlock {
                rows[row].codeWidgets += 1
            } else if kind == .table {
                rows[row].tableCopies += 1
            }
        }
        guard pressable else { return }
        copyButtons.append(CopyButtonLive(
            kind: kind,
            identifier: identifier,
            label: label,
            frame: axFrame(element) ?? .null,
            element: element,
            rowIndex: row
        ))
    }

    private mutating func noteText(_ element: AXUIElement, role: String, row: Int?, inCode: Bool) {
        let value = axString(element, kAXValueAttribute)
        let description = axString(element, kAXDescriptionAttribute)
        let text = value.isEmpty ? description : value
        guard !text.isEmpty else { return }
        atoms.append(TextAtom(text: text, frame: axFrame(element) ?? .zero, role: role, order: order))
        order += 1
        guard let row else { return }
        if role == "AXHeading" && rows[row].heading.isEmpty && !inCode {
            rows[row].heading = text
            return
        }
        if inCode {
            if isLanguageBadge(text) { return }
            rows[row].code.append(text)
        } else if role != "AXHeading" {
            rows[row].body.append(text)
        }
    }

    private func isLater(_ lhs: RowCapture, than rhs: RowCapture) -> Bool {
        if lhs.hasFrame && rhs.hasFrame && abs(lhs.minY - rhs.minY) > 1 {
            return lhs.minY > rhs.minY
        }
        return lhs.index > rhs.index
    }

    private mutating func recordOutline(_ element: AXUIElement, role: String, depth: Int) {
        guard includeOutline, depth <= outlineDepth, outline.count < outlineLimit else { return }
        let identifier = axString(element, "AXIdentifier")
        let description = axString(element, kAXDescriptionAttribute)
        var pieces = [String(repeating: "  ", count: depth) + (role.isEmpty ? "(none)" : role)]
        if !identifier.isEmpty {
            pieces.append("id=\(clip(identifier, 80))")
        }
        if !description.isEmpty, description.count <= 32 {
            pieces.append("desc=\(clip(description, 32))")
        }
        if let frame = axFrame(element), frame.width > 1 {
            pieces.append(String(format: "x=%.0f y=%.0f", frame.minX, frame.minY))
        }
        outline.append(pieces.joined(separator: " "))
    }
}

private struct RowCapture {
    var index: Int
    var minY: CGFloat
    var hasFrame: Bool
    var heading = ""
    var body: [String] = []
    var code: [String] = []
    var embeddedFenceMarkers = 0
    var hasCopyResponse = false
    var messageCopy: AXUIElement?
    var messageCopyLabel = ""
    var codeWidgets = 0
    var tableCopies = 0
}

private func isLanguageBadge(_ text: String) -> Bool {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.count <= 24 && !trimmed.contains("\n") && !trimmed.contains(" ")
}

private func clip(_ text: String, _ limit: Int) -> String {
    let oneLine = text.replacingOccurrences(of: "\n", with: " ")
    if oneLine.count <= limit { return oneLine }
    return String(oneLine.prefix(limit)) + "…"
}

private extension AXProbeSnapshot {
    func selectingSidebar() -> AXProbeSnapshot {
        var copy = self
        copy.selected = chosenSidebar(sidebar)
        return copy
    }
}

func chooseCopyButton(_ buttons: [CopyButtonLive], assistantFrame: CGRect) -> CopyButtonLive? {
    let pressable = buttons.filter { ProbeLogic.isPressableCopy(identifier: $0.identifier, label: $0.label) }
    func inside(_ button: CopyButtonLive) -> Bool {
        guard assistantFrame.width > 1, assistantFrame.height > 1, button.frame.width > 1 else { return false }
        let expanded = assistantFrame.insetBy(dx: -40, dy: -50)
        return expanded.contains(CGPoint(x: button.frame.midX, y: button.frame.midY))
    }
    let scoped = pressable.filter(inside)
    let source = scoped.isEmpty ? pressable : scoped
    func bottomMost(_ kind: CopyKind) -> CopyButtonLive? {
        source.filter { $0.kind == kind }.max { $0.frame.maxY < $1.frame.maxY }
    }
    if let message = bottomMost(.message) { return message }
    if let code = bottomMost(.codeBlock) { return code }
    return source.max { $0.frame.maxY < $1.frame.maxY }
}
