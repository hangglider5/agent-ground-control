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
