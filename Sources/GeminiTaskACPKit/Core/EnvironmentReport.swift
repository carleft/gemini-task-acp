import Foundation

enum ReportLayout {
    static let labelWidth = 18
    static let statusWidth = 4

    static func pad(_ text: String, to width: Int) -> String {
        L10n.padDisplay(text, to: width)
    }
}

struct ReportRow: Equatable {
    var label: String
    var status: String
    var detail: String

    func paddedLabel() -> String {
        ReportLayout.pad(label, to: ReportLayout.labelWidth)
    }

    func paddedStatus() -> String {
        ReportLayout.pad(status, to: ReportLayout.statusWidth)
    }

    func styledLine(
        dim: (String) -> String = { $0 },
        status: (String) -> String = { $0 }
    ) -> String {
        "  \(dim(paddedLabel())) \(status(paddedStatus()))   \(detail)"
    }
}

struct ReportSection: Equatable {
    var title: String
    var rows: [ReportRow]
}

/// Boolean-only existence summary of key Gemini.app AX controls for drift detection.
/// Never captures reply text, prompts, titles, or user content.
struct AXControlFingerprint: Equatable {
    var composer: Bool = false
    var taskModeComposer: Bool = false
    var sendButton: Bool = false
    var stopButton: Bool = false
    var modelSelector: Bool = false
    var sidebar: Bool = false
    var folderButton: Bool = false
    var consentCard: Bool = false

    func jsonObject() -> [String: Any] {
        [
            "composer": composer,
            "taskModeComposer": taskModeComposer,
            "sendButton": sendButton,
            "stopButton": stopButton,
            "modelSelector": modelSelector,
            "sidebar": sidebar,
            "folderButton": folderButton,
            "consentCard": consentCard,
        ]
    }
}

struct KeychainReadinessReport: Equatable {
    var state: String
    var loadedKeyVersions: [UInt32] = []
    var error: String? = nil

    func jsonObject() -> [String: Any] {
        var obj: [String: Any] = [
            "state": state,
            "loadedKeyVersions": loadedKeyVersions.map { Int($0) },
        ]
        if let error, !error.isEmpty {
            obj["error"] = error
        }
        return obj
    }
}

struct HostAccessibilitySnapshot: Equatable {
    var trusted: Bool
    var promptRequested: Bool
    var updatedAt: TimeInterval

    func jsonObject() -> [String: Any] {
        let updatedField: Any = BoundedTime.unixTimestampSeconds(updatedAt) ?? NSNull()
        return [
            "trusted": trusted,
            "promptRequested": promptRequested,
            "updatedAt": updatedField,
        ]
    }
}

struct EnvironmentReport: Equatable {
    var accessibilityTrusted = false
    var hostAccessibility: HostAccessibilitySnapshot? = nil
    var geminiInstalled = false
    var geminiVersion: String? = nil
    var geminiBundleVersion: String? = nil
    var geminiUILanguage: String? = nil
    var geminiUILanguageSource: String? = nil
    var geminiRunning = false
    var mainWindow = false
    var taskMode: Bool? = nil
    var geminiSignedIn: Bool?
    var screenLocked = false
    var displayAsleep = false
    var binarySignature: CodeSignatureInfo? = nil
    var axLockStatus: AXLockStatus? = nil
    var axControlFingerprint: AXControlFingerprint? = nil
    var alias: String?
    var aliasSource = ""
    var storePath = ""
    var storeReadable = false
    var storeError: String?
    var keychain: KeychainReadinessReport? = nil
    var connectedFolders: [String] = []
    var model: String?
    var notes: [String] = []
    var replySourceMode: String = "db"
    var decryptCheck: DecryptCheckReport? = nil
    var sessionCleanup: SessionCleanupReport? = nil

    var geminiVersionCompatibility: GeminiVersionCompatibility {
        guard geminiInstalled else { return .unknown }
        return GeminiCompatibilityBaseline.evaluate(
            version: geminiVersion,
            bundleVersion: geminiBundleVersion
        )
    }

    var geminiUILanguageSupport: GeminiUILanguageSupport {
        guard geminiInstalled else { return .unknown }
        return GeminiUILanguage.classify(geminiUILanguage)
    }

    var ready: Bool {
        accessibilityTrusted && geminiInstalled && geminiRunning && mainWindow
            && !screenLocked && !displayAsleep && storeReadable && geminiSignedIn != false
            && keychain?.state == "authorized"
    }

    var overallOK: Bool {
        ready && decryptCheck?.ok != false
    }

    func jsonObject(checkDecryptFailed: Bool = false) -> [String: Any] {
        [
            "ok": ready && !checkDecryptFailed,
            "accessibilityTrusted": accessibilityTrusted,
            "hostAccessibility": hostAccessibility?.jsonObject() ?? NSNull(),
            "geminiInstalled": geminiInstalled,
            "geminiVersion": geminiVersion ?? NSNull(),
            "geminiBundleVersion": geminiBundleVersion ?? NSNull(),
            "geminiVersionCompatibility": geminiVersionCompatibility.rawValue,
            "geminiVerifiedBaseline": GeminiCompatibilityBaseline.verifiedRangeLabel,
            "geminiUILanguage": geminiUILanguage ?? NSNull(),
            "geminiUILanguageSource": geminiUILanguageSource ?? NSNull(),
            "geminiUILanguageSupport": geminiUILanguageSupport.rawValue,
            "geminiRunning": geminiRunning,
            "mainWindow": mainWindow,
            "taskMode": taskMode ?? NSNull(),
            "geminiSignedIn": geminiSignedIn ?? NSNull(),
            "screenLocked": screenLocked,
            "displayAsleep": displayAsleep,
            "binarySignature": binarySignature?.jsonObject() ?? NSNull(),
            "axLockStatus": axLockStatus?.jsonObject() ?? NSNull(),
            "axControlFingerprint": axControlFingerprint?.jsonObject() ?? NSNull(),
            "alias": alias ?? NSNull(),
            "aliasSource": aliasSource,
            "storePath": storePath,
            "storeReadable": storeReadable,
            "storeError": storeError ?? NSNull(),
            "keychain": keychain?.jsonObject() ?? NSNull(),
            "connectedFolders": connectedFolders,
            "model": model ?? NSNull(),
            "ready": ready,
            "notes": notes,
            "replySourceMode": replySourceMode,
            "decryptCheck": decryptCheck?.jsonObject() ?? NSNull(),
            "sessionCleanup": sessionCleanup?.jsonObject() ?? NSNull(),
        ]
    }

    func text(locale: AppLocale = L10n.current) -> String {
        renderedLines(locale: locale).joined(separator: "\n")
    }

    func renderedLines(
        bold: (String) -> String = { $0 },
        dim: (String) -> String = { $0 },
        heading: (String) -> String = { $0 },
        status: (String) -> String = { $0 },
        locale: AppLocale = L10n.current
    ) -> [String] {
        var lines = [
            "\(bold("\(Product.name) doctor")) \(dim(L10n.doctorReadOnlyTag(locale: locale)))",
            statusLineRow(locale: locale).styledLine(dim: dim, status: status),
            "",
        ]
        for section in sections(locale: locale) {
            lines.append(heading(section.title))
            for row in section.rows {
                lines.append(row.styledLine(dim: dim, status: status))
            }
            lines.append("")
        }
        lines.append("\(bold(L10n.doctorSummaryHeading(locale: locale))) \(summaryLine(locale: locale))")
        lines.append("\(bold(L10n.doctorNextStepHeading(locale: locale))) \(nextStep(locale: locale))")
        return lines
    }

    func statusLineRow(locale: AppLocale = L10n.current) -> ReportRow {
        ReportRow(
            label: L10n.pick(locale, en: "status", zh: "状态"),
            status: overallOK ? "PASS" : "FAIL",
            detail: overallOK
                ? L10n.pick(locale, en: "ready", zh: "就绪")
                : L10n.pick(locale, en: "not ready", zh: "未就绪")
        )
    }

    func sections(locale: AppLocale = L10n.current) -> [ReportSection] {
        var runtimeRows: [ReportRow] = [
            ReportRow(
                label: L10n.pick(locale, en: "accessibility", zh: "辅助功能"),
                status: accessibilityTrusted ? "PASS" : "FAIL",
                detail: accessibilityTrusted
                    ? L10n.pick(locale, en: "granted", zh: "已授权")
                    : L10n.pick(locale, en: "not granted", zh: "未授权")
            ),
            hostAccessibilityRow(locale: locale),
            ReportRow(
                label: "Gemini.app",
                status: geminiInstalled ? "PASS" : "FAIL",
                detail: geminiInstalled
                    ? {
                        if let version = RuntimeConfig.cleaned(geminiVersion) {
                            return L10n.pick(locale, en: "installed (v\(version))", zh: "已安装 (v\(version))")
                        }
                        return L10n.pick(locale, en: "installed", zh: "已安装")
                    }()
                    : L10n.pick(locale, en: "not installed", zh: "未安装")
            ),
        ]
        if let driftRow = versionBaselineRow(locale: locale) {
            runtimeRows.append(driftRow)
        }
        if let langRow = uiLanguageRow(locale: locale) {
            runtimeRows.append(langRow)
        }
        runtimeRows.append(contentsOf: [
            ReportRow(
                label: L10n.pick(locale, en: "gemini process", zh: "Gemini 进程"),
                status: geminiRunning ? "PASS" : "FAIL",
                detail: geminiRunning
                    ? L10n.pick(locale, en: "running", zh: "运行中")
                    : L10n.pick(locale, en: "not running", zh: "未运行")
            ),
            ReportRow(
                label: L10n.pick(locale, en: "main window", zh: "主窗口"),
                status: mainWindow ? "PASS" : "FAIL",
                detail: mainWindow
                    ? L10n.pick(locale, en: "readable", zh: "可读")
                    : L10n.pick(locale, en: "unavailable", zh: "不可用")
            ),
        ])
        if let taskModeRow = taskModeRow(locale: locale) {
            runtimeRows.append(taskModeRow)
        }
        runtimeRows.append(contentsOf: [
            signedInRow(locale: locale),
            ReportRow(
                label: L10n.pick(locale, en: "screen lock", zh: "锁屏状态"),
                status: screenLocked ? "FAIL" : "PASS",
                detail: screenLocked
                    ? L10n.pick(locale, en: "locked", zh: "已锁屏")
                    : L10n.pick(locale, en: "unlocked", zh: "未锁屏")
            ),
            ReportRow(
                label: L10n.pick(locale, en: "display", zh: "显示器"),
                status: displayAsleep ? "FAIL" : "PASS",
                detail: displayAsleep
                    ? L10n.pick(locale, en: "asleep", zh: "已休眠")
                    : L10n.pick(locale, en: "awake", zh: "已唤醒")
            ),
        ])
        if let signatureRow = binarySignatureRow(locale: locale) {
            runtimeRows.append(signatureRow)
        }
        if let lockRow = axLockStatusRow(locale: locale) {
            runtimeRows.append(lockRow)
        }
        let unknown = L10n.pick(locale, en: "unknown", zh: "未知")
        let aliasDetail: String
        if let alias {
            aliasDetail = aliasSource.isEmpty ? alias : "\(alias) (\(aliasSource))"
        } else {
            aliasDetail = aliasSource.isEmpty ? unknown : "\(unknown) (\(aliasSource))"
        }
        var accountRows: [ReportRow] = [
            ReportRow(label: L10n.pick(locale, en: "account", zh: "账号"), status: "INFO", detail: aliasDetail),
            ReportRow(
                label: L10n.pick(locale, en: "store", zh: "存储"),
                status: storeReadable ? "PASS" : "FAIL",
                detail: storePath.isEmpty ? L10n.pick(locale, en: "(not configured)", zh: "（未配置）") : storePath
            ),
        ]
        accountRows.append(keychainReadinessRow(locale: locale))
        accountRows.append(
            ReportRow(
                label: L10n.pick(locale, en: "authorized dirs", zh: "已授权目录"),
                status: "INFO",
                detail: connectedFolders.isEmpty ? L10n.pick(locale, en: "none", zh: "无") : connectedFolders.joined(separator: ", ")
            )
        )
        let modelRows: [ReportRow] = [
            ReportRow(label: L10n.pick(locale, en: "current model", zh: "当前模型"), status: "INFO", detail: model ?? "-"),
            ReportRow(label: L10n.pick(locale, en: "reply source", zh: "回复来源"), status: "INFO", detail: replySourceMode),
        ]
        var result = [
            ReportSection(title: L10n.pick(locale, en: "Runtime", zh: "运行环境"), rows: runtimeRows),
            ReportSection(title: L10n.pick(locale, en: "Account & Store", zh: "账号与存储"), rows: accountRows),
            ReportSection(title: L10n.pick(locale, en: "Model & Reply", zh: "模型与回复"), rows: modelRows),
        ]
        if let sessionCleanup {
            result.append(ReportSection(
                title: L10n.pick(locale, en: "Session Cleanup", zh: "会话清理"),
                rows: sessionCleanup.rows(locale: locale)
            ))
        }
        if let decryptCheck {
            result.append(ReportSection(
                title: L10n.pick(locale, en: "Decrypt Check", zh: "解密检查"),
                rows: decryptCheck.rows(locale: locale)
            ))
        }
        var diagnosticRows: [ReportRow] = []
        if let storeError, !storeError.isEmpty {
            diagnosticRows.append(ReportRow(
                label: L10n.pick(locale, en: "store error", zh: "存储错误"),
                status: "INFO",
                detail: L10n.Errors.renderDoctorNote(storeError, locale: locale)
            ))
        }
        for note in notes {
            diagnosticRows.append(ReportRow(
                label: L10n.pick(locale, en: "note", zh: "备注"),
                status: "INFO",
                detail: L10n.Errors.renderDoctorNote(note, locale: locale)
            ))
        }
        if !diagnosticRows.isEmpty {
            result.append(ReportSection(
                title: L10n.pick(locale, en: "Diagnostics", zh: "诊断信息"),
                rows: diagnosticRows
            ))
        }
        return result
    }

    func summaryLine(locale: AppLocale = L10n.current) -> String {
        var counts: [String: Int] = [:]
        for section in sections(locale: locale) {
            for row in section.rows {
                counts[row.status, default: 0] += 1
            }
        }
        return L10n.doctorSummaryLine(
            overallOK: overallOK,
            failed: counts["FAIL"] ?? 0,
            warned: counts["WARN"] ?? 0,
            passed: counts["PASS"] ?? 0,
            info: counts["INFO"] ?? 0,
            skipped: counts["SKIP"] ?? 0,
            locale: locale
        )
    }

    func nextStep(locale: AppLocale = L10n.current) -> String {
        if !accessibilityTrusted {
            return L10n.pick(
                locale,
                en: "grant Accessibility permission in System Settings > Privacy & Security > Accessibility.",
                zh: "请在系统设置 > 隐私与安全性 > 辅助功能中授予辅助功能权限。"
            )
        }
        if !geminiInstalled {
            return L10n.pick(locale, en: "install Gemini.app.", zh: "请安装 Gemini.app。")
        }
        if !geminiRunning {
            return L10n.pick(locale, en: "open Gemini.app.", zh: "请打开 Gemini.app。")
        }
        if screenLocked {
            return L10n.pick(
                locale,
                en: "unlock the screen and re-run `\(Product.name) doctor`.",
                zh: "请解锁屏幕并重新运行 `\(Product.name) doctor`。"
            )
        }
        if displayAsleep {
            return L10n.pick(
                locale,
                en: "wake the display and re-run `\(Product.name) doctor`.",
                zh: "请唤醒显示器并重新运行 `\(Product.name) doctor`。"
            )
        }
        if geminiSignedIn == false {
            return L10n.pick(locale, en: "sign in to Gemini.app.", zh: "请登录 Gemini.app。")
        }
        if !mainWindow {
            return L10n.pick(
                locale,
                en: "open or focus a readable Gemini main window and re-run `\(Product.name) doctor`.",
                zh: "请打开或聚焦可读的 Gemini 主窗口并重新运行 `\(Product.name) doctor`。"
            )
        }
        if !storeReadable {
            return L10n.pick(
                locale,
                en: "check that ChatInfo2.store is readable.",
                zh: "请检查 ChatInfo2.store 是否可读。"
            )
        }
        if keychain?.state != "authorized" {
            return L10n.pick(
                locale,
                en: "check Keychain access and run `\(Product.name) setup` in an interactive terminal.",
                zh: "请检查钥匙串权限，并在交互式终端运行 `\(Product.name) setup`。"
            )
        }
        if let decryptCheck, !decryptCheck.ok {
            return L10n.pick(
                locale,
                en: "inspect the decrypt check error above.",
                zh: "请查看上方的解密检查错误。"
            )
        }
        if geminiUILanguageSupport == .unsupported {
            let cmd = GeminiUILanguage.overrideEnglishCommand
            return L10n.pick(
                locale,
                en: "switch Gemini.app UI language to English (`\(cmd)`) and restart Gemini.app.",
                zh: "将 Gemini.app 界面语言切换为英文（`\(cmd)`）并重启 Gemini.app。"
            )
        }
        if taskMode == false {
            return L10n.pick(
                locale,
                en: "switch Gemini.app to Task mode.",
                zh: "请在 Gemini.app 切换到任务模式。"
            )
        }
        if let sessionCleanup, sessionCleanup.reclaimableTotal > 0 {
            return L10n.pick(
                locale,
                en: "run `\(Product.name) gc-chats` to preview session cleanup.",
                zh: "运行 `\(Product.name) gc-chats` 预览会话清理。"
            )
        }
        return L10n.pick(locale, en: "none.", zh: "无。")
    }

    private func signedInRow(locale: AppLocale) -> ReportRow {
        let label = L10n.pick(locale, en: "sign-in", zh: "登录状态")
        switch geminiSignedIn {
        case .some(true):
            return ReportRow(label: label, status: "PASS", detail: L10n.pick(locale, en: "signed in", zh: "已登录"))
        case .some(false):
            return ReportRow(label: label, status: "FAIL", detail: L10n.pick(locale, en: "not signed in", zh: "未登录"))
        case .none:
            return ReportRow(label: label, status: "INFO", detail: L10n.pick(locale, en: "unknown", zh: "未知"))
        }
    }

    private func versionBaselineRow(locale: AppLocale) -> ReportRow? {
        guard geminiInstalled else { return nil }
        let baseline = GeminiCompatibilityBaseline.verifiedRangeLabel
        let label = L10n.pick(locale, en: "version baseline", zh: "版本基线")
        switch geminiVersionCompatibility {
        case .verified:
            return ReportRow(
                label: label,
                status: "PASS",
                detail: L10n.pick(
                    locale,
                    en: "verified (\(baseline))",
                    zh: "已验证兼容 (\(baseline))"
                )
            )
        case .newer:
            return ReportRow(
                label: label,
                status: "WARN",
                detail: L10n.pick(
                    locale,
                    en: "newer than verified baseline (\(baseline)); if replies or UI controls break, run `\(Product.name) bugreport`",
                    zh: "高于已验证基线 (\(baseline))；若回复或控件异常，请运行 `\(Product.name) bugreport`"
                )
            )
        case .older:
            return ReportRow(
                label: label,
                status: "WARN",
                detail: L10n.pick(
                    locale,
                    en: "older than verified baseline (\(baseline)); consider updating Gemini.app",
                    zh: "低于已验证基线 (\(baseline))；建议更新 Gemini.app"
                )
            )
        case .unknown:
            return nil
        }
    }

    private func uiLanguageRow(locale: AppLocale) -> ReportRow? {
        guard geminiInstalled, let lang = RuntimeConfig.cleaned(geminiUILanguage) else { return nil }
        let label = L10n.pick(locale, en: "ui language", zh: "界面语言")
        switch geminiUILanguageSupport {
        case .supported:
            return ReportRow(
                label: label,
                status: "PASS",
                detail: lang
            )
        case .unsupported:
            let cmd = GeminiUILanguage.overrideEnglishCommand
            return ReportRow(
                label: label,
                status: "WARN",
                detail: L10n.pick(
                    locale,
                    en: "\(lang) (only en and zh-Hans UI labels are supported; run `\(cmd)` and restart Gemini.app)",
                    zh: "\(lang)（当前仅支持英文与简体中文界面控件匹配；可运行 `\(cmd)` 并重启 Gemini.app）"
                )
            )
        case .unknown:
            return nil
        }
    }

    private func taskModeRow(locale: AppLocale) -> ReportRow? {
        guard let taskMode else { return nil }
        let label = L10n.pick(locale, en: "task mode", zh: "任务模式")
        if taskMode {
            return ReportRow(
                label: label,
                status: "PASS",
                detail: L10n.pick(locale, en: "active", zh: "已开启")
            )
        }
        return ReportRow(
            label: label,
            status: "WARN",
            detail: L10n.pick(
                locale,
                en: "not active (switch Gemini.app to Task mode)",
                zh: "未开启（请在 Gemini.app 切换到任务模式）"
            )
        )
    }

    private func binarySignatureRow(locale: AppLocale) -> ReportRow? {
        guard let sig = binarySignature else { return nil }
        let label = L10n.pick(locale, en: "binary signature", zh: "程序签名")
        switch sig.status {
        case .signed:
            let who = sig.authority ?? sig.teamIdentifier ?? sig.identifier ?? "signed"
            return ReportRow(
                label: label,
                status: "PASS",
                detail: L10n.pick(locale, en: "signed (\(who))", zh: "已固定签名 (\(who))")
            )
        case .selfSigned:
            let who = sig.authority ?? "self-signed"
            return ReportRow(
                label: label,
                status: "WARN",
                detail: L10n.pick(
                    locale,
                    en: "self-signed without TeamIdentifier (\(who); Keychain may re-prompt after rebuilds)",
                    zh: "自签名证书且无 TeamIdentifier (\(who)；重编译后可能重新触发钥匙串弹窗)"
                )
            )
        case .adhoc:
            return ReportRow(
                label: label,
                status: "WARN",
                detail: L10n.pick(
                    locale,
                    en: "ad-hoc (upgrades or rebuilds may re-trigger Keychain prompts)",
                    zh: "临时签名 (ad-hoc；升级或重编译后可能重新触发钥匙串弹窗)"
                )
            )
        case .unsigned:
            return ReportRow(
                label: label,
                status: "WARN",
                detail: L10n.pick(locale, en: "unsigned", zh: "未签名")
            )
        case .unknown:
            return ReportRow(
                label: label,
                status: "INFO",
                detail: L10n.pick(locale, en: "unknown", zh: "未知")
            )
        }
    }

    private func axLockStatusRow(locale: AppLocale) -> ReportRow? {
        guard let lock = axLockStatus else { return nil }
        let label = L10n.pick(locale, en: "ax-ui lock", zh: "AX 操作锁")
        switch lock.state {
        case "idle":
            return ReportRow(
                label: label,
                status: "PASS",
                detail: L10n.pick(locale, en: "idle", zh: "空闲")
            )
        case "busy":
            let pidText = lock.holderPID.map { "pid=\($0)" } ?? "pid=?"
            let opText = lock.holderOp.map { " op=\($0)" } ?? ""
            return ReportRow(
                label: label,
                status: "WARN",
                detail: L10n.pick(
                    locale,
                    en: "held by another bridge (\(pidText)\(opText))",
                    zh: "正被另一桥接实例占用 (\(pidText)\(opText))"
                )
            )
        default:
            return ReportRow(
                label: label,
                status: "WARN",
                detail: L10n.pick(locale, en: "unreadable", zh: "无法读取")
            )
        }
    }

    private func hostAccessibilityRow(locale: AppLocale) -> ReportRow {
        let label = L10n.pick(locale, en: "host accessibility", zh: "宿主辅助功能")
        guard let host = hostAccessibility else {
            return ReportRow(
                label: label,
                status: "INFO",
                detail: L10n.pick(locale, en: "unknown (no ACP host snapshot)", zh: "未知（尚无 ACP 宿主快照）")
            )
        }
        let state = host.trusted
            ? L10n.pick(locale, en: "granted", zh: "已授权")
            : L10n.pick(locale, en: "not granted", zh: "未授权")
        let prompt = host.promptRequested
            ? L10n.pick(locale, en: "prompt requested", zh: "已请求提示")
            : L10n.pick(locale, en: "no prompt requested", zh: "未请求提示")
        return ReportRow(
            label: label,
            status: host.trusted ? "PASS" : "INFO",
            detail: "\(state) (\(prompt), ts=\(Int(host.updatedAt)))"
        )
    }

    private func keychainReadinessRow(locale: AppLocale) -> ReportRow {
        let label = L10n.pick(locale, en: "keychain", zh: "钥匙串")
        guard let keychain else {
            return ReportRow(
                label: label,
                status: "FAIL",
                detail: L10n.pick(locale, en: "access status unknown", zh: "访问状态未知")
            )
        }
        switch keychain.state {
        case "authorized":
            let versions = keychain.loadedKeyVersions.isEmpty ? "-" : keychain.loadedKeyVersions.map(String.init).joined(separator: ",")
            return ReportRow(
                label: label,
                status: "PASS",
                detail: L10n.pick(locale, en: "authorized (v\(versions))", zh: "已授权 (v\(versions))")
            )
        case "locked":
            return ReportRow(
                label: label,
                status: "FAIL",
                detail: L10n.pick(locale, en: "screen locked (probe skipped)", zh: "已锁屏（已跳过探测）")
            )
        case "unauthorized":
            return ReportRow(
                label: label,
                status: "FAIL",
                detail: L10n.pick(
                    locale,
                    en: "not authorized (run `\(Product.name) setup` interactively)",
                    zh: "未授权（请在交互式终端运行 `\(Product.name) setup`）"
                )
            )
        case "missing":
            return ReportRow(
                label: label,
                status: "FAIL",
                detail: L10n.pick(locale, en: "item not found", zh: "未找到钥匙串条目")
            )
        case "denied":
            return ReportRow(
                label: label,
                status: "FAIL",
                detail: L10n.pick(locale, en: "access denied", zh: "访问被拒绝")
            )
        default:
            let detail = keychain.error ?? keychain.state
            return ReportRow(
                label: label,
                status: "FAIL",
                detail: detail
            )
        }
    }
}

struct SessionCleanupReport: Equatable {
    var totalSessions: Int
    var reclaimableEmptyShells: Int
    var staleRegistryCount: Int = 0
    var reclaimableDelegatedChats: Int
    var unverifiedDelegatedChats: Int = 0
    var dbReadable: Bool = true
    var minAgeSeconds: Int
    var registryReadable = true

    var reclaimableTotal: Int {
        reclaimableEmptyShells + staleRegistryCount + reclaimableDelegatedChats
    }

    var status: String {
        if !registryReadable { return "WARN" }
        if unverifiedDelegatedChats > 0 { return "WARN" }
        return reclaimableTotal > 0 ? "INFO" : "PASS"
    }

    func jsonObject() -> [String: Any] {
        [
            "totalSessions": totalSessions,
            "registryReadable": registryReadable,
            "reclaimableEmptyShells": reclaimableEmptyShells,
            "staleRegistryCount": staleRegistryCount,
            "reclaimableDelegatedChats": reclaimableDelegatedChats,
            "unverifiedDelegatedChats": unverifiedDelegatedChats,
            "dbReadable": dbReadable,
            "reclaimableTotal": reclaimableTotal,
            "minAgeSeconds": minAgeSeconds,
        ]
    }

    func text(locale: AppLocale = L10n.current) -> String {
        guard registryReadable else { return L10n.pick(locale, en: "Session registry unreadable", zh: "会话记录不可读") }
        if dbReadable && unverifiedDelegatedChats > 0 {
            return L10n.pick(locale,
                en: "Chat ownership or deletion result unresolved (\(unverifiedDelegatedChats)). Records retained.",
                zh: "有 \(unverifiedDelegatedChats) 个聊天归属或删除结果未确认，已保留记录。")
        }
        return L10n.doctorSessionCleanupText(
            productName: Product.name,
            totalSessions: totalSessions,
            reclaimableEmptyShells: reclaimableEmptyShells,
            staleRegistryCount: staleRegistryCount,
            reclaimableDelegatedChats: reclaimableDelegatedChats,
            unverifiedDelegatedChats: unverifiedDelegatedChats,
            dbReadable: dbReadable,
            minAgeSeconds: minAgeSeconds,
            reclaimableTotal: reclaimableTotal,
            locale: locale
        )
    }

    func rows(locale: AppLocale = L10n.current) -> [ReportRow] {
        [ReportRow(label: L10n.pick(locale, en: "sessions", zh: "会话"), status: status, detail: text(locale: locale))]
    }
}

struct DecryptCheckReport: Equatable {
    var ok: Bool
    var mode: String
    var alias: String?
    var storePath: String
    var keystoreState: String
    var loadedKeyVersions: [UInt32]
    var pk: Int64?
    var messageIndex: Int?
    var keyVersion: UInt32?
    var cipherBytes: Int?
    var plainBytes: Int?
    var textChars: Int?
    var activityBlockCount: Int?
    var topLevelVarints: [UInt64: UInt64]
    var error: String?
    var completionSignal: String? = nil
    var completenessState: String? = nil
    var segmentType: String? = nil
    var wasStopped: Bool? = nil
    var abortReason: String? = nil
    var deliveryStatus: String? = nil
    var thoughtChars: Int? = nil
    var waitingForUser: Bool? = nil
    var hasToolConsentBlock: Bool? = nil
    var hasElicitationsBlock: Bool? = nil
    var goalStatus: String? = nil
    var modelName: String? = nil
    var topLevelFieldNumbers: [UInt64] = []
    var unknownTopLevelFields: [UInt64] = []
    var unhandledMessageTreeFields: [String] = []

    func jsonObject() -> [String: Any] {
        var varints: [String: Any] = [:]
        for key in topLevelVarints.keys.sorted() {
            varints[String(key)] = NSNumber(value: topLevelVarints[key] ?? 0)
        }
        return [
            "ok": ok,
            "mode": mode,
            "alias": alias ?? NSNull(),
            "storePath": storePath,
            "keystoreState": keystoreState,
            "loadedKeyVersions": loadedKeyVersions.map { Int($0) },
            "pk": pk.map { NSNumber(value: $0) } ?? NSNull(),
            "messageIndex": messageIndex.map { NSNumber(value: $0) } ?? NSNull(),
            "keyVersion": keyVersion.map { NSNumber(value: $0) } ?? NSNull(),
            "cipherBytes": cipherBytes.map { NSNumber(value: $0) } ?? NSNull(),
            "plainBytes": plainBytes.map { NSNumber(value: $0) } ?? NSNull(),
            "textChars": textChars.map { NSNumber(value: $0) } ?? NSNull(),
            "activityBlockCount": activityBlockCount.map { NSNumber(value: $0) } ?? NSNull(),
            "topLevelVarints": varints,
            "topLevelFieldNumbers": topLevelFieldNumbers.map { NSNumber(value: $0) },
            "unknownTopLevelFields": unknownTopLevelFields.map { NSNumber(value: $0) },
            "unhandledMessageTreeFields": unhandledMessageTreeFields,
            "completionSignal": completionSignal ?? NSNull(),
            "completenessState": completenessState ?? NSNull(),
            "segmentType": segmentType ?? NSNull(),
            "wasStopped": wasStopped.map { $0 as Any } ?? NSNull(),
            "abortReason": abortReason ?? NSNull(),
            "deliveryStatus": deliveryStatus ?? NSNull(),
            "thoughtChars": thoughtChars.map { NSNumber(value: $0) } ?? NSNull(),
            "waitingForUser": waitingForUser.map { $0 as Any } ?? NSNull(),
            "hasToolConsentBlock": hasToolConsentBlock.map { $0 as Any } ?? NSNull(),
            "hasElicitationsBlock": hasElicitationsBlock.map { $0 as Any } ?? NSNull(),
            "goalStatus": goalStatus ?? NSNull(),
            "modelName": modelName ?? NSNull(),
            "error": error ?? NSNull(),
        ]
    }

    func rows(locale: AppLocale = L10n.current) -> [ReportRow] {
        let varintsSummary: String
        if topLevelVarints.isEmpty {
            varintsSummary = "-"
        } else {
            varintsSummary = topLevelVarints.keys.sorted().map { key in
                "\(key):\(topLevelVarints[key] ?? 0)"
            }.joined(separator: ",")
        }
        let resultDetail: String
        if ok {
            resultDetail = L10n.pick(locale, en: "ok", zh: "正常")
        } else if let error, !error.isEmpty {
            resultDetail = L10n.pick(locale, en: "failed: \(error)", zh: "失败: \(error)")
        } else {
            resultDetail = L10n.pick(locale, en: "failed", zh: "失败")
        }
        var rows = [
            ReportRow(label: L10n.pick(locale, en: "result", zh: "结果"), status: ok ? "PASS" : "FAIL", detail: resultDetail),
            ReportRow(label: L10n.pick(locale, en: "mode", zh: "模式"), status: "INFO", detail: mode),
            ReportRow(label: L10n.pick(locale, en: "alias", zh: "账号别名"), status: "INFO", detail: alias ?? L10n.pick(locale, en: "unknown", zh: "未知")),
            ReportRow(label: L10n.pick(locale, en: "store", zh: "存储"), status: "INFO", detail: storePath),
            ReportRow(label: L10n.pick(locale, en: "keystore", zh: "密钥库"), status: "INFO", detail: "\(keystoreState) versions=\(loadedKeyVersions.isEmpty ? "-" : loadedKeyVersions.map(String.init).joined(separator: ","))"),
            ReportRow(label: L10n.pick(locale, en: "row", zh: "行"), status: "INFO", detail: "pk=\(pk.map(String.init) ?? "-") idx=\(messageIndex.map(String.init) ?? "-") keyVersion=\(keyVersion.map(String.init) ?? "-")"),
            ReportRow(label: L10n.pick(locale, en: "bytes", zh: "字节"), status: "INFO", detail: "cipher=\(cipherBytes.map(String.init) ?? "-") plain=\(plainBytes.map(String.init) ?? "-") chars=\(textChars.map(String.init) ?? "-") act=\(activityBlockCount.map(String.init) ?? "-")"),
            ReportRow(label: L10n.pick(locale, en: "varints", zh: "varints"), status: "INFO", detail: varintsSummary),
            ReportRow(label: L10n.pick(locale, en: "phase2", zh: "phase2"), status: "INFO", detail: "comp=\(completenessState ?? "-") seg=\(segmentType ?? "-") signal=\(completionSignal ?? "-") stopped=\(flag(wasStopped)) abort=\(abortReason ?? "-") deliv=\(deliveryStatus ?? "-") wait=\(flag(waitingForUser)) consent=\(flag(hasToolConsentBlock)) elicit=\(flag(hasElicitationsBlock)) goal=\(goalStatus ?? "-") thChars=\(thoughtChars.map(String.init) ?? "-")"),
        ]
        if let modelName, !modelName.isEmpty {
            rows.append(ReportRow(label: L10n.pick(locale, en: "model", zh: "模型"), status: "INFO", detail: modelName))
        }
        if !unknownTopLevelFields.isEmpty || !unhandledMessageTreeFields.isEmpty {
            var driftParts: [String] = []
            if !unknownTopLevelFields.isEmpty {
                driftParts.append("top=[\(unknownTopLevelFields.map(String.init).joined(separator: ","))]")
            }
            if !unhandledMessageTreeFields.isEmpty {
                driftParts.append("f19=[\(unhandledMessageTreeFields.joined(separator: ","))]")
            }
            rows.append(ReportRow(
                label: L10n.pick(locale, en: "proto drift", zh: "协议字段漂移"),
                status: "WARN",
                detail: driftParts.joined(separator: " ")
            ))
        }
        if let error, !error.isEmpty, ok {
            rows.append(ReportRow(label: L10n.pick(locale, en: "error", zh: "错误"), status: "WARN", detail: error))
        }
        return rows
    }

    func text(locale: AppLocale = L10n.current) -> String {
        let lines = rows(locale: locale).map { "\($0.label): \($0.detail)" }
        return lines.joined(separator: "\n")
    }

    private func flag(_ value: Bool?) -> String {
        guard let value else { return "-" }
        return value ? "1" : "0"
    }
}
