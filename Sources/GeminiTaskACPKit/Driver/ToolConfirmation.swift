import Foundation

struct ApprovalRequest: Equatable {
    /// `execute` for a command card, `folder` for a directory card.
    var kind: String
    var title: String
    var target: String
    /// Stable while the same card is on screen. A second card (a new path or a follow-up prompt) differs.
    var identity: String

    var acpKind: String {
        switch kind {
        case "folder":
            return "read"
        case "file":
            return "edit"
        default:
            return "execute"
        }
    }

    var rawInput: [String: String] {
        switch kind {
        case "folder", "file":
            return ["path": target]
        default:
            return ["command": target]
        }
    }
}

/// One permission prompt per visible card, and a short grace after the click
/// so a vanished `stop_button` cannot close the turn before Gemini resumes.
struct PermissionGate {
    private var asked: String?
    private var resumeUntil: TimeInterval = -1
    private var baselineBytes = 0
    private var baselineAnswer = ""

    mutating func claim(_ request: ApprovalRequest) -> Bool {
        if asked == request.identity { return false }
        asked = request.identity
        return true
    }

    mutating func resolved(now: TimeInterval, byteSize: Int, answer: String, grace: TimeInterval = 8) {
        resumeUntil = now + grace
        baselineBytes = byteSize
        baselineAnswer = answer
    }

    mutating func cardHidden() {
        asked = nil
    }

    /// An open card always blocks `end_turn`. After a click, keep blocking until
    /// `stop_button` returns, the answer or `ZBYTESIZE` changes, or the grace elapses.
    mutating func blocksFinish(
        cardVisible: Bool,
        stopVisible: Bool,
        answer: String,
        byteSize: Int,
        now: TimeInterval
    ) -> Bool {
        if cardVisible { return true }
        guard resumeUntil >= 0 else { return false }
        let resumed = stopVisible || byteSize != baselineBytes || answer != baselineAnswer
        if resumed || now >= resumeUntil {
            resumeUntil = -1
            return false
        }
        return true
    }
}

enum ToolConfirmation {
    static func commandName(_ text: String) -> String? {
        GeminiUICatalog.commandName(text)
    }

    static func parseApproval(_ text: String) -> ApprovalRequest? {
        GeminiUICatalog.parse(text)
    }

    static func isAllow(id: String, title: String, description: String) -> Bool {
        GeminiUICatalog.isAllow(id: id, title: title, description: description)
    }

    static func isDeny(id: String, title: String, description: String) -> Bool {
        GeminiUICatalog.isDeny(id: id, title: title, description: description)
    }

    static func isFolderPrompt(_ text: String) -> Bool {
        GeminiUICatalog.isFolderPrompt(text)
    }

    static func folderTarget(_ text: String) -> String? {
        GeminiUICatalog.folderTarget(text)
    }

    static func absolutePaths(_ text: String) -> [String] {
        GeminiUICatalog.absolutePaths(text)
    }
}
