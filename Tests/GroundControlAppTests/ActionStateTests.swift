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
        model.inspectFinding(snapshot.findings[0])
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
        model.inspectFinding(snapshot.findings[0])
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
        model.inspectFinding(first.findings[0])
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
        model.inspectFinding(snapshot.findings[0])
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
        model.inspectFinding(snapshot.findings[0])
        await model.previewCleanup(findingID: FindingID("f1"))

        let confirmation = Task { await model.confirmCleanup() }
        await client.waitForConfirm()
        model.stop()
        await client.releaseConfirm()
        await confirmation.value

        #expect(model.actionState == .idle)
        #expect(model.actionPlanEvidence == nil)
    }

    @Test
    func previewResultCannotPublishAfterFindingContextChanges() async {
        let firstFinding = Finding.fixture(id: "f1")
        let secondFinding = Finding.fixture(id: "f2")
        let snapshot = RuntimeSnapshot.fixture(findings: [firstFinding, secondFinding])
        let envelope = Self.envelope(snapshotID: snapshot.id, token: "single-use")
        let client = SuspendedPreviewClient(snapshot: snapshot, plan: envelope)
        let model = AppModel(
            client: client,
            clock: TestClock(now: snapshot.observedAt),
            startsImmediately: false
        )
        await model.refresh()
        model.inspectFinding(firstFinding)

        let preview = Task { await model.previewCleanup(findingID: firstFinding.id) }
        await client.waitForPreview()
        model.inspectFinding(secondFinding)
        await client.releasePreview()
        await preview.value

        #expect(model.presentedFindingID == secondFinding.id)
        #expect(model.actionState == .idle)
        #expect(model.actionPlanEvidence == nil)
    }

    @Test
    func confirmResultCannotPublishAfterFindingContextChanges() async {
        let firstFinding = Finding.fixture(id: "f1")
        let secondFinding = Finding.fixture(id: "f2")
        let snapshot = RuntimeSnapshot.fixture(findings: [firstFinding, secondFinding])
        let envelope = Self.envelope(snapshotID: snapshot.id, token: "single-use")
        let client = SuspendedConfirmClient(snapshot: snapshot, plan: envelope)
        let model = AppModel(
            client: client,
            clock: TestClock(now: snapshot.observedAt),
            startsImmediately: false
        )
        await model.refresh()
        model.inspectFinding(firstFinding)
        await model.previewCleanup(findingID: firstFinding.id)

        let confirmation = Task { await model.confirmCleanup() }
        await client.waitForConfirm()
        model.inspectFinding(secondFinding)
        await client.releaseConfirm()
        await confirmation.value

        #expect(model.presentedFindingID == secondFinding.id)
        #expect(model.actionState == .idle)
        #expect(model.actionPlanEvidence == nil)
    }

    @Test
    func previewResultCannotPublishAfterAutomaticSelectionFallback() async {
        let finding = Finding.fixture(id: "f1")
        let snapshot = RuntimeSnapshot.fixture(findings: [finding])
        let envelope = Self.envelope(snapshotID: snapshot.id, token: "single-use")
        let client = SuspendedPreviewClient(snapshot: snapshot, plan: envelope)
        let model = AppModel(
            client: client,
            clock: TestClock(now: snapshot.observedAt),
            startsImmediately: false
        )
        await model.refresh()
        model.inspectFinding(finding)

        let preview = Task { await model.previewCleanup(findingID: finding.id) }
        await client.waitForPreview()
        await client.setSnapshot(
            .fixture(
                id: "snapshot-without-selection",
                observedAt: snapshot.observedAt
            )
        )
        await model.refresh()
        await client.releasePreview()
        await preview.value

        #expect(model.presentedFindingID == nil)
        #expect(model.actionState == .idle)
        #expect(model.actionPlanEvidence == nil)
    }

    @Test
    func suspendedPreviewBlocksDismissalUntilPreviewCompletes() async {
        let finding = Finding.fixture(id: "f1")
        let snapshot = RuntimeSnapshot.fixture(findings: [finding])
        let envelope = Self.envelope(snapshotID: snapshot.id, token: "single-use")
        let client = SuspendedPreviewClient(snapshot: snapshot, plan: envelope)
        let model = AppModel(
            client: client,
            clock: TestClock(now: snapshot.observedAt),
            startsImmediately: false
        )
        await model.refresh()
        model.inspectFinding(finding)

        let preview = Task { await model.previewCleanup(findingID: finding.id) }
        await client.waitForPreview()
        #expect(!model.canDismissPresentedFinding)
        await model.dismissPresentedFinding()
        #expect(await client.dismissRequests == 0)
        await client.releasePreview()
        await preview.value

        guard case .preview(let publishedEnvelope, _) = model.actionState else {
            Issue.record("The original preview must remain authoritative")
            return
        }
        #expect(publishedEnvelope == envelope)
        #expect(model.actionPlanEvidence == envelope.plan)
    }

    @Test
    func suspendedDismissBlocksCompetingPreview() async {
        let finding = Finding.fixture(id: "f1")
        let snapshot = RuntimeSnapshot.fixture(findings: [finding])
        let envelope = Self.envelope(snapshotID: snapshot.id, token: "single-use")
        let client = SuspendedDismissClient(
            snapshot: snapshot,
            plans: [finding.id: envelope]
        )
        let model = AppModel(
            client: client,
            clock: TestClock(now: snapshot.observedAt),
            startsImmediately: false
        )
        await model.refresh()
        model.inspectFinding(finding)

        let dismissal = Task { await model.dismissPresentedFinding() }
        await client.waitForDismiss()
        #expect(model.actionState == .dismissing(finding.id))
        #expect(!model.canPreviewCleanup)
        await model.previewCleanup(findingID: finding.id)

        #expect(await client.previewRequests == 0)

        await client.releaseDismiss()
        await dismissal.value
        guard case .failed = model.actionState else {
            Issue.record("The original dismissal failure must remain authoritative")
            return
        }
    }

    @Test
    func suspendedConfirmationBlocksDismissalAndPreservesReceipt() async {
        let finding = Finding.fixture(id: "f1")
        let snapshot = RuntimeSnapshot.fixture(findings: [finding])
        let envelope = Self.envelope(snapshotID: snapshot.id, token: "single-use")
        let client = SuspendedConfirmClient(snapshot: snapshot, plan: envelope)
        let model = AppModel(
            client: client,
            clock: TestClock(now: snapshot.observedAt),
            startsImmediately: false
        )
        await model.refresh()
        model.inspectFinding(finding)
        await model.previewCleanup(findingID: finding.id)

        let confirmation = Task { await model.confirmCleanup() }
        await client.waitForConfirm()
        #expect(!model.canDismissPresentedFinding)
        await model.dismissPresentedFinding()

        #expect(await client.dismissRequests == 0)

        await client.releaseConfirm()
        await confirmation.value
        guard case .completed(let receipt) = model.actionState else {
            Issue.record("The confirmed receipt must not be discarded by dismissal")
            return
        }
        #expect(receipt.id == ActionReceiptID("receipt-1"))
        #expect(model.presentedFindingID == finding.id)
    }

    @Test
    func previewRejectsPlanForDifferentFinding() async {
        let finding = Finding.fixture(id: "f2")
        let snapshot = RuntimeSnapshot.fixture(findings: [finding])
        let envelope = Self.envelope(snapshotID: snapshot.id, token: "single-use")
        let model = AppModel(
            client: ActionClient(snapshot: snapshot, plan: envelope),
            clock: TestClock(now: snapshot.observedAt),
            startsImmediately: false
        )
        await model.refresh()
        model.inspectFinding(finding)

        await model.previewCleanup(findingID: finding.id)

        guard case .failed = model.actionState else {
            Issue.record("A plan for a different Finding must fail closed")
            return
        }
        #expect(model.actionPlanEvidence == nil)
    }

    @Test
    func suspendedDismissCannotOverwriteNewFindingPreviewAfterNavigation() async {
        let firstFinding = Finding.fixture(id: "f1")
        let secondFinding = Finding.fixture(id: "f2")
        let snapshot = RuntimeSnapshot.fixture(findings: [firstFinding, secondFinding])
        let secondPlan = Self.envelope(
            snapshotID: snapshot.id,
            findingID: secondFinding.id,
            token: "second-token"
        )
        let client = SuspendedDismissClient(
            snapshot: snapshot,
            plans: [secondFinding.id: secondPlan]
        )
        let model = AppModel(
            client: client,
            clock: TestClock(now: snapshot.observedAt),
            startsImmediately: false
        )
        await model.refresh()
        model.inspectFinding(firstFinding)

        let dismissal = Task { await model.dismissPresentedFinding() }
        await client.waitForDismiss()
        model.inspectFinding(secondFinding)
        await model.previewCleanup(findingID: secondFinding.id)
        await client.releaseDismiss()
        await dismissal.value

        guard case .preview(let envelope, _) = model.actionState else {
            Issue.record("Late dismissal must not replace the new Finding preview")
            return
        }
        #expect(envelope.plan.findingID == secondFinding.id)
        #expect(model.presentedFindingID == secondFinding.id)
    }

    @Test
    func confirmationRequiresPlanToMatchPresentedFindingContext() async {
        let snapshot = RuntimeSnapshot.fixture(findings: [.fixture(id: "f1")])
        let envelope = Self.envelope(snapshotID: snapshot.id, token: "single-use")
        let model = AppModel(
            client: ActionClient(snapshot: snapshot, plan: envelope),
            clock: TestClock(now: snapshot.observedAt),
            startsImmediately: false
        )
        await model.refresh()

        await model.previewCleanup(findingID: FindingID("f1"))

        #expect(!model.canConfirmCleanup)
    }

    @Test
    func exactExpiryDisablesConfirmationWithoutWaitingForCountdownTick() async {
        let now = Date(timeIntervalSince1970: 100)
        let snapshot = RuntimeSnapshot.fixture(observedAt: now, findings: [.fixture(id: "f1")])
        let clock = TestClock(now: now)
        let envelope = Self.envelope(
            snapshotID: snapshot.id,
            expiresAt: now.addingTimeInterval(5),
            token: "single-use"
        )
        let model = AppModel(
            client: ActionClient(snapshot: snapshot, plan: envelope),
            clock: clock,
            startsImmediately: false
        )
        await model.refresh()
        model.inspectFinding(snapshot.findings[0])
        await model.previewCleanup(findingID: FindingID("f1"))

        clock.advance(by: .seconds(5))

        #expect(!model.canConfirmCleanup)
    }

    @Test
    func countdownPublishesAtFractionalAbsoluteExpiryWithoutWaitingForNextSecond() async {
        let now = Date(timeIntervalSince1970: 100)
        let snapshot = RuntimeSnapshot.fixture(observedAt: now, findings: [.fixture(id: "f1")])
        let clock = TestClock(now: now)
        let envelope = Self.envelope(
            snapshotID: snapshot.id,
            expiresAt: now.addingTimeInterval(5.5),
            token: "single-use"
        )
        let model = AppModel(
            client: ActionClient(snapshot: snapshot, plan: envelope),
            clock: clock,
            startsImmediately: false
        )
        await model.refresh()
        model.inspectFinding(snapshot.findings[0])
        await model.previewCleanup(findingID: FindingID("f1"))
        for _ in 0..<20 { await Task.yield() }

        clock.advance(by: .seconds(5))
        for _ in 0..<20 { await Task.yield() }
        #expect(model.actionState.confirmationToken != nil)

        clock.advance(by: .milliseconds(500))
        for _ in 0..<20 { await Task.yield() }

        #expect(model.actionState.confirmationToken == nil)
        #expect(!model.canConfirmCleanup)
    }

    @Test
    func receiptStatusLabelsAreExplicitAndNeverAmbiguous() {
        #expect(ReceiptsView.operationStatusLabel(.completed) == "Completed")
        #expect(ReceiptsView.operationStatusLabel(.failed) == "Failed")
        #expect(ReceiptsView.operationStatusLabel(.skipped) == "Skipped")
    }

    private static func envelope(
        snapshotID: SnapshotID,
        findingID: FindingID = FindingID("f1"),
        expiresAt: Date = Date(timeIntervalSince1970: 130),
        blockers: [PlanBlocker] = [],
        token: String?
    ) -> PlanEnvelope {
        PlanEnvelope(
            plan: ActionPlan(
                id: ActionPlanID("plan-1"),
                snapshotID: snapshotID,
                findingID: findingID,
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

private actor SuspendedDismissClient: DaemonClientProtocol {
    private let snapshot: RuntimeSnapshot
    private let plans: [FindingID: PlanEnvelope]
    private(set) var previewRequests = 0
    private var dismissStarted = false
    private var dismissWaiters: [CheckedContinuation<Void, Never>] = []
    private var dismissRelease: CheckedContinuation<Void, Never>?

    init(snapshot: RuntimeSnapshot, plans: [FindingID: PlanEnvelope]) {
        self.snapshot = snapshot
        self.plans = plans
    }

    func send(_ body: RequestBody) async throws -> WireResponse {
        switch body {
        case .snapshot:
            return .success(requestID: "test", body: .snapshot(snapshot))
        case .listReceipts:
            return .success(requestID: "test", body: .receipts([]))
        case .planCleanup(let findingID):
            previewRequests += 1
            guard let plan = plans[findingID] else {
                throw WireFailure(
                    code: .planBlocked,
                    message: "No fixture plan",
                    retryable: false
                )
            }
            return .success(requestID: "test", body: .plan(plan))
        case .dismissFinding:
            dismissStarted = true
            dismissWaiters.forEach { $0.resume() }
            dismissWaiters.removeAll()
            await withCheckedContinuation { dismissRelease = $0 }
            throw WireFailure(
                code: .internalError,
                message: "Late dismissal failure",
                retryable: false
            )
        default:
            return .success(requestID: "test", body: .subscribed)
        }
    }

    func waitForDismiss() async {
        guard !dismissStarted else { return }
        await withCheckedContinuation { dismissWaiters.append($0) }
    }

    func releaseDismiss() {
        dismissRelease?.resume()
        dismissRelease = nil
    }

    nonisolated func events() -> AsyncThrowingStream<WireEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

private actor SuspendedPreviewClient: DaemonClientProtocol {
    private var snapshot: RuntimeSnapshot
    private let plan: PlanEnvelope
    private(set) var dismissRequests = 0
    private var previewStarted = false
    private var previewWaiters: [CheckedContinuation<Void, Never>] = []
    private var previewRelease: CheckedContinuation<Void, Never>?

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
            previewStarted = true
            previewWaiters.forEach { $0.resume() }
            previewWaiters.removeAll()
            await withCheckedContinuation { previewRelease = $0 }
            return .success(requestID: "test", body: .plan(plan))
        case .dismissFinding(let findingID):
            dismissRequests += 1
            return .success(requestID: "test", body: .findingDismissed(findingID))
        case .resetLocalData:
            snapshot = .fixture(id: "snapshot-after-reset", observedAt: snapshot.observedAt)
            return .success(requestID: "test", body: .resetAcknowledged)
        default:
            return .success(requestID: "test", body: .subscribed)
        }
    }

    func setSnapshot(_ snapshot: RuntimeSnapshot) {
        self.snapshot = snapshot
    }

    func waitForPreview() async {
        guard !previewStarted else { return }
        await withCheckedContinuation { previewWaiters.append($0) }
    }

    func releasePreview() {
        previewRelease?.resume()
        previewRelease = nil
    }

    nonisolated func events() -> AsyncThrowingStream<WireEvent, Error> {
        AsyncThrowingStream { $0.finish() }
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
    private(set) var dismissRequests = 0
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
        case .dismissFinding(let findingID):
            dismissRequests += 1
            return .success(requestID: "test", body: .findingDismissed(findingID))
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
