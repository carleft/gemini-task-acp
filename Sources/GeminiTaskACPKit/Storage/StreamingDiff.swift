import Foundation

struct StreamSample: Equatable {
    var text: String
    var stopVisible: Bool
    var byteSize: Int
    var now: TimeInterval
    var hasCopyResponse: Bool = false
    /// True while the reply body is still being produced. Defaults to `false` so
    /// existing unit tests keep their previous deterministic flush behavior.
    var isStreaming: Bool = false
    /// When true, bypass tail holdback so held text is delivered before approval / user-input blocks.
    var flushTail: Bool = false
}

struct StreamUpdate: Equatable {
    var delta: String
    var emitted: String
    var authoritative: String
    var finished: Bool
    var ignoredGlitch: Bool
    /// The visible body replaced the pushed text and the replacement was delivered.
    var reflowed: Bool = false
    /// A non-prefix rewrite is being held for one poll.
    var holding: Bool = false
    /// Characters currently withheld by tail holdback (`authoritative` minus `emitted`).
    var heldChars: Int = 0
    /// Previously held tail characters released on this push.
    var holdbackFlushed: Int = 0
    /// Why the held tail flushed: `calm`, `stop_gone`, `flush_tail`, or `commit`.
    var holdbackFlushReason: String = ""
    /// Shared prefix length between the previously emitted body and the current sample.
    var sharedPrefixCount: Int = 0
    /// Exact withheld suffix when `emitted` is a prefix of `authoritative`; otherwise empty.
    var heldTail: String {
        if emitted.count < authoritative.count && authoritative.hasPrefix(emitted) {
            return String(authoritative.dropFirst(emitted.count))
        }
        return ""
    }
}

/// Prefix diffs for the last assistant row.
/// An empty read or a short truncation keeps the previous text.
/// While a reply is streaming, an optional tail holdback withholds the last
/// `tailHoldback` characters so Gemini can rewrite markdown bullets, unclosed
/// `**`, trailing newlines, or a partial CJK token without forcing a reflow.
/// A non-prefix rewrite that reaches already-emitted text is held for one poll
/// so a 1-frame glitch can revert. If the rewrite persists, grows on the new
/// branch, or `commitReflow` forces it, the client receives a blank line plus
/// the full current body. ACP `agent_message_chunk` is append-only, so a
/// common-prefix splice would garble the visible text.
/// The turn is finished only when `emitted == authoritative`, `stop_button` is gone,
/// and both the text and `ZBYTESIZE` stay unchanged for `settle` (500ms).
struct ThoughtChunk: Equatable {
    var messageId: String
    var text: String
}

/// Deduplicates Gemini thought snapshots line by line so fold-header changes
/// never re-emit prior tool steps, while still preserving suffix streaming on
/// the current line and filtering repeated transient placeholders.
/// Each distinct thought step gets its own `messageId` so ACP clients such as
/// T3 Code render steps as separate reasoning rows instead of collapsing them
/// into one run-on preview block.
struct ThoughtStream: Equatable {
    private let idPrefix: String
    private let dedupAcrossTurn: Bool
    private(set) var history = ""
    private var previousLines: [String] = []
    private var lastEmittedLine = ""
    private var lastEmittedID = ""
    private var nextSequence = 0
    private var hasRealStep = false
    private var emittedPlaceholder = false
    private var hasEmittedAny = false
    private var emittedLineSet: Set<String> = []

    init(idPrefix: String = "thought", dedupAcrossTurn: Bool = false) {
        self.idPrefix = idPrefix
        self.dedupAcrossTurn = dedupAcrossTurn
    }

    mutating func push(_ current: String) -> String {
        let before = history.count
        _ = pushChunks(current)
        return String(history.dropFirst(before))
    }

    mutating func pushChunks(_ current: String) -> [ThoughtChunk] {
        let lines = current
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if lines.isEmpty { return [] }

        let hasRealInSnapshot = lines.contains { !StreamingDiffEngine.isPlaceholder($0) }
        let priorLine = lastEmittedLine
        let priorID = lastEmittedID
        let lastStillPresent = lines.contains(priorLine)
        var extendedPrior = false
        var carried = previousLines
        previousLines = lines
        var chunks: [ThoughtChunk] = []

        for line in lines {
            if let index = carried.firstIndex(of: line) {
                carried.remove(at: index)
                continue
            }
            // DB snapshots can drop a line for one poll and then restore it.
            if dedupAcrossTurn, emittedLineSet.contains(line) {
                continue
            }
            if StreamingDiffEngine.isPlaceholder(line) {
                if hasRealStep || hasRealInSnapshot || emittedPlaceholder { continue }
                emittedPlaceholder = true
            }

            // In-place growth: the old last line is gone from this snapshot and the
            // new line extends it. Match against the frame-start `priorLine` so a
            // simultaneous fold-header swap earlier in the same frame still reuses
            // the tail line's `messageId` instead of duplicating it.
            if !extendedPrior,
               !priorLine.isEmpty,
               !priorID.isEmpty,
               !lastStillPresent,
               !StreamingDiffEngine.isPlaceholder(priorLine),
               line.hasPrefix(priorLine) {
                let suffix = String(line.dropFirst(priorLine.count))
                if !suffix.isEmpty {
                    chunks.append(ThoughtChunk(messageId: priorID, text: suffix))
                    if chunks.count == 1 {
                        history += suffix
                    } else {
                        history += history.isEmpty ? line : "\n\n" + line
                    }
                    hasEmittedAny = true
                    if dedupAcrossTurn { emittedLineSet.insert(line) }
                }
                lastEmittedLine = line
                lastEmittedID = priorID
                extendedPrior = true
                hasRealStep = true
                continue
            }

            nextSequence += 1
            let messageId = "\(idPrefix)-\(nextSequence)"
            let text = hasEmittedAny ? "\n\n" + line : line
            chunks.append(ThoughtChunk(messageId: messageId, text: text))
            history += history.isEmpty ? line : "\n\n" + line
            lastEmittedLine = line
            lastEmittedID = messageId
            hasEmittedAny = true
            if dedupAcrossTurn { emittedLineSet.insert(line) }
            if !StreamingDiffEngine.isPlaceholder(line) { hasRealStep = true }
        }
        return chunks
    }
}

/// After `stop_button` disappears, hold the turn while the answer row is still empty
/// so a late-rendered reply is not closed out as thoughts only.
struct TurnEndGate: Equatable {
    var emptyWait: TimeInterval
    private var emptySince: TimeInterval = -1

    init(emptyWait: TimeInterval = 6) {
        self.emptyWait = emptyWait
    }

    /// Waiting for a person, or an approval card, is never `end_turn`.
    mutating func ready(
        stopVisible: Bool,
        answerEmpty: Bool,
        waiting: Bool,
        approving: Bool,
        updateFinished: Bool,
        now: TimeInterval
    ) -> Bool {
        if waiting || approving { return false }
        if holdingForAnswer(stopVisible: stopVisible, answerEmpty: answerEmpty, now: now) {
            return false
        }
        if answerEmpty { return !stopVisible }
        return updateFinished && !stopVisible
    }

    mutating func holdingForAnswer(stopVisible: Bool, answerEmpty: Bool, now: TimeInterval) -> Bool {
        if stopVisible || !answerEmpty {
            emptySince = -1
            return false
        }
        if emptySince < 0 { emptySince = now }
        return now - emptySince < emptyWait
    }
}

struct StreamingDiffEngine: Equatable {
    private(set) var emitted = ""
    private(set) var authoritative = ""
    private var calmSince: TimeInterval = -1
    private var holdbackCalmSince: TimeInterval = -1
    private var byteSize = Int.min
    private var reflowCandidate = ""
    private var reflowStreak = 0
    let tailHoldback: Int
    let holdbackFlushDelay: TimeInterval

    init(tailHoldback: Int = 0, holdbackFlushDelay: TimeInterval = 0.8) {
        self.tailHoldback = max(0, tailHoldback)
        self.holdbackFlushDelay = holdbackFlushDelay
    }

    /// `commitReflow` is the confirmation read before `end_turn`. A non-prefix body
    /// there is delivered immediately instead of waiting for a second identical poll.
    /// When `sample.hasCopyResponse` is true and `stopVisible` is false, Gemini has already
    /// rendered the finished toolbar, so `copySettle` (120ms) is used and late SQLite
    /// `ZBYTESIZE` flushes do not reset the calm timer.
    mutating func push(
        _ sample: StreamSample,
        settle: TimeInterval = 0.5,
        copySettle: TimeInterval = 0.12,
        commitReflow: Bool = false
    ) -> StreamUpdate {
        // Gemini paints "Thinking it through" in the assistant row before the answer
        // replaces it. That status is not a prefix of the answer, so emitting it
        // would stick, and treating the replacement as an AX glitch would end the turn early.
        let text = Self.isPlaceholder(sample.text) ? "" : sample.text
        let previousEmitted = emitted
        let previousHeld = max(0, authoritative.count - emitted.count)
        if !text.isEmpty {
            if text != authoritative {
                holdbackCalmSince = sample.now
            } else if holdbackCalmSince < 0 {
                holdbackCalmSince = sample.now
            }
        }
        var decision = Self.classify(
            emitted: emitted,
            authoritative: authoritative,
            current: text,
            candidate: reflowCandidate,
            streak: reflowStreak,
            force: commitReflow
        )
        let streamingActive = (sample.stopVisible || sample.isStreaming) && !commitReflow && !sample.flushTail
        if !decision.holding && !decision.glitch && !decision.reflowed {
            decision = applyHoldback(
                decision: decision,
                previousEmitted: emitted,
                current: text,
                streamingActive: streamingActive,
                now: sample.now
            )
        }
        reflowCandidate = decision.candidate
        reflowStreak = decision.streak
        var changed = false
        if decision.holding {
            calmSince = -1
        } else if decision.glitch {
            // Transient AX miss. Leave the timer alone when we already have text.
        } else if decision.emitted != emitted || decision.authoritative != authoritative {
            emitted = decision.emitted
            authoritative = decision.authoritative
            changed = true
        }
        let heldChars = max(0, authoritative.count - emitted.count)
        var holdbackFlushed = 0
        var holdbackFlushReason = ""
        if previousHeld > 0 && heldChars == 0 && !decision.holding && !decision.glitch && !decision.reflowed {
            holdbackFlushed = previousHeld
            if commitReflow {
                holdbackFlushReason = "commit"
            } else if sample.flushTail {
                holdbackFlushReason = "flush_tail"
            } else if !streamingActive {
                holdbackFlushReason = "stop_gone"
            } else {
                holdbackFlushReason = "calm"
            }
        }
        let sharedPrefixCount = Self.sharedPrefixCount(previousEmitted, text)
        var byteChanged = false
        if sample.byteSize != byteSize {
            byteSize = sample.byteSize
            byteChanged = true
        }
        let fastCopy = sample.hasCopyResponse && !sample.stopVisible
        if !decision.holding {
            if fastCopy {
                if changed || calmSince < 0 {
                    calmSince = sample.now
                }
            } else if sample.stopVisible || changed || byteChanged {
                calmSince = -1
            } else if calmSince < 0 {
                calmSince = sample.now
            }
        }
        let effectiveSettle = fastCopy ? copySettle : settle
        let finished = !decision.holding
            && !sample.stopVisible
            && !authoritative.isEmpty
            && emitted == authoritative
            && calmSince >= 0
            && sample.now - calmSince >= effectiveSettle
        return StreamUpdate(
            delta: decision.glitch ? "" : decision.delta,
            emitted: emitted,
            authoritative: authoritative,
            finished: finished,
            ignoredGlitch: decision.glitch,
            reflowed: decision.reflowed,
            holding: decision.holding,
            heldChars: heldChars,
            holdbackFlushed: holdbackFlushed,
            holdbackFlushReason: holdbackFlushReason,
            sharedPrefixCount: sharedPrefixCount
        )
    }

    private static func sharedPrefixCount(_ left: String, _ right: String) -> Int {
        var count = 0
        var leftIndex = left.startIndex
        var rightIndex = right.startIndex
        while leftIndex < left.endIndex, rightIndex < right.endIndex, left[leftIndex] == right[rightIndex] {
            count += 1
            leftIndex = left.index(after: leftIndex)
            rightIndex = right.index(after: rightIndex)
        }
        return count
    }

    /// Withhold the live tail while the reply is still streaming so a later
    /// in-window rewrite stays a prefix of what the client has already seen.
    private func applyHoldback(
        decision: DiffChoice,
        previousEmitted: String,
        current: String,
        streamingActive: Bool,
        now: TimeInterval
    ) -> DiffChoice {
        guard current.hasPrefix(previousEmitted) else { return decision }
        let flushFull = tailHoldback == 0
            || !streamingActive
            || (holdbackCalmSince >= 0 && now - holdbackCalmSince >= holdbackFlushDelay)
        if flushFull {
            return DiffChoice(
                delta: String(current.dropFirst(previousEmitted.count)),
                emitted: current,
                authoritative: current,
                candidate: decision.candidate,
                streak: decision.streak
            )
        }
        let targetCount = max(previousEmitted.count, current.count - tailHoldback)
        let held = String(current.prefix(targetCount))
        let delta = String(current.dropFirst(previousEmitted.count).prefix(max(0, targetCount - previousEmitted.count)))
        return DiffChoice(
            delta: delta,
            emitted: held,
            authoritative: current,
            candidate: decision.candidate,
            streak: decision.streak
        )
    }

    static func isPlaceholder(_ text: String) -> Bool {
        GeminiUICatalog.isThinkingPlaceholder(text)
    }

    private struct DiffChoice {
        var delta = ""
        var emitted = ""
        var authoritative = ""
        var glitch = false
        var reflowed = false
        var holding = false
        var candidate = ""
        var streak = 0
    }

    /// Empty reads and short rollbacks stay glitches. A non-prefix body is held for
    /// one poll, then reflowed if it persists or grows. `force` is the last read
    /// before `end_turn` and overrides that hold whenever `current` is a new body.
    private static func classify(
        emitted: String,
        authoritative: String,
        current: String,
        candidate: String,
        streak: Int,
        force: Bool
    ) -> DiffChoice {
        if current.isEmpty && (!emitted.isEmpty || !authoritative.isEmpty) {
            return DiffChoice(emitted: emitted, authoritative: authoritative, glitch: true)
        }
        if current.hasPrefix(emitted) {
            return DiffChoice(
                delta: String(current.dropFirst(emitted.count)),
                emitted: current,
                authoritative: current
            )
        }
        if emitted.hasPrefix(current) {
            return DiffChoice(emitted: emitted, authoritative: emitted, glitch: true)
        }
        let persisted = !candidate.isEmpty && (current == candidate || current.hasPrefix(candidate))
        let nextStreak = persisted ? streak + 1 : 1
        if force || persisted {
            return DiffChoice(
                delta: reflowDelta(emitted: emitted, current: current),
                emitted: current,
                authoritative: current,
                reflowed: true
            )
        }
        return DiffChoice(
            emitted: emitted,
            authoritative: emitted,
            glitch: true,
            holding: true,
            candidate: current,
            streak: nextStreak
        )
    }

    /// ACP chunks are append-only. Always deliver a clean copy of `current`
    /// instead of splicing the rewritten suffix onto already-emitted text.
    private static func reflowDelta(emitted: String, current: String) -> String {
        emitted.isEmpty ? current : "\n\n" + current
    }
}
