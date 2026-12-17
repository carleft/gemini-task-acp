import AppKit
import ApplicationServices
import Foundation

struct ProbeOptions {
    var json = false
    var full = false
    var outline = false
    var copy = false
    var copyRich = false
    var watch = false
    var samples = 1
    var intervalMs = 250
}

public enum GeminiTaskACPCLI {
    public static func run(arguments: [String]) -> Int32 {
        if arguments.contains("--help") || arguments.contains("-h") {
            FileHandle.standardOutput.write(Data(helpText.utf8))
            return 0
        }
        let mock = arguments.contains("--mock")
        let args = arguments.filter { $0 != "--mock" }
        if args.isEmpty || args == ["acp"] {
            return AcpServer.run(mock: mock)
        }
        if args[0] == "--version" || args[0] == "-v" {
            FileHandle.standardOutput.write(Data((Product.cliVersionLine + "\n").utf8))
            return 0
        }
        switch args[0] {
        case "probe-ax":
            break
        case "doctor":
            return DoctorCommand.run(Array(args.dropFirst()))
        default:
            log("未知命令 \(args[0])。\(usage)")
            return 2
        }
        switch parse(Array(args.dropFirst())) {
        case .failure(let error):
            log(error.description)
            return 2
        case .success(let options):
            return probe(options)
        }
    }

    private static func probe(_ options: ProbeOptions) -> Int32 {
        let store = AccountResolver.resolveStore()
        let storeReport = readStore(store)
        var axError: AXProbeError?
        var snapshots: [AXProbeSnapshot] = []
        let sampleCount = options.watch ? options.samples : 1
        if !options.json {
            log("\(Product.name): 读取 Gemini 辅助功能树")
        }
        for index in 0..<sampleCount {
            do {
                snapshots.append(try GeminiAXProbe.snapshot(outline: options.outline && index == 0))
            } catch let error as AXProbeError {
                axError = error
                break
            } catch {
                axError = .noWindow(error.localizedDescription)
                break
            }
            if index + 1 < sampleCount {
                usleep(UInt32(options.intervalMs) * 1000)
            }
        }

        let frontmostAtStart = snapshots.first?.frontmost
        var copyReport: CopyReport?
        var frontmostAtEnd = snapshots.last?.frontmost
        if (options.copy || options.copyRich), let last = snapshots.last {
            copyReport = performCopy(on: last, rich: options.copyRich)
            frontmostAtEnd = NSWorkspace.shared.frontmostApplication?.localizedName
        }

        let report = makeReport(
            options: options,
            store: store,
            storeReport: storeReport,
            snapshots: snapshots,
            axError: axError,
            copyReport: copyReport,
            frontmostAtStart: frontmostAtStart,
            frontmostAtEnd: frontmostAtEnd
        )
        emit(report, json: options.json)
        if let axError, snapshots.isEmpty {
            return axError.exitCode
        }
        return 0
    }
}

private struct StoreReport {
    var readable: Bool
    var corpus: IDCorpus?
    var error: String?
}

private struct CopyReport {
    var pressed = false
    var kind: String?
    var label: String?
    var pasteCharacters: Int?
    var pasteLines: Int?
    var pasteFences: Int?
    var pasteClosedFences: Int?
    var pasteIndented: Int?
    var pasteTableLines: Int?
    var pasteTypes: [String]?
    var rowIndex: Int?
    var axCodeCharacters: Int?
    var axEmbeddedFences: Int?
    var pastePreview: String?
    var pasteText: String?
    var effect: String = "not-run"
    var stringRestored: Bool?
    var signatureRestored: Bool?
    var error: String?
}

private func readStore(_ location: StoreLocation) -> StoreReport {
    guard FileManager.default.isReadableFile(atPath: location.path) else {
        return StoreReport(readable: false, corpus: nil, error: "ChatInfo2.store 不存在或不可读")
    }
    do {
        let reader = try ChatStoreReader(path: location.path)
        return StoreReport(readable: true, corpus: try reader.corpus(), error: nil)
    } catch {
        return StoreReport(readable: false, corpus: nil, error: String(describing: error))
    }
}

private func describeSession(_ snapshot: AXProbeSnapshot, store: StoreLocation) -> SessionSection {
    var both = 0
    var chat = 0
    var robin = 0
        var unmatched = 0
    var unmatchedSuffixes: [String] = []
    var selectedMatch: IDMatch?
    var assistantBytes: Int?
    var userBytes: Int?
    let selectedID = snapshot.selected?.identifier
    if FileManager.default.isReadableFile(atPath: store.path), let reader = try? ChatStoreReader(path: store.path) {
        var hits = snapshot.sidebar
        if let selectedID, let index = hits.firstIndex(where: { $0.identifier == selectedID }), index != 0 {
            hits.insert(hits.remove(at: index), at: 0)
        }
        for hit in hits {
            let suffix = ProbeLogic.sidebarSuffix(hit.identifier)
            if suffix.isEmpty {
                continue
            }
            let rows = (try? reader.chats(matching: suffix)) ?? []
            let match = ProbeLogic.matchSidebar(identifier: hit.identifier, rows: rows)
            switch match.matchedBy {
            case "both":
                both += 1
            case "chatUUID":
                chat += 1
            case "robinConversationID":
                robin += 1
            default:
                unmatched += 1
                if unmatchedSuffixes.count < 8 {
                    unmatchedSuffixes.append(ProbeLogic.sidebarSuffix(hit.identifier))
                }
            }
            if hit.identifier == selectedID {
                selectedMatch = match
                if let chatUUID = match.chatUUID, let turns = try? reader.latestTurns(chatUUID: chatUUID) {
                    assistantBytes = turns.assistant?.byteSize
                    userBytes = turns.user?.byteSize
                }
            }
        }
    }
    let blankIdentifiers = snapshot.sidebar.filter { ProbeLogic.sidebarSuffix($0.identifier).isEmpty }.count
    let realized = snapshot.sidebar.count - blankIdentifiers
    let tally = "侧栏按钮 \(snapshot.sidebar.count) 个，其中 \(blankIdentifiers) 个只有 sidebar.conversation. 前缀、没有会话 ID。有 ID 的 \(realized) 个里：两个 ID 都等于后缀 \(both)，只等于 ZCHATUUID \(chat)，只等于 ZROBINCONVERSATIONID \(robin)，都不是 \(unmatched)。"
    let note: String
    if let selectedMatch {
        note = selectedMatch.note + tally
    } else if snapshot.sidebar.isEmpty {
        note = "侧栏没有读到 sidebar.conversation.* 按钮。可能侧栏收起了，或者这版 Gemini 换了标识。"
    } else if !FileManager.default.isReadableFile(atPath: store.path) {
        note = "侧栏有按钮，但 ChatInfo2.store 不可读，没办法对 ID。"
    } else {
        note = "可见侧栏没有选中标记。" + tally
    }
    return SessionSection(
        axIdentifier: selectedID,
        selection: snapshot.selected?.reason,
        visibleSidebarButtons: realized,
        matchedBy: selectedMatch?.matchedBy,
        chatUUID: selectedMatch?.chatUUID,
        robinConversationID: selectedMatch?.robinConversationID,
        valuesEqual: selectedMatch?.valuesEqual,
        latestAssistantByteSize: assistantBytes,
        latestUserByteSize: userBytes,
        visibleMatchedBoth: both,
        visibleMatchedChatUUID: chat,
        visibleMatchedRobinOnly: robin,
        visibleUnmatched: unmatched,
        blankSidebarIdentifiers: blankIdentifiers,
        unmatchedSuffixes: unmatchedSuffixes,
        note: note
    )
}

private func performCopy(on snapshot: AXProbeSnapshot, rich: Bool) -> CopyReport {
    let blocks = ProbeLogic.clusterAtoms(snapshot.atoms)
    let assistant = ProbeLogic.latestAssistantBlock(blocks: blocks, contentFrame: snapshot.contentFrame)
    let richTarget = rich ? snapshot.richCopy : nil
    let fallback = rich ? nil : chooseCopyButton(snapshot.copyButtons, assistantFrame: assistant?.block.frame ?? .null)
    let button = richTarget.map {
        CopyButtonLive(
            kind: .message,
            identifier: "copy-button",
            label: $0.label,
            frame: .null,
            element: $0.element,
            rowIndex: $0.rowIndex
        )
    } ?? fallback
    guard let button else {
        var report = CopyReport()
        report.effect = "no-button"
        report.error = rich
            ? "已加载的消息里没有带代码块的 Copy response。换一条更长的回复后再按一次。"
            : "内容区没有找到复制按钮。它可能只在悬停时出现，辅助功能树里目前看不到。"
        return report
    }
    let backup = PasteboardBackup.capture()
    if backup.unreadable {
        var report = CopyReport()
        report.kind = button.kind.rawValue
        report.label = button.label
        report.effect = "skipped"
        report.error = "当前剪贴板读不出来。为了不把它清掉，这次没有按复制按钮。"
        return report
    }
    let before = NSPasteboard.general.changeCount
    let press = axPress(button.element)
    var report = CopyReport()
    report.kind = button.kind.rawValue
    report.label = button.label
    report.rowIndex = richTarget?.rowIndex ?? button.rowIndex
    report.axCodeCharacters = richTarget?.codeCharacters
    report.axEmbeddedFences = richTarget?.embeddedFenceMarkers
    if press != .success {
        report.effect = "press-failed"
        report.error = "AXPress 失败（\(press.rawValue)）"
    } else {
        let pasted = waitForPasteboardChange(from: before, timeout: 1.5)
        report.pressed = true
        if pasted.changed {
            let stats = ProbeLogic.textStats(pasted.text ?? "")
            report.pasteCharacters = stats.characters
            report.pasteLines = stats.lines
            report.pasteFences = stats.fenceMarkers
            report.pasteClosedFences = stats.closedFences
            report.pasteIndented = stats.indentedLines
            report.pasteTableLines = stats.tableLines
            report.pasteTypes = pasteboardTypeSummaries()
            report.pastePreview = preview(pasted.text ?? "", head: 180, tail: 80)
            report.pasteText = pasted.text
            report.effect = "copied"
        } else {
            report.effect = "no-change"
            report.error = "按下复制按钮后剪贴板没有变化。"
        }
    }
    let restored = backup.restore()
    report.stringRestored = restored.string
    report.signatureRestored = restored.signature
    return report
}

private func pasteboardTypeSummaries() -> [String] {
    var lines: [String] = []
    for item in NSPasteboard.general.pasteboardItems ?? [] {
        for type in item.types {
            guard let data = item.data(forType: type) else { continue }
            let text = String(data: data, encoding: .utf8) ?? ""
            let fences = text.components(separatedBy: "```").count - 1
            lines.append("\(type.rawValue) bytes=\(data.count) fences=\(fences)")
        }
    }
    return lines
}

private func waitForPasteboardChange(from changeCount: Int, timeout: TimeInterval) -> (changed: Bool, text: String?) {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if NSPasteboard.general.changeCount != changeCount {
            return (true, NSPasteboard.general.string(forType: .string))
        }
        usleep(50_000)
    }
    let changed = NSPasteboard.general.changeCount != changeCount
    return (changed, changed ? NSPasteboard.general.string(forType: .string) : nil)
}

private struct PasteboardBackup {
    var signature: String
    var stringValue: String?
    var items: [[(NSPasteboard.PasteboardType, Data)]]
    var unreadable: Bool

    static func capture() -> PasteboardBackup {
        let board = NSPasteboard.general
        var stored: [[(NSPasteboard.PasteboardType, Data)]] = []
        var parts: [String] = []
        var unreadable = false
        for item in board.pasteboardItems ?? [] {
            var pairs: [(NSPasteboard.PasteboardType, Data)] = []
            var piece: [String] = []
            var readOne = false
            for type in item.types {
                guard let data = item.data(forType: type) else { continue }
                readOne = true
                pairs.append((type, data))
                piece.append("\(type.rawValue)=\(data.count)")
            }
            if !item.types.isEmpty && !readOne {
                unreadable = true
            }
            stored.append(pairs)
            parts.append(piece.joined(separator: ","))
        }
        return PasteboardBackup(
            signature: parts.joined(separator: "|"),
            stringValue: board.string(forType: .string),
            items: stored,
            unreadable: unreadable
        )
    }

    func restore() -> (string: Bool, signature: Bool) {
        let board = NSPasteboard.general
        board.clearContents()
        let objects: [NSPasteboardItem] = items.compactMap { pairs in
            guard !pairs.isEmpty else { return nil }
            let item = NSPasteboardItem()
            for (type, data) in pairs {
                item.setData(data, forType: type)
            }
            return item
        }
        if !objects.isEmpty {
            board.writeObjects(objects)
        }
        let again = PasteboardBackup.capture()
        let stringOK = again.stringValue == stringValue
        let signatureOK = again.signature == signature
        return (stringOK, signatureOK)
    }
}

private struct ProbeReport: Encodable {
    var ok: Bool
    var code: Int
    var error: String?
    var trusted: Bool
    var geminiRunning: Bool
    var geminiInstalled: Bool
    var screenLocked: Bool
    var displayAsleep: Bool
    var pid: Int?
    var windowTitle: String?
    var store: StoreSection
    var session: SessionSection?
    var extraction: ExtractionSection?
    var samples: [SampleSection]
    var copy: CopySection?
    var focus: FocusSection
    var outline: [String]?
    var deferred: String
}

private struct StoreSection: Encodable {
    var alias: String?
    var aliasSource: String
    var path: String
    var readable: Bool
    var corpus: CorpusSection?
    var error: String?
}

private struct CorpusSection: Encodable {
    var total: Int
    var same: Int
    var different: Int
    var robinEmpty: Int
}

private struct SessionSection: Encodable {
    var axIdentifier: String?
    var selection: String?
    var visibleSidebarButtons: Int
    var matchedBy: String?
    var chatUUID: String?
    var robinConversationID: String?
    var valuesEqual: Bool?
    var latestAssistantByteSize: Int?
    var latestUserByteSize: Int?
    var visibleMatchedBoth: Int
    var visibleMatchedChatUUID: Int
    var visibleMatchedRobinOnly: Int
    var visibleUnmatched: Int
    var blankSidebarIdentifiers: Int
    var unmatchedSuffixes: [String]
    var note: String
}

private struct ExtractionSection: Encodable {
    var composerExcluded: Bool
    var stopButton: Bool
    var textNodes: Int
    var blocks: Int
    var assistantReason: String?
    var characters: Int
    var lines: Int
    var fenceMarkers: Int
    var closedFences: Int
    var tableLines: Int
    var indentedLines: Int
    var shortAtoms: Int
    var contentCharacters: Int
    var embeddedFenceMarkers: Int
    var conversationCodeCharacters: Int
    var conversationCodeFences: Int
    var conversationEmbeddedFences: Int
    var walkMs: Double
    var roleCounts: [String: Int]
    var preview: String
    var tail: String
    var text: String?
    var blockSummaries: [BlockSection]
    var messageRows: [MessageRowSection]
}

private struct MessageRowSection: Encodable {
    var index: Int
    var minY: Double?
    var headingCharacters: Int
    var bodyCharacters: Int
    var codeCharacters: Int
    var fenceMarkers: Int
    var embeddedFenceMarkers: Int
    var hasCopyResponse: Bool
}

private struct BlockSection: Encodable {
    var order: Int
    var characters: Int
    var lines: Int
    var minX: Double?
    var minY: Double?
    var shortAtoms: Int
    var preview: String
}

private struct SampleSection: Encodable {
    var index: Int
    var extractMs: Double
    var characters: Int
    var reset: Bool
    var deltaCharacters: Int
    var stopButton: Bool
    var deltaPreview: String?
}

private struct CopySection: Encodable {
    var buttons: [CopyButtonSection]
    var pressed: Bool
    var kind: String?
    var label: String?
    var effect: String
    var pasteCharacters: Int?
    var pasteLines: Int?
    var pasteFences: Int?
    var pasteClosedFences: Int?
    var pasteIndented: Int?
    var pasteTableLines: Int?
    var pasteTypes: [String]?
    var rowIndex: Int?
    var axCodeCharacters: Int?
    var axEmbeddedFences: Int?
    var comparedWith: String?
    var clipboardStringRestored: Bool?
    var clipboardSignatureRestored: Bool?
    var preview: String?
    var text: String?
    var error: String?
}

private struct CopyButtonSection: Encodable {
    var kind: String
    var identifier: String
    var label: String
}

private struct FocusSection: Encodable {
    var frontmostAtStart: String?
    var frontmostAtEnd: String?
    var geminiBecameFrontmost: Bool
    var note: String
}

private func makeReport(
    options: ProbeOptions,
    store: StoreLocation,
    storeReport: StoreReport,
    snapshots: [AXProbeSnapshot],
    axError: AXProbeError?,
    copyReport: CopyReport?,
    frontmostAtStart: String?,
    frontmostAtEnd: String?
) -> ProbeReport {
    let first = snapshots.first
    let session = first.map { describeSession($0, store: store) }
    let extraction = first.map { extractionSection(from: $0, full: options.full) }
    var previous = ""
    let samples = snapshots.enumerated().map { index, snapshot -> SampleSection in
        let text = assistantText(snapshot)
        let delta = ProbeLogic.prefixDelta(previous: previous, current: text)
        previous = text
        return SampleSection(
            index: index,
            extractMs: snapshot.walkMs,
            characters: text.count,
            reset: index > 0 && delta.reset,
            deltaCharacters: delta.appended.count,
            stopButton: snapshot.stopButton,
            deltaPreview: options.full ? delta.appended : preview(delta.appended, head: 80, tail: 0)
        )
    }
    let geminiNowFront = frontmostAtEnd == "Gemini" && frontmostAtStart != "Gemini"
    let focus = FocusSection(
        frontmostAtStart: frontmostAtStart ?? NSWorkspace.shared.frontmostApplication?.localizedName,
        frontmostAtEnd: frontmostAtEnd ?? frontmostAtStart,
        geminiBecameFrontmost: geminiNowFront,
        note: "新建 Task 并点「文件夹」时，ConnectedFolderNSMenu 会把 Gemini 顶到前台，geminidock 实测大约 0.3 到 0.6 秒。这次探针没有新建会话，也没有点文件夹。同一条线程后面的追问不再挂目录，预期不会再抢焦点。"
    )
    return ProbeReport(
        ok: axError == nil,
        code: Int(axError?.exitCode ?? 0),
        error: axError?.description,
        trusted: AXIsProcessTrusted(),
        geminiRunning: GeminiAX.runningApplication() != nil,
        geminiInstalled: FileManager.default.fileExists(atPath: GeminiAX.appPath),
        screenLocked: isScreenLocked(),
        displayAsleep: isDisplayAsleep(),
        pid: first.map { Int($0.pid) },
        windowTitle: first?.windowTitle,
        store: StoreSection(
            alias: store.alias,
            aliasSource: store.aliasSource,
            path: store.path,
            readable: storeReport.readable,
            corpus: storeReport.corpus.map {
                CorpusSection(total: $0.total, same: $0.same, different: $0.different, robinEmpty: $0.robinEmpty)
            },
            error: storeReport.error
        ),
        session: session,
        extraction: extraction,
        samples: samples,
        copy: snapshots.last.map {
            copySection(buttons: $0.copyButtons, action: copyReport, assistant: extraction, full: options.full)
        },
        focus: focus,
        outline: options.outline ? first?.outline : nil,
        deferred: "probe-ax 只读取当前窗口。ACP 会话由 \(Product.name) acp 单独提供。"
    )
}

private func assistantText(_ snapshot: AXProbeSnapshot) -> String {
    if !snapshot.latestText.isEmpty {
        return snapshot.latestText
    }
    let blocks = ProbeLogic.clusterAtoms(snapshot.atoms)
    return ProbeLogic.latestAssistantBlock(blocks: blocks, contentFrame: snapshot.contentFrame)?.block.text ?? ""
}

private func extractionSection(from snapshot: AXProbeSnapshot, full: Bool) -> ExtractionSection {
    let blocks = ProbeLogic.clusterAtoms(snapshot.atoms)
    let content = ProbeLogic.renderAtoms(snapshot.atoms)
    let chosen = ProbeLogic.latestAssistantBlock(blocks: blocks, contentFrame: snapshot.contentFrame)
    let text = snapshot.latestText.isEmpty ? (chosen?.block.text ?? "") : snapshot.latestText
    let stats = ProbeLogic.textStats(text)
    let contentStats = ProbeLogic.textStats(content)
    return ExtractionSection(
        composerExcluded: snapshot.composerExcluded,
        stopButton: snapshot.stopButton,
        textNodes: snapshot.atoms.count,
        blocks: blocks.count,
        assistantReason: snapshot.latestText.isEmpty ? chosen?.reason : snapshot.latestReason,
        characters: stats.characters,
        lines: stats.lines,
        fenceMarkers: stats.fenceMarkers,
        closedFences: stats.closedFences,
        tableLines: stats.tableLines,
        indentedLines: stats.indentedLines,
        shortAtoms: chosen?.block.shortAtoms ?? 0,
        contentCharacters: contentStats.characters,
        embeddedFenceMarkers: snapshot.embeddedFenceMarkers,
        conversationCodeCharacters: snapshot.conversationCodeCharacters,
        conversationCodeFences: snapshot.conversationCodeFences,
        conversationEmbeddedFences: snapshot.conversationEmbeddedFences,
        walkMs: snapshot.walkMs,
        roleCounts: snapshot.roleCounts,
        preview: preview(text, head: 240, tail: 0),
        tail: preview(String(text.suffix(160)), head: 160, tail: 0),
        text: full ? text : nil,
        blockSummaries: blocks.suffix(8).map { block in
            let blockStats = ProbeLogic.textStats(block.text)
            return BlockSection(
                order: block.order,
                characters: blockStats.characters,
                lines: blockStats.lines,
                minX: block.frame.width > 1 ? Double(block.frame.minX) : nil,
                minY: block.frame.height > 1 ? Double(block.frame.minY) : nil,
                shortAtoms: block.shortAtoms,
                preview: preview(block.text, head: 80, tail: 0)
            )
        },
        messageRows: snapshot.messageRows.map {
            MessageRowSection(
                index: $0.index,
                minY: $0.minY,
                headingCharacters: $0.headingCharacters,
                bodyCharacters: $0.bodyCharacters,
                codeCharacters: $0.codeCharacters,
                fenceMarkers: $0.fenceMarkers,
                embeddedFenceMarkers: $0.embeddedFenceMarkers,
                hasCopyResponse: $0.hasCopyResponse
            )
        }
    )
}

private func copySection(
    buttons: [CopyButtonLive],
    action: CopyReport?,
    assistant: ExtractionSection?,
    full: Bool
) -> CopySection {
    let compared: String?
    if let paste = action?.pasteCharacters, let assistant {
        let assistantGap = abs(paste - assistant.characters)
        let contentGap = abs(paste - assistant.contentCharacters)
        if paste == 0 {
            compared = "empty"
        } else if assistantGap <= contentGap {
            compared = assistantGap < max(40, assistant.characters / 10) ? "assistant-close" : "assistant-far"
        } else {
            compared = "content-closer"
        }
    } else {
        compared = nil
    }
    return CopySection(
        buttons: buttons.map {
            CopyButtonSection(kind: $0.kind.rawValue, identifier: $0.identifier, label: $0.label)
        },
        pressed: action?.pressed ?? false,
        kind: action?.kind,
        label: action?.label,
        effect: action?.effect ?? "not-requested",
        pasteCharacters: action?.pasteCharacters,
        pasteLines: action?.pasteLines,
        pasteFences: action?.pasteFences,
        pasteClosedFences: action?.pasteClosedFences,
        pasteIndented: action?.pasteIndented,
        pasteTableLines: action?.pasteTableLines,
        pasteTypes: action?.pasteTypes,
        rowIndex: action?.rowIndex,
        axCodeCharacters: action?.axCodeCharacters,
        axEmbeddedFences: action?.axEmbeddedFences,
        comparedWith: compared,
        clipboardStringRestored: action?.stringRestored,
        clipboardSignatureRestored: action?.signatureRestored,
        preview: action?.pastePreview,
        text: full ? action?.pasteText : nil,
        error: action?.error
    )
}

private func emit(_ report: ProbeReport, json: Bool) {
    if json {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let data = try? encoder.encode(report) {
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data("\n".utf8))
        }
        return
    }
    var lines: [String] = []
    lines.append("\(Product.name) probe-ax")
    lines.append("权限: \(report.trusted ? "已授权" : "未授权")  Gemini 已安装: \(report.geminiInstalled ? "是" : "否")  运行中: \(report.geminiRunning ? "是" : "否")")
    if let pid = report.pid {
        lines.append("进程: \(pid)  窗口: \(report.windowTitle ?? "")")
    }
    lines.append("锁屏: \(report.screenLocked ? "是" : "否")  休眠: \(report.displayAsleep ? "是" : "否")")
    lines.append("账号: \(report.store.alias ?? "(未知)")（\(report.store.aliasSource)）")
    lines.append("数据库: \(report.store.path)  可读: \(report.store.readable ? "是" : "否")")
    if let corpus = report.store.corpus {
        lines.append("ID 语料 \(corpus.total) 条：两个 ID 相同 \(corpus.same)，不同 \(corpus.different)，robin 为空 \(corpus.robinEmpty)")
    }
    if let error = report.store.error {
        lines.append("数据库: \(error)")
    }
    if let session = report.session {
        lines.append("侧栏 AX: \(session.axIdentifier ?? "(没有选中标记)")  依据: \(session.selection ?? "-")  可见按钮: \(session.visibleSidebarButtons)")
        lines.append("ZCHATUUID: \(session.chatUUID ?? "-")")
        lines.append("ZROBINCONVERSATIONID: \(session.robinConversationID ?? "-")  两者相同: \(yesNo(session.valuesEqual))  命中: \(session.matchedBy ?? "-")")
        lines.append("可见 ID：两个都中 \(session.visibleMatchedBoth)，只中 ZCHATUUID \(session.visibleMatchedChatUUID)，只中 ZROBINCONVERSATIONID \(session.visibleMatchedRobinOnly)，未中 \(session.visibleUnmatched)")
        if !session.unmatchedSuffixes.isEmpty {
            lines.append("未命中后缀样例: \(session.unmatchedSuffixes.joined(separator: ", "))")
        }
        lines.append("最新助手 ZBYTESIZE: \(session.latestAssistantByteSize.map(String.init) ?? "-")  最新用户: \(session.latestUserByteSize.map(String.init) ?? "-")")
        lines.append(session.note)
    }
    if let text = report.extraction {
        lines.append("正文: \(text.characters) 字符 / \(text.lines) 行 / 围栏 \(text.fenceMarkers) / 本条按钮围栏 \(text.embeddedFenceMarkers)")
        lines.append("已加载代码: \(text.conversationCodeCharacters) 字符 / 代码文本围栏 \(text.conversationCodeFences) / 按钮描述围栏 \(text.conversationEmbeddedFences)")
        lines.append("块 \(text.blocks)（\(text.assistantReason ?? "-")）  内容区共 \(text.contentCharacters) 字符  stop_button: \(text.stopButton ? "有" : "无")  提取 \(text.walkMs) ms  输入框已排除: \(text.composerExcluded ? "是" : "否")")
        if !text.preview.isEmpty {
            lines.append("预览: \(text.preview)")
        }
    }
    if report.samples.count > 1 {
        let brief = report.samples.map { "\($0.deltaCharacters)\($0.reset ? "!" : "")" }.joined(separator: ",")
        let walks = report.samples.map { String(format: "%.0f", $0.extractMs) }.joined(separator: ",")
        lines.append("采样增量字符: \(brief)  每次提取 ms: \(walks)")
    }
    if let copy = report.copy {
        let kinds = Dictionary(grouping: copy.buttons, by: \.kind)
            .map { "\($0.key) \($0.value.count)" }
            .sorted()
            .joined(separator: ", ")
        lines.append("复制按钮: \(copy.buttons.count)（\(kinds.isEmpty ? "无" : kinds)）  动作: \(copy.effect)  种类: \(copy.kind ?? "-")  标签: \(copy.label ?? "-")")
        if let paste = copy.pasteCharacters {
            lines.append("剪贴板: \(paste) 字符 / \(copy.pasteLines ?? 0) 行 / 围栏 \(copy.pasteFences ?? 0)（成对 \(copy.pasteClosedFences ?? 0)）/ 缩进行 \(copy.pasteIndented ?? 0) / 表格行 \(copy.pasteTableLines ?? 0)")
            lines.append("目标行 \(copy.rowIndex.map(String.init) ?? "-")  AX 代码 \(copy.axCodeCharacters.map(String.init) ?? "-") 字符  按钮围栏 \(copy.axEmbeddedFences.map(String.init) ?? "-")  对比: \(copy.comparedWith ?? "-")")
        }
        lines.append("剪贴板还原: 文本 \(yesNo(copy.clipboardStringRestored))  类型签名 \(yesNo(copy.clipboardSignatureRestored))")
        if let error = copy.error {
            lines.append("复制: \(error)")
        }
    }
    lines.append("前台: \(report.focus.frontmostAtStart ?? "-") → \(report.focus.frontmostAtEnd ?? "-")  Gemini 被顶到前台: \(report.focus.geminiBecameFrontmost ? "是" : "否")")
    lines.append(report.focus.note)
    lines.append(report.deferred)
    if let error = report.error {
        lines.append("AX: \(error)")
    }
    if let outline = report.outline, !outline.isEmpty {
        lines.append("AX 大纲:")
        lines.append(contentsOf: outline)
    }
    FileHandle.standardOutput.write(Data((lines.joined(separator: "\n") + "\n").utf8))
}

private func yesNo(_ value: Bool?) -> String {
    guard let value else { return "-" }
    return value ? "是" : "否"
}

private func preview(_ text: String, head: Int, tail: Int) -> String {
    let flat = text.replacingOccurrences(of: "\n", with: "↵")
    if tail == 0 || flat.count <= head + tail + 1 {
        if flat.count <= head { return flat }
        return String(flat.prefix(head)) + "…"
    }
    return String(flat.prefix(head)) + "…" + String(flat.suffix(tail))
}

private struct CLIError: Error, CustomStringConvertible {
    var description: String
}

private func parse(_ arguments: [String]) -> Result<ProbeOptions, CLIError> {
    var options = ProbeOptions()
    var index = 0
    while index < arguments.count {
        let argument = arguments[index]
        switch argument {
        case "--json":
            options.json = true
        case "--full":
            options.full = true
        case "--outline":
            options.outline = true
        case "--copy":
            options.copy = true
        case "--copy-rich":
            options.copyRich = true
        case "--watch":
            options.watch = true
            if options.samples == 1 { options.samples = 8 }
        case "--samples":
            guard let value = takeInt(arguments, &index) else {
                return .failure(CLIError(description: "--samples 需要一个正整数"))
            }
            options.samples = value
        case "--interval-ms":
            guard let value = takeInt(arguments, &index) else {
                return .failure(CLIError(description: "--interval-ms 需要一个正整数"))
            }
            options.intervalMs = value
        default:
            return .failure(CLIError(description: "无法识别的参数 \(argument)"))
        }
        index += 1
    }
    if options.samples < 1 || options.samples > 60 {
        return .failure(CLIError(description: "--samples 需要在 1 到 60 之间"))
    }
    if options.intervalMs < 50 || options.intervalMs > 5000 {
        return .failure(CLIError(description: "--interval-ms 需要在 50 到 5000 之间"))
    }
    return .success(options)
}

private func takeInt(_ arguments: [String], _ index: inout Int) -> Int? {
    guard index + 1 < arguments.count, let value = Int(arguments[index + 1]) else { return nil }
    index += 1
    return value
}

private func log(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

private let usage = "用法: \(Product.name) [acp|--mock|doctor|probe-ax|--version]"

private let helpText = """
\(usage)

\(Product.name)
\(Product.name) acp [--mock]
  启动 ACP v1 stdio 服务。无参数时同样启动。--mock 不碰 Gemini，供协议测试使用。
\(Product.name) --version
  输出 \(Product.cliVersionLine)。
\(Product.name) doctor [--json]
  检查辅助功能、Gemini.app、账号、ChatInfo2.store、已授权目录和当前模型。
\(Product.name) probe-ax [--json] [--full] [--outline] [--copy] [--copy-rich] [--watch] [--samples N] [--interval-ms 250]

probe-ax 读取当前 Gemini 窗口里最新一条助手正文，并把它的侧栏 AXIdentifier
和 ChatInfo2.store 的 ZCHATUUID、ZROBINCONVERSATIONID 对一下。

默认只读，不新建会话，不点「文件夹」，也不抬升窗口。
--copy 会按最新一条的 Copy response，读完立刻把原来的剪贴板放回去。
--copy-rich 改按当前窗口里代码最多的那一条 Copy response，用来核对围栏和缩进。
--watch 按间隔重复采样，用来看流式前缀差分。没有 --samples 时采 8 次。

退出码: 0 读到了窗口，2 参数错误，10 没有辅助功能权限，11 Gemini 没开或没有主窗口。

"""
