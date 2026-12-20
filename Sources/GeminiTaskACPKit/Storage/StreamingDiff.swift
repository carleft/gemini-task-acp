import Foundation

struct StreamSample: Equatable {
    var text: String
    var stopVisible: Bool
    var byteSize: Int
    var now: TimeInterval
    /// True while the reply body is still being produced. Defaults to `false` so
    /// existing unit tests keep their previous deterministic flush behavior.
    var isStreaming: Bool = false
    /// When true, bypass line buffering so held text is delivered before approval / user-input blocks.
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
    /// Characters currently withheld (`authoritative` minus `emitted`).
    var heldChars: Int = 0
    /// Previously held tail characters released on this push.
    var holdbackFlushed: Int = 0
    /// Why the held tail flushed: `flush_tail`, `commit`, or `complete`.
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

struct ThoughtChunk: Equatable {
    var messageId: String
    var text: String
}

/// Logical f21 thought delta before client-specific formatting.
struct ThoughtDelta: Equatable {
    var line: String
    var isAppend: Bool
}

/// Deduplicates Gemini thought snapshots line by line so fold-header changes
/// never re-emit prior tool steps, while still preserving suffix streaming on
/// the current line and filtering repeated transient placeholders.
/// Every thought chunk in a turn reuses one stable `messageId` (`idPrefix`) so
/// ACP clients such as T3 Code render a single collapsible thinking block.
struct ThoughtStream: Equatable {
    private let idPrefix: String
    private let dedupAcrossTurn: Bool
    private(set) var history = ""
    private var previousLines: [String] = []
    private var lastEmittedLine = ""
    private var lastEmittedID = ""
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

    mutating func pushDeltas(_ current: String) -> [ThoughtDelta] {
        let lines = current
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if lines.isEmpty { return [] }

        let hasRealInSnapshot = lines.contains { !Self.isPlaceholder($0) }
        let priorLine = lastEmittedLine
        let priorID = lastEmittedID
        let lastStillPresent = lines.contains(priorLine)
        var extendedPrior = false
        var carried = previousLines
        previousLines = lines
        var deltas: [ThoughtDelta] = []

        for line in lines {
            if let index = carried.firstIndex(of: line) {
                carried.remove(at: index)
                continue
            }
            // DB snapshots can drop a line for one poll and then restore it.
            if dedupAcrossTurn, emittedLineSet.contains(line) {
                continue
            }
            if Self.isPlaceholder(line) {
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
               !Self.isPlaceholder(priorLine),
               line.hasPrefix(priorLine) {
                let suffix = String(line.dropFirst(priorLine.count))
                if !suffix.isEmpty {
                    deltas.append(ThoughtDelta(line: suffix, isAppend: true))
                    if deltas.count == 1 {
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

            deltas.append(ThoughtDelta(line: line, isAppend: false))
            history += history.isEmpty ? line : "\n\n" + line
            lastEmittedLine = line
            lastEmittedID = idPrefix
            hasEmittedAny = true
            if dedupAcrossTurn { emittedLineSet.insert(line) }
            if !Self.isPlaceholder(line) { hasRealStep = true }
        }
        return deltas
    }

    mutating func pushChunks(_ current: String) -> [ThoughtChunk] {
        let hadHistory = !history.isEmpty
        let deltas = pushDeltas(current)
        var chunks: [ThoughtChunk] = []
        var emittedAny = hadHistory
        for delta in deltas {
            if delta.isAppend {
                chunks.append(ThoughtChunk(messageId: idPrefix, text: delta.line))
                emittedAny = true
                continue
            }
            let text = emittedAny ? "\n\n" + delta.line : delta.line
            chunks.append(ThoughtChunk(messageId: idPrefix, text: text))
            emittedAny = true
        }
        return chunks
    }

    static func isPlaceholder(_ text: String) -> Bool {
        GeminiUICatalog.isThinkingPlaceholder(text)
    }
}

/// After streaming ends, hold the turn while the answer row is still empty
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
        now: TimeInterval,
        hasMediaOutput: Bool = false
    ) -> Bool {
        if waiting || approving { return false }
        if holdingForAnswer(
            stopVisible: stopVisible,
            answerEmpty: answerEmpty,
            now: now,
            hasMediaOutput: hasMediaOutput
        ) {
            return false
        }
        if answerEmpty && hasMediaOutput { return false }
        if answerEmpty { return !stopVisible }
        return updateFinished && !stopVisible
    }

    mutating func holdingForAnswer(
        stopVisible: Bool,
        answerEmpty: Bool,
        now: TimeInterval,
        hasMediaOutput: Bool = false
    ) -> Bool {
        if stopVisible || !answerEmpty || hasMediaOutput {
            emptySince = -1
            return false
        }
        if emptySince < 0 { emptySince = now }
        return now - emptySince < emptyWait
    }
}

/// Line-buffered prefix diffs for the decrypted assistant reply.
/// While a reply is streaming, only completed lines are emitted. Gemini rewrites
/// the unfinished last line (table padding, closing `**`, trailing `\n`); holding
/// that line keeps the client prefix stable. An empty read or a short truncation
/// keeps the previous text. A non-prefix rewrite of an already-emitted completed
/// line is held for one poll, then delivered as a blank line plus the current
/// line-buffered target. The turn is finished only when `emitted == authoritative`,
/// streaming has stopped, and both the text and `ZBYTESIZE` stay unchanged for `settle`.
struct StreamingDiffEngine: Equatable {
    private(set) var emitted = ""
    private(set) var authoritative = ""
    private var calmSince: TimeInterval = -1
    private var byteSize = Int.min
    private var reflowCandidate = ""
    let lineBuffered: Bool

    init(lineBuffered: Bool = true) {
        self.lineBuffered = lineBuffered
    }

    /// Returns all completed lines before the currently-typing last line.
    /// Gemini appends a trailing `\n` to the in-progress line, so strip one
    /// trailing `\n` first, then take everything up to and including the last `\n`.
    ///
    /// No-reflow cap: paragraph normalization may insert a blank line before an
    /// unfinished line (`"- item 1\n\nFoo"`). That next line can still rewrite
    /// into a list item, table row, or fence, which would collapse the blank
    /// line and shrink the prefix. Hold the second trailing `\n` until the next
    /// line is complete or streaming ends.
    static func completedLinesPrefix(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        let body = text.hasSuffix("\n") ? text.dropLast() : text[...]
        guard let lastNewline = body.lastIndex(of: "\n") else { return "" }
        var prefix = String(body[...lastNewline])
        while prefix.hasSuffix("\n\n") {
            prefix.removeLast()
        }
        return prefix
    }

    /// `commitFinal` is the confirmation read before `end_turn`. A non-prefix body
    /// there is delivered immediately instead of waiting for a second identical poll.
    mutating func push(
        _ sample: StreamSample,
        settle: TimeInterval = 0.5,
        commitFinal: Bool = false
    ) -> StreamUpdate {
        let text = sample.text
        let previousEmitted = emitted
        let previousAuthoritative = authoritative
        let previousHeld = max(0, authoritative.count - emitted.count)
        if text.isEmpty && (!emitted.isEmpty || !authoritative.isEmpty) {
            return StreamUpdate(
                delta: "",
                emitted: emitted,
                authoritative: authoritative,
                finished: false,
                ignoredGlitch: true,
                heldChars: previousHeld,
                sharedPrefixCount: 0
            )
        }

        let streamingActive = (sample.stopVisible || sample.isStreaming) && !commitFinal && !sample.flushTail
        let target = (lineBuffered && streamingActive) ? Self.completedLinesPrefix(text) : text
        var glitch = false
        var holding = false
        var reflowed = false
        var delta = ""

        if target.hasPrefix(emitted) {
            delta = String(target.dropFirst(emitted.count))
            emitted = target
            authoritative = text
            reflowCandidate = ""
        } else if emitted.hasPrefix(target) {
            glitch = true
            if text.count >= authoritative.count {
                authoritative = text
            }
            delta = ""
        } else {
            let persisted = !reflowCandidate.isEmpty && (target == reflowCandidate || target.hasPrefix(reflowCandidate))
            if commitFinal || persisted {
                delta = emitted.isEmpty ? target : "\n\n" + target
                emitted = target
                authoritative = text
                reflowed = true
                reflowCandidate = ""
            } else {
                holding = true
                reflowCandidate = target
                delta = ""
            }
        }

        let changed = !holding && !glitch && (emitted != previousEmitted || authoritative != previousAuthoritative)

        let heldChars = max(0, authoritative.count - emitted.count)
        var holdbackFlushed = 0
        var holdbackFlushReason = ""
        if previousHeld > 0 && heldChars == 0 && !holding && !glitch && !reflowed {
            holdbackFlushed = previousHeld
            if commitFinal {
                holdbackFlushReason = "commit"
            } else if sample.flushTail {
                holdbackFlushReason = "flush_tail"
            } else {
                holdbackFlushReason = "complete"
            }
        }

        let sharedPrefixCount = Self.sharedPrefixCount(previousEmitted, text)
        var byteChanged = false
        if sample.byteSize != byteSize {
            byteSize = sample.byteSize
            byteChanged = true
        }
        if holding {
            calmSince = -1
        } else if sample.stopVisible || changed || byteChanged {
            calmSince = -1
        } else if calmSince < 0 {
            calmSince = sample.now
        }
        let finished = !holding
            && !sample.stopVisible
            && !authoritative.isEmpty
            && emitted == authoritative
            && calmSince >= 0
            && sample.now - calmSince >= settle
        return StreamUpdate(
            delta: glitch ? "" : delta,
            emitted: emitted,
            authoritative: authoritative,
            finished: finished,
            ignoredGlitch: glitch,
            reflowed: reflowed,
            holding: holding,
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
}
