import Darwin
import Foundation

/// Opt-in, default-OFF JSONL content tracer for one ACP turn.
/// When neither `GEMINI_TASK_ACP_TRACE_CONTENT` nor `<logDir>/trace-content.enabled`
/// is set, every method is a no-op and no files are created.
/// `TurnLog` stays metadata-only; this writer is the only place reply text is persisted.
final class TurnTrace {
    static let shared = TurnTrace()

    private let injectedLogDir: String?
    private let injectedTraceDir: String?
    private let injectedEnv: [String: String]?
    private let gate = NSLock()

    private(set) var started = Date()
    private(set) var turnId = ""
    var polls = 0
    var answerChunks = 0
    var thoughtChunks = 0
    var statusChunks = 0
    var reflows = 0
    var thoughtLen = 0
    var source = "db"
    var presenterDropCount = 0
    var toolCallChunkCount = 0
    var imageChunkCount = 0
    var dbImageCount = 0
    var maxToolCallCount = 0
    var emittedImageCount = 0

    private var enabled = false
    private var archivePath = ""
    private var lastTracePath = ""
    private var archiveFD: Int32 = -1
    private var lastTraceFD: Int32 = -1
    private var observationSeq = 0
    private var acpSeq = 0
    private var presenterSeq = 0
    private var clientAdapter = "generic"
    private var lastObservation: ObservationFingerprint?
    private var lastAnswer = ""
    private var lastThoughtText = ""
    private var lastThoughts: [String] = []
    private var lastSample: TurnObservation?
    private var lastDiff: DiffFingerprint?
    private var clientAnswer = ""
    private var clientThoughts = ""
    private var clientStatus = ""
    private var lastClientThoughtMessageId: String?
    private var lastClientStatusMessageId: String?
    private var thoughtChunkCount = 0
    private var statusChunkCount = 0
    private var answerChunkCount = 0
    private var reflowCount = 0
    private var seenThoughtLines: Set<String> = []
    private var thoughtOrderDrift = false

    init(
        logDir: String? = nil,
        traceDir: String? = nil,
        env: [String: String]? = nil
    ) {
        injectedLogDir = RuntimeConfig.cleaned(logDir)
        injectedTraceDir = RuntimeConfig.cleaned(traceDir)
        injectedEnv = env
    }

    deinit {
        closeFiles()
    }

    func elapsedMs() -> Int {
        max(0, Int((Date().timeIntervalSince(started) * 1000).rounded()))
    }

    /// Re-reads activation on every turn so T3 Code does not need to restart.
    func begin(
        sessionId: String,
        chatUUID: String,
        prompt: String,
        turnId: String,
        startedAt: Date = Date(),
        clientAdapter: String = "generic"
    ) {
        gate.lock()
        defer { gate.unlock() }
        closeFiles()
        resetTurnState()
        self.turnId = turnId
        self.clientAdapter = clientAdapter
        started = startedAt
        let env = currentEnv()
        guard let trigger = Self.activationTrigger(logDir: resolvedLogDir(env), env: env) else {
            enabled = false
            return
        }
        enabled = true
        let logDir = resolvedLogDir(env)
        let traceDir = resolvedTraceDir(env, logDir: logDir)
        lastTracePath = resolvedLastTracePath(env, logDir: logDir, traceDir: traceDir)
        let lastDir = (lastTracePath as NSString).deletingLastPathComponent
        let lastName = (lastTracePath as NSString).lastPathComponent

        if lastDir != traceDir {
            guard let lastParentFD = openWritableTraceDirFD(lastDir) else {
                enabled = false
                return
            }
            let validate = SecureFileSupport.openSingleLinkRegularFile(
                dirFD: lastParentFD,
                name: lastName,
                flags: O_WRONLY | O_CREAT,
                enforceMode0600: true
            )
            if validate.fd >= 0 {
                close(validate.fd)
            } else {
                close(lastParentFD)
                enabled = false
                return
            }
            close(lastParentFD)
        } else {
            guard let traceDirValidateFD = openWritableTraceDirFD(traceDir) else {
                enabled = false
                return
            }
            let validate = SecureFileSupport.openSingleLinkRegularFile(
                dirFD: traceDirValidateFD,
                name: lastName,
                flags: O_WRONLY | O_CREAT,
                enforceMode0600: true
            )
            if validate.fd >= 0 {
                close(validate.fd)
            } else {
                close(traceDirValidateFD)
                enabled = false
                return
            }
            close(traceDirValidateFD)
        }

        guard let traceDirFD = openWritableTraceDirFD(traceDir) else {
            enabled = false
            return
        }
        let shortId = Self.shortTurnId(turnId)
        let stamp = Self.archiveStamp(started)
        let archiveName = "\(stamp)-\(shortId).jsonl"
        archivePath = (traceDir as NSString).appendingPathComponent(archiveName)
        let archiveOpen = openat(
            traceDirFD,
            archiveName,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            0o600
        )
        guard archiveOpen >= 0 else {
            close(traceDirFD)
            archivePath = ""
            enabled = false
            return
        }
        _ = fchmod(archiveOpen, 0o600)
        archiveFD = archiveOpen

        let lastDirFD: Int32
        let closeLastDir: Bool
        if lastDir == traceDir {
            lastDirFD = traceDirFD
            closeLastDir = false
        } else {
            guard let opened = openWritableTraceDirFD(lastDir) else {
                _ = unlinkat(traceDirFD, archiveName, 0)
                archivePath = ""
                close(traceDirFD)
                closeFiles()
                enabled = false
                return
            }
            lastDirFD = opened
            closeLastDir = true
        }
        let lastOpen = SecureFileSupport.openSingleLinkRegularFile(
            dirFD: lastDirFD,
            name: lastName,
            flags: O_WRONLY | O_CREAT,
            enforceMode0600: true
        )
        if lastOpen.fd < 0 {
            if closeLastDir { close(lastDirFD) }
            _ = unlinkat(traceDirFD, archiveName, 0)
            archivePath = ""
            close(traceDirFD)
            closeFiles()
            enabled = false
            return
        }
        _ = ftruncate(lastOpen.fd, 0)
        lastTraceFD = lastOpen.fd
        if closeLastDir { close(lastDirFD) }
        close(traceDirFD)
        var payload: [String: Any] = commonFields(type: "turn_begin")
        payload["sessionId"] = sessionId
        payload["chatUUID"] = chatUUID
        payload["promptLen"] = prompt.count
        payload["promptPreview"] = Self.promptPreview(prompt)
        payload["traceTrigger"] = trigger
        payload["obsSeq"] = 0
        payload["clientAdapter"] = clientAdapter
        writeLocked(payload)
        pruneArchives(in: traceDir)
    }

    func recordObservation(_ sample: TurnObservation, obsSeq: Int) {
        gate.lock()
        defer { gate.unlock() }
        lastSample = sample
        source = Self.observationSource(sample)
        thoughtLen = max(thoughtLen, sample.thoughtText.count)
        guard enabled else { return }
        let fingerprint = ObservationFingerprint(sample)
        if let lastObservation, lastObservation == fingerprint { return }
        let previousAnswer = lastObservation == nil ? nil : lastAnswer
        let previousThought = lastObservation == nil ? nil : lastThoughtText
        observationSeq += 1
        lastObservation = fingerprint
        lastAnswer = sample.markdown
        lastThoughtText = sample.thoughtText
        lastThoughts = Self.thoughtLines(sample)
        if !lastThoughts.isEmpty {
            if Self.detectThoughtOrderDrift(thoughts: lastThoughts, seen: seenThoughtLines) {
                thoughtOrderDrift = true
            }
            for line in lastThoughts {
                seenThoughtLines.insert(line)
            }
        }
        var payload: [String: Any] = commonFields(type: "observation_change")
        payload["seq"] = observationSeq
        payload["source"] = Self.observationSource(sample)
        payload["stopVisible"] = sample.stopVisible
        payload["waitingForInput"] = sample.waitingForInput
        payload["approvalTitle"] = sample.approval?.title ?? NSNull()
        payload["answer"] = sample.markdown
        payload["answerLen"] = sample.markdown.count
        payload["answerChangeKind"] = Self.changeKind(previous: previousAnswer, current: sample.markdown)
        payload["thoughts"] = lastThoughts
        payload["thoughtText"] = sample.thoughtText
        payload["thoughtChangeKind"] = Self.changeKind(previous: previousThought, current: sample.thoughtText)
        payload["completionSignal"] = Self.completionSignal(sample)
        payload["deliveryStatus"] = sample.deliveryStatus.map { $0 as Any } ?? NSNull()
        payload["wasStopped"] = sample.wasStopped
        payload["abortReason"] = sample.abortReason ?? NSNull()
        payload["activityBlockCount"] = sample.activityBlockCount
        payload["operationCount"] = sample.operationCount
        payload["hasToolConsentBlock"] = sample.hasToolConsentBlock
        payload["hasTaskArtifacts"] = sample.hasTaskArtifacts
        payload["rowCount"] = sample.rowCount
        payload["latestRowPK"] = sample.latestRowPK.map { NSNumber(value: $0) } ?? NSNull()
        payload["unknownVarints"] = sample.unknownVarints ?? NSNull()
        payload["thoughtField21Count"] = sample.thoughtField21Count
        payload["obsSeq"] = obsSeq
        payload["remyStatusLines"] = sample.remyStatusLines
        payload["remyStatusCount"] = sample.remyStatusLines.count
        payload["toolCallCount"] = sample.remyToolCalls.count
        payload["generatedImageCount"] = sample.generatedImages.count
        payload["goalStatus"] = sample.goalStatus.label
        payload["hasElicitationsBlock"] = sample.hasElicitationsBlock
        payload["browserWaitingForUser"] = sample.browserWaitingForUser
        payload["remyTaskComplete"] = sample.remyTaskComplete
        payload["actionCards"] = sample.actionCards.count
        payload["pendingActionCard"] = sample.pendingActionCard == nil ? 0 : 1
        payload["f52"] = sample.followUpSuggestions?.items.count ?? 0
        payload["f61"] = sample.documentArtifacts.count
        payload["sources"] = sample.webSources.count
        payload["unkF19"] = Self.unhandledFieldToken(sample.unhandledMessageTreeFields)
        payload["dbDiagnostic"] = sample.dbDiagnostic ?? NSNull()
        dbImageCount = max(dbImageCount, sample.generatedImages.count)
        maxToolCallCount = max(maxToolCallCount, sample.remyToolCalls.count)
        writeLocked(payload)
    }

    func recordDiffDecision(stream: String, update: StreamUpdate, obsSeq: Int? = nil) {
        gate.lock()
        defer { gate.unlock() }
        guard enabled else { return }
        guard let kind = Self.diffKind(update) else { return }
        let heldTail = update.heldTail
        let fingerprint = DiffFingerprint(
            stream: stream,
            kind: kind,
            emittedLen: update.emitted.count,
            authoritativeLen: update.authoritative.count,
            heldTail: heldTail
        )
        if kind == "holdback", lastDiff == fingerprint { return }
        lastDiff = fingerprint
        var payload: [String: Any] = commonFields(type: "diff_decision")
        payload["stream"] = stream
        payload["kind"] = kind
        payload["emittedLen"] = update.emitted.count
        payload["authoritativeLen"] = update.authoritative.count
        payload["heldTail"] = heldTail
        payload["delta"] = update.delta
        payload["note"] = Self.diffNote(kind: kind, update: update)
        payload["obsSeq"] = obsSeq ?? (observationSeq > 0 ? observationSeq : 0)
        writeLocked(payload)
    }

    func recordEngineEvent(
        event: String,
        obsSeq: Int,
        fromPhase: String? = nil,
        toPhase: String? = nil,
        phase: String? = nil,
        reason: String? = nil,
        emittedLen: Int? = nil,
        authoritativeLen: Int? = nil,
        heldChars: Int? = nil,
        reflowed: Bool? = nil,
        flushedChars: Int? = nil
    ) {
        gate.lock()
        defer { gate.unlock() }
        guard enabled else { return }
        var payload: [String: Any] = commonFields(type: "engine_event")
        payload["obsSeq"] = obsSeq
        payload["event"] = event
        payload["fromPhase"] = fromPhase.map { $0 as Any } ?? NSNull()
        payload["toPhase"] = toPhase.map { $0 as Any } ?? NSNull()
        payload["phase"] = phase.map { $0 as Any } ?? NSNull()
        payload["reason"] = reason.map { $0 as Any } ?? NSNull()
        payload["emittedLen"] = emittedLen.map { $0 as Any } ?? NSNull()
        payload["authoritativeLen"] = authoritativeLen.map { $0 as Any } ?? NSNull()
        payload["heldChars"] = heldChars.map { $0 as Any } ?? NSNull()
        payload["reflowed"] = reflowed.map { $0 as Any } ?? NSNull()
        payload["flushedChars"] = flushedChars.map { $0 as Any } ?? NSNull()
        writeLocked(payload)
    }

    func recordPresenterDecision(_ decision: PresenterDecision, client: String) {
        gate.lock()
        defer { gate.unlock() }
        if decision.action == .drop {
            presenterDropCount += 1
        }
        guard enabled else { return }
        presenterSeq += 1
        var payload: [String: Any] = commonFields(type: "presenter_decision")
        payload["seq"] = presenterSeq
        payload["obsSeq"] = decision.obsSeq
        payload["client"] = client
        payload["stream"] = decision.stream.rawValue
        payload["action"] = decision.action.rawValue
        payload["reason"] = decision.reason
        payload["source"] = decision.source.map { $0.rawValue as Any } ?? NSNull()
        payload["messageId"] = decision.messageId
        payload["text"] = decision.text
        payload["textLen"] = decision.textLen
        payload["cumulativeLen"] = decision.cumulativeLen
        payload["reflowed"] = decision.reflowed
        if !decision.imageKey.isEmpty {
            payload["imageKey"] = decision.imageKey
        }
        writeLocked(payload)
    }

    func recordAcpSend(
        kind: String,
        text: String,
        reflowed: Bool = false,
        messageId: String? = nil,
        source: String? = nil,
        obsSeq: Int? = nil,
        cumulativeLen: Int? = nil
    ) {
        gate.lock()
        defer { gate.unlock() }
        if kind == "agent_message_chunk" {
            if Self.isAnswerBodySource(source) {
                clientAnswer += text
                answerChunkCount += 1
            } else if source == "image" {
                imageChunkCount += 1
                emittedImageCount += 1
            }
        } else if kind == "tool_call" || kind == "tool_call_update" {
            toolCallChunkCount += 1
        } else if kind == "agent_thought_chunk" {
            if source == "f31" {
                clientStatus = Self.appendClientChunk(
                    existing: clientStatus,
                    text: text,
                    messageId: messageId,
                    previousMessageId: lastClientStatusMessageId
                )
                lastClientStatusMessageId = messageId
                statusChunkCount += 1
            } else {
                clientThoughts = Self.appendClientChunk(
                    existing: clientThoughts,
                    text: text,
                    messageId: messageId,
                    previousMessageId: lastClientThoughtMessageId
                )
                lastClientThoughtMessageId = messageId
                thoughtChunkCount += 1
            }
        }
        if reflowed { reflowCount += 1 }
        guard enabled else { return }
        acpSeq += 1
        let cumulative: Int
        if let cumulativeLen {
            cumulative = cumulativeLen
        } else {
            switch kind {
            case "agent_message_chunk":
                cumulative = clientAnswer.count
            case "agent_thought_chunk":
                cumulative = source == "f31" ? clientStatus.count : clientThoughts.count
            default:
                cumulative = 0
            }
        }
        var payload: [String: Any] = commonFields(type: "acp_send")
        payload["seq"] = acpSeq
        payload["kind"] = kind
        payload["text"] = text
        payload["deltaLen"] = text.count
        payload["cumulativeLen"] = cumulative
        payload["reflowed"] = reflowed
        payload["messageId"] = messageId.map { $0 as Any } ?? NSNull()
        payload["obsSeq"] = obsSeq.map { $0 as Any } ?? NSNull()
        payload["source"] = source.map { $0 as Any } ?? NSNull()
        writeLocked(payload)
    }

    func recordToolCallSend(
        isUpdate: Bool,
        toolCallId: String,
        toolKind: String,
        status: String,
        obsSeq: Int
    ) {
        gate.lock()
        defer { gate.unlock() }
        toolCallChunkCount += 1
        guard enabled else { return }
        acpSeq += 1
        var payload: [String: Any] = commonFields(type: "acp_send")
        payload["seq"] = acpSeq
        payload["kind"] = isUpdate ? "tool_call_update" : "tool_call"
        payload["text"] = ""
        payload["deltaLen"] = 0
        payload["cumulativeLen"] = 0
        payload["reflowed"] = false
        payload["messageId"] = NSNull()
        payload["obsSeq"] = obsSeq
        payload["source"] = "f31_tool"
        payload["toolCallId"] = toolCallId
        payload["toolKind"] = toolKind
        payload["status"] = status
        payload["toolCallChunkCount"] = toolCallChunkCount
        writeLocked(payload)
    }

    func recordImageSend(
        renderMode: String,
        mimeType: String?,
        byteSize: Int,
        imageKey: String,
        obsSeq: Int,
        markdownLen: Int,
        messageId: String? = nil
    ) {
        gate.lock()
        defer { gate.unlock() }
        imageChunkCount += 1
        emittedImageCount += 1
        guard enabled else { return }
        acpSeq += 1
        var payload: [String: Any] = commonFields(type: "acp_send")
        payload["seq"] = acpSeq
        payload["kind"] = "agent_message_chunk"
        payload["text"] = ""
        payload["deltaLen"] = markdownLen
        payload["cumulativeLen"] = 0
        payload["reflowed"] = false
        payload["messageId"] = messageId.map { $0 as Any } ?? NSNull()
        payload["obsSeq"] = obsSeq
        payload["source"] = "image"
        payload["mimeType"] = mimeType.map { $0 as Any } ?? NSNull()
        payload["byteSize"] = byteSize
        payload["imageKey"] = imageKey
        payload["renderMode"] = renderMode
        payload["imageChunkCount"] = imageChunkCount
        writeLocked(payload)
    }

    func recordTurnEnd(stopReason: String, because: String, sample: TurnObservation?) {
        gate.lock()
        defer { gate.unlock() }
        let observed = sample ?? lastSample
        guard enabled else {
            closeFiles()
            return
        }
        let finalDbAnswer = observed?.markdown ?? lastAnswer
        var payload: [String: Any] = commonFields(type: "turn_end")
        payload["stopReason"] = stopReason
        payload["because"] = because
        payload["finalDbAnswer"] = finalDbAnswer
        payload["finalClientAnswer"] = clientAnswer
        payload["answerExactMatch"] = finalDbAnswer == clientAnswer
        payload["finalDbThoughts"] = observed.map { Self.thoughtLines($0) } ?? lastThoughts
        payload["finalClientThoughts"] = clientThoughts
        payload["thoughtChunkCount"] = thoughtChunkCount
        payload["answerChunkCount"] = answerChunkCount
        payload["reflowCount"] = reflowCount
        payload["finalCompletionSignal"] = observed.map { Self.completionSignal($0) } ?? "none"
        payload["finalDeliveryStatus"] = observed?.deliveryStatus.map { $0 as Any } ?? NSNull()
        payload["finalWasStopped"] = observed?.wasStopped ?? false
        payload["finalActivityBlockCount"] = observed?.activityBlockCount ?? 0
        payload["finalOperationCount"] = observed?.operationCount ?? 0
        payload["thoughtOrderDrift"] = thoughtOrderDrift
        payload["finalRemyStatusLines"] = observed?.remyStatusLines ?? []
        payload["finalClientStatus"] = clientStatus
        payload["statusChunkCount"] = statusChunkCount
        let observedTools = observed?.remyToolCalls.count ?? 0
        payload["toolCallCount"] = max(maxToolCallCount, observedTools)
        payload["toolCallChunkCount"] = toolCallChunkCount
        let observedImages = observed?.generatedImages.count ?? 0
        payload["dbImageCount"] = max(dbImageCount, observedImages)
        payload["emittedImageCount"] = emittedImageCount
        payload["imageChunkCount"] = imageChunkCount
        payload["presenterDropCount"] = presenterDropCount
        payload["finalGoalStatus"] = observed?.goalStatus.label ?? "unspecified"
        payload["finalHasElicitationsBlock"] = observed?.hasElicitationsBlock ?? false
        payload["finalBrowserWaitingForUser"] = observed?.browserWaitingForUser ?? false
        payload["finalRemyTaskComplete"] = observed?.remyTaskComplete ?? false
        payload["finalF52"] = observed?.followUpSuggestions?.items.count ?? 0
        payload["finalF61"] = observed?.documentArtifacts.count ?? 0
        payload["finalSources"] = observed?.webSources.count ?? 0
        payload["finalUnkF19"] = Self.unhandledFieldToken(observed?.unhandledMessageTreeFields ?? [])
        writeLocked(payload)
        closeFiles()
        enabled = false
    }

    static func activationTrigger(
        logDir: String,
        env: [String: String]
    ) -> String? {
        if let raw = RuntimeConfig.cleaned(env["GEMINI_TASK_ACP_TRACE_CONTENT"]) {
            let folded = raw.lowercased()
            if folded == "1" || folded == "true" || folded == "yes" || folded == "on" {
                return "env"
            }
            if folded == "0" || folded == "false" || folded == "no" || folded == "off" {
                return nil
            }
        }
        guard let dirFD = BridgeLogStore.openSecureDirectoryFD(logDir, enforceLeafMode0700: false, createMissing: false) else {
            return nil
        }
        defer { close(dirFD) }
        var statBuf = stat()
        guard fstatat(dirFD, "trace-content.enabled", &statBuf, AT_SYMLINK_NOFOLLOW) == 0,
              (statBuf.st_mode & S_IFMT) == S_IFREG,
              statBuf.st_uid == geteuid() else {
            return nil
        }
        return "file"
    }

    static func appendClientChunk(
        existing: String,
        text: String,
        messageId: String?,
        previousMessageId: String?
    ) -> String {
        if existing.isEmpty { return text }
        if let previousMessageId, let messageId, previousMessageId == messageId {
            return existing + text
        }
        if previousMessageId == nil && messageId == nil {
            return existing + text
        }
        return existing + "\n\n" + text
    }

    static func changeKind(previous: String?, current: String) -> String {
        guard let previous else { return "initial" }
        if current == previous { return "unchanged" }
        if current.isEmpty && !previous.isEmpty { return "cleared" }
        if current.hasPrefix(previous) && current.count > previous.count { return "append" }
        if previous.hasPrefix(current) && current.count < previous.count { return "shrink" }
        return "rewrite"
    }

    private func resetTurnState() {
        polls = 0
        answerChunks = 0
        thoughtChunks = 0
        statusChunks = 0
        reflows = 0
        thoughtLen = 0
        source = "db"
        presenterDropCount = 0
        toolCallChunkCount = 0
        imageChunkCount = 0
        dbImageCount = 0
        maxToolCallCount = 0
        emittedImageCount = 0
        observationSeq = 0
        acpSeq = 0
        presenterSeq = 0
        lastObservation = nil
        lastAnswer = ""
        lastThoughtText = ""
        lastThoughts = []
        lastSample = nil
        lastDiff = nil
        clientAnswer = ""
        clientThoughts = ""
        clientStatus = ""
        lastClientThoughtMessageId = nil
        lastClientStatusMessageId = nil
        thoughtChunkCount = 0
        statusChunkCount = 0
        answerChunkCount = 0
        reflowCount = 0
        seenThoughtLines = []
        thoughtOrderDrift = false
        archivePath = ""
        lastTracePath = ""
    }

    private func currentEnv() -> [String: String] {
        injectedEnv ?? ProcessInfo.processInfo.environment
    }

    private func resolvedLogDir(_ env: [String: String]) -> String {
        if let injectedLogDir { return BridgeLogStore.normalizedPath(injectedLogDir) }
        if let override = RuntimeConfig.cleaned(env["GEMINI_TASK_ACP_LOG_DIR"]) {
            return BridgeLogStore.normalizedPath(override)
        }
        return BridgeLogStore.normalizedPath(RuntimeConfig.stateDirectory(environment: env).path)
    }

    private func resolvedTraceDir(_ env: [String: String], logDir: String) -> String {
        if let injectedTraceDir { return BridgeLogStore.normalizedPath(injectedTraceDir) }
        if let override = RuntimeConfig.cleaned(env["GEMINI_TASK_ACP_TRACE_DIR"]) {
            return BridgeLogStore.normalizedPath(override)
        }
        return (logDir as NSString).appendingPathComponent("traces")
    }

    private func resolvedLastTracePath(_ env: [String: String], logDir: String, traceDir: String) -> String {
        if injectedTraceDir != nil || RuntimeConfig.cleaned(env["GEMINI_TASK_ACP_TRACE_DIR"]) != nil {
            return (traceDir as NSString).appendingPathComponent("last-trace.jsonl")
        }
        return (logDir as NSString).appendingPathComponent("last-trace.jsonl")
    }

    private func commonFields(type: String) -> [String: Any] {
        [
            "v": 1,
            "type": type,
            "ts": Self.isoTimestamp(Date()),
            "elapsedMs": elapsedMs(),
            "turnId": turnId,
        ]
    }

    private func writeLocked(_ payload: [String: Any]) {
        guard let line = Self.compactJSON(payload) else { return }
        let data = Data((line + "\n").utf8)
        writeAll(archiveFD, data)
        writeAll(lastTraceFD, data)
    }

    private func closeFiles() {
        if archiveFD >= 0 {
            close(archiveFD)
            archiveFD = -1
        }
        if lastTraceFD >= 0 {
            close(lastTraceFD)
            lastTraceFD = -1
        }
    }

    private func openWritableTraceDirFD(_ path: String) -> Int32? {
        guard let fd = BridgeLogStore.openSecureDirectoryFD(path, enforceLeafMode0700: false) else {
            return nil
        }
        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == geteuid(),
              (st.st_mode & 0o022) == 0 else {
            close(fd)
            return nil
        }
        return fd
    }

    private func writeAll(_ fd: Int32, _ data: Data) {
        guard fd >= 0 else { return }
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            var written = 0
            while written < data.count {
                let n = Darwin.write(fd, base + written, data.count - written)
                if n <= 0 { break }
                written += n
            }
        }
        _ = fsync(fd)
    }

    private func pruneArchives(in traceDir: String) {
        guard let dirFD = BridgeLogStore.openSecureDirectoryFD(
            traceDir,
            enforceLeafMode0700: false,
            createMissing: false
        ) else {
            return
        }
        let scanFD = fcntl(dirFD, F_DUPFD_CLOEXEC, 0)
        guard scanFD >= 0 else {
            close(dirFD)
            return
        }
        guard let dir = fdopendir(scanFD) else {
            close(scanFD)
            close(dirFD)
            return
        }
        defer {
            closedir(dir)
            close(dirFD)
        }
        var archives: [String] = []
        while let entry = readdir(dir) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { cstr in
                    String(cString: cstr)
                }
            }
            guard Self.isManagedArchiveFile(dirFD: dirFD, name: name) else { continue }
            archives.append(name)
        }
        archives.sort()
        guard archives.count > 20 else { return }
        for name in archives.prefix(archives.count - 20) {
            _ = SecureFileSupport.unlinkSingleLinkRegularFile(dirFD: dirFD, name: name)
        }
    }

    static func isArchiveName(_ name: String) -> Bool {
        SecureFileSupport.isTimestampedArchiveName(name, suffix: ".jsonl")
    }

    static func isManagedArchiveFile(dirFD: Int32, name: String) -> Bool {
        guard isArchiveName(name) else { return false }
        guard let prefix = SecureFileSupport.readRegularFilePrefix(dirFD: dirFD, name: name) else {
            return false
        }
        return SecureFileSupport.isTurnTraceArchiveHeader(prefix)
    }

    static func isAnswerBodySource(_ source: String?) -> Bool {
        guard let source, !source.isEmpty else { return true }
        switch source {
        case "image", "f52", "f61", "sources", "unknownF19", "richMedia":
            return false
        default:
            return true
        }
    }

    static func unhandledFieldToken(_ fields: [UnhandledMessageTreeField]) -> String {
        DecodedMediaSupport.unhandledFieldToken(fields)
    }

    static func observationSource(_ sample: TurnObservation) -> String {
        let diagnostic = sample.dbDiagnostic ?? ""
        let pending = diagnostic == "no-new-row"
            || diagnostic == "no-user-row"
            || diagnostic == "no-user-row-timeout"
            || diagnostic == "awaiting-assistant-row"
            || diagnostic == "no-assistant-row-timeout"
            || diagnostic == "transient-error"
            || diagnostic == "invalid-baseline"
            || diagnostic == "hard-failure"
            || diagnostic == "transient-timeout"
        if pending
            && sample.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && sample.generatedImages.isEmpty {
            return "db-pending"
        }
        return "db"
    }

    static func completionSignal(_ sample: TurnObservation) -> String {
        if sample.error != nil { return "error" }
        switch sample.dbCompletion {
        case .complete:
            return "complete"
        case .stopped:
            if let reason = sample.abortReason, reason != "user_stopped", reason != "unspecified" {
                return "aborted"
            }
            return "stopped"
        case .streaming, .unknown:
            return "none"
        }
    }

    static func thoughtLines(_ sample: TurnObservation) -> [String] {
        if !sample.thoughts.isEmpty { return sample.thoughts }
        return sample.thoughtText
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// True when an already-seen thought line sits after a newly inserted line,
    /// e.g. `[B] -> [A, B]`.
    static func detectThoughtOrderDrift(thoughts: [String], seen: Set<String>) -> Bool {
        var sawNew = false
        for line in thoughts {
            if seen.contains(line) {
                if sawNew { return true }
            } else {
                sawNew = true
            }
        }
        return false
    }

    static func diffKind(_ update: StreamUpdate) -> String? {
        if update.reflowed { return "reflow" }
        if update.resynced { return "resync" }
        if update.holding { return "candidate_hold" }
        if update.ignoredGlitch { return "glitch_ignored" }
        if update.holdbackFlushed > 0 { return "flush_tail" }
        if update.heldChars > 0 { return "holdback" }
        return nil
    }

    static func diffNote(kind: String, update: StreamUpdate) -> String {
        switch kind {
        case "holdback":
            return "held=\(update.heldChars)"
        case "candidate_hold":
            return "shared=\(update.sharedPrefixCount)"
        case "reflow":
            return "shared=\(update.sharedPrefixCount)"
        case "resync":
            return "shared=\(update.sharedPrefixCount)"
        case "glitch_ignored":
            return "emittedLen=\(update.emitted.count) authLen=\(update.authoritative.count)"
        case "flush_tail":
            let reason = update.holdbackFlushReason.isEmpty ? "calm" : update.holdbackFlushReason
            return "flushed=\(update.holdbackFlushed) reason=\(reason)"
        default:
            return kind
        }
    }

    static func promptPreview(_ prompt: String) -> String {
        let collapsed = prompt.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if collapsed.count <= 120 { return collapsed }
        return String(collapsed.prefix(120))
    }

    static func shortTurnId(_ turnId: String) -> String {
        let trimmed = turnId.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return String(UUID().uuidString.prefix(8)).lowercased() }
        return String(trimmed.prefix(8)).lowercased()
    }

    static func isoTimestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    static func archiveStamp(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? TimeZone(identifier: "GMT")!
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second, .nanosecond], from: date)
        let ms = (parts.nanosecond ?? 0) / 1_000_000
        return String(
            format: "%04d%02d%02d-%02d%02d%02d-%03d",
            parts.year ?? 0,
            parts.month ?? 0,
            parts.day ?? 0,
            parts.hour ?? 0,
            parts.minute ?? 0,
            parts.second ?? 0,
            ms
        )
    }

    static func compactJSON(_ value: Any) -> String? {
        var output = ""
        guard appendJSON(value, to: &output) else { return nil }
        return output
    }

    private static func appendJSON(_ value: Any, to output: inout String) -> Bool {
        switch value {
        case is NSNull:
            output += "null"
            return true
        case let flag as Bool:
            output += flag ? "true" : "false"
            return true
        case let number as Int:
            output += String(number)
            return true
        case let number as Int64:
            output += String(number)
            return true
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                output += number.boolValue ? "true" : "false"
            } else {
                output += number.stringValue
            }
            return true
        case let text as String:
            output += jsonString(text)
            return true
        case let array as [Any]:
            output += "["
            for (index, item) in array.enumerated() {
                if index > 0 { output += "," }
                if !appendJSON(item, to: &output) { return false }
            }
            output += "]"
            return true
        case let array as [String]:
            output += "["
            for (index, item) in array.enumerated() {
                if index > 0 { output += "," }
                output += jsonString(item)
            }
            output += "]"
            return true
        case let object as [String: Any]:
            output += "{"
            let keys = object.keys.sorted()
            for (index, key) in keys.enumerated() {
                if index > 0 { output += "," }
                output += jsonString(key)
                output += ":"
                if !appendJSON(object[key] as Any, to: &output) { return false }
            }
            output += "}"
            return true
        default:
            return false
        }
    }

    private static func jsonString(_ text: String) -> String {
        var output = "\""
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x22: output += "\\\""
            case 0x5C: output += "\\\\"
            case 0x08: output += "\\b"
            case 0x0C: output += "\\f"
            case 0x0A: output += "\\n"
            case 0x0D: output += "\\r"
            case 0x09: output += "\\t"
            case 0x00..<0x20:
                output += String(format: "\\u%04x", scalar.value)
            default:
                output.unicodeScalars.append(scalar)
            }
        }
        output += "\""
        return output
    }
}

private struct ObservationFingerprint: Equatable {
    var source: String
    var stopVisible: Bool
    var waitingForInput: Bool
    var approvalTitle: String?
    var approvalIdentity: String?
    var approvalKind: String?
    var approvalTarget: String?
    var byteSize: Int
    var blocksFinish: Bool
    var dbCompletion: String
    var answer: String
    var thoughts: [String]
    var thoughtText: String
    var completionSignal: String
    var deliveryStatus: Int?
    var wasStopped: Bool
    var abortReason: String?
    var activityBlockCount: Int
    var operationCount: Int
    var hasToolConsentBlock: Bool
    var hasTaskArtifacts: Bool
    var rowCount: Int
    var latestRowPK: Int64?
    var unknownVarints: String?
    var thoughtField21Count: Int
    var remyStatusLines: [String]
    var toolCallCount: Int
    var generatedImageCount: Int
    var toolCallFingerprint: String
    var imageFingerprint: String
    var goalStatus: String
    var hasElicitationsBlock: Bool
    var browserWaitingForUser: Bool
    var remyTaskComplete: Bool
    var actionCardCount: Int
    var pendingActionCard: Int
    var followUpCount: Int
    var artifactCount: Int
    var webSourceCount: Int
    var unhandledF19: String
    var followUpDedupKey: String
    var artifactFingerprint: String
    var webSourceFingerprint: String

    init(_ sample: TurnObservation) {
        source = TurnTrace.observationSource(sample)
        stopVisible = sample.stopVisible
        waitingForInput = sample.waitingForInput
        approvalTitle = sample.approval?.title
        approvalIdentity = sample.approval?.identity
        approvalKind = sample.approval?.kind
        approvalTarget = sample.approval?.target
        byteSize = sample.byteSize
        blocksFinish = sample.blocksFinish
        dbCompletion = sample.dbCompletion.rawValue
        answer = sample.markdown
        thoughtText = sample.thoughtText
        thoughts = TurnTrace.thoughtLines(sample)
        completionSignal = TurnTrace.completionSignal(sample)
        deliveryStatus = sample.deliveryStatus
        wasStopped = sample.wasStopped
        abortReason = sample.abortReason
        activityBlockCount = sample.activityBlockCount
        operationCount = sample.operationCount
        hasToolConsentBlock = sample.hasToolConsentBlock
        hasTaskArtifacts = sample.hasTaskArtifacts
        rowCount = sample.rowCount
        latestRowPK = sample.latestRowPK
        unknownVarints = sample.unknownVarints
        thoughtField21Count = sample.thoughtField21Count
        remyStatusLines = sample.remyStatusLines
        toolCallCount = sample.remyToolCalls.count
        generatedImageCount = sample.generatedImages.count
        toolCallFingerprint = sample.remyToolCalls.map {
            "\($0.stableID)|\($0.displayTitle)|\($0.explanation)|\($0.action)|\($0.sourceURLs.joined(separator: ","))"
        }.joined(separator: ";")
        imageFingerprint = sample.generatedImages.map(\.dedupKey).joined(separator: ",")
        goalStatus = sample.goalStatus.label
        hasElicitationsBlock = sample.hasElicitationsBlock
        browserWaitingForUser = sample.browserWaitingForUser
        remyTaskComplete = sample.remyTaskComplete
        actionCardCount = sample.actionCards.count
        pendingActionCard = sample.pendingActionCard == nil ? 0 : 1
        followUpCount = sample.followUpSuggestions?.items.count ?? 0
        artifactCount = sample.documentArtifacts.count
        webSourceCount = sample.webSources.count
        unhandledF19 = TurnTrace.unhandledFieldToken(sample.unhandledMessageTreeFields)
        followUpDedupKey = sample.followUpSuggestions?.dedupKey ?? ""
        artifactFingerprint = sample.documentArtifacts.map(\.dedupKey).joined(separator: ",")
        webSourceFingerprint = sample.webSources.map(\.dedupKey).joined(separator: ",")
    }
}

private struct DiffFingerprint: Equatable {
    var stream: String
    var kind: String
    var emittedLen: Int
    var authoritativeLen: Int
    var heldTail: String
}
