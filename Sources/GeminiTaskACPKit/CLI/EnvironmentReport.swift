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
