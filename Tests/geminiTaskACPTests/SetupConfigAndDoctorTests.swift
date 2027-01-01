import Darwin
import Foundation

final class SetupConfigAndDoctorTests {
    func runAll() throws {
        try testUnitTestSandboxIsolationDefaults()
        try testUserConfigHermeticAndPermissions()
        try testUserConfigValidationAndCorruptHandling()
        try testUserConfigPrecedenceWiring()
        try testConfigCommandCLI()
        try testAuthorizeKeychainCommand()
        try testDoctorPureReportsKeychainAndHostAccessibility()
        testCLIHelpCommandExtraArgument()
    }

    private func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gemini-task-acp-\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func testUserConfigHermeticAndPermissions() throws {
        // Without HOME or GEMINI_TASK_ACP_STATE_DIR, configURL returns nil and load returns empty.
        XCTAssertNil(UserConfig.configURL(environment: [:]))
        XCTAssertEqual(UserConfig.load(environment: [:], onCorrupt: { _ in XCTFail("should not warn") }), .empty)

        let dir = try makeTempDir("user-config-perms")
        defer { try? FileManager.default.removeItem(at: dir) }
        let env = ["GEMINI_TASK_ACP_STATE_DIR": dir.path]
        guard let url = UserConfig.configURL(environment: env) else {
            XCTFail("expected config URL")
            return
        }
        XCTAssertEqual(url.lastPathComponent, UserConfig.fileName)

        let cfg = UserConfig(values: ["delete-on-close": "delegated", "auto-wake": "false"])
        try UserConfig.save(cfg, to: url)

        var st = stat()
        XCTAssertEqual(lstat(url.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)

        let link = dir.appendingPathComponent("state-link")
        let target = dir.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        XCTAssertEqual(chmod(target.path, 0o755), 0)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        for args in [["auto-wake", "false"], ["--unset", "auto-wake"]] {
            XCTAssertEqual(ConfigCommand.run(args, environment: ["GEMINI_TASK_ACP_STATE_DIR": link.path],
                                             writeStdout: { _ in }, writeStderr: { _ in }), 1)
            XCTAssertEqual(lstat(target.path, &st), 0)
            XCTAssertEqual(st.st_mode & 0o777, 0o755)
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("config.json").path))
        }
        let reloaded = try UserConfig.loadStrict(from: url)
        XCTAssertEqual(reloaded, cfg)
    }

    private func testUserConfigValidationAndCorruptHandling() throws {
        XCTAssertEqual(UserConfigKey.allCases.map(\.rawValue), ["delete-on-close", "auto-wake"])

        // delete-on-close
        XCTAssertEqual(try? UserConfig.validate(key: .deleteOnClose, rawValue: "DELEGATED").get(), "delegated")
        XCTAssertEqual(try? UserConfig.validate(key: .deleteOnClose, rawValue: "all").get(), "all")
        XCTAssertEqual(try? UserConfig.validate(key: .deleteOnClose, rawValue: "off").get(), "off")
        if case .success = UserConfig.validate(key: .deleteOnClose, rawValue: "maybe") {
            XCTFail("expected validation failure")
        }

        // auto-wake
        XCTAssertEqual(try? UserConfig.validate(key: .autoWake, rawValue: "1").get(), "true")
        XCTAssertEqual(try? UserConfig.validate(key: .autoWake, rawValue: "no").get(), "false")
        if case .success = UserConfig.validate(key: .autoWake, rawValue: "sometimes") {
            XCTFail("expected validation failure")
        }

        // Corrupt JSON: loadStrict throws, load warns and falls back.
        let dir = try makeTempDir("user-config-corrupt")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent(UserConfig.fileName)
        try "{not valid json".write(to: url, atomically: true, encoding: .utf8)

        var threw = false
        do {
            _ = try UserConfig.loadStrict(from: url)
        } catch is UserConfigError {
            threw = true
        }
        XCTAssertTrue(threw)

        var warned = false
        let loaded = UserConfig.load(environment: ["GEMINI_TASK_ACP_STATE_DIR": dir.path]) { _ in
            warned = true
        }
        XCTAssertTrue(warned)
        XCTAssertEqual(loaded, .empty)
    }

    private func testUserConfigPrecedenceWiring() throws {
        let dir = try makeTempDir("user-config-precedence")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cfgURL = dir.appendingPathComponent(UserConfig.fileName)
        try UserConfig.save(UserConfig(values: [
            "delete-on-close": "delegated",
            "auto-wake": "false",
            // Removed keys stored in config.json must be ignored by runtime lookups.
            "prompt-mode": "raw",
            "models": "Alpha,Beta",
            "trace-content": "true",
        ]), to: cfgURL)

        let cfgEnv = ["GEMINI_TASK_ACP_STATE_DIR": dir.path]
        XCTAssertEqual(RuntimeConfig.deleteOnClosePolicy(environment: cfgEnv), .delegated)
        XCTAssertFalse(RuntimeConfig.autoWakeDisplay(environment: cfgEnv))
        // Env-only internal settings ignore config.json.
        XCTAssertEqual(T3CodeClientAdapter.resolvePromptMode(environment: cfgEnv), .compact)
        XCTAssertNil(ModelCatalog.configuredModels(environment: cfgEnv))
        XCTAssertNil(TurnTrace.activationTrigger(logDir: dir.path, env: cfgEnv))

        // Env overrides config for the 2 public keys, and controls internal env-only settings.
        let overrideEnv = [
            "GEMINI_TASK_ACP_STATE_DIR": dir.path,
            "GEMINI_TASK_ACP_DELETE_ON_CLOSE": "all",
            "GEMINI_TASK_ACP_AUTO_WAKE": "1",
            "GEMINI_TASK_ACP_T3_PROMPT_MODE": "raw",
            "GEMINI_TASK_ACP_MODELS": "Gamma",
            "GEMINI_TASK_ACP_TRACE_CONTENT": "1",
        ]
        XCTAssertEqual(RuntimeConfig.deleteOnClosePolicy(environment: overrideEnv), .all)
        XCTAssertTrue(RuntimeConfig.autoWakeDisplay(environment: overrideEnv))
        XCTAssertFalse(RuntimeConfig.autoWakeDisplay(environment: [
            "GEMINI_TASK_ACP_STATE_DIR": dir.path,
            "GEMINI_TASK_ACP_AUTO_WAKE": "off",
        ]))
        XCTAssertEqual(T3CodeClientAdapter.resolvePromptMode(environment: overrideEnv), .raw)
        XCTAssertEqual(ModelCatalog.configuredModels(environment: overrideEnv), ["Gamma"])
        XCTAssertEqual(TurnTrace.activationTrigger(logDir: dir.path, env: overrideEnv), "env")

        // Defaults when neither env nor config is set.
        let emptyEnv = ["GEMINI_TASK_ACP_STATE_DIR": dir.appendingPathComponent("missing").path]
        XCTAssertEqual(RuntimeConfig.deleteOnClosePolicy(environment: emptyEnv), .off)
        XCTAssertTrue(RuntimeConfig.autoWakeDisplay(environment: emptyEnv))
    }

    private func testConfigCommandCLI() throws {
        let dir = try makeTempDir("config-cli")
        defer { try? FileManager.default.removeItem(at: dir) }
        let env = ["GEMINI_TASK_ACP_STATE_DIR": dir.path]

        var stdout = Data()
        var stderr: [String] = []

        // Help exits 0.
        for flag in ["--help", "-h"] {
            stdout = Data()
            XCTAssertEqual(
                ConfigCommand.run([flag], environment: env, locale: .en, writeStdout: { stdout.append($0) }, writeStderr: { stderr.append($0) }),
                0
            )
            let helpOut = String(data: stdout, encoding: .utf8) ?? ""
            XCTAssertTrue(helpOut.contains("config"))
            XCTAssertTrue(helpOut.contains("--unset"))
            XCTAssertTrue(helpOut.contains("delete-on-close"))
            XCTAssertTrue(helpOut.contains("auto-wake"))
            XCTAssertFalse(helpOut.contains("prompt-mode"))
            XCTAssertFalse(helpOut.contains("trace-content"))
        }

        // No args lists both keys with default source.
        stdout = Data()
        XCTAssertEqual(
            ConfigCommand.run([], environment: env, locale: .en, writeStdout: { stdout.append($0) }, writeStderr: { stderr.append($0) }),
            0
        )
        let defaultList = String(data: stdout, encoding: .utf8) ?? ""
        XCTAssertTrue(defaultList.contains("delete-on-close  off  (default)"))
        XCTAssertTrue(defaultList.contains("auto-wake        true  (default)"))

        // set + get + list with config & env precedence.
        XCTAssertEqual(
            ConfigCommand.run(["delete-on-close", "delegated"], environment: env, locale: .en, writeStdout: { _ in }, writeStderr: { stderr.append($0) }),
            0
        )
        stdout = Data()
        XCTAssertEqual(
            ConfigCommand.run(["delete-on-close"], environment: env, locale: .en, writeStdout: { stdout.append($0) }, writeStderr: { stderr.append($0) }),
            0
        )
        XCTAssertEqual(String(data: stdout, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), "delegated")

        stdout = Data()
        let listEnv = ["GEMINI_TASK_ACP_STATE_DIR": dir.path, "GEMINI_TASK_ACP_AUTO_WAKE": "0"]
        XCTAssertEqual(
            ConfigCommand.run([], environment: listEnv, locale: .en, writeStdout: { stdout.append($0) }, writeStderr: { stderr.append($0) }),
            0
        )
        let mixedList = String(data: stdout, encoding: .utf8) ?? ""
        XCTAssertTrue(mixedList.contains("delete-on-close  delegated  (config)"))
        XCTAssertTrue(mixedList.contains("auto-wake        false  (env; raw=0)"))

        // --unset is idempotent.
        XCTAssertEqual(
            ConfigCommand.run(["--unset", "delete-on-close"], environment: env, locale: .en, writeStdout: { _ in }, writeStderr: { stderr.append($0) }),
            0
        )
        XCTAssertEqual(
            ConfigCommand.run(["--unset", "delete-on-close"], environment: env, locale: .en, writeStdout: { _ in }, writeStderr: { stderr.append($0) }),
            0
        )

        // Removed subcommands and removed keys exit 2.
        for args in [
            ["list"],
            ["list", "--json"],
            ["get", "delete-on-close"],
            ["set", "delete-on-close", "all"],
            ["unset", "delete-on-close"],
            ["--unset"],
            ["--unset", "unknown-key"],
            ["--unset", "delete-on-close", "extra"],
            ["unknown-key"],
            ["unknown-key", "x"],
            ["prompt-mode"],
            ["prompt-mode", "raw"],
            ["models"],
            ["models", "Pro"],
            ["trace-content"],
            ["trace-content", "true"],
            ["delete-on-close", "invalid"],
            ["auto-wake", "maybe"],
            ["delete-on-close", "all", "extra"],
        ] {
            XCTAssertEqual(
                ConfigCommand.run(args, environment: env, locale: .en, writeStdout: { _ in }, writeStderr: { stderr.append($0) }),
                2
            )
        }

        // Corrupt file causes set and --unset to refuse with exit 1.
        let url = dir.appendingPathComponent(UserConfig.fileName)
        try "{corrupt".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(
            ConfigCommand.run(["auto-wake", "false"], environment: env, locale: .en, writeStdout: { _ in }, writeStderr: { stderr.append($0) }),
            1
        )
        XCTAssertEqual(
            ConfigCommand.run(["--unset", "auto-wake"], environment: env, locale: .en, writeStdout: { _ in }, writeStderr: { stderr.append($0) }),
            1
        )
    }

    private func testAuthorizeKeychainCommand() throws {
        var stdout = Data()

        // Help exits 0.
        XCTAssertEqual(
            AuthorizeKeychainCommand.run(["--help"], checkProvider: {
                XCTFail("help must not invoke Keychain check")
                return KeychainAuthorizationResult(keychainAuthorized: false, decryptVerified: false, keystoreState: "unloaded")
            }, writeStdout: { stdout.append($0) }),
            0
        )

        // Invalid arg exits 2.
        XCTAssertEqual(
            AuthorizeKeychainCommand.run(["--bogus"], checkProvider: {
                KeychainAuthorizationResult(keychainAuthorized: false, decryptVerified: false, keystoreState: "unloaded")
            }, writeStdout: { _ in }, writeStderr: { _ in }),
            2
        )

        // Authorized and verified -> exit 0.
        stdout = Data()
        let okCode = AuthorizeKeychainCommand.run(
            ["--json"],
            checkProvider: {
                KeychainAuthorizationResult(keychainAuthorized: true, decryptVerified: true, keystoreState: "loaded", error: nil)
            },
            writeStdout: { stdout.append($0) }
        )
        XCTAssertEqual(okCode, 0)
        let okObj = try JSONSerialization.jsonObject(with: stdout) as? [String: Any]
        XCTAssertEqual(okObj?["keychainAuthorized"] as? Bool, true)
        XCTAssertEqual(okObj?["decryptVerified"] as? Bool, true)
        XCTAssertEqual(okObj?["keystoreState"] as? String, "loaded")

        // Authorized but no assistant row -> exit 0 with decryptVerified=false.
        stdout = Data()
        let noRowReport = DecryptCheckReport(
            ok: false,
            mode: "auto",
            alias: nil,
            storePath: "/tmp/test.store",
            keystoreState: "loaded",
            loadedKeyVersions: [1],
            topLevelVarints: [:],
            error: "no assistant row"
        )
        let noRowCode = AuthorizeKeychainCommand.run(
            ["--json"],
            checkProvider: { AuthorizeKeychainCommand.result(from: noRowReport) },
            writeStdout: { stdout.append($0) }
        )
        XCTAssertEqual(noRowCode, 0)
        let noRowObj = try JSONSerialization.jsonObject(with: stdout) as? [String: Any]
        XCTAssertEqual(noRowObj?["keychainAuthorized"] as? Bool, true)
        XCTAssertEqual(noRowObj?["decryptVerified"] as? Bool, false)

        // Denied / error -> exit 1.
        stdout = Data()
        let failCode = AuthorizeKeychainCommand.run(
            ["--json"],
            checkProvider: {
                KeychainAuthorizationResult(keychainAuthorized: false, decryptVerified: false, keystoreState: "failed", error: "denied")
            },
            writeStdout: { stdout.append($0) }
        )
        XCTAssertEqual(failCode, 1)
        let failObj = try JSONSerialization.jsonObject(with: stdout) as? [String: Any]
        XCTAssertEqual(failObj?["keychainAuthorized"] as? Bool, false)
        XCTAssertEqual(failObj?["decryptVerified"] as? Bool, false)
        XCTAssertEqual(failObj?["error"] as? String, "denied")
    }

    private func testDoctorPureReportsKeychainAndHostAccessibility() throws {
        var report = EnvironmentReport(
            accessibilityTrusted: true,
            hostAccessibility: HostAccessibilitySnapshot(trusted: true, promptRequested: false, updatedAt: 1_700_000_000),
            geminiInstalled: true,
            geminiRunning: true,
            mainWindow: true,
            geminiSignedIn: true,
            storePath: "/tmp/demo.store",
            storeReadable: true,
            keychain: KeychainReadinessReport(state: "authorized", loadedKeyVersions: [1])
        )
        XCTAssertTrue(report.ready)
        let json = report.jsonObject()
        let kc = json["keychain"] as? [String: Any]
        XCTAssertEqual(kc?["state"] as? String, "authorized")
        XCTAssertEqual(kc?["loadedKeyVersions"] as? [Int], [1])
        let host = json["hostAccessibility"] as? [String: Any]
        XCTAssertEqual(host?["trusted"] as? Bool, true)
        XCTAssertEqual(host?["promptRequested"] as? Bool, false)
        XCTAssertTrue(report.text(locale: .en).contains("authorized (v1)"))
        XCTAssertTrue(report.text(locale: .en).contains("granted"))

        report.keychain = nil
        XCTAssertTrue(report.summaryLine(locale: .en).contains("1 failed"))
        XCTAssertTrue(report.text(locale: .zhHans).contains("访问状态未知"))
        XCTAssertFalse(report.ready)
        XCTAssertEqual(report.jsonObject()["ok"] as? Bool, false)
        XCTAssertTrue(report.nextStep(locale: .en).contains("setup"))

        for state in ["locked", "unauthorized", "missing", "denied", "error"] {
            report.keychain = KeychainReadinessReport(state: state, loadedKeyVersions: [], error: state == "error" ? "boom" : nil)
            XCTAssertFalse(report.ready)
            XCTAssertEqual(report.jsonObject()["ok"] as? Bool, false)
            XCTAssertTrue(report.nextStep(locale: .en).contains("setup"))
            XCTAssertTrue(report.summaryLine(locale: .en).contains("1 failed"))
            let stateText = report.text(locale: .en)
            XCTAssertTrue(stateText.contains("keychain"))
            if state == "unauthorized" {
                XCTAssertTrue(stateText.contains("`\(Product.name) setup`"))
                XCTAssertFalse(stateText.contains("setup t3"))
                XCTAssertFalse(stateText.contains("authorize-keychain"))
                let zhText = report.text(locale: .zhHans)
                XCTAssertTrue(zhText.contains("`\(Product.name) setup`"))
                XCTAssertFalse(zhText.contains("setup t3"))
                XCTAssertFalse(zhText.contains("authorize-keychain"))
            }
            XCTAssertEqual((report.jsonObject()["keychain"] as? [String: Any])?["state"] as? String, state)
        }

        // Unknown hostAccessibility renders as NSNull in JSON and "unknown" in text.
        report.hostAccessibility = nil
        XCTAssertTrue(report.jsonObject()["hostAccessibility"] is NSNull)
        XCTAssertTrue(report.text(locale: .en).contains("unknown (no ACP host snapshot)"))
    }

    private func testCLIHelpCommandExtraArgument() {
        XCTAssertEqual(GeminiTaskACPCLI.run(arguments: ["help", "doctor"]), 2)
    }

    private func testUnitTestSandboxIsolationDefaults() throws {
        let env = ProcessInfo.processInfo.environment
        let stateDir = env["GEMINI_TASK_ACP_STATE_DIR"] ?? ""
        XCTAssertFalse(stateDir.isEmpty)
        XCTAssertTrue(stateDir.contains("gemini-task-acp-unit"), "expected unit test sandbox state dir, got \(stateDir)")
        for key in env.keys where key.hasPrefix("T3CODE_") {
            XCTFail("unexpected \(key) in unit test environment")
        }

        let canonicalState = PathCanonicalizer.canonical(stateDir)
        let canonicalRoot = PathCanonicalizer.canonical((canonicalState as NSString).deletingLastPathComponent)
        let canonicalRootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
        let canonicalStatePrefix = canonicalState.hasSuffix("/") ? canonicalState : canonicalState + "/"
        let home = NSHomeDirectory()
        XCTAssertEqual(PathCanonicalizer.canonical(home),
                       PathCanonicalizer.canonical((canonicalRoot as NSString).appendingPathComponent("home")))
        XCTAssertTrue(PathCanonicalizer.canonical(RuntimeConfig.stateDirectory().path).hasPrefix(canonicalRootPrefix))
        XCTAssertFalse(RuntimeConfig.autoWakeDisplay())
        XCTAssertFalse(RuntimeConfig.keychainInteractionAllowed())
        XCTAssertNil(TurnTrace.activationTrigger(logDir: stateDir, env: env))

        let accountPath = AccountResolver.accountConfigPath(home: home, environment: env)
        let chatPath = AccountResolver.resolveStore(environment: env).path
        XCTAssertTrue(PathCanonicalizer.canonical(accountPath).hasPrefix(canonicalRootPrefix))
        XCTAssertTrue(PathCanonicalizer.canonical(chatPath).hasPrefix(canonicalRootPrefix))

        if let plistOverride = RuntimeConfig.first(["GEMINI_TASK_ACP_PLIST"], environment: env)?.value {
            XCTAssertTrue(PathCanonicalizer.canonical(plistOverride).hasPrefix(canonicalRootPrefix))
        }

        XCTAssertTrue(PathCanonicalizer.canonical(DocumentArtifactStore.defaultDirectory).hasPrefix(canonicalStatePrefix))
        XCTAssertTrue(PathCanonicalizer.canonical(GeneratedImageMediaStore.defaultDirectory).hasPrefix(canonicalStatePrefix))
        XCTAssertNil(env["GEMINI_TASK_ACP_LOG"])
        XCTAssertNil(env["GEMINI_TASK_ACP_LOG_DIR"])
        XCTAssertNil(env["GEMINI_TASK_ACP_TRACE_DIR"])
    }
}
