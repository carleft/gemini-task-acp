import AppKit
import ApplicationServices
import Foundation

/// Per-process AXUIElement reference cache owned by `LiveGeminiAXDriver`.
struct GeminiAXCache {
    var pid: pid_t = 0
    var application: AXUIElement?
    var window: AXUIElement?
    var contentContainer: AXUIElement?
    var sidebarContainer: AXUIElement?
    var messageScrollArea: AXUIElement?
    var verticalScrollBar: AXUIElement?
    var composer: AXUIElement?
    var composerContainer: AXUIElement?
    var stopButton: AXUIElement?
    var modelButton: AXUIElement?
    var cachedModelName: String?
    var cachedModelAt: TimeInterval = 0
    var cachedPickerModels: [String] = []
    var cachedPickerAppVersion = ""
    var cachedPickerAccountAlias: String?
    var cachedPickerSource: ModelPickerSource?
    var cachedPickerProbedAt: CFAbsoluteTime = 0
    var cachedPickerAdoptedAt: CFAbsoluteTime = 0
    var cachedPickerStale = false
    var pickerProbeBackoffUntil: CFAbsoluteTime = 0
    var selectedChatUUID = ""
    /// Stable last confirmed chat UUID for the current Gemini.app PID.
    /// Preserved across `clearWindowRefs()` so a transient window invalidation
    /// cannot erase prior chat identity before a new-task transition.
    var lastKnownSelectedChatUUID = ""
    var selectedSidebarButton: AXUIElement?
    var warnedHidden = false
    var lastObserveLogAt: TimeInterval = 0

    mutating func setSelectedChat(_ chatUUID: String, button: AXUIElement? = nil) {
        selectedChatUUID = chatUUID
        selectedSidebarButton = button
        if !chatUUID.isEmpty {
            lastKnownSelectedChatUUID = chatUUID
        }
    }

    mutating func clearSelectedChat(clearLastKnown: Bool = false) {
        selectedChatUUID = ""
        selectedSidebarButton = nil
        if clearLastKnown {
            lastKnownSelectedChatUUID = ""
        }
    }

    mutating func clearWindowRefs() {
        window = nil
        contentContainer = nil
        sidebarContainer = nil
        messageScrollArea = nil
        verticalScrollBar = nil
        composer = nil
        composerContainer = nil
        stopButton = nil
        modelButton = nil
        selectedChatUUID = ""
        selectedSidebarButton = nil
    }

    mutating func clearConversationRefs() {
        messageScrollArea = nil
        verticalScrollBar = nil
        composer = nil
        composerContainer = nil
        stopButton = nil
        modelButton = nil
        cachedModelName = nil
        warnedHidden = false
    }
}

/// Active Gemini.app process, AX application root, and verified main window.
struct GeminiAppContext {
    var app: NSRunningApplication
    var application: AXUIElement
    var window: AXUIElement
}

/// Pre-send snapshot of `ChatInfo2.store` used to bind a newly created chat or safely
/// reuse an existing chat baseline.
struct GeminiStoreSnapshot {
    var maxRowID: Int64
    var recentIDs: Set<String>
    var latestUUID: String?
    var latestCount: Int
    var latestAssistantMeta: AssistantMessageMeta?
    var latestAssistantMetaValid: Bool
    var latestUserMeta: MessageMeta? = nil
    var latestUserMetaValid: Bool = true
    var maxMessagePK: Int64 = 0
    var emptyChatUUIDs: Set<String> = []
    var zeroMessageChatUUIDs: Set<String> = []
    var storePath: String? = nil

    var database: ChatDatabase? = nil

    var bindingSnapshot: NewChatStoreSnapshot {
        NewChatStoreSnapshot(
            maxChatRowID: maxRowID,
            allChatUUIDs: recentIDs,
            maxMessagePK: maxMessagePK,
            emptyChatUUIDs: emptyChatUUIDs,
            zeroMessageChatUUIDs: zeroMessageChatUUIDs
        )
    }
}
