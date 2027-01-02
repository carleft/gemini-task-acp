extension SessionClientKind {
    static func classify(threadId: String?, adapterId: String) -> Self {
        switch ClientAdapterRegistry.role(threadId: threadId, adapterId: adapterId) {
        case .delegated: return .t3Delegated
        case .primary: return .t3Main
        case .generic: return .generic
        }
    }
}

extension SessionRecord {
    var isDelegated: Bool {
        ClientAdapterRegistry.sessionMatchesDelegatedKind(clientKind == .t3Delegated, threadId: threadId)
    }

    var conflictingIdentity: Bool {
        ClientAdapterRegistry.sessionHasConflictingIdentity(
            kindMarksDelegated: clientKind == .t3Delegated,
            threadId: threadId
        )
    }
}

extension DeleteOnClosePolicy {
    func shouldDelete(record: SessionRecord) -> Bool {
        switch self {
        case .off:
            return false
        case .all:
            return true
        case .delegated:
            return record.isDelegated
        }
    }
}
