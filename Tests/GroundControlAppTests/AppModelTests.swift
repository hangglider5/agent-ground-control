import AppKit
import Foundation
import GroundControlModel
import LocalProtocol
import SystemSupport
import Testing

@testable import GroundControlUI

@MainActor
struct AppModelTests {
    @Test
    func refreshProjectsRunsAndFindingsWithoutDiscardingCanonicalResources() async {
        let snapshot = RuntimeSnapshot.fixture(
            runs: [.fixture(id: "run-1", displayName: "Hermes research")],
            resources: [.fixtureProcess(id: "process-1")],
            edges: [.fixture(runID: "run-1", resourceID: "process-1")],
            findings: [.fixture(id: "finding-1")]
        )
        let client = FakeDaemonClient(snapshot: snapshot)
        let model = AppModel(
            client: client,
            clock: TestClock(now: snapshot.observedAt),
            startsImmediately: false
        )

        await model.refresh()

        #expect(model.runs.map(\.id) == [RunID("run-1")])
        #expect(model.resources.map(\.id) == [ResourceID("process-1")])
        #expect(model.edges.map(\.resourceID) == [ResourceID("process-1")])
        #expect(model.findings.map(\.id) == [FindingID("finding-1")])
        #expect(model.connectionState == .connected)
    }

    @Test
    func unknownRunHasAccessibleStateCopy() async {
        let run = AgentRun.fixture(
            id: "run-unknown",
            displayName: "Hermes research",
            state: .unknown
        )
        let snapshot = RuntimeSnapshot.fixture(runs: [run])
        let model = AppModel(
            client: FakeDaemonClient(snapshot: snapshot),
            clock: TestClock(now: snapshot.observedAt),
            startsImmediately: false
        )
        await model.refresh()

        #expect(
            model.accessibilitySummary(for: run)
                == "Hermes research, state Unknown, cleanup unavailable"
        )
    }

    @Test
    func copiedCommandsQuoteEachIdentifierAsOneShellArgument() {
        #expect(
            AppModel.inspectCommand(for: RunID("run id'42"))
                == "agentctl runs inspect 'run id'\\''42'"
        )
        #expect(
            AppModel.cleanupCommand(for: FindingID("finding; rm -rf /"))
                == "agentctl cleanup 'finding; rm -rf /' --dry-run"
        )
    }

    @Test
    func resourceProjectionPreservesCanonicalEdgeOrderAndConfidence() async {
        let run = AgentRun.fixture(
            id: "run-1",
            displayName: "Hermes research",
            resourceIDs: [ResourceID("port-1"), ResourceID("process-1")]
        )
        let process = Resource.fixtureProcess(id: "process-1")
        let port = Resource.port(
            PortResource(
                id: ResourceID("port-1"),
                transport: "tcp",
                localAddress: "127.0.0.1",
                port: 9222,
                ownerProcessID: ResourceID("process-1")
            )
        )
        let edges = [
            OwnershipEdge(
                runID: run.id,
                resourceID: process.id,
                kind: "child link",
                confidence: .unknown,
                evidence: []
            ),
            OwnershipEdge(
                runID: run.id,
                resourceID: port.id,
                kind: "listen",
                confidence: .heuristic,
                evidence: []
            ),
        ]
        let snapshot = RuntimeSnapshot.fixture(
            runs: [run],
            resources: [port, process],
            edges: edges
        )
        let model = AppModel(
            client: FakeDaemonClient(snapshot: snapshot),
            clock: TestClock(now: snapshot.observedAt),
            startsImmediately: false
        )
        await model.refresh()

        let nodes = model.resourceGraphNodes(for: run)

        #expect(nodes.map(\.resource.id) == snapshot.edges.map(\.resourceID))
        #expect(nodes.map(\.confidenceLabel) == ["Heuristic confidence", "Unknown confidence"])
        #expect(
            nodes.map(\.accessibilityDescription)
                == [
                    "Port 9222, listen, Heuristic confidence",
                    "Process example, child link, Unknown confidence",
                ]
        )
    }

    @Test
    func dismissSendsDaemonRequestWithoutLocallyRemovingEvidence() async {
        let finding = Finding.fixture(id: "finding-1")
        let snapshot = RuntimeSnapshot.fixture(findings: [finding])
        let client = FakeDaemonClient(snapshot: snapshot)
        let model = AppModel(
            client: client,
            clock: TestClock(now: snapshot.observedAt),
            startsImmediately: false
        )
        await model.refresh()
        model.presentedFindingID = finding.id

        await model.dismissPresentedFinding()

        #expect(client.requestedBodies().contains(.dismissFinding(finding.id)))
        #expect(model.findings.contains(where: { $0.id == finding.id }))
    }

    @Test
    func inspectorWindowControllerIsReusedAfterClose() async {
        _ = NSApplication.shared
        let snapshot = RuntimeSnapshot.fixture(
            runs: [.fixture(id: "run-1", displayName: "Hermes research")]
        )
        let model = AppModel(
            client: FakeDaemonClient(snapshot: snapshot),
            clock: TestClock(now: snapshot.observedAt),
            startsImmediately: false
        )
        await model.refresh()
        let controller = MenuBarController(model: model)

        controller.showInspector(runID: RunID("run-1"))
        let firstIdentity = controller.inspectorWindowIdentity
        controller.closeInspector()
        controller.showInspector(runID: RunID("run-1"))

        #expect(firstIdentity != nil)
        #expect(controller.inspectorWindowIdentity == firstIdentity)
        controller.closeInspector()
    }

    @Test
    func popoverRunPreviewIsBoundedSoAttentionRemainsVisible() async {
        let runs = (0..<6).map {
            AgentRun.fixture(id: "run-\($0)", displayName: "Run \($0)")
        }
        let snapshot = RuntimeSnapshot.fixture(runs: runs)
        let model = AppModel(
            client: FakeDaemonClient(snapshot: snapshot),
            clock: TestClock(now: snapshot.observedAt),
            startsImmediately: false
        )
        await model.refresh()

        #expect(model.popoverRuns.map(\.id) == Array(model.runs.prefix(4)).map(\.id))
        #expect(model.hiddenPopoverRunCount == 2)
    }

    @Test
    func selectingRunDirectlyClearsFindingFromPreviousContext() async {
        let finding = Finding.fixture(id: "finding-1")
        let snapshot = RuntimeSnapshot.fixture(
            runs: [
                .fixture(id: "run-1", displayName: "Run 1"),
                .fixture(id: "run-2", displayName: "Run 2"),
            ],
            findings: [finding]
        )
        let model = AppModel(
            client: FakeDaemonClient(snapshot: snapshot),
            clock: TestClock(now: snapshot.observedAt),
            startsImmediately: false
        )
        await model.refresh()
        model.selectRun(RunID("run-1"), presenting: finding.id)

        model.selectRun(RunID("run-2"))

        #expect(model.selectedRunID == RunID("run-2"))
        #expect(model.presentedFindingID == nil)
    }
}

final class FakeDaemonClient: DaemonClientProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var currentSnapshot: RuntimeSnapshot
    private var currentReceipts: [ActionReceipt]
    private var sentBodies: [RequestBody] = []

    init(snapshot: RuntimeSnapshot, receipts: [ActionReceipt] = []) {
        currentSnapshot = snapshot
        currentReceipts = receipts
    }

    func send(_ body: RequestBody) async throws -> WireResponse {
        lock.withLock { sentBodies.append(body) }
        let snapshot = lock.withLock { currentSnapshot }
        let responseBody: ResponseBody
        switch body {
        case .status:
            responseBody = .status(
                DaemonStatus(
                    connected: true,
                    snapshotID: snapshot.id,
                    observedAt: snapshot.observedAt,
                    readOnlyReason: nil
                )
            )
        case .listRuns:
            responseBody = .runs(snapshot.runs)
        case .snapshot:
            responseBody = .snapshot(snapshot)
        case .listFindings:
            responseBody = .findings(snapshot.findings)
        case .listReceipts:
            responseBody = .receipts(lock.withLock { currentReceipts })
        case .dismissFinding(let id):
            responseBody = .findingDismissed(id)
        case .planCleanup(let id):
            let plan = ActionPlan(
                id: ActionPlanID("plan"),
                snapshotID: snapshot.id,
                findingID: id,
                createdAt: snapshot.observedAt,
                expiresAt: snapshot.observedAt.addingTimeInterval(30),
                operations: [],
                blockers: [],
                affectedRunIDs: [],
                affectedResourceIDs: []
            )
            responseBody = .plan(PlanEnvelope(plan: plan, confirmationToken: nil))
        default:
            responseBody = .subscribed
        }
        return .success(requestID: "test", body: responseBody)
    }

    func events() -> AsyncThrowingStream<WireEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.finish()
        }
    }

    func requestedBodies() -> [RequestBody] {
        lock.withLock { sentBodies }
    }
}

extension RuntimeSnapshot {
    static func fixture(
        observedAt: Date = Date(timeIntervalSince1970: 100),
        runs: [AgentRun] = [],
        resources: [Resource] = [],
        edges: [OwnershipEdge] = [],
        findings: [Finding] = []
    ) -> RuntimeSnapshot {
        RuntimeSnapshot(
            id: SnapshotID("snapshot"),
            observedAt: observedAt,
            runs: runs,
            resources: resources,
            edges: edges,
            findings: findings,
            capabilityErrors: [],
            adapterMetadata: []
        )
    }
}

extension AgentRun {
    static func fixture(
        id: String,
        displayName: String,
        state: RunState = .active,
        resourceIDs: [ResourceID] = []
    ) -> AgentRun {
        AgentRun(
            id: RunID(id),
            agentKind: .hermes,
            externalID: nil,
            displayName: displayName,
            lifecycle: .live,
            state: state,
            startedAt: Date(timeIntervalSince1970: 50),
            lastObservedAt: Date(timeIntervalSince1970: 100),
            workingDirectory: "/tmp/research",
            resourceIDs: resourceIDs,
            findingIDs: [],
            capability: .available
        )
    }
}

extension Finding {
    static func fixture(
        id: String,
        actionability: FindingActionability = .eligible,
        dismissed: Bool = false,
        runIDs: [RunID] = []
    ) -> Finding {
        Finding(
            id: FindingID(id),
            kind: .orphanProcessTree,
            severity: .warning,
            actionability: actionability,
            runIDs: runIDs,
            resourceIDs: [],
            ruleVersion: "1",
            evidence: [],
            firstObservedAt: Date(timeIntervalSince1970: 90),
            lastObservedAt: Date(timeIntervalSince1970: 100),
            dismissed: dismissed
        )
    }
}

extension Resource {
    static func fixtureProcess(id: String) -> Resource {
        .process(
            ProcessResource(
                id: ResourceID(id),
                identity: ProcessIdentity(
                    uid: 501,
                    pid: 42,
                    startedAt: Date(timeIntervalSince1970: 50),
                    executablePath: "/usr/bin/example"
                ),
                parentPID: 1,
                commandName: "example",
                cpuPercent: 1,
                residentBytes: 1024,
                workingDirectory: "/tmp"
            )
        )
    }
}

extension OwnershipEdge {
    static func fixture(runID: String, resourceID: String) -> OwnershipEdge {
        OwnershipEdge(
            runID: RunID(runID),
            resourceID: ResourceID(resourceID),
            kind: "process",
            confidence: .verified,
            evidence: []
        )
    }
}
