import Foundation

enum RemyGoalStatus: Equatable {
    case unspecified
    case done
    case blocked
    case failed
    case running
    case unknown(UInt64)

    init(raw: UInt64) {
        switch raw {
        case 0: self = .unspecified
        case 1: self = .done
        case 2: self = .blocked
        case 3: self = .failed
        case 4: self = .running
        default: self = .unknown(raw)
        }
    }

    var rawValue: UInt64 {
        switch self {
        case .unspecified: return 0
        case .done: return 1
        case .blocked: return 2
        case .failed: return 3
        case .running: return 4
        case .unknown(let raw): return raw
        }
    }

    var label: String {
        switch self {
        case .unspecified: return "unspecified"
        case .done: return "done"
        case .blocked: return "blocked"
        case .failed: return "failed"
        case .running: return "running"
        case .unknown(let raw): return "unknown(\(raw))"
        }
    }
}

/// Metadata-only DB observation labels surfaced to ACP isolation wiring (never includes body text).
enum TurnDBDiagnostics {
    static let storeIdentityMismatch = "store-identity-mismatch"
    static let ambiguousUserRow = "ambiguous-user-row"
}

/// Pinned `ChatInfo2.store` identity for a single turn read batch (P0.6§3 / R4).
struct TurnStoreReadPin: Equatable {
    var generation: UInt64?
    var device: UInt64 = 0
    var inode: UInt64 = 0

    func accepts(actualGeneration: UInt64, device: UInt64, inode: UInt64) -> Bool {
        if let generation, generation != actualGeneration { return false }
        if self.device != 0 || self.inode != 0 {
            guard self.device == device, self.inode == inode else { return false }
        }
        return true
    }
}

enum DBCompletionSignal: String, Equatable {
    case unknown
    case streaming
    case complete
    case stopped

    var label: String { rawValue }
}

/// Content-independent turn execution result evidence derived from decrypted DB rows.
enum TurnResultEvidence: Equatable, Sendable {
    case none
    case retrying
    case failed
    case unknown

    var label: String {
        switch self {
        case .none: return "none"
        case .retrying: return "retrying"
        case .failed: return "failed"
        case .unknown: return "unknown"
        }
    }
}

enum KeychainInteractionPhase: Equatable {
    case waitingForUser
    case authorized
    case denied
}

enum TurnObservationOrigin: String {
    case none
    case assistant
    case heldAfterAssistant
}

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
    var origin: TurnObservationOrigin = .none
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
    /// Source row PK that originated `pendingActionCard` / `approval`, kept distinct from
    /// `latestRowPK` when an incomplete trailing row inherits an older card (P1-4).
    var approvalSourceRowPK: Int64? = nil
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
    var controlPlaneTruncated: Bool = false
    /// Content-independent execution result evidence (`none`, `retrying`, `failed`, `unknown`).
    var resultEvidence: TurnResultEvidence = .none
    /// True when `f19.f1.f21` explicitly reports an errored/missing generated image (`has_error == true`).
    /// Pending generation (`is_pending == true`) does not set this flag.
    var missingGeneratedImage: Bool = false

    /// True only when this sample comes from a fresh decrypted assistant DB row
    /// rather than a held snapshot, transient error, or hard failure.
    var isFreshAssistantObservation: Bool {
        origin == .assistant
            && error == nil
            && dbDiagnostic != "transient-error"
            && dbDiagnostic != "transient-timeout"
            && dbDiagnostic != "hard-failure"
    }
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

/// Result of one AX stop attempt for the current turn (for logs and P0.6§6 isolation).
enum StopConversationOutcome: String, Equatable, Sendable {
    case confirmedTerminal
    case skippedAlreadyTerminal
    case skippedNoEligibleUserRow
    case skippedNotSelected
    case skippedNoStopButton
    case skippedNewTurnStarted
    case axPressedUnconfirmed
    case axPressFailed
    case notAttempted
}

struct StopTurnEvidence: Equatable, Sendable {
    var outcome: StopConversationOutcome
    /// DB shows this turn reached a terminal assistant row (not merely AX success).
    var stopConfirmed: Bool
    var axPressed: Bool

    init(outcome: StopConversationOutcome, stopConfirmed: Bool, axPressed: Bool) {
        self.outcome = outcome
        self.stopConfirmed = stopConfirmed
        self.axPressed = axPressed
    }

    static let notAttempted = StopTurnEvidence(outcome: .notAttempted, stopConfirmed: false, axPressed: false)
}

enum SubmitFailureStage: String, Equatable, Sendable {
    case axLockFailed
    case dbBaselineArmFailed
    case dbSnapshotFailed
    case newChatTransitionFailed
    case sidebarChatNotFound
    case sidebarFocusFailed
    case selectionDrifted
    case modelSwitchFailed
    case imageAttachFailed
    case composerNotFound
    case composerWriteFailed
    case sendButtonUnavailable
    case sendClickFailed
}

struct DriverError: Error, LocalizedRuntimeError, CustomStringConvertible {
    var message: String
    /// True when the send action was triggered and could not be confirmed, so upper layers must not auto-resend.
    var maybeSent: Bool = false
    /// True when the requested model is unavailable in Gemini's picker and retrying it would keep failing.
    var unavailableModel: Bool = false
    var kind: RuntimeErrorKind? = nil
    var stage: SubmitFailureStage? = nil
    var description: String { message }
    var errorKind: RuntimeErrorKind? { kind }
    var invariantMessage: String { message }
}
