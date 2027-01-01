import Foundation

func withEnvironment(
    _ values: [String: String],
    clearing extra: [String] = [],
    _ body: () throws -> Void
) rethrows {
    var saved: [String: String] = [:]
    let keys = Set(values.keys).union(extra)
    for key in keys {
        if let existing = getenv(key) {
            saved[key] = String(cString: existing)
        }
    }
    for key in extra where values[key] == nil {
        unsetenv(key)
    }
    for (key, value) in values {
        setenv(key, value, 1)
    }
    defer {
        for key in keys {
            if let previous = saved[key] {
                setenv(key, previous, 1)
            } else {
                unsetenv(key)
            }
        }
    }
    try body()
}

final class PermissionAllowTransport: AcpTransport {
    var outputClosed: Bool { false }
    private let lock = NSLock()
    private var responses: [String: [String: Any]] = [:]
    var permissionRequestCount = 0

    func readMessage() -> [String: Any]? { nil }
    func deliverIfResponse(_ message: [String: Any]) -> Bool { false }
    @discardableResult func respond(id: Any, result: Any) -> FrameWriteResult {
        lock.lock()
        responses[JsonRpcTransport.idKey(id)] = ["id": id, "result": result]
        lock.unlock()
        return .complete
    }
    @discardableResult func respondError(id: Any, code: Int, message: String) -> FrameWriteResult { .complete }
    @discardableResult func notify(method: String, params: [String: Any]) -> FrameWriteResult { .complete }
    func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval) -> [String: Any]? {
        _ = params
        _ = timeout
        guard method == "session/request_permission" else { return nil }
        lock.lock()
        permissionRequestCount += 1
        lock.unlock()
        return [
            "result": [
                "outcome": [
                    "outcome": "selected",
                    "optionId": "allow-once",
                ],
            ],
        ]
    }

    @discardableResult func respondError(id: Any, code: Int, message: String, data: [String: Any]?) -> FrameWriteResult { respondError(id: id, code: code, message: message) }

    func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval, control: TurnControl?, onWritten: (() -> Void)?) -> [String: Any]? { onWritten?(); return sendReverseRequest(method: method, params: params, timeout: timeout) }
}

final class RecordingTransport: AcpTransport {
    var outputClosed: Bool { false }
    private let lock = NSLock()
    private var responses: [String: [String: Any]] = [:]
    private var updates: [[String: Any]] = []
    private let signal = DispatchSemaphore(value: 0)

    func readMessage() -> [String: Any]? { nil }

    func deliverIfResponse(_ message: [String: Any]) -> Bool { false }

    @discardableResult func respond(id: Any, result: Any) -> FrameWriteResult {
        lock.lock()
        responses[JsonRpcTransport.idKey(id)] = ["id": id, "result": result]
        lock.unlock()
        signal.signal()
        return .complete
    }

    @discardableResult func respondError(id: Any, code: Int, message: String) -> FrameWriteResult {
        return respondError(id: id, code: code, message: message, data: nil)
    }

    @discardableResult func respondError(id: Any, code: Int, message: String, data: [String: Any]?) -> FrameWriteResult {
        var errorObj: [String: Any] = ["code": code, "message": message]
        if let data, !data.isEmpty {
            errorObj["data"] = data
        }
        lock.lock()
        responses[JsonRpcTransport.idKey(id)] = ["id": id, "error": errorObj]
        lock.unlock()
        signal.signal()
        return .complete
    }

    @discardableResult func notify(method: String, params: [String: Any]) -> FrameWriteResult {
        lock.lock()
        updates.append(["method": method, "params": params])
        lock.unlock()
        return .complete
    }

    func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval) -> [String: Any]? {
        nil
    }

    func recordedUpdates() -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        return updates
    }

    func recordedMessageText() -> String {
        recordedUpdates().compactMap { item -> String? in
            let params = item["params"] as? [String: Any]
            let update = params?["update"] as? [String: Any]
            guard update?["sessionUpdate"] as? String == "agent_message_chunk" else { return nil }
            let content = update?["content"] as? [String: Any]
            return content?["text"] as? String
        }.joined()
    }

    func response(id: Any) -> [String: Any]? {
        lock.lock()
        defer { lock.unlock() }
        return responses[JsonRpcTransport.idKey(id)]
    }

    func waitForResponse(id: Any, timeout: TimeInterval) -> [String: Any]? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let found = response(id: id) { return found }
            _ = signal.wait(timeout: .now() + 0.05)
        }
        return response(id: id)
    }

    func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval, control: TurnControl?, onWritten: (() -> Void)?) -> [String: Any]? { onWritten?(); return sendReverseRequest(method: method, params: params, timeout: timeout) }
}
