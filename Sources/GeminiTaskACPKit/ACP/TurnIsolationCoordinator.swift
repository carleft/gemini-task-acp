import Foundation

enum TurnIsolationAdmission {
    case allowed
    case blockedUnsettled(sessionId: String)
    case groupLeaseBusy
    case sidecarUnreadable
}

enum TurnIsolationPersistResult: Equatable {
    case written
    case memoryOnly
}

/// P0.6§6 cross-turn isolation: admission, persistence, read-only clearance, and outcome classification.
enum TurnIsolationCoordinator {
    static func effectiveMarker(on record: SessionRecord, fallback: UnsettledTurnMarker?) -> UnsettledTurnMarker? {
        record.unsettledTurn ?? fallback
    }

    static func relatedGroupSessionIDs(
        rows: [SessionRecord],
        sessionId: String,
        chatUUID: String,
        aliases: Set<String>
    ) -> [String] {
        let group = SessionRecord.group(rows, id: sessionId, aliases: aliases)
        return group.map(\.sessionId).sorted()
    }

    static func aliasSet(for record: SessionRecord, driver: AgentDriver) -> Set<String> {
        let stored = record.chatUUID.trimmingCharacters(in: .whitespacesAndNewlines)
        let bound = stored.isEmpty ? (record.unsettledTurn?.chatUUID ?? "") : stored
        guard !bound.isEmpty,
              let binding = try? driver.chatBinding(bound) else {
            return ChatIDNormalizer.seedCandidateIDs(bound)
        }
        var aliases = binding.aliases
        ChatIDNormalizer.insertID(bound, into: &aliases)
        return aliases
    }

    enum GroupLeaseAcquireOutcome {
        case acquired([SessionTurnLease])
        case busy
    }

    static func acquireGroupLeases(
        directory: URL,
        sessionIDs: [String]
    ) -> GroupLeaseAcquireOutcome {
        var held: [SessionTurnLease] = []
        for id in sessionIDs {
            switch SessionTurnLease.tryAcquire(directory: directory, sessionId: id) {
            case .acquired(let lease):
                held.append(lease)
            case .busy, .failed:
                for lease in held.reversed() { lease.release() }
                return .busy
            }
        }
        return .acquired(held)
    }

    static func fallbackMap(from load: PendingTurnIsolationStore.LoadResult) -> [String: UnsettledTurnMarker]? {
        switch load {
        case .unreadable:
            return nil
        case .missing:
            return [:]
        case .loaded(let entries):
            var map: [String: UnsettledTurnMarker] = [:]
            for entry in entries where !entry.sessionId.isEmpty {
                map[entry.sessionId] = entry.marker
            }
            return map
        }
    }

    static func groupSessionIDsIncludingSidecar(
        rows: [SessionRecord],
        sessionId: String,
        aliases: Set<String>,
        fallbackBySession: [String: UnsettledTurnMarker]
    ) -> [String] {
        var ids = Set(SessionRecord.group(rows, id: sessionId, aliases: aliases).map(\.sessionId))
        ids.insert(sessionId)
        for (sid, marker) in fallbackBySession where !marker.chatUUID.isEmpty {
            if ChatIDNormalizer.matchesAny(marker.chatUUID, candidateIDs: aliases) {
                ids.insert(sid)
            }
        }
        return ids.sorted()
    }

    static func groupHasUnsettledMarker(
        rows: [SessionRecord],
        sessionId: String,
        aliases: Set<String>,
        fallbackBySession: [String: UnsettledTurnMarker]
    ) -> Bool {
        switch admissionStatus(
            sessionId: sessionId,
            record: rows.first { $0.sessionId == sessionId } ?? SessionRecord(
                sessionId: sessionId, chatUUID: "", cwd: "", model: "", title: "",
                createdAt: 0, updatedAt: 0, turnCount: 0
            ),
            rows: rows,
            fallbackBySession: fallbackBySession,
            aliases: aliases
        ) {
        case .allowed:
            return false
        case .blockedUnsettled, .groupLeaseBusy, .sidecarUnreadable:
            return true
        }
    }

    static func admissionStatus(
        sessionId: String,
        record: SessionRecord,
        rows: [SessionRecord],
        fallbackBySession: [String: UnsettledTurnMarker],
        aliases supplied: Set<String>? = nil
    ) -> TurnIsolationAdmission {
        let aliases = supplied ?? ChatIDNormalizer.seedCandidateIDs(record.chatUUID)
        let group = SessionRecord.group(rows, id: sessionId, aliases: aliases)
        for row in group {
            if effectiveMarker(on: row, fallback: fallbackBySession[row.sessionId]) != nil {
                return .blockedUnsettled(sessionId: row.sessionId)
            }
        }
        // A failed binding write may leave the target only in the marker.
        for row in rows {
            if let marker = effectiveMarker(on: row, fallback: fallbackBySession[row.sessionId]),
               !marker.chatUUID.isEmpty, ChatIDNormalizer.matchesAny(marker.chatUUID, candidateIDs: aliases) {
                return .blockedUnsettled(sessionId: row.sessionId)
            }
        }
        for (sid, marker) in fallbackBySession where !group.contains(where: { $0.sessionId == sid }) {
            if !marker.chatUUID.isEmpty, ChatIDNormalizer.matchesAny(marker.chatUUID, candidateIDs: aliases) {
                return .blockedUnsettled(sessionId: sid)
            }
        }
        return .allowed
    }

    static func tryClearUnsettledIfTerminal(
        driver: AgentDriver,
        sessions: SessionStore,
        sessionId: String,
        record: SessionRecord,
        fallback: UnsettledTurnMarker?,
        recovery: PendingTurnIsolationStore? = nil,
        clearFallback: (UnsettledTurnMarker) -> Void
    ) {
        guard let marker = effectiveMarker(on: record, fallback: fallback) else { return }
        let chat = marker.chatUUID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !chat.isEmpty, driver.confirmUnsettledTurnTerminal(chatUUID: chat, marker: marker) else { return }
        let mutResult = sessions.mutate(sessionId, { row in
            if let disk = row.unsettledTurn {
                guard disk == marker, row.chatUUID == record.chatUUID,
                      row.chatUUID.isEmpty || ChatIDNormalizer.idsMatch(row.chatUUID, chat) else { return }
                if row.chatUUID.isEmpty { row.chatUUID = chat }
                row.unsettledTurn = nil
                row.updatedAt = Date().timeIntervalSince1970
            } else if fallback == marker {
                if row.chatUUID.isEmpty { row.chatUUID = chat }
            }
        })
        switch mutResult {
        case .written, .unchanged, .notFound:
            if recovery?.clear(sessionId: sessionId, matching: marker) != true,
               fallback != nil {
                StderrLog.write("pending turn sidecar clearance failed sessionId=\(sessionId)")
            }
            clearFallback(marker)
        case .failed:
            StderrLog.write("unsettled turn clearance persistence failed sessionId=\(sessionId)")
        }
    }

    static func buildMarker(
        driver: AgentDriver,
        chatUUID: String,
        kind: UnsettledTurnKind,
        now: TimeInterval = Date().timeIntervalSince1970,
        prefetchedBaseline: StopTurnBaseline? = nil,
        allowDriverQuery: Bool = true
    ) -> UnsettledTurnMarker {
        let trimmed = chatUUID.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseline = prefetchedBaseline ?? (allowDriverQuery ? driver.unsettledTurnBaseline(chatUUID: trimmed) : nil)
        let (device, inode): (UInt64, UInt64)
        if let baseline, baseline.storeDevice != 0 || baseline.storeInode != 0 {
            device = baseline.storeDevice
            inode = baseline.storeInode
        } else if allowDriverQuery {
            (device, inode) = driver.storeIdentity(forChatUUID: trimmed) ?? (0, 0)
        } else {
            (device, inode) = (0, 0)
        }
        return UnsettledTurnMarker(
            chatUUID: trimmed,
            storeDevice: device,
            storeInode: inode,
            userPK: baseline?.userPK ?? 0,
            assistantPK: baseline?.assistantPK ?? 0,
            registeredAt: now,
            kind: kind,
            baselineValid: baseline?.valid == true,
            turnStartedAt: baseline?.turnStartedAt
        )
    }

    static func registrationKind(
        outcome: TurnExecutor.TurnOutcome,
        evidence: StopTurnEvidence?,
        sendAttempted: Bool
    ) -> UnsettledTurnKind? {
        let code = outcome.errorData?["code"] as? String
        if outcome.errorData?["maybeSent"] as? Bool == true {
            return code == "PERSISTENCE_FAILED" ? .persistenceFailed : .maybeSent
        }
        guard sendAttempted else { return nil }
        if code == "STOP_UNCONFIRMED" {
            return .stopUnconfirmed
        }
        if code == TurnTerminalOutcome.outcomeUnknownCode, evidence?.stopConfirmed != true {
            return .stopUnconfirmed
        }
        if let evidence, !evidence.stopConfirmed {
            return .stopUnconfirmed
        }
        return nil
    }

    static func persistUnsettled(
        sessions: SessionStore,
        sessionId: String,
        marker: UnsettledTurnMarker,
        memoryFallback: inout [String: UnsettledTurnMarker],
        recovery: PendingTurnIsolationStore? = nil
    ) -> TurnIsolationPersistResult {
        let result = sessions.mutate(sessionId) { record in
            if record.chatUUID.isEmpty { record.chatUUID = marker.chatUUID }
            record.unsettledTurn = marker
            record.updatedAt = marker.registeredAt
        }
        switch result {
        case .written, .unchanged:
            memoryFallback.removeValue(forKey: sessionId)
            if recovery?.clear(sessionId: sessionId, matching: marker) != true {
                StderrLog.write("pending turn sidecar clearance failed sessionId=\(sessionId)")
            }
            return .written
        case .notFound:
            memoryFallback[sessionId] = marker
            StderrLog.write("unsettled turn registry persistence missing sessionId=\(sessionId)")
            if recovery?.upsert(sessionId: sessionId, marker: marker) != true {
                StderrLog.write("pending turn recovery sidecar unavailable sessionId=\(sessionId)")
            }
            return .memoryOnly
        case .failed:
            memoryFallback[sessionId] = marker
            StderrLog.write("unsettled turn registry persistence failed sessionId=\(sessionId)")
            if recovery?.upsert(sessionId: sessionId, marker: marker) != true {
                StderrLog.write("pending turn recovery sidecar unavailable sessionId=\(sessionId)")
            }
            return .memoryOnly
        }
    }

    static func attachStopUnconfirmedData(
        to errorData: [String: Any]?,
        evidence: StopTurnEvidence?
    ) -> [String: Any]? {
        guard let evidence, !evidence.stopConfirmed else { return errorData }
        var merged = errorData ?? [:]
        if merged["code"] == nil { merged["code"] = "STOP_UNCONFIRMED" }
        merged["stopConfirmed"] = false
        return merged
    }

}
