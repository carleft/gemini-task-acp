import Foundation

/// Pure ChatInfo protobuf helpers. `f10` is the chat title (wire type 2 / UTF-8 string).
enum ChatInfoProto {
    static func decodeTitle(_ data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        var title: String?
        do {
            try ProtobufWireReader.parse(data) { fieldNumber, value in
                guard fieldNumber == 10 else { return }
                title = nil
                guard case .bytes(let range) = value else { return }
                guard let text = String(data: data[range], encoding: .utf8) else { return }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    title = trimmed
                }
            }
        } catch {
            return nil
        }
        return title
    }
}
