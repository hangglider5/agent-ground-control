import AppKit
import Foundation
import GroundControlModel
import LocalProtocol
import Testing

@testable import GroundControlUI
@testable import SystemSupport

@MainActor
struct AppModelTests {
    @Test
    func daemonUnavailableUsesStableHumanConnectionReason() async {
        let model = AppModel(
            client: DaemonUnavailableClient(),
            startsImmediately: false
        )

        await model.refresh()

        #expect(model.connectionState == .disconnected(reason: "Daemon unavailable"))
    }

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
        model.inspectFinding(finding)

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
    func quitUsesInjectedApplicationTerminationHandler() {
        _ = NSApplication.shared
        let model = AppModel(
            client: FakeDaemonClient(snapshot: .fixture()),
            startsImmediately: false
        )
        var quitRequested = false
        let controller = MenuBarController(model: model) {
            quitRequested = true
        }

        controller.quit()

        #expect(quitRequested)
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

    @Test
    func refreshRequestedDuringInflightReadRunsAgainWithLatestSnapshot() async {
        let first = RuntimeSnapshot.fixture(
            id: "snapshot-1",
            runs: [.fixture(id: "run-1", displayName: "First")]
        )
        let second = RuntimeSnapshot.fixture(
            id: "snapshot-2",
            runs: [.fixture(id: "run-2", displayName: "Second")]
        )
        let client = ControlledRefreshClient(snapshot: first)
        let model = AppModel(
            client: client,
            clock: TestClock(now: first.observedAt),
            startsImmediately: false
        )

        let initialRefresh = Task { await model.refresh() }
        await client.waitForSnapshotRequests(1)
        await client.replaceSnapshot(second)

        await model.refresh()
        await client.releaseFirstSnapshotRequest()
        await initialRefresh.value

        #expect(await client.snapshotRequests == 2)
        #expect(model.snapshot?.id == second.id)
        #expect(model.runs.map(\.id) == second.runs.map(\.id))
    }

    @Test
    func startupWaitsForSubscriptionReadinessThenReadsSnapshotPublishedDuringHandshake() async {
        let first = RuntimeSnapshot.fixture(
            id: "snapshot-0",
            runs: [.fixture(id: "run-0", displayName: "Before subscription")]
        )
        let second = RuntimeSnapshot.fixture(
            id: "snapshot-1",
            runs: [.fixture(id: "run-1", displayName: "During subscription")]
        )
        let client = SubscriptionReadyClient(snapshot: first)
        let model = AppModel(
            client: client,
            clock: TestClock(now: first.observedAt)
        )

        for _ in 0..<100 where await !client.subscriptionStarted {
            await Task.yield()
        }
        #expect(await client.subscriptionStarted)
        #expect(await client.snapshotRequests == 0)

        await client.publishWithoutReplay(second)
        await client.completeSubscription()

        for _ in 0..<100 where model.snapshot?.id != second.id {
            await Task.yield()
        }
        #expect(model.snapshot?.id == second.id)
        #expect(model.runs.map(\.id) == second.runs.map(\.id))
    }

    @Test
    func releasingModelTerminatesEventStreamWithoutExplicitStop() async {
        let snapshot = RuntimeSnapshot.fixture(id: "lifecycle")
        let client = LifecycleClient(snapshot: snapshot)
        var model: AppModel? = AppModel(
            client: client,
            clock: TestClock(now: snapshot.observedAt)
        )
        weak let weakModel = model

        for _ in 0..<100 where client.subscriptionCount == 0 {
            await Task.yield()
        }
        #expect(client.subscriptionCount == 1)

        model = nil
        for _ in 0..<100 where weakModel != nil || client.terminationCount == 0 {
            await Task.yield()
        }

        #expect(weakModel == nil)
        #expect(client.terminationCount == 1)
    }

    @Test
    func stopIsIdempotentAndTerminatesActiveEventStreamOnce() async {
        let snapshot = RuntimeSnapshot.fixture(id: "stopped")
        let client = LifecycleClient(snapshot: snapshot)
        let model = AppModel(
            client: client,
            clock: TestClock(now: snapshot.observedAt)
        )

        for _ in 0..<100 where client.subscriptionCount == 0 {
            await Task.yield()
        }
        model.stop()
        model.stop()
        for _ in 0..<100 where client.terminationCount == 0 {
            await Task.yield()
        }

        #expect(client.subscriptionCount == 1)
        #expect(client.terminationCount == 1)
    }

    @Test
    func stopRejectsSnapshotResultThatWasBlockedBeforeStop() async {
        let snapshot = RuntimeSnapshot.fixture(
            id: "blocked-before-stop",
            runs: [.fixture(id: "run-1", displayName: "Must not publish")]
        )
        let clock = TestClock(now: snapshot.observedAt)
        let client = ControlledRefreshClient(snapshot: snapshot)
        let model = AppModel(
            client: client,
            clock: clock,
            startsImmediately: false
        )
        let refresh = Task { await model.refresh() }
        await client.waitForSnapshotRequests(1)

        model.stop()
        await client.releaseFirstSnapshotRequest()
        await refresh.value

        #expect(model.snapshot == nil)
        #expect(model.receipts.isEmpty)
        #expect(model.connectionState == .connecting)
        #expect(clock.pendingSleeperCount == 0)
    }

    @Test
    func findingForCurrentRunAtomicallyLeavesAllFindingsForRunRoute() async {
        let run = AgentRun.fixture(id: "run-1", displayName: "Run 1")
        let finding = Finding.fixture(id: "finding-1", runIDs: [run.id])
        let snapshot = RuntimeSnapshot.fixture(runs: [run], findings: [finding])
        let model = AppModel(
            client: FakeDaemonClient(snapshot: snapshot),
            clock: TestClock(now: snapshot.observedAt),
            startsImmediately: false
        )
        await model.refresh()
        model.navigate(to: .run(run.id))
        model.navigate(to: .findings)

        model.inspectFinding(finding)

        #expect(model.inspectorRoute == .run(run.id))
        #expect(model.presentedFindingID == finding.id)
    }

    @Test
    func findingWithoutRunOpensVisibleDetailRouteWithCanonicalEvidence() async {
        let evidence = EvidenceReference(
            source: "worktree_path",
            key: "/Users/example/project/.worktrees/no-run",
            confidence: .verified,
            observedAt: Date(timeIntervalSince1970: 100)
        )
        let finding = Finding.fixture(
            id: "finding-without-run",
            evidence: [evidence]
        )
        let snapshot = RuntimeSnapshot.fixture(findings: [finding])
        let model = AppModel(
            client: FakeDaemonClient(snapshot: snapshot),
            clock: TestClock(now: snapshot.observedAt),
            startsImmediately: false
        )
        await model.refresh()

        model.inspectFinding(finding)

        #expect(model.inspectorRoute == .finding(finding.id))
        #expect(model.presentedFindingID == finding.id)
        let detail = model.findingDetailPresentation(for: finding.id)
        #expect(detail?.title == "Orphan Process Tree")
        #expect(
            detail?.evidence == [
                EvidencePresentation(
                    title: "Worktree path",
                    value: "…/project/.worktrees/no-run",
                    confidenceLabel: "Verified confidence"
                )
            ]
        )
    }

    @Test
    func sidebarRunSwitchClearsFindingFromPreviousRouteContext() async {
        let first = AgentRun.fixture(id: "run-1", displayName: "Run 1")
        let second = AgentRun.fixture(id: "run-2", displayName: "Run 2")
        let finding = Finding.fixture(id: "finding-1", runIDs: [first.id])
        let snapshot = RuntimeSnapshot.fixture(
            runs: [first, second],
            findings: [finding]
        )
        let model = AppModel(
            client: FakeDaemonClient(snapshot: snapshot),
            clock: TestClock(now: snapshot.observedAt),
            startsImmediately: false
        )
        await model.refresh()
        model.inspectFinding(finding)

        model.navigate(to: .run(second.id))

        #expect(model.inspectorRoute == .run(second.id))
        #expect(model.presentedFindingID == nil)
    }

    @Test
    func evidencePresentationUsesFriendlyFieldsAndAbbreviatesPaths() {
        let observedAt = Date(timeIntervalSince1970: 100)
        let worktree = AppModel.evidencePresentation(
            for: EvidenceReference(
                source: "worktree_path",
                key: "/Users/example/CodexProjects/agent-ground-control/.worktrees/mvp",
                confidence: .heuristic,
                observedAt: observedAt
            )
        )
        let process = AppModel.evidencePresentation(
            for: EvidenceReference(
                source: "process_identity",
                key: "501:42:50000000:/usr/bin/example",
                confidence: .verified,
                observedAt: observedAt
            )
        )
        let parent = AppModel.evidencePresentation(
            for: EvidenceReference(
                source: "process_parent",
                key: "42->1",
                confidence: .verified,
                observedAt: observedAt
            )
        )

        #expect(worktree.title == "Worktree path")
        #expect(worktree.value == "…/agent-ground-control/.worktrees/mvp")
        #expect(!worktree.value.hasPrefix("/"))
        #expect(process.title == "Process identity")
        #expect(process.value == "PID 42 · example")
        #expect(parent.title == "Parent process")
        #expect(parent.value == "PID 42 → parent PID 1")
    }

    @Test
    func updatedDescriptionDoesNotAppendAgoToJustNow() {
        #expect(AppModel.updatedDescription(age: nil) == "Never updated")
        #expect(AppModel.updatedDescription(age: 0) == "Updated just now")
        #expect(AppModel.updatedDescription(age: 12) == "Updated 12s ago")
        #expect(AppModel.updatedDescription(age: 120) == "Updated 2m ago")
    }

    @Test
    func actionBarStacksWhenLabelsDoNotFitAvailableWidth() {
        #expect(
            AdaptiveActionLayout.arrangement(
                availableWidth: 640,
                itemWidths: [210, 190, 165, 150],
                spacing: 12
            ) == .stacked
        )
        #expect(
            AdaptiveActionLayout.arrangement(
                availableWidth: 880,
                itemWidths: [210, 190, 165, 150],
                spacing: 12
            ) == .horizontal
        )
    }
}

private actor ControlledRefreshClient: DaemonClientProtocol {
    private var snapshot: RuntimeSnapshot
    private var snapshotRequestCount = 0
    private var firstSnapshotRelease: CheckedContinuation<Void, Never>?
    private var requestWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    init(snapshot: RuntimeSnapshot) {
        self.snapshot = snapshot
    }

    var snapshotRequests: Int { snapshotRequestCount }

    func send(_ body: RequestBody) async throws -> WireResponse {
        switch body {
        case .snapshot:
            snapshotRequestCount += 1
            let responseSnapshot = snapshot
            resumeSatisfiedWaiters()
            if snapshotRequestCount == 1 {
                await withCheckedContinuation { continuation in
                    firstSnapshotRelease = continuation
                }
            }
            return .success(requestID: "test", body: .snapshot(responseSnapshot))
        case .listReceipts:
            return .success(requestID: "test", body: .receipts([]))
        default:
            return .success(requestID: "test", body: .subscribed)
        }
    }

    nonisolated func events() -> AsyncThrowingStream<WireEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.finish()
        }
    }

    func waitForSnapshotRequests(_ count: Int) async {
        guard snapshotRequestCount < count else { return }
        await withCheckedContinuation { continuation in
            requestWaiters.append((count, continuation))
        }
    }

    func replaceSnapshot(_ snapshot: RuntimeSnapshot) {
        self.snapshot = snapshot
    }

    func releaseFirstSnapshotRequest() {
        firstSnapshotRelease?.resume()
        firstSnapshotRelease = nil
    }

    private func resumeSatisfiedWaiters() {
        let ready = requestWaiters.filter { $0.count <= snapshotRequestCount }
        requestWaiters.removeAll { $0.count <= snapshotRequestCount }
        ready.forEach { $0.continuation.resume() }
    }
}

private actor SubscriptionReadyClient: DaemonClientProtocol {
    private var snapshot: RuntimeSnapshot
    private var snapshotRequestCount = 0
    private var hasStartedSubscription = false
    private var isSubscriptionReady = false
    private var readinessContinuation: CheckedContinuation<Void, Never>?
    private var eventContinuation: AsyncThrowingStream<WireEvent, Error>.Continuation?

    init(snapshot: RuntimeSnapshot) {
        self.snapshot = snapshot
    }

    var subscriptionStarted: Bool { hasStartedSubscription }
    var snapshotRequests: Int { snapshotRequestCount }

    func send(_ body: RequestBody) async throws -> WireResponse {
        switch body {
        case .snapshot:
            snapshotRequestCount += 1
            return .success(requestID: "test", body: .snapshot(snapshot))
        case .listReceipts:
            return .success(requestID: "test", body: .receipts([]))
        default:
            return .success(requestID: "test", body: .subscribed)
        }
    }

    nonisolated func events() -> AsyncThrowingStream<WireEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.finish()
        }
    }

    func subscribedEvents() async throws -> AsyncThrowingStream<WireEvent, Error> {
        hasStartedSubscription = true
        if !isSubscriptionReady {
            await withCheckedContinuation { continuation in
                readinessContinuation = continuation
            }
        }
        let pair = AsyncThrowingStream<WireEvent, Error>.makeStream()
        eventContinuation = pair.continuation
        return pair.stream
    }

    func publishWithoutReplay(_ snapshot: RuntimeSnapshot) {
        self.snapshot = snapshot
    }

    func completeSubscription() {
        isSubscriptionReady = true
        readinessContinuation?.resume()
        readinessContinuation = nil
    }
}

private final class LifecycleClient: DaemonClientProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private let snapshot: RuntimeSnapshot
    private var subscriptions = 0
    private var terminations = 0

    init(snapshot: RuntimeSnapshot) {
        self.snapshot = snapshot
    }

    var subscriptionCount: Int { lock.withLock { subscriptions } }
    var terminationCount: Int { lock.withLock { terminations } }

    func send(_ body: RequestBody) async throws -> WireResponse {
        switch body {
        case .snapshot:
            .success(requestID: "test", body: .snapshot(snapshot))
        case .listReceipts:
            .success(requestID: "test", body: .receipts([]))
        default:
            .success(requestID: "test", body: .subscribed)
        }
    }

    func events() -> AsyncThrowingStream<WireEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.finish()
        }
    }

    func subscribedEvents() async throws -> AsyncThrowingStream<WireEvent, Error> {
        lock.withLock { subscriptions += 1 }
        return AsyncThrowingStream { continuation in
            continuation.onTermination = { [weak self] _ in
                self?.lock.withLock {
                    self?.terminations += 1
                }
            }
        }
    }
}

private struct DaemonUnavailableClient: DaemonClientProtocol {
    func send(_ body: RequestBody) async throws -> WireResponse {
        throw UnixSocketError.daemonUnavailable
    }

    func events() -> AsyncThrowingStream<WireEvent, Error> {
        AsyncThrowingStream { $0.finish() }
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
        id: String = "snapshot",
        observedAt: Date = Date(timeIntervalSince1970: 100),
        runs: [AgentRun] = [],
        resources: [Resource] = [],
        edges: [OwnershipEdge] = [],
        findings: [Finding] = []
    ) -> RuntimeSnapshot {
        RuntimeSnapshot(
            id: SnapshotID(id),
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
        runIDs: [RunID] = [],
        evidence: [EvidenceReference] = []
    ) -> Finding {
        Finding(
            id: FindingID(id),
            kind: .orphanProcessTree,
            severity: .warning,
            actionability: actionability,
            runIDs: runIDs,
            resourceIDs: [],
            ruleVersion: "1",
            evidence: evidence,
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
