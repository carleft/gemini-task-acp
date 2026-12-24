import Foundation

enum PickerCycleStep: Equatable {
    case `continue`
    case closedCycle(ring: [String], returnedToInitial: Bool)
}

/// Tracks distinct switchable models observed while cycling Gemini.app's `Next Model` menu item.
/// Detects any closed cycle of at least two switchable models — even when the starting model is
/// unreachable in the cycle ring (e.g. `Carbon -> Neon -> Helium -> Neon`).
struct PickerCycleCapture {
    private let hasInitial: Bool
    private var seenIndex: [String: Int] = [:]
    private(set) var models: [String] = []
    private(set) var recordedFullCycle = false

    init(initial: String) {
        let clean = ModelNameNormalizer.normalizeRaw(initial)
        if ModelNameNormalizer.isSwitchable(clean) {
            self.models = [clean]
            self.seenIndex = [clean.lowercased(): 0]
            self.hasInitial = true
        } else {
            self.hasInitial = false
        }
    }

    @discardableResult
    mutating func observe(_ raw: String) -> PickerCycleStep {
        let clean = ModelNameNormalizer.normalizeRaw(raw)
        guard ModelNameNormalizer.isSwitchable(clean) else {
            return .continue
        }
        let key = clean.lowercased()
        if let idx = seenIndex[key] {
            let ring = Array(models[idx...])
            if ring.count >= 2 {
                recordedFullCycle = true
                return .closedCycle(ring: ring, returnedToInitial: hasInitial && idx == 0)
            }
            return .continue
        }
        models.append(clean)
        seenIndex[key] = models.count - 1
        return .continue
    }

    /// A failed switch invalidates the picker cache only when no full-cycle capture was recorded.
    var shouldInvalidateOnFailure: Bool {
        !recordedFullCycle
    }
}
