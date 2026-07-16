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

    private enum TransactionFailure: Error {
        case expected
    }
}
