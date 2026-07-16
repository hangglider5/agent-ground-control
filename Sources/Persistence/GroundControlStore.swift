import Foundation
import GroundControlModel
import SystemSupport

public protocol GroundControlStoring: Actor {
    func saveSnapshot(_ snapshot: RuntimeSnapshot) async throws
    func latestSnapshot() async throws -> RuntimeSnapshot?
    func savePlanMetadata(_ envelope: PlanEnvelope) async throws
    func saveReceipt(_ receipt: ActionReceipt) async throws
    func listReceipts(limit: Int) async throws -> [ActionReceipt]
    func applyRetention() async throws
    func resetLocalData() async throws
}

public actor GroundControlStore: GroundControlStoring {
    private struct PersistedPlanMetadata: Codable, Sendable {
        let id: ActionPlanID
        let snapshotID: SnapshotID
        let findingID: FindingID
        let createdAt: Date
        let expiresAt: Date

        init(plan: ActionPlan) {
            id = plan.id
            snapshotID = plan.snapshotID
            findingID = plan.findingID
            createdAt = plan.createdAt
            expiresAt = plan.expiresAt
        }
    }

    private let clock: any Clock
    private let resetMoveHook: @Sendable (Int, URL) throws -> Void
    private let resetValidationHook: @Sendable () throws -> Void
    private nonisolated let databaseURL: URL
    private var database: SQLiteDatabase

    public init() throws {
        try self.init(paths: GroundControlPaths.live(), clock: SystemClock())
    }

    init(
        paths: GroundControlPaths,
        clock: any Clock,
        resetMoveHook: @escaping @Sendable (Int, URL) throws -> Void = { _, _ in },
        resetValidationHook: @escaping @Sendable () throws -> Void = {}
    ) throws {
        let databaseURL = paths.databaseURL
        try FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let database = try Self.openMigratedDatabase(at: databaseURL)
        self.clock = clock
        self.resetMoveHook = resetMoveHook
        self.resetValidationHook = resetValidationHook
        self.databaseURL = databaseURL
        self.database = database
    }

    public func saveSnapshot(_ snapshot: RuntimeSnapshot) async throws {
        let payload = try JSONEncoder.groundControl.encode(snapshot)
        try database.transaction {
            try database.execute(
                """
                INSERT INTO snapshots(id, observed_at, payload) VALUES(?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET observed_at=excluded.observed_at, payload=excluded.payload
                """,
                bindings: [
                    .text(snapshot.id.rawValue),
                    .double(snapshot.observedAt.timeIntervalSince1970),
                    .blob(payload),
                ]
            )
        }
    }

    public func latestSnapshot() async throws -> RuntimeSnapshot? {
        try database.transaction {
            let payloads = try database.blobValues(
                "SELECT payload FROM snapshots ORDER BY observed_at DESC, id DESC LIMIT 1"
            )
            guard let payload = payloads.first else { return nil }
            do {
                return try JSONDecoder.groundControl.decode(RuntimeSnapshot.self, from: payload)
            } catch {
                throw PersistenceError.invalidStoredData
            }
        }
    }

    public func savePlanMetadata(_ envelope: PlanEnvelope) async throws {
        let metadata = PersistedPlanMetadata(plan: envelope.plan)
        let payload = try JSONEncoder.groundControl.encode(metadata)
        try database.transaction {
            try database.execute(
                """
                INSERT INTO plan_metadata(id, snapshot_id, finding_id, created_at, expires_at, payload)
                VALUES(?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                  snapshot_id=excluded.snapshot_id,
                  finding_id=excluded.finding_id,
                  created_at=excluded.created_at,
                  expires_at=excluded.expires_at,
                  payload=excluded.payload
                """,
                bindings: [
                    .text(metadata.id.rawValue),
                    .text(metadata.snapshotID.rawValue),
                    .text(metadata.findingID.rawValue),
                    .double(metadata.createdAt.timeIntervalSince1970),
                    .double(metadata.expiresAt.timeIntervalSince1970),
                    .blob(payload),
                ]
            )
        }
    }

    public func saveReceipt(_ receipt: ActionReceipt) async throws {
        let payload = try JSONEncoder.groundControl.encode(receipt)
        try database.transaction {
            try database.execute(
                """
                INSERT INTO action_receipts(id, created_at, payload) VALUES(?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET created_at=excluded.created_at, payload=excluded.payload
                """,
                bindings: [
                    .text(receipt.id.rawValue),
                    .double(receipt.createdAt.timeIntervalSince1970),
                    .blob(payload),
                ]
            )
        }
    }

    public func listReceipts(limit: Int) async throws -> [ActionReceipt] {
        guard limit >= 0 else { throw PersistenceError.invalidLimit }
        return try database.transaction {
            let payloads = try database.blobValues(
                "SELECT payload FROM action_receipts ORDER BY created_at DESC, id DESC LIMIT ?",
                bindings: [.integer(Int64(limit))]
            )
            return try payloads.map { payload in
                do {
                    return try JSONDecoder.groundControl.decode(ActionReceipt.self, from: payload)
                } catch {
                    throw PersistenceError.invalidStoredData
                }
            }
        }
    }

    public func applyRetention() async throws {
        let snapshotCutoff = clock.now.addingTimeInterval(-7 * 86_400).timeIntervalSince1970
        let actionCutoff = clock.now.addingTimeInterval(-30 * 86_400).timeIntervalSince1970
        try database.transaction {
            try database.execute(
                "DELETE FROM snapshots WHERE observed_at < ?",
                bindings: [.double(snapshotCutoff)]
            )
            try database.execute(
                "DELETE FROM plan_metadata WHERE created_at < ?",
                bindings: [.double(actionCutoff)]
            )
            try database.execute(
                "DELETE FROM action_receipts WHERE created_at < ?",
                bindings: [.double(actionCutoff)]
            )
        }
    }

    public func resetLocalData() async throws {
        let fileManager = FileManager.default
        let parent = databaseURL.deletingLastPathComponent()
        let quarantine = parent.appendingPathComponent(
            ".reset-quarantine-\(UUID().uuidString)",
            isDirectory: true
        )
        let persisted = persistedSQLiteURLs()

        try fileManager.createDirectory(at: quarantine, withIntermediateDirectories: false)
        database.close()
        var quarantined: [(original: URL, quarantined: URL)] = []
        var originalsFullyQuarantined = false

        do {
            let existing = persisted.filter { fileManager.fileExists(atPath: $0.path) }
            for (index, original) in existing.enumerated() {
                try resetMoveHook(index, original)
                let destination = quarantine.appendingPathComponent(original.lastPathComponent)
                try fileManager.moveItem(at: original, to: destination)
                quarantined.append((original, destination))
            }
            originalsFullyQuarantined = true

            let replacement = try Self.openMigratedDatabase(at: databaseURL)
            do {
                try replacement.integrityCheck()
                try resetValidationHook()
                try fileManager.removeItem(at: quarantine)
                database = replacement
            } catch {
                replacement.close()
                throw error
            }
        } catch {
            let resetError = error
            if originalsFullyQuarantined {
                for url in persisted where fileManager.fileExists(atPath: url.path) {
                    try fileManager.removeItem(at: url)
                }
            }
            for pair in quarantined.reversed()
            where fileManager.fileExists(atPath: pair.quarantined.path) {
                try fileManager.moveItem(at: pair.quarantined, to: pair.original)
            }
            try? fileManager.removeItem(at: quarantine)

            database = try Self.openMigratedDatabase(at: databaseURL)
            throw resetError
        }
    }

    nonisolated func persistedSQLiteURLs() -> [URL] {
        [
            databaseURL,
            URL(fileURLWithPath: databaseURL.path + "-wal"),
            URL(fileURLWithPath: databaseURL.path + "-shm"),
        ]
    }

    func checkpointForTesting() throws {
        try database.checkpointTruncatingWAL()
    }

    private static func openMigratedDatabase(at url: URL) throws -> SQLiteDatabase {
        let database = try SQLiteDatabase(url: url, configureForUse: false)
        do {
            try Migrations.apply(to: database)
            try database.configureConnection()
            return database
        } catch {
            database.close()
            throw error
        }
    }
}
