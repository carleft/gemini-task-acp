import Foundation

/// Tracks slow AX operations and consecutive AX timeouts so the daemon self-heals by clearing AXCache
/// and emitting a diagnostic hint instead of force-killing Gemini.app.
struct AXHealthTracker {
    var slowThresholdMs: Int = 5_000
    var slowStreakThreshold: Int = 2
    private(set) var consecutiveSlowOrTimeout: Int = 0

    enum Action: Equatable {
        case none
        case clearCacheAndWarn(streak: Int)
    }

    mutating func record(elapsedMs: Int, timedOut: Bool) -> Action {
        if timedOut || elapsedMs >= slowThresholdMs {
            consecutiveSlowOrTimeout += 1
            if timedOut || consecutiveSlowOrTimeout >= slowStreakThreshold {
                return .clearCacheAndWarn(streak: consecutiveSlowOrTimeout)
            }
            return .none
        }
        consecutiveSlowOrTimeout = 0
        return .none
    }
}
