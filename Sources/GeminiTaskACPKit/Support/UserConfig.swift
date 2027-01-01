import Darwin
import Foundation

enum UserConfigKey: String, CaseIterable {
    case deleteOnClose = "delete-on-close"
    case autoWake = "auto-wake"

    var envKey: String {
        switch self {
        case .deleteOnClose:
            return "GEMINI_TASK_ACP_DELETE_ON_CLOSE"
        case .autoWake:
            return "GEMINI_TASK_ACP_AUTO_WAKE"
        }
    }

    var defaultValue: String {
        switch self {
        case .deleteOnClose:
            return "off"
        case .autoWake:
            return "true"
        }
    }

    var allowedValuesDescription: String {
        switch self {
        case .deleteOnClose:
            return "off | delegated | all"
        case .autoWake:
            return "true | false"
        }
    }
}

enum UserConfigSource: String, Equatable {
    case env
    case config
    case defaultValue = "default"
}

enum UserConfigError: Error, Equatable, CustomStringConvertible {
    case corrupt(String)
    case ioFailed(String)
    case invalidValue(String)
    case fileTooLarge(Int)

    var description: String {
        switch self {
        case .corrupt(let detail), .ioFailed(let detail), .invalidValue(let detail):
            return detail
        case .fileTooLarge(let limit):
            return "config would exceed \(limit) byte limit"
        }
    }
}

struct UserConfigResolution: Equatable {
    var source: UserConfigSource
    /// Non-empty trimmed input when env/config supplied a value; nil when the built-in default applies.
    var rawValue: String?
    var isValid: Bool
    var invalidReason: String?
    var effectiveValue: String
}

/// Persistent user configuration stored at `<stateDir>/config.json` (mode 0600).
/// Precedence is always: environment variable > config.json > built-in default.
struct UserConfig: Equatable {
    static let fileName = "config.json"
    static let maxFileBytes = 64 * 1024
    static let empty = UserConfig(values: [:])

    var values: [String: String]

    init(values: [String: String] = [:]) {
        self.values = values
    }

    func rawValue(for key: UserConfigKey) -> String? {
        RuntimeConfig.cleaned(values[key.rawValue])
    }

    /// Returns `nil` in hermetic environments that provide neither `HOME` nor `GEMINI_TASK_ACP_STATE_DIR`
    /// so unit tests never accidentally read the real user's `~/.config/gemini-task-acp/config.json`.
    static func configURL(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL? {
        let hasStateDir = RuntimeConfig.cleaned(environment["GEMINI_TASK_ACP_STATE_DIR"]) != nil
        let hasHome = RuntimeConfig.cleaned(environment["HOME"]) != nil
        guard hasStateDir || hasHome else {
            return nil
        }
        return RuntimeConfig.stateDirectory(environment: environment)
            .appendingPathComponent(fileName)
    }

    static func load(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        onCorrupt: ((String) -> Void)? = { StderrLog.write($0) }
    ) -> UserConfig {
        guard let url = configURL(environment: environment) else {
            return .empty
        }
        do {
            return try loadStrict(from: url)
        } catch let error as UserConfigError {
            onCorrupt?("config.json ignored (\(error.description)); falling back to defaults")
            return .empty
        } catch {
            onCorrupt?("config.json ignored (\(error)); falling back to defaults")
            return .empty
        }
    }

    static func loadStrict(from url: URL) throws -> UserConfig {
        try read(from: AT_FDCWD, name: url.path, path: url.path)
    }

    private static func read(from directory: Int32, name: String, path: String) throws -> UserConfig {
        let fd = openat(directory, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT {
                return .empty
            }
            if errno == ELOOP {
                throw UserConfigError.corrupt("refusing to read symlink \(path)")
            }
            throw UserConfigError.corrupt("cannot open \(path) (errno=\(errno))")
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw UserConfigError.corrupt("cannot stat \(path) (errno=\(errno))")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw UserConfigError.corrupt("not a regular file: \(path)")
        }
        guard st.st_size >= 0, st.st_size <= Int64(maxFileBytes) else {
            throw UserConfigError.corrupt("file too large: \(path)")
        }
        if st.st_size == 0 {
            return .empty
        }

        var data = Data(count: Int(st.st_size))
        let total = data.count
        var offset = 0
        while offset < total {
            let remaining = total - offset
            let readCount = data.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return pread(fd, base.advanced(by: offset), remaining, off_t(offset))
            }
            if readCount < 0 {
                if errno == EINTR { continue }
                throw UserConfigError.corrupt("read failed for \(path) (errno=\(errno))")
            }
            if readCount == 0 { break }
            offset += readCount
        }
        if offset < total {
            data.removeSubrange(offset..<total)
        }

        return try parse(data, path: path)
    }

    static func parse(_ data: Data, path: String = fileName) throws -> UserConfig {
        let jsonObject: Any
        do {
            jsonObject = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw UserConfigError.corrupt("invalid JSON in \(path)")
        }
        guard let dictionary = jsonObject as? [String: Any] else {
            throw UserConfigError.corrupt("expected a JSON object in \(path)")
        }
        var parsed: [String: String] = [:]
        for (rawKey, rawValue) in dictionary {
            if let str = rawValue as? String {
                parsed[rawKey] = str
            } else if let number = rawValue as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
                parsed[rawKey] = number.boolValue ? "true" : "false"
            } else {
                throw UserConfigError.corrupt("non-string value for key '\(rawKey)' in \(path)")
            }
        }
        return UserConfig(values: parsed)
    }

    static func save(_ config: UserConfig, to url: URL) throws {
        try withLockedDirectory(for: url) { dirfd in
            try writeConfig(config, to: url, directory: dirfd)
        }
    }

    static func update(_ key: UserConfigKey, value: String?, at url: URL) throws {
        try withLockedDirectory(for: url) { dirfd in
            var config = try read(from: dirfd, name: url.lastPathComponent, path: url.path)
            if value == nil && config.values[key.rawValue] == nil { return }
            config.values[key.rawValue] = value
            try writeConfig(config, to: url, directory: dirfd)
        }
    }

    // Lock the stable directory inode. Each atomic rename replaces the config file inode.
    private static func withLockedDirectory(for url: URL, body: (Int32) throws -> Void) throws {
        let directory = url.deletingLastPathComponent().path
        guard let dirfd = BridgeLogStore.openSecureDirectoryFD(directory, enforceLeafMode0700: false) else {
            throw UserConfigError.ioFailed("cannot open directory \(directory)")
        }
        defer { close(dirfd) }
        var st = stat()
        guard fstat(dirfd, &st) == 0, st.st_uid == geteuid() else {
            throw UserConfigError.ioFailed("state directory must be owned by the current user")
        }
        while flock(dirfd, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            throw UserConfigError.ioFailed("cannot lock directory \(directory) (errno=\(errno))")
        }
        guard fchmod(dirfd, 0o700) == 0 else {
            throw UserConfigError.ioFailed("cannot secure directory \(directory) (errno=\(errno))")
        }
        try body(dirfd)
    }

    private static func writeConfig(_ config: UserConfig, to url: URL, directory dirfd: Int32) throws {
        var payload = try JSONSerialization.data(
            withJSONObject: config.values,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        payload.append(0x0A)
        guard payload.count <= maxFileBytes else {
            throw UserConfigError.fileTooLarge(maxFileBytes)
        }

        let tempName = ".\(url.lastPathComponent).tmp.\(getpid()).\(UUID().uuidString)"
        let fd = openat(
            dirfd,
            tempName,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            mode_t(0o600)
        )
        guard fd >= 0 else {
            throw UserConfigError.ioFailed("cannot create temp file in \(url.deletingLastPathComponent().path) (errno=\(errno))")
        }
        var renamed = false
        defer {
            close(fd)
            if !renamed {
                _ = unlinkat(dirfd, tempName, 0)
            }
        }
        guard fchmod(fd, 0o600) == 0 else {
            throw UserConfigError.ioFailed("cannot set permissions on temp file (errno=\(errno))")
        }

        let wrote = payload.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < payload.count {
                let written = write(fd, base.advanced(by: offset), payload.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        guard wrote else {
            throw UserConfigError.ioFailed("failed writing config temp file (errno=\(errno))")
        }
        guard fsync(fd) == 0 else {
            throw UserConfigError.ioFailed("failed syncing config temp file (errno=\(errno))")
        }
        guard renameat(dirfd, tempName, dirfd, url.lastPathComponent) == 0 else {
            throw UserConfigError.ioFailed("failed renaming config temp file (errno=\(errno))")
        }
        renamed = true
    }

    static func parseBool(_ raw: String) -> Bool? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "true", "yes", "on":
            return true
        case "0", "false", "no", "off":
            return false
        default:
            return nil
        }
    }

    static func validate(key: UserConfigKey, rawValue: String) -> Result<String, UserConfigError> {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        switch key {
        case .deleteOnClose:
            let folded = trimmed.lowercased()
            guard folded == "off" || folded == "delegated" || folded == "all" else {
                return .failure(.invalidValue("expected one of: \(key.allowedValuesDescription)"))
            }
            return .success(folded)
        case .autoWake:
            guard let bool = parseBool(trimmed) else {
                return .failure(.invalidValue("expected one of: \(key.allowedValuesDescription)"))
            }
            return .success(bool ? "true" : "false")
        }
    }

    static func resolve(
        key: UserConfigKey,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        config: UserConfig? = nil
    ) -> (value: String, source: UserConfigSource) {
        let detail = resolveDetail(key: key, environment: environment, config: config)
        if let raw = detail.rawValue, detail.source != .defaultValue {
            return (raw, detail.source)
        }
        return (detail.effectiveValue, detail.source)
    }

    static func resolveDetail(
        key: UserConfigKey,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        config: UserConfig? = nil
    ) -> UserConfigResolution {
        let source: UserConfigSource
        let rawOptional: String?
        if let envValue = RuntimeConfig.cleaned(environment[key.envKey]) {
            source = .env
            rawOptional = envValue
        } else {
            let loaded = config ?? UserConfig.load(environment: environment)
            if let cfgValue = loaded.rawValue(for: key) {
                source = .config
                rawOptional = cfgValue
            } else {
                return UserConfigResolution(
                    source: .defaultValue,
                    rawValue: nil,
                    isValid: true,
                    invalidReason: nil,
                    effectiveValue: key.defaultValue
                )
            }
        }
        guard let raw = rawOptional else {
            return UserConfigResolution(
                source: .defaultValue,
                rawValue: nil,
                isValid: true,
                invalidReason: nil,
                effectiveValue: key.defaultValue
            )
        }
        switch key {
        case .autoWake:
            if let bool = parseBool(raw) {
                let canonical = bool ? "true" : "false"
                return UserConfigResolution(
                    source: source,
                    rawValue: raw,
                    isValid: true,
                    invalidReason: nil,
                    effectiveValue: canonical
                )
            }
            return UserConfigResolution(
                source: source,
                rawValue: raw,
                isValid: false,
                invalidReason: "expected one of: \(key.allowedValuesDescription)",
                effectiveValue: "true"
            )
        case .deleteOnClose:
            switch raw.lowercased() {
            case "off", "delegated", "all":
                return UserConfigResolution(
                    source: source,
                    rawValue: raw,
                    isValid: true,
                    invalidReason: nil,
                    effectiveValue: raw.lowercased()
                )
            default:
                return UserConfigResolution(
                    source: source,
                    rawValue: raw,
                    isValid: false,
                    invalidReason: "expected one of: \(key.allowedValuesDescription)",
                    effectiveValue: key.defaultValue
                )
            }
        }
    }
}
