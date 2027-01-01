import Foundation

extension ChatMessageProto {
    private static let maxMilestones = 256
    private static let browserWaitingStates: Set<UInt64> = [2, 7, 8, 9, 10]

    struct ParsedRemyState {
        var lines: [String] = []
        var toolCalls: [DecodedToolCall] = []
        var goalStatus: RemyGoalStatus?
        var browserActuationState: UInt64?
        var taskComplete = false
        var controlPlaneTruncated = false
    }

    static func decodeRemyProcessingState(
        _ data: Data,
        depth: Int,
        decodeDisplay: Bool,
        maxNestedFields: Int = ChatMessageProtoWire.maxNestedFields
    ) -> ParsedRemyState? {
        var result = ParsedRemyState()
        var nestedTruncated = false
        var goalOrChildTruncated = false
        let ok = ChatMessageProtoWire.parseNested(
            data,
            depth: depth,
            maxFields: maxNestedFields,
            truncated: &nestedTruncated
        ) { field, value in
            switch field {
            case 1:
                // Always decode f1 so an existing `callID` update is not dropped past
                // the display cap. The row-level accumulator decides whether to add
                // new identities or only merge updates into tracked ones.
                guard case .bytes(let range) = value,
                      let call = ChatMessageProtoWire.nestedSlice(data, range: range) else { return }
                if let decoded = decodeRemyToolCall(call, depth: depth + 1) {
                    result.toolCalls.append(decoded)
                }
            case 4:
                guard decodeDisplay else { return }
                guard case .bytes(let range) = value,
                      let line = ChatMessageProtoWire.bestEffortUTF8(data, range: range) else { return }
                if result.lines.count < maxThoughtLines {
                    result.lines.append(line)
                }
            case 5:
                guard case .bytes(let range) = value,
                      let goal = ChatMessageProtoWire.nestedSlice(data, range: range) else {
                    goalOrChildTruncated = true
                    return
                }
                var status: RemyGoalStatus?
                var goalTruncated = false
                let parsed = ChatMessageProtoWire.parseNested(goal, depth: depth + 1, truncated: &goalTruncated) { field, value in
                    if field == 1 {
                        if case .varint(let raw) = value {
                            status = RemyGoalStatus(raw: raw)
                        } else {
                            goalOrChildTruncated = true
                        }
                    }
                }
                if goalTruncated || !parsed {
                    goalOrChildTruncated = true
                }
                if parsed, let status {
                    result.goalStatus = status
                }
            case 6:
                guard decodeDisplay else { return }
                guard case .bytes(let range) = value,
                      let summary = ChatMessageProtoWire.nestedSlice(data, range: range) else { return }
                var text = ""
                var milestones: [String] = []
                let parsed = ChatMessageProtoWire.parseNested(summary, depth: depth + 1) { field, value in
                    guard case .bytes(let range) = value else { return }
                    switch field {
                    case 1:
                        if let string = ChatMessageProtoWire.bestEffortUTF8(summary, range: range) {
                            text = string
                        }
                    case 5:
                        guard milestones.count < maxMilestones,
                              let milestone = ChatMessageProtoWire.nestedSlice(summary, range: range) else { return }
                        var milestoneSummary = ""
                        let parsedMilestone = ChatMessageProtoWire.parseNested(milestone, depth: depth + 2) { field, value in
                            if field == 3, case .bytes(let range) = value,
                               let string = ChatMessageProtoWire.bestEffortUTF8(milestone, range: range) {
                                milestoneSummary = string
                            }
                        }
                        if parsedMilestone {
                            milestones.append(milestoneSummary)
                        }
                    default:
                        break
                    }
                }
                if parsed {
                    let nonEmptyMilestones = milestones.filter {
                        !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    }
                    if !nonEmptyMilestones.isEmpty {
                        for line in nonEmptyMilestones where result.lines.count < maxThoughtLines {
                            result.lines.append(line)
                        }
                    } else if !text.isEmpty,
                              result.lines.count < maxThoughtLines {
                        result.lines.append(text)
                    }
                }
            case 10:
                guard decodeDisplay else { return }
                guard case .bytes(let range) = value,
                      let line = ChatMessageProtoWire.bestEffortUTF8(data, range: range) else { return }
                if result.lines.count < maxThoughtLines {
                    result.lines.append(line)
                }
            case 12:
                guard case .bytes(let range) = value,
                      let update = ChatMessageProtoWire.nestedSlice(data, range: range) else { return }
                var state: UInt64?
                let parsedUpdate = ChatMessageProtoWire.parseNested(update, depth: depth + 1) { field, value in
                    guard field == 2, case .bytes(let range) = value,
                          let actuation = ChatMessageProtoWire.nestedSlice(update, range: range) else { return }
                    var candidate: UInt64?
                    let parsedActuation = ChatMessageProtoWire.parseNested(actuation, depth: depth + 2) { field, value in
                        if field == 1, case .varint(let raw) = value {
                            candidate = raw
                        }
                    }
                    if parsedActuation, let candidate {
                        state = candidate
                    }
                }
                if parsedUpdate, let state {
                    result.browserActuationState = state
                }
            case 14:
                if case .varint(let raw) = value {
                    if raw != 0 {
                        result.taskComplete = true
                    }
                } else {
                    goalOrChildTruncated = true
                }
            default:
                break
            }
        }
        result.controlPlaneTruncated = nestedTruncated || goalOrChildTruncated
        return ok ? result : nil
    }

    /// RemyToolCall: 1 explanation, 2 summary, 3 action, 4 tool_call_type, 5 name,
    /// 9 tool_execution_id, 10 tool_call_id, 11 source_urls, 12 phase_id.
    private static func decodeRemyToolCall(_ data: Data, depth: Int) -> DecodedToolCall? {
        var explanation = ""
        var summary = ""
        var action = ""
        var toolCallType = 0
        var name = ""
        var toolExecutionId = ""
        var toolCallId = ""
        var sourceURLs: [String] = []
        var phaseId = ""
        var permissionNamespace: String?
        var permissionName: String?
        let parsed = ChatMessageProtoWire.parseNested(data, depth: depth) { field, value in
            switch field {
            case 1:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    explanation = string
                }
            case 2:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    summary = string
                }
            case 3:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    action = string
                }
            case 4:
                if case .varint(let raw) = value {
                    toolCallType = Int(clamping: raw)
                }
            case 5:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    name = string
                }
            case 9:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    toolExecutionId = string
                }
            case 10:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    toolCallId = string
                }
            case 11:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { sourceURLs.append(trimmed) }
                }
            case 8:
                guard case .bytes(let range) = value,
                      let permission = ChatMessageProtoWire.nestedSlice(data, range: range) else { return }
                _ = ChatMessageProtoWire.parseNested(permission, depth: depth + 1) { permField, permValue in
                    guard permField == 1, case .bytes(let innerRange) = permValue,
                          let inner = ChatMessageProtoWire.nestedSlice(permission, range: innerRange) else { return }
                    _ = ChatMessageProtoWire.parseNested(inner, depth: depth + 2) { innerField, innerValue in
                        guard case .bytes(let stringRange) = innerValue,
                              let string = ChatMessageProtoWire.bestEffortUTF8(inner, range: stringRange) else { return }
                        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        if innerField == 1 {
                            permissionNamespace = trimmed
                        } else if innerField == 2 {
                            permissionName = trimmed
                        }
                    }
                }
            case 12:
                if case .bytes(let range) = value, let string = ChatMessageProtoWire.bestEffortUTF8(data, range: range) {
                    phaseId = string
                }
            default:
                break
            }
        }
        guard parsed else { return nil }
        let call = DecodedToolCall(
            toolCallId: toolCallId.trimmingCharacters(in: .whitespacesAndNewlines),
            toolExecutionId: toolExecutionId.trimmingCharacters(in: .whitespacesAndNewlines),
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            summary: summary.trimmingCharacters(in: .whitespacesAndNewlines),
            explanation: explanation.trimmingCharacters(in: .whitespacesAndNewlines),
            action: action.trimmingCharacters(in: .whitespacesAndNewlines),
            toolCallType: toolCallType,
            sourceURLs: sourceURLs,
            phaseId: phaseId.trimmingCharacters(in: .whitespacesAndNewlines),
            permissionNamespace: permissionNamespace,
            permissionName: permissionName
        )
        if call.toolCallId.isEmpty && call.toolExecutionId.isEmpty
            && call.name.isEmpty && call.summary.isEmpty
            && call.explanation.isEmpty && call.action.isEmpty
            && (call.permissionNamespace ?? "").isEmpty && (call.permissionName ?? "").isEmpty {
            return nil
        }
        return call
    }

    static func applyRemyControlPlane(
        _ parsed: ParsedRemyState,
        latestGoalStatus: inout RemyGoalStatus,
        latestBrowserActuationState: inout UInt64?,
        browserWaitingForUser: inout Bool,
        remyTaskComplete: inout Bool
    ) {
        if let goalStatus = parsed.goalStatus {
            latestGoalStatus = goalStatus
        }
        if let actuationState = parsed.browserActuationState {
            latestBrowserActuationState = actuationState
            browserWaitingForUser = browserWaitingStates.contains(actuationState)
        }
        if parsed.taskComplete {
            remyTaskComplete = true
        }
    }

    /// Preserve `f31` status strings verbatim and in order. Structural bounds only.
    static func appendRemyStatusLines(_ candidates: [String], into lines: inout [String]) {
        for candidate in candidates {
            guard lines.count < maxThoughtLines else { return }
            lines.append(candidate)
        }
    }
}
