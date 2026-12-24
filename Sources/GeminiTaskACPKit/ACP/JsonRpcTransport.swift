import Darwin
import Foundation

protocol AcpTransport: AnyObject {
    func readMessage() -> [String: Any]?
    func deliverIfResponse(_ message: [String: Any]) -> Bool
    func respond(id: Any, result: Any)
    func respondError(id: Any, code: Int, message: String)
    func respondError(id: Any, code: Int, message: String, data: [String: Any]?)
    func notify(method: String, params: [String: Any])
    func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval) -> [String: Any]?
    func sendReverseRequest(
        method: String,
        params: [String: Any],
        timeout: TimeInterval,
        control: TurnControl?
    ) -> [String: Any]?
    func cancelPendingReverseRequests()
}

extension AcpTransport {
    func respondError(id: Any, code: Int, message: String, data: [String: Any]?) {
        _ = data
        respondError(id: id, code: code, message: message)
    }

    func sendReverseRequest(
        method: String,
        params: [String: Any],
        timeout: TimeInterval,
        control: TurnControl?
    ) -> [String: Any]? {
        if timeout <= 0 || control?.isCancelled() == true {
            return nil
        }
        return sendReverseRequest(method: method, params: params, timeout: timeout)
    }

    func cancelPendingReverseRequests() {}
}

/// JSON-RPC 2.0 over stdio NDJSON. Every frame includes `"jsonrpc": "2.0"`.
/// Logs go to stderr. A short read uses `Darwin.read` so a single line is not held
/// until the buffer fills.
final class JsonRpcTransport: AcpTransport {
    private let inputFD: Int32
    private let outputFD: Int32
    private let writeLock = NSLock()
    private let waitLock = NSLock()
    private var waiters: [String: ([String: Any]?) -> Void] = [:]
    private var buffer = Data()
    private var nextServerID = 0

    init(inputFD: Int32 = STDIN_FILENO, outputFD: Int32 = STDOUT_FILENO) {
        self.inputFD = inputFD
        self.outputFD = outputFD
    }

    func readMessage() -> [String: Any]? {
        var chunk = [UInt8](repeating: 0, count: 8192)
        while true {
            if let newline = buffer.firstIndex(of: 10) {
                let line = Data(buffer.prefix(upTo: newline))
                buffer.removeSubrange(buffer.startIndex...newline)
                if line.isEmpty { continue }
                guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                    StderrLog.write("Ignoring unparseable JSON-RPC line")
                    continue
                }
                return object
            }
            let count = chunk.withUnsafeMutableBytes { raw in
                Darwin.read(inputFD, raw.baseAddress, raw.count)
            }
            if count <= 0 { return nil }
            buffer.append(contentsOf: chunk[0..<count])
        }
    }

    /// A client reply to `sendReverseRequest` has an `id` and no `method`.
    func deliverIfResponse(_ message: [String: Any]) -> Bool {
        if message["method"] != nil { return false }
        guard let id = message["id"] else { return true }
        let key = Self.idKey(id)
        waitLock.lock()
        let waiter = waiters.removeValue(forKey: key)
        waitLock.unlock()
        if let waiter {
            waiter(message)
        }
        return true
    }

    func respond(id: Any, result: Any) {
        send(["id": id, "result": result])
    }

    func respondError(id: Any, code: Int, message: String) {
        respondError(id: id, code: code, message: message, data: nil)
    }

    func respondError(id: Any, code: Int, message: String, data: [String: Any]?) {
        var errorObj: [String: Any] = ["code": code, "message": message]
        if let data, !data.isEmpty {
            errorObj["data"] = data
        }
        send(["id": id, "error": errorObj])
    }

    func notify(method: String, params: [String: Any]) {
        send(["method": method, "params": params])
    }

    func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval) -> [String: Any]? {
        sendReverseRequest(method: method, params: params, timeout: timeout, control: nil)
    }

    func sendReverseRequest(
        method: String,
        params: [String: Any],
        timeout: TimeInterval,
        control: TurnControl?
    ) -> [String: Any]? {
        if timeout <= 0 || control?.isCancelled() == true {
            return nil
        }
        let semaphore = DispatchSemaphore(value: 0)
        var payload: [String: Any]?
        var signaled = false

        waitLock.lock()
        nextServerID += 1
        let id = "srv-\(nextServerID)"
        waiters[id] = { message in
            if !signaled {
                signaled = true
                payload = message
                semaphore.signal()
            }
        }
        waitLock.unlock()

        let cancelToken = control?.addCancelHandler { [weak self] in
            self?.cancelWaiter(id: id)
        }
        defer {
            if let cancelToken {
                control?.removeCancelHandler(cancelToken)
            }
        }

        if control?.isCancelled() == true {
            cancelWaiter(id: id)
            return nil
        }

        send(["id": id, "method": method, "params": params])
        if semaphore.wait(timeout: .now() + timeout) == .timedOut {
            waitLock.lock()
            let removed = waiters.removeValue(forKey: id)
            waitLock.unlock()
            if removed != nil {
                return nil
            }
            semaphore.wait()
        }
        return payload
    }

    private func cancelWaiter(id: String) {
        waitLock.lock()
        let waiter = waiters.removeValue(forKey: id)
        waitLock.unlock()
        waiter?(nil)
    }

    func cancelPendingReverseRequests() {
        waitLock.lock()
        let pending = Array(waiters.values)
        waiters.removeAll()
        waitLock.unlock()
        for waiter in pending {
            waiter(nil)
        }
    }

    func send(_ object: [String: Any]) {
        var payload = object
        if payload["jsonrpc"] == nil {
            payload["jsonrpc"] = "2.0"
        }
        guard JSONSerialization.isValidJSONObject(payload),
              var data = try? JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes]) else {
            StderrLog.write("Dropping unencodable JSON-RPC message")
            return
        }
        data.append(0x0A)
        writeLock.lock()
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let wrote = Darwin.write(outputFD, base.advanced(by: offset), raw.count - offset)
                if wrote <= 0 { break }
                offset += wrote
            }
        }
        writeLock.unlock()
    }

    static func idKey(_ id: Any) -> String {
        if let text = id as? String { return text }
        if let number = id as? NSNumber { return number.stringValue }
        return String(describing: id)
    }
}
