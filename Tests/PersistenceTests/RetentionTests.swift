import Foundation
import SystemSupport
import XCTest

@testable import Persistence

final class RetentionTests: PersistenceTestCase {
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

        try await store.applyRetention()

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

        try await store.applyRetention()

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

        try await store.applyRetention()

        XCTAssertEqual(clock.readCount, 1)
    }
}
