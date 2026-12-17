import CoreGraphics
import Foundation

struct TextAtom: Equatable {
    var text: String
    var frame: CGRect
    var role: String
    var order: Int
}

struct TextStats: Equatable {
    var characters: Int
    var lines: Int
    var fenceMarkers: Int
    var closedFences: Int
    var tableLines: Int
    var indentedLines: Int
}

struct TextBlock: Equatable {
    var text: String
    var frame: CGRect
    var shortAtoms: Int
    var order: Int
}

struct SampleDelta: Equatable {
    var reset: Bool
    var appended: String
}

enum CopyKind: String, Equatable {
    case message
    case table
    case codeBlock
    case unknown
}

struct ChatIDRow: Equatable {
    var chatUUID: String
    var robinConversationID: String
}

struct IDMatch: Equatable {
    var sidebarIdentifier: String
    var suffix: String
    var matchedBy: String
    var chatUUID: String?
    var robinConversationID: String?
    var valuesEqual: Bool?
    var rowCount: Int
    var note: String
}

enum ProbeLogic {
    static func sidebarSuffix(_ identifier: String) -> String {
        let prefix = "sidebar.conversation."
        if identifier.hasPrefix(prefix) {
            return String(identifier.dropFirst(prefix.count))
        }
        return identifier
    }

    static func prefixDelta(previous: String, current: String) -> SampleDelta {
        if current.hasPrefix(previous) {
            return SampleDelta(reset: false, appended: String(current.dropFirst(previous.count)))
        }
        return SampleDelta(reset: true, appended: "")
    }

    static func textStats(_ text: String) -> TextStats {
        if text.isEmpty {
            return TextStats(characters: 0, lines: 0, fenceMarkers: 0, closedFences: 0, tableLines: 0, indentedLines: 0)
        }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let fenceMarkers = text.components(separatedBy: "```").count - 1
        let tableLines = lines.filter { line in
            line.filter { $0 == "|" }.count >= 2
        }.count
        let indentedLines = lines.filter { $0.hasPrefix("    ") || $0.hasPrefix("\t") }.count
        return TextStats(
            characters: text.count,
            lines: lines.count,
            fenceMarkers: fenceMarkers,
            closedFences: fenceMarkers / 2,
            tableLines: tableLines,
            indentedLines: indentedLines
        )
    }

    static func mentionsCopy(_ raw: String) -> Bool {
        if raw.contains("复制") || raw.contains("拷贝") {
            return true
        }
        let folded = raw.lowercased()
        if folded.contains("copy_") || folded.contains("_copy") || folded.hasSuffix("copy") {
            return true
        }
        return folded.range(of: #"\bcopy\b"#, options: .regularExpression) != nil
    }

    static func classifyCopyControl(identifier: String, title: String, description: String, help: String) -> CopyKind? {
        let fields = [identifier, title, description, help]
        guard fields.contains(where: mentionsCopy) else { return nil }
        let identity = identifier.lowercased()
        if identity.contains("code-widget-copy-button") || identity.contains("copy_code") || identity.contains("code_copy") {
            return .codeBlock
        }
        let folded = (title + " " + description + " " + help).lowercased()
        if folded.contains("table") || folded.contains("表格") {
            return .table
        }
        if folded.contains("response") || folded.contains("回复") || folded.contains("message") || folded.contains("消息") {
            return .message
        }
        let exact: Set<String> = ["copy", "复制", "拷贝"]
        if exact.contains(description.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
            || exact.contains(title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) {
            return identity.contains("code") ? .codeBlock : .message
        }
        return .unknown
    }

    static func isPressableCopy(identifier: String, label: String) -> Bool {
        let copies = identifier.lowercased().components(separatedBy: "copy-button").count - 1
        return copies == 1 && label.count <= 80
    }

    static func renderAtoms(_ atoms: [TextAtom], lineTolerance: CGFloat = 5, spaceGap: CGFloat = 4) -> String {
        let ordered = atoms.sorted(by: visuallyBefore)
        guard let first = ordered.first else { return "" }
        var lines: [[TextAtom]] = [[first]]
        for atom in ordered.dropFirst() {
            let current = lines[lines.count - 1]
            if sameLine(current, atom, tolerance: lineTolerance) {
                lines[lines.count - 1].append(atom)
            } else {
                lines.append([atom])
            }
        }
        return lines.map { joinLine($0, spaceGap: spaceGap) }.joined(separator: "\n")
    }

    static func clusterAtoms(_ atoms: [TextAtom], gap: CGFloat = 22) -> [TextBlock] {
        let ordered = atoms.sorted(by: visuallyBefore)
        guard !ordered.isEmpty else { return [] }
        var groups: [[TextAtom]] = [[]]
        var groupBottom: CGFloat = -.greatestFiniteMagnitude
        var groupHasFrame = false
        for atom in ordered {
            let framed = hasFrame(atom)
            let startsNewGroup: Bool
            if groups[groups.count - 1].isEmpty {
                startsNewGroup = false
            } else if framed && groupHasFrame {
                startsNewGroup = atom.frame.minY - groupBottom > gap
            } else {
                startsNewGroup = false
            }
            if startsNewGroup {
                groups.append([atom])
                groupBottom = atom.frame.maxY
                groupHasFrame = true
            } else {
                groups[groups.count - 1].append(atom)
                if framed {
                    groupBottom = max(groupBottom, atom.frame.maxY)
                    groupHasFrame = true
                }
            }
        }
        return groups.enumerated().map { index, group in
            let frames = group.filter(hasFrame).map(\.frame)
            return TextBlock(
                text: renderAtoms(group),
                frame: unionRect(frames),
                shortAtoms: group.filter { $0.text.count <= 3 }.count,
                order: index
            )
        }.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    static func latestAssistantBlock(blocks: [TextBlock], contentFrame: CGRect) -> (block: TextBlock, reason: String)? {
        let usable = blocks.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard let last = usable.max(by: { $0.order < $1.order }) else { return nil }
        guard contentFrame.width > 40 else {
            return (last, "last-block")
        }
        let midline = contentFrame.midX
        let leftAligned = usable.filter { block in
            guard block.frame.width > 1 else { return true }
            return block.frame.minX <= midline
        }
        guard let assistant = leftAligned.max(by: { $0.order < $1.order }) else {
            return (last, "no-left-block-used-last")
        }
        if leftAligned.count == usable.count {
            return (assistant, "last-block")
        }
        return (assistant, "last-left-aligned-block")
    }

    static func matchSidebar(identifier: String, rows: [ChatIDRow]) -> IDMatch {
        let suffix = sidebarSuffix(identifier)
        if rows.isEmpty {
            return IDMatch(
                sidebarIdentifier: identifier,
                suffix: suffix,
                matchedBy: "none",
                chatUUID: nil,
                robinConversationID: nil,
                valuesEqual: nil,
                rowCount: 0,
                note: "侧边栏后缀在 ZCHATUUID 和 ZROBINCONVERSATIONID 里都没有命中。"
            )
        }
        if rows.count > 1 {
            return IDMatch(
                sidebarIdentifier: identifier,
                suffix: suffix,
                matchedBy: "ambiguous",
                chatUUID: nil,
                robinConversationID: nil,
                valuesEqual: nil,
                rowCount: rows.count,
                note: "这个后缀同时命中了多行，Phase 1 不能直接拿它当唯一键。"
            )
        }
        let row = rows[0]
        let robin = row.robinConversationID
        let hitChat = suffix == row.chatUUID
        let hitRobin = !robin.isEmpty && suffix == robin
        let matchedBy: String
        if hitChat && hitRobin {
            matchedBy = "both"
        } else if hitChat {
            matchedBy = "chatUUID"
        } else if hitRobin {
            matchedBy = "robinConversationID"
        } else {
            matchedBy = "none"
        }
        let equal = !robin.isEmpty && robin == row.chatUUID
        let note: String
        switch matchedBy {
        case "both":
            note = "侧边栏后缀同时等于 ZCHATUUID 和 ZROBINCONVERSATIONID。消息表仍用 ZCHATUUID 关联。"
        case "chatUUID":
            note = "侧边栏后缀等于 ZCHATUUID，不等于 ZROBINCONVERSATIONID。查 ZBYTESIZE 时直接用这个后缀。"
        case "robinConversationID":
            note = "侧边栏后缀等于 ZROBINCONVERSATIONID，不等于 ZCHATUUID。消息表的键是 ZCHATUUID，必须先经过 ZCHATINFOSTOREDMODEL 再查消息。"
        default:
            note = "行被查询返回，但后缀和两个 ID 都不相等。"
        }
        return IDMatch(
            sidebarIdentifier: identifier,
            suffix: suffix,
            matchedBy: matchedBy,
            chatUUID: row.chatUUID,
            robinConversationID: robin,
            valuesEqual: equal,
            rowCount: 1,
            note: note
        )
    }

    static func parseActiveUserAlias(_ data: Data) -> String? {
        let bytes = [UInt8](data)
        var offset = 0
        var activeAlias: String?
        while offset < bytes.count {
            guard let tag = readVarint(bytes, offset: &offset) else { return nil }
            let fieldNumber = tag >> 3
            let wireType = tag & 0x7
            guard fieldNumber > 0 else { return nil }
            switch wireType {
            case 0:
                guard readVarint(bytes, offset: &offset) != nil else { return nil }
            case 1:
                guard bytes.count - offset >= 8 else { return nil }
                offset += 8
            case 2:
                guard let len64 = readVarint(bytes, offset: &offset),
                      len64 <= UInt64(bytes.count - offset) else { return nil }
                let len = Int(len64)
                let start = offset
                offset += len
                if fieldNumber == 4 {
                    if len == 0 {
                        activeAlias = nil
                    } else {
                        guard let raw = String(bytes: bytes[start..<offset], encoding: .utf8) else { return nil }
                        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty,
                              trimmed == raw,
                              trimmed.unicodeScalars.allSatisfy({ $0.value >= 0x21 && $0.value <= 0x7E }) else {
                            return nil
                        }
                        activeAlias = trimmed
                    }
                }
            case 5:
                guard bytes.count - offset >= 4 else { return nil }
                offset += 4
            default:
                return nil
            }
        }
        return activeAlias
    }

    private static func readVarint(_ bytes: [UInt8], offset: inout Int) -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while offset < bytes.count {
            let byte = bytes[offset]
            offset += 1
            if shift == 63 && byte > 1 { return nil }
            result |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
            if shift > 63 { return nil }
        }
        return nil
    }

    private static func hasFrame(_ atom: TextAtom) -> Bool {
        atom.frame.width > 1 && atom.frame.height > 1
    }

    private static func visuallyBefore(_ lhs: TextAtom, _ rhs: TextAtom) -> Bool {
        if hasFrame(lhs), hasFrame(rhs) {
            if abs(lhs.frame.midY - rhs.frame.midY) > 5 {
                return lhs.frame.minY < rhs.frame.minY
            }
            if abs(lhs.frame.minX - rhs.frame.minX) > 1 {
                return lhs.frame.minX < rhs.frame.minX
            }
        }
        return lhs.order < rhs.order
    }

    private static func sameLine(_ line: [TextAtom], _ atom: TextAtom, tolerance: CGFloat) -> Bool {
        guard hasFrame(atom), let anchor = line.last(where: hasFrame) else { return false }
        return abs(anchor.frame.midY - atom.frame.midY) <= tolerance
    }

    private static func joinLine(_ line: [TextAtom], spaceGap: CGFloat) -> String {
        let ordered = line.sorted { lhs, rhs in
            if hasFrame(lhs), hasFrame(rhs), abs(lhs.frame.minX - rhs.frame.minX) > 1 {
                return lhs.frame.minX < rhs.frame.minX
            }
            return lhs.order < rhs.order
        }
        var text = ""
        var previous: TextAtom?
        for atom in ordered {
            if let previous, hasFrame(previous), hasFrame(atom) {
                let gap = atom.frame.minX - previous.frame.maxX
                if gap > spaceGap {
                    text += " "
                }
            }
            text += atom.text
            previous = atom
        }
        return text
    }

    private static func unionRect(_ rects: [CGRect]) -> CGRect {
        guard var union = rects.first else { return .null }
        for rect in rects.dropFirst() {
            union = union.union(rect)
        }
        return union
    }
}
