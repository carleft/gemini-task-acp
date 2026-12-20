import Foundation

enum PresenterSource: String, Equatable {
    case f21
    case f31
    case f31Tool = "f31_tool"
    case image
    case f52
    case f61
    case sources
    case unknownF19
    case richMedia
}

enum PresenterAction: String, Equatable {
    case emit
    case drop
}

enum PresenterStream: String, Equatable {
    case thought
    case status
    case answer
    case toolCall
    case image
}

enum AcpPresentedEvent: Equatable {
    case thought(text: String, messageId: String, source: PresenterSource, cumulativeLen: Int)
    case answer(text: String, messageId: String, reflowed: Bool, cumulativeLen: Int)
    case toolCall(
        toolCallId: String,
        title: String,
        kind: String,
        status: String,
        isUpdate: Bool,
        rawInput: [String: String],
        contentText: String?,
        obsSeq: Int
    )
    case image(
        markdownText: String?,
        imageDataBase64: String?,
        mimeType: String?,
        renderMode: String,
        imageKey: String,
        byteSize: Int,
        messageId: String,
        obsSeq: Int
    )
    case richMedia(text: String, messageId: String, source: PresenterSource, cumulativeLen: Int)
    case permissionRequest(ApprovalRequest)
}

struct PresenterDecision: Equatable {
    var action: PresenterAction
    var stream: PresenterStream
    var source: PresenterSource?
    var reason: String
    var messageId: String
    var text: String
    var textLen: Int
    var cumulativeLen: Int
    var reflowed: Bool
    var obsSeq: Int
    var imageKey: String = ""
}

struct PresenterOutput: Equatable {
    var events: [AcpPresentedEvent]
    var decisions: [PresenterDecision]
}

protocol TurnPresenter: AnyObject {
    var clientID: String { get }
    func present(_ events: [TurnEvent], obsSeq: Int) -> PresenterOutput
}

/// Shared presenter helpers. `f31` status chatter is recorded and dropped; thoughts stay `f21`-only.
class BaseTurnPresenter: TurnPresenter {
    let turnTag: String
    var clientID: String { "generic" }
    var thoughtHasContent = false
    var thoughtCumulative = 0
    var statusCumulative = 0
    var answerCumulative = 0
    var answerTextCumulative = 0
    var seenStatusLines: Set<String> = []
    var seenF21Keys: Set<String> = []
    var activeF21StepText = ""
    var answerStarted = false
    var thoughtChunkIndex = 0
    var statusChunkIndex = 0
    var answerChunkIndex = 0
    var imageChunkIndex = 0
    var emittedImage = false
    var emittedContentHashes: Set<String> = []
    var emittedFollowUp = false
    var emittedArtifacts: Set<String> = []
    var emittedArtifactHasContent: [String: Bool] = [:]
    var emittedUnknownNote = false
    var emittedSources = false
    var hasEmittedRichMedia = false
    let mediaDirectory: String?
    let artifactDirectory: String?

    init(turnTag: String, mediaDirectory: String? = nil, artifactDirectory: String? = nil) {
        self.turnTag = turnTag
        self.mediaDirectory = mediaDirectory
        self.artifactDirectory = artifactDirectory
    }

    var thoughtMessageID: String { "thought-\(turnTag)" }
    var answerMessageID: String { "msg-\(turnTag)" }

    func present(_ events: [TurnEvent], obsSeq: Int) -> PresenterOutput {
        var presented: [AcpPresentedEvent] = []
        var decisions: [PresenterDecision] = []
        for event in events {
            switch event {
            case .thoughtDelta(let line, let isAppend):
                handleThought(line: line, isAppend: isAppend, obsSeq: obsSeq, presented: &presented, decisions: &decisions)
            case .activityStatus(let lines, _):
                handleStatus(lines: lines, obsSeq: obsSeq, presented: &presented, decisions: &decisions)
            case .toolCall(let call, let isUpdate, let status, let eventSeq):
                handleToolCall(
                    call: call,
                    isUpdate: isUpdate,
                    status: status,
                    obsSeq: eventSeq == 0 ? obsSeq : eventSeq,
                    presented: &presented,
                    decisions: &decisions
                )
            case .imageGenerated(let image, let eventSeq):
                handleImage(
                    image: image,
                    obsSeq: eventSeq == 0 ? obsSeq : eventSeq,
                    presented: &presented,
                    decisions: &decisions
                )
            case .answerDelta(let text, let reflowed, _):
                handleAnswer(text: text, reflowed: reflowed, obsSeq: obsSeq, presented: &presented, decisions: &decisions)
            case .followUpSuggestions(let suggestions):
                handleFollowUp(suggestions, obsSeq: obsSeq, presented: &presented, decisions: &decisions)
            case .documentArtifacts(let artifacts):
                handleArtifacts(artifacts, obsSeq: obsSeq, presented: &presented, decisions: &decisions)
            case .webSources(let sources, let answerMarkdown):
                handleWebSources(
                    sources,
                    answerMarkdown: answerMarkdown,
                    obsSeq: obsSeq,
                    presented: &presented,
                    decisions: &decisions
                )
            case .unknownF19Note(let fields):
                handleUnknownF19(fields, obsSeq: obsSeq, presented: &presented, decisions: &decisions)
            case .permissionRequired(let approval):
                presented.append(.permissionRequest(approval))
            case .phaseChanged, .diffDecision, .turnEnded:
                break
            }
        }
        return PresenterOutput(events: presented, decisions: decisions)
    }

    func handleThought(
        line: String,
        isAppend: Bool,
        obsSeq: Int,
        presented: inout [AcpPresentedEvent],
        decisions: inout [PresenterDecision]
    ) {
        if !isAppend {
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
            let key = Self.canonicalStepKey(cleaned)
            if !key.isEmpty, seenF21Keys.contains(key) {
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
            recordF21Step(line: cleaned, isAppend: false)
        } else {
            recordF21Step(line: line, isAppend: true)
        }
        emitThought(
            line: line,
            isAppend: isAppend,
            source: .f21,
            stream: .thought,
            obsSeq: obsSeq,
            presented: &presented,
            decisions: &decisions
        )
    }

    func handleStatus(
        lines: [String],
        obsSeq: Int,
        presented: inout [AcpPresentedEvent],
        decisions: inout [PresenterDecision]
    ) {
        _ = presented
        for raw in lines {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if seenStatusLines.contains(trimmed) { continue }
            seenStatusLines.insert(trimmed)
            decisions.append(dropDecision(
                stream: .status,
                source: .f31,
                reason: "suppressed_f31_status",
                messageId: currentThoughtMessageID(),
                text: trimmed,
                obsSeq: obsSeq
            ))
        }
    }

    func toolCallKind(for call: DecodedToolCall) -> String {
        call.acpKind
    }

    func handleToolCall(
        call: DecodedToolCall,
        isUpdate: Bool,
        status: String,
        obsSeq: Int,
        presented: inout [AcpPresentedEvent],
        decisions: inout [PresenterDecision]
    ) {
        let title = call.displayTitle
        let kind = toolCallKind(for: call)
        let sanitizedExplanation = call.explanation.isEmpty
            ? nil
            : DecodedMediaSupport.sanitizedDisplayLine(call.explanation)
        let sanitizedSummary = call.summary.isEmpty
            ? nil
            : DecodedMediaSupport.sanitizedDisplayLine(call.summary)
        var rawInput: [String: String] = [:]
        if !call.name.isEmpty { rawInput["name"] = call.name }
        if kind != call.acpKind, call.acpKind != "other" { rawInput["inferredKind"] = call.acpKind }
        if !call.action.isEmpty, call.action != title { rawInput["action"] = call.action }
        if !call.summary.isEmpty, sanitizedSummary != title { rawInput["summary"] = call.summary }
        if !call.explanation.isEmpty, sanitizedExplanation != title { rawInput["explanation"] = call.explanation }
        if !call.sourceURLs.isEmpty { rawInput["sourceURLs"] = call.sourceURLs.joined(separator: " ") }
        if !call.phaseId.isEmpty { rawInput["phaseId"] = call.phaseId }
        var contentParts: [String] = []
        if !call.explanation.isEmpty, sanitizedExplanation != title {
            contentParts.append(call.explanation)
        }
        if !call.action.isEmpty, call.action != title, call.action != call.explanation {
            contentParts.append(call.action)
        }
        if !call.sourceURLs.isEmpty {
            contentParts.append(call.sourceURLs.joined(separator: "\n"))
        }
        let contentText = contentParts.isEmpty ? nil : contentParts.joined(separator: "\n")
        presented.append(.toolCall(
            toolCallId: call.stableID,
            title: title,
            kind: kind,
            status: status,
            isUpdate: isUpdate,
            rawInput: rawInput,
            contentText: contentText,
            obsSeq: obsSeq
        ))
        decisions.append(PresenterDecision(
            action: .emit,
            stream: .toolCall,
            source: .f31Tool,
            reason: isUpdate ? "tool_call_update" : "tool_call",
            messageId: call.stableID,
            text: "",
            textLen: title.count,
            cumulativeLen: 0,
            reflowed: false,
            obsSeq: obsSeq
        ))
    }

    func handleImage(
        image: DecodedGeneratedImage,
        obsSeq: Int,
        presented: inout [AcpPresentedEvent],
        decisions: inout [PresenterDecision]
    ) {
        _ = image
        _ = obsSeq
        _ = presented
        decisions.append(dropDecision(
            stream: .image,
            source: .image,
            reason: "unsupported_image",
            messageId: answerMessageID,
            text: "",
            obsSeq: obsSeq
        ))
    }

    func handleAnswer(
        text: String,
        reflowed: Bool,
        obsSeq: Int,
        presented: inout [AcpPresentedEvent],
        decisions: inout [PresenterDecision]
    ) {
        if !text.isEmpty {
            if emittedImage && answerTextCumulative == 0 && !text.hasPrefix("\n") {
                emitImageLayoutSeparator(obsSeq: obsSeq, presented: &presented, decisions: &decisions)
            }
            answerStarted = true
            answerTextCumulative += text.count
        }
        answerCumulative += text.count
        answerChunkIndex += 1
        presented.append(.answer(text: text, messageId: answerMessageID, reflowed: reflowed, cumulativeLen: answerCumulative))
        decisions.append(PresenterDecision(
            action: .emit,
            stream: .answer,
            source: nil,
            reason: reflowed ? "reflow" : "emit",
            messageId: answerMessageID,
            text: text,
            textLen: text.count,
            cumulativeLen: answerCumulative,
            reflowed: reflowed,
            obsSeq: obsSeq
        ))
    }

    func emitThought(
        line: String,
        isAppend: Bool,
        source: PresenterSource,
        stream: PresenterStream,
        obsSeq: Int,
        presented: inout [AcpPresentedEvent],
        decisions: inout [PresenterDecision]
    ) {
        let prefix = (!isAppend && thoughtHasContent) ? "\n\n" : ""
        let text = prefix + line
        thoughtHasContent = true
        thoughtCumulative += text.count
        thoughtChunkIndex += 1
        let messageId = currentThoughtMessageID()
        presented.append(.thought(text: text, messageId: messageId, source: source, cumulativeLen: thoughtCumulative))
        decisions.append(PresenterDecision(
            action: .emit,
            stream: stream,
            source: source,
            reason: "emit",
            messageId: messageId,
            text: text,
            textLen: text.count,
            cumulativeLen: thoughtCumulative,
            reflowed: false,
            obsSeq: obsSeq
        ))
    }

    func currentThoughtMessageID() -> String {
        thoughtMessageID
    }

    func recordF21Step(line: String, isAppend: Bool) {
        if isAppend {
            activeF21StepText += line
        } else {
            activeF21StepText = line
        }
        let key = Self.canonicalStepKey(activeF21StepText)
        guard !key.isEmpty else { return }
        seenF21Keys.insert(key)
    }

    static func canonicalStepKey(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func cleanedNewStepText(_ line: String) -> String {
        var text = line
        while text.hasPrefix("\n") {
            text.removeFirst()
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func dropDecision(
        stream: PresenterStream,
        source: PresenterSource?,
        reason: String,
        messageId: String,
        text: String,
        obsSeq: Int,
        imageKey: String = ""
    ) -> PresenterDecision {
        PresenterDecision(
            action: .drop,
            stream: stream,
            source: source,
            reason: reason,
            messageId: messageId,
            text: text,
            textLen: text.count,
            cumulativeLen: stream == .status ? statusCumulative : thoughtCumulative,
            reflowed: false,
            obsSeq: obsSeq,
            imageKey: imageKey
        )
    }

    /// Returns true when this image's bytes were already delivered in the turn.
    func dropDuplicateImageContentIfNeeded(
        image: DecodedGeneratedImage,
        obsSeq: Int,
        decisions: inout [PresenterDecision]
    ) -> Bool {
        guard let data = image.data, !data.isEmpty else { return false }
        let hash = DecodedMediaSupport.binDedupKey(data)
        guard emittedContentHashes.contains(hash) else { return false }
        decisions.append(dropDecision(
            stream: .image,
            source: .image,
            reason: "duplicate_image_content",
            messageId: answerMessageID,
            text: "",
            obsSeq: obsSeq,
            imageKey: image.dedupKey
        ))
        return true
    }

    func rememberEmittedImageContent(_ image: DecodedGeneratedImage) {
        guard let data = image.data, !data.isEmpty else { return }
        emittedContentHashes.insert(DecodedMediaSupport.binDedupKey(data))
    }

    func markdownImageText(image: DecodedGeneratedImage, url: String) -> String {
        let alt = MarkdownImageEscape.alt(image.altText)
        let escaped = MarkdownImageEscape.url(url)
        let markdown = "![\(alt)](\(escaped))"
        if answerStarted || emittedImage || answerCumulative > 0 {
            return "\n\n" + markdown
        }
        return markdown
    }

    func emitImageLayoutSeparator(
        obsSeq: Int,
        presented: inout [AcpPresentedEvent],
        decisions: inout [PresenterDecision]
    ) {
        let separator = "\n\n"
        imageChunkIndex += 1
        presented.append(.image(
            markdownText: separator,
            imageDataBase64: nil,
            mimeType: nil,
            renderMode: "layout_separator",
            imageKey: "layout:\(imageChunkIndex)",
            byteSize: 0,
            messageId: answerMessageID,
            obsSeq: obsSeq
        ))
        decisions.append(PresenterDecision(
            action: .emit,
            stream: .image,
            source: .image,
            reason: "layout_separator",
            messageId: answerMessageID,
            text: separator,
            textLen: separator.count,
            cumulativeLen: answerCumulative,
            reflowed: false,
            obsSeq: obsSeq
        ))
    }

    func recordImageEmit(
        markdownText: String?,
        imageDataBase64: String?,
        mimeType: String?,
        renderMode: String,
        image: DecodedGeneratedImage,
        obsSeq: Int,
        presented: inout [AcpPresentedEvent],
        decisions: inout [PresenterDecision]
    ) {
        emittedImage = true
        imageChunkIndex += 1
        if let markdownText {
            answerCumulative += markdownText.count
        }
        presented.append(.image(
            markdownText: markdownText,
            imageDataBase64: imageDataBase64,
            mimeType: mimeType,
            renderMode: renderMode,
            imageKey: image.shortKey,
            byteSize: image.byteSize,
            messageId: answerMessageID,
            obsSeq: obsSeq
        ))
        decisions.append(PresenterDecision(
            action: .emit,
            stream: .image,
            source: .image,
            reason: renderMode,
            messageId: answerMessageID,
            text: "",
            textLen: markdownText?.count ?? image.byteSize,
            cumulativeLen: answerCumulative,
            reflowed: false,
            obsSeq: obsSeq,
            imageKey: image.shortKey
        ))
    }

    func handleFollowUp(
        _ suggestions: DecodedFollowUpSuggestions,
        obsSeq: Int,
        presented: inout [AcpPresentedEvent],
        decisions: inout [PresenterDecision]
    ) {
        guard !emittedFollowUp else { return }
        let markdown = Self.renderFollowUpMarkdown(suggestions)
        guard !markdown.isEmpty else { return }
        emittedFollowUp = true
        emitRichMedia(
            markdown: markdown,
            source: .f52,
            reason: "follow_up",
            obsSeq: obsSeq,
            countsAsAnswerStarted: false,
            presented: &presented,
            decisions: &decisions
        )
    }

    func handleArtifacts(
        _ artifacts: [DecodedDocumentArtifact],
        obsSeq: Int,
        presented: inout [AcpPresentedEvent],
        decisions: inout [PresenterDecision]
    ) {
        for artifact in artifacts {
            let key = artifact.dedupKey
            let hasContent = !artifact.inlineContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if emittedArtifacts.contains(key) {
                let hadContent = emittedArtifactHasContent[key] ?? false
                guard hasContent, !hadContent else { continue }
                emittedArtifactHasContent[key] = true
            } else {
                emittedArtifacts.insert(key)
                emittedArtifactHasContent[key] = hasContent
            }
            let markdown = renderArtifactMarkdown(artifact)
            guard !markdown.isEmpty else { continue }
            emitRichMedia(
                markdown: markdown,
                source: .f61,
                reason: "document_artifact",
                obsSeq: obsSeq,
                presented: &presented,
                decisions: &decisions
            )
        }
    }

    func handleWebSources(
        _ sources: [DecodedWebSource],
        answerMarkdown: String,
        obsSeq: Int,
        presented: inout [AcpPresentedEvent],
        decisions: inout [PresenterDecision]
    ) {
        guard !emittedSources else { return }
        let markdown = Self.renderWebSourcesMarkdown(sources, answerMarkdown: answerMarkdown)
        guard !markdown.isEmpty else { return }
        emittedSources = true
        emitRichMedia(
            markdown: markdown,
            source: .sources,
            reason: "web_sources",
            obsSeq: obsSeq,
            presented: &presented,
            decisions: &decisions
        )
    }

    func handleUnknownF19(
        _ fields: [UnhandledMessageTreeField],
        obsSeq: Int,
        presented: inout [AcpPresentedEvent],
        decisions: inout [PresenterDecision]
    ) {
        guard !emittedUnknownNote else { return }
        let markdown = Self.renderUnknownF19Note(fields)
        guard !markdown.isEmpty else { return }
        emittedUnknownNote = true
        emitRichMedia(
            markdown: markdown,
            source: .unknownF19,
            reason: "unknown_f19",
            obsSeq: obsSeq,
            presented: &presented,
            decisions: &decisions
        )
    }

    func emitRichMedia(
        markdown: String,
        source: PresenterSource,
        reason: String,
        obsSeq: Int,
        countsAsAnswerStarted: Bool = true,
        presented: inout [AcpPresentedEvent],
        decisions: inout [PresenterDecision]
    ) {
        let hasPriorBody = answerStarted || hasEmittedRichMedia || emittedImage || answerCumulative > 0
        let prefix = hasPriorBody && !markdown.hasPrefix("\n") ? "\n\n" : ""
        let text = prefix + markdown
        hasEmittedRichMedia = true
        if countsAsAnswerStarted {
            answerStarted = true
        }
        answerCumulative += text.count
        presented.append(.richMedia(
            text: text,
            messageId: answerMessageID,
            source: source,
            cumulativeLen: answerCumulative
        ))
        decisions.append(PresenterDecision(
            action: .emit,
            stream: .answer,
            source: source,
            reason: reason,
            messageId: answerMessageID,
            text: text,
            textLen: text.count,
            cumulativeLen: answerCumulative,
            reflowed: false,
            obsSeq: obsSeq
        ))
    }

    func renderArtifactMarkdown(_ artifact: DecodedDocumentArtifact) -> String {
        let title = artifact.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayTitle = DecodedMediaSupport.escapeMarkdownLinkTitle(
            title.isEmpty ? "未命名文档" : title
        )
        let byteCount = artifact.contentByteCount > 0 ? artifact.contentByteCount : artifact.inlineContent.utf8.count
        let resolvedExt = DocumentArtifactStore.fileExtension(
            content: artifact.inlineContent,
            isHTML: artifact.isHTML,
            hint: artifact.fileExtension
        )
        let isSVG = resolvedExt == "svg" || DecodedMediaSupport.looksLikeSVG(artifact.inlineContent)
        let alwaysPersist = artifact.isHTML || isSVG
        if !artifact.inlineContent.isEmpty
            && !alwaysPersist
            && byteCount <= DecodedMediaSupport.inlineArtifactRenderLimit {
            return "### \(displayTitle)\n\n\(artifact.inlineContent)"
        }
        if !artifact.inlineContent.isEmpty
            && (alwaysPersist || byteCount > DecodedMediaSupport.inlineArtifactRenderLimit) {
            if let path = DocumentArtifactStore.save(
                content: artifact.inlineContent,
                isHTML: artifact.isHTML,
                fileExtension: artifact.fileExtension,
                directory: artifactDirectory
            ) {
                let fileURL = DocumentArtifactStore.fileURL(for: path)
                var parts = ["📄 **\(displayTitle)**"]
                if !artifact.category.isEmpty {
                    parts.append("分类：\(artifact.category)")
                } else if isSVG {
                    parts.append("SVG")
                }
                parts.append(Self.byteSizeLabel(byteCount))
                let link = DecodedMediaSupport.escapeMarkdownLinkURL(fileURL)
                var actionLine = "[在本地打开](\(link))"
                if let externalURL = DecodedMediaSupport.validatedHTTPURL(artifact.externalURL) {
                    let extLink = DecodedMediaSupport.escapeMarkdownLinkURL(externalURL)
                    actionLine += " · [在 Gemini 中打开](\(extLink))"
                }
                return parts.joined(separator: " · ") + "\n" + actionLine
            }
            return Self.inlineArtifactSaveFailedNotice(artifact)
        }
        return Self.externalArtifactNotice(artifact)
    }

    static func renderFollowUpMarkdown(_ suggestions: DecodedFollowUpSuggestions) -> String {
        var lines: [String] = []
        let header = suggestions.header.trimmingCharacters(in: .whitespacesAndNewlines)
        if !header.isEmpty {
            var headerLine = "**\(header)**"
            if suggestions.isMultiSelect {
                headerLine += "（可多选）"
            }
            lines.append(headerLine)
        } else if suggestions.isMultiSelect {
            lines.append("（可多选）")
        }
        var renderedIndex = 0
        for item in suggestions.items {
            let label = item.label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty else { continue }
            renderedIndex += 1
            var line = "\(renderedIndex). **\(label)**"
            let description = item.description.trimmingCharacters(in: .whitespacesAndNewlines)
            let prompt = item.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            if !description.isEmpty && description != label {
                line += " — \(description)"
            } else if !prompt.isEmpty && prompt != label && prompt.count <= 140 {
                line += " — \(prompt)"
            }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    static func renderWebSourcesMarkdown(_ sources: [DecodedWebSource], answerMarkdown: String) -> String {
        let present = DecodedMediaSupport.urlsInMarkdown(answerMarkdown)
        let remaining = sources.filter { source in
            let key = DecodedMediaSupport.normalizedWebURL(source.url)
            return !key.isEmpty && !present.contains(key)
        }
        guard !remaining.isEmpty else { return "" }
        let cap = DecodedMediaSupport.maxRenderedWebSources
        var lines = ["**参考来源：**"]
        for source in remaining.prefix(cap) {
            let title = DecodedMediaSupport.escapeMarkdownLinkTitle(displaySourceTitle(source))
            let url = DecodedMediaSupport.escapeMarkdownLinkURL(source.url)
            lines.append("- [\(title)](\(url))")
        }
        if remaining.count > cap {
            lines.append("- ...")
        }
        return lines.joined(separator: "\n")
    }

    static func displaySourceTitle(_ source: DecodedWebSource) -> String {
        if let title = DecodedMediaSupport.firstNonEmpty([source.title, source.siteName, source.domain]) {
            return title
        }
        if let host = URL(string: source.url)?.host, !host.isEmpty {
            return host
        }
        return source.url
    }

    static func renderUnknownF19Note(_ fields: [UnhandledMessageTreeField]) -> String {
        let nums = Array(Set(fields.map(\.fieldNumber))).sorted()
        guard !nums.isEmpty else { return "" }
        let types = nums.map { "f19.f\($0)" }.joined(separator: ", ")
        return "> 注：该回复包含当前尚未适配的 Gemini 富媒体内容（type: \(types)），请在 Gemini.app 中查看完整效果。"
    }

    static func inlineArtifactSaveFailedNotice(_ artifact: DecodedDocumentArtifact) -> String {
        let title = artifact.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayTitle = title.isEmpty ? "未命名文档" : title
        return "> 📄 **\(displayTitle)** — 本地保存失败，请在 Gemini.app 中查看完整内容"
    }

    static func externalArtifactNotice(_ artifact: DecodedDocumentArtifact) -> String {
        let title = artifact.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayTitle = title.isEmpty ? "未命名文档" : title
        var extras: [String] = []
        if !artifact.category.isEmpty {
            extras.append("分类：\(artifact.category)")
        }
        if !artifact.artifactID.isEmpty {
            extras.append("ID：`\(artifact.artifactID)`")
        }
        let suffix = extras.isEmpty ? "" : "（\(extras.joined(separator: "，"))）"
        var notice = "> 📄 **Canvas / 文档产物：\(displayTitle)**\(suffix)— 当前仅包含外部引用，请在 Gemini.app 中查看完整内容。"
        if let externalURL = DecodedMediaSupport.validatedHTTPURL(artifact.externalURL) {
            let extLink = DecodedMediaSupport.escapeMarkdownLinkURL(externalURL)
            notice += " [在 Gemini 中打开](\(extLink))"
        }
        return notice
    }

    static func byteSizeLabel(_ count: Int) -> String {
        if count < 1024 { return "\(count) B" }
        if count < 1024 * 1024 {
            return String(format: "%.1f KB", Double(count) / 1024.0)
        }
        return String(format: "%.1f MB", Double(count) / (1024.0 * 1024.0))
    }
}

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
        answerStarted = true
        if let data = image.data, !data.isEmpty {
            if let path = GeneratedImageMediaStore.save(
                data: data,
                mimeType: image.mimeType,
                directory: mediaDirectory
            ) {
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
