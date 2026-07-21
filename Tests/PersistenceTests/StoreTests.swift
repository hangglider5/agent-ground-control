import Foundation
import GroundControlModel
import SystemSupport
import XCTest

@testable import Persistence

final class StoreTests: PersistenceTestCase {
    func testExplicitRecoveryResetReplacesUnopenableDatabaseAndRequiresNoPriorStore() async throws {
        let paths = try makePaths()
        try Data("not a sqlite database".utf8).write(to: paths.databaseURL)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: paths.databaseURL.path
        )
        XCTAssertThrowsError(try GroundControlStore(paths: paths))

        try GroundControlStore.recoverLocalData(paths: paths)
        let recovered = try GroundControlStore(paths: paths)
        let latest = try await recovered.latestSnapshot()

        XCTAssertNil(latest)
    }

    func testRecoveryResetFailureRestoresExactUncheckpointedDatabaseWALAndSHM() async throws {
        let paths = try makePaths()
        var store: GroundControlStore? = try GroundControlStore(
            paths: paths,
            clock: TestClock(now: PersistenceFixtures.now)
        )
        try await store?.saveSnapshot(PersistenceFixtures.snapshot())
        let urls = try XCTUnwrap(store).persistedSQLiteURLs()
        XCTAssertGreaterThan(try Data(contentsOf: urls[1]).count, 0)
        let before = try artifactSnapshots(urls)
        store = nil

        XCTAssertThrowsError(
            try GroundControlStore.recoverLocalData(
                paths: paths,
                hooks: PersistenceHooks(
                    reset: { phase in
                        if phase == .beforeInstallReplacement(0) { throw ResetFailure.expected }
                    }
                )
            )
        ) { error in
            XCTAssertEqual(error as? PersistenceError, .resetFailed)
        }

        XCTAssertEqual(try artifactSnapshots(urls), before)
        let reopened = try GroundControlStore(paths: paths)
        let latest = try await reopened.latestSnapshot()
        XCTAssertEqual(latest, PersistenceFixtures.snapshot())
    }

    func testRecoveryResetRejectsSymlinkedDatabaseWithoutTouchingTarget() throws {
        let paths = try makePaths()
        let target = paths.databaseURL.deletingLastPathComponent()
            .appendingPathComponent("outside-target")
        try Data("outside".utf8).write(to: target)
        let before = try FileArtifactSnapshot(url: target)
        XCTAssertEqual(symlink(target.path, paths.databaseURL.path), 0)

        XCTAssertThrowsError(try GroundControlStore.recoverLocalData(paths: paths)) { error in
            XCTAssertEqual(error as? PersistenceError, .untrustedStorage)
        }

        XCTAssertEqual(try FileArtifactSnapshot(url: target), before)
        var info = stat()
        XCTAssertEqual(lstat(paths.databaseURL.path, &info), 0)
        XCTAssertEqual(info.st_mode & S_IFMT, S_IFLNK)
    }

    func testRecoveryCleanupRejectsLaterInvalidStaleCopyWithoutLosingNewOrQuarantinedOldStore()
        async throws
    {
        let paths = try makePaths()
        try Data("not a sqlite database".utf8).write(to: paths.databaseURL)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: paths.databaseURL.path
        )
        let oldArtifact = try FileArtifactSnapshot(url: paths.databaseURL)
        let root = paths.databaseURL.deletingLastPathComponent()
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        XCTAssertEqual(chmod(outside.path, 0o755), 0)
        let sentinel = outside.appendingPathComponent("sentinel")
        try Data("outside-stale-target".utf8).write(to: sentinel)
        let outsideBefore = try DirectoryArtifactSnapshot(url: outside)
        let sentinelBefore = try FileArtifactSnapshot(url: sentinel)
        let staleLink = root.appendingPathComponent(
            ".sqlite-preflight-\(UUID().uuidString)",
            isDirectory: true
        )
        XCTAssertEqual(symlink(outside.path, staleLink.path), 0)

        XCTAssertThrowsError(try GroundControlStore.recoverLocalData(paths: paths)) { error in
            XCTAssertEqual(error as? PersistenceError, .cleanupFailed)
        }

        let recovered = try GroundControlStore(paths: paths)
        let latest = try await recovered.latestSnapshot()
        XCTAssertNil(latest)
        let quarantine = try XCTUnwrap(
            try FileManager.default.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: nil
            ).first { $0.lastPathComponent.hasPrefix(".reset-quarantine-") }
        )
        XCTAssertEqual(
            try FileArtifactSnapshot(
                url: quarantine.appendingPathComponent(paths.databaseURL.lastPathComponent)
            ),
            oldArtifact
        )
        XCTAssertEqual(try DirectoryArtifactSnapshot(url: outside), outsideBefore)
        XCTAssertEqual(try FileArtifactSnapshot(url: sentinel), sentinelBefore)
        var info = stat()
        XCTAssertEqual(lstat(staleLink.path, &info), 0)
        XCTAssertEqual(info.st_mode & S_IFMT, S_IFLNK)
    }

    func testLatestSnapshotRoundTripsCanonicalJSON() async throws {
        let paths = try makePaths()
        let store = try GroundControlStore(paths: paths, clock: TestClock(now: PersistenceFixtures.now))
        let snapshot = PersistenceFixtures.snapshot()

        try await store.saveSnapshot(snapshot)

        let latest = try await store.latestSnapshot()
        XCTAssertEqual(latest, snapshot)
        XCTAssertEqual(
            try SQLiteProbe.blob(paths.databaseURL, "SELECT payload FROM snapshots LIMIT 1"),
            try JSONEncoder.groundControl.encode(snapshot)
        )
    }

    func testLatestSnapshotUsesIDAsDeterministicTieBreaker() async throws {
        let paths = try makePaths()
        let store = try GroundControlStore(paths: paths, clock: TestClock(now: PersistenceFixtures.now))
        let first = PersistenceFixtures.snapshot(id: "snapshot:a")
        let second = PersistenceFixtures.snapshot(id: "snapshot:b")

        try await store.saveSnapshot(first)
        try await store.saveSnapshot(second)

        let latest = try await store.latestSnapshot()
        XCTAssertEqual(latest?.id, second.id)
    }

    func testReceiptsRoundTripInDeterministicNewestFirstOrder() async throws {
        let paths = try makePaths()
        let store = try GroundControlStore(paths: paths, clock: TestClock(now: PersistenceFixtures.now))
        let first = PersistenceFixtures.receipt(id: "receipt:a")
        let second = PersistenceFixtures.receipt(id: "receipt:b")

        try await store.saveReceipt(first)
        try await store.saveReceipt(second)

        let allReceipts = try await store.listReceipts(limit: 100)
        let firstReceipt = try await store.listReceipts(limit: 1)
        XCTAssertEqual(allReceipts, [second, first])
        XCTAssertEqual(firstReceipt, [second])
    }

    func testIdenticalReceiptInsertIsIdempotentAndPreservesExactBytes() async throws {
        let paths = try makePaths()
        let store = try GroundControlStore(paths: paths, clock: TestClock(now: PersistenceFixtures.now))
        let receipt = PersistenceFixtures.receipt()

        try await store.saveReceipt(receipt)
        let originalBlob = try SQLiteProbe.blob(
            paths.databaseURL,
            "SELECT payload FROM action_receipts WHERE id='receipt:fixture'"
        )
        let originalTimestamp = try SQLiteProbe.double(
            paths.databaseURL,
            "SELECT created_at FROM action_receipts WHERE id='receipt:fixture'"
        )

        try await store.saveReceipt(receipt)

        XCTAssertEqual(
            try SQLiteProbe.int(paths.databaseURL, "SELECT COUNT(*) FROM action_receipts"),
            1
        )
        XCTAssertEqual(
            try SQLiteProbe.blob(
                paths.databaseURL,
                "SELECT payload FROM action_receipts WHERE id='receipt:fixture'"
            ),
            originalBlob
        )
        XCTAssertEqual(
            try SQLiteProbe.double(
                paths.databaseURL,
                "SELECT created_at FROM action_receipts WHERE id='receipt:fixture'"
            ),
            originalTimestamp
        )
    }

    func testConflictingDuplicateReceiptFailsWithoutChangingOriginal() async throws {
        let paths = try makePaths()
        let store = try GroundControlStore(paths: paths, clock: TestClock(now: PersistenceFixtures.now))
        let original = PersistenceFixtures.receipt()
        let conflict = PersistenceFixtures.receipt(
            createdAt: PersistenceFixtures.now.addingTimeInterval(1),
            outcome: .failed
        )
        try await store.saveReceipt(original)
        let originalBlob = try SQLiteProbe.blob(
            paths.databaseURL,
            "SELECT payload FROM action_receipts WHERE id='receipt:fixture'"
        )
        let originalTimestamp = try SQLiteProbe.double(
            paths.databaseURL,
            "SELECT created_at FROM action_receipts WHERE id='receipt:fixture'"
        )

        await XCTAssertPersistenceErrorAsync(
            try await store.saveReceipt(conflict),
            .immutableConflict
        )

        XCTAssertEqual(
            try SQLiteProbe.blob(
                paths.databaseURL,
                "SELECT payload FROM action_receipts WHERE id='receipt:fixture'"
            ),
            originalBlob
        )
        XCTAssertEqual(
            try SQLiteProbe.double(
                paths.databaseURL,
                "SELECT created_at FROM action_receipts WHERE id='receipt:fixture'"
            ),
            originalTimestamp
        )
        let receipts = try await store.listReceipts(limit: 10)
        XCTAssertEqual(receipts, [original])
    }

    func testBlobReaderRejectsTextStorageClassEvenWhenBytesAreValidJSON() async throws {
        let paths = try makePaths()
        let store = try GroundControlStore(paths: paths, clock: TestClock(now: PersistenceFixtures.now))
        let snapshot = PersistenceFixtures.snapshot()
        try await store.saveSnapshot(snapshot)
        let json = String(decoding: try JSONEncoder.groundControl.encode(snapshot), as: UTF8.self)
        let escaped = json.replacingOccurrences(of: "'", with: "''")
        try SQLiteProbe.execute(
            paths.databaseURL,
            "UPDATE snapshots SET payload='\(escaped)' WHERE id='snapshot:eligible'"
        )

        await XCTAssertPersistenceErrorAsync(
            try await store.latestSnapshot(),
            .invalidStoredData
        )
    }

    func testResetRecreatesEmptyDatabaseWithoutTouchingDemoOrPayloadPaths() async throws {
        let paths = try makePaths()
        let demoBytes = Data("demo-registry".utf8)
        try FileManager.default.createDirectory(
            at: paths.demoDirectoryURL,
            withIntermediateDirectories: true
        )
        try demoBytes.write(to: paths.demoRegistryURL)
        let payloadTarget = paths.databaseURL.deletingLastPathComponent()
            .appendingPathComponent("payload-target")
        try FileManager.default.createDirectory(at: payloadTarget, withIntermediateDirectories: true)
        let payloadSentinel = payloadTarget.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: payloadSentinel)
        let store = try GroundControlStore(paths: paths, clock: TestClock(now: PersistenceFixtures.now))
        try await store.saveSnapshot(
            PersistenceFixtures.snapshot(rootPath: payloadTarget.path)
        )
        try await store.savePlanMetadata(PersistenceFixtures.envelope())
        try await store.saveReceipt(PersistenceFixtures.receipt())

        try await store.resetLocalData()

        let latest = try await store.latestSnapshot()
        let receipts = try await store.listReceipts(limit: 100)
        XCTAssertNil(latest)
        XCTAssertEqual(receipts, [])
        XCTAssertEqual(try Data(contentsOf: paths.demoRegistryURL), demoBytes)
        XCTAssertEqual(try Data(contentsOf: payloadSentinel), Data("keep".utf8))
        XCTAssertFalse(
            try FileManager.default.contentsOfDirectory(
                atPath: paths.databaseURL.deletingLastPathComponent().path
            ).contains { $0.contains("reset-quarantine") }
        )
    }

    func testResetFailuresBeforeInstalledDatabaseOpensRestoreExactOriginalSet() async throws {
        let phases: [ResetPhase] = [
            .beforeReplacementIntegrityCheck,
            .replacementValidated,
            .beforeQuarantineMove(1),
            .beforeInstallReplacement(1),
            .beforeOpeningInstalled,
        ]

        for target in phases {
            let paths = try makePaths("reset-\(target)")
            let original = PersistenceFixtures.snapshot()
            let store = try GroundControlStore(
                paths: paths,
                clock: TestClock(now: PersistenceFixtures.now),
                hooks: PersistenceHooks(
                    reset: { phase in
                        if phase == target { throw ResetFailure.expected }
                    }
                )
            )
            try await store.saveSnapshot(original)
            try await store.checkpointForTesting()
            let urls = store.persistedSQLiteURLs()
            let before = try artifactSnapshots(urls)

            await XCTAssertPersistenceErrorAsync(
                try await store.resetLocalData(),
                .resetFailed
            )

            XCTAssertEqual(try artifactSnapshots(urls), before, "phase: \(target)")
            let latest = try await store.latestSnapshot()
            XCTAssertEqual(latest, original, "phase: \(target)")
        }
    }

    func testResetFailurePreservesAnUncheckpointedOriginalWalExactly() async throws {
        let paths = try makePaths()
        let store = try GroundControlStore(
            paths: paths,
            clock: TestClock(now: PersistenceFixtures.now),
            hooks: PersistenceHooks(
                reset: { phase in
                    if phase == .beforeInstallReplacement(0) { throw ResetFailure.expected }
                }
            )
        )
        try await store.saveSnapshot(PersistenceFixtures.snapshot())
        let urls = store.persistedSQLiteURLs()
        XCTAssertGreaterThan(try Data(contentsOf: urls[1]).count, 0)
        let before = try artifactSnapshots(urls)

        await XCTAssertPersistenceErrorAsync(
            try await store.resetLocalData(),
            .resetFailed
        )

        XCTAssertEqual(try artifactSnapshots(urls), before)
        let latest = try await store.latestSnapshot()
        XCTAssertEqual(latest, PersistenceFixtures.snapshot())
    }

    func testResetCleanupFailureKeepsExactOldSetQuarantinedAndNewStoreUsable() async throws {
        let paths = try makePaths()
        let cleanupFailure = OneShotResetCleanupFailure()
        let store = try GroundControlStore(
            paths: paths,
            clock: TestClock(now: PersistenceFixtures.now),
            hooks: PersistenceHooks(
                reset: cleanupFailure.handle
            )
        )
        let historicalSnapshotID = "snapshot:HISTORICAL_PRIVATE_MARKER"
        let historicalReceiptID = "receipt:HISTORICAL_PRIVATE_MARKER"
        try await store.saveSnapshot(PersistenceFixtures.snapshot(id: historicalSnapshotID))
        try await store.saveReceipt(PersistenceFixtures.receipt(id: historicalReceiptID))
        try await store.checkpointForTesting()
        let before = try artifactSnapshots(store.persistedSQLiteURLs())

        await XCTAssertPersistenceErrorAsync(
            try await store.resetLocalData(),
            .cleanupFailed
        )

        let empty = try await store.latestSnapshot()
        XCTAssertNil(empty)
        let quarantine = try XCTUnwrap(
            try FileManager.default.contentsOfDirectory(
                at: paths.databaseURL.deletingLastPathComponent(),
                includingPropertiesForKeys: nil
            ).first { $0.lastPathComponent.contains("reset-quarantine") }
        )
        let quarantinedURLs = before.keys.map { quarantine.appendingPathComponent($0) }
        XCTAssertEqual(try posixMode(quarantine), 0o700)
        for url in quarantinedURLs {
            XCTAssertEqual(try posixMode(url), 0o600)
        }
        XCTAssertEqual(try artifactSnapshots(quarantinedURLs), before)
        let replacement = PersistenceFixtures.snapshot(id: "snapshot:after-cleanup-failure")
        try await store.saveSnapshot(replacement)
        let latest = try await store.latestSnapshot()
        XCTAssertEqual(latest, replacement)

        let stalePreflight = paths.databaseURL.deletingLastPathComponent()
            .appendingPathComponent(".sqlite-preflight-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stalePreflight, withIntermediateDirectories: false)
        XCTAssertEqual(chmod(stalePreflight.path, 0o700), 0)
        for url in quarantinedURLs {
            try FileManager.default.copyItem(
                at: url,
                to: stalePreflight.appendingPathComponent(url.lastPathComponent)
            )
        }

        try await store.resetLocalData()

        let latestAfterScavenge = try await store.latestSnapshot()
        let receiptsAfterScavenge = try await store.listReceipts(limit: 100)
        XCTAssertNil(latestAfterScavenge)
        XCTAssertEqual(receiptsAfterScavenge, [ActionReceipt]())
        let remainingNames = try FileManager.default.contentsOfDirectory(
            atPath: paths.databaseURL.deletingLastPathComponent().path
        )
        XCTAssertFalse(remainingNames.contains { $0.hasPrefix(".reset-quarantine-") })
        XCTAssertFalse(remainingNames.contains { $0.hasPrefix(".sqlite-preflight-") })
        try assertRegularArtifacts(
            under: paths.databaseURL.deletingLastPathComponent(),
            exclude: [historicalSnapshotID, historicalReceiptID]
        )
    }

    func testResetFailsClosedOnSymlinkedStalePrivateDirectoryWithoutTouchingOutside() async throws {
        for prefix in [".reset-quarantine-", ".sqlite-preflight-"] {
            let paths = try makePaths(prefix)
            let store = try GroundControlStore(
                paths: paths,
                clock: TestClock(now: PersistenceFixtures.now)
            )
            try await store.saveSnapshot(PersistenceFixtures.snapshot())
            let root = paths.databaseURL.deletingLastPathComponent()
            let outside = root.appendingPathComponent("outside", isDirectory: true)
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
            XCTAssertEqual(chmod(outside.path, 0o755), 0)
            let sentinel = outside.appendingPathComponent("sentinel")
            try Data("outside-stale-target".utf8).write(to: sentinel)
            let outsideBefore = try DirectoryArtifactSnapshot(url: outside)
            let sentinelBefore = try FileArtifactSnapshot(url: sentinel)
            let staleLink = root.appendingPathComponent("\(prefix)\(UUID().uuidString)")
            XCTAssertEqual(symlink(outside.path, staleLink.path), 0)

            await XCTAssertPersistenceErrorAsync(
                try await store.resetLocalData(),
                .cleanupFailed
            )

            XCTAssertEqual(try DirectoryArtifactSnapshot(url: outside), outsideBefore)
            XCTAssertEqual(try FileArtifactSnapshot(url: sentinel), sentinelBefore)
            var info = stat()
            XCTAssertEqual(lstat(staleLink.path, &info), 0)
            XCTAssertEqual(info.st_mode & S_IFMT, S_IFLNK)
        }
    }

    func testResetRestoreFailureContinuesRollbackAndLeavesTypedRecoveryState() async throws {
        let paths = try makePaths()
        let store = try GroundControlStore(
            paths: paths,
            clock: TestClock(now: PersistenceFixtures.now),
            hooks: PersistenceHooks(
                reset: { phase in
                    if phase == .beforeOpeningInstalled || phase == .beforeRestore(0) {
                        throw ResetFailure.expected
                    }
                }
            )
        )
        try await store.saveSnapshot(PersistenceFixtures.snapshot())
        try await store.checkpointForTesting()
        let before = try artifactSnapshots(store.persistedSQLiteURLs())

        await XCTAssertPersistenceErrorAsync(
            try await store.resetLocalData(),
            .recoveryRequired
        )
        await XCTAssertPersistenceErrorAsync(
            try await store.latestSnapshot(),
            .recoveryRequired
        )

        let root = paths.databaseURL.deletingLastPathComponent()
        let quarantine = try XCTUnwrap(
            try FileManager.default.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: nil
            ).first { $0.lastPathComponent.contains("reset-quarantine") }
        )
        for (name, expected) in before {
            let live = root.appendingPathComponent(name)
            let held = quarantine.appendingPathComponent(name)
            let actualURL = FileManager.default.fileExists(atPath: live.path) ? live : held
            XCTAssertEqual(try FileArtifactSnapshot(url: actualURL), expected)
        }
    }

    private enum ResetFailure: Error {
        case expected
    }

    private func assertRegularArtifacts(under root: URL, exclude values: [String]) throws {
        guard
            let enumerator = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey]
            )
        else {
            return XCTFail("Unable to enumerate persistence root")
        }
        for case let url as URL in enumerator {
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                continue
            }
            let bytes = try Data(contentsOf: url)
            for value in values {
                XCTAssertFalse(bytes.range(of: Data(value.utf8)) != nil, url.lastPathComponent)
            }
        }
    }
}

private func XCTAssertThrowsErrorAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        _ = try await expression()
        XCTFail("Expected error", file: file, line: line)
    } catch {}
}
