import Foundation

enum ConfigCommand {
    static func helpText(locale: AppLocale = L10n.current) -> String {
        L10n.configHelpText(productName: Product.name, locale: locale)
    }

    static func run(_ arguments: [String]) -> Int32 {
        run(
            arguments,
            environment: ProcessInfo.processInfo.environment,
            locale: L10n.current,
            writeStdout: { FileHandle.standardOutput.write($0) },
            writeStderr: { StderrLog.write($0, prefixed: false) }
        )
    }

    static func run(
        _ arguments: [String],
        environment: [String: String],
        locale: AppLocale = L10n.current,
        writeStdout: @escaping (Data) -> Void,
        writeStderr: @escaping (String) -> Void = { StderrLog.write($0, prefixed: false) }
    ) -> Int32 {
        if arguments.isEmpty {
            return runList(environment: environment, writeStdout: writeStdout)
        }
        if arguments[0] == "--help" || arguments[0] == "-h" {
            writeStdout(Data((helpText(locale: locale) + "\n").utf8))
            return 0
        }
        if arguments[0] == "--unset" {
            return runUnset(Array(arguments.dropFirst()), environment: environment, locale: locale, writeStderr: writeStderr)
        }
        if arguments.count == 1 {
            return runGet(arguments[0], environment: environment, locale: locale, writeStdout: writeStdout, writeStderr: writeStderr)
        }
        if arguments.count == 2 {
            return runSet(key: arguments[0], value: arguments[1], environment: environment, locale: locale, writeStderr: writeStderr)
        }
        writeStderr(L10n.configUnexpectedArgument(arguments[2], locale: locale))
        return 2
    }

    private static func runList(
        environment: [String: String],
        writeStdout: @escaping (Data) -> Void
    ) -> Int32 {
        let loaded = UserConfig.load(environment: environment)
        let entries = UserConfigKey.allCases.map { key -> (key: UserConfigKey, value: String, source: UserConfigSource) in
            let resolved = UserConfig.resolve(key: key, environment: environment, config: loaded)
            return (key, resolved.value, resolved.source)
        }
        let keyWidth = entries.map { $0.key.rawValue.count }.max() ?? 15
        let lines = entries.map { entry in
            let paddedKey = entry.key.rawValue.padding(toLength: keyWidth, withPad: " ", startingAt: 0)
            return "\(paddedKey)  \(entry.value)  (\(entry.source.rawValue))"
        }
        writeStdout(Data((lines.joined(separator: "\n") + "\n").utf8))
        return 0
    }

    private static func runGet(
        _ rawKey: String,
        environment: [String: String],
        locale: AppLocale,
        writeStdout: @escaping (Data) -> Void,
        writeStderr: @escaping (String) -> Void
    ) -> Int32 {
        guard let key = UserConfigKey(rawValue: rawKey) else {
            writeStderr(L10n.configUnknownKey(rawKey, locale: locale))
            return 2
        }
        let resolved = UserConfig.resolve(key: key, environment: environment)
        writeStdout(Data((resolved.value + "\n").utf8))
        return 0
    }

    private static func runSet(
        key rawKey: String,
        value rawValue: String,
        environment: [String: String],
        locale: AppLocale,
        writeStderr: @escaping (String) -> Void
    ) -> Int32 {
        guard let key = UserConfigKey(rawValue: rawKey) else {
            writeStderr(L10n.configUnknownKey(rawKey, locale: locale))
            return 2
        }
        let validated: String
        switch UserConfig.validate(key: key, rawValue: rawValue) {
        case .success(let canonical):
            validated = canonical
        case .failure(let reason):
            writeStderr(L10n.configInvalidValue(rawKey, reason: reason.description, locale: locale))
            return 2
        }
        guard let url = UserConfig.configURL(environment: environment) else {
            writeStderr("config path unavailable (neither GEMINI_TASK_ACP_STATE_DIR nor HOME is set)")
            return 1
        }
        var current: UserConfig
        do {
            current = try UserConfig.loadStrict(from: url)
        } catch {
            writeStderr(L10n.configCorruptFile(url.path, reason: String(describing: error), locale: locale))
            return 1
        }
        current.values[key.rawValue] = validated
        do {
            try UserConfig.save(current, to: url)
        } catch {
            writeStderr("failed to write \(url.path): \(error)")
            return 1
        }
        return 0
    }

    private static func runUnset(
        _ args: [String],
        environment: [String: String],
        locale: AppLocale,
        writeStderr: @escaping (String) -> Void
    ) -> Int32 {
        guard let rawKey = args.first else {
            writeStderr(L10n.configMissingKey(locale: locale))
            return 2
        }
        if args.count > 1 {
            writeStderr(L10n.configUnexpectedArgument(args[1], locale: locale))
            return 2
        }
        guard let key = UserConfigKey(rawValue: rawKey) else {
            writeStderr(L10n.configUnknownKey(rawKey, locale: locale))
            return 2
        }
        guard let url = UserConfig.configURL(environment: environment) else {
            writeStderr("config path unavailable (neither GEMINI_TASK_ACP_STATE_DIR nor HOME is set)")
            return 1
        }
        var current: UserConfig
        do {
            current = try UserConfig.loadStrict(from: url)
        } catch {
            writeStderr(L10n.configCorruptFile(url.path, reason: String(describing: error), locale: locale))
            return 1
        }
        guard current.values.removeValue(forKey: key.rawValue) != nil else {
            return 0
        }
        do {
            try UserConfig.save(current, to: url)
        } catch {
            writeStderr("failed to write \(url.path): \(error)")
            return 1
        }
        return 0
    }
}
