import Foundation
import GroundControlModel
import Testing

@testable import GroundControlUI
@testable import SystemSupport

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
        await model.refresh()
        model.inspectFinding(snapshot.findings[0])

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
        await model.refresh()
        model.inspectFinding(snapshot.findings[0])

        #expect(!model.isSnapshotStale)
        #expect(model.canPreviewCleanup)
    }

    @Test
    func advancingClockPublishesWhenSnapshotBecomesStaleWithoutRefresh() async {
        let snapshot = RuntimeSnapshot.fixture(
            observedAt: Date(timeIntervalSince1970: 100),
            findings: [.fixture(id: "eligible")]
        )
        let clock = TestClock(now: snapshot.observedAt)
        let model = AppModel(
            client: FakeDaemonClient(snapshot: snapshot),
            clock: clock,
            startsImmediately: false
        )
        await model.refresh()
        model.inspectFinding(snapshot.findings[0])

        var publicationCount = 0
        let publication = model.objectWillChange.sink {
            publicationCount += 1
        }

        for _ in 0..<100 where clock.pendingSleeperCount == 0 {
            await Task.yield()
        }
        #expect(clock.pendingSleeperCount == 1)

        clock.advance(by: .seconds(6))
        for _ in 0..<100 where publicationCount == 0 {
            await Task.yield()
        }

        #expect(model.snapshotAge == 6)
        #expect(model.isSnapshotStale)
        #expect(!model.canPreviewCleanup)
        #expect(publicationCount == 1)
        withExtendedLifetime(publication) {}
    }

    @Test
    func agePublicationContinuesFromSixToSixtySixSecondsWithoutBusyLoop() async {
        let snapshot = RuntimeSnapshot.fixture(
            observedAt: Date(timeIntervalSince1970: 100)
        )
        let clock = TestClock(now: snapshot.observedAt)
        let model = AppModel(
            client: FakeDaemonClient(snapshot: snapshot),
            clock: clock,
            startsImmediately: false
        )
        await model.refresh()

        var renderedAges: [String] = []
        let publication = model.objectWillChange.sink {
            renderedAges.append(AppModel.updatedDescription(age: model.snapshotAge))
        }
        for _ in 0..<100 where clock.pendingSleeperCount == 0 {
            await Task.yield()
        }

        clock.advance(by: .seconds(6))
        for _ in 0..<100 where renderedAges.count < 1 {
            await Task.yield()
        }
        #expect(renderedAges == ["Updated 6s ago"])
        for _ in 0..<100 where clock.pendingSleeperCount == 0 {
            await Task.yield()
        }
        #expect(clock.pendingSleeperCount == 1)

        clock.advance(by: .seconds(60))
        for _ in 0..<100 where renderedAges.count < 2 {
            await Task.yield()
        }
        for _ in 0..<100 where clock.pendingSleeperCount == 0 {
            await Task.yield()
        }

        #expect(renderedAges == ["Updated 6s ago", "Updated 1m ago"])
        #expect(clock.pendingSleeperCount == 1)
        withExtendedLifetime(publication) {}
    }
}
