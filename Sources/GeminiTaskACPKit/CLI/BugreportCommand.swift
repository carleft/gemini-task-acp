import Darwin
import Foundation

struct BugreportOptions: Equatable {
    var outPath: String? = nil
    var turnsCount: Int = 5
    var checkDecrypt: Bool = false
    var outputDirectory: Bool = false
    var json: Bool = false
    var help: Bool = false
}

struct BugreportParseError: Error, Equatable, CustomStringConvertible {
    var description: String
    init(_ description: String) {
        self.description = description
    }
}

struct BugreportSummary: Equatable {
    var outputPath: String
    var format: String // "zip" | "dir"
    var included: [String]
    var excluded: [String]
    var checkDecryptIncluded: Bool
    var checkDecryptOk: Bool? = nil
}

enum BugreportCommand {
    static let maxTurns = 30
    static let maxSingleLogReadBytes = 512 * 1024
    static let truncatedLineNotice = "[truncated: trailing log line exceeded 512 KiB]\n"

    static let excludedItems: [String] = [
        "traces/",
        "last-trace.jsonl",
        "sessions.json",
        "media/",
        "artifacts/",
        "tmp-input/",
        "model-picker-cache.json",
        "Keychain secrets",
        "chat plaintext and titles",
    ]

    static func helpText(locale: AppLocale = L10n.current) -> String {
        L10n.bugreportHelpText(productName: Product.name, locale: locale)
    }

    static func parseArguments(
        _ arguments: [String],
        locale: AppLocale = L10n.current
    ) -> Result<BugreportOptions, BugreportParseError> {
        var options = BugreportOptions()
        var index = 0
        while index < arguments.count {
            let arg = arguments[index]
            if arg == "--help" || arg == "-h" {
                options.help = true
                return .success(options)
            } else if arg == "--check-decrypt" {
                options.checkDecrypt = true
            } else if arg == "--dir" {
                options.outputDirectory = true
            } else if arg == "--json" {
                options.json = true
            } else if arg == "--out" {
                guard index + 1 < arguments.count,
                      !arguments[index + 1].hasPrefix("-"),
                      let cleaned = RuntimeConfig.cleaned(arguments[index + 1]) else {
                    return .failure(BugreportParseError(L10n.bugreportErrorOutPath(locale: locale)))
                }
                options.outPath = cleaned
                index += 1
            } else if arg.hasPrefix("--out=") {
                let raw = String(arg.dropFirst("--out=".count))
                guard let cleaned = RuntimeConfig.cleaned(raw) else {
                    return .failure(BugreportParseError(L10n.bugreportErrorOutPath(locale: locale)))
                }
                options.outPath = cleaned
            } else if arg == "--turns" {
                guard index + 1 < arguments.count, let value = Int(arguments[index + 1]) else {
                    return .failure(BugreportParseError(L10n.bugreportErrorTurnsRange(max: maxTurns, locale: locale)))
                }
                guard value >= 0 && value <= maxTurns else {
                    return .failure(BugreportParseError(L10n.bugreportErrorTurnsRange(max: maxTurns, locale: locale)))
                }
                options.turnsCount = value
                index += 1
            } else if arg.hasPrefix("--turns=") {
                let raw = String(arg.dropFirst("--turns=".count))
                guard let value = Int(raw), value >= 0 && value <= maxTurns else {
                    return .failure(BugreportParseError(L10n.bugreportErrorTurnsRange(max: maxTurns, locale: locale)))
                }
                options.turnsCount = value
            } else {
                return .failure(BugreportParseError(L10n.bugreportErrorUnknownArg(arg, locale: locale)))
            }
            index += 1
        }
        return .success(options)
    }

    static func run(_ arguments: [String]) -> Int32 {
        let locale = L10n.current
        let sessions = SessionStore()
        let driver = LiveGeminiAXDriver(sessions: sessions)
        let chatStore = PersistentChatStore()
        return run(
            arguments,
            healthProvider: { driver.health() },
            decryptCheckProvider: { driver.checkDecrypt() },
            sessionCleanupProvider: {
                GCChatsCommand.inspectReclaimable(sessions: sessions, chatExists: { chatUUID in
                    guard let exists = try chatStore.withReader({ reader in
                        try reader.chatExists(chatUUID: chatUUID)
                    }) else {
                        throw DriverError(message: "cannot open ChatInfo2.store read-only")
                    }
                    return exists
                })
            },
            environment: ProcessInfo.processInfo.environment,
            homeDirectory: NSHomeDirectory(),
            locale: locale,
            writeStdout: { FileHandle.standardOutput.write($0) }
        )
    }

    static func run(
        _ arguments: [String],
        healthProvider: @escaping () -> EnvironmentReport,
        decryptCheckProvider: @escaping () -> DecryptCheckReport,
        sessionCleanupProvider: (() -> SessionCleanupReport)? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = NSHomeDirectory(),
        now: Date = Date(),
        locale: AppLocale = L10n.current,
        writeStdout: @escaping (Data) -> Void
    ) -> Int32 {
        let options: BugreportOptions
        switch parseArguments(arguments, locale: locale) {
        case .failure(let error):
            StderrLog.write(error.description, prefixed: false)
            return 2
        case .success(let parsed):
            options = parsed
        }
        if options.help {
            writeStdout(Data((helpText(locale: locale) + "\n").utf8))
            return 0
        }
        return execute(
            options: options,
            healthProvider: healthProvider,
            decryptCheckProvider: decryptCheckProvider,
            sessionCleanupProvider: sessionCleanupProvider,
            environment: environment,
            homeDirectory: homeDirectory,
            now: now,
            locale: locale,
            writeStdout: writeStdout
        )
    }

    static func execute(
        options: BugreportOptions,
        healthProvider: () -> EnvironmentReport,
        decryptCheckProvider: () -> DecryptCheckReport,
        sessionCleanupProvider: (() -> SessionCleanupReport)? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = NSHomeDirectory(),
        now: Date = Date(),
        locale: AppLocale = L10n.current,
        writeStdout: (Data) -> Void
    ) -> Int32 {
        var report = healthProvider()
        if options.checkDecrypt {
            report.decryptCheck = decryptCheckProvider()
        }
        if let sessionCleanupProvider {
            report.sessionCleanup = sessionCleanupProvider()
        }

        let extraAliases = [report.alias, report.decryptCheck?.alias].compactMap { RuntimeConfig.cleaned($0) }

        let bundleName = "gemini-task-acp-bugreport-\(utcStamp(now))"
        let resolvedOutput = resolveOutputTarget(
            explicitOut: options.outPath,
            bundleName: bundleName,
            outputDirectory: options.outputDirectory,
            environment: environment
        )

        let stagingRoot = BridgeLogStore.normalizedPath(
            FileManager.default.temporaryDirectory
                .appendingPathComponent("gemini-task-acp-stage-\(getpid())-\(UUID().uuidString)")
                .path
        )
        let stagingDir = (stagingRoot as NSString).appendingPathComponent(bundleName)
        defer { try? FileManager.default.removeItem(atPath: stagingRoot) }

        guard let stageRootFD = BridgeLogStore.openSecureDirectoryFD(stagingRoot, enforceLeafMode0700: true) else {
            StderrLog.write("bugreport failed to create staging root")
            return 1
        }
        defer { close(stageRootFD) }

        guard let stageFD = BridgeLogStore.openSecureDirectoryFD(stagingDir, enforceLeafMode0700: true) else {
            StderrLog.write("bugreport failed to create staging directory")
            return 1
        }
        defer { close(stageFD) }

        var included: [String] = []
        var stagedFiles: [(relativePath: String, data: Data)] = []

        // 1. doctor.json (redacted metadata only)
        let rawDoctor = report.jsonObject(
            checkDecryptFailed: options.checkDecrypt && report.decryptCheck?.ok == false
        )
        let redactedDoctor = PathRedactor.redactJSON(
            rawDoctor,
            homeDirectory: homeDirectory,
            extraAliases: extraAliases
        )
        guard let doctorData = encodeJSON(redactedDoctor),
              writeNewRegularFile(dirFD: stageFD, name: "doctor.json", data: doctorData) else {
            StderrLog.write("bugreport failed to write doctor.json")
            return 1
        }
        included.append("doctor.json")
        stagedFiles.append(("doctor.json", doctorData))

        // 2. bridge.log (metadata only, redacted)
        if let bridgePath = BridgeLogStore.resolvedPath(environment: environment),
           let bridgeText = readRedactedLogFile(
            at: bridgePath,
            homeDirectory: homeDirectory,
            extraAliases: extraAliases
           ) {
            let data = Data(bridgeText.utf8)
            if writeNewRegularFile(dirFD: stageFD, name: "bridge.log", data: data) {
                included.append("bridge.log")
                stagedFiles.append(("bridge.log", data))
            }
        }

        // 3. last-turn.log and recent N turns/*.log (metadata only, redacted, strict O_NOFOLLOW)
        let turnLog = TurnLog(environment: environment)
        if let lastTurnText = readRedactedLogFile(
            at: turnLog.path,
            homeDirectory: homeDirectory,
            extraAliases: extraAliases
        ) {
            let data = Data(lastTurnText.utf8)
            if writeNewRegularFile(dirFD: stageFD, name: "last-turn.log", data: data) {
                included.append("last-turn.log")
                stagedFiles.append(("last-turn.log", data))
            }
        }

        var stagedTurns: [(name: String, data: Data)] = []
        if options.turnsCount > 0 {
            let recentTurns = collectRecentTurnLogs(
                logDir: turnLog.logDir,
                limit: options.turnsCount,
                homeDirectory: homeDirectory,
                extraAliases: extraAliases
            )
            if !recentTurns.isEmpty {
                let stageTurnsDir = (stagingDir as NSString).appendingPathComponent("turns")
                if let turnsStageFD = BridgeLogStore.openSecureDirectoryFD(stageTurnsDir, enforceLeafMode0700: true) {
                    defer { close(turnsStageFD) }
                    for item in recentTurns {
                        let data = Data(item.text.utf8)
                        if writeNewRegularFile(dirFD: turnsStageFD, name: item.name, data: data) {
                            included.append("turns/\(item.name)")
                            stagedTurns.append((item.name, data))
                        }
                    }
                }
            }
        }

        // 4. manifest.json (written last so `included` is complete)
        included.insert("manifest.json", at: 0)
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        iso.timeZone = TimeZone(secondsFromGMT: 0)

        let manifest: [String: Any] = [
            "schemaVersion": 1,
            "createdAt": iso.string(from: now),
            "cliVersion": Product.cliVersionLine,
            "osVersion": CodeSignatureProbe.osVersionString(),
            "arch": CodeSignatureProbe.cpuArchitecture(),
            "checkDecryptIncluded": options.checkDecrypt,
            "checkDecryptOk": options.checkDecrypt ? ((report.decryptCheck?.ok ?? false) as Any) : NSNull(),
            "safeEnvironment": PathRedactor.safeEnvironmentSnapshot(
                environment: environment,
                homeDirectory: homeDirectory,
                extraAllowedKeys: ClientAdapterRegistry.safeDiagnosticEnvironmentKeys,
                extraAliases: extraAliases
            ),
            "included": included,
            "excluded": excludedItems,
            "redactions": [
                "homeDirectory": "~",
                "usersPath": "/Users/<USER>",
                "storeAlias": "<ALIAS>",
                "connectedFolders": "<AUTHORIZED_DIR_N>",
                "signingAuthority": "<REDACTED>",
                "teamIdentifier": "<TEAM_ID>",
            ],
        ]
        guard let manifestData = encodeJSON(manifest),
              writeNewRegularFile(dirFD: stageFD, name: "manifest.json", data: manifestData) else {
            StderrLog.write("bugreport failed to write manifest.json")
            return 1
        }
        stagedFiles.insert(("manifest.json", manifestData), at: 0)

        // 5. Materialize output (.zip or directory) safely without world-readable windows or symlink TOCTOU.
        let finalPath: String
        if options.outputDirectory {
            guard materializeDirectory(
                files: stagedFiles,
                turns: stagedTurns,
                targetPath: resolvedOutput.path,
                enforceParent0700: resolvedOutput.enforceParentMode0700
            ) else {
                StderrLog.write("bugreport failed to write output directory")
                return 1
            }
            finalPath = resolvedOutput.path
        } else {
            guard materializeZip(
                stagingRoot: stagingRoot,
                stagingDir: stagingDir,
                targetZipPath: resolvedOutput.path,
                enforceParent0700: resolvedOutput.enforceParentMode0700
            ) else {
                StderrLog.write("bugreport failed to create zip archive")
                return 1
            }
            finalPath = resolvedOutput.path
        }

        let summary = BugreportSummary(
            outputPath: finalPath,
            format: options.outputDirectory ? "dir" : "zip",
            included: included,
            excluded: excludedItems,
            checkDecryptIncluded: options.checkDecrypt,
            checkDecryptOk: options.checkDecrypt ? (report.decryptCheck?.ok ?? false) : nil
        )

        if options.json {
            let payload: [String: Any] = [
                "ok": true,
                "outputPath": summary.outputPath,
                "format": summary.format,
                "included": summary.included,
                "excluded": summary.excluded,
                "checkDecryptIncluded": summary.checkDecryptIncluded,
                "checkDecryptOk": summary.checkDecryptOk ?? NSNull(),
            ]
            guard let data = encodeJSON(payload) else {
                StderrLog.write("bugreport failed to encode summary")
                return 1
            }
            writeStdout(data)
            return 0
        }

        let rendered = L10n.bugreportSummaryText(
            productName: Product.name,
            outputPath: summary.outputPath,
            format: summary.format,
            included: summary.included,
            excluded: summary.excluded,
            checkDecryptIncluded: summary.checkDecryptIncluded,
            locale: locale
        )
        writeStdout(Data((rendered + "\n").utf8))
        return 0
    }

    private static func resolveOutputTarget(
        explicitOut: String?,
        bundleName: String,
        outputDirectory: Bool,
        environment: [String: String]
    ) -> (path: String, enforceParentMode0700: Bool) {
        if let explicitOut {
            let normalized = BridgeLogStore.normalizedPath(explicitOut)
            var st = stat()
            if lstat(normalized, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR {
                let leaf = outputDirectory ? bundleName : "\(bundleName).zip"
                return ((normalized as NSString).appendingPathComponent(leaf), false)
            }
            if !outputDirectory, !normalized.lowercased().hasSuffix(".zip") {
                return (normalized + ".zip", false)
            }
            return (normalized, false)
        }
        let stateDir = BridgeLogStore.normalizedPath(RuntimeConfig.stateDirectory(environment: environment).path)
        let bugreportsDir = (stateDir as NSString).appendingPathComponent("bugreports")
        let leaf = outputDirectory ? bundleName : "\(bundleName).zip"
        return ((bugreportsDir as NSString).appendingPathComponent(leaf), false)
    }

    private static func utcStamp(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? TimeZone(identifier: "GMT")!
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(
            format: "%04d%02d%02d-%02d%02d%02dZ",
            c.year ?? 0, c.month ?? 0, c.day ?? 0,
            c.hour ?? 0, c.minute ?? 0, c.second ?? 0
        )
    }

    private static func encodeJSON(_ value: Any) -> Data? {
        guard JSONSerialization.isValidJSONObject(value),
              var data = try? JSONSerialization.data(
                withJSONObject: value,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
              ) else {
            return nil
        }
        data.append(0x0A)
        return data
    }

    private static func writeNewRegularFile(dirFD: Int32, name: String, data: Data) -> Bool {
        let fd = openat(dirFD, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        var closed = false
        defer {
            if !closed { close(fd) }
        }
        guard fchmod(fd, 0o600) == 0,
              BridgeLogStore.writeAll(fd: fd, data: data),
              fsync(fd) == 0 else {
            _ = unlinkat(dirFD, name, 0)
            return false
        }
        close(fd)
        closed = true
        return true
    }

    private static func readRedactedLogFile(
        at rawPath: String,
        homeDirectory: String,
        extraAliases: [String]
    ) -> String? {
        let path = BridgeLogStore.normalizedPath(rawPath)
        let dir = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        guard !dir.isEmpty, !name.isEmpty,
              let dirFD = BridgeLogStore.openSecureDirectoryFD(dir, enforceLeafMode0700: false, createMissing: false) else {
            return nil
        }
        defer { close(dirFD) }
        return readRedactedRegularFile(
            dirFD: dirFD,
            name: name,
            homeDirectory: homeDirectory,
            extraAliases: extraAliases
        )
    }

    private static func readRedactedRegularFile(
        dirFD: Int32,
        name: String,
        homeDirectory: String,
        extraAliases: [String]
    ) -> String? {
        let fd = openat(dirFD, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == geteuid(),
              st.st_nlink == 1 else { return nil }
        let fileSize = Int(st.st_size)
        if fileSize <= 0 { return "" }

        let readSize = min(fileSize, maxSingleLogReadBytes)
        let offset = off_t(fileSize - readSize)
        if offset > 0 {
            guard lseek(fd, offset, SEEK_SET) == offset else { return nil }
        }

        var buffer = Data(count: readSize)
        var total = 0
        let ok = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            while total < readSize {
                let n = Darwin.read(fd, base.advanced(by: total), readSize - total)
                if n > 0 {
                    total += n
                } else if n == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        guard ok else { return nil }
        var slice = buffer.prefix(total)
        if offset > 0 {
            // Require a newline before the trailing byte so we never emit a mid-line fragment
            // (which could split a UTF-8 sequence or slice through a path prefix like `/Users/`).
            guard let nl = slice.firstIndex(of: 0x0A),
                  slice.index(after: nl) < slice.endIndex else {
                return truncatedLineNotice
            }
            slice = slice[slice.index(after: nl)...]
        }
        let text = String(decoding: slice, as: UTF8.self)
        return PathRedactor.redactText(
            text,
            homeDirectory: homeDirectory,
            extraAliases: extraAliases
        )
    }

    private static func collectRecentTurnLogs(
        logDir: String,
        limit: Int,
        homeDirectory: String,
        extraAliases: [String]
    ) -> [(name: String, text: String)] {
        guard limit > 0, !logDir.isEmpty,
              let parentFD = BridgeLogStore.openSecureDirectoryFD(logDir, enforceLeafMode0700: false, createMissing: false) else {
            return []
        }
        defer { close(parentFD) }

        let turnsFD = openat(parentFD, "turns", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard turnsFD >= 0 else { return [] }
        let scanFD = fcntl(turnsFD, F_DUPFD_CLOEXEC, 0)
        guard scanFD >= 0 else {
            close(turnsFD)
            return []
        }
        guard let dir = fdopendir(scanFD) else {
            close(scanFD)
            close(turnsFD)
            return []
        }
        defer {
            closedir(dir)
            close(turnsFD)
        }

        var names: [String] = []
        while let entry = readdir(dir) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { cstr in
                    String(cString: cstr)
                }
            }
            guard TurnLog.isManagedArchiveName(name) else { continue }
            var st = stat()
            if fstatat(turnsFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0,
               (st.st_mode & S_IFMT) == S_IFREG,
               st.st_uid == geteuid(),
               st.st_nlink == 1 {
                names.append(name)
            }
        }
        names.sort()
        let selected = Array(names.suffix(limit))
        var output: [(name: String, text: String)] = []
        output.reserveCapacity(selected.count)
        for name in selected {
            if let text = readRedactedRegularFile(
                dirFD: turnsFD,
                name: name,
                homeDirectory: homeDirectory,
                extraAliases: extraAliases
            ) {
                output.append((name: name, text: text))
            }
        }
        return output
    }

    /// Creates the zip inside the `0o700` staging root with `--norsrc` (no xattrs / `__MACOSX/`),
    /// then copies bytes into `parentFD` with `O_CREAT | O_EXCL | O_NOFOLLOW` + `fchmod(0o600)` + `renameat`.
    private static func materializeZip(
        stagingRoot: String,
        stagingDir: String,
        targetZipPath: String,
        enforceParent0700: Bool
    ) -> Bool {
        let parent = (targetZipPath as NSString).deletingLastPathComponent
        let baseName = (targetZipPath as NSString).lastPathComponent
        guard !parent.isEmpty, !baseName.isEmpty,
              let parentFD = BridgeLogStore.openSecureDirectoryFD(parent, enforceLeafMode0700: enforceParent0700) else {
            return false
        }
        defer { close(parentFD) }

        var existing = stat()
        let existingStat = fstatat(parentFD, baseName, &existing, AT_SYMLINK_NOFOLLOW)
        if existingStat == 0 || errno != ENOENT {
            return false
        }

        let stagedZipPath = (stagingRoot as NSString).appendingPathComponent("archive.zip")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = ["-c", "-k", "--norsrc", "--keepParent", stagingDir, stagedZipPath]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            return false
        }
        guard proc.terminationStatus == 0 else { return false }

        let srcFD = open(stagedZipPath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard srcFD >= 0 else { return false }
        defer { close(srcFD) }
        var srcStat = stat()
        guard fstat(srcFD, &srcStat) == 0, (srcStat.st_mode & S_IFMT) == S_IFREG else { return false }

        let tempName = ".\(baseName).tmp.\(getpid()).\(UUID().uuidString)"
        let dstFD = openat(parentFD, tempName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard dstFD >= 0 else { return false }
        var dstClosed = false
        defer {
            if !dstClosed { close(dstFD) }
        }
        guard fchmod(dstFD, 0o600) == 0 else {
            _ = unlinkat(parentFD, tempName, 0)
            return false
        }

        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = Darwin.read(srcFD, &buffer, buffer.count)
            if n > 0 {
                let chunk = Data(buffer.prefix(n))
                guard BridgeLogStore.writeAll(fd: dstFD, data: chunk) else {
                    _ = unlinkat(parentFD, tempName, 0)
                    return false
                }
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                _ = unlinkat(parentFD, tempName, 0)
                return false
            }
        }
        guard fsync(dstFD) == 0 else {
            _ = unlinkat(parentFD, tempName, 0)
            return false
        }
        close(dstFD)
        dstClosed = true

        guard SecureFileSupport.publishExclusive(dirFD: parentFD, tempName: tempName, targetName: baseName) else {
            _ = unlinkat(parentFD, tempName, 0)
            return false
        }
        return true
    }

    /// Creates the destination directory exclusively via `mkdirat` + `openat(..., O_NOFOLLOW)`
    /// and writes all files directly via `openat(..., O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)`.
    /// Eliminates string-path TOCTOU and cleans up on error.
    private static func materializeDirectory(
        files: [(relativePath: String, data: Data)],
        turns: [(name: String, data: Data)],
        targetPath: String,
        enforceParent0700: Bool
    ) -> Bool {
        let parent = (targetPath as NSString).deletingLastPathComponent
        let baseName = (targetPath as NSString).lastPathComponent
        guard !parent.isEmpty, !baseName.isEmpty,
              let parentFD = BridgeLogStore.openSecureDirectoryFD(parent, enforceLeafMode0700: enforceParent0700) else {
            return false
        }
        defer { close(parentFD) }

        // Atomically create a brand-new directory; fails with EEXIST if anything exists (file, dir, symlink).
        guard mkdirat(parentFD, baseName, 0o700) == 0 else {
            return false
        }
        let targetFD = openat(parentFD, baseName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard targetFD >= 0 else {
            _ = unlinkat(parentFD, baseName, AT_REMOVEDIR)
            return false
        }
        var succeeded = false
        var writtenTopFiles: [String] = []
        var writtenTurnFiles: [String] = []
        var createdTurnsDir = false
        defer {
            if !succeeded {
                if createdTurnsDir {
                    let cleanupTurnsFD = openat(targetFD, "turns", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    if cleanupTurnsFD >= 0 {
                        for name in writtenTurnFiles {
                            _ = unlinkat(cleanupTurnsFD, name, 0)
                        }
                        close(cleanupTurnsFD)
                    }
                    _ = unlinkat(targetFD, "turns", AT_REMOVEDIR)
                }
                for name in writtenTopFiles {
                    _ = unlinkat(targetFD, name, 0)
                }
                close(targetFD)
                _ = unlinkat(parentFD, baseName, AT_REMOVEDIR)
            } else {
                close(targetFD)
            }
        }

        guard fchmod(targetFD, 0o700) == 0 else { return false }

        for file in files {
            guard writeNewRegularFile(dirFD: targetFD, name: file.relativePath, data: file.data) else {
                return false
            }
            writtenTopFiles.append(file.relativePath)
        }

        if !turns.isEmpty {
            guard mkdirat(targetFD, "turns", 0o700) == 0 else { return false }
            createdTurnsDir = true
            let turnsFD = openat(targetFD, "turns", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard turnsFD >= 0 else { return false }
            defer { close(turnsFD) }
            guard fchmod(turnsFD, 0o700) == 0 else { return false }
            for turn in turns {
                guard writeNewRegularFile(dirFD: turnsFD, name: turn.name, data: turn.data) else {
                    return false
                }
                writtenTurnFiles.append(turn.name)
            }
        }

        succeeded = true
        return true
    }
}
