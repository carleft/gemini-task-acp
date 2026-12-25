import Foundation

final class MockAgentDriver: AgentDriver {
    let pollInterval: TimeInterval = 0.04
    private let lock = NSLock()
    private var chatUUID = ""
    private var shown = ""
    private var pending: [String] = []
    private var nextChunk = Date()
    private var holdStopUntil = Date()
    private var stopVisible = false
    private var pendingApproval: ApprovalRequest?
    private var stallUntil: Date?
    private var folder = false
    private var bytes = 0
    private var streaming = false
    private var phase = 0
    private var keychainInteractionHandler: ((KeychainInteractionPhase) -> Void)?
    private(set) var observationError: String?
    private(set) var submissions: [(mountDir: String, prompt: String)] = []
    private(set) var submittedModels: [String] = []
    private(set) var submittedAttachments: [[PromptAttachment]] = []

    func recordedSubmittedAttachments() -> [[PromptAttachment]] {
        lock.lock()
        defer { lock.unlock() }
        return submittedAttachments
    }

    func recordedSubmittedModels() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return submittedModels
    }
    private enum MockStrictModelOverride {
        case none
        case value(String)
    }

    private var mockCurrentModel: String? = "Neon"
    private var mockGlobalLatestModel: String? = nil
    private var mockLatestModelsByChat: [String: String] = [:]
    private var mockStrictLatestModelsByChat: [String: MockStrictModelOverride] = [:]
    private var mockRecentModels: [String] = []
    private var mockPickerModels: [String] = []
    private var mockGeminiVersionInfo: GeminiAppVersionInfo? = nil

    func geminiVersionInfo() -> GeminiAppVersionInfo? {
        lock.lock()
        defer { lock.unlock() }
        return mockGeminiVersionInfo
    }

    func setMockGeminiVersion(version: String?, bundleVersion: String? = nil) {
        lock.lock()
        if version == nil && bundleVersion == nil {
            mockGeminiVersionInfo = nil
        } else {
            mockGeminiVersionInfo = GeminiAppVersionInfo(version: version, bundleVersion: bundleVersion)
        }
        lock.unlock()
    }

    func health() -> EnvironmentReport {
        var report = EnvironmentReport()
        report.accessibilityTrusted = true
        report.geminiInstalled = true
        report.geminiRunning = true
        report.mainWindow = true
        report.geminiSignedIn = true
        report.alias = "mock"
        report.aliasSource = "mock"
        report.storePath = "mock"
        report.storeReadable = true
        report.model = "Neon"
        report.notes.append("mock driver")
        return report
    }

    func currentModelName() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return mockCurrentModel
    }

    func setMockCurrentModel(_ current: String?) {
        lock.lock()
        mockCurrentModel = current
        lock.unlock()
    }

    func latestModelName(chatUUID: String?, allowFallback: Bool) -> String? {
        lock.lock()
        defer { lock.unlock() }
        if let clean = RuntimeConfig.cleaned(chatUUID) {
            if !allowFallback, let override = mockStrictLatestModelsByChat[clean] {
                switch override {
                case .none: return nil
                case .value(let model): return model
                }
            }
            return mockLatestModelsByChat[clean]
        }
        return mockGlobalLatestModel
    }

    func setMockLatestModel(_ model: String?, forChatUUID chatUUID: String? = nil) {
        lock.lock()
        defer { lock.unlock() }
        if let clean = RuntimeConfig.cleaned(chatUUID) {
            mockStrictLatestModelsByChat.removeValue(forKey: clean)
            if let model {
                mockLatestModelsByChat[clean] = model
            } else {
                mockLatestModelsByChat.removeValue(forKey: clean)
            }
        } else {
            mockGlobalLatestModel = model
        }
    }

    func setMockStrictLatestModel(_ model: String?, forChatUUID chatUUID: String) {
        lock.lock()
        defer { lock.unlock() }
        guard let clean = RuntimeConfig.cleaned(chatUUID) else { return }
        if let model {
            mockStrictLatestModelsByChat[clean] = .value(model)
        } else {
            mockStrictLatestModelsByChat[clean] = MockStrictModelOverride.none
        }
    }

    func recentModelNames(limit: Int) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        guard limit > 0 else { return [] }
        return Array(mockRecentModels.prefix(limit))
    }

    func setMockRecentModels(_ models: [String]) {
        lock.lock()
        mockRecentModels = models
        lock.unlock()
    }

    func pickerModelNames(allowProbe: Bool) -> [String] {
        _ = allowProbe
        lock.lock()
        defer { lock.unlock() }
        return mockPickerModels
    }

    func setMockPickerModels(_ models: [String]) {
        lock.lock()
        mockPickerModels = models
        lock.unlock()
    }

    func submit(
        existingChatUUID: String,
        mountDir: String,
        model: String,
        prompt: String,
        attachments: [PromptAttachment]
    ) throws -> String {
        lock.lock()
        submittedAttachments.append(attachments)
        lock.unlock()
        return try submitCore(existingChatUUID: existingChatUUID, mountDir: mountDir, model: model, prompt: prompt)
    }

    func submit(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        try submit(
            existingChatUUID: existingChatUUID,
            mountDir: mountDir,
            model: model,
            prompt: prompt,
            attachments: []
        )
    }

    private func submitCore(existingChatUUID: String, mountDir: String, model: String, prompt: String) throws -> String {
        lock.lock()
        defer { lock.unlock() }
        submissions.append((mountDir: mountDir, prompt: prompt))
        submittedModels.append(model)
        if existingChatUUID.isEmpty {
            chatUUID = "c_" + String(UUID().uuidString.prefix(8)).lowercased()
        } else {
            chatUUID = existingChatUUID
        }
        shown = ""
        bytes = 1
        stopVisible = true
        streaming = true
        phase = 0
        stallUntil = nil
        folder = false
        if prompt.contains("[mock-folders]") {
            folder = true
            stopVisible = false
            pendingApproval = ApprovalRequest(
                kind: "folder",
                title: "Allow access to /tmp/mock-workspace/project",
                target: "/tmp/mock-workspace/project",
                identity: "folder:/tmp/mock-workspace/project"
            )
            pending = []
            holdStopUntil = Date().addingTimeInterval(30)
        } else if prompt.contains("[mock-approval]") {
            pendingApproval = ApprovalRequest(
                kind: "execute",
                title: "Run echo hi?",
                target: "echo hi",
                identity: "execute:echo hi"
            )
            pending = []
            holdStopUntil = Date().addingTimeInterval(30)
        } else if prompt.contains("[mock-stall]") {
            pendingApproval = nil
            pending = []
            holdStopUntil = Date().addingTimeInterval(3600)
        } else {
            pendingApproval = nil
            pending = Array(canned(prompt)).map { String($0) }
            nextChunk = Date()
            holdStopUntil = Date().addingTimeInterval(1)
        }
        return chatUUID
    }


    func setObservationError(_ message: String?) {
        lock.lock()
        observationError = message
        lock.unlock()
    }

    func setKeychainInteractionHandler(_ handler: ((KeychainInteractionPhase) -> Void)?) {
        lock.lock()
        keychainInteractionHandler = handler
        lock.unlock()
    }

    func simulateKeychainInteraction(_ phase: KeychainInteractionPhase) {
        lock.lock()
        let handler = keychainInteractionHandler
        lock.unlock()
        handler?(phase)
    }

    func observation(chatUUID: String) -> TurnObservation {
        lock.lock()
        defer { lock.unlock() }
        if let observationError {
            return TurnObservation(markdown: "", stopVisible: false, byteSize: 0, error: observationError)
        }
        if let pendingApproval, streaming {
            return TurnObservation(
                thoughtText: folder
                    ? "Locating your ai folder to list your local engineering projects\nSearching your computer for an ai folder"
                    : "Thinking it through",
                markdown: "",
                stopVisible: true,
                byteSize: bytes,
                approval: pendingApproval,
                error: nil,
                replyFromDB: true,
                dbCompletion: .streaming
            )
        }
        if let stallUntil, Date() < stallUntil {
            return TurnObservation(
                thoughtText: "Locating your ai folder to list your local engineering projects",
                markdown: "",
                stopVisible: true,
                byteSize: bytes,
                error: nil,
                replyFromDB: true,
                dbCompletion: .streaming
            )
        }
        if stallUntil != nil {
            self.stallUntil = nil
            stopVisible = true
            nextChunk = Date()
            holdStopUntil = Date().addingTimeInterval(0.35)
        }
        if streaming, pendingApproval == nil, phase < 2, !folder {
            phase += 1
            let step = phase == 1 ? "Thinking it through" : "Listing your T3 files..."
            return TurnObservation(
                thoughtText: step,
                markdown: "",
                stopVisible: true,
                byteSize: bytes,
                error: nil,
                replyFromDB: true,
                dbCompletion: .streaming
            )
        }
        if streaming, pendingApproval == nil, Date() >= nextChunk, !pending.isEmpty {
            shown += pending.removeFirst()
            bytes += 1
            nextChunk = Date().addingTimeInterval(0.05)
        }
        if streaming && pendingApproval == nil && pending.isEmpty && Date() >= holdStopUntil {
            streaming = false
            stopVisible = false
        }
        return TurnObservation(
            thoughtText: folder ? "Checking project folders in the AI directory" : "Listing your T3 files...",
            markdown: shown,
            stopVisible: stopVisible,
            byteSize: bytes,
            error: nil,
            replyFromDB: true,
            dbCompletion: stopVisible ? .streaming : .complete
        )
    }

    func resolveToolCard(chatUUID: String?, allow: Bool, expected: ApprovalRequest?) -> ToolCardResolveResult {
        _ = chatUUID
        _ = expected
        lock.lock()
        defer { lock.unlock() }
        let name = pendingApproval?.target ?? "tool"
        let wasFolder = folder
        pendingApproval = nil
        if wasFolder {
            let text = allow ? "AI projects: gemini-task-acp" : "Skipped folder access."
            pending = Array(text).map { String($0) }
            shown = ""
            streaming = true
            stopVisible = false
            stallUntil = Date().addingTimeInterval(0.25)
            phase = 2
            return .success
        }
        shown = allow ? "approved \(name)" : "declined \(name)"
        pending = []
        streaming = false
        stopVisible = false
        bytes += 4
        return .success
    }

    func stopGeneration() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        pending = []
        streaming = false
        stopVisible = false
        pendingApproval = nil
        stallUntil = nil
        return true
    }

    func stopConversation(chatUUID: String) -> Bool {
        _ = chatUUID
        return stopGeneration()
    }

    private var deletedChatUUIDs: [String] = []
    private var mockDeleteResult = true

    func deleteConversation(chatUUID: String, timeout: TimeInterval) -> Bool {
        _ = timeout
        lock.lock()
        deletedChatUUIDs.append(chatUUID)
        let ok = mockDeleteResult
        lock.unlock()
        return ok
    }

    func setMockDeleteResult(_ result: Bool) {
        lock.lock()
        mockDeleteResult = result
        lock.unlock()
    }

    func recordedDeletedChatUUIDs() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return deletedChatUUIDs
    }

    func recordedSubmissions() -> [(mountDir: String, prompt: String)] {
        lock.lock()
        defer { lock.unlock() }
        return submissions
    }


    private func canned(_ prompt: String) -> String {
        if prompt.contains("pong") { return "pong" }
        return "ok"
    }
}
