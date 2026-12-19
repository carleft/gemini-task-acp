import Foundation

struct StoreLocation: Equatable {
    var alias: String?
    var aliasSource: String
    var path: String
}

enum AccountResolver {
    static func resolveStore(
        home: String = NSHomeDirectory(),
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
        directoryChildren: (String) -> [String] = { path in
            (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
        },
        readData: (String) -> Data? = { path in
            try? Data(contentsOf: URL(fileURLWithPath: path))
        }
    ) -> StoreLocation {
        if let override = RuntimeConfig.first(["GEMINI_TASK_ACP_CHAT_STORE", "GEMDEX_CHAT_STORE"], environment: environment) {
            let identity = alias(environment: environment, home: home, readData: readData)
            return StoreLocation(alias: identity.alias, aliasSource: identity.source, path: override.value)
        }

        let identity = alias(environment: environment, home: home, readData: readData)
        let root = (home as NSString).appendingPathComponent("Library/Caches/com.google.GeminiMacOS/Gemini")
        if let name = identity.alias, !name.isEmpty {
            let path = (root as NSString).appendingPathComponent(name + "/ChatInfo2.store")
            return StoreLocation(alias: name, aliasSource: identity.source, path: path)
        }

        let stores = directoryChildren(root).sorted().compactMap { child -> String? in
            let path = (root as NSString).appendingPathComponent(child + "/ChatInfo2.store")
            return fileExists(path) ? child : nil
        }
        let chosen = stores.contains("user1") ? "user1" : stores.first
        if let chosen {
            let path = (root as NSString).appendingPathComponent(chosen + "/ChatInfo2.store")
            let source = stores.count > 1 ? "fallback-preferred-user1" : "only-cache-directory"
            return StoreLocation(alias: chosen, aliasSource: source, path: path)
        }
        let fallback = (root as NSString).appendingPathComponent("user1/ChatInfo2.store")
        return StoreLocation(alias: "user1", aliasSource: "fallback-user1-missing", path: fallback)
    }

    private static func alias(
        environment: [String: String],
        home: String,
        readData: (String) -> Data?
    ) -> (alias: String?, source: String) {
        if let match = RuntimeConfig.first(
            ["GEMINI_TASK_ACP_USER_ALIAS", "GEMDEX_USER_ALIAS", "GEMINI_APP_RUN_USER_ALIAS"],
            environment: environment
        ) {
            return (match.value, match.key)
        }
        let configPath = RuntimeConfig.first(
            ["GEMINI_TASK_ACP_ACCOUNT_CONFIG", "GEMDEX_ACCOUNT_CONFIG"],
            environment: environment
        )?.value
            ?? (home as NSString).appendingPathComponent("Library/Application Support/com.google.GeminiMacOS/account_config")
        if let data = readData(configPath), let parsed = parseActiveUserAlias(data) {
            return (parsed, "account_config")
        }
        return (nil, "unresolved")
    }

    /// Parses field 4 (the active user alias) from Gemini's protobuf `account_config`.
    static func parseActiveUserAlias(_ data: Data) -> String? {
        let bytes = [UInt8](data)
        var offset = 0
        var activeAlias: String?
        while offset < bytes.count {
            guard let tag = readVarint(bytes, offset: &offset) else { return nil }
            let fieldNumber = tag >> 3
            let wireType = tag & 0x7
            guard fieldNumber > 0 else { return nil }
            switch wireType {
            case 0:
                guard readVarint(bytes, offset: &offset) != nil else { return nil }
            case 1:
                guard bytes.count - offset >= 8 else { return nil }
                offset += 8
            case 2:
                guard let len64 = readVarint(bytes, offset: &offset),
                      len64 <= UInt64(bytes.count - offset) else { return nil }
                let len = Int(len64)
                let start = offset
                offset += len
                if fieldNumber == 4 {
                    if len == 0 {
                        activeAlias = nil
                    } else {
                        guard let raw = String(bytes: bytes[start..<offset], encoding: .utf8) else { return nil }
                        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty,
                              trimmed == raw,
                              trimmed.unicodeScalars.allSatisfy({ $0.value >= 0x21 && $0.value <= 0x7E }) else {
                            return nil
                        }
                        activeAlias = trimmed
                    }
                }
            case 5:
                guard bytes.count - offset >= 4 else { return nil }
                offset += 4
            default:
                return nil
            }
        }
        return activeAlias
    }

    private static func readVarint(_ bytes: [UInt8], offset: inout Int) -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while offset < bytes.count {
            let byte = bytes[offset]
            offset += 1
            if shift == 63 && byte > 1 { return nil }
            result |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
            if shift > 63 { return nil }
        }
        return nil
    }
}
