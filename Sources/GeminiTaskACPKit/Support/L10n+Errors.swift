import Foundation

/// Allows `Support` error rendering to inspect typed runtime error metadata without
/// creating a reverse dependency on `Core` (`DriverError`).
protocol LocalizedRuntimeError: Error {
    var errorKind: RuntimeErrorKind? { get }
    var invariantMessage: String { get }
}

extension L10n {
    enum Errors {
        /// Renders an `Error` for human-facing ACP/CLI output.
        /// For `zh-Hans`, prefers an exact-match English-to-zh translation first, then
        /// `RuntimeErrorKind`, and falls back to the invariant English message. For `en`,
        /// returns the invariant message first, then the kind.
        static func render(_ error: Error, locale: AppLocale = L10n.current) -> String {
            if let runtimeError = error as? LocalizedRuntimeError {
                return renderError(
                    kind: runtimeError.errorKind,
                    message: runtimeError.invariantMessage,
                    locale: locale
                )
            }
            return renderMessage(String(describing: error), locale: locale)
        }

        static func renderError(
            kind: RuntimeErrorKind?,
            message: String,
            locale: AppLocale = L10n.current
        ) -> String {
            switch locale {
            case .en:
                if !message.isEmpty { return message }
                if let kind { return renderKind(kind, locale: .en) }
                return message
            case .zhHans:
                if let exact = zhExactMessages[message] {
                    return exact
                }
                if let kind {
                    return renderKind(kind, locale: .zhHans)
                }
                return renderMessage(message, locale: .zhHans)
            }
        }

        static func renderKind(_ kind: RuntimeErrorKind, locale: AppLocale = L10n.current) -> String {
            switch kind {
            case .accessibilityDenied:
                return pick(
                    locale,
                    en: "Accessibility permission is not granted",
                    zh: "没有辅助功能权限"
                )
            case .notSignedIn:
                return pick(
                    locale,
                    en: "Gemini.app is not signed in. Open Gemini, sign in, and try again.",
                    zh: "Gemini.app 尚未登录。请先打开 Gemini 并登录，再重试。"
                )
            case .appNotRunning:
                return pick(
                    locale,
                    en: "Gemini.app is not running",
                    zh: "Gemini.app 没有在运行"
                )
            case .noMainWindow:
                return pick(
                    locale,
                    en: "No Gemini main window",
                    zh: "没有 Gemini 主窗口"
                )
            case .screenLocked:
                return pick(
                    locale,
                    en: "macOS is locked; WindowServer will not expose the main window to Accessibility.",
                    zh: "macOS 正在锁屏，WindowServer 不会把主窗口交给辅助功能。"
                )
            case .displayAsleep:
                return pick(
                    locale,
                    en: "The display is asleep; the main window is temporarily unreadable.",
                    zh: "显示器正在休眠，主窗口暂时不可读。"
                )
            case .newChatNotFound:
                return pick(
                    locale,
                    en: "Could not find \"New Chat\"",
                    zh: "没有找到「发起新对话」"
                )
            case .modelUnavailable(let requested, let current):
                return pick(
                    locale,
                    en: "Model \"\(requested)\" is not in the model picker; current model is \"\(current)\"",
                    zh: "模型选择器里没有「\(requested)」，当前是「\(current)」"
                )
            case .maybeSent:
                return pick(
                    locale,
                    en: "MAYBE_SENT: Send could not be confirmed after clicking Send. To avoid duplicate sending, it will not be retried automatically.",
                    zh: "MAYBE_SENT: 点击发送后未能确认是否发出，为避免重复发送不会自动重发。"
                )
            case .dbSendFailed:
                return pick(
                    locale,
                    en: "Gemini message send/response failed",
                    zh: "Gemini 消息发送/返回失败"
                )
            case .dbReplyUnavailable(let reason):
                return pick(
                    locale,
                    en: "DB reply temporarily unavailable: \(reason)",
                    zh: "DB 回复暂不可用: \(reason)"
                )
            case .dbReplyReadFailed(let reason):
                return pick(
                    locale,
                    en: "DB reply read failed: \(reason)",
                    zh: "DB 回复读取失败: \(reason)"
                )
            case .dbBaselineInvalid:
                return pick(
                    locale,
                    en: "DB baseline is invalid; cannot safely read conversation history",
                    zh: "DB 基线无效，无法安全读取会话历史"
                )
            case .imageInputInvalid(let detail):
                let localizedDetail = renderMessage(detail, locale: locale)
                return pick(
                    locale,
                    en: detail,
                    zh: localizedDetail
                )
            case .axLockTimeout(let seconds):
                return pick(
                    locale,
                    en: "Timed out after \(seconds)s waiting for another Gemini bridge instance to release Accessibility control.",
                    zh: "等待另一个 Gemini 桥接实例释放辅助功能控制超时（\(seconds) 秒）。"
                )
            case .axLockCancelled:
                return pick(
                    locale,
                    en: "Cancelled while waiting for Gemini Accessibility control.",
                    zh: "在等待 Gemini 辅助功能控制时已取消。"
                )
            case .failedTurnError(let retried):
                if retried {
                    return pick(
                        locale,
                        en: "Gemini.app reported a failed turn even after automatically clicking \"Try again\" once. Please retry.",
                        zh: "Gemini.app 报告回合失败，自动点击「重试」一次后仍未恢复，请稍后重试。"
                    )
                }
                return pick(
                    locale,
                    en: "Gemini.app reported a failed turn and could not be retried automatically. Please check Gemini.app and retry.",
                    zh: "Gemini.app 报告回合失败且无法自动点击「重试」，请检查 Gemini.app 后重试。"
                )
            }
        }

        /// Translates plain-string errors (`TurnObservation.error`, `deliveryFailureError`, etc.)
        /// when `locale == .zhHans`. Unknown strings pass through unchanged in English.
        static func renderMessage(_ message: String, locale: AppLocale = L10n.current) -> String {
            guard locale == .zhHans else { return message }
            if let exact = zhExactMessages[message] {
                return exact
            }
            if let reason = stripPrefix(message, "DB reply temporarily unavailable: ") {
                return "DB 回复暂不可用: \(reason)"
            }
            if let reason = stripPrefix(message, "DB reply read failed: ") {
                return "DB 回复读取失败: \(reason)"
            }
            if let detail = stripPrefix(message, "Failed to write to task input box (axErr="),
               detail.hasSuffix(")") {
                let code = String(detail.dropLast())
                return "写入任务输入框失败 (axErr=\(code))"
            }
            if let detail = stripPrefix(message, "Failed to clear task input box (axErr="),
               detail.hasSuffix(")") {
                let code = String(detail.dropLast())
                return "清空任务输入框失败 (axErr=\(code))"
            }
            if let detail = stripPrefix(message, "Failed to click send (axErr="),
               detail.hasSuffix(")") {
                let code = String(detail.dropLast())
                return "点击发送失败 (axErr=\(code))"
            }
            if let detail = stripPrefix(message, "Failed to select conversation in sidebar (axErr="),
               detail.hasSuffix(")") {
                let code = String(detail.dropLast())
                return "侧栏选中会话失败 (axErr=\(code))"
            }
            if let chatUUID = stripPrefix(message, "Conversation not found in sidebar: ") {
                return "侧栏没有会话 \(chatUUID)"
            }
            if let detail = stripPrefix(message, "Could not confirm new chat transition ("),
               detail.hasSuffix(")") {
                let reason = String(detail.dropLast())
                return "新建对话过渡无法确认（\(reason)）"
            }
            if let detail = stripPrefix(message, "No attachment chip detected after pasting image ("),
               detail.hasSuffix(")") {
                let fraction = String(detail.dropLast())
                return "粘贴图片后未检测到附件 chip（第 \(fraction) 张）"
            }
            if let detail = stripPrefix(message, "permission click blocked ("),
               let closeRange = detail.range(of: "); please handle it manually in Gemini.app"),
               closeRange.upperBound == detail.endIndex {
                let reason = String(detail[..<closeRange.lowerBound])
                return "权限卡片点击已拦截（\(reason)），请在 Gemini.app 中手动处理"
            }
            if let rest = stripPrefix(message, "failed to click the "),
               let midRange = rest.range(of: " button in Gemini.app after "),
               let endRange = rest.range(of: " attempt(s); try clicking it manually in Gemini.app"),
               endRange.upperBound == rest.endIndex,
               midRange.upperBound <= endRange.lowerBound {
                let decision = String(rest[..<midRange.lowerBound])
                let rounds = String(rest[midRange.upperBound..<endRange.lowerBound])
                let zhDecision = decision == "allow" ? "允许" : (decision == "deny" ? "拒绝" : decision)
                return "在 Gemini.app 中尝试 \(rounds) 次点击「\(zhDecision)」按钮均失败，请尝试在 Gemini.app 中手动点击"
            }
            return message
        }

        /// Maps known invariant English `EnvironmentReport.notes` strings to Simplified Chinese
        /// for display only (`EnvironmentReport.notes` and `--json` stay English).
        static func renderDoctorNote(_ note: String, locale: AppLocale = L10n.current) -> String {
            guard locale == .zhHans else { return note }
            if let exact = zhDoctorNotes[note] {
                return exact
            }
            let notFoundSuffix = " was not found. \(Product.name) will not launch it."
            if note.hasSuffix(notFoundSuffix) {
                let path = String(note.dropLast(notFoundSuffix.count))
                return "未找到 \(path)。\(Product.name) 不会自动启动它。"
            }
            return note
        }

        private static func stripPrefix(_ text: String, _ prefix: String) -> String? {
            guard text.hasPrefix(prefix) else { return nil }
            return String(text.dropFirst(prefix.count))
        }

        private static let zhExactMessages: [String: String] = [
            // Core / app / window errors
            "Accessibility permission is not granted": "没有辅助功能权限",
            "Gemini.app is not running": "Gemini.app 没有在运行",
            "Gemini.app is not signed in. Open Gemini, sign in, and try again.": "Gemini.app 尚未登录。请先打开 Gemini 并登录，再重试。",
            "No Gemini main window": "没有 Gemini 主窗口",
            "Window unavailable": "窗口不可用",
            "Main window disappeared during the operation": "主窗口在操作过程中消失了",
            "macOS is locked; WindowServer will not expose the main window to Accessibility.": "macOS 正在锁屏，WindowServer 不会把主窗口交给辅助功能。",
            "macOS screen stayed locked while applying the permission decision; unlock your Mac and retry or handle it in Gemini.app": "应用权限决定时 macOS 仍处于锁屏状态；请解锁 Mac 后重试，或在 Gemini.app 中手动处理。",
            "The display is asleep; the main window is temporarily unreadable.": "显示器正在休眠，主窗口暂时不可读。",

            // Composer & send
            "Both prompt and image attachments are empty": "提示词和图片附件均为空",
            "Task input box not found": "没有找到任务输入框",
            "Task input box still contains draft text": "任务输入框仍包含草稿文本",
            "Send button is unavailable": "发送按钮不可用",
            "Selected conversation changed before sending; aborted to avoid sending to the wrong chat.": "发送前当前选中的会话已切换，为避免发错对话已中止发送。",

            // Image input (AX paste)
            "Gemini main window not found while attaching images": "附加图片时找不到 Gemini 主窗口",
            "Task input box not found while attaching images": "附加图片时找不到任务输入框",
            "Clipboard was modified by another app; aborted image paste to avoid overwriting it": "剪贴板已被其他程序修改，为避免覆盖已中止图片粘贴",
            "Failed to write image file URL to clipboard": "写入图片文件 URL 到剪贴板失败",
            "Image attachment upload indicator did not disappear within the timeout": "图片附件上传指示器未在时限内消失",
            "Input box context menu did not appear; cannot paste image": "输入框右键菜单未出现，无法粘贴图片",
            "Paste menu item not found in input box context menu": "输入框右键菜单里未找到 Paste 菜单项",
            "Paste menu item in input box context menu is disabled": "输入框右键菜单中的 Paste 不可用",
            "Input box context menu did not close within the timeout": "输入框右键菜单未在时限内关闭",
            "Failed to press Paste menu item in input box context menu": "触发输入框 Paste 菜单项失败",

            // Session / new task / model picker
            "Could not find \"New Chat\"": "没有找到「发起新对话」",
            "New chat did not enter an editable state": "新建对话后没有进入可输入状态",
            "Did not switch to Task mode": "没有切到任务模式",
            "Cannot switch models: Gemini.app is not in Task mode": "无法切换模型：Gemini.app 当前不在任务模式",
            "Cannot read current model before cycling; aborting Next Model switch.": "切换前无法读取当前模型，已中止「下一个模型」切换。",
            "No menu bar available to switch models": "没有菜单栏，不能切换模型",
            "\"Next Model\" menu item not found": "菜单栏没有「下一个模型」",

            // New chat binding / submit
            "Unable to read Gemini session database snapshot.": "无法读取 Gemini 会话数据库快照。",
            "MAYBE_SENT: No new ZCHATUUID was observed after sending. To avoid duplicate sending, send was not clicked again.": "MAYBE_SENT: 发送后没有看到新的 ZCHATUUID。为避免重复发送，没有再点一次发送。",
            "MAYBE_SENT: New task send could not be confirmed (neither AX nor database confirmed). To avoid duplicate sending, it will not be retried automatically.": "MAYBE_SENT: 新建任务点击发送后未确认发出（AX 与数据库均未确认），为避免重复发送不会自动重发。",
            "MAYBE_SENT: Follow-up send could not be confirmed (neither AX nor database confirmed). To avoid duplicate sending, it will not be retried automatically.": "MAYBE_SENT: 续聊点击发送后未确认发出（AX 与数据库均未确认），为避免重复发送不会自动重发。",

            // DB reply coordinator / observation
            "Gemini message send/response failed": "Gemini 消息发送/返回失败",
            "DB baseline is invalid; cannot safely read conversation history": "DB 基线无效，无法安全读取会话历史",
            "Timed out waiting for new user message in Gemini DB (no-user-row-timeout; chat may be misbound or send failed)": "等待 Gemini 数据库中的新用户消息超时（no-user-row-timeout；会话可能绑定错误或发送失败）",
            "Timed out waiting for first assistant response row in Gemini DB (no-assistant-row-timeout)": "等待 Gemini 数据库中的首条助手回复超时（no-assistant-row-timeout）",
            "prompt attachments are not supported by this driver": "当前驱动不支持提示词附件",

            // PromptInputImageStore
            "Invalid inline image byte count": "内联图片字节数无效",
            "Temporary image directory is not safe (symlink rejected)": "临时图片目录不是安全目录（已拒绝符号链接）",
            "Unable to create temporary image directory": "无法创建临时图片目录",
            "Temporary image directory validation failed": "临时图片目录校验失败",
            "Unable to open temporary image directory": "无法打开临时图片目录",
            "Unable to create temporary image file": "无法创建临时图片文件",
            "Failed to write temporary image file": "写入临时图片文件失败",
            "Failed to sync temporary image file": "同步临时图片文件失败",
        ]

        private static let zhDoctorNotes: [String: String] = [
            "Accessibility permission is not granted; AX reads and writes will fail.":
                "未授予辅助功能权限，AX 读写将会失败。",
            "Gemini.app is not running.":
                "Gemini.app 未在运行。",
            "Gemini is not signed in. Sign in to Gemini.app before dispatching tasks.":
                "Gemini 尚未登录。请先登录 Gemini.app 再派发任务。",
            "Gemini is running, but no readable standard main window is available.":
                "Gemini 正在运行，但没有可读的标准主窗口。",
            "macOS is locked; WindowServer will not expose the main window to Accessibility.":
                "macOS 正在锁屏，WindowServer 不会把主窗口交给辅助功能。",
            "The display is asleep; the main window is temporarily unreadable.":
                "显示器正在休眠，主窗口暂时不可读。",
            "No parent directories are authorized for the current account. The first turn will still include the Working Directory, and Gemini will prompt for folder access as needed.":
                "当前账号尚未授权任何父目录。首回合仍会携带 Working Directory，Gemini 会在需要时提示授权文件夹访问。",
            "ChatInfo2.store does not exist or is not readable":
                "ChatInfo2.store 不存在或不可读",
        ]
    }
}
