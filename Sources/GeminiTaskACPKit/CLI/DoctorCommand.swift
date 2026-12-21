import Foundation

enum DoctorCommand {
    private static let knownFlags: Set<String> = ["--json", "--check-decrypt"]

    static func run(_ arguments: [String]) -> Int32 {
        let sessions = SessionStore()
        let driver = LiveGeminiAXDriver(sessions: sessions)
        let chatStore = PersistentChatStore()
        return run(
            arguments,
            healthProvider: { driver.health() },
            decryptCheckProvider: { driver.checkDecrypt() },
            sessionCleanupProvider: {
                GCChatsCommand.inspectReclaimable(sessions: sessions, chatExists: { chatUUID in
                    guard let exists = try chatStore.withReader({ reader in
                        try reader.chatExists(chatUUID: chatUUID)
                    }) else {
                        throw DriverError(message: "无法只读打开 ChatInfo2.store")
                    }
                    return exists
                })
            },
            writeStdout: { FileHandle.standardOutput.write($0) }
        )
    }

    static func run(
        _ arguments: [String],
        healthProvider: @escaping () -> EnvironmentReport,
        decryptCheckProvider: @escaping () -> DecryptCheckReport,
        sessionCleanupProvider: (() -> SessionCleanupReport)? = nil,
        writeStdout: @escaping (Data) -> Void
    ) -> Int32 {
        for argument in arguments where argument.hasPrefix("-") {
            if !knownFlags.contains(argument) {
                StderrLog.write("未知参数 \(argument)", prefixed: false)
                return 2
            }
        }
        let json = arguments.contains("--json")
        let checkDecrypt = arguments.contains("--check-decrypt")
        var report = healthProvider()
        if checkDecrypt {
            report.decryptCheck = decryptCheckProvider()
        }
        if let sessionCleanupProvider {
            report.sessionCleanup = sessionCleanupProvider()
        }
        if json {
            guard let data = try? JSONSerialization.data(
                withJSONObject: report.jsonObject(checkDecryptFailed: checkDecrypt && report.decryptCheck?.ok == false),
                options: [.prettyPrinted, .withoutEscapingSlashes]
            ) else {
                StderrLog.write("doctor 无法编码")
                return 1
            }
            writeStdout(data)
            writeStdout(Data("\n".utf8))
        } else {
            writeStdout(Data((report.text() + "\n").utf8))
        }
        if checkDecrypt, report.decryptCheck?.ok == false {
            return 1
        }
        return 0
    }
}
