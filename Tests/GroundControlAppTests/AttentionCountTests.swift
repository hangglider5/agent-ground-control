import Foundation
import GroundControlModel
import SystemSupport
import Testing

@testable import GroundControlUI

@MainActor
struct AttentionCountTests {
    @Test
    func attentionCountIncludesOnlyActionableUndismissedFindings() async {
        let snapshot = RuntimeSnapshot.fixture(findings: [
            .fixture(id: "a", actionability: .eligible, dismissed: false),
            .fixture(id: "b", actionability: .blocked, dismissed: false),
            .fixture(id: "c", actionability: .eligible, dismissed: true),
            .fixture(id: "d", actionability: .informational, dismissed: false),
        ])
        let model = AppModel(
            client: FakeDaemonClient(snapshot: snapshot),
            clock: TestClock(now: snapshot.observedAt),
            startsImmediately: false
        )

        await model.refresh()

        #expect(model.attentionCount == 1)
        #expect(model.attentionFindings.map(\.id) == [FindingID("a")])
    }
}
