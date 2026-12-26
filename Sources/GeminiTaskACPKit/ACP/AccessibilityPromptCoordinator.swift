import Foundation

/// Consumes a pending one-shot Accessibility prompt request at ACP startup.
///
/// Normal startups only pay a single `lstat`. When a request is pending, claim, validation, and
/// the non-blocking `AXIsProcessTrustedWithOptions` prompt call complete synchronously before the
/// ACP transport starts serving, so a short-lived probe process that exits immediately after
/// `initialize` cannot drop the one-shot claim or the prompt request.
enum AccessibilityPromptCoordinator {
    @discardableResult
    static func startIfNeeded(
        mock: Bool,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        store: AccessibilityPromptRequestStore? = nil,
        checkPermission: @escaping (Bool) -> AccessibilityPermission.Outcome = { prompt in
            AccessibilityPermission.check(prompt: prompt)
        }
    ) -> Bool {
        guard !mock else { return false }
        let requestStore = store ?? AccessibilityPromptRequestStore(
            directory: RuntimeConfig.stateDirectory(environment: environment)
        )
        guard requestStore.hasPendingRequest() else { return false }

        guard let request = requestStore.claimValidRequest() else { return true }
        let current = checkPermission(false)
        _ = requestStore.writeResult(
            nonce: request.nonce,
            stage: .claimed,
            trusted: current.trusted,
            promptRequested: false
        )
        let outcome = checkPermission(true)
        _ = requestStore.writeResult(
            nonce: request.nonce,
            stage: .complete,
            trusted: outcome.trusted,
            promptRequested: outcome.promptRequested
        )
        StderrLog.write(
            "accessibility_request stage=complete trusted=\(outcome.trusted) promptRequested=\(outcome.promptRequested)"
        )
        return true
    }
}
