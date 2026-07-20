import Foundation
import SystemSupport
import XCTest

@testable import Persistence

final class RetentionTests: PersistenceTestCase {
    func testAtomicSnapshotWriteRollsBackInsertWhenRetentionFailsBeforeCommit() async throws {
        let paths = try makePaths()
        let failure = SnapshotTransactionFailureSwitch()
        let store = try GroundControlStore(
            paths: paths,
            clock: TestClock(now: PersistenceFixtures.now),
            hooks: PersistenceHooks(beforeSnapshotCommit: { try failure.check() })
        )
        let prior = PersistenceFixtures.snapshot(id: "snapshot:prior")
        let expired = PersistenceFixtures.snapshot(
            id: "snapshot:expired",
            observedAt: PersistenceFixtures.now.addingTimeInterval(-7 * 86_400 - 1)
        )
        let expiredPlan = PersistenceFixtures.envelope(
            id: "plan:expired",
            createdAt: PersistenceFixtures.now.addingTimeInterval(-30 * 86_400 - 1)
        )
        let expiredReceipt = PersistenceFixtures.receipt(
            id: "receipt:expired",
            createdAt: PersistenceFixtures.now.addingTimeInterval(-30 * 86_400 - 1)
        )
        let attempted = PersistenceFixtures.snapshot(
            id: "snapshot:attempted",
            observedAt: PersistenceFixtures.now.addingTimeInterval(1)
        )
        try await store.saveSnapshot(prior)
        try await store.saveSnapshot(expired)
        try await store.savePlanMetadata(expiredPlan)
        try await store.saveReceipt(expiredReceipt)
        failure.enable()

        do {
            _ = try await store.saveSnapshotApplyingRetention(attempted)
            XCTFail("Expected the injected transaction failure")
        } catch {
            XCTAssertEqual(error as? SnapshotTransactionFailure, .expected)
        }

        let latest = try await store.latestSnapshot()
        XCTAssertEqual(latest, prior)
        XCTAssertEqual(
            try SQLiteProbe.texts(paths.databaseURL, "SELECT id FROM snapshots ORDER BY id"),
            [expired.id.rawValue, prior.id.rawValue]
        )
        XCTAssertEqual(
            try SQLiteProbe.texts(paths.databaseURL, "SELECT id FROM plan_metadata ORDER BY id"),
            [expiredPlan.plan.id.rawValue]
        )
        XCTAssertEqual(
            try SQLiteProbe.texts(paths.databaseURL, "SELECT id FROM action_receipts ORDER BY id"),
            [expiredReceipt.id.rawValue]
        )
    }

    func testAtomicSnapshotWriteAppliesAllRetentionWithOneClockRead() async throws {
        let paths = try makePaths()
        let clock = CountingClock(now: PersistenceFixtures.now)
        let store = try GroundControlStore(paths: paths, clock: clock)
        let expiredDate = PersistenceFixtures.now.addingTimeInterval(-30 * 86_400 - 1)
        try await store.saveSnapshot(
            PersistenceFixtures.snapshot(
                id: "snapshot:expired",
                observedAt: PersistenceFixtures.now.addingTimeInterval(-7 * 86_400 - 1)
            )
        )
        try await store.savePlanMetadata(
            PersistenceFixtures.envelope(id: "plan:expired", createdAt: expiredDate)
        )
        try await store.saveReceipt(
            PersistenceFixtures.receipt(id: "receipt:expired", createdAt: expiredDate)
        )
        let current = PersistenceFixtures.snapshot(id: "snapshot:current")

        let retentionAppliedAt = try await store.saveSnapshotApplyingRetention(current)

        XCTAssertEqual(clock.readCount, 1)
        XCTAssertEqual(retentionAppliedAt, PersistenceFixtures.now)
        XCTAssertEqual(
            try SQLiteProbe.texts(paths.databaseURL, "SELECT id FROM snapshots ORDER BY id"),
            [current.id.rawValue]
        )
        XCTAssertEqual(
            try SQLiteProbe.int(paths.databaseURL, "SELECT COUNT(*) FROM plan_metadata"),
            0
        )
        XCTAssertEqual(
            try SQLiteProbe.int(paths.databaseURL, "SELECT COUNT(*) FROM action_receipts"),
            0
        )
    }

    func testSevenDaySnapshotBoundaryIsRetainedAndJustOlderIsDeleted() async throws {
        let paths = try makePaths()
        let clock = TestClock(now: PersistenceFixtures.now)
        let store = try GroundControlStore(paths: paths, clock: clock)
        try await store.saveSnapshot(
            PersistenceFixtures.snapshot(
                id: "snapshot:exactly-seven-days",
                observedAt: clock.now.addingTimeInterval(-7 * 86_400)
            ))
        try await store.saveSnapshot(
            PersistenceFixtures.snapshot(
                id: "snapshot:just-older",
                observedAt: clock.now.addingTimeInterval(-7 * 86_400 - 0.001)
            ))

        _ = try await store.applyRetention()

        XCTAssertEqual(
            try SQLiteProbe.texts(paths.databaseURL, "SELECT id FROM snapshots ORDER BY id"),
            ["snapshot:exactly-seven-days"]
        )
    }

    func testThirtyDayPlanAndReceiptBoundaryIsRetainedAndJustOlderIsDeleted() async throws {
        let paths = try makePaths()
        let clock = TestClock(now: PersistenceFixtures.now)
        let store = try GroundControlStore(paths: paths, clock: clock)
        let exact = clock.now.addingTimeInterval(-30 * 86_400)
        let older = exact.addingTimeInterval(-0.001)
        try await store.savePlanMetadata(
            PersistenceFixtures.envelope(id: "plan:exactly-thirty-days", createdAt: exact)
        )
        try await store.savePlanMetadata(
            PersistenceFixtures.envelope(id: "plan:just-older", createdAt: older)
        )
        try await store.saveReceipt(
            PersistenceFixtures.receipt(id: "receipt:exactly-thirty-days", createdAt: exact)
        )
        try await store.saveReceipt(
            PersistenceFixtures.receipt(id: "receipt:just-older", createdAt: older)
        )

        _ = try await store.applyRetention()

        XCTAssertEqual(
            try SQLiteProbe.texts(paths.databaseURL, "SELECT id FROM plan_metadata ORDER BY id"),
            ["plan:exactly-thirty-days"]
        )
        XCTAssertEqual(
            try SQLiteProbe.texts(paths.databaseURL, "SELECT id FROM action_receipts ORDER BY id"),
            ["receipt:exactly-thirty-days"]
        )
    }

    func testRetentionReadsClockExactlyOnceForAConsistentCutoff() async throws {
        let paths = try makePaths()
        let clock = CountingClock(now: PersistenceFixtures.now)
        let store = try GroundControlStore(paths: paths, clock: clock)

        let retentionAppliedAt = try await store.applyRetention()

        XCTAssertEqual(clock.readCount, 1)
        XCTAssertEqual(retentionAppliedAt, PersistenceFixtures.now)
    }
}

private enum SnapshotTransactionFailure: Error { case expected }

private final class SnapshotTransactionFailureSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var enabled = false

    func enable() {
        lock.withLock { enabled = true }
    }

    func check() throws {
        if lock.withLock({ enabled }) {
            throw SnapshotTransactionFailure.expected
        }
    }
}
