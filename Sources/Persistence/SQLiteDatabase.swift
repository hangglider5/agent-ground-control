import CSQLite
import Foundation

public enum PersistenceError: Error, Equatable, Sendable {
    case integrityFailed
    case unsupportedSchema(found: Int, supported: Int)
    case untrustedStorage
    case privacyViolation
    case immutableConflict
    case resetFailed
    case cleanupFailed
    case recoveryRequired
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

    init(
        url: URL,
        createIfMissing: Bool = true,
        configureForUse: Bool = true,
        runQuickCheck: Bool = true
    ) throws {
        var opened: OpaquePointer?
        var flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW
        if createIfMissing { flags |= SQLITE_OPEN_CREATE }
        let result = sqlite3_open_v2(url.path, &opened, flags, nil)
        guard result == SQLITE_OK, let opened else {
            let message = "sqlite open failed"
            if let opened { sqlite3_close(opened) }
            throw PersistenceError.sqliteFailure(code: result, message: message)
        }
        handle = opened

        do {
            if runQuickCheck { try quickCheck() }
            if configureForUse {
                try configureConnection()
            }
        } catch {
            do {
                try closeChecked()
            } catch {
                throw PersistenceError.recoveryRequired
            }
            throw error
        }
    }

    deinit {
        if let handle { sqlite3_close_v2(handle) }
    }

    func closeChecked() throws {
        guard let handle else { return }
        let result = sqlite3_close_v2(handle)
        guard result == SQLITE_OK else { throw failure(code: result) }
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
            guard sqlite3_column_type(statement, 0) == SQLITE_TEXT,
                let bytes = sqlite3_column_text(statement, 0)
            else {
                throw PersistenceError.invalidStoredData
            }
            return String(cString: bytes)
        }
    }

    func blobValues(_ sql: String, bindings: [SQLiteValue] = []) throws -> [Data] {
        try query(sql, bindings: bindings) { statement in
            guard sqlite3_column_type(statement, 0) == SQLITE_BLOB else {
                throw PersistenceError.invalidStoredData
            }
            let count = Int(sqlite3_column_bytes(statement, 0))
            guard count == 0 || sqlite3_column_blob(statement, 0) != nil else {
                throw PersistenceError.invalidStoredData
            }
            guard count > 0 else { return Data() }
            return Data(bytes: sqlite3_column_blob(statement, 0), count: count)
        }
    }

    func timestampedBlob(
        _ sql: String,
        bindings: [SQLiteValue] = []
    ) throws -> (timestamp: Double, payload: Data)? {
        let rows = try query(sql, bindings: bindings) { statement in
            guard sqlite3_column_type(statement, 0) == SQLITE_FLOAT,
                sqlite3_column_type(statement, 1) == SQLITE_BLOB
            else {
                throw PersistenceError.invalidStoredData
            }
            let count = Int(sqlite3_column_bytes(statement, 1))
            guard count == 0 || sqlite3_column_blob(statement, 1) != nil else {
                throw PersistenceError.invalidStoredData
            }
            let payload =
                count > 0
                ? Data(bytes: sqlite3_column_blob(statement, 1), count: count)
                : Data()
            return (sqlite3_column_double(statement, 0), payload)
        }
        guard rows.count <= 1 else { throw PersistenceError.invalidStoredData }
        return rows.first
    }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let value = try body()
            try execute("COMMIT")
            return value
        } catch {
            do {
                try execute("ROLLBACK")
            } catch {
                throw PersistenceError.recoveryRequired
            }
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
        let noCheckpointResult = agc_sqlite3_no_ckpt_on_close(handle, 1)
        guard noCheckpointResult == SQLITE_OK else { throw failure(code: noCheckpointResult) }

        // Keep the full WAL triple present while the store is live so every member can be
        // permission-checked, audited, and moved as one reset unit.
        try execute("PRAGMA user_version=1")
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
        for (offset, value) in bindings.enumerated() {
            do {
                try bind(value, to: statement, index: Int32(offset + 1))
            } catch {
                let finalizeResult = sqlite3_finalize(statement)
                guard finalizeResult == SQLITE_OK else {
                    throw PersistenceError.recoveryRequired
                }
                throw error
            }
        }
        let result: Result<T, Error>
        do {
            result = .success(try body(statement))
        } catch {
            result = .failure(error)
        }
        let finalizeResult = sqlite3_finalize(statement)
        switch result {
        case .success(let value):
            guard finalizeResult == SQLITE_OK else { throw failure(code: finalizeResult) }
            return value
        case .failure(let error):
            if finalizeResult == SQLITE_OK { throw error }
            if case .sqliteFailure(let code, _) = error as? PersistenceError,
                code == finalizeResult
            {
                throw error
            }
            throw PersistenceError.recoveryRequired
        }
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
        _ = handle
        return .sqliteFailure(code: code, message: "sqlite operation failed")
    }
}
