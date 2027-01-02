import Foundation

final class T3CodeTurnPresenter: BaseTurnPresenter {
    override var clientID: String { "t3" }
    private var stepIndex = 0
    private var activeThoughtMessageID: String?
    private var activeThoughtDroppedReason: String?

    override func currentThoughtMessageID() -> String {
        activeThoughtMessageID ?? thoughtMessageID
    }

    override func toolCallKind(for call: DecodedToolCall) -> String {
        _ = call
        return "other"
    }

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
                messageId: currentThoughtMessageID(),
                text: line,
                obsSeq: obsSeq
            ))
            return
        }
        if isAppend {
            guard let messageId = activeThoughtMessageID else {
                let reason = activeThoughtDroppedReason ?? "orphan_append"
                decisions.append(dropDecision(
                    stream: .thought,
                    source: .f21,
                    reason: reason,
                    messageId: currentThoughtMessageID(),
                    text: line,
                    obsSeq: obsSeq
                ))
                return
            }
            activeThoughtDroppedReason = nil
            recordF21Step(line: line, isAppend: true)
            emitT3Thought(
                text: line,
                messageId: messageId,
                obsSeq: obsSeq,
                presented: &presented,
                decisions: &decisions
            )
            return
        }
        let cleaned = Self.cleanedNewStepText(line)
        if cleaned.isEmpty {
            activeThoughtMessageID = nil
            activeThoughtDroppedReason = "empty_status"
            decisions.append(dropDecision(
                stream: .thought,
                source: .f21,
                reason: "empty_status",
                messageId: currentThoughtMessageID(),
                text: cleaned,
                obsSeq: obsSeq
            ))
            return
        }
        commitActiveF21StepIfNeeded()
        let key = Self.canonicalStepKey(cleaned)
        if !key.isEmpty, seenF21Keys.contains(key) {
            activeThoughtMessageID = nil
            activeThoughtDroppedReason = "duplicate_thought"
            decisions.append(dropDecision(
                stream: .thought,
                source: .f21,
                reason: "duplicate_thought",
                messageId: currentThoughtMessageID(),
                text: cleaned,
                obsSeq: obsSeq
            ))
            return
        }
        activeThoughtDroppedReason = nil
        recordF21Step(line: cleaned, isAppend: false)
        let messageId = allocateThoughtMessageID(asActiveThought: true)
        emitT3Thought(
            text: cleaned,
            messageId: messageId,
            obsSeq: obsSeq,
            presented: &presented,
            decisions: &decisions
        )
    }

    override func handleImage(
        image: DecodedGeneratedImage,
        obsSeq: Int,
        presented: inout [AcpPresentedEvent],
        decisions: inout [PresenterDecision]
    ) {
        if dropDuplicateImageContentIfNeeded(image: image, obsSeq: obsSeq, decisions: &decisions) {
            return
        }
        if let data = image.data, !data.isEmpty {
            if let path = GeneratedImageMediaStore.save(
                data: data,
                mimeType: image.mimeType,
                directory: mediaDirectory
            ) {
                answerStarted = true
                rememberEmittedImageContent(image)
                let fileURL = GeneratedImageMediaStore.fileURL(for: path)
                let text = markdownImageText(image: image, url: fileURL)
                recordImageEmit(
                    markdownText: text,
                    imageDataBase64: nil,
                    mimeType: image.mimeType,
                    renderMode: "markdown_file",
                    image: image,
                    obsSeq: obsSeq,
                    presented: &presented,
                    decisions: &decisions
                )
                return
            }
        }
        if let url = image.url {
            answerStarted = true
            let text = markdownImageText(image: image, url: url)
            recordImageEmit(
                markdownText: text,
                imageDataBase64: nil,
                mimeType: image.mimeType,
                renderMode: "markdown_url",
                image: image,
                obsSeq: obsSeq,
                presented: &presented,
                decisions: &decisions
            )
            return
        }
        decisions.append(dropDecision(
            stream: .image,
            source: .image,
            reason: "undeliverable_image",
            messageId: answerMessageID,
            text: "",
            obsSeq: obsSeq
        ))
    }

    private func allocateThoughtMessageID(asActiveThought: Bool) -> String {
        stepIndex += 1
        let messageId = "thought-\(turnTag)-\(stepIndex)"
        if asActiveThought {
            activeThoughtMessageID = messageId
        }
        return messageId
    }

    private func emitT3Thought(
        text: String,
        messageId: String,
        obsSeq: Int,
        presented: inout [AcpPresentedEvent],
        decisions: inout [PresenterDecision]
    ) {
        thoughtHasContent = true
        thoughtCumulative += text.count
        thoughtChunkIndex += 1
        presented.append(.thought(text: text, messageId: messageId, source: .f21, cumulativeLen: thoughtCumulative))
        decisions.append(PresenterDecision(
            action: .emit,
            stream: .thought,
            source: .f21,
            reason: "emit",
            messageId: messageId,
            text: text,
            textLen: text.count,
            cumulativeLen: thoughtCumulative,
            reflowed: false,
            obsSeq: obsSeq
        ))
    }
}
