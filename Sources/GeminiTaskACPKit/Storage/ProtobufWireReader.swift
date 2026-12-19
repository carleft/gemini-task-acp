import Foundation

enum ProtobufWireError: Error, Equatable {
    case truncated
    case malformedVarint
    case invalidFieldNumber
    case unsupportedWireType(UInt64)
}

enum ProtobufWireValue: Equatable {
    case varint(UInt64)
    case fixed64(UInt64)
    /// Zero-based byte range into the input buffer or data.
    case bytes(Range<Int>)
    case fixed32(UInt32)
}

enum ProtobufWireReader {
    static func parse(
        _ bytes: UnsafeBufferPointer<UInt8>,
        _ visitor: (_ fieldNumber: UInt64, _ value: ProtobufWireValue) throws -> Void
    ) throws {
        var offset = 0
        while offset < bytes.count {
            let tag = try readVarint(bytes, offset: &offset)
            let fieldNumber = tag >> 3
            guard fieldNumber > 0 else { throw ProtobufWireError.invalidFieldNumber }
            let wireType = tag & 0x7
            switch wireType {
            case 0:
                let value = try readVarint(bytes, offset: &offset)
                try visitor(fieldNumber, .varint(value))
            case 1:
                guard bytes.count - offset >= 8 else { throw ProtobufWireError.truncated }
                var value: UInt64 = 0
                for index in 0..<8 {
                    value |= UInt64(bytes[offset + index]) << UInt64(index * 8)
                }
                offset += 8
                try visitor(fieldNumber, .fixed64(value))
            case 2:
                let len64 = try readVarint(bytes, offset: &offset)
                guard len64 <= UInt64(bytes.count - offset) else { throw ProtobufWireError.truncated }
                let len = Int(len64)
                let start = offset
                offset += len
                try visitor(fieldNumber, .bytes(start..<offset))
            case 5:
                guard bytes.count - offset >= 4 else { throw ProtobufWireError.truncated }
                var value: UInt32 = 0
                for index in 0..<4 {
                    value |= UInt32(bytes[offset + index]) << UInt32(index * 8)
                }
                offset += 4
                try visitor(fieldNumber, .fixed32(value))
            default:
                throw ProtobufWireError.unsupportedWireType(wireType)
            }
        }
    }

    static func parse(
        _ data: Data,
        _ visitor: (_ fieldNumber: UInt64, _ value: ProtobufWireValue) throws -> Void
    ) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard !rawBuffer.isEmpty else { return }
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            try parse(bytes, visitor)
        }
    }

    private static func readVarint(
        _ bytes: UnsafeBufferPointer<UInt8>,
        offset: inout Int
    ) throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            guard offset < bytes.count else { throw ProtobufWireError.truncated }
            let byte = bytes[offset]
            offset += 1
            if shift == 63 && byte > 1 { throw ProtobufWireError.malformedVarint }
            result |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
            if shift > 63 { throw ProtobufWireError.malformedVarint }
        }
    }
}

enum ProtobufWireWriter {
    static func appendVarint(_ value: UInt64, to data: inout Data) {
        var remaining = value
        repeat {
            var byte = UInt8(remaining & 0x7F)
            remaining >>= 7
            if remaining != 0 { byte |= 0x80 }
            data.append(byte)
        } while remaining != 0
    }

    static func appendTag(fieldNumber: UInt64, wireType: UInt64, to data: inout Data) {
        appendVarint((fieldNumber << 3) | (wireType & 0x7), to: &data)
    }

    static func appendVarintField(_ fieldNumber: UInt64, _ value: UInt64, to data: inout Data) {
        appendTag(fieldNumber: fieldNumber, wireType: 0, to: &data)
        appendVarint(value, to: &data)
    }

    static func appendFixed64(_ fieldNumber: UInt64, _ value: UInt64, to data: inout Data) {
        appendTag(fieldNumber: fieldNumber, wireType: 1, to: &data)
        for index in 0..<8 {
            data.append(UInt8((value >> UInt64(index * 8)) & 0xFF))
        }
    }

    static func appendBytes(_ fieldNumber: UInt64, _ bytes: Data, to data: inout Data) {
        appendTag(fieldNumber: fieldNumber, wireType: 2, to: &data)
        appendVarint(UInt64(bytes.count), to: &data)
        data.append(bytes)
    }

    static func appendString(_ fieldNumber: UInt64, _ string: String, to data: inout Data) {
        appendBytes(fieldNumber, Data(string.utf8), to: &data)
    }

    static func appendFixed32(_ fieldNumber: UInt64, _ value: UInt32, to data: inout Data) {
        appendTag(fieldNumber: fieldNumber, wireType: 5, to: &data)
        for index in 0..<4 {
            data.append(UInt8((value >> UInt32(index * 8)) & 0xFF))
        }
    }
}
