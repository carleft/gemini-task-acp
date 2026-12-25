import Foundation

/// Classification of the installed `Gemini.app` version against the verified compatibility range.
enum GeminiVersionCompatibility: String, Equatable {
    case verified
    case newer
    case older
    case unknown
}

/// Lightweight metadata describing the installed/running `Gemini.app` bundle version.
struct GeminiAppVersionInfo: Equatable {
    var version: String?
    var bundleVersion: String?

    var compatibility: GeminiVersionCompatibility {
        GeminiCompatibilityBaseline.evaluate(version: version, bundleVersion: bundleVersion)
    }

    var displayVersion: String {
        let short = RuntimeConfig.cleaned(version)
        let build = RuntimeConfig.cleaned(bundleVersion)
        switch (short, build) {
        case (let s?, let b?):
            if Self.versionExtends(b, prefix: s) {
                return b
            }
            if Self.versionExtends(s, prefix: b) {
                return s
            }
            return "\(s) (\(b))"
        case (_, let b?):
            return b
        case (let s?, nil):
            return s
        case (nil, nil):
            return "unknown"
        }
    }

    private static func versionExtends(_ longer: String, prefix shorter: String) -> Bool {
        if longer == shorter { return true }
        return longer.hasPrefix(shorter + ".")
            || longer.hasPrefix(shorter + "-")
            || longer.hasPrefix(shorter + "+")
    }

    /// Reads `Contents/Info.plist` directly (never touching `Bundle`'s process-lifetime cache)
    /// so in-place `Gemini.app` upgrades or removals are observed without restarting the bridge.
    static func readFromAppBundle(at appURL: URL) -> GeminiAppVersionInfo? {
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let info = try? PropertyListSerialization.propertyList(
                  from: data,
                  options: [],
                  format: nil
              ) as? [String: Any] else {
            return nil
        }
        let short = RuntimeConfig.cleaned(info["CFBundleShortVersionString"] as? String)
        let build = RuntimeConfig.cleaned(info["CFBundleVersion"] as? String)
        guard short != nil || build != nil else { return nil }
        return GeminiAppVersionInfo(version: short, bundleVersion: build)
    }
}

/// Verified `Gemini.app` compatibility baseline for protobuf wire schema and AX control tree.
/// Drift warnings are informational (`WARN`) and never block normal execution.
enum GeminiCompatibilityBaseline {
    static let minVerifiedVersion = "1.159.4.1815"
    static let maxVerifiedVersion = "1.159.5.1849"
    static let verifiedRangeLabel = "\(minVerifiedVersion)...\(maxVerifiedVersion)"

    static func evaluate(
        version: String?,
        bundleVersion: String? = nil
    ) -> GeminiVersionCompatibility {
        let parsedShort = RuntimeConfig.cleaned(version).flatMap(parseNumericComponents)
        let parsedBundle = RuntimeConfig.cleaned(bundleVersion).flatMap(parseNumericComponents)
        let parsed: [Int]?
        switch (parsedShort, parsedBundle) {
        case (let short?, let bundle?):
            // Prefer bundleVersion when it extends a coarser short version (e.g. 1.159.4 -> 1.159.4.1815).
            if bundle.count > short.count && Array(bundle.prefix(short.count)) == short {
                parsed = bundle
            } else {
                parsed = short
            }
        case (let short?, nil):
            parsed = short
        case (nil, let bundle?):
            parsed = bundle
        case (nil, nil):
            parsed = nil
        }

        guard let parsed,
              let minParts = parseNumericComponents(minVerifiedVersion),
              let maxParts = parseNumericComponents(maxVerifiedVersion) else {
            return .unknown
        }
        if compare(parsed, minParts) < 0 {
            return .older
        }
        if compare(parsed, maxParts) > 0 {
            return .newer
        }
        return .verified
    }

    static func parseNumericComponents(_ raw: String) -> [Int]? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // Strip leading "v"/"V" and any prerelease/build suffix after whitespace, "-", or "+".
        var core = trimmed
        if core.hasPrefix("v") || core.hasPrefix("V") {
            core.removeFirst()
        }
        if let cutoff = core.firstIndex(where: { $0 == "-" || $0 == "+" || $0.isWhitespace }) {
            core = String(core[..<cutoff])
        }
        let segments = core.split(separator: ".", omittingEmptySubsequences: false)
        guard !segments.isEmpty else { return nil }
        var numbers: [Int] = []
        numbers.reserveCapacity(segments.count)
        for seg in segments {
            guard !seg.isEmpty, seg.allSatisfy(\.isASCII), seg.allSatisfy(\.isNumber),
                  let value = Int(seg) else {
                return nil
            }
            numbers.append(value)
        }
        return numbers
    }

    private static func compare(_ lhs: [Int], _ rhs: [Int]) -> Int {
        let count = max(lhs.count, rhs.count)
        for index in 0..<count {
            let a = index < lhs.count ? lhs[index] : 0
            let b = index < rhs.count ? rhs[index] : 0
            if a < b { return -1 }
            if a > b { return 1 }
        }
        return 0
    }
}
