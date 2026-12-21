import Foundation

struct GCChatsOptions: Equatable {
    var apply = false
    var all = false
    var olderThan: TimeInterval
    var json = false
    var help = false
}

struct GCChatsParseError: Error, CustomStringConvertible, Equatable {
    var description: String
    init(_ description: String) {
        self.description = description
    }
}

enum GCCandidateKind: String, Equatable {
    case emptyShell = "empty-shell"
    case staleRegistry = "stale-registry"
    case liveChat = "live-chat"
}

struct GCChatsSummary: Equatable {
    var apply: Bool
    var scope: String
    var olderThanSeconds: Int
    var totalSessions: Int = 0
    var emptyShellCount: Int = 0
    var staleRegistryCount: Int = 0
    var liveChatCount: Int = 0
    var deletedShellCount: Int = 0
    var deletedStaleRegistryCount: Int = 0
    var deletedChatCount: Int = 0
    var failedCount: Int = 0
    var skippedRecentCount: Int = 0
    var skippedUntaggedCount: Int = 0
    var skippedNonDelegatedCount: Int = 0

    func jsonObject() -> [String: Any] {
        [
            "ok": failedCount == 0,
            "mode": apply ? "apply" : "dry-run",
            "scope": scope,
            "olderThanSeconds": olderThanSeconds,
            "totalSessions": totalSessions,
            "emptyShellCount": emptyShellCount,
            "staleRegistryCount": staleRegistryCount,
            "liveChatCount": liveChatCount,
            "deletedShellCount": deletedShellCount,
            "deletedStaleRegistryCount": deletedStaleRegistryCount,
            "deletedChatCount": deletedChatCount,
            "failedCount": failedCount,
            "skippedRecentCount": skippedRecentCount,
            "skippedUntaggedCount": skippedUntaggedCount,
            "skippedNonDelegatedCount": skippedNonDelegatedCount,
        ]
    }

    func text() -> String {
        let modeLabel = apply ? "apply" : "dry-run（仅预览，未修改）"
        let scopeLabel = scope == "all" ? "all" : "delegated-only"
        var lines = [
            "\(Product.name) gc-chats [\(modeLabel)]",
            "范围: \(scopeLabel)  最小年龄: \(olderThanSeconds)s  会话总数: \(totalSessions)",
        ]
        if apply {
            lines.append(
                "已清理空壳: \(deletedShellCount)/\(emptyShellCount)  已同步清理失效记录: \(deletedStaleRegistryCount)/\(staleRegistryCount)  已删对话: \(deletedChatCount)/\(liveChatCount)  失败: \(failedCount)"
            )
        } else {
            lines.append(
                "可清理空壳: \(emptyShellCount)  DB 已消失可清记录: \(staleRegistryCount)  待删对话: \(liveChatCount)  失败: \(failedCount)"
            )
        }
        lines.append(
            "跳过: 未达 --older-than 阈值 \(skippedRecentCount)  未标记旧记录 \(skippedUntaggedCount)  非子任务 \(skippedNonDelegatedCount)"
        )
        if !apply && (emptyShellCount > 0 || staleRegistryCount > 0 || liveChatCount > 0) {
            lines.append("提示: 确认无误后附加 --apply 执行清理。")
        }
        return lines.joined(separator: "\n")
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

    var reclaimableTotal: Int {
        reclaimableEmptyShells + staleRegistryCount + reclaimableDelegatedChats
    }

    func jsonObject() -> [String: Any] {
        [
            "totalSessions": totalSessions,
            "reclaimableEmptyShells": reclaimableEmptyShells,
            "staleRegistryCount": staleRegistryCount,
            "reclaimableDelegatedChats": reclaimableDelegatedChats,
            "unverifiedDelegatedChats": unverifiedDelegatedChats,
            "dbReadable": dbReadable,
            "reclaimableTotal": reclaimableTotal,
            "minAgeSeconds": minAgeSeconds,
        ]
    }

    func text() -> String {
        if !dbReadable && unverifiedDelegatedChats > 0 {
            return "会话清理: 共 \(totalSessions) 条记录，可回收空壳 \(reclaimableEmptyShells) 条；只读 DB 不可读，\(unverifiedDelegatedChats) 条过期子任务对话未能校验（运行 `\(Product.name) gc-chats` 预览）"
        }
        if reclaimableTotal == 0 {
            return "会话清理: 共 \(totalSessions) 条记录，暂无超过 \(minAgeSeconds)s 的可回收空壳、失效记录或子任务对话"
        }
        return "会话清理: 共 \(totalSessions) 条记录，可回收空壳 \(reclaimableEmptyShells) 条、DB 已消失仅需清记录 \(staleRegistryCount) 条、DB 仍存在的过期子任务对话 \(reclaimableDelegatedChats) 条（运行 `\(Product.name) gc-chats` 预览）"
    }
}

enum GCChatsCommand {
    static let helpText = """
    用法: \(Product.name) gc-chats [--apply] [--delegated-only|--all] [--older-than <seconds>] [--json]

    清理 sessions.json 中的过期空壳记录与孤儿 Gemini 对话。
    默认 dry-run（只预览不修改），默认仅清理空壳与显式标记的子任务对话。
      --apply                  执行清理
      --delegated-only         仅清理空壳与子任务对话（默认）
      --all                    清理所有过期记录（含主对话与未标记旧记录）
      --older-than <seconds>   最小记录年龄（默认取 GEMINI_TASK_ACP_GC_MIN_AGE，默认 3600）
      --json                   输出 JSON
      -h, --help               显示本帮助
    退出码: 0 成功（含 --help），1 存在删除或读库失败，2 参数错误。
    """

    static func run(_ arguments: [String]) -> Int32 {
        let environment = ProcessInfo.processInfo.environment
        let sessions = SessionStore()
        let chatStore = PersistentChatStore()
        let driver = LiveGeminiAXDriver(sessions: sessions)
        let timeout = RuntimeConfig.deleteOnCloseTimeout(environment: environment)
        return run(
            arguments,
            sessions: sessions,
            environment: environment,
            now: Date().timeIntervalSince1970,
            chatExists: { chatUUID in
                guard let exists = try chatStore.withReader({ reader in
                    try reader.chatExists(chatUUID: chatUUID)
                }) else {
                    throw DriverError(message: "无法只读打开 ChatInfo2.store")
                }
                return exists
            },
            deleteChat: { chatUUID in
                let deleted = driver.deleteConversation(chatUUID: chatUUID, timeout: timeout)
                driver.releaseSession(chatUUID: chatUUID)
                return deleted
            },
            writeStdout: { FileHandle.standardOutput.write($0) }
        )
    }

    static func parseArguments(
        _ arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Result<GCChatsOptions, GCChatsParseError> {
        var options = GCChatsOptions(olderThan: RuntimeConfig.gcMinAge(environment: environment))
        var sawDelegatedOnly = false
        var sawAll = false
        var index = 0
        while index < arguments.count {
            let arg = arguments[index]
            switch arg {
            case "--help", "-h":
                options.help = true
                return .success(options)
            case "--apply":
                options.apply = true
            case "--delegated-only":
                sawDelegatedOnly = true
                options.all = false
            case "--all":
                sawAll = true
                options.all = true
            case "--json":
                options.json = true
            case "--older-than":
                guard index + 1 < arguments.count,
                      let seconds = Double(arguments[index + 1]),
                      seconds.isFinite,
                      seconds >= 0
                else {
                    return .failure(GCChatsParseError("--older-than 需要一个非负秒数"))
                }
                options.olderThan = seconds
                index += 1
            default:
                if arg.hasPrefix("--older-than=") {
                    let raw = String(arg.dropFirst("--older-than=".count))
                    guard let seconds = Double(raw), seconds.isFinite, seconds >= 0 else {
                        return .failure(GCChatsParseError("--older-than 需要一个非负秒数"))
                    }
                    options.olderThan = seconds
                } else {
                    return .failure(GCChatsParseError("无法识别的参数 \(arg)"))
                }
            }
            index += 1
        }
        if sawDelegatedOnly && sawAll {
            return .failure(GCChatsParseError("--delegated-only 与 --all 不能同时指定"))
        }
        return .success(options)
    }

    static func inspectReclaimable(
        sessions: SessionStore,
        now: TimeInterval = Date().timeIntervalSince1970,
        minAge: TimeInterval = RuntimeConfig.gcMinAge(),
        chatExists: ((String) throws -> Bool)? = nil
    ) -> SessionCleanupReport {
        let records = sessions.all()
        var emptyShells = 0
        var staleRegistry = 0
        var delegatedChats = 0
        var unverifiedDelegated = 0
        var dbReadable = chatExists != nil
        var existenceCache: [String: Bool] = [:]
        for record in records {
            guard now - record.updatedAt >= minAge else { continue }
            let chatUUID = record.chatUUID.trimmingCharacters(in: .whitespacesAndNewlines)
            if chatUUID.isEmpty {
                emptyShells += 1
                continue
            }
            guard record.isDelegated else { continue }
            guard let chatExists, dbReadable else {
                unverifiedDelegated += 1
                continue
            }
            if let exists = existenceCache[chatUUID] {
                if exists { delegatedChats += 1 } else { staleRegistry += 1 }
                continue
            }
            do {
                let exists = try chatExists(chatUUID)
                existenceCache[chatUUID] = exists
                if exists { delegatedChats += 1 } else { staleRegistry += 1 }
            } catch {
                dbReadable = false
                unverifiedDelegated += 1
            }
        }
        return SessionCleanupReport(
            totalSessions: records.count,
            reclaimableEmptyShells: emptyShells,
            staleRegistryCount: staleRegistry,
            reclaimableDelegatedChats: delegatedChats,
            unverifiedDelegatedChats: unverifiedDelegated,
            dbReadable: dbReadable,
            minAgeSeconds: max(0, Int(minAge.rounded()))
        )
    }

    @discardableResult
    static func execute(
        options: GCChatsOptions,
        sessions: SessionStore,
        now: TimeInterval,
        chatExists: (String) throws -> Bool,
        deleteChat: (String) -> Bool
    ) -> GCChatsSummary {
        let records = sessions.all()
        var summary = GCChatsSummary(
            apply: options.apply,
            scope: options.all ? "all" : "delegated-only",
            olderThanSeconds: max(0, Int(options.olderThan.rounded())),
            totalSessions: records.count
        )

        var existenceCache: [String: Result<Bool, Error>] = [:]
        var seenLiveChats: Set<String> = []
        var deleteOutcomes: [String: Bool] = [:]

        func lookupExists(_ chatUUID: String) -> Result<Bool, Error> {
            if let cached = existenceCache[chatUUID] {
                return cached
            }
            let result: Result<Bool, Error>
            do {
                result = .success(try chatExists(chatUUID))
            } catch {
                result = .failure(error)
            }
            existenceCache[chatUUID] = result
            return result
        }

        for record in records {
            if now - record.updatedAt < options.olderThan {
                summary.skippedRecentCount += 1
                continue
            }

            let chatUUID = record.chatUUID.trimmingCharacters(in: .whitespacesAndNewlines)
            if chatUUID.isEmpty {
                summary.emptyShellCount += 1
                if options.apply {
                    sessions.remove(record.sessionId)
                    summary.deletedShellCount += 1
                }
                continue
            }

            if !options.all {
                if record.isDelegated {
                    // Explicitly marked delegated sub-task: eligible.
                } else if record.clientKind == nil && record.threadId == nil {
                    summary.skippedUntaggedCount += 1
                    continue
                } else {
                    summary.skippedNonDelegatedCount += 1
                    continue
                }
            }

            switch lookupExists(chatUUID) {
            case .failure(let error):
                summary.failedCount += 1
                StderrLog.write(
                    "gc-chats: 读取 ChatInfo2.store 失败，跳过删除 sessionId=\(record.sessionId) chatUUID=\(chatUUID) err=\(error)"
                )
            case .success(false):
                summary.staleRegistryCount += 1
                if options.apply {
                    sessions.remove(record.sessionId)
                    summary.deletedStaleRegistryCount += 1
                }
            case .success(true):
                let firstSeen = seenLiveChats.insert(chatUUID).inserted
                if firstSeen {
                    summary.liveChatCount += 1
                }
                if options.apply {
                    let deleted: Bool
                    if let cached = deleteOutcomes[chatUUID] {
                        deleted = cached
                    } else {
                        let outcome = deleteChat(chatUUID)
                        deleteOutcomes[chatUUID] = outcome
                        deleted = outcome
                        if outcome {
                            summary.deletedChatCount += 1
                        } else {
                            summary.failedCount += 1
                            StderrLog.write(
                                "gc-chats: 删除对话失败，保留记录供下次重试 sessionId=\(record.sessionId) chatUUID=\(chatUUID)"
                            )
                        }
                    }
                    if deleted {
                        sessions.remove(record.sessionId)
                    }
                }
            }
        }

        return summary
    }

    static func run(
        _ arguments: [String],
        sessions: SessionStore,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        now: TimeInterval = Date().timeIntervalSince1970,
        chatExists: (String) throws -> Bool,
        deleteChat: (String) -> Bool,
        writeStdout: (Data) -> Void
    ) -> Int32 {
        let options: GCChatsOptions
        switch parseArguments(arguments, environment: environment) {
        case .failure(let error):
            StderrLog.write(error.description, prefixed: false)
            return 2
        case .success(let parsed):
            options = parsed
        }

        if options.help {
            writeStdout(Data((helpText + "\n").utf8))
            return 0
        }

        let summary = execute(
            options: options,
            sessions: sessions,
            now: now,
            chatExists: chatExists,
            deleteChat: deleteChat
        )

        if options.json {
            guard let data = try? JSONSerialization.data(
                withJSONObject: summary.jsonObject(),
                options: [.prettyPrinted, .withoutEscapingSlashes]
            ) else {
                StderrLog.write("gc-chats 无法编码")
                return 1
            }
            writeStdout(data)
            writeStdout(Data("\n".utf8))
        } else {
            writeStdout(Data((summary.text() + "\n").utf8))
        }

        return summary.failedCount == 0 ? 0 : 1
    }
}
