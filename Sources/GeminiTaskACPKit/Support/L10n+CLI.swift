import Foundation

extension L10n {
    // MARK: - Display width (CJK/fullwidth = 2, combining/format/control = 0, other = 1)

    static func displayWidth(_ text: String) -> Int {
        var width = 0
        for scalar in text.unicodeScalars {
            width += scalarDisplayWidth(scalar)
        }
        return width
    }

    static func padDisplay(_ text: String, to targetWidth: Int) -> String {
        let current = displayWidth(text)
        guard current < targetWidth else { return text }
        return text + String(repeating: " ", count: targetWidth - current)
    }

    private static func scalarDisplayWidth(_ scalar: Unicode.Scalar) -> Int {
        let value = scalar.value
        if value < 0x20 || (value >= 0x7F && value <= 0x9F) {
            return 0
        }
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .enclosingMark, .format:
            return 0
        default:
            break
        }
        // Hangul Jamo medial vowels and final consonants
        if value >= 0x1160 && value <= 0x11FF {
            return 0
        }
        // Variation selectors (BMP & supplemental)
        if (value >= 0xFE00 && value <= 0xFE0F) || (value >= 0xE0100 && value <= 0xE01EF) {
            return 0
        }
        if isWideScalar(value) {
            return 2
        }
        return 1
    }

    private static func isWideScalar(_ v: UInt32) -> Bool {
        (v >= 0x1100 && v <= 0x115F)
            || v == 0x2329 || v == 0x232A
            || (v >= 0x2E80 && v <= 0x303E)
            || (v >= 0x3040 && v <= 0xA4CF)
            || (v >= 0xAC00 && v <= 0xD7A3)
            || (v >= 0xF900 && v <= 0xFAFF)
            || (v >= 0xFE10 && v <= 0xFE19)
            || (v >= 0xFE30 && v <= 0xFE6F)
            || (v >= 0xFF00 && v <= 0xFF60)
            || (v >= 0xFFE0 && v <= 0xFFE6)
            || (v >= 0x1F300 && v <= 0x1F64F)
            || (v >= 0x1F900 && v <= 0x1F9FF)
            || (v >= 0x1FA70 && v <= 0x1FAFF)
            || (v >= 0x20000 && v <= 0x2FFFD)
            || (v >= 0x30000 && v <= 0x3FFFD)
    }

    // MARK: - Top-level CLI

    static func cliHelpText(
        productName: String,
        versionLine: String,
        locale: AppLocale = L10n.current
    ) -> String {
        pick(
            locale,
            en: """
            \(versionLine)
            macOS ACP v1 stdio server for local Gemini.app (Task mode).

            Usage:
              \(productName)                     Start the ACP v1 stdio server (default)
              \(productName) <command> [options]

            Commands:
              config [key] [value]   View or change user settings
              doctor [--json]        Check environment readiness (read-only)
              help                   Show this help message

            Options:
              -h, --help             Show this help message
              -v, -V, --version      Print version information

            Run '\(productName) <command> --help' for command-specific options.
            Exit codes: 0 success, 1 runtime/check failure, 2 invalid arguments.

            """,
            zh: """
            \(versionLine)
            用于本地 Gemini.app（任务模式）的 macOS ACP v1 stdio 服务。

            用法:
              \(productName)                     启动 ACP v1 stdio 服务（默认）
              \(productName) <command> [options]

            命令:
              config [key] [value]   查看或修改用户配置
              doctor [--json]        检查环境就绪状态（只读）
              help                   显示此帮助信息

            选项:
              -h, --help             显示此帮助信息
              -v, -V, --version      打印版本信息

            运行 '\(productName) <command> --help' 查看命令专属选项。
            退出码: 0 成功, 1 运行时/检查失败, 2 参数无效。

            """
        )
    }

    static func cliUnknownCommand(
        _ command: String,
        productName: String,
        locale: AppLocale = L10n.current
    ) -> String {
        pick(
            locale,
            en: "Unknown command '\(command)'. Run '\(productName) help' for usage.",
            zh: "未知命令 '\(command)'。运行 '\(productName) help' 查看用法。"
        )
    }

    static func cliHelpUnexpectedArg(
        _ command: String,
        productName: String,
        locale: AppLocale = L10n.current
    ) -> String {
        pick(
            locale,
            en: "'help' does not accept arguments. Run '\(productName) \(command) --help' instead.",
            zh: "'help' 不接受参数。请改用 '\(productName) \(command) --help'。"
        )
    }

    // MARK: - config

    static func configHelpText(
        productName: String,
        locale: AppLocale = L10n.current
    ) -> String {
        let keyLines = UserConfigKey.allCases.map { key in
            "  \(key.rawValue.padding(toLength: 17, withPad: " ", startingAt: 0)) \(key.allowedValuesDescription)  (default: \(key.defaultValue))"
        }.joined(separator: "\n")
        return pick(
            locale,
            en: """
            Usage:
              \(productName) config                  List all settings with source
              \(productName) config <key>            Get effective value
              \(productName) config <key> <value>    Set value in config.json
              \(productName) config --unset <key>    Remove key from config.json

            Keys:
            \(keyLines)

            Precedence: environment variable > config.json > built-in default.
            Exit codes: 0 success, 1 corrupt/unwritable config file, 2 invalid arguments.
            """,
            zh: """
            用法:
              \(productName) config                  查看全部配置及来源
              \(productName) config <key>            查看生效值
              \(productName) config <key> <value>    写入 config.json
              \(productName) config --unset <key>    从 config.json 移除键

            支持的配置键:
            \(keyLines)

            优先级: 环境变量 > config.json > 内置默认值。
            退出码: 0 成功, 1 配置文件损坏或不可写, 2 参数无效。
            """
        )
    }

    static func configUnknownKey(_ key: String, locale: AppLocale = L10n.current) -> String {
        let valid = UserConfigKey.allCases.map(\.rawValue).joined(separator: ", ")
        return pick(
            locale,
            en: "Unknown config key '\(key)'. Valid keys: \(valid).",
            zh: "未知的配置键 '\(key)'。可用键: \(valid)。"
        )
    }

    static func configInvalidValue(_ key: String, reason: String, locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "Invalid value for '\(key)': \(reason).",
            zh: "'\(key)' 的值无效: \(reason)。"
        )
    }

    static func configMissingKey(locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "Missing required config key.", zh: "缺少必需的配置键。")
    }

    static func configUnexpectedArgument(_ argument: String, locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "Unexpected argument '\(argument)'.", zh: "未预期的参数 '\(argument)'。")
    }

    static func configCorruptFile(_ path: String, reason: String, locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "Refusing to modify corrupt config file \(path): \(reason). Fix or remove it first.",
            zh: "拒绝修改已损坏的配置文件 \(path): \(reason)。请先修复或删除该文件。"
        )
    }

    // MARK: - authorize-keychain

    static func authorizeKeychainHelpText(
        productName: String,
        locale: AppLocale = L10n.current
    ) -> String {
        pick(
            locale,
            en: """
            Usage: \(productName) authorize-keychain [--json]

            Request Keychain access and run a metadata-only decrypt verification.
            Never prints key material or chat plaintext.

            Options:
              --json      Output machine-readable JSON metadata
              -h, --help  Show this help message

            Exit codes: 0 Keychain authorized, 1 denied/missing/error, 2 invalid arguments.
            """,
            zh: """
            用法: \(productName) authorize-keychain [--json]

            请求钥匙串访问权限并执行纯元数据解密验证。不输出任何密钥或聊天明文。

            选项:
              --json      输出机器可读的 JSON 元数据
              -h, --help  显示此帮助信息

            退出码: 0 钥匙串已授权, 1 拒绝/缺失/错误, 2 参数无效。
            """
        )
    }

    static func authorizeKeychainUnknownArgument(_ argument: String, locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "unknown argument \(argument)",
            zh: "无法识别的参数 \(argument)"
        )
    }

    // MARK: - doctor

    static func doctorHelpText(
        productName: String,
        locale: AppLocale = L10n.current
    ) -> String {
        pick(
            locale,
            en: """
            Usage: \(productName) doctor [--json]

            Check Accessibility, host Accessibility snapshot, Gemini.app, sign-in, screen lock,
            display, account, ChatInfo2.store, non-interactive Keychain readiness, authorized folders,
            current model, and session cleanup status.
            Read-only: never writes files, calls RPC, or triggers permission prompts.

            Options:
              --json      Output machine-readable JSON report
              -h, --help  Show this help message

            Exit codes: 0 check completed (inspect status/JSON 'ok' for readiness), 2 invalid arguments.
            """,
            zh: """
            用法: \(productName) doctor [--json]

            检查辅助功能、宿主辅助功能快照、Gemini.app、登录状态、锁屏、显示器、账号、
            ChatInfo2.store、非交互钥匙串就绪状态、已授权目录、当前模型及会话清理状态。
            纯只读：不会写入文件、调用 RPC 或触发任何权限弹窗。

            选项:
              --json      输出机器可读的 JSON 报告
              -h, --help  显示此帮助信息

            退出码: 0 检查完成（是否就绪请查看状态或 JSON 'ok' 字段）, 2 参数无效。
            """
        )
    }

    static func doctorUnknownArgument(_ argument: String, locale: AppLocale = L10n.current) -> String {
        if argument == "--check-decrypt" {
            return pick(locale, en: "doctor is read-only. For Keychain authorization, run `\(Product.name) setup` interactively.",
                        zh: "doctor 只做只读检查。请在交互式终端运行 `\(Product.name) setup` 授权钥匙串。")
        }
        if argument == "--bundle" || argument.hasPrefix("--bundle=") {
            return pick(locale, en: "To create a diagnostic bundle, use `\(Product.name) bugreport --out <path>`.",
                        zh: "请使用 `\(Product.name) bugreport --out <path>` 生成诊断包。")
        }
        return pick(
            locale,
            en: "unknown argument \(argument)",
            zh: "无法识别的参数 \(argument)"
        )
    }

    static func doctorReadOnlyTag(locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "(read-only)", zh: "（只读）")
    }

    static func doctorSummaryHeading(locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "Summary:", zh: "摘要:")
    }

    static func doctorNextStepHeading(locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "Next step:", zh: "下一步:")
    }

    static func doctorSummaryLine(
        overallOK: Bool,
        failed: Int,
        warned: Int,
        passed: Int,
        info: Int,
        skipped: Int,
        locale: AppLocale = L10n.current
    ) -> String {
        var parts: [String] = []
        if failed > 0 {
            parts.append(pick(locale, en: "\(failed) failed", zh: "\(failed) 项失败"))
        }
        if warned > 0 {
            parts.append(pick(
                locale,
                en: warned == 1 ? "1 warning" : "\(warned) warnings",
                zh: "\(warned) 项警告"
            ))
        }
        if passed > 0 {
            parts.append(pick(locale, en: "\(passed) passed", zh: "\(passed) 项通过"))
        }
        if info > 0 {
            parts.append(pick(locale, en: "\(info) info", zh: "\(info) 项信息"))
        }
        if skipped > 0 {
            parts.append(pick(locale, en: "\(skipped) skipped", zh: "\(skipped) 项跳过"))
        }
        let state = overallOK
            ? pick(locale, en: "ready", zh: "就绪")
            : pick(locale, en: "not ready", zh: "未就绪")
        guard !parts.isEmpty else { return state }
        let separator = pick(locale, en: ", ", zh: "，")
        return pick(locale, en: "\(state) (\(parts.joined(separator: separator)))", zh: "\(state)（\(parts.joined(separator: separator))）")
    }

    static func doctorSessionCleanupText(
        productName: String,
        totalSessions: Int,
        reclaimableEmptyShells: Int,
        staleRegistryCount: Int,
        reclaimableDelegatedChats: Int,
        unverifiedDelegatedChats: Int,
        dbReadable: Bool,
        minAgeSeconds: Int,
        reclaimableTotal: Int,
        locale: AppLocale = L10n.current
    ) -> String {
        if !dbReadable && unverifiedDelegatedChats > 0 {
            return pick(
                locale,
                en: "\(totalSessions) tracked; empty shells: \(reclaimableEmptyShells); read-only DB unreadable; \(unverifiedDelegatedChats) closed/stale delegated chats could not be verified (run `\(productName) gc-chats` to preview)",
                zh: "已记录 \(totalSessions) 个；空壳: \(reclaimableEmptyShells)；只读 DB 不可读；\(unverifiedDelegatedChats) 个已关闭/过期子任务对话无法校验（运行 `\(productName) gc-chats` 预览）"
            )
        }
        if reclaimableTotal == 0 {
            return pick(
                locale,
                en: "\(totalSessions) tracked; no reclaimable empty shells, stale entries, or closed delegated chats older than \(minAgeSeconds)s",
                zh: "已记录 \(totalSessions) 个；没有超过 \(minAgeSeconds)s 的可清理空壳、失效记录或已关闭子任务对话"
            )
        }
        return pick(
            locale,
            en: "\(totalSessions) tracked; empty shells: \(reclaimableEmptyShells), missing from DB: \(staleRegistryCount), closed/stale delegated chats still in DB: \(reclaimableDelegatedChats) (run `\(productName) gc-chats` to preview)",
            zh: "已记录 \(totalSessions) 个；空壳: \(reclaimableEmptyShells)，DB 已消失: \(staleRegistryCount)，仍在 DB 中的已关闭/过期子任务对话: \(reclaimableDelegatedChats)（运行 `\(productName) gc-chats` 预览）"
        )
    }

    // MARK: - gc-chats

    static func gcChatsHelpText(
        productName: String,
        locale: AppLocale = L10n.current
    ) -> String {
        pick(
            locale,
            en: """
            Usage: \(productName) gc-chats [--apply] [--delegated-only|--all] [--older-than <seconds>] [--json]

            Clean up expired empty-shell records and orphan Gemini conversations in sessions.json.
            Runs in dry-run mode (preview only) by default and targets only empty shells and
            explicitly marked delegated conversations. Closed chats bypass the default age only.
            Explicit --older-than uses the later of updatedAt and closedAt for every record.

            Options:
              --apply                  Execute cleanup
              --delegated-only         Clean only empty shells and delegated conversations (default)
              --all                    Clean all expired or closed pending-deletion records
                                       (including main and untagged legacy records)
              --older-than <seconds>   Minimum record age (default: GEMINI_TASK_ACP_GC_MIN_AGE or 3600;
                                       explicit values also cover closed chats)
              --json                   Output JSON
              -h, --help               Show this help message

            Exit codes: 0 success (including --help), 1 deletion or DB read failure, 2 invalid arguments.
            """,
            zh: """
            用法: \(productName) gc-chats [--apply] [--delegated-only|--all] [--older-than <seconds>] [--json]

            清理 sessions.json 中过期的空壳记录和孤儿 Gemini 对话。
            默认以 dry-run 模式（仅预览）运行，且仅处理空壳和显式标记的子任务对话。
            已关闭对话仅豁免默认年龄。显式 --older-than 对所有记录按 updatedAt 与 closedAt 较晚者计算。

            选项:
              --apply                  执行清理
              --delegated-only         仅清理空壳和子任务对话（默认）
              --all                    清理所有过期或已关闭的待删记录（包括主会话及未标记旧记录）
              --older-than <seconds>   最小记录年龄（默认: GEMINI_TASK_ACP_GC_MIN_AGE 或 3600；
                                       显式值同样适用于已关闭对话）
              --json                   输出 JSON
              -h, --help               显示此帮助信息

            退出码: 0 成功（含 --help）, 1 删除或 DB 读取失败, 2 参数无效。
            """
        )
    }

    static func gcChatsErrorOlderThan(locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "--older-than requires a non-negative number of seconds",
            zh: "--older-than 需要一个非负秒数"
        )
    }

    static func gcChatsErrorUnknownArg(_ arg: String, locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "unrecognized argument \(arg)",
            zh: "无法识别的参数 \(arg)"
        )
    }

    static func gcChatsErrorScopeConflict(locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "--delegated-only and --all cannot be specified together",
            zh: "--delegated-only 与 --all 不能同时指定"
        )
    }

    static func gcChatsSummaryText(
        productName: String,
        apply: Bool,
        scope: String,
        olderThanSeconds: Int,
        totalSessions: Int,
        emptyShellCount: Int,
        staleRegistryCount: Int,
        liveChatCount: Int,
        deletedShellCount: Int,
        deletedStaleRegistryCount: Int,
        deletedChatCount: Int,
        failedCount: Int,
        skippedRecentCount: Int,
        skippedUntaggedCount: Int,
        skippedNonDelegatedCount: Int,
        registryStatusLabel: String? = nil,
        locale: AppLocale = L10n.current
    ) -> String {
        let modeLabel = apply
            ? pick(locale, en: "apply", zh: "apply")
            : pick(locale, en: "dry-run (preview only, no changes)", zh: "dry-run（仅预览，未修改）")
        let scopeLabel = scope == "all" ? "all" : "delegated-only"
        var lines = [
            "\(productName) gc-chats [\(modeLabel)]",
            pick(
                locale,
                en: "scope: \(scopeLabel)  min age: \(olderThanSeconds)s  total sessions: \(totalSessions)",
                zh: "范围: \(scopeLabel)  最小年龄: \(olderThanSeconds)s  会话总数: \(totalSessions)"
            ),
        ]
        if apply {
            lines.append(pick(
                locale,
                en: "cleaned shells: \(deletedShellCount)/\(emptyShellCount)  cleaned stale entries: \(deletedStaleRegistryCount)/\(staleRegistryCount)  deleted chats: \(deletedChatCount)/\(liveChatCount)  failed: \(failedCount)",
                zh: "已清理空壳: \(deletedShellCount)/\(emptyShellCount)  已同步清理失效记录: \(deletedStaleRegistryCount)/\(staleRegistryCount)  已删对话: \(deletedChatCount)/\(liveChatCount)  失败: \(failedCount)"
            ))
        } else {
            lines.append(pick(
                locale,
                en: "reclaimable shells: \(emptyShellCount)  missing from DB: \(staleRegistryCount)  chats to delete: \(liveChatCount)  failed: \(failedCount)",
                zh: "可清理空壳: \(emptyShellCount)  DB 已消失可清记录: \(staleRegistryCount)  待删对话: \(liveChatCount)  失败: \(failedCount)"
            ))
        }
        lines.append(pick(
            locale,
            en: "skipped: below --older-than \(skippedRecentCount)  untagged legacy \(skippedUntaggedCount)  non-delegated \(skippedNonDelegatedCount)",
            zh: "跳过: 未达 --older-than 阈值 \(skippedRecentCount)  未标记旧记录 \(skippedUntaggedCount)  非子任务 \(skippedNonDelegatedCount)"
        ))
        if let registryStatusLabel, !registryStatusLabel.isEmpty {
            lines.append(pick(
                locale,
                en: "registry: \(registryStatusLabel)",
                zh: "注册表: \(registryStatusLabel)"
            ))
        }
        if !apply && (emptyShellCount > 0 || staleRegistryCount > 0 || liveChatCount > 0) {
            lines.append(pick(
                locale,
                en: "Tip: pass --apply to execute cleanup once verified.",
                zh: "提示: 确认无误后附加 --apply 执行清理。"
            ))
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - probe-db

    static func probeDBHelpText(productName: String, locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: """
            Usage: \(productName) probe-db [--json] [--watch] [--samples <n>] [--interval-ms <ms>] [--chat <uuid>] [--pk <rowid>] [--dump-proto] [--no-interaction]

            Read-only inspection of ChatInfo2.store decryption samples for debugging.

            Options:
              --json             Output JSON
              --watch            Poll repeatedly
              --samples <n>      Number of samples in watch mode (default: 8, range 1..60)
              --interval-ms <ms> Poll interval in milliseconds (default: 250, range 50..5000)
              --chat <uuid>      Target chat UUID
              --pk <rowid>       Inspect a specific SQLite row id
              --dump-proto       Dump protobuf for --pk
              --no-interaction   Do not prompt for Keychain access
              -h, --help         Show this help message

            Exit codes: 0 success (including --help), 1 probe failure, 2 invalid arguments.
            """,
            zh: """
            用法: \(productName) probe-db [--json] [--watch] [--samples <n>] [--interval-ms <ms>] [--chat <uuid>] [--pk <rowid>] [--dump-proto] [--no-interaction]

            以只读方式检查 ChatInfo2.store 的解密样本，用于调试。

            选项:
              --json             输出 JSON
              --watch            持续轮询
              --samples <n>      watch 模式采样次数（默认 8，范围 1..60）
              --interval-ms <ms> 轮询间隔毫秒（默认 250，范围 50..5000）
              --chat <uuid>      目标 chat UUID
              --pk <rowid>       检查指定 SQLite row id
              --dump-proto       为 --pk 导出 protobuf
              --no-interaction   不提示 Keychain 访问
              -h, --help         显示此帮助信息

            退出码: 0 成功（含 --help）, 1 探测失败, 2 参数无效。
            """
        )
    }

    static func probeDBErrorPKValue(locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "--pk requires a value", zh: "--pk 需要一个值")
    }

    static func probeDBErrorSamplesInt(locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "--samples requires a positive integer", zh: "--samples 需要一个正整数")
    }

    static func probeDBErrorSamplesRange(locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "--samples must be between 1 and 60", zh: "--samples 需要在 1 到 60 之间")
    }

    static func probeDBErrorIntervalInt(locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "--interval-ms requires a positive integer", zh: "--interval-ms 需要一个正整数")
    }

    static func probeDBErrorIntervalRange(locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "--interval-ms must be between 50 and 5000", zh: "--interval-ms 需要在 50 到 5000 之间")
    }

    static func probeDBErrorChatID(locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "--chat requires a chat id", zh: "--chat 需要一个会话 id")
    }

    static func probeDBErrorPKInt(locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "--pk requires a positive integer", zh: "--pk 需要一个正整数")
    }

    static func probeDBErrorDumpProtoRequiresPK(locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "--dump-proto requires --pk", zh: "--dump-proto 需要同时指定 --pk")
    }

    static func probeDBErrorUnknownArg(_ argument: String, locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "unrecognized argument \(argument)", zh: "无法识别的参数 \(argument)")
    }

    static func probeDBPKNotFound(_ pk: Int64, locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "probe-db: pk=\(pk) not found or empty blob", zh: "probe-db: pk=\(pk) 未找到或数据为空")
    }

    static func probeDBPKFailed(_ pk: Int64, reason: String, locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "probe-db: pk=\(pk) failed: \(reason)", zh: "probe-db: pk=\(pk) 失败: \(reason)")
    }

    static func probeDBLabelStore(locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "store", zh: "存储")
    }

    static func probeDBLabelChat(locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "chat", zh: "会话")
    }

    static func probeDBLabelKeystore(locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "keystore", zh: "密钥库")
    }

    static func probeDBLabelRow(locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "row", zh: "行")
    }

    static func probeDBLabelDecoded(locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "decoded", zh: "解码")
    }

    static func probeDBLabelError(locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "error", zh: "错误")
    }

    static func probeDBTruncated(_ maxLines: Int, locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "  ... (truncated at \(maxLines) lines)", zh: "  ...（已在 \(maxLines) 行处截断）")
    }

    // MARK: - bugreport

    static func bugreportHelpText(
        productName: String,
        locale: AppLocale = L10n.current
    ) -> String {
        pick(
            locale,
            en: """
            Usage: \(productName) bugreport [--out <path>] [--turns <N>] [--check-decrypt] [--dir] [--json]

            Create a redacted, metadata-only diagnostic bundle (.zip by default) suitable for attaching
            to a GitHub issue. Always excludes traces/, last-trace.jsonl, sessions.json, media/,
            artifacts/, tmp-input/, Keychain secrets, and all chat plaintext.

            Options:
              --out <path>     Output archive or directory path (default: ~/.config/\(productName)/bugreports/)
              --turns <N>      Number of recent metadata-only turns/*.log files to include (0..30, default: 5)
              --check-decrypt  Include metadata-only decrypt & protobuf field fingerprint (may prompt Keychain)
              --dir            Output an uncompressed directory instead of a .zip archive
              --json           Output machine-readable JSON summary
              -h, --help       Show this help message

            Exit codes: 0 success, 1 bundle creation failure, 2 invalid arguments.
            """,
            zh: """
            用法: \(productName) bugreport [--out <path>] [--turns <N>] [--check-decrypt] [--dir] [--json]

            生成脱敏的纯元数据诊断包（默认输出 .zip），可直接附在 GitHub Issue 中用于排障。
            强制排除 traces/、last-trace.jsonl、sessions.json、media/、artifacts/、tmp-input/、
            钥匙串密钥及一切聊天明文内容。

            选项:
              --out <path>     输出压缩包或目录路径（默认: ~/.config/\(productName)/bugreports/）
              --turns <N>      包含最近 N 轮纯元数据 turns/*.log（0..30，默认: 5）
              --check-decrypt  附带纯元数据解密与协议字段指纹（可能触发钥匙串授权）
              --dir            输出未压缩目录而非 .zip 压缩包
              --json           输出机器可读的 JSON 摘要
              -h, --help       显示此帮助信息

            退出码: 0 成功, 1 生成诊断包失败, 2 参数无效。
            """
        )
    }

    static func bugreportErrorOutPath(locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "--out requires a non-empty path", zh: "--out 需要一个非空路径")
    }

    static func bugreportErrorTurnsRange(max: Int, locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "--turns requires an integer between 0 and \(max)",
            zh: "--turns 需要一个 0 到 \(max) 之间的整数"
        )
    }

    static func bugreportErrorUnknownArg(_ argument: String, locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "unrecognized argument \(argument)", zh: "无法识别的参数 \(argument)")
    }

    static func bugreportSummaryText(
        productName: String,
        outputPath: String,
        format: String,
        included: [String],
        excluded: [String],
        checkDecryptIncluded: Bool,
        locale: AppLocale = L10n.current
    ) -> String {
        let includedList = included.joined(separator: ", ")
        let excludedList = excluded.joined(separator: ", ")
        let decryptLabel = checkDecryptIncluded
            ? pick(locale, en: "included (metadata only)", zh: "已包含（仅元数据）")
            : pick(locale, en: "skipped (pass --check-decrypt to include proto fingerprint)", zh: "已跳过（传 --check-decrypt 可附带协议指纹）")
        return pick(
            locale,
            en: """
            \(productName) bugreport (\(format))
              output:   \(outputPath)
              included: \(includedList)
              excluded: \(excludedList)
              decrypt:  \(decryptLabel)
              privacy:  Home paths, /Users/<name>, and store aliases were redacted; no chat content or Keychain secrets were included.
            """,
            zh: """
            \(productName) bugreport (\(format))
              输出路径: \(outputPath)
              已包含:   \(includedList)
              已排除:   \(excludedList)
              解密指纹: \(decryptLabel)
              隐私说明: 已自动脱敏本机用户名、主目录路径与账号别名；不包含任何聊天正文、对话标题或钥匙串密钥。
            """
        )
    }
}
