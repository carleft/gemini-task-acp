import Foundation

struct ApprovalRequest: Equatable {
    /// `execute` / `command` for a command card, `folder` for a directory card, `tool` otherwise.
    var kind: String
    var title: String
    var target: String
    /// Stable while the same card is on screen. A second card (a new path or a follow-up prompt) differs.
    var identity: String
    /// Optional DB-stable identity. When set, `PermissionGate` uses this instead of `identity`.
    var stableIdentity: String? = nil
    var allowLabel: String? = nil
    var denyLabel: String? = nil
    /// Card body / command detail shown with the prompt. Empty for AX-parsed cards.
    var body: String = ""

    var dedupKey: String {
        if let stableIdentity, !stableIdentity.isEmpty { return stableIdentity }
        return identity
    }

    var acpKind: String {
        switch kind {
        case "folder":
            return "read"
        case "file":
            return "edit"
        case "tool":
            return "other"
        case "command":
            return "execute"
        default:
            return "execute"
        }
    }

    var rawInput: [String: String] {
        switch kind {
        case "folder", "file":
            return ["path": target]
        case "tool":
            return target.isEmpty ? [:] : ["target": target]
        default:
            return ["command": target]
        }
    }

    /// Synthesize an approval prompt entirely from a decrypted DB action card.
    static func fromDBActionCard(
        _ card: DecodedActionCard,
        pk: Int64,
        toolCalls: [DecodedToolCall]
    ) -> ApprovalRequest {
        let lastPermission = toolCalls.reversed().compactMap { call -> String? in
            let name = call.permissionName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return name.isEmpty ? nil : name
        }.first
        let icon = card.iconName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let detailLabel = card.detailLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitFolder = card.actionKindCode == 5 || icon == "folder_open"
        let explicitCommand = card.actionKindCode == 2
            || icon == "shield_lock_rond100"
            || detailLabel == "命令"
            || detailLabel?.lowercased() == "command"
        let kind: String
        if explicitFolder {
            kind = "folder"
        } else if explicitCommand {
            kind = "command"
        } else if lastPermission == "connect_folders" {
            kind = "folder"
        } else {
            kind = "tool"
        }

        let trimmedPath = card.targetPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedDetail = Self.stripSurroundingBackticks(
            card.detailText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        )
        let target: String
        if !trimmedPath.isEmpty {
            target = trimmedPath
        } else if !trimmedDetail.isEmpty {
            target = trimmedDetail
        } else {
            target = ""
        }

        let title: String
        if kind == "folder", !trimmedPath.isEmpty {
            let base = (trimmedPath as NSString).lastPathComponent
            title = base.isEmpty ? card.title : "\(card.title): \(base)"
        } else {
            title = card.title
        }

        var body = card.body
        if let detail = card.detailText?.trimmingCharacters(in: .whitespacesAndNewlines),
           !detail.isEmpty,
           !body.contains(detail) {
            if body.isEmpty {
                body = detail
            } else {
                body += "\n" + detail
            }
        }

        let cardKey = card.cardID.trimmingCharacters(in: .whitespacesAndNewlines)
        let stable = cardKey.isEmpty
            ? "db-action-card:pk\(pk):\(card.title)"
            : "db-action-card:\(cardKey)"
        return ApprovalRequest(
            kind: kind,
            title: title,
            target: target,
            identity: stable,
            stableIdentity: stable,
            allowLabel: card.allowLabel.isEmpty ? nil : card.allowLabel,
            denyLabel: card.denyLabel.isEmpty ? nil : card.denyLabel,
            body: body
        )
    }

    private static func stripSurroundingBackticks(_ raw: String) -> String {
        var text = raw
        while text.hasPrefix("`") { text.removeFirst() }
        while text.hasSuffix("`") { text.removeLast() }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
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
        if asked == request.dedupKey { return false }
        asked = request.dedupKey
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
        GeminiUICatalog.commandName(GeminiUICatalog.stripUnicodeBidiFormatting(text))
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
