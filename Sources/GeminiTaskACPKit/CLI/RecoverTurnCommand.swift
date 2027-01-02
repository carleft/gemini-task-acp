import Foundation

enum RecoverTurnCommand {
    static func run(_ arguments: [String], environment: [String: String] = ProcessInfo.processInfo.environment) -> Int32 {
        if arguments.contains("--help") || arguments.contains("-h") {
            FileHandle.standardOutput.write(Data(helpText().utf8))
            return 0
        }
        guard let sessionIndex = arguments.firstIndex(of: "--session"), sessionIndex + 1 < arguments.count else {
            StderrLog.write("recover-turn: missing required --session <sessionId>", prefixed: false)
            return 2
        }
        let sessionId = arguments[sessionIndex + 1].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sessionId.isEmpty else {
            StderrLog.write("recover-turn: empty session id", prefixed: false)
            return 2
        }
        let apply = arguments.contains("--apply")
        var expectDigest: String?
        if let expectIndex = arguments.firstIndex(of: "--expect-marker"), expectIndex + 1 < arguments.count {
            expectDigest = arguments[expectIndex + 1].lowercased()
        }
        if apply, expectDigest == nil {
            StderrLog.write("recover-turn: --apply requires --expect-marker <digest>", prefixed: false)
            return 2
        }

        let stateDir = RuntimeConfig.stateDirectory(environment: environment)
        let sessions = SessionStore(directory: stateDir, environment: environment)
        let recovery = PendingTurnIsolationStore(directory: stateDir)

        let record = try? sessions.getFresh(sessionId)
        let sidecarLoad = recovery.loadResult()
        if case .unreadable = sidecarLoad {
            StderrLog.write("recover-turn: recovery sidecar unreadable", prefixed: false)
            return 1
        }
        let sidecarEntries: [PendingTurnRecoveryEntry] = {
            if case .loaded(let entries) = sidecarLoad { return entries }
            return []
        }()
        let sidecar = sidecarEntries.first(where: { $0.sessionId == sessionId })
        guard let marker = record?.unsettledTurn ?? sidecar?.marker else {
            StderrLog.write("recover-turn: no unsettled marker for sessionId=\(sessionId)", prefixed: false)
            return 1
        }
        if let registry = record?.unsettledTurn, let sidecarMarker = sidecar?.marker, registry != sidecarMarker {
            StderrLog.write("recover-turn: registry and sidecar markers conflict", prefixed: false)
            return 1
        }
        if let record, record.deleteAttempt != nil {
            StderrLog.write("recover-turn: session has deleteAttempt", prefixed: false)
            return 1
        }
        let digest = PendingTurnIsolationStore.markerDigest(marker)
        let chatPrefix = String(marker.chatUUID.prefix(8))
        let baseline = "userPK=\(marker.userPK) registeredAt=\(Int(marker.registeredAt))"
        let preview = "marker=\(marker.kind.rawValue) chatPrefix=\(chatPrefix) \(baseline) digest=\(digest)"

        if !apply {
            FileHandle.standardOutput.write(Data((preview + "\n").utf8))
            return 0
        }
        guard digest == expectDigest else {
            StderrLog.write("recover-turn: digest mismatch", prefixed: false)
            return 1
        }

        let rows: [SessionRecord]
        do {
            rows = try sessions.allFreshStrict()
        } catch {
            StderrLog.write("recover-turn: registry unreadable", prefixed: false)
            return 1
        }
        let aliases = ChatIDNormalizer.seedCandidateIDs(marker.chatUUID)
        let sidecarFallback = TurnIsolationCoordinator.fallbackMap(from: sidecarLoad) ?? [:]
        var groupIDs = TurnIsolationCoordinator.groupSessionIDsIncludingSidecar(
            rows: rows, sessionId: sessionId, aliases: aliases, fallbackBySession: sidecarFallback
        )

        switch TurnIsolationCoordinator.acquireGroupLeases(directory: stateDir, sessionIDs: groupIDs) {
        case .busy:
            StderrLog.write("recover-turn: group session lease busy", prefixed: false)
            return 1
        case .acquired(let leases):
            defer { for lease in leases.reversed() { lease.release() } }
            let freshSidecarLoad = recovery.loadResult()
            if case .unreadable = freshSidecarLoad {
                StderrLog.write("recover-turn: recovery sidecar unreadable", prefixed: false)
                return 1
            }
            let freshRows: [SessionRecord]
            do {
                freshRows = try sessions.allFreshStrict()
            } catch {
                StderrLog.write("recover-turn: registry unreadable", prefixed: false)
                return 1
            }
            let freshSidecar: [PendingTurnRecoveryEntry] = {
                if case .loaded(let entries) = freshSidecarLoad { return entries }
                return []
            }()
            let freshSidecarFallback = TurnIsolationCoordinator.fallbackMap(from: freshSidecarLoad) ?? [:]
            let refreshedGroup = SessionRecord.group(freshRows, id: sessionId, aliases: aliases)
            let refreshedIDs = TurnIsolationCoordinator.groupSessionIDsIncludingSidecar(
                rows: freshRows, sessionId: sessionId, aliases: aliases, fallbackBySession: freshSidecarFallback
            )
            guard refreshedIDs == groupIDs else {
                StderrLog.write("recover-turn: session group changed since preview", prefixed: false)
                return 1
            }
            for member in refreshedGroup where member.sessionId != sessionId {
                if member.unsettledTurn != nil {
                    StderrLog.write("recover-turn: sibling has unresolved marker sessionId=\(member.sessionId)", prefixed: false)
                    return 1
                }
            }
            let leasedGroupIDs = Set(refreshedIDs)
            for entry in freshSidecar where entry.sessionId != sessionId {
                if leasedGroupIDs.contains(entry.sessionId) {
                    StderrLog.write("recover-turn: sidecar sibling marker sessionId=\(entry.sessionId)", prefixed: false)
                    return 1
                }
                if ChatIDNormalizer.matchesAny(entry.marker.chatUUID, candidateIDs: aliases) {
                    StderrLog.write("recover-turn: sidecar sibling marker sessionId=\(entry.sessionId)", prefixed: false)
                    return 1
                }
            }
            let freshRecord = try? sessions.getFresh(sessionId)
            let freshSidecarMarker = freshSidecar.first(where: { $0.sessionId == sessionId })?.marker
            if let registryMarker = freshRecord?.unsettledTurn,
               let freshSidecarMarker,
               registryMarker != freshSidecarMarker {
                StderrLog.write("recover-turn: registry and sidecar markers conflict", prefixed: false)
                return 1
            }
            let freshMarker = freshRecord?.unsettledTurn ?? freshSidecarMarker
            guard let freshMarker, PendingTurnIsolationStore.markerDigest(freshMarker) == digest else {
                StderrLog.write("recover-turn: marker changed since preview", prefixed: false)
                return 1
            }
            if freshRecord?.deleteAttempt != nil {
                StderrLog.write("recover-turn: session has deleteAttempt", prefixed: false)
                return 1
            }
            var didClear = false
            if freshRecord?.unsettledTurn == freshMarker {
                switch sessions.mutate(sessionId, { row in
                    guard PendingTurnIsolationStore.markerDigest(freshMarker) == digest else { return }
                    guard row.unsettledTurn == freshMarker else { return }
                    row.unsettledTurn = nil
                    row.updatedAt = Date().timeIntervalSince1970
                    didClear = true
                }) {
                case .written:
                    break
                case .unchanged where didClear:
                    break
                default:
                    StderrLog.write("recover-turn: persistence failed or compare-and-swap rejected", prefixed: false)
                    return 1
                }
            } else if freshSidecar.contains(where: { $0.sessionId == sessionId && $0.marker == freshMarker }) {
                didClear = true
            } else {
                StderrLog.write("recover-turn: marker changed since preview", prefixed: false)
                return 1
            }
            guard didClear else {
                StderrLog.write("recover-turn: persistence failed or compare-and-swap rejected", prefixed: false)
                return 1
            }
            if recovery.clear(sessionId: sessionId, matching: freshMarker) != true {
                StderrLog.write("recover-turn: sidecar clearance failed", prefixed: false)
                return 1
            }
        }

        let warning = "warning: clearing bridge isolation does not stop Gemini or verify chat idleness"
        FileHandle.standardOutput.write(Data((preview + "\n" + warning + "\n").utf8))
        return 0
    }

    private static func helpText() -> String {
        """
        recover-turn --session <sessionId> [--expect-marker <digest>] [--apply]
          Preview or clear bridge unsettled-turn isolation (never invoked automatically).
        """
    }
}