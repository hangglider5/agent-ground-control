import Foundation

enum Migrations {
    static let currentVersion = 1

    static func apply(to database: SQLiteDatabase) throws {
        try database.transaction {
            try database.execute(
                "CREATE TABLE IF NOT EXISTS metadata (key TEXT PRIMARY KEY, value TEXT NOT NULL)"
            )

            let storedVersions = try database.textValues(
                "SELECT value FROM metadata WHERE key = ?",
                bindings: [.text("schema_version")]
            )
            guard storedVersions.count <= 1 else {
                throw PersistenceError.invalidSchemaVersion
            }
            let storedVersion: Int
            if let value = storedVersions.first {
                guard let version = Int(value) else {
                    throw PersistenceError.invalidSchemaVersion
                }
                storedVersion = version
            } else {
                storedVersion = 0
            }

            guard storedVersion <= currentVersion else {
                throw PersistenceError.unsupportedSchema(
                    found: storedVersion,
                    supported: currentVersion
                )
            }
            guard storedVersion < currentVersion else { return }

            try database.execute(
                """
                CREATE TABLE snapshots (
                  id TEXT PRIMARY KEY,
                  observed_at REAL NOT NULL,
                  payload BLOB NOT NULL
                )
                """
            )
            try database.execute("CREATE INDEX snapshots_observed_at ON snapshots(observed_at)")
            try database.execute(
                """
                CREATE TABLE plan_metadata (
                  id TEXT PRIMARY KEY,
                  snapshot_id TEXT NOT NULL,
                  finding_id TEXT NOT NULL,
                  created_at REAL NOT NULL,
                  expires_at REAL NOT NULL,
                  payload BLOB NOT NULL
                )
                """
            )
            try database.execute(
                """
                CREATE TABLE action_receipts (
                  id TEXT PRIMARY KEY,
                  created_at REAL NOT NULL,
                  payload BLOB NOT NULL
                )
                """
            )
            try database.execute(
                "CREATE INDEX receipts_created_at ON action_receipts(created_at)"
            )
            try database.execute(
                "INSERT INTO metadata(key, value) VALUES(?, ?)",
                bindings: [.text("schema_version"), .text(String(currentVersion))]
            )
        }
    }
}
