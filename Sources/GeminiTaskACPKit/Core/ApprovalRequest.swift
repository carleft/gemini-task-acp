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
    /// Optional AXIdentifier for the allow button (e.g. `ToolConsentActionButton_0`).
    var allowButtonID: String? = nil
    /// Optional AXIdentifier for the deny button (e.g. `ToolConsentActionButton_1`).
    var denyButtonID: String? = nil
    /// Card body / command detail shown with the prompt. Empty for AX-parsed cards.
    var body: String = ""
    /// Optional Gemini warning prose on the card (DB `f13` warning field).
    var warningText: String? = nil
    /// DB `f13.f4.f1[].actionField` for the allow button when sourced from `toolConsentF13`.
    /// Keep paired with `actionSemantics` when constructing manually (`fromDBActionCard` syncs both).
    var allowActionField: UInt64? = nil
    /// DB-derived permission semantics. Never inferred from button/dialog text.
    /// Keep paired with `allowActionField` when constructing manually.
    var actionSemantics: ToolConsentActionSemantics = .inTaskTool

    var isHostLevelConsent: Bool { actionSemantics.isHostLevelConsent }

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

    /// Unwraps symmetric enclosing code-span backticks only (never independent prefix/suffix stripping).
    static func unwrapEnclosingCodeSpan(_ raw: String) -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return text }
        let leading = text.prefix(while: { $0 == "`" }).count
        let trailing = text.reversed().prefix(while: { $0 == "`" }).count
        guard leading > 0, leading == trailing, text.count > leading * 2 else { return text }
        let inner = String(text.dropFirst(leading).dropLast(trailing))
        let fence = String(repeating: "`", count: leading)
        if inner.contains(fence) { return text }
        return inner.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Synthesize an approval prompt entirely from a decrypted DB action or tool-consent card.
    static func fromDBActionCard(
        _ card: DecodedActionCard,
        pk: Int64,
        toolCalls: [DecodedToolCall]
    ) -> ApprovalRequest {
        let trimmedWarning = card.warningText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let warningText = (trimmedWarning?.isEmpty == false) ? trimmedWarning : nil

        if card.source == .toolConsentF13 {
            let trimmedTarget = card.targetPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let cardKey = card.cardID.trimmingCharacters(in: .whitespacesAndNewlines)
            let stable = cardKey.isEmpty
                ? "db-action-card:pk\(pk):\(card.title)"
                : "db-action-card:\(cardKey)"
            return ApprovalRequest(
                kind: "tool",
                title: card.title,
                target: trimmedTarget,
                identity: stable,
                stableIdentity: stable,
                allowLabel: card.allowLabel.isEmpty ? nil : card.allowLabel,
                denyLabel: card.denyLabel.isEmpty ? nil : card.denyLabel,
                allowButtonID: card.allowButtonIndex.map { "ToolConsentActionButton_\($0)" },
                denyButtonID: card.denyButtonIndex.map { "ToolConsentActionButton_\($0)" },
                body: card.body,
                warningText: warningText,
                allowActionField: card.allowActionField,
                actionSemantics: card.actionSemantics
            )
        }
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
        let trimmedDetail = unwrapEnclosingCodeSpan(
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
            body: body,
            warningText: warningText
        )
    }
}