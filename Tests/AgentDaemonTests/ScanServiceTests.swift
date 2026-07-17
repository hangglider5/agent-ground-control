import Darwin
import Foundation
import GroundControlModel
import LocalProtocol
import OwnershipGraph
import Persistence
import RuleEngine
import RuntimeObserver
import SystemSupport
import XCTest

@testable import AgentAdapters
@testable import AgentDaemonCore

final class ScanServiceTests: XCTestCase {
    func testAdaptersMergeReducedIdentitiesAndMetadataWithoutPromotingGenericLifecycle() async throws {
        let observedAt = Date(timeIntervalSince1970: 1_000)
        let genericIdentity = ProcessIdentity(
            uid: 501,
            pid: 41,
            startedAt: Date(timeIntervalSince1970: 900),
            executablePath: "/opt/agc/codex"
        )
        let openClawIdentity = ProcessIdentity(
            uid: 501,
            pid: 42,
            startedAt: Date(timeIntervalSince1970: 901),
            executablePath: "/opt/agc/openclaw"
        )
        let batch = ObservationBatch(
            observedAt: observedAt,
            processes: [
                processObservation(genericIdentity, resourceID: "observed:codex", name: "codex"),
                processObservation(openClawIdentity, resourceID: "observed:openclaw", name: "openclaw"),
            ],
            ports: [],
            services: [],
            worktrees: [],
            identities: [],
            capabilityErrors: []
        )
        let openClawObservation = AgentIdentityObservation(
            agentKind: .openClaw,
            externalID: "personal",
            displayName: "OpenClaw · personal",
            lifecycle: .live,
            rootProcessIdentity: openClawIdentity,
            workingDirectory: nil,
            evidence: [
                EvidenceReference(
                    source: "openclaw_status",
                    key: "pid:42",
                    confidence: .verified,
                    observedAt: observedAt
                )
            ]
        )
        let adapters = FixedAdapterCoordinator([
            AdapterProbeResult(
                adapter: .codex,
                capability: .unavailable(reason: "codex_observer_protocol_unsupported"),
                identities: [],
                detectedVersion: nil
            ),
            AdapterProbeResult(
                adapter: .openClaw,
                capability: .available,
                identities: [openClawObservation],
                detectedVersion: "2026.7.16"
            ),
            AdapterProbeResult(
                adapter: .hermes,
                capability: .degraded(reason: "adapter_probe_timed_out"),
                identities: [],
                detectedVersion: nil
            ),
        ])
        let store = FakeStore(failure: nil, order: OrderRecorder())
        let coordinator = ScanCoordinator(
            scanner: FixedBatchScanner(batch),
            adapterCoordinator: adapters,
            graphBuilder: GraphBuilder(),
            ruleEvaluator: RuleEngine.default,
            store: store,
            clock: TestClock(now: observedAt),
            eventPublisher: { _ in }
        )

        let snapshot = try await coordinator.scanNow(reason: .manual)
        XCTAssertEqual(snapshot.adapterMetadata.map(\.kind), [.codex, .hermes, .openClaw])
        XCTAssertEqual(
            snapshot.capabilityErrors.map(\.capability),
            ["adapter.codex", "adapter.hermes"]
        )
        XCTAssertEqual(snapshot.runs.first(where: { $0.agentKind == .openClaw })?.externalID, "personal")
        let generic = try XCTUnwrap(snapshot.runs.first(where: { $0.agentKind == .generic }))
        XCTAssertEqual(generic.lifecycle, .live)
        XCTAssertNotEqual(generic.state, .orphaned)
    }

    func testDaemonDataDirectoryCanonicalizesThePrivateTmpAlias() throws {
        let requested = URL(
            fileURLWithPath: "/tmp/agc-daemon-path-\(UUID().uuidString)",
            isDirectory: true
        )
        let paths = try AgentDaemonPaths.dataDirectory(requested)
        defer { try? FileManager.default.removeItem(at: paths.databaseURL.deletingLastPathComponent()) }
        XCTAssertTrue(paths.databaseURL.path.hasPrefix("/private/tmp/"))
        XCTAssertNoThrow(try GroundControlStore(paths: paths))
    }

    func testDaemonDataDirectoryDoesNotCanonicalizeAnArbitrarySymlinkEscape() throws {
        let suffix = UUID().uuidString
        let outside = URL(fileURLWithPath: "/private/tmp/agc-outside-\(suffix)", isDirectory: true)
        let link = URL(fileURLWithPath: "/private/tmp/agc-link-\(suffix)", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        defer {
            try? FileManager.default.removeItem(at: link)
            try? FileManager.default.removeItem(at: outside)
        }

        let requested = URL(fileURLWithPath: "/tmp/\(link.lastPathComponent)", isDirectory: true)
        let paths = try AgentDaemonPaths.dataDirectory(requested)
        XCTAssertThrowsError(try GroundControlStore(paths: paths)) { error in
            XCTAssertEqual(error as? PersistenceError, .untrustedStorage)
        }
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: outside.appendingPathComponent("ground-control.sqlite3").path
            )
        )
    }

    func testProtocolMismatchReturnsTypedFailureWithoutScanning() async throws {
        let harness = Harness()
        let service = harness.service()
        let response = await service.handle(
            WireRequest(protocolVersion: 2, requestID: "r", body: .status)
        )
        XCTAssertEqual(response.failure?.code, .protocolMismatch)
        let scanCount = await harness.scanner.callCount
        XCTAssertEqual(scanCount, 0)
    }

    func testReadRequestsAreUnavailableBeforeFirstSuccessfulScanAndMutationsFailClosed() async throws {
        let harness = Harness()
        let service = harness.service()
        let unavailable = await service.handle(
            WireRequest(requestID: "runs", body: .listRuns)
        )
        XCTAssertEqual(unavailable.failure?.code, .daemonUnavailable)

        let blocked = await service.handle(
            WireRequest(requestID: "mutate", body: .dismissFinding(FindingID("finding:x")))
        )
        XCTAssertEqual(blocked.failure?.code, .planBlocked)

        let status = await service.handle(WireRequest(requestID: "status", body: .status))
        XCTAssertEqual(status.body, ResponseBody.status(.empty))
    }

    func testSuccessfulScanPersistsBeforePublishingAndServiceReturnsSortedReads() async throws {
        let snapshotRun = makeRun(id: "run:b")
        let harness = Harness(graphRuns: [snapshotRun])
        let service = harness.service()
        let snapshot = try await service.scanNow(reason: .manual)
        let order = await harness.order.values
        XCTAssertEqual(order, ["save:\(snapshot.id.rawValue)", "publish:\(snapshot.id.rawValue)"])

        let response = await service.handle(WireRequest(requestID: "runs", body: .listRuns))
        XCTAssertEqual(response.body, ResponseBody.runs([snapshotRun]))
        let fullSnapshot = await service.handle(
            WireRequest(requestID: "snapshot", body: .snapshot)
        )
        XCTAssertEqual(fullSnapshot.body, ResponseBody.snapshot(snapshot))
        let inspect = await service.handle(
            WireRequest(requestID: "inspect", body: .inspectRun(snapshotRun.id))
        )
        XCTAssertEqual(inspect.body, ResponseBody.run(snapshotRun))
    }

    func testPersistenceFailurePublishesNoSnapshotEvent() async throws {
        let harness = Harness(storeFailure: TestFailure.expected)
        let service = harness.service()
        do {
            _ = try await service.scanNow(reason: .manual)
            XCTFail("Expected persistence failure")
        } catch {}
        let order = await harness.order.values
        XCTAssertEqual(order, [])
        let response = await service.handle(WireRequest(requestID: "runs", body: .listRuns))
        XCTAssertEqual(response.failure?.code, .daemonUnavailable)
    }

    func testOverlappingPeriodicScansCoalesceAndExplicitCleanupWaitsThenRunsFresh() async throws {
        let scanner = GatedScanner()
        let harness = Harness(scanner: scanner)
        let coordinator = harness.coordinator()

        let first = Task { try await coordinator.scanNow(reason: .periodic) }
        try await waitUntil { await scanner.callCount == 1 }
        let overlapping = Task { try await coordinator.scanNow(reason: .periodic) }
        try await Task.sleep(for: .milliseconds(20))
        var callCount = await scanner.callCount
        XCTAssertEqual(callCount, 1)

        let cleanup = Task { try await coordinator.scanNow(reason: .confirmation) }
        try await Task.sleep(for: .milliseconds(20))
        callCount = await scanner.callCount
        XCTAssertEqual(callCount, 1)
        await scanner.resumeNext(at: Date(timeIntervalSince1970: 10))
        _ = try await first.value
        _ = try await overlapping.value

        try await waitUntil { await scanner.callCount == 2 }
        await scanner.resumeNext(at: Date(timeIntervalSince1970: 20))
        _ = try await cleanup.value
        callCount = await scanner.callCount
        XCTAssertEqual(callCount, 2)
    }

    func testPeriodicScansCoalesceWhileLatestSnapshotReadIsSuspended() async throws {
        let store = GatedLatestStore()
        let scanner = ImmediateScanner()
        let coordinator = ScanCoordinator(
            scanner: scanner,
            graphBuilder: FakeGraphBuilder(runs: []),
            ruleEvaluator: FakeRuleEvaluator(),
            store: store,
            clock: TestClock(now: Date(timeIntervalSince1970: 100)),
            eventPublisher: { _ in }
        )

        let first = Task { try await coordinator.scanNow(reason: .periodic) }
        try await waitUntil { await store.latestSnapshotCallCount == 1 }
        let overlapping = Task { try await coordinator.scanNow(reason: .periodic) }
        try await Task.sleep(for: .milliseconds(20))
        let callsWhileSuspended = await store.latestSnapshotCallCount

        await store.resumeAll(with: nil)
        let firstSnapshot = try await first.value
        let overlappingSnapshot = try await overlapping.value
        let scannerCallCount = await scanner.callCount

        XCTAssertEqual(callsWhileSuspended, 1)
        XCTAssertEqual(firstSnapshot.id, overlappingSnapshot.id)
        XCTAssertEqual(scannerCallCount, 1)
    }

    func testPeriodicStopStartDoesNotLetCancelledGenerationStopReplacement() async throws {
        let clock = TestClock(now: Date(timeIntervalSince1970: 100))
        let harness = Harness(clock: clock)
        let coordinator = harness.coordinator()
        await coordinator.startPeriodicScan(interval: .seconds(2))
        await coordinator.stopPeriodicScan()
        await coordinator.startPeriodicScan(interval: .seconds(2))
        try await Task.sleep(for: .milliseconds(20))
        clock.advance(by: .seconds(2))
        try await waitUntil { await harness.scanner.callCount == 1 }
        await coordinator.stopPeriodicScan()
    }

    func testRuntimeCanStopAndRemoveSocketWhileInitialScanIsSuspended() async throws {
        let paths = try daemonTestPaths()
        let scanner = GatedScanner()
        let store = FakeStore(failure: nil, order: OrderRecorder())
        let clock = TestClock(now: Date(timeIntervalSince1970: 100))
        let coordinator = ScanCoordinator(
            scanner: scanner,
            graphBuilder: FakeGraphBuilder(runs: []),
            ruleEvaluator: FakeRuleEvaluator(),
            store: store,
            clock: clock,
            eventPublisher: { _ in }
        )
        let service = AgentDaemonService(
            scanCoordinator: coordinator,
            store: store,
            startupFailure: nil
        )
        let server = try DaemonServer(socketURL: paths.socketURL)
        let runtime = AgentDaemonRuntime(
            server: server,
            service: service,
            detachEvents: {}
        )
        let startCompleted = LockedFlag()
        let startTask = Task {
            try await runtime.start()
            startCompleted.set()
        }

        try await waitUntil { await scanner.callCount == 1 }
        try await waitUntil { startCompleted.value }
        let completedWhileScanWasGated = startCompleted.value

        await runtime.stop()
        let socketExistsAfterStop = FileManager.default.fileExists(atPath: paths.socketURL.path)
        await scanner.resumeNext(at: Date(timeIntervalSince1970: 101))
        try await startTask.value
        clock.advance(by: .seconds(2))
        try await Task.sleep(for: .milliseconds(20))
        let scanCountAfterStoppedStartupCompleted = await scanner.callCount
        if scanCountAfterStoppedStartupCompleted > 1 {
            await scanner.resumeNext(at: Date(timeIntervalSince1970: 102))
        }

        XCTAssertTrue(completedWhileScanWasGated)
        XCTAssertFalse(socketExistsAfterStop)
        XCTAssertEqual(scanCountAfterStoppedStartupCompleted, 1)
    }

    func testSignalWaiterLatchesSignalBeforeWaitBegins() async throws {
        let waiter = SignalWaiter(signalNumber: SIGUSR2)

        XCTAssertEqual(raise(SIGUSR2), 0)
        try await waitUntil { waiter.hasReceivedSignal }

        let waitCompleted = LockedFlag()
        let waitTask = Task {
            await waiter.waitForInterrupt()
            waitCompleted.set()
        }
        try await waitUntil { waitCompleted.value }
        await waitTask.value
    }

    func testPersistenceIntegrityAndFutureSchemaReasonsAreStableAndReadOnly() async throws {
        let integrity = Harness().service(startupFailure: PersistenceError.integrityFailed)
        let integrityStatus = await integrity.handle(
            WireRequest(requestID: "status", body: .status)
        )
        XCTAssertEqual(
            integrityStatus.body,
            ResponseBody.status(
                DaemonStatus(
                    connected: true,
                    snapshotID: nil,
                    observedAt: nil,
                    readOnlyReason: "persistence_integrity_failed"
                )
            )
        )
        let schema = Harness().service(
            startupFailure: PersistenceError.unsupportedSchema(found: 2, supported: 1)
        )
        let schemaStatus = await schema.handle(WireRequest(requestID: "status", body: .status))
        XCTAssertEqual(
            schemaStatus.body,
            ResponseBody.status(
                DaemonStatus(
                    connected: true,
                    snapshotID: nil,
                    observedAt: nil,
                    readOnlyReason: "persistence_schema_unsupported"
                )
            )
        )
    }

    func testReadOnlyDaemonExplicitResetRecoversDiskAndKeepsReasonUntilRestart() async throws {
        let root = URL(
            fileURLWithPath: "/private/tmp/agc-recovery-\(UUID().uuidString)",
            isDirectory: true
        )
        let paths = try GroundControlPaths(
            databaseURL: root.appendingPathComponent("ground-control.sqlite3"),
            runtimeDirectoryURL: root.appendingPathComponent("runtime", isDirectory: true),
            socketURL: root.appendingPathComponent("runtime/agentd.sock"),
            demoRegistryURL: root.appendingPathComponent("demo/registry.json")
        )
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("corrupt database".utf8).write(to: paths.databaseURL)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: paths.databaseURL.path
        )
        let service = AgentDaemonService(paths: paths)
        let before = await service.handle(WireRequest(requestID: "before", body: .status))
        XCTAssertEqual(
            before.body,
            .status(
                DaemonStatus(
                    connected: true,
                    snapshotID: nil,
                    observedAt: nil,
                    readOnlyReason: "persistence_integrity_failed"
                )
            )
        )

        let reset = await service.handle(WireRequest(requestID: "reset", body: .resetLocalData))
        let after = await service.handle(WireRequest(requestID: "after", body: .status))
        let reopened = try GroundControlStore(paths: paths)
        let latest = try await reopened.latestSnapshot()

        XCTAssertEqual(reset.body, .resetAcknowledged)
        XCTAssertNil(latest)
        XCTAssertEqual(after.body, before.body)
    }
}

private enum TestFailure: Error { case expected }

private final class Harness: @unchecked Sendable {
    let scanner: any CountingScanner
    let store: FakeStore
    let order = OrderRecorder()
    private let graphRuns: [AgentRun]
    private let clock: any Clock

    init(
        scanner: (any CountingScanner)? = nil,
        graphRuns: [AgentRun] = [],
        storeFailure: Error? = nil,
        clock: any Clock = TestClock(now: Date(timeIntervalSince1970: 100))
    ) {
        self.scanner = scanner ?? ImmediateScanner()
        self.graphRuns = graphRuns
        self.clock = clock
        store = FakeStore(failure: storeFailure, order: order)
    }

    func coordinator() -> ScanCoordinator {
        ScanCoordinator(
            scanner: scanner,
            graphBuilder: FakeGraphBuilder(runs: graphRuns),
            ruleEvaluator: FakeRuleEvaluator(),
            store: store,
            clock: clock,
            eventPublisher: { [order] (event: WireEvent) in
                if case .snapshotChanged(let id) = event {
                    await order.append("publish:\(id.rawValue)")
                }
            }
        )
    }

    func service(startupFailure: Error? = nil) -> AgentDaemonService {
        AgentDaemonService(
            scanCoordinator: coordinator(),
            store: store,
            startupFailure: startupFailure
        )
    }
}

private protocol CountingScanner: RuntimeScanning {
    var callCount: Int { get async }
}

private actor FixedBatchScanner: RuntimeScanning {
    let batch: ObservationBatch
    init(_ batch: ObservationBatch) { self.batch = batch }
    func scan() async -> ObservationBatch { batch }
}

private struct FixedAdapterCoordinator: AdapterCoordinating {
    let results: [AdapterProbeResult]
    init(_ results: [AdapterProbeResult]) { self.results = results }
    func probeAll(context _: AdapterProbeContext) async -> [AdapterProbeResult] { results }
}

private actor ImmediateScanner: CountingScanner {
    private var calls = 0
    var callCount: Int { calls }
    func scan() async -> ObservationBatch {
        calls += 1
        return emptyBatch(at: Date(timeIntervalSince1970: TimeInterval(calls)))
    }
}

private actor GatedScanner: CountingScanner {
    private var calls = 0
    private var continuations: [CheckedContinuation<ObservationBatch, Never>] = []
    var callCount: Int { calls }
    func scan() async -> ObservationBatch {
        calls += 1
        return await withCheckedContinuation { continuations.append($0) }
    }
    func resumeNext(at date: Date) {
        guard !continuations.isEmpty else { return }
        continuations.removeFirst().resume(returning: emptyBatch(at: date))
    }
}

private struct FakeGraphBuilder: GraphBuilding {
    let runs: [AgentRun]
    func build(batch _: ObservationBatch, previous _: ResourceOwnershipGraph?) throws
        -> ResourceOwnershipGraph
    {
        ResourceOwnershipGraph(runs: runs, resources: [], edges: [])
    }
}

private struct FakeRuleEvaluator: RuleEvaluating {
    func evaluate(
        graph: ResourceOwnershipGraph,
        previousFindings _: [Finding],
        now _: Date
    ) -> RuleEvaluation {
        RuleEvaluation(
            runStates: Dictionary(uniqueKeysWithValues: graph.runs.map { ($0.id, $0.state) }),
            findings: []
        )
    }
}

private actor FakeStore: GroundControlStoring {
    private var snapshot: RuntimeSnapshot?
    private let failure: Error?
    private let order: OrderRecorder
    init(failure: Error?, order: OrderRecorder) {
        self.failure = failure
        self.order = order
    }
    func saveSnapshot(_ snapshot: RuntimeSnapshot) async throws {
        if let failure { throw failure }
        self.snapshot = snapshot
        await order.append("save:\(snapshot.id.rawValue)")
    }
    func latestSnapshot() async throws -> RuntimeSnapshot? { snapshot }
    func savePlanMetadata(_: PlanEnvelope) async throws {}
    func saveReceipt(_: ActionReceipt) async throws {}
    func listReceipts(limit _: Int) async throws -> [ActionReceipt] { [] }
    func applyRetention() async throws {}
    func resetLocalData() async throws {}
}

private actor GatedLatestStore: GroundControlStoring {
    private var snapshot: RuntimeSnapshot?
    private var latestSnapshotContinuations: [CheckedContinuation<RuntimeSnapshot?, Never>] = []
    private(set) var latestSnapshotCallCount = 0

    func saveSnapshot(_ snapshot: RuntimeSnapshot) async throws { self.snapshot = snapshot }

    func latestSnapshot() async throws -> RuntimeSnapshot? {
        latestSnapshotCallCount += 1
        return await withCheckedContinuation { continuation in
            latestSnapshotContinuations.append(continuation)
        }
    }

    func resumeAll(with snapshot: RuntimeSnapshot?) {
        let continuations = latestSnapshotContinuations
        latestSnapshotContinuations.removeAll()
        continuations.forEach { $0.resume(returning: snapshot) }
    }

    func savePlanMetadata(_: PlanEnvelope) async throws {}
    func saveReceipt(_: ActionReceipt) async throws {}
    func listReceipts(limit _: Int) async throws -> [ActionReceipt] { [] }
    func applyRetention() async throws {}
    func resetLocalData() async throws {}
}

private actor OrderRecorder {
    private var storage: [String] = []
    var values: [String] { storage }
    func append(_ value: String) { storage.append(value) }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = false
    var value: Bool { lock.withLock { storage } }
    func set() { lock.withLock { storage = true } }
}

private func daemonTestPaths() throws -> GroundControlPaths {
    let root = URL(
        fileURLWithPath: "/tmp/agc-runtime-\(UUID().uuidString.prefix(8))",
        isDirectory: true
    )
    return try GroundControlPaths(
        databaseURL: root.appendingPathComponent("ground-control.sqlite3"),
        runtimeDirectoryURL: root.appendingPathComponent("runtime", isDirectory: true),
        socketURL: root.appendingPathComponent("runtime/agentd.sock"),
        demoRegistryURL: root.appendingPathComponent("demo/registry.json")
    )
}

private func emptyBatch(at date: Date) -> ObservationBatch {
    ObservationBatch(
        observedAt: date,
        processes: [],
        ports: [],
        services: [],
        worktrees: [],
        identities: [],
        capabilityErrors: []
    )
}

private func makeRun(id: String) -> AgentRun {
    AgentRun(
        id: RunID(id),
        agentKind: .generic,
        externalID: nil,
        displayName: id,
        lifecycle: .live,
        state: .idle,
        startedAt: nil,
        lastObservedAt: Date(timeIntervalSince1970: 1),
        workingDirectory: nil,
        resourceIDs: [],
        findingIDs: [],
        capability: .available
    )
}

private func processObservation(
    _ identity: ProcessIdentity,
    resourceID: String,
    name: String
) -> ProcessObservation {
    ProcessObservation(
        identity: identity,
        resourceID: ResourceID(resourceID),
        parentPID: 1,
        commandName: name,
        cpuPercent: 0,
        residentBytes: 1,
        workingDirectory: nil
    )
}

private func waitUntil(
    timeout: Duration = .seconds(2),
    condition: @escaping @Sendable () async -> Bool
) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while clock.now < deadline {
        if await condition() { return }
        try await clock.sleep(for: .milliseconds(10))
    }
    XCTFail("Timed out waiting for condition")
}
