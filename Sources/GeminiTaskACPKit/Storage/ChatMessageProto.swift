import Foundation

struct DecodedChatMessage: Equatable {
    var messageUUID: String
    var sender: UInt64
    var text: String
    var chatUUID: String
    var timestamp: UInt64?
    var thoughtField19Count: Int
    var thoughtField21Count: Int
    var activityBlockCount: Int
    var topLevelVarints: [UInt64: UInt64]
    var topLevelFieldNumbers: [UInt64]
}

enum ChatMessageProtoError: Error, Equatable, CustomStringConvertible {
    case malformedProtobuf(ProtobufWireError)
    case invalidUTF8(field: UInt64)

    var description: String {
        switch self {
        case .malformedProtobuf(let error):
            return "malformed protobuf: \(error)"
        case .invalidUTF8(let field):
            return "invalid UTF-8 in field \(field)"
        }
    }
}

enum ChatMessageProto {
    static let senderFrontendAgent: UInt64 = 2

    static func decode(_ data: Data) throws -> DecodedChatMessage {
        let base = data.startIndex
        var messageUUID = ""
        var sender: UInt64 = 0
        var text = ""
        var chatUUID = ""
        var timestamp: UInt64?
        var thoughtField19Count = 0
        var thoughtField21Count = 0
        var activityBlockCount = 0
        var topLevelVarints: [UInt64: UInt64] = [:]
        var fieldNumbers: Set<UInt64> = []

        do {
            try ProtobufWireReader.parse(data) { fieldNumber, value in
                fieldNumbers.insert(fieldNumber)
                if case .varint(let raw) = value {
                    topLevelVarints[fieldNumber] = raw
                }
                switch fieldNumber {
                case 1:
                    if case .bytes(let range) = value {
                        messageUUID = try utf8String(data, base: base, range: range, field: 1)
                    }
                case 2:
                    if case .varint(let raw) = value {
                        sender = raw
                    }
                case 3:
                    if case .bytes(let range) = value {
                        text = try utf8String(data, base: base, range: range, field: 3)
                    }
                case 5:
                    if case .bytes(let range) = value {
                        chatUUID = try utf8String(data, base: base, range: range, field: 5)
                    }
                case 13:
                    if case .varint(let raw) = value {
                        timestamp = raw
                    }
                case 19:
                    thoughtField19Count += 1
                case 21:
                    thoughtField21Count += 1
                case 31:
                    activityBlockCount += 1
                default:
                    break
                }
            }
        } catch let error as ChatMessageProtoError {
            throw error
        } catch let error as ProtobufWireError {
            throw ChatMessageProtoError.malformedProtobuf(error)
        } catch {
            throw error
        }

        return DecodedChatMessage(
            messageUUID: messageUUID,
            sender: sender,
            text: text,
            chatUUID: chatUUID,
            timestamp: timestamp,
            thoughtField19Count: thoughtField19Count,
            thoughtField21Count: thoughtField21Count,
            activityBlockCount: activityBlockCount,
            topLevelVarints: topLevelVarints,
            topLevelFieldNumbers: fieldNumbers.sorted()
        )
    }

    static func encodeForTesting(
        messageUUID: String,
        sender: UInt64 = 2,
        text: String,
        chatUUID: String,
        extraVarints: [UInt64: UInt64] = [:],
        activityBlocks: Int = 0
    ) -> Data {
        var data = Data()
        ProtobufWireWriter.appendString(1, messageUUID, to: &data)
        ProtobufWireWriter.appendVarintField(2, sender, to: &data)
        ProtobufWireWriter.appendString(3, text, to: &data)
        ProtobufWireWriter.appendString(5, chatUUID, to: &data)
        for fieldNumber in extraVarints.keys.sorted() {
            ProtobufWireWriter.appendVarintField(fieldNumber, extraVarints[fieldNumber] ?? 0, to: &data)
        }
        for _ in 0..<max(0, activityBlocks) {
            ProtobufWireWriter.appendBytes(31, Data(), to: &data)
        }
        return data
    }

    private static func utf8String(
        _ data: Data,
        base: Data.Index,
        range: Range<Int>,
        field: UInt64
    ) throws -> String {
        let slice = data[(base + range.lowerBound)..<(base + range.upperBound)]
        guard let string = String(data: slice, encoding: .utf8) else {
            throw ChatMessageProtoError.invalidUTF8(field: field)
        }
        return string
    }
}
