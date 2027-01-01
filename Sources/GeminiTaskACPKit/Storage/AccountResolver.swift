import Foundation

struct StoreLocation: Equatable {
    static let ambiguousSource = "ambiguous-multiple-stores"

    var alias: String?
    var aliasSource: String
    var path: String
    var candidateAliases: [String] = []

    var isAmbiguous: Bool { aliasSource == Self.ambiguousSource }
}

enum AccountAuthStatus: Equatable {
    case signedIn(alias: String, source: String)
    case signedOut
    case unknown
}

enum AccountResolver {
    static func accountConfigPath(
        home: String = NSHomeDirectory(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        RuntimeConfig.first(
            ["GEMINI_TASK_ACP_ACCOUNT_CONFIG"],
            environment: environment
        )?.value
            ?? (home as NSString).appendingPathComponent("Library/Application Support/com.google.GeminiMacOS/account_config")
    }

    /// Checks whether Gemini.app is signed in by reading `account_config` (or explicit alias env vars).
    /// Only a readable, non-empty, validly decoded protobuf without a non-empty field 4 alias is
    /// `.signedOut`. Missing, empty, unreadable, or malformed data stays `.unknown` so callers fall
    /// back to AX instead of misclassifying a signed-in user.
    static func authStatus(
        home: String = NSHomeDirectory(),
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
        readData: (String) -> Data? = { path in
            try? Data(contentsOf: URL(fileURLWithPath: path))
        }
    ) -> AccountAuthStatus {
        if let match = RuntimeConfig.first(["GEMINI_TASK_ACP_USER_ALIAS"], environment: environment) {
            return .signedIn(alias: match.value, source: match.key)
        }
        let configPath = accountConfigPath(home: home, environment: environment)
        guard fileExists(configPath) else {
            return .unknown
        }
        guard let data = readData(configPath) else {
            return .unknown
        }
        return parseAccountConfigStatus(data)
    }

    static func parseAccountConfigStatus(_ data: Data) -> AccountAuthStatus {
        if data.isEmpty {
            return .unknown
        }
        let base = data.startIndex
        var activeAlias: String?
        do {
            try ProtobufWireReader.parse(data) { fieldNumber, value in
                guard fieldNumber == 4, case .bytes(let range) = value else { return }
                guard !range.isEmpty else {
                    activeAlias = nil
                    return
                }
                let slice = data[(base + range.lowerBound)..<(base + range.upperBound)]
                guard let raw = String(data: slice, encoding: .utf8) else {
                    throw AliasParseError.invalid
                }
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    activeAlias = nil
                    return
                }
                guard trimmed == raw,
                      trimmed.unicodeScalars.allSatisfy({ $0.value >= 0x21 && $0.value <= 0x7E }) else {
                    throw AliasParseError.invalid
                }
                activeAlias = trimmed
            }
        } catch {
            return .unknown
        }
        if let activeAlias, !activeAlias.isEmpty {
            return .signedIn(alias: activeAlias, source: "account_config")
        }
        return .signedOut
    }

    static func resolveStore(
        home: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
        directoryChildren: (String) -> [String] = { path in
            (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
        },
        readData: (String) -> Data? = { path in
            try? Data(contentsOf: URL(fileURLWithPath: path))
        }
    ) -> StoreLocation {
        let resolvedHome = home ?? RuntimeConfig.cleaned(environment["HOME"]) ?? NSHomeDirectory()
        if let override = RuntimeConfig.first(["GEMINI_TASK_ACP_CHAT_STORE"], environment: environment) {
            let identity = alias(environment: environment, home: resolvedHome, readData: readData)
            return StoreLocation(alias: identity.alias, aliasSource: identity.source, path: override.value)
        }

        let identity = alias(environment: environment, home: resolvedHome, readData: readData)
        let root = (resolvedHome as NSString).appendingPathComponent("Library/Caches/com.google.GeminiMacOS/Gemini")
        if let name = identity.alias, !name.isEmpty {
            let path = (root as NSString).appendingPathComponent(name + "/ChatInfo2.store")
            return StoreLocation(alias: name, aliasSource: identity.source, path: path)
        }

        let stores = directoryChildren(root).sorted().compactMap { child -> String? in
            let path = (root as NSString).appendingPathComponent(child + "/ChatInfo2.store")
            return fileExists(path) ? child : nil
        }
        if stores.count == 1, let only = stores.first {
            let path = (root as NSString).appendingPathComponent(only + "/ChatInfo2.store")
            return StoreLocation(
                alias: only,
                aliasSource: "only-cache-directory",
                path: path,
                candidateAliases: stores
            )
        }
        if stores.count > 1 {
            return StoreLocation(
                alias: nil,
                aliasSource: StoreLocation.ambiguousSource,
                path: "",
                candidateAliases: stores
            )
        }
        let fallback = (root as NSString).appendingPathComponent("user1/ChatInfo2.store")
        return StoreLocation(alias: nil, aliasSource: "fallback-user1-missing", path: fallback, candidateAliases: [])
    }

    private static func alias(
        environment: [String: String],
        home: String,
        readData: (String) -> Data?
    ) -> (alias: String?, source: String) {
        if let match = RuntimeConfig.first(["GEMINI_TASK_ACP_USER_ALIAS"], environment: environment) {
            return (match.value, match.key)
        }
        let configPath = accountConfigPath(home: home, environment: environment)
        if let data = readData(configPath), let parsed = parseActiveUserAlias(data) {
            return (parsed, "account_config")
        }
        return (nil, "unresolved")
    }

    /// Parses field 4 (the active user alias) from Gemini's protobuf `account_config`.
    static func parseActiveUserAlias(_ data: Data) -> String? {
        if case .signedIn(let alias, _) = parseAccountConfigStatus(data) {
            return alias
        }
        return nil
    }

    private enum AliasParseError: Error {
        case invalid
    }
}
