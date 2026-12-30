import Darwin
import Foundation
import SQLite3

/// Error raised by `ReadOnlySQLite`. Keeps the SQLite result code so callers can
/// distinguish `SQLITE_BUSY` / `SQLITE_LOCKED` from hard failures.
struct SQLiteFailure: Error, Equatable, CustomStringConvertible {
    var code: Int32
    var message: String

    var isTransient: Bool { ReadOnlySQLite.isTransient(code) }
    var description: String { message }
}

/// Shared read-only SQLite wrapper.
/// Opens with `SQLITE_OPEN_READONLY | SQLITE_OPEN_URI` and a `file://<encoded>?mode=ro`
/// URI, then enforces `PRAGMA query_only = ON` and `PRAGMA busy_timeout = 1000`.
final class ReadOnlySQLite {
    let path: String
    private var db: OpaquePointer?

    init(path: String) throws {
        self.path = path
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI
        let rc = sqlite3_open_v2(Self.uri(for: path), &handle, flags, nil)
        guard rc == SQLITE_OK, let opened = handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "sqlite open failed \(rc)"
            if let handle {
                sqlite3_close(handle)
            }
            throw SQLiteFailure(code: rc, message: message)
        }
        db = opened
        do {
            try exec("PRAGMA query_only = ON;")
            try exec("PRAGMA busy_timeout = 1000;")
        } catch {
            sqlite3_close(opened)
            db = nil
            throw error
        }
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    static func uri(for path: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "?#")
        let encoded = path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path
        return "file://\(encoded)?mode=ro"
    }

    static func isTransient(_ code: Int32) -> Bool {
        let primary = code & 0xFF
        return primary == SQLITE_BUSY || primary == SQLITE_LOCKED
    }

    var errorMessage: String {
        guard let db else { return "sqlite connection closed" }
        return String(cString: sqlite3_errmsg(db))
    }

    var lastErrorCode: Int32 {
        db.map { sqlite3_errcode($0) } ?? SQLITE_MISUSE
    }

    func exec(_ sql: String) throws {
        var error: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &error)
        guard rc == SQLITE_OK else {
            let message = error.map { String(cString: $0) } ?? "sqlite exec failed \(rc)"
            sqlite3_free(error)
            throw SQLiteFailure(code: rc, message: message)
        }
    }

    func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        guard rc == SQLITE_OK, let statement else {
            throw SQLiteFailure(code: rc, message: errorMessage)
        }
        return statement
    }

    func bind(_ text: String, to statement: OpaquePointer?, at index: Int32 = 1) {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        _ = text.withCString { pointer in
            sqlite3_bind_text(statement, index, pointer, -1, transient)
        }
    }

    func bindInt(_ value: Int, to statement: OpaquePointer?, at index: Int32 = 1) {
        sqlite3_bind_int64(statement, index, sqlite3_int64(value))
    }

    func bindInt64(_ value: Int64, to statement: OpaquePointer?, at index: Int32 = 1) {
        sqlite3_bind_int64(statement, index, value)
    }

    func columnText(_ statement: OpaquePointer?, _ index: Int32) -> String {
        guard let pointer = sqlite3_column_text(statement, index) else { return "" }
        return String(cString: pointer)
    }

    func columnInt(_ statement: OpaquePointer?, _ index: Int32) -> Int {
        if sqlite3_column_type(statement, index) == SQLITE_NULL { return 0 }
        return Int(sqlite3_column_int64(statement, index))
    }

    func columnInt64(_ statement: OpaquePointer?, _ index: Int32) -> Int64 {
        if sqlite3_column_type(statement, index) == SQLITE_NULL { return 0 }
        return sqlite3_column_int64(statement, index)
    }

    func columnDouble(_ statement: OpaquePointer?, _ index: Int32) -> Double {
        if sqlite3_column_type(statement, index) == SQLITE_NULL { return 0 }
        return sqlite3_column_double(statement, index)
    }

    func columnBlob(_ statement: OpaquePointer?, _ index: Int32) -> Data? {
        if sqlite3_column_type(statement, index) == SQLITE_NULL {
            return nil
        }
        let length = Int(sqlite3_column_bytes(statement, index))
        if length <= 0 {
            return Data()
        }
        guard let ptr = sqlite3_column_blob(statement, index) else {
            return Data()
        }
        return Data(bytes: ptr, count: length)
    }

    /// Pins a single WAL read snapshot across multiple `SELECT` statements.
    func withReadTransaction<T>(_ body: () throws -> T) throws -> T {
        try exec("BEGIN DEFERRED;")
        do {
            let value = try body()
            try? exec("ROLLBACK;")
            return value
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }
}

/// Unified read-only file-system watcher for SQLite stores (`<db>`, `<db>-wal`, parent directory).
/// Uses `O_EVTONLY` + `DispatchSourceFileSystemObject` and rearms on delete/rename or when a
/// missing database/WAL file appears.
/// `debounceDelay == 0` fires immediately; `> 0` coalesces rapid events into one callback.
final class SQLiteFileWatcher {
    private enum SourceKind {
        case wal
        case db
        case dir
    }

    private let queue: DispatchQueue
    private let queueMarker = DispatchSpecificKey<Bool>()
    private let debounceDelay: TimeInterval
    private var onChange: (() -> Void)?
    private var databasePath = ""
    private var walSource: DispatchSourceFileSystemObject?
    private var dbSource: DispatchSourceFileSystemObject?
    private var dirSource: DispatchSourceFileSystemObject?
    private var pendingWork: DispatchWorkItem?
    private var stopped = false

    init(label: String = "gemini-task-acp.sqlite-watcher", debounceDelay: TimeInterval = 0) {
        self.queue = DispatchQueue(label: label)
        self.debounceDelay = debounceDelay
        queue.setSpecific(key: queueMarker, value: true)
    }

    deinit {
        stop()
    }

    func watch(databasePath: String, onChange: @escaping () -> Void) {
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.onChange = onChange
            if self.databasePath == databasePath
                && (self.walSource != nil || self.dbSource != nil || self.dirSource != nil) {
                return
            }
            self.cancelSourcesLocked()
            self.databasePath = databasePath
            guard !databasePath.isEmpty else { return }
            self.armLocked()
        }
    }

    func stop() {
        syncOnQueue {
            stopped = true
            pendingWork?.cancel()
            pendingWork = nil
            cancelSourcesLocked()
            onChange = nil
        }
    }

    private func syncOnQueue(_ body: () -> Void) {
        if DispatchQueue.getSpecific(key: queueMarker) == true {
            body()
        } else {
            queue.sync(execute: body)
        }
    }

    private func armLocked() {
        let walPath = databasePath + "-wal"
        walSource = makeSource(path: walPath, kind: .wal, rearmOnDelete: true)
        dbSource = makeSource(path: databasePath, kind: .db, rearmOnDelete: true)
        if walSource == nil || dbSource == nil {
            let dir = (databasePath as NSString).deletingLastPathComponent
            dirSource = makeSource(path: dir, kind: .dir, rearmOnDelete: false)
        }
    }

    private func activeSource(for kind: SourceKind) -> DispatchSourceFileSystemObject? {
        switch kind {
        case .wal:
            return walSource
        case .db:
            return dbSource
        case .dir:
            return dirSource
        }
    }

    private func needsRearmLocked() -> Bool {
        let walPath = databasePath + "-wal"
        let walAppeared = walSource == nil && FileManager.default.fileExists(atPath: walPath)
        let dbAppeared = dbSource == nil && FileManager.default.fileExists(atPath: databasePath)
        return walAppeared || dbAppeared
    }

    private func makeSource(path: String, kind: SourceKind, rearmOnDelete: Bool) -> DispatchSourceFileSystemObject? {
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        let mask: DispatchSource.FileSystemEvent = [.write, .extend, .attrib, .rename, .delete]
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: mask, queue: queue)
        // Do not capture `source` strongly inside its own handler to avoid a retain cycle.
        source.setEventHandler { [weak self] in
            guard let self, !self.stopped else { return }
            let flags = self.activeSource(for: kind)?.data ?? []
            self.fireCallbackLocked()
            guard !self.stopped else { return }
            if rearmOnDelete && (flags.contains(.delete) || flags.contains(.rename)) {
                self.cancelSourcesLocked()
                self.armLocked()
            } else if self.needsRearmLocked() {
                self.cancelSourcesLocked()
                self.armLocked()
            }
        }
        source.setCancelHandler {
            close(fd)
        }
        source.resume()
        return source
    }

    private func fireCallbackLocked() {
        if debounceDelay <= 0 {
            onChange?()
            return
        }
        pendingWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped else { return }
            self.pendingWork = nil
            self.onChange?()
        }
        pendingWork = work
        queue.asyncAfter(deadline: .now() + debounceDelay, execute: work)
    }

    private func cancelSourcesLocked() {
        walSource?.cancel()
        walSource = nil
        dbSource?.cancel()
        dbSource = nil
        dirSource?.cancel()
        dirSource = nil
    }
}
