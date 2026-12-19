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
