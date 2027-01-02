import Foundation

struct ProbeDBOptions {
    var json = false
    var watch = false
    var samples = 1
    var intervalMs = 250
    var chatUUID: String?
    var pk: Int64?
    var dumpProto = false
    var allowKeychainInteraction = true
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
    var topLevelFieldNumbers: [UInt64] = []
    var unknownTopLevelFields: [UInt64] = []
    var unhandledMessageTreeFields: [String] = []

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
            "topLevelFieldNumbers": topLevelFieldNumbers.map { NSNumber(value: $0) },
            "unknownTopLevelFields": unknownTopLevelFields.map { NSNumber(value: $0) },
            "unhandledMessageTreeFields": unhandledMessageTreeFields,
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
        let stopped = wasStopped.map { $0 ? "1" : "0" } ?? "-"
        let wait = waitingForUser.map { $0 ? "1" : "0" } ?? "-"
        let consent = hasToolConsentBlock.map { $0 ? "1" : "0" } ?? "-"
        let elicit = hasElicitationsBlock.map { $0 ? "1" : "0" } ?? "-"
        var line = "sample=\(sample) elapsedMs=\(elapsedMs) pk=\(pk.map(String.init) ?? "-") opt=\(opt.map(String.init) ?? "-") idx=\(messageIndex.map(String.init) ?? "-") bytes=\(byteSize.map(String.init) ?? "-") rows=\(rowCount.map(String.init) ?? "-") cipher=\(cipherBytes.map(String.init) ?? "-") plain=\(plainBytes.map(String.init) ?? "-") chars=\(textChars.map(String.init) ?? "-") act=\(activityBlockCount.map(String.init) ?? "-") t19=\(thought19Count.map(String.init) ?? "-") t21=\(thought21Count.map(String.init) ?? "-") varints=\(varints) comp=\(completenessLabel ?? "-") seg=\(segmentLabel ?? "-") stopped=\(stopped) abort=\(abortReasonLabel ?? "-") deliv=\(deliveryStatusLabel ?? "-") wait=\(wait) consent=\(consent) elicit=\(elicit) goal=\(goalStatusLabel ?? "-") thChars=\(thoughtChars.map(String.init) ?? "-")"
        if let modelName, !modelName.isEmpty {
            line += " model=\(modelName)"
        }
        if !unknownTopLevelFields.isEmpty {
            line += " unkTop=\(unknownTopLevelFields.map(String.init).joined(separator: ","))"
        }
        if !unhandledMessageTreeFields.isEmpty {
            line += " unkF19=\(unhandledMessageTreeFields.joined(separator: ","))"
        }
        if let error, !error.isEmpty {
            line += " error=\(error)"
        }
        return line
    }
}

enum ProbeDBCommand {
    static func helpText(locale: AppLocale = L10n.current) -> String {
        L10n.probeDBHelpText(productName: Product.name, locale: locale)
    }

    static var helpText: String {
        helpText(locale: L10n.current)
    }

    static func run(_ arguments: [String]) -> Int32 {
        let locale = L10n.current
        if arguments.contains("--help") || arguments.contains("-h") {
            FileHandle.standardOutput.write(Data((helpText(locale: locale) + "\n").utf8))
            return 0
        }
        switch parse(arguments, locale: locale) {
        case .failure(let error):
            StderrLog.write(error.description, prefixed: false)
            return 2
        case .success(let options):
            return probe(options, locale: locale)
        }
    }

    static func parseArguments(
        _ arguments: [String],
        locale: AppLocale = L10n.current
    ) -> Result<ProbeDBOptions, ProbeDBParseError> {
        parse(arguments, locale: locale)
    }

    static func renderReportText(
        chatUUID: String?,
        storePath: String,
        keystoreStatus: KeystoreStatus,
        keystoreError: String?,
        samples: [ProbeDBSample],
        locale: AppLocale = L10n.current
    ) -> String {
        let versionsText = keystoreStatus.loadedVersions.map(String.init).joined(separator: ",")
        let keystoreLine = "\(L10n.probeDBLabelKeystore(locale: locale)): \(keystoreStatus.state) versions=\(versionsText.isEmpty ? "-" : versionsText)"
        var lines = [
            "\(Product.name) probe-db",
            "\(L10n.probeDBLabelStore(locale: locale)): \(storePath)",
            "\(L10n.probeDBLabelChat(locale: locale)): \(chatUUID ?? "-")",
            keystoreLine,
        ]
        if let keystoreError {
            lines.append("\(L10n.probeDBLabelError(locale: locale)): \(keystoreError)")
        }
        lines.append(contentsOf: samples.map { $0.text() })
        return lines.joined(separator: "\n")
    }

    private static func probe(_ options: ProbeDBOptions, locale: AppLocale) -> Int32 {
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
                samples: [],
                locale: locale
            )
        }

        if let pk = options.pk {
            return probePK(
                options: options,
                pk: pk,
                storePath: chatStore.currentPath(),
                keystoreStatus: keystoreStatus,
                decryptor: decryptor,
                locale: locale
            )
        }

        let sampleCount = options.watch || options.samples > 1 ? options.samples : 1
        let started = CFAbsoluteTimeGetCurrent()
        var samples: [ProbeDBSample] = []
        for index in 0..<sampleCount {
            let sampleStart = CFAbsoluteTimeGetCurrent()
            let result = decryptor.readLatestAssistantSnapshot(chatUUID: chatUUID)
            samples.append(sample(
                index: index,
                elapsedMs: Int(((CFAbsoluteTimeGetCurrent() - started) * 1000).rounded()),
                result: result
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
            samples: samples,
            locale: locale
        )
    }

    private static func probePK(
        options: ProbeDBOptions,
        pk: Int64,
        storePath: String,
        keystoreStatus: KeystoreStatus,
        decryptor: ChatMessageDecryptor,
        locale: AppLocale
    ) -> Int32 {
        let rawResult = decryptor.decryptRawProto(pk: pk)
        switch rawResult {
        case .notFound:
            StderrLog.write(L10n.probeDBPKNotFound(pk, locale: locale), prefixed: false)
            return 1
        case .failure(let reason):
            StderrLog.write(L10n.probeDBPKFailed(pk, reason: reason, locale: locale), prefixed: false)
            return 1
        case .decrypted(let row, let keyVersion, let plaintext):
            let versionsText = keystoreStatus.loadedVersions.map(String.init).joined(separator: ",")
            var lines: [String] = [
                "\(Product.name) probe-db",
                "\(L10n.probeDBLabelStore(locale: locale)): \(storePath)",
                "\(L10n.probeDBLabelRow(locale: locale)): pk=\(row.pk) opt=\(row.opt) chat=\(row.chatUUID) idx=\(row.messageIndex) isUser=\(row.isUser ? 1 : 0) uuid=\(row.messageUUID) byteSize=\(row.byteSize) hasArtifacts=\(row.hasTaskArtifacts ? 1 : 0) cipher=\(row.encryptedBytes.count) plain=\(plaintext.count) keyVersion=\(keyVersion)",
                "\(L10n.probeDBLabelKeystore(locale: locale)): \(keystoreStatus.state) versions=\(versionsText.isEmpty ? "-" : versionsText)",
            ]
            if options.dumpProto {
                lines.append("proto:")
                var lineCount = 0
                let maxLines = 10_000
                var truncated = false
                dumpProtobuf(
                    plaintext,
                    indent: 1,
                    maxDepth: 16,
                    maxLines: maxLines,
                    lineCount: &lineCount,
                    truncated: &truncated,
                    into: &lines
                )
                if truncated {
                    lines.append(L10n.probeDBTruncated(maxLines, locale: locale))
                }
            } else if let decoded = try? ChatMessageProto.decode(plaintext) {
                let pairUser = decoded.turnPairUserUUID.isEmpty ? "-" : decoded.turnPairUserUUID
                let tsText = decoded.timestamp.map(String.init) ?? "-"
                lines.append("\(L10n.probeDBLabelDecoded(locale: locale)): textChars=\(decoded.text.count) act=\(decoded.activityBlockCount) t19=\(decoded.thoughtField19Count) t21=\(decoded.thoughtField21Count) comp=\(decoded.completenessState.label) seg=\(decoded.segmentType.label) stopped=\(decoded.wasStopped ? 1 : 0) abort=\(decoded.abortReason.label) deliv=\(decoded.deliveryStatus.label) wait=\(decoded.waitingForUserFromDB ? 1 : 0) consent=\(decoded.hasToolConsentBlock ? 1 : 0) elicit=\(decoded.hasElicitationsBlock ? 1 : 0) goal=\(decoded.latestGoalStatus.label) taskComplete=\(decoded.remyTaskComplete ? 1 : 0) images=\(decoded.generatedImages.count) toolCalls=\(decoded.remyToolCalls.count) actionCards=\(decoded.actionCards.count) pendingCard=\(decoded.pendingActionCard == nil ? 0 : 1) pairUser=\(pairUser) ts=\(tsText)")
            }
            FileHandle.standardOutput.write(Data((lines.joined(separator: "\n") + "\n").utf8))
            return 0
        }
    }

    private static func dumpProtobuf(
        _ data: Data,
        indent: Int,
        maxDepth: Int,
        maxLines: Int,
        lineCount: inout Int,
        truncated: inout Bool,
        into lines: inout [String]
    ) {
        if lineCount >= maxLines {
            truncated = true
            return
        }
        let prefix = String(repeating: "  ", count: indent)
        let base = data.startIndex
        do {
            try ProtobufWireReader.parse(data) { fieldNumber, value in
                guard lineCount < maxLines else {
                    truncated = true
                    return
                }
                lineCount += 1
                switch value {
                case .varint(let raw):
                    lines.append("\(prefix)f\(fieldNumber) (varint) = \(raw)")
                case .fixed64(let raw):
                    lines.append("\(prefix)f\(fieldNumber) (fixed64) = 0x\(String(raw, radix: 16)) (\(raw))")
                case .fixed32(let raw):
                    lines.append("\(prefix)f\(fieldNumber) (fixed32) = 0x\(String(raw, radix: 16)) (\(raw))")
                case .bytes(let range):
                    let start = base + range.lowerBound
                    let end = base + range.upperBound
                    let slice = data[start..<end]
                    if slice.isEmpty {
                        lines.append("\(prefix)f\(fieldNumber) (bytes, 0B) <empty>")
                        return
                    }
                    let copy = Data(slice)
                    let canParseNested = indent < maxDepth && isValidNestedProtobuf(copy)
                    let utf8 = printableUTF8(copy)
                    let startsWithControl = copy[0] == 0x09 || copy[0] == 0x0A || copy[0] == 0x0D
                    if canParseNested && (utf8 == nil || startsWithControl) {
                        lines.append("\(prefix)f\(fieldNumber) (msg, \(copy.count)B):")
                        dumpProtobuf(
                            copy,
                            indent: indent + 1,
                            maxDepth: maxDepth,
                            maxLines: maxLines,
                            lineCount: &lineCount,
                            truncated: &truncated,
                            into: &lines
                        )
                    } else if utf8 != nil {
                        lines.append("\(prefix)f\(fieldNumber) (str, \(copy.count)B)")
                    } else {
                        lines.append("\(prefix)f\(fieldNumber) (bytes, \(copy.count)B)")
                    }
                }
            }
        } catch {
            lines.append("\(prefix)<parse-error: \(error)>")
        }
    }

    private static func isValidNestedProtobuf(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        var count = 0
        var valid = true
        do {
            try ProtobufWireReader.parse(data) { fieldNumber, _ in
                count += 1
                if fieldNumber == 0 || fieldNumber > 10_000 || count > 4096 {
                    valid = false
                }
            }
        } catch {
            return false
        }
        return valid && count > 0
    }

    private static func printableUTF8(_ data: Data) -> String? {
        guard let str = String(data: data, encoding: .utf8) else { return nil }
        for scalar in str.unicodeScalars {
            let v = scalar.value
            if v == 0x09 || v == 0x0A || v == 0x0D { continue }
            if v < 0x20 || v == 0x7F { return nil }
        }
        return str
    }

    private static func emitReport(
        options: ProbeDBOptions,
        ok: Bool,
        chatUUID: String?,
        storePath: String,
        keystoreStatus: KeystoreStatus,
        keystoreError: String?,
        samples: [ProbeDBSample],
        locale: AppLocale
    ) -> Int32 {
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
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            ) else {
                StderrLog.write("probe-db failed to encode report")
                return 1
            }
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data("\n".utf8))
        } else {
            let text = renderReportText(
                chatUUID: chatUUID,
                storePath: storePath,
                keystoreStatus: keystoreStatus,
                keystoreError: keystoreError,
                samples: samples,
                locale: locale
            )
            FileHandle.standardOutput.write(Data((text + "\n").utf8))
        }
        return ok ? 0 : 1
    }

    private static func sample(
        index: Int,
        elapsedMs: Int,
        result: DBReplyReadResult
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
                completionSignal: snapshot.completionSignal.label,
                topLevelFieldNumbers: snapshot.topLevelFieldNumbers,
                unknownTopLevelFields: snapshot.unknownTopLevelFields,
                unhandledMessageTreeFields: snapshot.unhandledMessageTreeFields.map {
                    "f\($0.fieldNumber):w\($0.wireType):\($0.byteSize)B"
                }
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

    private static func parse(_ arguments: [String], locale: AppLocale) -> Result<ProbeDBOptions, ProbeDBParseError> {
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
                    return .failure(ProbeDBParseError(L10n.probeDBErrorSamplesInt(locale: locale)))
                }
                options.samples = value
                index += 1
            case "--interval-ms":
                guard index + 1 < arguments.count, let value = Int(arguments[index + 1]), value > 0 else {
                    return .failure(ProbeDBParseError(L10n.probeDBErrorIntervalInt(locale: locale)))
                }
                options.intervalMs = value
                index += 1
            case "--chat":
                guard index + 1 < arguments.count else {
                    return .failure(ProbeDBParseError(L10n.probeDBErrorChatID(locale: locale)))
                }
                let chatArg = arguments[index + 1]
                if chatArg.hasPrefix("-") {
                    return .failure(ProbeDBParseError(L10n.probeDBErrorChatID(locale: locale)))
                }
                options.chatUUID = chatArg
                index += 1
            case "--pk":
                guard index + 1 < arguments.count else {
                    return .failure(ProbeDBParseError(L10n.probeDBErrorPKValue(locale: locale)))
                }
                let pkArg = arguments[index + 1]
                if pkArg.hasPrefix("-") {
                    return .failure(ProbeDBParseError(L10n.probeDBErrorPKValue(locale: locale)))
                }
                guard let value = Int64(pkArg), value > 0 else {
                    return .failure(ProbeDBParseError(L10n.probeDBErrorPKInt(locale: locale)))
                }
                options.pk = value
                index += 1
            case "--dump-proto":
                options.dumpProto = true
            case "--no-interaction":
                options.allowKeychainInteraction = false
            default:
                return .failure(ProbeDBParseError(L10n.probeDBErrorUnknownArg(argument, locale: locale)))
            }
            index += 1
        }
        if options.samples < 1 || options.samples > 60 {
            return .failure(ProbeDBParseError(L10n.probeDBErrorSamplesRange(locale: locale)))
        }
        if options.intervalMs < 50 || options.intervalMs > 5000 {
            return .failure(ProbeDBParseError(L10n.probeDBErrorIntervalRange(locale: locale)))
        }
        if options.dumpProto, options.pk == nil {
            return .failure(ProbeDBParseError(L10n.probeDBErrorDumpProtoRequiresPK(locale: locale)))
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
