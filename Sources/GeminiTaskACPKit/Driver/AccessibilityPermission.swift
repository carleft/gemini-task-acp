import ApplicationServices

/// Single entry point for Accessibility trust checks and the one-shot system prompt request.
enum AccessibilityPermission {
    struct Outcome: Equatable {
        let trusted: Bool
        let promptRequested: Bool
    }

    /// Returns the current Accessibility trust state. Only when `prompt` is true and the process
    /// is not yet trusted does this call `AXIsProcessTrustedWithOptions` with
    /// `kAXTrustedCheckOptionPrompt`. It never grants access, never polls, and never retries.
    static func check(
        prompt: Bool,
        isTrusted: () -> Bool = { AXIsProcessTrusted() },
        promptTrust: () -> Bool = {
            let options = [
                kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true,
            ] as CFDictionary
            return AXIsProcessTrustedWithOptions(options)
        }
    ) -> Outcome {
        let currentlyTrusted = isTrusted()
        guard prompt, !currentlyTrusted else {
            return Outcome(trusted: currentlyTrusted, promptRequested: false)
        }
        return Outcome(trusted: promptTrust(), promptRequested: true)
    }
}
