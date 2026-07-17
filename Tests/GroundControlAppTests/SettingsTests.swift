import Foundation
import GroundControlModel
import LocalProtocol
import SystemSupport
import Testing

@testable import GroundControlUI

@MainActor
struct SettingsTests {
    @Test
    func resetRequiresExactConfirmationPhrase() {
        let snapshot = RuntimeSnapshot.fixture()
        let model = AppModel(
            client: FakeDaemonClient(snapshot: snapshot),
            clock: TestClock(now: snapshot.observedAt),
            startsImmediately: false
        )

        #expect(!model.canResetLocalData(typedPhrase: "reset"))
        #expect(!model.canResetLocalData(typedPhrase: "RESET LOCAL DATA "))
        #expect(!model.canResetLocalData(typedPhrase: "RESET LOCAL DATA"))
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
