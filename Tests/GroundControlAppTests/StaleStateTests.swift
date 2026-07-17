import Foundation
import GroundControlModel
import SystemSupport
import Testing

@testable import GroundControlUI

@MainActor
struct StaleStateTests {
    @Test
    func snapshotOlderThanFiveSecondsDisablesMutationAndShowsAge() async {
        let snapshot = RuntimeSnapshot.fixture(
            observedAt: Date(timeIntervalSince1970: 94),
            findings: [.fixture(id: "eligible")]
        )
        let model = AppModel(
            client: FakeDaemonClient(snapshot: snapshot),
            clock: TestClock(now: Date(timeIntervalSince1970: 100)),
            startsImmediately: false
        )
        model.presentedFindingID = FindingID("eligible")

        await model.refresh()

        #expect(model.isSnapshotStale)
        #expect(model.snapshotAge == 6)
        #expect(!model.canPreviewCleanup)
    }

    @Test
    func snapshotExactlyFiveSecondsOldStillAllowsEligiblePreview() async {
        let snapshot = RuntimeSnapshot.fixture(
            observedAt: Date(timeIntervalSince1970: 95),
            findings: [.fixture(id: "eligible")]
        )
        let model = AppModel(
            client: FakeDaemonClient(snapshot: snapshot),
            clock: TestClock(now: Date(timeIntervalSince1970: 100)),
            startsImmediately: false
        )
        model.presentedFindingID = FindingID("eligible")

        await model.refresh()

        #expect(!model.isSnapshotStale)
        #expect(model.canPreviewCleanup)
    }
}
