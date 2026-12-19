import Foundation

enum PresenterSource: String, Equatable {
    case f21
    case f31
}

enum PresenterAction: String, Equatable {
    case emit
    case drop
}

enum PresenterStream: String, Equatable {
    case thought
    case status
    case answer
}

enum AcpPresentedEvent: Equatable {
    case thought(text: String, messageId: String, source: PresenterSource, cumulativeLen: Int)
    case answer(text: String, messageId: String, reflowed: Bool, cumulativeLen: Int)
    case permissionRequest(ApprovalRequest)
}

struct PresenterDecision: Equatable {
    var action: PresenterAction
    var stream: PresenterStream
    var source: PresenterSource?
    var reason: String
    var messageId: String
    var text: String
    var textLen: Int
    var cumulativeLen: Int
    var reflowed: Bool
    var obsSeq: Int
}

struct PresenterOutput: Equatable {
    var events: [AcpPresentedEvent]
    var decisions: [PresenterDecision]
}

protocol TurnPresenter: AnyObject {
    var clientID: String { get }
    func present(_ events: [TurnEvent], obsSeq: Int) -> PresenterOutput
}

/// Shared f31 formatting: trim, skip empty, per-turn dedup, `Status:` prefix.
class BaseTurnPresenter: TurnPresenter {
    let turnTag: String
    var clientID: String { "generic" }
    var thoughtHasContent = false
    var thoughtCumulative = 0
    var statusCumulative = 0
    var answerCumulative = 0
    var seenStatusLines: Set<String> = []
    var seenStepKeys: Set<String> = []
    var seenF21Keys: Set<String> = []
    var seenF31Keys: Set<String> = []
    var activeF21StepText = ""
    var answerStarted = false
    var thoughtChunkIndex = 0
    var statusChunkIndex = 0
    var answerChunkIndex = 0

    init(turnTag: String) {
        self.turnTag = turnTag
    }

    var thoughtMessageID: String { "thought-\(turnTag)" }
    var answerMessageID: String { "msg-\(turnTag)" }

    func present(_ events: [TurnEvent], obsSeq: Int) -> PresenterOutput {
        var presented: [AcpPresentedEvent] = []
        var decisions: [PresenterDecision] = []
        for event in events {
            switch event {
            case .thoughtDelta(let line, let isAppend):
                handleThought(line: line, isAppend: isAppend, obsSeq: obsSeq, presented: &presented, decisions: &decisions)
            case .activityStatus(let lines, _):
                handleStatus(lines: lines, obsSeq: obsSeq, presented: &presented, decisions: &decisions)
            case .answerDelta(let text, let reflowed, _):
                handleAnswer(text: text, reflowed: reflowed, obsSeq: obsSeq, presented: &presented, decisions: &decisions)
            case .permissionRequired(let approval):
                presented.append(.permissionRequest(approval))
            case .phaseChanged, .diffDecision, .turnEnded:
                break
            }
        }
        return PresenterOutput(events: presented, decisions: decisions)
    }

    func handleThought(
        line: String,
        isAppend: Bool,
        obsSeq: Int,
        presented: inout [AcpPresentedEvent],
        decisions: inout [PresenterDecision]
    ) {
        if !isAppend {
            let cleaned = Self.cleanedNewStepText(line)
            let key = Self.canonicalStepKey(cleaned)
            if !key.isEmpty, Self.crossSourceDuplicatesF21(key, seenF31Keys: seenF31Keys) {
                decisions.append(dropDecision(
                    stream: .thought,
                    source: .f21,
                    reason: "duplicate_cross_source",
                    messageId: currentThoughtMessageID(),
                    text: cleaned,
                    obsSeq: obsSeq
                ))
                return
            }
            recordF21Step(line: cleaned, isAppend: false)
        } else {
            recordF21Step(line: line, isAppend: true)
        }
        emitThought(
            line: line,
            isAppend: isAppend,
            source: .f21,
            stream: .thought,
            obsSeq: obsSeq,
            presented: &presented,
            decisions: &decisions
        )
    }

    func handleStatus(
        lines: [String],
        obsSeq: Int,
        presented: inout [AcpPresentedEvent],
        decisions: inout [PresenterDecision]
    ) {
        let formatted = formattedStatusLines(lines)
        if formatted.reason != nil {
            decisions.append(dropDecision(
                stream: .status,
                source: .f31,
                reason: formatted.reason ?? "empty_status",
                messageId: currentThoughtMessageID(),
                text: "",
                obsSeq: obsSeq
            ))
            return
        }
        emitThought(
            line: formatted.text,
            isAppend: false,
            source: .f31,
            stream: .status,
            obsSeq: obsSeq,
            presented: &presented,
            decisions: &decisions
        )
    }

    func handleAnswer(
        text: String,
        reflowed: Bool,
        obsSeq: Int,
        presented: inout [AcpPresentedEvent],
        decisions: inout [PresenterDecision]
    ) {
        if !text.isEmpty {
            answerStarted = true
        }
        answerCumulative += text.count
        answerChunkIndex += 1
        presented.append(.answer(text: text, messageId: answerMessageID, reflowed: reflowed, cumulativeLen: answerCumulative))
        decisions.append(PresenterDecision(
            action: .emit,
            stream: .answer,
            source: nil,
            reason: reflowed ? "reflow" : "emit",
            messageId: answerMessageID,
            text: text,
            textLen: text.count,
            cumulativeLen: answerCumulative,
            reflowed: reflowed,
            obsSeq: obsSeq
        ))
    }

    func emitThought(
        line: String,
        isAppend: Bool,
        source: PresenterSource,
        stream: PresenterStream,
        obsSeq: Int,
        presented: inout [AcpPresentedEvent],
        decisions: inout [PresenterDecision]
    ) {
        let prefix = (!isAppend && thoughtHasContent) ? "\n\n" : ""
        let text = prefix + line
        thoughtHasContent = true
        thoughtCumulative += text.count
        if source == .f31 {
            statusCumulative += text.count
            statusChunkIndex += 1
        } else {
            thoughtChunkIndex += 1
        }
        let messageId = currentThoughtMessageID()
        let cumulative = source == .f31 ? statusCumulative : thoughtCumulative
        presented.append(.thought(text: text, messageId: messageId, source: source, cumulativeLen: cumulative))
        decisions.append(PresenterDecision(
            action: .emit,
            stream: stream,
            source: source,
            reason: "emit",
            messageId: messageId,
            text: text,
            textLen: text.count,
            cumulativeLen: cumulative,
            reflowed: false,
            obsSeq: obsSeq
        ))
    }

    func currentThoughtMessageID() -> String {
        thoughtMessageID
    }

    func formattedStatusLines(_ lines: [String]) -> (text: String, reason: String?) {
        var fresh: [String] = []
        var sawNonEmpty = false
        var sawCrossSource = false
        var sawDuplicate = false
        for raw in lines {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            sawNonEmpty = true
            let key = Self.canonicalStepKey(trimmed)
            if key.isEmpty { continue }
            if Self.crossSourceDuplicatesF31(key, seenF21Keys: seenF21Keys) {
                sawCrossSource = true
                continue
            }
            if seenF31Keys.contains(key) || seenStatusLines.contains(trimmed) {
                sawDuplicate = true
                continue
            }
            seenStatusLines.insert(trimmed)
            seenF31Keys.insert(key)
            seenStepKeys.insert(key)
            fresh.append("Status: \(trimmed)")
        }
        if fresh.isEmpty {
            if sawCrossSource && !sawDuplicate {
                return ("", "duplicate_cross_source")
            }
            return ("", sawNonEmpty ? "duplicate_status" : "empty_status")
        }
        return (fresh.joined(separator: "\n\n"), nil)
    }

    func recordF21Step(line: String, isAppend: Bool) {
        if isAppend {
            activeF21StepText += line
        } else {
            activeF21StepText = line
        }
        let key = Self.canonicalStepKey(activeF21StepText)
        guard !key.isEmpty else { return }
        seenStepKeys.insert(key)
        seenF21Keys.insert(key)
    }

    static func canonicalStepKey(_ text: String) -> String {
        stripStatusPrefix(text)
    }

    static func stripStatusPrefix(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        guard lower.hasPrefix("status") else { return trimmed }
        var index = trimmed.index(trimmed.startIndex, offsetBy: min(6, trimmed.count))
        while index < trimmed.endIndex, trimmed[index].isWhitespace {
            index = trimmed.index(after: index)
        }
        guard index < trimmed.endIndex, trimmed[index] == ":" else { return trimmed }
        index = trimmed.index(after: index)
        return String(trimmed[index...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func crossSourceDuplicatesF21(_ key: String, seenF31Keys: Set<String>) -> Bool {
        guard !key.isEmpty else { return false }
        for existing in seenF31Keys {
            if existing == key { return true }
            if key.count >= 4, existing.hasPrefix(key) { return true }
            if existing.count >= 4, key.hasPrefix(existing) { return true }
        }
        return false
    }

    static func crossSourceDuplicatesF31(_ key: String, seenF21Keys: Set<String>) -> Bool {
        guard !key.isEmpty else { return false }
        for existing in seenF21Keys {
            if existing == key { return true }
            if existing.hasPrefix(key) { return true }
            if existing.count >= 4, key.hasPrefix(existing) { return true }
        }
        return false
    }

    static func cleanedNewStepText(_ line: String) -> String {
        var text = line
        while text.hasPrefix("\n") {
            text.removeFirst()
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func dropDecision(
        stream: PresenterStream,
        source: PresenterSource?,
        reason: String,
        messageId: String,
        text: String,
        obsSeq: Int
    ) -> PresenterDecision {
        PresenterDecision(
            action: .drop,
            stream: stream,
            source: source,
            reason: reason,
            messageId: messageId,
            text: text,
            textLen: text.count,
            cumulativeLen: stream == .status ? statusCumulative : thoughtCumulative,
            reflowed: false,
            obsSeq: obsSeq
        )
    }
}

final class GenericTurnPresenter: BaseTurnPresenter {
    override var clientID: String { "generic" }
    private var blockIndex = 0
    private var inPostAnswerThoughtBlock = false

    override func currentThoughtMessageID() -> String {
        if answerStarted {
            return "thought-\(turnTag)-\(max(blockIndex, 1))"
        }
        return thoughtMessageID
    }

    override func handleThought(
        line: String,
        isAppend: Bool,
        obsSeq: Int,
        presented: inout [AcpPresentedEvent],
        decisions: inout [PresenterDecision]
    ) {
        if !isAppend {
            let cleaned = Self.cleanedNewStepText(line)
            let key = Self.canonicalStepKey(cleaned)
            if !key.isEmpty, Self.crossSourceDuplicatesF21(key, seenF31Keys: seenF31Keys) {
                decisions.append(dropDecision(
                    stream: .thought,
                    source: .f21,
                    reason: "duplicate_cross_source",
                    messageId: currentThoughtMessageID(),
                    text: cleaned,
                    obsSeq: obsSeq
                ))
                return
            }
            if cleaned.isEmpty {
                decisions.append(dropDecision(
                    stream: .thought,
                    source: .f21,
                    reason: "empty_status",
                    messageId: currentThoughtMessageID(),
                    text: cleaned,
                    obsSeq: obsSeq
                ))
                return
            }
        }
        beginPostAnswerBlockIfNeeded()
        super.handleThought(
            line: line,
            isAppend: isAppend,
            obsSeq: obsSeq,
            presented: &presented,
            decisions: &decisions
        )
    }

    override func handleStatus(
        lines: [String],
        obsSeq: Int,
        presented: inout [AcpPresentedEvent],
        decisions: inout [PresenterDecision]
    ) {
        var sawNonEmpty = false
        var emitted = false
        for raw in lines {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            sawNonEmpty = true
            let key = Self.canonicalStepKey(trimmed)
            if key.isEmpty {
                decisions.append(dropDecision(
                    stream: .status,
                    source: .f31,
                    reason: "empty_status",
                    messageId: currentThoughtMessageID(),
                    text: trimmed,
                    obsSeq: obsSeq
                ))
                continue
            }
            if Self.crossSourceDuplicatesF31(key, seenF21Keys: seenF21Keys) {
                decisions.append(dropDecision(
                    stream: .status,
                    source: .f31,
                    reason: "duplicate_cross_source",
                    messageId: currentThoughtMessageID(),
                    text: trimmed,
                    obsSeq: obsSeq
                ))
                continue
            }
            if seenF31Keys.contains(key) || seenStatusLines.contains(trimmed) {
                decisions.append(dropDecision(
                    stream: .status,
                    source: .f31,
                    reason: "duplicate_status",
                    messageId: currentThoughtMessageID(),
                    text: trimmed,
                    obsSeq: obsSeq
                ))
                continue
            }
            beginPostAnswerBlockIfNeeded()
            seenStatusLines.insert(trimmed)
            seenF31Keys.insert(key)
            seenStepKeys.insert(key)
            emitThought(
                line: "Status: \(trimmed)",
                isAppend: false,
                source: .f31,
                stream: .status,
                obsSeq: obsSeq,
                presented: &presented,
                decisions: &decisions
            )
            emitted = true
        }
        if !sawNonEmpty {
            decisions.append(dropDecision(
                stream: .status,
                source: .f31,
                reason: "empty_status",
                messageId: currentThoughtMessageID(),
                text: "",
                obsSeq: obsSeq
            ))
        }
        _ = emitted
    }

    override func handleAnswer(
        text: String,
        reflowed: Bool,
        obsSeq: Int,
        presented: inout [AcpPresentedEvent],
        decisions: inout [PresenterDecision]
    ) {
        inPostAnswerThoughtBlock = false
        super.handleAnswer(
            text: text,
            reflowed: reflowed,
            obsSeq: obsSeq,
            presented: &presented,
            decisions: &decisions
        )
    }

    private func beginPostAnswerBlockIfNeeded() {
        guard answerStarted else { return }
        if !inPostAnswerThoughtBlock {
            blockIndex += 1
            inPostAnswerThoughtBlock = true
            thoughtHasContent = false
        }
    }
}

final class T3CodeTurnPresenter: BaseTurnPresenter {
    override var clientID: String { "t3" }
    private var stepIndex = 0
    private var activeThoughtMessageID: String?
    private var activeThoughtDroppedReason: String?

    override func currentThoughtMessageID() -> String {
        activeThoughtMessageID ?? thoughtMessageID
    }

    override func handleThought(
        line: String,
        isAppend: Bool,
        obsSeq: Int,
        presented: inout [AcpPresentedEvent],
        decisions: inout [PresenterDecision]
    ) {
        if answerStarted {
            decisions.append(dropDecision(
                stream: .thought,
                source: .f21,
                reason: "late_thought_after_answer",
                messageId: currentThoughtMessageID(),
                text: line,
                obsSeq: obsSeq
            ))
            return
        }
        if isAppend {
            guard let messageId = activeThoughtMessageID else {
                let reason = activeThoughtDroppedReason ?? "orphan_append"
                decisions.append(dropDecision(
                    stream: .thought,
                    source: .f21,
                    reason: reason,
                    messageId: currentThoughtMessageID(),
                    text: line,
                    obsSeq: obsSeq
                ))
                return
            }
            activeThoughtDroppedReason = nil
            recordF21Step(line: line, isAppend: true)
            emitT3Thought(
                text: line,
                messageId: messageId,
                source: .f21,
                stream: .thought,
                obsSeq: obsSeq,
                presented: &presented,
                decisions: &decisions
            )
            return
        }
        let cleaned = Self.cleanedNewStepText(line)
        let key = Self.canonicalStepKey(cleaned)
        if !key.isEmpty, Self.crossSourceDuplicatesF21(key, seenF31Keys: seenF31Keys) {
            activeThoughtMessageID = nil
            activeThoughtDroppedReason = "duplicate_cross_source"
            decisions.append(dropDecision(
                stream: .thought,
                source: .f21,
                reason: "duplicate_cross_source",
                messageId: currentThoughtMessageID(),
                text: cleaned,
                obsSeq: obsSeq
            ))
            return
        }
        if cleaned.isEmpty {
            activeThoughtMessageID = nil
            activeThoughtDroppedReason = "empty_status"
            decisions.append(dropDecision(
                stream: .thought,
                source: .f21,
                reason: "empty_status",
                messageId: currentThoughtMessageID(),
                text: cleaned,
                obsSeq: obsSeq
            ))
            return
        }
        activeThoughtDroppedReason = nil
        recordF21Step(line: cleaned, isAppend: false)
        let messageId = allocateThoughtMessageID(asActiveThought: true)
        emitT3Thought(
            text: cleaned,
            messageId: messageId,
            source: .f21,
            stream: .thought,
            obsSeq: obsSeq,
            presented: &presented,
            decisions: &decisions
        )
    }

    override func handleStatus(
        lines: [String],
        obsSeq: Int,
        presented: inout [AcpPresentedEvent],
        decisions: inout [PresenterDecision]
    ) {
        if answerStarted {
            var dropped = false
            for raw in lines {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { continue }
                dropped = true
                decisions.append(dropDecision(
                    stream: .status,
                    source: .f31,
                    reason: "late_status_after_answer",
                    messageId: currentThoughtMessageID(),
                    text: trimmed,
                    obsSeq: obsSeq
                ))
            }
            if !dropped {
                decisions.append(dropDecision(
                    stream: .status,
                    source: .f31,
                    reason: "late_status_after_answer",
                    messageId: currentThoughtMessageID(),
                    text: "",
                    obsSeq: obsSeq
                ))
            }
            return
        }
        var sawNonEmpty = false
        for raw in lines {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            sawNonEmpty = true
            let key = Self.canonicalStepKey(trimmed)
            if key.isEmpty {
                decisions.append(dropDecision(
                    stream: .status,
                    source: .f31,
                    reason: "empty_status",
                    messageId: currentThoughtMessageID(),
                    text: trimmed,
                    obsSeq: obsSeq
                ))
                continue
            }
            if Self.crossSourceDuplicatesF31(key, seenF21Keys: seenF21Keys) {
                decisions.append(dropDecision(
                    stream: .status,
                    source: .f31,
                    reason: "duplicate_cross_source",
                    messageId: currentThoughtMessageID(),
                    text: trimmed,
                    obsSeq: obsSeq
                ))
                continue
            }
            if seenF31Keys.contains(key) || seenStatusLines.contains(trimmed) {
                decisions.append(dropDecision(
                    stream: .status,
                    source: .f31,
                    reason: "duplicate_status",
                    messageId: currentThoughtMessageID(),
                    text: trimmed,
                    obsSeq: obsSeq
                ))
                continue
            }
            seenStatusLines.insert(trimmed)
            seenF31Keys.insert(key)
            seenStepKeys.insert(key)
            let messageId = allocateThoughtMessageID(asActiveThought: false)
            emitT3Thought(
                text: "Status: \(trimmed)",
                messageId: messageId,
                source: .f31,
                stream: .status,
                obsSeq: obsSeq,
                presented: &presented,
                decisions: &decisions
            )
        }
        if !sawNonEmpty {
            decisions.append(dropDecision(
                stream: .status,
                source: .f31,
                reason: "empty_status",
                messageId: currentThoughtMessageID(),
                text: "",
                obsSeq: obsSeq
            ))
        }
    }

    private func allocateThoughtMessageID(asActiveThought: Bool) -> String {
        stepIndex += 1
        let messageId = "thought-\(turnTag)-\(stepIndex)"
        if asActiveThought {
            activeThoughtMessageID = messageId
        }
        return messageId
    }

    private func emitT3Thought(
        text: String,
        messageId: String,
        source: PresenterSource,
        stream: PresenterStream,
        obsSeq: Int,
        presented: inout [AcpPresentedEvent],
        decisions: inout [PresenterDecision]
    ) {
        thoughtHasContent = true
        if source == .f31 {
            statusCumulative += text.count
            statusChunkIndex += 1
        } else {
            thoughtCumulative += text.count
            thoughtChunkIndex += 1
        }
        let cumulative = source == .f31 ? statusCumulative : thoughtCumulative
        presented.append(.thought(text: text, messageId: messageId, source: source, cumulativeLen: cumulative))
        decisions.append(PresenterDecision(
            action: .emit,
            stream: stream,
            source: source,
            reason: "emit",
            messageId: messageId,
            text: text,
            textLen: text.count,
            cumulativeLen: cumulative,
            reflowed: false,
            obsSeq: obsSeq
        ))
    }
}
