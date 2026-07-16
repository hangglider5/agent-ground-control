import CSQLite
import Foundation

public enum PersistenceError: Error, Equatable, Sendable {
    case integrityFailed
    case unsupportedSchema(found: Int, supported: Int)
    case invalidSchemaVersion
    case invalidStoredData
    case invalidLimit
    case sqliteFailure(code: Int32, message: String)
}

enum SQLiteValue: Sendable {
    case integer(Int64)
    case double(Double)
    case text(String)
    case blob(Data)
    case null
}

final class SQLiteDatabase {
    private var handle: OpaquePointer?
    private let url: URL

    init(url: URL, configureForUse: Bool = true) throws {
        self.url = url
        let fileManager = FileManager.default
        let existed = fileManager.fileExists(atPath: url.path)

        if existed {
            let originalFiles = Self.capturePersistedFiles(for: url)
            do {
                try Self.preflightQuickCheck(url: url)
            } catch {
                try? Self.restorePersistedFiles(originalFiles, for: url)
                throw PersistenceError.integrityFailed
            }
        }

        var opened: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        let result = sqlite3_open_v2(url.path, &opened, flags, nil)
        guard result == SQLITE_OK, let opened else {
            let message = opened.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            if let opened { sqlite3_close(opened) }
            throw PersistenceError.sqliteFailure(code: result, message: message)
        }
        handle = opened

        do {
            if !existed {
                try quickCheck()
            }
            if configureForUse {
                try configureConnection()
            }
        } catch {
            close()
            throw error
        }
    }

    deinit {
        close()
    }

    func close() {
        guard let handle else { return }
        sqlite3_close(handle)
        self.handle = nil
    }

    func execute(_ sql: String, bindings: [SQLiteValue] = []) throws {
        try withStatement(sql, bindings: bindings) { statement in
            let result = sqlite3_step(statement)
            guard result == SQLITE_DONE else { throw failure(code: result) }
        }
    }

    func query<T>(
        _ sql: String,
        bindings: [SQLiteValue] = [],
        transform: (OpaquePointer) throws -> T
    ) throws -> [T] {
        try withStatement(sql, bindings: bindings) { statement in
            var rows: [T] = []
            while true {
                let result = sqlite3_step(statement)
                switch result {
                case SQLITE_ROW:
                    rows.append(try transform(statement))
                case SQLITE_DONE:
                    return rows
                default:
                    throw failure(code: result)
                }
            }
        }
    }

    func textValues(_ sql: String, bindings: [SQLiteValue] = []) throws -> [String] {
        try query(sql, bindings: bindings) { statement in
            guard let bytes = sqlite3_column_text(statement, 0) else {
                throw PersistenceError.invalidStoredData
            }
            return String(cString: bytes)
        }
    }

    func blobValues(_ sql: String, bindings: [SQLiteValue] = []) throws -> [Data] {
        try query(sql, bindings: bindings) { statement in
            let count = Int(sqlite3_column_bytes(statement, 0))
            guard count == 0 || sqlite3_column_blob(statement, 0) != nil else {
                throw PersistenceError.invalidStoredData
            }
            guard count > 0 else { return Data() }
            return Data(bytes: sqlite3_column_blob(statement, 0), count: count)
        }
    }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let value = try body()
            try execute("COMMIT")
            return value
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func quickCheck() throws {
        do {
            let rows = try textValues("PRAGMA quick_check")
            guard rows == ["ok"] else { throw PersistenceError.integrityFailed }
        } catch let error as PersistenceError where error == .integrityFailed {
            throw error
        } catch {
            throw PersistenceError.integrityFailed
        }
    }

    func integrityCheck() throws {
        do {
            let rows = try textValues("PRAGMA integrity_check")
            guard rows == ["ok"] else { throw PersistenceError.integrityFailed }
        } catch let error as PersistenceError where error == .integrityFailed {
            throw error
        } catch {
            throw PersistenceError.integrityFailed
        }
    }

    func checkpointTruncatingWAL() throws {
        let rows = try query("PRAGMA wal_checkpoint(TRUNCATE)") { statement in
            (
                sqlite3_column_int(statement, 0),
                sqlite3_column_int(statement, 1),
                sqlite3_column_int(statement, 2)
            )
        }
        guard rows.count == 1, rows[0].0 == 0 else {
            throw PersistenceError.sqliteFailure(code: SQLITE_BUSY, message: "WAL checkpoint busy")
        }
    }

    func configureConnection() throws {
        let modes = try textValues("PRAGMA journal_mode=WAL")
        guard modes.first?.lowercased() == "wal" else {
            throw PersistenceError.sqliteFailure(code: SQLITE_ERROR, message: "WAL unavailable")
        }
        try execute("PRAGMA foreign_keys=ON")
        let busyTimeouts = try query("PRAGMA busy_timeout=1000") { statement in
            sqlite3_column_int(statement, 0)
        }
        guard busyTimeouts == [1_000] else {
            throw PersistenceError.sqliteFailure(code: SQLITE_ERROR, message: "busy timeout unavailable")
        }

        var persistWAL: Int32 = 1
        let result = sqlite3_file_control(handle, nil, SQLITE_FCNTL_PERSIST_WAL, &persistWAL)
        guard result == SQLITE_OK else { throw failure(code: result) }
    }

    var hasConnectionMutex: Bool {
        guard let handle else { return false }
        return sqlite3_db_mutex(handle) != nil
    }

    private func withStatement<T>(
        _ sql: String,
        bindings: [SQLiteValue],
        body: (OpaquePointer) throws -> T
    ) throws -> T {
        guard let handle else {
            throw PersistenceError.sqliteFailure(code: SQLITE_MISUSE, message: "database closed")
        }
        var statement: OpaquePointer?
        let prepareResult = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard prepareResult == SQLITE_OK, let statement else {
            throw failure(code: prepareResult)
        }
        defer { sqlite3_finalize(statement) }

        for (offset, value) in bindings.enumerated() {
            try bind(value, to: statement, index: Int32(offset + 1))
        }
        return try body(statement)
    }

    private func bind(_ value: SQLiteValue, to statement: OpaquePointer, index: Int32) throws {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let result: Int32
        switch value {
        case .integer(let value):
            result = sqlite3_bind_int64(statement, index, value)
        case .double(let value):
            result = sqlite3_bind_double(statement, index, value)
        case .text(let value):
            result = sqlite3_bind_text(statement, index, value, -1, transient)
        case .blob(let value):
            result = value.withUnsafeBytes { bytes in
                sqlite3_bind_blob(statement, index, bytes.baseAddress, Int32(bytes.count), transient)
            }
        case .null:
            result = sqlite3_bind_null(statement, index)
        }
        guard result == SQLITE_OK else { throw failure(code: result) }
    }

    private func failure(code: Int32) -> PersistenceError {
        let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "sqlite failure"
        return .sqliteFailure(code: code, message: message)
    }

    private static func preflightQuickCheck(url: URL) throws {
        var handle: OpaquePointer?
        let result = sqlite3_open_v2(
            url.path,
            &handle,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX,
            nil
        )
        guard result == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw PersistenceError.integrityFailed
        }
        defer { sqlite3_close(handle) }
        sqlite3_busy_timeout(handle, 1_000)
        var statement: OpaquePointer?
        let prepare = sqlite3_prepare_v2(handle, "PRAGMA quick_check", -1, &statement, nil)
        guard prepare == SQLITE_OK,
            let statement
        else {
            throw PersistenceError.sqliteFailure(code: prepare, message: String(cString: sqlite3_errmsg(handle)))
        }
        defer { sqlite3_finalize(statement) }
        let first = sqlite3_step(statement)
        guard first == SQLITE_ROW,
            let bytes = sqlite3_column_text(statement, 0)
        else {
            throw PersistenceError.sqliteFailure(code: first, message: String(cString: sqlite3_errmsg(handle)))
        }
        guard String(cString: bytes) == "ok" else {
            throw PersistenceError.integrityFailed
        }
        let second = sqlite3_step(statement)
        guard second == SQLITE_DONE else {
            throw PersistenceError.sqliteFailure(code: second, message: String(cString: sqlite3_errmsg(handle)))
        }
    }

    private static func capturePersistedFiles(for databaseURL: URL) -> [URL: Data?] {
        Dictionary(
            uniqueKeysWithValues: persistedURLs(for: databaseURL).map { url in
                (url, try? Data(contentsOf: url))
            })
    }

    private static func restorePersistedFiles(_ files: [URL: Data?], for databaseURL: URL) throws {
        let fileManager = FileManager.default
        for url in persistedURLs(for: databaseURL) {
            if let data = files[url] ?? nil {
                try data.write(to: url)
            } else if fileManager.fileExists(atPath: url.path) {
                try fileManager.removeItem(at: url)
            }
        }
    }

    private static func persistedURLs(for databaseURL: URL) -> [URL] {
        [
            databaseURL,
            URL(fileURLWithPath: databaseURL.path + "-wal"),
            URL(fileURLWithPath: databaseURL.path + "-shm"),
        ]
    }
}
