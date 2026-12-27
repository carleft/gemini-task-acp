import Foundation

/// Options offered on `session/request_permission` — shared by request payload and response decoding.
enum PermissionOfferedOption: Equatable {
    case allowOnce
    case rejectOnce

    static let standardRequest: [PermissionOfferedOption] = [.allowOnce, .rejectOnce]

    var optionId: String {
        switch self {
        case .allowOnce: return "allow-once"
        case .rejectOnce: return "reject-once"
        }
    }

    var displayName: String {
        switch self {
        case .allowOnce: return "Allow once"
        case .rejectOnce: return "Reject once"
        }
    }

    var kind: String {
        switch self {
        case .allowOnce: return "allow_once"
        case .rejectOnce: return "reject_once"
        }
    }

    var allows: Bool {
        switch self {
        case .allowOnce: return true
        case .rejectOnce: return false
        }
    }

    static func acpPayload(for options: [PermissionOfferedOption] = standardRequest) -> [[String: Any]] {
        options.map { option in
            [
                "optionId": option.optionId,
                "name": option.displayName,
                "kind": option.kind,
            ]
        }
    }

    static func matching(optionId: String, in offered: [PermissionOfferedOption]) -> PermissionOfferedOption? {
        offered.first { $0.optionId == optionId }
    }

    static func matchingKind(_ kind: String, in offered: [PermissionOfferedOption]) -> PermissionOfferedOption? {
        let normalized = kind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return offered.first { $0.kind.lowercased() == normalized }
    }

    /// Legacy ACP clients may send `result.outcome` as a bare kind string (e.g. `"allow_once"`).
    static func matchingLegacyToken(_ raw: String, in offered: [PermissionOfferedOption]) -> PermissionOfferedOption? {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: "-", with: "_")
        for option in offered {
            let idToken = option.optionId.lowercased().replacingOccurrences(of: "-", with: "_")
            if token == idToken || token == option.kind.lowercased() {
                return option
            }
        }
        return nil
    }
}

struct PermissionDecision {
    /// `true` allow once, `false` reject once, `nil` cancelled or unrecognized.
    let choice: Bool?
    let matchedOptionId: String?
}