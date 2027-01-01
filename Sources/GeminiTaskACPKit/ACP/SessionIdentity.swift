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
        clientKind == .t3Delegated && (threadId == nil || ClientAdapterRegistry.delegatedThread(threadId))
    }

    var conflictingIdentity: Bool {
        clientKind == .t3Delegated ? !isDelegated : ClientAdapterRegistry.hasDelegatedPrefix(threadId)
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
