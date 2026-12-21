import Foundation

extension ChatMessageProto {
    private static let maxThoughtSteps = 256

    struct ParsedThinkingState {
        var stepLines: [String] = []
        var liveStatusLines: [String] = []
        var searchSources: [DecodedWebSource] = []
    }

    static func decodeThinkingState(_ data: Data, depth: Int) -> ParsedThinkingState? {
        var result = ParsedThinkingState()
        var stepCount = 0
        let ok = ChatMessageProtoWire.parseNested(data, depth: depth) { field, value in
            guard case .bytes(let range) = value else { return }
            switch field {
            case 1, 2, 4:
                if let line = ChatMessageProtoWire.bestEffortUTF8(data, range: range),
                   result.liveStatusLines.count < maxThoughtLines {
                    result.liveStatusLines.append(cappedThoughtLine(line))
                }
            case 7:
                guard let thoughts = ChatMessageProtoWire.nestedSlice(data, range: range) else { return }
                var stepLines: [String] = []
                let parsedThoughts = ChatMessageProtoWire.parseNested(thoughts, depth: depth + 1) { stepField, stepValue in
                    guard stepField == 3, case .bytes(let stepRange) = stepValue else { return }
                    guard stepCount < maxThoughtSteps,
                          let step = ChatMessageProtoWire.nestedSlice(thoughts, range: stepRange) else { return }
                    stepCount += 1
                    var header = ""
                    var body = ""
                    var toolHeader = ""
                    var toolName = ""
                    let parsedStep = ChatMessageProtoWire.parseNested(step, depth: depth + 2) { field, value in
                        if field == 6, case .bytes(let range) = value,
                           let detail = ChatMessageProtoWire.nestedSlice(step, range: range) {
                            result.searchSources = DecodedMediaSupport.mergeWebSources(
                                result.searchSources,
                                decodeSearchStepSources(detail, depth: depth + 3)
                            )
                            return
                        }
                        guard case .bytes(let range) = value,
                              let string = ChatMessageProtoWire.bestEffortUTF8(step, range: range) else { return }
                        switch field {
                        case 1: header = string
                        case 2: body = string
                        case 3: toolHeader = string
                        case 4: toolName = string
                        default: break
                        }
                    }
                    if parsedStep {
                        for candidate in [header, toolHeader, toolName, body]
                            where !candidate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            stepLines.append(cappedThoughtLine(candidate))
                        }
                    }
                }
                if parsedThoughts {
                    for line in stepLines where result.stepLines.count < maxThoughtLines {
                        result.stepLines.append(line)
                    }
                }
            default:
                break
            }
        }
        return ok ? result : nil
    }

    /// `f21.f7.f3.f6` Google Search step entries: `f2` URL, `f3` title.
    private static func decodeSearchStepSources(_ data: Data, depth: Int) -> [DecodedWebSource] {
        var url = ""
        var title = ""
        var nestedHits: [DecodedWebSource] = []
        let parsed = ChatMessageProtoWire.parseNested(data, depth: depth) { field, value in
            switch field {
            case 2:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    url = string
                }
            case 3:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    title = string
                }
            case 1:
                guard case .bytes(let range) = value,
                      let nested = ChatMessageProtoWire.nestedSlice(data, range: range) else { return }
                nestedHits.append(contentsOf: decodeSearchStepSources(nested, depth: depth + 1))
            default:
                break
            }
        }
        guard parsed else { return [] }
        if let cleaned = DecodedMediaSupport.validatedWebURL(url) {
            return [
                DecodedWebSource(
                    title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                    url: cleaned,
                    siteName: "",
                    domain: "",
                    dedupKey: DecodedMediaSupport.normalizedWebURL(cleaned)
                )
            ]
        }
        return nestedHits
    }

    static func mergeThoughtLines(
        _ candidates: [String],
        into lines: inout [String],
        seen: inout Set<String>
    ) {
        for candidate in candidates {
            guard lines.count < maxThoughtLines else { return }
            let trimmed = cappedThoughtLine(candidate)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            lines.append(trimmed)
        }
    }

    private static func cappedThoughtLine(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxThoughtLineChars else { return trimmed }
        return String(trimmed.prefix(maxThoughtLineChars))
    }
}
