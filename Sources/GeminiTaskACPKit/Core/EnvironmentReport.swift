import Foundation

struct EnvironmentReport: Equatable {
    var accessibilityTrusted = false
    var geminiInstalled = false
    var geminiRunning = false
    var mainWindow = false
    var geminiSignedIn: Bool?
    var screenLocked = false
    var displayAsleep = false
    var alias: String?
    var aliasSource = ""
    var storePath = ""
    var storeReadable = false
    var storeError: String?
    var connectedFolders: [String] = []
    var model: String?
    var notes: [String] = []
    var replySourceMode: String = "db"
    var decryptCheck: DecryptCheckReport? = nil
    var sessionCleanup: SessionCleanupReport? = nil

    var ready: Bool {
        accessibilityTrusted && geminiInstalled && geminiRunning && mainWindow
            && !screenLocked && !displayAsleep && storeReadable && geminiSignedIn != false
    }

    func jsonObject(checkDecryptFailed: Bool = false) -> [String: Any] {
        [
            "ok": ready && !checkDecryptFailed,
            "accessibilityTrusted": accessibilityTrusted,
            "geminiInstalled": geminiInstalled,
            "geminiRunning": geminiRunning,
            "mainWindow": mainWindow,
            "geminiSignedIn": geminiSignedIn ?? NSNull(),
            "screenLocked": screenLocked,
            "displayAsleep": displayAsleep,
            "alias": alias ?? NSNull(),
            "aliasSource": aliasSource,
            "storePath": storePath,
            "storeReadable": storeReadable,
            "storeError": storeError ?? NSNull(),
            "connectedFolders": connectedFolders,
            "model": model ?? NSNull(),
            "ready": ready,
            "notes": notes,
            "replySourceMode": replySourceMode,
            "decryptCheck": decryptCheck?.jsonObject() ?? NSNull(),
            "sessionCleanup": sessionCleanup?.jsonObject() ?? NSNull(),
        ]
    }

    func text() -> String {
        let signedInText: String
        switch geminiSignedIn {
        case .some(true): signedInText = "已登录"
        case .some(false): signedInText = "未登录"
        case .none: signedInText = "未知"
        }
        var lines = [
            "\(Product.name) doctor",
            "辅助功能: \(accessibilityTrusted ? "已授权" : "未授权")",
            "Gemini.app: \(geminiInstalled ? "已安装" : "未安装") / \(geminiRunning ? "运行中" : "未运行") / 主窗口 \(mainWindow ? "可读" : "不可读")",
            "登录: \(signedInText)",
            "锁屏: \(screenLocked ? "是" : "否")  休眠: \(displayAsleep ? "是" : "否")",
            "账号: \(alias ?? "(未知)")（\(aliasSource)）",
            "数据库: \(storePath)  可读: \(storeReadable ? "是" : "否")",
            "已授权目录: \(connectedFolders.isEmpty ? "无" : connectedFolders.joined(separator: ", "))",
            "当前模型: \(model ?? "-")",
            "回复源: \(replySourceMode)",
            "就绪: \(ready ? "是" : "否")",
        ]
        if let decryptCheck {
            lines.append(decryptCheck.text())
        }
        if let sessionCleanup {
            lines.append(sessionCleanup.text())
        }
        if let storeError, !storeError.isEmpty {
            lines.append("数据库错误: \(storeError)")
        }
        for note in notes {
            lines.append("说明: \(note)")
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
            return "会话清理: 共 \(totalSessions) 条记录，可回收空壳 \(reclaimableEmptyShells) 条；只读 DB 不可读，\(unverifiedDelegatedChats) 条已关闭/过期待清理子任务对话未能校验（运行 `\(Product.name) gc-chats` 预览）"
        }
        if reclaimableTotal == 0 {
            return "会话清理: 共 \(totalSessions) 条记录，暂无可回收的空壳、失效记录或已关闭/超过 \(minAgeSeconds)s 的子任务对话"
        }
        return "会话清理: 共 \(totalSessions) 条记录，可回收空壳 \(reclaimableEmptyShells) 条、DB 已消失仅需清记录 \(staleRegistryCount) 条、DB 仍存在的已关闭/过期待清理子任务对话 \(reclaimableDelegatedChats) 条（运行 `\(Product.name) gc-chats` 预览）"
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

    func text() -> String {
        let varintsSummary: String
        if topLevelVarints.isEmpty {
            varintsSummary = "-"
        } else {
            varintsSummary = topLevelVarints.keys.sorted().map { key in
                "\(key):\(topLevelVarints[key] ?? 0)"
            }.joined(separator: ",")
        }
        var lines = [
            "decrypt-check: \(ok ? "ok" : "failed")",
            "mode: \(mode)",
            "alias: \(alias ?? "(未知)")",
            "store: \(storePath)",
            "keystore: \(keystoreState) versions=\(loadedKeyVersions.map(String.init).joined(separator: ","))",
            "row: pk=\(pk.map(String.init) ?? "-") idx=\(messageIndex.map(String.init) ?? "-") keyVersion=\(keyVersion.map(String.init) ?? "-")",
            "bytes: cipher=\(cipherBytes.map(String.init) ?? "-") plain=\(plainBytes.map(String.init) ?? "-") chars=\(textChars.map(String.init) ?? "-") act=\(activityBlockCount.map(String.init) ?? "-")",
            "varints: \(varintsSummary)",
            "phase2: comp=\(completenessState ?? "-") seg=\(segmentType ?? "-") signal=\(completionSignal ?? "-") stopped=\(flag(wasStopped)) abort=\(abortReason ?? "-") deliv=\(deliveryStatus ?? "-") wait=\(flag(waitingForUser)) consent=\(flag(hasToolConsentBlock)) elicit=\(flag(hasElicitationsBlock)) goal=\(goalStatus ?? "-") thChars=\(thoughtChars.map(String.init) ?? "-")",
        ]
        if let modelName, !modelName.isEmpty {
            lines.append("model: \(modelName)")
        }
        if let error, !error.isEmpty {
            lines.append("error: \(error)")
        }
        return lines.joined(separator: "\n")
    }

    private func flag(_ value: Bool?) -> String {
        guard let value else { return "-" }
        return value ? "1" : "0"
    }
}
