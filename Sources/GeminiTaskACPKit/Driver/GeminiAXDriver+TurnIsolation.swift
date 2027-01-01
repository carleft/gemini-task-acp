import Foundation

extension LiveGeminiAXDriver {
    static func permitsTarget(_ aliases: Set<String>, creating: Bool, rows: [SessionRecord]) -> Bool {
        !rows.contains { row in
            if let marker = row.unsettledTurn,
               ChatIDNormalizer.matchesAny(marker.chatUUID, candidateIDs: aliases) { return true }
            guard ChatIDNormalizer.matchesAny(row.chatUUID, candidateIDs: aliases) else { return false }
            return creating || row.hasUnsettledTurn || row.deletionBlocked
        }
    }

    func verifyArmedStore() -> Bool {
        guard let baseline = armedBaseline, let generation = baseline.storeGeneration,
              let (_, current) = try? chatStore.verifiedSnapshot({ _ in () }) else { return false }
        return current.generation == generation && current.path == baseline.storePath
            && current.device == baseline.storeDevice && current.inode == baseline.storeInode
    }

    func verifySubmitTarget(_ id: String, creating: Bool, expectedPath: String?) -> Bool {
        guard let binding = try? chatBinding(id), binding.uuid != nil,
              binding.database.path == expectedPath else { return false }
        if let armedBaseline {
            guard binding.database.generation == armedBaseline.storeGeneration,
                  binding.database.device == armedBaseline.storeDevice,
                  binding.database.inode == armedBaseline.storeInode else { return false }
        }
        guard let sessions else { return true }
        guard let rows = try? sessions.allFreshStrict() else { return false }
        return Self.permitsTarget(binding.aliases, creating: creating, rows: rows)
    }

    func unsettledTurnBaseline(chatUUID: String) -> StopTurnBaseline? {
        sync {
            if inFlightSubmittedBaselineChat == chatUUID, let inFlight = inFlightSubmittedBaseline {
                return inFlight
            }
            return lastSubmittedBaselineByChat[chatUUID]
        }
    }

    func storeIdentity(forChatUUID chatUUID: String) -> (UInt64, UInt64)? {
        let trimmed = chatUUID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let pinned = unsettledTurnBaseline(chatUUID: trimmed),
           pinned.storeDevice != 0 || pinned.storeInode != 0 {
            return (pinned.storeDevice, pinned.storeInode)
        }
        guard let binding = try? chatBinding(trimmed), binding.uuid == trimmed else { return nil }
        return (binding.database.device, binding.database.inode)
    }

    func confirmUnsettledTurnTerminal(chatUUID: String, marker: UnsettledTurnMarker) -> Bool {
        let trimmed = chatUUID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed == marker.chatUUID.trimmingCharacters(in: .whitespacesAndNewlines),
              let binding = try? chatBinding(trimmed), binding.uuid == trimmed,
              marker.matchesStore(device: binding.database.device, inode: binding.database.inode) else { return false }
        let baseline = StopTurnBaseline(
            userPK: marker.userPK,
            assistantPK: marker.assistantPK,
            valid: marker.baselineValid ?? (marker.userPK > 0 || marker.assistantPK > 0),
            generation: binding.database.generation,
            storePath: binding.database.path,
            storeDevice: marker.storeDevice,
            storeInode: marker.storeInode,
            turnStartedAt: marker.turnStartedAt,
            registeredAt: marker.registeredAt
        )
        return sync {
            StopConversationCoordinator.confirmUnsettledCleared(
                chatUUID: trimmed,
                chatStore: chatStore,
                decryptor: decryptor,
                baseline: baseline
            )
        }
    }
}