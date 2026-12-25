import Foundation

enum ModelPickerSource: String, Codable, Equatable {
    case popover
    case cycle
}

struct ModelPickerCacheEntry: Codable, Equatable {
    var schemaVersion: Int
    var appBundleVersion: String
    var accountAlias: String
    var source: ModelPickerSource
    var probedAt: String
    var models: [String]
}

/// Cross-process versioned JSON cache for Gemini.app Task-mode model picker options.
/// Foundation-only; atomic temp-file write + rename with `0600` permissions.
final class ModelPickerCache {
    static let currentSchemaVersion = 2
    static let fileName = "model-picker-cache.json"
    static let defaultDiskTTL: TimeInterval = 24 * 60 * 60
    static let defaultMemoryTTL: TimeInterval = 6 * 60 * 60
    static let defaultFailureBackoff: TimeInterval = 60

    let directory: URL
    let fileURL: URL

    init(directory: URL = RuntimeConfig.stateDirectory()) {
        self.directory = directory
        self.fileURL = directory.appendingPathComponent(Self.fileName)
    }

    /// Loads cached picker models if the file exists, parses cleanly, matches schema, app version,
    /// and account alias, and is within `ttl`. Returns `nil` on any miss/error without throwing.
    func load(
        expectedAppVersion: String,
        expectedAccountAlias: String,
        ttl: TimeInterval = ModelPickerCache.defaultDiskTTL,
        now: Date = Date()
    ) -> ModelPickerCacheEntry? {
        guard !expectedAppVersion.isEmpty, !expectedAccountAlias.isEmpty else {
            return nil
        }
        guard let data = try? Data(contentsOf: fileURL) else {
            return nil
        }
        guard let entry = try? JSONDecoder().decode(ModelPickerCacheEntry.self, from: data) else {
            return nil
        }
        guard entry.schemaVersion == Self.currentSchemaVersion else {
            return nil
        }
        guard entry.appBundleVersion == expectedAppVersion else {
            return nil
        }
        guard entry.accountAlias == expectedAccountAlias else {
            return nil
        }
        guard let probedDate = Self.parseISO8601(entry.probedAt) else {
            return nil
        }
        let age = now.timeIntervalSince(probedDate)
        guard age >= 0, age < ttl else {
            return nil
        }
        let cleaned = Self.cleanModels(entry.models)
        guard !cleaned.isEmpty else {
            return nil
        }
        return ModelPickerCacheEntry(
            schemaVersion: entry.schemaVersion,
            appBundleVersion: entry.appBundleVersion,
            accountAlias: entry.accountAlias,
            source: entry.source,
            probedAt: entry.probedAt,
            models: cleaned
        )
    }

    /// Pure write-precedence rule: `.cycle` always overwrites; `.popover` must never overwrite a
    /// fresh `.cycle` entry for the same `(appBundleVersion, accountAlias)`.
    static func shouldAcceptWrite(
        existing: ModelPickerCacheEntry?,
        incomingSource: ModelPickerSource,
        expectedAppVersion: String,
        expectedAccountAlias: String,
        now: Date = Date(),
        ttl: TimeInterval = ModelPickerCache.defaultDiskTTL
    ) -> Bool {
        guard !expectedAppVersion.isEmpty, !expectedAccountAlias.isEmpty else {
            return false
        }
        switch incomingSource {
        case .cycle:
            return true
        case .popover:
            guard let existing,
                  existing.schemaVersion == currentSchemaVersion,
                  existing.appBundleVersion == expectedAppVersion,
                  existing.accountAlias == expectedAccountAlias,
                  existing.source == .cycle,
                  let probedDate = parseISO8601(existing.probedAt)
            else {
                return true
            }
            let age = now.timeIntervalSince(probedDate)
            return !(age >= 0 && age < ttl)
        }
    }

    /// Atomically writes `models` to disk via a temporary file in the same directory and `rename`.
    /// Sets file permissions to `0600`.
    @discardableResult
    func save(
        models: [String],
        appBundleVersion: String,
        accountAlias: String,
        source: ModelPickerSource,
        now: Date = Date(),
        ttl: TimeInterval = ModelPickerCache.defaultDiskTTL
    ) -> Bool {
        guard !appBundleVersion.isEmpty, !accountAlias.isEmpty else { return false }
        let cleaned = Self.cleanModels(models)
        guard !cleaned.isEmpty else { return false }
        let existing = load(
            expectedAppVersion: appBundleVersion,
            expectedAccountAlias: accountAlias,
            ttl: ttl,
            now: now
        )
        guard Self.shouldAcceptWrite(
            existing: existing,
            incomingSource: source,
            expectedAppVersion: appBundleVersion,
            expectedAccountAlias: accountAlias,
            now: now,
            ttl: ttl
        ) else {
            return false
        }
        let entry = ModelPickerCacheEntry(
            schemaVersion: Self.currentSchemaVersion,
            appBundleVersion: appBundleVersion,
            accountAlias: accountAlias,
            source: source,
            probedAt: Self.formatISO8601(now),
            models: cleaned
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(entry) else {
            return false
        }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return false
        }
        let tmpURL = directory.appendingPathComponent(".\(Self.fileName).tmp.\(UUID().uuidString)")
        do {
            try data.write(to: tmpURL, options: [])
            try fm.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: tmpURL.path)
            if rename(tmpURL.path, fileURL.path) != 0 {
                try? fm.removeItem(at: tmpURL)
                return false
            }
            return true
        } catch {
            try? fm.removeItem(at: tmpURL)
            return false
        }
    }

    func invalidate() {
        try? FileManager.default.removeItem(at: fileURL)
    }

    static func cleanModels(_ raw: [String]) -> [String] {
        var ordered: [String] = []
        for item in raw {
            let normalized = ModelNameNormalizer.normalizeRaw(item)
            guard ModelNameNormalizer.isSwitchable(normalized) else { continue }
            if ordered.contains(where: { $0.caseInsensitiveCompare(normalized) == .orderedSame }) {
                continue
            }
            ordered.append(normalized)
        }
        return ordered
    }

    /// Returns `true` when a loaded `.popover` entry cannot cover the live AX model (e.g. Gemini
    /// rolled out a new model server-side without bumping `CFBundleVersion`), so the caller must
    /// re-probe. `.cycle` entries are authoritative and never downgraded by passive live reads.
    static func isStale(entry: ModelPickerCacheEntry, liveCurrent: String?) -> Bool {
        if entry.source == .cycle {
            return false
        }
        guard let live = liveCurrent.map(ModelNameNormalizer.normalizeRaw),
              ModelNameNormalizer.isSwitchable(live)
        else {
            return false
        }
        return !entry.models.contains { $0.caseInsensitiveCompare(live) == .orderedSame }
    }

    /// Pure scope-matching rule for the in-memory picker cache: both expected scope fields must be
    /// non-empty and match the cached scope.
    static func matchesScope(
        cachedAppVersion: String,
        cachedAccountAlias: String?,
        expectedAppVersion: String,
        expectedAccountAlias: String
    ) -> Bool {
        !expectedAppVersion.isEmpty
            && !expectedAccountAlias.isEmpty
            && cachedAppVersion == expectedAppVersion
            && cachedAccountAlias == expectedAccountAlias
    }

    /// A cached stale flag only applies to the scope it was recorded for; a same-process account
    /// or app-version switch must not reject the new scope's fresh `.popover` disk cache.
    static func scopedStale(
        cachedPickerStale: Bool,
        cachedAppVersion: String,
        cachedAccountAlias: String?,
        expectedAppVersion: String,
        expectedAccountAlias: String
    ) -> Bool {
        cachedPickerStale && matchesScope(
            cachedAppVersion: cachedAppVersion,
            cachedAccountAlias: cachedAccountAlias,
            expectedAppVersion: expectedAppVersion,
            expectedAccountAlias: expectedAccountAlias
        )
    }

    /// Pre-lock adoption rule: `.cycle` is authoritative; a `.popover` entry is rejected when the
    /// in-memory cache for the same scope is stale.
    static func canAdoptDiskEntryBeforeLock(
        entry: ModelPickerCacheEntry,
        scopedStale: Bool
    ) -> Bool {
        !scopedStale || entry.source == .cycle
    }

    /// Under-lock adoption rule (after `invalidateCrossProcessUICache()` cleared the live model
    /// name): `.cycle` is authoritative; a `.popover` entry is re-adopted only when the scope is
    /// not stale, or when it differs from the stale `.popover` entry rejected before the lock.
    static func canAdoptDiskEntryUnderLock(
        entry: ModelPickerCacheEntry,
        scopedStale: Bool,
        rejectedStaleProbedAt: String?
    ) -> Bool {
        if entry.source == .cycle {
            return true
        }
        guard scopedStale else { return true }
        guard let rejectedStaleProbedAt else { return false }
        return entry.probedAt != rejectedStaleProbedAt
    }

    /// `invalidatePickerCache(preserveFreshCycle: true)` must not delete a possibly-valid
    /// `.cycle` disk cache when the current scope is transiently unreadable.
    static func shouldPreserveDiskCacheOnInvalidate(
        preserveFreshCycle: Bool,
        scopeAvailable: Bool
    ) -> Bool {
        preserveFreshCycle && !scopeAvailable
    }

    /// `probedAt` as seconds since the 2001 reference date, or `nil` when unparseable.
    static func probedAtReferenceInterval(_ entry: ModelPickerCacheEntry) -> TimeInterval? {
        parseISO8601(entry.probedAt)?.timeIntervalSinceReferenceDate
    }

    /// Returns `true` when an in-memory picker entry is within both the 6h in-memory revalidation
    /// window (`adoptedAt`) and the 24h probe lifetime (`probedAt`).
    static func isMemoryFresh(
        probedAt: CFAbsoluteTime,
        adoptedAt: CFAbsoluteTime,
        now: CFAbsoluteTime,
        memoryTTL: TimeInterval = defaultMemoryTTL,
        diskTTL: TimeInterval = defaultDiskTTL
    ) -> Bool {
        let sinceAdoption = now - adoptedAt
        let sinceProbe = now - probedAt
        return sinceAdoption >= 0
            && sinceAdoption < memoryTTL
            && sinceProbe >= 0
            && sinceProbe < diskTTL
    }

    /// Passive discovery must never cycle `Edit → Next Model` when Gemini.app is currently on `"Auto"`
    /// (or an empty/placeholder label), because `"Auto"` is outside the switchable ring and cycling
    /// would irreversibly knock the user out of `"Auto"` mode. Fall back to the non-mutating popover probe.
    static func shouldSkipPassiveCycleProbe(initialModel: String) -> Bool {
        let normalized = ModelNameNormalizer.normalizeRaw(initialModel)
        return normalized.isEmpty
            || ModelNameNormalizer.isAuto(normalized)
            || ModelNameNormalizer.isPlaceholder(normalized)
    }

    private static func formatISO8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private static func parseISO8601(_ string: String) -> Date? {
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFrac.date(from: string) {
            return date
        }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: string)
    }
}
