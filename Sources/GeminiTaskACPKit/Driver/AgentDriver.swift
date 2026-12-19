import Foundation

struct TurnObservation: Equatable {
    var thoughtText: String = ""
    var markdown: String
    var hasCopyResponse: Bool = false
    var stopVisible: Bool
    var byteSize: Int
    var approval: ApprovalRequest? = nil
    var waitingForInput: Bool = false
    /// The sample is still the assistant reply from before this prompt. Never `end_turn`.
    var blocksFinish: Bool = false
    var error: String?
    /// True when `markdown` came from the decrypted chat store rather than AX.
    var replyFromDB: Bool = false
    /// Metadata-only DB sample summary. Never includes reply text.
    var dbDiagnostic: String? = nil
    /// Completion signal decoded from the chat-store protobuf. `.unknown` for AX-only turns.
    var dbCompletion: DBCompletionSignal = .unknown
    /// True when observation used the lightweight AX control-plane scan (reply may still come from DB).
    var lightweightAX: Bool = false
    /// Thought summary lines currently observed. Empty for AX-only samples that only carry `thoughtText`.
    var thoughts: [String] = []
    /// Numeric delivery-status oneof: `1` pending, `2` delivered, `3` failed. `nil` when unknown or AX.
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
    /// Count of thought `f21` blocks from the decrypted chat row. `0` for AX-only samples.
    var thoughtField21Count: Int = 0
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
    func observation(chatUUID: String) -> TurnObservation
    func waitForNextPoll(timeout: TimeInterval)
    func endObservation()
    /// Moves Gemini into working state (existing chat or New Chat + Task mode) and probes available models.
    func prepareSession(existingChatUUID: String, mountDir: String, model: String) -> SessionPreparationResult
    func resolveToolCard(allow: Bool) -> Bool
    func setPromptEnvelopeMatcher(_ matcher: @escaping (String) -> Bool)
    func stopConversation(chatUUID: String) -> Bool
    func renameConversation(chatUUID: String, title: String) -> Bool
    func renameFailure() -> String
    /// Drops per-conversation AX/baseline state once a session is closed.
    func releaseSession(chatUUID: String)
}

extension AgentDriver {
    var fastPollInterval: TimeInterval { pollInterval }
    func availableModels() -> [String] { [] }
    func waitForNextPoll(timeout: TimeInterval) {
        if timeout > 0 {
            Thread.sleep(forTimeInterval: timeout)
        }
    }
    func endObservation() {}
    func setPromptEnvelopeMatcher(_ matcher: @escaping (String) -> Bool) {}
    func prepareSession(existingChatUUID: String, mountDir: String, model: String) -> SessionPreparationResult {
        _ = existingChatUUID
        _ = mountDir
        _ = model
        return SessionPreparationResult(availableModels: availableModels(), currentModel: currentModelName())
    }
    func releaseSession(chatUUID: String) {
        _ = chatUUID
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
