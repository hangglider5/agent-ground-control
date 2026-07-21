import Foundation
import GroundControlModel
import LocalProtocol
import SystemSupport
import Testing

@testable import GroundControlUI

@MainActor
struct SettingsTests {
    @Test
    func resetRequiresExactConfirmationPhrase() async {
        let snapshot = RuntimeSnapshot.fixture()
        let model = AppModel(
            client: FakeDaemonClient(snapshot: snapshot),
            clock: TestClock(now: snapshot.observedAt),
            startsImmediately: false
        )
        await model.refresh()

        #expect(!model.canResetLocalData(typedPhrase: "reset"))
        #expect(!model.canResetLocalData(typedPhrase: "RESET LOCAL DATA "))
        #expect(model.canResetLocalData(typedPhrase: "RESET LOCAL DATA"))
    }

    @Test
    func resetUsesOnlyResetRPCThenPublishesFreshEmptySnapshot() async {
        let client = ResetClient()
        let initial = client.initialSnapshot
        let model = AppModel(
            client: client,
            clock: TestClock(now: initial.observedAt),
            startsImmediately: false
        )
        await model.refresh()
        #expect(!model.runs.isEmpty)

        await model.resetLocalData(typedPhrase: "RESET LOCAL DATA")

        #expect(model.snapshot?.runs.isEmpty == true)
        #expect(model.receipts.isEmpty)
        #expect(model.inspectorRoute == .settings)
        let requests = await client.requests
        #expect(requests.contains(.resetLocalData))
        #expect(!requests.contains(.demo(.stop)))
    }

    @Test
    func demoStatusProjectsOnlyDaemonSuppliedFixturePIDsAndPorts() async throws {
        let identity = ProcessIdentity(
            uid: 501,
            pid: 4_242,
            startedAt: Date(timeIntervalSince1970: 50),
            executablePath: "/tmp/agent-fixture"
        )
        let payload = DemoPayload(runs: [
            DemoRunPayload(
                runID: RunID("simulated-run"),
                fixtureProcessIdentities: [identity],
                ports: [9_222],
                worktreePaths: ["/tmp/demo-worktree"]
            )
        ])
        let status = String(
            decoding: try JSONEncoder.groundControl.encode(payload),
            as: UTF8.self
        )
        let client = DemoStatusClient(status: status)
        let snapshot = RuntimeSnapshot.fixture()
        let model = AppModel(
            client: client,
            clock: TestClock(now: snapshot.observedAt),
            startsImmediately: false
        )

        await model.refresh()
        await model.runDemo(.status)

        guard case .loaded(let runs) = model.demoState else {
            Issue.record("Expected decoded daemon demo status")
            return
        }
        #expect(runs.map(\.runID) == [RunID("simulated-run")])
        #expect(runs.flatMap(\.fixtureProcessIdentities).map(\.pid) == [4_242])
        #expect(runs.flatMap(\.ports) == [9_222])
        #expect(await client.demoRequests == [.status])
    }

    @Test
    func disconnectedStateBlocksDemoMutationsAndResetRPC() async {
        let client = MutationGuardClient(snapshot: .fixture())
        let model = AppModel(
            client: client,
            clock: TestClock(now: Date(timeIntervalSince1970: 100)),
            startsImmediately: false
        )

        await model.runDemo(.start)
        await model.runDemo(.stop)
        await model.resetLocalData(typedPhrase: "RESET LOCAL DATA")

        #expect(await client.mutationRequests.isEmpty)
    }

    @Test
    func staleStateBlocksDemoMutationsAndResetRPC() async {
        let snapshot = RuntimeSnapshot.fixture(observedAt: Date(timeIntervalSince1970: 94))
        let client = MutationGuardClient(snapshot: snapshot)
        let model = AppModel(
            client: client,
            clock: TestClock(now: Date(timeIntervalSince1970: 100)),
            startsImmediately: false
        )
        await model.refresh()
        #expect(model.isSnapshotStale)

        await model.runDemo(.start)
        await model.runDemo(.stop)
        await model.resetLocalData(typedPhrase: "RESET LOCAL DATA")

        #expect(await client.mutationRequests.isEmpty)
    }

    @Test
    func stopClearsSuspendedDemoAndRejectsLateResult() async {
        let snapshot = RuntimeSnapshot.fixture()
        let client = SuspendedSettingsMutationClient(snapshot: snapshot)
        let model = AppModel(
            client: client,
            clock: TestClock(now: snapshot.observedAt),
            startsImmediately: false
        )
        await model.refresh()

        let demo = Task { await model.runDemo(.start) }
        await client.waitForDemo()
        model.stop()
        #expect(model.demoState == .idle)
        await client.releaseDemo()
        await demo.value

        #expect(model.demoState == .idle)
    }

    @Test
    func stopClearsSuspendedResetWithoutLateDeferPublication() async {
        let snapshot = RuntimeSnapshot.fixture()
        let client = SuspendedSettingsMutationClient(snapshot: snapshot)
        let model = AppModel(
            client: client,
            clock: TestClock(now: snapshot.observedAt),
            startsImmediately: false
        )
        await model.refresh()

        let reset = Task { await model.resetLocalData(typedPhrase: "RESET LOCAL DATA") }
        await client.waitForReset()
        #expect(model.isResettingLocalData)
        model.stop()
        #expect(!model.isResettingLocalData)
        await client.releaseReset()
        await reset.value

        #expect(!model.isResettingLocalData)
        #expect(model.settingsFailure == nil)
    }

    @Test
    func resetInvalidatesSuspendedActionPreviewContext() async {
        let finding = Finding.fixture(id: "f1")
        let snapshot = RuntimeSnapshot.fixture(findings: [finding])
        let plan = PlanEnvelope(
            plan: ActionPlan(
                id: ActionPlanID("plan-1"),
                snapshotID: snapshot.id,
                findingID: finding.id,
                createdAt: snapshot.observedAt,
                expiresAt: snapshot.observedAt.addingTimeInterval(30),
                operations: [],
                blockers: [],
                affectedRunIDs: [],
                affectedResourceIDs: []
            ),
            confirmationToken: "single-use"
        )
        let client = SuspendedResetPreviewClient(snapshot: snapshot, plan: plan)
        let model = AppModel(
            client: client,
            clock: TestClock(now: snapshot.observedAt),
            startsImmediately: false
        )
        await model.refresh()
        model.inspectFinding(finding)

        let preview = Task { await model.previewCleanup(findingID: finding.id) }
        await client.waitForPreview()
        await model.resetLocalData(typedPhrase: "RESET LOCAL DATA")
        await client.releasePreview()
        await preview.value

        #expect(model.inspectorRoute == .settings)
        #expect(model.actionState == .idle)
        #expect(model.actionPlanEvidence == nil)
    }

    @Test
    func resetFencesPreResetRefreshAndReturnsOnlyAfterFreshEmptyRead() async {
        let initial = RuntimeSnapshot.fixture(
            id: "before-reset",
            runs: [.fixture(id: "run-before-reset", displayName: "Before reset")]
        )
        let client = SuspendedRefreshResetClient(snapshot: initial)
        let completion = CompletionFlag()
        let model = AppModel(
            client: client,
            clock: TestClock(now: initial.observedAt),
            startsImmediately: false
        )
        await model.refresh()
        #expect(model.snapshot?.id == initial.id)

        await client.suspendNextSnapshotRead()
        let oldRefresh = Task { await model.refresh() }
        await client.waitForSuspendedSnapshotRead()

        let reset = Task {
            await model.resetLocalData(typedPhrase: "RESET LOCAL DATA")
            await completion.markCompleted()
        }
        await client.waitForReset()
        for _ in 0..<20 { await Task.yield() }
        #expect(!(await completion.isCompleted))

        await client.releaseSnapshotRead()
        await oldRefresh.value
        await reset.value

        #expect(model.snapshot?.id == SnapshotID("after-reset"))
        #expect(model.snapshot?.runs.isEmpty == true)
        #expect(model.receipts.isEmpty)
        #expect(model.connectionState == .connected)
    }

    @Test
    func stopReleasesResetWaitingForSuspendedRefreshWithoutResurrection() async {
        let initial = RuntimeSnapshot.fixture(
            id: "before-stop",
            runs: [.fixture(id: "run-before-stop", displayName: "Before stop")]
        )
        let client = SuspendedRefreshResetClient(snapshot: initial)
        let completion = CompletionFlag()
        let model = AppModel(
            client: client,
            clock: TestClock(now: initial.observedAt),
            startsImmediately: false
        )
        await model.refresh()

        await client.suspendNextSnapshotRead()
        let oldRefresh = Task { await model.refresh() }
        await client.waitForSuspendedSnapshotRead()

        let reset = Task {
            await model.resetLocalData(typedPhrase: "RESET LOCAL DATA")
            await completion.markCompleted()
        }
        await client.waitForReset()
        for _ in 0..<20 { await Task.yield() }
        #expect(!(await completion.isCompleted))

        model.stop()
        for _ in 0..<20 { await Task.yield() }

        #expect(await completion.isCompleted)
        #expect(model.snapshot == nil)
        #expect(model.actionState == .idle)

        await client.releaseSnapshotRead()
        await oldRefresh.value
        await reset.value

        #expect(model.snapshot == nil)
        #expect(model.actionState == .idle)
        #expect(model.settingsFailure == nil)
    }

}

private actor CompletionFlag {
    private(set) var isCompleted = false
    func markCompleted() { isCompleted = true }
}

private actor SuspendedRefreshResetClient: DaemonClientProtocol {
    private var snapshot: RuntimeSnapshot
    private var shouldSuspendSnapshot = false
    private var snapshotReadStarted = false
    private var snapshotReadWaiters: [CheckedContinuation<Void, Never>] = []
    private var snapshotReadRelease: CheckedContinuation<Void, Never>?
    private var resetStarted = false
    private var resetWaiters: [CheckedContinuation<Void, Never>] = []

    init(snapshot: RuntimeSnapshot) {
        self.snapshot = snapshot
    }

    func send(_ body: RequestBody) async throws -> WireResponse {
        switch body {
        case .snapshot:
            let captured = snapshot
            if shouldSuspendSnapshot {
                shouldSuspendSnapshot = false
                snapshotReadStarted = true
                snapshotReadWaiters.forEach { $0.resume() }
                snapshotReadWaiters.removeAll()
                await withCheckedContinuation { snapshotReadRelease = $0 }
            }
            return .success(requestID: "test", body: .snapshot(captured))
        case .listReceipts:
            return .success(requestID: "test", body: .receipts([]))
        case .resetLocalData:
            snapshot = .fixture(id: "after-reset", observedAt: snapshot.observedAt)
            resetStarted = true
            resetWaiters.forEach { $0.resume() }
            resetWaiters.removeAll()
            return .success(requestID: "test", body: .resetAcknowledged)
        default:
            return .success(requestID: "test", body: .subscribed)
        }
    }

    func suspendNextSnapshotRead() {
        shouldSuspendSnapshot = true
    }

    func waitForSuspendedSnapshotRead() async {
        guard !snapshotReadStarted else { return }
        await withCheckedContinuation { snapshotReadWaiters.append($0) }
    }

    func releaseSnapshotRead() {
        snapshotReadRelease?.resume()
        snapshotReadRelease = nil
    }

    func waitForReset() async {
        guard !resetStarted else { return }
        await withCheckedContinuation { resetWaiters.append($0) }
    }

    nonisolated func events() -> AsyncThrowingStream<WireEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

private actor SuspendedResetPreviewClient: DaemonClientProtocol {
    private var snapshot: RuntimeSnapshot
    private let plan: PlanEnvelope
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
        case .resetLocalData:
            snapshot = .fixture(id: "after-reset", observedAt: snapshot.observedAt)
            return .success(requestID: "test", body: .resetAcknowledged)
        default:
            return .success(requestID: "test", body: .subscribed)
        }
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

private actor MutationGuardClient: DaemonClientProtocol {
    private let snapshot: RuntimeSnapshot
    private(set) var mutationRequests: [RequestBody] = []

    init(snapshot: RuntimeSnapshot) { self.snapshot = snapshot }

    func send(_ body: RequestBody) async throws -> WireResponse {
        switch body {
        case .snapshot:
            return .success(requestID: "test", body: .snapshot(snapshot))
        case .listReceipts:
            return .success(requestID: "test", body: .receipts([]))
        case .demo, .resetLocalData:
            mutationRequests.append(body)
            if case .demo = body {
                return .success(requestID: "test", body: .demoStatus("{\"runs\":[]}"))
            }
            return .success(requestID: "test", body: .resetAcknowledged)
        default:
            return .success(requestID: "test", body: .subscribed)
        }
    }

    nonisolated func events() -> AsyncThrowingStream<WireEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

private actor SuspendedSettingsMutationClient: DaemonClientProtocol {
    private let snapshot: RuntimeSnapshot
    private var demoStarted = false
    private var demoWaiters: [CheckedContinuation<Void, Never>] = []
    private var demoRelease: CheckedContinuation<Void, Never>?
    private var resetStarted = false
    private var resetWaiters: [CheckedContinuation<Void, Never>] = []
    private var resetRelease: CheckedContinuation<Void, Never>?

    init(snapshot: RuntimeSnapshot) { self.snapshot = snapshot }

    func send(_ body: RequestBody) async throws -> WireResponse {
        switch body {
        case .snapshot:
            return .success(requestID: "test", body: .snapshot(snapshot))
        case .listReceipts:
            return .success(requestID: "test", body: .receipts([]))
        case .demo:
            demoStarted = true
            demoWaiters.forEach { $0.resume() }
            demoWaiters.removeAll()
            await withCheckedContinuation { demoRelease = $0 }
            return .success(requestID: "test", body: .demoStatus("{\"runs\":[]}"))
        case .resetLocalData:
            resetStarted = true
            resetWaiters.forEach { $0.resume() }
            resetWaiters.removeAll()
            await withCheckedContinuation { resetRelease = $0 }
            return .success(requestID: "test", body: .resetAcknowledged)
        default:
            return .success(requestID: "test", body: .subscribed)
        }
    }

    func waitForDemo() async {
        guard !demoStarted else { return }
        await withCheckedContinuation { demoWaiters.append($0) }
    }

    func releaseDemo() {
        demoRelease?.resume()
        demoRelease = nil
    }

    func waitForReset() async {
        guard !resetStarted else { return }
        await withCheckedContinuation { resetWaiters.append($0) }
    }

    func releaseReset() {
        resetRelease?.resume()
        resetRelease = nil
    }

    nonisolated func events() -> AsyncThrowingStream<WireEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

private struct DemoPayload: Encodable {
    let runs: [DemoRunPayload]
}

private struct DemoRunPayload: Encodable {
    let runID: RunID
    let fixtureProcessIdentities: [ProcessIdentity]
    let ports: [UInt16]
    let worktreePaths: [String]
}

private actor DemoStatusClient: DaemonClientProtocol {
    private let status: String
    private(set) var demoRequests: [DemoCommand] = []

    init(status: String) { self.status = status }

    func send(_ body: RequestBody) async throws -> WireResponse {
        switch body {
        case .demo(let command):
            demoRequests.append(command)
            return .success(requestID: "test", body: .demoStatus(status))
        case .snapshot:
            return .success(requestID: "test", body: .snapshot(.fixture()))
        case .listReceipts:
            return .success(requestID: "test", body: .receipts([]))
        default:
            return .success(requestID: "test", body: .subscribed)
        }
    }

    nonisolated func events() -> AsyncThrowingStream<WireEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

private actor ResetClient: DaemonClientProtocol {
    let initialSnapshot = RuntimeSnapshot.fixture(
        id: "before-reset",
        runs: [.fixture(id: "run-1", displayName: "Agent")]
    )
    private var didReset = false
    private(set) var requests: [RequestBody] = []

    func send(_ body: RequestBody) async throws -> WireResponse {
        requests.append(body)
        switch body {
        case .snapshot:
            let snapshot = didReset ? RuntimeSnapshot.fixture(id: "after-reset") : initialSnapshot
            return .success(requestID: "test", body: .snapshot(snapshot))
        case .listReceipts:
            return .success(requestID: "test", body: .receipts([]))
        case .resetLocalData:
            didReset = true
            return .success(requestID: "test", body: .resetAcknowledged)
        default:
            return .success(requestID: "test", body: .subscribed)
        }
    }

    nonisolated func events() -> AsyncThrowingStream<WireEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}
