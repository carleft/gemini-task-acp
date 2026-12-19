import CryptoKit
import Foundation

struct ArgoDataPreamble: Equatable {
    var keyID: UInt32
    var keyVersion: UInt32
    var dataFormat: UInt32
    var nonce: Data
    var ciphertextLength: UInt64
}

struct ArgoContainer: Equatable {
    var preamble: ArgoDataPreamble
    var ciphertextWithTag: Data
}

enum ArgoCryptError: Error, Equatable, CustomStringConvertible {
    case truncated
    case invalidMagic
    case invalidPreambleLength(Int)
    case malformedPreamble(String)
    case disallowedKeyID(UInt32)
    case unsupportedDataFormat(UInt32)
    case invalidNonceLength(Int)
    case ciphertextLengthMismatch(expected: Int, actual: Int)
    case missingKey(keyID: UInt32, version: UInt32)
    case decryptionFailed

    var description: String {
        switch self {
        case .truncated:
            return "truncated argo container"
        case .invalidMagic:
            return "invalid argo container magic"
        case .invalidPreambleLength(let length):
            return "invalid preamble length \(length)"
        case .malformedPreamble(let reason):
            return "malformed preamble: \(reason)"
        case .disallowedKeyID(let keyID):
            return "disallowed key id \(keyID)"
        case .unsupportedDataFormat(let format):
            return "unsupported data format \(format)"
        case .invalidNonceLength(let length):
            return "invalid nonce length \(length)"
        case .ciphertextLengthMismatch(let expected, let actual):
            return "ciphertext length mismatch: expected \(expected), actual \(actual)"
        case .missingKey(let keyID, let version):
            return "missing key id \(keyID) version \(version)"
        case .decryptionFailed:
            return "decryption failed"
        }
    }
}

enum ArgoCrypt {
    static let magic: [UInt8] = [0x2E, 0xBA, 0xFE, 0xCA, 0x2E, 0xBA, 0xFE, 0xCA]
    static let maxPreambleLength = 64 * 1024
    static let gcmTagLength = 16
    static let allowedKeyID: UInt32 = 2
    static let supportedDataFormat: UInt32 = 1
    static let nonceLength = 12
    static let maxCiphertextBytes = 32 * 1024 * 1024

    static func parseContainer(_ data: Data) throws -> ArgoContainer {
        guard data.count >= magic.count else { throw ArgoCryptError.truncated }
        guard data.count <= magic.count + 4 + maxPreambleLength + maxCiphertextBytes + gcmTagLength else {
            throw ArgoCryptError.ciphertextLengthMismatch(expected: maxCiphertextBytes, actual: data.count)
        }
        let base = data.startIndex
        for (index, expected) in magic.enumerated() {
            guard data[base + index] == expected else { throw ArgoCryptError.invalidMagic }
        }
        let headerLength = magic.count + 4
        guard data.count >= headerLength else { throw ArgoCryptError.truncated }
        var preambleLength: UInt32 = 0
        for index in 0..<4 {
            preambleLength |= UInt32(data[base + magic.count + index]) << UInt32(index * 8)
        }
        let length = Int(preambleLength)
        guard length > 0, length <= maxPreambleLength else {
            throw ArgoCryptError.invalidPreambleLength(length)
        }
        guard data.count >= headerLength + length else { throw ArgoCryptError.truncated }
        let preambleData = Data(data[(base + headerLength)..<(base + headerLength + length)])
        let ciphertextWithTag = Data(data[(base + headerLength + length)..<data.endIndex])
        guard ciphertextWithTag.count <= maxCiphertextBytes + gcmTagLength else {
            throw ArgoCryptError.ciphertextLengthMismatch(expected: maxCiphertextBytes, actual: ciphertextWithTag.count)
        }

        var keyID: UInt32 = 0
        var keyVersion: UInt32 = 0
        var dataFormat: UInt32 = 0
        var nonce = Data()
        var ciphertextLength: UInt64 = 0
        do {
            try ProtobufWireReader.parse(preambleData) { fieldNumber, value in
                switch fieldNumber {
                case 1:
                    keyID = try uint32Field(fieldNumber: 1, value: value)
                case 2:
                    keyVersion = try uint32Field(fieldNumber: 2, value: value)
                case 3:
                    dataFormat = try uint32Field(fieldNumber: 3, value: value)
                case 4:
                    guard case .bytes(let range) = value else {
                        throw ArgoPreambleError.invalid("nonce field is not length-delimited")
                    }
                    nonce = Data(preambleData[range])
                case 5:
                    guard case .varint(let raw) = value else {
                        throw ArgoPreambleError.invalid("ciphertext_len field is not a varint")
                    }
                    ciphertextLength = raw
                default:
                    break
                }
            }
        } catch let error as ArgoPreambleError {
            throw ArgoCryptError.malformedPreamble(error.reason)
        } catch let error as ProtobufWireError {
            throw ArgoCryptError.malformedPreamble("protobuf: \(error)")
        }

        guard dataFormat == supportedDataFormat else {
            throw ArgoCryptError.unsupportedDataFormat(dataFormat)
        }
        guard nonce.count == nonceLength else {
            throw ArgoCryptError.invalidNonceLength(nonce.count)
        }
        guard ciphertextWithTag.count >= gcmTagLength else {
            throw ArgoCryptError.truncated
        }
        if ciphertextLength > 0 {
            guard ciphertextLength <= UInt64(Int.max) else {
                throw ArgoCryptError.malformedPreamble("ciphertext_len exceeds supported range")
            }
            let expected = Int(ciphertextLength)
            let matchesWithoutTag = ciphertextWithTag.count == expected
            let matchesWithTag = expected <= Int.max - gcmTagLength
                && ciphertextWithTag.count == expected + gcmTagLength
            guard matchesWithoutTag || matchesWithTag else {
                throw ArgoCryptError.ciphertextLengthMismatch(
                    expected: expected,
                    actual: ciphertextWithTag.count
                )
            }
        }

        let preamble = ArgoDataPreamble(
            keyID: keyID,
            keyVersion: keyVersion,
            dataFormat: dataFormat,
            nonce: nonce,
            ciphertextLength: ciphertextLength
        )
        return ArgoContainer(preamble: preamble, ciphertextWithTag: ciphertextWithTag)
    }

    static func decrypt(
        _ data: Data,
        keyLookup: (_ keyID: UInt32, _ version: UInt32) throws -> SymmetricKey?
    ) throws -> (preamble: ArgoDataPreamble, plaintext: Data) {
        let container = try parseContainer(data)
        let preamble = container.preamble
        guard preamble.keyID == allowedKeyID else {
            throw ArgoCryptError.disallowedKeyID(preamble.keyID)
        }
        guard let key = try keyLookup(preamble.keyID, preamble.keyVersion) else {
            throw ArgoCryptError.missingKey(keyID: preamble.keyID, version: preamble.keyVersion)
        }
        let combined = container.ciphertextWithTag
        let ciphertext = Data(combined.prefix(combined.count - gcmTagLength))
        let tag = Data(combined.suffix(gcmTagLength))
        let sealedBox: AES.GCM.SealedBox
        do {
            let nonce = try AES.GCM.Nonce(data: preamble.nonce)
            sealedBox = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
        } catch {
            throw ArgoCryptError.decryptionFailed
        }
        do {
            let plaintext = try AES.GCM.open(sealedBox, using: key)
            return (preamble: preamble, plaintext: plaintext)
        } catch {
            throw ArgoCryptError.decryptionFailed
        }
    }

    static func encryptForTesting(
        plaintext: Data,
        key: SymmetricKey,
        keyID: UInt32 = 2,
        keyVersion: UInt32 = 1,
        nonce: Data,
        includeTagInLength: Bool = true
    ) throws -> Data {
        let gcmNonce: AES.GCM.Nonce
        do {
            gcmNonce = try AES.GCM.Nonce(data: nonce)
        } catch {
            throw ArgoCryptError.invalidNonceLength(nonce.count)
        }
        let sealed = try AES.GCM.seal(plaintext, using: key, nonce: gcmNonce)
        let ciphertext = Data(sealed.ciphertext)
        let tag = Data(sealed.tag)
        let ciphertextWithTag = ciphertext + tag

        var preamble = Data()
        ProtobufWireWriter.appendVarintField(1, UInt64(keyID), to: &preamble)
        ProtobufWireWriter.appendVarintField(2, UInt64(keyVersion), to: &preamble)
        ProtobufWireWriter.appendVarintField(3, UInt64(supportedDataFormat), to: &preamble)
        ProtobufWireWriter.appendBytes(4, nonce, to: &preamble)
        let lengthValue: UInt64 = includeTagInLength
            ? UInt64(ciphertextWithTag.count)
            : UInt64(ciphertext.count)
        ProtobufWireWriter.appendVarintField(5, lengthValue, to: &preamble)

        var container = Data()
        container.append(contentsOf: magic)
        let preambleCount = UInt32(preamble.count)
        container.append(UInt8(preambleCount & 0xFF))
        container.append(UInt8((preambleCount >> 8) & 0xFF))
        container.append(UInt8((preambleCount >> 16) & 0xFF))
        container.append(UInt8((preambleCount >> 24) & 0xFF))
        container.append(preamble)
        container.append(ciphertextWithTag)
        return container
    }

    private static func uint32Field(fieldNumber: UInt64, value: ProtobufWireValue) throws -> UInt32 {
        guard case .varint(let raw) = value else {
            throw ArgoPreambleError.invalid("field \(fieldNumber) is not a varint")
        }
        guard raw <= UInt64(UInt32.max) else {
            throw ArgoPreambleError.invalid("field \(fieldNumber) exceeds UInt32")
        }
        return UInt32(raw)
    }
}

private enum ArgoPreambleError: Error {
    case invalid(String)

    var reason: String {
        switch self {
        case .invalid(let reason):
            return reason
        }
    }
}
