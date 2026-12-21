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
