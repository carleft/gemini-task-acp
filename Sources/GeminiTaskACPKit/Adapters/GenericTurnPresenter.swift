import Foundation

final class GenericTurnPresenter: BaseTurnPresenter {
    override var clientID: String { "generic" }
    private var blockIndex = 0
    private var inPostAnswerThoughtBlock = false

    override func currentThoughtMessageID() -> String {
        if answerStarted {
            return "thought-\(turnTag)-\(max(blockIndex, 1))"
        }
        return thoughtMessageID
    }

    override func handleThought(
        line: String,
        isAppend: Bool,
        obsSeq: Int,
        presented: inout [AcpPresentedEvent],
        decisions: inout [PresenterDecision]
    ) {
        if !isAppend {
            commitActiveF21StepIfNeeded()
            let cleaned = Self.cleanedNewStepText(line)
            if cleaned.isEmpty {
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
        }
        beginPostAnswerBlockIfNeeded()
        super.handleThought(
            line: line,
            isAppend: isAppend,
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
        if let data = image.data,
           data.count <= DecodedMediaSupport.maxImageBytes,
           let mime = image.mimeType ?? DecodedMediaSupport.sniffMIME(data) {
            rememberEmittedImageContent(image)
            recordImageEmit(
                markdownText: nil,
                imageDataBase64: data.base64EncodedString(),
                mimeType: mime,
                renderMode: "acp_image_block",
                image: image,
                obsSeq: obsSeq,
                presented: &presented,
                decisions: &decisions
            )
            return
        }
        if let url = image.url {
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

    override func handleAnswer(
        text: String,
        reflowed: Bool,
        obsSeq: Int,
        presented: inout [AcpPresentedEvent],
        decisions: inout [PresenterDecision]
    ) {
        inPostAnswerThoughtBlock = false
        super.handleAnswer(
            text: text,
            reflowed: reflowed,
            obsSeq: obsSeq,
            presented: &presented,
            decisions: &decisions
        )
    }

    private func beginPostAnswerBlockIfNeeded() {
        guard answerStarted else { return }
        if !inPostAnswerThoughtBlock {
            blockIndex += 1
            inPostAnswerThoughtBlock = true
            thoughtHasContent = false
        }
    }
}
