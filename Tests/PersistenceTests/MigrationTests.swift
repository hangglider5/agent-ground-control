import CSQLite
import Darwin
import Foundation
import SystemSupport
import XCTest

@testable import Persistence

final class MigrationTests: PersistenceTestCase {
    func testMigrationCreatesVersionOneAndIsIdempotent() throws {
        let paths = try makePaths()
        let first = try GroundControlStore(
            paths: paths,
            clock: TestClock(now: PersistenceFixtures.now)
        )
        let second = try GroundControlStore(
            paths: paths,
            clock: TestClock(now: PersistenceFixtures.now)
        )
        withExtendedLifetime((first, second)) {}

        XCTAssertEqual(
            try SQLiteProbe.int(
                paths.databaseURL,
                "SELECT CAST(value AS INTEGER) FROM metadata WHERE key='schema_version'"
            ),
            1
        )
        XCTAssertEqual(
            try SQLiteProbe.int(
                paths.databaseURL,
                "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN ('metadata','snapshots','plan_metadata','action_receipts')"
            ),
            4
        )
    }

    func testNewerSchemaIsRejectedWithoutDowngradeOrDeletion() throws {
        let paths = try makePaths()
        try SQLiteProbe.execute(
            paths.databaseURL,
            "CREATE TABLE metadata (key TEXT PRIMARY KEY, value TEXT NOT NULL); INSERT INTO metadata(key,value) VALUES('schema_version','2'); CREATE TABLE sentinel(value TEXT); INSERT INTO sentinel(value) VALUES('preserve-me');"
        )
        XCTAssertEqual(chmod(paths.databaseURL.path, 0o600), 0)
        let originalBytes = try Data(contentsOf: paths.databaseURL)

        XCTAssertPersistenceError(
            try GroundControlStore(paths: paths, clock: TestClock(now: PersistenceFixtures.now)),
            .unsupportedSchema(found: 2, supported: 1)
        )
        XCTAssertEqual(
            try SQLiteProbe.texts(paths.databaseURL, "SELECT value FROM sentinel"),
            ["preserve-me"]
        )
        XCTAssertEqual(
            try SQLiteProbe.int(
                paths.databaseURL,
                "SELECT CAST(value AS INTEGER) FROM metadata WHERE key='schema_version'"
            ),
            2
        )
        XCTAssertEqual(try Data(contentsOf: paths.databaseURL), originalBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.databaseURL.path + "-wal"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.databaseURL.path + "-shm"))
    }

    func testConfiguredConnectionUsesWalForeignKeysFullMutexAndBusyTimeout() throws {
        let paths = try makePaths()
        let database = try SQLiteDatabase(url: paths.databaseURL)

        XCTAssertEqual(try database.textValues("PRAGMA journal_mode"), ["wal"])
        XCTAssertEqual(
            try database.query("PRAGMA foreign_keys") { sqlite3_column_int($0, 0) },
            [1]
        )
        XCTAssertEqual(
            try database.query("PRAGMA busy_timeout") { sqlite3_column_int($0, 0) },
            [1_000]
        )
        XCTAssertTrue(database.hasConnectionMutex)
    }

    func testCorruptDatabaseThrowsAndLeavesDatabaseWalAndShmBytesUntouched() throws {
        let paths = try makePaths()
        let urls = [
            paths.databaseURL,
            URL(fileURLWithPath: paths.databaseURL.path + "-wal"),
            URL(fileURLWithPath: paths.databaseURL.path + "-shm"),
        ]
        let originals = [Data("not a sqlite database".utf8), Data("wal-sentinel".utf8), Data("shm-sentinel".utf8)]
        for (url, bytes) in zip(urls, originals) {
            try bytes.write(to: url)
            XCTAssertEqual(chmod(url.path, 0o600), 0)
        }

        XCTAssertPersistenceError(
            try GroundControlStore(paths: paths, clock: TestClock(now: PersistenceFixtures.now)),
            .integrityFailed
        )
        XCTAssertEqual(try urls.map { try Data(contentsOf: $0) }, originals)
    }

    func testPreflightReadFailureNeverMutatesOrDeletesOriginalArtifacts() throws {
        let paths = try makePaths()
        let first = try GroundControlStore(
            paths: paths,
            clock: TestClock(now: PersistenceFixtures.now)
        )
        let urls = first.persistedSQLiteURLs()
        let before = try artifactSnapshots(urls)
        let directoryBefore = try Set(
            FileManager.default.contentsOfDirectory(atPath: paths.databaseURL.deletingLastPathComponent().path)
        )

        XCTAssertPersistenceError(
            try GroundControlStore(
                paths: paths,
                clock: TestClock(now: PersistenceFixtures.now),
                hooks: PersistenceHooks(
                    beforePreflightCopy: { _ in throw TransactionFailure.expected }
                )
            ),
            .integrityFailed
        )

        XCTAssertEqual(try artifactSnapshots(urls), before)
        XCTAssertEqual(
            try Set(
                FileManager.default.contentsOfDirectory(
                    atPath: paths.databaseURL.deletingLastPathComponent().path
                )
            ),
            directoryBefore
        )
        withExtendedLifetime(first) {}
    }

    func testSymlinkedAncestorIsRejectedBeforeOutsideParentMetadataChanges() throws {
        let base = try makePaths()
        let root = base.databaseURL.deletingLastPathComponent()
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        let outsideParent = outside.appendingPathComponent("database-parent", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideParent, withIntermediateDirectories: true)
        XCTAssertEqual(chmod(outside.path, 0o755), 0)
        XCTAssertEqual(chmod(outsideParent.path, 0o755), 0)
        let sentinel = outsideParent.appendingPathComponent("sentinel")
        try Data("outside-sentinel".utf8).write(to: sentinel)
        let link = root.appendingPathComponent("linked-ancestor")
        XCTAssertEqual(symlink(outside.path, link.path), 0)
        let outsideBefore = try DirectoryArtifactSnapshot(url: outside)
        let parentBefore = try DirectoryArtifactSnapshot(url: outsideParent)
        let sentinelBefore = try FileArtifactSnapshot(url: sentinel)
        let requestedParent = link.appendingPathComponent("database-parent", isDirectory: true)
        let paths = try GroundControlPaths(
            databaseURL: requestedParent.appendingPathComponent("ground-control.sqlite3"),
            runtimeDirectoryURL: base.runtimeDirectoryURL,
            socketURL: base.socketURL,
            demoRegistryURL: base.demoRegistryURL
        )

        XCTAssertPersistenceError(
            try GroundControlStore(paths: paths, clock: TestClock(now: PersistenceFixtures.now)),
            .untrustedStorage
        )

        XCTAssertEqual(try DirectoryArtifactSnapshot(url: outside), outsideBefore)
        XCTAssertEqual(try DirectoryArtifactSnapshot(url: outsideParent), parentBefore)
        XCTAssertEqual(try FileArtifactSnapshot(url: sentinel), sentinelBefore)
    }

    func testMissingParentThroughSymlinkedAncestorIsRejectedWithoutOutsideCreation() throws {
        let base = try makePaths()
        let root = base.databaseURL.deletingLastPathComponent()
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        XCTAssertEqual(chmod(outside.path, 0o755), 0)
        let sentinel = outside.appendingPathComponent("sentinel")
        try Data("outside-sentinel".utf8).write(to: sentinel)
        let link = root.appendingPathComponent("linked-ancestor")
        XCTAssertEqual(symlink(outside.path, link.path), 0)
        let outsideBefore = try DirectoryArtifactSnapshot(url: outside)
        let sentinelBefore = try FileArtifactSnapshot(url: sentinel)
        let missingOutside = outside.appendingPathComponent("missing-parent", isDirectory: true)
        let requestedParent = link.appendingPathComponent("missing-parent", isDirectory: true)
        let paths = try GroundControlPaths(
            databaseURL: requestedParent.appendingPathComponent("ground-control.sqlite3"),
            runtimeDirectoryURL: base.runtimeDirectoryURL,
            socketURL: base.socketURL,
            demoRegistryURL: base.demoRegistryURL
        )

        XCTAssertPersistenceError(
            try GroundControlStore(paths: paths, clock: TestClock(now: PersistenceFixtures.now)),
            .untrustedStorage
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: missingOutside.path))
        XCTAssertEqual(try DirectoryArtifactSnapshot(url: outside), outsideBefore)
        XCTAssertEqual(try FileArtifactSnapshot(url: sentinel), sentinelBefore)
    }

    func testSymlinkSwapAfterPreflightCannotTouchOutsideTarget() throws {
        for targetIndex in 0..<3 {
            let paths = try makePaths("swap-\(targetIndex)")
            let first = try GroundControlStore(
                paths: paths,
                clock: TestClock(now: PersistenceFixtures.now)
            )
            let outside = paths.databaseURL.deletingLastPathComponent()
                .appendingPathComponent("outside-\(targetIndex)")
            try Data("outside-target-\(targetIndex)".utf8).write(to: outside)
            XCTAssertEqual(chmod(outside.path, 0o600), 0)
            let outsideBefore = try FileArtifactSnapshot(url: outside)

            XCTAssertPersistenceError(
                try GroundControlStore(
                    paths: paths,
                    clock: TestClock(now: PersistenceFixtures.now),
                    hooks: PersistenceHooks(
                        beforeOpeningOriginal: { files in
                            let target = files.urls[targetIndex]
                            guard unlink(target.path) == 0,
                                symlink(outside.path, target.path) == 0
                            else {
                                throw SwapFailure.expected
                            }
                        }
                    )
                ),
                .untrustedStorage
            )

            XCTAssertEqual(try FileArtifactSnapshot(url: outside), outsideBefore)
            withExtendedLifetime(first) {}
        }
    }

    func testFutureSchemaInLiveWalTripleIsRejectedWithoutAnyOriginalMutation() throws {
        let paths = try makePaths()
        let first = try GroundControlStore(
            paths: paths,
            clock: TestClock(now: PersistenceFixtures.now)
        )
        let writer = try SQLiteDatabase(url: paths.databaseURL)
        try writer.transaction {
            try writer.execute(
                "UPDATE metadata SET value = ? WHERE key = ?",
                bindings: [.text("2"), .text("schema_version")]
            )
        }
        let urls = first.persistedSQLiteURLs()
        for url in urls {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        }
        XCTAssertGreaterThan(try Data(contentsOf: urls[1]).count, 0)
        let before = try artifactSnapshots(urls)
        let directoryBefore = try Set(
            FileManager.default.contentsOfDirectory(atPath: paths.databaseURL.deletingLastPathComponent().path)
        )

        XCTAssertPersistenceError(
            try GroundControlStore(paths: paths, clock: TestClock(now: PersistenceFixtures.now)),
            .unsupportedSchema(found: 2, supported: 1)
        )

        XCTAssertEqual(try artifactSnapshots(urls), before)
        XCTAssertEqual(
            try Set(
                FileManager.default.contentsOfDirectory(
                    atPath: paths.databaseURL.deletingLastPathComponent().path
                )
            ),
            directoryBefore
        )
        withExtendedLifetime((first, writer)) {}
    }

    func testExistingDatabaseSymlinkIsRejectedWithoutMutatingOutsideTarget() throws {
        let paths = try makePaths()
        let outside = paths.databaseURL.deletingLastPathComponent().appendingPathComponent("outside.sqlite3")
        let bytes = Data("outside-target".utf8)
        try bytes.write(to: outside)
        XCTAssertEqual(symlink(outside.path, paths.databaseURL.path), 0)

        XCTAssertPersistenceError(
            try GroundControlStore(paths: paths, clock: TestClock(now: PersistenceFixtures.now)),
            .untrustedStorage
        )

        XCTAssertEqual(try Data(contentsOf: outside), bytes)
        var info = stat()
        XCTAssertEqual(lstat(paths.databaseURL.path, &info), 0)
        XCTAssertEqual(info.st_mode & S_IFMT, S_IFLNK)
    }

    func testDanglingDatabaseSymlinkIsRejectedWithoutCreatingTarget() throws {
        let paths = try makePaths()
        let outside = paths.databaseURL.deletingLastPathComponent().appendingPathComponent("missing.sqlite3")
        XCTAssertEqual(symlink(outside.path, paths.databaseURL.path), 0)

        XCTAssertPersistenceError(
            try GroundControlStore(paths: paths, clock: TestClock(now: PersistenceFixtures.now)),
            .untrustedStorage
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.path))
        var info = stat()
        XCTAssertEqual(lstat(paths.databaseURL.path, &info), 0)
        XCTAssertEqual(info.st_mode & S_IFMT, S_IFLNK)
    }

    func testDatabaseParentArtifactsAndPrivateDirectoriesUsePrivateModes() throws {
        let paths = try makePaths()
        let store = try GroundControlStore(
            paths: paths,
            clock: TestClock(now: PersistenceFixtures.now)
        )

        XCTAssertEqual(try posixMode(paths.databaseURL.deletingLastPathComponent()), 0o700)
        for url in store.persistedSQLiteURLs() {
            XCTAssertEqual(try posixMode(url), 0o600)
        }
        withExtendedLifetime(store) {}
    }

    func testTransactionRollsBackEveryWriteWhenBodyThrows() throws {
        let paths = try makePaths()
        let database = try SQLiteDatabase(url: paths.databaseURL)
        try Migrations.apply(to: database)

        XCTAssertThrowsError(
            try database.transaction {
                try database.execute(
                    "INSERT INTO snapshots(id, observed_at, payload) VALUES(?, ?, ?)",
                    bindings: [.text("rolled-back"), .double(1), .blob(Data("payload".utf8))]
                )
                throw TransactionFailure.expected
            }
        )
        XCTAssertEqual(
            try SQLiteProbe.int(paths.databaseURL, "SELECT COUNT(*) FROM snapshots"),
            0
        )
    }

    func testConstraintFailureRemainsSQLiteErrorAndConnectionStaysUsable() throws {
        let paths = try makePaths()
        let database = try SQLiteDatabase(url: paths.databaseURL)
        try Migrations.apply(to: database)
        let insert = "INSERT INTO snapshots(id, observed_at, payload) VALUES(?, ?, ?)"
        try database.execute(
            insert,
            bindings: [.text("duplicate"), .double(1), .blob(Data("first".utf8))]
        )

        XCTAssertThrowsError(
            try database.execute(
                insert,
                bindings: [.text("duplicate"), .double(2), .blob(Data("second".utf8))]
            )
        ) { error in
            guard case .sqliteFailure(let code, _) = error as? PersistenceError else {
                return XCTFail("Expected sqliteFailure, got \(error)")
            }
            XCTAssertEqual(code & 0xFF, SQLITE_CONSTRAINT)
        }

        try database.execute(
            insert,
            bindings: [.text("after-constraint"), .double(3), .blob(Data("third".utf8))]
        )
        XCTAssertEqual(
            try database.query("SELECT COUNT(*) FROM snapshots") { sqlite3_column_int($0, 0) },
            [2]
        )
    }

    private enum TransactionFailure: Error {
        case expected
    }

    private enum SwapFailure: Error {
        case expected
    }
}
