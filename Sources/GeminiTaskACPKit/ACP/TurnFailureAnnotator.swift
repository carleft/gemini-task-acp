import Foundation

/// Appends a localized `Gemini.app` version-drift hint and structured metadata to
/// drift-plausible turn failures when the installed app falls outside the verified baseline.
struct TurnFailureAnnotator {
    let driver: AgentDriver
    let turnLog: TurnLog

    func annotate(
        message: String,
        errorData: [String: Any]? = nil,
        plausible: Bool,
        reason: String,
        turnId: String,
        obsSeq: Int,
        locale: AppLocale
    ) -> TurnExecutor.TurnOutcome {
        guard plausible,
              let versionInfo = driver.geminiVersionInfo(),
              let annotated = GeminiRuntimeDriftHint.annotate(
                  message: message,
                  errorData: errorData,
                  versionInfo: versionInfo,
                  locale: locale
              ) else {
            return .failure(message, data: errorData)
        }
        let versionToken = Self.sanitizeLogToken(annotated.installedVersion)
        let fields = "compat=\(annotated.compatibility.rawValue) version=\(versionToken) baseline=\(annotated.verifiedBaseline) failure=\(reason)"
        turnLog.layer("acp", turnId: turnId, obsSeq: obsSeq, event: "version_drift_hint", fields: fields)
        StderrLog.layer("acp", turnId: turnId, obsSeq: obsSeq, event: "version_drift_hint", fields: fields)
        return .failure(annotated.message, data: annotated.errorData)
    }

    static func sanitizeLogToken(_ raw: String) -> String {
        let invalid = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        let mapped = String(raw.unicodeScalars.map { invalid.contains($0) ? "_" : Character($0) })
        let trimmed = mapped.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return trimmed.isEmpty ? "unknown" : trimmed
    }
}
