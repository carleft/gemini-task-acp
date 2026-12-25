import Darwin
import Foundation

/// Thread-safe stderr writer backed by `Darwin.write`.
/// Never throws and ignores `SIGPIPE` so a closed stderr pipe cannot terminate the process.
enum StderrLog {
    private static let ignoreSIGPIPE: Void = {
        signal(SIGPIPE, SIG_IGN)
    }()
    /// One lock covers a whole line so concurrent chunks cannot interleave on stderr.
    private static let lock = NSLock()

    static func layer(_ layer: String, turnId: String, obsSeq: Int, event: String, fields: String = "") {
        write(TurnLog.layerLine(layer: layer, turnId: turnId, obsSeq: obsSeq, event: event, fields: fields))
    }

    static func write(_ message: String, prefixed: Bool = true, persist: Bool? = nil) {
        _ = ignoreSIGPIPE
        let text = prefixed ? "\(Product.name): \(message)\n" : "\(message)\n"
        let line = Data(text.utf8)
        lock.lock()
        line.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let wrote = Darwin.write(STDERR_FILENO, base.advanced(by: offset), raw.count - offset)
                if wrote > 0 {
                    offset += wrote
                } else if wrote < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
        lock.unlock()

        let shouldPersist = persist ?? prefixed
        if shouldPersist {
            BridgeLogStore.append(message: message)
        }
    }
}
