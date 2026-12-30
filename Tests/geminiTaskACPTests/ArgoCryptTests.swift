import CryptoKit
import Foundation

final class ArgoCryptTests {
    private let testKey = SymmetricKey(size: .bits256)
    private let testNonce = Data((0..<12).map { UInt8($0) })

    func runAll() throws {
        try testProtobufWireReaderValues()
        try testProtobufWireReaderSlices()
        testProtobufWireReaderErrors()
        testAccountResolverAlias()
        testAccountResolverAliasRejectsInvalid()
        testAccountResolverAliasMalformedProtobuf()
        try testArgoCryptRoundTrip()
        try testArgoCryptEmptyAndLargePlaintext()
        try testArgoCryptContainerErrors()
        try testArgoCryptDecryptErrors()
        testArgoCryptErrorDescriptions()
        try testChatMessageRoundTrip()
        try testChatMessageEdgeCases()
        try testChatMessageUnknownFieldsSkipped()
        testChatMessageErrors()
        try testChatMessageCompletionSignals()
        try testChatMessageDeliveryStatus()
        try testChatMessageBlocks()
        try testChatMessageThinkingState()
        try testChatMessageRemyProcessingStates()
        try testChatMessageTimestampAndModelName()
        try testModelNameNormalizerAndProtoAttributionParsing()
        try testChatMessageMalformedNestedFields()
        try testChatMessagePhase2RegressionGuards()
        try testChatMessageSeparatesF21ThinkingFromF31RemyStatus()
        try test2045F21F31ObservationSequenceKeepsThoughtsOnF21()
        try test2147F21WebSearchStatusDoesNotEnterThoughts()
        testDecodedToolCallDisplayTitlePrecedence()
        try testChatMessageDecodeThreeSharedExecutionToolCalls()
        try testLongRemyF31CompletionIsNotTruncated()
        try testRemyControlPlaneSurvivesDisplayCaps()
        try testToolCallMergeTruncationPrecision()
        try testRemyDefaultDisplayCapPreservesCompletion()
        try testRemyPastDisplayCapUpdatesExistingCallsOnly()
        try testTopLevelF19ControlPlaneSurvivesCap()
        try testControlPlaneTruncatedPastTreeAndBlockCaps()
        try testControlPlaneTruncatedNestedFieldsInsideF19AndF31()
    }

    func testControlPlaneTruncatedNestedFieldsInsideF19AndF31() throws {
        var noisyBlock = Data()
        for field in UInt64(100)...UInt64(110) {
            ProtobufWireWriter.appendVarintField(field, 1, to: &noisyBlock)
        }
        var tree = Data()
        ProtobufWireWriter.appendBytes(1, noisyBlock, to: &tree)
        let f19Decoded = try ChatMessageProto.decode(
            ChatMessageProto.encodeForTesting(
                messageUUID: "m-f19-nested",
                text: "t",
                chatUUID: "c",
                messageTree: tree
            ),
            limits: ChatMessageDecodeLimits(maxNestedFields: 4)
        )
        XCTAssertTrue(f19Decoded.controlPlaneTruncated)

        var noisyRemy = Data()
        for field in UInt64(10)...UInt64(20) {
            ProtobufWireWriter.appendVarintField(field, 1, to: &noisyRemy)
        }
        let f31Decoded = try ChatMessageProto.decode(
            ChatMessageProto.encodeForTesting(
                messageUUID: "m-f31-nested",
                text: "t",
                chatUUID: "c",
                remyProcessingStates: [noisyRemy]
            ),
            limits: ChatMessageDecodeLimits(maxNestedFields: 4)
        )
        XCTAssertTrue(f31Decoded.controlPlaneTruncated)
    }

    func testControlPlaneTruncatedPastTreeAndBlockCaps() throws {
        let filler = ChatMessageProto.encodeMessageTreeForTesting()
        var pastTreeCap = Data()
        ProtobufWireWriter.appendString(1, "m-tree", to: &pastTreeCap)
        ProtobufWireWriter.appendString(3, "x", to: &pastTreeCap)
        ProtobufWireWriter.appendString(5, "c", to: &pastTreeCap)
        for _ in 0..<65 {
            ProtobufWireWriter.appendBytes(19, filler, to: &pastTreeCap)
        }
        ProtobufWireWriter.appendVarintField(32, ChatMessageCompletenessState.complete.rawValue, to: &pastTreeCap)
        let treeDecoded = try ChatMessageProto.decode(pastTreeCap)
        XCTAssertTrue(treeDecoded.controlPlaneTruncated)
        XCTAssertNil(treeDecoded.pendingActionCard)
        XCTAssertNotEqual(treeDecoded.completionSignal, .complete)

        var blockTree = Data()
        for _ in 0..<4097 {
            var block = Data()
            ProtobufWireWriter.appendBytes(13, Data(), to: &block)
            ProtobufWireWriter.appendBytes(1, block, to: &blockTree)
        }
        let blockDecoded = try ChatMessageProto.decode(
            ChatMessageProto.encodeForTesting(
                messageUUID: "m-block",
                text: "blocked",
                chatUUID: "c",
                completenessState: .complete,
                messageTree: blockTree
            )
        )
        XCTAssertTrue(blockDecoded.controlPlaneTruncated)
        XCTAssertNil(blockDecoded.pendingActionCard)

        let nestedDecoded = try ChatMessageProto.decode(
            ChatMessageProto.encodeForTesting(
                messageUUID: "m-nested",
                text: "n",
                chatUUID: "c",
                turnPairUserUUID: "u",
                turnPairAssistantUUID: "a"
            ),
            limits: ChatMessageDecodeLimits(maxNestedFields: 1)
        )
        XCTAssertTrue(nestedDecoded.controlPlaneTruncated)
    }

    func testProtobufWireReaderValues() throws {
        var data = Data()
        ProtobufWireWriter.appendVarintField(1, 300, to: &data)
        ProtobufWireWriter.appendFixed64(2, 0x0102030405060708, to: &data)
        ProtobufWireWriter.appendBytes(3, Data([0xAA, 0xBB, 0xCC]), to: &data)
        ProtobufWireWriter.appendFixed32(4, 0xDEADBEEF, to: &data)
        ProtobufWireWriter.appendString(5, "hi", to: &data)
        ProtobufWireWriter.appendVarintField(6, UInt64.max, to: &data)

        var seen: [(UInt64, ProtobufWireValue)] = []
        try ProtobufWireReader.parse(data) { field, value in
            seen.append((field, value))
        }
        XCTAssertEqual(seen.count, 6)
        XCTAssertEqual(seen[0].0, 1)
        XCTAssertEqual(seen[0].1, .varint(300))
        XCTAssertEqual(seen[1].0, 2)
        XCTAssertEqual(seen[1].1, .fixed64(0x0102030405060708))
        XCTAssertEqual(seen[2].0, 3)
        if case .bytes(let range) = seen[2].1 {
            XCTAssertEqual(range, 14..<17)
            XCTAssertEqual(Array(data[range]), [0xAA, 0xBB, 0xCC])
        } else {
            TestLog.fail("expected bytes for field 3")
        }
        XCTAssertEqual(seen[3].0, 4)
        XCTAssertEqual(seen[3].1, .fixed32(0xDEADBEEF))
        XCTAssertEqual(seen[4].0, 5)
        if case .bytes(let range) = seen[4].1 {
            XCTAssertEqual(String(data: data[range], encoding: .utf8), "hi")
        } else {
            TestLog.fail("expected bytes for field 5")
        }
        XCTAssertEqual(seen[5].0, 6)
        XCTAssertEqual(seen[5].1, .varint(UInt64.max))

        let bytes = [UInt8](data)
        var bufferFields: [UInt64] = []
        try bytes.withUnsafeBufferPointer { buffer in
            try ProtobufWireReader.parse(buffer) { field, value in
                bufferFields.append(field)
                if field == 3, case .bytes(let range) = value {
                    XCTAssertEqual(Array(buffer[range]), [0xAA, 0xBB, 0xCC])
                }
            }
        }
        XCTAssertEqual(bufferFields, [1, 2, 3, 4, 5, 6])

        do {
            try ProtobufWireReader.parse(data) { _, _ in throw VisitorStop.stop }
            TestLog.fail("expected visitor error")
        } catch let error as VisitorStop {
            XCTAssertEqual(error, .stop)
        } catch {
            TestLog.fail("unexpected error \(error)")
        }
    }

    func testProtobufWireReaderSlices() throws {
        var data = Data([0xFF, 0xFF])
        ProtobufWireWriter.appendVarintField(1, 7, to: &data)
        ProtobufWireWriter.appendBytes(2, Data([0x41, 0x42]), to: &data)
        let slice = data[2...]
        var fields: [UInt64] = []
        try ProtobufWireReader.parse(slice) { field, value in
            fields.append(field)
            if field == 2, case .bytes(let range) = value {
                XCTAssertEqual(range, 4..<6)
                let base = slice.startIndex
                let bytes = slice[(base + range.lowerBound)..<(base + range.upperBound)]
                XCTAssertEqual(Array(bytes), [0x41, 0x42])
            }
        }
        XCTAssertEqual(fields, [1, 2])
    }

    func testProtobufWireReaderErrors() {
        expectWireError(.truncated) { try parseWire(Data([0x08])) }
        expectWireError(.truncated) { try parseWire(Data([0x08, 0x80])) }
        expectWireError(.truncated) { try parseWire(Data([0x09, 0x01, 0x02])) }
        expectWireError(.truncated) { try parseWire(Data([0x0D, 0x01])) }
        expectWireError(.truncated) { try parseWire(Data([0x0A, 0x05, 0x41])) }
        expectWireError(.truncated) { try parseWire(Data([0x0A, 0x80])) }

        expectWireError(.malformedVarint) {
            try parseWire(Data([0x08] + Array(repeating: 0x80, count: 9) + [0x02]))
        }
        expectWireError(.malformedVarint) {
            try parseWire(Data([0x08] + Array(repeating: 0x80, count: 10) + [0x00]))
        }

        expectWireError(.invalidFieldNumber) { try parseWire(Data([0x00, 0x01])) }
        expectWireError(.invalidFieldNumber) { try parseWire(Data([0x02, 0x00])) }

        expectWireError(.unsupportedWireType(3)) { try parseWire(Data([0x0B])) }
        expectWireError(.unsupportedWireType(4)) { try parseWire(Data([0x0C])) }
        expectWireError(.unsupportedWireType(6)) { try parseWire(Data([0x0E])) }
        expectWireError(.unsupportedWireType(7)) { try parseWire(Data([0x0F])) }
    }

    func testAccountResolverAlias() {
        var config = Data()
        ProtobufWireWriter.appendVarintField(1, 42, to: &config)
        ProtobufWireWriter.appendString(4, "user1", to: &config)
        ProtobufWireWriter.appendString(2, "ignored", to: &config)
        XCTAssertEqual(AccountResolver.parseActiveUserAlias(config), "user1")

        var cleared = Data()
        ProtobufWireWriter.appendString(4, "user1", to: &cleared)
        ProtobufWireWriter.appendString(4, "", to: &cleared)
        XCTAssertNil(AccountResolver.parseActiveUserAlias(cleared))

        var empty = Data()
        ProtobufWireWriter.appendString(4, "", to: &empty)
        XCTAssertNil(AccountResolver.parseActiveUserAlias(empty))

        var replaced = Data()
        ProtobufWireWriter.appendString(4, "user1", to: &replaced)
        ProtobufWireWriter.appendString(4, "", to: &replaced)
        ProtobufWireWriter.appendString(4, "user2", to: &replaced)
        XCTAssertEqual(AccountResolver.parseActiveUserAlias(replaced), "user2")

        var mixed = Data()
        ProtobufWireWriter.appendFixed64(3, 0x1122334455667788, to: &mixed)
        ProtobufWireWriter.appendFixed32(5, 0xAABBCCDD, to: &mixed)
        ProtobufWireWriter.appendVarintField(6, 9, to: &mixed)
        ProtobufWireWriter.appendString(4, "ascii-user_1!~", to: &mixed)
        XCTAssertEqual(AccountResolver.parseActiveUserAlias(mixed), "ascii-user_1!~")

        var varintField4 = Data()
        ProtobufWireWriter.appendVarintField(4, 1, to: &varintField4)
        XCTAssertNil(AccountResolver.parseActiveUserAlias(varintField4))

        let sliced = Data([0xFF]) + config
        XCTAssertEqual(AccountResolver.parseActiveUserAlias(sliced[1...]), "user1")

        XCTAssertNil(AccountResolver.parseActiveUserAlias(Data()))
    }

    func testAccountResolverAliasRejectsInvalid() {
        let invalidAliases = [
            "user 1",
            " user1",
            "user1 ",
            "user1\n",
            "user\t1",
            "user\u{7F}",
            "user\u{01}",
            "用户1",
            "   ",
        ]
        for alias in invalidAliases {
            var config = Data()
            ProtobufWireWriter.appendString(4, alias, to: &config)
            XCTAssertNil(AccountResolver.parseActiveUserAlias(config), "alias \(alias.debugDescription)")
        }
    }

    func testAccountResolverAliasMalformedProtobuf() {
        let malformed = [
            Data([0x08, 0x80]),
            Data([0x22, 0x05, 0x41]),
            Data([0x00, 0x01]),
            Data([0x0B]),
            Data([0x08] + Array(repeating: 0x80, count: 9) + [0x02]),
        ]
        for data in malformed {
            XCTAssertNil(AccountResolver.parseActiveUserAlias(data))
        }

        var badUTF8 = Data()
        ProtobufWireWriter.appendBytes(4, Data([0xFF, 0xFE]), to: &badUTF8)
        XCTAssertNil(AccountResolver.parseActiveUserAlias(badUTF8))

        var laterInvalid = Data()
        ProtobufWireWriter.appendString(4, "user1", to: &laterInvalid)
        ProtobufWireWriter.appendString(4, "bad alias", to: &laterInvalid)
        XCTAssertNil(AccountResolver.parseActiveUserAlias(laterInvalid))
    }

    func testArgoCryptRoundTrip() throws {
        let plaintext = Data("hello argo".utf8)
        for includeTag in [true, false] {
            let containerData = try ArgoCrypt.encryptForTesting(
                plaintext: plaintext,
                key: testKey,
                keyID: 2,
                keyVersion: 1,
                nonce: testNonce,
                includeTagInLength: includeTag
            )
            let parsed = try ArgoCrypt.parseContainer(containerData)
            XCTAssertEqual(parsed.preamble.keyID, 2)
            XCTAssertEqual(parsed.preamble.keyVersion, 1)
            XCTAssertEqual(parsed.preamble.dataFormat, 1)
            XCTAssertEqual(parsed.preamble.nonce, testNonce)
            let expectedLength = includeTag
                ? UInt64(plaintext.count + ArgoCrypt.gcmTagLength)
                : UInt64(plaintext.count)
            XCTAssertEqual(parsed.preamble.ciphertextLength, expectedLength)
            XCTAssertEqual(parsed.ciphertextWithTag.count, plaintext.count + ArgoCrypt.gcmTagLength)
            XCTAssertTrue(containerData.starts(with: Data(ArgoCrypt.magic)))

            var lookedUp: (keyID: UInt32, version: UInt32)?
            let result = try ArgoCrypt.decrypt(containerData) { keyID, version in
                lookedUp = (keyID, version)
                return self.testKey
            }
            XCTAssertEqual(lookedUp?.keyID, 2)
            XCTAssertEqual(lookedUp?.version, 1)
            XCTAssertEqual(result.preamble, parsed.preamble)
            XCTAssertEqual(result.plaintext, plaintext)
        }
    }

    func testArgoCryptEmptyAndLargePlaintext() throws {
        for includeTag in [true, false] {
            let empty = try ArgoCrypt.encryptForTesting(
                plaintext: Data(),
                key: testKey,
                nonce: testNonce,
                includeTagInLength: includeTag
            )
            let parsedEmpty = try ArgoCrypt.parseContainer(empty)
            XCTAssertEqual(parsedEmpty.ciphertextWithTag.count, ArgoCrypt.gcmTagLength)
            XCTAssertEqual(parsedEmpty.preamble.ciphertextLength, includeTag ? 16 : 0)
            let openedEmpty = try ArgoCrypt.decrypt(empty) { _, _ in self.testKey }
            XCTAssertEqual(openedEmpty.plaintext, Data())
        }

        let large = Data((0..<250_000).map { UInt8(truncatingIfNeeded: ($0 &* 31) &+ 7) })
        let encrypted = try ArgoCrypt.encryptForTesting(
            plaintext: large,
            key: testKey,
            nonce: testNonce
        )
        let opened = try ArgoCrypt.decrypt(encrypted) { _, _ in self.testKey }
        XCTAssertEqual(opened.plaintext, large)
    }

    func testArgoCryptContainerErrors() throws {
        let valid = try ArgoCrypt.encryptForTesting(
            plaintext: Data("payload".utf8),
            key: testKey,
            nonce: testNonce
        )
        expectArgoError(.truncated) { _ = try ArgoCrypt.parseContainer(Data()) }
        expectArgoError(.truncated) {
            _ = try ArgoCrypt.parseContainer(Data(ArgoCrypt.magic.prefix(4)))
        }
        expectArgoError(.truncated) { _ = try ArgoCrypt.parseContainer(Data(ArgoCrypt.magic)) }

        var wrongMagic = valid
        wrongMagic[0] = 0x00
        expectArgoError(.invalidMagic) { _ = try ArgoCrypt.parseContainer(wrongMagic) }

        var zeroLength = Data(ArgoCrypt.magic)
        zeroLength.append(contentsOf: [0, 0, 0, 0])
        zeroLength.append(Data(repeating: 0x08, count: 16))
        expectArgoError(.invalidPreambleLength(0)) { _ = try ArgoCrypt.parseContainer(zeroLength) }

        var hugeLength = Data(ArgoCrypt.magic)
        let huge = UInt32(ArgoCrypt.maxPreambleLength + 1)
        hugeLength.append(contentsOf: [
            UInt8(huge & 0xFF),
            UInt8((huge >> 8) & 0xFF),
            UInt8((huge >> 16) & 0xFF),
            UInt8((huge >> 24) & 0xFF),
        ])
        expectArgoError(.invalidPreambleLength(ArgoCrypt.maxPreambleLength + 1)) {
            _ = try ArgoCrypt.parseContainer(hugeLength)
        }

        var shortPreamble = Data(ArgoCrypt.magic)
        shortPreamble.append(contentsOf: [10, 0, 0, 0, 0x08])
        expectArgoError(.truncated) { _ = try ArgoCrypt.parseContainer(shortPreamble) }

        let preamble = makePreamble(nonce: testNonce, ciphertextLength: 0)
        let shortCiphertext = makeContainer(
            preamble: preamble,
            ciphertextWithTag: Data(repeating: 0, count: 15)
        )
        expectArgoError(.truncated) { _ = try ArgoCrypt.parseContainer(shortCiphertext) }

        let malformed = makeContainer(
            preamble: Data([0x08, 0x80]),
            ciphertextWithTag: Data(repeating: 0, count: 16)
        )
        expectMalformedPreamble { _ = try ArgoCrypt.parseContainer(malformed) }

        var wrongNonceType = Data()
        ProtobufWireWriter.appendVarintField(1, 2, to: &wrongNonceType)
        ProtobufWireWriter.appendVarintField(3, 1, to: &wrongNonceType)
        ProtobufWireWriter.appendVarintField(4, 1, to: &wrongNonceType)
        expectMalformedPreamble {
            _ = try ArgoCrypt.parseContainer(makeContainer(
                preamble: wrongNonceType,
                ciphertextWithTag: Data(repeating: 0, count: 16)
            ))
        }

        var overflowKeyID = Data()
        ProtobufWireWriter.appendVarintField(1, UInt64(UInt32.max) + 1, to: &overflowKeyID)
        ProtobufWireWriter.appendVarintField(3, 1, to: &overflowKeyID)
        ProtobufWireWriter.appendBytes(4, testNonce, to: &overflowKeyID)
        expectMalformedPreamble {
            _ = try ArgoCrypt.parseContainer(makeContainer(
                preamble: overflowKeyID,
                ciphertextWithTag: Data(repeating: 0, count: 16)
            ))
        }

        var overflowFormat = Data()
        ProtobufWireWriter.appendVarintField(1, 2, to: &overflowFormat)
        ProtobufWireWriter.appendVarintField(3, UInt64(UInt32.max) + 1, to: &overflowFormat)
        ProtobufWireWriter.appendBytes(4, testNonce, to: &overflowFormat)
        expectMalformedPreamble {
            _ = try ArgoCrypt.parseContainer(makeContainer(
                preamble: overflowFormat,
                ciphertextWithTag: Data(repeating: 0, count: 16)
            ))
        }

        let format2 = makePreamble(dataFormat: 2, nonce: testNonce, ciphertextLength: 0)
        expectArgoError(.unsupportedDataFormat(2)) {
            _ = try ArgoCrypt.parseContainer(makeContainer(
                preamble: format2,
                ciphertextWithTag: Data(repeating: 0, count: 16)
            ))
        }
        let missingFormat = makePreamble(
            includeDataFormat: false,
            nonce: testNonce,
            ciphertextLength: 0
        )
        expectArgoError(.unsupportedDataFormat(0)) {
            _ = try ArgoCrypt.parseContainer(makeContainer(
                preamble: missingFormat,
                ciphertextWithTag: Data(repeating: 0, count: 16)
            ))
        }

        for length in [0, 11, 13] {
            let badNonce = makePreamble(
                nonce: Data(repeating: 0x22, count: length),
                ciphertextLength: 0
            )
            expectArgoError(.invalidNonceLength(length)) {
                _ = try ArgoCrypt.parseContainer(makeContainer(
                    preamble: badNonce,
                    ciphertextWithTag: Data(repeating: 0, count: 16)
                ))
            }
        }

        let mismatch = makePreamble(nonce: testNonce, ciphertextLength: 5)
        expectArgoError(.ciphertextLengthMismatch(expected: 5, actual: 28)) {
            _ = try ArgoCrypt.parseContainer(makeContainer(
                preamble: mismatch,
                ciphertextWithTag: Data(repeating: 0, count: 28)
            ))
        }
    }

    func testArgoCryptDecryptErrors() throws {
        let wrongKeyID = try ArgoCrypt.encryptForTesting(
            plaintext: Data("secret".utf8),
            key: testKey,
            keyID: 1,
            keyVersion: 1,
            nonce: testNonce
        )
        let parsedWrongKeyID = try ArgoCrypt.parseContainer(wrongKeyID)
        XCTAssertEqual(parsedWrongKeyID.preamble.keyID, 1)
        var lookupCount = 0
        expectArgoError(.disallowedKeyID(1)) {
            _ = try ArgoCrypt.decrypt(wrongKeyID) { _, _ in
                lookupCount += 1
                return self.testKey
            }
        }
        XCTAssertEqual(lookupCount, 0)

        let valid = try ArgoCrypt.encryptForTesting(
            plaintext: Data("secret".utf8),
            key: testKey,
            keyID: 2,
            keyVersion: 7,
            nonce: testNonce
        )

        var seenKeyID: UInt32?
        var seenVersion: UInt32?
        expectArgoError(.missingKey(keyID: 2, version: 7)) {
            _ = try ArgoCrypt.decrypt(valid) { keyID, version in
                seenKeyID = keyID
                seenVersion = version
                return nil
            }
        }
        XCTAssertEqual(seenKeyID, 2)
        XCTAssertEqual(seenVersion, 7)

        do {
            _ = try ArgoCrypt.decrypt(valid) { _, _ in throw LookupFailure.denied }
            TestLog.fail("expected lookup error to propagate")
        } catch let error as LookupFailure {
            XCTAssertEqual(error, .denied)
        } catch {
            TestLog.fail("expected LookupFailure, got \(error)")
        }

        var tamperedCiphertext = valid
        tamperedCiphertext[tamperedCiphertext.count - 20] ^= 0x01
        expectArgoError(.decryptionFailed) {
            _ = try ArgoCrypt.decrypt(tamperedCiphertext) { _, _ in self.testKey }
        }

        var tamperedTag = valid
        tamperedTag[tamperedTag.count - 1] ^= 0x01
        expectArgoError(.decryptionFailed) {
            _ = try ArgoCrypt.decrypt(tamperedTag) { _, _ in self.testKey }
        }

        let wrongKey = SymmetricKey(size: .bits256)
        expectArgoError(.decryptionFailed) {
            _ = try ArgoCrypt.decrypt(valid) { _, _ in wrongKey }
        }

        expectArgoError(.invalidNonceLength(8)) {
            _ = try ArgoCrypt.encryptForTesting(
                plaintext: Data(),
                key: self.testKey,
                nonce: Data(repeating: 0, count: 8)
            )
        }
    }

    func testArgoCryptErrorDescriptions() {
        let errors: [ArgoCryptError] = [
            .truncated,
            .invalidMagic,
            .invalidPreambleLength(0),
            .malformedPreamble("x"),
            .disallowedKeyID(1),
            .unsupportedDataFormat(2),
            .invalidNonceLength(3),
            .ciphertextLengthMismatch(expected: 1, actual: 2),
            .missingKey(keyID: 2, version: 1),
            .decryptionFailed,
        ]
        for error in errors {
            XCTAssertFalse(error.description.isEmpty)
        }
    }

    func testChatMessageRoundTrip() throws {
        XCTAssertEqual(ChatMessageProto.senderFrontendAgent, 2)
        let encoded = ChatMessageProto.encodeForTesting(
            messageUUID: "msg-uuid-1",
            sender: 2,
            text: "hello 世界\nline2",
            chatUUID: "chat-uuid-1",
            extraVarints: [13: 1_700_000_000, 19: 1, 21: 1, 32: 2, 41: 0],
            activityBlocks: 3
        )
        let decoded = try ChatMessageProto.decode(encoded)
        XCTAssertEqual(decoded.messageUUID, "msg-uuid-1")
        XCTAssertEqual(decoded.sender, 2)
        XCTAssertEqual(decoded.text, "hello 世界\nline2")
        XCTAssertEqual(decoded.chatUUID, "chat-uuid-1")
        XCTAssertEqual(decoded.timestamp, 1_700_000_000)
        XCTAssertEqual(decoded.thoughtField19Count, 1)
        XCTAssertEqual(decoded.thoughtField21Count, 1)
        XCTAssertEqual(decoded.activityBlockCount, 3)
        XCTAssertEqual(decoded.topLevelVarints[2], 2)
        XCTAssertEqual(decoded.topLevelVarints[13], 1_700_000_000)
        XCTAssertEqual(decoded.topLevelVarints[19], 1)
        XCTAssertEqual(decoded.topLevelVarints[21], 1)
        XCTAssertEqual(decoded.topLevelVarints[32], 2)
        XCTAssertEqual(decoded.topLevelVarints[41], 0)
        XCTAssertNil(decoded.topLevelVarints[31])
        XCTAssertEqual(decoded.topLevelFieldNumbers, [1, 2, 3, 5, 13, 19, 21, 31, 32, 41])

        let padded = Data([0xFF, 0xFE]) + encoded
        let decodedSlice = try ChatMessageProto.decode(padded[2...])
        XCTAssertEqual(decodedSlice, decoded)
    }

    func testChatMessageEdgeCases() throws {
        var missingText = Data()
        ProtobufWireWriter.appendString(1, "m-1", to: &missingText)
        ProtobufWireWriter.appendVarintField(2, 2, to: &missingText)
        ProtobufWireWriter.appendString(5, "c-1", to: &missingText)
        let missing = try ChatMessageProto.decode(missingText)
        XCTAssertEqual(missing.text, "")
        XCTAssertNil(missing.timestamp)
        XCTAssertEqual(missing.topLevelFieldNumbers, [1, 2, 5])

        let emptyText = ChatMessageProto.encodeForTesting(messageUUID: "m-2", text: "", chatUUID: "c-2")
        let decodedEmpty = try ChatMessageProto.decode(emptyText)
        XCTAssertEqual(decodedEmpty.text, "")
        XCTAssertEqual(decodedEmpty.topLevelFieldNumbers, [1, 2, 3, 5])

        var blocks = Data()
        ProtobufWireWriter.appendString(1, "m-3", to: &blocks)
        ProtobufWireWriter.appendVarintField(2, 2, to: &blocks)
        ProtobufWireWriter.appendString(3, "answer", to: &blocks)
        ProtobufWireWriter.appendString(5, "c-3", to: &blocks)
        var nested = Data()
        ProtobufWireWriter.appendString(1, "inner", to: &nested)
        ProtobufWireWriter.appendBytes(13, nested, to: &blocks)
        ProtobufWireWriter.appendBytes(19, Data([0x08, 0x01]), to: &blocks)
        ProtobufWireWriter.appendBytes(19, Data(), to: &blocks)
        ProtobufWireWriter.appendBytes(21, Data([0x0A, 0x02, 0xFF, 0xFE]), to: &blocks)
        ProtobufWireWriter.appendBytes(31, nested, to: &blocks)
        ProtobufWireWriter.appendBytes(31, Data(), to: &blocks)
        let decodedBlocks = try ChatMessageProto.decode(blocks)
        XCTAssertEqual(decodedBlocks.text, "answer")
        XCTAssertNil(decodedBlocks.timestamp)
        XCTAssertEqual(decodedBlocks.thoughtField19Count, 2)
        XCTAssertEqual(decodedBlocks.thoughtField21Count, 1)
        XCTAssertEqual(decodedBlocks.activityBlockCount, 2)
        XCTAssertEqual(decodedBlocks.topLevelFieldNumbers, [1, 2, 3, 5, 13, 19, 21, 31])
        XCTAssertEqual(decodedBlocks.topLevelVarints.count, 1)
        XCTAssertEqual(decodedBlocks.topLevelVarints[2], 2)
    }

    func testChatMessageUnknownFieldsSkipped() throws {
        var data = ChatMessageProto.encodeForTesting(
            messageUUID: "m-4",
            text: "keep me",
            chatUUID: "c-4"
        )
        ProtobufWireWriter.appendVarintField(99, 123, to: &data)
        ProtobufWireWriter.appendFixed64(100, 0x0102030405060708, to: &data)
        ProtobufWireWriter.appendBytes(101, Data([0xFF, 0x00, 0xFE]), to: &data)
        ProtobufWireWriter.appendFixed32(102, 0xDEADBEEF, to: &data)
        let decoded = try ChatMessageProto.decode(data)
        XCTAssertEqual(decoded.messageUUID, "m-4")
        XCTAssertEqual(decoded.text, "keep me")
        XCTAssertEqual(decoded.chatUUID, "c-4")
        XCTAssertEqual(decoded.topLevelVarints[99], 123)
        XCTAssertEqual(decoded.topLevelFieldNumbers, [1, 2, 3, 5, 99, 100, 101, 102])
    }

    func testChatMessageErrors() {
        var badText = Data()
        ProtobufWireWriter.appendString(1, "m-5", to: &badText)
        ProtobufWireWriter.appendBytes(3, Data([0xFF, 0xFE]), to: &badText)
        expectChatError(.invalidUTF8(field: 3)) { _ = try ChatMessageProto.decode(badText) }

        var badUUID = Data()
        ProtobufWireWriter.appendBytes(1, Data([0xC0, 0xAF]), to: &badUUID)
        expectChatError(.invalidUTF8(field: 1)) { _ = try ChatMessageProto.decode(badUUID) }

        var badChat = Data()
        ProtobufWireWriter.appendBytes(5, Data([0xED, 0xA0, 0x80]), to: &badChat)
        expectChatError(.invalidUTF8(field: 5)) { _ = try ChatMessageProto.decode(badChat) }

        expectChatError(.malformedProtobuf(.truncated)) {
            _ = try ChatMessageProto.decode(Data([0x0A, 0x05, 0x41]))
        }
        expectChatError(.malformedProtobuf(.truncated)) {
            _ = try ChatMessageProto.decode(Data([0x1A, 0x80]))
        }
        expectChatError(.malformedProtobuf(.invalidFieldNumber)) {
            _ = try ChatMessageProto.decode(Data([0x00, 0x01]))
        }
        expectChatError(.malformedProtobuf(.unsupportedWireType(3))) {
            _ = try ChatMessageProto.decode(Data([0x0B]))
        }
        expectChatError(.malformedProtobuf(.malformedVarint)) {
            _ = try ChatMessageProto.decode(Data([0x10] + Array(repeating: 0x80, count: 9) + [0x02]))
        }
    }

    func testChatMessageCompletionSignals() throws {
        let unknown = try ChatMessageProto.decode(
            ChatMessageProto.encodeForTesting(messageUUID: "m", text: "answer", chatUUID: "c")
        )
        XCTAssertEqual(unknown.completionSignal, .unknown)
        XCTAssertEqual(unknown.role, .unspecified)
        XCTAssertEqual(unknown.segmentType, .unspecified)
        XCTAssertEqual(unknown.completenessState, .unspecified)
        XCTAssertEqual(unknown.abortReason, .unspecified)
        XCTAssertEqual(unknown.completionSignal.label, "unknown")

        let partial = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            completenessState: .partial
        ))
        XCTAssertEqual(partial.completenessState, .partial)
        XCTAssertEqual(partial.completionSignal, .streaming)

        let complete = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            completenessState: .complete
        ))
        XCTAssertEqual(complete.completenessState, .complete)
        XCTAssertEqual(complete.completionSignal, .complete)

        let partialSegment = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            segmentType: .partial
        ))
        XCTAssertEqual(partialSegment.segmentType, .partial)
        XCTAssertEqual(partialSegment.completionSignal, .streaming)

        let finalSegment = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            segmentType: .final
        ))
        XCTAssertEqual(finalSegment.segmentType, .final)
        XCTAssertEqual(finalSegment.completionSignal, .complete)

        let stopped = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            completenessState: .complete,
            wasStopped: true
        ))
        XCTAssertTrue(stopped.wasStopped)
        XCTAssertEqual(stopped.completionSignal, .stopped)

        let aborted = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            completenessState: .complete,
            abortReason: .userStopped
        ))
        XCTAssertEqual(aborted.abortReason, .userStopped)
        XCTAssertEqual(aborted.abortReason.label, "user_stopped")
        XCTAssertEqual(aborted.completionSignal, .stopped)

        let unknownAbort = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            abortReason: .unknown(42)
        ))
        XCTAssertEqual(unknownAbort.abortReason, .unknown(42))
        XCTAssertEqual(unknownAbort.abortReason.rawValue, 42)
        XCTAssertTrue(unknownAbort.hasNonUserAbort)
        XCTAssertFalse(unknownAbort.completionSignal == .stopped)

        let agentRole = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            role: .agent
        ))
        XCTAssertEqual(agentRole.role, .agent)
        XCTAssertEqual(agentRole.role.rawValue, 2)
        XCTAssertEqual(agentRole.role.label, "agent")

        XCTAssertEqual(ChatMessageRole(raw: 6), .pcontext)
        XCTAssertEqual(ChatMessageRole(raw: 7), .sianProfile)
        XCTAssertEqual(ChatMessageRole(raw: 9), .error)
        XCTAssertEqual(ChatMessageRole(raw: 123), .unknown(123))
        XCTAssertEqual(ChatMessageRole(raw: 123).label, "unknown(123)")
        XCTAssertEqual(ChatMessageSegmentType(raw: 99), .unknown(99))
        XCTAssertEqual(ChatMessageCompletenessState(raw: 99), .unknown(99))
        XCTAssertEqual(ChatMessageAbortReason(raw: 5), .serverResponseAborted)
        XCTAssertEqual(ChatMessageAbortReason(raw: 5).rawValue, 5)
        XCTAssertEqual(RemyGoalStatus(raw: 4), .running)
        XCTAssertEqual(RemyGoalStatus(raw: 4).label, "running")
        XCTAssertEqual(RemyGoalStatus(raw: 9), .unknown(9))
        XCTAssertEqual(
            ChatMessageDeliveryStatus.pending(retryCount: 2).label,
            "pending(retry:2)"
        )
        XCTAssertEqual(
            ChatMessageDeliveryStatus.failed(message: "secret body", retryable: true, isAuthError: false).label,
            "failed(retryable:true,auth:false)"
        )
    }

    func testChatMessageDeliveryStatus() throws {
        let pending = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            completenessState: .complete,
            deliveryStatus: .pending(retryCount: 3)
        ))
        XCTAssertEqual(pending.deliveryStatus, .pending(retryCount: 3))
        XCTAssertNil(pending.deliveryFailureMessage)
        XCTAssertEqual(pending.completionSignal, .streaming)

        let delivered = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            completenessState: .complete,
            deliveryStatus: .delivered(messageIndex: 7)
        ))
        XCTAssertEqual(delivered.deliveryStatus, .delivered(messageIndex: 7))
        XCTAssertNil(delivered.deliveryFailureMessage)
        XCTAssertEqual(delivered.completionSignal, .complete)

        let failed = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            completenessState: .complete,
            deliveryStatus: .failed(message: "network down", retryable: true, isAuthError: false)
        ))
        XCTAssertEqual(
            failed.deliveryStatus,
            .failed(message: "network down", retryable: true, isAuthError: false)
        )
        XCTAssertEqual(failed.deliveryFailureMessage, "network down")

        let authFailed = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            deliveryStatus: .failed(message: "", retryable: false, isAuthError: true)
        ))
        XCTAssertEqual(authFailed.deliveryFailureMessage, "delivery failed")
        XCTAssertEqual(authFailed.completionSignal, .unknown)
    }

    func testChatMessageBlocks() throws {
        let consent = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            completenessState: .complete,
            messageTree: ChatMessageProto.encodeMessageTreeForTesting(hasToolConsentBlock: true)
        ))
        XCTAssertEqual(consent.thoughtField19Count, 1)
        XCTAssertTrue(consent.hasToolConsentBlock)
        XCTAssertFalse(consent.hasElicitationsBlock)
        XCTAssertFalse(consent.waitingForUserFromDB)
        XCTAssertEqual(consent.completionSignal, .streaming)

        let elicitation = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            completenessState: .complete,
            messageTree: ChatMessageProto.encodeMessageTreeForTesting(hasElicitationsBlock: true)
        ))
        XCTAssertFalse(elicitation.hasToolConsentBlock)
        XCTAssertTrue(elicitation.hasElicitationsBlock)
        XCTAssertFalse(elicitation.waitingForUserFromDB)
        XCTAssertEqual(elicitation.completionSignal, .complete)

        let blockedElicitation = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            completenessState: .complete,
            messageTree: ChatMessageProto.encodeMessageTreeForTesting(hasElicitationsBlock: true),
            remyProcessingStates: [
                ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .blocked)
            ]
        ))
        XCTAssertTrue(blockedElicitation.hasElicitationsBlock)
        XCTAssertTrue(blockedElicitation.waitingForUserFromDB)
        XCTAssertEqual(blockedElicitation.completionSignal, .streaming)

        let unansweredElicitation = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "",
            chatUUID: "c",
            completenessState: .partial,
            messageTree: ChatMessageProto.encodeMessageTreeForTesting(hasElicitationsBlock: true)
        ))
        XCTAssertTrue(unansweredElicitation.hasElicitationsBlock)
        XCTAssertTrue(unansweredElicitation.waitingForUserFromDB)

        let both = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            messageTree: ChatMessageProto.encodeMessageTreeForTesting(
                hasToolConsentBlock: true,
                hasElicitationsBlock: true
            )
        ))
        XCTAssertTrue(both.hasToolConsentBlock)
        XCTAssertTrue(both.hasElicitationsBlock)
        XCTAssertFalse(both.waitingForUserFromDB)

        let emptyTree = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            completenessState: .complete,
            messageTree: Data()
        ))
        XCTAssertEqual(emptyTree.thoughtField19Count, 1)
        XCTAssertFalse(emptyTree.hasToolConsentBlock)
        XCTAssertFalse(emptyTree.hasElicitationsBlock)
        XCTAssertEqual(emptyTree.completionSignal, .complete)
    }

    func testChatMessageThinkingState() throws {
        let state = ChatMessageProto.encodeThinkingStateForTesting(
            header: "  Checking files  ",
            body: "Reading the repository",
            snippet: "snippet",
            steps: [
                ChatMessageProto.encodeThoughtStepForTesting(
                    header: "Step one",
                    toolHeader: "Tool header",
                    toolName: "grep",
                    body: "Searching sources"
                )
            ]
        )
        let duplicate = ChatMessageProto.encodeThinkingStateForTesting(
            header: "Checking files",
            body: "   ",
            snippet: "Reading the repository",
            steps: [
                ChatMessageProto.encodeThoughtStepForTesting(header: "Step one")
            ]
        )
        let decoded = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            thinkingStates: [state, duplicate]
        ))
        XCTAssertEqual(decoded.thoughtField21Count, 2)
        XCTAssertEqual(decoded.thinkingLines, [
            "Step one",
            "Tool header",
            "grep",
            "Searching sources",
        ])
        XCTAssertFalse(decoded.thinkingLines.contains("Checking files"))
        XCTAssertFalse(decoded.thinkingLines.contains("Reading the repository"))
        XCTAssertFalse(decoded.thinkingLines.contains("snippet"))
        XCTAssertEqual(decoded.thoughtLines, decoded.thinkingLines)
        XCTAssertEqual(decoded.remyStatusLines, [])
        XCTAssertEqual(decoded.thoughtText, decoded.thoughtLines.joined(separator: "\n"))

        var invalidState = Data()
        ProtobufWireWriter.appendString(1, "Valid header", to: &invalidState)
        ProtobufWireWriter.appendBytes(2, Data([0xFF, 0xFE]), to: &invalidState)
        let invalid = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            thinkingStates: [invalidState]
        ))
        XCTAssertEqual(invalid.text, "answer")
        XCTAssertEqual(invalid.thoughtText, "")
    }

    func testChatMessageRemyProcessingStates() throws {
        let tools = ChatMessageProto.encodeRemyProcessingStateForTesting(
            toolCalls: [
                (summary: "Listed project files", explanation: "verbose explanation", name: "list_dir"),
                (summary: nil, explanation: "only explanation", name: "run_command"),
                (summary: nil, explanation: "fallback explanation", name: nil),
            ],
            modelThoughtSummary: "Model thought summary",
            summary: "Block summary"
        )
        let milestones = ChatMessageProto.encodeRemyProcessingStateForTesting(
            modelThoughtText: "Long thought text",
            milestoneSummaries: ["Milestone one", "Milestone two"]
        )
        let textOnly = ChatMessageProto.encodeRemyProcessingStateForTesting(
            modelThoughtText: "Only thought text"
        )
        let decoded = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            remyProcessingStates: [tools, milestones, textOnly]
        ))
        XCTAssertEqual(decoded.activityBlockCount, 3)
        XCTAssertEqual(decoded.thoughtLines, [])
        XCTAssertEqual(decoded.thinkingLines, [])
        XCTAssertEqual(decoded.remyToolCalls.count, 3)
        XCTAssertEqual(decoded.remyToolCalls[0].displayTitle, "verbose explanation")
        XCTAssertEqual(decoded.remyToolCalls[1].displayTitle, "only explanation")
        XCTAssertEqual(decoded.remyToolCalls[2].displayTitle, "fallback explanation")
        XCTAssertEqual(decoded.remyStatusLines, [
            "Model thought summary",
            "Block summary",
            "Milestone one",
            "Milestone two",
            "Only thought text",
        ])

        let running = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            completenessState: .complete,
            remyProcessingStates: [
                ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .running)
            ]
        ))
        XCTAssertEqual(running.latestGoalStatus, .running)
        XCTAssertEqual(running.completionSignal, .streaming)

        let blocked = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            completenessState: .complete,
            remyProcessingStates: [
                ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .blocked)
            ]
        ))
        XCTAssertEqual(blocked.latestGoalStatus, .blocked)
        XCTAssertEqual(blocked.completionSignal, .streaming)

        let done = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            completenessState: .complete,
            remyProcessingStates: [
                ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .running),
                ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .done),
            ]
        ))
        XCTAssertEqual(done.latestGoalStatus, .done)
        XCTAssertEqual(done.completionSignal, .complete)

        let waiting = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            completenessState: .complete,
            remyProcessingStates: [
                ChatMessageProto.encodeRemyProcessingStateForTesting(browserActuationState: 2)
            ]
        ))
        XCTAssertEqual(waiting.latestBrowserActuationState, 2)
        XCTAssertTrue(waiting.browserWaitingForUser)
        XCTAssertTrue(waiting.waitingForUserFromDB)
        XCTAssertEqual(waiting.completionSignal, .streaming)

        let cleared = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            completenessState: .complete,
            remyProcessingStates: [
                ChatMessageProto.encodeRemyProcessingStateForTesting(browserActuationState: 8),
                ChatMessageProto.encodeRemyProcessingStateForTesting(browserActuationState: 4),
            ]
        ))
        XCTAssertEqual(cleared.latestBrowserActuationState, 4)
        XCTAssertFalse(cleared.browserWaitingForUser)
        XCTAssertFalse(cleared.waitingForUserFromDB)
        XCTAssertEqual(cleared.completionSignal, .complete)

        let completeTask = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            remyProcessingStates: [
                ChatMessageProto.encodeRemyProcessingStateForTesting(isTaskComplete: true)
            ]
        ))
        XCTAssertTrue(completeTask.remyTaskComplete)

        let manyCalls: [(summary: String?, explanation: String?, name: String?)] = (0..<300).map { index in
            ("Tool call \(index)", nil, nil)
        }
        let capped = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            remyProcessingStates: [
                ChatMessageProto.encodeRemyProcessingStateForTesting(toolCalls: manyCalls)
            ]
        ))
        XCTAssertEqual(capped.thoughtLines, [])
        XCTAssertEqual(capped.remyStatusLines, [])
        XCTAssertEqual(capped.remyToolCalls.count, 300)
        XCTAssertEqual(capped.remyToolCalls.last?.displayTitle, "Tool call 299")
        XCTAssertFalse(capped.toolCallsDisplayTruncated)

        let overCapCalls: [(summary: String?, explanation: String?, name: String?)] = (0..<1100).map { index in
            ("Tool call \(index)", nil, nil)
        }
        let overCap = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            remyProcessingStates: [
                ChatMessageProto.encodeRemyProcessingStateForTesting(toolCalls: overCapCalls)
            ]
        ))
        XCTAssertEqual(overCap.remyToolCalls.count, DecodedMediaSupport.maxToolCallsPerRow)
        XCTAssertEqual(overCap.remyToolCalls.last?.displayTitle, "Tool call 1023")
        XCTAssertTrue(overCap.toolCallsDisplayTruncated)
    }

    func testLongRemyF31CompletionIsNotTruncated() throws {
        let proto = encodeLongRemyCompletionProto(blockCount: 1262, toolCallCount: 200)
        let decoded = try ChatMessageProto.decode(proto)
        XCTAssertEqual(decoded.activityBlockCount, 1262)
        XCTAssertEqual(decoded.latestGoalStatus, .done)
        XCTAssertTrue(decoded.remyTaskComplete)
        XCTAssertEqual(decoded.completenessState, .complete)
        XCTAssertEqual(decoded.completionSignal, .complete)
        XCTAssertFalse(decoded.completionSignal == .streaming)
        XCTAssertEqual(decoded.remyToolCalls.count, 200)
        XCTAssertFalse(decoded.remyDisplayTruncated)
        XCTAssertFalse(decoded.toolCallsDisplayTruncated)
        XCTAssertFalse(decoded.topLevelFieldsTruncated)
        XCTAssertEqual(decoded.text, "long remy answer")
    }

    func testRemyControlPlaneSurvivesDisplayCaps() throws {
        let states: [Data] = [
            ChatMessageProto.encodeRemyProcessingStateForTesting(
                detailedToolCalls: [
                    DecodedToolCall(toolCallId: "call-a", name: "read", explanation: "start-a"),
                    DecodedToolCall(toolCallId: "call-b", name: "search", explanation: "start-b"),
                ],
                goalStatus: .running
            ),
            ChatMessageProto.encodeRemyProcessingStateForTesting(
                detailedToolCalls: [
                    DecodedToolCall(toolCallId: "call-c", name: "write", explanation: "new-c"),
                    DecodedToolCall(toolCallId: "call-a", name: "read", explanation: "done-a"),
                ]
            ),
            ChatMessageProto.encodeRemyProcessingStateForTesting(browserActuationState: 2),
            ChatMessageProto.encodeRemyProcessingStateForTesting(
                goalStatus: .done,
                browserActuationState: 4,
                isTaskComplete: true
            ),
        ]
        let proto = ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "capped remy answer",
            chatUUID: "c",
            completenessState: .complete,
            remyProcessingStates: states
        )
        let decoded = try ChatMessageProto.decode(
            proto,
            limits: ChatMessageDecodeLimits(
                maxTopLevelFields: 5,
                maxDecodedRemyInstances: 2,
                maxToolCalls: 2
            )
        )
        XCTAssertEqual(decoded.activityBlockCount, 4)
        XCTAssertTrue(decoded.remyDisplayTruncated)
        XCTAssertTrue(decoded.toolCallsDisplayTruncated)
        XCTAssertTrue(decoded.topLevelFieldsTruncated)
        XCTAssertEqual(decoded.remyToolCalls.map(\.toolCallId), ["call-a", "call-b"])
        XCTAssertEqual(decoded.remyToolCalls.first?.explanation, "done-a")
        XCTAssertEqual(decoded.latestGoalStatus, .done)
        XCTAssertTrue(decoded.remyTaskComplete)
        XCTAssertEqual(decoded.latestBrowserActuationState, 4)
        XCTAssertFalse(decoded.browserWaitingForUser)
        XCTAssertEqual(decoded.completenessState, .complete)
        XCTAssertEqual(decoded.completionSignal, .complete)

        let waitingPastCap = try ChatMessageProto.decode(
            ChatMessageProto.encodeForTesting(
                messageUUID: "m",
                text: "still waiting",
                chatUUID: "c",
                completenessState: .complete,
                remyProcessingStates: [
                    ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .running),
                    ChatMessageProto.encodeRemyProcessingStateForTesting(summary: "working"),
                    ChatMessageProto.encodeRemyProcessingStateForTesting(
                        goalStatus: .blocked,
                        browserActuationState: 2
                    ),
                ]
            ),
            limits: ChatMessageDecodeLimits(
                maxTopLevelFields: 65_536,
                maxDecodedRemyInstances: 1,
                maxToolCalls: 2
            )
        )
        XCTAssertTrue(waitingPastCap.remyDisplayTruncated)
        XCTAssertEqual(waitingPastCap.latestGoalStatus, .blocked)
        XCTAssertTrue(waitingPastCap.browserWaitingForUser)
        XCTAssertEqual(waitingPastCap.completionSignal, .streaming)
    }

    func testToolCallMergeTruncationPrecision() throws {
        let sharedExec = "exec-precision-aaaaaaaaaaaa"
        let owner = DecodedToolCall(
            toolCallId: "call-owner-1111111111",
            toolExecutionId: sharedExec,
            name: "read_file",
            explanation: "start"
        )
        let sharedUpdate = DecodedToolCall(
            toolExecutionId: sharedExec,
            name: "read_file",
            explanation: "merged-update"
        )

        let merged = try ChatMessageProto.decode(
            ChatMessageProto.encodeForTesting(
                messageUUID: "m",
                text: "answer",
                chatUUID: "c",
                remyProcessingStates: [
                    ChatMessageProto.encodeRemyProcessingStateForTesting(detailedToolCalls: [owner]),
                    ChatMessageProto.encodeRemyProcessingStateForTesting(detailedToolCalls: [sharedUpdate]),
                ]
            ),
            limits: ChatMessageDecodeLimits(
                maxTopLevelFields: 65_536,
                maxDecodedRemyInstances: 8_192,
                maxToolCalls: 1
            )
        )
        XCTAssertEqual(merged.remyToolCalls.count, 1)
        XCTAssertEqual(merged.remyToolCalls.first?.toolCallId, "call-owner-1111111111")
        XCTAssertEqual(merged.remyToolCalls.first?.explanation, "merged-update")
        XCTAssertFalse(merged.toolCallsDisplayTruncated)

        let secondOwner = DecodedToolCall(
            toolCallId: "call-second-2222222222",
            toolExecutionId: sharedExec,
            name: "run_command",
            explanation: "run"
        )
        let dropStub = DecodedToolCall(
            toolExecutionId: sharedExec,
            name: "read_file",
            explanation: ""
        )
        let dropped = try ChatMessageProto.decode(
            ChatMessageProto.encodeForTesting(
                messageUUID: "m",
                text: "answer",
                chatUUID: "c",
                remyProcessingStates: [
                    ChatMessageProto.encodeRemyProcessingStateForTesting(
                        detailedToolCalls: [owner, secondOwner, dropStub]
                    )
                ]
            ),
            limits: ChatMessageDecodeLimits(
                maxTopLevelFields: 65_536,
                maxDecodedRemyInstances: 8_192,
                maxToolCalls: 2
            )
        )
        XCTAssertEqual(dropped.remyToolCalls.map(\.toolCallId), [
            "call-owner-1111111111",
            "call-second-2222222222",
        ])
        XCTAssertFalse(dropped.toolCallsDisplayTruncated)

        let extra = DecodedToolCall(
            toolCallId: "call-extra-3333333333",
            name: "write_file",
            explanation: "new"
        )
        let lateUpdate = DecodedToolCall(
            toolCallId: "call-owner-1111111111",
            name: "read_file",
            explanation: "late-update"
        )
        let overCap = try ChatMessageProto.decode(
            ChatMessageProto.encodeForTesting(
                messageUUID: "m",
                text: "answer",
                chatUUID: "c",
                remyProcessingStates: [
                    ChatMessageProto.encodeRemyProcessingStateForTesting(detailedToolCalls: [owner]),
                    ChatMessageProto.encodeRemyProcessingStateForTesting(detailedToolCalls: [extra]),
                    ChatMessageProto.encodeRemyProcessingStateForTesting(detailedToolCalls: [lateUpdate]),
                ]
            ),
            limits: ChatMessageDecodeLimits(
                maxTopLevelFields: 65_536,
                maxDecodedRemyInstances: 8_192,
                maxToolCalls: 1
            )
        )
        XCTAssertEqual(overCap.remyToolCalls.count, 1)
        XCTAssertEqual(overCap.remyToolCalls.first?.explanation, "late-update")
        XCTAssertTrue(overCap.toolCallsDisplayTruncated)
    }

    func testRemyDefaultDisplayCapPreservesCompletion() throws {
        let blockCount = ChatMessageDecodeLimits.default.maxDecodedRemyInstances + 8
        var states: [Data] = []
        states.reserveCapacity(blockCount)
        states.append(ChatMessageProto.encodeRemyProcessingStateForTesting(goalStatus: .running))
        for _ in 1..<(blockCount - 1) {
            states.append(ChatMessageProto.encodeRemyProcessingStateForTesting())
        }
        states.append(ChatMessageProto.encodeRemyProcessingStateForTesting(
            goalStatus: .done,
            isTaskComplete: true
        ))
        let decoded = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "long f31 answer",
            chatUUID: "c",
            completenessState: .complete,
            remyProcessingStates: states
        ))
        XCTAssertEqual(decoded.activityBlockCount, blockCount)
        XCTAssertTrue(decoded.remyDisplayTruncated)
        XCTAssertEqual(decoded.latestGoalStatus, .done)
        XCTAssertTrue(decoded.remyTaskComplete)
        XCTAssertEqual(decoded.completionSignal, .complete)
        XCTAssertFalse(decoded.toolCallsDisplayTruncated)
        XCTAssertFalse(decoded.topLevelFieldsTruncated)
    }

    func testRemyPastDisplayCapUpdatesExistingCallsOnly() throws {
        let states: [Data] = [
            ChatMessageProto.encodeRemyProcessingStateForTesting(
                detailedToolCalls: [
                    DecodedToolCall(toolCallId: "call-a", name: "read", explanation: "start-a")
                ],
                modelThoughtSummary: "visible line",
                goalStatus: .running
            ),
            ChatMessageProto.encodeRemyProcessingStateForTesting(
                detailedToolCalls: [
                    DecodedToolCall(toolCallId: "call-a", name: "read", explanation: "done-a"),
                    DecodedToolCall(toolCallId: "call-b", name: "write", explanation: "new-b"),
                ],
                modelThoughtSummary: "hidden line",
                goalStatus: .done,
                summary: "hidden summary",
                isTaskComplete: true
            ),
        ]
        let decoded = try ChatMessageProto.decode(
            ChatMessageProto.encodeForTesting(
                messageUUID: "m",
                text: "answer",
                chatUUID: "c",
                completenessState: .complete,
                remyProcessingStates: states
            ),
            limits: ChatMessageDecodeLimits(
                maxTopLevelFields: 65_536,
                maxDecodedRemyInstances: 1,
                maxToolCalls: 1024
            )
        )
        XCTAssertTrue(decoded.remyDisplayTruncated)
        XCTAssertEqual(decoded.remyToolCalls.map(\.toolCallId), ["call-a"])
        XCTAssertEqual(decoded.remyToolCalls.first?.explanation, "done-a")
        XCTAssertFalse(decoded.toolCallsDisplayTruncated)
        XCTAssertEqual(decoded.remyStatusLines, ["visible line"])
        XCTAssertEqual(decoded.latestGoalStatus, .done)
        XCTAssertTrue(decoded.remyTaskComplete)
    }

    func testTopLevelF19ControlPlaneSurvivesCap() throws {
        let cardID = "card-f19-tail"
        let actionCardTree = ChatMessageProto.encodeActionCardBlockForTesting(
            cardID: cardID,
            title: "Approve",
            body: "Allow?",
            allowLabel: "Allow",
            denyLabel: "Deny"
        )
        let consentTree = ChatMessageProto.encodeMessageTreeForTesting(hasToolConsentBlock: true)
        let decoded = try ChatMessageProto.decode(
            ChatMessageProto.encodeForTesting(
                messageUUID: "m",
                text: "answer",
                chatUUID: "c",
                completenessState: .complete,
                messageTree: actionCardTree + consentTree
            ),
            limits: ChatMessageDecodeLimits(
                maxTopLevelFields: 4,
                maxDecodedRemyInstances: 8_192,
                maxToolCalls: 1024
            )
        )
        XCTAssertTrue(decoded.topLevelFieldsTruncated)
        XCTAssertEqual(decoded.actionCards.count, 1)
        XCTAssertEqual(decoded.actionCards.first?.cardID, cardID)
        XCTAssertTrue(decoded.hasToolConsentBlock)
        XCTAssertEqual(decoded.completionSignal, .streaming)
        XCTAssertEqual(decoded.text, "answer")
    }

    private func encodeLongRemyCompletionProto(blockCount: Int, toolCallCount: Int) -> Data {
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
            messageUUID: "m",
            text: "long remy answer",
            chatUUID: "c",
            completenessState: .complete,
            remyProcessingStates: states
        )
    }

    func testChatMessageDecodeThreeSharedExecutionToolCalls() throws {
        let sharedExec = "exec-wire-batch-aaaaaaaaaaaaaa"
        let remy = ChatMessageProto.encodeRemyProcessingStateForTesting(
            detailedToolCalls: [
                DecodedToolCall(
                    toolCallId: "call-wire-alpha-111111111",
                    toolExecutionId: sharedExec,
                    name: "Viewing file",
                    explanation: "查看 magpie 目录结构"
                ),
                DecodedToolCall(
                    toolCallId: "call-wire-beta-2222222222",
                    toolExecutionId: sharedExec,
                    name: "Google Search",
                    explanation: ""
                ),
                DecodedToolCall(
                    toolCallId: "call-wire-gamma-333333333",
                    toolExecutionId: sharedExec,
                    name: "Connecting folders",
                    explanation: "解析 magpie 配置中的运营商列表"
                ),
            ]
        )
        let decoded = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            remyProcessingStates: [remy]
        ))
        XCTAssertEqual(decoded.remyToolCalls.count, 3)
        XCTAssertEqual(decoded.remyToolCalls.map(\.toolCallId), [
            "call-wire-alpha-111111111",
            "call-wire-beta-2222222222",
            "call-wire-gamma-333333333",
        ])
        XCTAssertEqual(decoded.remyToolCalls.map(\.displayTitle), [
            "查看 magpie 目录结构",
            "Google Search",
            "解析 magpie 配置中的运营商列表",
        ])
    }

    func testDecodedToolCallDisplayTitlePrecedence() {
        XCTAssertEqual(
            DecodedToolCall(
                name: "Searching for folders",
                summary: "Searched files",
                explanation: "搜索本机包含Magpie的文件夹"
            ).displayTitle,
            "搜索本机包含Magpie的文件夹"
        )
        XCTAssertEqual(
            DecodedToolCall(name: "tool_name", summary: "Fallback summary", explanation: "").displayTitle,
            "Fallback summary"
        )
        XCTAssertEqual(
            DecodedToolCall(name: "Viewing file", explanation: "查看目录").displayTitle,
            "查看目录"
        )
        XCTAssertEqual(
            DecodedToolCall(name: "Google Search").displayTitle,
            "Google Search"
        )
        XCTAssertEqual(
            DecodedToolCall().displayTitle,
            "Tool call"
        )
        XCTAssertEqual(
            DecodedToolCall(name: "x", explanation: "line1\nline2").displayTitle,
            "line1 line2"
        )
    }

    func testChatMessageTimestampAndModelName() throws {
        let varintTimestamp = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            timestamp: 1_700_000_123
        ))
        XCTAssertEqual(varintTimestamp.timestamp, 1_700_000_123)

        var timestampMessage = ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c"
        )
        ProtobufWireWriter.appendBytes(
            13,
            ChatMessageProto.encodeTimestampForTesting(seconds: 1_700_000_456, nanos: 789),
            to: &timestampMessage
        )
        let submessageTimestamp = try ChatMessageProto.decode(timestampMessage)
        XCTAssertEqual(submessageTimestamp.timestamp, 1_700_000_456)

        let attributionOnly = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            modelAttributionName: "Attribution Model"
        ))
        XCTAssertEqual(attributionOnly.modelName, "Attribution Model")

        let displayOnly = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            modelDisplayName: "Display Model"
        ))
        XCTAssertEqual(displayOnly.modelName, "Display Model")

        let both = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            modelAttributionName: "Attribution Model",
            modelDisplayName: "Display Model"
        ))
        XCTAssertEqual(both.modelName, "Display Model")
        XCTAssertEqual(both.modelAttributionName, "Attribution Model")

        let emptyDisplay = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            modelAttributionName: "Attribution Model",
            modelDisplayName: ""
        ))
        XCTAssertEqual(emptyDisplay.modelName, "Attribution Model")

        var invalidModels = ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c"
        )
        ProtobufWireWriter.appendBytes(28, Data([0xFF, 0xFE]), to: &invalidModels)
        ProtobufWireWriter.appendBytes(47, Data([0xFF, 0xFE]), to: &invalidModels)
        let invalidDecoded = try ChatMessageProto.decode(invalidModels)
        XCTAssertEqual(invalidDecoded.text, "answer")
        XCTAssertEqual(invalidDecoded.modelName, "")
    }

    func testModelNameNormalizerAndProtoAttributionParsing() throws {
        XCTAssertEqual(ModelNameNormalizer.normalizeRaw("Used auto model selection"), "Auto")
        XCTAssertEqual(ModelNameNormalizer.normalizeRaw("  used AUTO model selection  "), "Auto")
        XCTAssertEqual(ModelNameNormalizer.normalizeRaw("Used Helium model"), "Helium")
        XCTAssertEqual(ModelNameNormalizer.normalizeRaw("Used Neon 2.5 Pro model"), "Neon 2.5 Pro")
        XCTAssertEqual(ModelNameNormalizer.normalizeRaw("Used something unrecognized"), "")
        XCTAssertEqual(ModelNameNormalizer.normalizeRaw("Display Model"), "Display Model")
        XCTAssertEqual(
            ModelNameNormalizer.normalize(displayName: "Neon", attributionName: "Used auto model selection"),
            "Neon"
        )
        XCTAssertEqual(
            ModelNameNormalizer.normalize(displayName: "", attributionName: "Used Helium model"),
            "Helium"
        )

        let autoDecoded = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m-auto",
            text: "answer",
            chatUUID: "c",
            modelAttributionName: "Used auto model selection"
        ))
        XCTAssertEqual(autoDecoded.modelName, "Auto")

        let heliumDecoded = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m-helium",
            text: "answer",
            chatUUID: "c",
            modelAttributionName: "Used Helium model"
        ))
        XCTAssertEqual(heliumDecoded.modelName, "Helium")

        let rejectedUsed = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m-used",
            text: "answer",
            chatUUID: "c",
            modelAttributionName: "Used custom unknown phrasing"
        ))
        XCTAssertEqual(rejectedUsed.modelName, "")

        let displayWins = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m-both",
            text: "answer",
            chatUUID: "c",
            modelAttributionName: "Used auto model selection",
            modelDisplayName: "Neon"
        ))
        XCTAssertEqual(displayWins.modelName, "Neon")
    }

    func testChatMessageMalformedNestedFields() throws {
        var data = ChatMessageProto.encodeForTesting(
            messageUUID: "m-ok",
            text: "valid reply",
            chatUUID: "c-ok"
        )
        ProtobufWireWriter.appendBytes(9, Data([0xFF]), to: &data)
        ProtobufWireWriter.appendBytes(19, Data([0x0B]), to: &data)
        ProtobufWireWriter.appendBytes(21, Data([0xFF]), to: &data)
        ProtobufWireWriter.appendBytes(31, Data([0x0B]), to: &data)

        var badTree = Data()
        ProtobufWireWriter.appendBytes(1, Data([0x6B]), to: &badTree)
        ProtobufWireWriter.appendBytes(1, Data([0x68, 0x01]), to: &badTree)
        ProtobufWireWriter.appendBytes(19, badTree, to: &data)

        var badThinking = ChatMessageProto.encodeThinkingStateForTesting(
            header: "Searching the web",
            steps: [ChatMessageProto.encodeThoughtStepForTesting(header: "Header survives")]
        )
        ProtobufWireWriter.appendBytes(7, Data([0x1A, 0x05, 0x08]), to: &badThinking)
        ProtobufWireWriter.appendBytes(21, badThinking, to: &data)

        var badRemy = Data()
        ProtobufWireWriter.appendString(10, "Summary survives", to: &badRemy)
        ProtobufWireWriter.appendBytes(5, Data([0x08]), to: &badRemy)
        ProtobufWireWriter.appendBytes(12, Data([0x12, 0x03, 0x08]), to: &badRemy)
        ProtobufWireWriter.appendBytes(31, badRemy, to: &data)

        let decoded = try ChatMessageProto.decode(data)
        XCTAssertEqual(decoded.messageUUID, "m-ok")
        XCTAssertEqual(decoded.text, "valid reply")
        XCTAssertEqual(decoded.chatUUID, "c-ok")
        XCTAssertEqual(decoded.thoughtField19Count, 2)
        XCTAssertEqual(decoded.thoughtField21Count, 2)
        XCTAssertEqual(decoded.activityBlockCount, 2)
        XCTAssertTrue(decoded.thoughtText.contains("Header survives"))
        XCTAssertFalse(decoded.thoughtText.contains("Summary survives"))
        XCTAssertTrue(decoded.remyStatusLines.contains("Summary survives"))
    }

    func testChatMessagePhase2RegressionGuards() throws {
        let largeTree = ChatMessageProto.encodeMessageTreeBlocksForTesting(
            blockCount: 600,
            consentAtIndex: 599
        )
        let consentAtTail = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            completenessState: .complete,
            messageTree: largeTree
        ))
        XCTAssertTrue(consentAtTail.hasToolConsentBlock)
        XCTAssertEqual(consentAtTail.completionSignal, .streaming)

        let giantLine = String(repeating: "x", count: 100_000)
        let truncated = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            thinkingStates: [ChatMessageProto.encodeThinkingStateForTesting(
                steps: [ChatMessageProto.encodeThoughtStepForTesting(body: giantLine)]
            )]
        ))
        XCTAssertTrue((truncated.thoughtLines.first?.count ?? 0) <= ChatMessageProto.maxThoughtLineChars)

        var manyThinking = ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "visible answer",
            chatUUID: "c"
        )
        for index in 0..<300 {
            let state = ChatMessageProto.encodeThinkingStateForTesting(
                steps: [ChatMessageProto.encodeThoughtStepForTesting(header: "thought \(index)")]
            )
            ProtobufWireWriter.appendBytes(21, state, to: &manyThinking)
        }
        let manyF21 = try ChatMessageProto.decode(manyThinking)
        XCTAssertEqual(manyF21.text, "visible answer")
        XCTAssertEqual(manyF21.thoughtField21Count, 300)

        let dirtyModel = "Line1\nLine2\u{0007}" + String(repeating: "M", count: 200)
        let sanitized = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            modelDisplayName: dirtyModel
        ))
        XCTAssertFalse(sanitized.modelName.contains("\n"))
        XCTAssertTrue(sanitized.modelName.count <= 128)

        let mixedPartialComplete = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            segmentType: .partial,
            completenessState: .complete
        ))
        XCTAssertEqual(mixedPartialComplete.completionSignal, DBCompletionSignal.streaming)

        let responseFailed = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "answer",
            chatUUID: "c",
            abortReason: .responseFailed
        ))
        XCTAssertTrue(responseFailed.hasNonUserAbort)
        XCTAssertFalse(responseFailed.completionSignal == .stopped)
    }

    func testChatMessageSeparatesF21ThinkingFromF31RemyStatus() throws {
        let thinking = ChatMessageProto.encodeThinkingStateForTesting(
            steps: [
                ChatMessageProto.encodeThoughtStepForTesting(header: "Stating the required model identity"),
                ChatMessageProto.encodeThoughtStepForTesting(header: "Drafting the identity reply"),
            ]
        )
        let remy = ChatMessageProto.encodeRemyProcessingStateForTesting(
            milestoneSummaries: ["Provided the required model identity information."],
            summary: "Confirming identity as a Gemini model",
            isTaskComplete: true
        )
        let decoded = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "I am Gemini.",
            chatUUID: "c",
            completenessState: .complete,
            thinkingStates: [thinking],
            remyProcessingStates: [remy]
        ))
        XCTAssertEqual(decoded.thinkingLines, [
            "Stating the required model identity",
            "Drafting the identity reply",
        ])
        XCTAssertEqual(decoded.thoughtLines, decoded.thinkingLines)
        XCTAssertEqual(decoded.remyStatusLines, [
            "Provided the required model identity information.",
            "Confirming identity as a Gemini model",
        ])
        XCTAssertFalse(decoded.thoughtLines.contains("Confirming identity as a Gemini model"))
        XCTAssertFalse(decoded.thoughtLines.contains("Provided the required model identity information."))
        XCTAssertEqual(decoded.activityBlockCount, 1)
        XCTAssertTrue(decoded.remyTaskComplete)
        XCTAssertEqual(decoded.completionSignal, DBCompletionSignal.complete)
    }

    func test2045F21F31ObservationSequenceKeepsThoughtsOnF21() throws {
        let confirming = ChatMessageProto.encodeRemyProcessingStateForTesting(
            summary: "Confirming identity as a Gemini model"
        )
        let stating = ChatMessageProto.encodeThinkingStateForTesting(
            steps: [ChatMessageProto.encodeThoughtStepForTesting(header: "Stating the required model identity")]
        )
        let drafting = ChatMessageProto.encodeThinkingStateForTesting(
            steps: [
                ChatMessageProto.encodeThoughtStepForTesting(header: "Stating the required model identity"),
                ChatMessageProto.encodeThoughtStepForTesting(header: "Drafting the identity reply"),
            ]
        )
        let provided = ChatMessageProto.encodeRemyProcessingStateForTesting(
            summary: "Provided the required model identity information.",
            isTaskComplete: true
        )

        let obs1 = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "",
            chatUUID: "c",
            completenessState: .partial,
            remyProcessingStates: [confirming]
        ))
        XCTAssertEqual(obs1.thoughtLines, [])
        XCTAssertEqual(obs1.remyStatusLines, ["Confirming identity as a Gemini model"])
        XCTAssertEqual(obs1.activityBlockCount, 1)
        XCTAssertEqual(obs1.completionSignal, .streaming)

        let obs2 = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "",
            chatUUID: "c",
            completenessState: .partial,
            thinkingStates: [stating],
            remyProcessingStates: [confirming]
        ))
        XCTAssertEqual(obs2.thoughtLines, ["Stating the required model identity"])
        XCTAssertEqual(obs2.remyStatusLines, ["Confirming identity as a Gemini model"])

        let obs3 = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "",
            chatUUID: "c",
            completenessState: .partial,
            thinkingStates: [drafting],
            remyProcessingStates: [confirming]
        ))
        XCTAssertEqual(obs3.thoughtLines, [
            "Stating the required model identity",
            "Drafting the identity reply",
        ])
        XCTAssertFalse(TurnTrace.detectThoughtOrderDrift(
            thoughts: obs3.thoughtLines,
            seen: Set(obs2.thoughtLines)
        ))

        let obs5 = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "I am Gemini.",
            chatUUID: "c",
            completenessState: .complete,
            thinkingStates: [drafting],
            remyProcessingStates: [confirming, provided]
        ))
        XCTAssertEqual(obs5.thoughtLines, obs3.thoughtLines)
        XCTAssertTrue(obs5.remyStatusLines.contains("Provided the required model identity information."))
        XCTAssertTrue(obs5.remyTaskComplete)
        XCTAssertEqual(obs5.activityBlockCount, 2)
        XCTAssertEqual(obs5.completionSignal, DBCompletionSignal.complete)
        XCTAssertFalse(TurnTrace.detectThoughtOrderDrift(
            thoughts: obs5.thoughtLines,
            seen: Set(obs3.thoughtLines)
        ))
    }

    func test2147F21WebSearchStatusDoesNotEnterThoughts() throws {
        let evaluating = ChatMessageProto.encodeThinkingStateForTesting(
            steps: [ChatMessageProto.encodeThoughtStepForTesting(header: "Evaluating...")]
        )
        let searching = ChatMessageProto.encodeThinkingStateForTesting(
            header: "Searching the web",
            body: "**Searching the web**\n\n**Searching the web**",
            steps: [
                ChatMessageProto.encodeThoughtStepForTesting(header: "Evaluating..."),
                ChatMessageProto.encodeThoughtStepForTesting(header: "Mapping..."),
            ]
        )
        let browsing = ChatMessageProto.encodeThinkingStateForTesting(
            steps: [
                ChatMessageProto.encodeThoughtStepForTesting(header: "Evaluating..."),
                ChatMessageProto.encodeThoughtStepForTesting(header: "Mapping..."),
                ChatMessageProto.encodeThoughtStepForTesting(header: "Browsing..."),
            ]
        )

        let obs1 = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "",
            chatUUID: "c",
            completenessState: .partial,
            thinkingStates: [evaluating]
        ))
        XCTAssertEqual(obs1.thoughtLines, ["Evaluating..."])
        XCTAssertFalse(obs1.thoughtLines.contains("Searching the web"))
        XCTAssertFalse(obs1.thoughtLines.contains("**Searching the web**"))

        let obs2 = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "",
            chatUUID: "c",
            completenessState: .partial,
            thinkingStates: [searching]
        ))
        XCTAssertEqual(obs2.thoughtLines, ["Evaluating...", "Mapping..."])
        XCTAssertFalse(obs2.thoughtLines.contains("Searching the web"))
        XCTAssertFalse(obs2.thoughtText.contains("Searching the web"))
        XCTAssertFalse(TurnTrace.detectThoughtOrderDrift(
            thoughts: obs2.thoughtLines,
            seen: Set(obs1.thoughtLines)
        ))

        let obs3 = try ChatMessageProto.decode(ChatMessageProto.encodeForTesting(
            messageUUID: "m",
            text: "",
            chatUUID: "c",
            completenessState: .partial,
            thinkingStates: [browsing]
        ))
        XCTAssertEqual(obs3.thoughtLines, ["Evaluating...", "Mapping...", "Browsing..."])
        XCTAssertFalse(obs3.thoughtLines.contains("Searching the web"))
        XCTAssertFalse(obs3.thoughtLines.contains("**Searching the web**"))
        XCTAssertFalse(TurnTrace.detectThoughtOrderDrift(
            thoughts: obs3.thoughtLines,
            seen: Set(obs2.thoughtLines)
        ))
        XCTAssertTrue(obs3.thoughtLines.starts(with: obs2.thoughtLines))
    }

    private func parseWire(_ data: Data) throws {
        try ProtobufWireReader.parse(data) { _, _ in }
    }

    private func makePreamble(
        keyID: UInt64 = 2,
        keyVersion: UInt64 = 1,
        dataFormat: UInt64 = 1,
        includeDataFormat: Bool = true,
        nonce: Data,
        ciphertextLength: UInt64?
    ) -> Data {
        var preamble = Data()
        ProtobufWireWriter.appendVarintField(1, keyID, to: &preamble)
        ProtobufWireWriter.appendVarintField(2, keyVersion, to: &preamble)
        if includeDataFormat {
            ProtobufWireWriter.appendVarintField(3, dataFormat, to: &preamble)
        }
        ProtobufWireWriter.appendBytes(4, nonce, to: &preamble)
        if let ciphertextLength {
            ProtobufWireWriter.appendVarintField(5, ciphertextLength, to: &preamble)
        }
        return preamble
    }

    private func makeContainer(preamble: Data, ciphertextWithTag: Data) -> Data {
        var data = Data(ArgoCrypt.magic)
        let length = UInt32(preamble.count)
        data.append(UInt8(length & 0xFF))
        data.append(UInt8((length >> 8) & 0xFF))
        data.append(UInt8((length >> 16) & 0xFF))
        data.append(UInt8((length >> 24) & 0xFF))
        data.append(preamble)
        data.append(ciphertextWithTag)
        return data
    }

    private func expectWireError(
        _ expected: ProtobufWireError,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () throws -> Void
    ) {
        do {
            try body()
            TestLog.fail("\(file):\(line) expected \(expected), no error thrown")
        } catch let error as ProtobufWireError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            TestLog.fail("\(file):\(line) expected \(expected), got \(error)")
        }
    }

    private func expectArgoError(
        _ expected: ArgoCryptError,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () throws -> Void
    ) {
        do {
            try body()
            TestLog.fail("\(file):\(line) expected \(expected), no error thrown")
        } catch let error as ArgoCryptError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            TestLog.fail("\(file):\(line) expected \(expected), got \(error)")
        }
    }

    private func expectMalformedPreamble(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () throws -> Void
    ) {
        do {
            try body()
            TestLog.fail("\(file):\(line) expected malformedPreamble, no error thrown")
        } catch ArgoCryptError.malformedPreamble(let reason) {
            XCTAssertFalse(reason.isEmpty, "malformedPreamble reason should not be empty", file: file, line: line)
        } catch {
            TestLog.fail("\(file):\(line) expected malformedPreamble, got \(error)")
        }
    }

    private func expectChatError(
        _ expected: ChatMessageProtoError,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () throws -> Void
    ) {
        do {
            try body()
            TestLog.fail("\(file):\(line) expected \(expected), no error thrown")
        } catch let error as ChatMessageProtoError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            TestLog.fail("\(file):\(line) expected \(expected), got \(error)")
        }
    }
}

private enum VisitorStop: Error, Equatable {
    case stop
}

private enum LookupFailure: Error, Equatable {
    case denied
}
