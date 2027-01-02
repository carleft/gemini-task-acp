import Foundation

extension L10n {
    static func streamingEarlierTextRevisionNotice(locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "\n\n---\n**Note:** Earlier streamed text was corrected to match the final reply.\n\n",
            zh: "\n\n---\n**注意：** 先前流式输出的正文已校正为与最终回复一致。\n\n"
        )
    }

    static func streamingEarlierTextFailureNotice(locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "\n\n---\n**Note:** Earlier streamed text was revised before the turn ended.\n\n",
            zh: "\n\n---\n**注意：** 本回合结束前，先前流式输出的正文曾被修订。\n\n"
        )
    }

    static func acpImageUnavailable(locale: AppLocale) -> String {
        pick(locale, en: "A generated image could not be verified or delivered.",
             zh: "有生成的图片无法核实或交付。")
    }

    // MARK: - ACP JSON-RPC & Server Messages

    static func acpListSeparator(locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "; ", zh: "；")
    }

    static func acpAuthenticateUnsupported(
        productTitle: String = Product.title,
        locale: AppLocale = L10n.current
    ) -> String {
        pick(
            locale,
            en: "authMethods is empty. \(productTitle) reuses the signed-in local Gemini.app and does not perform separate ACP authentication.",
            zh: "authMethods 为空。\(productTitle) 复用本机已经登录的 Gemini.app，不另做 ACP 登录。"
        )
    }

    static func acpLoadSessionUnsupported(locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "loadSession is false and history replay is not supported. Use session/resume for existing sessions.",
            zh: "loadSession 为 false，不会重放历史。已有会话请用 session/resume。"
        )
    }

    static func acpRequireInitialized(locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "Call initialize first", zh: "请先调用 initialize")
    }

    static func acpKeychainWaiting(locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "Waiting for you to grant Keychain access (Gemini Safe Storage). Choose \"Always Allow\" in the system dialog to continue automatically.",
            zh: "正在等待你授予 Keychain 访问权限（Gemini Safe Storage）。请在系统弹窗中选择“始终允许”，授权后会自动继续。"
        )
    }

    static func acpKeychainAuthorized(locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "\n\nKeychain access granted. Continuing.",
            zh: "\n\n已获得 Keychain 访问权限，继续处理。"
        )
    }

    static func acpKeychainDenied(locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "\n\nKeychain access was not granted; unable to read Gemini session key.",
            zh: "\n\nKeychain 访问未授权，无法读取 Gemini 会话密钥。"
        )
    }

    static func acpCwdMustBeAbsolute(locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "cwd must be an absolute path", zh: "cwd 必须是绝对路径")
    }

    static func acpUnknownSession(locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "Unknown session", zh: "未知会话")
    }

    static func acpResumeCwdMismatch(locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "session/resume cwd must match the cwd used when creating the session",
            zh: "session/resume 的 cwd 必须和创建会话时相同"
        )
    }

    static func acpUnknownConfigOption(_ configID: String, locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "Unknown config option \(configID)", zh: "未知配置项 \(configID)")
    }

    static func acpConfigOptionRequiresModelValue(locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "session/set_config_option requires a model value",
            zh: "session/set_config_option 需要模型 value"
        )
    }

    static func acpModelNotSwitchable(_ model: String, locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "Cannot switch to model: \(model)", zh: "当前不可切换到模型：\(model)")
    }

    static func acpModelIDRequired(locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "modelId is required", zh: "需要 modelId")
    }

    static func acpUnsupportedPromptBlockTypes(
        _ types: String,
        locale: AppLocale = L10n.current
    ) -> String {
        pick(
            locale,
            en: "Unsupported prompt content block types: \(types) (supported: text, image, resource, resource_link)",
            zh: "不支持的 prompt 内容块类型：\(types)（当前仅支持 text、image、resource、resource_link）"
        )
    }

    static func acpEmptyPrompt(locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "prompt contains no usable text, image, resource, or resource_link",
            zh: "prompt 里没有可用的 text、image、resource 或 resource_link"
        )
    }

    static func acpTurnAlreadyInProgress(locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "This session already has a turn in progress",
            zh: "这个会话已有正在进行的回合"
        )
    }

    static func acpProcessInputImageFailed(
        _ detail: String?,
        locale: AppLocale = L10n.current
    ) -> String {
        let resolved = detail ?? pick(locale, en: "unknown error", zh: "未知错误")
        return pick(
            locale,
            en: "Failed to process input image: \(resolved)",
            zh: "处理输入图片失败：\(resolved)"
        )
    }

    static func acpTurnFailed(locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "Turn failed", zh: "回合失败")
    }

    static func acpTurnOutcomeUnknown(locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "Turn outcome could not be verified", zh: "无法确认回合结果")
    }

    static func acpTurnDeliveryFailed(locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "Output stream closed before the turn finished", zh: "输出流在回合结束前已关闭")
    }

    static func acpSetTitleRequiresTitle(locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "session/set_title requires title",
            zh: "session/set_title 需要 title"
        )
    }

    static func acpPostAssistantStall(seconds: String, locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "Gemini made no progress for \(seconds) seconds. Check the task in Gemini before retrying.",
            zh: "Gemini 已有 \(seconds) 秒没有新进展。请先在 Gemini 中检查任务状态，然后重试。"
        )
    }

    static func acpTurnTimeout(seconds: String, locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "Turn did not finish within \(seconds) seconds",
            zh: "回合在 \(seconds) 秒内没有结束"
        )
    }

    // MARK: - ACP Image Validation Errors

    static func acpImageTooMany(max: Int, locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "Too many images (maximum \(max))",
            zh: "图片数量超过上限（最多 \(max) 张）"
        )
    }

    static func acpImageMissingData(locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "Image block is missing the data field", zh: "图片块缺少 data 字段")
    }

    static func acpImageEmptyData(locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "Image data is empty", zh: "图片数据为空")
    }

    static func acpImageTooLarge(maxMB: Int, locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "Image size exceeds the limit (maximum \(maxMB) MB)",
            zh: "图片体积超过上限（最大 \(maxMB) MB）"
        )
    }

    static func acpImageInvalidBase64(locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "Invalid base64 image data", zh: "图片 base64 数据无效")
    }

    static func acpImageUnsupportedFormat(locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "Unsupported or corrupted image format (supported: PNG, JPEG, WebP, GIF)",
            zh: "不支持或损坏的图片格式（仅支持 PNG、JPEG、WebP、GIF）"
        )
    }

    static func acpImageMimeMismatch(
        declared: String,
        actual: String,
        locale: AppLocale = L10n.current
    ) -> String {
        pick(
            locale,
            en: "Image MIME type mismatch (declared \(declared), actual \(actual))",
            zh: "图片 MIME 类型不匹配（声明 \(declared)，实际 \(actual)）"
        )
    }

    static func acpLocalImageNotRegularFile(locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "Local image path is not a regular file (symlinks and directories are rejected)",
            zh: "本地图片路径不是常规文件（已拒绝符号链接或目录）"
        )
    }

    static func acpLocalImageUnreadable(locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "Local image file is not readable", zh: "本地图片文件不可读")
    }

    static func acpLocalImageSizeOutOfRange(maxMB: Int, locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "Local image size is out of allowed range (1 B to \(maxMB) MB)",
            zh: "本地图片体积超出允许范围（1 B 至 \(maxMB) MB）"
        )
    }

    static func acpLocalImageInvalidHeader(locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "Local image header is invalid or format is unsupported (supported: PNG, JPEG, WebP, GIF)",
            zh: "本地图片文件头无效或格式不受支持（仅支持 PNG、JPEG、WebP、GIF）"
        )
    }

    static func acpLocalImageMimeMismatch(
        declared: String,
        actual: String,
        locale: AppLocale = L10n.current
    ) -> String {
        pick(
            locale,
            en: "Local image MIME type mismatch (declared \(declared), actual \(actual))",
            zh: "本地图片 MIME 类型不匹配（声明 \(declared)，实际 \(actual)）"
        )
    }

    // MARK: - ACP Consent & Permission Convergence Notices

    static func acpUnresolvedConsentToolFailureReason(locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "Waiting for app authorization (unresolved consent card)",
            zh: "等待应用授权（未解析授权卡）"
        )
    }

    static func acpUnresolvedConsentNotice(locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "Gemini is waiting for app or extension authorization that cannot be handled automatically in this session. Please confirm it manually in Gemini.app and try again.",
            zh: "Gemini 正在等待应用或扩展授权，当前会话无法自动处理该授权卡片；请在 Gemini 应用中手动确认后重试。"
        )
    }

    static func acpSecondaryDialogCancelledDetail(locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "requires-user-consent: unexpected secondary confirmation dialog detected; automatically clicked Cancel and received no follow-up reply",
            zh: "requires-user-consent: 检测到未预期的二次确认弹窗，已自动点击取消且未收到后续回复"
        )
    }

    static func acpSecondaryDialogCancelledNotice(locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "An unexpected secondary confirmation dialog was detected and automatically cancelled, but no follow-up reply arrived. Please handle it manually in Gemini.app and try again.",
            zh: "检测到未预期的二次确认弹窗，已自动点击取消但未收到后续回复；请在 Gemini 应用中手动处理后重试。"
        )
    }

    static func acpSecondaryDialogCancelNotFoundDetail(locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "requires-user-consent: unexpected secondary confirmation dialog detected and no explicit Cancel button was found; no button was clicked",
            zh: "requires-user-consent: 检测到未预期的二次确认弹窗且未找到明确取消按钮，未点击任何按钮"
        )
    }

    static func acpSecondaryDialogCancelNotFoundNotice(locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "An unexpected secondary confirmation dialog was detected; no button was clicked automatically to avoid unintended actions. Please confirm or cancel it manually in Gemini.app and try again.",
            zh: "检测到未预期的二次确认弹窗，为避免误操作未自动点击任何按钮；请在 Gemini 应用中手动确认或取消后重试。"
        )
    }

    static func acpSecondaryDialogUntouchedDetail(locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "requires-user-consent: unexpected secondary confirmation dialog detected and automatic Cancel click failed",
            zh: "requires-user-consent: 检测到未预期的二次确认弹窗且自动取消点击失败"
        )
    }

    static func acpSecondaryDialogUntouchedNotice(locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "An unexpected secondary confirmation dialog was detected and automatic cancellation did not take effect. Please confirm or cancel it manually in Gemini.app and try again.",
            zh: "检测到未预期的二次确认弹窗，自动取消未生效；请在 Gemini 应用中手动确认或取消后重试。"
        )
    }

    static func acpHostDenyConnectExternalAppDetail(locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "app-connection-required: user must manually connect the external app in Gemini.app",
            zh: "app-connection-required: 需要用户在 Gemini 应用中手动连接外部应用"
        )
    }

    static func acpHostDenyConnectExternalAppNotice(locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "This action requires manually connecting an external app and confirming authorization in Gemini.app. Automatic authorization was declined and no follow-up reply arrived; please finish connecting in Gemini.app and try again.",
            zh: "该操作需要在 Gemini 应用中手动连接外部应用并确认授权，当前会话已拒绝自动授权且未收到后续回复；请在 Gemini 应用中完成连接后重试。"
        )
    }

    static func acpHostDenyUserConsentDetail(locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "requires-user-consent: user must manually confirm authorization in Gemini.app",
            zh: "requires-user-consent: 需要用户在 Gemini 应用中手动确认授权"
        )
    }

    static func acpHostDenyUserConsentNotice(locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "This action requires manual authorization confirmation in Gemini.app. Automatic authorization was declined and no follow-up reply arrived; please handle it manually in Gemini.app and try again.",
            zh: "该操作需要在 Gemini 应用中手动确认授权，当前会话已拒绝自动授权且未收到后续回复；请在 Gemini 应用中手动处理后重试。"
        )
    }

    static func acpPermissionNotConvergedDetail(locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "permission-not-converged: permission button click succeeded, but the session remained blocked",
            zh: "permission-not-converged: 权限按钮点击返回成功，但会话仍停留在阻塞态"
        )
    }

    static func acpPermissionNotConvergedNotice(locale: AppLocale = L10n.current) -> String {
        pick(
            locale,
            en: "Attempted to click the permission button, but Gemini.app remained waiting for confirmation with no follow-up reply. Please handle it manually in Gemini.app and try again.",
            zh: "已尝试点击权限按钮，但 Gemini 应用仍停留在等待确认状态且未收到后续回复；请在 Gemini 应用中手动处理后重试。"
        )
    }
}
