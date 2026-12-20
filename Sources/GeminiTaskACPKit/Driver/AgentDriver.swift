import Foundation

struct TurnObservation: Equatable {
    var thoughtText: String = ""
    var markdown: String
    var stopVisible: Bool
    var byteSize: Int
    var approval: ApprovalRequest? = nil
    var waitingForInput: Bool = false
    /// The sample is still the assistant reply from before this prompt. Never `end_turn`.
    var blocksFinish: Bool = false
    var error: String?
    var replyFromDB: Bool = false
    /// Metadata-only DB sample summary. Never includes reply text.
    var dbDiagnostic: String? = nil
    var dbCompletion: DBCompletionSignal = .unknown
    /// Thought summary lines currently observed.
    var thoughts: [String] = []
    /// Numeric delivery-status oneof: `1` pending, `2` delivered, `3` failed. `nil` when unknown.
    var deliveryStatus: Int? = nil
    var wasStopped: Bool = false
    var abortReason: String? = nil
    var activityBlockCount: Int = 0
    /// Message-tree (`f19`) instance count from the decrypted chat row.
    var operationCount: Int = 0
    var hasToolConsentBlock: Bool = false
    var hasTaskArtifacts: Bool = false
    var rowCount: Int = 0
    var latestRowPK: Int64? = nil
    /// Compact `field:value` list of top-level protobuf varints. Never includes reply text.
    var unknownVarints: String? = nil
    /// Count of thought `f21` blocks from the decrypted chat row.
    var thoughtField21Count: Int = 0
    /// Concatenated `f31` Remy status strings. Never mixed into `thoughts` / `thoughtText`.
    var remyStatusLines: [String] = []
    /// `f31.f1` Remy tool calls. Never mixed into `remyStatusLines`.
    var remyToolCalls: [DecodedToolCall] = []
    /// Generated images from `f19.f2` / `f19.f21`.
    var generatedImages: [DecodedGeneratedImage] = []
    var goalStatus: RemyGoalStatus = .unspecified
    var hasElicitationsBlock: Bool = false
    var browserWaitingForUser: Bool = false
    var remyTaskComplete: Bool = false
    /// Action / consent cards from `f19.f1.f24`.
    var actionCards: [DecodedActionCard] = []
    var pendingActionCard: DecodedActionCard? = nil
    var followUpSuggestions: DecodedFollowUpSuggestions? = nil
    var documentArtifacts: [DecodedDocumentArtifact] = []
    var webSources: [DecodedWebSource] = []
    var unhandledMessageTreeFields: [UnhandledMessageTreeField] = []
}

public struct PromptAttachment: Equatable, Sendable {
    public let fileURL: URL
    public let mimeType: String
    public let displayName: String
    public let byteCount: Int
    public let isTemporary: Bool

    public init(fileURL: URL, mimeType: String, displayName: String, byteCount: Int, isTemporary: Bool) {
        self.fileURL = fileURL
        self.mimeType = mimeType
        self.displayName = displayName
        self.byteCount = byteCount
        self.isTemporary = isTemporary
    }
}

public struct UnhandledPromptBlock: Equatable, Sendable {
    public let type: String
    public let mimeType: String?
    public let hasData: Bool
    public let hasURI: Bool
    public let byteHint: Int?

    public init(type: String, mimeType: String? = nil, hasData: Bool = false, hasURI: Bool = false, byteHint: Int? = nil) {
        self.type = type
        self.mimeType = mimeType
        self.hasData = hasData
        self.hasURI = hasURI
        self.byteHint = byteHint
    }
}

/// Bytes copied from Gemini.app via the sanctioned AX `Copy image` action.
public struct ExportedGeneratedImage: Equatable, Sendable {
    public var data: Data
    public var mimeType: String
    public var cardIdentifier: String?
    public var widthPx: Int?
    public var heightPx: Int?
    public var elapsedMs: Int

    public init(
        data: Data,
        mimeType: String,
        cardIdentifier: String? = nil,
        widthPx: Int? = nil,
        heightPx: Int? = nil,
        elapsedMs: Int
    ) {
        self.data = data
        self.mimeType = mimeType
        self.cardIdentifier = cardIdentifier
        self.widthPx = widthPx
        self.heightPx = heightPx
        self.elapsedMs = elapsedMs
    }
}

struct SessionPreparationResult: Equatable {
    var availableModels: [String] = []
    var currentModel: String? = nil
}

protocol AgentDriver: AnyObject {
    var pollInterval: TimeInterval { get }
    var fastPollInterval: TimeInterval { get }
    func health() -> EnvironmentReport
    /// The model label currently shown in Gemini. Does not press Next Model.
    func currentModelName() -> String?
    /// Last live model list discovered from Gemini. Does not interact with UI.
    func availableModels() -> [String]
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String, attachments: [PromptAttachment]) throws -> String
    func observation(chatUUID: String) -> TurnObservation
    func waitForNextPoll(timeout: TimeInterval)
    func endObservation()
    /// Moves Gemini into working state (existing chat or New Chat + Task mode) and probes available models.
    func prepareSession(existingChatUUID: String, mountDir: String, model: String) -> SessionPreparationResult
    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult
    func stopConversation(chatUUID: String) -> Bool
    func renameConversation(chatUUID: String, title: String) -> Bool
    func renameFailure() -> String
    /// Drops per-conversation AX/baseline state once a session is closed.
    func releaseSession(chatUUID: String)
    /// Copies a generated image out of Gemini.app through the AX `Copy image` action.
    func exportGeneratedImage(
        chatUUID: String,
        image: DecodedGeneratedImage,
        excludedCardIdentifiers: Set<String>,
        shouldCancel: @escaping () -> Bool
    ) -> ExportedGeneratedImage?
    func exportGeneratedImage(
        chatUUID: String,
        image: DecodedGeneratedImage,
        excludedCardIdentifiers: Set<String>,
        address: DBImageAddress?,
        minConversationImageIndex: Int,
        shouldCancel: @escaping () -> Bool
    ) -> ExportedGeneratedImage?
    /// Live Gemini AX can materialize URL-only generated images. Mocks default to false.
    var supportsAXImageExport: Bool { get }
    /// DB address of one generated image. Mocks default to `nil`.
    func computeImageAddress(chatUUID: String, messagePK: Int64, imageSlotKey: String) -> DBImageAddress?
    /// Generated-image count across assistant rows. Mocks default to `0`.
    func conversationImageCount(chatUUID: String, upToInclusivePK: Int64?) -> Int?
    /// Latest assistant `Z_PK` recorded as this turn's baseline. Mocks default to `nil`.
    func turnBaselineAssistantPK(chatUUID: String) -> Int64?
    /// Last AX image-export selection diagnostics for `image_export` logs.
    func lastImageExportLogFields() -> String
}

extension AgentDriver {
    func submit(
        existingChatUUID: String,
        mountDir: String,
        model: String,
        prompt: String,
        attachments: [PromptAttachment]
    ) throws -> String {
        if !attachments.isEmpty {
            throw DriverError(message: "prompt attachments are not supported by this driver")
        }
        return try submit(
            existingChatUUID: existingChatUUID,
            mountDir: mountDir,
            model: model,
            prompt: prompt
        )
    }

    var fastPollInterval: TimeInterval { pollInterval }
    var supportsAXImageExport: Bool { false }
    func availableModels() -> [String] { [] }
    func waitForNextPoll(timeout: TimeInterval) {
        if timeout > 0 {
            Thread.sleep(forTimeInterval: timeout)
        }
    }
    func endObservation() {}
    func prepareSession(existingChatUUID: String, mountDir: String, model: String) -> SessionPreparationResult {
        _ = existingChatUUID
        _ = mountDir
        _ = model
        return SessionPreparationResult(availableModels: availableModels(), currentModel: currentModelName())
    }
    func releaseSession(chatUUID: String) {
        _ = chatUUID
    }
    func exportGeneratedImage(
        chatUUID: String,
        image: DecodedGeneratedImage,
        excludedCardIdentifiers: Set<String>,
        shouldCancel: @escaping () -> Bool
    ) -> ExportedGeneratedImage? {
        _ = chatUUID
        _ = image
        _ = excludedCardIdentifiers
        _ = shouldCancel
        return nil
    }
    func exportGeneratedImage(
        chatUUID: String,
        image: DecodedGeneratedImage,
        excludedCardIdentifiers: Set<String>,
        address: DBImageAddress?,
        minConversationImageIndex: Int,
        shouldCancel: @escaping () -> Bool
    ) -> ExportedGeneratedImage? {
        _ = address
        _ = minConversationImageIndex
        return exportGeneratedImage(
            chatUUID: chatUUID,
            image: image,
            excludedCardIdentifiers: excludedCardIdentifiers,
            shouldCancel: shouldCancel
        )
    }
    func computeImageAddress(chatUUID: String, messagePK: Int64, imageSlotKey: String) -> DBImageAddress? {
        _ = chatUUID
        _ = messagePK
        _ = imageSlotKey
        return nil
    }
    func conversationImageCount(chatUUID: String, upToInclusivePK: Int64?) -> Int? {
        _ = chatUUID
        _ = upToInclusivePK
        return 0
    }
    func turnBaselineAssistantPK(chatUUID: String) -> Int64? {
        _ = chatUUID
        return nil
    }
    func lastImageExportLogFields() -> String { "" }
    func resolveToolCard(allow: Bool) -> ToolCardResolveResult {
        resolveToolCard(chatUUID: nil, allow: allow, expected: nil)
    }
}

struct DriverError: Error, CustomStringConvertible {
    var message: String
    var description: String { message }
}

/// One AX operation at a time. Does not raise Gemini or launch it.
/// Codex-style model ids (`group/...`, `gpt...`) are not fed to Next Model:
/// they are provider ids, not labels in Gemini's picker.
/// When `cwd` has no authorized ancestor, the folder menu stays closed and the
/// first prompt still carries `[Working Directory: ...]`.
