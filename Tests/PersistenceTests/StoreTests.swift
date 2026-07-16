import Foundation
import GroundControlModel
import SystemSupport
import XCTest

@testable import Persistence

final class StoreTests: PersistenceTestCase {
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
        let store = try GroundControlStore(
            paths: paths,
            clock: TestClock(now: PersistenceFixtures.now),
            hooks: PersistenceHooks(
                reset: { phase in
                    if phase == .beforeQuarantineCleanup { throw ResetFailure.expected }
                }
            )
        )
        try await store.saveSnapshot(PersistenceFixtures.snapshot())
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
