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
    /// A non-prefix rewrite was absorbed via tail-anchor resync without duplicating prior text.
    var resynced: Bool = false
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
    /// Length of `emitted` before this push was applied.
    var previousEmittedCount: Int = 0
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
        ThinkingPlaceholder.isThinkingPlaceholder(text)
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
        let lastLine = body[body.index(after: lastNewline)...]
        var prefix: String
        if isUnstableTailLine(lastLine) {
            var beforeTail = body[..<lastNewline]
            while beforeTail.hasSuffix("\n") {
                beforeTail = beforeTail.dropLast()
            }
            guard let previousNewline = beforeTail.lastIndex(of: "\n") else { return "" }
            prefix = String(beforeTail[...previousNewline])
        } else {
            prefix = String(body[...lastNewline])
        }
        while prefix.hasSuffix("\n\n") {
            prefix.removeLast()
        }
        return prefix
    }

    /// True when the trailing line is a synthetic closing delimiter (such as
    /// Gemini's auto-closed fenced code block ` ``` ` or display math `$$`), a
    /// partial fence prefix, or whitespace-only indentation. Holding back the
    /// line immediately before it prevents 1-char boundary divergence when
    /// Gemini appends tokens inside the open block.
    private static func isUnstableTailLine(_ line: Substring) -> Bool {
        guard !line.isEmpty else { return false }
        let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
        if trimmed.isEmpty { return true }
        let stripped = trimmed.reversed().drop(while: { $0 == " " || $0 == "\t" }).reversed()
        if stripped.allSatisfy({ $0 == "`" }) || stripped.allSatisfy({ $0 == "~" }) {
            return true
        }
        let token = String(stripped)
        return token == "$" || token == "$$" || token == "\\]"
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
                sharedPrefixCount: 0,
                previousEmittedCount: previousEmitted.count
            )
        }

        let streamingActive = (sample.stopVisible || sample.isStreaming) && !commitFinal && !sample.flushTail
        let target = (lineBuffered && streamingActive) ? Self.completedLinesPrefix(text) : text
        var glitch = false
        var holding = false
        var reflowed = false
        var resynced = false
        var delta = ""

        if target.hasPrefix(emitted) {
            delta = String(target.dropFirst(emitted.count))
            emitted = target
            authoritative = text
            reflowCandidate = ""
        } else if emitted.hasPrefix(target) {
            if text.hasPrefix(emitted) {
                // Normal line-buffered holdback after an ahead-of-target resync.
                authoritative = text
                reflowCandidate = ""
                delta = ""
            } else {
                glitch = true
                if text.count >= authoritative.count {
                    authoritative = text
                }
                delta = ""
            }
        } else {
            let persisted = !reflowCandidate.isEmpty && (target == reflowCandidate || target.hasPrefix(reflowCandidate))
            if commitFinal || persisted {
                if let anchorEnd = Self.findTailAnchorEnd(emitted: emitted, in: text) {
                    if anchorEnd <= target.count {
                        delta = String(target.dropFirst(anchorEnd))
                        emitted = target
                    } else {
                        delta = ""
                        emitted = String(text.prefix(anchorEnd))
                    }
                    authoritative = text
                    resynced = true
                    reflowed = false
                    reflowCandidate = ""
                } else {
                    delta = emitted.isEmpty ? target : "\n\n" + target
                    emitted = target
                    authoritative = text
                    reflowed = true
                    reflowCandidate = ""
                }
            } else {
                holding = true
                reflowCandidate = target
                delta = ""
            }
        }

        let changed = !holding && !glitch && (emitted != previousEmitted || authoritative != previousAuthoritative || resynced)

        let heldChars = max(0, authoritative.count - emitted.count)
        var holdbackFlushed = 0
        var holdbackFlushReason = ""
        if previousHeld > 0 && heldChars == 0 && !holding && !glitch && !reflowed && !resynced {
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
            resynced: resynced,
            holding: holding,
            heldChars: heldChars,
            holdbackFlushed: holdbackFlushed,
            holdbackFlushReason: holdbackFlushReason,
            sharedPrefixCount: sharedPrefixCount,
            previousEmittedCount: previousEmitted.count
        )
    }

    private static let tailAnchorLengths = [64, 48, 32, 24]
    private static let minTailAnchorLength = 24
    private static let maxTailAnchorTrim = 8
    private static let minPrefixResyncEmittedLength = 64
    private static let lowEntropyAnchorDelimiters: Set<Character> = Set("|-:*#`~_=")

    private static func isLowEntropyAnchor(_ anchor: String) -> Bool {
        anchor.allSatisfy { ch in
            ch.isWhitespace || ch.isNewline || lowEntropyAnchorDelimiters.contains(ch)
        }
    }

    /// Locates where the already-emitted tail lands inside `text` after an
    /// earlier mid-stream substitution or boundary edit so append-only ACP
    /// clients can resume from the anchor without duplicating prior text.
    static func findTailAnchorEnd(emitted: String, in text: String) -> Int? {
        let emittedCount = emitted.count
        guard emittedCount >= minTailAnchorLength, !text.isEmpty else { return nil }
        let shared = sharedPrefixCount(emitted, text)
        let maxDrift = max(256, abs(text.count - emittedCount) + 128)
        let maxAllowedTrim = min(maxTailAnchorTrim, emittedCount - minTailAnchorLength)
        var trailingWhitespace = 0
        var idx = emitted.endIndex
        while trailingWhitespace < maxAllowedTrim && idx > emitted.startIndex {
            let prev = emitted.index(before: idx)
            let ch = emitted[prev]
            if ch.isWhitespace || ch.isNewline {
                trailingWhitespace += 1
                idx = prev
            } else {
                break
            }
        }

        var bestCandidate: (end: Int, distance: Int, anchorLen: Int, trim: Int)?
        for trim in 0...trailingWhitespace {
            let expectedEnd = emittedCount - trim
            for anchorLen in tailAnchorLengths where expectedEnd >= anchorLen {
                let startIdx = emitted.index(emitted.startIndex, offsetBy: expectedEnd - anchorLen)
                let endIdx = emitted.index(startIdx, offsetBy: anchorLen)
                let anchor = String(emitted[startIdx..<endIdx])
                if isLowEntropyAnchor(anchor) {
                    continue
                }
                if let matchEnd = bestAnchorEnd(
                    anchor,
                    in: text,
                    minEnd: shared,
                    expectedEnd: expectedEnd,
                    maxDrift: maxDrift
                ) {
                    let distance = abs(matchEnd - expectedEnd)
                    let isBetter: Bool
                    if let current = bestCandidate {
                        if distance != current.distance {
                            isBetter = distance < current.distance
                        } else if matchEnd != current.end {
                            isBetter = matchEnd > current.end
                        } else if anchorLen != current.anchorLen {
                            isBetter = anchorLen > current.anchorLen
                        } else {
                            isBetter = trim < current.trim
                        }
                    } else {
                        isBetter = true
                    }
                    if isBetter {
                        bestCandidate = (end: matchEnd, distance: distance, anchorLen: anchorLen, trim: trim)
                    }
                }
            }
        }
        if let best = bestCandidate {
            return best.end
        }
        if emittedCount >= minPrefixResyncEmittedLength,
           shared >= minTailAnchorLength,
           emitted.dropFirst(shared).allSatisfy({ $0.isWhitespace || $0.isNewline }) {
            return shared
        }
        return nil
    }

    private static func bestAnchorEnd(
        _ anchor: String,
        in text: String,
        minEnd: Int,
        expectedEnd: Int,
        maxDrift: Int
    ) -> Int? {
        var searchStart = text.startIndex
        var bestEnd: Int?
        var bestDistance = Int.max
        while searchStart < text.endIndex,
              let range = text.range(of: anchor, range: searchStart..<text.endIndex) {
            let matchEnd = text.distance(from: text.startIndex, to: range.upperBound)
            if matchEnd >= minEnd {
                let distance = abs(matchEnd - expectedEnd)
                if distance <= maxDrift,
                   distance < bestDistance || (distance == bestDistance && matchEnd > (bestEnd ?? -1)) {
                    bestDistance = distance
                    bestEnd = matchEnd
                }
            }
            searchStart = text.index(after: range.lowerBound)
        }
        return bestEnd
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
