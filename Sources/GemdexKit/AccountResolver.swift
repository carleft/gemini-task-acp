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
        if let override = environment["GEMDEX_CHAT_STORE"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            let identity = alias(environment: environment, home: home, readData: readData)
            return StoreLocation(alias: identity.alias, aliasSource: identity.source, path: override)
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
        if let raw = cleaned(environment["GEMDEX_USER_ALIAS"]) {
            return (raw, "GEMDEX_USER_ALIAS")
        }
        if let raw = cleaned(environment["GEMINI_APP_RUN_USER_ALIAS"]) {
            return (raw, "GEMINI_APP_RUN_USER_ALIAS")
        }
        let configPath = cleaned(environment["GEMDEX_ACCOUNT_CONFIG"])
            ?? (home as NSString).appendingPathComponent("Library/Application Support/com.google.GeminiMacOS/account_config")
        if let data = readData(configPath), let parsed = ProbeLogic.parseActiveUserAlias(data) {
            return (parsed, "account_config")
        }
        return (nil, "unresolved")
    }

    private static func cleaned(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
