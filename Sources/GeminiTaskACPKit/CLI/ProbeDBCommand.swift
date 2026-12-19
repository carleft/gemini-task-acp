import ApplicationServices
import Foundation

struct ProbeDBOptions {
    var json = false
    var watch = false
    var samples = 1
    var intervalMs = 250
    var chatUUID: String?
    var allowKeychainInteraction = true
    var withAX = false
}

struct ProbeDBSample: Equatable {
    var sample: Int
    var elapsedMs: Int
    var pk: Int64?
    var opt: Int?
    var messageIndex: Int?
    var byteSize: Int?
    var rowCount: Int?
    var cipherBytes: Int?
    var plainBytes: Int?
    var textChars: Int?
    var activityBlockCount: Int?
    var thought19Count: Int?
    var thought21Count: Int?
    var topLevelVarints: [UInt64: UInt64]
    var stopVisible: Bool?
    var hasCopyResponse: Bool?
    var error: String?
    var completenessLabel: String? = nil
    var segmentLabel: String? = nil
    var wasStopped: Bool? = nil
    var abortReasonLabel: String? = nil
    var deliveryStatusLabel: String? = nil
    var waitingForUser: Bool? = nil
    var hasToolConsentBlock: Bool? = nil
    var hasElicitationsBlock: Bool? = nil
    var goalStatusLabel: String? = nil
    var thoughtChars: Int? = nil
    var modelName: String? = nil
    var completionSignal: String? = nil

    func jsonObject() -> [String: Any] {
        var varints: [String: Any] = [:]
        for key in topLevelVarints.keys.sorted() {
            varints[String(key)] = NSNumber(value: topLevelVarints[key] ?? 0)
        }
        var object: [String: Any] = [
            "sample": sample,
            "elapsedMs": elapsedMs,
            "pk": pk.map { NSNumber(value: $0) } ?? NSNull(),
            "opt": opt.map { NSNumber(value: $0) } ?? NSNull(),
            "messageIndex": messageIndex.map { NSNumber(value: $0) } ?? NSNull(),
            "byteSize": byteSize.map { NSNumber(value: $0) } ?? NSNull(),
            "rowCount": rowCount.map { NSNumber(value: $0) } ?? NSNull(),
            "cipherBytes": cipherBytes.map { NSNumber(value: $0) } ?? NSNull(),
            "plainBytes": plainBytes.map { NSNumber(value: $0) } ?? NSNull(),
            "textChars": textChars.map { NSNumber(value: $0) } ?? NSNull(),
            "activityBlockCount": activityBlockCount.map { NSNumber(value: $0) } ?? NSNull(),
            "thought19Count": thought19Count.map { NSNumber(value: $0) } ?? NSNull(),
            "thought21Count": thought21Count.map { NSNumber(value: $0) } ?? NSNull(),
            "topLevelVarints": varints,
            "stopVisible": stopVisible.map { $0 as Any } ?? NSNull(),
            "hasCopyResponse": hasCopyResponse.map { $0 as Any } ?? NSNull(),
            "completenessState": completenessLabel ?? NSNull(),
            "segmentType": segmentLabel ?? NSNull(),
            "wasStopped": wasStopped.map { $0 as Any } ?? NSNull(),
            "abortReason": abortReasonLabel ?? NSNull(),
            "deliveryStatus": deliveryStatusLabel ?? NSNull(),
            "waitingForUser": waitingForUser.map { $0 as Any } ?? NSNull(),
            "hasToolConsentBlock": hasToolConsentBlock.map { $0 as Any } ?? NSNull(),
            "hasElicitationsBlock": hasElicitationsBlock.map { $0 as Any } ?? NSNull(),
            "goalStatus": goalStatusLabel ?? NSNull(),
            "thoughtChars": thoughtChars.map { NSNumber(value: $0) } ?? NSNull(),
            "completionSignal": completionSignal ?? NSNull(),
            "error": error ?? NSNull(),
        ]
        if let modelName, !modelName.isEmpty {
            object["modelName"] = modelName
        }
        return object
    }

    func text() -> String {
        let varints: String
        if topLevelVarints.isEmpty {
            varints = "-"
        } else {
            varints = topLevelVarints.keys.sorted().map { "\($0):\(topLevelVarints[$0] ?? 0)" }.joined(separator: ",")
        }
        let stop = stopVisible.map { $0 ? "1" : "0" } ?? "-"
        let copy = hasCopyResponse.map { $0 ? "1" : "0" } ?? "-"
        let stopped = wasStopped.map { $0 ? "1" : "0" } ?? "-"
        let wait = waitingForUser.map { $0 ? "1" : "0" } ?? "-"
        let consent = hasToolConsentBlock.map { $0 ? "1" : "0" } ?? "-"
        let elicit = hasElicitationsBlock.map { $0 ? "1" : "0" } ?? "-"
        var line = "sample=\(sample) elapsedMs=\(elapsedMs) pk=\(pk.map(String.init) ?? "-") opt=\(opt.map(String.init) ?? "-") idx=\(messageIndex.map(String.init) ?? "-") bytes=\(byteSize.map(String.init) ?? "-") rows=\(rowCount.map(String.init) ?? "-") cipher=\(cipherBytes.map(String.init) ?? "-") plain=\(plainBytes.map(String.init) ?? "-") chars=\(textChars.map(String.init) ?? "-") act=\(activityBlockCount.map(String.init) ?? "-") t19=\(thought19Count.map(String.init) ?? "-") t21=\(thought21Count.map(String.init) ?? "-") varints=\(varints) stop=\(stop) copy=\(copy) comp=\(completenessLabel ?? "-") seg=\(segmentLabel ?? "-") stopped=\(stopped) abort=\(abortReasonLabel ?? "-") deliv=\(deliveryStatusLabel ?? "-") wait=\(wait) consent=\(consent) elicit=\(elicit) goal=\(goalStatusLabel ?? "-") thChars=\(thoughtChars.map(String.init) ?? "-")"
        if let modelName, !modelName.isEmpty {
            line += " model=\(modelName)"
        }
        if let error, !error.isEmpty {
            line += " error=\(error)"
        }
        return line
    }
}

private final class ProbeAXCache {
    var window: AXUIElement?
    var contentContainer: AXUIElement?
}

enum ProbeDBCommand {
    static func run(_ arguments: [String]) -> Int32 {
        switch parse(arguments) {
        case .failure(let error):
            StderrLog.write(error.description, prefixed: false)
            return 2
        case .success(let options):
            return probe(options)
        }
    }

    static func parseArguments(_ arguments: [String]) -> Result<ProbeDBOptions, ProbeDBParseError> {
        parse(arguments)
    }

    private static func probe(_ options: ProbeDBOptions) -> Int32 {
        let chatStore = PersistentChatStore()
        let keystore = ArgoKeystore(allowInteraction: options.allowKeychainInteraction)
        let decryptor = ChatMessageDecryptor(chatStore: chatStore, keystore: keystore)
        let probeResult = keystore.probeLoad(allowInteraction: options.allowKeychainInteraction)
        let keystoreStatus = keystore.status()

        let chatUUID = options.chatUUID ?? resolveTargetChatUUID(chatStore)
        if case .failure(let keystoreError) = probeResult {
            return emitReport(
                options: options,
                ok: false,
                chatUUID: chatUUID,
                storePath: chatStore.currentPath(),
                keystoreStatus: keystoreStatus,
                keystoreError: keystoreError.description,
                samples: []
            )
        }

        let sampleCount = options.watch || options.samples > 1 ? options.samples : 1
        let started = CFAbsoluteTimeGetCurrent()
        var samples: [ProbeDBSample] = []
        var axCache = ProbeAXCache()
        for index in 0..<sampleCount {
            let sampleStart = CFAbsoluteTimeGetCurrent()
            let ax = options.withAX
                ? axCompletionFlags(cache: &axCache)
                : (stopVisible: nil as Bool?, hasCopyResponse: nil as Bool?)
            let result = decryptor.readLatestAssistantSnapshot(chatUUID: chatUUID)
            samples.append(sample(
                index: index,
                elapsedMs: Int(((CFAbsoluteTimeGetCurrent() - started) * 1000).rounded()),
                result: result,
                stopVisible: ax.stopVisible,
                hasCopyResponse: ax.hasCopyResponse
            ))
            if index + 1 < sampleCount {
                let workMs = (CFAbsoluteTimeGetCurrent() - sampleStart) * 1000
                let sleepMs = max(0, options.intervalMs - Int(workMs.rounded()))
                if sleepMs > 0 {
                    usleep(UInt32(sleepMs) * 1000)
                }
            }
        }

        let ok = samples.allSatisfy { $0.error == nil }
        return emitReport(
            options: options,
            ok: ok,
            chatUUID: chatUUID,
            storePath: chatStore.currentPath(),
            keystoreStatus: keystoreStatus,
            keystoreError: nil,
            samples: samples
        )
    }

    private static func emitReport(
        options: ProbeDBOptions,
        ok: Bool,
        chatUUID: String?,
        storePath: String,
        keystoreStatus: KeystoreStatus,
        keystoreError: String?,
        samples: [ProbeDBSample]
    ) -> Int32 {
        let versionsText = keystoreStatus.loadedVersions.map(String.init).joined(separator: ",")
        let keystoreLine = "keystore: \(keystoreStatus.state) versions=\(versionsText.isEmpty ? "-" : versionsText)"
        if options.json {
            var payload: [String: Any] = [
                "ok": ok,
                "chatUUID": chatUUID ?? NSNull(),
                "storePath": storePath,
                "keystore": [
                    "state": keystoreStatus.state,
                    "versions": keystoreStatus.loadedVersions,
                    "error": (keystoreError ?? keystoreStatus.failureReason) as Any? ?? NSNull(),
                ] as [String: Any],
                "samples": samples.map { $0.jsonObject() },
            ]
            if let keystoreError {
                payload["error"] = keystoreError
            }
            guard let data = try? JSONSerialization.data(
                withJSONObject: payload,
                options: [.prettyPrinted, .withoutEscapingSlashes]
            ) else {
                StderrLog.write("probe-db 无法编码")
                return 1
            }
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data("\n".utf8))
        } else {
            var lines = [
                "\(Product.name) probe-db",
                "store: \(storePath)",
                "chat: \(chatUUID ?? "-")",
                keystoreLine,
            ]
            if let keystoreError {
                lines.append("error: \(keystoreError)")
            }
            lines.append(contentsOf: samples.map { $0.text() })
            FileHandle.standardOutput.write(Data((lines.joined(separator: "\n") + "\n").utf8))
        }
        return ok ? 0 : 1
    }

    private static func sample(
        index: Int,
        elapsedMs: Int,
        result: DBReplyReadResult,
        stopVisible: Bool?,
        hasCopyResponse: Bool?
    ) -> ProbeDBSample {
        switch result {
        case .decrypted(let snapshot):
            return ProbeDBSample(
                sample: index,
                elapsedMs: elapsedMs,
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
                stopVisible: stopVisible,
                hasCopyResponse: hasCopyResponse,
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
        case .noNewRow:
            return ProbeDBSample(
                sample: index,
                elapsedMs: elapsedMs,
                pk: nil,
                opt: nil,
                messageIndex: nil,
                byteSize: nil,
                rowCount: nil,
                cipherBytes: nil,
                plainBytes: nil,
                textChars: nil,
                activityBlockCount: nil,
                thought19Count: nil,
                thought21Count: nil,
                topLevelVarints: [:],
                stopVisible: stopVisible,
                hasCopyResponse: hasCopyResponse,
                error: "no-new-row"
            )
        case .transientError(let reason), .hardFailure(let reason):
            return ProbeDBSample(
                sample: index,
                elapsedMs: elapsedMs,
                pk: nil,
                opt: nil,
                messageIndex: nil,
                byteSize: nil,
                rowCount: nil,
                cipherBytes: nil,
                plainBytes: nil,
                textChars: nil,
                activityBlockCount: nil,
                thought19Count: nil,
                thought21Count: nil,
                topLevelVarints: [:],
                stopVisible: stopVisible,
                hasCopyResponse: hasCopyResponse,
                error: reason
            )
        }
    }

    private static func resolveTargetChatUUID(_ chatStore: PersistentChatStore) -> String? {
        (try? chatStore.withReader { reader in
            if let active = try reader.latestActiveAssistantChatUUID() {
                return active
            }
            return try reader.latestChatUUID()
        }) ?? nil
    }

    /// Optional AX completion flags. Returns nils when Gemini's window is not readable.
    private static func axCompletionFlags(
        cache: inout ProbeAXCache
    ) -> (stopVisible: Bool?, hasCopyResponse: Bool?) {
        guard AXIsProcessTrusted(), let app = GeminiAX.runningApplication() else {
            return (nil, nil)
        }
        let application = GeminiAX.applicationElement(pid: app.processIdentifier)
        let window: AXUIElement
        if let cached = cache.window, axIsValid(cached) {
            window = cached
        } else if let found = GeminiAX.mainWindow(in: application) {
            cache.window = found
            window = found
        } else {
            return (nil, nil)
        }

        let root: AXUIElement
        if let cached = cache.contentContainer, axIsValid(cached) {
            root = cached
        } else if let found = GeminiAX.contentContainer(in: window) {
            cache.contentContainer = found
            root = found
        } else {
            root = window
        }

        var stopVisible = false
        var hasCopyResponse = false
        axScanCompletionFlags(
            root,
            maxDepth: 18,
            stopVisible: &stopVisible,
            hasCopyResponse: &hasCopyResponse
        )
        return (stopVisible, hasCopyResponse)
    }

    private static func axScanCompletionFlags(
        _ element: AXUIElement,
        maxDepth: Int,
        depth: Int = 0,
        stopVisible: inout Bool,
        hasCopyResponse: inout Bool
    ) {
        if stopVisible && hasCopyResponse { return }
        if !stopVisible, axString(element, "AXIdentifier") == "stop_button" {
            stopVisible = true
        }
        if !hasCopyResponse {
            let identifier = axString(element, "AXIdentifier")
            let description = axString(element, kAXDescriptionAttribute)
            if identifier == "copy-button"
                || description.localizedCaseInsensitiveContains("Copy response") {
                hasCopyResponse = true
            }
        }
        if depth >= maxDepth { return }
        for child in axChildren(element) {
            axScanCompletionFlags(
                child,
                maxDepth: maxDepth,
                depth: depth + 1,
                stopVisible: &stopVisible,
                hasCopyResponse: &hasCopyResponse
            )
            if stopVisible && hasCopyResponse { return }
        }
    }

    private static func parse(_ arguments: [String]) -> Result<ProbeDBOptions, ProbeDBParseError> {
        var options = ProbeDBOptions()
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--json":
                options.json = true
            case "--watch":
                options.watch = true
                if options.samples == 1 { options.samples = 8 }
            case "--samples":
                guard index + 1 < arguments.count, let value = Int(arguments[index + 1]), value > 0 else {
                    return .failure(ProbeDBParseError("--samples 需要一个正整数"))
                }
                options.samples = value
                index += 1
            case "--interval-ms":
                guard index + 1 < arguments.count, let value = Int(arguments[index + 1]), value > 0 else {
                    return .failure(ProbeDBParseError("--interval-ms 需要一个正整数"))
                }
                options.intervalMs = value
                index += 1
            case "--chat":
                guard index + 1 < arguments.count else {
                    return .failure(ProbeDBParseError("--chat 需要一个会话 id"))
                }
                options.chatUUID = arguments[index + 1]
                index += 1
            case "--no-interaction":
                options.allowKeychainInteraction = false
            case "--with-ax":
                options.withAX = true
            default:
                return .failure(ProbeDBParseError("无法识别的参数 \(argument)"))
            }
            index += 1
        }
        if options.samples < 1 || options.samples > 60 {
            return .failure(ProbeDBParseError("--samples 需要在 1 到 60 之间"))
        }
        if options.intervalMs < 50 || options.intervalMs > 5000 {
            return .failure(ProbeDBParseError("--interval-ms 需要在 50 到 5000 之间"))
        }
        return .success(options)
    }
}

struct ProbeDBParseError: Error, CustomStringConvertible {
    var description: String
    init(_ description: String) {
        self.description = description
    }
}