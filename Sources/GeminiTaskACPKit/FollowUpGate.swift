import Foundation

/// What was already on screen, and in `ChatInfo2.store`, before this prompt was sent.
struct TurnBaseline: Equatable {
    var answerText: String
    var thoughtText: String
    var rowCount: Int
    var assistantIndex: Int
    var assistantByteSize: Int

    static let empty = TurnBaseline(
        answerText: "",
        thoughtText: "",
        rowCount: 0,
        assistantIndex: 0,
        assistantByteSize: 0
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
}

struct FollowUpView: Equatable {
    var thoughtText: String
    var markdown: String
    /// The visible answer is still the reply from before Send. Do not publish it or end the turn.
    var blocksFinish: Bool
    var sawNewMessage: Bool
}

/// A follow-up keeps reading the previous assistant row until Gemini paints the new one.
/// That previous text must not enter the stream until this turn is confirmed, because a
/// later replacement is not a prefix and the diff engine would keep the stale reply.
/// Confirmation is sticky: the store cursor moved and a copy row or a new row is on
/// screen, or Stop has gone and the list grew a row that still has Copy response.
/// A thought row while Stop is showing is not confirmation, so an identical reply can
/// be published once the new message is actually there.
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
        let indexConfirmed = newIndex && (sample.hasCopyResponse || newRow)
        let rowConfirmed = newRow && sample.hasCopyResponse && !sample.stopVisible
        if !answer.isEmpty && (indexConfirmed || rowConfirmed) {
            enteredNewReply = true
        }
        let hasPrior = !baseAnswer.isEmpty
        let showingPrior = hasPrior && answer == baseAnswer && !enteredNewReply
        let freshAnswer = !answer.isEmpty && !showingPrior
        let sawNewMessage = enteredNewReply || freshAnswer || sawStop || sawThought || newRow || newIndex || newBytes
        let publishThought = thought == baseThought ? "" : sample.thoughtText
        return FollowUpView(
            thoughtText: publishThought,
            markdown: showingPrior ? "" : sample.answerText,
            blocksFinish: showingPrior,
            sawNewMessage: sawNewMessage
        )
    }
}
