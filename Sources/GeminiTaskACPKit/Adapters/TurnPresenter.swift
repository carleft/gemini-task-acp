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
    case thought(text: String, messageId: String, source: PresenterSource)
    case answer(text: String, messageId: String, reflowed: Bool)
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
    func finish(obsSeq: Int) -> PresenterOutput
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

    func finish(obsSeq: Int) -> PresenterOutput {
        _ = obsSeq
        return PresenterOutput(events: [], decisions: [])
    }

    func handleThought(
        line: String,
        isAppend: Bool,
        obsSeq: Int,
        presented: inout [AcpPresentedEvent],
        decisions: inout [PresenterDecision]
    ) {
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
        presented.append(.answer(text: text, messageId: answerMessageID, reflowed: reflowed))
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
        presented.append(.thought(text: text, messageId: messageId, source: source))
        decisions.append(PresenterDecision(
            action: .emit,
            stream: stream,
            source: source,
            reason: "emit",
            messageId: messageId,
            text: text,
            textLen: text.count,
            cumulativeLen: source == .f31 ? statusCumulative : thoughtCumulative,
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
        for raw in lines {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            sawNonEmpty = true
            if seenStatusLines.insert(trimmed).inserted {
                fresh.append("Status: \(trimmed)")
            }
        }
        if fresh.isEmpty {
            return ("", sawNonEmpty ? "duplicate_status" : "empty_status")
        }
        return (fresh.joined(separator: "\n\n"), nil)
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
        beginPostAnswerBlockIfNeeded()
        super.handleStatus(lines: lines, obsSeq: obsSeq, presented: &presented, decisions: &decisions)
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
                messageId: thoughtMessageID,
                text: line,
                obsSeq: obsSeq
            ))
            return
        }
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
                    messageId: thoughtMessageID,
                    text: trimmed,
                    obsSeq: obsSeq
                ))
            }
            if !dropped {
                decisions.append(dropDecision(
                    stream: .status,
                    source: .f31,
                    reason: "late_status_after_answer",
                    messageId: thoughtMessageID,
                    text: "",
                    obsSeq: obsSeq
                ))
            }
            return
        }
        super.handleStatus(lines: lines, obsSeq: obsSeq, presented: &presented, decisions: &decisions)
    }
}
