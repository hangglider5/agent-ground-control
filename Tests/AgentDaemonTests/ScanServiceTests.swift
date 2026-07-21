import Darwin
import Foundation
import GroundControlModel
import LocalProtocol
import OwnershipGraph
import RuleEngine
import RuntimeObserver
import SystemSupport
import XCTest

@testable import AgentAdapters
@testable import AgentDaemonCore
@testable import Persistence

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
        let clock = TestClock(now: observedAt)
        let store = FakeStore(saveFailure: nil, order: OrderRecorder(), clock: clock)
        let coordinator = ScanCoordinator(
            scanner: FixedBatchScanner(batch),
            adapterCoordinator: adapters,
            graphBuilder: GraphBuilder(),
            ruleEvaluator: RuleEngine.default,
            store: store,
            clock: clock,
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

    func testSuccessfulScanPersistsThenRetainsBeforePublishingAndServiceReturnsSortedReads()
        async throws
    {
        let snapshotRun = makeRun(id: "run:b")
        let harness = Harness(graphRuns: [snapshotRun])
        let service = harness.service()
        let snapshot = try await service.scanNow(reason: .manual)
        let order = await harness.order.values
        XCTAssertEqual(
            order,
            [
                "save:\(snapshot.id.rawValue)",
                "retention",
                "publish:\(snapshot.id.rawValue)",
            ]
        )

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

    func testRetentionFailureIsSurfacedWithoutPublishingOrUpdatingCurrentSnapshot() async throws {
        let harness = Harness()
        let coordinator = harness.coordinator()
        let initial = try await coordinator.scanNow(reason: .manual)
        await harness.order.reset()
        await harness.store.setRetentionFailure(TestFailure.expected)

        do {
            _ = try await coordinator.scanNow(reason: .manual)
            XCTFail("Expected retention failure")
        } catch {
            XCTAssertTrue(error is TestFailure)
        }

        let order = await harness.order.values
        let latest = try await coordinator.latestSnapshot()
        XCTAssertEqual(order.count, 2)
        XCTAssertEqual(order.last, "retention")
        XCTAssertEqual(latest?.id, initial.id)
        XCTAssertFalse(order.contains { $0.hasPrefix("publish:") })

        await harness.order.reset()
        await harness.store.setRetentionFailure(nil)
        let retry = try await coordinator.scanNow(reason: .manual)
        let retryOrder = await harness.order.values
        XCTAssertEqual(
            retryOrder,
            [
                "save:\(retry.id.rawValue)",
                "retention",
                "publish:\(retry.id.rawValue)",
            ]
        )
        let latestAfterRetry = try await coordinator.latestSnapshot()
        XCTAssertEqual(latestAfterRetry?.id, retry.id)
    }

    func testDismissalAndPostResetSnapshotsPersistThenRetainBeforePublishing() async throws {
        let finding = makeFinding(id: "finding:dismiss")
        let initial = RuntimeSnapshot(
            id: SnapshotID("snapshot:initial"),
            observedAt: Date(timeIntervalSince1970: 50),
            runs: [],
            resources: [],
            edges: [],
            findings: [finding],
            capabilityErrors: []
        )
        let harness = Harness(initialSnapshot: initial)
        let coordinator = harness.coordinator()

        let dismissed = try await coordinator.dismissFinding(finding.id)
        let dismissalOrder = await harness.order.values
        XCTAssertEqual(
            dismissalOrder,
            [
                "save:\(dismissed.id.rawValue)",
                "retention",
                "publish:\(dismissed.id.rawValue)",
            ]
        )

        await harness.order.reset()
        let empty = try await coordinator.installEmptySnapshotAfterDataReset()
        let resetOrder = await harness.order.values
        XCTAssertEqual(
            resetOrder,
            [
                "save:\(empty.id.rawValue)",
                "retention",
                "publish:\(empty.id.rawValue)",
            ]
        )
    }

    func testProductionScanAppliesRealStoreRetention() async throws {
        let root = URL(
            fileURLWithPath: "/private/tmp/agc-retention-integration-\(UUID().uuidString)",
            isDirectory: true
        )
        let paths = try GroundControlPaths(
            databaseURL: root.appendingPathComponent("ground-control.sqlite3"),
            runtimeDirectoryURL: root.appendingPathComponent("runtime", isDirectory: true),
            socketURL: root.appendingPathComponent("runtime/agentd.sock"),
            demoRegistryURL: root.appendingPathComponent("demo/registry.json")
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date(timeIntervalSince1970: 10 * 86_400)
        let store = try GroundControlStore(paths: paths, clock: TestClock(now: now))
        let historical = RuntimeSnapshot(
            id: SnapshotID("snapshot:expired-production"),
            observedAt: now.addingTimeInterval(-7 * 86_400 - 1),
            runs: [],
            resources: [],
            edges: [],
            findings: [],
            capabilityErrors: []
        )
        try await store.saveSnapshot(historical)
        let coordinator = ScanCoordinator(
            scanner: FixedBatchScanner(emptyBatch(at: now)),
            graphBuilder: FakeGraphBuilder(runs: []),
            ruleEvaluator: FakeRuleEvaluator(),
            store: store,
            clock: TestClock(now: now),
            eventPublisher: { _ in }
        )

        _ = try await coordinator.scanNow(reason: .manual)

        XCTAssertEqual(try sqliteScalar(paths.databaseURL, sql: "SELECT COUNT(*) FROM snapshots"), "1")
        XCTAssertEqual(
            try sqliteScalar(
                paths.databaseURL,
                sql: "SELECT COUNT(*) FROM snapshots WHERE id = 'snapshot:expired-production'"
            ),
            "0"
        )
    }

    func testWarmScansUsePublishedCurrentSnapshotWithoutReloadingStore() async throws {
        let order = OrderRecorder()
        let clock = TestClock(now: Date(timeIntervalSince1970: 100))
        let store = FakeStore(saveFailure: nil, order: order, clock: clock)
        let coordinator = ScanCoordinator(
            scanner: ImmediateScanner(),
            graphBuilder: FakeGraphBuilder(runs: []),
            ruleEvaluator: FakeRuleEvaluator(),
            store: store,
            clock: clock,
            eventPublisher: { _ in }
        )

        _ = try await coordinator.scanNow(reason: .manual)
        _ = try await coordinator.scanNow(reason: .periodic)

        let latestSnapshotCallCount = await store.latestSnapshotCallCount
        XCTAssertEqual(latestSnapshotCallCount, 1)
    }

    func testStablePeriodicScanSkipsSnapshotSaveButPublishesAndRefreshesHeartbeat()
        async throws
    {
        let harness = Harness()
        let coordinator = harness.coordinator()
        let persisted = try await coordinator.scanNow(reason: .manual)
        await harness.order.reset()

        let heartbeat = try await coordinator.scanNow(reason: .periodic)

        let order = await harness.order.values
        let stored = await harness.store.persistedSnapshot
        let latest = try await coordinator.latestSnapshot()
        XCTAssertNotEqual(heartbeat.id, persisted.id)
        XCTAssertEqual(stored?.id, persisted.id)
        XCTAssertEqual(latest?.id, heartbeat.id)
        XCTAssertEqual(latest?.observedAt, Date(timeIntervalSince1970: 2))
        XCTAssertEqual(order, ["publish:\(heartbeat.id.rawValue)"])
    }

    func testMaterialPeriodicScanStillPersistsBeforePublishing() async throws {
        let scanner = ImmediateScanner()
        let rules = MutableFindingRuleEvaluator([makeFinding(id: "finding:before")])
        let order = OrderRecorder()
        let clock = TestClock(now: Date(timeIntervalSince1970: 100))
        let store = FakeStore(saveFailure: nil, order: order, clock: clock)
        let coordinator = ScanCoordinator(
            scanner: scanner,
            graphBuilder: FakeGraphBuilder(runs: []),
            ruleEvaluator: rules,
            store: store,
            clock: clock,
            eventPublisher: { event in
                if case .snapshotChanged(let id) = event {
                    await order.append("publish:\(id.rawValue)")
                }
            }
        )
        _ = try await coordinator.scanNow(reason: .manual)
        await order.reset()
        rules.setFindings([makeFinding(id: "finding:after")])

        let changed = try await coordinator.scanNow(reason: .periodic)
        let changedOrder = await order.values
        let storedChanged = await store.persistedSnapshot

        XCTAssertEqual(
            changedOrder,
            [
                "save:\(changed.id.rawValue)",
                "retention",
                "publish:\(changed.id.rawValue)",
            ]
        )
        XCTAssertEqual(storedChanged?.id, changed.id)

        await order.reset()
        let stable = try await coordinator.scanNow(reason: .periodic)
        let stableOrder = await order.values
        let storedStable = await store.persistedSnapshot

        XCTAssertEqual(stableOrder, ["publish:\(stable.id.rawValue)"])
        XCTAssertEqual(storedStable?.id, changed.id)
    }

    func testManualScanPersistsEvenWhenMaterialSnapshotIsUnchanged() async throws {
        let harness = Harness()
        let coordinator = harness.coordinator()
        _ = try await coordinator.scanNow(reason: .manual)
        await harness.order.reset()

        let refreshed = try await coordinator.scanNow(reason: .manual)
        let refreshedOrder = await harness.order.values
        let storedRefreshed = await harness.store.persistedSnapshot

        XCTAssertEqual(
            refreshedOrder,
            [
                "save:\(refreshed.id.rawValue)",
                "retention",
                "publish:\(refreshed.id.rawValue)",
            ]
        )
        XCTAssertEqual(storedRefreshed?.id, refreshed.id)
    }

    func testStablePeriodicRetentionRunsAtOneHourExactlyAndOnlyOnce() async throws {
        let clock = TestClock(now: Date(timeIntervalSince1970: 100))
        let harness = Harness(clock: clock)
        let coordinator = harness.coordinator()
        _ = try await coordinator.scanNow(reason: .manual)
        await harness.order.reset()

        clock.advance(by: .seconds(3_599))
        let beforeDeadline = try await coordinator.scanNow(reason: .periodic)
        let beforeDeadlineOrder = await harness.order.values
        XCTAssertEqual(
            beforeDeadlineOrder,
            ["publish:\(beforeDeadline.id.rawValue)"]
        )

        await harness.order.reset()
        clock.advance(by: .seconds(1))
        let atDeadline = try await coordinator.scanNow(reason: .periodic)
        let atDeadlineOrder = await harness.order.values
        XCTAssertEqual(
            atDeadlineOrder,
            ["retention", "publish:\(atDeadline.id.rawValue)"]
        )

        await harness.order.reset()
        let afterApplied = try await coordinator.scanNow(reason: .periodic)
        let afterAppliedOrder = await harness.order.values
        XCTAssertEqual(
            afterAppliedOrder,
            ["publish:\(afterApplied.id.rawValue)"]
        )
    }

    func testStablePeriodicRetentionFailureFailsScanWithoutCorruptingCurrentSnapshot()
        async throws
    {
        let clock = TestClock(now: Date(timeIntervalSince1970: 100))
        let harness = Harness(clock: clock)
        let coordinator = harness.coordinator()
        let initial = try await coordinator.scanNow(reason: .manual)
        clock.advance(by: .seconds(3_600))
        await harness.order.reset()
        await harness.store.setRetentionFailure(TestFailure.expected)

        do {
            _ = try await coordinator.scanNow(reason: .periodic)
            XCTFail("Expected retention failure")
        } catch {
            XCTAssertEqual(error as? TestFailure, .expected)
        }

        let failedOrder = await harness.order.values
        let latestAfterFailure = try await coordinator.latestSnapshot()
        let storedAfterFailure = await harness.store.persistedSnapshot
        XCTAssertEqual(failedOrder, ["retention"])
        XCTAssertEqual(latestAfterFailure?.id, initial.id)
        XCTAssertEqual(storedAfterFailure?.id, initial.id)

        await harness.order.reset()
        await harness.store.setRetentionFailure(nil)
        let retry = try await coordinator.scanNow(reason: .periodic)
        let retryOrder = await harness.order.values
        let latestAfterRetry = try await coordinator.latestSnapshot()
        XCTAssertEqual(
            retryOrder,
            ["retention", "publish:\(retry.id.rawValue)"]
        )
        XCTAssertEqual(latestAfterRetry?.id, retry.id)
    }

    func testStableDueCheckUsesOneCoordinatorClockSample() async throws {
        let clock = ReadCountingClock(now: Date(timeIntervalSince1970: 100))
        let storeClock = TestClock(now: Date(timeIntervalSince1970: 100))
        let harness = Harness(clock: clock, storeClock: storeClock)
        let coordinator = harness.coordinator()

        _ = try await coordinator.scanNow(reason: .manual)
        XCTAssertEqual(clock.nowReadCount, 0)

        clock.advance(by: .seconds(3_600))
        storeClock.advance(by: .seconds(3_600))
        _ = try await coordinator.scanNow(reason: .periodic)
        XCTAssertEqual(clock.nowReadCount, 1)
    }

    func testDismissalAndPostResetInstallEachUseOneClockSample() async throws {
        let finding = makeFinding(id: "finding:single-clock-sample")
        let initial = RuntimeSnapshot(
            id: SnapshotID("snapshot:clock-initial"),
            observedAt: Date(timeIntervalSince1970: 50),
            runs: [],
            resources: [],
            edges: [],
            findings: [finding],
            capabilityErrors: []
        )
        let dismissalClock = ReadCountingClock(now: Date(timeIntervalSince1970: 100))
        let dismissalHarness = Harness(
            initialSnapshot: initial,
            clock: dismissalClock,
            storeClock: TestClock(now: Date(timeIntervalSince1970: 1_000))
        )

        _ = try await dismissalHarness.coordinator().dismissFinding(finding.id)
        XCTAssertEqual(dismissalClock.nowReadCount, 1)

        let installClock = ReadCountingClock(now: Date(timeIntervalSince1970: 200))
        let installHarness = Harness(
            clock: installClock,
            storeClock: TestClock(now: Date(timeIntervalSince1970: 2_000))
        )
        _ = try await installHarness.coordinator().installEmptySnapshotAfterDataReset()
        XCTAssertEqual(installClock.nowReadCount, 1)
    }

    func testSnapshotSaveUsesStoreRetentionTimestampAsTheNextDeadline() async throws {
        let coordinatorClock = TestClock(now: Date(timeIntervalSince1970: 100))
        let storeClock = TestClock(now: Date(timeIntervalSince1970: 1_000))
        let harness = Harness(clock: coordinatorClock, storeClock: storeClock)
        let coordinator = harness.coordinator()
        _ = try await coordinator.scanNow(reason: .manual)
        await harness.order.reset()

        coordinatorClock.advance(by: .seconds(3_600))
        let beforeStoreDeadline = try await coordinator.scanNow(reason: .periodic)
        let beforeStoreDeadlineOrder = await harness.order.values
        XCTAssertEqual(
            beforeStoreDeadlineOrder,
            ["publish:\(beforeStoreDeadline.id.rawValue)"]
        )

        await harness.order.reset()
        coordinatorClock.advance(by: .seconds(900))
        storeClock.advance(by: .seconds(3_600))
        let atStoreDeadline = try await coordinator.scanNow(reason: .periodic)
        let atStoreDeadlineOrder = await harness.order.values
        XCTAssertEqual(
            atStoreDeadlineOrder,
            ["retention", "publish:\(atStoreDeadline.id.rawValue)"]
        )
    }

    func testPostResetInstallUsesStoreRetentionTimestampAsTheNextDeadline() async throws {
        let coordinatorClock = TestClock(now: Date(timeIntervalSince1970: 100))
        let storeClock = TestClock(now: Date(timeIntervalSince1970: 1_000))
        let harness = Harness(clock: coordinatorClock, storeClock: storeClock)
        let coordinator = harness.coordinator()
        _ = try await coordinator.installEmptySnapshotAfterDataReset()
        await harness.order.reset()

        coordinatorClock.advance(by: .seconds(3_600))
        let beforeStoreDeadline = try await coordinator.scanNow(reason: .periodic)
        let beforeStoreDeadlineOrder = await harness.order.values

        XCTAssertEqual(
            beforeStoreDeadlineOrder,
            ["publish:\(beforeStoreDeadline.id.rawValue)"]
        )
    }

    func testDismissalUsesStoreRetentionTimestampAsTheNextDeadline() async throws {
        let finding = makeFinding(id: "finding:authoritative-store-time")
        let initial = RuntimeSnapshot(
            id: SnapshotID("snapshot:authoritative-dismissal"),
            observedAt: Date(timeIntervalSince1970: 50),
            runs: [],
            resources: [],
            edges: [],
            findings: [finding],
            capabilityErrors: []
        )
        let coordinatorClock = TestClock(now: Date(timeIntervalSince1970: 100))
        let storeClock = TestClock(now: Date(timeIntervalSince1970: 1_000))
        let order = OrderRecorder()
        let store = FakeStore(
            saveFailure: nil,
            initialSnapshot: initial,
            order: order,
            clock: storeClock
        )
        let rules = MutableFindingRuleEvaluator([finding])
        let coordinator = ScanCoordinator(
            scanner: ImmediateScanner(),
            graphBuilder: FakeGraphBuilder(runs: []),
            ruleEvaluator: rules,
            store: store,
            clock: coordinatorClock,
            eventPublisher: { event in
                if case .snapshotChanged(let id) = event {
                    await order.append("publish:\(id.rawValue)")
                }
            }
        )
        _ = try await coordinator.dismissFinding(finding.id)
        var dismissed = finding
        dismissed.dismissed = true
        rules.setFindings([dismissed])
        await order.reset()

        coordinatorClock.advance(by: .seconds(3_600))
        let beforeStoreDeadline = try await coordinator.scanNow(reason: .periodic)
        let beforeStoreDeadlineOrder = await order.values

        XCTAssertEqual(
            beforeStoreDeadlineOrder,
            ["publish:\(beforeStoreDeadline.id.rawValue)"]
        )
    }

    func testBackwardClockJumpRunsRetentionImmediatelyThenReanchorsWithoutRepeating()
        async throws
    {
        let clock = TestClock(now: Date(timeIntervalSince1970: 1_000))
        let harness = Harness(clock: clock)
        let coordinator = harness.coordinator()
        _ = try await coordinator.scanNow(reason: .manual)
        await harness.order.reset()
        clock.advance(by: .seconds(-1))

        let afterRollback = try await coordinator.scanNow(reason: .periodic)
        let afterRollbackOrder = await harness.order.values
        XCTAssertEqual(
            afterRollbackOrder,
            ["retention", "publish:\(afterRollback.id.rawValue)"]
        )

        await harness.order.reset()
        let afterReanchor = try await coordinator.scanNow(reason: .periodic)
        let afterReanchorOrder = await harness.order.values
        XCTAssertEqual(
            afterReanchorOrder,
            ["publish:\(afterReanchor.id.rawValue)"]
        )
    }

    func testFirstPeriodicScanPersistsWhenOnlyTheStoreHasABaseline() async throws {
        let initial = RuntimeSnapshot(
            id: SnapshotID("snapshot:persisted-baseline"),
            observedAt: Date(timeIntervalSince1970: 50),
            runs: [],
            resources: [],
            edges: [],
            findings: [],
            capabilityErrors: []
        )
        let harness = Harness(initialSnapshot: initial)
        let coordinator = harness.coordinator()

        let firstPeriodic = try await coordinator.scanNow(reason: .periodic)
        let order = await harness.order.values
        let persistedID = await harness.store.persistedSnapshot?.id

        XCTAssertEqual(
            order,
            [
                "save:\(firstPeriodic.id.rawValue)",
                "retention",
                "publish:\(firstPeriodic.id.rawValue)",
            ]
        )
        XCTAssertEqual(persistedID, firstPeriodic.id)
    }

    func testConcurrentStablePeriodicRetentionCoalescesPersistenceAndPublishing() async throws {
        let clock = TestClock(now: Date(timeIntervalSince1970: 100))
        let scanner = ImmediateScanner()
        let order = OrderRecorder()
        let store = GatedRetentionStore(order: order, clock: clock)
        let coordinator = ScanCoordinator(
            scanner: scanner,
            graphBuilder: FakeGraphBuilder(runs: []),
            ruleEvaluator: FakeRuleEvaluator(),
            store: store,
            clock: clock,
            eventPublisher: { event in
                if case .snapshotChanged(let id) = event {
                    await order.append("publish:\(id.rawValue)")
                }
            }
        )
        _ = try await coordinator.scanNow(reason: .manual)
        await order.reset()
        clock.advance(by: .seconds(3_600))

        let first = Task { try await coordinator.scanNow(reason: .periodic) }
        try await waitUntil { await store.retentionCallCount == 1 }
        let overlapping = Task { try await coordinator.scanNow(reason: .periodic) }
        try await Task.sleep(for: .milliseconds(20))
        let scannerCallCount = await scanner.callCount
        let retentionCallCount = await store.retentionCallCount

        XCTAssertEqual(scannerCallCount, 2)
        XCTAssertEqual(retentionCallCount, 1)

        await store.resumeRetention()
        let firstSnapshot = try await first.value
        let overlappingSnapshot = try await overlapping.value
        let latestSnapshot = try await coordinator.latestSnapshot()
        let finalOrder = await order.values

        XCTAssertEqual(firstSnapshot.id, overlappingSnapshot.id)
        XCTAssertEqual(latestSnapshot?.id, firstSnapshot.id)
        XCTAssertEqual(
            finalOrder,
            [
                "retention",
                "publish:\(firstSnapshot.id.rawValue)",
            ]
        )
    }

    func testPostResetInstallRestartsRetentionDeadline() async throws {
        let clock = TestClock(now: Date(timeIntervalSince1970: 100))
        let harness = Harness(clock: clock)
        let coordinator = harness.coordinator()
        _ = try await coordinator.scanNow(reason: .manual)
        clock.advance(by: .seconds(1_800))

        try await coordinator.prepareForDataReset()
        try await harness.store.resetLocalData()
        _ = try await coordinator.installEmptySnapshotAfterDataReset()
        await harness.order.reset()

        clock.advance(by: .seconds(1_800))
        let beforeRestartedDeadline = try await coordinator.scanNow(reason: .periodic)
        let beforeRestartedDeadlineOrder = await harness.order.values
        XCTAssertEqual(
            beforeRestartedDeadlineOrder,
            ["publish:\(beforeRestartedDeadline.id.rawValue)"]
        )

        await harness.order.reset()
        clock.advance(by: .seconds(1_800))
        let atRestartedDeadline = try await coordinator.scanNow(reason: .periodic)
        let atRestartedDeadlineOrder = await harness.order.values
        XCTAssertEqual(
            atRestartedDeadlineOrder,
            ["retention", "publish:\(atRestartedDeadline.id.rawValue)"]
        )
    }

    func testDismissalRestartsRetentionDeadline() async throws {
        let clock = TestClock(now: Date(timeIntervalSince1970: 100))
        let finding = makeFinding(id: "finding:retention-deadline")
        let rules = MutableFindingRuleEvaluator([finding])
        let scanner = ImmediateScanner()
        let order = OrderRecorder()
        let store = FakeStore(saveFailure: nil, order: order, clock: clock)
        let coordinator = ScanCoordinator(
            scanner: scanner,
            graphBuilder: FakeGraphBuilder(runs: []),
            ruleEvaluator: rules,
            store: store,
            clock: clock,
            eventPublisher: { event in
                if case .snapshotChanged(let id) = event {
                    await order.append("publish:\(id.rawValue)")
                }
            }
        )
        _ = try await coordinator.scanNow(reason: .manual)
        clock.advance(by: .seconds(1_800))
        _ = try await coordinator.dismissFinding(finding.id)
        var dismissedFinding = finding
        dismissedFinding.dismissed = true
        rules.setFindings([dismissedFinding])
        await order.reset()

        clock.advance(by: .seconds(1_800))
        let beforeRestartedDeadline = try await coordinator.scanNow(reason: .periodic)
        let beforeRestartedDeadlineOrder = await order.values
        XCTAssertEqual(
            beforeRestartedDeadlineOrder,
            ["publish:\(beforeRestartedDeadline.id.rawValue)"]
        )

        await order.reset()
        clock.advance(by: .seconds(1_800))
        let atRestartedDeadline = try await coordinator.scanNow(reason: .periodic)
        let atRestartedDeadlineOrder = await order.values
        XCTAssertEqual(
            atRestartedDeadlineOrder,
            ["retention", "publish:\(atRestartedDeadline.id.rawValue)"]
        )
    }

    func testAtomicRealStoreFailureKeepsScanDiskAndCoordinatorAtPriorWithoutPublishing()
        async throws
    {
        let fixture = try AtomicStoreFixture()
        defer { fixture.removeFiles() }
        let coordinator = fixture.coordinator(scanner: ImmediateScanner())
        let prior = try await coordinator.scanNow(reason: .manual)
        await fixture.events.reset()
        fixture.failure.enable()

        do {
            _ = try await coordinator.scanNow(reason: .manual)
            XCTFail("Expected the injected transaction failure")
        } catch {
            XCTAssertEqual(error as? TestFailure, .expected)
        }

        let disk = try await fixture.store.latestSnapshot()
        let current = try await coordinator.latestSnapshot()
        let events = await fixture.events.values
        XCTAssertEqual(disk, prior)
        XCTAssertEqual(current, prior)
        XCTAssertEqual(events, [])
        XCTAssertEqual(
            try sqliteScalar(fixture.paths.databaseURL, sql: "SELECT COUNT(*) FROM snapshots"),
            "1"
        )
    }

    func testAtomicRealStoreFailureKeepsDismissalDiskAndCoordinatorAtPriorWithoutPublishing()
        async throws
    {
        let fixture = try AtomicStoreFixture()
        defer { fixture.removeFiles() }
        let finding = makeFinding(id: "finding:atomic-dismiss")
        let coordinator = fixture.coordinator(
            scanner: ImmediateScanner(),
            ruleEvaluator: FixedFindingRuleEvaluator(finding: finding)
        )
        let prior = try await coordinator.scanNow(reason: .manual)
        await fixture.events.reset()
        fixture.failure.enable()

        do {
            _ = try await coordinator.dismissFinding(finding.id)
            XCTFail("Expected the injected transaction failure")
        } catch {
            XCTAssertEqual(error as? TestFailure, .expected)
        }

        let disk = try await fixture.store.latestSnapshot()
        let current = try await coordinator.latestSnapshot()
        let events = await fixture.events.values
        XCTAssertEqual(disk, prior)
        XCTAssertEqual(current, prior)
        XCTAssertEqual(events, [])
        XCTAssertEqual(
            try sqliteScalar(fixture.paths.databaseURL, sql: "SELECT COUNT(*) FROM snapshots"),
            "1"
        )
    }

    func testAtomicRealStoreFailureLeavesPostResetDiskAndCoordinatorEmptyWithoutPublishing()
        async throws
    {
        let fixture = try AtomicStoreFixture()
        defer { fixture.removeFiles() }
        let coordinator = fixture.coordinator(scanner: ImmediateScanner())
        _ = try await coordinator.scanNow(reason: .manual)
        await fixture.events.reset()
        try await coordinator.prepareForDataReset()
        try await fixture.store.resetLocalData()
        fixture.failure.enable()

        do {
            _ = try await coordinator.installEmptySnapshotAfterDataReset()
            XCTFail("Expected the injected transaction failure")
        } catch {
            XCTAssertEqual(error as? TestFailure, .expected)
        }

        let disk = try await fixture.store.latestSnapshot()
        let current = try await coordinator.latestSnapshot()
        let events = await fixture.events.values
        XCTAssertNil(disk)
        XCTAssertNil(current)
        XCTAssertEqual(events, [])
        XCTAssertEqual(
            try sqliteScalar(fixture.paths.databaseURL, sql: "SELECT COUNT(*) FROM snapshots"),
            "0"
        )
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

    func testDefaultPeriodicScanBacksOffToFourSecondsAfterStableSnapshot() async throws {
        let clock = TestClock(now: Date(timeIntervalSince1970: 100))
        let harness = Harness(clock: clock)
        let coordinator = harness.coordinator()
        _ = try await coordinator.scanNow(reason: .manual)
        let initialCallCount = await harness.scanner.callCount

        await coordinator.startPeriodicScan(interval: .seconds(2))
        try await Task.sleep(for: .milliseconds(20))
        clock.advance(by: .seconds(2))
        try await waitUntil { await harness.scanner.callCount == initialCallCount + 1 }
        try await Task.sleep(for: .milliseconds(20))
        clock.advance(by: .seconds(2))
        try await Task.sleep(for: .milliseconds(20))
        let callsAtFourSeconds = await harness.scanner.callCount
        clock.advance(by: .seconds(2))
        try await waitUntil { await harness.scanner.callCount == initialCallCount + 2 }
        await coordinator.stopPeriodicScan()

        XCTAssertEqual(initialCallCount, 1)
        XCTAssertEqual(callsAtFourSeconds, initialCallCount + 1)
    }

    func testStableExistingRunAlsoBacksOffToFourSeconds() async throws {
        let clock = TestClock(now: Date(timeIntervalSince1970: 100))
        let harness = Harness(graphRuns: [makeRun(id: "run:active")], clock: clock)
        let coordinator = harness.coordinator()
        _ = try await coordinator.scanNow(reason: .manual)
        let initialCallCount = await harness.scanner.callCount

        await coordinator.startPeriodicScan(interval: .seconds(2))
        try await Task.sleep(for: .milliseconds(20))
        clock.advance(by: .seconds(2))
        try await waitUntil { await harness.scanner.callCount == initialCallCount + 1 }
        try await Task.sleep(for: .milliseconds(20))
        clock.advance(by: .seconds(2))
        try await Task.sleep(for: .milliseconds(20))
        let callsAtFourSeconds = await harness.scanner.callCount
        clock.advance(by: .seconds(2))
        try await waitUntil { await harness.scanner.callCount == initialCallCount + 2 }
        await coordinator.stopPeriodicScan()

        XCTAssertEqual(callsAtFourSeconds, initialCallCount + 1)
    }

    func testStableExistingFindingAlsoBacksOffToFourSeconds() async throws {
        let clock = TestClock(now: Date(timeIntervalSince1970: 100))
        let scanner = ImmediateScanner()
        let coordinator = ScanCoordinator(
            scanner: scanner,
            graphBuilder: FakeGraphBuilder(runs: []),
            ruleEvaluator: FixedFindingRuleEvaluator(finding: makeFinding(id: "finding:active")),
            store: FakeStore(saveFailure: nil, order: OrderRecorder(), clock: clock),
            clock: clock,
            eventPublisher: { _ in }
        )
        _ = try await coordinator.scanNow(reason: .manual)
        let initialCallCount = await scanner.callCount

        await coordinator.startPeriodicScan(interval: .seconds(2))
        try await Task.sleep(for: .milliseconds(20))
        clock.advance(by: .seconds(2))
        try await waitUntil { await scanner.callCount == initialCallCount + 1 }
        try await Task.sleep(for: .milliseconds(20))
        clock.advance(by: .seconds(2))
        try await Task.sleep(for: .milliseconds(20))
        let callsAtFourSeconds = await scanner.callCount
        clock.advance(by: .seconds(2))
        try await waitUntil { await scanner.callCount == initialCallCount + 2 }
        await coordinator.stopPeriodicScan()

        XCTAssertEqual(callsAtFourSeconds, initialCallCount + 1)
    }

    func testFindingChangeReturnsToTwoSecondCadenceUntilStableAgain() async throws {
        let clock = TestClock(now: Date(timeIntervalSince1970: 100))
        let scanner = ImmediateScanner()
        let rules = MutableFindingRuleEvaluator([makeFinding(id: "finding:first")])
        let coordinator = ScanCoordinator(
            scanner: scanner,
            graphBuilder: FakeGraphBuilder(runs: []),
            ruleEvaluator: rules,
            store: FakeStore(saveFailure: nil, order: OrderRecorder(), clock: clock),
            clock: clock,
            eventPublisher: { _ in }
        )
        _ = try await coordinator.scanNow(reason: .manual)
        await coordinator.startPeriodicScan(interval: .seconds(2))
        try await Task.sleep(for: .milliseconds(20))
        clock.advance(by: .seconds(2))
        try await waitUntil { await scanner.callCount == 2 }

        rules.setFindings([makeFinding(id: "finding:changed")])
        try await Task.sleep(for: .milliseconds(20))
        clock.advance(by: .seconds(4))
        try await waitUntil { await scanner.callCount == 3 }
        try await Task.sleep(for: .milliseconds(20))
        clock.advance(by: .seconds(2))
        try await waitUntil { await scanner.callCount == 4 }
        await coordinator.stopPeriodicScan()
    }

    func testPeriodicMaterialSnapshotCoversVisibleStateButIgnoresHeartbeatTelemetry() {
        let base = ScanCoordinator.periodicMaterialSnapshot(makePeriodicMaterialSnapshot())
        let heartbeatOnly = ScanCoordinator.periodicMaterialSnapshot(
            makePeriodicMaterialSnapshot(
                observedAt: Date(timeIntervalSince1970: 200),
                cpuPercent: 27,
                residentBytes: 42_000
            ))
        XCTAssertEqual(base, heartbeatOnly)

        let materialChanges = [
            makePeriodicMaterialSnapshot(runState: .unhealthy),
            makePeriodicMaterialSnapshot(workingDirectory: "/tmp/changed"),
            makePeriodicMaterialSnapshot(edgeConfidence: .heuristic),
            makePeriodicMaterialSnapshot(dismissed: true),
            makePeriodicMaterialSnapshot(capabilityCode: "changed"),
            makePeriodicMaterialSnapshot(
                adapterCapability: .degraded(reason: "adapter_changed")
            ),
        ]
        for changed in materialChanges {
            XCTAssertNotEqual(base, ScanCoordinator.periodicMaterialSnapshot(changed))
        }
    }

    func testCustomPeriodicCadenceIsNotAdaptedForEmptySnapshot() async throws {
        let clock = TestClock(now: Date(timeIntervalSince1970: 100))
        let harness = Harness(clock: clock)
        let coordinator = harness.coordinator()
        _ = try await coordinator.scanNow(reason: .manual)
        let initialCallCount = await harness.scanner.callCount

        await coordinator.startPeriodicScan(interval: .seconds(3))
        try await Task.sleep(for: .milliseconds(20))
        clock.advance(by: .seconds(3))
        try await waitUntil { await harness.scanner.callCount == initialCallCount + 1 }
        await coordinator.stopPeriodicScan()
    }

    func testExclusiveLeaseRestoresTheConfiguredPeriodicBaseInterval() async throws {
        let clock = TestClock(now: Date(timeIntervalSince1970: 100))
        let harness = Harness(clock: clock)
        let coordinator = harness.coordinator()
        _ = try await coordinator.scanNow(reason: .manual)
        let initialCallCount = await harness.scanner.callCount
        await coordinator.startPeriodicScan(interval: .seconds(3))

        let lease = try await coordinator.beginExclusiveScanPause()
        await coordinator.endExclusiveScanPause(lease)
        try await Task.sleep(for: .milliseconds(20))
        clock.advance(by: .seconds(2))
        try await Task.sleep(for: .milliseconds(20))
        let callsAtTwoSeconds = await harness.scanner.callCount
        clock.advance(by: .seconds(1))
        try await waitUntil { await harness.scanner.callCount == initialCallCount + 1 }
        await coordinator.stopPeriodicScan()

        XCTAssertEqual(callsAtTwoSeconds, initialCallCount)
    }

    func testResetClearsStableBackoffBeforePeriodicRestart() async throws {
        let clock = TestClock(now: Date(timeIntervalSince1970: 100))
        let harness = Harness(clock: clock)
        let coordinator = harness.coordinator()
        _ = try await coordinator.scanNow(reason: .manual)
        await coordinator.startPeriodicScan(interval: .seconds(2))
        try await Task.sleep(for: .milliseconds(20))
        clock.advance(by: .seconds(2))
        try await waitUntil { await harness.scanner.callCount == 2 }
        await coordinator.stopPeriodicScan()

        try await coordinator.prepareForDataReset()
        try await harness.store.resetLocalData()
        _ = try await coordinator.installEmptySnapshotAfterDataReset()
        await coordinator.startPeriodicScan(interval: .seconds(2))
        try await Task.sleep(for: .milliseconds(20))
        clock.advance(by: .seconds(2))
        try await waitUntil { await harness.scanner.callCount == 3 }
        await coordinator.stopPeriodicScan()
    }

    func testRuntimeCanStopAndRemoveSocketWhileInitialScanIsSuspended() async throws {
        let paths = try daemonTestPaths()
        let scanner = GatedScanner()
        let clock = TestClock(now: Date(timeIntervalSince1970: 100))
        let store = FakeStore(saveFailure: nil, order: OrderRecorder(), clock: clock)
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

    func testSignalWaiterCoalescesEitherConfiguredSignalAndRepeatedWaitReturns() async throws {
        let waiter = SignalWaiter(signalNumbers: [SIGUSR1, SIGUSR2])
        let firstWaitCompleted = LockedFlag()
        let firstWait = Task {
            await waiter.waitForInterrupt()
            firstWaitCompleted.set()
        }

        XCTAssertEqual(raise(SIGUSR1), 0)
        XCTAssertEqual(raise(SIGUSR2), 0)
        try await waitUntil { firstWaitCompleted.value }
        await firstWait.value

        let repeatedWaitCompleted = LockedFlag()
        let repeatedWait = Task {
            await waiter.waitForInterrupt()
            repeatedWaitCompleted.set()
        }
        try await waitUntil { repeatedWaitCompleted.value }
        await repeatedWait.value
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
        initialSnapshot: RuntimeSnapshot? = nil,
        clock: any Clock = TestClock(now: Date(timeIntervalSince1970: 100)),
        storeClock: (any Clock)? = nil
    ) {
        self.scanner = scanner ?? ImmediateScanner()
        self.graphRuns = graphRuns
        self.clock = clock
        store = FakeStore(
            saveFailure: storeFailure,
            initialSnapshot: initialSnapshot,
            order: order,
            clock: storeClock ?? clock
        )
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

private struct FixedFindingRuleEvaluator: RuleEvaluating {
    let finding: Finding

    func evaluate(
        graph: ResourceOwnershipGraph,
        previousFindings _: [Finding],
        now _: Date
    ) -> RuleEvaluation {
        RuleEvaluation(
            runStates: Dictionary(uniqueKeysWithValues: graph.runs.map { ($0.id, $0.state) }),
            findings: [finding]
        )
    }
}

private final class MutableFindingRuleEvaluator: RuleEvaluating, @unchecked Sendable {
    private let lock = NSLock()
    private var findings: [Finding]

    init(_ findings: [Finding]) {
        self.findings = findings
    }

    func setFindings(_ findings: [Finding]) {
        lock.withLock { self.findings = findings }
    }

    func evaluate(
        graph: ResourceOwnershipGraph,
        previousFindings _: [Finding],
        now _: Date
    ) -> RuleEvaluation {
        let currentFindings: [Finding] = lock.withLock { self.findings }
        return RuleEvaluation(
            runStates: Dictionary(uniqueKeysWithValues: graph.runs.map { ($0.id, $0.state) }),
            findings: currentFindings
        )
    }
}

private final class AtomicStoreFixture: @unchecked Sendable {
    let paths: GroundControlPaths
    let failure = AtomicStoreFailureSwitch()
    let events = OrderRecorder()
    let store: GroundControlStore

    init() throws {
        let root = URL(
            fileURLWithPath: "/private/tmp/agc-atomic-store-\(UUID().uuidString)",
            isDirectory: true
        )
        paths = try GroundControlPaths(
            databaseURL: root.appendingPathComponent("ground-control.sqlite3"),
            runtimeDirectoryURL: root.appendingPathComponent("runtime", isDirectory: true),
            socketURL: root.appendingPathComponent("runtime/agentd.sock"),
            demoRegistryURL: root.appendingPathComponent("demo/registry.json")
        )
        store = try GroundControlStore(
            paths: paths,
            clock: TestClock(now: Date(timeIntervalSince1970: 100)),
            hooks: PersistenceHooks(beforeSnapshotCommit: { [failure] in
                try failure.check()
            })
        )
    }

    func coordinator(
        scanner: any RuntimeScanning,
        ruleEvaluator: any RuleEvaluating = FakeRuleEvaluator()
    ) -> ScanCoordinator {
        ScanCoordinator(
            scanner: scanner,
            graphBuilder: FakeGraphBuilder(runs: []),
            ruleEvaluator: ruleEvaluator,
            store: store,
            clock: TestClock(now: Date(timeIntervalSince1970: 100)),
            eventPublisher: { [events] event in
                if case .snapshotChanged(let id) = event {
                    await events.append("publish:\(id.rawValue)")
                }
            }
        )
    }

    func removeFiles() {
        try? FileManager.default.removeItem(at: paths.databaseURL.deletingLastPathComponent())
    }
}

private final class AtomicStoreFailureSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var enabled = false

    func enable() {
        lock.withLock { enabled = true }
    }

    func check() throws {
        if lock.withLock({ enabled }) {
            throw TestFailure.expected
        }
    }
}

private actor FakeStore: GroundControlStoring {
    private var snapshot: RuntimeSnapshot?
    private let saveFailure: Error?
    private var retentionFailure: Error?
    private let order: OrderRecorder
    private let clock: any Clock
    private(set) var latestSnapshotCallCount = 0
    var persistedSnapshot: RuntimeSnapshot? { snapshot }
    init(
        saveFailure: Error?,
        initialSnapshot: RuntimeSnapshot? = nil,
        order: OrderRecorder,
        clock: any Clock = SystemClock()
    ) {
        self.saveFailure = saveFailure
        snapshot = initialSnapshot
        self.order = order
        self.clock = clock
    }
    func saveSnapshot(_ snapshot: RuntimeSnapshot) async throws {
        if let saveFailure { throw saveFailure }
        self.snapshot = snapshot
        await order.append("save:\(snapshot.id.rawValue)")
    }
    func saveSnapshotApplyingRetention(_ snapshot: RuntimeSnapshot) async throws -> Date {
        let now = clock.now
        if let saveFailure { throw saveFailure }
        await order.append("save:\(snapshot.id.rawValue)")
        await order.append("retention")
        if let retentionFailure { throw retentionFailure }
        self.snapshot = snapshot
        return now
    }
    func latestSnapshot() async throws -> RuntimeSnapshot? {
        latestSnapshotCallCount += 1
        return snapshot
    }
    func savePlanMetadata(_: PlanEnvelope) async throws {}
    func saveReceipt(_: ActionReceipt) async throws {}
    func listReceipts(limit _: Int) async throws -> [ActionReceipt] { [] }
    func applyRetention() async throws -> Date {
        let now = clock.now
        await order.append("retention")
        if let retentionFailure { throw retentionFailure }
        return now
    }
    func setRetentionFailure(_ error: Error?) { retentionFailure = error }
    func resetLocalData() async throws { snapshot = nil }
}

private actor GatedLatestStore: GroundControlStoring {
    private var snapshot: RuntimeSnapshot?
    private var latestSnapshotContinuations: [CheckedContinuation<RuntimeSnapshot?, Never>] = []
    private(set) var latestSnapshotCallCount = 0

    func saveSnapshot(_ snapshot: RuntimeSnapshot) async throws { self.snapshot = snapshot }
    func saveSnapshotApplyingRetention(_ snapshot: RuntimeSnapshot) async throws -> Date {
        self.snapshot = snapshot
        return Date()
    }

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
    func applyRetention() async throws -> Date { Date() }
    func resetLocalData() async throws {}
}

private actor GatedRetentionStore: GroundControlStoring {
    private var snapshot: RuntimeSnapshot?
    private var retentionContinuation: CheckedContinuation<Void, Never>?
    private(set) var retentionCallCount = 0
    private let order: OrderRecorder
    private let clock: any Clock

    init(order: OrderRecorder, clock: any Clock) {
        self.order = order
        self.clock = clock
    }

    func saveSnapshot(_ snapshot: RuntimeSnapshot) async throws {
        self.snapshot = snapshot
    }

    func saveSnapshotApplyingRetention(_ snapshot: RuntimeSnapshot) async throws -> Date {
        self.snapshot = snapshot
        return clock.now
    }

    func latestSnapshot() async throws -> RuntimeSnapshot? { snapshot }
    func savePlanMetadata(_: PlanEnvelope) async throws {}
    func saveReceipt(_: ActionReceipt) async throws {}
    func listReceipts(limit _: Int) async throws -> [ActionReceipt] { [] }

    func applyRetention() async throws -> Date {
        let appliedAt = clock.now
        retentionCallCount += 1
        await order.append("retention")
        await withCheckedContinuation { continuation in
            retentionContinuation = continuation
        }
        return appliedAt
    }

    func resumeRetention() {
        retentionContinuation?.resume()
        retentionContinuation = nil
    }

    func resetLocalData() async throws { snapshot = nil }
}

private actor OrderRecorder {
    private var storage: [String] = []
    var values: [String] { storage }
    func append(_ value: String) { storage.append(value) }
    func reset() { storage.removeAll() }
}

private final class ReadCountingClock: Clock, @unchecked Sendable {
    private let lock = NSLock()
    private var wallTime: Date
    private var reads = 0

    init(now: Date) {
        wallTime = now
    }

    var now: Date {
        lock.withLock {
            reads += 1
            return wallTime
        }
    }

    var nowReadCount: Int {
        lock.withLock { reads }
    }

    func sleep(for _: Duration) async throws {}

    func advance(by duration: Duration) {
        lock.withLock {
            wallTime.addTimeInterval(duration.timeIntervalForTests)
        }
    }
}

private extension Duration {
    var timeIntervalForTests: TimeInterval {
        let components = self.components
        return TimeInterval(components.seconds)
            + TimeInterval(components.attoseconds) / 1_000_000_000_000_000_000
    }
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

private func makeFinding(id: String) -> Finding {
    Finding(
        id: FindingID(id),
        kind: .orphanProcessTree,
        severity: .warning,
        actionability: .eligible,
        runIDs: [],
        resourceIDs: [],
        ruleVersion: "test/v1",
        evidence: [],
        firstObservedAt: Date(timeIntervalSince1970: 1),
        lastObservedAt: Date(timeIntervalSince1970: 1),
        dismissed: false
    )
}

private func makePeriodicMaterialSnapshot(
    observedAt: Date = Date(timeIntervalSince1970: 100),
    cpuPercent: Double = 1,
    residentBytes: UInt64 = 1_000,
    runState: RunState = .active,
    workingDirectory: String = "/tmp/original",
    edgeConfidence: ConfidenceTier = .verified,
    dismissed: Bool = false,
    capabilityCode: String = "original",
    adapterCapability: AdapterCapability = .available
) -> RuntimeSnapshot {
    let identity = ProcessIdentity(
        uid: 501,
        pid: 123,
        startedAt: Date(timeIntervalSince1970: 50),
        executablePath: "/usr/local/bin/codex"
    )
    let resourceID = ResourceID("process:material")
    let findingID = FindingID("finding:material")
    let run = AgentRun(
        id: RunID("run:material"),
        agentKind: .codex,
        externalID: "material",
        displayName: "Material",
        lifecycle: .live,
        state: runState,
        startedAt: identity.startedAt,
        lastObservedAt: observedAt,
        workingDirectory: workingDirectory,
        resourceIDs: [resourceID],
        findingIDs: [findingID],
        capability: .available
    )
    let evidence = EvidenceReference(
        source: "material",
        key: "process:material",
        confidence: .verified,
        observedAt: observedAt
    )
    return RuntimeSnapshot(
        id: SnapshotID("snapshot:\(observedAt.timeIntervalSince1970)"),
        observedAt: observedAt,
        runs: [run],
        resources: [
            .process(
                ProcessResource(
                    id: resourceID,
                    identity: identity,
                    parentPID: 1,
                    commandName: "codex",
                    cpuPercent: cpuPercent,
                    residentBytes: residentBytes,
                    workingDirectory: workingDirectory
                ))
        ],
        edges: [
            OwnershipEdge(
                runID: run.id,
                resourceID: resourceID,
                kind: "owns",
                confidence: edgeConfidence,
                evidence: [evidence]
            )
        ],
        findings: [
            Finding(
                id: findingID,
                kind: .orphanProcessTree,
                severity: .warning,
                actionability: .eligible,
                runIDs: [run.id],
                resourceIDs: [resourceID],
                ruleVersion: "material/v1",
                evidence: [evidence],
                firstObservedAt: observedAt,
                lastObservedAt: observedAt,
                dismissed: dismissed
            )
        ],
        capabilityErrors: [
            CapabilityError(
                capability: "material",
                code: capabilityCode,
                message: "material capability"
            )
        ],
        adapterMetadata: [
            AdapterSnapshotMetadata(
                kind: .codex,
                capability: adapterCapability,
                detectedVersion: "1.0"
            )
        ]
    )
}

private func sqliteScalar(_ database: URL, sql: String) throws -> String {
    let process = Process()
    let output = Pipe()
    let error = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
    process.arguments = [database.path, sql]
    process.standardOutput = output
    process.standardError = error
    try process.run()
    process.waitUntilExit()
    let errorData = error.fileHandleForReading.readDataToEndOfFile()
    XCTAssertEqual(
        process.terminationStatus,
        0,
        String(data: errorData, encoding: .utf8) ?? "sqlite3 failed"
    )
    return String(
        data: output.fileHandleForReading.readDataToEndOfFile(),
        encoding: .utf8
    )?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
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
