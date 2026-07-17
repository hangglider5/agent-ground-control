import AgentCtlCore
import Foundation
import GroundControlModel
import LocalProtocol
import SystemSupport
import Testing

@testable import GroundControlUI

@MainActor
struct ActionStateTests {
    @Test
    func previewShowsBlockersAndNeverEnablesConfirmWithoutToken() async {
        let snapshot = RuntimeSnapshot.fixture(
            findings: [.fixture(id: "f1", actionability: .blocked)]
        )
        let envelope = Self.envelope(
            snapshotID: snapshot.id,
            blockers: [
                PlanBlocker(code: .dirtyWorktree, message: "Commit or stash changes", evidence: [])
            ],
            token: nil
        )
        let model = AppModel(
            client: ActionClient(snapshot: snapshot, plan: envelope),
            clock: TestClock(now: snapshot.observedAt),
            startsImmediately: false
        )
        await model.refresh()

        await model.previewCleanup(findingID: FindingID("f1"))

        #expect(model.actionState.blockers.map(\.code) == [.dirtyWorktree])
        #expect(!model.actionState.canConfirm)
    }

    @Test
    func expiredTokenClearsConfirmBeforeUserClicks() async {
        let now = Date(timeIntervalSince1970: 100)
        let clock = TestClock(now: now)
        let snapshot = RuntimeSnapshot.fixture(observedAt: now, findings: [.fixture(id: "f1")])
        let envelope = Self.envelope(
            snapshotID: snapshot.id,
            expiresAt: Date(timeIntervalSince1970: 130),
            token: "memory-only-token"
        )
        let model = AppModel(
            client: ActionClient(snapshot: snapshot, plan: envelope),
            clock: clock,
            startsImmediately: false
        )
        await model.refresh()
        await model.previewCleanup(findingID: FindingID("f1"))

        clock.advance(by: .seconds(31))
        await model.tick()

        #expect(!model.actionState.canConfirm)
        #expect(model.actionState.confirmationToken == nil)
    }

    @Test
    func appAndCLIRendererExposeTheSameCanonicalPlanWithoutToken() async throws {
        let snapshot = RuntimeSnapshot.fixture(findings: [.fixture(id: "f1")])
        let envelope = Self.envelope(snapshotID: snapshot.id, token: "do-not-encode")
        let response = WireResponse.success(requestID: "plan", body: .plan(envelope))
        let model = AppModel(
            client: ActionClient(snapshot: snapshot, plan: envelope),
            clock: TestClock(now: snapshot.observedAt),
            startsImmediately: false
        )
        await model.refresh()
        await model.previewCleanup(findingID: FindingID("f1"))

        let appData = try model.actionState.canonicalPlanData()

        #expect(appData == (try Renderer.canonicalPlanData(from: response)))
        #expect(!String(decoding: appData, as: UTF8.self).contains("do-not-encode"))
    }

    @Test
    func mismatchedSnapshotImmediatelyInvalidatesTokenButPreservesPlanEvidence() async {
        let first = RuntimeSnapshot.fixture(id: "snapshot-1", findings: [.fixture(id: "f1")])
        let second = RuntimeSnapshot.fixture(id: "snapshot-2", findings: [.fixture(id: "f1")])
        let envelope = Self.envelope(snapshotID: first.id, token: "single-use")
        let client = MutableActionClient(snapshot: first, plan: envelope)
        let model = AppModel(
            client: client,
            clock: TestClock(now: first.observedAt),
            startsImmediately: false
        )
        await model.refresh()
        await model.previewCleanup(findingID: FindingID("f1"))

        await client.setSnapshot(second)
        await model.refresh()

        #expect(model.actionState.confirmationToken == nil)
        #expect(!model.canConfirmCleanup)
        #expect(model.actionPlanEvidence == envelope.plan)
    }

    @Test
    func confirmationConsumesTokenBeforeRPCAndPreservesVisiblePlan() async {
        let snapshot = RuntimeSnapshot.fixture(findings: [.fixture(id: "f1")])
        let envelope = Self.envelope(snapshotID: snapshot.id, token: "single-use")
        let client = SuspendedConfirmClient(snapshot: snapshot, plan: envelope)
        let model = AppModel(
            client: client,
            clock: TestClock(now: snapshot.observedAt),
            startsImmediately: false
        )
        await model.refresh()
        await model.previewCleanup(findingID: FindingID("f1"))

        let confirmation = Task { await model.confirmCleanup() }
        await client.waitForConfirm()

        #expect(model.actionState.confirmationToken == nil)
        #expect(model.actionPlanEvidence == envelope.plan)
        #expect(!model.canConfirmCleanup)

        await client.releaseConfirm()
        await confirmation.value
    }

    @Test
    func stopRejectsConfirmationResultThatWasBlockedBeforeStop() async {
        let snapshot = RuntimeSnapshot.fixture(findings: [.fixture(id: "f1")])
        let envelope = Self.envelope(snapshotID: snapshot.id, token: "single-use")
        let client = SuspendedConfirmClient(snapshot: snapshot, plan: envelope)
        let model = AppModel(
            client: client,
            clock: TestClock(now: snapshot.observedAt),
            startsImmediately: false
        )
        await model.refresh()
        await model.previewCleanup(findingID: FindingID("f1"))

        let confirmation = Task { await model.confirmCleanup() }
        await client.waitForConfirm()
        model.stop()
        await client.releaseConfirm()
        await confirmation.value

        #expect(model.actionState == .idle)
        #expect(model.actionPlanEvidence == nil)
    }

    private static func envelope(
        snapshotID: SnapshotID,
        expiresAt: Date = Date(timeIntervalSince1970: 130),
        blockers: [PlanBlocker] = [],
        token: String?
    ) -> PlanEnvelope {
        PlanEnvelope(
            plan: ActionPlan(
                id: ActionPlanID("plan-1"),
                snapshotID: snapshotID,
                findingID: FindingID("f1"),
                createdAt: Date(timeIntervalSince1970: 100),
                expiresAt: expiresAt,
                operations: [],
                blockers: blockers,
                affectedRunIDs: [],
                affectedResourceIDs: []
            ),
            confirmationToken: token
        )
    }
}

private actor MutableActionClient: DaemonClientProtocol {
    private var snapshot: RuntimeSnapshot
    private let plan: PlanEnvelope

    init(snapshot: RuntimeSnapshot, plan: PlanEnvelope) {
        self.snapshot = snapshot
        self.plan = plan
    }

    func setSnapshot(_ snapshot: RuntimeSnapshot) { self.snapshot = snapshot }

    func send(_ body: RequestBody) async throws -> WireResponse {
        switch body {
        case .snapshot: .success(requestID: "test", body: .snapshot(snapshot))
        case .listReceipts: .success(requestID: "test", body: .receipts([]))
        case .planCleanup: .success(requestID: "test", body: .plan(plan))
        default: .success(requestID: "test", body: .subscribed)
        }
    }

    nonisolated func events() -> AsyncThrowingStream<WireEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

private actor SuspendedConfirmClient: DaemonClientProtocol {
    private let snapshot: RuntimeSnapshot
    private let plan: PlanEnvelope
    private var confirmStarted = false
    private var confirmWaiters: [CheckedContinuation<Void, Never>] = []
    private var confirmRelease: CheckedContinuation<Void, Never>?

    init(snapshot: RuntimeSnapshot, plan: PlanEnvelope) {
        self.snapshot = snapshot
        self.plan = plan
    }

    func send(_ body: RequestBody) async throws -> WireResponse {
        switch body {
        case .snapshot:
            return .success(requestID: "test", body: .snapshot(snapshot))
        case .listReceipts:
            return .success(requestID: "test", body: .receipts([]))
        case .planCleanup:
            return .success(requestID: "test", body: .plan(plan))
        case .confirmCleanup:
            confirmStarted = true
            confirmWaiters.forEach { $0.resume() }
            confirmWaiters.removeAll()
            await withCheckedContinuation { confirmRelease = $0 }
            let receipt = ActionReceipt(
                id: ActionReceiptID("receipt-1"),
                planID: plan.plan.id,
                findingID: plan.plan.findingID,
                createdAt: plan.plan.createdAt,
                outcome: .succeeded,
                preconditionResults: [],
                operationResults: [],
                postActionSnapshotID: snapshot.id
            )
            return .success(requestID: "test", body: .receipt(receipt))
        default:
            return .success(requestID: "test", body: .subscribed)
        }
    }

    func waitForConfirm() async {
        guard !confirmStarted else { return }
        await withCheckedContinuation { confirmWaiters.append($0) }
    }

    func releaseConfirm() {
        confirmRelease?.resume()
        confirmRelease = nil
    }

    nonisolated func events() -> AsyncThrowingStream<WireEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

private final class ActionClient: DaemonClientProtocol, @unchecked Sendable {
    private let snapshot: RuntimeSnapshot
    private let plan: PlanEnvelope

    init(snapshot: RuntimeSnapshot, plan: PlanEnvelope) {
        self.snapshot = snapshot
        self.plan = plan
    }

    func send(_ body: RequestBody) async throws -> WireResponse {
        let response: ResponseBody
        switch body {
        case .snapshot:
            response = .snapshot(snapshot)
        case .listReceipts:
            response = .receipts([])
        case .planCleanup:
            response = .plan(plan)
        default:
            response = .subscribed
        }
        return .success(requestID: "test", body: response)
    }

    func events() -> AsyncThrowingStream<WireEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}
