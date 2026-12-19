import Foundation

struct StreamSample: Equatable {
    var text: String
    var stopVisible: Bool
    var byteSize: Int
    var now: TimeInterval
    var hasCopyResponse: Bool = false
}

struct StreamUpdate: Equatable {
    var delta: String
    var emitted: String
    var authoritative: String
    var finished: Bool
    var ignoredGlitch: Bool
    /// The visible body replaced the pushed text and the replacement was delivered.
    var reflowed: Bool = false
}

/// Prefix diffs for the last assistant row.
/// An empty read or a short truncation keeps the previous text.
/// A mild tail reorder (long common prefix, at most 16 characters of drift)
/// does not append a broken delta.
/// A non-prefix body that is unchanged for two polls, or that appears on the
/// final read, is delivered from the common prefix. A tiny overlap is separated
/// with a blank line so the final markdown is not dropped. One differing frame
/// holds finish until the next poll confirms or discards it.
/// The turn is finished once `stop_button` is gone and both the text and `ZBYTESIZE`
/// stay unchanged for `settle` (500ms).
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
    private(set) var history = ""
    private var previousLines: [String] = []
    private var lastEmittedLine = ""
    private var lastEmittedID = ""
    private var nextSequence = 0
    private var hasRealStep = false
    private var emittedPlaceholder = false

    init(idPrefix: String = "thought") {
        self.idPrefix = idPrefix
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
                }
                lastEmittedLine = line
                lastEmittedID = priorID
                extendedPrior = true
                hasRealStep = true
                continue
            }

            nextSequence += 1
            let messageId = "\(idPrefix)-\(nextSequence)"
            chunks.append(ThoughtChunk(messageId: messageId, text: line))
            history += history.isEmpty ? line : "\n\n" + line
            lastEmittedLine = line
            lastEmittedID = messageId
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
    private var byteSize = Int.min
    private var reflowCandidate = ""
    private var reflowStreak = 0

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
        let decision = Self.classify(
            emitted: emitted,
            current: text,
            candidate: reflowCandidate,
            streak: reflowStreak,
            force: commitReflow
        )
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
            && calmSince >= 0
            && sample.now - calmSince >= effectiveSettle
        return StreamUpdate(
            delta: decision.glitch ? "" : decision.delta,
            emitted: emitted,
            authoritative: authoritative,
            finished: finished,
            ignoredGlitch: decision.glitch,
            reflowed: decision.reflowed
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
    /// one poll, then appended. `force` is the last read before `end_turn`.
    private static func classify(
        emitted: String,
        current: String,
        candidate: String,
        streak: Int,
        force: Bool
    ) -> DiffChoice {
        if current.isEmpty && !emitted.isEmpty {
            return DiffChoice(emitted: emitted, authoritative: emitted, glitch: true)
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
        let shared = commonPrefixCount(emitted, current)
        if shared >= 8 && emitted.count - shared <= 16 {
            return DiffChoice(emitted: emitted, authoritative: current)
        }
        let nextStreak = current == candidate ? streak + 1 : 1
        if nextStreak >= 2 || force {
            return DiffChoice(
                delta: reflowDelta(emitted: emitted, current: current, shared: shared),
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

    /// Shared head: send only the unsent tail. Almost no overlap: keep the previous
    /// chunk and append the whole final body after a blank line.
    private static func reflowDelta(emitted: String, current: String, shared: Int) -> String {
        if shared < 8 {
            return emitted.isEmpty ? current : "\n\n" + current
        }
        return String(current.dropFirst(shared))
    }

    private static func commonPrefixCount(_ lhs: String, _ rhs: String) -> Int {
        var count = 0
        for (left, right) in zip(lhs, rhs) {
            if left != right { break }
            count += 1
        }
        return count
    }
}
