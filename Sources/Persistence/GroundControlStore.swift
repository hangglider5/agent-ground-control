import Foundation
import GroundControlModel
import SystemSupport

public protocol GroundControlStoring: Actor {
    func saveSnapshot(_ snapshot: RuntimeSnapshot) async throws
    func saveSnapshotApplyingRetention(_ snapshot: RuntimeSnapshot) async throws -> Date
    func latestSnapshot() async throws -> RuntimeSnapshot?
    func savePlanMetadata(_ envelope: PlanEnvelope) async throws
    func saveReceipt(_ receipt: ActionReceipt) async throws
    func listReceipts(limit: Int) async throws -> [ActionReceipt]
    func applyRetention() async throws -> Date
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
    private let hooks: PersistenceHooks
    private let storage: SecureSQLiteStorage
    private nonisolated let databaseURL: URL
    private var database: SQLiteDatabase?
    private var recoveryRequired = false

    public init() throws {
        try self.init(paths: GroundControlPaths.live(), clock: SystemClock())
    }

    public init(paths: GroundControlPaths) throws {
        try self.init(paths: paths, clock: SystemClock())
    }

    public static func recoverLocalData(paths: GroundControlPaths) throws {
        try recoverLocalData(paths: paths, hooks: PersistenceHooks())
    }

    static func recoverLocalData(
        paths: GroundControlPaths,
        hooks: PersistenceHooks
    ) throws {
        let storage = try SecureSQLiteStorage(
            databaseURL: paths.databaseURL,
            hooks: hooks
        )
        let identities = try SecureSQLiteStorage.captureFileIdentities(storage.files)
        let existing = zip(storage.files.urls, identities).compactMap { url, identity in
            identity == nil ? nil : url
        }
        let quarantine = try SecureSQLiteStorage.createPrivateDirectory(
            parent: storage.files.parentURL,
            prefix: ".reset-quarantine"
        )
        var moved: [(source: URL, destination: URL)] = []
        do {
            for source in existing {
                let destination = quarantine.appendingPathComponent(source.lastPathComponent)
                try SecureSQLiteStorage.moveRegularFile(from: source, to: destination)
                moved.append((source, destination))
            }
            try hooks.reset(.beforeInstallReplacement(0))
            _ = try GroundControlStore(paths: paths)
        } catch {
            do {
                try removeFileSet(storage.files)
                for pair in moved.reversed() {
                    try SecureSQLiteStorage.moveRegularFile(
                        from: pair.destination,
                        to: pair.source
                    )
                }
                try SecureSQLiteStorage.removePrivateDirectory(
                    quarantine,
                    databaseName: storage.files.databaseURL.lastPathComponent
                )
            } catch {
                throw PersistenceError.recoveryRequired
            }
            throw PersistenceError.resetFailed
        }
        do {
            try hooks.reset(.beforeQuarantineCleanup)
            try storage.scavengePrivateCopies(currentQuarantineLast: quarantine)
        } catch {
            throw PersistenceError.cleanupFailed
        }
    }

    init(
        paths: GroundControlPaths,
        clock: any Clock,
        hooks: PersistenceHooks = PersistenceHooks()
    ) throws {
        let storage = try SecureSQLiteStorage(databaseURL: paths.databaseURL, hooks: hooks)
        let preparation = try storage.prepareForStartup()
        try hooks.beforeOpeningOriginal(storage.files)
        let database: SQLiteDatabase
        do {
            database = try Self.openMigratedDatabase(
                at: storage.files.databaseURL,
                runQuickCheck: preparation.disposition == .created,
                expectedIdentities: preparation.identities
            )
        } catch {
            do {
                try SecureSQLiteStorage.validateExpectedIdentities(
                    preparation.identities,
                    files: storage.files
                )
            } catch {
                throw PersistenceError.untrustedStorage
            }
            throw error
        }
        try Self.validateFileSet(storage.files)

        self.clock = clock
        self.hooks = hooks
        self.storage = storage
        databaseURL = storage.files.databaseURL
        self.database = database
    }

    public func saveSnapshot(_ snapshot: RuntimeSnapshot) async throws {
        try PersistencePrivacyValidator.validate(snapshot)
        let payload = try JSONEncoder.groundControl.encode(snapshot)
        let database = try requireDatabase()
        try database.transaction {
            try Self.writeSnapshot(snapshot, payload: payload, to: database)
        }
    }

    public func saveSnapshotApplyingRetention(_ snapshot: RuntimeSnapshot) async throws -> Date {
        try PersistencePrivacyValidator.validate(snapshot)
        let payload = try JSONEncoder.groundControl.encode(snapshot)
        let now = clock.now
        let database = try requireDatabase()
        try database.transaction {
            try Self.writeSnapshot(snapshot, payload: payload, to: database)
            try Self.applyRetention(now: now, to: database)
            try hooks.beforeSnapshotCommit()
        }
        return now
    }

    public func latestSnapshot() async throws -> RuntimeSnapshot? {
        let database = try requireDatabase()
        return try database.transaction {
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
        try PersistencePrivacyValidator.validate(envelope.plan)
        let metadata = PersistedPlanMetadata(plan: envelope.plan)
        let payload = try JSONEncoder.groundControl.encode(metadata)
        let database = try requireDatabase()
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
        try PersistencePrivacyValidator.validate(receipt)
        let payload = try JSONEncoder.groundControl.encode(receipt)
        let timestamp = receipt.createdAt.timeIntervalSince1970
        let database = try requireDatabase()
        try database.transaction {
            let existing = try database.timestampedBlob(
                "SELECT created_at, payload FROM action_receipts WHERE id = ?",
                bindings: [.text(receipt.id.rawValue)]
            )
            if let existing {
                guard existing.timestamp == timestamp, existing.payload == payload else {
                    throw PersistenceError.immutableConflict
                }
                return
            }
            try database.execute(
                "INSERT INTO action_receipts(id, created_at, payload) VALUES(?, ?, ?)",
                bindings: [
                    .text(receipt.id.rawValue),
                    .double(timestamp),
                    .blob(payload),
                ]
            )
        }
    }

    public func listReceipts(limit: Int) async throws -> [ActionReceipt] {
        guard limit >= 0 else { throw PersistenceError.invalidLimit }
        let database = try requireDatabase()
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

    public func applyRetention() async throws -> Date {
        let now = clock.now
        let database = try requireDatabase()
        try database.transaction {
            try Self.applyRetention(now: now, to: database)
        }
        return now
    }

    private static func writeSnapshot(
        _ snapshot: RuntimeSnapshot,
        payload: Data,
        to database: SQLiteDatabase
    ) throws {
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

    private static func applyRetention(now: Date, to database: SQLiteDatabase) throws {
        let snapshotCutoff = now.addingTimeInterval(-7 * 86_400).timeIntervalSince1970
        let actionCutoff = now.addingTimeInterval(-30 * 86_400).timeIntervalSince1970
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

    public func resetLocalData() async throws {
        let originalDatabase = try requireDatabase()
        let parent = storage.files.parentURL
        let replacementFiles = SQLiteFileSet(
            databaseURL: parent.appendingPathComponent(
                ".ground-control-replacement-\(UUID().uuidString).sqlite3"
            )
        )

        do {
            try SecureSQLiteStorage.createExclusiveRegularFile(replacementFiles.databaseURL)
            let replacementIdentities = try SecureSQLiteStorage.captureFileIdentities(
                replacementFiles
            )
            let replacement = try Self.openMigratedDatabase(
                at: replacementFiles.databaseURL,
                runQuickCheck: true,
                expectedIdentities: replacementIdentities
            )
            try hooks.reset(.beforeReplacementIntegrityCheck)
            try replacement.integrityCheck()
            try replacement.checkpointTruncatingWAL()
            try replacement.closeChecked()
            try Self.validateFileSet(replacementFiles)
            try hooks.reset(.replacementValidated)
        } catch {
            do {
                try Self.removeFileSet(replacementFiles)
            } catch {
                throw PersistenceError.cleanupFailed
            }
            throw PersistenceError.resetFailed
        }

        let quarantine: URL
        do {
            quarantine = try SecureSQLiteStorage.createPrivateDirectory(
                parent: parent,
                prefix: ".reset-quarantine"
            )
        } catch {
            do {
                try Self.removeFileSet(replacementFiles)
            } catch {
                throw PersistenceError.cleanupFailed
            }
            throw PersistenceError.resetFailed
        }

        do {
            try originalDatabase.closeChecked()
            database = nil
        } catch {
            do {
                try Self.removeFileSet(replacementFiles)
                try SecureSQLiteStorage.removePrivateDirectory(
                    quarantine,
                    databaseName: storage.files.databaseURL.lastPathComponent
                )
            } catch {
                throw PersistenceError.cleanupFailed
            }
            throw PersistenceError.recoveryRequired
        }

        var quarantined: [(source: URL, destination: URL)] = []
        var installed: [(source: URL, destination: URL)] = []
        do {
            let originalExisting = try storage.files.urls.filter {
                try SecureSQLiteStorage.pathExists($0)
            }
            for (index, source) in originalExisting.enumerated() {
                try hooks.reset(.beforeQuarantineMove(index))
                let destination = quarantine.appendingPathComponent(source.lastPathComponent)
                try SecureSQLiteStorage.moveRegularFile(from: source, to: destination)
                quarantined.append((source, destination))
            }

            for (index, source) in replacementFiles.urls.enumerated() {
                try hooks.reset(.beforeInstallReplacement(index))
                let destination = storage.files.urls[index]
                try SecureSQLiteStorage.moveRegularFile(from: source, to: destination)
                installed.append((source, destination))
            }

            try hooks.reset(.beforeOpeningInstalled)
            let installedIdentities = try SecureSQLiteStorage.captureFileIdentities(
                storage.files
            )
            let installedDatabase = try Self.openMigratedDatabase(
                at: storage.files.databaseURL,
                runQuickCheck: true,
                expectedIdentities: installedIdentities
            )
            try Self.validateFileSet(storage.files)
            database = installedDatabase
            recoveryRequired = false
        } catch {
            try rollbackReset(
                quarantined: quarantined,
                installed: installed,
                replacementFiles: replacementFiles,
                quarantine: quarantine
            )
            throw PersistenceError.resetFailed
        }

        do {
            try hooks.reset(.beforeQuarantineCleanup)
            try storage.scavengePrivateCopies()
        } catch {
            throw PersistenceError.cleanupFailed
        }
    }

    nonisolated func persistedSQLiteURLs() -> [URL] {
        SQLiteFileSet(databaseURL: databaseURL).urls
    }

    func checkpointForTesting() throws {
        try requireDatabase().checkpointTruncatingWAL()
    }

    private func requireDatabase() throws -> SQLiteDatabase {
        if let database { return database }
        guard !recoveryRequired else { throw PersistenceError.recoveryRequired }
        do {
            let identities = try SecureSQLiteStorage.captureFileIdentities(storage.files)
            let reopened = try Self.openMigratedDatabase(
                at: storage.files.databaseURL,
                runQuickCheck: true,
                expectedIdentities: identities
            )
            try Self.validateFileSet(storage.files)
            database = reopened
            return reopened
        } catch {
            recoveryRequired = true
            throw PersistenceError.recoveryRequired
        }
    }

    private func rollbackReset(
        quarantined: [(source: URL, destination: URL)],
        installed: [(source: URL, destination: URL)],
        replacementFiles: SQLiteFileSet,
        quarantine: URL
    ) throws {
        var restoreFailed = false
        var restoreIndex = 0

        for pair in installed.reversed() {
            do {
                try hooks.reset(.beforeRestore(restoreIndex))
            } catch {
                restoreFailed = true
            }
            do {
                try SecureSQLiteStorage.moveRegularFile(
                    from: pair.destination,
                    to: pair.source
                )
            } catch {
                restoreFailed = true
            }
            restoreIndex += 1
        }
        for pair in quarantined.reversed() {
            do {
                try hooks.reset(.beforeRestore(restoreIndex))
            } catch {
                restoreFailed = true
            }
            do {
                try SecureSQLiteStorage.moveRegularFile(
                    from: pair.destination,
                    to: pair.source
                )
            } catch {
                restoreFailed = true
            }
            restoreIndex += 1
        }

        guard !restoreFailed else {
            database = nil
            recoveryRequired = true
            throw PersistenceError.recoveryRequired
        }

        do {
            try Self.removeFileSet(replacementFiles)
            try SecureSQLiteStorage.removePrivateDirectory(
                quarantine,
                databaseName: storage.files.databaseURL.lastPathComponent
            )
            database = nil
            recoveryRequired = false
        } catch {
            database = nil
            recoveryRequired = true
            throw PersistenceError.recoveryRequired
        }
    }

    private static func openMigratedDatabase(
        at url: URL,
        runQuickCheck: Bool,
        expectedIdentities: [SecureSQLiteStorage.FileNodeIdentity?]
    ) throws -> SQLiteDatabase {
        let database = try SQLiteDatabase(
            url: url,
            createIfMissing: false,
            configureForUse: false,
            runQuickCheck: runQuickCheck
        )
        do {
            try SecureSQLiteStorage.validateExpectedIdentities(
                expectedIdentities,
                files: SQLiteFileSet(databaseURL: url)
            )
            try Migrations.apply(to: database)
            try database.configureConnection()
            for fileURL in SQLiteFileSet(databaseURL: url).urls {
                try SecureSQLiteStorage.enforcePrivateRegularFileMode(fileURL)
            }
            return database
        } catch {
            do {
                try database.closeChecked()
            } catch {
                throw PersistenceError.recoveryRequired
            }
            throw error
        }
    }

    private static func validateFileSet(_ files: SQLiteFileSet) throws {
        for url in files.urls {
            try SecureSQLiteStorage.validateRegularFile(url)
        }
    }

    private static func removeFileSet(_ files: SQLiteFileSet) throws {
        var failed = false
        for url in files.urls {
            do {
                if try SecureSQLiteStorage.pathExists(url) {
                    try SecureSQLiteStorage.removeRegularFile(url)
                }
            } catch {
                failed = true
            }
        }
        if failed { throw PersistenceError.cleanupFailed }
    }
}
