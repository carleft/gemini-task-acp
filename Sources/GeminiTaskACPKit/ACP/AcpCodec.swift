import Foundation

enum AcpCodec {
    /// Agents that only speak v1 answer a higher request with 1.
    /// A non-positive request still gets v1, the only version this agent implements.
    static func negotiatedVersion(_ requested: Int) -> Int {
        let capped = min(requested, 1)
        return capped < 1 ? 1 : capped
    }

    static func intValue(_ value: Any?) -> Int? {
        if let number = value as? Int { return number }
        if let number = value as? NSNumber { return number.intValue }
        if let text = value as? String, let number = Int(text) { return number }
        return nil
    }

    static func initializeResult(requestedVersion: Int) -> [String: Any] {
        [
            "protocolVersion": negotiatedVersion(requestedVersion),
            "agentInfo": [
                "name": Product.name,
                "title": Product.title,
                "version": Product.version,
            ],
            "agentCapabilities": [
                "loadSession": false,
                "promptCapabilities": [
                    "image": false,
                    "audio": false,
                    "embeddedContext": true,
                ],
                "sessionCapabilities": [
                    "resume": [:] as [String: Any],
                    "title": [:] as [String: Any],
                ],
            ],
            "authMethods": [] as [Any],
        ]
    }

    static func promptText(_ value: Any?) -> String {
        let blocks: [Any]
        if let array = value as? [Any] {
            blocks = array
        } else if let array = value as? NSArray {
            blocks = Array(array)
        } else {
            return ""
        }
        var parts: [String] = []
        for block in blocks {
            guard let object = block as? [String: Any] else { continue }
            let type = object["type"] as? String ?? ""
            switch type {
            case "text":
                append(object["text"] as? String, to: &parts)
            case "resource":
                guard let resource = object["resource"] as? [String: Any] else { continue }
                if let text = resource["text"] as? String, !text.isEmpty {
                    parts.append(text)
                } else {
                    append(resource["uri"] as? String, to: &parts)
                }
            case "resource_link":
                let name = (object["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let uri = (object["uri"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let line = [name, uri].filter { !$0.isEmpty }.joined(separator: " ")
                if !line.isEmpty { parts.append(line) }
            default:
                append(object["text"] as? String, to: &parts)
            }
        }
        return parts.joined(separator: "\n\n")
    }

    /// `true` allows once, `false` rejects once, `nil` means cancelled, unrecognized, or timed out.
    static func permissionDecision(_ message: [String: Any]?) -> Bool? {
        guard let message, message["error"] == nil else { return nil }
        guard let result = message["result"] as? [String: Any] else { return nil }
        if let text = result["outcome"] as? String {
            return allowToken(text)
        }
        guard let outcome = result["outcome"] as? [String: Any] else { return nil }
        let kind = (outcome["outcome"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if kind == "cancelled" { return nil }
        let option = (outcome["optionId"] as? String) ?? (outcome["kind"] as? String) ?? ""
        if option.isEmpty { return nil }
        return allowToken(option)
    }

    static func allowToken(_ raw: String) -> Bool? {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "-", with: "_")
        if token.contains("reject") || token.contains("deny") { return false }
        if token.contains("allow") { return true }
        return nil
    }

    private static func append(_ text: String?, to parts: inout [String]) {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return }
        parts.append(text)
    }
}
