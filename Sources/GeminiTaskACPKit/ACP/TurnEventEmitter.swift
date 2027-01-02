import Foundation

struct TurnDispatchCounters {
    var missingImage = false
    var undeliverablePresenterImages = false
    var answerChunks = 0
    var thoughtChunks = 0
    var statusChunks = 0
    var imageChunks = 0
    var toolCallChunks = 0
    var richMediaChunks = 0
    var reflows = 0

    var hasPartialOutput: Bool {
        answerChunks > 0 || imageChunks > 0 || thoughtChunks > 0
            || statusChunks > 0 || richMediaChunks > 0 || toolCallChunks > 0
    }
}

/// Emits ACP `session/update` notifications and records presenter emit/drop decisions.
struct TurnEventEmitter {
    private static let acpToolCallStatuses: Set<String> = [
        "pending", "in_progress", "completed", "failed",
    ]

    private let transport: AcpTransport
    private let turnLog: TurnLog

    init(transport: AcpTransport, turnLog: TurnLog) {
        self.transport = transport
        self.turnLog = turnLog
    }

    private static func wireToolCallStatus(
        _ status: String,
        contentText: String?
    ) -> (status: String, contentText: String?) {
        if status == "cancelled" {
            let fallback = "Turn stopped before this tool call finished."
            let content = (contentText?.isEmpty == false) ? contentText : fallback
            return ("failed", content)
        }
        precondition(acpToolCallStatuses.contains(status), "invalid ACP tool call status: \(status)")
        return (status, contentText)
    }

    @discardableResult
    func emit(sessionId: String, kind: String, text: String, messageId: String? = nil) -> FrameWriteResult {
        var update: [String: Any] = [
            "sessionUpdate": kind,
            "content": [
                "type": "text",
                "text": text,
            ],
        ]
        if let messageId, !messageId.isEmpty {
            update["messageId"] = messageId
        }
        return transport.notify(method: "session/update", params: [
            "sessionId": sessionId,
            "update": update,
        ])
    }

    @discardableResult
    func emitToolCall(
        sessionId: String,
        toolCallId: String,
        title: String,
        kind: String,
        status: String,
        isUpdate: Bool,
        rawInput: [String: String],
        contentText: String?
    ) -> FrameWriteResult {
        let wired = Self.wireToolCallStatus(status, contentText: contentText)
        var update: [String: Any] = [
            "sessionUpdate": isUpdate ? "tool_call_update" : "tool_call",
            "toolCallId": toolCallId,
            "title": title,
            "kind": kind,
            "status": wired.status,
        ]
        if !rawInput.isEmpty {
            update["rawInput"] = rawInput
        }
        if let contentText = wired.contentText, !contentText.isEmpty {
            update["content"] = [
                [
                    "type": "content",
                    "content": [
                        "type": "text",
                        "text": contentText,
                    ],
                ],
            ]
        }
        return transport.notify(method: "session/update", params: [
            "sessionId": sessionId,
            "update": update,
        ])
    }

    @discardableResult
    func emitImageBlock(sessionId: String, dataBase64: String, mimeType: String, messageId: String?) -> FrameWriteResult {
        var update: [String: Any] = [
            "sessionUpdate": "agent_message_chunk",
            "content": [
                "type": "image",
                "data": dataBase64,
                "mimeType": mimeType,
            ],
        ]
        if let messageId, !messageId.isEmpty {
            update["messageId"] = messageId
        }
        return transport.notify(method: "session/update", params: [
            "sessionId": sessionId,
            "update": update,
        ])
    }

    func emitPresented(
        _ presented: PresenterOutput,
        presenterClientID: String,
        sessionId: String,
        turnId: String,
        obsSeq: Int,
        trace: TurnTrace,
        counters: inout TurnDispatchCounters
    ) {
        var nextThoughtChunk = counters.thoughtChunks
        var nextStatusChunk = counters.statusChunks
        var nextAnswerChunk = counters.answerChunks
        for decision in presented.decisions {
            trace.recordPresenterDecision(decision, client: presenterClientID)
            let source = decision.source?.rawValue ?? "-"
            let messageId = decision.messageId.isEmpty ? "-" : decision.messageId
            if decision.action == .emit {
                let chunkIdx: Int
                switch decision.stream {
                case .thought:
                    nextThoughtChunk += 1
                    chunkIdx = nextThoughtChunk
                case .status:
                    nextStatusChunk += 1
                    chunkIdx = nextStatusChunk
                case .answer:
                    nextAnswerChunk += 1
                    chunkIdx = nextAnswerChunk
                case .toolCall, .image:
                    chunkIdx = 0
                }
                turnLog.layer(
                    "presenter",
                    turnId: turnId,
                    obsSeq: obsSeq,
                    event: "presenter_emit",
                    fields: "stream=\(decision.stream.rawValue) client=\(presenterClientID) messageId=\(messageId) textLen=\(decision.textLen) totalLen=\(decision.cumulativeLen) chunkIdx=\(chunkIdx) reflowed=\(decision.reflowed ? 1 : 0) source=\(source)"
                )
            } else {
                var dropFields = "stream=\(decision.stream.rawValue) client=\(presenterClientID) reason=\(decision.reason) textLen=\(decision.textLen) source=\(source) messageId=\(messageId)"
                if !decision.imageKey.isEmpty {
                    dropFields += " imageKey=\(decision.imageKey)"
                }
                turnLog.layer(
                    "presenter",
                    turnId: turnId,
                    obsSeq: obsSeq,
                    event: "presenter_drop",
                    fields: dropFields
                )
                if decision.stream == .image, decision.reason == "undeliverable_image" {
                    counters.undeliverablePresenterImages = true
                }
            }
        }
        for event in presented.events {
            if transport.outputClosed { break }
            switch event {
            case .thought(let text, let messageId, let source, let cumulative):
                let result = emit(sessionId: sessionId, kind: "agent_thought_chunk", text: text, messageId: messageId)
                guard result == .complete else {
                    if result == .notWritten || result == .partial { return }
                    continue
                }
                if source == .f31 {
                    counters.statusChunks += 1
                    trace.statusChunks = counters.statusChunks
                } else {
                    counters.thoughtChunks += 1
                    trace.thoughtChunks = counters.thoughtChunks
                }
                trace.recordAcpSend(
                    kind: "agent_thought_chunk",
                    text: text,
                    messageId: messageId,
                    source: source.rawValue,
                    obsSeq: obsSeq,
                    cumulativeLen: cumulative
                )
                turnLog.layer(
                    "acp",
                    turnId: turnId,
                    obsSeq: obsSeq,
                    event: "acp_send",
                    fields: "kind=agent_thought_chunk messageId=\(messageId) textLen=\(text.count) cumulativeLen=\(cumulative) reflowed=0 source=\(source.rawValue)"
                )
            case .answer(let text, let messageId, let reflowed, let cumulative):
                let result = emit(sessionId: sessionId, kind: "agent_message_chunk", text: text, messageId: messageId)
                guard result == .complete else {
                    if result == .notWritten || result == .partial { return }
                    continue
                }
                counters.answerChunks += 1
                trace.answerChunks = counters.answerChunks
                if reflowed {
                    counters.reflows += 1
                    trace.reflows += 1
                }
                trace.recordAcpSend(
                    kind: "agent_message_chunk",
                    text: text,
                    reflowed: reflowed,
                    messageId: messageId,
                    obsSeq: obsSeq,
                    cumulativeLen: cumulative
                )
                turnLog.layer(
                    "acp",
                    turnId: turnId,
                    obsSeq: obsSeq,
                    event: "acp_send",
                    fields: "kind=agent_message_chunk messageId=\(messageId) textLen=\(text.count) cumulativeLen=\(cumulative) reflowed=\(reflowed ? 1 : 0) source=-"
                )
            case .toolCall(let toolCallId, let title, let kind, let status, let isUpdate, let rawInput, let contentText, _):
                let wired = Self.wireToolCallStatus(status, contentText: contentText)
                let result = emitToolCall(
                    sessionId: sessionId,
                    toolCallId: toolCallId,
                    title: title,
                    kind: kind,
                    status: status,
                    isUpdate: isUpdate,
                    rawInput: rawInput,
                    contentText: contentText
                )
                guard result == .complete else {
                    if result == .notWritten || result == .partial { return }
                    continue
                }
                counters.toolCallChunks += 1
                trace.recordToolCallSend(
                    isUpdate: isUpdate,
                    toolCallId: toolCallId,
                    toolKind: kind,
                    status: wired.status,
                    obsSeq: obsSeq
                )
                turnLog.layer(
                    "acp",
                    turnId: turnId,
                    obsSeq: obsSeq,
                    event: "acp_send",
                    fields: "kind=\(isUpdate ? "tool_call_update" : "tool_call") toolKind=\(kind) status=\(wired.status) source=f31_tool"
                )
            case .richMedia(let text, let messageId, let source, let cumulative):
                let result = emit(sessionId: sessionId, kind: "agent_message_chunk", text: text, messageId: messageId)
                guard result == .complete else {
                    if result == .notWritten || result == .partial { return }
                    continue
                }
                counters.richMediaChunks += 1
                trace.recordAcpSend(
                    kind: "agent_message_chunk",
                    text: text,
                    messageId: messageId,
                    source: source.rawValue,
                    obsSeq: obsSeq,
                    cumulativeLen: cumulative
                )
                turnLog.layer(
                    "acp",
                    turnId: turnId,
                    obsSeq: obsSeq,
                    event: "acp_send",
                    fields: "kind=agent_message_chunk messageId=\(messageId) textLen=\(text.count) cumulativeLen=\(cumulative) reflowed=0 source=\(source.rawValue)"
                )
            case .image(let markdownText, let imageDataBase64, let mimeType, let renderMode, let imageKey, let byteSize, let messageId, _):
                let result: FrameWriteResult
                if let imageDataBase64, let mimeType, renderMode == "acp_image_block" {
                    result = emitImageBlock(sessionId: sessionId, dataBase64: imageDataBase64, mimeType: mimeType, messageId: messageId)
                } else if let markdownText {
                    result = emit(sessionId: sessionId, kind: "agent_message_chunk", text: markdownText, messageId: messageId)
                } else {
                    continue
                }
                guard result == .complete else {
                    if result == .notWritten || result == .partial { return }
                    continue
                }
                counters.imageChunks += 1
                trace.recordImageSend(
                    renderMode: renderMode,
                    mimeType: mimeType,
                    byteSize: byteSize,
                    imageKey: imageKey,
                    obsSeq: obsSeq,
                    markdownLen: markdownText?.count ?? 0,
                    messageId: messageId
                )
                turnLog.layer(
                    "acp",
                    turnId: turnId,
                    obsSeq: obsSeq,
                    event: "acp_send",
                    fields: "kind=agent_message_chunk messageId=\(messageId) textLen=\(markdownText?.count ?? 0) mimeType=\(mimeType ?? "-") byteSize=\(byteSize) imageKey=\(imageKey) renderMode=\(renderMode) source=image"
                )
            }
        }
    }
}
