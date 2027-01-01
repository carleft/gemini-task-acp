import Darwin
import Foundation

enum FrameWriteResult: Equatable, Sendable {
    case complete
    case encodingFailed
    case notWritten
    case partial
}

protocol AcpTransport: AnyObject {
    var outputClosed: Bool { get }
    func readMessage() -> [String: Any]?
    func deliverIfResponse(_ message: [String: Any]) -> Bool
    @discardableResult
    func respond(id: Any, result: Any) -> FrameWriteResult
    @discardableResult
    func respondError(id: Any, code: Int, message: String) -> FrameWriteResult
    @discardableResult
    func respondError(id: Any, code: Int, message: String, data: [String: Any]?) -> FrameWriteResult
    @discardableResult
    func notify(method: String, params: [String: Any]) -> FrameWriteResult
    func sendReverseRequest(
        method: String,
        params: [String: Any],
        timeout: TimeInterval,
        control: TurnControl?,
        onWritten: (() -> Void)?
    ) -> [String: Any]?
    func cancelPendingReverseRequests()
}

extension AcpTransport {
    func sendReverseRequest(method: String, params: [String: Any], timeout: TimeInterval) -> [String: Any]? {
        sendReverseRequest(
            method: method,
            params: params,
            timeout: timeout,
            control: nil,
            onWritten: nil
        )
    }

    func sendReverseRequest(
        method: String,
        params: [String: Any],
        timeout: TimeInterval,
        control: TurnControl?
    ) -> [String: Any]? {
        sendReverseRequest(
            method: method,
            params: params,
            timeout: timeout,
            control: control,
            onWritten: nil
        )
    }

    func cancelPendingReverseRequests() {}
}

/// JSON-RPC 2.0 over stdio NDJSON. Every frame includes `"jsonrpc": "2.0"`.
/// Logs go to stderr. A short read uses `Darwin.read` so a single line is not held
/// until the buffer fills.
final class JsonRpcTransport: AcpTransport {
    typealias RawWriter = (Int32, UnsafeRawPointer, Int) -> Int

    private static let ignoreSIGPIPE: Void = {
        #if canImport(Darwin)
        _ = signal(SIGPIPE, SIG_IGN)
        #endif
    }()

    private final class ReverseRequestSlot {
        private let lock = NSLock()
        private var signaled = false
        private var storedPayload: [String: Any]?
        let semaphore = DispatchSemaphore(value: 0)

        func resolve(_ message: [String: Any]?) {
            lock.lock()
            guard !signaled else {
                lock.unlock()
                return
            }
            signaled = true
            storedPayload = message
            lock.unlock()
            semaphore.signal()
        }

        func payload() -> [String: Any]? {
            lock.lock()
            defer { lock.unlock() }
            return storedPayload
        }
    }

    private let inputFD: Int32
    private let outputFD: Int32
    private let rawWriter: RawWriter
    private let stateLock = NSLock()
    private let writeLock = NSLock()
    private let waitLock = NSLock()
    private var _outputClosed = false
    private var _didNotifyOutputClosed = false
    private var outputClosedHandler: (() -> Void)?
    private var waiters: [String: ([String: Any]?) -> Void] = [:]
    private var buffer = Data()
    private var nextServerID = 0
    static let maxFrameBytes = 64 * 1024 * 1024

    static func wouldRejectFrame(currentBufferLength: Int, incomingBytes: Int) -> Bool {
        currentBufferLength + incomingBytes > maxFrameBytes
    }

    var outputClosed: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _outputClosed
    }

    init(
        inputFD: Int32 = STDIN_FILENO,
        outputFD: Int32 = STDOUT_FILENO,
        writer: RawWriter? = nil,
        onOutputClosed: (() -> Void)? = nil
    ) {
        self.inputFD = inputFD
        self.outputFD = outputFD
        self.rawWriter = writer ?? { fd, base, count in
            Darwin.write(fd, base, count)
        }
        self.outputClosedHandler = onOutputClosed
    }

    /// Registers a callback invoked once (outside all internal locks) after output closes.
    /// If output already closed before a handler was notified, the handler fires immediately
    /// outside `stateLock`.
    func setOutputClosedHandler(_ handler: (() -> Void)?) {
        var immediate: (() -> Void)?
        stateLock.lock()
        outputClosedHandler = handler
        if _outputClosed, !_didNotifyOutputClosed, let handler {
            _didNotifyOutputClosed = true
            immediate = handler
        }
        stateLock.unlock()
        immediate?()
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
            let count = Self.readChunkIgnoringEINTR(inputFD: inputFD, chunk: &chunk)
            if count <= 0 { return nil }
            if buffer.count + count > Self.maxFrameBytes {
                StderrLog.write("Rejecting oversized JSON-RPC frame")
                buffer.removeAll(keepingCapacity: false)
                return nil
            }
            buffer.append(contentsOf: chunk[0..<count])
        }
    }

    /// A client reply to `sendReverseRequest` has an `id` and no `method`.
    func deliverIfResponse(_ message: [String: Any]) -> Bool {
        if message["method"] != nil { return false }
        if let id = message["id"] {
            let key = Self.idKey(id)
            waitLock.lock()
            let waiter = waiters.removeValue(forKey: key)
            waitLock.unlock()
            if let waiter {
                waiter(message)
                return true
            }
            if message["result"] != nil || message["error"] != nil {
                StderrLog.write("Ignoring JSON-RPC response without matching waiter id=\(key)")
                return true
            }
            return false
        }
        if message["result"] != nil || message["error"] != nil {
            StderrLog.write("Ignoring method-less JSON-RPC response without id")
            return true
        }
        StderrLog.write("Ignoring method-less JSON-RPC message without id")
        return false
    }

    @discardableResult
    func respond(id: Any, result: Any) -> FrameWriteResult {
        send(["id": id, "result": result])
    }

    @discardableResult
    func respondError(id: Any, code: Int, message: String) -> FrameWriteResult {
        respondError(id: id, code: code, message: message, data: nil)
    }

    @discardableResult
    func respondError(id: Any, code: Int, message: String, data: [String: Any]?) -> FrameWriteResult {
        var errorObj: [String: Any] = ["code": code, "message": message]
        if let data, !data.isEmpty {
            errorObj["data"] = data
        }
        return send(["id": id, "error": errorObj])
    }

    @discardableResult
    func notify(method: String, params: [String: Any]) -> FrameWriteResult {
        send(["method": method, "params": params])
    }

    func sendReverseRequest(
        method: String,
        params: [String: Any],
        timeout: TimeInterval,
        control: TurnControl?,
        onWritten: (() -> Void)?
    ) -> [String: Any]? {
        if timeout <= 0 || outputClosed || control?.isCancelled() == true {
            return nil
        }

        let slot = ReverseRequestSlot()
        waitLock.lock()
        nextServerID += 1
        let id = "srv-\(nextServerID)"
        waiters[id] = { message in
            slot.resolve(message)
        }
        waitLock.unlock()

        if outputClosed || control?.isCancelled() == true {
            cancelWaiter(id: id)
            return nil
        }

        let cancelToken = control?.addCancelHandler { [weak self] in
            self?.cancelWaiter(id: id)
        }
        defer {
            if let cancelToken {
                control?.removeCancelHandler(cancelToken)
            }
        }

        if outputClosed || control?.isCancelled() == true {
            cancelWaiter(id: id)
            return nil
        }

        let writeResult = send(["id": id, "method": method, "params": params], onWritten: onWritten)
        if writeResult != .complete {
            waitLock.lock()
            _ = waiters.removeValue(forKey: id)
            waitLock.unlock()
            return nil
        }

        if slot.semaphore.wait(timeout: .now() + timeout) == .timedOut {
            waitLock.lock()
            let removed = waiters.removeValue(forKey: id)
            waitLock.unlock()
            if removed != nil {
                return nil
            }
            slot.semaphore.wait()
        }
        return slot.payload()
    }

    private func cancelWaiter(id: String) {
        waitLock.lock()
        let waiter = waiters.removeValue(forKey: id)
        waitLock.unlock()
        waiter?(nil)
    }

    private func markOutputClosed() -> (becameClosed: Bool, handler: (() -> Void)?) {
        stateLock.lock()
        let becameClosed = !_outputClosed
        _outputClosed = true
        var handler: (() -> Void)?
        if !_didNotifyOutputClosed, let registered = outputClosedHandler {
            _didNotifyOutputClosed = true
            handler = registered
        }
        stateLock.unlock()
        return (becameClosed, handler)
    }

    private func finishOutputClosed(becameClosed: Bool, handler: (() -> Void)?) {
        if becameClosed {
            cancelPendingReverseRequests()
        }
        handler?()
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

    @discardableResult
    func send(_ object: [String: Any], onWritten: (() -> Void)? = nil) -> FrameWriteResult {
        _ = Self.ignoreSIGPIPE
        if outputClosed {
            return .notWritten
        }

        var payload = object
        if payload["jsonrpc"] == nil {
            payload["jsonrpc"] = "2.0"
        }
        guard JSONSerialization.isValidJSONObject(payload),
              var data = try? JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes]) else {
            StderrLog.write("Dropping unencodable JSON-RPC message")
            return .encodingFailed
        }
        data.append(0x0A)

        var result: FrameWriteResult = .notWritten
        var closeTransition: (becameClosed: Bool, handler: (() -> Void)?)?

        writeLock.lock()
        if outputClosed {
            writeLock.unlock()
            return .notWritten
        }
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else {
                result = .notWritten
                return
            }
            var offset = 0
            while offset < raw.count {
                let remaining = raw.count - offset
                let wrote = rawWriter(outputFD, base.advanced(by: offset), remaining)
                if wrote > 0 {
                    offset += min(wrote, remaining)
                } else if wrote < 0 && errno == EINTR {
                    continue
                } else {
                    result = offset == 0 ? .notWritten : .partial
                    return
                }
            }
            result = .complete
        }
        if result == .notWritten || result == .partial {
            closeTransition = markOutputClosed()
        }
        writeLock.unlock()

        if result == .complete {
            onWritten?()
            return .complete
        }
        if let closeTransition {
            finishOutputClosed(becameClosed: closeTransition.becameClosed, handler: closeTransition.handler)
        }
        return result
    }

    static func idKey(_ id: Any) -> String {
        if let text = id as? String { return text }
        if let number = id as? NSNumber { return number.stringValue }
        return String(describing: id)
    }

    static func readChunkIgnoringEINTR(inputFD: Int32, chunk: inout [UInt8]) -> Int {
        chunk.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return -1 }
            while true {
                let n = Darwin.read(inputFD, base, raw.count)
                if n >= 0 || errno != EINTR { return n }
            }
        }
    }
}
