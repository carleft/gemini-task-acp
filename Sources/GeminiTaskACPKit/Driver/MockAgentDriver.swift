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
    private var sidebarTitle = "Listing projects"
    private var renameError = ""
    private(set) var observationError: String?
    private(set) var renames: [(chatUUID: String, title: String)] = []
    private(set) var submissions: [(mountDir: String, prompt: String)] = []
    private(set) var submittedAttachments: [[PromptAttachment]] = []

    func recordedSubmittedAttachments() -> [[PromptAttachment]] {
        lock.lock()
        defer { lock.unlock() }
        return submittedAttachments
    }
    private(set) var prewarms: [(mountDir: String, model: String)] = []
    private(set) var sessionPreparations: [(existingChatUUID: String, mountDir: String, model: String)] = []
    private var mockModels: [String] = ["Neon", "Hydrogen"]
    private var mockCurrentModel: String? = "Neon"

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

    func availableModels() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return mockModels
    }

    func setMockModels(available: [String], current: String?) {
        lock.lock()
        mockModels = available
        mockCurrentModel = current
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
        return try submitCore(existingChatUUID: existingChatUUID, mountDir: mountDir, prompt: prompt)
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

    private func submitCore(existingChatUUID: String, mountDir: String, prompt: String) throws -> String {
        lock.lock()
        defer { lock.unlock() }
        submissions.append((mountDir: mountDir, prompt: prompt))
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
                title: "要运行 \"echo hi\" 吗？",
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

    func prepareSession(existingChatUUID: String, mountDir: String, model: String) -> SessionPreparationResult {
        lock.lock()
        sessionPreparations.append((existingChatUUID: existingChatUUID, mountDir: mountDir, model: model))
        if existingChatUUID.isEmpty {
            prewarms.append((mountDir: mountDir, model: model))
        }
        let result = SessionPreparationResult(availableModels: mockModels, currentModel: mockCurrentModel)
        lock.unlock()
        return result
    }

    func setObservationError(_ message: String?) {
        lock.lock()
        observationError = message
        lock.unlock()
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
                    ? "Locating your ai folder to list your local engineering projects\n查找电脑上名为 ai 的文件夹"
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

    func conversationTitle(chatUUID: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        guard !chatUUID.isEmpty else { return "" }
        return sidebarTitle
    }

    func renameConversation(chatUUID: String, title: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !chatUUID.isEmpty, !trimmed.isEmpty else {
            renameError = "标题或会话 id 为空"
            return false
        }
        renameError = ""
        renames.append((chatUUID: chatUUID, title: trimmed))
        sidebarTitle = trimmed
        return true
    }

    func renameFailure() -> String {
        lock.lock()
        defer { lock.unlock() }
        return renameError
    }

    func recordedSubmissions() -> [(mountDir: String, prompt: String)] {
        lock.lock()
        defer { lock.unlock() }
        return submissions
    }

    func recordedPrewarms() -> [(mountDir: String, model: String)] {
        lock.lock()
        defer { lock.unlock() }
        return prewarms
    }

    func recordedSessionPreparations() -> [(existingChatUUID: String, mountDir: String, model: String)] {
        lock.lock()
        defer { lock.unlock() }
        return sessionPreparations
    }

    private func canned(_ prompt: String) -> String {
        if prompt.contains("pong") { return "pong" }
        return "ok"
    }
}
