import Foundation

extension L10n {
    // MARK: - Presenter Reply Chrome

    static func presenterUntitledDocument(locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "Untitled document", zh: "未命名文档")
    }

    static func presenterCategoryLabel(
        _ category: String,
        locale: AppLocale = L10n.current
    ) -> String {
        pick(locale, en: "Category: \(category)", zh: "分类：\(category)")
    }

    static func presenterOpenLocally(locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "Open locally", zh: "在本地打开")
    }

    static func presenterOpenInGemini(locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "Open in Gemini", zh: "在 Gemini 中打开")
    }

    static func presenterMultiSelectSuffix(locale: AppLocale = L10n.current) -> String {
        pick(locale, en: " (multi-select)", zh: "（可多选）")
    }

    static func presenterMultiSelectStandalone(locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "(multi-select)", zh: "（可多选）")
    }

    static func presenterWebSourcesHeading(locale: AppLocale = L10n.current) -> String {
        pick(locale, en: "**Sources:**", zh: "**参考来源：**")
    }

    static func presenterUnknownRichMediaNote(
        types: String,
        locale: AppLocale = L10n.current
    ) -> String {
        pick(
            locale,
            en: "> Note: This reply includes Gemini rich media content that is not yet supported (type: \(types)). Open Gemini.app to view the full result.",
            zh: "> 注：该回复包含当前尚未适配的 Gemini 富媒体内容（type: \(types)），请在 Gemini.app 中查看完整效果。"
        )
    }

    static func presenterArtifactSaveFailed(
        title: String,
        locale: AppLocale = L10n.current
    ) -> String {
        pick(
            locale,
            en: "> 📄 **\(title)** — Failed to save locally; open Gemini.app to view the full content.",
            zh: "> 📄 **\(title)** — 本地保存失败，请在 Gemini.app 中查看完整内容"
        )
    }

    static func presenterExternalArtifactNotice(
        title: String,
        category: String,
        artifactID: String,
        locale: AppLocale = L10n.current
    ) -> String {
        var extras: [String] = []
        if !category.isEmpty {
            extras.append(presenterCategoryLabel(category, locale: locale))
        }
        if !artifactID.isEmpty {
            extras.append(pick(locale, en: "ID: `\(artifactID)`", zh: "ID：`\(artifactID)`"))
        }
        let suffix: String
        if extras.isEmpty {
            suffix = ""
        } else {
            suffix = pick(
                locale,
                en: " (\(extras.joined(separator: ", ")))",
                zh: "（\(extras.joined(separator: "，"))）"
            )
        }
        return pick(
            locale,
            en: "> 📄 **Canvas / Document artifact: \(title)**\(suffix) — Only an external reference is available; open Gemini.app to view the full content.",
            zh: "> 📄 **Canvas / 文档产物：\(title)**\(suffix) — 当前仅包含外部引用，请在 Gemini.app 中查看完整内容。"
        )
    }
}
