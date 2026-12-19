import Foundation

/// What was already on screen, and in `ChatInfo2.store`, before this prompt was sent.
struct TurnBaseline: Equatable {
    var answerText: String
    var thoughtText: String
    var rowCount: Int
    var assistantIndex: Int
    var assistantByteSize: Int
    /// Rows in the current tree that expose `Copy response`.
    var copyRowCount: Int = 0
    /// Latest assistant `ZMESSAGEINDEX` already in the store before this prompt.
    var dbAssistantIndex: Int? = nil
    /// Latest assistant `Z_PK` already in the store before this prompt.
    var dbAssistantPK: Int64? = nil
    /// When false, DB follow-up must not query with a nil / unknown cursor.
    var dbBaselineValid: Bool = true

    static let empty = TurnBaseline(
        answerText: "",
        thoughtText: "",
        rowCount: 0,
        assistantIndex: 0,
        assistantByteSize: 0,
        copyRowCount: 0
    )
}

struct FollowUpSample: Equatable {
    var answerText: String
    var thoughtText: String
    var rowCount: Int
    var assistantIndex: Int
    var assistantByteSize: Int
    var stopVisible: Bool
    var hasCopyResponse: Bool = false
    /// Rows in the current tree that expose `Copy response`.
    var copyRowCount: Int = 0
    /// True when the latest assistant `AXRow` element differs from the baseline `AXRow`.
    var isNewRow: Bool = false
}

struct FollowUpView: Equatable {
    var thoughtText: String
    var markdown: String
    /// The visible answer is still the reply from before Send. Do not publish it or end the turn.
    var blocksFinish: Bool
    var sawNewMessage: Bool
}

/// A follow-up keeps reading the previous assistant row until Gemini paints the new one.
/// That previous text must not enter the stream, because a later replacement is not a
/// prefix and the diff engine would keep the stale reply.
/// While Stop is visible and the body still matches the baseline, the old reply stays
/// blocked. The store index and the row count both move before the new message does,
/// and `hasCopyResponse` is still true on the previous row.
/// A different non-empty body is this turn immediately. The same body is this turn only
/// after a new `Copy response` row is on screen and Stop is gone.
struct FollowUpGate: Equatable {
    private var sawStop = false
    private var sawThought = false
    private var enteredNewReply = false

    mutating func observe(baseline: TurnBaseline, sample: FollowUpSample) -> FollowUpView {
        if sample.stopVisible { sawStop = true }
        let thought = sample.thoughtText.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseThought = baseline.thoughtText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !thought.isEmpty && thought != baseThought { sawThought = true }

        let answer = sample.answerText.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseAnswer = baseline.answerText.trimmingCharacters(in: .whitespacesAndNewlines)
        let newRow = sample.rowCount > baseline.rowCount
        let newIndex = sample.assistantIndex > baseline.assistantIndex
        let newBytes = baseline.assistantByteSize > 0 && sample.assistantByteSize != baseline.assistantByteSize
        let newCopy = sample.copyRowCount > baseline.copyRowCount || (sample.isNewRow && sample.hasCopyResponse)
        if !answer.isEmpty && answer != baseAnswer {
            enteredNewReply = true
        } else if !answer.isEmpty && newCopy && !sample.stopVisible {
            enteredNewReply = true
        }
        let hasPrior = !baseAnswer.isEmpty
        let showingPrior = hasPrior && answer == baseAnswer && (sample.stopVisible || !enteredNewReply)
        let freshAnswer = !answer.isEmpty && !showingPrior
        let sawNewMessage = enteredNewReply || freshAnswer || sawStop || sawThought || newRow || newIndex || newBytes
        let publishThought = Self.freshThoughtText(current: sample.thoughtText, baseline: baseline.thoughtText)
        return FollowUpView(
            thoughtText: publishThought,
            markdown: showingPrior ? "" : sample.answerText,
            blocksFinish: showingPrior,
            sawNewMessage: sawNewMessage
        )
    }

    /// Gemini often collapses a finished turn to its last thought line. That line
    /// is still the previous reply, even when it no longer equals the full baseline.
    static func freshThoughtText(current: String, baseline: String) -> String {
        let currentLines = thoughtLines(current)
        if currentLines.isEmpty { return "" }
        let baselineLines = Set(thoughtLines(baseline))
        if baselineLines.isEmpty {
            return current
        }
        let fresh = currentLines.filter { !baselineLines.contains($0) }
        if fresh.isEmpty { return "" }
        if fresh.count == currentLines.count { return current }
        return fresh.joined(separator: "\n")
    }

    private static func thoughtLines(_ text: String) -> [String] {
        text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
}
