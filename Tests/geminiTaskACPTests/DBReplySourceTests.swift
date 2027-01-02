import CryptoKit
import Foundation
import SQLite3

private let secretPlaintext = "SECRET_PLAINTEXT_SHOULD_NEVER_APPEAR"

private final class CountingKeystore: KeyProviding {
    let key: SymmetricKey
    var keyCalls = 0
    var probeCalls = 0
    var statusCalls = 0

    init(key: SymmetricKey) {
        self.key = key
    }

    func key(keyID: UInt32, version: UInt32, allowReload: Bool) throws -> SymmetricKey {
        _ = allowReload
        keyCalls += 1
        guard keyID == 2 else { throw KeystoreError.disallowedKeyID(keyID) }
        guard version == 1 else { throw KeystoreError.missingKeyVersion(version) }
        return key
    }

    func status() -> KeystoreStatus {
        statusCalls += 1
        return KeystoreStatus(state: keyCalls > 0 || probeCalls > 0 ? "loaded" : "unloaded", loadedVersions: [1], failureReason: nil)
    }

    func probeLoad(allowInteraction: Bool) -> Result<[UInt32], KeystoreError> {
        _ = allowInteraction
        probeCalls += 1
        return .success([1])
    }
}

private final class SlowLateTailDBDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.05
    let fastPollInterval: TimeInterval = 0.05
    private let lock = NSLock()
    private var startedAt = Date()
    private let first = "Hello from the database reply"
    private let full = "Hello from the database reply with a late tail"

    func health() -> EnvironmentReport { EnvironmentReport() }
    func currentModelName() -> String? { "Neon" }
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        _ = mountDir
        _ = model
        _ = prompt
        lock.lock()
        startedAt = Date()
        lock.unlock()
        return existingChatUUID.isEmpty ? "c_db_tail_slow" : existingChatUUID
    }
    func observation(chatUUID: String) -> TurnObservation {
        _ = chatUUID
        lock.lock()
        let elapsed = Date().timeIntervalSince(startedAt)
        lock.unlock()
        let late = elapsed >= 1.0
        return TurnObservation(
            markdown: late ? full : first,
            stopVisible: !late,
            byteSize: late ? 80 : 40,
            replyFromDB: true,
            dbCompletion: late ? .complete : .streaming
        )
    }
    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
        _ = chatUUID
        _ = expected
        _ = allow
        return .success    }
    func stopConversation(chatUUID: String) -> Bool {
        _ = chatUUID
        return true
    }
}

private final class SplitThought2045Driver: AgentDriver {
    let pollInterval: TimeInterval = 0.05
    let fastPollInterval: TimeInterval = 0.05
    private let lock = NSLock()
    private var polls = 0
    private let stating = "Stating the required model identity"
    private let drafting = "Drafting the identity reply"
    private let provided = "Provided the required model identity information."
    private let answer = "I am Gemini."

    func health() -> EnvironmentReport { EnvironmentReport() }
    func currentModelName() -> String? { "Neon" }
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        _ = mountDir
        _ = model
        _ = prompt
        lock.lock()
        polls = 0
        lock.unlock()
        return existingChatUUID.isEmpty ? "c_2045" : existingChatUUID
    }
    func observation(chatUUID: String) -> TurnObservation {
        _ = chatUUID
        lock.lock()
        polls += 1
        let poll = polls
        lock.unlock()
        // obs 1: f31 Confirming only → empty thoughtText
        if poll == 1 {
            return TurnObservation(
                thoughtText: "",
                markdown: "",
                stopVisible: true,
                byteSize: 1,
                thoughts: [],
                activityBlockCount: 1,
                remyStatusLines: ["Confirming identity as a Gemini model"],
                goalStatus: .running
            )
        }
        // obs 2: f21 Stating
        if poll == 2 {
            return TurnObservation(
                thoughtText: stating,
                markdown: "",
                stopVisible: true,
                byteSize: 2,
                thoughts: [stating],
                activityBlockCount: 1,
                thoughtField21Count: 1,
                remyStatusLines: ["Confirming identity as a Gemini model"],
                goalStatus: .running
            )
        }
        // obs 3: f21 Stating + Drafting
        if poll == 3 {
            return TurnObservation(
                thoughtText: "\(stating)\n\(drafting)",
                markdown: "",
                stopVisible: true,
                byteSize: 3,
                thoughts: [stating, drafting],
                activityBlockCount: 1,
                thoughtField21Count: 2,
                remyStatusLines: ["Confirming identity as a Gemini model"],
                goalStatus: .running
            )
        }
        // obs 4+: answer is out; obs 5 adds a late thought that must not emit.
        let lateThought = poll >= 5
        let thoughtText = lateThought ? "\(stating)\n\(drafting)\n\(provided)" : "\(stating)\n\(drafting)"
        let thoughts = lateThought ? [stating, drafting, provided] : [stating, drafting]
        return TurnObservation(
            thoughtText: thoughtText,
            markdown: answer,
            stopVisible: false,
            byteSize: 4,
            replyFromDB: true,
            dbCompletion: .complete,
            thoughts: thoughts,
            activityBlockCount: lateThought ? 2 : 1,
            thoughtField21Count: 2,
            remyStatusLines: lateThought
                ? ["Confirming identity as a Gemini model", provided]
                : ["Confirming identity as a Gemini model"],
            goalStatus: lateThought ? .done : .running,
            remyTaskComplete: lateThought
        )
    }
    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
        _ = chatUUID
        _ = expected
        _ = allow
        return .success    }
    func stopConversation(chatUUID: String) -> Bool {
        _ = chatUUID
        return true
    }
}

private func encodeLongRemyCompletionProtoForTurn(blockCount: Int, toolCallCount: Int) -> Data {
    var states: [Data] = [
        ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .running)
    ]
    for index in 0..<toolCallCount {
        states.append(ChatMessageProto.encodeRemyProcessingStateForTesting(
            detailedToolCalls: [
                DecodedToolCall(
                    toolCallId: "call-\(index)",
                    name: "tool_\(index)",
                    explanation: "Tool call \(index)"
                )
            ]
        ))
    }
    while states.count < blockCount - 2 {
        states.append(ChatMessageProto.encodeRemyProcessingStateForTesting(
            summary: "progress \(states.count)"
        ))
    }
    states.append(ChatMessageProto.encodeRemyProcessingStateForTesting(isTaskComplete: true))
    states.append(ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .done))
    return ChatMessageProto.encodeForTesting(
        messageUUID: "m612",
        text: "pk612 equivalent long remy answer",
        chatUUID: "c_f31_hang",
        completenessState: .complete,
        remyProcessingStates: states
    )
}

private final class LongRemyCompletionDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.05
    let fastPollInterval: TimeInterval = 0.05
    private let decoded: DecodedChatMessage

    init(decoded: DecodedChatMessage) {
        self.decoded = decoded
    }

    func health() -> EnvironmentReport { EnvironmentReport() }
    func currentModelName() -> String? { "Neon" }
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        _ = mountDir
        _ = model
        _ = prompt
        return existingChatUUID.isEmpty ? "c_f31_hang" : existingChatUUID
    }
    func observation(chatUUID: String) -> TurnObservation {
        _ = chatUUID
        let snapshot = DBReplySnapshot(
            markdown: decoded.text,
            pk: 612,
            opt: 2,
            messageIndex: 1,
            byteSize: decoded.text.count,
            rowCount: 1,
            hasTaskArtifacts: false,
            activityBlockCount: decoded.activityBlockCount,
            thoughtField19Count: decoded.thoughtField19Count,
            thoughtField21Count: decoded.thoughtField21Count,
            topLevelVarints: decoded.topLevelVarints,
            keyVersion: 1,
            cipherBytes: decoded.text.count,
            plainBytes: decoded.text.count,
            thoughtText: decoded.thoughtText,
            completionSignal: decoded.completionSignal,
            completenessLabel: decoded.completenessState.label,
            waitingForUser: decoded.waitingForUserFromDB,
            hasToolConsentBlock: decoded.hasToolConsentBlock,
            hasElicitationsBlock: decoded.hasElicitationsBlock,
            goalStatusLabel: decoded.latestGoalStatus.label,
            remyStatusLines: decoded.remyStatusLines,
            remyToolCalls: decoded.remyToolCalls,
            goalStatus: decoded.latestGoalStatus,
            browserWaitingForUser: decoded.browserWaitingForUser,
            remyTaskComplete: decoded.remyTaskComplete,
            remyDisplayTruncated: decoded.remyDisplayTruncated,
            toolCallsDisplayTruncated: decoded.toolCallsDisplayTruncated,
            topLevelFieldsTruncated: decoded.topLevelFieldsTruncated
        )
        var state = TurnReplyState()
        return DBTurnCoordinator.observation(
            state: &state,
            result: .decrypted(snapshot),
            approval: nil,
            baselineByteSize: 0,
            log: { _ in }
        )
    }
    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
        _ = chatUUID
        _ = expected
        _ = allow
        return .success
    }
    func stopConversation(chatUUID: String) -> Bool {
        _ = chatUUID
        return true
    }
}

private final class Phase2TurnDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.05
    let fastPollInterval: TimeInterval = 0.05
    private let lock = NSLock()
    private var startedAt = Date()
    private let first: String
    private let full: String
    private let lateAfter: TimeInterval
    private let completeAfter: TimeInterval
    private let completion: DBCompletionSignal
    private let waitingForInput: Bool

    init(
        first: String,
        full: String? = nil,
        lateAfter: TimeInterval = 0,
        completeAfter: TimeInterval = 0,
        completion: DBCompletionSignal,
        waitingForInput: Bool = false
    ) {
        self.first = first
        self.full = full ?? first
        self.lateAfter = lateAfter
        self.completeAfter = completeAfter
        self.completion = completion
        self.waitingForInput = waitingForInput
    }

    func health() -> EnvironmentReport { EnvironmentReport() }
    func currentModelName() -> String? { "Neon" }
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        _ = mountDir
        _ = model
        _ = prompt
        lock.lock()
        startedAt = Date()
        lock.unlock()
        return existingChatUUID.isEmpty ? "c_phase2" : existingChatUUID
    }
    func observation(chatUUID: String) -> TurnObservation {
        _ = chatUUID
        lock.lock()
        let elapsed = Date().timeIntervalSince(startedAt)
        lock.unlock()
        let late = elapsed >= lateAfter
        let signal: DBCompletionSignal
        if waitingForInput {
            signal = .streaming
        } else if completion == .streaming, elapsed < completeAfter {
            signal = .streaming
        } else if completion == .streaming {
            signal = .complete
        } else {
            signal = completion
        }
        return TurnObservation(
            markdown: late ? full : first,
            stopVisible: signal == .streaming,
            byteSize: late ? 80 : 40,
            waitingForInput: waitingForInput,
            replyFromDB: true,
            dbCompletion: signal
        )
    }
    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
        _ = chatUUID
        _ = expected
        _ = allow
        return .success    }
    func stopConversation(chatUUID: String) -> Bool {
        _ = chatUUID
        return true
    }
}

private final class ReflowStreamingGuardDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.05
    let fastPollInterval: TimeInterval = 0.05
    private let lock = NSLock()
    private var startedAt = Date()

    func health() -> EnvironmentReport { EnvironmentReport() }
    func currentModelName() -> String? { "Neon" }
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        _ = mountDir
        _ = model
        _ = prompt
        lock.lock()
        startedAt = Date()
        lock.unlock()
        return existingChatUUID.isEmpty ? "c_reflow_guard" : existingChatUUID
    }
    func observation(chatUUID: String) -> TurnObservation {
        _ = chatUUID
        lock.lock()
        let elapsed = Date().timeIntervalSince(startedAt)
        lock.unlock()
        let bumped = elapsed >= 0.2
        let done = elapsed >= 0.45
        return TurnObservation(
            markdown: bumped ? "Reflow guard body updated." : "Reflow guard body",
            stopVisible: !done,
            byteSize: bumped ? 80 : 40,
            replyFromDB: true,
            dbCompletion: done ? .complete : .streaming
        )
    }
    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
        _ = chatUUID
        _ = expected
        _ = allow
        return .success    }
    func stopConversation(chatUUID: String) -> Bool {
        _ = chatUUID
        return true
    }
}

private final class TailRewriteGrowDBDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.05
    let fastPollInterval: TimeInterval = 0.05
    private let lock = NSLock()
    private var polls = 0
    let prefix = String(repeating: "前", count: 24)
    var partial: String { prefix + String(repeating: "甲", count: 14) }
    var rewrittenTail: String { String(repeating: "乙", count: 14) }
    var full: String { grown(238) }

    func grown(_ count: Int) -> String {
        prefix + rewrittenTail + String(repeating: "丙", count: count - 38)
    }

    func health() -> EnvironmentReport { EnvironmentReport() }
    func currentModelName() -> String? { "Neon" }
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        _ = mountDir
        _ = model
        _ = prompt
        lock.lock()
        polls = 0
        lock.unlock()
        return existingChatUUID.isEmpty ? "c_tail_rewrite" : existingChatUUID
    }
    func observation(chatUUID: String) -> TurnObservation {
        _ = chatUUID
        lock.lock()
        polls += 1
        let current = polls
        lock.unlock()
        let markdown: String
        let stopVisible: Bool
        let completion: DBCompletionSignal
        let byteSize: Int
        switch current {
        case 1:
            markdown = partial
            stopVisible = true
            completion = .streaming
            byteSize = 38
        case 2:
            markdown = grown(102)
            stopVisible = true
            completion = .streaming
            byteSize = 102
        case 3:
            markdown = grown(154)
            stopVisible = true
            completion = .streaming
            byteSize = 154
        default:
            markdown = full
            stopVisible = false
            completion = .complete
            byteSize = 238
        }
        return TurnObservation(
            markdown: markdown,
            stopVisible: stopVisible,
            byteSize: byteSize,
            replyFromDB: true,
            dbCompletion: completion
        )
    }
    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
        _ = chatUUID
        _ = expected
        _ = allow
        return .success    }
    func stopConversation(chatUUID: String) -> Bool {
        _ = chatUUID
        return true
    }
}

private final class PermissionRecordingTransport: AcpTransport {
    var outputClosed: Bool { false }
    private let lock = NSLock()
    private var responses: [String: [String: Any]] = [:]
    private var updates: [[String: Any]] = []
    private var permissions = 0
    private let signal = DispatchSemaphore(value: 0)

    func readMessage() -> [String: Any]? { nil }
    func deliverIfResponse(_ message: [String: Any]) -> Bool { false }

    @discardableResult func respond(id: Any, result: Any) -> FrameWriteResult {
        lock.lock()
        responses[JsonRpcTransport.idKey(id)] = ["id": id, "result": result]
        lock.unlock()
        signal.signal()
        return .complete
    }

    @discardableResult func respondError(id: Any, code: Int, message: String) -> FrameWriteResult {
        return respondError(id: id, code: code, message: message, data: nil)
    }

    @discardableResult func respondError(id: Any, code: Int, message: String, data: [String: Any]?) -> FrameWriteResult {
        var errorObj: [String: Any] = ["code": code, "message": message]
        if let data, !data.isEmpty {
            errorObj["data"] = data
        }
        lock.lock()
        responses[JsonRpcTransport.idKey(id)] = ["id": id, "error": errorObj]
        lock.unlock()
        signal.signal()
        return .complete
    }

    @discardableResult func notify(method: String, params: [String: Any]) -> FrameWriteResult {
        lock.lock()
        updates.append(["method": method, "params": params])
        lock.unlock()
        return .complete
    }

    func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval) -> [String: Any]? {
        _ = params
        _ = timeout
        guard method == "session/request_permission" else { return nil }
        lock.lock()
        permissions += 1
        lock.unlock()
        return [
            "result": [
                "outcome": [
                    "outcome": "selected",
                    "optionId": "allow-once",
                ],
            ],
        ]
    }

    func permissionRequestCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return permissions
    }

    func recordedMessageText() -> String {
        lock.lock()
        let snapshot = updates
        lock.unlock()
        return snapshot.compactMap { item -> String? in
            let params = item["params"] as? [String: Any]
            let update = params?["update"] as? [String: Any]
            guard update?["sessionUpdate"] as? String == "agent_message_chunk" else { return nil }
            let content = update?["content"] as? [String: Any]
            return content?["text"] as? String
        }.joined()
    }

    func response(id: Any) -> [String: Any]? {
        lock.lock()
        defer { lock.unlock() }
        return responses[JsonRpcTransport.idKey(id)]
    }

    func waitForResponse(id: Any, timeout: TimeInterval) -> [String: Any]? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let found = response(id: id) { return found }
            _ = signal.wait(timeout: .now() + 0.05)
        }
        return response(id: id)
    }

    func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval, control: TurnControl?, onWritten: (() -> Void)?) -> [String: Any]? { onWritten?(); return sendReverseRequest(method: method, params: params, timeout: timeout) }
}

private final class ToolPermissionGapDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.05
    let fastPollInterval: TimeInterval = 0.05
    private let lock = NSLock()
    private var polls = 0
    private var state = TurnReplyState()
    var resolveCalls = 0
    var stopCalls = 0
    private let card = DecodedActionCard(
        cardID: "http://googleusercontent.com/action_card_content/gap_card",
        title: "运行命令",
        body: "允许运行以下命令",
        allowLabel: "允许",
        denyLabel: "拒绝",
        detailLabel: "命令",
        detailText: "`echo ok`",
        iconName: "shield_lock_rond100",
        actionKindCode: 2
    )

    func health() -> EnvironmentReport { EnvironmentReport() }
    func currentModelName() -> String? { "Neon" }

    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        _ = mountDir
        _ = model
        _ = prompt
        lock.lock()
        polls = 0
        state = TurnReplyState()
        resolveCalls = 0
        stopCalls = 0
        lock.unlock()
        return existingChatUUID.isEmpty ? "c_tool_perm_gap" : existingChatUUID
    }

    func observation(chatUUID: String) -> TurnObservation {
        _ = chatUUID
        lock.lock()
        polls += 1
        let poll = polls
        var currentState = state
        lock.unlock()

        let obs: TurnObservation
        switch poll {
        case 1, 2:
            let toolSnapshot = DBReplySnapshot(
                markdown: "",
                pk: 901,
                opt: 1,
                messageIndex: 1,
                byteSize: 32,
                rowCount: 1,
                hasTaskArtifacts: false,
                activityBlockCount: 1,
                thoughtField19Count: 0,
                thoughtField21Count: 0,
                topLevelVarints: [:],
                keyVersion: 1,
                cipherBytes: 32,
                plainBytes: 24,
                thoughtText: "Planning tool run",
                completionSignal: .streaming,
                remyToolCalls: [
                    DecodedToolCall(
                        toolCallId: "call-gap-1",
                        name: "run_shell",
                        explanation: "Run command"
                    ),
                ],
                goalStatus: .blocked,
                actionCards: [card]
            )
            obs = DBTurnCoordinator.observation(
                state: &currentState,
                result: .decrypted(toolSnapshot),
                now: 1_000,
                log: { _ in }
            )
        case 3, 4:
            let gapTime: TimeInterval = poll == 3 ? 1_150 : 1_250
            obs = DBTurnCoordinator.observation(
                state: &currentState,
                result: .noNewRow(userRowConfirmed: true),
                now: gapTime,
                log: { _ in }
            )
        default:
            let finalSnapshot = DBReplySnapshot(
                markdown: "Tool completed successfully.",
                pk: 902,
                opt: 1,
                messageIndex: 3,
                byteSize: 64,
                rowCount: 1,
                hasTaskArtifacts: false,
                activityBlockCount: 2,
                thoughtField19Count: 0,
                thoughtField21Count: 0,
                topLevelVarints: [:],
                keyVersion: 1,
                cipherBytes: 64,
                plainBytes: 48,
                thoughtText: "Planning tool run",
                completionSignal: .complete,
                remyToolCalls: [
                    DecodedToolCall(
                        toolCallId: "call-gap-1",
                        name: "run_shell",
                        explanation: "Run command"
                    ),
                ],
                goalStatus: .done,
                remyTaskComplete: true,
                actionCards: [card]
            )
            obs = DBTurnCoordinator.observation(
                state: &currentState,
                result: .decrypted(finalSnapshot),
                now: 1_251,
                log: { _ in }
            )
        }
        lock.lock()
        state = currentState
        lock.unlock()
        return obs
    }

    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
        _ = chatUUID
        _ = allow
        _ = expected
        lock.lock()
        resolveCalls += 1
        lock.unlock()
        return .success
    }

    func stopConversation(chatUUID: String) -> Bool {
        _ = chatUUID
        lock.lock()
        stopCalls += 1
        lock.unlock()
        return true
    }
}

private final class LateTailDBDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.05
    let fastPollInterval: TimeInterval = 0.05
    private let lock = NSLock()
    private var startedAt = Date()
    private let first = "Hello from the database reply"
    private let full = "Hello from the database reply with a late tail"

    func health() -> EnvironmentReport { EnvironmentReport() }
    func currentModelName() -> String? { "Neon" }
    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        _ = mountDir
        _ = model
        _ = prompt
        lock.lock()
        startedAt = Date()
        lock.unlock()
        return existingChatUUID.isEmpty ? "c_db_tail" : existingChatUUID
    }
    func observation(chatUUID: String) -> TurnObservation {
        _ = chatUUID
        lock.lock()
        let elapsed = Date().timeIntervalSince(startedAt)
        lock.unlock()
        let late = elapsed >= 0.30
        return TurnObservation(
            markdown: late ? full : first,
            stopVisible: !late,
            byteSize: late ? 80 : 40,
            replyFromDB: true,
            dbDiagnostic: late ? "pk=2 opt=2 idx=1 rows=1 act=0 v=-" : "pk=2 opt=1 idx=1 rows=1 act=0 v=-",
            dbCompletion: late ? .complete : .streaming
        )
    }
    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
        _ = chatUUID
        _ = expected
        _ = allow
        return .success    }
    func stopConversation(chatUUID: String) -> Bool {
        _ = chatUUID
        return true
    }
}

final class DBReplySourceTests {
    private let keyBytes = Data(repeating: 0x42, count: 32)
    private var testKey: SymmetricKey { SymmetricKey(data: keyBytes) }

    func runAll() throws {
        testRuntimeConfig()
        try testDecryptorNoNewRowAndFirstTurn()
        try testDecryptorCacheHitAndOptBump()
        try testDecryptorMultiRowJoin()
        try testDecryptorNormalizesParagraphBreaks()
        try testCheckDecryptMetadataOnly()
        try testSameTextFollowUpBypassesGate()
        try testTurnExecutorKeepsLateDBTail()
        testCoordinatorFallbackAndLock()
        testDriverInitDoesNotTouchKeystore()
        try testInvalidBaselineDoesNotReplayHistory()
        try testStoreGenerationInvalidatesDecryptCache()
        try testSnapshotInvalidatesDecryptCache()
        try testCheckDecryptGlobalLatestAcceptsProtoChatUUID()
        try testUUIDMismatchHardFailure()
        testTransientEscalationAfterGrace()
        testNoNewRowPendingLifecycle()
        testFollowUpPendingDoesNotLeakPriorTurnThoughts()
        try testLateTailWithTwoSecondSettle()
        try testDoctorCLIExitCodes()
        testProbeDBCLIExitCodes()
        testCLIArgumentValidationOrdering()
        testProbeDBFlagParsing()
        testPhase2RuntimeConfig()
        try testFastDBCompleteSettle()
        try testStreamingProtectsLateDBWrite()
        try testStoppedTurnSettlesPromptly()
        try testDBThoughtsAndZeroPlaintextDiagnostics()
        try testDBWaitingAndConsentHoldTurn()
        try testMultiRowCombineCompletionAggregation()
        try testDeliveryFailurePrivacyAndRetryableHandling()
        try testReflowConfirmationStreamingGuard()
        try testTurnExecutorReconcilesTailRewriteGrowth()
        try test2045LateRemyStatusDoesNotSplitThoughtsAfterAnswer()
        testPureImageCoordinatorObservation()
        try testBackfilledErrorBeforeUserRowIsIgnoredUntilRealTurnArrives()
        try testMismatchedPairUUIDAndStaleTimestampRejected()
        try testStopCannotFallBackToHistoricalUser()
        try testStopTurnStateRejectsWrongPairTerminal()
        try testStopThirdTurnRequiredUserAfterBaselinePK()
        try testClaimedUserUUIDDegradationRejectsConflictAssistant()
        try testPinnedStoreIdentityMismatchOnRead()
        try testTurnExecutorFinishesLongRemyF31Completion()
        try testCombinePassthroughDisplayTruncationFlags()
        testPostAssistantObservationOrigins()
        testToolOnlyRowSurvivesNoNewRowPastTimeout()
        testActionCardOnlyRowPreservesSnapshotAndApprovalAcrossNoNewRow()
        testEmptySkeletonActivityRowMarksObservedAndSkipsTimeout()
        testEmittedFromDBSemanticsUnchanged()
        try testSQLiteToolRowThenNewUserRowNoNewRowHoldsSnapshotUntilFinalReply()
        try testProtocolToolPermissionGapDoesNotTimeoutOrReprompt()
        try testResultEvidenceF32CompleteWithNonRetryableF9FailureIndependentOfContent()
        try testResultEvidenceAbortWithDeliveredWasStoppedAndRetryableF9()
        try testResultEvidenceUnknownAndCorruptFailureFields()
        try testResultEvidenceRetryableAndRecoveryRules()
        try testMissingGeneratedImageF21ErrorVsPending()
        try testResultEvidenceTruncationAndSecretSentinel()
        try testReadLatestReplyWithClaimRejectsCompetingUserRow()
    }

    func testPhase2RuntimeConfig() {
        XCTAssertEqual(RuntimeConfig.dbCompleteSettleInterval(environment: [:]), 0.15)
        XCTAssertEqual(RuntimeConfig.dbCompleteSettleInterval(environment: ["GEMINI_TASK_ACP_DB_COMPLETE_SETTLE": "0.25"]), 0.25)
        XCTAssertEqual(RuntimeConfig.dbCompleteSettleInterval(environment: ["GEMINI_TASK_ACP_DB_COMPLETE_SETTLE": "0"]), 0.15)
        XCTAssertEqual(RuntimeConfig.dbCompleteSettleInterval(environment: ["GEMINI_TASK_ACP_DB_COMPLETE_SETTLE": "-1"]), 0.15)
    }

    func testFastDBCompleteSettle() throws {
        let elapsed = try runPhase2Turn(
            name: "fast-complete",
            timeout: 4,
            extraEnv: [
                "GEMINI_TASK_ACP_DB_SETTLE": "2",
                "GEMINI_TASK_ACP_DB_COMPLETE_SETTLE": "0.15",
            ],
            driver: Phase2TurnDriver(
                first: "Phase 2 complete body",
                completion: .complete
            )
        )
        XCTAssertTrue(elapsed.finished, "complete DB turn should finish")
        XCTAssertTrue(elapsed.seconds < 1.5, "fast settle took \(elapsed.seconds)s")
        XCTAssertTrue(elapsed.seconds < 2.0, "fast settle exceeded fast-path budget: \(elapsed.seconds)s")
        XCTAssertTrue(elapsed.log.contains("because=db-complete"), elapsed.log)
        XCTAssertTrue(elapsed.emitted.contains("Phase 2 complete body"), elapsed.emitted)
    }

    func testStreamingProtectsLateDBWrite() throws {
        let elapsed = try runPhase2Turn(
            name: "streaming-late",
            timeout: 6,
            extraEnv: [
                "GEMINI_TASK_ACP_DB_SETTLE": "2",
                "GEMINI_TASK_ACP_DB_COMPLETE_SETTLE": "0.15",
            ],
            driver: Phase2TurnDriver(
                first: "Hello from the database reply",
                full: "Hello from the database reply with a late tail",
                lateAfter: 0.35,
                completeAfter: 0.50,
                completion: .streaming
            )
        )
        XCTAssertTrue(elapsed.finished, "streaming turn should finish after complete")
        XCTAssertTrue(elapsed.seconds >= 0.35, "streaming finished too early: \(elapsed.seconds)s")
        XCTAssertTrue(elapsed.emitted.contains("late tail"), "late DB tail was truncated: \(elapsed.emitted)")
        XCTAssertTrue(elapsed.log.contains("because=db-complete") || elapsed.log.contains("because=db-settled"), elapsed.log)
    }

    func testStoppedTurnSettlesPromptly() throws {
        let elapsed = try runPhase2Turn(
            name: "stopped",
            timeout: 4,
            extraEnv: [
                "GEMINI_TASK_ACP_DB_SETTLE": "2",
                "GEMINI_TASK_ACP_DB_COMPLETE_SETTLE": "0.15",
            ],
            driver: Phase2TurnDriver(
                first: "Stopped reply body",
                completion: .stopped
            )
        )
        XCTAssertTrue(elapsed.finished, "stopped DB turn should finish")
        XCTAssertTrue(elapsed.seconds < 1.5, "stopped settle took \(elapsed.seconds)s")
        XCTAssertTrue(elapsed.seconds < 2.0, "stopped settle exceeded fast-path budget: \(elapsed.seconds)s")
        XCTAssertTrue(elapsed.log.contains("because=db-stopped"), elapsed.log)
    }

    func testDBThoughtsAndZeroPlaintextDiagnostics() throws {
        let thoughtSecret = "SECRET_THOUGHT_SHOULD_NEVER_APPEAR"
        let answerSecret = "SECRET_ANSWER_SHOULD_NEVER_APPEAR"
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let thinking = ChatMessageProto.encodeThinkingStateForTesting(
            header: thoughtSecret,
            body: thoughtSecret,
            snippet: thoughtSecret,
            steps: [
                ChatMessageProto.encodeThoughtStepForTesting(header: "Reading the repository")
            ]
        )
        let remy = ChatMessageProto.encodeRemyProcessingStateForTesting(
            toolCalls: [(summary: "Listed project files", explanation: nil, name: "list_dir")],
            modelThoughtSummary: "Reading the repository",
            summary: "Block summary"
        )
        try fixture.insertAssistant(
            pk: 110,
            opt: 1,
            chatUUID: "c_thoughts",
            index: 1,
            text: answerSecret,
            completenessState: .complete,
            thinkingStates: [thinking],
            remyProcessingStates: [remy],
            modelDisplayName: "Gemini Test"
        )
        try fixture.insertAssistant(
            pk: 111,
            opt: 1,
            chatUUID: "c_thoughts",
            index: 2,
            text: "",
            completenessState: .complete,
            thinkingStates: [ChatMessageProto.encodeThinkingStateForTesting(
                steps: [ChatMessageProto.encodeThoughtStepForTesting(header: "Reading the repository")]
            )],
            modelDisplayName: "Gemini Test"
        )

        let enabled = fixture.decryptor.readLatestReply(chatUUID: "c_thoughts", afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let snapshot) = enabled else {
            TestLog.fail("expected decrypted thoughts, got \(enabled)")
            return
        }
        XCTAssertFalse(snapshot.thoughtText.contains(thoughtSecret))
        XCTAssertTrue(snapshot.thoughtText.contains("Reading the repository"))
        XCTAssertFalse(snapshot.thoughtText.contains("Listed project files"))
        XCTAssertFalse(snapshot.thoughtText.contains("Block summary"))
        XCTAssertEqual(snapshot.thoughtText.components(separatedBy: "\n").filter { $0 == "Reading the repository" }.count, 1)
        XCTAssertEqual(snapshot.completionSignal, .complete)
        XCTAssertEqual(snapshot.modelName, "Gemini Test")
        XCTAssertGreaterThan(snapshot.thoughtChars, 0)
        XCTAssertFalse(snapshot.diagnosticSummary.contains(thoughtSecret))
        XCTAssertFalse(snapshot.diagnosticSummary.contains(answerSecret))
        XCTAssertTrue(snapshot.diagnosticSummary.contains("thChars=\(snapshot.thoughtChars)"))
        XCTAssertTrue(snapshot.diagnosticSummary.contains("comp=complete"))
        XCTAssertTrue(snapshot.diagnosticSummary.contains("toolCalls="))
        XCTAssertTrue(snapshot.diagnosticSummary.contains("images="))
        XCTAssertFalse(snapshot.diagnosticSummary.contains("Listed project files"))

        var state = TurnReplyState()
        let emitted = DBTurnCoordinator.observation(
            state: &state,
            result: .decrypted(snapshot),
            approval: nil,
            baselineByteSize: snapshot.byteSize,
            log: { _ in }
        )
        XCTAssertEqual(emitted.thoughtText, snapshot.thoughtText)
        XCTAssertEqual(emitted.dbCompletion, .complete)
        XCTAssertFalse((emitted.dbDiagnostic ?? "").contains(thoughtSecret))
        XCTAssertFalse((emitted.dbDiagnostic ?? "").contains(answerSecret))

        let report = fixture.decryptor.checkDecrypt(chatUUID: "c_thoughts", allowInteraction: false)
        XCTAssertTrue(report.ok)
        XCTAssertGreaterThan(report.thoughtChars ?? 0, 0)
        XCTAssertEqual(report.completionSignal, "complete")
        let text = report.text()
        XCTAssertFalse(text.contains(thoughtSecret))
        XCTAssertFalse(text.contains(answerSecret))
        let json = report.jsonObject()
        let encoded = try JSONSerialization.data(withJSONObject: json, options: [])
        let jsonText = String(data: encoded, encoding: .utf8) ?? ""
        XCTAssertFalse(jsonText.contains(thoughtSecret))
        XCTAssertFalse(jsonText.contains(answerSecret))

        let probe = ProbeDBSample(
            sample: 0,
            elapsedMs: 1,
            pk: snapshot.pk,
            opt: snapshot.opt,
            messageIndex: snapshot.messageIndex,
            byteSize: snapshot.byteSize,
            rowCount: snapshot.rowCount,
            cipherBytes: snapshot.cipherBytes,
            plainBytes: snapshot.plainBytes,
            textChars: snapshot.markdown.count,
            activityBlockCount: snapshot.activityBlockCount,
            thought19Count: snapshot.thoughtField19Count,
            thought21Count: snapshot.thoughtField21Count,
            topLevelVarints: snapshot.topLevelVarints,
            error: nil,
            completenessLabel: snapshot.completenessLabel,
            segmentLabel: snapshot.segmentLabel,
            wasStopped: snapshot.wasStopped,
            abortReasonLabel: snapshot.abortReasonLabel,
            deliveryStatusLabel: snapshot.deliveryStatusLabel,
            waitingForUser: snapshot.waitingForUser,
            hasToolConsentBlock: snapshot.hasToolConsentBlock,
            hasElicitationsBlock: snapshot.hasElicitationsBlock,
            goalStatusLabel: snapshot.goalStatusLabel,
            thoughtChars: snapshot.thoughtChars,
            modelName: snapshot.modelName,
            completionSignal: snapshot.completionSignal.label
        )
        XCTAssertFalse(probe.text().contains(thoughtSecret))
        XCTAssertFalse(probe.text().contains(answerSecret))
        XCTAssertTrue(probe.text().contains("thChars=\(snapshot.thoughtChars)"))
        let probeJSON = try JSONSerialization.data(withJSONObject: probe.jsonObject(), options: [])
        let probeJSONText = String(data: probeJSON, encoding: .utf8) ?? ""
        XCTAssertFalse(probeJSONText.contains(thoughtSecret))
        XCTAssertFalse(probeJSONText.contains(answerSecret))
    }

    func testDBWaitingAndConsentHoldTurn() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try fixture.insertAssistant(
            pk: 120,
            opt: 1,
            chatUUID: "c_wait",
            index: 1,
            text: "Need a decision",
            completenessState: .complete,
            messageTree: ChatMessageProto.encodeMessageTreeForTesting(hasElicitationsBlock: true)
        )
        let completedFollowUpRead = fixture.decryptor.readLatestReply(chatUUID: "c_wait", afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let completedFollowUpSnap) = completedFollowUpRead else {
            TestLog.fail("expected completed follow-up decrypt, got \(completedFollowUpRead)")
            return
        }
        XCTAssertFalse(completedFollowUpSnap.waitingForUser)
        XCTAssertTrue(completedFollowUpSnap.hasElicitationsBlock)
        XCTAssertEqual(completedFollowUpSnap.completionSignal, .complete)
        var completedFollowUpState = TurnReplyState()
        let completedFollowUpObs = DBTurnCoordinator.observation(
            state: &completedFollowUpState,
            result: .decrypted(completedFollowUpSnap),
            approval: nil,
            baselineByteSize: completedFollowUpSnap.byteSize,
            log: { _ in }
        )
        XCTAssertFalse(completedFollowUpObs.waitingForInput)
        XCTAssertEqual(completedFollowUpObs.dbCompletion, .complete)

        try fixture.insertAssistant(
            pk: 122,
            opt: 1,
            chatUUID: "c_wait_blocked",
            index: 1,
            text: "Need a decision",
            completenessState: .complete,
            messageTree: ChatMessageProto.encodeMessageTreeForTesting(hasElicitationsBlock: true),
            remyProcessingStates: [
                ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .blocked)
            ]
        )
        let waitingRead = fixture.decryptor.readLatestReply(chatUUID: "c_wait_blocked", afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let waitingSnap) = waitingRead else {
            TestLog.fail("expected waiting decrypt, got \(waitingRead)")
            return
        }
        XCTAssertTrue(waitingSnap.waitingForUser)
        XCTAssertTrue(waitingSnap.hasElicitationsBlock)
        XCTAssertEqual(waitingSnap.completionSignal, .streaming)
        var waitingState = TurnReplyState()
        let waitingObs = DBTurnCoordinator.observation(
            state: &waitingState,
            result: .decrypted(waitingSnap),
            approval: nil,
            baselineByteSize: waitingSnap.byteSize,
            log: { _ in }
        )
        XCTAssertTrue(waitingObs.waitingForInput)
        XCTAssertEqual(waitingObs.dbCompletion, .streaming)
        var gate = TurnEndGate()
        XCTAssertFalse(gate.ready(
            stopVisible: false,
            answerEmpty: false,
            waiting: waitingObs.waitingForInput,
            approving: false,
            updateFinished: true,
            now: 10
        ))

        try fixture.insertAssistant(
            pk: 121,
            opt: 1,
            chatUUID: "c_consent",
            index: 1,
            text: "Allow this tool?",
            completenessState: .complete,
            messageTree: ChatMessageProto.encodeMessageTreeForTesting(hasToolConsentBlock: true)
        )
        let consentRead = fixture.decryptor.readLatestReply(chatUUID: "c_consent", afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let consentSnap) = consentRead else {
            TestLog.fail("expected consent decrypt, got \(consentRead)")
            return
        }
        XCTAssertTrue(consentSnap.hasToolConsentBlock)
        XCTAssertEqual(consentSnap.completionSignal, .streaming)
        var consentState = TurnReplyState()
        let consentObs = DBTurnCoordinator.observation(
            state: &consentState,
            result: .decrypted(consentSnap),
            approval: nil,
            baselineByteSize: consentSnap.byteSize,
            log: { _ in }
        )
        XCTAssertEqual(consentObs.dbCompletion, .streaming)
        XCTAssertTrue(consentObs.hasToolConsentBlock)
        XCTAssertFalse(consentObs.blocksFinish)
        XCTAssertTrue(consentObs.stopVisible)
    }

    func testMultiRowCombineCompletionAggregation() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try fixture.insertAssistant(
            pk: 301,
            opt: 1,
            chatUUID: "c_multi_signal",
            index: 1,
            text: "row one",
            completenessState: .complete
        )
        try fixture.insertAssistant(
            pk: 302,
            opt: 1,
            chatUUID: "c_multi_signal",
            index: 2,
            text: "row two",
            completenessState: .partial
        )
        let joined = fixture.decryptor.readLatestReply(chatUUID: "c_multi_signal", afterIndex: 0, excludingPK: nil)
        guard case .decrypted(let snapshot) = joined else {
            TestLog.fail("expected joined decrypt, got \(joined)")
            return
        }
        XCTAssertEqual(snapshot.completionSignal, .streaming)
        XCTAssertEqual(snapshot.markdown, "row one\n\nrow two")
    }

    func testDeliveryFailurePrivacyAndRetryableHandling() throws {
        let secret = "SECRET_DELIVERY_MSG"
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try fixture.insertAssistant(
            pk: 310,
            opt: 1,
            chatUUID: "c_delivery_fail",
            index: 1,
            text: "",
            completenessState: .complete,
            deliveryStatus: .failed(message: secret, retryable: false, isAuthError: false)
        )
        let read = fixture.decryptor.readLatestReply(chatUUID: "c_delivery_fail", afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let snapshot) = read else {
            TestLog.fail("expected decrypt, got \(read)")
            return
        }
        XCTAssertFalse(snapshot.diagnosticSummary.contains(secret))
        var state = TurnReplyState()
        let obs = DBTurnCoordinator.observation(
            state: &state,
            result: .decrypted(snapshot),
            approval: nil,
            baselineByteSize: snapshot.byteSize,
            log: { _ in }
        )
        XCTAssertEqual(obs.error, DBTurnCoordinator.deliveryFailureError)
        XCTAssertFalse((obs.error ?? "").contains(secret))

        let report = fixture.decryptor.checkDecrypt(chatUUID: "c_delivery_fail", allowInteraction: false)
        XCTAssertTrue(report.ok)
        let reportJSON = String(data: try JSONSerialization.data(withJSONObject: report.jsonObject()), encoding: .utf8) ?? ""
        XCTAssertFalse(report.text().contains(secret))
        XCTAssertFalse(reportJSON.contains(secret))

        try fixture.insertAssistant(
            pk: 311,
            opt: 1,
            chatUUID: "c_delivery_retry",
            index: 1,
            text: "",
            completenessState: .partial,
            deliveryStatus: .failed(message: secret, retryable: true, isAuthError: false)
        )
        let retryRead = fixture.decryptor.readLatestReply(chatUUID: "c_delivery_retry", afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let retrySnap) = retryRead else {
            TestLog.fail("expected retry decrypt, got \(retryRead)")
            return
        }
        var retryState = TurnReplyState()
        let retryObs = DBTurnCoordinator.observation(
            state: &retryState,
            result: .decrypted(retrySnap),
            approval: nil,
            baselineByteSize: retrySnap.byteSize,
            log: { _ in }
        )
        XCTAssertNil(retryObs.error)
    }

    func testTurnExecutorReconcilesTailRewriteGrowth() throws {
        let driver = TailRewriteGrowDBDriver()
        XCTAssertEqual(driver.partial.count, 38)
        XCTAssertEqual(driver.full.count, 238)
        XCTAssertFalse(driver.full.hasPrefix(driver.partial))
        let elapsed = try runPhase2Turn(
            name: "tail-rewrite-growth",
            timeout: 5,
            extraEnv: [
                "GEMINI_TASK_ACP_DB_SETTLE": "0.2",
                "GEMINI_TASK_ACP_DB_COMPLETE_SETTLE": "0.15",
            ],
            driver: driver
        )
        XCTAssertTrue(elapsed.finished, "rewritten DB turn should finish")
        XCTAssertEqual(elapsed.emitted, driver.full, "ACP chunks must concatenate to the final reply byte-for-byte")
        XCTAssertFalse(elapsed.emitted.contains(String(repeating: "甲", count: 14) + String(repeating: "乙", count: 14)))
        XCTAssertTrue(elapsed.log.contains("emittedLen="), elapsed.log)
        XCTAssertTrue(elapsed.log.contains("because=db-complete") || elapsed.log.contains("because=reflow") || elapsed.log.contains("because=db-settled"), elapsed.log)
        XCTAssertFalse(elapsed.log.contains(driver.full), "last-turn.log must stay metadata-only")
        XCTAssertFalse(elapsed.log.contains(driver.partial), "last-turn.log must stay metadata-only")
        XCTAssertFalse(elapsed.log.contains(driver.prefix), "last-turn.log must stay metadata-only")
    }

    func testReflowConfirmationStreamingGuard() throws {
        let elapsed = try runPhase2Turn(
            name: "reflow-streaming-guard",
            timeout: 4,
            extraEnv: [
                "GEMINI_TASK_ACP_DB_SETTLE": "0.15",
                "GEMINI_TASK_ACP_DB_COMPLETE_SETTLE": "0.15",
            ],
            driver: ReflowStreamingGuardDriver()
        )
        XCTAssertTrue(elapsed.finished, "streaming reflow guard turn should finish")
        XCTAssertFalse(elapsed.log.contains("because=reflow"), elapsed.log)
    }

    func test2045LateRemyStatusDoesNotSplitThoughtsAfterAnswer() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-db-2045-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cwd = root.appendingPathComponent("t3home/scratch/2026-12-19-split-thought")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        withEnvironment([
            "T3CODE_HOME": root.appendingPathComponent("t3home").path,
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
            "GEMINI_TASK_ACP_LOG_DIR": root.path,
            "GEMINI_TASK_ACP_TURN_TIMEOUT": "5",
            "GEMINI_TASK_ACP_TRACE_CONTENT": "1",
        ]) {
            let driver = SplitThought2045Driver()
            let transport = RecordingTransport()
            let server = AcpSessionServer(
                driver: driver,
                sessions: SessionStore(directory: root.appendingPathComponent("state"), environment: [:]),
                mock: false,
                transport: transport
            )
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
            server.handle([
                "jsonrpc": "2.0",
                "id": 2,
                "method": "session/new",
                "params": ["cwd": cwd.path, "mcpServers": []],
            ])
            let sessionId = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
            XCTAssertFalse(sessionId.isEmpty)
            server.handle([
                "jsonrpc": "2.0",
                "id": 3,
                "method": "session/prompt",
                "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "who are you"]]],
            ])
            let finished = transport.waitForResponse(id: 3, timeout: 5)
            XCTAssertTrue(finished != nil, "20:45 turn should finish")
            XCTAssertNil(finished?["error"])

            let updates = transport.recordedUpdates()
            var thoughtChunks: [(id: String, text: String)] = []
            var answerStarted = false
            var postAnswerThoughts = 0
            for item in updates {
                let params = item["params"] as? [String: Any]
                let update = params?["update"] as? [String: Any]
                let kind = update?["sessionUpdate"] as? String
                let content = update?["content"] as? [String: Any]
                let text = content?["text"] as? String ?? ""
                let messageId = update?["messageId"] as? String ?? ""
                if kind == "agent_message_chunk" {
                    answerStarted = true
                } else if kind == "agent_thought_chunk" {
                    if answerStarted {
                        postAnswerThoughts += 1
                    } else {
                        thoughtChunks.append((messageId, text))
                    }
                }
            }
            XCTAssertEqual(postAnswerThoughts, 0, "late thought after the answer must be suppressed")
            XCTAssertFalse(thoughtChunks.isEmpty, "pre-answer f21 thoughts should emit")
            let f21Ids = thoughtChunks.map(\.id)
            var contiguousF21: [String] = []
            for mid in f21Ids {
                if contiguousF21.last != mid { contiguousF21.append(mid) }
            }
            XCTAssertEqual(contiguousF21.count, Set(contiguousF21).count, "f21 step messageIds must not repeat after another step intervenes")
            XCTAssertTrue(thoughtChunks.allSatisfy { $0.id.contains("thought-") && $0.id.split(separator: "-").count >= 4 }, "\(thoughtChunks.map(\.id))")
            let joinedThoughts = thoughtChunks.map(\.text).joined()
            XCTAssertTrue(joinedThoughts.contains("Stating the required model identity"), joinedThoughts)
            XCTAssertTrue(joinedThoughts.contains("Drafting the identity reply"), joinedThoughts)
            XCTAssertFalse(joinedThoughts.contains("Status:"), joinedThoughts)
            XCTAssertFalse(joinedThoughts.contains("Confirming identity as a Gemini model"), joinedThoughts)
            XCTAssertFalse(joinedThoughts.contains("Provided the required model identity information."), joinedThoughts)
            XCTAssertTrue(transport.recordedMessageText().contains("I am Gemini."))

            let tracePath = root.appendingPathComponent("last-trace.jsonl").path
            let traceText = (try? String(contentsOfFile: tracePath, encoding: .utf8)) ?? ""
            XCTAssertTrue(traceText.contains("\"thoughtOrderDrift\":false") || traceText.contains("\"thoughtOrderDrift\": false"), traceText)
        }
    }

    private struct Phase2TurnResult {
        var finished: Bool
        var seconds: TimeInterval
        var emitted: String
        var log: String
    }

    private func runPhase2Turn(
        name: String,
        timeout: TimeInterval,
        extraEnv: [String: String],
        driver: AgentDriver
    ) throws -> Phase2TurnResult {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-db-\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cwd = root.appendingPathComponent("home/scratch/\(name)")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        var env = [
            "T3CODE_HOME": root.appendingPathComponent("home").path,
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
            "GEMINI_TASK_ACP_TURN_TIMEOUT": String(Int(timeout)),
        ]
        for (key, value) in extraEnv {
            env[key] = value
        }
        var result = Phase2TurnResult(finished: false, seconds: timeout, emitted: "", log: "")
        withEnvironment(env) {
            let transport = RecordingTransport()
            let server = AcpSessionServer(
                driver: driver,
                sessions: SessionStore(directory: root.appendingPathComponent("state"), environment: [:]),
                mock: false,
                transport: transport
            )
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
            server.handle([
                "jsonrpc": "2.0",
                "id": 2,
                "method": "session/new",
                "params": ["cwd": cwd.path, "mcpServers": []],
            ])
            let sessionId = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
            let started = Date()
            server.handle([
                "jsonrpc": "2.0",
                "id": 3,
                "method": "session/prompt",
                "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "hello"]]],
            ])
            let finished = transport.waitForResponse(id: 3, timeout: timeout)
            result.seconds = Date().timeIntervalSince(started)
            result.finished = finished != nil && finished?["error"] == nil
            result.emitted = transport.recordedMessageText()
            result.log = (try? String(contentsOfFile: root.appendingPathComponent("last-turn.log").path, encoding: .utf8)) ?? ""
        }
        return result
    }

    func testRuntimeConfig() {
        XCTAssertEqual(RuntimeConfig.dbSettleInterval(environment: [:]), 2.0)
        XCTAssertEqual(RuntimeConfig.dbSettleInterval(environment: ["GEMINI_TASK_ACP_DB_SETTLE": "1.25"]), 1.25)
        XCTAssertEqual(RuntimeConfig.dbSettleInterval(environment: ["GEMINI_TASK_ACP_DB_SETTLE": "0"]), 2.0)
        XCTAssertEqual(RuntimeConfig.dbSettleInterval(environment: ["GEMINI_TASK_ACP_DB_SETTLE": "-1"]), 2.0)
        XCTAssertTrue(RuntimeConfig.keychainInteractionAllowed(environment: [:]))
        XCTAssertFalse(RuntimeConfig.keychainInteractionAllowed(environment: ["GEMINI_TASK_ACP_KEYCHAIN_INTERACTION": "0"]))
    }

    func testDecryptorNoNewRowAndFirstTurn() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try fixture.insertUser(pk: 1, chatUUID: "c_first", index: 0)
        let empty = fixture.decryptor.readLatestReply(chatUUID: "c_first", afterIndex: nil, excludingPK: nil)
        XCTAssertEqual(empty, .noNewRow())

        try fixture.insertAssistant(
            pk: 2,
            opt: 1,
            chatUUID: "c_first",
            index: 0,
            text: "first turn body",
            extraVarints: [32: 2]
        )
        let first = fixture.decryptor.readLatestReply(chatUUID: "c_first", afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let snapshot) = first else {
            TestLog.fail("expected decrypted first turn, got \(first)")
            return
        }
        XCTAssertEqual(snapshot.markdown, "first turn body")
        XCTAssertEqual(snapshot.pk, 2)
        XCTAssertEqual(snapshot.messageIndex, 0)
        XCTAssertEqual(snapshot.rowCount, 1)
        XCTAssertFalse(snapshot.diagnosticSummary.contains("first turn body"))
        XCTAssertTrue(snapshot.diagnosticSummary.contains("pk=2"))
    }

    func testDecryptorCacheHitAndOptBump() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try fixture.insertAssistant(pk: 10, opt: 4, chatUUID: "c_cache", index: 1, text: "cached body")
        let first = fixture.decryptor.readLatestReply(chatUUID: "c_cache", afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let snap1) = first else {
            TestLog.fail("expected first decrypt, got \(first)")
            return
        }
        XCTAssertEqual(snap1.markdown, "cached body")
        XCTAssertEqual(fixture.keystore.keyCalls, 1)

        let second = fixture.decryptor.readLatestReply(chatUUID: "c_cache", afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let snap2) = second else {
            TestLog.fail("expected cache hit, got \(second)")
            return
        }
        XCTAssertEqual(snap2.markdown, "cached body")
        XCTAssertEqual(fixture.keystore.keyCalls, 1, "unchanged (pk, opt) must skip decrypt")

        try fixture.updateAssistant(pk: 10, opt: 5, chatUUID: "c_cache", index: 1, text: "cached body grown")
        let third = fixture.decryptor.readLatestReply(chatUUID: "c_cache", afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let snap3) = third else {
            TestLog.fail("expected redecrypt after opt bump, got \(third)")
            return
        }
        XCTAssertEqual(snap3.markdown, "cached body grown")
        XCTAssertEqual(snap3.opt, 5)
        XCTAssertEqual(fixture.keystore.keyCalls, 2)
    }

    func testDecryptorMultiRowJoin() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try fixture.insertAssistant(pk: 20, opt: 1, chatUUID: "c_join", index: 1, text: "step one")
        try fixture.insertAssistant(pk: 21, opt: 1, chatUUID: "c_join", index: 2, text: "")
        let joined = fixture.decryptor.readLatestReply(chatUUID: "c_join", afterIndex: 0, excludingPK: nil)
        guard case .decrypted(let snapshot) = joined else {
            TestLog.fail("expected joined decrypt, got \(joined)")
            return
        }
        XCTAssertEqual(snapshot.markdown, "step one")
        XCTAssertEqual(snapshot.pk, 21)
        XCTAssertEqual(snapshot.rowCount, 2)

        try fixture.insertAssistant(pk: 22, opt: 1, chatUUID: "c_join", index: 3, text: "step two")
        let grown = fixture.decryptor.readLatestReply(chatUUID: "c_join", afterIndex: 0, excludingPK: nil)
        guard case .decrypted(let grownSnap) = grown else {
            TestLog.fail("expected grown join, got \(grown)")
            return
        }
        XCTAssertEqual(grownSnap.markdown, "step one\n\nstep two")
        XCTAssertEqual(grownSnap.pk, 22)
        XCTAssertEqual(grownSnap.rowCount, 3)
    }

    func testDecryptorNormalizesParagraphBreaks() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let raw = "第一段**加粗**。\n第二段继续。\n第三段收束。\n"
        try fixture.insertAssistant(
            pk: 312,
            opt: 1,
            chatUUID: "c_paragraphs",
            index: 1,
            text: raw
        )
        let read = fixture.decryptor.readLatestReply(chatUUID: "c_paragraphs", afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let snapshot) = read else {
            TestLog.fail("expected decrypted paragraph row, got \(read)")
            return
        }
        XCTAssertEqual(snapshot.markdown, "第一段**加粗**。\n\n第二段继续。\n\n第三段收束。\n")
        XCTAssertEqual(snapshot.markdown, MarkdownParagraphNormalizer.normalize(raw))

        try fixture.insertAssistant(
            pk: 313,
            opt: 1,
            chatUUID: "c_paragraphs_join",
            index: 1,
            text: "row one line a\nrow one line b\n"
        )
        try fixture.insertAssistant(
            pk: 314,
            opt: 1,
            chatUUID: "c_paragraphs_join",
            index: 2,
            text: "```\nunclosed fence in row two\n"
        )
        try fixture.insertAssistant(
            pk: 315,
            opt: 1,
            chatUUID: "c_paragraphs_join",
            index: 3,
            text: "row three prose\n"
        )
        let joined = fixture.decryptor.readLatestReply(chatUUID: "c_paragraphs_join", afterIndex: 0, excludingPK: nil)
        guard case .decrypted(let joinedSnap) = joined else {
            TestLog.fail("expected joined paragraph decrypt, got \(joined)")
            return
        }
        XCTAssertEqual(
            joinedSnap.markdown,
            "row one line a\n\nrow one line b\n\n\n```\nunclosed fence in row two\n\n\nrow three prose\n"
        )
        XCTAssertTrue(joinedSnap.markdown.contains("row three prose"))
    }

    func testCheckDecryptMetadataOnly() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try fixture.insertAssistant(
            pk: 30,
            opt: 2,
            chatUUID: "c_check",
            index: 1,
            text: secretPlaintext,
            extraVarints: [32: 2, 41: 0],
            activityBlocks: 2
        )
        let report = fixture.decryptor.checkDecrypt(chatUUID: "c_check", allowInteraction: false)
        XCTAssertTrue(report.ok)
        XCTAssertEqual(report.pk, 30)
        XCTAssertEqual(report.textChars, secretPlaintext.count)
        XCTAssertEqual(report.activityBlockCount, 2)
        let text = report.text()
        XCTAssertFalse(text.contains(secretPlaintext))
        let json = report.jsonObject()
        let encoded = try JSONSerialization.data(withJSONObject: json, options: [])
        let jsonText = String(data: encoded, encoding: .utf8) ?? ""
        XCTAssertFalse(jsonText.contains(secretPlaintext))
        XCTAssertFalse(text.contains(keyBytes.base64EncodedString()))
        XCTAssertEqual(fixture.keystore.probeCalls, 1)
    }

    func testSameTextFollowUpBypassesGate() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try fixture.insertAssistant(pk: 40, opt: 1, chatUUID: "c_ok", index: 1, text: "OK")
        try fixture.insertUser(pk: 41, chatUUID: "c_ok", index: 2)
        try fixture.insertAssistant(pk: 42, opt: 1, chatUUID: "c_ok", index: 3, text: "OK")

        let result = fixture.decryptor.readLatestReply(chatUUID: "c_ok", afterIndex: 1, excludingPK: 40)
        var state = TurnReplyState()
        let observation = DBTurnCoordinator.observation(
            state: &state,
            result: result,
            approval: nil,
            baselineByteSize: 10
        )
        XCTAssertEqual(observation.markdown, "OK")
        XCTAssertFalse(observation.blocksFinish)
        XCTAssertTrue(observation.replyFromDB)
        XCTAssertFalse((observation.dbDiagnostic ?? "").contains("OK"))
    }

    func testTurnExecutorKeepsLateDBTail() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-db-tail-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cwd = root.appendingPathComponent("t3home/scratch/2026-12-19-db-tail")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        withEnvironment([
            "T3CODE_HOME": root.appendingPathComponent("t3home").path,
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
            "GEMINI_TASK_ACP_TURN_TIMEOUT": "5",
        ]) {
            let driver = LateTailDBDriver()
            let transport = RecordingTransport()
            let server = AcpSessionServer(
                driver: driver,
                sessions: SessionStore(directory: root.appendingPathComponent("state"), environment: [:]),
                mock: false,
                transport: transport
            )
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
            server.handle([
                "jsonrpc": "2.0",
                "id": 2,
                "method": "session/new",
                "params": ["cwd": cwd.path, "mcpServers": []],
            ])
            let sessionId = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
            XCTAssertFalse(sessionId.isEmpty)
            server.handle([
                "jsonrpc": "2.0",
                "id": 3,
                "method": "session/prompt",
                "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "hello"]]],
            ])
            let finished = transport.waitForResponse(id: 3, timeout: 5)
            XCTAssertTrue(finished != nil, "turn should finish")
            XCTAssertNil(finished?["error"])
            let emitted = transport.recordedMessageText()
            XCTAssertTrue(emitted.contains("late tail"), "late DB tail was truncated: \(emitted)")
            XCTAssertTrue(emitted.contains("Hello from the database reply with a late tail"))
            let log = (try? String(contentsOfFile: root.appendingPathComponent("last-turn.log").path, encoding: .utf8)) ?? ""
            XCTAssertTrue(log.contains("because=db-complete") || log.contains("because=db-settled"), log)
            XCTAssertTrue(log.contains("src=db"), log)
            XCTAssertFalse(log.contains(secretPlaintext))
        }
    }

    func testCoordinatorFallbackAndLock() {
        var beforeEmit = TurnReplyState()
        let dbHard = DBTurnCoordinator.observation(
            state: &beforeEmit,
            result: .hardFailure("keystore disabled"),
            approval: nil,
            baselineByteSize: 3,
            log: { _ in }
        )
        XCTAssertEqual(dbHard.error, "DB reply read failed: keystore disabled")
        XCTAssertTrue(dbHard.replyFromDB)
        XCTAssertTrue(dbHard.blocksFinish)

        let snapshot = DBReplySnapshot(
            markdown: "db body",
            pk: 7,
            opt: 2,
            messageIndex: 1,
            byteSize: 40,
            rowCount: 1,
            hasTaskArtifacts: false,
            activityBlockCount: 0,
            thoughtField19Count: 0,
            thoughtField21Count: 0,
            topLevelVarints: [:],
            keyVersion: 1,
            cipherBytes: 40,
            plainBytes: 24,
            thoughtText: "thinking",
            completionSignal: .streaming
        )
        var afterEmit = TurnReplyState()
        let emitted = DBTurnCoordinator.observation(
            state: &afterEmit,
            result: .decrypted(snapshot),
            approval: nil,
            baselineByteSize: 40,
            log: { _ in }
        )
        XCTAssertEqual(emitted.markdown, "db body")
        XCTAssertTrue(afterEmit.emittedFromDB)
        XCTAssertEqual(emitted.thoughtText, "thinking")
        XCTAssertTrue(emitted.stopVisible)

        let held = DBTurnCoordinator.observation(
            state: &afterEmit,
            result: .transientError("busy"),
            approval: nil,
            baselineByteSize: 40,
            now: 10,
            log: { _ in }
        )
        XCTAssertEqual(held.markdown, "db body")
        XCTAssertTrue(held.blocksFinish)
        XCTAssertTrue(held.stopVisible)
        XCTAssertTrue(held.replyFromDB)
        XCTAssertNil(held.error)

        let interrupted = DBTurnCoordinator.observation(
            state: &afterEmit,
            result: .hardFailure("decryption failed"),
            approval: nil,
            baselineByteSize: 40,
            log: { _ in }
        )
        XCTAssertEqual(interrupted.error, "DB reply read failed: decryption failed")
        XCTAssertEqual(interrupted.markdown, "db body")
        XCTAssertTrue(interrupted.replyFromDB)
    }

    func testDriverInitDoesNotTouchKeystore() {
        let keystore = CountingKeystore(key: testKey)
        let store = PersistentChatStore(pathProvider: { "/tmp/gemini-task-acp-missing-store-\(UUID().uuidString)" })
        _ = LiveGeminiAXDriver(keystore: keystore, chatStore: store)
        XCTAssertEqual(keystore.keyCalls, 0)
        XCTAssertEqual(keystore.probeCalls, 0)
        XCTAssertEqual(keystore.statusCalls, 0)
    }

    func testInvalidBaselineDoesNotReplayHistory() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try fixture.insertAssistant(pk: 60, opt: 1, chatUUID: "c_bad", index: 1, text: secretPlaintext)
        let driver = LiveGeminiAXDriver(keystore: fixture.keystore, chatStore: fixture.store)
        driver.baselines["c_bad"] = TurnBaseline(
            assistantByteSize: 0,
            dbBaselineValid: false
        )
        let db = driver.dbAwareObservation(chatUUID: "c_bad")
        XCTAssertEqual(db.error, "DB baseline is invalid; cannot safely read conversation history")
        XCTAssertTrue(db.replyFromDB)
        XCTAssertEqual(fixture.keystore.keyCalls, 0)
        XCTAssertFalse(db.markdown.contains(secretPlaintext))
    }

    func testStoreGenerationInvalidatesDecryptCache() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try fixture.insertAssistant(pk: 70, opt: 1, chatUUID: "c_gen", index: 1, text: "first-store")
        _ = fixture.decryptor.readLatestReply(chatUUID: "c_gen", afterIndex: nil, excludingPK: nil)
        XCTAssertEqual(fixture.decryptor.cachedRowCount(), 1)

        let replacementPath = fixture.dir.appendingPathComponent("replacement.store").path
        try createEmptyStore(at: replacementPath)
        try fixture.execOn(path: replacementPath, """
        INSERT INTO ZCHATINFOSTOREDMODEL (ZCHATUUID, ZROBINCONVERSATIONID) VALUES ('c_gen', '');
        """)
        let blob = try fixture.encryptBlob(text: "second-store", chatUUID: "c_gen", pk: 70)
        try fixture.execOn(path: replacementPath, """
        INSERT INTO ZCHATMESSAGESTOREDMODEL
          (Z_PK, Z_OPT, ZCHATUUID, ZISUSERTURN, ZMESSAGEINDEX, ZBYTESIZE, ZMESSAGEUUID, ZHASTASKARTIFACTS, ZENCRYPTEDPROTOBYTES)
        VALUES (70, 1, 'c_gen', 0, 1, \(blob.count), 'm70', 0, \(hexLiteral(blob)));
        """)
        fixture.closeWriteHandles(for: replacementPath)
        XCTAssertEqual(rename(replacementPath, fixture.path), 0)

        let second = fixture.decryptor.readLatestReply(chatUUID: "c_gen", afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let snap) = second else {
            TestLog.fail("expected decrypt after store replace, got \(second)")
            return
        }
        XCTAssertEqual(snap.markdown, "second-store")
        XCTAssertEqual(fixture.keystore.keyCalls, 2)
    }

    func testUUIDMismatchHardFailure() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try fixture.insertAssistant(
            pk: 80,
            opt: 1,
            chatUUID: "c_uuid",
            index: 1,
            text: "ok",
            messageUUID: "row-uuid",
            protoMessageUUID: "m80"
        )
        let result = fixture.decryptor.readLatestReply(chatUUID: "c_uuid", afterIndex: nil, excludingPK: nil)
        guard case .hardFailure(let reason) = result else {
            TestLog.fail("expected UUID mismatch failure, got \(result)")
            return
        }
        XCTAssertEqual(reason, "decrypted message UUID mismatch")
    }

    func testTransientEscalationAfterGrace() {
        var state = TurnReplyState()
        let out = DBTurnCoordinator.observation(
            state: &state,
            result: .transientError("database is locked"),
            approval: nil,
            baselineByteSize: 7,
            now: 100,
            transientGrace: 5,
            log: { _ in }
        )
        XCTAssertNil(out.error, "within grace")
        XCTAssertEqual(out.byteSize, 7)

        let timedOut = DBTurnCoordinator.observation(
            state: &state,
            result: .transientError("database is locked"),
            approval: nil,
            baselineByteSize: 7,
            now: 106,
            transientGrace: 5,
            log: { _ in }
        )
        XCTAssertEqual(timedOut.error, "DB reply temporarily unavailable: database is locked")
    }

    func testNoNewRowPendingLifecycle() {
        var state = TurnReplyState()
        let pending = DBTurnCoordinator.observation(
            state: &state,
            result: .noNewRow(),
            approval: nil,
            baselineByteSize: 4,
            log: { _ in }
        )
        XCTAssertEqual(pending.markdown, "")
        XCTAssertEqual(pending.thoughtText, "")
        XCTAssertTrue(pending.stopVisible)
        XCTAssertTrue(pending.blocksFinish)
        XCTAssertTrue(pending.replyFromDB)
        XCTAssertEqual(pending.dbCompletion, .streaming)
        XCTAssertEqual(pending.dbDiagnostic, "no-user-row")
        XCTAssertEqual(TurnTrace.observationSource(pending), "db-pending")
        XCTAssertEqual(pending.remyStatusLines, [])
        XCTAssertEqual(pending.goalStatus, .unspecified)
        XCTAssertFalse(pending.hasElicitationsBlock)
        XCTAssertFalse(pending.browserWaitingForUser)
        XCTAssertFalse(pending.remyTaskComplete)

        let streamingSnap = DBReplySnapshot(
            markdown: "partial reply",
            pk: 8,
            opt: 1,
            messageIndex: 2,
            byteSize: 20,
            rowCount: 1,
            hasTaskArtifacts: false,
            activityBlockCount: 0,
            thoughtField19Count: 0,
            thoughtField21Count: 0,
            topLevelVarints: [:],
            keyVersion: 1,
            cipherBytes: 20,
            plainBytes: 12,
            completionSignal: .streaming
        )
        let streaming = DBTurnCoordinator.observation(
            state: &state,
            result: .decrypted(streamingSnap),
            log: { _ in }
        )
        XCTAssertEqual(streaming.markdown, "partial reply")
        XCTAssertTrue(streaming.stopVisible)
        XCTAssertEqual(streaming.dbCompletion, .streaming)

        let completeSnap = DBReplySnapshot(
            markdown: "partial reply done",
            pk: 8,
            opt: 2,
            messageIndex: 2,
            byteSize: 24,
            rowCount: 1,
            hasTaskArtifacts: false,
            activityBlockCount: 0,
            thoughtField19Count: 0,
            thoughtField21Count: 0,
            topLevelVarints: [:],
            keyVersion: 1,
            cipherBytes: 24,
            plainBytes: 16,
            completionSignal: .complete
        )
        let complete = DBTurnCoordinator.observation(
            state: &state,
            result: .decrypted(completeSnap),
            log: { _ in }
        )
        XCTAssertEqual(complete.markdown, "partial reply done")
        XCTAssertFalse(complete.stopVisible)
        XCTAssertEqual(complete.dbCompletion, .complete)
        XCTAssertFalse(complete.blocksFinish)
    }

    func testPureImageCoordinatorObservation() {
        var state = TurnReplyState()
        let image = DecodedGeneratedImage(
            dedupKey: "url:pure-coord",
            url: "https://img.example/pure.png",
            blockSource: "f19.f21"
        )
        var snap = DBReplySnapshot(
            markdown: "",
            pk: 42,
            opt: 1,
            messageIndex: 1,
            byteSize: 0,
            rowCount: 1,
            hasTaskArtifacts: false,
            activityBlockCount: 0,
            thoughtField19Count: 0,
            thoughtField21Count: 0,
            topLevelVarints: [:],
            keyVersion: 1,
            cipherBytes: 10,
            plainBytes: 0,
            completionSignal: .complete
        )
        snap.generatedImages = [image]
        let obs = DBTurnCoordinator.observation(state: &state, result: .decrypted(snap), log: { _ in })
        XCTAssertTrue(state.emittedFromDB)
        XCTAssertEqual(obs.generatedImages.count, 1)
        XCTAssertEqual(obs.markdown, "")
        XCTAssertFalse(obs.stopVisible)
        XCTAssertEqual(obs.dbCompletion, .complete)
    }

    func testFollowUpPendingDoesNotLeakPriorTurnThoughts() {
        let priorThoughts = [
            "Drafting your requested keyword response",
            "Storing your specific keyword for future retrieval",
            "Stored the requested keyword securely.",
        ]
        let priorLast = priorThoughts[priorThoughts.count - 1]
        let nextThoughts = [
            "Retrieving your requested keyword from previous communication",
            "Identified and returned the requested keyword.",
        ]

        var state = TurnReplyState()
        let pending = DBTurnCoordinator.observation(
            state: &state,
            result: .noNewRow(),
            approval: nil,
            baselineByteSize: 41,
            log: { _ in }
        )
        XCTAssertEqual(pending.thoughtText, "", "db-pending must not publish leftover AX thoughts")
        XCTAssertEqual(pending.dbDiagnostic, "no-user-row")
        XCTAssertEqual(TurnTrace.observationSource(pending), "db-pending")
        XCTAssertNil(pending.latestRowPK)

        let snapshot = DBReplySnapshot(
            markdown: "",
            pk: 281,
            opt: 1,
            messageIndex: 4,
            byteSize: 40,
            rowCount: 1,
            hasTaskArtifacts: false,
            activityBlockCount: 1,
            thoughtField19Count: 0,
            thoughtField21Count: 0,
            topLevelVarints: [:],
            keyVersion: 1,
            cipherBytes: 40,
            plainBytes: 24,
            thoughtText: nextThoughts[0]
        )
        let live = DBTurnCoordinator.observation(
            state: &state,
            result: .decrypted(snapshot),
            approval: nil,
            baselineByteSize: 41,
            log: { _ in }
        )
        XCTAssertEqual(live.thoughtText, nextThoughts[0])
        XCTAssertEqual(live.latestRowPK, 281)

        var stream = ThoughtStream(idPrefix: "thought-t2")
        _ = stream.pushChunks(pending.thoughtText)
        _ = stream.pushChunks(live.thoughtText)
        _ = stream.pushChunks(nextThoughts.joined(separator: "\n"))
        for prior in priorThoughts {
            XCTAssertFalse(stream.history.contains(prior), "turn3b emitted prior-turn thought: \(prior)")
        }
        XCTAssertTrue(stream.history.contains(nextThoughts[0]))
        XCTAssertTrue(stream.history.contains(nextThoughts[1]))
        XCTAssertFalse(stream.history.hasPrefix(priorLast))
    }

    func testLateTailWithTwoSecondSettle() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-db-tail2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cwd = root.appendingPathComponent("home/scratch/late-tail-2s")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        withEnvironment([
            "T3CODE_HOME": root.appendingPathComponent("home").path,
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
            "GEMINI_TASK_ACP_TURN_TIMEOUT": "8",
            "GEMINI_TASK_ACP_DB_SETTLE": "2",
        ]) {
            let driver = SlowLateTailDBDriver()
            let transport = RecordingTransport()
            let server = AcpSessionServer(
                driver: driver,
                sessions: SessionStore(directory: root.appendingPathComponent("state"), environment: [:]),
                mock: false,
                transport: transport
            )
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
            server.handle([
                "jsonrpc": "2.0",
                "id": 2,
                "method": "session/new",
                "params": ["cwd": cwd.path, "mcpServers": []],
            ])
            let sessionId = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
            server.handle([
                "jsonrpc": "2.0",
                "id": 3,
                "method": "session/prompt",
                "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "hello"]]],
            ])
            let finished = transport.waitForResponse(id: 3, timeout: 8)
            XCTAssertTrue(finished != nil)
            let emitted = transport.recordedMessageText()
            XCTAssertTrue(emitted.contains("late tail"), emitted)
        }
    }

    func testCheckDecryptGlobalLatestAcceptsProtoChatUUID() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try fixture.insertAssistant(pk: 91, opt: 1, chatUUID: "chat-1", index: 1, text: "global latest")
        let report = fixture.decryptor.checkDecrypt(chatUUID: nil, allowInteraction: false)
        XCTAssertTrue(report.ok)
        XCTAssertNil(report.error)
    }

    func testSnapshotInvalidatesDecryptCache() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try fixture.insertAssistant(pk: 71, opt: 1, chatUUID: "c_snap", index: 1, text: "first-snapshot")
        let first = fixture.decryptor.readLatestAssistantSnapshot(chatUUID: "c_snap")
        guard case .decrypted(let snap1) = first else {
            TestLog.fail("expected first snapshot decrypt, got \(first)")
            return
        }
        XCTAssertEqual(snap1.markdown, "first-snapshot")
        XCTAssertEqual(fixture.keystore.keyCalls, 1)

        let replacementPath = fixture.dir.appendingPathComponent("replacement-snap.store").path
        try createEmptyStore(at: replacementPath)
        try fixture.execOn(path: replacementPath, """
        INSERT INTO ZCHATINFOSTOREDMODEL (ZCHATUUID, ZROBINCONVERSATIONID) VALUES ('c_snap', '');
        """)
        let blob = try fixture.encryptBlob(text: "second-snapshot", chatUUID: "c_snap", pk: 71)
        try fixture.execOn(path: replacementPath, """
        INSERT INTO ZCHATMESSAGESTOREDMODEL
          (Z_PK, Z_OPT, ZCHATUUID, ZISUSERTURN, ZMESSAGEINDEX, ZBYTESIZE, ZMESSAGEUUID, ZHASTASKARTIFACTS, ZENCRYPTEDPROTOBYTES)
        VALUES (71, 2, 'c_snap', 0, 1, \(blob.count), 'm71', 0, \(hexLiteral(blob)));
        """)
        fixture.closeWriteHandles(for: replacementPath)
        XCTAssertEqual(rename(replacementPath, fixture.path), 0)

        let second = fixture.decryptor.readLatestAssistantSnapshot(chatUUID: "c_snap")
        guard case .decrypted(let snap2) = second else {
            TestLog.fail("expected decrypt after store replace via snapshot, got \(second)")
            return
        }
        XCTAssertEqual(snap2.markdown, "second-snapshot")
        XCTAssertEqual(fixture.keystore.keyCalls, 2)
    }

    func testDoctorCLIExitCodes() throws {
        let healthy = EnvironmentReport(
            accessibilityTrusted: true,
            geminiInstalled: true,
            geminiRunning: true,
            mainWindow: true,
            geminiSignedIn: true,
            storePath: "/tmp/hermetic-doctor.store",
            storeReadable: true,
            keychain: KeychainReadinessReport(state: "authorized")
        )
        var stdout = Data()
        let writeStdout: (Data) -> Void = { stdout.append($0) }

        XCTAssertEqual(
            DoctorCommand.run(
                [],
                healthProvider: { healthy },
                writeStdout: writeStdout
            ),
            0
        )
        let plainText = String(data: stdout, encoding: .utf8) ?? ""
        XCTAssertTrue(plainText.contains("doctor (read-only)"))
        XCTAssertFalse(plainText.contains("\u{1B}"))

        stdout = Data()
        XCTAssertEqual(
            DoctorCommand.run(
                [],
                healthProvider: { healthy },
                colorEnabled: true,
                writeStdout: writeStdout
            ),
            0
        )
        let coloredText = String(data: stdout, encoding: .utf8) ?? ""
        XCTAssertTrue(coloredText.contains("\u{1B}[32m"))

        stdout = Data()
        XCTAssertEqual(
            DoctorCommand.run(
                ["--json"],
                healthProvider: { healthy },
                colorEnabled: true,
                writeStdout: writeStdout
            ),
            0
        )
        let coloredJSONText = String(data: stdout, encoding: .utf8) ?? ""
        XCTAssertFalse(coloredJSONText.contains("\u{1B}"))
        let coloredJSON = try JSONSerialization.jsonObject(with: stdout) as? [String: Any]
        XCTAssertEqual(coloredJSON?["ok"] as? Bool, true)

        XCTAssertEqual(
            DoctorCommand.run(
                ["--bad-flag"],
                healthProvider: { healthy },
                writeStdout: { _ in }
            ),
            2
        )

        XCTAssertEqual(
            DoctorCommand.run(
                ["--check-decrypt"],
                healthProvider: { healthy },
                writeStdout: { _ in }
            ),
            2
        )

        XCTAssertEqual(
            DoctorCommand.run(
                ["--bundle", "/tmp/out.zip"],
                healthProvider: { healthy },
                writeStdout: { _ in }
            ),
            2
        )
    }

    func testProbeDBCLIExitCodes() {
        XCTAssertEqual(ProbeDBCommand.run(["--bogus"]), 2)
        XCTAssertEqual(ProbeDBCommand.run(["--help"]), 0)
        XCTAssertEqual(ProbeDBCommand.run(["-h"]), 0)
    }

    func testCLIArgumentValidationOrdering() {
        XCTAssertTrue(GeminiTaskACPCLI.isAcpEntryArguments(["--mock", "--acp"]))
        XCTAssertTrue(GeminiTaskACPCLI.isAcpEntryArguments(["--acp"]))
        XCTAssertFalse(GeminiTaskACPCLI.isAcpEntryArguments(["--mock", "doctor"]))

        switch ProbeDBCommand.parseArguments(["--pk", "--json"]) {
        case .success:
            TestLog.fail("--pk --json must be rejected")
        case .failure(let error):
            XCTAssertEqual(error.description, L10n.probeDBErrorPKValue(locale: .en))
        }

        switch ProbeDBCommand.parseArguments(["--chat", "--json"]) {
        case .success:
            TestLog.fail("--chat --json must be rejected")
        case .failure(let error):
            XCTAssertEqual(error.description, L10n.probeDBErrorChatID(locale: .en))
        }

        XCTAssertEqual(GCChatsCommand.run(["--bogus"]), 2)
    }

    func testProbeDBFlagParsing() {
        switch ProbeDBCommand.parseArguments(["--no-interaction", "--interval-ms", "100"]) {
        case .success(let options):
            XCTAssertFalse(options.allowKeychainInteraction)
            XCTAssertEqual(options.intervalMs, 100)
            XCTAssertFalse(options.json)
        case .failure(let error):
            TestLog.fail("parse failed: \(error)")
        }

        switch ProbeDBCommand.parseArguments(["--with-ax"]) {
        case .success:
            TestLog.fail("--with-ax must be rejected")
        case .failure:
            break
        }

        switch ProbeDBCommand.parseArguments([]) {
        case .success(let options):
            XCTAssertTrue(options.allowKeychainInteraction)
        case .failure(let error):
            TestLog.fail("parse failed: \(error)")
        }
    }

    func testBackfilledErrorBeforeUserRowIsIgnoredUntilRealTurnArrives() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let chat = "c_backfill_race"
        let turnStart: TimeInterval = 1_797_756_856 // 16:54:16

        // Turn 3 prior to submit: user pk=466 idx=5, assistant pk=468 idx=6.
        try fixture.insertUser(
            pk: 466,
            chatUUID: chat,
            index: 5,
            messageUUID: "r_turn3",
            text: "prior prompt",
            timestamp: 1_797_753_318
        )
        try fixture.insertAssistant(
            pk: 468,
            opt: 14,
            chatUUID: chat,
            index: 6,
            text: "",
            messageUUID: "rc_turn3",
            completenessState: .complete,
            timestamp: 1_797_753_318,
            turnPairUserUUID: "r_turn3"
        )

        // Step A: History sync backfills an old cancelled-turn error row (pk=469 idx=8)
        // BEFORE Turn 4's user row is persisted. Must stay pending (.noNewRow()).
        try fixture.insertAssistant(
            pk: 469,
            opt: 1,
            chatUUID: chat,
            index: 8,
            text: "Gemini can't respond right now. Try again later.\n",
            messageUUID: "rc_backfill_err",
            completenessState: .complete,
            timestamp: 1_797_753_438, // 57 minutes before turnStart
            turnPairUserUUID: "r_orphan_req"
        )
        let r1 = fixture.decryptor.readLatestReply(
            chatUUID: chat,
            afterIndex: 6,
            excludingPK: 468,
            afterUserIndex: 5,
            excludingUserPK: 466,
            requireNewUserRow: true,
            turnStartedAt: turnStart
        )
        XCTAssertEqual(r1, .noNewRow())

        // Step B: Turn 4's user row arrives at idx=12 while pk=469 (idx=8) is still present.
        // Assistant floor is now idx > 12, so pk=469 is still rejected.
        try fixture.insertUser(
            pk: 470,
            chatUUID: chat,
            index: 12,
            messageUUID: "r_turn4",
            text: "再来一张吧，小猫玩耍图，换个场景",
            timestamp: 1_797_756_859
        )
        let r2 = fixture.decryptor.readLatestReply(
            chatUUID: chat,
            afterIndex: 6,
            excludingPK: 468,
            afterUserIndex: 5,
            excludingUserPK: 466,
            requireNewUserRow: true,
            turnStartedAt: turnStart
        )
        XCTAssertEqual(r2, .noNewRow(userRowConfirmed: true))

        // Step C: Turn 4's real assistant reply arrives at idx=13 paired with r_turn4.
        try fixture.insertAssistant(
            pk: 472,
            opt: 20,
            chatUUID: chat,
            index: 13,
            text: "换了个阳光洒满木地板的窗边纸箱场景。\n",
            messageUUID: "rc_turn4",
            completenessState: .complete,
            timestamp: 1_797_756_859,
            turnPairUserUUID: "r_turn4"
        )
        let r3 = fixture.decryptor.readLatestReply(
            chatUUID: chat,
            afterIndex: 6,
            excludingPK: 468,
            afterUserIndex: 5,
            excludingUserPK: 466,
            requireNewUserRow: true,
            turnStartedAt: turnStart
        )
        switch r3 {
        case .decrypted(let snap):
            XCTAssertEqual(snap.pk, 472)
            XCTAssertEqual(snap.rowCount, 1)
            XCTAssertEqual(snap.turnPairUserUUID, "r_turn4")
            XCTAssertTrue(snap.markdown.contains("阳光洒满木地板"), snap.markdown)
        default:
            TestLog.fail("expected real Turn 4 reply, got \(r3)")
        }

        // Step D: Post-turn server sync re-inserts the old error row as pk=473 at idx=11 (< 12).
        // Must NOT pollute Turn 4's snapshot.
        try fixture.insertAssistant(
            pk: 473,
            opt: 2,
            chatUUID: chat,
            index: 11,
            text: "Gemini can't respond right now. Try again later.\n",
            messageUUID: "rc_backfill_err2",
            completenessState: .complete,
            timestamp: 1_797_753_438,
            turnPairUserUUID: "r_orphan_req"
        )
        let r4 = fixture.decryptor.readLatestReply(
            chatUUID: chat,
            afterIndex: 6,
            excludingPK: 468,
            afterUserIndex: 5,
            excludingUserPK: 466,
            requireNewUserRow: true,
            turnStartedAt: turnStart
        )
        switch r4 {
        case .decrypted(let snap):
            XCTAssertEqual(snap.pk, 472)
            XCTAssertEqual(snap.rowCount, 1)
            XCTAssertFalse(snap.markdown.contains("can't respond"), snap.markdown)
        default:
            TestLog.fail("expected Turn 4 reply unaffected by idx=11 backfill, got \(r4)")
        }
    }

    func testStopCannotFallBackToHistoricalUser() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let chat = "c_delayed"
        let start: UInt64 = 1_797_757_000
        for (pk, index, offset) in [(8, 1, 30), (10, 3, 10), (20, 5, 3600)] {
            try fixture.insertUser(pk: Int64(pk), chatUUID: chat, index: index,
                messageUUID: "r_\(pk)", text: "user", timestamp: start - UInt64(offset))
            try fixture.insertAssistant(pk: Int64(pk + 1), opt: 1, chatUUID: chat, index: index + 1,
                text: "late reply", messageUUID: "rc_\(pk)", completenessState: .complete,
                timestamp: start - 20, turnPairUserUUID: pk == 20 ? "r_8" : "r_\(pk)")
        }
        let baseline = StopTurnBaseline(userPK: 10, assistantPK: 11, turnStartedAt: Double(start))
        XCTAssertEqual(StopConversationCoordinator.turnState(chatUUID: chat, chatStore: fixture.store,
            decryptor: fixture.decryptor, baseline: baseline), .unknown)
        XCTAssertFalse(StopConversationCoordinator.shouldSkipAXStop(chatUUID: chat, chatStore: fixture.store,
            decryptor: fixture.decryptor, baseline: baseline))
        let db = try fixture.store.binding(chat).database
        var row = SessionRecord(sessionId: "s", chatUUID: chat, cwd: "/tmp", model: "Neon", title: "",
                                createdAt: 1, updatedAt: 1, turnCount: 1)
        row.unsettledTurn = UnsettledTurnMarker(chatUUID: chat, storeDevice: db.device, storeInode: db.inode,
            userPK: 10, assistantPK: 11, registeredAt: Double(start + 5), kind: .stopUnconfirmed,
            baselineValid: true, turnStartedAt: Double(start))
        XCTAssertEqual(SessionStore(directory: fixture.dir, environment: [:]).upsert(row), .written)
        let store = SessionStore(directory: fixture.dir, environment: [:])
        let driver = LiveGeminiAXDriver(keystore: fixture.keystore, chatStore: fixture.store, sessions: store)
        guard let fresh = try store.getFresh("s") else { XCTFail("missing row"); return }
        TurnIsolationCoordinator.tryClearUnsettledIfTerminal(driver: driver, sessions: store,
            sessionId: "s", record: fresh, fallback: nil, clearFallback: { _ in XCTFail("wrong user") })
        XCTAssertEqual(store.get("s")?.unsettledTurn, row.unsettledTurn)
    }

    func testStopTurnStateRejectsWrongPairTerminal() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let chat = "c_stop_pair"
        let turnStart: UInt64 = 1_797_757_000
        try fixture.insertUser(
            pk: 10,
            chatUUID: chat,
            index: 1,
            messageUUID: "r_base",
            text: "base",
            timestamp: turnStart - 100
        )
        try fixture.insertAssistant(
            pk: 11,
            opt: 1,
            chatUUID: chat,
            index: 2,
            text: "base reply",
            messageUUID: "rc_base",
            completenessState: .complete,
            timestamp: turnStart - 100,
            turnPairUserUUID: "r_base"
        )
        try fixture.insertUser(
            pk: 20,
            chatUUID: chat,
            index: 3,
            messageUUID: "r_fresh",
            text: "new prompt",
            timestamp: turnStart + 1
        )
        try fixture.insertAssistant(
            pk: 21,
            opt: 1,
            chatUUID: chat,
            index: 4,
            text: "wrong pair",
            messageUUID: "rc_wrong_pair",
            completenessState: .complete,
            timestamp: turnStart + 2,
            turnPairUserUUID: "r_some_other_turn"
        )
        let baseline = StopTurnBaseline(
            userPK: 10,
            assistantPK: 11,
            turnStartedAt: TimeInterval(turnStart)
        )
        XCTAssertEqual(
            StopConversationCoordinator.turnState(
                chatUUID: chat,
                chatStore: fixture.store,
                decryptor: fixture.decryptor,
                baseline: baseline
            ),
            .unknown
        )
        XCTAssertFalse(StopConversationCoordinator.shouldSkipAXStop(
            chatUUID: chat,
            chatStore: fixture.store,
            decryptor: fixture.decryptor,
            baseline: baseline
        ))
        try fixture.insertAssistant(pk: 22, opt: 1, chatUUID: chat, index: 5,
            text: "late history", messageUUID: "rc_old", completenessState: .complete,
            timestamp: turnStart - 3600)
        XCTAssertEqual(StopConversationCoordinator.turnState(chatUUID: chat, chatStore: fixture.store,
            decryptor: fixture.decryptor, baseline: baseline), .unknown)
        try fixture.insertAssistant(pk: 23, opt: 1, chatUUID: chat, index: 6,
            text: "confirmed", messageUUID: "rc_right", completenessState: .complete,
            timestamp: turnStart + 3, turnPairUserUUID: "r_fresh")
        XCTAssertEqual(StopConversationCoordinator.turnState(chatUUID: chat, chatStore: fixture.store,
            decryptor: fixture.decryptor, baseline: baseline), .terminal)
    }

    func testPinnedStoreIdentityMismatchOnRead() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try fixture.insertAssistant(
            pk: 91,
            opt: 1,
            chatUUID: "c_pin",
            index: 1,
            text: "first-store"
        )
        let (_, first) = try fixture.store.verifiedSnapshot { _ in () }
        let pin = TurnStoreReadPin(
            generation: first.generation,
            device: first.device,
            inode: first.inode
        )
        let replacementPath = fixture.dir.appendingPathComponent("replacement-pin.store").path
        try createEmptyStore(at: replacementPath)
        try fixture.execOn(path: replacementPath, """
        INSERT INTO ZCHATINFOSTOREDMODEL (ZCHATUUID, ZROBINCONVERSATIONID) VALUES ('c_pin', '');
        """)
        let blob = try fixture.encryptBlob(text: "swapped-store", chatUUID: "c_pin", pk: 91)
        try fixture.execOn(path: replacementPath, """
        INSERT INTO ZCHATMESSAGESTOREDMODEL
          (Z_PK, Z_OPT, ZCHATUUID, ZISUSERTURN, ZMESSAGEINDEX, ZBYTESIZE, ZMESSAGEUUID, ZHASTASKARTIFACTS, ZENCRYPTEDPROTOBYTES)
        VALUES (91, 1, 'c_pin', 0, 1, \(blob.count), 'm91', 0, \(hexLiteral(blob)));
        """)
        fixture.closeWriteHandles(for: replacementPath)
        XCTAssertEqual(rename(replacementPath, fixture.path), 0)
        let result = fixture.decryptor.readLatestReply(
            chatUUID: "c_pin",
            afterIndex: nil,
            excludingPK: nil,
            expectedStorePath: first.path,
            expectedStorePin: pin
        )
        guard case .hardFailure(let reason) = result else {
            TestLog.fail("expected identity mismatch, got \(result)")
            return
        }
        XCTAssertEqual(reason, TurnDBDiagnostics.storeIdentityMismatch)
    }

    func testMismatchedPairUUIDAndStaleTimestampRejected() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let chat = "c_pair_guard"
        let turnStart: TimeInterval = 1_797_757_000

        // Verify f26 proto decode directly.
        let encoded = ChatMessageProto.encodeForTesting(
            messageUUID: "rc_pair_check",
            text: "ok",
            chatUUID: chat,
            timestamp: 1_797_757_002,
            turnPairUserUUID: "r_pair_user",
            turnPairAssistantUUID: "rc_pair_check"
        )
        let decoded = try ChatMessageProto.decode(encoded)
        XCTAssertEqual(decoded.turnPairUserUUID, "r_pair_user")
        XCTAssertEqual(decoded.turnPairAssistantUUID, "rc_pair_check")
        XCTAssertEqual(decoded.timestamp, 1_797_757_002)

        // Historical backfilled user + assistant pair (both 1 hour old) must be ignored.
        try fixture.insertUser(
            pk: 10,
            chatUUID: chat,
            index: 1,
            messageUUID: "r_old_web",
            text: "old web message",
            timestamp: 1_797_753_400
        )
        try fixture.insertAssistant(
            pk: 11,
            opt: 1,
            chatUUID: chat,
            index: 2,
            text: "old web reply",
            messageUUID: "rc_old_web",
            completenessState: .complete,
            timestamp: 1_797_753_400,
            turnPairUserUUID: "r_old_web"
        )
        let staleBoth = fixture.decryptor.readLatestReply(
            chatUUID: chat,
            afterIndex: nil,
            excludingPK: nil,
            afterUserIndex: nil,
            excludingUserPK: nil,
            requireNewUserRow: true,
            turnStartedAt: turnStart
        )
        XCTAssertEqual(staleBoth, .noNewRow())

        // Fresh user row arrives at idx=3, followed by two bad assistant rows at idx=4 & idx=5:
        // - idx=4 has mismatched f26.f1
        // - idx=5 has empty f26.f1 but stale f13 timestamp
        try fixture.insertUser(
            pk: 20,
            chatUUID: chat,
            index: 3,
            messageUUID: "r_fresh",
            text: "new prompt",
            timestamp: 1_797_757_001
        )
        try fixture.insertAssistant(
            pk: 21,
            opt: 1,
            chatUUID: chat,
            index: 4,
            text: "wrong pair",
            messageUUID: "rc_wrong_pair",
            completenessState: .complete,
            timestamp: 1_797_757_002,
            turnPairUserUUID: "r_some_other_turn"
        )
        try fixture.insertAssistant(
            pk: 22,
            opt: 1,
            chatUUID: chat,
            index: 5,
            text: "stale timestamp",
            messageUUID: "rc_stale_ts",
            completenessState: .complete,
            timestamp: 1_797_753_000,
            turnPairUserUUID: nil
        )
        let filtered = fixture.decryptor.readLatestReply(
            chatUUID: chat,
            afterIndex: nil,
            excludingPK: nil,
            afterUserIndex: nil,
            excludingUserPK: nil,
            requireNewUserRow: true,
            turnStartedAt: turnStart
        )
        XCTAssertEqual(filtered, .noNewRow(userRowConfirmed: true))

        // Now a valid streaming placeholder (empty f26.f1, no f13 yet) arrives at idx=6 → accepted!
        try fixture.insertAssistant(
            pk: 23,
            opt: 1,
            chatUUID: chat,
            index: 6,
            text: "fresh streaming reply",
            messageUUID: "rc_fresh",
            completenessState: .partial,
            timestamp: nil,
            turnPairUserUUID: nil
        )
        let ok = fixture.decryptor.readLatestReply(
            chatUUID: chat,
            afterIndex: nil,
            excludingPK: nil,
            afterUserIndex: nil,
            excludingUserPK: nil,
            requireNewUserRow: true,
            turnStartedAt: turnStart
        )
        switch ok {
        case .decrypted(let snap):
            XCTAssertEqual(snap.pk, 23)
            XCTAssertEqual(snap.rowCount, 1)
            XCTAssertEqual(snap.markdown, "fresh streaming reply")
        default:
            TestLog.fail("expected fresh streaming reply, got \(ok)")
        }
    }

    func testTurnExecutorFinishesLongRemyF31Completion() throws {
        let proto = encodeLongRemyCompletionProtoForTurn(blockCount: 1262, toolCallCount: 200)
        let decoded = try ChatMessageProto.decode(proto)
        XCTAssertEqual(decoded.activityBlockCount, 1262)
        XCTAssertEqual(decoded.latestGoalStatus, .done)
        XCTAssertTrue(decoded.remyTaskComplete)
        XCTAssertEqual(decoded.completionSignal, .complete)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-f31-hang-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cwd = root.appendingPathComponent("t3home/scratch/2026-12-21-f31-hang")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        withEnvironment([
            "T3CODE_HOME": root.appendingPathComponent("t3home").path,
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
            "GEMINI_TASK_ACP_TURN_TIMEOUT": "20",
            "GEMINI_TASK_ACP_DB_COMPLETE_SETTLE": "0.15",
        ]) {
            let driver = LongRemyCompletionDriver(decoded: decoded)
            let transport = RecordingTransport()
            let server = AcpSessionServer(
                driver: driver,
                sessions: SessionStore(directory: root.appendingPathComponent("state"), environment: [:]),
                mock: false,
                transport: transport
            )
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
            server.handle([
                "jsonrpc": "2.0",
                "id": 2,
                "method": "session/new",
                "params": ["cwd": cwd.path, "mcpServers": []],
            ])
            let sessionId = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
            XCTAssertFalse(sessionId.isEmpty)
            server.handle([
                "jsonrpc": "2.0",
                "id": 3,
                "method": "session/prompt",
                "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "hello"]]],
            ])
            let finished = transport.waitForResponse(id: 3, timeout: 20)
            XCTAssertTrue(finished != nil, "TurnExecutor hung on 1262 f31 completion snapshot")
            XCTAssertNil(finished?["error"])
            let result = finished?["result"] as? [String: Any]
            XCTAssertEqual(result?["stopReason"] as? String, "end_turn")
            let log = (try? String(contentsOfFile: root.appendingPathComponent("last-turn.log").path, encoding: .utf8)) ?? ""
            XCTAssertTrue(log.contains("stopReason=end_turn"), log)
            XCTAssertTrue(log.contains("goal=done") || log.contains("because=db-complete") || log.contains("because=db-settled"), log)
        }
    }

    private final class WritableSQLite {
        private var connections: [String: OpaquePointer] = [:]

        func exec(path: String, sql: String) throws {
            let db = try connection(for: path)
            let code = sqlite3_exec(db, sql, nil, nil, nil)
            guard code == SQLITE_OK else {
                throw NSError(
                    domain: "DBReplySourceTests",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))]
                )
            }
        }

        func closeAll() {
            for path in connections.keys {
                closeConnection(path: path)
            }
        }

        func closeConnection(path: String) {
            guard let db = connections.removeValue(forKey: path) else { return }
            sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
            sqlite3_close(db)
        }

        private func connection(for path: String) throws -> OpaquePointer {
            if let existing = connections[path] {
                return existing
            }
            var db: OpaquePointer?
            let openCode = sqlite3_open(path, &db)
            guard openCode == SQLITE_OK, let db else {
                if let db { sqlite3_close(db) }
                throw NSError(domain: "DBReplySourceTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "sqlite3_open failed"])
            }
            connections[path] = db
            return db
        }
    }

    private struct Fixture {
        var dir: URL
        var path: String
        var store: PersistentChatStore
        var keystore: CountingKeystore
        var decryptor: ChatMessageDecryptor
        var key: SymmetricKey
        let writer: WritableSQLite

        func cleanup() {
            writer.closeAll()
            try? FileManager.default.removeItem(at: dir)
        }

        func closeWriteHandles(for replacementPath: String) {
            writer.closeConnection(path: path)
            writer.closeConnection(path: replacementPath)
        }

        func deleteRow(pk: Int64) throws {
            try exec("DELETE FROM ZCHATMESSAGESTOREDMODEL WHERE Z_PK = \(pk);")
        }

        func insertUser(
            pk: Int64,
            chatUUID: String,
            index: Int,
            messageUUID: String? = nil,
            text: String? = nil,
            timestamp: UInt64? = nil
        ) throws {
            let rowUUID = messageUUID ?? "u\(pk)"
            if let text {
                let blob = try encrypt(
                    text: text,
                    chatUUID: chatUUID,
                    extraVarints: [:],
                    activityBlocks: 0,
                    nonceSeed: pk,
                    messageUUID: rowUUID,
                    sender: 1,
                    timestamp: timestamp,
                    turnPairUserUUID: rowUUID
                )
                try exec("""
                INSERT INTO ZCHATMESSAGESTOREDMODEL
                  (Z_PK, Z_OPT, ZCHATUUID, ZISUSERTURN, ZMESSAGEINDEX, ZBYTESIZE, ZMESSAGEUUID, ZHASTASKARTIFACTS, ZENCRYPTEDPROTOBYTES)
                VALUES (\(pk), 1, '\(chatUUID)', 1, \(index), \(blob.count), '\(rowUUID)', 0, \(hexLiteral(blob)));
                """)
            } else {
                try exec("""
                INSERT INTO ZCHATMESSAGESTOREDMODEL
                  (Z_PK, Z_OPT, ZCHATUUID, ZISUSERTURN, ZMESSAGEINDEX, ZBYTESIZE, ZMESSAGEUUID, ZHASTASKARTIFACTS, ZENCRYPTEDPROTOBYTES)
                VALUES (\(pk), 1, '\(chatUUID)', 1, \(index), 0, '\(rowUUID)', 0, NULL);
                """)
            }
        }

        func insertAssistant(
            pk: Int64,
            opt: Int,
            chatUUID: String,
            index: Int,
            text: String,
            extraVarints: [UInt64: UInt64] = [:],
            activityBlocks: Int = 0,
            messageUUID: String? = nil,
            protoMessageUUID: String? = nil,
            completenessState: ChatMessageCompletenessState? = nil,
            segmentType: ChatMessageSegmentType? = nil,
            deliveryStatus: ChatMessageDeliveryStatus? = nil,
            messageTree: Data? = nil,
            thinkingStates: [Data] = [],
            remyProcessingStates: [Data] = [],
            modelDisplayName: String? = nil,
            timestamp: UInt64? = nil,
            turnPairUserUUID: String? = nil
        ) throws {
            let rowUUID = messageUUID ?? "m\(pk)"
            let blob = try encrypt(
                text: text,
                chatUUID: chatUUID,
                extraVarints: extraVarints,
                activityBlocks: activityBlocks,
                nonceSeed: pk,
                messageUUID: protoMessageUUID ?? rowUUID,
                completenessState: completenessState,
                segmentType: segmentType,
                deliveryStatus: deliveryStatus,
                messageTree: messageTree,
                thinkingStates: thinkingStates,
                remyProcessingStates: remyProcessingStates,
                modelDisplayName: modelDisplayName,
                timestamp: timestamp,
                turnPairUserUUID: turnPairUserUUID
            )
            try exec("""
            INSERT INTO ZCHATINFOSTOREDMODEL (ZCHATUUID, ZROBINCONVERSATIONID)
            SELECT '\(chatUUID)', '' WHERE NOT EXISTS (SELECT 1 FROM ZCHATINFOSTOREDMODEL WHERE ZCHATUUID = '\(chatUUID)');
            """)
            try exec("""
            INSERT INTO ZCHATMESSAGESTOREDMODEL
              (Z_PK, Z_OPT, ZCHATUUID, ZISUSERTURN, ZMESSAGEINDEX, ZBYTESIZE, ZMESSAGEUUID, ZHASTASKARTIFACTS, ZENCRYPTEDPROTOBYTES)
            VALUES (\(pk), \(opt), '\(chatUUID)', 0, \(index), \(blob.count), '\(rowUUID)', 0, \(hexLiteral(blob)));
            """)
        }

        func encryptBlob(text: String, chatUUID: String, pk: Int64) throws -> Data {
            try encrypt(text: text, chatUUID: chatUUID, extraVarints: [:], activityBlocks: 0, nonceSeed: pk, messageUUID: "m\(pk)")
        }

        func execOn(path: String, _ sql: String) throws {
            try writer.exec(path: path, sql: sql)
        }

        func updateAssistant(pk: Int64, opt: Int, chatUUID: String, index: Int, text: String) throws {
            let blob = try encrypt(
                text: text,
                chatUUID: chatUUID,
                extraVarints: [:],
                activityBlocks: 0,
                nonceSeed: pk + Int64(opt),
                messageUUID: "m\(pk)"
            )
            try exec("""
            UPDATE ZCHATMESSAGESTOREDMODEL
            SET Z_OPT = \(opt), ZBYTESIZE = \(blob.count), ZENCRYPTEDPROTOBYTES = \(hexLiteral(blob))
            WHERE Z_PK = \(pk);
            """)
            _ = index
        }

        func insertRawAssistantProto(
            pk: Int64,
            opt: Int,
            chatUUID: String,
            index: Int,
            messageUUID: String,
            proto: Data,
            updateExisting: Bool = false
        ) throws {
            var nonce = Data(repeating: 0, count: 12)
            nonce[0] = UInt8(truncatingIfNeeded: pk + Int64(opt) * 31)
            nonce[1] = UInt8(truncatingIfNeeded: (pk + Int64(opt) * 31) >> 8)
            let blob = try ArgoCrypt.encryptForTesting(plaintext: proto, key: key, nonce: nonce)
            if updateExisting {
                try exec("""
                UPDATE ZCHATMESSAGESTOREDMODEL
                SET Z_OPT = \(opt), ZBYTESIZE = \(blob.count), ZENCRYPTEDPROTOBYTES = \(hexLiteral(blob))
                WHERE Z_PK = \(pk);
                """)
            } else {
                try exec("""
                INSERT INTO ZCHATINFOSTOREDMODEL (ZCHATUUID, ZROBINCONVERSATIONID)
                SELECT '\(chatUUID)', '' WHERE NOT EXISTS (SELECT 1 FROM ZCHATINFOSTOREDMODEL WHERE ZCHATUUID = '\(chatUUID)');
                """)
                try exec("""
                INSERT INTO ZCHATMESSAGESTOREDMODEL
                  (Z_PK, Z_OPT, ZCHATUUID, ZISUSERTURN, ZMESSAGEINDEX, ZBYTESIZE, ZMESSAGEUUID, ZHASTASKARTIFACTS, ZENCRYPTEDPROTOBYTES)
                VALUES (\(pk), \(opt), '\(chatUUID)', 0, \(index), \(blob.count), '\(messageUUID)', 0, \(hexLiteral(blob)));
                """)
            }
        }

        private func encrypt(
            text: String,
            chatUUID: String,
            extraVarints: [UInt64: UInt64],
            activityBlocks: Int,
            nonceSeed: Int64,
            messageUUID: String,
            sender: UInt64 = 2,
            completenessState: ChatMessageCompletenessState? = nil,
            segmentType: ChatMessageSegmentType? = nil,
            deliveryStatus: ChatMessageDeliveryStatus? = nil,
            messageTree: Data? = nil,
            thinkingStates: [Data] = [],
            remyProcessingStates: [Data] = [],
            modelDisplayName: String? = nil,
            timestamp: UInt64? = nil,
            turnPairUserUUID: String? = nil
        ) throws -> Data {
            let proto = ChatMessageProto.encodeForTesting(
                messageUUID: messageUUID,
                sender: sender,
                text: text,
                chatUUID: chatUUID,
                extraVarints: extraVarints,
                activityBlocks: activityBlocks,
                timestamp: timestamp,
                segmentType: segmentType,
                completenessState: completenessState,
                deliveryStatus: deliveryStatus,
                messageTree: messageTree,
                thinkingStates: thinkingStates,
                remyProcessingStates: remyProcessingStates,
                modelDisplayName: modelDisplayName,
                turnPairUserUUID: turnPairUserUUID,
                turnPairAssistantUUID: sender == 2 ? messageUUID : nil
            )
            var nonce = Data(repeating: 0, count: 12)
            nonce[0] = UInt8(truncatingIfNeeded: nonceSeed)
            nonce[1] = UInt8(truncatingIfNeeded: nonceSeed >> 8)
            return try ArgoCrypt.encryptForTesting(plaintext: proto, key: key, nonce: nonce)
        }

        private func exec(_ sql: String) throws {
            try writer.exec(path: path, sql: sql)
        }
    }

    private func makeFixture() throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gemini-task-acp-dbreply-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("ChatInfo2.store").path
        try createEmptyStore(at: path)
        let store = PersistentChatStore(pathProvider: { path }, pathRefreshInterval: 15)
        let keystore = CountingKeystore(key: testKey)
        let decryptor = ChatMessageDecryptor(
            chatStore: store,
            keystore: keystore
        )
        return Fixture(
            dir: dir, path: path, store: store, keystore: keystore, decryptor: decryptor, key: testKey,
            writer: WritableSQLite()
        )
    }

    func testCombinePassthroughDisplayTruncationFlags() throws {
        let row1 = makeCachedRow(pk: 1, remyDisplayTruncated: true)
        let row2 = makeCachedRow(
            pk: 2,
            toolCallsDisplayTruncated: true,
            topLevelFieldsTruncated: true
        )
        let snapshot = ChatMessageDecryptor.combine([row1, row2])
        XCTAssertTrue(snapshot.remyDisplayTruncated)
        XCTAssertTrue(snapshot.toolCallsDisplayTruncated)
        XCTAssertTrue(snapshot.topLevelFieldsTruncated)
        XCTAssertTrue(snapshot.diagnosticSummary.contains("truncR=1"))
        XCTAssertTrue(snapshot.diagnosticSummary.contains("truncT=1"))
        XCTAssertTrue(snapshot.diagnosticSummary.contains("truncF=1"))

        let clean = ChatMessageDecryptor.combine([makeCachedRow(pk: 3)])
        XCTAssertFalse(clean.remyDisplayTruncated)
        XCTAssertFalse(clean.toolCallsDisplayTruncated)
        XCTAssertFalse(clean.topLevelFieldsTruncated)
        XCTAssertTrue(clean.diagnosticSummary.contains("truncR=0"))
        XCTAssertTrue(clean.diagnosticSummary.contains("truncT=0"))
        XCTAssertTrue(clean.diagnosticSummary.contains("truncF=0"))
    }

    func testPostAssistantObservationOrigins() {
        var state = TurnReplyState()
        func read(_ result: DBReplyReadResult, _ now: TimeInterval) -> TurnObservation {
            DBTurnCoordinator.observation(state: &state, result: result, now: now, log: { _ in })
        }
        var snapshot = DBReplySnapshot(
            markdown: "", pk: 7, opt: 1, messageIndex: 1, byteSize: 7, rowCount: 1,
            hasTaskArtifacts: false, activityBlockCount: 0, thoughtField19Count: 0, thoughtField21Count: 0,
            topLevelVarints: [:], keyVersion: 1, cipherBytes: 8, plainBytes: 7, completionSignal: .streaming
        )
        XCTAssertEqual(read(.noNewRow(userRowConfirmed: true), 0).origin, .none)
        for now in [1.0, 121, 601] {
            XCTAssertEqual(read(.decrypted(snapshot), now).origin, .assistant)
        }
        // PR #15 retires only the first-row deadline. Stalls are decided in ACP.
        for now in [602.0, 1202, 1802] {
            let hold = read(.noNewRow(), now)
            XCTAssertEqual(hold.origin, .heldAfterAssistant)
            XCTAssertNil(hold.error)
        }
        XCTAssertEqual(read(.transientError("busy"), 1803).origin, .heldAfterAssistant)
        XCTAssertEqual(read(.hardFailure("read"), 1804).origin, .heldAfterAssistant)
        snapshot.completionSignal = .complete
        for now in [1805.0, 2405] {
            XCTAssertEqual(read(.decrypted(snapshot), now).origin, .assistant)
            let confirmation = read(.noNewRow(), now)
            XCTAssertEqual(confirmation.dbCompletion, .complete)
            XCTAssertEqual(confirmation.origin, .heldAfterAssistant)
            XCTAssertTrue(confirmation.blocksFinish)
        }
    }

    func testToolOnlyRowSurvivesNoNewRowPastTimeout() {
        var state = TurnReplyState()
        let toolSnapshot = DBReplySnapshot(
            markdown: "",
            pk: 701,
            opt: 1,
            messageIndex: 1,
            byteSize: 48,
            rowCount: 1,
            hasTaskArtifacts: false,
            activityBlockCount: 2,
            thoughtField19Count: 0,
            thoughtField21Count: 0,
            topLevelVarints: [:],
            keyVersion: 1,
            cipherBytes: 48,
            plainBytes: 32,
            thoughtText: "Inspecting workspace files",
            completionSignal: .streaming,
            remyToolCalls: [
                DecodedToolCall(
                    toolCallId: "call-tool-1",
                    name: "list_dir",
                    explanation: "List repository files"
                ),
            ],
            goalStatus: .running
        )

        let first = DBTurnCoordinator.observation(
            state: &state,
            result: .decrypted(toolSnapshot),
            baselineByteSize: 10,
            now: 1_000,
            noUserRowTimeout: 0.05,
            noAssistantRowTimeout: 0.05,
            log: { _ in }
        )
        XCTAssertTrue(state.assistantRowObserved)
        XCTAssertFalse(state.emittedFromDB)
        XCTAssertEqual(first.remyToolCalls.count, 1)
        XCTAssertEqual(first.thoughtText, "Inspecting workspace files")
        XCTAssertNil(first.error)

        let held = DBTurnCoordinator.observation(
            state: &state,
            result: .noNewRow(userRowConfirmed: true),
            baselineByteSize: 10,
            now: 1_200,
            noUserRowTimeout: 0.05,
            noAssistantRowTimeout: 0.05,
            log: { _ in }
        )
        XCTAssertTrue(state.assistantRowObserved)
        XCTAssertFalse(state.emittedFromDB)
        XCTAssertNil(held.error)
        XCTAssertTrue(held.stopVisible)
        XCTAssertTrue(held.blocksFinish)
        XCTAssertEqual(held.latestRowPK, 701)
        XCTAssertEqual(held.remyToolCalls.count, 1)
        XCTAssertEqual(held.thoughtText, "Inspecting workspace files")
        XCTAssertEqual(held.dbDiagnostic, toolSnapshot.diagnosticSummary)

        let finalSnapshot = DBReplySnapshot(
            markdown: "Finished inspecting workspace files.",
            pk: 702,
            opt: 2,
            messageIndex: 3,
            byteSize: 80,
            rowCount: 1,
            hasTaskArtifacts: false,
            activityBlockCount: 3,
            thoughtField19Count: 0,
            thoughtField21Count: 0,
            topLevelVarints: [:],
            keyVersion: 1,
            cipherBytes: 80,
            plainBytes: 60,
            thoughtText: "Inspecting workspace files",
            completionSignal: .complete,
            remyToolCalls: toolSnapshot.remyToolCalls,
            goalStatus: .done,
            remyTaskComplete: true
        )
        let done = DBTurnCoordinator.observation(
            state: &state,
            result: .decrypted(finalSnapshot),
            baselineByteSize: 10,
            now: 1_201,
            noUserRowTimeout: 0.05,
            noAssistantRowTimeout: 0.05,
            log: { _ in }
        )
        XCTAssertTrue(state.emittedFromDB)
        XCTAssertNil(done.error)
        XCTAssertFalse(done.stopVisible)
        XCTAssertFalse(done.blocksFinish)
        XCTAssertEqual(done.dbCompletion, .complete)
        XCTAssertEqual(done.markdown, "Finished inspecting workspace files.")
    }

    func testActionCardOnlyRowPreservesSnapshotAndApprovalAcrossNoNewRow() {
        let cardID = "http://googleusercontent.com/action_card_content/hold_card"
        let card = DecodedActionCard(
            cardID: cardID,
            title: "关联文件夹",
            body: "允许访问以下文件夹：\n• /tmp/demo",
            allowLabel: "允许",
            denyLabel: "跳过",
            iconName: "folder_open",
            actionKindCode: 5,
            targetPath: "/tmp/demo"
        )
        let cardSnapshot = DBReplySnapshot(
            markdown: "",
            pk: 710,
            opt: 1,
            messageIndex: 1,
            byteSize: 44,
            rowCount: 1,
            hasTaskArtifacts: false,
            activityBlockCount: 0,
            thoughtField19Count: 0,
            thoughtField21Count: 0,
            topLevelVarints: [:],
            keyVersion: 1,
            cipherBytes: 44,
            plainBytes: 30,
            completionSignal: .streaming,
            goalStatus: .blocked,
            actionCards: [card]
        )

        var state = TurnReplyState()
        let first = DBTurnCoordinator.observation(
            state: &state,
            result: .decrypted(cardSnapshot),
            now: 2_000,
            noUserRowTimeout: 0.05,
            noAssistantRowTimeout: 0.05,
            log: { _ in }
        )
        XCTAssertTrue(state.assistantRowObserved)
        XCTAssertFalse(state.emittedFromDB)
        XCTAssertEqual(first.approval?.identity, "db-action-card:\(cardID)")
        XCTAssertTrue(first.blocksFinish)

        let held = DBTurnCoordinator.observation(
            state: &state,
            result: .noNewRow(userRowConfirmed: true),
            now: 2_200,
            noUserRowTimeout: 0.05,
            noAssistantRowTimeout: 0.05,
            log: { _ in }
        )
        XCTAssertNil(held.error)
        XCTAssertTrue(held.stopVisible)
        XCTAssertTrue(held.blocksFinish)
        XCTAssertEqual(held.latestRowPK, 710)
        XCTAssertEqual(held.actionCards.count, 1)
        XCTAssertEqual(held.approval?.identity, "db-action-card:\(cardID)")
        XCTAssertEqual(held.approval?.stableIdentity, "db-action-card:\(cardID)")
        XCTAssertEqual(held.approval?.target, "/tmp/demo")
    }

    func testEmptySkeletonActivityRowMarksObservedAndSkipsTimeout() {
        let skeleton = DBReplySnapshot(
            markdown: "",
            pk: 720,
            opt: 1,
            messageIndex: 1,
            byteSize: 8,
            rowCount: 1,
            hasTaskArtifacts: false,
            activityBlockCount: 1,
            thoughtField19Count: 0,
            thoughtField21Count: 0,
            topLevelVarints: [:],
            keyVersion: 1,
            cipherBytes: 8,
            plainBytes: 4,
            completionSignal: .streaming
        )
        var state = TurnReplyState()
        _ = DBTurnCoordinator.observation(
            state: &state,
            result: .decrypted(skeleton),
            now: 3_000,
            noUserRowTimeout: 0.05,
            noAssistantRowTimeout: 0.05,
            log: { _ in }
        )
        XCTAssertTrue(state.assistantRowObserved)
        XCTAssertFalse(state.emittedFromDB)

        let held = DBTurnCoordinator.observation(
            state: &state,
            result: .noNewRow(userRowConfirmed: true),
            now: 3_200,
            noUserRowTimeout: 0.05,
            noAssistantRowTimeout: 0.05,
            log: { _ in }
        )
        XCTAssertNil(held.error)
        XCTAssertTrue(held.stopVisible)
        XCTAssertTrue(held.blocksFinish)
        XCTAssertEqual(held.latestRowPK, 720)
        XCTAssertEqual(held.activityBlockCount, 1)
    }

    func testEmittedFromDBSemanticsUnchanged() {
        let base = DBReplySnapshot(
            markdown: "",
            pk: 730,
            opt: 1,
            messageIndex: 1,
            byteSize: 10,
            rowCount: 1,
            hasTaskArtifacts: false,
            activityBlockCount: 0,
            thoughtField19Count: 0,
            thoughtField21Count: 0,
            topLevelVarints: [:],
            keyVersion: 1,
            cipherBytes: 10,
            plainBytes: 8,
            completionSignal: .streaming
        )

        var toolOnly = base
        toolOnly.remyToolCalls = [DecodedToolCall(toolCallId: "t1", name: "read_file")]
        var toolState = TurnReplyState()
        _ = DBTurnCoordinator.observation(state: &toolState, result: .decrypted(toolOnly), log: { _ in })
        XCTAssertTrue(toolState.assistantRowObserved)
        XCTAssertFalse(toolState.emittedFromDB)

        var thoughtOnly = base
        thoughtOnly.thoughtText = "Thinking through options"
        var thoughtState = TurnReplyState()
        _ = DBTurnCoordinator.observation(state: &thoughtState, result: .decrypted(thoughtOnly), log: { _ in })
        XCTAssertTrue(thoughtState.assistantRowObserved)
        XCTAssertFalse(thoughtState.emittedFromDB)

        var cardOnly = base
        cardOnly.actionCards = [DecodedActionCard(cardID: "c1", title: "Allow")]
        var cardState = TurnReplyState()
        _ = DBTurnCoordinator.observation(state: &cardState, result: .decrypted(cardOnly), log: { _ in })
        XCTAssertTrue(cardState.assistantRowObserved)
        XCTAssertFalse(cardState.emittedFromDB)

        var withMarkdown = base
        withMarkdown.markdown = "Hello"
        var mdState = TurnReplyState()
        _ = DBTurnCoordinator.observation(state: &mdState, result: .decrypted(withMarkdown), log: { _ in })
        XCTAssertTrue(mdState.assistantRowObserved)
        XCTAssertTrue(mdState.emittedFromDB)

        var emptyFollowUp = base
        emptyFollowUp.pk = 731
        _ = DBTurnCoordinator.observation(state: &mdState, result: .decrypted(emptyFollowUp), log: { _ in })
        XCTAssertTrue(mdState.emittedFromDB, "emittedFromDB must stay true after non-empty markdown")

        var withImage = base
        withImage.generatedImages = [DecodedGeneratedImage(dedupKey: "k1", url: "https://example.com/a.png", blockSource: "f19.f21")]
        var imageState = TurnReplyState()
        _ = DBTurnCoordinator.observation(state: &imageState, result: .decrypted(withImage), log: { _ in })
        XCTAssertTrue(imageState.assistantRowObserved)
        XCTAssertTrue(imageState.emittedFromDB)

        _ = DBTurnCoordinator.observation(state: &imageState, result: .decrypted(emptyFollowUp), log: { _ in })
        XCTAssertTrue(imageState.emittedFromDB, "emittedFromDB must stay true after generated image")
    }

    func testSQLiteToolRowThenNewUserRowNoNewRowHoldsSnapshotUntilFinalReply() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let chat = "c_tool_perm_sqlite"
        let t0: TimeInterval = 1_797_760_000

        try fixture.insertUser(
            pk: 800,
            chatUUID: chat,
            index: 0,
            messageUUID: "u_initial",
            text: "Please check this",
            timestamp: UInt64(t0)
        )
        let toolRemy = ChatMessageProto.encodeRemyProcessingStateForTesting(
            detailedToolCalls: [
                DecodedToolCall(
                    toolCallId: "call-sqlite-1",
                    name: "run_shell",
                    explanation: "Check status"
                ),
            ],
            goalStatus: .blocked,
            isTaskComplete: false
        )
        try fixture.insertAssistant(
            pk: 801,
            opt: 1,
            chatUUID: chat,
            index: 1,
            text: "",
            messageUUID: "a_tool_1",
            completenessState: .partial,
            remyProcessingStates: [toolRemy],
            timestamp: UInt64(t0 + 1),
            turnPairUserUUID: "u_initial"
        )

        let firstRead = fixture.decryptor.readLatestReply(
            chatUUID: chat,
            afterIndex: nil,
            excludingPK: nil,
            afterUserIndex: nil,
            excludingUserPK: nil,
            requireNewUserRow: true,
            turnStartedAt: t0
        )
        var state = TurnReplyState()
        let firstObs = DBTurnCoordinator.observation(
            state: &state,
            result: firstRead,
            now: t0,
            noUserRowTimeout: 0.05,
            noAssistantRowTimeout: 0.05,
            log: { _ in }
        )
        XCTAssertTrue(state.assistantRowObserved)
        XCTAssertFalse(state.emittedFromDB)
        XCTAssertEqual(firstObs.latestRowPK, 801)
        XCTAssertEqual(firstObs.remyToolCalls.count, 1)

        // Simulate clicking permission allow, which inserts a new user row at idx=2.
        try fixture.insertUser(
            pk: 802,
            chatUUID: chat,
            index: 2,
            messageUUID: "u_after_allow",
            text: "Allowed",
            timestamp: UInt64(t0 + 5)
        )
        let gapRead = fixture.decryptor.readLatestReply(
            chatUUID: chat,
            afterIndex: nil,
            excludingPK: nil,
            afterUserIndex: nil,
            excludingUserPK: nil,
            requireNewUserRow: true,
            turnStartedAt: t0
        )
        XCTAssertEqual(gapRead, .noNewRow(userRowConfirmed: true))

        let heldObs = DBTurnCoordinator.observation(
            state: &state,
            result: gapRead,
            now: t0 + 200,
            noUserRowTimeout: 0.05,
            noAssistantRowTimeout: 0.05,
            log: { _ in }
        )
        XCTAssertNil(heldObs.error)
        XCTAssertTrue(heldObs.stopVisible)
        XCTAssertTrue(heldObs.blocksFinish)
        XCTAssertEqual(heldObs.latestRowPK, 801)
        XCTAssertEqual(heldObs.remyToolCalls.count, 1)

        let doneRemy = ChatMessageProto.encodeRemyProcessingStateForTesting(
            goalStatus: .done,
            isTaskComplete: true
        )
        try fixture.insertAssistant(
            pk: 803,
            opt: 1,
            chatUUID: chat,
            index: 3,
            text: "All done after permission click.",
            messageUUID: "a_final_1",
            completenessState: .complete,
            remyProcessingStates: [doneRemy],
            timestamp: UInt64(t0 + 10),
            turnPairUserUUID: "u_after_allow"
        )
        let finalRead = fixture.decryptor.readLatestReply(
            chatUUID: chat,
            afterIndex: nil,
            excludingPK: nil,
            afterUserIndex: nil,
            excludingUserPK: nil,
            requireNewUserRow: true,
            turnStartedAt: t0
        )
        let finalObs = DBTurnCoordinator.observation(
            state: &state,
            result: finalRead,
            now: t0 + 201,
            noUserRowTimeout: 0.05,
            noAssistantRowTimeout: 0.05,
            log: { _ in }
        )
        XCTAssertTrue(state.emittedFromDB)
        XCTAssertNil(finalObs.error)
        XCTAssertFalse(finalObs.stopVisible)
        XCTAssertFalse(finalObs.blocksFinish)
        XCTAssertEqual(finalObs.dbCompletion, .complete)
        XCTAssertEqual(finalObs.latestRowPK, 803)
        XCTAssertEqual(finalObs.markdown, "All done after permission click.")
    }

    func testProtocolToolPermissionGapDoesNotTimeoutOrReprompt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-tool-perm-gap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cwd = root.appendingPathComponent("t3home/scratch/2026-12-22-tool-perm-gap")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        withEnvironment([
            "T3CODE_HOME": root.appendingPathComponent("t3home").path,
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
            "GEMINI_TASK_ACP_TURN_TIMEOUT": "5",
            "GEMINI_TASK_ACP_DB_COMPLETE_SETTLE": "0.15",
        ]) {
            let driver = ToolPermissionGapDriver()
            let transport = PermissionRecordingTransport()
            let server = AcpSessionServer(
                driver: driver,
                sessions: SessionStore(directory: root.appendingPathComponent("state"), environment: [:]),
                mock: false,
                transport: transport
            )
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])
            server.handle([
                "jsonrpc": "2.0",
                "id": 2,
                "method": "session/new",
                "params": ["cwd": cwd.path, "mcpServers": []],
            ])
            let sessionId = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
            XCTAssertFalse(sessionId.isEmpty)
            server.handle([
                "jsonrpc": "2.0",
                "id": 3,
                "method": "session/prompt",
                "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "run command"]]],
            ])
            let finished = transport.waitForResponse(id: 3, timeout: 5)
            XCTAssertNotNil(finished, "turn should finish without no-assistant-row-timeout")
            XCTAssertNil(finished?["error"])
            let result = finished?["result"] as? [String: Any]
            XCTAssertEqual(result?["stopReason"] as? String, "end_turn")
            XCTAssertEqual(transport.permissionRequestCount(), 1, "held approval during .noNewRow must not re-prompt")
            XCTAssertEqual(driver.resolveCalls, 1)
            XCTAssertEqual(driver.stopCalls, 0)
            XCTAssertTrue(transport.recordedMessageText().contains("Tool completed successfully."))
        }
    }

    func testResultEvidenceF32CompleteWithNonRetryableF9FailureIndependentOfContent() throws {
        let secret = "SENTINEL_F9_NON_RETRYABLE_SECRET"
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let imageTree = ChatMessageProto.encodeImageGenerationBlockForTesting(images: [
            (
                imageURL: "https://img.example/ok.png",
                downloadURL: nil,
                hasError: false,
                isPending: false,
                prompt: "ok",
                widthPx: 256,
                heightPx: 256,
                inlineBytes: nil
            ),
        ])

        let cases: [(name: String, pk: Int64, chat: String, text: String, tree: Data?)] = [
            ("empty", 1101, "c_p08_empty", "", nil),
            ("four-char", 1102, "c_p08_4ch", "abcd", nil),
            ("image-only", 1103, "c_p08_img", "", imageTree),
        ]

        for entry in cases {
            let proto = ChatMessageProto.encodeForTesting(
                messageUUID: "m\(entry.pk)",
                text: entry.text,
                chatUUID: entry.chat,
                completenessState: .complete,
                deliveryStatus: .failed(message: secret, retryable: false, isAuthError: false),
                messageTree: entry.tree
            )
            try fixture.insertRawAssistantProto(
                pk: entry.pk,
                opt: 1,
                chatUUID: entry.chat,
                index: 1,
                messageUUID: "m\(entry.pk)",
                proto: proto
            )
            let read = fixture.decryptor.readLatestReply(chatUUID: entry.chat, afterIndex: nil, excludingPK: nil)
            guard case .decrypted(let snap) = read else {
                TestLog.fail("\(entry.name): expected decrypted snapshot, got \(read)")
                return
            }
            XCTAssertEqual(snap.resultEvidence, .failed, entry.name)
            XCTAssertEqual(snap.completionSignal, .unknown, entry.name)
            XCTAssertFalse(snap.diagnosticSummary.contains(secret), entry.name)
            XCTAssertTrue(snap.diagnosticSummary.contains("res=failed"), entry.name)

            var state = TurnReplyState()
            let obs = DBTurnCoordinator.observation(state: &state, result: read, log: { _ in })
            XCTAssertEqual(obs.resultEvidence, .failed, entry.name)
            XCTAssertEqual(obs.error, DBTurnCoordinator.deliveryFailureError, entry.name)
            XCTAssertFalse((obs.error ?? "").contains(secret), entry.name)
            XCTAssertFalse((obs.dbDiagnostic ?? "").contains(secret), entry.name)
            XCTAssertNil(obs.approval, entry.name)
            XCTAssertTrue(obs.blocksFinish, entry.name)
            XCTAssertFalse(obs.stopVisible, entry.name)
        }

        // Prior row has body text; trailing row is empty with f32=2 and non-retryable f9.f3 failure.
        let chatMulti = "c_p08_multi_fail"
        try fixture.insertRawAssistantProto(
            pk: 1104,
            opt: 1,
            chatUUID: chatMulti,
            index: 1,
            messageUUID: "m1104",
            proto: ChatMessageProto.encodeForTesting(
                messageUUID: "m1104",
                text: "Previous partial answer text",
                chatUUID: chatMulti,
                completenessState: .partial
            )
        )
        try fixture.insertRawAssistantProto(
            pk: 1105,
            opt: 1,
            chatUUID: chatMulti,
            index: 2,
            messageUUID: "m1105",
            proto: ChatMessageProto.encodeForTesting(
                messageUUID: "m1105",
                text: "",
                chatUUID: chatMulti,
                completenessState: .complete,
                deliveryStatus: .failed(message: secret, retryable: false, isAuthError: false)
            )
        )
        let multiRead = fixture.decryptor.readLatestReply(chatUUID: chatMulti, afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let multiSnap) = multiRead else {
            TestLog.fail("expected multi-row decrypted snapshot, got \(multiRead)")
            return
        }
        XCTAssertEqual(multiSnap.resultEvidence, .failed)
        XCTAssertEqual(multiSnap.completionSignal, .unknown)
        XCTAssertEqual(multiSnap.markdown, "Previous partial answer text")
        XCTAssertFalse(multiSnap.diagnosticSummary.contains(secret))
        var multiState = TurnReplyState()
        let multiObs = DBTurnCoordinator.observation(state: &multiState, result: multiRead, log: { _ in })
        XCTAssertEqual(multiObs.resultEvidence, .failed)
        XCTAssertEqual(multiObs.error, DBTurnCoordinator.deliveryFailureError)
        XCTAssertFalse((multiObs.error ?? "").contains(secret))
    }

    func testResultEvidenceAbortWithDeliveredWasStoppedAndRetryableF9() throws {
        let secret = "SENTINEL_RETRYABLE_WITH_ABORT"
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        // f41=3 + f9 delivered + f32=2 + f16=2
        let chatDeliveredAbort = "c_p08_abort_deliv"
        try fixture.insertRawAssistantProto(
            pk: 1110,
            opt: 1,
            chatUUID: chatDeliveredAbort,
            index: 1,
            messageUUID: "m1110",
            proto: ChatMessageProto.encodeForTesting(
                messageUUID: "m1110",
                text: "Some reply body",
                chatUUID: chatDeliveredAbort,
                segmentType: .final,
                completenessState: .complete,
                abortReason: .responseFailed,
                deliveryStatus: .delivered(messageIndex: 1)
            )
        )
        let deliveredRead = fixture.decryptor.readLatestReply(chatUUID: chatDeliveredAbort, afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let deliveredSnap) = deliveredRead else {
            TestLog.fail("expected decrypt for f41=3 + delivered")
            return
        }
        XCTAssertEqual(deliveredSnap.resultEvidence, .failed)
        XCTAssertEqual(deliveredSnap.completionSignal, .unknown)
        XCTAssertTrue(deliveredSnap.hasNonUserAbort)
        var s1 = TurnReplyState()
        let o1 = DBTurnCoordinator.observation(state: &s1, result: deliveredRead, log: { _ in })
        XCTAssertEqual(o1.resultEvidence, .failed)
        XCTAssertEqual(o1.error, DBTurnCoordinator.deliveryFailureError)

        // f41=3 + f29=1 (wasStopped must NOT short-circuit to cancelled/stopped)
        let chatStoppedAbort = "c_p08_abort_stopped"
        try fixture.insertRawAssistantProto(
            pk: 1111,
            opt: 1,
            chatUUID: chatStoppedAbort,
            index: 1,
            messageUUID: "m1111",
            proto: ChatMessageProto.encodeForTesting(
                messageUUID: "m1111",
                text: "Partial",
                chatUUID: chatStoppedAbort,
                completenessState: .complete,
                abortReason: .responseFailed,
                wasStopped: true
            )
        )
        let stoppedAbortRead = fixture.decryptor.readLatestReply(chatUUID: chatStoppedAbort, afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let stoppedAbortSnap) = stoppedAbortRead else {
            TestLog.fail("expected decrypt for f41=3 + f29=1")
            return
        }
        XCTAssertEqual(stoppedAbortSnap.resultEvidence, .failed)
        XCTAssertEqual(stoppedAbortSnap.completionSignal, .unknown)
        var s2 = TurnReplyState()
        let o2 = DBTurnCoordinator.observation(state: &s2, result: stoppedAbortRead, log: { _ in })
        XCTAssertEqual(o2.resultEvidence, .failed)
        XCTAssertEqual(o2.error, DBTurnCoordinator.deliveryFailureError)

        // Retryable f9 + non-user abort f41=3 (retryable must NOT short-circuit abort)
        let chatRetryAbort = "c_p08_retry_abort"
        try fixture.insertRawAssistantProto(
            pk: 1112,
            opt: 1,
            chatUUID: chatRetryAbort,
            index: 1,
            messageUUID: "m1112",
            proto: ChatMessageProto.encodeForTesting(
                messageUUID: "m1112",
                text: "",
                chatUUID: chatRetryAbort,
                completenessState: .partial,
                abortReason: .responseFailed,
                deliveryStatus: .failed(message: secret, retryable: true, isAuthError: false)
            )
        )
        let retryAbortRead = fixture.decryptor.readLatestReply(chatUUID: chatRetryAbort, afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let retryAbortSnap) = retryAbortRead else {
            TestLog.fail("expected decrypt for retryable f9 + f41=3")
            return
        }
        XCTAssertEqual(retryAbortSnap.resultEvidence, .failed)
        XCTAssertEqual(retryAbortSnap.completionSignal, .unknown)
        XCTAssertFalse(retryAbortSnap.diagnosticSummary.contains(secret))
        var s3 = TurnReplyState()
        let o3 = DBTurnCoordinator.observation(state: &s3, result: retryAbortRead, log: { _ in })
        XCTAssertEqual(o3.resultEvidence, .failed)
        XCTAssertEqual(o3.error, DBTurnCoordinator.deliveryFailureError)
        XCTAssertFalse((o3.error ?? "").contains(secret))

        // Pure user stop remains cancelled (.none + .stopped + no error)
        let chatUserStop = "c_p08_user_stop"
        try fixture.insertRawAssistantProto(
            pk: 1113,
            opt: 1,
            chatUUID: chatUserStop,
            index: 1,
            messageUUID: "m1113",
            proto: ChatMessageProto.encodeForTesting(
                messageUUID: "m1113",
                text: "Stopped partway",
                chatUUID: chatUserStop,
                completenessState: .complete,
                abortReason: .userStopped,
                wasStopped: true
            )
        )
        let userStopRead = fixture.decryptor.readLatestReply(chatUUID: chatUserStop, afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let userStopSnap) = userStopRead else {
            TestLog.fail("expected decrypt for pure user stop")
            return
        }
        XCTAssertEqual(userStopSnap.resultEvidence, .none)
        XCTAssertEqual(userStopSnap.completionSignal, .stopped)
        XCTAssertTrue(userStopSnap.wasStopped)
        XCTAssertFalse(userStopSnap.hasNonUserAbort)
        var s4 = TurnReplyState()
        let o4 = DBTurnCoordinator.observation(state: &s4, result: userStopRead, log: { _ in })
        XCTAssertEqual(o4.resultEvidence, .none)
        XCTAssertEqual(o4.dbCompletion, .stopped)
        XCTAssertTrue(o4.wasStopped)
        XCTAssertNil(o4.error)
    }

    func testResultEvidenceUnknownAndCorruptFailureFields() throws {
        let secret = "SENTINEL_CORRUPT_F9_MSG"
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        // Unknown f41 must NOT fold into hasNonUserAbort; must report .unknown
        let chatUnknownF41 = "c_p08_unk_f41"
        try fixture.insertRawAssistantProto(
            pk: 1120,
            opt: 1,
            chatUUID: chatUnknownF41,
            index: 1,
            messageUUID: "m1120",
            proto: ChatMessageProto.encodeForTesting(
                messageUUID: "m1120",
                text: "Body",
                chatUUID: chatUnknownF41,
                completenessState: .complete,
                abortReason: .unknown(42)
            )
        )
        let unkF41Read = fixture.decryptor.readLatestReply(chatUUID: chatUnknownF41, afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let unkF41Snap) = unkF41Read else {
            TestLog.fail("expected decrypt for unknown f41")
            return
        }
        XCTAssertEqual(unkF41Snap.resultEvidence, .unknown)
        XCTAssertFalse(unkF41Snap.hasNonUserAbort, "unknown f41 must not fold into snapshot.hasNonUserAbort")
        XCTAssertEqual(unkF41Snap.completionSignal, .unknown)
        var su1 = TurnReplyState()
        let ou1 = DBTurnCoordinator.observation(state: &su1, result: unkF41Read, log: { _ in })
        XCTAssertEqual(ou1.resultEvidence, .unknown)
        XCTAssertEqual(ou1.error, DBTurnCoordinator.unknownOutcomeError)
        XCTAssertNil(ou1.approval)
        XCTAssertTrue(ou1.blocksFinish)

        // Absent f9 / f41 remain compatible (.none)
        let chatOmitted = "c_p08_omitted"
        try fixture.insertRawAssistantProto(
            pk: 1121,
            opt: 1,
            chatUUID: chatOmitted,
            index: 1,
            messageUUID: "m1121",
            proto: ChatMessageProto.encodeForTesting(
                messageUUID: "m1121",
                text: "Normal answer",
                chatUUID: chatOmitted,
                completenessState: .complete
            )
        )
        let omittedRead = fixture.decryptor.readLatestReply(chatUUID: chatOmitted, afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let omittedSnap) = omittedRead else {
            TestLog.fail("expected decrypt for omitted fields")
            return
        }
        XCTAssertEqual(omittedSnap.resultEvidence, .none)
        XCTAssertEqual(omittedSnap.completionSignal, .complete)

        // Corrupted f9.f3 (invalid retryable bool varint = 2) with secret message sentinel
        var corruptFailed = Data()
        ProtobufWireWriter.appendString(1, secret, to: &corruptFailed)
        ProtobufWireWriter.appendVarintField(2, 2, to: &corruptFailed)
        var corruptF9 = Data()
        ProtobufWireWriter.appendBytes(3, corruptFailed, to: &corruptF9)
        var corruptProto = ChatMessageProto.encodeForTesting(
            messageUUID: "m1122",
            text: "Body",
            chatUUID: "c_p08_corrupt_f9",
            completenessState: .complete
        )
        ProtobufWireWriter.appendBytes(9, corruptF9, to: &corruptProto)
        try fixture.insertRawAssistantProto(
            pk: 1122,
            opt: 1,
            chatUUID: "c_p08_corrupt_f9",
            index: 1,
            messageUUID: "m1122",
            proto: corruptProto
        )
        let corruptF9Read = fixture.decryptor.readLatestReply(chatUUID: "c_p08_corrupt_f9", afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let corruptF9Snap) = corruptF9Read else {
            TestLog.fail("expected decrypt for corrupt f9")
            return
        }
        XCTAssertEqual(corruptF9Snap.resultEvidence, .unknown)
        XCTAssertTrue(corruptF9Snap.controlPlaneTruncated)
        XCTAssertFalse(corruptF9Snap.diagnosticSummary.contains(secret))
        var su2 = TurnReplyState()
        let ou2 = DBTurnCoordinator.observation(state: &su2, result: corruptF9Read, log: { _ in })
        XCTAssertEqual(ou2.resultEvidence, .unknown)
        XCTAssertNotNil(ou2.error)
        XCTAssertFalse((ou2.error ?? "").contains(secret))

        // Unknown f9 branch (field 4)
        var unknownBranchF9 = Data()
        ProtobufWireWriter.appendBytes(4, Data([0x08, 0x01]), to: &unknownBranchF9)
        var unkBranchProto = ChatMessageProto.encodeForTesting(
            messageUUID: "m1123",
            text: "Body",
            chatUUID: "c_p08_unk_f9_branch",
            completenessState: .complete
        )
        ProtobufWireWriter.appendBytes(9, unknownBranchF9, to: &unkBranchProto)
        try fixture.insertRawAssistantProto(
            pk: 1123,
            opt: 1,
            chatUUID: "c_p08_unk_f9_branch",
            index: 1,
            messageUUID: "m1123",
            proto: unkBranchProto
        )
        let unkBranchRead = fixture.decryptor.readLatestReply(chatUUID: "c_p08_unk_f9_branch", afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let unkBranchSnap) = unkBranchRead else {
            TestLog.fail("expected decrypt for unknown f9 branch")
            return
        }
        XCTAssertEqual(unkBranchSnap.resultEvidence, .unknown)
        XCTAssertEqual(unkBranchSnap.completionSignal, .unknown)
        XCTAssertEqual(unkBranchSnap.rawCompletionSignal, .complete)

        let chatRunningUnk = "c_p08_unk_f9_running"
        var runningUnkF9 = Data()
        ProtobufWireWriter.appendBytes(4, Data([0x08, 0x01]), to: &runningUnkF9)
        var runningUnkProto = ChatMessageProto.encodeForTesting(
            messageUUID: "m1123b",
            text: "Body",
            chatUUID: chatRunningUnk,
            completenessState: .complete,
            remyProcessingStates: [
                ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .running, isTaskComplete: false),
            ]
        )
        ProtobufWireWriter.appendBytes(9, runningUnkF9, to: &runningUnkProto)
        try fixture.insertRawAssistantProto(
            pk: 11231,
            opt: 1,
            chatUUID: chatRunningUnk,
            index: 1,
            messageUUID: "m1123b",
            proto: runningUnkProto
        )
        let runningUnkRead = fixture.decryptor.readLatestReply(chatUUID: chatRunningUnk, afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let runningUnkSnap) = runningUnkRead else {
            TestLog.fail("expected decrypt for unknown f9 branch with running goal")
            return
        }
        XCTAssertEqual(runningUnkSnap.resultEvidence, .unknown)
        XCTAssertEqual(runningUnkSnap.rawCompletionSignal, .streaming)
        let userRow = MessageMeta(
            pk: 1, opt: 1, isUser: true, messageIndex: 0, byteSize: 1, messageUUID: "u", hasTaskArtifacts: false
        )
        let assistantRow = AssistantMessageMeta(
            pk: 11231, opt: 1, messageIndex: 1, byteSize: 1, messageUUID: "m1123b", hasTaskArtifacts: false
        )
        XCTAssertFalse(StopConversationCoordinator.isDBSettledForClearance(
            latestUserMeta: userRow,
            latestAssistantMeta: assistantRow,
            latestAssistantResult: runningUnkRead,
            baseline: StopTurnBaseline(userPK: 0, assistantPK: 0)
        ))

        // Mutually exclusive terminal states on same row (explicit task success + non-retryable f9 failure)
        let chatConflict = "c_p08_conflict"
        try fixture.insertRawAssistantProto(
            pk: 1124,
            opt: 1,
            chatUUID: chatConflict,
            index: 1,
            messageUUID: "m1124",
            proto: ChatMessageProto.encodeForTesting(
                messageUUID: "m1124",
                text: "Answer",
                chatUUID: chatConflict,
                completenessState: .complete,
                deliveryStatus: .failed(message: secret, retryable: false, isAuthError: false),
                remyProcessingStates: [
                    ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .done, isTaskComplete: true),
                ]
            )
        )
        let conflictRead = fixture.decryptor.readLatestReply(chatUUID: chatConflict, afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let conflictSnap) = conflictRead else {
            TestLog.fail("expected decrypt for conflicting terminal states")
            return
        }
        XCTAssertEqual(conflictSnap.resultEvidence, .unknown)
        XCTAssertFalse(conflictSnap.diagnosticSummary.contains(secret))

        // Conflicting repeated f41 (userStopped + responseFailed) in same row -> .unknown
        var dupAbortProto = ChatMessageProto.encodeForTesting(
            messageUUID: "m1125",
            text: "",
            chatUUID: "c_p08_dup_abort",
            completenessState: .complete,
            abortReason: .userStopped
        )
        ProtobufWireWriter.appendVarintField(41, ChatMessageAbortReason.responseFailed.rawValue, to: &dupAbortProto)
        try fixture.insertRawAssistantProto(
            pk: 1125,
            opt: 1,
            chatUUID: "c_p08_dup_abort",
            index: 1,
            messageUUID: "m1125",
            proto: dupAbortProto
        )
        let dupAbortRead = fixture.decryptor.readLatestReply(chatUUID: "c_p08_dup_abort", afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let dupAbortSnap) = dupAbortRead else {
            TestLog.fail("expected decrypt for duplicate f41")
            return
        }
        XCTAssertEqual(dupAbortSnap.resultEvidence, .unknown)

        // Latest goal failed (f31.f5 = 3) with f32=2 + f9 delivered -> .failed
        let chatGoalFail = "c_p08_goal_fail"
        try fixture.insertRawAssistantProto(
            pk: 1126,
            opt: 1,
            chatUUID: chatGoalFail,
            index: 1,
            messageUUID: "m1126",
            proto: ChatMessageProto.encodeForTesting(
                messageUUID: "m1126",
                text: "Partial text",
                chatUUID: chatGoalFail,
                completenessState: .complete,
                deliveryStatus: .delivered(messageIndex: 1),
                remyProcessingStates: [
                    ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .failed),
                ]
            )
        )
        let goalFailRead = fixture.decryptor.readLatestReply(chatUUID: chatGoalFail, afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let goalFailSnap) = goalFailRead else {
            TestLog.fail("expected decrypt for goal failed")
            return
        }
        XCTAssertEqual(goalFailSnap.resultEvidence, .failed)
        XCTAssertEqual(goalFailSnap.completionSignal, .unknown)

        // Direct combine: same (pk, opt) conflicting states -> .unknown
        let conflictA = makeCachedRow(pk: 90)
        var conflictB = makeCachedRow(pk: 90)
        conflictB.hasDeliveryFailure = true
        conflictB.resultEvidence = .failed
        let samePKConflict = DBReplySnapshotCombiner.combine([conflictA, conflictB])
        XCTAssertEqual(samePKConflict.resultEvidence, .unknown)
    }

    func testResultEvidenceRetryableAndRecoveryRules() throws {
        let secret = "SENTINEL_RETRY_MSG"
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        // Retryable unrecovered -> .retrying (even with f32=2 and trailing empty row)
        let chatRetry = "c_p08_retrying"
        try fixture.insertRawAssistantProto(
            pk: 1130,
            opt: 1,
            chatUUID: chatRetry,
            index: 1,
            messageUUID: "m1130",
            proto: ChatMessageProto.encodeForTesting(
                messageUUID: "m1130",
                text: "Working",
                chatUUID: chatRetry,
                completenessState: .complete,
                deliveryStatus: .failed(message: secret, retryable: true, isAuthError: false),
                messageTree: ChatMessageProto.encodeActionCardBlockForTesting(
                    cardID: "http://googleusercontent.com/action_card_content/retry_card",
                    title: "Allow",
                    body: "Body",
                    allowLabel: "Allow",
                    denyLabel: "Deny"
                ),
                remyProcessingStates: [
                    ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .blocked),
                ]
            )
        )
        try fixture.insertRawAssistantProto(
            pk: 1131,
            opt: 1,
            chatUUID: chatRetry,
            index: 2,
            messageUUID: "m1131",
            proto: ChatMessageProto.encodeForTesting(
                messageUUID: "m1131",
                text: "",
                chatUUID: chatRetry,
                completenessState: .complete
            )
        )
        let retryRead = fixture.decryptor.readLatestReply(chatUUID: chatRetry, afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let retrySnap) = retryRead else {
            TestLog.fail("expected decrypt for retrying")
            return
        }
        XCTAssertEqual(retrySnap.resultEvidence, .retrying)
        XCTAssertEqual(retrySnap.completionSignal, .streaming)
        XCTAssertNil(retrySnap.pendingActionCard)
        XCTAssertFalse(retrySnap.diagnosticSummary.contains(secret))
        var retryState = TurnReplyState()
        let retryObs = DBTurnCoordinator.observation(state: &retryState, result: retryRead, log: { _ in })
        XCTAssertEqual(retryObs.resultEvidence, .retrying)
        XCTAssertNil(retryObs.error)
        XCTAssertNil(retryObs.approval)
        XCTAssertTrue(retryObs.blocksFinish)
        XCTAssertTrue(retryObs.stopVisible)

        // Held observation after failure keeps .failed and suppresses approval.
        let heldFail = DBTurnCoordinator.observation(state: &retryState, result: .noNewRow(), log: { _ in })
        XCTAssertEqual(heldFail.origin, .heldAfterAssistant)
        XCTAssertEqual(heldFail.resultEvidence, .retrying)
        XCTAssertNil(heldFail.approval)

        // Same PK increasing opt recovers failure cleanly in SQLite fixture.
        let chatOptRecover = "c_p08_opt_recover"
        try fixture.insertRawAssistantProto(
            pk: 1132,
            opt: 1,
            chatUUID: chatOptRecover,
            index: 1,
            messageUUID: "m1132",
            proto: ChatMessageProto.encodeForTesting(
                messageUUID: "m1132",
                text: "",
                chatUUID: chatOptRecover,
                completenessState: .complete,
                deliveryStatus: .failed(message: secret, retryable: false, isAuthError: false)
            )
        )
        let beforeRecover = fixture.decryptor.readLatestReply(chatUUID: chatOptRecover, afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let beforeSnap) = beforeRecover else {
            TestLog.fail("expected beforeRecover decrypt")
            return
        }
        XCTAssertEqual(beforeSnap.resultEvidence, .failed)

        try fixture.insertRawAssistantProto(
            pk: 1132,
            opt: 2,
            chatUUID: chatOptRecover,
            index: 1,
            messageUUID: "m1132",
            proto: ChatMessageProto.encodeForTesting(
                messageUUID: "m1132",
                text: "Recovered reply",
                chatUUID: chatOptRecover,
                completenessState: .complete,
                deliveryStatus: .delivered(messageIndex: 1),
                remyProcessingStates: [
                    ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .done, isTaskComplete: true),
                ]
            ),
            updateExisting: true
        )
        let afterRecover = fixture.decryptor.readLatestReply(chatUUID: chatOptRecover, afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let afterSnap) = afterRecover else {
            TestLog.fail("expected afterRecover decrypt")
            return
        }
        XCTAssertEqual(afterSnap.resultEvidence, .none)
        XCTAssertEqual(afterSnap.completionSignal, .complete)
        XCTAssertFalse(afterSnap.hasDeliveryFailure)
        var recState = TurnReplyState()
        let recObs = DBTurnCoordinator.observation(state: &recState, result: afterRecover, log: { _ in })
        XCTAssertEqual(recObs.resultEvidence, .none)
        XCTAssertNil(recObs.error)

        // Same-turn successor explicit task success clears prior hard failure.
        let chatSuccRecover = "c_p08_succ_recover"
        try fixture.insertRawAssistantProto(
            pk: 1133,
            opt: 1,
            chatUUID: chatSuccRecover,
            index: 1,
            messageUUID: "m1133",
            proto: ChatMessageProto.encodeForTesting(
                messageUUID: "m1133",
                text: "",
                chatUUID: chatSuccRecover,
                completenessState: .complete,
                deliveryStatus: .failed(message: secret, retryable: false, isAuthError: false),
                turnPairUserUUID: "u_p08_turn"
            )
        )
        try fixture.insertRawAssistantProto(
            pk: 1134,
            opt: 1,
            chatUUID: chatSuccRecover,
            index: 2,
            messageUUID: "m1134",
            proto: ChatMessageProto.encodeForTesting(
                messageUUID: "m1134",
                text: "Recovered on successor row",
                chatUUID: chatSuccRecover,
                completenessState: .complete,
                deliveryStatus: .delivered(messageIndex: 2),
                remyProcessingStates: [
                    ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .done, isTaskComplete: true),
                ],
                turnPairUserUUID: "u_p08_turn"
            )
        )
        let succRead = fixture.decryptor.readLatestReply(chatUUID: chatSuccRecover, afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let succSnap) = succRead else {
            TestLog.fail("expected succRead decrypt")
            return
        }
        XCTAssertEqual(succSnap.resultEvidence, .none)
        XCTAssertFalse(succSnap.hasDeliveryFailure)
        XCTAssertEqual(succSnap.completionSignal, .complete)

        // Content-only / f9 delivered successor without task success does NOT clear hard failure.
        let chatNoClear = "c_p08_no_clear"
        try fixture.insertRawAssistantProto(
            pk: 1135,
            opt: 1,
            chatUUID: chatNoClear,
            index: 1,
            messageUUID: "m1135",
            proto: ChatMessageProto.encodeForTesting(
                messageUUID: "m1135",
                text: "",
                chatUUID: chatNoClear,
                completenessState: .complete,
                deliveryStatus: .failed(message: secret, retryable: false, isAuthError: false),
                turnPairUserUUID: "u_p08_turn2"
            )
        )
        try fixture.insertRawAssistantProto(
            pk: 1136,
            opt: 1,
            chatUUID: chatNoClear,
            index: 2,
            messageUUID: "m1136",
            proto: ChatMessageProto.encodeForTesting(
                messageUUID: "m1136",
                text: "Appended text only",
                chatUUID: chatNoClear,
                completenessState: .complete,
                deliveryStatus: .delivered(messageIndex: 2),
                turnPairUserUUID: "u_p08_turn2"
            )
        )
        let noClearRead = fixture.decryptor.readLatestReply(chatUUID: chatNoClear, afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let noClearSnap) = noClearRead else {
            TestLog.fail("expected noClearRead decrypt")
            return
        }
        XCTAssertEqual(noClearSnap.resultEvidence, .failed)
        XCTAssertEqual(noClearSnap.completionSignal, .unknown)

        // Cross-turn success (mismatched turnPairUserUUID) must NOT clear failure -> .unknown.
        var wrongTurnFail = makeCachedRow(pk: 91)
        wrongTurnFail.turnPairUserUUID = "u_turn_a"
        wrongTurnFail.hasDeliveryFailure = true
        wrongTurnFail.deliveryFailureRetryable = false
        wrongTurnFail.resultEvidence = .failed
        var wrongTurnSuccess = makeCachedRow(pk: 92)
        wrongTurnSuccess.turnPairUserUUID = "u_turn_b"
        wrongTurnSuccess.goalStatus = .done
        wrongTurnSuccess.remyTaskComplete = true
        let wrongTurnCombined = DBReplySnapshotCombiner.combine([wrongTurnFail, wrongTurnSuccess])
        XCTAssertEqual(wrongTurnCombined.resultEvidence, .unknown)
    }

    func testMissingGeneratedImageF21ErrorVsPending() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        // Pending image does NOT set missingGeneratedImage.
        let pendingTree = ChatMessageProto.encodeImageGenerationBlockForTesting(images: [
            (
                imageURL: "https://img.example/pending.png",
                downloadURL: nil,
                hasError: false,
                isPending: true,
                prompt: "pending",
                widthPx: nil,
                heightPx: nil,
                inlineBytes: nil
            ),
        ])
        let chatPending = "c_p08_img_pending"
        try fixture.insertRawAssistantProto(
            pk: 1140,
            opt: 1,
            chatUUID: chatPending,
            index: 1,
            messageUUID: "m1140",
            proto: ChatMessageProto.encodeForTesting(
                messageUUID: "m1140",
                text: "Generating...",
                chatUUID: chatPending,
                completenessState: .partial,
                messageTree: pendingTree
            )
        )
        let pendingRead = fixture.decryptor.readLatestReply(chatUUID: chatPending, afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let pendingSnap) = pendingRead else {
            TestLog.fail("expected pending image decrypt")
            return
        }
        XCTAssertFalse(pendingSnap.missingGeneratedImage)
        XCTAssertTrue(pendingSnap.diagnosticSummary.contains("missImg=0"))
        var ps = TurnReplyState()
        let po = DBTurnCoordinator.observation(state: &ps, result: pendingRead, log: { _ in })
        XCTAssertFalse(po.missingGeneratedImage)

        // Explicit f21 has_error sets missingGeneratedImage = true.
        let errorTree = ChatMessageProto.encodeImageGenerationBlockForTesting(images: [
            (
                imageURL: "https://img.example/err.png",
                downloadURL: nil,
                hasError: true,
                isPending: false,
                prompt: "err",
                widthPx: nil,
                heightPx: nil,
                inlineBytes: nil
            ),
        ])
        let chatErr = "c_p08_img_err"
        try fixture.insertRawAssistantProto(
            pk: 1141,
            opt: 1,
            chatUUID: chatErr,
            index: 1,
            messageUUID: "m1141",
            proto: ChatMessageProto.encodeForTesting(
                messageUUID: "m1141",
                text: "Done",
                chatUUID: chatErr,
                completenessState: .complete,
                messageTree: errorTree
            )
        )
        let errRead = fixture.decryptor.readLatestReply(chatUUID: chatErr, afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let errSnap) = errRead else {
            TestLog.fail("expected error image decrypt")
            return
        }
        XCTAssertTrue(errSnap.missingGeneratedImage)
        XCTAssertEqual(errSnap.resultEvidence, .none)
        XCTAssertTrue(errSnap.diagnosticSummary.contains("missImg=1"))
        var es = TurnReplyState()
        let eo = DBTurnCoordinator.observation(state: &es, result: errRead, log: { _ in })
        XCTAssertTrue(eo.missingGeneratedImage)

        // Multi-row: trailing text-only row preserves missingGeneratedImage.
        try fixture.insertRawAssistantProto(
            pk: 1142,
            opt: 1,
            chatUUID: chatErr,
            index: 2,
            messageUUID: "m1142",
            proto: ChatMessageProto.encodeForTesting(
                messageUUID: "m1142",
                text: "More text",
                chatUUID: chatErr,
                completenessState: .complete
            )
        )
        let multiImgRead = fixture.decryptor.readLatestReply(chatUUID: chatErr, afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let multiImgSnap) = multiImgRead else {
            TestLog.fail("expected multiImgRead decrypt")
            return
        }
        XCTAssertTrue(multiImgSnap.missingGeneratedImage)

        // Same PK opt bump with valid image clears missingGeneratedImage (both multi-row and single-row).
        let okTree = ChatMessageProto.encodeImageGenerationBlockForTesting(images: [
            (
                imageURL: "https://img.example/final.png",
                downloadURL: nil,
                hasError: false,
                isPending: false,
                prompt: "final",
                widthPx: 512,
                heightPx: 512,
                inlineBytes: nil
            ),
        ])
        try fixture.insertRawAssistantProto(
            pk: 1141,
            opt: 2,
            chatUUID: chatErr,
            index: 1,
            messageUUID: "m1141",
            proto: ChatMessageProto.encodeForTesting(
                messageUUID: "m1141",
                text: "Done",
                chatUUID: chatErr,
                completenessState: .complete,
                messageTree: okTree
            ),
            updateExisting: true
        )
        let clearedMultiImgRead = fixture.decryptor.readLatestReply(chatUUID: chatErr, afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let clearedMultiImgSnap) = clearedMultiImgRead else {
            TestLog.fail("expected clearedMultiImgRead decrypt")
            return
        }
        XCTAssertFalse(clearedMultiImgSnap.missingGeneratedImage)
        XCTAssertEqual(clearedMultiImgSnap.generatedImages.count, 1)
        let chatErrOptClear = "c_p08_img_opt_clear"
        try fixture.insertRawAssistantProto(
            pk: 1143,
            opt: 1,
            chatUUID: chatErrOptClear,
            index: 1,
            messageUUID: "m1143",
            proto: ChatMessageProto.encodeForTesting(
                messageUUID: "m1143",
                text: "",
                chatUUID: chatErrOptClear,
                completenessState: .partial,
                messageTree: errorTree
            )
        )
        try fixture.insertRawAssistantProto(
            pk: 1143,
            opt: 2,
            chatUUID: chatErrOptClear,
            index: 1,
            messageUUID: "m1143",
            proto: ChatMessageProto.encodeForTesting(
                messageUUID: "m1143",
                text: "Now ready",
                chatUUID: chatErrOptClear,
                completenessState: .complete,
                messageTree: okTree
            ),
            updateExisting: true
        )
        let clearedImgRead = fixture.decryptor.readLatestReply(chatUUID: chatErrOptClear, afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let clearedImgSnap) = clearedImgRead else {
            TestLog.fail("expected clearedImgRead decrypt")
            return
        }
        XCTAssertFalse(clearedImgSnap.missingGeneratedImage)
        XCTAssertEqual(clearedImgSnap.generatedImages.count, 1)
    }

    func testResultEvidenceTruncationAndSecretSentinel() throws {
        let secret = "SENTINEL_PRIVATE_F9_NEVER_LEAK_12345"
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        // Malformed/truncated nested f9 payload paired with private sentinel string.
        var badF9 = Data()
        var failedMsg = Data()
        ProtobufWireWriter.appendString(1, secret, to: &failedMsg)
        failedMsg.append(0x0B) // invalid wire type inside f9.f3 -> decode failure
        ProtobufWireWriter.appendBytes(3, failedMsg, to: &badF9)
        var proto = ChatMessageProto.encodeForTesting(
            messageUUID: "m1150",
            text: "Reply text",
            chatUUID: "c_p08_trunc_secret",
            completenessState: .complete,
            messageTree: ChatMessageProto.encodeActionCardBlockForTesting(
                cardID: "http://googleusercontent.com/action_card_content/trunc_card",
                title: "Allow",
                body: "Body",
                allowLabel: "Allow",
                denyLabel: "Deny"
            ),
            remyProcessingStates: [
                ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .blocked),
            ]
        )
        ProtobufWireWriter.appendBytes(9, badF9, to: &proto)
        try fixture.insertRawAssistantProto(
            pk: 1150,
            opt: 1,
            chatUUID: "c_p08_trunc_secret",
            index: 1,
            messageUUID: "m1150",
            proto: proto
        )

        var logged: [String] = []
        let read = fixture.decryptor.readLatestReply(chatUUID: "c_p08_trunc_secret", afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let snap) = read else {
            TestLog.fail("expected decrypt for truncated f9")
            return
        }
        XCTAssertEqual(snap.resultEvidence, .unknown)
        XCTAssertTrue(snap.controlPlaneTruncated)
        XCTAssertNil(snap.pendingActionCard)
        XCTAssertFalse(snap.diagnosticSummary.contains(secret))

        var state = TurnReplyState()
        let obs = DBTurnCoordinator.observation(state: &state, result: read, log: { logged.append($0) })
        XCTAssertEqual(obs.resultEvidence, .unknown)
        XCTAssertTrue(obs.controlPlaneTruncated)
        XCTAssertNil(obs.approval)
        XCTAssertNotNil(obs.error)
        XCTAssertFalse((obs.error ?? "").contains(secret))
        XCTAssertFalse((obs.dbDiagnostic ?? "").contains(secret))
        XCTAssertFalse(logged.joined(separator: "\n").contains(secret))

        let report = fixture.decryptor.checkDecrypt(chatUUID: "c_p08_trunc_secret", allowInteraction: false)
        XCTAssertTrue(report.ok)
        let reportJSON = String(data: try JSONSerialization.data(withJSONObject: report.jsonObject()), encoding: .utf8) ?? ""
        XCTAssertFalse(report.text().contains(secret))
        XCTAssertFalse(reportJSON.contains(secret))

        // Tree truncation with f32=2 + remyTaskComplete=true -> .unknown and blocks approval.
        var bigTree = Data()
        let dummyBlock = Data([0x0A, 0x00])
        for _ in 0..<(ChatMessageDecodeLimits.default.maxBlocksPerTree + 2) {
            ProtobufWireWriter.appendBytes(1, dummyBlock, to: &bigTree)
        }
        let chatTreeTrunc = "c_p08_tree_trunc"
        try fixture.insertRawAssistantProto(
            pk: 1151,
            opt: 1,
            chatUUID: chatTreeTrunc,
            index: 1,
            messageUUID: "m1151",
            proto: ChatMessageProto.encodeForTesting(
                messageUUID: "m1151",
                text: "Truncated",
                chatUUID: chatTreeTrunc,
                completenessState: .complete,
                messageTree: bigTree,
                remyProcessingStates: [
                    ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .done, isTaskComplete: true),
                ]
            )
        )
        let treeTruncRead = fixture.decryptor.readLatestReply(chatUUID: chatTreeTrunc, afterIndex: nil, excludingPK: nil)
        guard case .decrypted(let treeTruncSnap) = treeTruncRead else {
            TestLog.fail("expected treeTrunc decrypt")
            return
        }
        XCTAssertTrue(treeTruncSnap.controlPlaneTruncated)
        XCTAssertEqual(treeTruncSnap.resultEvidence, .unknown)
        var ts = TurnReplyState()
        let to = DBTurnCoordinator.observation(state: &ts, result: treeTruncRead, log: { _ in })
        XCTAssertEqual(to.resultEvidence, .unknown)
        XCTAssertNotNil(to.error)
        XCTAssertNil(to.approval)
        XCTAssertTrue(to.blocksFinish)
    }

    func testStopThirdTurnRequiredUserAfterBaselinePK() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let chat = "c_stop_third_turn"
        let start: UInt64 = 1_797_758_000
        try fixture.insertUser(pk: 1, chatUUID: chat, index: 1, messageUUID: "u1", text: "t1", timestamp: start - 300)
        try fixture.insertAssistant(pk: 2, opt: 1, chatUUID: chat, index: 2, text: "r1",
                                    completenessState: .complete, timestamp: start - 300, turnPairUserUUID: "u1")
        try fixture.insertUser(pk: 3, chatUUID: chat, index: 3, messageUUID: "u3", text: "t2", timestamp: start - 200)
        try fixture.insertAssistant(pk: 4, opt: 1, chatUUID: chat, index: 4, text: "r2",
                                    completenessState: .complete, timestamp: start - 200, turnPairUserUUID: "u3")
        try fixture.insertUser(pk: 5, chatUUID: chat, index: 5, messageUUID: "u5", text: "t3", timestamp: start)
        try fixture.insertAssistant(pk: 6, opt: 1, chatUUID: chat, index: 6, text: "streaming",
                                    timestamp: start + 1, turnPairUserUUID: "u5")
        let baseline = StopTurnBaseline(userPK: 3, assistantPK: 4, turnStartedAt: Double(start))
        XCTAssertEqual(StopConversationCoordinator.turnState(
            chatUUID: chat, chatStore: fixture.store, decryptor: fixture.decryptor, baseline: baseline), .active)
        let user5 = MessageMeta(pk: 5, opt: 1, isUser: true, messageIndex: 5, byteSize: 1, messageUUID: "u5", hasTaskArtifacts: false)
        let cleared = StopConversationCoordinator.confirmUnsettledCleared(
            chatUUID: chat, chatStore: fixture.store, decryptor: fixture.decryptor, baseline: baseline)
        XCTAssertFalse(cleared)
        try fixture.deleteRow(pk: 6)
        try fixture.insertAssistant(pk: 6, opt: 2, chatUUID: chat, index: 6, text: "done",
                                    completenessState: .complete, timestamp: start + 2, turnPairUserUUID: "u5")
        XCTAssertEqual(StopConversationCoordinator.turnState(
            chatUUID: chat, chatStore: fixture.store, decryptor: fixture.decryptor, baseline: baseline), .terminal)
        XCTAssertTrue(StopConversationCoordinator.confirmUnsettledCleared(
            chatUUID: chat, chatStore: fixture.store, decryptor: fixture.decryptor, baseline: baseline))
        try fixture.insertUser(pk: 7, chatUUID: chat, index: 7, messageUUID: "uComp", text: nil)
        XCTAssertEqual(StopConversationCoordinator.turnState(
            chatUUID: chat, chatStore: fixture.store, decryptor: fixture.decryptor, baseline: baseline), .unknown)
        _ = user5
    }

    func testClaimedUserUUIDDegradationRejectsConflictAssistant() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let chat = "c_uuid_floor"
        let nowSec = UInt64(Date().timeIntervalSince1970)
        try fixture.insertUser(pk: 1, chatUUID: chat, index: 1, messageUUID: "u1", text: "old", timestamp: nowSec - 60)
        try fixture.insertAssistant(pk: 2, opt: 1, chatUUID: chat, index: 2, text: "old-reply", turnPairUserUUID: "u1")
        try fixture.insertUser(pk: 3, chatUUID: chat, index: 3, messageUUID: "uA", text: "prompt-A", timestamp: nowSec)
        try fixture.insertAssistant(pk: 4, opt: 1, chatUUID: chat, index: 4, text: "reply-A", turnPairUserUUID: "uA")
        let claimed = MessageMeta(pk: 3, opt: 1, isUser: true, messageIndex: 3, byteSize: 1, messageUUID: "uA", hasTaskArtifacts: false)
        try fixture.deleteRow(pk: 3)
        try fixture.insertUser(pk: 3, chatUUID: chat, index: 3, messageUUID: "", text: "prompt-A", timestamp: nowSec)
        try fixture.execOn(path: fixture.path, "UPDATE ZCHATMESSAGESTOREDMODEL SET Z_OPT = 2, ZMESSAGEUUID = '' WHERE Z_PK = 3;")
        try fixture.insertAssistant(pk: 5, opt: 1, chatUUID: chat, index: 5, text: "reply-B", turnPairUserUUID: "uB")
        let result = fixture.decryptor.readLatestReply(
            chatUUID: chat,
            afterIndex: 2,
            excludingPK: 2,
            afterUserIndex: nil,
            excludingUserPK: 1,
            requireNewUserRow: true,
            turnStartedAt: Double(nowSec - 1),
            requiredUser: claimed
        )
        switch result {
        case .decrypted(let snap):
            XCTAssertEqual(snap.markdown, "reply-A", "must not deliver assistant paired to uB")
            XCTAssertFalse(snap.markdown.contains("reply-B"))
        case .noNewRow:
            break
        default:
            TestLog.fail("expected no reply-B delivery, got \(result)")
        }
    }

    func testReadLatestReplyWithClaimRejectsCompetingUserRow() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let chat = "c_p01_claim_user"
        let nowSec = UInt64(Date().timeIntervalSince1970)
        // Baseline before turn A: user 1, assistant 2.
        try fixture.insertUser(pk: 1, chatUUID: chat, index: 1, messageUUID: "u1", text: "old", timestamp: nowSec - 120)
        try fixture.insertAssistant(pk: 2, opt: 1, chatUUID: chat, index: 2, text: "old-reply", turnPairUserUUID: "u1")

        // First read with both A (pk=3) and competing B (pk=4) already present must fail ambiguous.
        try fixture.insertUser(pk: 3, chatUUID: chat, index: 3, messageUUID: "uA", text: "prompt-A", timestamp: nowSec)
        try fixture.insertAssistant(pk: 4, opt: 1, chatUUID: chat, index: 4, text: "reply-A", turnPairUserUUID: "uA")
        let firstClaim = fixture.decryptor.readLatestReplyWithClaim(
            chatUUID: chat,
            afterIndex: 2,
            excludingPK: 2,
            afterUserIndex: 1,
            excludingUserPK: 1,
            requireNewUserRow: true,
            turnStartedAt: Double(nowSec - 1),
            enforceUniqueNewUser: true
        )
        guard case .decrypted(let snapA) = firstClaim.result,
              let claimedA = firstClaim.claimedUser else {
            TestLog.fail("expected unique claim of user A, got \(firstClaim.result)")
            return
        }
        XCTAssertEqual(claimedA.pk, 3)
        XCTAssertEqual(claimedA.messageUUID, "uA")
        XCTAssertEqual(snapA.markdown, "reply-A")

        // Insert competing user B with NULL ciphertext (not yet flushed): must still reject as ambiguous!
        try fixture.insertUser(pk: 5, chatUUID: chat, index: 5, messageUUID: "uB", text: nil)
        let withNullB = fixture.decryptor.readLatestReplyWithClaim(
            chatUUID: chat,
            afterIndex: 2,
            excludingPK: 2,
            afterUserIndex: 1,
            excludingUserPK: 1,
            requireNewUserRow: true,
            turnStartedAt: Double(nowSec - 1),
            requiredUser: claimedA,
            enforceUniqueNewUser: true
        )
        guard case .hardFailure(let errNullB) = withNullB.result else {
            TestLog.fail("expected ambiguous hardFailure when null-ciphertext user B arrives, got \(withNullB.result)")
            return
        }
        XCTAssertEqual(errNullB, TurnDBDiagnostics.ambiguousUserRow)

        // Replace with encrypted user B + matching assistant B: must still fail ambiguous (never leak reply-B).
        try fixture.deleteRow(pk: 5)
        try fixture.insertUser(pk: 6, chatUUID: chat, index: 5, messageUUID: "uB2", text: "prompt-B", timestamp: nowSec + 1)
        try fixture.insertAssistant(pk: 7, opt: 1, chatUUID: chat, index: 6, text: "reply-B", turnPairUserUUID: "uB2")
        let withEncB = fixture.decryptor.readLatestReplyWithClaim(
            chatUUID: chat,
            afterIndex: 2,
            excludingPK: 2,
            afterUserIndex: 1,
            excludingUserPK: 1,
            requireNewUserRow: true,
            turnStartedAt: Double(nowSec - 1),
            requiredUser: claimedA,
            enforceUniqueNewUser: true
        )
        guard case .hardFailure(let errEncB) = withEncB.result else {
            TestLog.fail("expected ambiguous hardFailure when encrypted user B arrives, got \(withEncB.result)")
            return
        }
        XCTAssertEqual(errEncB, TurnDBDiagnostics.ambiguousUserRow)

        // Initial unclaimed read seeing both A and B must also fail ambiguous instead of picking B.
        let unclaimedDual = fixture.decryptor.readLatestReplyWithClaim(
            chatUUID: chat,
            afterIndex: 2,
            excludingPK: 2,
            afterUserIndex: 1,
            excludingUserPK: 1,
            requireNewUserRow: true,
            turnStartedAt: Double(nowSec - 1),
            enforceUniqueNewUser: true
        )
        guard case .hardFailure(let errDual) = unclaimedDual.result else {
            TestLog.fail("expected ambiguous hardFailure on unclaimed A+B read, got \(unclaimedDual.result)")
            return
        }
        XCTAssertEqual(errDual, TurnDBDiagnostics.ambiguousUserRow)

        // Error grace tracker must bypass grace and refuse to Stop B on ambiguousUserRow.
        var grace = TurnErrorGraceTracker(graceInterval: 15)
        let eval = grace.evaluate(diagnostic: TurnDBDiagnostics.ambiguousUserRow)
        XCTAssertTrue(eval.shouldFail)
        XCTAssertFalse(eval.shouldStopConversation)
    }

    private func makeCachedRow(
        pk: Int64,
        remyDisplayTruncated: Bool = false,
        toolCallsDisplayTruncated: Bool = false,
        topLevelFieldsTruncated: Bool = false
    ) -> CachedDecodedRow {
        CachedDecodedRow(
            chatUUID: "c_combine",
            pk: pk,
            opt: 1,
            messageIndex: Int(pk),
            byteSize: 10,
            hasTaskArtifacts: false,
            text: "answer-\(pk)",
            normalizedText: "answer-\(pk)",
            activityBlockCount: 1,
            thoughtField19Count: 0,
            thoughtField21Count: 0,
            topLevelVarints: [:],
            keyVersion: 1,
            cipherBytes: 10,
            plainBytes: 10,
            thoughtLines: [],
            completionSignal: .complete,
            completenessLabel: "complete",
            segmentLabel: "final",
            wasStopped: false,
            abortReasonLabel: "unspecified",
            deliveryStatusLabel: "unspecified",
            deliveryStatusCode: nil,
            hasDeliveryFailure: false,
            deliveryFailureRetryable: false,
            hasNonUserAbort: false,
            waitingForUser: false,
            hasToolConsentBlock: false,
            hasElicitationsBlock: false,
            goalStatusLabel: "done",
            modelName: "Neon",
            remyDisplayTruncated: remyDisplayTruncated,
            toolCallsDisplayTruncated: toolCallsDisplayTruncated,
            topLevelFieldsTruncated: topLevelFieldsTruncated
        )
    }

    private func createEmptyStore(at path: String) throws {
        var db: OpaquePointer?
        let openCode = sqlite3_open(path, &db)
        guard openCode == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            throw NSError(domain: "DBReplySourceTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "sqlite3_open failed"])
        }
        defer { sqlite3_close(db) }
        let sql = """
        PRAGMA journal_mode=WAL;
        CREATE TABLE ZCHATINFOSTOREDMODEL (
          ZCHATUUID TEXT,
          ZROBINCONVERSATIONID TEXT,
          ZENCRYPTEDPROTOBYTES BLOB
        );
        CREATE TABLE ZCHATMESSAGESTOREDMODEL (
          Z_PK INTEGER PRIMARY KEY,
          Z_OPT INTEGER,
          ZCHATUUID TEXT,
          ZISUSERTURN INTEGER,
          ZMESSAGEINDEX INTEGER,
          ZBYTESIZE INTEGER,
          ZMESSAGEUUID TEXT,
          ZHASTASKARTIFACTS INTEGER,
          ZENCRYPTEDPROTOBYTES BLOB
        );
        """
        let code = sqlite3_exec(db, sql, nil, nil, nil)
        guard code == SQLITE_OK else {
            throw NSError(domain: "DBReplySourceTests", code: 2, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
    }
}

private func hexLiteral(_ data: Data) -> String {
    "X'" + data.map { String(format: "%02X", $0) }.joined() + "'"
}
