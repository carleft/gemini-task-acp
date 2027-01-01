import Foundation

struct DBTurnResultEvaluation: Equatable {
    var evidence: TurnResultEvidence = .none
    var hasDeliveryFailure: Bool = false
    var deliveryFailureRetryable: Bool = false
    var hasNonUserAbort: Bool = false
    var hasUnknownAbortReason: Bool = false
    var hasCorruptFailureField: Bool = false
    var hasUserStopped: Bool = false
}

/// Pure, content-independent adjudication of `TurnResultEvidence` across ordered,
/// already-verified same-turn assistant rows (`P0.8-plan.md` §1).
enum DBTurnResultEvaluator {
    private enum ActiveState {
        case none
        case userStopped(row: CachedDecodedRow)
        case retrying(row: CachedDecodedRow)
        case failed(row: CachedDecodedRow, hasDeliveryFail: Bool, deliveryRetryable: Bool, hasAbort: Bool)
        case unknown(
            row: CachedDecodedRow,
            hasDeliveryFail: Bool,
            deliveryRetryable: Bool,
            hasAbort: Bool,
            hasUnknownAbort: Bool,
            hasCorrupt: Bool
        )
    }

    private struct RowClassification {
        var evidence: TurnResultEvidence
        var hasDeliveryFail: Bool
        var deliveryRetryable: Bool
        var hasKnownAbort: Bool
        var hasUnknownAbort: Bool
        var hasCorruptFailure: Bool
        var hasUserStop: Bool
        var hasExplicitSuccess: Bool
        var isCleanDelivered: Bool
        var isCleanTaskSuccess: Bool
    }

    static func evaluate(_ rows: [CachedDecodedRow]) -> DBTurnResultEvaluation {
        guard !rows.isEmpty else { return DBTurnResultEvaluation() }
        // Collapse duplicate PK entries only when strictly version-ordered by `opt`
        // (same chatUUID and compatible pairUUID). Conflicting entries with the same
        // (pk, opt) stay unresolved and report `.unknown`.
        var normalizedRows: [CachedDecodedRow] = []
        var sawSamePKVersionConflict = false
        for row in rows {
            if let existingIdx = normalizedRows.firstIndex(where: { $0.pk == row.pk }) {
                let existing = normalizedRows[existingIdx]
                if row.opt > existing.opt, compatibleTurnIdentity(existing, row) {
                    normalizedRows[existingIdx] = row
                    continue
                } else if row.opt < existing.opt, compatibleTurnIdentity(existing, row) {
                    continue
                } else if row.opt == existing.opt,
                          compatibleTurnIdentity(existing, row),
                          sameResultSignals(existing, row) {
                    continue
                } else {
                    sawSamePKVersionConflict = true
                }
            }
            normalizedRows.append(row)
        }
        if sawSamePKVersionConflict {
            return DBTurnResultEvaluation(
                evidence: .unknown,
                hasDeliveryFailure: rows.contains(where: \.hasDeliveryFailure),
                deliveryFailureRetryable: rows.last(where: \.hasDeliveryFailure)?.deliveryFailureRetryable ?? false,
                hasNonUserAbort: rows.contains(where: \.hasNonUserAbort),
                hasUnknownAbortReason: rows.contains(where: \.hasUnknownAbortReason),
                hasCorruptFailureField: true,
                hasUserStopped: rows.contains { $0.abortReasonLabel == "user_stopped" }
            )
        }

        var state: ActiveState = .none
        for row in normalizedRows {
            let info = classify(row)
            state = transition(from: state, with: row, info: info)
        }

        switch state {
        case .none:
            return DBTurnResultEvaluation(evidence: .none)
        case .userStopped:
            return DBTurnResultEvaluation(evidence: .none, hasUserStopped: true)
        case .retrying:
            return DBTurnResultEvaluation(
                evidence: .retrying,
                hasDeliveryFailure: true,
                deliveryFailureRetryable: true
            )
        case .failed(_, let hasDeliveryFail, let deliveryRetryable, let hasAbort):
            return DBTurnResultEvaluation(
                evidence: .failed,
                hasDeliveryFailure: hasDeliveryFail,
                deliveryFailureRetryable: deliveryRetryable,
                hasNonUserAbort: hasAbort
            )
        case .unknown(_, let hasDeliveryFail, let deliveryRetryable, let hasAbort, let hasUnknownAbort, let hasCorrupt):
            return DBTurnResultEvaluation(
                evidence: .unknown,
                hasDeliveryFailure: hasDeliveryFail,
                deliveryFailureRetryable: deliveryRetryable,
                hasNonUserAbort: hasAbort,
                hasUnknownAbortReason: hasUnknownAbort,
                hasCorruptFailureField: hasCorrupt
            )
        }
    }

    private static func compatibleTurnIdentity(_ a: CachedDecodedRow, _ b: CachedDecodedRow) -> Bool {
        if !a.chatUUID.isEmpty && !b.chatUUID.isEmpty && a.chatUUID != b.chatUUID {
            return false
        }
        if !a.turnPairUserUUID.isEmpty && !b.turnPairUserUUID.isEmpty && a.turnPairUserUUID != b.turnPairUserUUID {
            return false
        }
        return true
    }

    private static func sameResultSignals(_ a: CachedDecodedRow, _ b: CachedDecodedRow) -> Bool {
        a.resultEvidence == b.resultEvidence
            && a.hasDeliveryFailure == b.hasDeliveryFailure
            && a.deliveryFailureRetryable == b.deliveryFailureRetryable
            && a.deliveryStatusCode == b.deliveryStatusCode
            && a.deliveryStatusCorrupt == b.deliveryStatusCorrupt
            && a.deliveryStatusUnknownBranch == b.deliveryStatusUnknownBranch
            && a.hasNonUserAbort == b.hasNonUserAbort
            && a.hasUnknownAbortReason == b.hasUnknownAbortReason
            && a.abortReasonCorrupt == b.abortReasonCorrupt
            && a.abortReasonLabel == b.abortReasonLabel
            && a.wasStopped == b.wasStopped
            && a.goalStatus == b.goalStatus
            && a.remyTaskComplete == b.remyTaskComplete
            && a.controlPlaneTruncated == b.controlPlaneTruncated
    }

    private static func isStrictlyLaterAttempt(from prev: CachedDecodedRow, to next: CachedDecodedRow) -> Bool {
        guard compatibleTurnIdentity(prev, next) else { return false }
        if next.pk == prev.pk {
            return next.opt > prev.opt
        }
        if next.messageIndex > prev.messageIndex {
            return true
        }
        if next.messageIndex == prev.messageIndex && next.pk > prev.pk {
            return true
        }
        return false
    }

    private static func classify(_ row: CachedDecodedRow) -> RowClassification {
        let hasDeliveryFail = row.hasDeliveryFailure
        let deliveryRetryable = hasDeliveryFail && row.deliveryFailureRetryable
        let hasNonRetryableDeliveryFail = hasDeliveryFail && !deliveryRetryable
        let hasKnownAbort = row.hasNonUserAbort
        let hasUnknownAbort = row.hasUnknownAbortReason
        let hasCorruptFailure = row.deliveryStatusCorrupt || row.abortReasonCorrupt
        let hasUnknownBranch = row.deliveryStatusUnknownBranch
        let hasUserStop = row.abortReasonLabel == "user_stopped"
        let hasExplicitSuccess = row.remyTaskComplete || row.goalStatus == .done
        let hasGoalFailed = row.goalStatus == .failed
        let hasHardFailure = hasNonRetryableDeliveryFail || hasKnownAbort || hasGoalFailed

        let isCleanBase = !hasCorruptFailure
            && !hasUnknownBranch
            && !hasUnknownAbort
            && !hasDeliveryFail
            && !hasKnownAbort
            && !hasGoalFailed
            && !hasUserStop
            && !row.wasStopped
            && !row.controlPlaneTruncated
            && !row.waitingForUser
            && row.goalStatus != .blocked
        let isCleanDelivered = isCleanBase && row.deliveryStatusCode == 2
        let isCleanTaskSuccess = isCleanBase && hasExplicitSuccess

        let evidence: TurnResultEvidence
        if hasCorruptFailure || hasUnknownBranch || hasUnknownAbort {
            evidence = .unknown
        } else if hasUserStop && (hasHardFailure || deliveryRetryable || hasExplicitSuccess) {
            evidence = .unknown
        } else if hasHardFailure && hasExplicitSuccess {
            evidence = .unknown
        } else if deliveryRetryable && !hasKnownAbort && (hasExplicitSuccess || row.wasStopped) {
            evidence = .unknown
        } else if hasHardFailure {
            evidence = .failed
        } else if deliveryRetryable {
            evidence = .retrying
        } else if row.controlPlaneTruncated && !hasUserStop && !row.wasStopped && (row.completenessLabel == "complete" || hasExplicitSuccess) {
            evidence = .unknown
        } else {
            evidence = .none
        }

        return RowClassification(
            evidence: evidence,
            hasDeliveryFail: hasDeliveryFail,
            deliveryRetryable: deliveryRetryable,
            hasKnownAbort: hasKnownAbort,
            hasUnknownAbort: hasUnknownAbort,
            hasCorruptFailure: hasCorruptFailure || hasUnknownBranch,
            hasUserStop: hasUserStop,
            hasExplicitSuccess: hasExplicitSuccess,
            isCleanDelivered: isCleanDelivered,
            isCleanTaskSuccess: isCleanTaskSuccess
        )
    }

    private static func transition(
        from state: ActiveState,
        with row: CachedDecodedRow,
        info: RowClassification
    ) -> ActiveState {
        switch state {
        case .none:
            switch info.evidence {
            case .unknown:
                return .unknown(
                    row: row,
                    hasDeliveryFail: info.hasDeliveryFail,
                    deliveryRetryable: info.deliveryRetryable,
                    hasAbort: info.hasKnownAbort,
                    hasUnknownAbort: info.hasUnknownAbort,
                    hasCorrupt: info.hasCorruptFailure
                )
            case .failed:
                return .failed(
                    row: row,
                    hasDeliveryFail: info.hasDeliveryFail,
                    deliveryRetryable: info.deliveryRetryable,
                    hasAbort: info.hasKnownAbort
                )
            case .retrying:
                return .retrying(row: row)
            case .none:
                return info.hasUserStop ? .userStopped(row: row) : .none
            }

        case .userStopped(let prev):
            switch info.evidence {
            case .none:
                if info.hasUserStop {
                    return .userStopped(row: row)
                }
                if info.hasExplicitSuccess {
                    return .unknown(
                        row: row,
                        hasDeliveryFail: false,
                        deliveryRetryable: false,
                        hasAbort: false,
                        hasUnknownAbort: false,
                        hasCorrupt: false
                    )
                }
                return .userStopped(row: prev)
            case .failed, .retrying, .unknown:
                return .unknown(
                    row: row,
                    hasDeliveryFail: info.hasDeliveryFail,
                    deliveryRetryable: info.deliveryRetryable,
                    hasAbort: info.hasKnownAbort,
                    hasUnknownAbort: info.hasUnknownAbort,
                    hasCorrupt: info.hasCorruptFailure
                )
            }

        case .retrying(let prev):
            switch info.evidence {
            case .none:
                if isStrictlyLaterAttempt(from: prev, to: row) && (info.isCleanDelivered || info.isCleanTaskSuccess) {
                    return .none
                }
                if info.hasUserStop || info.hasExplicitSuccess {
                    return .unknown(
                        row: row,
                        hasDeliveryFail: true,
                        deliveryRetryable: true,
                        hasAbort: false,
                        hasUnknownAbort: false,
                        hasCorrupt: false
                    )
                }
                return .retrying(row: prev)
            case .retrying:
                return .retrying(row: row)
            case .failed:
                return .failed(
                    row: row,
                    hasDeliveryFail: info.hasDeliveryFail,
                    deliveryRetryable: info.deliveryRetryable,
                    hasAbort: info.hasKnownAbort
                )
            case .unknown:
                return .unknown(
                    row: row,
                    hasDeliveryFail: true,
                    deliveryRetryable: info.hasDeliveryFail ? info.deliveryRetryable : true,
                    hasAbort: info.hasKnownAbort,
                    hasUnknownAbort: info.hasUnknownAbort,
                    hasCorrupt: info.hasCorruptFailure
                )
            }

        case .failed(let prev, let prevDeliv, let prevRetry, let prevAbort):
            switch info.evidence {
            case .none:
                if isStrictlyLaterAttempt(from: prev, to: row) && info.isCleanTaskSuccess {
                    return .none
                }
                if info.hasUserStop || info.hasExplicitSuccess {
                    return .unknown(
                        row: row,
                        hasDeliveryFail: prevDeliv,
                        deliveryRetryable: prevRetry,
                        hasAbort: prevAbort,
                        hasUnknownAbort: false,
                        hasCorrupt: false
                    )
                }
                return .failed(
                    row: prev,
                    hasDeliveryFail: prevDeliv,
                    deliveryRetryable: prevRetry,
                    hasAbort: prevAbort
                )
            case .retrying:
                return .failed(
                    row: prev,
                    hasDeliveryFail: prevDeliv || info.hasDeliveryFail,
                    deliveryRetryable: prevDeliv ? prevRetry : info.deliveryRetryable,
                    hasAbort: prevAbort
                )
            case .failed:
                return .failed(
                    row: row,
                    hasDeliveryFail: prevDeliv || info.hasDeliveryFail,
                    deliveryRetryable: info.hasDeliveryFail ? info.deliveryRetryable : prevRetry,
                    hasAbort: prevAbort || info.hasKnownAbort
                )
            case .unknown:
                return .unknown(
                    row: row,
                    hasDeliveryFail: prevDeliv || info.hasDeliveryFail,
                    deliveryRetryable: info.hasDeliveryFail ? info.deliveryRetryable : prevRetry,
                    hasAbort: prevAbort || info.hasKnownAbort,
                    hasUnknownAbort: info.hasUnknownAbort,
                    hasCorrupt: info.hasCorruptFailure
                )
            }

        case .unknown(let prev, let prevDeliv, let prevRetry, let prevAbort, let prevUnkAbort, let prevCorrupt):
            return .unknown(
                row: prev,
                hasDeliveryFail: prevDeliv || info.hasDeliveryFail,
                deliveryRetryable: info.hasDeliveryFail ? info.deliveryRetryable : prevRetry,
                hasAbort: prevAbort || info.hasKnownAbort,
                hasUnknownAbort: prevUnkAbort || info.hasUnknownAbort,
                hasCorrupt: prevCorrupt || info.hasCorruptFailure
            )
        }
    }
}
