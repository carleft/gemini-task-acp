import Foundation

final class P14RemediationTests {
    func runAll() throws {
        try testAdmissionBlocksSidecarOnlySibling()
        try testGCSkipsSidecarOnlyUnsettledGroup()
        try testShorterPrefixBlocksEarlyFinishThroughEngine()
        try testRegistryRejectsOversizedPublish()
        try testSidecarRejectsOversizedPublish()
        try testRecoverTurnRefusesConflictingSidecarSibling()
        try testHeldReplayDoesNotPromoteShorterPrefix()
        try testRetryResetsShorterPrefixPromotion()
        testErrorGraceResetBlocksEarlyShorterPrefixPromotion()
    }

    private func testAdmissionBlocksSidecarOnlySibling() {
        let chat = "chat-sidecar-only"
        let rows = [
            SessionRecord(
                sessionId: "b", chatUUID: chat, cwd: "/tmp", model: "Neon", title: "",
                createdAt: 1, updatedAt: 1, turnCount: 1
            ),
        ]
        let marker = UnsettledTurnMarker(
            chatUUID: chat, storeDevice: 1, storeInode: 2, userPK: 1, assistantPK: 2,
            registeredAt: 3, kind: .persistenceFailed
        )
        let fallback = ["a": marker]
        let status = TurnIsolationCoordinator.admissionStatus(
            sessionId: "b",
            record: rows[0],
            rows: rows,
            fallbackBySession: fallback
        )
        guard case .blockedUnsettled(let sid) = status else {
            return XCTFail("expected sidecar-only sibling to block admission")
        }
        XCTAssertEqual(sid, "a")
    }

    private func testGCSkipsSidecarOnlyUnsettledGroup() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("p14-gc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SessionStore(directory: dir, environment: [:])
        let chat = "eligible-chat"
        var delegated = SessionRecord(
            sessionId: "gc-s", chatUUID: chat, cwd: "/tmp", model: "Neon", title: "",
            createdAt: 1, updatedAt: 0, turnCount: 0, clientKind: .t3Delegated, closedAt: 0
        )
        XCTAssertEqual(store.upsert(delegated), .written)
        let marker = UnsettledTurnMarker(
            chatUUID: chat, storeDevice: 1, storeInode: 2, userPK: 1, assistantPK: 2,
            registeredAt: 3, kind: .maybeSent
        )
        XCTAssertTrue(PendingTurnIsolationStore(directory: dir).upsert(sessionId: "ghost", marker: marker))
        var deleted: [String] = []
        let summary = GCChatsCommand.execute(
            options: GCChatsOptions(apply: true, all: true, olderThan: 0),
            sessions: store,
            now: 10_000,
            chatExists: { _ in true },
            deleteChat: { id in
                deleted.append(id)
                return true
            }
        )
        XCTAssertEqual(deleted, [])
        XCTAssertGreaterThan(summary.skippedNonDelegatedCount, 0)
        XCTAssertNotNil(store.get("gc-s"))
    }

    private func testShorterPrefixBlocksEarlyFinishThroughEngine() {
        let engine = TurnEngine(thoughtPrefix: "p14", dbSettle: 0.15, dbCompleteSettle: 0.15, unresolvedConsentGrace: 1)
        let long = "Alpha line " + String(repeating: "detail ", count: 30)
        let short = "Alpha line"
        func sample(_ text: String, now: Double) -> TurnObservation {
            TurnObservation(
                markdown: text,
                stopVisible: false,
                byteSize: text.utf8.count,
                replyFromDB: true,
                dbCompletion: .complete
            )
        }
        var obs = 0
        obs += 1
        _ = engine.process(TurnEngineInput(observation: sample(long, now: 0), obsSeq: obs, now: 0))
        var promotedAt = 0
        for i in 1...StreamingDiffEngine.shorterPrefixStableThreshold {
            let t = Double(i) * 0.2
            obs += 1
            let out = engine.process(
                TurnEngineInput(observation: sample(short, now: t), obsSeq: obs, now: t)
            )
            if i < 3 {
                XCTAssertFalse(out.readyToFinish, "observation \(i) must not finish early")
                XCTAssertTrue(out.needsReconcile || out.update.pendingShorterPrefix)
            }
            if out.update.emitted == short {
                promotedAt = i
            }
        }
        XCTAssertEqual(promotedAt, StreamingDiffEngine.shorterPrefixStableThreshold)
        for t in [1.2, 1.4, 1.6] {
            obs += 1
            _ = engine.process(TurnEngineInput(observation: sample(short, now: t), obsSeq: obs, now: t))
        }
        obs += 1
        let finished = engine.finish(
            TurnEngineInput(
                observation: sample(short, now: 1.8),
                obsSeq: obs,
                now: 2.0,
                commitFinal: true
            )
        )
        XCTAssertTrue(finished.readyToFinish)
        XCTAssertEqual(finished.update.emitted, short)
    }

    private func testRegistryRejectsOversizedPublish() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("p14-reg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SessionStore(directory: dir, environment: [:])
        let bigTitle = String(repeating: "x", count: 17 * 1024 * 1024)
        let record = SessionRecord(
            sessionId: "big", chatUUID: "", cwd: "/tmp", model: "Neon", title: bigTitle,
            createdAt: 1, updatedAt: 1, turnCount: 0
        )
        if case .failed = store.upsert(record) {} else {
            XCTFail("oversized registry write must fail")
        }
        XCTAssertNil(store.get("big"))
    }

    private func testSidecarRejectsOversizedPublish() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("p14-side-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PendingTurnIsolationStore(directory: dir)
        var rejected = false
        for index in 0..<2_000 {
            let marker = UnsettledTurnMarker(
                chatUUID: "c-\(index)-" + String(repeating: "x", count: 200),
                storeDevice: 1, storeInode: 2, userPK: 1, assistantPK: 2,
                registeredAt: Double(index), kind: .maybeSent
            )
            if !store.upsert(sessionId: "s-\(index)", marker: marker) {
                rejected = true
                break
            }
        }
        XCTAssertTrue(rejected)
        let reread = PendingTurnIsolationStore(directory: dir)
        if case .loaded(let entries) = reread.loadResult() {
            XCTAssertTrue(entries.count < 2_000)
        }
    }

    private func testRecoverTurnRefusesConflictingSidecarSibling() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("p14-rec-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let env = ["GEMINI_TASK_ACP_STATE_DIR": dir.path, "HOME": dir.path]
        let sessions = SessionStore(directory: dir, environment: env)
        let chat = "shared-chat"
        let rowB = SessionRecord(
            sessionId: "b", chatUUID: chat, cwd: "/tmp", model: "Neon", title: "",
            createdAt: 1, updatedAt: 1, turnCount: 1
        )
        XCTAssertEqual(sessions.upsert(rowB), .written)
        let markerA = UnsettledTurnMarker(
            chatUUID: chat, storeDevice: 1, storeInode: 2, userPK: 1, assistantPK: 2, registeredAt: 1, kind: .maybeSent
        )
        let markerB = UnsettledTurnMarker(
            chatUUID: chat, storeDevice: 1, storeInode: 2, userPK: 3, assistantPK: 4, registeredAt: 2, kind: .stopUnconfirmed
        )
        XCTAssertTrue(PendingTurnIsolationStore(directory: dir).upsert(sessionId: "a", marker: markerA))
        XCTAssertTrue(PendingTurnIsolationStore(directory: dir).upsert(sessionId: "b", marker: markerB))
        let digest = PendingTurnIsolationStore.markerDigest(markerB)
        XCTAssertEqual(RecoverTurnCommand.run(["--session", "b", "--expect-marker", digest, "--apply"], environment: env), 1)
    }

    private func testHeldReplayDoesNotPromoteShorterPrefix() {
        let engine = TurnEngine(thoughtPrefix: "p14", dbSettle: 0.15, dbCompleteSettle: 0.15, unresolvedConsentGrace: 1)
        let long = "Alpha\nBeta tail"
        let short = "Alpha\n"
        func sample(_ text: String, held: Bool, seq: Int) -> TurnObservation {
            TurnObservation(
                markdown: text,
                stopVisible: false,
                byteSize: text.utf8.count,
                blocksFinish: held,
                replyFromDB: true,
                origin: held ? .heldAfterAssistant : .assistant,
                dbCompletion: .complete
            )
        }
        var obs = 0
        obs += 1
        _ = engine.process(TurnEngineInput(observation: sample(long, held: false, seq: obs), obsSeq: obs, now: 0))
        for i in 1...StreamingDiffEngine.shorterPrefixStableThreshold + 2 {
            obs += 1
            let out = engine.process(TurnEngineInput(observation: sample(short, held: true, seq: obs), obsSeq: obs, now: Double(i) * 0.2))
            XCTAssertFalse(out.readyToFinish, "held replay \(i) must not finish early")
            XCTAssertFalse(out.update.emitted == short, "held replay \(i) must not promote shorter prefix")
        }
    }

    private func testRetryResetsShorterPrefixPromotion() {
        let engine = TurnEngine(thoughtPrefix: "p14", dbSettle: 0.15, dbCompleteSettle: 0.15, unresolvedConsentGrace: 1)
        let long = "Alpha line " + String(repeating: "detail ", count: 30)
        let short = "Alpha line"
        func sample(_ text: String, retrying: Bool, seq: Int) -> TurnObservation {
            TurnObservation(
                markdown: text,
                stopVisible: false,
                byteSize: text.utf8.count,
                replyFromDB: true,
                dbCompletion: .complete,
                resultEvidence: retrying ? .retrying : .none
            )
        }
        var obs = 0
        obs += 1
        _ = engine.process(TurnEngineInput(observation: sample(long, retrying: false, seq: obs), obsSeq: obs, now: 0))
        for i in 1...4 {
            obs += 1
            _ = engine.process(TurnEngineInput(observation: sample(short, retrying: false, seq: obs), obsSeq: obs, now: Double(i) * 0.2))
        }
        engine.resetShorterPrefixEvidence()
        obs += 1
        let afterRetry = engine.process(
            TurnEngineInput(observation: sample(short, retrying: false, seq: obs), obsSeq: obs, now: 1.0)
        )
        XCTAssertFalse(afterRetry.readyToFinish)
        XCTAssertFalse(afterRetry.update.emitted == short)
    }

    private func testErrorGraceResetBlocksEarlyShorterPrefixPromotion() {
        let engine = TurnEngine(thoughtPrefix: "p14", dbSettle: 0.15, dbCompleteSettle: 0.15, unresolvedConsentGrace: 1)
        let long = "Alpha line " + String(repeating: "detail ", count: 30)
        let short = "Alpha line"
        func sample(_ text: String, seq: Int) -> TurnObservation {
            TurnObservation(
                markdown: text,
                stopVisible: false,
                byteSize: text.utf8.count,
                replyFromDB: true,
                dbCompletion: .complete
            )
        }
        var obs = 0
        obs += 1
        _ = engine.process(TurnEngineInput(observation: sample(long, seq: obs), obsSeq: obs, now: 0))
        for i in 1...4 {
            obs += 1
            let out = engine.process(
                TurnEngineInput(observation: sample(short, seq: obs), obsSeq: obs, now: Double(i) * 0.2)
            )
            XCTAssertFalse(out.readyToFinish, "shorter read \(i) must not finish after four accumulations pre-reset")
        }
        engine.resetShorterPrefixEvidence()
        obs += 1
        let afterSkippedGrace = engine.process(
            TurnEngineInput(observation: sample(short, seq: obs), obsSeq: obs, now: 1.0)
        )
        XCTAssertFalse(afterSkippedGrace.readyToFinish)
        XCTAssertNotEqual(afterSkippedGrace.update.emitted, short)
    }
}