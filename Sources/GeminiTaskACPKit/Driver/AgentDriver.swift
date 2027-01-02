import Foundation

enum DeleteConversationOutcome: Equatable {
    case deleted
    case resultUnknown
    case skipped
    case transientFailure(reason: String)
    case permanentFailure(reason: String)

    var isSuccess: Bool {
        switch self {
        case .deleted:
            return true
        case .resultUnknown, .skipped, .transientFailure, .permanentFailure:
            return false
        }
    }
}

enum ImageExportBaseline: Equatable {
    case unknown
    case verifiedEmpty
    case assistantPK(Int64)
}

protocol AgentDriver: AnyObject {
    var pollInterval: TimeInterval { get }
    var fastPollInterval: TimeInterval { get }
    func health() -> EnvironmentReport
    /// Lightweight, lock-free version lookup of the installed/running Gemini.app.
    /// Returns `nil` for mock/synthetic drivers unless explicitly configured.
    func geminiVersionInfo() -> GeminiAppVersionInfo?
    /// The model currently selected in Gemini (read-only AX / short cache; never presses Next Model).
    func currentModelName() -> String?
    /// Non-interactive DB lookup of the latest valid observed model for `chatUUID` (or globally if nil).
    /// When `allowFallback` is `false`, only the newest assistant row for `chatUUID` is inspected
    /// (returns `nil` instead of scanning older rows if the newest row has no valid observed model).
    func latestModelName(chatUUID: String?, allowFallback: Bool) -> String?
    /// Switchable model names discovered from Gemini.app's Task-mode model picker (cached/probed).
    func pickerModelNames(allowProbe: Bool) -> [String]
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String, attachments: [PromptAttachment]) throws -> String
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String, attachments: [PromptAttachment], shouldCancel: (() -> Bool)?) throws -> String
    func observation(chatUUID: String) -> TurnObservation
    func waitForNextPoll(timeout: TimeInterval)
    func endObservation()
    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult
    func resolveToolCard(
        chatUUID: String?,
        allow: Bool,
        expected: ApprovalRequest?,
        shouldCancel: (() -> Bool)?,
        lockTimeout: TimeInterval?
    ) -> ToolCardResolveResult
    func resolveToolCard(
        chatUUID: String?,
        allow: Bool,
        expected: ApprovalRequest?,
        shouldCancel: (() -> Bool)?,
        lockTimeout: TimeInterval?,
        allowBackupAlertDismiss: Bool
    ) -> ToolCardResolveResult
    /// Lightweight post-click AX probe (card state, real AX stop button, unexpected secondary dialog).
    func probePostClickState(chatUUID: String, expected: ApprovalRequest) -> PostClickAXProbe?
    /// Read-only post-click probe: never presses Cancel on unexpected secondary dialogs.
    func probePostClickStateReadOnly(chatUUID: String, expected: ApprovalRequest) -> PostClickAXProbe?
    func stopConversation(chatUUID: String) -> Bool
    /// Automatic failure handling must never navigate to a different conversation.
    func stopSelectedConversation(chatUUID: String) -> Bool
    /// Drops per-conversation AX/baseline state once a session is closed.
    func releaseSession(chatUUID: String)
    func chatBinding(_ id: String) throws -> ChatBinding
    /// Restores any sidebar/focus state deferred across a batch of `deleteConversationDetailed` calls.
    func finishDeleteBatch()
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
    /// Only drivers with independent proof of image provenance may opt in.
    var supportsAXImageExport: Bool { get }
    /// DB address of one generated image. Mocks default to `nil`.
    func computeImageAddress(chatUUID: String, messagePK: Int64, imageSlotKey: String) -> DBImageAddress?
    /// Generated-image count across assistant rows. An unavailable count is unknown.
    func conversationImageCount(chatUUID: String, upToInclusivePK: Int64?) -> Int?
    func imageExportBaseline(chatUUID: String) -> ImageExportBaseline
    /// Last AX image-export selection diagnostics for `image_export` logs.
    func lastImageExportLogFields() -> String
    /// Submit confirmation provenance from the most recent successful `submit`.
    func lastSubmitDiagnostics() -> SubmitDiagnostics?
    /// Metadata-only control-plane snapshot from the most recent submit failure path.
    func lastSubmitTimeoutSnapshot() -> SubmitTimeoutSnapshot?
    /// Stop confirmation evidence from the most recent `stopConversation` call.
    func lastStopEvidence() -> StopTurnEvidence?
    /// DB user/assistant cursors after the latest submit on `chatUUID` (for unsettled-turn clearance).
    func unsettledTurnBaseline(chatUUID: String) -> StopTurnBaseline?
    /// Pinned ChatInfo2 store identity for isolation metadata.
    func storeIdentity(forChatUUID: String) -> (UInt64, UInt64)?
    /// Read-only: DB shows the turn described by `marker` reached a confirmed terminal state.
    func confirmUnsettledTurnTerminal(chatUUID: String, marker: UnsettledTurnMarker) -> Bool
    /// Timeout-only read-only AX + DB snapshot for `no-user-row-timeout` diagnostics.
    func probeNoUserRowTimeoutState(chatUUID: String, shouldCancel: (() -> Bool)?) -> NoUserRowTimeoutSnapshot?
    /// Reports interactive Keychain access phases so the ACP client can tell the user why a turn is waiting.
    func setKeychainInteractionHandler(_ handler: ((KeychainInteractionPhase) -> Void)?)
}

extension AgentDriver {
    // Synthetic drivers have no foreground selection. The live driver checks AX under lock.
    func stopSelectedConversation(chatUUID: String) -> Bool {
        stopConversation(chatUUID: chatUUID)
    }

    func lastStopEvidence() -> StopTurnEvidence? {
        nil
    }

    func unsettledTurnBaseline(chatUUID: String) -> StopTurnBaseline? {
        _ = chatUUID
        return nil
    }

    func storeIdentity(forChatUUID chatUUID: String) -> (UInt64, UInt64)? {
        _ = chatUUID
        return nil
    }

    func confirmUnsettledTurnTerminal(chatUUID: String, marker: UnsettledTurnMarker) -> Bool {
        _ = chatUUID
        _ = marker
        return false
    }

    func geminiVersionInfo() -> GeminiAppVersionInfo? {
        nil
    }

    func latestModelName(chatUUID: String?, allowFallback: Bool) -> String? {
        _ = chatUUID
        _ = allowFallback
        return nil
    }

    func latestModelName(chatUUID: String?) -> String? {
        latestModelName(chatUUID: chatUUID, allowFallback: true)
    }

    func pickerModelNames(allowProbe: Bool) -> [String] {
        _ = allowProbe
        return []
    }

    func setKeychainInteractionHandler(_ handler: ((KeychainInteractionPhase) -> Void)?) {
        _ = handler
    }

    func submit(
        existingChatUUID: String,
        mountDir: String,
        model: String,
        prompt: String,
        attachments: [PromptAttachment]
    ) throws -> String {
        if !attachments.isEmpty {
            throw DriverError(message: "prompt attachments are not supported by this driver", stage: .imageAttachFailed)
        }
        return try submit(
            existingChatUUID: existingChatUUID,
            mountDir: mountDir,
            model: model,
            prompt: prompt
        )
    }

    func submit(
        existingChatUUID: String,
        mountDir: String,
        model: String,
        prompt: String,
        attachments: [PromptAttachment],
        shouldCancel: (() -> Bool)?
    ) throws -> String {
        _ = shouldCancel
        return try submit(
            existingChatUUID: existingChatUUID,
            mountDir: mountDir,
            model: model,
            prompt: prompt,
            attachments: attachments
        )
    }

    var fastPollInterval: TimeInterval { pollInterval }
    var supportsAXImageExport: Bool { false }
    func waitForNextPoll(timeout: TimeInterval) {
        if timeout > 0 {
            Thread.sleep(forTimeInterval: timeout)
        }
    }
    func endObservation() {}
    func releaseSession(chatUUID: String) {
        _ = chatUUID
    }
    func chatBinding(_ id: String) throws -> ChatBinding { throw BindingError.unavailable }
    func finishDeleteBatch() {}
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
        // Never discard the address by delegating to the unscoped overload.
        nil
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
        return nil
    }
    func imageExportBaseline(chatUUID: String) -> ImageExportBaseline {
        .unknown
    }
    func lastImageExportLogFields() -> String { "" }
    func lastSubmitDiagnostics() -> SubmitDiagnostics? { nil }
    func lastSubmitTimeoutSnapshot() -> SubmitTimeoutSnapshot? { nil }
    func probeNoUserRowTimeoutState(chatUUID: String, shouldCancel: (() -> Bool)?) -> NoUserRowTimeoutSnapshot? {
        _ = chatUUID
        _ = shouldCancel
        return nil
    }
    func probePostClickState(chatUUID: String, expected: ApprovalRequest) -> PostClickAXProbe? {
        _ = chatUUID
        _ = expected
        return nil
    }
    func probePostClickStateReadOnly(chatUUID: String, expected: ApprovalRequest) -> PostClickAXProbe? {
        _ = chatUUID
        _ = expected
        return nil
    }
    func resolveToolCard(allow: Bool) -> ToolCardResolveResult {
        resolveToolCard(chatUUID: nil, allow: allow, expected: nil)
    }
    func resolveToolCard(
        chatUUID: String?,
        allow: Bool,
        expected: ApprovalRequest?,
        shouldCancel: (() -> Bool)?,
        lockTimeout: TimeInterval?
    ) -> ToolCardResolveResult {
        _ = shouldCancel
        _ = lockTimeout
        return resolveToolCard(chatUUID: chatUUID, allow: allow, expected: expected)
    }
    func resolveToolCard(
        chatUUID: String?,
        allow: Bool,
        expected: ApprovalRequest?,
        shouldCancel: (() -> Bool)?,
        lockTimeout: TimeInterval?,
        allowBackupAlertDismiss: Bool
    ) -> ToolCardResolveResult {
        _ = allowBackupAlertDismiss
        return resolveToolCard(
            chatUUID: chatUUID,
            allow: allow,
            expected: expected,
            shouldCancel: shouldCancel,
            lockTimeout: lockTimeout
        )
    }
}

/// One AX operation at a time. Does not raise Gemini or launch it.
/// Codex-style model ids (`group/...`, `gpt...`) are not fed to Next Model:
/// they are provider ids, not labels in Gemini's picker.
/// When `cwd` has no authorized ancestor, the folder menu stays closed and the
/// first prompt still carries `[Working Directory: ...]`.
